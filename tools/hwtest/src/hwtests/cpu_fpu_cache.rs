use core::arch::asm;

use arbitrary_int::{u2, u27};

use crate::assembler::{Assembler, GPR};
use crate::cop0::{self, CauseException, Coherency, Pagemask, Status, StatusKSU};
use crate::cop1::{self, FCSRRoundingMode, FCSR};
use crate::exception_handler::{
    catch_exception, clear_exception_return_override, drain_seen_exception, expect_exception,
    set_exception_return_override, ExceptionContext,
};
use crate::hwtests::c0_count;
use crate::memory_map::MemoryMap;
use crate::println;

// Fixed scratch physical memory at 0x002E_4000 (32-byte aligned, well inside 4 MiB)
const SCRATCH_PHYS: usize = 0x002E_4000;
// Free 256 KiB scratch region between heap end (0x0028_0000) and AI buffer (0x002C_0000)
const TLB_SCRATCH_BASE: usize = 0x0028_0000; // 32 KiB (8 x 4 KiB pages, 16 KiB aligned)
const CODE_SCRATCH_BASE: usize = 0x0028_8000; // 12 KiB (3 x 4 KiB pages)
const WATCH_SCRATCH_PHYS: usize = 0x0028_B000; // 4 KiB (8-byte aligned)
const SYNC_SCRATCH_PHYS: usize = 0x0028_C000; // 4 KiB (8-byte aligned)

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

fn exc_name(exc: Option<&(ExceptionContext, u32)>) -> &'static str {
    let Some((ctx, _)) = exc else {
        return "NONE";
    };
    match ctx.cause.exception() {
        Ok(CauseException::Int) => "Int",
        Ok(CauseException::Mod) => "Mod",
        Ok(CauseException::TLBL) => "TLBL",
        Ok(CauseException::TLBS) => "TLBS",
        Ok(CauseException::AdEL) => "AdEL",
        Ok(CauseException::AdES) => "AdES",
        Ok(CauseException::IBE) => "IBE",
        Ok(CauseException::DBE) => "DBE",
        Ok(CauseException::Sys) => "Sys",
        Ok(CauseException::Bp) => "Bp",
        Ok(CauseException::RI) => "RI",
        Ok(CauseException::CopUnusable) => "CopUnusable",
        Ok(CauseException::Ov) => "Ov",
        Ok(CauseException::Tr) => "Tr",
        Ok(CauseException::VirtualCoherencyInstructionFetch) => "VCEI",
        Ok(CauseException::FPE) => "FPE",
        Ok(CauseException::Watch) => "Watch",
        Err(_) => "UNK",
    }
}

#[inline(always)]
fn uncached_u32_at(phys_base: usize, word_offset: usize) -> *mut u32 {
    MemoryMap::physical_to_uncached_mut::<u32>(phys_base + word_offset * 4)
}

fn icache_invalidate_va_line(va: u64) {
    let idx_addr = MemoryMap::addr32_to_usize(0x8000_0000 | ((va as u32) & 0x3FE0));
    // SAFETY: Index-invalidate on KSEG0 address only invalidates one 32-byte I-cache line.
    unsafe { cop0::icache_index_invalidate_range(idx_addr, cop0::ICACHE_LINE_BYTES) };
}

fn read_vaddr_u32(vaddr: u64) -> (u32, &'static str) {
    let mut val = 0xFFFF_FFFFu32;
    let exc = catch_exception(1, || {
        // SAFETY: Runs under catch_exception(1); any TLB/AdEL/Watch fault skips only the `lw`
        // (followed by two safety NOPs) and leaves `val` deterministically initialized.
        unsafe {
            asm!(
                ".set noat",
                ".set noreorder",
                "lw {val}, 0({addr})",
                "nop",
                "nop",
                addr = in(reg) vaddr,
                val = inout(reg) val,
                options(nostack),
            );
        }
    });
    (val, exc_name(exc.as_ref()))
}

fn write_vaddr_u32(vaddr: u64, val: u32) -> &'static str {
    let exc = catch_exception(1, || {
        // SAFETY: Caller targets owned scratch memory; runs under catch_exception(1) so any
        // AdES/Watch fault skips only the `sw` (followed by two safety NOPs).
        unsafe {
            asm!(
                ".set noat",
                ".set noreorder",
                "sw {val}, 0({addr})",
                "nop",
                "nop",
                addr = in(reg) vaddr,
                val = in(reg) val,
                options(nostack),
            );
        }
    });
    exc_name(exc.as_ref())
}

