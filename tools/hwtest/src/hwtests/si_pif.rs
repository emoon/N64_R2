use crate::hwtests::{c0_count, mi_intr, mmio_rd, mmio_wr, spin_ticks};
use crate::memory_map::MemoryMap;
use crate::println;

const SI_DRAM_ADDR: u32 = 0xA480_0000;
const SI_PIF_AD_RD64B: u32 = 0xA480_0004;
const SI_PIF_AD_WR4B: u32 = 0xA480_0008;
const SI_PIF_AD_WR64B: u32 = 0xA480_0010;
const SI_PIF_AD_RD4B: u32 = 0xA480_0014;
const SI_STATUS: u32 = 0xA480_0018;

const PIF_RAM: u32 = 0xBFC0_07C0;

// 64-byte aligned PIF scratch buffers at 0x002E_0000
const SI_BUF_TX_PHYS: u32 = 0x002E_0000;
const SI_BUF_RX_PHYS: u32 = 0x002E_0100;

fn si_wait(timeout_ticks: u32) -> bool {
    let start = c0_count();
    while (unsafe { mmio_rd(SI_STATUS) } & 0x3) != 0 {
        if c0_count().wrapping_sub(start) >= timeout_ticks {
            return false;
        }
    }
    true
}

fn write_buf_words(phys: u32, words: &[u32; 16]) {
    let p = MemoryMap::physical_to_uncached_mut::<u32>(phys as usize);
    for i in 0..16 {
        unsafe { p.add(i).write_volatile(words[i]) };
    }
}

fn read_buf_words(phys: u32) -> [u32; 16] {
    let p = MemoryMap::physical_to_uncached_mut::<u32>(phys as usize);
    let mut out = [0u32; 16];
    for i in 0..16 {
        out[i] = unsafe { p.add(i).read_volatile() };
    }
    out
}

pub fn run_safe() {
    println!("--- SI_PIF ---");
    let _ = si_wait(1_000_000);
    unsafe { mmio_wr(SI_STATUS, 0) };

    // 1. SI_DRAM_ADDR alignment (Audit 1.4 #5: SI.vhd forces 8B align; real HW is 2B or 4B)
    unsafe { mmio_wr(SI_DRAM_ADDR, 0x0012_3452) };
    let rb2 = unsafe { mmio_rd(SI_DRAM_ADDR) };
    unsafe { mmio_wr(SI_DRAM_ADDR, 0x0012_3456) };
    let rb6 = unsafe { mmio_rd(SI_DRAM_ADDR) };
    println!("SI_DRAM_ADDR_ALIGN: wr_52={:#010x} wr_56={:#010x}", rb2, rb6);

    // 2. PIF Joybus SI Write vs SI Read execution (Audit 1.4 #2)
    // Joybus channel 0: TX=1, RX=3, CMD=0x00 (Info/Status), 3 dummy RX bytes, 0xFE end, byte 63 = 0x01
    let mut tx = [0u32; 16];
    tx[0] = 0xFF01_0300; // FF=skip/pad? Actually: 0x01, 0x03, 0x00, 0xFF -> let's put ch0 cleanly:
    // Byte 0=0x01 (tx=1), Byte 1=0x03 (rx=3), Byte 2=0x00 (cmd=Info), Byte 3..5=0xAA, Byte 6=0xFE
    tx[0] = 0x0103_00AA;
    tx[1] = 0xAAAA_FE00;
    tx[15] = 0x0000_0001; // PIF control byte 0x3F = 0x01 (configure/execute Joybus)
    write_buf_words(SI_BUF_TX_PHYS, &tx);

    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR64B, 0x1FC0_07C0);
    }
    let wr_ok = si_wait(2_000_000);
    spin_ticks(50_000); // ~1ms to allow PIF to process after SI write
    // Read PIF RAM DIRECTLY via CPU (before any SI Read DMA!)
    let pif_w0_after_wr = unsafe { mmio_rd(PIF_RAM + 0x00) };
    let pif_w1_after_wr = unsafe { mmio_rd(PIF_RAM + 0x04) };
    let pif_w15_after_wr = unsafe { mmio_rd(PIF_RAM + 0x3C) };

    // Now perform SI Read DMA (PIF -> RDRAM)
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD64B, 0x1FC0_07C0);
    }
    let rd_ok = si_wait(2_000_000);
    let rx = read_buf_words(SI_BUF_RX_PHYS);
    println!(
        "PIF_JOYBUS_WR_VS_RD: wr_ok={} rd_ok={} direct_after_wr=({:#010x},{:#010x},ctrl={:#010x}) after_rd=({:#010x},{:#010x},ctrl={:#010x})",
        wr_ok as u32, rd_ok as u32,
        pif_w0_after_wr, pif_w1_after_wr, pif_w15_after_wr,
        rx[0], rx[1], rx[15]
    );

    // 3. SI 4-byte DMA registers (SI_PIF_AD_WR4B / SI_PIF_AD_RD4B)
    let p = MemoryMap::physical_to_uncached_mut::<u32>(SI_BUF_TX_PHYS as usize);
    unsafe { p.write_volatile(0x1357_2468) };
    let r = MemoryMap::physical_to_uncached_mut::<u32>(SI_BUF_RX_PHYS as usize);
    unsafe { r.write_volatile(0xDEAD_BEEF) };
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR4B, 0x1FC0_07E0); // safe unused PIF RAM word
    }
    let wr4_ok = si_wait(500_000);
    let pif_wr4_rb = unsafe { mmio_rd(PIF_RAM + 0x20) };
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD4B, 0x1FC0_07E0);
    }
    let rd4_ok = si_wait(500_000);
    let rd4_val = unsafe { r.read_volatile() };
    println!(
        "SI_DMA_4B: wr4_ok={} rd4_ok={} pif_rb={:#010x} dram_rb={:#010x}",
        wr4_ok as u32, rd4_ok as u32, pif_wr4_rb, rd4_val
    );
}

