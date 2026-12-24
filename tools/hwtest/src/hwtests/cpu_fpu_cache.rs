use core::arch::asm;

use crate::cop0::{self, CauseException};
use crate::cop1::{self, FCSRRoundingMode, FCSR};
use crate::exception_handler::{
    clear_exception_return_override, drain_seen_exception, expect_exception,
    set_exception_return_override,
};
use crate::hwtests::c0_count;
use crate::memory_map::MemoryMap;
use crate::println;

// Fixed scratch physical memory at 0x002E_4000 (32-byte aligned, well inside 4 MiB)
const SCRATCH_PHYS: usize = 0x002E_4000;

fn invalidate_all_tlb() {
    unsafe {
        cop0::set_pagemask(0);
        cop0::set_entry_lo0(0);
        cop0::set_entry_lo1(0);
        for i in 0..32u32 {
            cop0::set_index(i);
            cop0::set_entry_hi(0xFFFF_FFFF_8000_0000u64 + ((i as u64) << 13));
            asm!("nop; nop; tlbwi; nop; nop", options(nostack));
        }
    }
}

fn test_cop0_exl1_nested_syscall() {
    let orig_status = cop0::status().raw_value();
    let sentinel_epc: u64 = 0xFFFF_FFFF_8012_3450;

    #[unsafe(naked)]
    extern "C" fn trigger_exl1_syscall(
        sentinel_epc: u64,
        orig_status: u32,
        set_override_fn: extern "C" fn(u64, u32),
    ) {
        core::arch::naked_asm!(
            ".set noreorder",
            "addiu $sp, $sp, -32",
            "sd $ra, 24($sp)",
            "sd $s0, 16($sp)",
            "sd $s1, 8($sp)",
            "move $s0, $a0",         // sentinel_epc
            "move $s1, $a1",         // orig_status
            "dla $a0, 1f",           // return_to = label 1f
            "move $a1, $s1",         // status = orig_status (EXL=0)
            "jalr $a2",              // set_override_fn(1f, orig_status)
            "nop",
            "dmtc0 $s0, $14",        // EPC = sentinel_epc
            "ori $t0, $s1, 0x2",     // Status.EXL = 1
            "mtc0 $t0, $12",
            "nop; nop; nop",
            "syscall",               // Nested exception while EXL=1!
            "nop",
            "1:",                    // Recovery landing pad (EXL=0)
            "ld $s1, 8($sp)",
            "ld $s0, 16($sp)",
            "ld $ra, 24($sp)",
            "jr $ra",
            "addiu $sp, $sp, 32",
        );
    }

    extern "C" fn set_ovr(ret: u64, st: u32) {
        set_exception_return_override(ret, st);
    }

    let _ = drain_seen_exception();
    trigger_exl1_syscall(sentinel_epc, orig_status, set_ovr);
    clear_exception_return_override();

    match drain_seen_exception() {
        Some((ctx, cnt)) => {
            println!(
                "COP0_EXL1_NESTED_SYSCALL: cnt={} vec={:#010x} exc={:?} epc={:#018x} epc_preserved={} bd={} st={:#010x}",
                cnt,
                ctx.k0_exception_vector as u32,
                ctx.cause.exception(),
                ctx.exceptpc,
                (ctx.exceptpc == sentinel_epc) as u32,
                ctx.cause.branch_delay() as u32,
                ctx.status,
            );
        }
        None => println!("COP0_EXL1_NESTED_SYSCALL: NONE"),
    }
}

