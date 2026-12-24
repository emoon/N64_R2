use crate::hwtests::{c0_count, mi_intr, mmio_rd, mmio_wr, spin_ticks};
use crate::memory_map::MemoryMap;
use crate::println;

const SI_DRAM_ADDR: u32 = 0xA480_0000;
const SI_PIF_AD_RD64B: u32 = 0xA480_0004;
const SI_PIF_AD_WR4B: u32 = 0xA480_0008;
const SI_PIF_AD_WR64B: u32 = 0xA480_0010;
const SI_PIF_AD_RD4B: u32 = 0xA480_0014;
const SI_STATUS: u32 = 0xA480_0018;
const SI_STATUS_IRQ: u32 = 1 << 12;
const MI_INTR_SI: u32 = 1 << 1;

const PIF_RAM: u32 = 0xBFC0_07C0;
const PIF_RAM_PHYS: u32 = 0x1FC0_07C0;

// 64-byte aligned PIF scratch buffers at 0x002E_0000 (within 0x002E_0000..0x002E_7FFF)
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
    for (i, &w) in words.iter().enumerate() {
        // SAFETY: `phys` is a 4-byte-aligned 64-byte scratch buffer in uncached KSEG1 RDRAM
        // (SI_BUF_TX_PHYS / SI_BUF_RX_PHYS), and SI DMA is idle before calling this helper.
        unsafe { p.wrapping_add(i).write_volatile(w) };
    }
}

fn read_buf_words(phys: u32) -> [u32; 16] {
    let p = MemoryMap::physical_to_uncached_mut::<u32>(phys as usize);
    let mut out = [0u32; 16];
    for (i, slot) in out.iter_mut().enumerate() {
        // SAFETY: `phys` is a 4-byte-aligned 64-byte scratch buffer in uncached KSEG1 RDRAM,
        // and SI DMA has completed or timed out before reading.
        *slot = unsafe { p.wrapping_add(i).read_volatile() };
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

    run_si_pif_v2_safe();
}

fn pif_joybus_xfer(tx_bytes: &[u8; 64]) -> (bool, bool, [u8; 64]) {
    if !si_wait(2_000_000) {
        return (false, false, [0xFF; 64]);
    }
    let mut tx_words = [0u32; 16];
    for i in 0..16 {
        let base = i * 4;
        tx_words[i] = u32::from_be_bytes([
            tx_bytes[base],
            tx_bytes[base + 1],
            tx_bytes[base + 2],
            tx_bytes[base + 3],
        ]);
    }
    write_buf_words(SI_BUF_TX_PHYS, &tx_words);
    // Pre-fill RX buffer with sentinel so a timed-out read never leaks a prior response.
    write_buf_words(SI_BUF_RX_PHYS, &[0xDEAD_BEEF; 16]);

    // SAFETY: SI_* are valid 32-bit aligned KSEG1 MMIO registers; SI is idle and
    // SI_BUF_TX_PHYS is a 64-byte-aligned owned scratch buffer.
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR64B, PIF_RAM_PHYS);
    }
    let wr_ok = si_wait(2_000_000);
    if !wr_ok {
        return (false, false, [0xFF; 64]);
    }

    // SAFETY: SI write completed; SI_BUF_RX_PHYS is a 64-byte-aligned owned scratch buffer.
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD64B, PIF_RAM_PHYS);
    }
    let rd_ok = si_wait(2_000_000);
    if !rd_ok {
        return (true, false, [0xFF; 64]);
    }

    let rx_words = read_buf_words(SI_BUF_RX_PHYS);
    let mut rx_bytes = [0u8; 64];
    for i in 0..16 {
        let b = rx_words[i].to_be_bytes();
        let base = i * 4;
        rx_bytes[base..base + 4].copy_from_slice(&b);
    }
    (true, true, rx_bytes)
}

fn run_si_pif_v2_safe() {
    test_si_dma_4b_ext();
    test_pif_eeprom();
}