fn test_tlb_superpage_pfn_or() {
    invalidate_all_tlb();
    for i in 0..8usize {
        // SAFETY: TLB_SCRATCH_BASE..+32 KiB is reserved scratch RDRAM between heap (2.5 MiB) and AI.
        unsafe { uncached_u32_at(TLB_SCRATCH_BASE + i * 0x1000, 0).write_volatile(0x5000_0000 | (i as u32)) };
    }

    // Map 16 KiB superpage pair at KUSEG 0x0010_0000..0x0010_7FFF.
    // Even half uses unaligned PFN 0x281 (bit 12 set inside 16 KiB offset bits [13:12]):
    //   '+' bug produces 0x50000001, 0x50000002, 0x50000003, 0x50000004 (carry into bit 13/14)
    //   raw '|' produces 0x50000001, 0x50000001, 0x50000003, 0x50000003
    //   masked '|' produces 0x50000000, 0x50000001, 0x50000002, 0x50000003
    let base_pfn = (TLB_SCRATCH_BASE >> 12) as u32;
    let entry_hi = cop0::make_entry_hi(0, u27::new(0x0010_0000 >> 13), u2::new(0));
    let el0 = cop0::make_entry_lo(true, true, true, Coherency::Uncached, base_pfn + 1);
    let el1 = cop0::make_entry_lo(true, true, true, Coherency::Uncached, base_pfn);
    // SAFETY: Kernel mode, single unique TLB entry mapping owned scratch RDRAM, invalidated below.
    let el0_pfn_rb = unsafe {
        cop0::write_tlb(0, Pagemask::M16K, el0, el1, entry_hi);
        cop0::set_entry_lo0(0);
        cop0::set_index(0);
        cop0::tlbr();
        (cop0::entry_lo0() >> 6) & 0xF_FFFF
    };

    let (v0, e0) = read_vaddr_u32(0x0010_0000);
    let (v1, e1) = read_vaddr_u32(0x0010_1000);
    let (v2, e2) = read_vaddr_u32(0x0010_2000);
    let (v3, e3) = read_vaddr_u32(0x0010_3000);
    let (ctrl_odd, e_odd) = read_vaddr_u32(0x0010_4000);
    invalidate_all_tlb();

    let ok_exc = e0 == "NONE" && e1 == "NONE" && e2 == "NONE" && e3 == "NONE" && e_odd == "NONE";
    let no_carry = (ok_exc && v1 == 0x5000_0001 && v3 == 0x5000_0003) as u32;
    println!(
        "TLB_SUPERPAGE_PFN_OR: el0_pfn_rb={:#x} v0={:#010x} v1={:#010x} v2={:#010x} v3={:#010x} ctrl_odd={:#010x} exc=({},{},{},{},{}) no_carry={}",
        el0_pfn_rb, v0, v1, v2, v3, ctrl_odd, e0, e1, e2, e3, e_odd, no_carry
    );
}

#[repr(C)]
struct EretProbeArgs {
    target_epc: u64,
    probe_a0: u64,
    eret_status: u32,
    restore_status: u32,
    exl_kernel_status: u32,
}

#[unsafe(naked)]
extern "C" fn run_eret_probe(args: *const EretProbeArgs) {
    // Two-step Status write per VR4300 UM ch. 19 p. 622: set EXL=1 with KSU=Kernel first (>=5 NOPs)
    // before changing KSU to User so KSEG0 instructions before ERET never run in User mode.
    core::arch::naked_asm!(
        ".set noreorder",
        "addiu $sp, $sp, -16",
        "sd $ra, 8($sp)",
        "sd $s0, 0($sp)",
        "move $s0, $a0",
        "dla $a0, 1f",
        "lw $a1, 20($s0)",
        "dla $t9, {set_ovr}",
        "jalr $t9",
        "nop",
        "ld $t0, 0($s0)",
        "lwu $t1, 16($s0)",
        "lwu $t2, 24($s0)",
        "ld $a0, 8($s0)",
        "move $v0, $zero",
        "mtc0 $t2, $12",
        "nop",
        "nop",
        "nop",
        "nop",
        "nop",
        "dmtc0 $t0, $14",
        "mtc0 $t1, $12",
        "nop",
        "nop",
        "nop",
        "nop",
        "nop",
        "eret",
        "nop",
        "1:",
        "ld $s0, 0($sp)",
        "ld $ra, 8($sp)",
        "jr $ra",
        "addiu $sp, $sp, 16",
        set_ovr = sym set_exception_return_override,
    );
}