fn test_cop0_exl1_tlb_refill_vec() {
    invalidate_all_tlb();
    let orig_status = cop0::status().raw_value();
    let sentinel_epc: u64 = 0xFFFF_FFFF_8012_3460;

    #[unsafe(naked)]
    extern "C" fn trigger_exl1_tlb_refill(
        sentinel_epc: u64,
        orig_status: u32,
        set_override_fn: extern "C" fn(u64, u32),
    ) {
        core::arch::naked_asm!(
            ".set noreorder",
            "addiu $sp, $sp, -32",
            "sd $ra, 24($sp)",
            "sd $s0, 16($sp)",
            "sd $s1, 8($sp)",
            "move $s0, $a0",
            "move $s1, $a1",
            "dla $a0, 1f",
            "move $a1, $s1",
            "jalr $a2",
            "nop",
            "dmtc0 $s0, $14",        // EPC = sentinel_epc
            "ori $t0, $s1, 0x2",     // Status.EXL = 1
            "mtc0 $t0, $12",
            "nop; nop; nop",
            "li $t1, 0x00001000",    // Unmapped KUSEG address -> TLB Refill while EXL=1!
            "lw $t2, 0($t1)",        // Real HW: vectors to 0x80000180 (General), EPC unchanged!
            "nop",
            "1:",
            "ld $s1, 8($sp)",
            "ld $s0, 16($sp)",
            "ld $ra, 24($sp)",
            "jr $ra",
            "addiu $sp, $sp, 32",
        );
    }

    extern "C" fn set_ovr(ret: u64, st: u32) {
        set_exception_return_override(ret, st);
    }

    let _ = drain_seen_exception();
    trigger_exl1_tlb_refill(sentinel_epc, orig_status, set_ovr);
    clear_exception_return_override();

    match drain_seen_exception() {
        Some((ctx, cnt)) => {
            println!(
                "COP0_EXL1_TLB_REFILL: cnt={} vec={:#010x} exc={:?} epc={:#018x} epc_preserved={} badv={:#018x}",
                cnt,
                ctx.k0_exception_vector as u32,
                ctx.cause.exception(),
                ctx.exceptpc,
                (ctx.exceptpc == sentinel_epc) as u32,
                ctx.badvaddr,
            );
        }
        None => println!("COP0_EXL1_TLB_REFILL: NONE"),
    }
}

fn test_cop0_adel_side_effects() {
    // Audit 1.1 #2: AdEL/AdES must update BadVAddr ONLY — NOT EntryHi, Context, or XContext!
    let sent_ehi: u64 = 0x0000_0000_1234_A055;
    let sent_ctx: u64 = 0xFFFF_FFFF_8055_0000;
    let sent_xctx: u64 = 0xFFFF_FFFF_80AA_0000;
    unsafe {
        cop0::set_entry_hi(sent_ehi);
        cop0::set_context_64(sent_ctx);
        cop0::set_xcontext_64(sent_xctx);
    }
    let before_ehi = cop0::entry_hi();
    let before_ctx = cop0::context_64();
    let before_xctx = cop0::xcontext_64();

    let bad_addr: usize = MemoryMap::addr32_to_usize(0x802E_4002);
    let res = expect_exception(CauseException::AdEL, 1, || {
        unsafe {
            asm!(
                "lw $zero, 0({0})",
                in(reg) bad_addr,
                options(nostack)
            );
        }
        Ok(())
    });
    match res {
        Ok(ctx) => {
            println!(
                "COP0_ADEL_SIDE_EFFECTS: badv={:#010x} ehi_same={} ctx_same={} xctx_same={} (ehi={:#x} vs {:#x}, ctx={:#x} vs {:#x})",
                ctx.badvaddr as u32,
                (ctx.entry_hi == before_ehi) as u32,
                (ctx.context.raw_value() == before_ctx) as u32,
                (ctx.xcontext.raw_value() == before_xctx) as u32,
                ctx.entry_hi, before_ehi,
                ctx.context.raw_value(), before_ctx,
            );
        }
        Err(e) => println!("COP0_ADEL_SIDE_EFFECTS: ERR {}", e),
    }
}