fn test_si_dma_4b_ext() {
    let tx = MemoryMap::physical_to_uncached_mut::<u32>(SI_BUF_TX_PHYS as usize);
    let rx = MemoryMap::physical_to_uncached_mut::<u32>(SI_BUF_RX_PHYS as usize);
    let _ = si_wait(500_000);
    // SAFETY: SI_BUF_TX_PHYS (0x002E_0000) is an owned 64-byte scratch buffer; SI is idle.
    unsafe {
        tx.wrapping_add(0).write_volatile(0x2468_1357);
        tx.wrapping_add(1).write_volatile(0xA5A5_5A5A);
    }
    // Direct CPU writes to PIF RAM are asynchronous on real N64 (SI_STATUS.IO_BUSY);
    // wait for SI idle after each write so neither write nor DMA overlaps.
    // SAFETY: PIF_RAM + 0x20/+0x24 are aligned 32-bit KSEG1 PIF RAM words.
    unsafe { mmio_wr(PIF_RAM + 0x20, 0x0000_0000) };
    let _ = si_wait(500_000);
    // SAFETY: PIF_RAM + 0x24 is an aligned 32-bit KSEG1 PIF RAM word; prior IO finished.
    unsafe { mmio_wr(PIF_RAM + 0x24, 0x5A5A_A5A5) };
    let _ = si_wait(500_000);

    // SAFETY: SI_* are valid aligned KSEG1 MMIO registers; SI is idle and TX buffer is ready.
    unsafe {
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_TX_PHYS);
        mmio_wr(SI_PIF_AD_WR4B, PIF_RAM_PHYS + 0x20);
    }
    let wr4_ok = si_wait(500_000);
    // SAFETY: SI_STATUS and PIF_RAM + 0x20/+0x24 are valid aligned KSEG1 MMIO addresses.
    let (wr4_irq, wr4_pif, wr4_adj) = unsafe {
        let irq = (((mmio_rd(SI_STATUS) & SI_STATUS_IRQ) != 0)
            || ((mi_intr() & MI_INTR_SI) != 0)) as u32;
        (irq, mmio_rd(PIF_RAM + 0x20), mmio_rd(PIF_RAM + 0x24))
    };

    // SAFETY: PIF_RAM + 0x24 is an aligned KSEG1 PIF RAM word; wait for IO_BUSY before RD4B.
    unsafe { mmio_wr(PIF_RAM + 0x24, 0xCAFE_BABE) };
    let _ = si_wait(500_000);
    // SAFETY: SI_BUF_RX_PHYS (0x002E_0100) is an owned 64-byte scratch buffer; SI is idle.
    unsafe {
        rx.wrapping_add(0).write_volatile(0xDEAD_BEEF);
        rx.wrapping_add(1).write_volatile(0xA5A5_5A5A);
        mmio_wr(SI_STATUS, 0);
        mmio_wr(SI_DRAM_ADDR, SI_BUF_RX_PHYS);
        mmio_wr(SI_PIF_AD_RD4B, PIF_RAM_PHYS + 0x24);
    }
    let rd4_ok = si_wait(500_000);
    // SAFETY: SI_STATUS and SI_BUF_RX_PHYS words 0..1 are valid aligned KSEG1 addresses.
    let (rd4_irq, rd4_dram, rd4_adj) = unsafe {
        let irq = (((mmio_rd(SI_STATUS) & SI_STATUS_IRQ) != 0)
            || ((mi_intr() & MI_INTR_SI) != 0)) as u32;
        let d0 = rx.wrapping_add(0).read_volatile();
        let d1 = rx.wrapping_add(1).read_volatile();
        mmio_wr(SI_STATUS, 0);
        (irq, d0, d1)
    };

    println!(
        "SI_DMA_4B_EXT: wr4_ok={} wr4_irq={} wr4_pif={:#010x} wr4_adj={:#010x} rd4_ok={} rd4_irq={} rd4_dram={:#010x} rd4_adj={:#010x}",
        wr4_ok as u32, wr4_irq, wr4_pif, wr4_adj, rd4_ok as u32, rd4_irq, rd4_dram, rd4_adj
    );
}

fn eeprom_read_block(block: u8) -> (bool, u8, [u8; 8]) {
    let mut tx = [0u8; 64];
    // Bytes 0..3 = 0x00 skip controller channels 0..3 to address channel 4 (EEPROM/RTC)
    tx[4] = 0x02; // TX=2 (cmd + block)
    tx[5] = 0x08; // RX=8 (8-byte block)
    tx[6] = 0x04; // EEPROM read
    tx[7] = block;
    tx[16] = 0xFE;
    tx[63] = 0x01;
    let (wr_ok, rd_ok, rx) = pif_joybus_xfer(&tx);
    let mut data = [0u8; 8];
    data.copy_from_slice(&rx[8..16]);
    (wr_ok && rd_ok, rx[5], data)
}

