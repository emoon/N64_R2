# Nintendo 64 core for the Replay 2

A port of the [MiSTer Nintendo 64 core](https://github.com/MiSTer-devel/N64_MiSTer) to the Replay 2 (R2) board
(Altera Agilex 5). The MiSTer framework, its project files and its release binaries are removed; the core itself
(`rtl/*.vhd`) stays close to upstream so that upstream changes can still be merged.

## Status

The core builds inside the R2 platform and is driven from the HPS through a register window. It does not run
games yet:

  * RDRAM and the cartridge side memories are in the board's four HyperRAM chips, but that path has only run
    in simulation, against a model of the chips. Nothing has been tried on the board.
  * There is no loader: software cannot put a cartridge image into memory yet.
  * Saves, 64DD, the real time clock, mouse, keyboard and SNAC are tied off.
  * Only the NTSC video clock is generated.

## Memory

The core keeps its two memory ports and both multiplexers from MiSTer (`DDR3Mux.vhd`, `SDRamMux.vhd`).
`rtl/r2/n64_hram_mem.sv` sits behind them:

| HyperRAM chip | Holds | Core side |
|---|---|---|
| 0 | RDRAM | `n64_hram_rdram.sv`, memory clock (125 MHz) |
| 1 | 9th bits of RDRAM, saves, controller paks, Game Boy ROM (the first 16 MiB of the cartridge port) | `n64_hram_cart.sv`, core clock (62.5 MHz) |
| 2, 3 | cartridge ROM, 32 MiB each | the same |

Each chip is driven on its own by `n64_hram_chip.sv` at 200 MHz. Its command and data timing, the pad
registers and the read capture come from the HyperRAM controller of the r2-playstation2 project, which runs
on the R2. The PLL, the capture clock and the pad cells are the platform's (`R2_hram_phy.sv` in
replay_common).

Read capture needs calibration on the board: the phase of the capture clock and the capture delay are set
through the HyperRAM registers below.

## Layout

  * `rtl/` - the core. `n64top.vhd` is its top level. The block RAMs are inferred SystemVerilog
    (`ram_sdp.sv`, `ram_tdp.sv`, `ram_tdp_mixed.sv`, `dcache_data.sv`).
  * `rtl/r2/` - the R2 wrapper. `R2_N64_Block.sv` is what the platform instantiates, `r2_n64_pkg.sv` and
    `n64_hram_regs_pkg.sv` hold the register map, `n64_hram_*.sv` is the memory, `n64_r2.tcl` is the Quartus
    source list and `n64_r2.sdc` the wrapper's timing exceptions.
  * `tb/` - Verilator tests for the SystemVerilog parts. The VHDL core is not simulated here. The HyperRAM
    tests run against a model of the chips (`hram_psram_model.h`).

## Building

The pins, PLLs, HPS and video output belong to the R2 platform in
[replay_common](https://github.com/FPGAArcade/replay_common): `targets/R2/top/R2_top.sv` instantiates
`R2_N64_Block` when `R2_N64` is defined, and `cores/n64` there is the build entry. Both are on the branch
`r2-n64` there, not on its main branch. The build entry expects this repository in `N64_R2_ROOT`, or as a
directory named `N64_R2` beside the one that holds `replay_common`:

    cd replay_common/cores/n64
    N64_R2_ROOT=/path/to/N64_R2 python3 rmake.py qrt --target=R2P

The build needs Quartus Prime Pro 26.1.

## Tests

    cmake -S . -B build/tb -G Ninja && cmake --build build/tb && ctest --test-dir build/tb

## Registers

The block's registers are at offset 0x1000 of the platform's lightweight HPS bridge window. The map is in
`rtl/r2/r2_n64_pkg.sv` and the write protocol in the header of `rtl/r2/r2_n64_regs.sv`. Offsets 0x40 to 0x5F
are the HyperRAM set-up and calibration registers (`rtl/r2/n64_hram_regs.sv`, map in
`rtl/r2/n64_hram_regs_pkg.sv`); unlike the others they read back. Offsets 0x300 to 0x3FF belong to the
platform's video capture stage.

The three PIF ROM images go in through PIF_ADDR and PIF_DATA as big-endian words (the first byte of the file in
bits 31:24): NTSC at word 0, PAL at word 512, MPAL at word 1024. They are not included with the core.

## Error Messages

If the core recognizes an internal problem, the error overlay displays a hexadecimal bit field. More than one error may be reported at the same time.

List of error bits:

  * Bit 0 - Memory access to an unmapped area
  * Bit 1 - CPU instruction not implemented, currently used for cache commands only
  * Bit 2 - CPU stall timeout
  * Bit 3 - DDR3 timeout
  * Bit 4 - FPU internal exception
  * Bit 5 - PI error
  * Bit 6 - Critical exception occurred; this is heuristic and may be a false positive
  * Bit 7 - PIF used all 64 bytes for external communication, or an EEPROM command has an unusual length
  * Bit 8 - RSP instruction not implemented
  * Bit 9 - RSP stall timeout
  * Bit 10 - RDP command not implemented
  * Bit 11 - RDP combine mode not implemented
  * Bit 12 - RDP combine alpha function not implemented
  * Bit 13 - SDRAM mux timeout
  * Bit 14 - Texture mode not implemented
  * Bit 15 - Render mode not implemented (two-pass or copy)
  * Bit 16 - RSP read FIFO overflow
  * Bit 17 - DDR3/RSP write FIFO overflow
  * Bit 18 - RSP IMEM/DMEM write/read address collision detected
  * Bit 19 - A DDR3 requester attempted to read or write outside RDRAM
  * Bit 20 - RSP DMA attempted to write outside RDRAM
  * Bit 21 - RDP pixel writeback attempted to write outside RDRAM
  * Bit 22 - RDP Z writeback attempted to write outside RDRAM
  * Bit 23 - RSP PC modified by register access while the RSP is running
  * Bit 24 - VI line processing did not complete in time
  * Bit 25 - RDP mux missed a request
  * Bit 26 - CPU write FIFO full; this indicates an internal CPU logic error
  * Bit 27 - Simultaneous TLB access from multiple sources
  * Bit 28 - PI DMA attempted to write outside RDRAM

## References

64DD behavior and disk handling were developed with reference to [SummerCart64](https://github.com/Polprzewodnikowy/SummerCart64) and [ares](https://github.com/ares-emulator/ares).