pub fn run_tail_no_pak_read() {
    // Audit 1.4 #1: Gamepad.vhd:680-683 hard-hangs FSM when Pak Read (0x02) hits a pad with no pak!
    // Send Pak Read (tx=3, rx=33, cmd=0x02, addr=0x8001 with CRC5) on channel 0, then query Info (0x00).
    let mut tx = [0u32; 16];
    // Byte 0=0x03 (tx=3), Byte 1=0x21 (rx=33), Byte 2=0x02 (Pak Read), Byte 3=0x80, Byte 4=0x01 (addr 0x8000 | crc 0x01)
    // Bytes 5..37 = 33 RX bytes (zeroed), Byte 38 = 0xFE (end), Byte 63 = 0x01
    tx[0] = 0x0321_0280;
    tx[1] = 0x0100_0000;
    tx[9] = 0x0000_FE00; // byte 38 is in word 9 (bytes 36..39 -> byte 38 is bits 15..8)
    tx[15] = 0x0000_0001;
    write_buf_words(SI_BUF_TX_PHYS, &tx);

    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR64B, 0x1FC0_07C0);
    }
    let wr1 = si_wait(2_000_000);
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD64B, 0x1FC0_07C0);
    }
    let rd1 = si_wait(2_000_000);
    let rx1 = read_buf_words(SI_BUF_RX_PHYS);

    // Follow-up: Controller Info (0x00) to see if Gamepad FSM is still alive or wedged!
    let mut tx2 = [0u32; 16];
    tx2[0] = 0x0103_00AA;
    tx2[1] = 0xAAAA_FE00;
    tx2[15] = 0x0000_0001;
    write_buf_words(SI_BUF_TX_PHYS, &tx2);
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR64B, 0x1FC0_07C0);
    }
    let wr2 = si_wait(2_000_000);
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD64B, 0x1FC0_07C0);
    }
    let rd2 = si_wait(2_000_000);
    let rx2 = read_buf_words(SI_BUF_RX_PHYS);

    println!(
        "GAMEPAD_NO_PAK_READ_0x02: pak_wr={} pak_rd={} pak_w0={:#010x} followup_wr={} followup_rd={} followup_w0={:#010x} w1={:#010x}",
        wr1 as u32, rd1 as u32, rx1[0], wr2 as u32, rd2 as u32, rx2[0], rx2[1]
    );
}
