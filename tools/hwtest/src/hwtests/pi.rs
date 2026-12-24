use crate::hwtests::{c0_count, crc32, mmio_rd, mmio_wr, spin_ticks};
use crate::memory_map::MemoryMap;
use crate::pi::{Pi, PiStatusWrite};
use crate::println;

const PI_DOM1_LAT: u32 = 0xA460_0014;
const PI_DOM1_PWD: u32 = 0xA460_0018;
const PI_DOM1_PGS: u32 = 0xA460_001C;
const PI_DOM1_RLS: u32 = 0xA460_0020;

const PI_DOM2_LAT: u32 = 0xA460_0024;
const PI_DOM2_PWD: u32 = 0xA460_0028;
const PI_DOM2_PGS: u32 = 0xA460_002C;
const PI_DOM2_RLS: u32 = 0xA460_0030;

// Cart Domain 2 (SRAM / FlashRAM) and unmapped Domain 1 open-bus apertures
const PI_DOM2_CART_PHYS: u32 = 0x0800_0000;
const PI_FLASH_STATUS: u32 = 0xA800_0000;
const PI_FLASH_CMD: u32 = 0xA801_0000;
const PI_OPEN_BUS_CART_PHYS: u32 = 0x1800_0000;
const PI_OPEN_BUS_CPU_ADDR: u32 = 0xB800_0000;

// Scratch RDRAM area at 0x002D_0000 (64 KiB, below 3 MiB log, above 2.5 MiB heap)
const PI_BUF_PHYS: u32 = 0x002D_0000;
const PI_BACKUP_PHYS: u32 = 0x002D_1000;

fn pi_wait_all() {
    while Pi::status().dma_busy() || Pi::status().io_busy() {}
}

fn pi_wait_timeout(timeout_ticks: u32) -> bool {
    let start = c0_count();
    while Pi::status().dma_busy() || Pi::status().io_busy() {
        if c0_count().wrapping_sub(start) >= timeout_ticks {
            return false;
        }
    }
    true
}

fn pi_recover_idle() -> bool {
    if pi_wait_timeout(2_000_000) {
        return true;
    }
    Pi::set_status(PiStatusWrite::DEFAULT.with_reset(true).with_clear_interrupt(true));
    pi_wait_timeout(1_000_000)
}

/// Waits for an in-flight PI operation to complete normally. On timeout, attempts PI reset
/// recovery so subsequent operations and SC64 logging are safe, and returns `false`.
fn pi_wait_completed(timeout_ticks: u32) -> bool {
    if pi_wait_timeout(timeout_ticks) {
        return true;
    }
    let _ = pi_recover_idle();
    false
}

#[inline(always)]
fn uncached_u32_ptr(phys: u32, word_idx: usize) -> *mut u32 {
    MemoryMap::physical_to_uncached_mut::<u32>(phys as usize).wrapping_add(word_idx)
}

#[inline(always)]
fn uncached_u8_ptr(phys: u32, byte_idx: usize) -> *mut u8 {
    MemoryMap::physical_to_uncached_mut::<u8>(phys as usize).wrapping_add(byte_idx)
}

