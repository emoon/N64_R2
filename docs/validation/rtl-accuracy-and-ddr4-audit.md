# N64_R2 Full RTL Accuracy, Dedicated DDR4, and Turbo Mode Audit

*Target FPGA: Altera Agilex 5 E-Series 013B (`A5ED013BB32AE4S`) • Hardware oracle: Real PAL N64 + SummerCart64 (`v2.20.2`)*


> **Post-Audit Silicon Verification Note:** Subsequent live testing on a real PAL N64 (`hwtest-v1-comparison.md`) confirmed 19 findings below and **debunked 9 static audit assumptions** where `N64_R2` already matches real hardware (`AdEL` COP0 side effects, `FR=0` odd-reg zeroing, `CACHE 0x01` KUSEG TLB, `AI_LEN=0` IRQ, RSP 3-cycle VU→VU RAW stall, `LTV` `addr[3]=1`, `VRCP`/`VRSQ` `e<8`, `forceBlend` `alpha=255`, `CEIL.L.D` `2^53`). Always cross-check against [hwtest-v1-comparison.md](hwtest-v1-comparison.md) before modifying RTL.

---

## Executive Verdict

The earlier "~75% implemented" estimate conflates **three very different dimensions** of the codebase:

| Dimension | Score | Reality Check |
|---|---:|---|
| **Functional / Architectural Accuracy** (`rtl/*.vhd`) | **~88–93%** | Mature MiSTer N64 core. Implements the genuinely hard silicon quirks (Angrylion-grade RDP, 3-point texture filter, 9th-bit RDRAM coverage/dZ, 48-bit VU clamping, VR4300i FPU NaN/denormal/FS rules, 5×3 VI AA + divot, PI 128B/2KiB-row DMA, AI 8 KiB carry bug, CIC-6105, 64DD). Still has **~35 concrete hardware accuracy bugs & missing edge cases** testable on your N64 + SC64. |
| **Cycle-Timing / Microarchitectural Accuracy** (`rtl/*.vhd`) | **~70–75%** | **This is the real "~75%" gap.** CPU stalls unnecessarily on every load & blocks on MULT/DIV; RSP is single-issue with 3-cycle VU RAW stalls (slower per MHz than real hardware); RDP drains all write FIFOs after every triangle; DPC perf counters are stubbed; sequential 1–32 cycle JTLB scans + forced ITLB-miss I-cache fills. |
| **Replay 2 Integration** (`rtl/r2/*.sv`) | **~55%** | Early bring-up. Boots games at 640×240 NTSC, but PAL/MPAL video PLLs, save persistence, 64DD, RTC, savestates, interlace signaling, controller host daemon, PR audio (`o_audio_ena = 0`), and all VI/turbo knobs are tied off or missing. |

> [!IMPORTANT]
> **Dedicated full-speed FPGA DDR4 is a major upgrade on the Agilex 5 013B** — not just for capacity, but for **accuracy, 013B fit, RDP performance, and turbo mode**. It fixes the 013B's 358-M20K video capture blocker, eliminates the 75 ns/word HyperRAM RDP writeback bottleneck, *beats* our current fixed-latency HyperRAM on random read latency (~80–135 ns vs ~180 ns), removes HyperRAM capture calibration / bad-die workarounds, and unlocks >64 MiB ROMs, 64DD, and savestates.

---

## 1. Subsystem-by-Subsystem Accuracy Audit

### 1.1 CPU, COP0, FPU, TLB & Caches (~88–90% functional, ~70–75% timing)

**What is genuinely accurate:**
- Full 64-bit VR4300i ISA including `LWL`/`LWR` (with bit-31 sign-ext), `LDL`/`LDR`, `SWL`/`SWR`/`SDL`/`SDR`, `LL`/`LLD`/`SC`/`SCD`, `COP0_LATCH`/`COP2Latch`, `PRId = 0x0B22`, `divider.vhd` 65-bit div-by-0 / `INT_MIN/-1`.
- Authentic VR4300i FPU silicon quirks (`cpu_FPU.vhd`): all 4 rounding modes, denormal → `E`, `FS=1` flush-to-zero, legacy MIPS qNaN/sNaN polarity & canonical NaNs, 55-bit/53-bit integer conversion traps, exact 29/58-cycle `SQRT`/`DIV` and 3-cycle `ADD`/`SUB`.
- Real cache geometries: 16 KB direct-mapped I-cache (32 B lines), 8 KB write-back D-cache (16 B lines), no DMA snoop.

