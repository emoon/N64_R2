# `nemu64-test` Hardware Baseline — Real PAL N64 vs `N64_R2`

**Date:** 2026-12-23  
**Test Suite:** `thelemmy/nemu64-test` (baseline below used an early `"N6LG"` RDRAM log mirror at `0xA078_0000`; for the reproducible 4 MiB Jumper Pak + `"N6LG"` (`0x0034_0000`) patch and build guide that runs the full base suite including TLB tests on 4 MiB hardware, see [tools/nemu64_test/README.md](../../tools/nemu64_test/README.md))  
**Hardware Oracle:** Real PAL N64 (4 MiB Jumper Pak) + SummerCart64 `v2.20.2`  
**FPGA Target:** Replay 2 (`N64_R2` PR persona `0x4e363401`, 8 MiB RDRAM)

---

## 1. Base Suite Summary

- **Real PAL N64:** **1,042 / 1,042 passed** up to the TLB tests where the 4 MiB Jumper Pak hit `nemu64-test`'s hardcoded `HEAP_END = 7 MiB`.
- **`N64_R2` (3 passes skipping hangs/panics):**
  - **All ~185 RSP tests and ~180 FPU tests PASSED.**
  - **~15 distinct functional bug groups** and **5 hang / exception-storm groups** identified.

### Confirmed Functional Failure Groups on `N64_R2`

| Category | Failing Tests on `N64_R2` | Root Cause |
|---|---|---|
| **Alignment exceptions** | `Unaligned LWC1`, `Unaligned CACHE (data)`, `Unaligned CACHE (instruction)` | Missing alignment checks on COP1 loads/stores and `CACHE` in `rtl/cpu.vhd` |
| **32-bit `MULT` upper-bit sign-ext** | `MULT` (non-sign-extended 64-bit inputs), `MULT (randomized)` | `rtl/cpu_mul.vhd` / `rtl/cpu.vhd` 32-bit `MULT` treats non-canonical 64-bit inputs differently from VR4300i silicon |
| **`LL` / `SC` semantics** | `LL/SC: LLAddr is observational; SC gates on LLBit only` | `SC` checks `LLAddr` match instead of gating solely on `LLBit` |
| **D-cache & `CACHE` ops** | `Read cached vs uncached` (`LLD`), `Index Load Tag`, `Hit WB Inv`, `Hit WB`, `Hit Inv`, `Index WB Inv`, `Create Dirty Exclusive`, manual clean/dirty/illegal tag writes, move cache line, `Hit Inv` / `Index WB Inv` dirty-bit preservation | `rtl/cpu_datacache.vhd`: `TagLo` state/dirty tracking, `IndexStoreTag` dirty-bit behavior, and eviction checks (`dirty` without `valid`) |
| **I-cache & `CACHE` ops** | Self-modifying code within basic block, `IndexInvalidate`, `HitInvalidate`, `Fill`, `IndexStoreTag`, `HitWriteBack`, `CACHE 0x04/0x10/0x14/0x18` | `rtl/cpu_instrcache.vhd` & `rtl/cpu.vhd`: `0x04`/`0x14`/`0x18` unimplemented, `0x10` ignores tag, `TagLo` bit layout |
| **PI Cart direct reads/writes** | `cart: Read16`, `cart: Read8`, `cart-writing: Temp value decay` | `rtl/PI.vhd`: direct cart read at `addr[1]=1` `+4B` offset bug & write-latch decay |
| **COP0 register masking / 64-bit** | `Context (sign extension)`, `XContext (masking, mixed)`, `ExceptPC (no masking)`, `EntryHi (masking)`, `TagLo (masking)`, `TagHi (masking)`, `Unused COP0 Registers` | `rtl/cpu_cop0.vhd`: 32-bit `MTC0` truncation / wrong masking on `Context`, `XContext`, `EPC`, `EntryHi`, `TagLo`, `TagHi` (must read 0), and `COP0_LATCH` |
| **Reserved / CO encodings** | `Reserved integer/COP0 encodings raise RI`, `CO operand bits: funct 0x10 raises RI regardless` | `rtl/cpu.vhd` / `rtl/cpu_cop0.vhd` missing `RI` decode for reserved opcodes and COP0 `CO` funct `0x10` |
| **Delay-slot cascade exceptions** | `Syscall` / `Break` in delay slot of inner jump / `JAL` in delay-slot cascade | `rtl/cpu.vhd` / `rtl/cpu_cop0.vhd` `EPC` / `BD` tracking on branch-in-delay-slot cascades |
| **`LWR` & RDRAM Regs** | `rdram: LWR` (offset 0), `rdram-regs: Read 0x00` (`LD`), `rdram-regs: Read more` (`0xA3F00000`) | `rtl/cpu.vhd` (`LWR` offset 0 sign-ext/merge) and `rtl/RDRAMRegs.vhd` (64-bit / reset register readback) |

### Hang / Exception-Storm Groups on `N64_R2`
1. `Privilege: kernel->user via ERET and trap return` (privilege & `ERET` transition hang)
2. `COP0`/`CACHE` unimplemented/privilege exception storms in pass 2/3
3. `EntryHi` / TLB exception storm at end of pass 3

---

## 2. Timing, Cycle & CP0-Hazards Suite (`--no-default-features --features timing,cycle,cop0hazard`)

| Metric | Real PAL N64 | `N64_R2` | Notes |
|---|---:|---:|---|
| **Runtime** | `1.00s` | `1.17s` | `N64_R2` ~17% slower overall |
| **Timing** | `1,607 / 1,616` (99% — 9 RDRAM averages ~1.3 cyc higher due to PAL / 4 MiB) | **`165 / 1,616` (10%)** | `MFC0 Count` off by +2 cyc (`Just NOPs`), blocking `MULT`/`DIV` (+2 cyc), unconditional load/COP0 stalls, `CACHE` timing, `RSP Timing: SLL` (3 vs 1 cyc) |
| **Cycle** | `7 / 9` (2 stale `Cause.IP7` diffs from `base=0` ordering) | **`7 / 9` (77%)** | Fails `Fire exception through CTC1` (`Cause.CE`) |
| **CP0-Hazards** | `3 / 5` (2 stale `Cause.IP7` diffs from `base=0` ordering) | **`1 / 5` (20%)** | Fails `Random` decrement/masking/early-read, `MTC0/MFC0 COUNT` hazard, `Compare` signalling, `SoftwareInterrupt1` hazard |