pub fn run() {
    println!("--- PI ---");
    pi_wait_all();

    // 1. Direct ROM halfword & word reads at +0, +2, +4, +6 (Audit 1.4 #4: addr[1]=1 +4B bug!)
    // Read ROM header at 0xB000_0000 (first 8 bytes of .z64: 80 37 12 40 00 00 00 0F)
    let rom32 = MemoryMap::addr32_to_usize(0xB000_0000) as *const u32;
    let rom16 = MemoryMap::addr32_to_usize(0xB000_0000) as *const u16;
    let w0 = unsafe { rom32.add(0).read_volatile() };
    let w1 = unsafe { rom32.add(1).read_volatile() };
    let h0 = unsafe { rom16.add(0).read_volatile() };
    let h1 = unsafe { rom16.add(1).read_volatile() };
    let h2 = unsafe { rom16.add(2).read_volatile() };
    let h3 = unsafe { rom16.add(3).read_volatile() };
    println!(
        "PI_DIRECT_READ: w0={:#010x} w1={:#010x} h0={:#06x} h1={:#06x} h2={:#06x} h3={:#06x}",
        w0, w1, h0, h1, h2, h3
    );

    // 2. Unaligned PI DMA (128 bytes from ROM 0x1000_0000 to RDRAM PI_BUF_PHYS + 2)
    let dst_u8 = MemoryMap::physical_to_uncached_mut::<u8>(PI_BUF_PHYS as usize);
    for i in 0..256 {
        unsafe { dst_u8.add(i).write_volatile(0xA5) };
    }
    pi_wait_all();
    Pi::set_dram_address(PI_BUF_PHYS + 2);
    Pi::set_cart_address(0x1000_0000);
    Pi::set_write_length(128 - 1);
    pi_wait_all();
    let mut buf = [0u8; 160];
    for i in 0..160 {
        buf[i] = unsafe { dst_u8.add(i).read_volatile() };
    }
    println!(
        "PI_DMA_UNALIGNED_128B: crc={:#010x} b0..8={:02x}{:02x}{:02x}{:02x}_{:02x}{:02x}{:02x}{:02x} b126..134={:02x}{:02x}{:02x}{:02x}_{:02x}{:02x}{:02x}{:02x}",
        crc32(&buf),
        buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7],
        buf[126], buf[127], buf[128], buf[129], buf[130], buf[131], buf[132], buf[133]
    );

    // 3. PI_BSD_DOM1 page-crossing timing:
    // Save original DOM1 timing regs so SC64 USB still works afterwards!
    let orig_lat = unsafe { mmio_rd(PI_DOM1_LAT) };
    let orig_pwd = unsafe { mmio_rd(PI_DOM1_PWD) };
    let orig_pgs = unsafe { mmio_rd(PI_DOM1_PGS) };
    let orig_rls = unsafe { mmio_rd(PI_DOM1_RLS) };

    // Set slow LAT=0xFF, fast PWD=0x12, RLS=0x02, PGS=0x00 (2-byte pages!) vs PGS=0x07 (256-byte pages)
    // Measure 2048B DMA from aligned cart vs cart+0x80 (Audit 1.4 #4: PI.vhd checks DRAM_ADDR instead of CART_ADDR!)
    let measure_dma = |lat: u32, pwd: u32, pgs: u32, rls: u32, dram: u32, cart: u32, len: u32| -> u32 {
        pi_wait_all();
        unsafe {
            mmio_wr(PI_DOM1_LAT, lat);
            mmio_wr(PI_DOM1_PWD, pwd);
            mmio_wr(PI_DOM1_PGS, pgs);
            mmio_wr(PI_DOM1_RLS, rls);
        }
        Pi::set_dram_address(dram);
        Pi::set_cart_address(cart);
        let t0 = c0_count();
        Pi::set_write_length(len - 1);
        pi_wait_all();
        c0_count().wrapping_sub(t0)
    };

    // Note: keep LAT modest (0x40) so SC64 handles it smoothly and reliably
    let t_pgs7_aligned = measure_dma(0x40, 0x12, 0x07, 0x02, PI_BUF_PHYS, 0x1000_0000, 2048);
    let t_pgs2_aligned = measure_dma(0x40, 0x12, 0x02, 0x02, PI_BUF_PHYS, 0x1000_0000, 2048);
    let t_pgs7_cart_off = measure_dma(0x40, 0x12, 0x07, 0x02, PI_BUF_PHYS, 0x1000_0080, 2048);
    let t_pgs7_dram_off = measure_dma(0x40, 0x12, 0x07, 0x02, PI_BUF_PHYS + 0x80, 0x1000_0000, 2048);

    // Restore DOM1 regs BEFORE printing (SC64 uses PI!)
    unsafe {
        mmio_wr(PI_DOM1_LAT, orig_lat);
        mmio_wr(PI_DOM1_PWD, orig_pwd);
        mmio_wr(PI_DOM1_PGS, orig_pgs);
        mmio_wr(PI_DOM1_RLS, orig_rls);
    }
    println!(
        "PI_DMA_PAGE_TIMING: orig=({:#x},{:#x},{:#x},{:#x}) pgs7_aln={} pgs2_aln={} pgs7_coff={} pgs7_doff={}",
        orig_lat, orig_pwd, orig_pgs, orig_rls, t_pgs7_aligned, t_pgs2_aligned, t_pgs7_cart_off, t_pgs7_dram_off
    );

    // 4. PI_STATUS reset abort mid-DMA (64 KiB DMA, immediately write PI_STATUS=1)
    let dst_u32 = MemoryMap::physical_to_uncached_mut::<u32>(PI_BUF_PHYS as usize);
    for i in 0..16384 {
        unsafe { dst_u32.add(i).write_volatile(0x55AA_55AA) };
    }
    pi_wait_all();
    Pi::set_dram_address(PI_BUF_PHYS);
    Pi::set_cart_address(0x1000_0000);
    let t0 = c0_count();
    Pi::set_write_length(65536 - 1);
    // Immediately abort via PI_STATUS.reset = 1
    Pi::set_status(PiStatusWrite::DEFAULT.with_reset(true).with_clear_interrupt(true));
    pi_wait_all();
    let abort_dt = c0_count().wrapping_sub(t0);
    let mut changed = 0u32;
    for i in 0..16384 {
        if unsafe { dst_u32.add(i).read_volatile() } != 0x55AA_55AA {
            changed += 1;
        }
    }
    println!(
        "PI_STATUS_RESET_ABORT: dt={} words_written={}/16384",
        abort_dt, changed
    );

    run_pi_v2_tests();
}