**Concrete bugs & accuracy gaps:**
1. **Nested exceptions while `Status.EXL = 1` corrupt `EPC` / `Cause.BD` and mis-vector TLB Refill** — [cpu_cop0.vhd](../../rtl/cpu_cop0.vhd#L492-L517), [L665-L672](../../rtl/cpu_cop0.vhd#L665-L672), [L795-L803](../../rtl/cpu_cop0.vhd#L795-L803): overwrites `EPC`/`BD` unconditionally; checks `ERL=0` instead of `EXL=0` for refill vector; zero-extends `exceptionPC(63:32)` instead of sign-extending in 32-bit mode.
2. **`AdEL`/`AdES` corrupts `EntryHi`, `Context`, `XContext`** — [cpu_cop0.vhd](../../rtl/cpu_cop0.vhd#L835-L862) (real hardware updates `BadVAddr` only).
3. **Unaligned `LWC1`/`SWC1`/`LDC1`/`SDC1` never raise `AdEL`/`AdES`** — [cpu.vhd](../../rtl/cpu.vhd#L1936-L2027).
4. **Invalid COP1 `fmt` deadlocks the CPU** — [cpu_FPU.vhd](../../rtl/cpu_FPU.vhd#L355-L456), [cpu.vhd](../../rtl/cpu.vhd#L2789) (missing `else` leaves `stall3=1` until timeout instead of raising `E`).
5. **FPU `ADD`/`SUB` signed-zero bug** — [cpu_FPU.vhd](../../rtl/cpu_FPU.vhd#L1337-L1339): forces `+0.0` on zero result, breaking `(-0.0)+(-0.0)`, `(-0.0)-(+0.0)`, and `x-x` in `RM` mode.
6. **FPU `FR=0` single-precision ops clobber paired odd register with `0`** — [cpu_FPU.vhd](../../rtl/cpu_FPU.vhd#L637-L638), [L932](../../rtl/cpu_FPU.vhd#L932); also `CEIL.L.D(2^53 - 0.5)` misses `E` overflow trap ([L1745](../../rtl/cpu_FPU.vhd#L1745)).
7. **`CACHE` instruction bugs** — [cpu.vhd](../../rtl/cpu.vhd#L1915-L1927), [cpu_instrcache.vhd](../../rtl/cpu_instrcache.vhd#L211-L225), [cpu_datacache.vhd](../../rtl/cpu_datacache.vhd#L347-L392):
   - I-cache `0x04` (Index Load Tag), `0x14` (Fill), `0x18` (Hit WB) unimplemented (`error_instr`).
   - I-cache `0x10` (Hit Invalidate) ignores tag comparison and skips TLB translation.
   - D-cache Index ops `0x01`/`0x05`/`0x09` spuriously invoke TLB translation (will TLB-miss on KUSEG index addresses!).
   - Eviction & Create Dirty Exclusive check `dirty=1` without checking `valid=1`.
8. **Privilege, segment & fetch-error holes** — [cpu.vhd](../../rtl/cpu.vhd#L1703-L1738), [L2134-L2135](../../rtl/cpu.vhd#L2134-L2135), [L2214-L2315](../../rtl/cpu.vhd#L2214-L2315), [L3353](../../rtl/cpu.vhd#L3353): no Stage-1 fetch `AdEL`; `COP0`/`CACHE` ignore User/Supervisor privilege & `CU0`; 64-bit User mode allows kernel access above `0xFFFFFFFFFF`; 32-bit sign-ext check misses upper words like `0x00000001_80000000`; `PC+4` wraps at 512 MB boundaries; `WatchLo`/`WatchHi` stubbed; `Config.K0` truncated to 2 bits and ignored (KSEG0 hardcoded cached).
9. **TLB address & timing defects** — [cpu_cop0.vhd](../../rtl/cpu_cop0.vhd#L954-L1019), [L1185](../../rtl/cpu_cop0.vhd#L1185), [cpu.vhd](../../rtl/cpu.vhd#L1132-L1142):
   - Uses `+` instead of `or` when combining superpage PFN + offset; truncates physical addresses to 29 bits; no `Status.TS` duplicate detection; `bit64mode` lags `ERET` by 1 cycle.
   - Sequential 1–32 cycle JTLB scan fronted by 4 KB-only micro-TLBs; every mini-ITLB miss unconditionally forces a full RDRAM I-cache fill even if the line is already cached!
10. **Pipeline timing & `Count` quirks** — [cpu.vhd](../../rtl/cpu.vhd#L2690-L2787), [cpu_cop0.vhd](../../rtl/cpu_cop0.vhd#L632-L639), [L713-L716](../../rtl/cpu_cop0.vhd#L713-L716): unconditional 1-cycle stall on every load/COP0/COP2 read; synchronous blocking `MULT`/`DIV`; boot-time `Count` hack adds `0x00F00000` on first `MTC0 Count` unless `DISABLE_BOOTCOUNT=1`; `Compare` checked twice per `Count` tick; `SYNC` does not drain `writefifo`.

---

### 1.2 RSP (~90% functional, ~60–65% timing)

**What is accurate:** 8-lane 48-bit vector ALU + clamping, `RSP_divtable` 1024×16 reciprocal/rsqrt ROM, `VZERO`/`VNOP`/`MFC2`/`MTC2` quirks, DMEM unaligned wrap, DMA alignment/4KB wrap/skip/count, atomic `SP_SEMAPHORE`.

**Concrete bugs & accuracy gaps:**
1. **Single-issue only (no SU+VU dual-issue)** — [RSP.vhd](../../rtl/RSP.vhd#L706-L727), [RSP_core.vhd](../../rtl/RSP_core.vhd#L545-L571): 32-bit IMEM fetch gives half the peak IPC of real RSP.
2. **No VU register forwarding (3-cycle RAW stall) + spurious stalls** — [RSP_core.vhd](../../rtl/RSP_core.vhd#L651-L659), [L923-L952](../../rtl/RSP_core.vhd#L923-L952), [L2002-L2006](../../rtl/RSP_core.vhd#L2002-L2006): VU→VU dependencies stall 1–3 cycles (real HW: 0); `MFC2`/`CFC2`/`VNOP`/`VRCP`/`VMOV` trigger false stalls; scalar loads & `MFC0` stall unconditionally.
3. **`LTV` swaps 8-byte halves when `addr[3] = 1`; `STV` unaligned** — [RSP_core.vhd](../../rtl/RSP_core.vhd#L1471-L1479), [L1987-L1990](../../rtl/RSP_core.vhd#L1987-L1990).
4. **`VRCP`/`VRSQ` wrong element when `e < 8`** — [RSP_core.vhd](../../rtl/RSP_core.vhd#L1508-L1509) bypasses broadcast remapping relative to `de`.
5. **`SP_STATUS` single-step (`bit 5`) and `iofull` (`bit 4`) unimplemented** — [RSP.vhd](../../rtl/RSP.vhd#L421-L422), [L767](../../rtl/RSP.vhd#L767).
6. **DMA overwrite & missing reset** — [RSP.vhd](../../rtl/RSP.vhd#L405-L414) overwrites pending DMA without checking `dmafull`; [RSP_vector.vhd](../../rtl/RSP_vector.vhd#L95-L103) and [RSP_divsqrt.vhd](../../rtl/RSP_divsqrt.vhd#L34-L37) have no `reset` port (accumulator/flags/div state survive soft reset).

---

### 1.3 RDP (~94% functional, ~70% timing)

**What is accurate:** Angrylion-grade 4×2 subpixel coverage, 64-entry `normPoint`/`normSlope` perspective correction, 8-bank 4 KB TMEM with odd-line XOR, 3-point barycentric texture filter, 2-cycle `TEXEL0/1` swap & 1-cycle `COMBINED` quirks, 18-bit float Z + `dZ` + all 4 `zMode`s, Magic Square/Bayer/LFSR dithering, 9th-bit CVG/dZ storage.

**Concrete bugs & accuracy gaps:**
1. **Copy Mode is 16-bit only & lacks unaligned backwards copy** — [RDP_raster.vhd](../../rtl/RDP_raster.vhd#L929-L934), [RDP_pipeline.vhd](../../rtl/RDP_pipeline.vhd#L441-L475), [L799-L819](../../rtl/RDP_pipeline.vhd#L799-L819).
2. **Chroma Key (`key=1`) & `midTexel` unimplemented** — [RDP_CombineAlpha.vhd](../../rtl/RDP_CombineAlpha.vhd#L169-L170), [RDP_command.vhd](../../rtl/RDP_command.vhd#L234-L284).
3. **1-Cycle LOD `dS/dY`, `dT/dY` broken** — [RDP_pipeline.vhd](../../rtl/RDP_pipeline.vhd#L1440-L1461): Y-derivatives only update on `step2` (2-cycle mode).
4. **Combiner `K4`/`K5` zero-extended instead of sign-extended & 2-bit Noise** — [RDP_CombineColor.vhd](../../rtl/RDP_CombineColor.vhd#L102-L138): negative `K4`/`K5` become `+256..+511`; `NOISE` outputs 4 levels instead of 8.
5. **`biLerp0`/`biLerp1` and 2-cycle filtered YUV (`convertOne=1`) bugs** — [RDP_TexFetch.vhd](../../rtl/RDP_TexFetch.vhd#L716) ignores `step2`; [RDP_TexSingle.vhd](../../rtl/RDP_TexSingle.vhd#L341-L351) feeds unfiltered texel 0 into cycle-1 YUV conversion.
6. **Blender deviations** — [RDP_BlendColor.vhd](../../rtl/RDP_BlendColor.vhd#L75-L83), [L119](../../rtl/RDP_BlendColor.vhd#L119): skips blending at `alpha=255` even with `forceBlend=1` (misses real N64's `1/32` bleed); cycle-1 `MEMORY_COLOR` uses current pixel instead of previous pixel.
7. **Texture clamp `index_calc_N` unclamped & TLUT edge cases** — [RDP_TexTile.vhd](../../rtl/RDP_TexTile.vhd#L104-L156); [RDP.vhd](../../rtl/RDP.vhd#L1047-L1071) mirrors only TMEM bank 4 for palette RAM; `LoadTLUT` assumes 16-bit `tex_size`.
8. **Unaligned 16-bit FillRectangle clobbers neighboring 9th-bit coverage** — [RDP.vhd](../../rtl/RDP.vhd#L1487-L1519).
9. **`DDR3Mux` 4 MiB Z-buffer typo** — [DDR3Mux.vhd](../../rtl/DDR3Mux.vhd#L373) checks `rdpfifo_Dout(83)` instead of `rdpfifoZ_Dout(83)`.
10. **`DISABLEDITHER = '1'` bug** — [RDP_DitherFetch.vhd](../../rtl/RDP_DitherFetch.vhd#L102-L105) forces `000` (rounds every non-zero pixel UP instead of disabling dither).
11. **DPC counters & sync serialization** — [RDP.vhd](../../rtl/RDP.vhd#L484-L585), [RDP_command.vhd](../../rtl/RDP_command.vhd#L209-L221): `DPC_CLOCK` disabled on CIC 6105; `BUFBUSY`/`PIPEBUSY` hardcoded `1` (`-- hack`); `TMEM` always `0`; `SyncLoad`/`SyncPipe`/`SyncTile` are NOPs masked by draining all 4 write FIFOs after every single primitive; `sdram_request <= read9` fires every scanline even in Fill/32-bit mode ([RDP.vhd](../../rtl/RDP.vhd#L678)).

---

### 1.4 VI, Peripherals & Bus (~85–90% functional)

**What is accurate:** VI 5×3 6-tap AA (`penmin`/`penmax`), 3-tap divot, 8/7px guard bands, 2.10 H/V bilinear resampling, built-in deblur/filter-bypass hooks; PI 128B/2KiB-row unaligned DMA & I/O write-latch; AI 8 KiB boundary carry bug; CIC-6105 challenge/response; 64DD ASIC/BM/RTC; Animal Forest RTC.

**Concrete bugs & accuracy gaps:**
1. **`Gamepad.vhd` hard-hang bug** — [Gamepad.vhd](../../rtl/Gamepad.vhd#L680-L683): Pak Read (`0x02`) on a controller with no pak sets `stateNext <= IDLE` without updating `state`, permanently hanging the controller FSM. (Also Transfer Pak RAM bank check typo at [L935](../../rtl/Gamepad.vhd#L935), Rumble only matches `0xC000`, Pak addr CRC5 ignored.)
2. **PIF Joybus executes on SI read instead of SI write** — [PIF.vhd](../../rtl/PIF.vhd#L631-L682), [L784](../../rtl/PIF.vhd#L784): `0x01`/`0x02` in byte `0x3F` don't execute on SI write DMA and `0x01` is never cleared, so write-only Joybus commands are delayed and consecutive SI reads re-execute them. EEPROM ignores `SAVETYPE=0` and doesn't wrap 4Kbit at 64 blocks ([L954-L1017](../../rtl/PIF.vhd#L954-L1017)).
3. **VI bugs & approximations**:
   - **Gamma** uses 7-bit shifted `sqrt()` + generic 23-bit LFSR instead of real N64 gamma/dither ROM LUT ([VI_sqrt.vhd](../../rtl/VI_sqrt.vhd#L44), [VI_outProcess.vhd](../../rtl/VI_outProcess.vhd#L269-L297)).
   - **Odd `VI_V_INTR` never fires** ([VI.vhd](../../rtl/VI.vhd#L231) compares against `VI_CURRENT[9:1] & '0'`).
   - **9th-bit `addr9_offset` unsigned underflow** ([VI_linefetch.vhd](../../rtl/VI_linefetch.vhd#L217-L219)) wraps mod 16 when `rdram_address(4:1) < 2`.
   - **9th-bit RDRAM coherence**: only RDP writes 9th bits; CPU/PI/RSP/SI writes leave stale/all-1 coverage; `MI_MODE_EBUS` / `MI_MODE_UPPER` unimplemented ([MI.vhd](../../rtl/MI.vhd#L78-L79)).
   - Unsynchronized binary `VI_CURRENT` CDC ([VI_videoout_async.vhd](../../rtl/VI_videoout_async.vhd#L127-L130)); non-zero reset sync defaults; hardcoded 640px/700px caps; `VI_CURRENT` runs even when `TYPE = 00`.
4. **PI bugs** — [PI.vhd](../../rtl/PI.vhd#L248-L251), [L379-L382](../../rtl/PI.vhd#L379-L382), [L486-L489](../../rtl/PI.vhd#L486-L489), [L679-L706](../../rtl/PI.vhd#L679-L706), [L768-L772](../../rtl/PI.vhd#L768-L772), [L854-L920](../../rtl/PI.vhd#L854-L920): direct ROM read at `addr[1]=1` has `+4` byte offset bug; page-crossing checks `PI_DRAM_ADDR` instead of `PI_CART_ADDR`; 64DD IPL misclassified as Domain 2; `PI_STATUS[0]` reset doesn't abort active DMA FSM; open-bus DMA fires stale SDRAM read; RDRAM→Cart DMA unpaced; FlashRAM missing `0x3C` chip erase.
5. **AI & SI bugs** — [AI.vhd](../../rtl/AI.vhd#L58), [L172-L179](../../rtl/AI.vhd#L172-L179), [L262-L264](../../rtl/AI.vhd#L262-L264): `AI_BITRATE` commented out; `AI_LEN=0` wrongly enqueues & fires IRQ; min `AI_DACRATE` clamped to `0x200` (real HW: `0x84`); unsynchronized `AI_DACRATE` CDC. [SI.vhd](../../rtl/SI.vhd#L154-L170): `SI_DRAM_ADDR` forced 8B-aligned (real: 2B); missing 4B DMA regs `WR4B`/`RD4B`.
6. **MI / RI / RDRAMRegs** — [memorymux.vhd](../../rtl/memorymux.vhd#L445-L531): unaligned MI Repeat write drops trailing bytes; unmapped addresses hang CPU permanently; no register address mirroring; `RI.vhd` is a pure scratchpad; `RDRAMRegs.vhd` lacks `0x03F80000` broadcast write and `RAMSIZE8` masking.

---

## 2. Agilex 5 013B Fit, Timing & Replay 2 Wrapper State

From `build/fitcheck_013b/` and `build/r2_block_ooc/` (`A5ED013BB32AE4S`, Quartus Prime Pro 26.1.0):

| Resource | `R2_N64_Block` (OOC) | Projected Full 013B (w/ Shell + EMIF DDR4) | 013B Capacity |
|---|---:|---:|---:|
| **ALMs** | 28,186 (60%) | **~38,200 – 39,700 (~82–85%)** | 46,800 |
| **M20K Blocks** | 126 (35%) | **~150 – 170 (~42–47%)** *(with DDR4 video scanout!)* | 358 |
| **DSP Blocks** | 55 (29%) | **~55 – 60 (~29–32%)** | 188 |
| **Hard Memory Controllers** | 0 | **1** (for dedicated FPGA DDR4) | 4 |

**013B Timing Headroom (OOC, Slow 0C corner):**
- `clk1x` (62.5 MHz): intra-clock Fmax **88.5 MHz** (`+4.69 ns`); worst path is `clk93 → clk1x` (`+2.31 ns` on 5.33 ns edge: `error_FPU → errorEna`, then CPU `iSyncFifo`).
- `clk93` (93.75 MHz): Fmax **128.9–133.3 MHz** (`+2.91–3.16 ns`; critical path `writebackForwardValue1 → stall1` / `cpu_mul → FPU`).
- `clk2x` (125 MHz): Fmax **203.5–233.6 MHz** (`+3.08–3.72 ns`).
- **Untapped headroom:** Quartus's Hyper-Retimer is currently blocked by the 28 `errorCode` latches (`n64top.vhd:228`) and retiming restrictions (only 3–6 Hyper-Registers used chip-wide).

**Key Replay 2 Wrapper Gaps (`rtl/r2/`):**
- **No PAL (`49.656530 MHz`) or MPAL (`48.628322 MHz`) video PLL** (NTSC only — matters directly since your reference N64 is PAL!).
- **PR persona audio muted** (`o_audio_ena = 1'b0` in [r2_n64_persona.sv](../../rtl/r2/r2_n64_persona.sv#L65)); `video_interlace` unconnected.
- **No 32 B read buffer in `n64_pr_cart.sv`**: fetches 256-bit DDR4 lines and discards 28 of 32 bytes on every single word read!
- **All 13 VI/RDP filter toggles (`VI_DEBLUR`, `VI_AAOFF`, etc.) and `FASTRAM`/`FASTROM`/`FASTBUS`** hardcoded off.
- **Saves persistence, 64DD, RTC, savestates, mouse/keyboard/SNAC** tied off; controllers wired in RTL but untested / no host daemon.

---

## 3. Dedicated Full-Speed FPGA DDR4 vs. HyperRAM on 013B

> [!TIP]
> **Short answer: YES, dedicated full-speed FPGA DDR4 matters a LOT for N64 on 013B — move to it.**

| Metric | Current Flat HyperRAM (3× 64 MiB @ 200 MHz) | Dedicated FPGA DDR4 (Agilex 5 Hard EMIF) |
|---|---|---|
| **013B Video Capture Blocker** | **Blocked** (`R2_Amiga_Cap` takes ~640 M20K vs 358 M20K on 013B) | **Solved** — stream video scanout/capture through DDR4 instead of M20K |
| **RDP Single-Word Writeback** (`DDR3Mux` `BURSTCNT=1`) | **106.7 MB/s** (75 ns / 8 B write — starves RDP!) | **1.2–4+ GB/s** (Hard EMIF posts & merges writes every 1–2 cycles) |
| **Random-Access Read Latency** | **~175–185 ns** (fixed 14-cyc RLAT + 10-cyc capture + CDC) | **~75–95 ns row-hit / ~110–140 ns row-miss** — *faster even on misses!* |
| **Max ROM / 64DD / Savestates** | 64 MiB ROM max; 64DD & savestates unreachable; Chip 1 bad die | **112 MiB ROM + 64DD (96 MiB) + Savestates (64 MiB) + Saves + FB** effortlessly |
| **Board Complexity** | Needs `sweep`/`memsweep` calibration, 1 KiB burst-wrap splits | Hard EMIF handles calibration natively, no 1 KiB wrap splits |
| **013B Logic Cost** | ~1,594 ALMs, 8 M20K | ~2,000–3,500 ALMs, ~20–35 M20K, 1 of 4 HMCs (net +0.4–1.9k ALMs) |

### Crucial Design Notes for DDR4 on 013B
1. **9th-bit RDRAM (1 MiB) cannot live raw in 013B M20K** (`1 MiB = 8.39 Mbit` > 013B's entire `7.33 Mbit` / 358 M20K). Instead, either:
   - Store 9th-bit RDRAM in **dedicated DDR4** (e.g., packed into a 9th byte per 8B word / 16B stride or dedicated 1 MiB region) fronted by a **small 4–16 KiB M20K cache** (only 2–8 M20K), **OR**
   - Keep a **hybrid** with 1 MiB 9th-bit on one HyperRAM chip while RDRAM + ROM + 64DD + video scanout live on DDR4. *(Putting everything in dedicated DDR4 + tiny M20K cache is cleaner and removes HyperRAM calibration completely.)*
2. **Don't leave `DDR3Mux` / `SDRamMux` adapters naive on DDR4:**
   - Add a **32 B (or 4 KiB) read line-cache** on the Cart/SDRAM DDR4 adapter so sequential PI ROM DMAs and VI/RDP 9th-bit reads hit 7 of 8 times (~16 ns instead of 8× DDR4 round-trips).
   - Add **write-burst coalescing** on `DDR3Mux`'s `rdpfifo`/`rdpfifoZ` and stop draining all 4 write FIFOs after every single triangle (implementing real `SyncPipe`/`SyncTile`/`SyncLoad` hazard tracking).

---

## 4. Analogue 3D "Turbo Mode" Feasibility on Agilex 5 013B

| Tier / Feature | Mechanism | 013B Feasibility | Real-World Impact |
|---|---|---|---|
| **Tier 1: Zero-Wait & Clean Video** (`FASTRAM`, `FASTROM`, `FASTBUS`, VI Deblur / AA / Bilinear / Gamma / Dedither / Divot off) | Expose existing `n64top` ports in `r2_n64_regs.sv` (fix `DISABLEDITHER` bug) | **Immediate (~20 ALMs)** | Huge speedup on memory-bound games + razor-sharp Analogue 3D-style video modes |
| **Tier 2: Microarchitectural Un-bottlenecking** (CPU load-use-only stalls + async MULT/DIV + PageMask TLB; RSP VU forwarding; DDR4 burst writes + stop per-tri RDP drain) | Targeted RTL fixes in `cpu.vhd`, `RSP_core.vhd`, `RDP_command.vhd`, DDR4 adapters | **High (~1–2k ALMs)** | **Simultaneously improves hardware accuracy AND boosts speed** (especially RSP & small-triangle 3D games) |
| **Tier 3A: Decoupled CPU @ 125 MHz (+33%)** ("Enhanced / Unleashed") | Run `clk93` at 125 MHz (2:1 with `clk1x`) gated by `ce_93` (3/4 stock, 4/4 turbo); decouple `COP0.Count` ticker; harden `clk93↔clk1x/clk2x` CDCs (`dcache_data.sv`, `iSyncFifo`) | **High — Best OC ROI** | Actually **adds +2.67 ns** setup margin on `clk93→clk1x` vs stock 3:2! Massive boost for GoldenEye/Perfect Dark/Conker |
| **Tier 3B: Synchronous System OC (CPU+RSP+RDP)** | Scale 2:3:4 PLL together | **Moderate: ~1.20×–1.25× out of box; ~1.33× w/ minor pipelining** | Boosts raw RDP fillrate (75–83 Mpx/s) & RSP geometry together |
| **Tier 4: Multi-Pipe 2×/4× Internal HD RDP** | Duplicate `iRDP` pipelines (~8k ALMs, 40 DSPs each) | **Not feasible on 013B** | Would require 043B or 065B |

> [!WARNING]
> **Critical CDC trap before enabling `FASTRAM` / DDR4 / Turbo:**
> [dcache_data.sv](../../rtl/dcache_data.sv#L8-L38) assumes `ram_done` arrives at least **2 `clk93` cycles** after the second 64-bit fill word, and [cpu.vhd](../../rtl/cpu.vhd#L790-L855) reads a `clk93` FIFO directly on `clk1x` relying on exact 3:2 phasing. **Harden these CDCs before speeding up RDRAM or changing clock ratios**, or D-cache fills will silently corrupt on hardware.

---

## 5. Recommended Real-Hardware Validation Roadmap (N64 + SummerCart64)

Build a single reusable **libdragon test harness** with:
- Automatic **SummerCart64 detection** (dumps RDRAM framebuffers / binary result structs over USB via `sc64deployer debug` or `dump`, plus AUX-register `--reboot` support for hands-free loops).
- Fixed **RDRAM result & framebuffer addresses** so the exact same `.z64` runs on `N64_R2` and diffs byte-for-byte via `n64_host memlook` / `shot`.

### Priority Test Suites to Run First
1. **Existing gold suites (immediate baseline):**
   - `thelemmy/nemu64-test` / `lemmy-64/n64-systemtest` (CPU/COP0/FPU/TLB/caches/PI/SI/AI/MI)
   - `dillonb/n64-tests` & `rasky/n64-systemcrash`
   - `PeterLemon` RDP/RSP tests + `Snapper64` (bit-exact RDRAM framebuffer diffs)
2. **Targeted regression tests for the highest-impact bugs found in this audit:**
   - **CPU/FPU/Cache:** `EXL=1` nested exception + TLB refill vector; unaligned `LWC1`/`SWC1`/`LDC1`/`SDC1`; invalid COP1 `fmt` trap; FPU `-0.0` add/sub & `FR=0` odd-reg clobber; `CACHE 0x01/0x04/0x10/0x14/0x18`; `AdEL` register side-effects; `Config.K0`.
   - **RSP:** `LTV` at `addr[3]=1` & `STV` unaligned; `VRCP`/`VRSQ` with `e < 8`; `SP_STATUS` single-step; dual-issue & VU-RAW cycle benchmarks vs real N64.
   - **RDP:** 8/32-bit Copy mode; 1-cycle `LOD_FRAC`; Chroma Key & `midTexel`; negative `K4`/`K5`; 2-cycle filtered YUV (`convertOne`); `forceBlend=1` `alpha=255` `1/32` bleed; unaligned 16-bit FillRectangle 9th-bit check; `TexTile` edge clamp; 4 MiB Z-buffer boundary check.
   - **VI & Peripherals:** `Gamepad` Pak Read (`0x02`) with no pak (reproduces hard hang); `PIF` Joybus SI-write vs SI-read timing; CPU-written 16bpp 9th-bit coherence + `MI_MODE_EBUS`; odd `VI_V_INTR`; `VI_linefetch` `addr9_offset` underflow; `VI` gamma LUT ramp capture (composite + R2 digital); `PI` direct `+2` read & `PI_BSD_DOMx_PGS` page timing; `AI_BITRATE=0` & `AI_LEN=0`.
