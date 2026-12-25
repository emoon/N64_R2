use core::mem::{align_of, size_of};
use core::sync::atomic::{AtomicBool, Ordering};

use crate::hwtests::{c0_count, crc32, crc32_step, mi_intr, mmio_rd, mmio_wr};
use crate::memory_map::MemoryMap;
use crate::println;
use crate::rsp::rsp::{
    RSP, SP_STATUS_DMA_BUSY, SP_STATUS_DMA_FULL, SP_STATUS_HALT, SP_STATUS_IO_FULL,
    SP_STATUS_SET_CLEAR_BROKE, SP_STATUS_SET_CLEAR_HALT, SP_STATUS_SET_CLEAR_INTERRUPT,
    SP_STATUS_SET_SET_HALT,
};
use crate::rsp::rsp_assembler::{
    CP0Register, CP2FlagsRegister, Element, RSPAssembler, VSARAccumulator, E, GPR, VR,
};
use crate::rsp::spmem::SPMEM;

const DP_START: u32 = 0xA410_0000;
const DP_END: u32 = 0xA410_0004;
const DP_CURRENT: u32 = 0xA410_0008;
const DP_STATUS: u32 = 0xA410_000C;
const DP_CLOCK: u32 = 0xA410_0010;
const DP_BUFBUSY: u32 = 0xA410_0014;
const DP_PIPEBUSY: u32 = 0xA410_0018;
const DP_TMEM: u32 = 0xA410_001C;
const MI_MODE: u32 = 0xA430_0000;
const MI_INTR_DP: u32 = 1 << 5;

// Fixed uncached buffers in RDRAM (all strictly below 3.0 MiB "N6LG" log at 0x0030_0000..0x0038_0000)
const RSP_DMA_BUF_PHYS: usize = 0x002A_0000; // 32 KiB RSP DMA scratch (above #38 0x0028_CFFF, below AI 0x002C_0000)
const RDP_ZBUF_LO_PHYS: usize = 0x002A_8000; // 32 KiB Z-buffer (< 4 MiB)
const RDP_CMD_PHYS: usize = 0x002E_8000; // 16 KiB command list
const RDP_TLUT_PHYS: usize = 0x002E_C000; // 16 KiB TLUT / secondary texture buffer
const RDP_FB_PHYS: usize = 0x002F_0000; // 32 KiB test framebuffer
const RDP_TEX_PHYS: usize = 0x002F_8000; // 32 KiB test texture

// 8 MiB-only scratch buffers (ONLY accessed when MemoryMap::memory_size() >= 8 * 1024 * 1024)
const RDP_ZBUF_HI_PHYS: usize = 0x0040_0000; // 16 KiB Z-buffer at 4 MiB boundary (addr[22] = 1)
const RDP_FB_HI_PHYS: usize = 0x0040_4000; // 16 KiB FB above 4 MiB boundary (addr[22] = 1)

fn test_rsp_ltv_addr3() {
    // Audit 1.2 #3: LTV with addr[3]=1 (offset=8) & STV unaligned
    // Fill DMEM 0x00..0x3F with distinctive pattern
    for i in 0..16 {
        SPMEM::write(i * 4, 0x1000_0000 + ((i as u32) << 16) + (i as u32 * 0x111));
    }
    // Zero output area at DMEM 0x100..0x17F (8 vector registers = 128 bytes)
    for i in 0..32 {
        SPMEM::write(0x100 + i * 4, 0);
    }

    let mut a = RSPAssembler::new(0);
    // Clear V0..V7
    a.write_ori(GPR::R0, GPR::R0, 0);
    a.write_ori(GPR::T0, GPR::R0, 0x0008); // addr[3] = 1!
    // LTV V0, e=0, offset=0(T0) -> loads transposed from DMEM addr 0x08
    a.write_ltv(VR::V0, E::_0, 0, GPR::T0);
    // Store V0..V7 to DMEM 0x100..0x17F via SQV
    a.write_ori(GPR::T1, GPR::R0, 0x0100);
    a.write_sqv(VR::V0, E::_0, 0x00, GPR::T1);
    a.write_sqv(VR::V1, E::_0, 0x10, GPR::T1);
    a.write_sqv(VR::V2, E::_0, 0x20, GPR::T1);
    a.write_sqv(VR::V3, E::_0, 0x30, GPR::T1);
    a.write_sqv(VR::V4, E::_0, 0x40, GPR::T1);
    a.write_sqv(VR::V5, E::_0, 0x50, GPR::T1);
    a.write_sqv(VR::V6, E::_0, 0x60, GPR::T1);
    a.write_sqv(VR::V7, E::_0, 0x70, GPR::T1);
    a.write_break();

    RSP::run_and_wait(0);
    let mut bytes = [0u8; 128];
    for i in 0..32 {
        let w = SPMEM::read(0x100 + i * 4).to_be_bytes();
        bytes[i * 4..i * 4 + 4].copy_from_slice(&w);
    }
    println!(
        "RSP_LTV_ADDR3: crc={:#010x} v0=({:#010x},{:#010x},{:#010x},{:#010x})",
        crc32(&bytes),
        SPMEM::read(0x100),
        SPMEM::read(0x104),
        SPMEM::read(0x108),
        SPMEM::read(0x10C),
    );
}

fn test_rsp_vrcp_elt_lt8() {
    // Audit 1.2 #4: VRCP/VRSQ wrong element when e < 8 (Element::All.._1q/etc vs _0.._7)
    // Put 8 distinct 16-bit values into V1: [0x0100, 0x0200, 0x0400, 0x0800, 0x1000, 0x2000, 0x4000, 0x7000]
    SPMEM::write(0x00, 0x0100_0200);
    SPMEM::write(0x04, 0x0400_0800);
    SPMEM::write(0x08, 0x1000_2000);
    SPMEM::write(0x0C, 0x4000_7000);
    for i in 0..16 {
        SPMEM::write(0x100 + i * 4, 0);
    }

    // Raw RSP instruction encoding for VRCP/VRSQ:
    // COP2 (010010) | 1 | e[3:0] | vt[4:0] | de[4:0] | vd[4:0] | funct (0x30=VRCP, 0x34=VRSQ)
    let mut a = RSPAssembler::new(0);
    a.write_ori(GPR::T0, GPR::R0, 0x0000);
    a.write_lqv(VR::V1, E::_0, 0, GPR::T0);
    // Test VRCP with e=0,1,2,3,4,5,6,7 writing into V2[0..7]
    // Use write_vrcp(vd, vt, vs_as_de, e)
    // Note: in RSPAssembler, let's check element encoding by using Element::All(0), _0q(2), _1q(3), _0h(4), _1h(5), _2h(6), _3h(7), _0(8)
    a.write_vrcp(VR::V2, VR::V1, VR::V0, Element::All); // de=0, e=0
    a.write_vrcp(VR::V2, VR::V1, VR::V1, Element::Q0);  // de=1, e=2
    a.write_vrcp(VR::V2, VR::V1, VR::V2, Element::Q1);  // de=2, e=3
    a.write_vrcp(VR::V2, VR::V1, VR::V3, Element::H0);  // de=3, e=4
    a.write_vrcp(VR::V2, VR::V1, VR::V4, Element::H1);  // de=4, e=5
    a.write_vrcp(VR::V2, VR::V1, VR::V5, Element::H2);  // de=5, e=6
    a.write_vrcp(VR::V2, VR::V1, VR::V6, Element::H3);  // de=6, e=7
    a.write_vrcp(VR::V2, VR::V1, VR::V7, Element::_0);  // de=7, e=8
    a.write_vrsq(VR::V3, VR::V1, VR::V0, Element::All); // de=0, e=0
    a.write_vrsq(VR::V3, VR::V1, VR::V1, Element::Q0);  // de=1, e=2
    a.write_vrsq(VR::V3, VR::V1, VR::V2, Element::Q1);  // de=2, e=3
    a.write_vrsq(VR::V3, VR::V1, VR::V3, Element::H0);  // de=3, e=4
    a.write_vrsq(VR::V3, VR::V1, VR::V4, Element::H1);  // de=4, e=5
    a.write_vrsq(VR::V3, VR::V1, VR::V5, Element::H2);  // de=5, e=6
    a.write_vrsq(VR::V3, VR::V1, VR::V6, Element::H3);  // de=6, e=7
    a.write_vrsq(VR::V3, VR::V1, VR::V7, Element::_0);  // de=7, e=8
    a.write_ori(GPR::T1, GPR::R0, 0x0100);
    a.write_sqv(VR::V2, E::_0, 0x00, GPR::T1);
    a.write_sqv(VR::V3, E::_0, 0x10, GPR::T1);
    a.write_break();

    RSP::run_and_wait(0);
    println!(
        "RSP_VRCP_ELT_LT8: vrcp=({:#010x},{:#010x},{:#010x},{:#010x}) vrsq=({:#010x},{:#010x},{:#010x},{:#010x})",
        SPMEM::read(0x100), SPMEM::read(0x104), SPMEM::read(0x108), SPMEM::read(0x10C),
        SPMEM::read(0x110), SPMEM::read(0x114), SPMEM::read(0x118), SPMEM::read(0x11C),
    );
}

fn test_rsp_single_step() {
    // Audit 1.2 #5: SP_STATUS single-step (write bit 6 = SET_SSTEP, bit 5 = CLR_SSTEP; read bit 5 = SSTEP)
    // Wait: SP_STATUS write bits:
    // 0: CLR_HALT, 1: SET_HALT, 2: CLR_BROKE, 3: CLR_INTR, 4: SET_INTR,
    // 5: CLR_SSTEP, 6: SET_SSTEP, 7: CLR_INTR_ON_BREAK, 8: SET_INTR_ON_BREAK
    let mut a = RSPAssembler::new(0);
    a.write_nop(); // 0x00
    a.write_nop(); // 0x04
    a.write_nop(); // 0x08
    a.write_nop(); // 0x0C
    a.write_break(); // 0x10

    RSP::set_status(SP_STATUS_SET_SET_HALT | SP_STATUS_SET_CLEAR_BROKE | SP_STATUS_SET_CLEAR_INTERRUPT);
    RSP::set_pc(0x000);
    // Enable SSTEP (bit 6) and clear HALT (bit 0)
    RSP::set_status((1 << 6) | SP_STATUS_SET_CLEAR_HALT);
    // Wait until HALTED
    let t0 = c0_count();
    while (RSP::status() & SP_STATUS_HALT) == 0 && c0_count().wrapping_sub(t0) < 100_000 {}
    let pc1 = RSP::pc();
    let st1 = RSP::status();
    // Clear SSTEP (bit 5) and halt cleanly
    RSP::set_status((1 << 5) | SP_STATUS_SET_SET_HALT | SP_STATUS_SET_CLEAR_BROKE);
    println!(
        "RSP_SINGLE_STEP: pc_after_1step={:#06x} st={:#06x} sstep_bit={}",
        pc1,
        st1,
        ((st1 >> 5) & 1)
    );
}

fn test_rsp_benchmarks() {
    // 1. Dual-issue benchmark: 256 iterations of 8x (ADDIU + VADD independent) = 2048 SU + 2048 VU = 4096 insns
    // Real RSP dual-issues SU+VU -> ~2048 RSP cycles (~1536 C0_COUNT ticks); N64_R2 single-issues -> ~4096+ RSP cycles!
    let mut a = RSPAssembler::new(0);
    a.write_ori(GPR::T0, GPR::R0, 256);
    // Loop target at PC=0x04 (insn index 1):
    for _ in 0..8 {
        a.write_addiu(GPR::T1, GPR::T1, 1);
        a.write_vadd(VR::V1, VR::V2, VR::V3, Element::All);
    }
    a.write_addiu(GPR::T0, GPR::T0, -1);
    a.write_bne(GPR::T0, GPR::R0, -18); // back to first ADDIU (16 insns + addiu + bne = 18)
    a.write_nop();
    a.write_break();

    let t0 = c0_count();
    RSP::run_and_wait(0);
    let dt_dual = c0_count().wrapping_sub(t0);

    // 2. VU->VU RAW dependency benchmark: 256 iterations of 8x back-to-back VADD V1, V1, V2
    // Real RSP 0-cycle forwarding -> ~2048 RSP cycles; N64_R2 3-cycle RAW stall -> ~4x slower!
    let mut b = RSPAssembler::new(0);
    b.write_ori(GPR::T0, GPR::R0, 256);
    for _ in 0..8 {
        b.write_vadd(VR::V1, VR::V1, VR::V2, Element::All);
    }
    b.write_addiu(GPR::T0, GPR::T0, -1);
    b.write_bne(GPR::T0, GPR::R0, -10);
    b.write_nop();
    b.write_break();

    let t1 = c0_count();
    RSP::run_and_wait(0);
    let dt_vu_raw = c0_count().wrapping_sub(t1);

    println!(
        "RSP_BENCH: dual_issue_ticks={} vu_raw_ticks={}",
        dt_dual, dt_vu_raw
    );
}

fn rdp_run_list(cmds: &[u64]) -> (bool, u32) {
    let mut buf = RdpCmdBuf::new();
    buf.extend(cmds);
    buf.run()
}

