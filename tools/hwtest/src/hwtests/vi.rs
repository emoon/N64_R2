use core::arch::asm;

use crate::hwtests::{c0_count, crc32, mi_intr, mmio_rd, mmio_wr, spin_ticks};
use crate::memory_map::MemoryMap;
use crate::mi;
use crate::println;

const VI_STATUS: u32 = 0xA440_0000;
const VI_ORIGIN: u32 = 0xA440_0004;
const VI_WIDTH: u32 = 0xA440_0008;
const VI_V_INTR: u32 = 0xA440_000C;
const VI_CURRENT: u32 = 0xA440_0010;
const VI_V_SYNC: u32 = 0xA440_0018;
const VI_H_VIDEO: u32 = 0xA440_0024;
const VI_V_VIDEO: u32 = 0xA440_0028;
const VI_TEST_ADDR: u32 = 0xA440_0038;

const VI_STATUS_SERRATE: u32 = 1 << 6;
const MI_INTR_VI: u32 = 1 << 3;

const MI_MODE_ADDR: u32 = 0xA430_0000;
const MI_VERSION_MIRROR: u32 = 0xA430_0014;
const MI_MODE_CLR_REPEAT: u32 = 1 << 7;
const MI_MODE_SET_REPEAT: u32 = 1 << 8;
const MI_MODE_CLR_EBUS: u32 = 1 << 9;
const MI_MODE_SET_EBUS: u32 = 1 << 10;
const MI_MODE_CLR_UPPER: u32 = 1 << 12;
const MI_MODE_SET_UPPER: u32 = 1 << 13;

const RDRAM_REGS_BASE: u32 = 0xA3F0_0000;
const RDRAM_REGS_BCAST: u32 = 0xA3F8_0000;
const RDRAM_REG_TYPE: u32 = 0x00;
const RDRAM_REG_MODE: u32 = 0x0C;
const RDRAM_REG_REF_ROW: u32 = 0x14;

// Dedicated 64 KiB scratch region (0x002B_0000..0x002B_FFFF), strictly under 4 MiB and disjoint
// from cpu_fpu_cache (0x28_0000..0x28_CFFF), rsp_rdp (0x2A_0000..0x2A_FFFF), ai (0x2C_0000..0x2C_3FFF),
// pi (0x2D_0000..0x2D_FFFF), si_pif/others (0x2E_0000..0x2F_FFFF), and N6LG (0x30_0000..0x38_0000).
// VI_LINEFETCH_SCRATCH_PHYS leaves 4 KiB headroom before it for VI linefetch prefetch.
const MI_REPEAT_SCRATCH_PHYS: usize = 0x002B_0000;
const VI_LINEFETCH_SCRATCH_PHYS: u32 = 0x002B_1000;

// Unmapped RCP bus gap (0x0490_0000..0x04FF_FFFF in rtl/memorymux.vhd and real N64).
const UNMAPPED_BUS_ADDR: u32 = 0xA490_0000;

fn wait_vi_irq(timeout_ticks: u32) -> (bool, u32, u32) {
    unsafe { mmio_wr(VI_CURRENT, 0) }; // clear VI IRQ
    let start = c0_count();
    loop {
        if (mi_intr() & MI_INTR_VI) != 0 {
            let elapsed = c0_count().wrapping_sub(start);
            let cur = unsafe { mmio_rd(VI_CURRENT) };
            unsafe { mmio_wr(VI_CURRENT, 0) };
            return (true, elapsed, cur);
        }
        let elapsed = c0_count().wrapping_sub(start);
        if elapsed >= timeout_ticks {
            let cur = unsafe { mmio_rd(VI_CURRENT) };
            return (false, elapsed, cur);
        }
    }
}