fn test_fpu_unaligned() {
    // Audit 1.1 #3: Unaligned LWC1/SWC1/LDC1/SDC1 must raise AdEL/AdES
    let addr_2 = MemoryMap::addr32_to_usize(0x802E_4002);
    let addr_4 = MemoryMap::addr32_to_usize(0x802E_4004);

    let r_lwc1 = expect_exception(CauseException::AdEL, 1, || {
        unsafe { asm!("lwc1 $f0, 0({0})", in(reg) addr_2, options(nostack)) };
        Ok(())
    });
    let r_swc1 = expect_exception(CauseException::AdES, 1, || {
        unsafe { asm!("swc1 $f0, 0({0})", in(reg) addr_2, options(nostack)) };
        Ok(())
    });
    let r_ldc1 = expect_exception(CauseException::AdEL, 1, || {
        unsafe { asm!("ldc1 $f0, 0({0})", in(reg) addr_4, options(nostack)) };
        Ok(())
    });
    let r_sdc1 = expect_exception(CauseException::AdES, 1, || {
        unsafe { asm!("sdc1 $f0, 0({0})", in(reg) addr_4, options(nostack)) };
        Ok(())
    });
    println!(
        "FPU_UNALIGNED: lwc1_ok={} swc1_ok={} ldc1_ok={} sdc1_ok={}",
        r_lwc1.is_ok() as u32,
        r_swc1.is_ok() as u32,
        r_ldc1.is_ok() as u32,
        r_sdc1.is_ok() as u32,
    );
}

fn test_fpu_signed_zero() {
    // Audit 1.1 #5: (-0.0)+(-0.0), (-0.0)-(+0.0), (+1.0)-(+1.0) in RN vs RM
    let orig_fcsr = cop1::fcsr();

    let run_s = |rm: FCSRRoundingMode| -> (u32, u32, u32) {
        cop1::set_fcsr(FCSR::DEFAULT.with_rounding_mode(rm));
        let neg0: u32 = 0x8000_0000;
        let pos0: u32 = 0x0000_0000;
        let one: u32 = 0x3F80_0000;
        let (r1, r2, r3): (u32, u32, u32);
        unsafe {
            asm!(
                "mtc1 {neg0}, $f2",
                "mtc1 {pos0}, $f4",
                "mtc1 {one}, $f6",
                "add.s $f8, $f2, $f2",   // (-0.0) + (-0.0) -> -0.0
                "sub.s $f10, $f2, $f4",  // (-0.0) - (+0.0) -> -0.0
                "sub.s $f12, $f6, $f6",  // (+1.0) - (+1.0) -> +0.0 (RN) / -0.0 (RM)
                "mfc1 {r1}, $f8",
                "mfc1 {r2}, $f10",
                "mfc1 {r3}, $f12",
                neg0 = in(reg) neg0,
                pos0 = in(reg) pos0,
                one = in(reg) one,
                r1 = out(reg) r1,
                r2 = out(reg) r2,
                r3 = out(reg) r3,
                options(nostack)
            );
        }
        (r1, r2, r3)
    };

    let (rn1, rn2, rn3) = run_s(FCSRRoundingMode::Nearest);
    let (rm1, rm2, rm3) = run_s(FCSRRoundingMode::NegativeInfinity);
    cop1::set_fcsr(orig_fcsr);

    println!(
        "FPU_SIGNED_ZERO: RN=({:#010x},{:#010x},{:#010x}) RM=({:#010x},{:#010x},{:#010x})",
        rn1, rn2, rn3, rm1, rm2, rm3
    );
}

fn test_fpu_fr0_odd_clobber() {
    // Audit 1.1 #6: With Status.FR=0, ADD.S $f0, $f2, $f4 must NOT clobber $f1
    let orig_status = cop0::status();
    let orig_fcsr = cop1::fcsr();
    cop1::set_fcsr(FCSR::DEFAULT);

    let (f0_out, f1_out): (u32, u32);
    unsafe {
        cop0::set_status(orig_status.with_fpu64(false));
        asm!("nop; nop; nop", options(nostack));
        let sent: u32 = 0xDEAD_BEEF;
        let v1: u32 = 0x3F80_0000; // 1.0f
        let v2: u32 = 0x4000_0000; // 2.0f
        asm!(
            "mtc1 {sent}, $f1",
            "mtc1 {v1}, $f2",
            "mtc1 {v2}, $f4",
            "add.s $f0, $f2, $f4",
            "mfc1 {f0}, $f0",
            "mfc1 {f1}, $f1",
            sent = in(reg) sent,
            v1 = in(reg) v1,
            v2 = in(reg) v2,
            f0 = out(reg) f0_out,
            f1 = out(reg) f1_out,
            options(nostack)
        );
        cop0::set_status(orig_status);
        asm!("nop; nop; nop", options(nostack));
    }
    cop1::set_fcsr(orig_fcsr);
    println!(
        "FPU_FR0_ODD_CLOBBER: f0={:#010x} f1={:#010x} preserved={}",
        f0_out,
        f1_out,
        (f1_out == 0xDEAD_BEEF) as u32
    );
}