#[inline]
fn cmd_set_color_image(fmt: u64, siz: u64, width_m1: u64, phys: u32) -> u64 {
    (0x3Fu64 << 56) | (fmt << 53) | (siz << 51) | (width_m1 << 32) | (phys as u64 & 0x03FF_FFFF)
}
#[inline]
fn cmd_set_scissor(x0_q2: u64, y0_q2: u64, x1_q2: u64, y1_q2: u64) -> u64 {
    (0x2Du64 << 56) | (x0_q2 << 44) | (y0_q2 << 32) | (x1_q2 << 12) | y1_q2
}
#[inline]
fn cmd_fill_rect(x0_q2: u64, y0_q2: u64, x1_q2: u64, y1_q2: u64) -> u64 {
    (0x36u64 << 56) | (x1_q2 << 44) | (y1_q2 << 32) | (x0_q2 << 12) | y0_q2
}
#[inline]
fn cmd_set_other_modes(hi24: u64, lo32: u64) -> u64 {
    (0x2Fu64 << 56) | ((hi24 & 0x00FF_FFFF) << 32) | (lo32 & 0xFFFF_FFFF)
}
#[inline]
fn cmd_set_combine(hi24: u64, lo32: u64) -> u64 {
    (0x3Cu64 << 56) | ((hi24 & 0x00FF_FFFF) << 32) | (lo32 & 0xFFFF_FFFF)
}
#[inline]
fn cmd_set_prim_color(rgba: u32) -> u64 {
    (0x3Au64 << 56) | (rgba as u64)
}
#[inline]
fn cmd_set_fill_color(val: u32) -> u64 {
    (0x37u64 << 56) | (val as u64)
}
#[inline]
fn cmd_sync_pipe() -> u64 {
    0x27u64 << 56
}
#[inline]
fn cmd_sync_load() -> u64 {
    0x26u64 << 56
}
#[inline]
fn cmd_sync_full() -> u64 {
    0x29u64 << 56
}

fn test_rdp_dpc_counters() {
    // Audit 1.3 #11: Clear DPC counters, render 64x64 1-cycle rect, check DP_CLOCK/BUFBUSY/PIPEBUSY/TMEM
    unsafe {
        // Clear XBUS/FREEZE? Just clear counters: bits 9=CLR_CLOCK, 8=CLR_BUF, 7=CLR_PIPE, 6=CLR_TMEM
        mmio_wr(DP_STATUS, (1 << 9) | (1 << 8) | (1 << 7) | (1 << 6));
    }
    let cmds = [
        cmd_set_color_image(0, 3, 64 - 1, RDP_FB_PHYS as u32), // RGBA32, 64px wide
        cmd_set_scissor(0, 0, 64 << 2, 64 << 2),
        cmd_set_other_modes(0x0000_0000, 0x0000_0000), // 1-cycle mode
        // Combine: (0 - 0)*0 + PRIM -> sub_a=15(0), sub_b=15(0), mul=31(0), add=3(PRIM)
        // 1-cycle mode uses cycle-2 inputs (a1, b1, c1, d1) or both identical:
        // a0=15(55:52), c0=31(51:47), Aa0=7(46:44), Ac0=7(43:41), a1=15(40:37), c1=31(36:32)
        // b0=15(31:28), b1=15(27:24), Aa1=7(23:21), Ac1=7(20:18), d0=3(17:15), Ab0=7(14:12), Ad0=7(11:9), d1=3(8:6), Ab1=7(5:3), Ad1=7(2:0)
        cmd_set_combine(0x00FF_FFFF, 0xFFFE_7E7E), // d0=3(PRIM), d1=3(PRIM), Ad=6(1) -> wait: let's encode cleanly!
        cmd_set_prim_color(0x1122_33FF),
        cmd_fill_rect(0, 0, 64 << 2, 64 << 2),
        cmd_sync_full(),
    ];
    let (ok, dt) = rdp_run_list(&cmds);
    let clk = unsafe { mmio_rd(DP_CLOCK) };
    let buf = unsafe { mmio_rd(DP_BUFBUSY) };
    let pipe = unsafe { mmio_rd(DP_PIPEBUSY) };
    let tmem = unsafe { mmio_rd(DP_TMEM) };
    println!(
        "RDP_DPC_COUNTERS: ok={} dt={} clk={} buf={} pipe={} tmem={}",
        ok as u32, dt, clk, buf, pipe, tmem
    );
}

#[inline]
fn encode_cc_1c(a: u64, b: u64, c: u64, d: u64, aa: u64, ab: u64, ac: u64, ad: u64) -> u64 {
    let c0 = [a, b, c, d, aa, ab, ac, ad];
    encode_cc_2c(c0, c0)
}

fn test_rdp_force_blend_alpha255() {
    // Audit 1.3 #6: forceBlend=1, alpha=255, CLR_IN=red(0xFF,0,0), CLR_MEM=green(0,0xFF,0),
    // blender = (CLR_IN * A_IN + CLR_MEM * (1 - A_IN))
    // Real N64 bleeds 1/32 of green (R~0xF7, G~0x07 or similar); N64_R2 skips blending at alpha=255 -> pure red!
    let fb = MemoryMap::physical_to_uncached_mut::<u32>(RDP_FB_PHYS);
    for i in 0..64 * 16 {
        unsafe { fb.add(i).write_volatile(0x00FF_00FF) }; // Green background RGBA32
    }
    // OtherMode lo32:
    // B_M1A_0(31:30)=0(CLR_IN), B_M1A_1(29:28)=0, B_M1B_0(27:26)=0(A_IN), B_M1B_1(25:24)=0,
    // B_M2A_0(23:22)=1(CLR_MEM), B_M2A_1(21:20)=1, B_M2B_0(19:18)=0(1-A), B_M2B_1(17:16)=0
    // FORCE_BL(bit 14)=1, IM_RD(bit 6)=1
    let om_lo = (1u64 << 22) | (1u64 << 20) | (1u64 << 14) | (1u64 << 6);
    // Combine: RGB = (0-0)*0 + PRIM (a=15,b=15,c=31,d=3), A = (0-0)*0 + PRIM (aa=7,ab=7,ac=7,ad=3)
    let cc = encode_cc_1c(15, 15, 31, 3, 7, 7, 7, 3);
    let cmds = [
        cmd_set_color_image(0, 3, 64 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 64 << 2, 16 << 2),
        cmd_set_other_modes(0x0000_0000, om_lo), // 1-cycle, forceBlend=1, im_rd=1
        cc,
        cmd_set_prim_color(0xFF00_00FF), // Red, Alpha=255
        cmd_fill_rect(0, 0, 16 << 2, 16 << 2),
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);
    let px = unsafe { fb.add(64 * 4 + 4).read_volatile() };
    println!("RDP_FORCE_BLEND_A255: ok={} px={:#010x}", ok as u32, px);
}

fn test_rdp_combine_neg_k4k5() {
    // Audit 1.3 #4: SET_CONVERT with negative 9-bit signed K4 & K5
    // SET_CONVERT (0x2C): K0[53:45] K1[44:36] K2[35:27] K3[26:18] K4[17:9] K5[8:0]
    // Use K4 = -64 (9-bit signed 0x1C0), K5 = -32 (9-bit signed 0x1E0)
    // Combine: RGB = (PRIM - 0) * K5 + 0? Wait: K5 is only in C input (index 15=K5) and K4 is in B input (index 7=K4)!
    // So RGB = (PRIM - K4) * ONE? Wait: a=3(PRIM), b=7(K4), c=15(K5) or test two separate rects:
    // Rect 1: a=3(PRIM=0x80), b=7(K4=-64=0x1C0), c=15(K5=+64=0x040), d=7(0) -> (128 - (-64)) * 64/256 = 192 * 0.25 = 48 (0x30)!
    //   If K4 zero-extended (+448): (128 - 448) < 0 -> clamped 0!
    // Rect 2: a=3(PRIM=0x80), b=15(0), c=15(K5=-64=0x1C0), d=3(PRIM=0x80) -> 128*(-64/256) + 128 = 96 (0x60)!
    //   If K5 zero-extended (+448): 128*(448/256) + 128 = 352 -> saturated 0xFF!
    let fb = MemoryMap::physical_to_uncached_mut::<u32>(RDP_FB_PHYS);
    for i in 0..64 * 16 {
        unsafe { fb.add(i).write_volatile(0) };
    }
    let set_conv_k4neg = (0x2Cu64 << 56) | (0x1C0u64 << 9) | 0x040u64; // K4=-64, K5=+64
    let set_conv_k5neg = (0x2Cu64 << 56) | (0x040u64 << 9) | 0x1C0u64; // K4=+64, K5=-64
    let cc_k4 = encode_cc_1c(3, 7, 15, 7, 7, 7, 7, 6); // (PRIM - K4) * K5 + 0
    let cc_k5 = encode_cc_1c(3, 15, 15, 3, 7, 7, 7, 6); // (PRIM - 0) * K5 + PRIM
    let cmds = [
        cmd_set_color_image(0, 3, 64 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 64 << 2, 16 << 2),
        cmd_set_other_modes(0x0000_0000, 0x0000_0000),
        cmd_set_prim_color(0x8080_80FF),
        set_conv_k4neg,
        cc_k4,
        cmd_fill_rect(0, 0, 8 << 2, 8 << 2),
        cmd_sync_pipe(),
        set_conv_k5neg,
        cc_k5,
        cmd_fill_rect(16 << 2, 0, 24 << 2, 8 << 2),
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);
    let px_k4 = unsafe { fb.add(64 * 2 + 2).read_volatile() };
    let px_k5 = unsafe { fb.add(64 * 2 + 18).read_volatile() };
    println!(
        "RDP_COMBINE_NEG_K4K5: ok={} px_k4neg={:#010x} px_k5neg={:#010x}",
        ok as u32, px_k4, px_k5
    );
}

fn test_rdp_copy_mode_8b_32b() {
    // Audit 1.3 #1: Copy mode on 8-bit (I8) surface (N64_R2 Copy mode is 16-bit only!)
    // Fill 8x8 I8 texture with 0x10, 0x11, ..., 0x4F
    let tex = MemoryMap::physical_to_uncached_mut::<u8>(RDP_TEX_PHYS);
    for i in 0..64 {
        unsafe { tex.add(i).write_volatile((0x10 + i) as u8) };
    }
    let fb = MemoryMap::physical_to_uncached_mut::<u8>(RDP_FB_PHYS);
    for i in 0..64 * 8 {
        unsafe { fb.add(i).write_volatile(0xEE) };
    }
    // SetTextureImage: fmt=4(I), siz=1(8b), width_m1=7, phys=RDP_TEX_PHYS
    let set_tex_img = (0x3Du64 << 56) | (4u64 << 53) | (1u64 << 51) | (7u64 << 32) | (RDP_TEX_PHYS as u64);
    // SetTile: fmt=4(I), siz=1(8b), line=1 (8 bytes / 8 = 1), tmem=0, tile=0
    let set_tile = (0x35u64 << 56) | (4u64 << 53) | (1u64 << 51) | (1u64 << 41);
    // LoadTile: tile=0, sl=0, tl=0, sh=7<<2, th=7<<2
    let load_tile = (0x34u64 << 56) | ((7u64 << 2) << 12) | (7u64 << 2);
    // TextureRectangle (0x24): xh=7<<2, yh=7<<2, tile=0, xl=0, yl=0; word2: s=0, t=0, dsdx=4<<10 (4.0 in Copy mode), dtdy=1<<10
    let tex_rect_0 = (0x24u64 << 56) | ((7u64 << 2) << 44) | ((7u64 << 2) << 32);
    let tex_rect_1 = ((4u64 << 10) << 16) | (1u64 << 10);
    // OtherMode hi24: CYCLE_TYPE = 2 (Copy) at bits [53:52] -> hi24 bits [21:20] = 2 << 20 = 0x0020_0000
    let cmds = [
        cmd_set_color_image(4, 1, 16 - 1, RDP_FB_PHYS as u32), // I8, 16px wide
        cmd_set_scissor(0, 0, 16 << 2, 8 << 2),
        cmd_set_other_modes(0x0020_0000, 0x0000_0000), // COPY mode
        set_tex_img,
        set_tile,
        cmd_sync_load(),
        load_tile,
        cmd_sync_pipe(),
        tex_rect_0,
        tex_rect_1,
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);
    let w0 = unsafe { (fb as *const u32).add(0).read_volatile() };
    let w1 = unsafe { (fb as *const u32).add(1).read_volatile() };
    let w4 = unsafe { (fb as *const u32).add(4).read_volatile() }; // row 1 (stride 16 bytes)
    println!(
        "RDP_COPY_MODE_8B: ok={} r0=({:#010x},{:#010x}) r1_0={:#010x}",
        ok as u32, w0, w1, w4
    );
}

