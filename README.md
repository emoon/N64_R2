# N64 for Replay 2

A port of the [MiSTer Nintendo 64 core](https://github.com/MiSTer-devel/N64_MiSTer) to the Replay 2 (Altera Agilex 5).

The MiSTer framework, project files, and release binaries have been stripped out, while the core itself (`rtl/*.vhd`) is kept close to upstream so future fixes can still be merged.

## Status

Early bring-up. The core builds inside the R2 platform and boots a homebrew demo to a moving 640x240 picture on hardware. Nothing beyond that has been tested yet.

**Working**
- RDRAM and cartridge memory mapped onto the board's HyperRAM chips
- Loading PIF and cartridge ROMs from Linux on the HPS via `n64_host`
- Video output through the platform's capture stage (live display and PPM screenshots)

**Not working / not tried yet**
- Controllers and audio (untried)
- Saves, 64DD, RTC, mouse, keyboard, and SNAC (tied off)
- PAL / MPAL video clocks (only NTSC is generated)

## Building

### FPGA bitstream

The pins, PLLs, HPS bridge, and video output live in [replay_common](https://github.com/FPGAArcade/replay_common) on the `r2-n64` branch (`cores/n64` is the build entry and `targets/R2/top/R2_top.sv` instantiates `R2_N64_Block` when `R2_N64` is defined).

Requires **Quartus Prime Pro 26.1**. Point `N64_R2_ROOT` at this repo (or place it next to `replay_common` as `N64_R2`):

```bash
cd replay_common/cores/n64
R2_HPS_FIRST=1 N64_R2_ROOT=/path/to/N64_R2 python3 rmake.py qrt --target=R2P --soc_tcl=R2_nopcie_soc_create.tcl
```

> **Note:** `R2_HPS_FIRST=1` is required. The core's PLLs take their reference clock (`h2f_user0_clk`) from the HPS, and they do not lock in an FPGA-first image where that clock starts after configuration.

### Host tool (`n64_host`)

`tools/r2_host/n64_host.c` is a bring-up CLI that runs on the HPS Linux side to calibrate HyperRAM, load ROMs, control reset, inspect debug registers, and capture video. Build a static AArch64 binary with:

```bash
./tools/r2_host/build.sh
```

## Running on the board

Copy `n64_host` to the R2 and run it as root (it accesses the register window through `/dev/mem`). A typical boot sequence looks like:

```bash
n64_host status              # check PLL locks and core state
n64_host pif pif_ntsc.bin 0  # load PIF ROM (0 = NTSC, 1 = PAL, 2 = MPAL)
n64_host load demo.z64       # load cartridge ROM into HyperRAM and set SYS / ROM_SIZE
n64_host run                 # release core reset
n64_host live 1              # show live video on the R2 display
n64_host shot frame.ppm      # grab a frame to a PPM file
```

Real PIF ROMs are not included in this repository. The core's built-in PIF is only a stub; you need a real image (or a minimal one generated with `tools/r2_host/mkpif.py`).

HyperRAM read capture also needs calibration on the board (`n64_host sweep`, `memsweep`, and `set <delay> <phase>`). For bring-up debugging, `n64_host dbg`, `pc`, and `trace` dump the CPU PC, trace buffer, and memory mux state.

## Tests

Verilator unit tests cover the SystemVerilog wrapper, HyperRAM controller (against a chip model in `tb/hram_psram_model.h`), and the host tool's ROM/calibration helpers. The VHDL core itself is not simulated here.

```bash
cmake -S . -B build/tb -G Ninja && cmake --build build/tb && ctest --test-dir build/tb
```

## Repository layout

- `rtl/` — Upstream VHDL N64 core (`n64top.vhd` is the core top level), plus inferred SystemVerilog block RAMs.
- `rtl/r2/` — Replay 2 wrapper (`R2_N64_Block.sv`), register maps, HyperRAM controller, Quartus file list, and timing constraints.
- `tools/r2_host/` — HPS bring-up CLI (`n64_host.c`), cross-build script, and `mkpif.py`.
- `tb/` — Verilator testbenches and models.
- `docs/` — [Hardware reference](docs/hardware.md) (HyperRAM layout & HPS register interface) and [core error codes](docs/error-codes.md).

## References

Upstream 64DD behavior and disk handling were developed with reference to [SummerCart64](https://github.com/Polprzewodnikowy/SummerCart64) and [ares](https://github.com/ares-emulator/ares).
