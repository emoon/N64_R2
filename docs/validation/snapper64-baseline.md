# Snapper64 v1.0.0 Hardware Baseline on `N64_R2`

**Date:** 2026-12-23  
**Target:** Replay 2 FPGA (`N64_R2` PR persona `0x4e363401`, static platform `0189e204`, `STATUS = 0x00000709`, 8 MiB RDRAM)  
**Test ROM:** `HailToDodongo/snapper64` `v1.0.0` (`snapper64.z64`, 4,571,136 bytes; embedded golden references dumped on real N64 hardware)  
**Controller Input Verified:** `n64_host_pr poke 0x10` (`pad_t`: A=`0x2000`, D-Down=`0x0100`, D-Up=`0x0200`, L=`0x0020`, R=`0x0010`, Start=`0x0400`, C-Right=`0x0001`) works end-to-end on `N64_R2`.  
**System Info reported by Snapper64:** `MI_VERSION = 02020102`, `COP0-PRId = 00000B22`, `COP0-Conf = 7006E463`, `Used-Heap = 702.80 KB`, **MI Repeat Mode (`MiMem::checkSupport()`) PASSED** (no fallback warning).

> **Note:** Stock `snapper64.z64` calls `assert_memory_expanded()` and places its 3 oversized framebuffers at `0xA0400000`–`0xA0784000`, so it runs directly on 8 MiB `N64_R2` without modification (its built-in `tests.pack` golden references are real-N64 silicon captures).

---

## Overall Results: **4,149 / 6,632 (62.6%)**

Every test group scored either **100% PASS** or **0% PASS** — zero flaky or intermittent failures. All 2,483 failures reduce to **5 distinct RTL / silicon-quirk root causes**.

| # | Test Group | `N64_R2` Score | Status | Diagnosed Root Cause |
|---:|---|---:|:---:|---|
| 1 | `RAM 9th Bit - CPU->CPU` | `0000 / 0004` | FAIL | `MI_MODE_EBUS` readback & CPU 9th-bit RDRAM write coherence unimplemented (`rtl/MI.vhd`) |
| 2 | `RAM 9th Bit - RDP->CPU` | `0000 / 0032` | FAIL | **RGBA16 triangle surface PASSES (green)**; `3 CVG-Bits` fails because `MI_MODE_EBUS` is a NOP (reads low 4 bits of normal RDRAM data instead of hidden 9th bits) |
| 3 | `RDP Color-Combiner 1C` | `0011 / 0011` | **PASS** | Bit-exact 1-cycle color combiner including overflow cases |
| 4 | `RDP Fill Mode Tri (Random)` | `0000 / 0007` | FAIL | Fill-mode triangle hardware quirk: `N64_R2` draws clean filled triangles, missing real N64's 4-pixel fill-mode triangle span/edge wrap artifacts |
| 5 | `RDP Fill Mode Tri (Sweep)` | `0000 / 2048` | FAIL | Same fill-mode triangle hardware quirk as #4 |
| 6 | `RDP Rect No-Sync-Env 1C` | `0000 / 0020` | FAIL | RDP pipeline hazard timing: `N64_R2` drains write FIFOs between every primitive (`rtl/RDP_command.vhd`), preventing `SetEnvColor` without `SyncPipe` from racing in-flight pixels |
| 7 | `RDP Rect No-Sync-Env 2C` | `0000 / 0040` | FAIL | Same RDP pipeline sync/drain behavior as #6 |
| 8 | `RDP Rect No-Sync-Fill` | `0000 / 0020` | FAIL | Same RDP pipeline sync/drain behavior as #6 |
| 9 | `RDP Rect-Tri - Slopes` | `0250 / 0250` | **PASS** | Bit-exact `isl` inverse-slope stepping for triangle-rectangles |
| 10 | `RDP Test-Mode - Span R/W` | `0000 / 0032` | FAIL | RDP Span Test Mode (`DP_SPAN_TEST` / `0xA4200000`) unimplemented (`rtl/RDP.vhd`) |
| 11 | `RDP Test-Mode - Span Tri` | `0000 / 0216` | FAIL | **Shaded RGB triangle surface PASSES (green)**; only Span Buffer readback fails due to #10 |
| 12 | `RDP Tri Shape+CVG - Rotation` | `3888 / 3888` | **PASS** | **Bit-exact triangle rasterization, AA-Clamp, AA-Wrap, and coverage across all 3,888 rotation/vertex combinations** |
| 13 | `RDP Undefined Shade 1C` | `0000 / 0064` | FAIL | Non-shaded triangles (`RDP::triangle(0, vtx)`) reading `SHADE` output black (`0`) on `N64_R2`, whereas real N64 steps/retains internal shade accumulators (rainbow stripes) |

---

## Captured Results & Diagnostic Diffs

| Results Top (Groups 1–10) | Results Bottom (Groups 4–13) | Options & System Info |
|---|---|---|
| ![Results Top](img/results_top.png) | ![Results Bottom](img/results_bottom.png) | ![Options](img/opt.png) |

### Key Failure Diffs (`N64_R2` Actual vs Real N64 Reference)

1. **Fill-Mode Triangles (`RDP Fill Mode Tri Random/Sweep` — 2,055 tests):** `N64_R2` renders a clean blue triangle; Diff view shows white cutouts along the right edge where real hardware's fill-mode span stepper skips pixels plus 1px left/top edge diffs.

| `N64_R2` Actual | Diff (White = extra pixels on `N64_R2`) |
|---|---|
| ![Fill Actual](img/fill_act.png) | ![Fill Diff](img/fill_diff.png) |

2. **Undefined Shade (`RDP Undefined Shade 1C` — 64 tests):** `N64_R2` zeroes shade registers on non-shaded triangles (solid black), while real N64 steps residual/default shade state (striped rainbow).

| `N64_R2` Actual | Real N64 Reference |
|---|---|
| ![Undef Actual](img/undef_act.png) | ![Undef Ref](img/undef_ref.png) |

3. **No-Sync Pipeline Hazard (`RDP Rect No-Sync-*` — 80 tests):** Real N64 shows R/G/B stripe corruption at the bottom of rectangles when `SetEnvColor` is issued immediately without `SyncPipe`; `N64_R2` drains after each primitive so all rectangles remain pure white.

| `N64_R2` Actual | Real N64 Reference |
|---|---|
| ![No-Sync Actual](img/nosync_act1.png) | ![No-Sync Ref](img/nosync_ref.png) |

4. **9th-Bit EBUS Readback (`RAM 9th Bit - RDP->CPU`) & Span Test Mode (`RDP Test-Mode - Span Tri`):** Both rendered surfaces pass bit-for-bit (green borders); only the diagnostic readback paths (`MI_MODE_EBUS` and `DP_SPAN_TEST`) fail.

| `RAM 9th Bit - RDP->CPU` | `RDP Test-Mode - Span Tri` |
|---|---|
| ![RAM 9th Bit RDP](img/ram9rdp_act.png) | ![Span Tri](img/spantri_fb1.png) |