fn run_pi_v2_tests() {
    test_pi_rdram_to_cart_pacing();
    test_pi_dma_open_bus();
    test_pi_flashram_cmd_3c();
}

fn test_pi_rdram_to_cart_pacing() {
    if !pi_recover_idle() {
        return;
    }

    // SAFETY: PI_DOM2_* are valid 32-bit aligned KSEG1 PI MMIO registers; PI is idle.
    let (orig_lat, orig_pwd, orig_pgs, orig_rls) = unsafe {
        (
            mmio_rd(PI_DOM2_LAT),
            mmio_rd(PI_DOM2_PWD),
            mmio_rd(PI_DOM2_PGS),
            mmio_rd(PI_DOM2_RLS),
        )
    };

    // Preserve the first 512 bytes of Domain 2 (SRAM) before RDRAM->Cart DMA timing probes.
    Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
    Pi::set_dram_address(PI_BACKUP_PHYS);
    Pi::set_cart_address(PI_DOM2_CART_PHYS);
    Pi::set_write_length(512 - 1);
    let backup_ok = pi_wait_completed(2_000_000);
    if !backup_ok {
        if pi_recover_idle() {
            println!("PI_DMA_RDRAM_TO_CART_PACING: backup_ok=0");
        }
        return;
    }

    for i in 0..128 {
        // SAFETY: PI_BUF_PHYS..+512 is owned scratch RDRAM (0x002D_0000..0x002D_FFFF); PI is idle.
        unsafe { uncached_u32_ptr(PI_BUF_PHYS, i).write_volatile(0xA500_0000 | (i as u32)) };
    }

    let measure_rd = |lat: u32, pwd: u32, pgs: u32, rls: u32| -> (bool, u32) {
        if !pi_recover_idle() {
            return (false, 0);
        }
        // SAFETY: PI_DOM2_* are valid KSEG1 PI MMIO registers; PI is idle before writing.
        unsafe {
            mmio_wr(PI_DOM2_LAT, lat);
            mmio_wr(PI_DOM2_PWD, pwd);
            mmio_wr(PI_DOM2_PGS, pgs);
            mmio_wr(PI_DOM2_RLS, rls);
        }
        Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
        Pi::set_dram_address(PI_BUF_PHYS);
        Pi::set_cart_address(PI_DOM2_CART_PHYS);
        let t0 = c0_count();
        Pi::set_read_length(512 - 1);
        let ok = pi_wait_completed(4_000_000);
        let dt = c0_count().wrapping_sub(t0);
        (ok, dt)
    };

    let (fast_ok, fast_dt) = measure_rd(0x05, 0x0C, 0x0D, 0x02);
    let (slow_ok, slow_dt) = if fast_ok {
        measure_rd(0xFF, 0x40, 0x02, 0x03)
    } else {
        (false, 0)
    };
    let end_dram = Pi::dram_address();
    let end_cart = Pi::cart_address();

    let idle_restore = pi_recover_idle();
    let restore_ok = if idle_restore {
        // SAFETY: PI is confirmed idle; restore original Domain 2 timing registers.
        unsafe {
            mmio_wr(PI_DOM2_LAT, orig_lat);
            mmio_wr(PI_DOM2_PWD, orig_pwd);
            mmio_wr(PI_DOM2_PGS, orig_pgs);
            mmio_wr(PI_DOM2_RLS, orig_rls);
        }
        Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
        Pi::set_dram_address(PI_BACKUP_PHYS);
        Pi::set_cart_address(PI_DOM2_CART_PHYS);
        Pi::set_read_length(512 - 1);
        pi_wait_completed(2_000_000)
    } else {
        false
    };

    if pi_recover_idle() {
        println!(
            "PI_DMA_RDRAM_TO_CART_PACING: fast_ok={} fast_dt={} slow_ok={} slow_dt={} end_dram={:#010x} end_cart={:#010x} restore_ok={}",
            fast_ok as u32, fast_dt, slow_ok as u32, slow_dt, end_dram, end_cart, restore_ok as u32
        );
    }
}