fn test_eret_bit64_timing() {
    // Disjoint VA[31:13] prevents VR4300 32-bit-mode duplicate TLB matches (which compare only
    // VA[31:13]); distinct physical pages keep 32-bit and 64-bit code/data stubs separate.
    const VADDR_32: u64 = 0x0014_0000;
    const VADDR_64: u64 = 0x0000_0001_0018_0000;
    const DATA_SENTINEL_32: u32 = 0xDEAD_0032;
    const DATA_SENTINEL_64: u32 = 0x1357_2468;

    let phys_32 = CODE_SCRATCH_BASE;
    let phys_64 = CODE_SCRATCH_BASE + 0x1000;

    invalidate_all_tlb();
    let el_32 = cop0::make_entry_lo(true, true, true, Coherency::Uncached, (phys_32 >> 12) as u32);
    let el_64 = cop0::make_entry_lo(true, true, true, Coherency::Uncached, (phys_64 >> 12) as u32);
    // SAFETY: Kernel mode; disjoint VPN2[31:13] entries pointing to owned scratch RDRAM, cleared below.
    unsafe {
        cop0::write_tlb(
            0,
            Pagemask::M4K,
            el_32,
            0,
            cop0::make_entry_hi(0, u27::new((VADDR_32 >> 13) as u32), u2::new(0)),
        );
        cop0::write_tlb(
            1,
            Pagemask::M4K,
            el_64,
            0,
            cop0::make_entry_hi(0, u27::new((VADDR_64 >> 13) as u32), u2::new(0)),
        );
        uncached_u32_at(phys_32, 4).write_volatile(DATA_SENTINEL_32);
        uncached_u32_at(phys_64, 4).write_volatile(DATA_SENTINEL_64);
    }

    let orig_status = cop0::status();
    let restore_status = orig_status.with_erl(false).with_exl(true).raw_value();
    let exl_kernel_status = Status::new_with_raw_value(orig_status.raw_value() & !0x0000_FFFF)
        .with_ksu(StatusKSU::Kernel)
        .with_exl(true)
        .raw_value();
    let base_eret_status = Status::new_with_raw_value(orig_status.raw_value() & !0x0000_FFFF)
        .with_ksu(StatusKSU::User)
        .with_exl(true);

    let run_case = |code_phys: usize,
                    w0: u32,
                    target_epc: u64,
                    probe_a0: u64,
                    kx: bool,
                    ux: bool|
     -> (&'static str, u32) {
        // SAFETY: Writes a 3-instruction executable stub into owned uncached scratch RDRAM.
        unsafe {
            uncached_u32_at(code_phys, 0).write_volatile(w0);
            uncached_u32_at(code_phys, 1).write_volatile(Assembler::make_syscall());
            uncached_u32_at(code_phys, 2).write_volatile(Assembler::make_nop());
        }
        icache_invalidate_va_line(target_epc);

        let args = EretProbeArgs {
            target_epc,
            probe_a0,
            eret_status: base_eret_status.with_kx(kx).with_ux(ux).raw_value(),
            restore_status,
            exl_kernel_status,
        };
        let exc = catch_exception(1, || run_eret_probe(&args));
        (exc_name(exc.as_ref()), exc.map_or(0, |(ctx, _)| ctx.v0 as u32))
    };

    // 1. 64-bit opcode as very first instruction at 32-bit EPC
    let daddiu_v0 = Assembler::make_daddiu(GPR::V0, GPR::R0, 0x5A);
    let (op_k0u1_e, op_k0u1_v) = run_case(phys_32, daddiu_v0, VADDR_32, 0, false, true);
    let (op_k1u0_e, op_k1u0_v) = run_case(phys_32, daddiu_v0, VADDR_32, 0, true, false);

    // 2. 64-bit XKUSEG instruction fetch immediately on ERET target (distinct page & return value 0x64)
    let addiu_v0 = Assembler::make_addiu(GPR::V0, GPR::R0, 0x64);
    let (ft_k0u1_e, ft_k0u1_v) = run_case(phys_64, addiu_v0, VADDR_64, 0, false, true);
    let (ft_k1u0_e, ft_k1u0_v) = run_case(phys_64, addiu_v0, VADDR_64, 0, true, false);

    // 3. 64-bit XKUSEG data load as very first instruction at 32-bit EPC (distinct sentinel 0x13572468)
    let lw_v0_a0 = Assembler::make_lw(GPR::V0, 0, GPR::A0);
    let (ld_k0u1_e, ld_k0u1_v) =
        run_case(phys_32, lw_v0_a0, VADDR_32, VADDR_64 + 0x10, false, true);
    let (ld_k1u0_e, ld_k1u0_v) =
        run_case(phys_32, lw_v0_a0, VADDR_32, VADDR_64 + 0x10, true, false);

    invalidate_all_tlb();
    println!(
        "ERET_BIT64_TIMING: op64_k0u1=({},{:#x}) op64_k1u0=({},{:#x}) fetch64_k0u1=({},{:#x}) fetch64_k1u0=({},{:#x}) load64_k0u1=({},{:#x}) load64_k1u0=({},{:#x})",
        op_k0u1_e,
        op_k0u1_v,
        op_k1u0_e,
        op_k1u0_v,
        ft_k0u1_e,
        ft_k0u1_v,
        ft_k1u0_e,
        ft_k1u0_v,
        ld_k0u1_e,
        ld_k0u1_v,
        ld_k1u0_e,
        ld_k1u0_v,
    );
}