fn test_fpu_ceil_l_d_overflow() {
    // Audit 1.1 #6: CEIL.L.D(2^53 - 0.5) must raise Unimplemented Operation (E, FCSR bit 17)
    // IEEE754 double for 2^53 - 0.5? Wait: 2^53 is 0x4340_0000_0000_0000; 2^53 - 1.0 is 0x433F_FFFF_FFFF_FFFF;
    // 2^52 + (2^52 - 0.5)? Note ULP at [2^52, 2^53) is 1.0! ULP at [2^51, 2^52) is 0.5!
    // Check 2^53 - 1.0 (0x433F_FFFF_FFFF_FFFF) and 2^53 (0x4340_0000_0000_0000) and 2^52 - 0.5 (0x432F_FFFF_FFFF_FFFF)!
    let orig_fcsr = cop1::fcsr();
    let test_val = |bits: u64| -> (bool, u32) {
        cop1::set_fcsr(FCSR::DEFAULT);
        let r = expect_exception(CauseException::FPE, 1, || {
            unsafe {
                asm!(
                    "dmtc1 {val}, $f2",
                    "ceil.l.d $f0, $f2",
                    val = in(reg) bits,
                    options(nostack)
                );
            }
            Ok(())
        });
        match r {
            Ok(ctx) => (true, ctx.fcsr.raw_value()),
            Err(_) => (false, cop1::fcsr().raw_value()),
        }
    };
    let (e1, f1) = test_val(0x433F_FFFF_FFFF_FFFF); // 2^53 - 1.0
    let (e2, f2) = test_val(0x4340_0000_0000_0000); // 2^53
    let (e3, f3) = test_val(0x433F_FFFF_FFFF_FFFE); // 2^53 - 2.0
    cop1::set_fcsr(orig_fcsr);
    println!(
        "FPU_CEIL_L_D: v_2p53m1=(fpe={},fcsr={:#010x}) v_2p53=(fpe={},fcsr={:#010x}) v_2p53m2=(fpe={},fcsr={:#010x})",
        e1 as u32, f1, e2 as u32, f2, e3 as u32, f3
    );
}

fn test_cache_dcache_index_no_tlb() {
    // Audit 1.1 #7: D-cache Index ops (0x01) must NOT invoke TLB translation on KUSEG address 0x0000_0000
    invalidate_all_tlb();
    let _ = drain_seen_exception();
    unsafe {
        asm!(
            "li $t0, 0x00000000",
            "cache 0x01, 0($t0)",
            "nop; nop",
            options(nostack)
        );
    }
    let exc = drain_seen_exception();
    match exc {
        None => println!("CACHE_DCACHE_INDEX_NO_TLB: ok=1 exc=NONE"),
        Some((ctx, cnt)) => println!(
            "CACHE_DCACHE_INDEX_NO_TLB: ok=0 cnt={} exc={:?} badv={:#010x}",
            cnt,
            ctx.cause.exception(),
            ctx.badvaddr as u32
        ),
    }
}

