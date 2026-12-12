# Nintendo 64 core for the Replay 2

A port of the [MiSTer Nintendo 64 core](https://github.com/MiSTer-devel/N64_MiSTer) to the Replay 2 (R2) board
(Altera Agilex 5). The MiSTer framework, its project files and its release binaries are removed; the core itself
(`rtl/*.vhd`) stays close to upstream so that upstream changes can still be merged.

## Status

The core builds inside the R2 platform and is driven from the HPS through a register window. On one board it
boots a homebrew demo to a moving picture, seen through the video capture; nothing else has been run:

  * RDRAM and the cartridge side memories are in the board's HyperRAM chips (chip 1 of the test board is bad and is
    not used). The chips wrap a burst at 1 KiB, so longer reads are split there.
  * `n64_host load <rom>` puts a cartridge image into chips 2 and 3 and sets SYS and ROM_SIZE, `pif` writes a PIF ROM
    image (the core's own is a stub; a real one is needed and is not part of this repository) and `run` releases the core.
  * `vstatus`, `shot <file.ppm> [hdec] [vdec]` and `live <0|1>` drive the platform's video capture stage. `shot` gives
    the picture; `live` has shown a 640x240 picture on the board's display.
  * Controllers and audio are untried.
  * Saves, 64DD, the real time clock, mouse, keyboard and SNAC are tied off.
  * Only the NTSC video clock is generated.

## Memory

The core keeps its two memory ports and both multiplexers from MiSTer (`DDR3Mux.vhd`, `SDRamMux.vhd`).
`rtl/r2/n64_hram_mem.sv` sits behind them:

| HyperRAM chip | Holds | Core side |
|---|---|---|
| 0 | RDRAM | `n64_hram_rdram.sv`, memory clock (125 MHz) |
| 1 | not used by the core (this chip is bad on the test board) | |
| 2 | upper 32 MiB: 9th bits of RDRAM, saves, controller paks, Game Boy ROM (the first 16 MiB of the cartridge port); lower 32 MiB: the first part of the cartridge ROM | `n64_hram_cart.sv`, core clock (62.5 MHz) |
| 3 | rest of the cartridge ROM | the same |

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
    R2_HPS_FIRST=1 N64_R2_ROOT=/path/to/N64_R2 python3 rmake.py qrt --target=R2P --soc_tcl=R2_nopcie_soc_create.tcl

The build has to be HPS first. The core's PLLs take their reference from the HPS (`h2f_user0_clk`), and on the
board they never locked in an FPGA-first image, where that clock starts after the fabric is configured.

The build needs Quartus Prime Pro 26.1.

## Tests

    cmake -S . -B build/tb -G Ninja && cmake --build build/tb && ctest --test-dir build/tb

## Registers

The block's registers are at offset 0x1000 of the platform's lightweight HPS bridge window. The map is in
`rtl/r2/r2_n64_pkg.sv` and the write protocol in the header of `rtl/r2/r2_n64_regs.sv`. CTRL, SYS, the pads,
PIF_ADDR, PIF_DATA and ROM_SIZE are write only and read 0; ID, STATUS and the DBG registers read. Offsets 0x40
to 0x5F are the HyperRAM set-up and calibration registers (`rtl/r2/n64_hram_regs.sv`, map in
`rtl/r2/n64_hram_regs_pkg.sv`) and the host's memory port; the configuration registers there read back what
was written. Offsets 0x300 to 0x3FF belong to the platform's video capture stage.

STATUS (0x04): bit 0 all PLLs locked, bit 1 a write is in flight, bit 2 a write was dropped, bit 3 memory quiet (the
core's reset sequencer has finished and SDRamMux is idle), bits 7:4 rumble, bits 10:8 the lock of the core, video and
HyperRAM PLL (these three also read while the block is held in reset).

ROM_SIZE (0x60): the bytes of the cartridge image in memory. The core answers reads past it as an empty bus does.

DBG_PC to DBG_MUX (0x28 to 0x3C) are bring-up aids, read without a handshake, so a value that changes can show
bits of two: the CPU's program counter, the state of the reset sequencer and of the RDRAM port, an entry of the
PC trace (`rtl/r2/n64_pc_trace.sv`; a write to 0x2C, TRACE_CTL, selects the entry and the recording mode), what
chip 0 is doing for the core, and the state and retry counts of the two memory multiplexers. `n64_host dbg`,
`pc` and `trace` print them.

MEM_ADDR, MEM_DATA and MEM_CTRL (0x54, 0x58, 0x5C; `rtl/r2/n64_hram_host.sv`) give the HPS single 32-bit beats of any of
the four chips, for a memory test and for loading: MEM_ADDR holds the chip (bits 24:23) and the beat (bits 22:0) and
steps by one after every access, a write to MEM_DATA stores a beat, a write to MEM_CTRL with bit 0 set reads one into
MEM_DATA. MEM_CTRL reads bit 0 while the access runs. Use them only while CTRL holds the core in reset and STATUS
shows the memory quiet.

`tools/r2_host/n64_host.c` reads and writes the registers from Linux on the HPS: status, mode registers of the four
HyperRAM chips, a sweep of the read capture settings on mode register reads and on data bursts, a memory test, the
debug registers, the loader and the video capture. `tools/r2_host/build.sh` builds it as a static AArch64 binary.
It is a bring-up tool: only the choice of a capture setting (`capture_eye.h`) and the reading of a ROM image
(`rom_format.h`) have tests, the rest was tried on the board. `tools/r2_host/mkpif.py` writes a minimal PIF ROM image.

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