#[unsafe(naked)]
extern "C" fn call_boundary_probe(entry: u64, restore_status: u32) -> u64 {
    // Sets a kernel exception-return landing pad at `1:` so both normal returns (`jr $ra` or
    // `jr $a0`) and any fetch/translation fault inside the boundary stub recover cleanly.
    core::arch::naked_asm!(
        ".set noreorder",
        "addiu $sp, $sp, -32",
        "sd $ra, 24($sp)",
        "sd $s0, 16($sp)",
        "move $s0, $a0",
        "dla $a0, 1f",
        "dla $t9, {set_ovr}",
        "jalr $t9",
        "nop",
        "move $v0, $zero",
        "dla $a0, 1f",
        "jalr $s0",
        "nop",
        "1:",
        "ld $s0, 16($sp)",
        "ld $ra, 24($sp)",
        "jr $ra",
        "addiu $sp, $sp, 32",
        set_ovr = sym set_exception_return_override,
    );
}

fn test_pc_plus4_512m_boundary() {
    let p_pre = CODE_SCRATCH_BASE;
    let p_post = CODE_SCRATCH_BASE + 0x1000;
    let p_wrap = CODE_SCRATCH_BASE + 0x2000;

    invalidate_all_tlb();
    let el_pre = cop0::make_entry_lo(true, true, true, Coherency::Uncached, (p_pre >> 12) as u32);
    let el_post = cop0::make_entry_lo(true, true, true, Coherency::Uncached, (p_post >> 12) as u32);
    let el_wrap = cop0::make_entry_lo(true, true, true, Coherency::Uncached, (p_wrap >> 12) as u32);
    // SAFETY: Kernel mode; three non-overlapping KUSEG 4 KiB pages mapped to owned scratch RDRAM.
    unsafe {
        // 0x1FFF_F000 (odd page of VPN2=0x1FFF_E000) -> p_pre
        cop0::write_tlb(
            0,
            Pagemask::M4K,
            0,
            el_pre,
            cop0::make_entry_hi(0, u27::new(0x1FFF_E000 >> 13), u2::new(0)),
        );
        // 0x2000_0000 (even page) -> p_post (expected PC+4 across 512 MiB boundary)
        cop0::write_tlb(
            1,
            Pagemask::M4K,
            el_post,
            0,
            cop0::make_entry_hi(0, u27::new(0x2000_0000 >> 13), u2::new(0)),
        );
        // 0x0000_0000 (even page) -> p_wrap (sentinel if PC+4 wraps bit 28->29)
        cop0::write_tlb(
            2,
            Pagemask::M4K,
            el_wrap,
            0,
            cop0::make_entry_hi(0, u27::new(0), u2::new(0)),
        );
    }

    let restore_status = cop0::status().with_erl(false).with_exl(true).raw_value();

    // Subtest A: sequential PC+4 across 0x1FFF_FFFC -> 0x2000_0000
    // SAFETY: Writes valid MIPS instructions into owned uncached scratch pages before execution.
    unsafe {
        uncached_u32_at(p_pre, 0x3FE).write_volatile(Assembler::make_addiu(GPR::V0, GPR::R0, 1));
        uncached_u32_at(p_pre, 0x3FF).write_volatile(Assembler::make_addiu(GPR::V0, GPR::V0, 10));
        uncached_u32_at(p_post, 0).write_volatile(Assembler::make_addiu(GPR::V0, GPR::V0, 100)); // -> 111
        uncached_u32_at(p_post, 1).write_volatile(Assembler::make_jr(GPR::RA));
        uncached_u32_at(p_post, 2).write_volatile(Assembler::make_nop());
        uncached_u32_at(p_wrap, 0).write_volatile(Assembler::make_addiu(GPR::V0, GPR::V0, 200)); // -> 211 if wrapped
        uncached_u32_at(p_wrap, 1).write_volatile(Assembler::make_jr(GPR::RA));
        uncached_u32_at(p_wrap, 2).write_volatile(Assembler::make_nop());
    }
    icache_invalidate_va_line(0x1FFF_FFF8);
    icache_invalidate_va_line(0x2000_0000);

    let mut seq_val = 0u32;
    let seq_exc = catch_exception(1, || {
        seq_val = call_boundary_probe(0x1FFF_FFF8, restore_status) as u32;
    });

    // Subtest B: BGEZAL link PC+8 and branch across 0x1FFF_FFF8 -> 0x2000_0000 / 0x2000_0004
    // SAFETY: Writes valid MIPS instructions into owned uncached scratch pages before execution.
    unsafe {
        uncached_u32_at(p_pre, 0x3FE).write_volatile(Assembler::make_bgezal(GPR::R0, 2)); // ra=0x2000_0000, target=0x2000_0004
        uncached_u32_at(p_pre, 0x3FF).write_volatile(Assembler::make_nop());
        uncached_u32_at(p_post, 1).write_volatile(Assembler::make_move(GPR::V0, GPR::RA));
        uncached_u32_at(p_post, 2).write_volatile(Assembler::make_jr(GPR::A0));
        uncached_u32_at(p_post, 3).write_volatile(Assembler::make_nop());
        uncached_u32_at(p_wrap, 1).write_volatile(Assembler::make_ori(GPR::V0, GPR::R0, 0xDEAD));
        uncached_u32_at(p_wrap, 2).write_volatile(Assembler::make_jr(GPR::A0));
        uncached_u32_at(p_wrap, 3).write_volatile(Assembler::make_nop());
    }
    icache_invalidate_va_line(0x1FFF_FFF8);
    icache_invalidate_va_line(0x2000_0000);

    let mut link_ra = 0u64;
    let link_exc = catch_exception(1, || {
        link_ra = call_boundary_probe(0x1FFF_FFF8, restore_status);
    });

    invalidate_all_tlb();
    println!(
        "PC_PLUS4_512M: seq_val={} seq_exc={} crossed={} link_ra={:#018x} link_exc={}",
        seq_val,
        exc_name(seq_exc.as_ref()),
        (seq_val == 111 && seq_exc.is_none()) as u32,
        link_ra,
        exc_name(link_exc.as_ref()),
    );
}

