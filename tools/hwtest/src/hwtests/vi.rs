use crate::hwtests::{c0_count, mi_intr, mmio_rd, mmio_wr, spin_ticks};
use crate::println;

const VI_STATUS: u32 = 0xA440_0000;
const VI_V_INTR: u32 = 0xA440_000C;
const VI_CURRENT: u32 = 0xA440_0010;
const VI_V_SYNC: u32 = 0xA440_0018;

const MI_INTR_VI: u32 = 1 << 3;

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
}
