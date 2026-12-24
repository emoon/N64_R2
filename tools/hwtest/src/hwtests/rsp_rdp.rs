use crate::hwtests::{c0_count, crc32, mi_intr, mmio_rd, mmio_wr};
use crate::memory_map::MemoryMap;
use crate::println;
use crate::rsp::rsp::{
    RSP, SP_STATUS_HALT, SP_STATUS_SET_CLEAR_BROKE, SP_STATUS_SET_CLEAR_HALT,
    SP_STATUS_SET_CLEAR_INTERRUPT, SP_STATUS_SET_SET_HALT,
};
use crate::rsp::rsp_assembler::{Element, RSPAssembler, E, GPR, VR};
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

// Fixed uncached buffers in RDRAM (0x002E_8000..0x002F_FFFF — below 3.0 MiB log)
const RDP_CMD_PHYS: usize = 0x002E_8000; // 16 KiB command list
const RDP_FB_PHYS: usize = 0x002F_0000; // 32 KiB test framebuffer
const RDP_TEX_PHYS: usize = 0x002F_8000; // 16 KiB test texture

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
    let dst = MemoryMap::physical_to_uncached_mut::<u64>(RDP_CMD_PHYS);
    for (i, &c) in cmds.iter().enumerate() {
        unsafe { dst.add(i).write_volatile(c) };
    }
    // Clear DP interrupt via MI_MODE bit 11 (CLR_DP_INTR)
    unsafe { mmio_wr(MI_MODE, 1 << 11) };
    let start = RDP_CMD_PHYS as u32;
    let end = (RDP_CMD_PHYS + cmds.len() * 8) as u32;
    let t0 = c0_count();
    unsafe {
        mmio_wr(DP_START, start);
        mmio_wr(DP_END, end);
    }
    let timeout = 2_000_000u32;
    loop {
        if (mi_intr() & MI_INTR_DP) != 0 {
            let dt = c0_count().wrapping_sub(t0);
            unsafe { mmio_wr(MI_MODE, 1 << 11) };
            return (true, dt);
        }
        if c0_count().wrapping_sub(t0) >= timeout {
            return (false, timeout);
        }
    }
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
    // Set both cycle 0 and cycle 1 identically for 1-cycle mode
    let hi = ((a & 0xF) << 20)
        | ((c & 0x1F) << 15)
        | ((aa & 0x7) << 12)
        | ((ac & 0x7) << 9)
        | ((a & 0xF) << 5)
        | (c & 0x1F);
    let lo = ((b & 0xF) << 28)
        | ((b & 0xF) << 24)
        | ((aa & 0x7) << 21)
        | ((ac & 0x7) << 18)
        | ((d & 0x7) << 15)
        | ((ab & 0x7) << 12)
        | ((ad & 0x7) << 9)
        | ((d & 0x7) << 6)
        | ((ab & 0x7) << 3)
        | (ad & 0x7);
    cmd_set_combine(hi, lo)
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

pub fn run() {
    println!("--- RSP_RDP_AUDIT ---");
    test_rsp_ltv_addr3();
    test_rsp_vrcp_elt_lt8();
    test_rsp_single_step();
    test_rsp_benchmarks();
    test_rdp_dpc_counters();
    test_rdp_force_blend_alpha255();
    test_rdp_combine_neg_k4k5();
    test_rdp_copy_mode_8b_32b();
    test_rdp_bench_small_rects();
}