#[unsafe(naked)]
extern "C" fn trigger_watch_exl1_postpone(
    watch_addr: usize,
    orig_status: u32,
    restore_status: u32,
) {
    // Phase marker in $v0 distinguishes immediate Watch under EXL=1 (v0=0) from properly postponed
    // Watch firing only after `mtc0 $s1, $12` clears EXL (v0=1).
    core::arch::naked_asm!(
        ".set noreorder",
        "addiu $sp, $sp, -32",
        "sd $ra, 24($sp)",
        "sd $s0, 16($sp)",
        "sd $s1, 8($sp)",
        "move $s0, $a0",
        "move $s1, $a1",
        "dla $a0, 1f",
        "move $a1, $a2",
        "dla $t9, {set_ovr}",
        "jalr $t9",
        "nop",
        "ori $t0, $s1, 0x2",
        "mtc0 $t0, $12",
        "nop",
        "nop",
        "nop",
        "move $v0, $zero",
        "lw $zero, 0($s0)",
        "nop",
        "addiu $v0, $zero, 1",
        "mtc0 $s1, $12",
        "nop",
        "nop",
        "nop",
        "nop",
        "1:",
        "mtc0 $zero, $18",
        "nop",
        "nop",
        "ld $s1, 8($sp)",
        "ld $s0, 16($sp)",
        "ld $ra, 24($sp)",
        "jr $ra",
        "addiu $sp, $sp, 32",
        set_ovr = sym set_exception_return_override,
    );
}