fn test_rdp_bench_small_rects() {
    // Benchmark 256 small 8x8 1-cycle FillRects (no SyncPipe between them)
    // Measures per-primitive drain / HyperRAM writeback penalty on N64_R2 vs Real N64!
    let mut cmds = [0u64; 264];
    let mut n = 0usize;
    cmds[n] = cmd_set_color_image(0, 3, 64 - 1, RDP_FB_PHYS as u32);
    n += 1;
    cmds[n] = cmd_set_scissor(0, 0, 64 << 2, 64 << 2);
    n += 1;
    cmds[n] = cmd_set_other_modes(0x0000_0000, 0x0000_0000);
    n += 1;
    cmds[n] = encode_cc_1c(15, 15, 31, 3, 7, 7, 7, 6);
    n += 1;
    cmds[n] = cmd_set_prim_color(0xAABB_CCFF);
    n += 1;
    for i in 0..256u64 {
        let x = (i & 7) * 8;
        let y = ((i >> 3) & 7) * 8;
        cmds[n] = cmd_fill_rect(x << 2, y << 2, (x + 8) << 2, (y + 8) << 2);
        n += 1;
    }
    cmds[n] = cmd_sync_full();
    n += 1;
    let (ok, dt) = rdp_run_list(&cmds[..n]);
    println!("RDP_BENCH_256_8X8_1C: ok={} ticks={}", ok as u32, dt);
}

const RSP_TIMEOUT_TICKS: u32 = 2_000_000;
const DP_RECOVERY_TICKS: u32 = 200_000;
const DP_STATUS_BUSY_MASK: u32 = 0x620; // START_VALID | END_VALID | PIPE_BUSY
const RDP_CMD_MAX_WORDS: usize = 2048; // 16 KiB command buffer at RDP_CMD_PHYS
const CC_PASS_COMBINED: [u64; 8] = [15, 15, 31, 0, 7, 7, 7, 6];

// Set if a DP list times out and fails bounded idle recovery, preventing later tests from
// overwriting RDP_CMD_PHYS/RDP_FB_PHYS while a wedged DP could still read or write them.
static DP_WEDGED: AtomicBool = AtomicBool::new(false);
// Set if the SP fails to reach HALT or DMA idle within timeout, preventing later RSP tests
// from overwriting IMEM/DMEM while the SP or SP DMA could still own them.
static SP_WEDGED: AtomicBool = AtomicBool::new(false);

#[inline]
fn dp_is_wedged() -> bool {
    DP_WEDGED.load(Ordering::Relaxed)
}

#[inline]
fn cmd_sync_tile() -> u64 {
    0x28u64 << 56
}

struct RdpCmdBuf {
    len: usize,
    aborted: bool,
}

impl RdpCmdBuf {
    fn new() -> Self {
        Self {
            len: 0,
            aborted: DP_WEDGED.load(Ordering::Relaxed),
        }
    }

    fn push(&mut self, word: u64) {
        if self.aborted {
            return;
        }
        assert!(self.len < RDP_CMD_MAX_WORDS);
        let dst = MemoryMap::physical_to_uncached_mut::<u64>(RDP_CMD_PHYS);
        // SAFETY: RDP_CMD_PHYS is an 8-byte-aligned 16 KiB uncached scratch buffer; assert above enforces len < 2048.
        unsafe { dst.add(self.len).write_volatile(word) };
        self.len += 1;
    }

    fn extend(&mut self, words: &[u64]) {
        for &w in words {
            self.push(w);
        }
    }

    fn run(self) -> (bool, u32) {
        if self.aborted {
            return (false, 0);
        }
        // SAFETY: MI_MODE / DP_START / DP_END are fixed N64 MMIO registers.
        unsafe { mmio_wr(MI_MODE, 1 << 11) };
        let start = RDP_CMD_PHYS as u32;
        let end = (RDP_CMD_PHYS + self.len * 8) as u32;
        let t0 = c0_count();
        // SAFETY: command buffer at RDP_CMD_PHYS[0..self.len] was written via volatile stores.
        unsafe {
            mmio_wr(DP_START, start);
            mmio_wr(DP_END, end);
        }
        let timeout = 2_000_000u32;
        loop {
            if (mi_intr() & MI_INTR_DP) != 0 {
                let dt = c0_count().wrapping_sub(t0);
                // SAFETY: MI_MODE bit 11 clears the DP interrupt latch.
                unsafe { mmio_wr(MI_MODE, 1 << 11) };
                return (true, dt);
            }
            if c0_count().wrapping_sub(t0) >= timeout {
                // Bounded recovery check: wait briefly for late FullSync or idle DP before declaring wedged.
                let r0 = c0_count();
                let mut settled = false;
                while c0_count().wrapping_sub(r0) < DP_RECOVERY_TICKS {
                    if (mi_intr() & MI_INTR_DP) != 0 {
                        // SAFETY: MI_MODE bit 11 clears the late DP interrupt latch.
                        unsafe { mmio_wr(MI_MODE, 1 << 11) };
                        settled = true;
                        break;
                    }
                    // SAFETY: DP_STATUS / DP_CURRENT are fixed N64 MMIO registers.
                    let st = unsafe { mmio_rd(DP_STATUS) };
                    let cur = unsafe { mmio_rd(DP_CURRENT) };
                    if (st & DP_STATUS_BUSY_MASK) == 0 && cur == end {
                        settled = true;
                        break;
                    }
                }
                if !settled {
                    DP_WEDGED.store(true, Ordering::Relaxed);
                }
                return (false, timeout);
            }
        }
    }
}

/// Sealed marker for primitive integer widths where every bit pattern is valid.
trait ScratchInt: Copy {}
impl ScratchInt for u8 {}
impl ScratchInt for u16 {}
impl ScratchInt for u32 {}

fn assert_scratch_range(phys: usize, idx: usize, count: usize, elem_size: usize, align: usize) {
    let off = idx.checked_mul(elem_size).expect("scratch offset overflow");
    let start = phys.checked_add(off).expect("scratch start overflow");
    let bytes = count.checked_mul(elem_size).expect("scratch size overflow");
    let end = start.checked_add(bytes).expect("scratch end overflow");
    assert!(start % align == 0);
    let in_lo_dma_z = start >= RSP_DMA_BUF_PHYS && end <= 0x002B_0000;
    let in_lo_rdp = start >= RDP_CMD_PHYS && end <= 0x0030_0000;
    let in_hi_8mb = MemoryMap::memory_size() >= 8 * 1024 * 1024
        && start >= RDP_ZBUF_HI_PHYS
        && end <= 0x0040_8000;
    assert!(in_lo_dma_z || in_lo_rdp || in_hi_8mb);
}

fn rdram_fill<T: ScratchInt>(phys: usize, count: usize, val: T) {
    assert_scratch_range(phys, 0, count, size_of::<T>(), align_of::<T>());
    let dst = MemoryMap::physical_to_uncached_mut::<T>(phys);
    for i in 0..count {
        // SAFETY: assert_scratch_range verified alignment and bounds within dedicated uncached RDRAM scratch.
        unsafe { dst.add(i).write_volatile(val) };
    }
}

fn rdram_wr<T: ScratchInt>(phys: usize, idx: usize, val: T) {
    assert_scratch_range(phys, idx, 1, size_of::<T>(), align_of::<T>());
    let dst = MemoryMap::physical_to_uncached_mut::<T>(phys);
    // SAFETY: assert_scratch_range verified alignment and bounds within dedicated uncached RDRAM scratch.
    unsafe { dst.add(idx).write_volatile(val) };
}

fn rdram_rd<T: ScratchInt>(phys: usize, idx: usize) -> T {
    assert_scratch_range(phys, idx, 1, size_of::<T>(), align_of::<T>());
    let src = MemoryMap::physical_to_uncached_mut::<T>(phys);
    // SAFETY: assert_scratch_range verified alignment and bounds; ScratchInt guarantees all bit patterns valid.
    unsafe { src.add(idx).read_volatile() }
}

fn rdram_crc32_words(phys: usize, words: usize) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for i in 0..words {
        for b in rdram_rd::<u32>(phys, i).to_be_bytes() {
            crc = crc32_step(crc, b);
        }
    }
    !crc
}

fn dmem_crc32_words(byte_offset: usize, words: usize) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for i in 0..words {
        for b in SPMEM::read(byte_offset + i * 4).to_be_bytes() {
            crc = crc32_step(crc, b);
        }
    }
    !crc
}

fn rsp_wait_halt() -> bool {
    let t0 = c0_count();
    while (RSP::status() & SP_STATUS_HALT) == 0 {
        if c0_count().wrapping_sub(t0) >= RSP_TIMEOUT_TICKS {
            RSP::set_status(SP_STATUS_SET_SET_HALT);
            SP_WEDGED.store(true, Ordering::Relaxed);
            return false;
        }
    }
    true
}

fn rsp_wait_dma() -> bool {
    let t0 = c0_count();
    while (RSP::status() & (SP_STATUS_DMA_BUSY | SP_STATUS_DMA_FULL)) != 0 {
        if c0_count().wrapping_sub(t0) >= RSP_TIMEOUT_TICKS {
            SP_WEDGED.store(true, Ordering::Relaxed);
            return false;
        }
    }
    true
}

fn sp_ensure_idle() -> bool {
    if SP_WEDGED.load(Ordering::Relaxed) {
        return false;
    }
    rsp_wait_halt() && rsp_wait_dma()
}

fn rsp_run() -> bool {
    if SP_WEDGED.load(Ordering::Relaxed) {
        return false;
    }
    RSP::start_running(0);
    rsp_wait_halt()
}

#[derive(Copy, Clone)]
struct RspStateSnap {
    ok: bool,
    acc_crc: u32,
    vco: u16,
    vcc: u16,
    vce: u8,
    div_lo: u16,
    div_hi: u16,
}

impl RspStateSnap {
    const fn failed() -> Self {
        Self {
            ok: false,
            acc_crc: 0,
            vco: 0,
            vcc: 0,
            vce: 0,
            div_lo: 0,
            div_hi: 0,
        }
    }
}

fn capture_rsp_vu_div_state() -> RspStateSnap {
    // Zero DMEM 0x200..0x29F (0x200..0x25F outputs, 0x280..0x28F zero vector for VRCPL/VRCPH).
    // Uses only V16..V21 so v1 test_rsp_ltv_addr3 (which inspects V0..V7 without pre-zeroing) is untouched.
    for i in 0..40 {
        SPMEM::write(0x200 + i * 4, 0);
    }

    let mut a = RSPAssembler::new(0);
    a.write_vsar(VR::V16, VSARAccumulator::High);
    a.write_vsar(VR::V17, VSARAccumulator::Mid);
    a.write_vsar(VR::V18, VSARAccumulator::Low);
    a.write_cfc2(CP2FlagsRegister::VCO, GPR::T0);
    a.write_cfc2(CP2FlagsRegister::VCC, GPR::T1);
    a.write_cfc2(CP2FlagsRegister::VCE, GPR::T2);
    a.write_ori(GPR::T3, GPR::R0, 0x0280);
    a.write_lqv(VR::V19, E::_0, 0, GPR::T3);
    // VRCPL with V19[0] = 0 uses persisted (DivDP=1, DivIn) if preserved, else 16-bit rcp(0)
    a.write_vrcpl(VR::V20, VR::V19, VR::V0, Element::_0);
    a.write_vrcph(VR::V21, VR::V19, VR::V0, Element::_0);
    a.write_ori(GPR::T4, GPR::R0, 0x0200);
    a.write_sqv(VR::V16, E::_0, 0x00, GPR::T4);
    a.write_sqv(VR::V17, E::_0, 0x10, GPR::T4);
    a.write_sqv(VR::V18, E::_0, 0x20, GPR::T4);
    a.write_sw(GPR::T0, GPR::T4, 0x30);
    a.write_sw(GPR::T1, GPR::T4, 0x34);
    a.write_sw(GPR::T2, GPR::T4, 0x38);
    a.write_sqv(VR::V20, E::_0, 0x40, GPR::T4);
    a.write_sqv(VR::V21, E::_0, 0x50, GPR::T4);
    a.write_break();

    let ok = rsp_run();
    let acc_crc = dmem_crc32_words(0x200, 12); // 48 bytes: ACC_H, ACC_M, ACC_L
    let vco = (SPMEM::read(0x230) & 0xFFFF) as u16;
    let vcc = (SPMEM::read(0x234) & 0xFFFF) as u16;
    let vce = (SPMEM::read(0x238) & 0xFF) as u8;
    let div_lo = (SPMEM::read(0x240) >> 16) as u16;
    let div_hi = (SPMEM::read(0x250) >> 16) as u16;

    RspStateSnap {
        ok,
        acc_crc,
        vco,
        vcc,
        vce,
        div_lo,
        div_hi,
    }
}

fn probe_rsp_boot_state() -> RspStateSnap {
    if !sp_ensure_idle() {
        return RspStateSnap::failed();
    }
    let mut snap = capture_rsp_vu_div_state();
    if !snap.ok {
        return snap;
    }
    // Clear VCO/VCC/VCE so v1 RSP tests start with clean vector flags.
    let mut a = RSPAssembler::new(0);
    a.write_ctc2(CP2FlagsRegister::VCO, GPR::R0);
    a.write_ctc2(CP2FlagsRegister::VCC, GPR::R0);
    a.write_ctc2(CP2FlagsRegister::VCE, GPR::R0);
    a.write_break();
    snap.ok = rsp_run();
    snap
}

