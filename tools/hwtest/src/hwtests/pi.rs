use crate::hwtests::{c0_count, crc32, mmio_rd, mmio_wr};
use crate::memory_map::MemoryMap;
use crate::pi::{Pi, PiStatusWrite};
use crate::println;

const PI_DOM1_LAT: u32 = 0xA460_0014;
const PI_DOM1_PWD: u32 = 0xA460_0018;
const PI_DOM1_PGS: u32 = 0xA460_001C;
const PI_DOM1_RLS: u32 = 0xA460_0020;

// Scratch RDRAM area at 0x002D_0000 (64 KiB, below 3 MiB log, above 2.5 MiB heap)
const PI_BUF_PHYS: u32 = 0x002D_0000;

fn pi_wait_all() {
    while Pi::status().dma_busy() || Pi::status().io_busy() {}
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
}