fn test_cop0_watch_lo_hi() {
    let orig_lo = cop0::watch_lo();
    let orig_hi = cop0::watch_hi();
    let orig_status = cop0::status();
    let restore_status = orig_status.with_erl(false).with_exl(true).raw_value();

    // WatchLo=0xFFFF_FFFF targets physical 0xFFFF_FFF8, outside RDRAM/MMIO touched during readback.
    // SAFETY: Kernel mode; WatchLo/WatchHi are cleared immediately after mask readback.
    let (lo_mask, hi_mask) = unsafe {
        cop0::set_watch_hi(0xFFFF_FFFF);
        cop0::set_watch_lo(0xFFFF_FFFF);
        let lo = cop0::watch_lo();
        let hi = cop0::watch_hi();
        cop0::set_watch_lo(0);
        cop0::set_watch_hi(0);
        (lo, hi)
    };

    let watch_va0 = uncached_u32_at(WATCH_SCRATCH_PHYS, 0) as u64;
    let watch_va4 = uncached_u32_at(WATCH_SCRATCH_PHYS, 1) as u64;
    // SAFETY: WATCH_SCRATCH_PHYS is dedicated owned scratch RDRAM not accessed by the handler.
    unsafe {
        uncached_u32_at(WATCH_SCRATCH_PHYS, 0).write_volatile(0xCAFE_0000);
        uncached_u32_at(WATCH_SCRATCH_PHYS, 1).write_volatile(0xCAFE_0001);
    }

    // 1. Write-only watch (W=1, R=0)
    // SAFETY: Armed only for WATCH_SCRATCH_PHYS (untouched by exception handler) and cleared below.
    unsafe {
        cop0::set_watch_hi(0);
        cop0::set_watch_lo((WATCH_SCRATCH_PHYS as u32) | 0x1);
    }
    let (_, r_on_w) = read_vaddr_u32(watch_va0);
    let w_on_w = write_vaddr_u32(watch_va0, 0xCAFE_0002);
    // SAFETY: Disarming WatchLo.
    unsafe { cop0::set_watch_lo(0) };

    // 2. Read-only watch (R=1, W=0) — matches both +0 and +4 inside the 8-byte doubleword
    // SAFETY: Armed only for WATCH_SCRATCH_PHYS and cleared immediately below.
    unsafe {
        cop0::set_watch_hi(0);
        cop0::set_watch_lo((WATCH_SCRATCH_PHYS as u32) | 0x2);
    }
    let w_on_r = write_vaddr_u32(watch_va0, 0xCAFE_0003);
    let (_, r0_on_r) = read_vaddr_u32(watch_va0);
    let (_, r4_on_r) = read_vaddr_u32(watch_va4);
    // SAFETY: Disarming WatchLo.
    unsafe { cop0::set_watch_lo(0) };

    // 3. Probe WatchHi != 0 (VR4300 UM §6.3.8 notes PAddr1 is VR4400-compat and may be ignored)
    // SAFETY: Armed only for WATCH_SCRATCH_PHYS and cleared immediately below.
    unsafe {
        cop0::set_watch_hi(1);
        cop0::set_watch_lo((WATCH_SCRATCH_PHYS as u32) | 0x3);
    }
    let (_, hi_probe) = read_vaddr_u32(watch_va0);
    // SAFETY: Disarming WatchLo/WatchHi.
    unsafe {
        cop0::set_watch_lo(0);
        cop0::set_watch_hi(0);
    }

    // 4. Watch triggered while EXL=1: distinguish immediate trap (phase=0) vs postponed (phase=1)
    // SAFETY: Armed only for WATCH_SCRATCH_PHYS; trigger_watch_exl1_postpone disarms at `1:`.
    unsafe {
        cop0::set_watch_hi(0);
        cop0::set_watch_lo((WATCH_SCRATCH_PHYS as u32) | 0x2);
    }
    let postpone_exc = catch_exception(1, || {
        trigger_watch_exl1_postpone(watch_va0 as usize, orig_status.raw_value(), restore_status);
    });
    let postpone_phase = postpone_exc.map_or(0, |(ctx, _)| ctx.v0 as u32);

    // SAFETY: Restore original WatchLo/WatchHi registers.
    unsafe {
        cop0::set_watch_lo(orig_lo);
        cop0::set_watch_hi(orig_hi);
    }

    println!(
        "COP0_WATCH_LO_HI: lo_mask={:#010x} hi_mask={:#010x} r_on_w={} w_on_w={} w_on_r={} r0_on_r={} r4_on_r={} hi_probe={} exl1_postpone=({},{})",
        lo_mask,
        hi_mask,
        r_on_w,
        w_on_w,
        w_on_r,
        r0_on_r,
        r4_on_r,
        hi_probe,
        exc_name(postpone_exc.as_ref()),
        postpone_phase,
    );
}

fn measure_writefifo_barrier(ptr: *mut u32, mode: u8, tag: u32, iters: u32) -> u32 {
    macro_rules! barrier_asm {
        ($val:expr, $($barrier:literal),+) => {{
            let dt: u32;
            // SAFETY: `ptr` points to 8 bytes of owned uncached scratch RDRAM (`SYNC_SCRATCH_PHYS`);
            // asm reads/writes only offsets 0 and 4 and reads COP0 Count ($9).
            unsafe {
                asm!(
                    ".set noat",
                    ".set noreorder",
                    "lw {tmp}, 0({ptr})",
                    "nop",
                    "sw {val}, 0({ptr})",
                    "sw {val}, 4({ptr})",
                    "mfc0 {t0}, $9",
                    $($barrier,)+
                    "mfc0 {t1}, $9",
                    "nop",
                    "subu {dt}, {t1}, {t0}",
                    ptr = in(reg) ptr,
                    val = in(reg) $val,
                    tmp = out(reg) _,
                    t0 = out(reg) _,
                    t1 = out(reg) _,
                    dt = lateout(reg) dt,
                    options(nostack),
                );
            }
            dt
        }};
    }

    let mut total = 0u32;
    for i in 0..iters {
        let val = tag | i;
        let dt = match mode {
            0 => barrier_asm!(val, "nop"),
            1 => barrier_asm!(val, "sync"),
            _ => barrier_asm!(val, "lw {tmp}, 0({ptr})", "addu {tmp}, {tmp}, $zero"),
        };
        total = total.wrapping_add(dt);
    }
    total
}