fn arm_rsp_reset_sentinel() -> bool {
    const V1_WORDS: [u32; 4] = [0x1234_2345, 0x3456_4567, 0x5678_6789, 0x789A_0ABC];
    const V2_WORDS: [u32; 4] = [0x0003_0005, 0x0007_0009, 0x000B_000D, 0x000F_0011];
    for i in 0..4 {
        SPMEM::write(i * 4, V1_WORDS[i]);
        SPMEM::write(0x10 + i * 4, V2_WORDS[i]);
    }
    let mut a = RSPAssembler::new(0);
    a.write_ori(GPR::T0, GPR::R0, 0x0000);
    a.write_lqv(VR::V1, E::_0, 0x00, GPR::T0);
    a.write_lqv(VR::V2, E::_0, 0x10, GPR::T0);
    // Populate all 48 bits of the vector accumulator deterministically.
    a.write_vmudh(VR::V3, VR::V1, VR::V2, Element::All);
    a.write_vmadn(VR::V3, VR::V2, VR::V1, Element::All);
    // Load distinctive non-zero VCO/VCC/VCE control flags.
    a.write_ori(GPR::T1, GPR::R0, 0xA55A);
    a.write_ctc2(CP2FlagsRegister::VCO, GPR::T1);
    a.write_ori(GPR::T2, GPR::R0, 0x3C69);
    a.write_ctc2(CP2FlagsRegister::VCC, GPR::T2);
    a.write_ori(GPR::T3, GPR::R0, 0x00D3);
    a.write_ctc2(CP2FlagsRegister::VCE, GPR::T3);
    // Prime DivIn = V2[0] = 0x0003 and DivDP = 1 via VRCPH without executing VRCPL.
    a.write_vrcph(VR::V8, VR::V2, VR::V0, Element::_0);
    a.write_break();
    rsp_run()
}

fn test_rsp_dma_full_pending() {
    // Audit 1.2 #6: Pending DMA write when SP_STATUS.dmafull = 1.
    // DMA 1 (16 KiB of 0x1111_1111) keeps DMA_BUSY=1; DMA 2 targets DMEM 0x000 (0x2222_2222);
    // DMA 3 is issued while DMA_FULL=1 targeting DMEM 0x100 (0x3333_3333).
    // Outcomes: ignore -> (0x22.., 0x11..), overwrite -> (0x11.., 0x33..), stall+exec -> (0x22.., 0x33..).
    if !sp_ensure_idle() {
        println!(
            "RSP_DMA_FULL_PENDING: ok=0 active1=0 full2=0 busy2=0 full3=0 dmem0={:#010x} dmem100={:#010x} dmem200={:#010x}",
            0u32, 0u32, 0u32,
        );
        return;
    }

    let buf1 = RSP_DMA_BUF_PHYS;
    let buf2 = RSP_DMA_BUF_PHYS + 0x4000;
    let buf3 = RSP_DMA_BUF_PHYS + 0x5000;
    rdram_fill::<u32>(buf1, 4096, 0x1111_1111); // 16 KiB
    rdram_fill::<u32>(buf2, 64, 0x2222_2222);
    rdram_fill::<u32>(buf3, 64, 0x3333_3333);
    for i in 0..192 {
        SPMEM::write(i * 4, 0xAAAA_AAAA);
    }

    // DMA 1: 4 lines x 4096 bytes (skip = 0) from buf1 -> DMEM 0x000
    RSP::start_dma_cpu_to_sp(buf1 as *const u8, 0x0000, (3 << 12) | (4096 - 1));

    // Wait briefly until DMA 1 pops from pending into active (DMA_BUSY=1, DMA_FULL=0)
    let t0 = c0_count();
    while (RSP::status() & (SP_STATUS_DMA_BUSY | SP_STATUS_DMA_FULL)) != SP_STATUS_DMA_BUSY
        && c0_count().wrapping_sub(t0) < 2000
    {}
    let active1 = (RSP::status() & (SP_STATUS_DMA_BUSY | SP_STATUS_DMA_FULL)) == SP_STATUS_DMA_BUSY;

    let (full2, busy2, full3) = if active1 {
        // DMA 2: pending slot (64 bytes of 0x2222_2222 -> DMEM 0x000)
        RSP::start_dma_cpu_to_sp(buf2 as *const u8, 0x0000, 64 - 1);
        let f2 = RSP::dma_full();
        let b2 = RSP::dma_busy();
        // DMA 3: only issued when DMA_FULL=1 was actually observed (64 bytes of 0x3333_3333 -> DMEM 0x100)
        let f3 = if f2 != 0 {
            RSP::start_dma_cpu_to_sp(buf3 as *const u8, 0x0100, 64 - 1);
            RSP::dma_full()
        } else {
            0
        };
        (f2, b2, f3)
    } else {
        (0, 0, 0)
    };

    let drain_ok = rsp_wait_dma();
    let ok = active1 && full2 != 0 && busy2 != 0 && drain_ok;
    println!(
        "RSP_DMA_FULL_PENDING: ok={} active1={} full2={} busy2={} full3={} dmem0={:#010x} dmem100={:#010x} dmem200={:#010x}",
        ok as u32,
        active1 as u32,
        full2,
        busy2,
        full3,
        SPMEM::read(0x000),
        SPMEM::read(0x100),
        SPMEM::read(0x200),
    );
}

fn test_rsp_iofull() {
    // Audit 1.2 #5: SP_STATUS.iofull (bit 4) status behavior.
    if !sp_ensure_idle() {
        println!("RSP_IOFULL: ok=0 idle=0 cpu_mmio=0 rsp_mtc0=0 cpu_conc=0");
        return;
    }
    let idle = ((RSP::status() & SP_STATUS_IO_FULL) != 0) as u32;

    // Rapid CPU writes to SP DMA address regs (without triggering DMA) + immediate status poll.
    let mut cpu_mmio = 0u32;
    for i in 0..32u32 {
        RSP::set_sp_address((i & 0x3F) << 3);
        RSP::set_dram_address((RSP_DMA_BUF_PHYS as u32) + ((i & 0x3F) << 3));
        if (RSP::status() & SP_STATUS_IO_FULL) != 0 {
            cpu_mmio = 1;
        }
    }

    // RSP-side MTC0 -> MFC0 SP_STATUS loop while CPU concurrently polls SP_STATUS.
    SPMEM::write(0x000, 0);
    let mut a = RSPAssembler::new(0);
    a.write_ori(GPR::T0, GPR::R0, 128);
    a.write_ori(GPR::T1, GPR::R0, 0);
    a.write_ori(GPR::T2, GPR::R0, 0);
    // idx 3: loop head
    a.write_mtc0(CP0Register::SPAddress, GPR::T1);
    a.write_mfc0(CP0Register::SPStatus, GPR::T3);
    a.write_or(GPR::T2, GPR::T2, GPR::T3);
    a.write_addiu(GPR::T0, GPR::T0, -1);
    a.write_bne(GPR::T0, GPR::R0, -5);
    a.write_nop();
    a.write_sw(GPR::T2, GPR::R0, 0);
    a.write_break();

    RSP::start_running(0);
    let mut cpu_conc = 0u32;
    for _ in 0..64 {
        if (RSP::status() & SP_STATUS_IO_FULL) != 0 {
            cpu_conc = 1;
        }
    }
    let ok = rsp_wait_halt();
    let rsp_mtc0 = ((SPMEM::read(0x000) & SP_STATUS_IO_FULL) != 0) as u32;
    println!(
        "RSP_IOFULL: ok={} idle={} cpu_mmio={} rsp_mtc0={} cpu_conc={}",
        ok as u32, idle, cpu_mmio, rsp_mtc0, cpu_conc
    );
}

fn test_rsp_stv_unaligned() {
    // Audit 1.2 #3: Unaligned STV across addr[3:0] offsets and non-zero elements.
    if !sp_ensure_idle() {
        println!(
            "RSP_STV_UNALIGNED: ok=0 crcs=(0x00000000,0x00000000,0x00000000,0x00000000,0x00000000,0x00000000,0x00000000) off8=(0x00000000,0x00000000,0x00000000,0x00000000) off1=(0x00000000,0x00000000,0x00000000,0x00000000)"
        );
        return;
    }
    for r in 0..8usize {
        for w in 0..4usize {
            let b0 = ((r << 4) | (w * 4)) as u32;
            let b1 = ((r << 4) | (w * 4 + 1)) as u32;
            let b2 = ((r << 4) | (w * 4 + 2)) as u32;
            let b3 = ((r << 4) | (w * 4 + 3)) as u32;
            SPMEM::write(r * 16 + w * 4, (b0 << 24) | (b1 << 16) | (b2 << 8) | b3);
        }
    }

    const CASES: [(u16, E); 7] = [
        (0x00, E::_0),
        (0x08, E::_0),
        (0x01, E::_0),
        (0x02, E::_0),
        (0x07, E::_0),
        (0x08, E::_4),
        (0x03, E::_6),
    ];

    let mut crcs = [0u32; 7];
    let mut off8_words = [0u32; 4];
    let mut off1_words = [0u32; 4];
    let mut all_ok = true;

    for (idx, &(off, elem)) in CASES.iter().enumerate() {
        for i in 0..16 {
            SPMEM::write(0x100 + i * 4, 0xAAAA_AAAA);
        }
        let mut a = RSPAssembler::new(0);
        a.write_ori(GPR::T1, GPR::R0, 0x0000);
        a.write_lqv(VR::V0, E::_0, 0x00, GPR::T1);
        a.write_lqv(VR::V1, E::_0, 0x10, GPR::T1);
        a.write_lqv(VR::V2, E::_0, 0x20, GPR::T1);
        a.write_lqv(VR::V3, E::_0, 0x30, GPR::T1);
        a.write_lqv(VR::V4, E::_0, 0x40, GPR::T1);
        a.write_lqv(VR::V5, E::_0, 0x50, GPR::T1);
        a.write_lqv(VR::V6, E::_0, 0x60, GPR::T1);
        a.write_lqv(VR::V7, E::_0, 0x70, GPR::T1);
        a.write_ori(GPR::T0, GPR::R0, 0x0100 + off);
        a.write_stv(VR::V0, elem, 0, GPR::T0);
        a.write_break();

        if !rsp_run() {
            all_ok = false;
            break;
        }
        crcs[idx] = dmem_crc32_words(0x100, 16);
        if idx == 1 {
            for w in 0..4 {
                off8_words[w] = SPMEM::read(0x100 + w * 4);
            }
        } else if idx == 2 {
            for w in 0..4 {
                off1_words[w] = SPMEM::read(0x100 + w * 4);
            }
        }
    }

    println!(
        "RSP_STV_UNALIGNED: ok={} crcs=({:#010x},{:#010x},{:#010x},{:#010x},{:#010x},{:#010x},{:#010x}) off8=({:#010x},{:#010x},{:#010x},{:#010x}) off1=({:#010x},{:#010x},{:#010x},{:#010x})",
        all_ok as u32,
        crcs[0], crcs[1], crcs[2], crcs[3], crcs[4], crcs[5], crcs[6],
        off8_words[0], off8_words[1], off8_words[2], off8_words[3],
        off1_words[0], off1_words[1], off1_words[2], off1_words[3],
    );
}

fn test_rsp_reset_persistence(boot_snap: RspStateSnap) {
    // Audit 1.2 #6: Vector ACC/flags & DivSqrt state persistence across halt/PC-reset
    // and across console/core soft reset (boot_snap captured before any v1 RSP test ran;
    // sentinel is re-armed at the end so a subsequent soft reset reveals persistence).
    if !sp_ensure_idle() {
        println!(
            "RSP_RESET_PERSIST: ok=0 boot_ok={} halt_acc_crc=0x00000000 flags=(0x0000,0x0000,0x00) div=(0x0000,0x0000) boot_persisted=(0,0,0)",
            boot_snap.ok as u32,
        );
        return;
    }
    let arm1_ok = arm_rsp_reset_sentinel();
    let halt_snap = if arm1_ok {
        // Explicit software halt + status clear + PC reset before capturing state in a fresh program.
        RSP::set_status(
            SP_STATUS_SET_SET_HALT | SP_STATUS_SET_CLEAR_BROKE | SP_STATUS_SET_CLEAR_INTERRUPT,
        );
        RSP::set_pc(0x000);
        capture_rsp_vu_div_state()
    } else {
        RspStateSnap::failed()
    };
    // Re-arm sentinel and leave RSP halted for any subsequent soft-reset test.
    let arm2_ok = if halt_snap.ok {
        arm_rsp_reset_sentinel()
    } else {
        false
    };

    let boot_acc_match = (boot_snap.ok && boot_snap.acc_crc == halt_snap.acc_crc) as u32;
    let boot_flags_match = (boot_snap.ok
        && boot_snap.vco == halt_snap.vco
        && boot_snap.vcc == halt_snap.vcc
        && boot_snap.vce == halt_snap.vce) as u32;
    let boot_div_match = (boot_snap.ok
        && boot_snap.div_lo == halt_snap.div_lo
        && boot_snap.div_hi == halt_snap.div_hi) as u32;
    let ok = boot_snap.ok && arm1_ok && halt_snap.ok && arm2_ok;

    println!(
        "RSP_RESET_PERSIST: ok={} boot_ok={} halt_acc_crc={:#010x} flags=({:#06x},{:#06x},{:#04x}) div=({:#06x},{:#06x}) boot_persisted=({},{},{})",
        ok as u32,
        boot_snap.ok as u32,
        halt_snap.acc_crc,
        halt_snap.vco,
        halt_snap.vcc,
        halt_snap.vce,
        halt_snap.div_lo,
        halt_snap.div_hi,
        boot_acc_match,
        boot_flags_match,
        boot_div_match,
    );
}