pub fn run() {
    println!("--- VI ---");
    let orig_v_intr = unsafe { mmio_rd(VI_V_INTR) };
    let orig_status = unsafe { mmio_rd(VI_STATUS) };
    let v_sync = unsafe { mmio_rd(VI_V_SYNC) };

    // 1. Even VI_V_INTR = 100 (control)
    unsafe { mmio_wr(VI_V_INTR, 100) };
    let (even_hit, even_t, even_cur) = wait_vi_irq(2_500_000); // ~53ms at 46.875 MHz
    println!(
        "VI_EVEN_V_INTR(100): hit={} cur={} dt={}",
        even_hit as u32, even_cur, even_t
    );

    // 2. Odd VI_V_INTR = 101 (Audit 1.4 #3: N64_R2 masks bit 0 so odd never fires)
    unsafe { mmio_wr(VI_V_INTR, 101) };
    let (odd_hit, odd_t, odd_cur) = wait_vi_irq(2_500_000);
    println!(
        "VI_ODD_V_INTR(101): hit={} cur={} dt={}",
        odd_hit as u32, odd_cur, odd_t
    );

    // 3. Measure exact frame period between two VI_V_INTR=2 hits
    unsafe { mmio_wr(VI_V_INTR, 2) };
    let (h1, _, _) = wait_vi_irq(2_500_000);
    let (h2, frame_ticks, cur2) = wait_vi_irq(2_500_000);
    println!(
        "VI_FRAME_PERIOD: vsync={:#x} hit1={} hit2={} ticks={} cur={}",
        v_sync, h1 as u32, h2 as u32, frame_ticks, cur2
    );

    // 4. VI_TYPE=00 (video disabled): does VI_CURRENT freeze at 0 or keep advancing?
    unsafe { mmio_wr(VI_STATUS, orig_status & !0x3) };
    spin_ticks(50_000); // ~1ms settle
    let mut cur_min = u32::MAX;
    let mut cur_max = 0u32;
    let mut nonzero = 0u32;
    let start = c0_count();
    while c0_count().wrapping_sub(start) < 250_000 {
        let c = unsafe { mmio_rd(VI_CURRENT) };
        if c < cur_min {
            cur_min = c;
        }
        if c > cur_max {
            cur_max = c;
        }
        if c != 0 {
            nonzero += 1;
        }
    }
    unsafe {
        mmio_wr(VI_STATUS, orig_status);
        mmio_wr(VI_V_INTR, orig_v_intr);
        mmio_wr(VI_CURRENT, 0);
    }
    println!(
        "VI_TYPE0_CURRENT: min={} max={} nonzero_samples={}",
        cur_min, cur_max, nonzero
    );

    run_vi_v2_tests(orig_status, orig_v_intr, v_sync);
    run_mi_v2_tests();
    run_rdram_regs_v2_tests();
}

/// Toggles a sensitive MI_MODE flag (EBUS or UPPER), reads MI_MODE, and clears the flag in one
/// `.balign 32`-aligned, register-only 16-byte sequence so no I-cache refill or stack traffic can
/// occur while the flag is active on real N64 hardware.
#[inline(never)]
fn mi_mode_toggle_read(set_val: u32, clr_val: u32) -> u32 {
    let mi_addr = MemoryMap::addr32_to_usize(MI_MODE_ADDR);
    let rb: u32;
    // SAFETY: MI_MODE_ADDR is a valid uncached KSEG1 MMIO register; .balign 32 keeps all 4
    // instructions (16 bytes) inside a single 32-byte VR4300 I-cache line and options(nostack)
    // avoids stack/D-cache traffic while EBUS/UPPER is enabled.
    unsafe {
        asm!(
            ".set noat",
            ".set noreorder",
            ".balign 32",
            "sw {set_val}, 0({mi})",
            "lw {rb}, 0({mi})",
            "sw {clr_val}, 0({mi})",
            "nop",
            ".set reorder",
            ".set at",
            mi = in(reg) mi_addr,
            set_val = in(reg) set_val,
            clr_val = in(reg) clr_val,
            rb = out(reg) rb,
            options(nostack),
        );
    }
    rb
}

/// Reads an odd-indexed RDRAM register (e.g. MODE 0x0C, REF_ROW 0x14) with MI_MODE.UPPER bracketed
/// inside one `.balign 32`-aligned, register-only 16-byte sequence as required on real N64 silicon.
#[inline(never)]
fn rdram_reg_rd_upper(reg_addr: u32) -> u32 {
    let mi_addr = MemoryMap::addr32_to_usize(MI_MODE_ADDR);
    let r_addr = MemoryMap::addr32_to_usize(reg_addr);
    let val: u32;
    // SAFETY: MI_MODE_ADDR and reg_addr (0xA3F0_xxxx) are valid uncached KSEG1 MMIO addresses;
    // .balign 32 keeps all 4 instructions (16 bytes) in one 32-byte I-cache line with no stack use.
    unsafe {
        asm!(
            ".set noat",
            ".set noreorder",
            ".balign 32",
            "sw {set_u}, 0({mi})",
            "lw {val}, 0({reg})",
            "sw {clr_u}, 0({mi})",
            "nop",
            ".set reorder",
            ".set at",
            mi = in(reg) mi_addr,
            reg = in(reg) r_addr,
            set_u = in(reg) MI_MODE_SET_UPPER,
            clr_u = in(reg) MI_MODE_CLR_UPPER,
            val = out(reg) val,
            options(nostack),
        );
    }
    val
}

