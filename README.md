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

- `rtl/` — Upstream VHDL N64 core (`n64top.vhd` is the core top level), plus inferred SystemVerilog block RAMs (`ram_sdp.sv`, `ram_tdp.sv`, `ram_tdp_mixed.sv`, `dcache_data.sv`).
- `rtl/r2/` — Replay 2 wrapper: top-level `R2_N64_Block.sv`, register maps (`r2_n64_pkg.sv`, `n64_hram_regs_pkg.sv`), HyperRAM controller (`n64_hram_*.sv`), Quartus file list (`n64_r2.tcl`), and timing constraints (`n64_r2.sdc`).
- `tools/r2_host/` — HPS bring-up CLI (`n64_host.c`), cross-build script (`build.sh`), and `mkpif.py`.
- `tb/` — Verilator testbenches and models.

## Memory layout

The core keeps its original MiSTer memory ports and multiplexers (`DDR3Mux.vhd`, `SDRamMux.vhd`), backed by `rtl/r2/n64_hram_mem.sv` across the board's HyperRAM chips:

| Chip | Contents | Core interface |
|---|---|---|
| 0 | RDRAM | `n64_hram_rdram.sv` (125 MHz memory clock) |
| 1 | Unused *(bad chip on the bring-up board)* | — |
| 2 | Upper 32 MiB: RDRAM 9th bits, saves, controller paks, GB ROM (first 16 MiB of cart space)<br>Lower 32 MiB: first 32 MiB of cartridge ROM | `n64_hram_cart.sv` (62.5 MHz core clock) |
| 3 | Remainder of cartridge ROM | `n64_hram_cart.sv` (62.5 MHz core clock) |

Each chip is driven independently at 200 MHz by `n64_hram_chip.sv` (using command/data timing and read capture adapted from `r2-playstation2`, with the platform PLL and pad cells from `R2_hram_phy.sv` in `replay_common`). Because the chips wrap bursts at 1 KiB, longer reads are split at 1 KiB boundaries.

## Register interface

The core's control registers live at offset `0x1000` of the R2 lightweight HPS bridge window. The exact offsets and bit definitions are maintained in the RTL headers:

- **Core control, status, PIF, debug (`0x00`–`0x3F`, `0x60`)** — `rtl/r2/r2_n64_pkg.sv` (write protocol documented in `rtl/r2/r2_n64_regs.sv`).
- **HyperRAM config, calibration, and host memory port (`0x40`–`0x5F`)** — `rtl/r2/n64_hram_regs_pkg.sv` and `rtl/r2/n64_hram_regs.sv`.
- **Video capture (`0x300`–`0x3FF`)** — Owned by the R2 platform's video capture stage.

A few things to keep in mind when talking to the registers directly:

- **Write-only registers:** `CTRL`, `SYS`, pads, `PIF_ADDR`, `PIF_DATA`, and `ROM_SIZE` read back as `0`. HyperRAM configuration registers read back what was written.
- **PIF layout:** Write PIF ROMs through `PIF_ADDR` / `PIF_DATA` as big-endian 32-bit words (first byte in bits `31:24`) at word offset `0` (NTSC), `512` (PAL), or `1024` (MPAL).
- **Host memory port (`MEM_ADDR` / `MEM_DATA` / `MEM_CTRL`):** Gives the HPS single 32-bit beat access to any HyperRAM chip (chip in bits `24:23`, beat in bits `22:0`, auto-incrementing). Only use this while `CTRL` holds the core in reset and `STATUS` reports memory quiet (bit 3).
- **Debug registers (`DBG_PC`–`DBG_MUX`):** Read without a clock-domain handshake, so live values can tear across samples. `TRACE_CTL` (`0x2C`) controls the PC trace buffer (`rtl/r2/n64_pc_trace.sv`).

## Core error codes

When the N64 core detects an internal error, the on-screen error overlay displays a hexadecimal bitmask (multiple bits can be set at once).

<details>
<summary>Error bit reference (bits 0–28)</summary>

| Bit | Meaning |
|---|---|
| 0 | Memory access to an unmapped area |
| 1 | CPU instruction not implemented (currently cache commands only) |
| 2 | CPU stall timeout |
| 3 | DDR3 timeout |
| 4 | FPU internal exception |
| 5 | PI error |
| 6 | Critical exception occurred (heuristic; may be a false positive) |
| 7 | PIF used all 64 bytes for external communication, or unusual EEPROM command length |
| 8 | RSP instruction not implemented |
| 9 | RSP stall timeout |
| 10 | RDP command not implemented |
| 11 | RDP combine mode not implemented |
| 12 | RDP combine alpha function not implemented |
| 13 | SDRAM mux timeout |
| 14 | Texture mode not implemented |
| 15 | Render mode not implemented (two-pass or copy) |
| 16 | RSP read FIFO overflow |
| 17 | DDR3/RSP write FIFO overflow |
| 18 | RSP IMEM/DMEM write/read address collision |
| 19 | DDR3 requester attempted to read or write outside RDRAM |
| 20 | RSP DMA attempted to write outside RDRAM |
| 21 | RDP pixel writeback attempted to write outside RDRAM |
| 22 | RDP Z writeback attempted to write outside RDRAM |
| 23 | RSP PC modified by register access while RSP is running |
| 24 | VI line processing did not complete in time |
| 25 | RDP mux missed a request |
| 26 | CPU write FIFO full (internal CPU logic error) |
| 27 | Simultaneous TLB access from multiple sources |
| 28 | PI DMA attempted to write outside RDRAM |

</details>

## References

Upstream 64DD behavior and disk handling were developed with reference to [SummerCart64](https://github.com/Polprzewodnikowy/SummerCart64) and [ares](https://github.com/ares-emulator/ares).
