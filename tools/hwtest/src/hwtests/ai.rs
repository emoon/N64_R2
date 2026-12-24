use crate::hwtests::{c0_count, mi_intr, mmio_rd, mmio_wr, spin_ticks};
use crate::memory_map::MemoryMap;
use crate::println;

const AI_DRAM_ADDR: u32 = 0xA450_0000;
const AI_LEN: u32 = 0xA450_0004;
const AI_CONTROL: u32 = 0xA450_0008;
const AI_STATUS: u32 = 0xA450_000C;
const AI_DACRATE: u32 = 0xA450_0010;
const AI_BITRATE: u32 = 0xA450_0014;

const MI_INTR_AI: u32 = 1 << 2;

// 16 KiB aligned silent buffer in RDRAM at fixed physical address 0x002C_0000 (below 3 MiB log, above 2.5 MiB heap)
const AI_BUF_PHYS: u32 = 0x002C_0000;

fn clear_ai_buf() {
    let p = MemoryMap::physical_to_uncached_mut::<u32>(AI_BUF_PHYS as usize);
    for i in 0..4096 {
        unsafe { p.add(i).write_volatile(0) };
    }
}

fn wait_ai_idle(timeout_ticks: u32) -> bool {
    let start = c0_count();
    while (unsafe { mmio_rd(AI_STATUS) } & (1 << 30)) != 0 {
        if c0_count().wrapping_sub(start) >= timeout_ticks {
            return false;
        }
    }
    true
}

fn measure_ai_dma(phys_addr: u32, len: u32, dacrate: u32, bitrate: u32) -> (bool, u32, u32, u32) {
    let _ = wait_ai_idle(2_000_000);
    unsafe {
        mmio_wr(AI_STATUS, 0); // clear AI IRQ
        mmio_wr(AI_CONTROL, 1);
        mmio_wr(AI_DACRATE, dacrate);
        mmio_wr(AI_BITRATE, bitrate);
        mmio_wr(AI_DRAM_ADDR, phys_addr);
    }
    let start = c0_count();
    unsafe { mmio_wr(AI_LEN, len) };
    let st_immed = unsafe { mmio_rd(AI_STATUS) };
    let mut irq_seen = false;
    let mut irq_ticks = 0u32;
    let timeout = 3_000_000u32;
    loop {
        if !irq_seen && (mi_intr() & MI_INTR_AI) != 0 {
            irq_seen = true;
            irq_ticks = c0_count().wrapping_sub(start);
        }
        let st = unsafe { mmio_rd(AI_STATUS) };
        let rem = unsafe { mmio_rd(AI_LEN) };
        let elapsed = c0_count().wrapping_sub(start);
        if (st & (1 << 30)) == 0 && rem == 0 {
            unsafe { mmio_wr(AI_STATUS, 0) };
            return (irq_seen, irq_ticks, elapsed, st_immed);
        }
        if elapsed >= timeout {
            unsafe { mmio_wr(AI_STATUS, 0) };
            return (irq_seen, irq_ticks, elapsed, st_immed);
        }
    }
}

pub fn run() {
    println!("--- AI ---");
    clear_ai_buf();

    // 1. AI_LEN = 0 should NOT enqueue DMA or fire AI interrupt (Audit 1.4 #5)
    let _ = wait_ai_idle(1_000_000);
    unsafe {
        mmio_wr(AI_STATUS, 0);
        mmio_wr(AI_CONTROL, 1);
        mmio_wr(AI_DACRATE, 0x3E8);
        mmio_wr(AI_BITRATE, 0x0F);
        mmio_wr(AI_DRAM_ADDR, AI_BUF_PHYS);
        mmio_wr(AI_LEN, 0);
    }
    spin_ticks(10_000);
    let irq0 = (mi_intr() & MI_INTR_AI) != 0;
    let st0 = unsafe { mmio_rd(AI_STATUS) };
    let len0 = unsafe { mmio_rd(AI_LEN) };
    unsafe { mmio_wr(AI_STATUS, 0) };
    println!(
        "AI_LEN0_NO_IRQ: irq={} status={:#010x} len_rb={}",
        irq0 as u32, st0, len0
    );

    // 2. AI_DACRATE min clamp check: 0x100 vs 0x200 vs 0x400 with 64-byte DMA (16 stereo samples)
    let (i1, it1, dt1, _) = measure_ai_dma(AI_BUF_PHYS, 64, 0x100, 0x0F);
    let (i2, it2, dt2, _) = measure_ai_dma(AI_BUF_PHYS, 64, 0x200, 0x0F);
    let (i4, it4, dt4, _) = measure_ai_dma(AI_BUF_PHYS, 64, 0x400, 0x0F);
    println!(
        "AI_DACRATE_64B: d100=(irq={},it={},dt={}) d200=(irq={},it={},dt={}) d400=(irq={},it={},dt={})",
        i1 as u32, it1, dt1, i2 as u32, it2, dt2, i4 as u32, it4, dt4
    );

    // 3. AI_BITRATE effect: bitrate=0x00 vs 0x0F at dacrate=0x200
    let (ib0, _, dtb0, _) = measure_ai_dma(AI_BUF_PHYS, 64, 0x200, 0x00);
    let (ibf, _, dtbf, _) = measure_ai_dma(AI_BUF_PHYS, 64, 0x200, 0x0F);
    println!(
        "AI_BITRATE_64B: br0=(irq={},dt={}) brF=(irq={},dt={})",
        ib0 as u32, dtb0, ibf as u32, dtbf
    );

    // 4. AI 8 KiB boundary crossing (0x002C_1FF8, len=16)
    let (ic, itc, dtc, stc) = measure_ai_dma(AI_BUF_PHYS + 0x1FF8, 16, 0x200, 0x0F);
    println!(
        "AI_8KB_CROSS: irq={} it={} dt={} st_immed={:#010x}",
        ic as u32, itc, dtc, stc
    );

    // Disable AI DMA cleanly
    unsafe {
        mmio_wr(AI_CONTROL, 0);
        mmio_wr(AI_STATUS, 0);
    }
}