/// Arms MI Repeat Mode, reads MI_MODE, issues one uncached 32-bit store to `dst`, reads MI_MODE,
/// and defensively clears Repeat Mode inside a single `.balign 32` 20-byte I-cache line.
///
/// # Safety
/// `dst` must be a 4-byte-aligned uncached KSEG1 address inside an owned RDRAM scratch buffer with
/// room for the repeat length encoded in `set_val` (`(set_val & 0x7F) + 1` bytes).
#[inline(never)]
unsafe fn mi_repeat_store_sw(dst: usize, val: u32, set_val: u32) -> (u32, u32) {
    let mi_addr = MemoryMap::addr32_to_usize(MI_MODE_ADDR);
    let rb_pre: u32;
    let rb_post: u32;
    // SAFETY: Caller guarantees `dst` is a 4-byte-aligned uncached KSEG1 address inside the owned
    // MI_REPEAT_SCRATCH_PHYS window with room for the repeat length. All 5 instructions (20 bytes)
    // sit in one 32-byte I-cache line with no stack spills or RDRAM reads while Repeat is armed.
    unsafe {
        asm!(
            ".set noat",
            ".set noreorder",
            ".balign 32",
            "sw {set_val}, 0({mi})",
            "lw {rb_pre}, 0({mi})",
            "sw {val}, 0({dst})",
            "lw {rb_post}, 0({mi})",
            "sw {clr_val}, 0({mi})",
            ".set reorder",
            ".set at",
            mi = in(reg) mi_addr,
            dst = in(reg) dst,
            val = in(reg) val,
            set_val = in(reg) set_val,
            clr_val = in(reg) MI_MODE_CLR_REPEAT,
            rb_pre = out(reg) rb_pre,
            rb_post = out(reg) rb_post,
            options(nostack),
        );
    }
    (rb_pre, rb_post)
}

/// Arms MI Repeat Mode, reads MI_MODE, issues one uncached 16-bit store to `dst`, reads MI_MODE,
/// and defensively clears Repeat Mode inside a single `.balign 32` 20-byte I-cache line.
///
/// # Safety
/// `dst` must be a 2-byte-aligned uncached KSEG1 address inside an owned RDRAM scratch buffer with
/// room for the repeat length encoded in `set_val` (`(set_val & 0x7F) + 1` bytes).
#[inline(never)]
unsafe fn mi_repeat_store_sh(dst: usize, val: u16, set_val: u32) -> (u32, u32) {
    let mi_addr = MemoryMap::addr32_to_usize(MI_MODE_ADDR);
    let rb_pre: u32;
    let rb_post: u32;
    // SAFETY: Caller guarantees `dst` is a 2-byte-aligned uncached KSEG1 address inside the owned
    // MI_REPEAT_SCRATCH_PHYS window with room for the repeat length. Single 32-byte I-cache line.
    unsafe {
        asm!(
            ".set noat",
            ".set noreorder",
            ".balign 32",
            "sw {set_val}, 0({mi})",
            "lw {rb_pre}, 0({mi})",
            "sh {val}, 0({dst})",
            "lw {rb_post}, 0({mi})",
            "sw {clr_val}, 0({mi})",
            ".set reorder",
            ".set at",
            mi = in(reg) mi_addr,
            dst = in(reg) dst,
            val = in(reg) val as u32,
            set_val = in(reg) set_val,
            clr_val = in(reg) MI_MODE_CLR_REPEAT,
            rb_pre = out(reg) rb_pre,
            rb_post = out(reg) rb_post,
            options(nostack),
        );
    }
    (rb_pre, rb_post)
}