fn test_cache_icache_hit_inv_tag() {
    // Audit 1.1 #7: I-cache Hit Invalidate (0x10) must check tag!
    // Put a tiny function at cached SCRATCH_PHYS (0x802E_4000) and invalidate SCRATCH_PHYS + 0x4000 (same set, diff tag)
    let code_cached = MemoryMap::physical_to_cached_mut::<u32>(SCRATCH_PHYS);
    let code_uncached = MemoryMap::physical_to_uncached_mut::<u32>(SCRATCH_PHYS);
    let alias_cached = MemoryMap::physical_to_cached_mut::<u32>(SCRATCH_PHYS + 0x4000);

    // MIPS: addiu $v0, $zero, 1 (0x24020001); jr $ra (0x03E00008); nop (0x00000000)
    unsafe {
        code_uncached.add(0).write_volatile(0x2402_0001);
        code_uncached.add(1).write_volatile(0x03E0_0008);
        code_uncached.add(2).write_volatile(0x0000_0000);
        // Make sure old I-cache line is invalidated first
        asm!("cache 0x00, 0({0}); nop; nop", in(reg) code_cached, options(nostack));
    }

    let func: extern "C" fn() -> u32 = unsafe { core::mem::transmute(code_cached) };
    let r1 = func(); // loads I-cache with ret=1

    // Patch underlying RDRAM uncached to return 2
    unsafe {
        code_uncached.add(0).write_volatile(0x2402_0002);
        // Hit-invalidate ALIAS address (same I-cache index, DIFFERENT tag!)
        asm!("cache 0x10, 0({0}); nop; nop", in(reg) alias_cached, options(nostack));
    }
    let r_after_alias_inv = func(); // Real HW: still 1 (tag mismatch!); N64_R2: 2 (ignores tag!)

    // Now hit-invalidate actual address (matching tag)
    unsafe {
        asm!("cache 0x10, 0({0}); nop; nop", in(reg) code_cached, options(nostack));
    }
    let r_after_real_inv = func(); // Both: 2

    println!(
        "CACHE_ICACHE_HIT_INV_TAG: r1={} after_alias_inv={} after_real_inv={}",
        r1, r_after_alias_inv, r_after_real_inv
    );
}

fn test_cop0_config_k0() {
    // Audit 1.1 #8: Config.K0 is 3 bits [2:0]; setting K0=2 makes KSEG0 uncached (slower reads!)
    let orig_cfg = cop0::config();
    let ptr = MemoryMap::physical_to_cached_mut::<u32>(SCRATCH_PHYS + 0x100);
    unsafe { ptr.write_volatile(0x1234_5678) };

    // Read loop with K0=3 (cached)
    unsafe {
        cop0::set_config((orig_cfg & !0x7) | 3);
        asm!("nop; nop; nop", options(nostack));
    }
    let cfg_k3 = cop0::config() & 0x7;
    let t0 = c0_count();
    let mut sum = 0u32;
    for _ in 0..256 {
        sum = sum.wrapping_add(unsafe { ptr.read_volatile() });
    }
    let dt_k3 = c0_count().wrapping_sub(t0);

    // Read loop with K0=2 (uncached)
    unsafe {
        cop0::set_config((orig_cfg & !0x7) | 2);
        asm!("nop; nop; nop", options(nostack));
    }
    let cfg_k2 = cop0::config() & 0x7;
    let t1 = c0_count();
    for _ in 0..256 {
        sum = sum.wrapping_add(unsafe { ptr.read_volatile() });
    }
    let dt_k2 = c0_count().wrapping_sub(t1);

    // Test bit 2 of K0 (write K0=5 -> does bit 2 stick?)
    unsafe {
        cop0::set_config((orig_cfg & !0x7) | 5);
        asm!("nop; nop; nop", options(nostack));
    }
    let cfg_k5 = cop0::config() & 0x7;

    // Restore original Config
    unsafe {
        cop0::set_config(orig_cfg);
        asm!("nop; nop; nop", options(nostack));
    }
    println!(
        "COP0_CONFIG_K0: orig={:#x} rb_k3={} rb_k2={} rb_k5={} dt_k3={} dt_k2={} sum={:#x}",
        orig_cfg & 0x7,
        cfg_k3,
        cfg_k2,
        cfg_k5,
        dt_k3,
        dt_k2,
        sum
    );
}

pub fn run() {
    println!("--- CPU_FPU_CACHE ---");
    test_cop0_exl1_nested_syscall();
    test_cop0_exl1_tlb_refill_vec();
    test_cop0_adel_side_effects();
    test_fpu_unaligned();
    test_fpu_signed_zero();
    test_fpu_fr0_odd_clobber();
    test_fpu_ceil_l_d_overflow();
    test_cache_dcache_index_no_tlb();
    test_cache_icache_hit_inv_tag();
    test_cop0_config_k0();
}