fn test_cpu_sync_writefifo() {
    let ptr = uncached_u32_at(SYNC_SCRATCH_PHYS, 0);
    // SAFETY: SYNC_SCRATCH_PHYS is dedicated owned uncached scratch RDRAM.
    unsafe {
        uncached_u32_at(SYNC_SCRATCH_PHYS, 0).write_volatile(0);
        uncached_u32_at(SYNC_SCRATCH_PHYS, 1).write_volatile(0);
    }

    // Warm up NOP and RD paths, then probe a single guarded SYNC first so a trapping SYNC
    // never repeats 64 times and triggers the exception-storm abort.
    let _ = measure_writefifo_barrier(ptr, 0, 0x5A00_0000, 2);
    let _ = measure_writefifo_barrier(ptr, 2, 0x5A02_0000, 2);
    let probe_exc = catch_exception(1, || {
        let _ = measure_writefifo_barrier(ptr, 1, 0x5A01_0000, 1);
    });

    const ITERS: u32 = 64;
    let dt_nop = measure_writefifo_barrier(ptr, 0, 0x5A00_0000, ITERS);
    let mut dt_sync = 0u32;
    let (sync_exc, rb_ok) = if probe_exc.is_some() {
        (probe_exc, 0u32)
    } else {
        let _ = measure_writefifo_barrier(ptr, 1, 0x5A01_0000, 1);
        let exc = catch_exception(1, || {
            dt_sync = measure_writefifo_barrier(ptr, 1, 0x5A01_0000, ITERS);
        });
        // SAFETY: Reads back the two uncached words written by the SYNC loop above.
        let (rb0, rb1) = unsafe {
            (
                uncached_u32_at(SYNC_SCRATCH_PHYS, 0).read_volatile(),
                uncached_u32_at(SYNC_SCRATCH_PHYS, 1).read_volatile(),
            )
        };
        let expected = 0x5A01_0000 | (ITERS - 1);
        (exc, (rb0 == expected && rb1 == expected) as u32)
    };
    let dt_rd = measure_writefifo_barrier(ptr, 2, 0x5A02_0000, ITERS);

    println!(
        "CPU_SYNC_WRITEFIFO: exc={} rb_ok={} dt_nop={} dt_sync={} dt_rd={}",
        exc_name(sync_exc.as_ref()),
        rb_ok,
        dt_nop,
        dt_sync,
        dt_rd,
    );
}

pub fn run_tail_tlb_duplicate_ts() {
    // Runs in TAIL_HAZARD_TESTS after all safe tests and v1 tail output flush: VR4300 UM §6.3.5
    // documents Status.TS as read-only and TLB shutdown as requiring reset to recover.
    invalidate_all_tlb();
    // SAFETY: TLB_SCRATCH_BASE and +0x1000 are dedicated owned uncached scratch RDRAM pages.
    unsafe {
        uncached_u32_at(TLB_SCRATCH_BASE, 0).write_volatile(0x1111_0000);
        uncached_u32_at(TLB_SCRATCH_BASE + 0x1000, 0).write_volatile(0x2222_0000);
    }

    let ts0 = cop0::status().tlb_shutdown() as u32;
    println!("TLB_DUPLICATE_TS_START: ts0={}", ts0);

    let vaddr = 0x0012_0000u64;
    let entry_hi = cop0::make_entry_hi(0, u27::new((vaddr >> 13) as u32), u2::new(0));
    let pfn0 = (TLB_SCRATCH_BASE >> 12) as u32; // 0x280
    let pfn1 = pfn0 + 1; // 0x281 (PFN0|PFN1 and PFN0&PFN1 both stay in valid scratch RDRAM)
    let el0_a = cop0::make_entry_lo(true, true, true, Coherency::Uncached, pfn0);
    let el0_b = cop0::make_entry_lo(true, true, true, Coherency::Uncached, pfn1);

    // SAFETY: Kernel mode; intentionally writes duplicate entries in tail hazard section.
    unsafe {
        cop0::write_tlb(0, Pagemask::M4K, el0_a, 0, entry_hi);
        cop0::write_tlb(1, Pagemask::M4K, el0_b, 0, entry_hi);
    }
    let ts_tlbwi = cop0::status().tlb_shutdown() as u32;

    let (tlbp_idx, ts_tlbp) = if ts_tlbwi == 0 {
        // Seed Index with sentinel 0x3F so a stale read cannot masquerade as entry 0 or 1.
        // SAFETY: Kernel mode; probing the duplicate EntryHi written above.
        unsafe {
            cop0::set_index(0x3F);
            cop0::set_entry_hi(entry_hi);
            cop0::tlbp();
        }
        (cop0::index(), cop0::status().tlb_shutdown() as u32)
    } else {
        (0xFFFF_FFFF, ts_tlbwi)
    };

    let (load_val, load_exc, ts_load) = if ts_tlbwi == 0 && ts_tlbp == 0 {
        let (v, e) = read_vaddr_u32(vaddr);
        (v, e, cop0::status().tlb_shutdown() as u32)
    } else {
        (0xFFFF_FFFF, "SKIP", ts_tlbp)
    };

    // SAFETY: Probing whether Status.TS is software-clearable; preserves all other Status bits.
    unsafe {
        cop0::set_status(cop0::status().with_tlb_shutdown(false));
        asm!("nop; nop; nop", options(nostack));
    }
    let ts_after_clr = cop0::status().tlb_shutdown() as u32;
    if ts_after_clr == 0 {
        invalidate_all_tlb();
    }

    println!(
        "TLB_DUPLICATE_TS: ts0={} ts_tlbwi={} tlbp_idx={:#010x} ts_tlbp={} load_exc={} load_val={:#010x} ts_load={} ts_after_clr={}",
        ts0, ts_tlbwi, tlbp_idx, ts_tlbp, load_exc, load_val, ts_load, ts_after_clr
    );
}