/// Arms MI Repeat Mode, reads MI_MODE, issues one uncached 8-bit store to `dst`, reads MI_MODE,
/// and defensively clears Repeat Mode inside a single `.balign 32` 20-byte I-cache line.
///
/// # Safety
/// `dst` must be an uncached KSEG1 address inside an owned RDRAM scratch buffer with room for the
/// repeat length encoded in `set_val` (`(set_val & 0x7F) + 1` bytes).
#[inline(never)]
unsafe fn mi_repeat_store_sb(dst: usize, val: u8, set_val: u32) -> (u32, u32) {
    let mi_addr = MemoryMap::addr32_to_usize(MI_MODE_ADDR);
    let rb_pre: u32;
    let rb_post: u32;
    // SAFETY: Caller guarantees `dst` is an uncached KSEG1 address inside the owned
    // MI_REPEAT_SCRATCH_PHYS window with room for the repeat length. Single 32-byte I-cache line.
    unsafe {
        asm!(
            ".set noat",
            ".set noreorder",
            ".balign 32",
            "sw {set_val}, 0({mi})",
            "lw {rb_pre}, 0({mi})",
            "sb {val}, 0({dst})",
            "lw {rb_post}, 0({mi})",
            "sw {clr_val}, 0({mi})",
            ".set reorder",
            ".set at",
            mi = in(reg) mi_addr,
            dst = in(reg) dst,
            val = in(reg) val as u32,
            set_val = in(reg) set_val,
            clr_val = in(reg) MI_MODE_CLR_REPEAT,
            rb_pre = out(reg) rb_pre,
            rb_post = out(reg) rb_post,
            options(nostack),
        );
    }
    (rb_pre, rb_post)
}

fn probe_vi_current(label: &str, status: u32, v_sync: u32) {
    // SAFETY: Writing VI_STATUS / VI_V_INTR configures active VI mode; caller restores registers.
    unsafe {
        mmio_wr(VI_STATUS, status);
        mmio_wr(VI_V_INTR, 2);
    }
    // Wait two VI IRQs so a full field boundary has passed after the VI_STATUS write and the
    // 2-wrap sampling window starts at a deterministic phase with settled field-bit state.
    let _ = wait_vi_irq(2_500_000);
    let _ = wait_vi_irq(2_500_000);

    let half_vsync = v_sync >> 1;
    let quarter_vsync = v_sync >> 2;
    let mut min = u32::MAX;
    let mut max = 0u32;
    let mut wraps = 0u32;
    let mut non_mono = 0u32;
    let mut gt_vsync = 0u32;
    let mut lsb0 = false;
    let mut lsb1 = false;

    // SAFETY: VI_CURRENT is a valid uncached KSEG1 MMIO register.
    let mut prev = unsafe { mmio_rd(VI_CURRENT) };
    let start = c0_count();
    while wraps < 2 && c0_count().wrapping_sub(start) < 6_000_000 {
        // SAFETY: VI_CURRENT is a valid uncached KSEG1 MMIO register.
        let cur = unsafe { mmio_rd(VI_CURRENT) };
        if cur < min {
            min = cur;
        }
        if cur > max {
            max = cur;
        }
        if cur > v_sync {
            gt_vsync += 1;
        }
        if (cur & 1) == 0 {
            lsb0 = true;
        } else {
            lsb1 = true;
        }
        if cur < prev {
            if prev > half_vsync && cur < quarter_vsync {
                wraps += 1;
            } else {
                non_mono += 1;
            }
        }
        prev = cur;
    }

    println!(
        "{}: min={} max={} wraps={} non_mono={} gt_vsync={} lsb0_nz={} lsb1_nz={}",
        label, min, max, wraps, non_mono, gt_vsync, lsb0 as u32, lsb1 as u32
    );
}

fn probe_linefetch_frame(origin: u32, width: u32, h_video: u32, v_video: u32) -> bool {
    // SAFETY: Caller passes an owned scratch RDRAM origin (with prefetch room) and restores all VI
    // registers immediately after the linefetch probes complete.
    unsafe {
        mmio_wr(VI_ORIGIN, origin);
        mmio_wr(VI_WIDTH, width);
        mmio_wr(VI_H_VIDEO, h_video);
        mmio_wr(VI_V_VIDEO, v_video);
        mmio_wr(VI_V_INTR, 100);
    }
    let (h1, _, _) = wait_vi_irq(2_500_000);
    if !h1 {
        return false;
    }
    let (h2, _, _) = wait_vi_irq(2_500_000);
    h2
}

