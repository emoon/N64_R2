# Hardware Reference

## Memory layout

The core keeps its original MiSTer memory ports and multiplexers (`DDR3Mux.vhd`, `SDRamMux.vhd`), backed by `rtl/r2/n64_hram_mem.sv` across the board's HyperRAM chips:

| Chip | Contents | Core interface |
|---|---|---|
| 0 | RDRAM | `n64_hram_rdram.sv` (125 MHz memory clock) |
| 1 | Unused *(bad chip on the bring-up board)* | — |
| 2 | Upper 32 MiB: RDRAM 9th bits, saves, controller paks, GB ROM (first 16 MiB of cart space)<br>Lower 32 MiB: first 32 MiB of cartridge ROM | `n64_hram_cart.sv` (62.5 MHz core clock) |
| 3 | Remainder of cartridge ROM | `n64_hram_cart.sv` (62.5 MHz core clock) |

Each chip is driven independently at 200 MHz by `n64_hram_chip.sv` (using command/data timing and read capture adapted from `r2-playstation2`, with the platform PLL and pad cells from `R2_hram_phy.sv` in `replay_common`). Because the chips wrap bursts at 1 KiB, longer reads are split at 1 KiB boundaries.

Read capture requires calibration on the board (`n64_host sweep`, `memsweep`, and `set <delay> <phase>`).

## Register interface

The core's control registers live at offset `0x1000` of the R2 lightweight HPS bridge window. The exact offsets and bit definitions are maintained in the RTL headers:

- **Core control, status, PIF, debug (`0x00`–`0x3F`, `0x60`)** — `rtl/r2/r2_n64_pkg.sv` (write protocol documented in `rtl/r2/r2_n64_regs.sv`).
- **HyperRAM config, calibration, and host memory port (`0x40`–`0x5F`)** — `rtl/r2/n64_hram_regs_pkg.sv` and `rtl/r2/n64_hram_regs.sv`.
- **Video capture (`0x300`–`0x3FF`)** — Owned by the R2 platform's video capture stage.

Notes for talking to the registers directly:

- **Write-only registers:** `CTRL`, `SYS`, pads, `PIF_ADDR`, `PIF_DATA`, and `ROM_SIZE` read back as `0`. HyperRAM configuration registers read back what was written.
- **PIF layout:** Write PIF ROMs through `PIF_ADDR` / `PIF_DATA` as big-endian 32-bit words (first byte in bits `31:24`) at word offset `0` (NTSC), `512` (PAL), or `1024` (MPAL).
- **Host memory port (`MEM_ADDR` / `MEM_DATA` / `MEM_CTRL`):** Gives the HPS single 32-bit beat access to any HyperRAM chip (chip in bits `24:23`, beat in bits `22:0`, auto-incrementing). Only use this while `CTRL` holds the core in reset and `STATUS` reports memory quiet (bit 3).
- **Debug registers (`DBG_PC`–`DBG_MUX`):** Read without a clock-domain handshake, so live values can tear across samples. `TRACE_CTL` (`0x2C`) controls the PC trace buffer (`rtl/r2/n64_pc_trace.sv`).