#[inline]
fn cmd_set_z_image(phys: u32) -> u64 {
    (0x3Eu64 << 56) | (phys as u64 & 0x03FF_FFFF)
}

#[inline]
fn cmd_set_tex_image(fmt: u64, siz: u64, width_m1: u64, phys: u32) -> u64 {
    (0x3Du64 << 56)
        | ((fmt & 0x7) << 53)
        | ((siz & 0x3) << 51)
        | ((width_m1 & 0x3FF) << 32)
        | (phys as u64 & 0x03FF_FFFF)
}

#[inline]
fn cmd_set_tile(
    fmt: u64,
    siz: u64,
    line: u64,
    tmem: u64,
    tile: u64,
    mask_s: u64,
    mask_t: u64,
) -> u64 {
    (0x35u64 << 56)
        | ((fmt & 0x7) << 53)
        | ((siz & 0x3) << 51)
        | ((line & 0x1FF) << 41)
        | ((tmem & 0x1FF) << 32)
        | ((tile & 0x7) << 24)
        | ((mask_t & 0xF) << 14)
        | ((mask_s & 0xF) << 4)
}

#[inline]
fn cmd_tile_range(op: u64, tile: u64, sl_q2: u64, tl_q2: u64, sh_q2: u64, th_q2: u64) -> u64 {
    (op << 56)
        | ((sl_q2 & 0xFFF) << 44)
        | ((tl_q2 & 0xFFF) << 32)
        | ((tile & 0x7) << 24)
        | ((sh_q2 & 0xFFF) << 12)
        | (th_q2 & 0xFFF)
}

#[inline]
fn cmd_set_tile_size(tile: u64, sl_q2: u64, tl_q2: u64, sh_q2: u64, th_q2: u64) -> u64 {
    cmd_tile_range(0x32, tile, sl_q2, tl_q2, sh_q2, th_q2)
}

#[inline]
fn cmd_load_tile(tile: u64, sl_q2: u64, tl_q2: u64, sh_q2: u64, th_q2: u64) -> u64 {
    cmd_tile_range(0x34, tile, sl_q2, tl_q2, sh_q2, th_q2)
}

#[inline]
fn cmd_load_tlut(tile: u64, sl_q2: u64, tl_q2: u64, sh_q2: u64, th_q2: u64) -> u64 {
    cmd_tile_range(0x30, tile, sl_q2, tl_q2, sh_q2, th_q2)
}

#[inline]
fn cmd_set_blend_color(rgba: u32) -> u64 {
    (0x39u64 << 56) | (rgba as u64)
}

#[inline]
fn cmd_set_env_color(rgba: u32) -> u64 {
    (0x3Bu64 << 56) | (rgba as u64)
}

#[inline]
fn cmd_set_prim_depth(z: u16, dz: u16) -> u64 {
    (0x2Eu64 << 56) | (((z & 0x7FFF) as u64) << 16) | (dz as u64)
}

#[inline]
fn cmd_set_convert(k0: i16, k1: i16, k2: i16, k3: i16, k4: i16, k5: i16) -> u64 {
    (0x2Cu64 << 56)
        | (((k0 as u64) & 0x1FF) << 45)
        | (((k1 as u64) & 0x1FF) << 36)
        | (((k2 as u64) & 0x1FF) << 27)
        | (((k3 as u64) & 0x1FF) << 18)
        | (((k4 as u64) & 0x1FF) << 9)
        | ((k5 as u64) & 0x1FF)
}

#[inline]
fn cmd_set_key_gb(
    width_g: u16,
    width_b: u16,
    center_g: u8,
    scale_g: u8,
    center_b: u8,
    scale_b: u8,
) -> u64 {
    (0x2Au64 << 56)
        | (((width_g & 0xFFF) as u64) << 44)
        | (((width_b & 0xFFF) as u64) << 32)
        | ((center_g as u64) << 24)
        | ((scale_g as u64) << 16)
        | ((center_b as u64) << 8)
        | (scale_b as u64)
}

#[inline]
fn cmd_set_key_r(width_r: u16, center_r: u8, scale_r: u8) -> u64 {
    (0x2Bu64 << 56)
        | (((width_r & 0xFFF) as u64) << 16)
        | ((center_r as u64) << 8)
        | (scale_r as u64)
}

#[inline]
fn cmd_tex_rect_words(
    x0_q2: u64,
    y0_q2: u64,
    x1_q2: u64,
    y1_q2: u64,
    tile: u64,
    s: i16,
    t: i16,
    dsdx: i16,
    dtdy: i16,
) -> [u64; 2] {
    let w0 = (0x24u64 << 56)
        | ((x1_q2 & 0xFFF) << 44)
        | ((y1_q2 & 0xFFF) << 32)
        | ((tile & 0x7) << 24)
        | ((x0_q2 & 0xFFF) << 12)
        | (y0_q2 & 0xFFF);
    let w1 = (((s as u16) as u64) << 48)
        | (((t as u16) as u64) << 32)
        | (((dsdx as u16) as u64) << 16)
        | ((dtdy as u16) as u64);
    [w0, w1]
}

#[inline]
fn encode_cc_2c(c0: [u64; 8], c1: [u64; 8]) -> u64 {
    let [a0, b0, m0, d0, aa0, ab0, ac0, ad0] = c0;
    let [a1, b1, m1, d1, aa1, ab1, ac1, ad1] = c1;
    let hi = ((a0 & 0xF) << 20)
        | ((m0 & 0x1F) << 15)
        | ((aa0 & 0x7) << 12)
        | ((ac0 & 0x7) << 9)
        | ((a1 & 0xF) << 5)
        | (m1 & 0x1F);
    let lo = ((b0 & 0xF) << 28)
        | ((b1 & 0xF) << 24)
        | ((aa1 & 0x7) << 21)
        | ((ac1 & 0x7) << 18)
        | ((d0 & 0x7) << 15)
        | ((ab0 & 0x7) << 12)
        | ((ad0 & 0x7) << 9)
        | ((d1 & 0x7) << 6)
        | ((ab1 & 0x7) << 3)
        | (ad1 & 0x7);
    cmd_set_combine(hi, lo)
}

struct TexTriBox {
    x0: u64,
    x1: u64,
    y1: u64,
    lft: bool,
    max_lod: u64,
    s0: i16,
    t0: i16,
    dsdx: i16,
    dsdy: i16,
    dtdy: i16,
}

impl TexTriBox {
    fn words(&self) -> [u64; 12] {
        let (xh, xm_xl) = if self.lft {
            (self.x0, self.x1)
        } else {
            (self.x1, self.x0)
        };
        let w0 = (0x0Au64 << 56)
            | ((self.lft as u64) << 55)
            | ((self.max_lod & 0x7) << 51)
            | (((self.y1 << 2) & 0x3FFF) << 32)
            | (((self.y1 << 2) & 0x3FFF) << 16);
        [
            w0,
            xm_xl << 48, // XL (s15.16), DXLDy = 0
            xh << 48,    // XH (s15.16), DXHDy = 0
            xm_xl << 48, // XM (s15.16), DXMDy = 0
            (((self.s0 as u16) as u64) << 48)
                | (((self.t0 as u16) as u64) << 32)
                | (0x7FFFu64 << 16),
            ((self.dsdx as u16) as u64) << 48,
            0,
            0,
            (((self.dsdy as u16) as u64) << 48) | (((self.dtdy as u16) as u64) << 32),
            (((self.dsdy as u16) as u64) << 48) | (((self.dtdy as u16) as u64) << 32),
            0,
            0,
        ]
    }
}

fn test_rdp_chroma_key() {
    // Audit 1.3 #2: Chroma Key (OtherMode.key = 1) with SET_KEYR / SET_KEYGB.
    // 16x4 RGBA32 FB pre-filled green; blender mixes BLEND_COLOR(red) with CLR_MEM(green) via key alpha.
    // Real RDP key_c = clamp((width_c << 4) - |(PRIM - center_c) * scale_c + 0x80|, 0, 255).
    // With width=0x016 (352), center=0x80, scale=0x10 (16):
    //   diff=0 (0x80)  -> 352 - 128        = 224 (0xE0, distinct from PRIM_A=0xFF)
    //   diff=6 (0x86)  -> 352 - (96 + 128) = 128 (0x80, mid-range partial alpha)
    //   diff=64 (0xC0) -> 352 - (1024+128) -> 0  (0x00, clamped)
    if dp_is_wedged() {
        println!("RDP_CHROMA_KEY: ok=0 crc=0x00000000 s0=0x00000000 s1=0x00000000 s2=0x00000000 s3=0x00000000");
        return;
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 16 * 4, 0x00FF_00FF);

    let om_hi_key = (1u64 << 8) | (3u64 << 6); // key = 1, rgbDitherSel = none
    // P = CLR_BL(2), A = A_IN(0), M = CLR_MEM(1), B = 1-A(0), forceBlend=1, imageRead=1
    let om_lo_blend = (2u64 << 30) | (2u64 << 28) | (1u64 << 22) | (1u64 << 20) | (1u64 << 14) | (1u64 << 6);
    let om_lo_acmp = om_lo_blend | 1; // + alphaCompare = 1
    // RGB = (PRIM - KEYCENTER) * KEYSCALE + 0; A = PRIM (0xFF, ignored when key=1 works)
    let cc = encode_cc_1c(3, 6, 6, 7, 7, 7, 7, 3);

    let cmds = [
        cmd_set_color_image(0, 3, 16 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 16 << 2, 4 << 2),
        cmd_set_key_r(0x016, 0x80, 0x10),
        cmd_set_key_gb(0x016, 0x016, 0x80, 0x10, 0x80, 0x10),
        cmd_set_blend_color(0xFF00_0080), // red blend color, alpha threshold 0x80
        cc,
        cmd_set_other_modes(om_hi_key, om_lo_blend),
        // Strip 0: exact key center -> key_alpha = 224 (0xE0)
        cmd_set_prim_color(0x8080_80FF),
        cmd_fill_rect(0, 0, 4 << 2, 4 << 2),
        // Strip 1: moderate R distance (diff=6) -> partial key_alpha = 128 (0x80)
        cmd_set_prim_color(0x8680_80FF),
        cmd_fill_rect(4 << 2, 0, 8 << 2, 4 << 2),
        // Strip 2: large R distance (diff=64) -> clamped key_alpha = 0
        cmd_set_prim_color(0xC080_80FF),
        cmd_fill_rect(8 << 2, 0, 12 << 2, 4 << 2),
        // Strip 3: large R distance + alphaCompare (blend_A=0x80) -> discarded if key=1 works
        cmd_sync_pipe(),
        cmd_set_other_modes(om_hi_key, om_lo_acmp),
        cmd_set_prim_color(0xC080_80FF),
        cmd_fill_rect(12 << 2, 0, 16 << 2, 4 << 2),
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);
    let crc = rdram_crc32_words(RDP_FB_PHYS, 16 * 4);
    println!(
        "RDP_CHROMA_KEY: ok={} crc={:#010x} s0={:#010x} s1={:#010x} s2={:#010x} s3={:#010x}",
        ok as u32,
        crc,
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 1),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 5),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 9),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 13),
    );
}

fn test_rdp_1c_lod_dy() {
    // Audit 1.3 #3: 1-cycle LOD dS/dY and dT/dY vs 2-cycle reference.
    // Outputs LOD_FRAC directly into RGB via (ONE - ZERO) * LOD_FRAC + ZERO.
    if dp_is_wedged() {
        println!("RDP_1C_LOD_DY: ok=0 crc=0x00000000 c1_dsdy=0x00000000 c1_dtdy=0x00000000 c2_dsdy=0x00000000 c2_dtdy=0x00000000");
        return;
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 32 * 8, 0);

    let om_1c_lod = (1u64 << 16) | (3u64 << 6); // cycleType=0, texLod=1, perspTex=0, rgbDither=none
    let om_2c_lod = (1u64 << 20) | (1u64 << 16) | (3u64 << 6); // cycleType=1, texLod=1
    let cc_lod = [6, 15, 13, 7, 7, 7, 7, 6];
    let cc_1c = encode_cc_2c(cc_lod, cc_lod);
    let cc_2c = encode_cc_2c(cc_lod, CC_PASS_COMBINED);

    let lod_tri = |x0: u64, x1: u64, dsdy: i16, dtdy: i16| {
        TexTriBox { x0, x1, y1: 8, lft: true, max_lod: 4, s0: 0x0200, t0: 0x0200, dsdx: 0, dsdy, dtdy }
            .words()
    };

    let mut cmds = RdpCmdBuf::new();
    cmds.push(cmd_set_color_image(0, 3, 32 - 1, RDP_FB_PHYS as u32));
    cmds.push(cmd_set_scissor(0, 0, 32 << 2, 8 << 2));
    cmds.push(cmd_set_prim_color(0xFFFF_FFFF));
    cmds.push(cmd_set_other_modes(om_1c_lod, 0));
    cmds.push(cc_1c);
    cmds.extend(&lod_tri(0, 8, 48, 0));
    cmds.extend(&lod_tri(8, 16, 0, 88));
    cmds.push(cmd_sync_pipe());
    cmds.push(cmd_set_other_modes(om_2c_lod, 0));
    cmds.push(cc_2c);
    cmds.extend(&lod_tri(16, 24, 48, 0));
    cmds.extend(&lod_tri(24, 32, 0, 88));
    cmds.push(cmd_sync_full());

    let (ok, _) = cmds.run();
    let crc = rdram_crc32_words(RDP_FB_PHYS, 32 * 8);
    println!(
        "RDP_1C_LOD_DY: ok={} crc={:#010x} c1_dsdy={:#010x} c1_dtdy={:#010x} c2_dsdy={:#010x} c2_dtdy={:#010x}",
        ok as u32,
        crc,
        rdram_rd::<u32>(RDP_FB_PHYS, 32 * 2 + 2),
        rdram_rd::<u32>(RDP_FB_PHYS, 32 * 2 + 10),
        rdram_rd::<u32>(RDP_FB_PHYS, 32 * 2 + 18),
        rdram_rd::<u32>(RDP_FB_PHYS, 32 * 2 + 26),
    );
}