fn run_vi_v2_tests(orig_status: u32, orig_v_intr: u32, v_sync: u32) {
    // SAFETY: All VI register addresses are valid uncached KSEG1 MMIO registers.
    let (orig_origin, orig_width, orig_h_video, orig_v_video, orig_test_addr) = unsafe {
        (
            mmio_rd(VI_ORIGIN),
            mmio_rd(VI_WIDTH),
            mmio_rd(VI_H_VIDEO),
            mmio_rd(VI_V_VIDEO),
            mmio_rd(VI_TEST_ADDR),
        )
    };

    // 1. VI register address mirroring (+0x40) — read-only
    // SAFETY: 0xA440_0040..0xA440_0048 lie inside the VI MMIO aperture (0x0440_0000..0x044F_FFFF).
    let (m0, m4, m8) = unsafe {
        (
            mmio_rd(VI_STATUS + 0x40),
            mmio_rd(VI_ORIGIN + 0x40),
            mmio_rd(VI_WIDTH + 0x40),
        )
    };
    println!(
        "VI_REG_MIRROR: status_eq={} origin_eq={} width_eq={} m0={:#010x} m4={:#010x} m8={:#010x}",
        (m0 == orig_status) as u32,
        (m4 == orig_origin) as u32,
        (m8 == orig_width) as u32,
        m0,
        m4,
        m8
    );

    // 2. VI register write/readback bitmasks (with VI disabled briefly to avoid scanning dummy origin)
    // SAFETY: Valid VI MMIO registers; VI_STATUS.TYPE=0 prevents scanout during mask probe and all
    // modified registers are restored immediately below.
    let (rb_origin, rb_width, rb_vintr, rb_taddr) = unsafe {
        mmio_wr(VI_STATUS, orig_status & !0x3);
        mmio_wr(VI_ORIGIN, 0xFF00_0000 | VI_LINEFETCH_SCRATCH_PHYS);
        mmio_wr(VI_WIDTH, 0xFFFF_FFFF);
        mmio_wr(VI_V_INTR, 0xFFFF_FFFF);
        mmio_wr(VI_TEST_ADDR, 0xFFFF_FFFF);
        let res = (
            mmio_rd(VI_ORIGIN),
            mmio_rd(VI_WIDTH),
            mmio_rd(VI_V_INTR),
            mmio_rd(VI_TEST_ADDR),
        );
        mmio_wr(VI_ORIGIN, orig_origin);
        mmio_wr(VI_WIDTH, orig_width);
        mmio_wr(VI_V_INTR, orig_v_intr);
        mmio_wr(VI_TEST_ADDR, orig_test_addr);
        mmio_wr(VI_STATUS, orig_status);
        mmio_wr(VI_CURRENT, 0);
        res
    };
    println!(
        "VI_REG_MASKS: origin_hi={:#010x} width={:#x} vintr={:#x} test_addr={:#x}",
        rb_origin & !0x00FF_FFFF,
        rb_width,
        rb_vintr,
        rb_taddr
    );

    // 3. VI_CURRENT monotonicity (CDC glitch check) and SERRATE field-bit toggling over 2 full wraps
    probe_vi_current("VI_CURRENT_SERRATE1", orig_status | VI_STATUS_SERRATE, v_sync);
    probe_vi_current("VI_CURRENT_SERRATE0", orig_status & !VI_STATUS_SERRATE, v_sync);

    // 4. VI_V_INTR boundary values (non-interlaced: 0, last even line <= VI_V_SYNC, > VI_V_SYNC;
    //    interlaced SERRATE=1: VI_V_INTR=0 special case in rtl/VI.vhd:230)
    let vend_target = v_sync & !1;
    let voob_target = (v_sync + 4) & 0x3FF;
    // SAFETY: Valid VI MMIO registers; restored at end of run_vi_v2_tests.
    unsafe {
        mmio_wr(VI_STATUS, orig_status & !VI_STATUS_SERRATE);
        mmio_wr(VI_V_INTR, 0);
    }
    let (v0_hit, _, v0_cur) = wait_vi_irq(2_500_000);
    // SAFETY: Valid VI MMIO register.
    unsafe { mmio_wr(VI_V_INTR, vend_target) };
    let (vend_hit, _, vend_cur) = wait_vi_irq(2_500_000);
    // SAFETY: Valid VI MMIO register.
    unsafe { mmio_wr(VI_V_INTR, voob_target) };
    let (voob_hit, _, _) = wait_vi_irq(1_500_000);
    // SAFETY: Valid VI MMIO registers; exercises SERRATE=1 + VI_V_INTR=0 edge case.
    unsafe {
        mmio_wr(VI_STATUS, orig_status | VI_STATUS_SERRATE);
        mmio_wr(VI_V_INTR, 0);
    }
    let (v0_s1_hit, _, v0_s1_cur) = wait_vi_irq(2_500_000);
    println!(
        "VI_V_INTR_BOUNDARY: v0_hit={} v0_cur={} vend_hit={} vend_cur={} voob_hit={} v0_s1_hit={} v0_s1_cur={}",
        v0_hit as u32,
        v0_cur,
        vend_hit as u32,
        vend_cur,
        voob_hit as u32,
        v0_s1_hit as u32,
        v0_s1_cur
    );

    // 5. VI_linefetch boundary liveness checks:
    //    VI_linefetch pixel output is not CPU-readable, so these probes verify CPU-observable VI
    //    frame/IRQ progress without wedging across origin[4:1] < 2 (addr9_offset underflow in
    //    VI_linefetch.vhd:217-219, with 4 KiB prefetch room before VI_LINEFETCH_SCRATCH_PHYS),
    //    width=0, and empty H/V_VIDEO windows.
    // SAFETY: Valid VI MMIO register; all VI registers are restored immediately after.
    unsafe { mmio_wr(VI_STATUS, (orig_status & !(0x3 | VI_STATUS_SERRATE)) | 0x2) };
    let o0_hit = probe_linefetch_frame(VI_LINEFETCH_SCRATCH_PHYS, 32, orig_h_video, orig_v_video);
    let o2_hit =
        probe_linefetch_frame(VI_LINEFETCH_SCRATCH_PHYS + 2, 32, orig_h_video, orig_v_video);
    let o4_hit =
        probe_linefetch_frame(VI_LINEFETCH_SCRATCH_PHYS + 4, 32, orig_h_video, orig_v_video);
    let w0_hit = probe_linefetch_frame(VI_LINEFETCH_SCRATCH_PHYS, 0, orig_h_video, orig_v_video);
    let hv0_hit = probe_linefetch_frame(VI_LINEFETCH_SCRATCH_PHYS, 32, 0, 0);

    // SAFETY: Restore all saved VI registers and clear any pending VI interrupt.
    unsafe {
        mmio_wr(VI_ORIGIN, orig_origin);
        mmio_wr(VI_WIDTH, orig_width);
        mmio_wr(VI_H_VIDEO, orig_h_video);
        mmio_wr(VI_V_VIDEO, orig_v_video);
        mmio_wr(VI_V_INTR, orig_v_intr);
        mmio_wr(VI_STATUS, orig_status);
        mmio_wr(VI_CURRENT, 0);
    }
    println!(
        "VI_LINEFETCH_BOUNDARY: o0_hit={} o2_hit={} o4_hit={} w0_hit={} hv0_hit={}",
        o0_hit as u32, o2_hit as u32, o4_hit as u32, w0_hit as u32, hv0_hit as u32
    );
}

