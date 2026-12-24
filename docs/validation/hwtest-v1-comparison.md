# `n64_r2_hwtest` v1 — Real PAL N64 vs `N64_R2` Comparison Report

**Date:** 2026-12-23  
**Hardware Oracle:** Real PAL N64 (4 MiB Jumper Pak) + SummerCart64 `v2.20.2`  
**FPGA Target:** Replay 2 (`N64_R2` PR persona `0x4e363401`, static platform `0189e204`, 8 MiB RDRAM)  
**Test ROM:** `n64-r2-hwtest.z64` (104 KB bare-metal Rust / `nust64`, < 4 MiB RAM, SC64 USB + `0xA030_0000` `"N6LG"` RDRAM log)

---

## 1. Confirmed RTL Accuracy & Performance Bugs on `N64_R2` (19 Distinct Findings)

| # | Test | Real PAL N64 (Oracle) | `N64_R2` (Actual) | Confirmed RTL Root Cause |
|---:|---|---|---|---|
| 1 | `VI_ODD_V_INTR(101)` | `hit=1 cur=100` | **`hit=0` (timeout)** | `rtl/VI.vhd:231` masks bit 0 (`VI_CURRENT[9:1] & '0'`), so odd `VI_V_INTR` never fires |
| 2 | `VI_TYPE0_CURRENT` | `min=0 max=0 nonzero=0` | **`min=39 max=207 nonzero=12342`** | `VI_CURRENT` keeps advancing when `VI_STATUS.TYPE = 00` (video disabled) |
| 3 | `AI_DACRATE_64B` & `AI_BITRATE_64B` | `d400`: `dt=26,696`; `d100`/`d200` w/ `br=0xF` stall on `BITRATE` constraint; `br=0` runs | **`d100=6370, d200=7733, d400=15057` (~1.77× too fast; `br` ignored; min clamp at `0x200`)** | `rtl/AI.vhd`: `AI_BITRATE` commented out, `AI_DACRATE` clamped at `0x200` & clock pacing off |
| 4 | `PI_DIRECT_READ` | `h0=0x8037 h1=0x0000 h2=0x0000 h3=0x8000` (`addr[1]=1` reads next word's hi16 = `addr+2`) | **`h1=0x8000 h3=0x0000`** (`addr[1]=1` reads `addr+6`, extra `+4B` offset!) | `rtl/PI.vhd` direct ROM read `addr[1]=1` `+4` byte offset bug |
| 5 | `PI_DMA_PAGE_TIMING` | `pgs7=17,581`, `pgs2=24,902` (+42% page penalty) | **`pgs7=22,726` (+29% slower), `pgs2=23,438` (+3% only)** | `rtl/PI.vhd` page-crossing timing inaccurate & 29% slower base DMA throughput |
| 6 | `PI_STATUS_RESET_ABORT` | `words_written = 0 / 16384` | **`words_written = 6 / 16384`** | `rtl/PI.vhd` `PI_STATUS.reset` does not immediately abort active DMA FSM |
| 7 | `SI_DRAM_ADDR_ALIGN` | `wr_52=0x123450`, `wr_56=0x123454` (4-byte aligned) | **`wr_52=0x123450`, `wr_56=0x123450`** (8-byte aligned) | `rtl/SI.vhd` forces 8-byte alignment (`~7`) instead of 4-byte (`~3`) |
| 8 | `PIF_JOYBUS_WR_VS_RD` | After SI Write: `ctrl=0x00` (cleared immediately by PIF) | **After SI Write & Read: `ctrl=0x01` never cleared; Joybus only runs on SI Read** | `rtl/PIF.vhd` executes Joybus on SI Read DMA instead of SI Write DMA and never clears byte `0x3F` |
| 9 | `GAMEPAD_NO_PAK_READ_0x02` | *(No pad attached on Real N64)* | **Port 0 responded `0x050002` before Pak Read `0x02`, permanently wedged to `0x83` (No Response) after!** | `rtl/Gamepad.vhd:680-683` sets `stateNext <= IDLE` without updating `state`, permanently hanging controller port FSM |
| 10 | `COP0_EXL1_NESTED_SYSCALL` | `epc=0xffffffff80123450` (`epc_preserved=1`) | **`epc=0xffffffff800006b4` (`epc_preserved=0`)** | `rtl/cpu_cop0.vhd` unconditionally overwrites `EPC` when `Status.EXL=1` |
| 11 | `COP0_EXL1_TLB_REFILL` | `vec=0x80000180`, `epc_preserved=1` | **`vec=0x80000000`, `epc_preserved=0`** | `rtl/cpu_cop0.vhd` checks `ERL=0` instead of `EXL=0` for TLB Refill vector and overwrites `EPC` |
| 12 | `FPU_UNALIGNED` (`LWC1`/`SWC1`/`LDC1`/`SDC1`) | `1, 1, 1, 1` (all 4 raise `AdEL`/`AdES`) | **`0, 0, 0, 0`** (none raise exceptions) | `rtl/cpu.vhd:1936-2027` missing alignment checks on COP1 loads/stores |
| 13 | `FPU_SIGNED_ZERO` (`ADD.S`/`SUB.S`) | `RN=(-0,-0,+0)`, `RM=(-0,-0,-0)` | **`RN=(+0,+0,+0)`, `RM=(+0,+0,+0)`** | `rtl/cpu_FPU.vhd:1337-1339` forces `+0.0` on zero result |
| 14 | `CACHE_ICACHE_HIT_INV_TAG` (`CACHE 0x10`) | `r1=1, after_alias_inv=1, after_real_inv=2` | **`r1=1, after_alias_inv=2, after_real_inv=2`** | `rtl/cpu_instrcache.vhd` `CACHE 0x10` ignores tag comparison and invalidates aliasing lines |
| 15 | `COP0_CONFIG_K0` | `K0=2` actually makes KSEG0 uncached | **`dt_k3=1045, dt_k2=1045` (ignored)** | `rtl/cpu.vhd` hardcodes KSEG0 as cached and ignores `Config.K0` |
| 16 | `RSP_SINGLE_STEP` | `pc_after_1step = 0x0004` | **`pc_after_1step = 0x0014` (ran to `BREAK`)** | `rtl/RSP.vhd` sets `SSTEP` status bit but doesn't halt after 1 instruction |
| 17 | `RDP_DPC_COUNTERS` | `clk=8498 buf=8087 pipe=8224 tmem=0` | **`clk=8875 buf=0 pipe=0 tmem=0`** | `rtl/RDP.vhd` `BUFBUSY`/`PIPEBUSY` counters stubbed |
| 18 | `RDP_COMBINE_NEG_K4K5` | `k4neg=0x303030e0`, `k5neg=0x606060e0` | **`k4neg=0x000000e0`, `k5neg=0xffffffe0`** | `rtl/RDP_CombineColor.vhd` zero-extends 9-bit signed `K4`/`K5` instead of sign-extending |
| 19 | `RDP_COPY_MODE_8B` | `r0=(0x10121212, 0x14161616)` | **`r0=(0x2c2d2623, 0x3a002c29)` (garbage)** | `rtl/RDP_raster.vhd`/`rtl/RDP_pipeline.vhd` Copy mode supports 16-bit only |

---

## 2. Cycle-Timing Benchmarks (Real PAL N64 vs `N64_R2`)

| Benchmark | Real PAL N64 | `N64_R2` | Ratio (`N64_R2` / Real) | Insight |
|---|---:|---:|---:|---|
| `RSP_BENCH` Dual-Issue (256 × 8 SU+VU pairs) | **2,346 ticks** | **3,690 ticks** | **1.57× slower** | Confirms real RSP SU+VU dual-issue advantage |
| `RSP_BENCH` VU→VU RAW (256 × 8 dep `VADD`) | **6,207 ticks** | **6,210 ticks** | **1.00× (EXACT!)** | **Key discovery:** Real N64 RSP silicon *does* stall 3 cycles on back-to-back VU→VU RAW hazards (only accumulator is bypassed, not VRF)! Do **NOT** add VRF forwarding for accuracy mode! |
| `RDP_BENCH_256_8X8_1C` (256 small 8×8 1C rects) | **40,726 ticks** | **100,611 ticks** | **2.47× slower** | Confirms severe penalty of `N64_R2`'s per-primitive write-FIFO drain + HyperRAM writeback |
| `PI_DMA` 2 KiB (`PGS=7`) | **17,581 ticks** | **22,726 ticks** | **1.29× slower** | Confirms PI ROM DMA overhead |

---

## 3. Audit Assumptions Debunked by Real Silicon (DO NOT "Fix" — `N64_R2` Already Matches Hardware!)

Running on real N64 hardware prevented regressions on **9 behaviors** where `N64_R2` already matches real silicon:

1. **`COP0_ADEL_SIDE_EFFECTS`:** Real VR4300i **does** update `EntryHi.VPN2`, `Context.BadVPN2`, and `XContext.BadVPN2` on `AdEL` (bit-exact `ehi=0xc00000ff802e4055`).
2. **`FPU_FR0_ODD_CLOBBER`:** Real VR4300i **does** zero `$f1` when executing `ADD.S $f0, $f2, $f4` with `Status.FR=0`.
3. **`CACHE_DCACHE_INDEX_NO_TLB` (`CACHE 0x01` on KUSEG):** Real VR4300i **does** invoke the TLB and raise `TLBL` when `CACHE 0x01` is given a KUSEG address (`0x00000000`).
4. **`AI_LEN0_NO_IRQ`:** Real N64 **does** fire `MI_INTR.AI` (`irq=1`) when `AI_LEN=0` is written with `AI_CONTROL=1`.
5. **`RSP_BENCH` VU→VU RAW stall:** Real RSP **does** stall 3 cycles on VRF RAW (`6207` vs `6210` ticks).
6. **`RSP_LTV_ADDR3` (`addr[3]=1`):** Bit-for-bit identical (`crc=0xb5c78018`).
7. **`RSP_VRCP_ELT_LT8` (`e < 8`):** Bit-for-bit identical (`vrcp` and `vrsq` all 8 lanes match!).
8. **`RDP_FORCE_BLEND_A255`:** Real N64 outputs `0xff0000e0` identically to `N64_R2`.
9. **`PI_DMA_UNALIGNED_128B` & `FPU_CEIL_L_D`:** Bit-for-bit identical (`crc=0x4e326c7c`, `2^53` trap threshold exact).