fn test_rdp_yuv_and_bilerp() {
    // Audit 1.3 #5:
    // Part A: 2-cycle filtered YUV (biLerp0=1, biLerp1=0, convertOne=1, sampleType=1).
    if dp_is_wedged() {
        println!("RDP_YUV_FILTCONV: ok=0 crc=0x00000000 p00=0x00000000 p11=0x00000000 p22=0x00000000");
        println!("RDP_BILERP01: ok=0 b01_c0=0x00000000 b01_c1=0x00000000 b10_c0=0x00000000 b10_c1=0x00000000 crc=0x00000000");
        return;
    }
    for row in 0..4usize {
        let pair = if (row & 1) == 0 {
            0x3020_D0E0u32 // U=0x30, Y0=0x20, V=0xD0, Y1=0xE0
        } else {
            0xD0E0_3020u32 // U=0xD0, Y0=0xE0, V=0x30, Y1=0x20
        };
        for col in 0..4usize {
            rdram_wr::<u32>(RDP_TEX_PHYS, row * 4 + col, pair);
        }
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 8 * 8, 0);

    // 2-cycle + sampleType(13) + biLerp0(11) + convertOne(9) + rgbDither=none(7:6=3); biLerp1=0
    let om_yuv = (1u64 << 20) | (1u64 << 13) | (1u64 << 11) | (1u64 << 9) | (3u64 << 6);
    // Cycle 0 = TEXEL1 (cycle-1 converted RGB), Cycle 1 = COMBINED
    let cc_t1 = encode_cc_2c([15, 15, 31, 2, 7, 7, 7, 6], CC_PASS_COMBINED);
    let tr_yuv = cmd_tex_rect_words(0, 0, 8 << 2, 8 << 2, 0, 0, 0, 0x0200, 0x0200);
    let cmds_yuv = [
        cmd_set_color_image(0, 3, 8 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 8 << 2, 8 << 2),
        cmd_set_convert(175, -43, -89, 222, 0, 0),
        cmd_set_tex_image(1, 2, 8 - 1, RDP_TEX_PHYS as u32), // YUV 16b, 8px wide
        cmd_set_tile(1, 2, 1, 0, 0, 3, 2),
        cmd_set_tile(1, 2, 1, 0, 1, 3, 2),
        cmd_sync_load(),
        cmd_load_tile(0, 0, 0, 7 << 2, 3 << 2),
        cmd_set_tile_size(0, 0, 0, 7 << 2, 3 << 2),
        cmd_set_tile_size(1, 0, 0, 7 << 2, 3 << 2),
        cmd_sync_pipe(),
        cmd_set_other_modes(om_yuv, 0),
        cc_t1,
        tr_yuv[0],
        tr_yuv[1],
        cmd_sync_full(),
    ];
    let (ok_yuv, _) = rdp_run_list(&cmds_yuv);
    let yuv_crc = rdram_crc32_words(RDP_FB_PHYS, 8 * 8);
    println!(
        "RDP_YUV_FILTCONV: ok={} crc={:#010x} p00={:#010x} p11={:#010x} p22={:#010x}",
        ok_yuv as u32,
        yuv_crc,
        rdram_rd::<u32>(RDP_FB_PHYS, 0),
        rdram_rd::<u32>(RDP_FB_PHYS, 8 + 1),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 2),
    );

    if !ok_yuv {
        println!("RDP_BILERP01: ok=0 b01_c0=0x00000000 b01_c1=0x00000000 b10_c0=0x00000000 b10_c1=0x00000000 crc=0x00000000");
        return;
    }

    // Part B: biLerp0 / biLerp1 matrix in 2-cycle RGBA16 mode (convertOne = 0, sampleType = 1).
    for y in 0..4usize {
        for x in 0..4usize {
            let px = if ((x ^ y) & 1) == 0 { 0xF801u16 } else { 0x003Fu16 }; // Red / Blue checker
            rdram_wr::<u16>(RDP_TEX_PHYS, y * 4 + x, px);
        }
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 16 * 4, 0);

    let om_b01 = (1u64 << 20) | (1u64 << 13) | (1u64 << 10) | (3u64 << 6); // biLerp0=0, biLerp1=1
    let om_b10 = (1u64 << 20) | (1u64 << 13) | (1u64 << 11) | (3u64 << 6); // biLerp0=1, biLerp1=0
    let cc_t0 = encode_cc_2c([15, 15, 31, 1, 7, 7, 7, 6], CC_PASS_COMBINED);
    let tr0 = cmd_tex_rect_words(0, 0, 4 << 2, 4 << 2, 0, 0, 0, 0x0200, 0x0200);
    let tr1 = cmd_tex_rect_words(4 << 2, 0, 8 << 2, 4 << 2, 0, 0, 0, 0x0200, 0x0200);
    let tr2 = cmd_tex_rect_words(8 << 2, 0, 12 << 2, 4 << 2, 0, 0, 0, 0x0200, 0x0200);
    let tr3 = cmd_tex_rect_words(12 << 2, 0, 16 << 2, 4 << 2, 0, 0, 0, 0x0200, 0x0200);

    let cmds_bl = [
        cmd_set_color_image(0, 3, 16 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 16 << 2, 4 << 2),
        cmd_set_tex_image(0, 2, 4 - 1, RDP_TEX_PHYS as u32), // RGBA16, 4px wide
        cmd_set_tile(0, 2, 1, 0, 0, 2, 2),
        cmd_set_tile(0, 2, 1, 0, 1, 2, 2),
        cmd_sync_load(),
        cmd_load_tile(0, 0, 0, 3 << 2, 3 << 2),
        cmd_set_tile_size(0, 0, 0, 3 << 2, 3 << 2),
        cmd_set_tile_size(1, 0, 0, 3 << 2, 3 << 2),
        cmd_sync_pipe(),
        cmd_set_other_modes(om_b01, 0),
        cc_t0,
        tr0[0],
        tr0[1],
        cmd_sync_pipe(),
        cc_t1,
        tr1[0],
        tr1[1],
        cmd_sync_pipe(),
        cmd_set_other_modes(om_b10, 0),
        cc_t0,
        tr2[0],
        tr2[1],
        cmd_sync_pipe(),
        cc_t1,
        tr3[0],
        tr3[1],
        cmd_sync_full(),
    ];
    let (ok_bl, _) = rdp_run_list(&cmds_bl);
    let bl_crc = rdram_crc32_words(RDP_FB_PHYS, 16 * 4);
    println!(
        "RDP_BILERP01: ok={} b01_c0={:#010x} b01_c1={:#010x} b10_c0={:#010x} b10_c1={:#010x} crc={:#010x}",
        ok_bl as u32,
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 1),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 5),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 9),
        rdram_rd::<u32>(RDP_FB_PHYS, 16 + 13),
        bl_crc,
    );
}

fn test_rdp_noise_levels() {
    // Audit 1.3 #4: Combiner NOISE (3-bit 8 levels on real N64 vs 2-bit 4 levels on N64_R2).
    // Real RDP NOISE is 9-bit (n << 6) | 0x20 spanning [-96..+352] after combiner sign-extension.
    // Scaling by PRIM=0x80 (0.5) + ENV=0x40 (+64) maps all 8 levels cleanly into {0x10..0xF0}
    // without negative clamping or white saturation (one per top-3-bit bin -> top3_mask=0xFF).
    if dp_is_wedged() {
        println!("RDP_NOISE_LEVELS: ok=0 distinct=0 top3_mask=0x00 min=0x00 max=0x00 vals_crc=0x00000000");
        return;
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 64 * 64, 0);
    let cc = encode_cc_1c(7, 15, 3, 5, 7, 7, 7, 6); // (NOISE - 0) * PRIM(0x80) + ENV(0x40)
    let cmds = [
        cmd_set_color_image(0, 3, 64 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 64 << 2, 64 << 2),
        cmd_set_other_modes(3u64 << 6, 0), // 1-cycle, rgbDitherSel = none
        cmd_set_prim_color(0x8080_80FF),
        cmd_set_env_color(0x4040_40FF),
        cc,
        cmd_fill_rect(0, 0, 64 << 2, 64 << 2),
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);

    let mut seen = [false; 256];
    for i in 0..64 * 64 {
        let r = (rdram_rd::<u32>(RDP_FB_PHYS, i) >> 24) as usize;
        seen[r] = true;
    }
    let mut distinct = 0u32;
    let mut top3_mask = 0u8;
    let mut min_v = 255u8;
    let mut max_v = 0u8;
    let mut vals_crc = 0xFFFF_FFFFu32;
    for (v, &hit) in seen.iter().enumerate() {
        if hit {
            let b = v as u8;
            distinct += 1;
            top3_mask |= 1u8 << (b >> 5);
            if b < min_v {
                min_v = b;
            }
            if b > max_v {
                max_v = b;
            }
            vals_crc = crc32_step(vals_crc, b);
        }
    }
    println!(
        "RDP_NOISE_LEVELS: ok={} distinct={} top3_mask={:#04x} min={:#04x} max={:#04x} vals_crc={:#010x}",
        ok as u32,
        distinct,
        top3_mask,
        min_v,
        max_v,
        !vals_crc,
    );
}