fn test_pi_dma_open_bus() {
    if !pi_recover_idle() {
        return;
    }

    // Prime PI's internal SDRAM address with a 4-byte ROM DMA (0x1000_0000 -> 0x8037_1240),
    // leaving the last halfword at +2 (0x1240, non-zero) so unfixed PI.vhd's open-bus DMA
    // repeats that stale halfword ((h << 16) | h = 0x1240_1240) across every beat.
    Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
    Pi::set_dram_address(PI_BUF_PHYS);
    Pi::set_cart_address(0x1000_0000);
    Pi::set_write_length(4 - 1);
    let prime_ok = pi_wait_completed(2_000_000);
    if !prime_ok {
        if pi_recover_idle() {
            println!("PI_DMA_OPEN_BUS: prime_ok=0");
        }
        return;
    }
    // SAFETY: PI_BUF_PHYS is owned 4-byte-aligned scratch RDRAM; prime DMA completed.
    let prime_w0 = unsafe { uncached_u32_ptr(PI_BUF_PHYS, 0).read_volatile() };
    let prime_last_h = prime_w0 & 0xFFFF;
    let expected_stale_w = (prime_last_h << 16) | prime_last_h;

    for i in 0..16 {
        // SAFETY: PI_BUF_PHYS..+64 is owned scratch RDRAM; PI is idle.
        unsafe { uncached_u32_ptr(PI_BUF_PHYS, i).write_volatile(0xA5A5_A5A5) };
    }
    // SAFETY: PI_OPEN_BUS_CPU_ADDR (0xB800_0000) is an aligned uncached KSEG1 Cart Domain 1
    // open-bus probe address well above ROM and below SC64 registers (0x1FFF_0000).
    let direct_w0 = unsafe { mmio_rd(PI_OPEN_BUS_CPU_ADDR) };

    if !pi_recover_idle() {
        return;
    }
    Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
    Pi::set_dram_address(PI_BUF_PHYS);
    Pi::set_cart_address(PI_OPEN_BUS_CART_PHYS);
    Pi::set_write_length(64 - 1);
    let ok = pi_wait_completed(2_000_000);

    let mut bytes = [0u8; 64];
    for (i, b) in bytes.iter_mut().enumerate() {
        // SAFETY: PI_BUF_PHYS..+64 is owned scratch RDRAM; PI DMA completed or was reset.
        *b = unsafe { uncached_u8_ptr(PI_BUF_PHYS, i).read_volatile() };
    }
    // SAFETY: PI_BUF_PHYS..+16 is owned 4-byte-aligned scratch RDRAM; PI is idle.
    let (w0, w1, w2, w3) = unsafe {
        (
            uncached_u32_ptr(PI_BUF_PHYS, 0).read_volatile(),
            uncached_u32_ptr(PI_BUF_PHYS, 1).read_volatile(),
            uncached_u32_ptr(PI_BUF_PHYS, 2).read_volatile(),
            uncached_u32_ptr(PI_BUF_PHYS, 3).read_volatile(),
        )
    };
    let matched_stale = (ok && prime_last_h != 0 && w0 == expected_stale_w) as u32;

    if pi_recover_idle() {
        println!(
            "PI_DMA_OPEN_BUS: ok={} direct_w0={:#010x} w0={:#010x} w1={:#010x} w2={:#010x} w3={:#010x} crc={:#010x} matched_stale={}",
            ok as u32,
            direct_w0,
            w0,
            w1,
            w2,
            w3,
            crc32(&bytes),
            matched_stale
        );
    }
}