fn eeprom_write_block(block: u8, data: &[u8; 8]) -> (bool, u8) {
    let mut tx = [0u8; 64];
    tx[4] = 0x0A; // TX=10 (cmd + block + 8 data bytes)
    tx[5] = 0x01; // RX=1 (status)
    tx[6] = 0x05; // EEPROM write
    tx[7] = block;
    tx[8..16].copy_from_slice(data);
    tx[17] = 0xFE;
    tx[63] = 0x01;
    let (wr_ok, rd_ok, rx) = pif_joybus_xfer(&tx);
    let ok = wr_ok && rd_ok;
    if ok && rx[5] == 0x01 {
        // Real EEPROM write cycle takes up to ~15 ms
        spin_ticks(750_000);
    }
    (ok, rx[5])
}

fn test_pif_eeprom() {
    let mut info_tx = [0u8; 64];
    info_tx[4] = 0x01; // TX=1
    info_tx[5] = 0x03; // RX=3
    info_tx[6] = 0x00; // EEPROM info
    info_tx[10] = 0xFE;
    info_tx[63] = 0x01;
    let (wr_ok, rd_ok, info_rx) = pif_joybus_xfer(&info_tx);
    let id = u16::from_be_bytes([info_rx[7], info_rx[8]]);
    println!(
        "PIF_EEPROM_INFO: ok={} rx_hdr={:#04x} id={:#06x} st={:#04x}",
        (wr_ok && rd_ok) as u32,
        info_rx[5],
        id,
        info_rx[9]
    );

    let (orig0_ok, orig0_hdr, orig0) = eeprom_read_block(0x00);
    let (orig64_ok, orig64_hdr, orig64) = eeprom_read_block(0x40);

    // Only mutate EEPROM blocks when both original blocks were backed up cleanly.
    if !(orig0_ok && orig64_ok && orig0_hdr == 0x08 && orig64_hdr == 0x08) {
        println!(
            "PIF_EEPROM_WRAP: mutated=0 orig0_ok={} orig0_hdr={:#04x} orig64_ok={} orig64_hdr={:#04x}",
            orig0_ok as u32, orig0_hdr, orig64_ok as u32, orig64_hdr
        );
        return;
    }

    let pat0 = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88];
    let pat64 = [0xA1, 0xB2, 0xC3, 0xD4, 0xE5, 0xF6, 0x07, 0x18];
    let (wr0_ok, wr0_hdr) = eeprom_write_block(0x00, &pat0);
    let (wr64_ok, wr64_hdr) = if wr0_ok && wr0_hdr == 0x01 {
        eeprom_write_block(0x40, &pat64)
    } else {
        (false, 0xFF)
    };

    let (rd0_ok, rd0_hdr, b0) = if wr64_ok {
        eeprom_read_block(0x00)
    } else {
        (false, 0xFF, [0; 8])
    };
    let (rd64_ok, rd64_hdr, b64) = if rd0_ok {
        eeprom_read_block(0x40)
    } else {
        (false, 0xFF, [0; 8])
    };

    // Always restore original block 0x40 then block 0x00 (so 4 Kbit wraparound restores block 0).
    let (res64_ok, res64_hdr) = eeprom_write_block(0x40, &orig64);
    let (res0_ok, res0_hdr) = eeprom_write_block(0x00, &orig0);
    let restore_ok = (res64_ok && res64_hdr == 0x01 && res0_ok && res0_hdr == 0x01) as u32;

    let wrapped = (rd0_ok
        && rd64_ok
        && rd0_hdr == 0x08
        && rd64_hdr == 0x08
        && b0 == pat64
        && b64 == pat64) as u32;
    let b0_hi = u32::from_be_bytes([b0[0], b0[1], b0[2], b0[3]]);
    let b0_lo = u32::from_be_bytes([b0[4], b0[5], b0[6], b0[7]]);
    let b64_hi = u32::from_be_bytes([b64[0], b64[1], b64[2], b64[3]]);
    let b64_lo = u32::from_be_bytes([b64[4], b64[5], b64[6], b64[7]]);
    println!(
        "PIF_EEPROM_WRAP: mutated=1 rd0_hdr={:#04x} wr0_hdr={:#04x} wr64_hdr={:#04x} rd64_hdr={:#04x} b0_hi={:#010x} b0_lo={:#010x} b64_hi={:#010x} b64_lo={:#010x} wrapped={} restore_ok={}",
        rd0_hdr, wr0_hdr, wr64_hdr, rd64_hdr, b0_hi, b0_lo, b64_hi, b64_lo, wrapped, restore_ok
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

fn pak_addr_crc5(addr: u16) -> u8 {
    let mut crc: u8 = 0;
    let mut a = addr & 0xFFE0;
    for _ in 0..16 {
        let xor = if (crc & 0x10) != 0 { 0x15 } else { 0 };
        crc = ((crc << 1) | ((a >> 15) as u8)) & 0x1F;
        crc ^= xor;
        a <<= 1;
    }
    crc
}

fn pak_addr_word(addr: u16) -> u16 {
    (addr & 0xFFE0) | (pak_addr_crc5(addr) as u16)
}

fn pak_read_raw(addr_word: u16) -> (bool, u8, u8, u8) {
    let mut tx = [0u8; 64];
    tx[0] = 0x03; // TX=3 (cmd + addr_hi + addr_lo)
    tx[1] = 0x21; // RX=33 (32 data + 1 CRC8)
    tx[2] = 0x02; // Pak Read
    tx[3] = (addr_word >> 8) as u8;
    tx[4] = (addr_word & 0xFF) as u8;
    tx[38] = 0xFE;
    tx[63] = 0x01;
    let (wr_ok, rd_ok, rx) = pif_joybus_xfer(&tx);
    (wr_ok && rd_ok, rx[1], rx[5], rx[37])
}

fn pak_write(addr: u16, fill: u8) -> (bool, u8, u8) {
    let addr_word = pak_addr_word(addr);
    let mut tx = [0u8; 64];
    tx[0] = 0x23; // TX=35 (cmd + addr_hi + addr_lo + 32 data)
    tx[1] = 0x01; // RX=1 (CRC8)
    tx[2] = 0x03; // Pak Write
    tx[3] = (addr_word >> 8) as u8;
    tx[4] = (addr_word & 0xFF) as u8;
    for b in &mut tx[5..37] {
        *b = fill;
    }
    tx[38] = 0xFE;
    tx[63] = 0x01;
    let (wr_ok, rd_ok, rx) = pif_joybus_xfer(&tx);
    (wr_ok && rd_ok, rx[1], rx[37])
}

pub fn run_tail_pak_probes() {
    // 1. Pak address CRC5 validation probe (valid 0x8001 vs inverted CRC5 0x801E)
    let good_addr = pak_addr_word(0x8000);
    let bad_addr = good_addr ^ 0x001F;
    let (good_ok, good_hdr, good_b0, good_dcrc) = pak_read_raw(good_addr);
    let (bad_ok, bad_hdr, bad_b0, bad_dcrc) = pak_read_raw(bad_addr);
    println!(
        "GAMEPAD_PAK_ADDR_CRC5: good_ok={} good_hdr={:#04x} good_b0={:#04x} good_dcrc={:#04x} bad_ok={} bad_hdr={:#04x} bad_b0={:#04x} bad_dcrc={:#04x}",
        good_ok as u32, good_hdr, good_b0, good_dcrc, bad_ok as u32, bad_hdr, bad_b0, bad_dcrc
    );

    // 2. Rumble Pak probe (init 0x8000, read ID, exercise 0xC020 mirror write and 0xC000 off;
    //    motor latch on 0xC020 is observable on hardware/RTL rumble output, not Joybus CRC)
    let (init_ok, init_hdr, init_dcrc) = pak_write(0x8000, 0x80);
    let (id_ok, id_hdr, id_b0, id_dcrc) = pak_read_raw(pak_addr_word(0x8000));
    let (mirror_ok, mirror_hdr, mirror_dcrc) = pak_write(0xC020, 0x01);
    let (off_ok, off_hdr, off_dcrc) = pak_write(0xC000, 0x00);
    println!(
        "GAMEPAD_RUMBLE_PAK: ok={} init_hdr={:#04x} init_dcrc={:#04x} id_hdr={:#04x} id_b0={:#04x} id_dcrc={:#04x} mirror_hdr={:#04x} mirror_dcrc={:#04x} off_hdr={:#04x} off_dcrc={:#04x}",
        (init_ok && id_ok && mirror_ok && off_ok) as u32,
        init_hdr, init_dcrc, id_hdr, id_b0, id_dcrc, mirror_hdr, mirror_dcrc, off_hdr, off_dcrc
    );

    // 3. Transfer Pak probe (enable 0x84, access mode 0xB000, MBC5 RAM read with in-range
    //    ROM bank 0x01 vs out-of-range ROM bank 0xFF to expose Gamepad.vhd:935 RomBank typo)
    let (en_w_ok, _, _) = pak_write(0x8000, 0x84);
    let (en_r_ok, en_hdr, en_b0, _) = if en_w_ok {
        pak_read_raw(pak_addr_word(0x8000))
    } else {
        (false, 0xFF, 0xFF, 0xFF)
    };
    let (m_w_ok, _, _) = if en_r_ok {
        pak_write(0xB000, 0x01)
    } else {
        (false, 0xFF, 0xFF)
    };
    let (m1_ok, _, mode1, _) = if m_w_ok {
        pak_read_raw(pak_addr_word(0xB000))
    } else {
        (false, 0xFF, 0xFF, 0xFF)
    };
    let (m2_ok, _, mode2, _) = if m1_ok {
        pak_read_raw(pak_addr_word(0xB000))
    } else {
        (false, 0xFF, 0xFF, 0xFF)
    };

    // Bank 0: enable GB RAM (0x0A -> GB 0x0000 at 0xC000) and select in-range ROM bank 0x01
    let mut seq_ok = en_w_ok && en_r_ok && m_w_ok && m1_ok && m2_ok;
    if seq_ok {
        seq_ok &= pak_write(0xA000, 0x00).0;
    }
    if seq_ok {
        seq_ok &= pak_write(0xC000, 0x0A).0;
    }
    if seq_ok {
        seq_ok &= pak_write(0xE000, 0x01).0;
    }
    // Bank 2: read GB RAM 0xA000 (0xE000) baseline with in-range ROM bank
    if seq_ok {
        seq_ok &= pak_write(0xA000, 0x02).0;
    }
    let (base_ok, base_hdr, base_b0, base_dcrc) = if seq_ok {
        pak_read_raw(pak_addr_word(0xE000))
    } else {
        (false, 0xFF, 0xFF, 0xFF)
    };
    seq_ok &= base_ok;
    // Bank 0: switch to out-of-range ROM bank 0xFF, then Bank 2: re-read GB RAM 0xA000
    if seq_ok {
        seq_ok &= pak_write(0xA000, 0x00).0;
    }
    if seq_ok {
        seq_ok &= pak_write(0xE000, 0xFF).0;
    }
    if seq_ok {
        seq_ok &= pak_write(0xA000, 0x02).0;
    }
    let (hi_ok, hi_hdr, hi_b0, hi_dcrc) = if seq_ok {
        pak_read_raw(pak_addr_word(0xE000))
    } else {
        (false, 0xFF, 0xFF, 0xFF)
    };
    seq_ok &= hi_ok;

    // Independently restore ROM bank 0x01, disable GB RAM, disable Transfer Pak, and stop Rumble motor.
    let _ = pak_write(0xA000, 0x00);
    let _ = pak_write(0xE000, 0x01);
    let _ = pak_write(0xC000, 0x00);
    let _ = pak_write(0x8000, 0xFE);
    let _ = pak_write(0xC000, 0x00);

    println!(
        "GAMEPAD_TRANSFER_PAK: ok={} en_hdr={:#04x} en_b0={:#04x} mode1={:#04x} mode2={:#04x} base_hdr={:#04x} base_b0={:#04x} base_dcrc={:#04x} hi_hdr={:#04x} hi_b0={:#04x} hi_dcrc={:#04x}",
        seq_ok as u32, en_hdr, en_b0, mode1, mode2, base_hdr, base_b0, base_dcrc, hi_hdr, hi_b0, hi_dcrc
    );
}
