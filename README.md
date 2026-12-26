# N64 for Replay 2

A port of the [MiSTer Nintendo 64 core](https://github.com/MiSTer-devel/N64_MiSTer) to the Replay 2 (Altera Agilex 5).

The MiSTer framework, project files, and release binaries have been stripped out, while the core itself (`rtl/*.vhd`) is kept close to upstream so future fixes can still be merged.

## Status

Active bring-up and hardware validation against a real N64 (see [docs/validation/](docs/validation/README.md)).

**Working**
- Runs as a Partial Reconfiguration (PR) persona (`rtl/r2/r2_n64_persona.sv`, `CORE_ID = 0x4E363401`) on the unified Replay 2 static platform
- RDRAM backed by the static platform's dedicated FPGA DDR4 bank (Bank 3B) and cartridge ROM / saves backed by reserved HPS DDR4
- Loading PIF and cartridge ROMs from Linux on the HPS via `n64_host`
- Video output through the static platform's `R2_vid_dma` / DisplayPort scanout
- Verilator (SystemVerilog/C++) and GHDL (VHDL-2008) regression test suites

**Not working / in progress**
- PR persona audio output (`o_audio_ena` currently muted)
- Save persistence, 64DD, RTC, savestates, mouse, keyboard, and SNAC
- PAL / MPAL video clocks (only NTSC is generated)

## Building

### FPGA PR persona (`runtime_n64.{rbf,dtbo}`)

The static pins, PLLs, HPS bridge, DDR4 controllers, and DisplayPort scanout live in [replay_common](https://github.com/FPGAArcade/replay_common) (`cores/amiga_pr` static platform, slot ABI `0x52325002`, DDR4-split layout). `N64_R2` compiles into the `core_slot` PR partition via `cores/n64_pr/build.py`.

Requires **Quartus Prime Pro 26.1** and `dtc`:

```bash
python3 /path/to/replay_common/cores/n64_pr/build.py \
  --snap /path/to/platform-snapshot \
  --n64-root /path/to/N64_R2 \
  --output build/r2_pr/bundle_n64
```

This compiles `rtl/r2/r2_n64_persona.sv` against the static platform's frozen QDB (`amiga_static.qdb`) and exports `runtime_n64.rbf`, `runtime_n64.dtbo`, and `manifest.json`.

### Host tool (`n64_host`)

`tools/r2_host/n64_host.c` is a bring-up CLI that runs on the HPS Linux side to load PIF/cartridge ROMs, control reset, inspect debug registers, and capture video. It auto-detects PR mode from the static slot ABI (`0x52325002`). Build a static AArch64 binary with:

```bash
./tools/r2_host/build.sh
```

## Running on the board

Load `runtime_n64.rbf` via the Linux FPGA region overlay (`runtime_n64.dtbo`), copy `n64_host` to the Replay 2, and run it as root (it accesses the register window through `/dev/mem`):

```bash
n64_host status              # check PLL locks and core state
n64_host pif pif_ntsc.bin 0  # load PIF ROM (0 = NTSC, 1 = PAL, 2 = MPAL)
n64_host load demo.z64       # load cartridge ROM and set SYS / ROM_SIZE
n64_host run                 # release core reset
n64_host live 1              # show live video on the R2 display
n64_host shot frame.ppm      # grab a frame to a PPM file
```

Real PIF ROMs are not included in this repository. The core's built-in PIF is only a stub; you need a real image (or a minimal one generated with `tools/r2_host/mkpif.py`). For bring-up debugging, `n64_host dbg`, `pc`, and `trace` dump the CPU PC, trace buffer, and memory mux state.

## Tests

Verilator unit tests cover the SystemVerilog PR memory bridges, wrappers, and host helpers, and GHDL VHDL-2008 testbenches cover the N64 core RTL (`rtl/*.vhd`):

```bash
cmake -S . -B build -G Ninja && cmake --build build && ctest --test-dir build --output-on-failure
```

## Repository layout

- `rtl/` — Upstream VHDL N64 core (`n64top.vhd` is the core top level), plus inferred SystemVerilog block RAMs.
- `rtl/r2/` — Unified PR persona (`r2_n64_persona.sv`, `n64_pr_rdram.sv`, `n64_pr_cart.sv`, `n64_pr.sdc`), register maps, and legacy standalone bring-up wrapper (`R2_N64_Block.sv`).
- `tools/r2_host/` — HPS bring-up CLI (`n64_host.c`), cross-build script, and `mkpif.py`.
- `tools/r2_test_runner/` — Automated Replay 2 SSH validation runner and golden log diff CLI.
- `tools/hwtest/` — Bare-metal N64 hardware validation ROM (`n64_r2_hwtest`).
- `tb/` — Verilator and GHDL testbenches.
- `docs/` — [Hardware reference](docs/hardware.md), [core error codes](docs/error-codes.md), and [hardware validation baselines](docs/validation/README.md).

## References

Upstream 64DD behavior and disk handling were developed with reference to [SummerCart64](https://github.com/Polprzewodnikowy/SummerCart64) and [ares](https://github.com/ares-emulator/ares).