#[derive(Copy, Clone)]
enum RepeatWriteOp {
    Sw(u32),
    Sh(u16),
    Sb(u8),
}

fn probe_mi_repeat(label: &str, byte_offset: usize, len: u32, op: RepeatWriteOp) {
    const WINDOW_BYTES: usize = 64;
    const SENTINEL_BYTE: u8 = 0xA5;
    const SENTINEL_WORD: u32 = 0xA5A5_A5A5;

    assert!((1..=128).contains(&len));
    assert!(byte_offset + (len as usize) <= WINDOW_BYTES);
    match op {
        RepeatWriteOp::Sw(_) => assert_eq!(byte_offset % 4, 0),
        RepeatWriteOp::Sh(_) => assert_eq!(byte_offset % 2, 0),
        RepeatWriteOp::Sb(_) => {}
    }

    for i in 0..(WINDOW_BYTES / 4) {
        let ptr = MemoryMap::physical_to_uncached_mut::<u32>(MI_REPEAT_SCRATCH_PHYS + i * 4);
        // SAFETY: Address is 4-byte aligned inside owned uncached scratch window (0x002B_0000..+64).
        unsafe { ptr.write_volatile(SENTINEL_WORD) };
    }

    let set_val = MI_MODE_SET_REPEAT | ((len - 1) & 0x7F);
    let target_uncached =
        MemoryMap::physical_to_uncached_mut::<u8>(MI_REPEAT_SCRATCH_PHYS + byte_offset) as usize;
    // SAFETY: Alignment and bounds within MI_REPEAT_SCRATCH_PHYS are asserted above.
    let (mode_pre, mode_post) = unsafe {
        match op {
            RepeatWriteOp::Sw(v) => mi_repeat_store_sw(target_uncached, v, set_val),
            RepeatWriteOp::Sh(v) => mi_repeat_store_sh(target_uncached, v, set_val),
            RepeatWriteOp::Sb(v) => mi_repeat_store_sb(target_uncached, v, set_val),
        }
    };
    let rep_pre = (mode_pre >> 7) & 1;
    let rep_post = (mode_post >> 7) & 1;

    let mut buf = [0u8; WINDOW_BYTES];
    let mut modified = 0u32;
    let mut first = WINDOW_BYTES;
    let mut last = WINDOW_BYTES;
    for (i, slot) in buf.iter_mut().enumerate() {
        let ptr = MemoryMap::physical_to_uncached_mut::<u8>(MI_REPEAT_SCRATCH_PHYS + i);
        // SAFETY: Address is inside owned uncached scratch window (0x002B_0000..+64).
        let b = unsafe { ptr.read_volatile() };
        *slot = b;
        if b != SENTINEL_BYTE {
            modified += 1;
            if first == WINDOW_BYTES {
                first = i;
            }
            last = i;
        }
    }

    println!(
        "{}: rep_pre={} rep_post={} mod={} first={} last={} crc={:#010x}",
        label,
        rep_pre,
        rep_post,
        modified,
        first,
        last,
        crc32(&buf)
    );
}