#[unsafe(naked)]
extern "C" fn exec_invalid_cop1_word<const WORD: u32>(
    probe_status: u32,
    orig_status: u32,
    restore_status: u32,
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
        "move $a1, $a2",
        "dla $t9, {set_ovr}",
        "jalr $t9",
        "nop",
        "mtc0 $s0, $12",
        "nop",
        "nop",
        "nop",
        ".word {WORD}",
        "nop",
        "nop",
        "nop",
        "1:",
        "mtc0 $s1, $12",
        "nop",
        "nop",
        "nop",
        "ld $s1, 8($sp)",
        "ld $s0, 16($sp)",
        "ld $ra, 24($sp)",
        "jr $ra",
        "addiu $sp, $sp, 32",
        set_ovr = sym set_exception_return_override,
        WORD = const WORD,
    );
}

fn probe_invalid_cop1_fmt(
    exec_fn: extern "C" fn(u32, u32, u32),
    orig_status: Status,
    orig_compare: u32,
) -> (&'static str, u32, u32) {
    // Enable only Compare (IM7) + IE for timeout recovery if an implementation stalls interruptibly.
    let orig_raw = orig_status.raw_value();
    let probe_status = (orig_raw & !0x0000_FF07) | (1 << 15) | 1;
    let restore_status = orig_status.with_erl(false).with_exl(true).raw_value();
    cop1::set_fcsr(FCSR::DEFAULT);
    // ~0.25s at 46.875 MHz COP0.Count
    cop0::set_compare(c0_count().wrapping_add(11_718_750));

    let exc = catch_exception(1, || exec_fn(probe_status, orig_raw, restore_status));
    cop0::set_compare(orig_compare);

    let fcsr = exc.map_or_else(cop1::fcsr, |(ctx, _)| ctx.fcsr);
    (
        exc_name(exc.as_ref()),
        fcsr.cause_unimplemented_operation() as u32,
        fcsr.raw_value(),
    )
}

pub fn run_tail_invalid_cop1_fmt() {
    // Audit 1.1 #4: Invalid COP1 fmt (18, 22, 31) raises FPE (E=1) on real HW; deadlocks unfixed N64_R2.
    let orig_status = cop0::status();
    let orig_fcsr = cop1::fcsr();
    let orig_compare = cop0::compare();

    let probes: [(u8, extern "C" fn(u32, u32, u32)); 3] = [
        (18, exec_invalid_cop1_word::<0x4640_0000>),
        (22, exec_invalid_cop1_word::<0x46C0_0000>),
        (31, exec_invalid_cop1_word::<0x47E0_0000>),
    ];
    for (fmt, exec_fn) in probes {
        println!("FPU_INVALID_FMT_PROBE: fmt={}", fmt);
        let (exc, unimpl, fcsr) = probe_invalid_cop1_fmt(exec_fn, orig_status, orig_compare);
        println!(
            "FPU_INVALID_FMT_{}: exc={} unimpl={} fcsr={:#010x}",
            fmt, exc, unimpl, fcsr
        );
    }

    cop1::set_fcsr(orig_fcsr);
    // SAFETY: Restores the Status register captured at entry.
    unsafe { cop0::set_status(orig_status) };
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
    test_tlb_superpage_pfn_or();
    test_eret_bit64_timing();
    test_pc_plus4_512m_boundary();
    test_cop0_watch_lo_hi();
    test_cpu_sync_writefifo();
}