fn flash_write_cmd(cmd: u32) -> bool {
    if !pi_wait_completed(2_000_000) {
        return false;
    }
    // SAFETY: PI_FLASH_CMD (0xA801_0000) is an aligned KSEG1 Domain 2 address; PI is idle.
    unsafe { mmio_wr(PI_FLASH_CMD, cmd) };
    pi_wait_completed(2_000_000)
}

fn flash_read_status() -> (u32, u32) {
    // SAFETY: PI_FLASH_STATUS (0xA800_0000/+4) are aligned KSEG1 Domain 2 addresses; PI is idle.
    unsafe { (mmio_rd(PI_FLASH_STATUS), mmio_rd(PI_FLASH_STATUS + 4)) }
}

fn flash_poll_busy(busy_mask: u32, timeout_ticks: u32) -> (bool, u32) {
    let start = c0_count();
    let mut hi = flash_read_status().0;
    while (hi & busy_mask) != 0 {
        if c0_count().wrapping_sub(start) >= timeout_ticks {
            return (false, hi);
        }
        spin_ticks(1_000);
        hi = flash_read_status().0;
    }
    (true, hi)
}

fn flash_erase_sector(page: u32) -> bool {
    if !flash_write_cmd(0x4B00_0000 | (page & 0x3FF))
        || !flash_write_cmd(0x7800_0000)
        || !flash_write_cmd(0xD200_0000)
    {
        return false;
    }
    flash_poll_busy(0x02, 50_000_000).0
}

fn flash_program_page(page: u32, pattern: u32) -> bool {
    for i in 0..32 {
        // SAFETY: PI_BUF_PHYS..+128 is owned scratch RDRAM; PI is idle.
        unsafe { uncached_u32_ptr(PI_BUF_PHYS, i).write_volatile(pattern) };
    }
    if !flash_write_cmd(0xB400_0000) {
        return false;
    }
    Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
    Pi::set_dram_address(PI_BUF_PHYS);
    Pi::set_cart_address(PI_DOM2_CART_PHYS);
    Pi::set_read_length(128 - 1);
    if !pi_wait_completed(2_000_000) {
        return false;
    }
    if !flash_write_cmd(0xA500_0000 | (page & 0x3FF)) || !flash_write_cmd(0xD200_0000) {
        return false;
    }
    // Poll FlashRAM write-busy (bit 0); SC64 takes >= 3 ms per page.
    flash_poll_busy(0x01, 3_000_000).0
}