fn test_rdp_tlut_edge_cases() {
    // Audit 1.3 #7: TLUT bank mirroring (TMEM banks 4..7) + non-16-bit LoadTLUT (8-bit & 32-bit).
    // Sub-case A: Populate upper TMEM (0x100) via LoadTile with 4 distinct colors across the
    // 4 16-bit lanes of each 64-bit TMEM line (banks 4,5,6,7 = Red, Green, Blue, White),
    // then sample a CI8 texture with enTlut=1 and bilinear filtering at fractional coords.
    if dp_is_wedged() {
        println!("RDP_TLUT_EDGE: ok=0 bank_px=0x00000000 bank_crc=0x00000000 lut8_crc=0x00000000 lut32_crc=0x00000000 lut8_p0=0x00000000 lut32_p0=0x00000000");
        return;
    }
    for i in 0..16usize {
        rdram_wr::<u8>(RDP_TEX_PHYS, i, (i & 3) as u8);
    }
    const BANK_COLORS: [u16; 4] = [0xF801, 0x07C1, 0x003F, 0xFFFF];
    for row in 0..4usize {
        for lane in 0..4usize {
            rdram_wr::<u16>(RDP_TLUT_PHYS, row * 4 + lane, BANK_COLORS[lane]);
        }
    }
    rdram_fill::<u32>(RDP_FB_PHYS, 8 * 4, 0);

    let om_bank = (1u64 << 15) | (1u64 << 13) | (1u64 << 11) | (1u64 << 10) | (3u64 << 6); // enTlut=1, sampleType=1, biLerp0/1=1
    let cc_tex = encode_cc_1c(15, 15, 31, 1, 7, 7, 7, 6);
    let tr_bank = cmd_tex_rect_words(0, 0, 8 << 2, 4 << 2, 0, 0, 0, 0x0200, 0x0200);
    let cmds_bank = [
        cmd_set_color_image(0, 3, 8 - 1, RDP_FB_PHYS as u32),
        cmd_set_scissor(0, 0, 8 << 2, 4 << 2),
        cmd_set_tex_image(2, 1, 4 - 1, RDP_TEX_PHYS as u32), // CI8, 4px wide
        cmd_set_tile(2, 1, 1, 0, 0, 2, 2),
        cmd_sync_load(),
        cmd_load_tile(0, 0, 0, 3 << 2, 3 << 2),
        cmd_set_tile_size(0, 0, 0, 3 << 2, 3 << 2),
        // Load 4x4 RGBA16 directly into TMEM 0x100 (banks 4..7) without quadruplicating
        cmd_set_tex_image(0, 2, 4 - 1, RDP_TLUT_PHYS as u32),
        cmd_set_tile(0, 2, 1, 0x100, 1, 0, 0),
        cmd_sync_load(),
        cmd_load_tile(1, 0, 0, 3 << 2, 3 << 2),
        cmd_sync_pipe(),
        cmd_set_other_modes(om_bank, 0),
        cc_tex,
        tr_bank[0],
        tr_bank[1],
        cmd_sync_full(),
    ];
    let (ok_bank, _) = rdp_run_list(&cmds_bank);
    if !ok_bank {
        println!("RDP_TLUT_EDGE: ok=0 bank_px=0x00000000 bank_crc=0x00000000 lut8_crc=0x00000000 lut32_crc=0x00000000 lut8_p0=0x00000000 lut32_p0=0x00000000");
        return;
    }
    let bank_crc = rdram_crc32_words(RDP_FB_PHYS, 8 * 4);
    let bank_px = rdram_rd::<u32>(RDP_FB_PHYS, 8 + 1);

    // Sub-cases B & C: LoadTLUT with non-16-bit SetTextureImage size (8-bit and 32-bit).
    // Prepare 16x1 CI8 ramp [0..15] at RDP_TEX_PHYS and 32 distinct RGBA5551 entries at RDP_TLUT_PHYS.
    for i in 0..16usize {
        rdram_wr::<u8>(RDP_TEX_PHYS, i, i as u8);
    }
    for i in 0..32usize {
        let r = ((i * 5 + 3) & 31) as u16;
        let g = ((i * 9 + 7) & 31) as u16;
        let b = ((i * 13 + 11) & 31) as u16;
        rdram_wr::<u16>(RDP_TLUT_PHYS, i, (r << 11) | (g << 6) | (b << 1) | 1);
    }
    // 2048-byte zero buffer at RDP_TLUT_PHYS + 0x1000 to scrub all 256 upper-TMEM entries (0x100..0x1FF).
    let tlut_zero_phys = RDP_TLUT_PHYS + 0x1000;
    rdram_fill::<u32>(tlut_zero_phys, 512, 0);

    let run_loadtlut_siz = |tex_siz: u64| -> (bool, u32, u32) {
        rdram_fill::<u32>(RDP_FB_PHYS, 16, 0);
        let om_pt = (1u64 << 15) | (3u64 << 6); // enTlut=1, sampleType=0 (point)
        let tr = cmd_tex_rect_words(0, 0, 16 << 2, 1 << 2, 0, 0, 0, 0x0400, 0x0400);
        let cmds = [
            cmd_set_color_image(0, 3, 16 - 1, RDP_FB_PHYS as u32),
            cmd_set_scissor(0, 0, 16 << 2, 1 << 2),
            // Scrub all 256 upper-TMEM palette entries (0x100..0x1FF = 64 rows x 16 RGBA16 = 2048 B) on tile 2
            cmd_set_tex_image(0, 2, 16 - 1, tlut_zero_phys as u32),
            cmd_set_tile(0, 2, 4, 0x100, 2, 0, 0),
            cmd_sync_load(),
            cmd_load_tile(2, 0, 0, 15 << 2, 63 << 2),
            cmd_sync_tile(),
            // Non-16-bit LoadTLUT (siz = 8b or 32b) into TMEM 0x100 on tile 1 BEFORE loading CI8 ramp
            cmd_set_tex_image(0, tex_siz, 16 - 1, RDP_TLUT_PHYS as u32),
            cmd_set_tile(0, 2, 0, 0x100, 1, 0, 0),
            cmd_sync_load(),
            cmd_load_tlut(1, 0, 0, 15 << 2, 0),
            // Load 16x1 CI8 ramp into disjoint lower-half TMEM 0x080 so 32-bit LoadTLUT cannot corrupt it
            cmd_set_tex_image(2, 1, 16 - 1, RDP_TEX_PHYS as u32),
            cmd_set_tile(2, 1, 2, 0x080, 0, 4, 0),
            cmd_sync_load(),
            cmd_load_tile(0, 0, 0, 15 << 2, 0),
            cmd_set_tile_size(0, 0, 0, 15 << 2, 0),
            cmd_sync_pipe(),
            cmd_set_other_modes(om_pt, 0),
            cc_tex,
            tr[0],
            tr[1],
            cmd_sync_full(),
        ];
        let (ok, _) = rdp_run_list(&cmds);
        (ok, rdram_crc32_words(RDP_FB_PHYS, 16), rdram_rd::<u32>(RDP_FB_PHYS, 0))
    };

    let (ok8, lut8_crc, lut8_p0) = run_loadtlut_siz(1);
    let (ok32, lut32_crc, lut32_p0) = if ok8 { run_loadtlut_siz(3) } else { (false, 0, 0) };
    println!(
        "RDP_TLUT_EDGE: ok={} bank_px={:#010x} bank_crc={:#010x} lut8_crc={:#010x} lut32_crc={:#010x} lut8_p0={:#010x} lut32_p0={:#010x}",
        (ok8 && ok32) as u32,
        bank_px,
        bank_crc,
        lut8_crc,
        lut32_crc,
        lut8_p0,
        lut32_p0,
    );
}

fn test_rdp_fill16_unaligned_cvg() {
    // Audit 1.3 #8: Unaligned 16-bit FillRectangle clobbers neighboring 9th-bit coverage in the same 4-pixel qword.
    // Pass 1: Fill whole 16x4 RGBA5551 FB with alpha=1 (cvg = 0b111 everywhere).
    // Pass 2: Unaligned FillRect x=1..2 with alpha=0 (should NOT alter x=0 or x=3 9th-bit coverage).
    // Pass 3: 1-cycle blend with IM_RD=1, P=CLR_IN(0)*ZERO + M=CLR_BL(white)*A_MEM to visualize cvgFB into RGB5551.
    if dp_is_wedged() {
        println!("RDP_FILL16_UNALIGN_CVG: ok=0 crc=0x00000000 p0=0x0000 p1=0x0000 p2=0x0000 p3=0x0000 p8=0x0000");
        return;
    }
    rdram_fill::<u16>(RDP_FB_PHYS, 16 * 4, 0);

    let om_fill = (3u64 << 20) | (3u64 << 6); // cycleType = Fill
    let om_1c = 3u64 << 6; // cycleType = 1C, rgbDither = none
    // M1A=0(CLR_IN), M1B=3(ZERO), M2A=2(CLR_BL), M2B=1(A_MEM), forceBlend=1(14), imageRead=1(6)
    let om_lo_cvg = (3u64 << 26)
        | (3u64 << 24)
        | (2u64 << 22)
        | (2u64 << 20)
        | (1u64 << 18)
        | (1u64 << 16)
        | (1u64 << 14)
        | (1u64 << 6);
    let cc_black = encode_cc_1c(15, 15, 31, 7, 7, 7, 7, 6);

    let cmds = [
        cmd_set_color_image(0, 2, 16 - 1, RDP_FB_PHYS as u32), // RGBA16, 16px wide
        cmd_set_scissor(0, 0, 16 << 2, 4 << 2),
        cmd_set_other_modes(om_fill, 0),
        cmd_set_fill_color(0xFFFF_FFFF),
        cmd_fill_rect(0, 0, 15 << 2, 3 << 2),
        cmd_sync_pipe(),
        cmd_set_fill_color(0x0000_0000),
        cmd_fill_rect(1 << 2, 0, 2 << 2, 3 << 2), // unaligned x=1..2 inside qword x=0..3
        cmd_sync_pipe(),
        cmd_set_other_modes(om_1c, om_lo_cvg),
        cmd_set_blend_color(0xFFFF_FFFF),
        cc_black,
        cmd_fill_rect(0, 0, 16 << 2, 4 << 2),
        cmd_sync_full(),
    ];
    let (ok, _) = rdp_run_list(&cmds);
    let crc = rdram_crc32_words(RDP_FB_PHYS, (16 * 4) / 2);
    println!(
        "RDP_FILL16_UNALIGN_CVG: ok={} crc={:#010x} p0={:#06x} p1={:#06x} p2={:#06x} p3={:#06x} p8={:#06x}",
        ok as u32,
        crc,
        rdram_rd::<u16>(RDP_FB_PHYS, 16 + 0),
        rdram_rd::<u16>(RDP_FB_PHYS, 16 + 1),
        rdram_rd::<u16>(RDP_FB_PHYS, 16 + 2),
        rdram_rd::<u16>(RDP_FB_PHYS, 16 + 3),
        rdram_rd::<u16>(RDP_FB_PHYS, 16 + 8),
    );
}

fn test_rdp_dither_modes() {
    // Audit 1.3 #10: RGB dither modes (Magic Square=00, Bayer=01, Off=11) on 16-bit RGBA5551.
    // With PRIM=(0x41,0x81,0xC1) (low 3 bits = 1), Magic Square & Bayer round up 2/16 pixels each
    // and Off rounds up 0/16; buggy DISABLEDITHER=1 (ditherColor=000) rounds up 16/16!
    if dp_is_wedged() {
        println!("RDP_DITHER_MODES: ok=0 ms1_crc=0x00000000 by1_crc=0x00000000 off1_crc=0x00000000 ms4_crc=0x00000000 up=(0,0,0,0)");
        return;
    }
    const DITHER_STRIPS: [(u64, u32); 4] = [
        (0, 0x4181_C1FF), // Magic Square (00), low3 = 1
        (1, 0x4181_C1FF), // Bayer (01), low3 = 1
        (3, 0x4181_C1FF), // No Dither (11), low3 = 1
        (0, 0x4484_C4FF), // Magic Square (00), low3 = 4
    ];
    rdram_fill::<u16>(RDP_FB_PHYS, 16 * 4, 0);
    let cc = encode_cc_1c(15, 15, 31, 3, 7, 7, 7, 6);

    let mut cmds = RdpCmdBuf::new();
    cmds.push(cmd_set_color_image(0, 2, 16 - 1, RDP_FB_PHYS as u32)); // RGBA16, 16px wide
    cmds.push(cmd_set_scissor(0, 0, 16 << 2, 4 << 2));
    cmds.push(cc);
    for (idx, &(dither_sel, rgba)) in DITHER_STRIPS.iter().enumerate() {
        let x0 = (idx as u64) * 4;
        if idx > 0 {
            cmds.push(cmd_sync_pipe());
        }
        cmds.push(cmd_set_other_modes(dither_sel << 6, 0));
        cmds.push(cmd_set_prim_color(rgba));
        cmds.push(cmd_fill_rect(x0 << 2, 0, (x0 + 4) << 2, 4 << 2));
    }
    cmds.push(cmd_sync_full());
    let (ok, _) = cmds.run();

    // Check R5 channel (bits 15:11): base R5 = 0x40 >> 3 = 8; rounded-up R5 = 9.
    let mut strip_crc = [0u32; 4];
    let mut up = [0u32; 4];
    for s in 0..DITHER_STRIPS.len() {
        let mut crc = 0xFFFF_FFFFu32;
        for y in 0..4usize {
            for x in 0..4usize {
                let px = rdram_rd::<u16>(RDP_FB_PHYS, y * 16 + s * 4 + x);
                if (px >> 11) > 8 {
                    up[s] += 1;
                }
                for b in px.to_be_bytes() {
                    crc = crc32_step(crc, b);
                }
            }
        }
        strip_crc[s] = !crc;
    }

    println!(
        "RDP_DITHER_MODES: ok={} ms1_crc={:#010x} by1_crc={:#010x} off1_crc={:#010x} ms4_crc={:#010x} up=({},{},{},{})",
        ok as u32,
        strip_crc[0],
        strip_crc[1],
        strip_crc[2],
        strip_crc[3],
        up[0],
        up[1],
        up[2],
        up[3],
    );
}