fn run_mi_v2_tests() {
    println!("--- MI ---");
    let mi_ver = mi::version();
    // SAFETY: MI_VERSION_MIRROR (0xA430_0014) is a read-only address inside the MI MMIO aperture.
    let mi_ver_m = unsafe { mmio_rd(MI_VERSION_MIRROR) };

    // Toggle EBUS and UPPER inside cache-line-aligned register-only asm so no RDRAM I/D-cache
    // refill can occur while either mode is active on real N64 hardware.
    let ebus_set = (mi_mode_toggle_read(MI_MODE_SET_EBUS, MI_MODE_CLR_EBUS) >> 8) & 1;
    let ebus_clr = (mi::mode() >> 8) & 1;

    let upper_set = (mi_mode_toggle_read(MI_MODE_SET_UPPER, MI_MODE_CLR_UPPER) >> 9) & 1;
    let upper_clr = (mi::mode() >> 9) & 1;

    println!(
        "MI_MODE_BITS: mirror_eq={} ver_m={:#010x} ebus_set={} ebus_clr={} upper_set={} upper_clr={}",
        (mi_ver_m == mi_ver) as u32,
        mi_ver_m,
        ebus_set,
        ebus_clr,
        upper_set,
        upper_clr
    );

    // MI Repeat Mode: aligned control (+0) vs unaligned trailing-byte drop cases (+4, +2, +1)
    probe_mi_repeat("MI_REPEAT_SW_OFF0_L16", 0, 16, RepeatWriteOp::Sw(0x1122_3344));
    probe_mi_repeat("MI_REPEAT_SW_OFF4_L16", 4, 16, RepeatWriteOp::Sw(0x1122_3344));
    probe_mi_repeat("MI_REPEAT_SW_OFF4_L8", 4, 8, RepeatWriteOp::Sw(0x1122_3344));
    probe_mi_repeat("MI_REPEAT_SH_OFF2_L12", 2, 12, RepeatWriteOp::Sh(0x5566));
    probe_mi_repeat("MI_REPEAT_SB_OFF1_L10", 1, 10, RepeatWriteOp::Sb(0x77));
}