fn test_pi_flashram_cmd_3c() {
    if !pi_recover_idle() {
        return;
    }

    // Save word at 0xA801_0000 so SRAM configurations are restored if FlashRAM is absent.
    // SAFETY: PI_FLASH_CMD (0xA801_0000) is an aligned KSEG1 Domain 2 address; PI is idle.
    let orig_cmd_word = unsafe { mmio_rd(PI_FLASH_CMD) };

    if !flash_write_cmd(0xE100_0000) {
        if pi_recover_idle() {
            println!("PI_FLASHRAM_CMD_3C: present=0 ok=0");
        }
        return;
    }
    let (e1_hi, e1_lo) = flash_read_status();

    // Recognize FlashRAM only on exact 0xE1 status word (0x1111_8001) + known device ID
    // (MX29L1100/N64_R2 0x00C2_001D, Macronix variants 0x00C2_001E/0000/0001, SC64 0x0032_00F1).
    // Note: n64_r2_hwtest is a standalone non-interactive diagnostic ROM; when a FlashRAM
    // device is configured, this test intentionally erases the 128 KiB FlashRAM save to verify
    // 0x3C chip erase. SRAM and open-bus configurations are restored untouched.
    let is_flashram = e1_hi == 0x1111_8001
        && matches!(
            e1_lo,
            0x00C2_001D | 0x00C2_001E | 0x00C2_0000 | 0x00C2_0001 | 0x0032_00F1
        );
    if !is_flashram {
        let _ = flash_write_cmd(orig_cmd_word);
        if pi_recover_idle() {
            println!(
                "PI_FLASHRAM_CMD_3C: present=0 e1_hi={:#010x} e1_lo={:#010x}",
                e1_hi, e1_lo
            );
        }
        return;
    }

    // Erase target sectors first, then program marker into page 0x80 (sector 1, byte-addressed
    // offset 0x4000 for PI.vhd / SC64 / 0x00C2_001D) and page 0x100 (sector 2, halfword-addressed
    // offset 0x4000 for older Macronix 0x00C2_0000/0001/001E). Both are outside sector 0.
    let marker = 0x5A5A_A5A5u32;
    let prog_ok = flash_erase_sector(0x80)
        && flash_erase_sector(0x100)
        && flash_program_page(0x80, marker)
        && flash_program_page(0x100, marker);

    let read_marker_word = || -> (bool, u32) {
        if !flash_write_cmd(0xF000_0000) {
            return (false, 0);
        }
        // SAFETY: PI_BUF_PHYS is owned scratch RDRAM; PI is idle.
        unsafe { uncached_u32_ptr(PI_BUF_PHYS, 0).write_volatile(0xDEAD_BEEF) };
        Pi::set_status(PiStatusWrite::DEFAULT.with_clear_interrupt(true));
        Pi::set_dram_address(PI_BUF_PHYS);
        Pi::set_cart_address(PI_DOM2_CART_PHYS + 0x4000);
        Pi::set_write_length(128 - 1);
        let ok = pi_wait_completed(2_000_000);
        // SAFETY: PI_BUF_PHYS is owned scratch RDRAM; PI is idle.
        let w0 = unsafe { uncached_u32_ptr(PI_BUF_PHYS, 0).read_volatile() };
        (ok, w0)
    };

    let (pre_ok, pre_w0) = if prog_ok {
        read_marker_word()
    } else {
        (false, 0)
    };

    let (c3c_hi, erase_ok, exec_hi, post_ok, post_w0) = if prog_ok && pre_ok && pre_w0 == marker {
        // Select sector 0 offset, then issue full chip-erase sequence: 0x3C -> 0x78 -> 0xD2.
        let cmd_ok = flash_write_cmd(0x4B00_0000) && flash_write_cmd(0x3C00_0000);
        let c3c_hi = if cmd_ok {
            flash_read_status().0
        } else {
            0xFFFF_FFFF
        };
        let exec_cmd_ok = cmd_ok && flash_write_cmd(0x7800_0000) && flash_write_cmd(0xD200_0000);
        // Poll erase-busy bit 1 for up to ~1.06 s (SC64 holds erase busy for ~200 ms).
        let (erase_ok, exec_hi) = if exec_cmd_ok {
            flash_poll_busy(0x02, 50_000_000)
        } else {
            (false, c3c_hi)
        };
        let (post_ok, post_w0) = if erase_ok {
            read_marker_word()
        } else {
            (false, 0)
        };
        (c3c_hi, erase_ok, exec_hi, post_ok, post_w0)
    } else {
        (0, false, 0, false, 0)
    };

    let erased = (prog_ok
        && pre_ok
        && erase_ok
        && post_ok
        && pre_w0 == marker
        && post_w0 == 0xFFFF_FFFF) as u32;

    if pi_recover_idle() {
        println!(
            "PI_FLASHRAM_CMD_3C: present=1 prog_ok={} pre_ok={} erase_ok={} post_ok={} e1_hi={:#010x} e1_lo={:#010x} c3c_hi={:#010x} exec_hi={:#010x} pre_w0={:#010x} post_w0={:#010x} erased={}",
            prog_ok as u32, pre_ok as u32, erase_ok as u32, post_ok as u32,
            e1_hi, e1_lo, c3c_hi, exec_hi, pre_w0, post_w0, erased
        );
    }
}