fn test_rdp_copy_unaligned_backwards() {
    // Audit 1.3 #1: Unaligned 16-bit Copy Mode, negative-dsdx Copy Mode, and lft=0 backwards Copy Mode.
    if dp_is_wedged() {
        println!("RDP_COPY_UNALIGN_BACK: ok=0 unaln_crc=0x00000000 negs_crc=0x00000000 lft0_crc=0x00000000 w0=0x00000000 w1=0x00000000");
        return;
    }
    for y in 0..4usize {
        for x in 0..8usize {
            let r = ((x * 3 + 5) & 31) as u16;
            let g = ((y * 7 + 3) & 31) as u16;
            let b = (((x + y * 2) * 2 + 1) & 31) as u16;
            rdram_wr::<u16>(RDP_TEX_PHYS, y * 8 + x, (r << 11) | (g << 6) | (b << 1) | 1);
        }
    }

    let om_copy = 2u64 << 20; // cycleType = Copy

    // Sub-case 1: Unaligned forward Copy Mode at x=1..8, 2..9, 3..10, 5..12 across rows 0..3.
    rdram_fill::<u16>(RDP_FB_PHYS, 32 * 4, 0x5A5A);
    let tr_r0 = cmd_tex_rect_words(1 << 2, 0, 8 << 2, 0, 0, 0, 0, 4 << 10, 1 << 10);
    let tr_r1 = cmd_tex_rect_words(2 << 2, 1 << 2, 9 << 2, 1 << 2, 0, 0, 1 << 5, 4 << 10, 1 << 10);
    let tr_r2 = cmd_tex_rect_words(3 << 2, 2 << 2, 10 << 2, 2 << 2, 0, 0, 2 << 5, 4 << 10, 1 << 10);
    let tr_r3 = cmd_tex_rect_words(5 << 2, 3 << 2, 12 << 2, 3 << 2, 0, 0, 3 << 5, 4 << 10, 1 << 10);
    let cmds_unaln = [
        cmd_set_color_image(0, 2, 32 - 1, RDP_FB_PHYS as u32), // RGBA16, 32px wide
        cmd_set_scissor(0, 0, 32 << 2, 4 << 2),
        cmd_set_other_modes(om_copy, 0),
        cmd_set_tex_image(0, 2, 8 - 1, RDP_TEX_PHYS as u32),
        cmd_set_tile(0, 2, 2, 0, 0, 3, 2),
        cmd_sync_load(),
        cmd_load_tile(0, 0, 0, 7 << 2, 3 << 2),
        cmd_set_tile_size(0, 0, 0, 7 << 2, 3 << 2),
        cmd_sync_pipe(),
        tr_r0[0],
        tr_r0[1],
        tr_r1[0],
        tr_r1[1],
        tr_r2[0],
        tr_r2[1],
        tr_r3[0],
        tr_r3[1],
        cmd_sync_full(),
    ];
    let (ok1, _) = rdp_run_list(&cmds_unaln);
    let unaln_crc = rdram_crc32_words(RDP_FB_PHYS, (32 * 4) / 2);

    // Sub-case 2: Negative dsdx (-4.0) at unaligned x=1..8, y=0..3.
    let (ok2, negs_crc) = if ok1 {
        rdram_fill::<u16>(RDP_FB_PHYS, 32 * 4, 0x5A5A);
        let tr_neg = cmd_tex_rect_words(1 << 2, 0, 8 << 2, 3 << 2, 0, 7 << 5, 0, -(4 << 10), 1 << 10);
        let cmds_neg = [
            cmd_set_color_image(0, 2, 32 - 1, RDP_FB_PHYS as u32),
            cmd_set_scissor(0, 0, 32 << 2, 4 << 2),
            cmd_set_other_modes(om_copy, 0),
            tr_neg[0],
            tr_neg[1],
            cmd_sync_full(),
        ];
        let (ok, _) = rdp_run_list(&cmds_neg);
        (ok, rdram_crc32_words(RDP_FB_PHYS, (32 * 4) / 2))
    } else {
        (false, 0)
    };

    // Sub-case 3: Right-major (lft=0) unaligned Copy Mode span x=9..17 (xStart >= 8 avoids unsigned underflow).
    // With lft=0, RDP negates tex_DsDx as x steps downwards, so dsdx = -(4 << 5) advances S by +4 per step.
    let (ok3, lft0_crc, w0, w1) = if ok2 {
        rdram_fill::<u16>(RDP_FB_PHYS, 32 * 4, 0x5A5A);
        let tri_lft0 = TexTriBox {
            x0: 9,
            x1: 17,
            y1: 4,
            lft: false,
            max_lod: 0,
            s0: 0,
            t0: 0,
            dsdx: -(4 << 5),
            dsdy: 0,
            dtdy: 1 << 5,
        }
        .words();
        let mut cmds_lft0 = RdpCmdBuf::new();
        cmds_lft0.push(cmd_set_color_image(0, 2, 32 - 1, RDP_FB_PHYS as u32));
        cmds_lft0.push(cmd_set_scissor(0, 0, 32 << 2, 4 << 2));
        cmds_lft0.push(cmd_set_other_modes(om_copy, 0));
        cmds_lft0.extend(&tri_lft0);
        cmds_lft0.push(cmd_sync_full());
        let (ok, _) = cmds_lft0.run();
        (
            ok,
            rdram_crc32_words(RDP_FB_PHYS, (32 * 4) / 2),
            rdram_rd::<u32>(RDP_FB_PHYS, 4), // pixels 8..9 of lft=0 span
            rdram_rd::<u32>(RDP_FB_PHYS, 5), // pixels 10..11 of lft=0 span
        )
    } else {
        (false, 0, 0, 0)
    };

    println!(
        "RDP_COPY_UNALIGN_BACK: ok={} unaln_crc={:#010x} negs_crc={:#010x} lft0_crc={:#010x} w0={:#010x} w1={:#010x}",
        (ok1 && ok2 && ok3) as u32,
        unaln_crc,
        negs_crc,
        lft0_crc,
        w0,
        w1,
    );
}

fn test_rdp_zbuf_4mb_boundary() {
    // Audit 1.3 #9: DDR3Mux 4 MiB Z-buffer boundary check (guarded strictly on >= 8 MiB RDRAM).
    let mem = MemoryMap::memory_size();
    if mem < 8 * 1024 * 1024 {
        println!("RDP_ZBUF_4MB_BOUNDARY: skipped=1 mem={}", mem);
        return;
    }
    if dp_is_wedged() {
        println!("RDP_ZBUF_4MB_BOUNDARY: skipped=0 ok=0 hi_fb_crc=0x00000000 hi_z_crc=0x00000000 lo_fb_crc=0x00000000 lo_z_crc=0x00000000 match=0");
        return;
    }

    let run_z_pair = |fb_phys: usize, z_phys: usize| -> (bool, u32, u32) {
        rdram_fill::<u32>(fb_phys, 16 * 8, 0x0000_00FF);
        let om_fill = (3u64 << 20) | (3u64 << 6);
        let om_1c = 3u64 << 6;
        // zSourceSel(2)=1 (Prim Z), zCompare(4)=1, zUpdate(5)=1
        let om_lo_z = (1u64 << 5) | (1u64 << 4) | (1u64 << 2);
        let cc_prim = encode_cc_1c(15, 15, 31, 3, 7, 7, 7, 6);

        let cmds = [
            // Initialize Z-buffer via FillMode so both 16-bit Z and 9th-bit dZ are set cleanly
            cmd_set_color_image(0, 2, 16 - 1, z_phys as u32),
            cmd_set_scissor(0, 0, 16 << 2, 8 << 2),
            cmd_set_other_modes(om_fill, 0),
            cmd_set_fill_color(0xFFFC_FFFC),
            cmd_fill_rect(0, 0, 15 << 2, 7 << 2),
            cmd_sync_pipe(),
            // Now render overlapping near (red) and far (green) rects with Z-compare + Z-update
            cmd_set_color_image(0, 3, 16 - 1, fb_phys as u32),
            cmd_set_z_image(z_phys as u32),
            cmd_set_other_modes(om_1c, om_lo_z),
            cc_prim,
            cmd_set_prim_depth(0x1000, 0),
            cmd_set_prim_color(0xFF00_00FF),
            cmd_fill_rect(0, 0, 12 << 2, 8 << 2),
            cmd_sync_pipe(),
            cmd_set_prim_depth(0x4000, 0),
            cmd_set_prim_color(0x00FF_00FF),
            cmd_fill_rect(4 << 2, 0, 16 << 2, 8 << 2),
            cmd_sync_full(),
        ];
        let (ok, _) = rdp_run_list(&cmds);
        let fb_crc = rdram_crc32_words(fb_phys, 16 * 8);
        let z_crc = rdram_crc32_words(z_phys, (16 * 8) / 2);
        (ok, fb_crc, z_crc)
    };

    // Case A: FB < 4 MiB, Z-buffer at 4 MiB boundary (addr[22] = 1)
    let (ok_hi, hi_fb_crc, hi_z_crc) = run_z_pair(RDP_FB_PHYS, RDP_ZBUF_HI_PHYS);
    // Case B: FB >= 4 MiB (addr[22] = 1), Z-buffer < 4 MiB (addr[22] = 0)
    let (ok_lo, lo_fb_crc, lo_z_crc) = if ok_hi {
        run_z_pair(RDP_FB_HI_PHYS, RDP_ZBUF_LO_PHYS)
    } else {
        (false, 0, 0)
    };
    let matched = (ok_hi && ok_lo && hi_fb_crc == lo_fb_crc && hi_z_crc == lo_z_crc) as u32;

    println!(
        "RDP_ZBUF_4MB_BOUNDARY: skipped=0 ok={} hi_fb_crc={:#010x} hi_z_crc={:#010x} lo_fb_crc={:#010x} lo_z_crc={:#010x} match={}",
        (ok_hi && ok_lo) as u32,
        hi_fb_crc,
        hi_z_crc,
        lo_fb_crc,
        lo_z_crc,
        matched,
    );
}

pub fn test_rdp_nosync_env() {
    // Issue #60 probe: measure real-N64 SetEnvColor / SetFillColor without SyncPipe
    // across 1-cycle, 2-cycle, and Fill-mode rectangles (64x4 RGBA32 = 256 pixels).
    if dp_is_wedged() {
        println!("RDP_NOSYNC_ENV: skipped=1");
        return;
    }

    const W: usize = 64;
    const H: usize = 4;
    const N: usize = W * H;

    let run_case = |label: &str, mode: u64, with_sync: bool| {
        rdram_fill::<u32>(RDP_FB_PHYS, N, 0x0000_00FF);
        let om_hi = (mode << 20) | (3u64 << 6); // cycleType, rgbDitherSel = none
        let cc_env = encode_cc_1c(7, 7, 7, 5, 7, 7, 7, 5); // RGB=ENV, A=ENV
        let mut cmds = [0u64; 12];
        let mut n = 0usize;
        cmds[n] = cmd_set_color_image(0, 3, (W - 1) as u64, RDP_FB_PHYS as u32);
        n += 1;
        cmds[n] = cmd_set_scissor(0, 0, (W as u64) << 2, (H as u64) << 2);
        n += 1;
        cmds[n] = cmd_set_other_modes(om_hi, 0);
        n += 1;
        if mode == 3 {
            // Fill mode: color is SetFillColor (32-bit RGBA)
            cmds[n] = cmd_set_fill_color(0xFFFF_FFFF);
            n += 1;
            cmds[n] = cmd_fill_rect(0, 0, ((W - 1) as u64) << 2, ((H - 1) as u64) << 2);
            n += 1;
            if with_sync {
                cmds[n] = cmd_sync_pipe();
                n += 1;
            }
            cmds[n] = cmd_set_fill_color(0xFF00_00FF);
            n += 1;
        } else {
            // 1C (0) or 2C (1): color is SetEnvColor
            cmds[n] = cc_env;
            n += 1;
            cmds[n] = cmd_set_env_color(0xFFFF_FFFF);
            n += 1;
            cmds[n] = cmd_fill_rect(0, 0, (W as u64) << 2, (H as u64) << 2);
            n += 1;
            if with_sync {
                cmds[n] = cmd_sync_pipe();
                n += 1;
            }
            cmds[n] = cmd_set_env_color(0xFF00_00FF);
            n += 1;
        }
        cmds[n] = cmd_sync_full();
        n += 1;

        let (ok, _) = rdp_run_list(&cmds[..n]);
        let mut white_px = 0u32;
        let mut red_px = 0u32;
        let mut other_px = 0u32;
        let mut first_red = N as i32;
        let mut last_white = -1i32;
        let p0 = rdram_rd::<u32>(RDP_FB_PHYS, 0);
        let p_end = rdram_rd::<u32>(RDP_FB_PHYS, N - 1);
        for i in 0..N {
            let p = rdram_rd::<u32>(RDP_FB_PHYS, i);
            let rgb = p & 0xFFFF_FF00;
            if rgb == 0xFFFF_FF00 {
                white_px += 1;
                last_white = i as i32;
            } else if rgb == 0xFF00_0000 {
                red_px += 1;
                if (i as i32) < first_red {
                    first_red = i as i32;
                }
            } else {
                other_px += 1;
            }
        }
        let crc = rdram_crc32_words(RDP_FB_PHYS, N);
        println!(
            "RDP_NOSYNC_{}: ok={} w={} r={} o={} fr={} lw={} p0={:#010x} pe={:#010x} crc={:#010x}",
            label, ok as u32, white_px, red_px, other_px, first_red, last_white, p0, p_end, crc
        );
    };

    run_case("1C_RAW", 0, false);
    run_case("1C_SYNC", 0, true);
    run_case("2C_RAW", 1, false);
    run_case("2C_SYNC", 1, true);
    run_case("FILL_RAW", 3, false);
    run_case("FILL_SYNC", 3, true);
}

pub fn run() {
    let boot_rsp_snap = probe_rsp_boot_state();

    println!("--- RSP_RDP_AUDIT ---");
    if sp_ensure_idle() {
        test_rsp_ltv_addr3();
        test_rsp_vrcp_elt_lt8();
        test_rsp_single_step();
        test_rsp_benchmarks();
    } else {
        println!("RSP_V1_SKIPPED: sp_not_idle=1");
    }
    test_rdp_dpc_counters();
    test_rdp_force_blend_alpha255();
    test_rdp_combine_neg_k4k5();
    test_rdp_copy_mode_8b_32b();
    test_rdp_bench_small_rects();

    println!("--- RSP_RDP_V2 ---");
    test_rsp_dma_full_pending();
    test_rsp_iofull();
    test_rsp_stv_unaligned();
    test_rsp_reset_persistence(boot_rsp_snap);
    test_rdp_chroma_key();
    test_rdp_1c_lod_dy();
    test_rdp_yuv_and_bilerp();
    test_rdp_noise_levels();
    test_rdp_tlut_edge_cases();
    test_rdp_fill16_unaligned_cvg();
    test_rdp_dither_modes();
    test_rdp_copy_unaligned_backwards();
    test_rdp_zbuf_4mb_boundary();
}
