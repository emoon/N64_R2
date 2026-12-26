# Hardware Reference

## Unified PR Platform (DDR4-split)

`N64_R2` runs as a Partial Reconfiguration (PR) persona (`rtl/r2/r2_n64_persona.sv`, `CORE_ID = 0x4E363401`) inside the unified Replay 2 static platform (`R2_Amiga_Slot`, slot ABI `0x52325002`).

### Memory layout (PR mode)

The core keeps its original MiSTer memory ports and multiplexers (`DDR3Mux.vhd`, `SDRamMux.vhd`), bridged to the static platform's two memory ports:

| Subsystem | Static platform backing | Bridge |
|---|---|---|
| RDRAM (8 MiB) | Dedicated FPGA DDR4 Bank 3B (2 GiB via `R2_ddr3b_sys`, presented on the slot's 256-bit `o_hram_*` port @ 162.5 MHz) | `rtl/r2/n64_pr_rdram.sv` (125 MHz memory clock ↔ 162.5 MHz slot port) |
| Cartridge ROM (64 MiB) + 9th-bits / saves (16 MiB) | Reserved HPS DDR4 window @ `0xE0000000` (cart at `0xE1000000`, via `f2sdram` `o_ddr_*` @ 100 MHz) | `rtl/r2/n64_pr_cart.sv` (62.5 MHz core clock ↔ 100 MHz host clock) |

Hard EMIF calibration on Bank 3B is handled automatically by the static platform (`i_hram_init_done` reflects `emif_3b` calibration ready); no board-side HyperRAM capture sweep is required.

*(Note: `rtl/r2/R2_N64_Block.sv` and `n64_hram_*.sv` are legacy files from the retired standalone bring-up build and are not used by the unified PR persona.)*

## Register interface

In unified PR mode, static slot freeze/control registers live at LW `+0x1000..+0x10FF` (`0x20001000`, ABI `0x52325002`) and the N64 persona's control registers live at LW `+0x1800` (`0x20001800`). `n64_host` auto-detects PR mode by probing `CORE_ID` (`0x4E363401`) at `+0x000` vs `+0x800`. The exact offsets and bit definitions are maintained in the RTL headers:

- **Core control, status, PIF, debug (`0x00`–`0x3F`, `0x60`)** — `rtl/r2/r2_n64_pkg.sv` (write protocol documented in `rtl/r2/r2_n64_regs.sv`).
- **Video DMA / scanout** — Owned by the static platform's `R2_vid_dma` (`VID_CTRL[5] = 1` selects `i_clk_n64_vid` 48.684 MHz) and `R2_fb_scanout`.

Notes for talking to the registers directly:

- **Write-only registers:** `CTRL`, `SYS`, pads, `PIF_ADDR`, `PIF_DATA`, and `ROM_SIZE` read back as `0`.
- **PIF layout:** Write PIF ROMs through `PIF_ADDR` / `PIF_DATA` as big-endian 32-bit words (first byte in bits `31:24`) at word offset `0` (NTSC), `512` (PAL), or `1024` (MPAL).
- **Debug registers (`DBG_PC`–`DBG_MUX`):** Read without a clock-domain handshake, so live values can tear across samples. `TRACE_CTL` (`0x2C`) controls the PC trace buffer (`rtl/r2/n64_pc_trace.sv`).