fn run_rdram_regs_v2_tests() {
    println!("--- RDRAM_REGS ---");

    // 1. Read-only DEVICE_TYPE (even reg 0x00) probe across bank offsets for RAMSIZE masking
    // SAFETY: 0xA3F0_0000..0xA3F0_6000 are read-only RDRAM register addresses in KSEG1.
    let (t0, t400, t800, t1000, t2000, t4000, t6000) = unsafe {
        (
            mmio_rd(RDRAM_REGS_BASE + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x0400 + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x0800 + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x1000 + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x2000 + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x4000 + RDRAM_REG_TYPE),
            mmio_rd(RDRAM_REGS_BASE + 0x6000 + RDRAM_REG_TYPE),
        )
    };
    println!(
        "RDRAM_REGS_RAMSIZE: mem={} t0={:#010x} t400={:#010x} t800={:#010x} t1000={:#010x} t2000={:#010x} t4000={:#010x} t6000={:#010x}",
        MemoryMap::memory_size(),
        t0,
        t400,
        t800,
        t1000,
        t2000,
        t4000,
        t6000
    );

    // 2. Read-only MODE (odd reg 0x0C) probe across banks with MI_MODE.UPPER bracketed
    let m0 = rdram_reg_rd_upper(RDRAM_REGS_BASE + RDRAM_REG_MODE);
    let m2000 = rdram_reg_rd_upper(RDRAM_REGS_BASE + 0x2000 + RDRAM_REG_MODE);
    let m4000 = rdram_reg_rd_upper(RDRAM_REGS_BASE + 0x4000 + RDRAM_REG_MODE);
    println!(
        "RDRAM_REGS_MODE_RO: m0={:#010x} m2000={:#010x} m4000={:#010x}",
        m0, m2000, m4000
    );

    // 3. Safe broadcast write probe on RDRAM_REF_ROW (odd reg 0x14, broadcast 0x03F8_0014).
    //    Odd reads use rdram_reg_rd_upper so real N64 reads REF_ROW rather than REF_INTERVAL;
    //    REF_ROW only selects the next refresh row index (initialized to 0 via 0x03F8_0014 by IPL3),
    //    and orig0 is restored immediately without disturbing refresh timing or device mapping.
    let orig0 = rdram_reg_rd_upper(RDRAM_REGS_BASE + RDRAM_REG_REF_ROW);
    // SAFETY: Broadcast write to RDRAM_REF_ROW (0xA3F8_0014) is immediately restored below.
    unsafe { mmio_wr(RDRAM_REGS_BCAST + RDRAM_REG_REF_ROW, 0x0001_0000) };
    let r0 = rdram_reg_rd_upper(RDRAM_REGS_BASE + RDRAM_REG_REF_ROW);
    let r400 = rdram_reg_rd_upper(RDRAM_REGS_BASE + 0x0400 + RDRAM_REG_REF_ROW);
    let r2000 = rdram_reg_rd_upper(RDRAM_REGS_BASE + 0x2000 + RDRAM_REG_REF_ROW);
    let r4000 = rdram_reg_rd_upper(RDRAM_REGS_BASE + 0x4000 + RDRAM_REG_REF_ROW);
    // SAFETY: Restore previous REF_ROW value across broadcast and bank 0.
    unsafe {
        mmio_wr(RDRAM_REGS_BCAST + RDRAM_REG_REF_ROW, orig0);
        mmio_wr(RDRAM_REGS_BASE + RDRAM_REG_REF_ROW, orig0);
    }
    println!(
        "RDRAM_REGS_BCAST: orig0={:#010x} r0={:#010x} r400={:#010x} r2000={:#010x} r4000={:#010x}",
        orig0, r0, r400, r2000, r4000
    );
}

pub fn run_tail_unmapped_bus() {
    // Runs last in TAIL_HAZARD_TESTS after all safe logs, console flush, and DONE banner:
    // accessing 0xA490_0000 hangs both unfixed memorymux.vhd and real N64 silicon.
    println!("BUS_UNMAPPED_READ_START: addr={:#010x}", UNMAPPED_BUS_ADDR);
    // SAFETY: Intentional tail-hazard probe of unmapped RCP bus gap after all safe tests flush.
    let rd_val = unsafe { mmio_rd(UNMAPPED_BUS_ADDR) };
    println!(
        "BUS_UNMAPPED_READ: addr={:#010x} val={:#010x}",
        UNMAPPED_BUS_ADDR, rd_val
    );
    println!("BUS_UNMAPPED_WRITE_START: addr={:#010x}", UNMAPPED_BUS_ADDR);
    // SAFETY: Intentional tail-hazard write probe (only reached if the unmapped read did not hang).
    let after_wr = unsafe {
        mmio_wr(UNMAPPED_BUS_ADDR, 0x1234_5678);
        mmio_rd(UNMAPPED_BUS_ADDR)
    };
    println!(
        "BUS_UNMAPPED_WRITE: addr={:#010x} after={:#010x}",
        UNMAPPED_BUS_ADDR, after_wr
    );
}
