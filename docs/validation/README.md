# Hardware Validation Baselines & Architecture Audit

This directory records the real-silicon validation baselines comparing **`N64_R2`** (Replay 2 FPGA, PR persona `0x4e363401`, static platform `0189e204`, 8 MiB RDRAM) against a **real PAL N64** (4 MiB Jumper Pak + SummerCart64 `v2.20.2`), alongside our Agilex 5 013B dedicated DDR4 & Turbo Mode audit.

## Reports

| Document | Scope | Key Result |
|---|---|---|
| [rtl-accuracy-and-ddr4-audit.md](rtl-accuracy-and-ddr4-audit.md) | Full static RTL audit (CPU/COP0/FPU/TLB/Cache, RSP, RDP, VI, Peripherals, R2 Wrappers), 013B fit/timing, DDR4 vs HyperRAM, Turbo Mode | ~88–93% functional accuracy, ~70–75% cycle timing; dedicated DDR4 unlocks 013B video capture & fixes RDP writeback bottleneck |
| [nemu64-test-baseline.md](nemu64-test-baseline.md) | `thelemmy/nemu64-test` Base + Timing/Cycle/CP0-Hazard suites | Real N64: ~100% pass; `N64_R2`: ~15 functional failure groups + 5 hang/panic groups; Timing 165/1,616 (10%), Cycle 7/9, CP0-hazards 1/5 |
| [snapper64-baseline.md](snapper64-baseline.md) | `HailToDodongo/snapper64` v1.0.0 (6,632 RDP & 9th-bit RDRAM tests) | `N64_R2`: **4,149 / 6,632 (62.6%)** — 100% pass on Color-Combiner 1C (11/11), Rect-Tri Slopes (250/250), Tri Shape+CVG Rotation (3,888/3,888); all 2,483 failures traced to 5 root causes |
| [hwtest-v1-comparison.md](hwtest-v1-comparison.md) | Custom bare-metal `n64_r2_hwtest` v1 (28 VI, AI, PI, SI/PIF/Joybus, CPU/COP0/FPU/Cache, RSP, RDP regressions & benchmarks) | **19 confirmed RTL bugs & timing gaps** on `N64_R2` (including `Gamepad` no-pak hang & 2.47× small-primitive RDP slowdown), plus **9 audit assumptions debunked by real silicon** |

## Automated Replay 2 Test Runner & Golden Logs

- **SSH test runner & functional diff CLI:** [tools/r2_test_runner/r2_test_runner.py](../../tools/r2_test_runner/r2_test_runner.py) — uploads `.z64` validation ROMs to Replay 2 over SSH, runs `/root/n64_host_pr`, dumps the `"N6LG"` RDRAM log buffer via `/root/rdram_log_dump` (configurable `--log-addr` for `n64_r2_hwtest` at `0x00300000`, patched 4 MiB `nemu64-test` at `0x00340000`, or legacy 8 MiB `nemu64-test` at `0x00780000`), masks cycle-timing / tick benchmark fields, and diffs functional output against checked-in real-N64 golden logs. Also supports offline `--diff-only` mode.
- **Golden log layout & usage guide:** [golden/README.md](golden/README.md)
- **`nemu64-test` 4 MiB & `"N6LG"` patch / build guide:** [tools/nemu64_test/README.md](../../tools/nemu64_test/README.md) — reproducible patch and build steps against pinned upstream `thelemmy/nemu64-test` so the full base suite (including TLB tests) runs on both a 4 MiB Jumper Pak N64 and Replay 2.
