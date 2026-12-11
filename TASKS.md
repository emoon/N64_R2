# N64 core on R2: bring-up checklist

Goal: run the N64 core on the R2 board with all MiSTer parts removed. Target the 013B (R2 lite) first;
043B (R2 standard) extras come later. All large memory lives in HyperRAM (4 x 64 MB), not DDR3.

## 1. 013B fit check
- [x] Synthesis-only project for the core alone: `build/fitcheck_013b/` (untracked; top = `n64top`, device `A5ED013BB32AE4S`)
- [x] First synthesis numbers (2026-12-11, with the fit-only RAM stand-in below): about 29,400 ALMs estimated,
      24,600 registers, 0.99 Mbit block RAM, 45 Kbit MLAB, 73 DSP blocks
- [x] Fitter run with virtual pins (2026-12-11, core alone, RAM stand-in, no timing constraints):
      30,348 / 46,800 ALMs (65%), 121 / 358 M20K blocks (0.98 of 7.33 Mbit), 55 / 376 DSP blocks.
      The R2 shell took about 8,000 ALMs in a hello_world build, so expect roughly 38,000 / 46,800 (about 82%) together.
- [x] Same run with the real RAM wrappers on 25 of 26 instances (2026-12-11, D-cache data RAM still on the stand-in):
      29,962 / 46,800 ALMs (64%), 124 / 358 M20K blocks, 55 / 376 DSP blocks; synthesis estimate 28,956 ALMs, 24,931 registers
- [ ] Timing: add an SDC (62.5 / 93.75 MHz and the memory clock) and check the core closes on the 013B
- [ ] Repeat once the D-cache data RAM (section 2) no longer needs the stand-in

## 2. Make the RTL build on Agilex 5 (found by the fit check)
- [x] `RDP_pipeline.vhd`: sliced type-converted output association replaced with an intermediate signal
- [x] `Shiftreg.vhd`: `RAM_BLOCK_TYPE=M10K` -> `AUTO`
- [x] `RSP_divtable.vhd`: `ramstyle "M10K"` -> `"M20K"`
- [x] `dpram.vhd` users, 25 of 26: moved to three inferred SystemVerilog wrappers (2026-12-11), all accepted by
      Quartus as block RAM on the 013B (whole-core synthesis, `build/fitcheck_013b`)
      - `rtl/ram_sdp.sv`: one writer, one reader, a clock each, reader may be a narrower slice of the word.
        RDP command/texture/FB/Z receive RAMs, TMEM, palette, FBRAM9/9Z, VI line RAMs, filter and out RAM,
        I-cache, D-cache tags, RDRAM regs
      - `rtl/ram_tdp.sv`: single clock, both ports read and write. 64DD sectors, RSP DMEM
      - `rtl/ram_tdp_mixed.sv`: same with different port widths, stored as equal-width `ram_tdp` units.
        Flash page, PIF RAM, EEPROM, RSP IMEM (8 byte-wide units), savemem buffer
      - Tests: `cmake -S . -B build/tb -G Ninja && cmake --build build/tb && ctest --test-dir build/tb`
        (Verilator, against the bit-array model in `tb/ram_model.h`). The VHDL core itself is not simulated.
- [ ] D-cache data RAM (`cpu_datacache.vhd`, `gcache`/`icache`, the last user of `rtl/dpram.vhd`): port A is written
      on `clk2x` by the memory fill and port B is read and written on `clk93`, which Agilex 5 cannot do.
      Needs a redesign of the fill path so one clock owns the RAM (the memory side only hands over the two fill
      words). Do it with the HyperRAM mux (section 4). Until then the fit check uses the one-clock `dpram`
      stand-in from `build/fitcheck_013b/dpram_fit.vhd` for this instance only; it is NOT functionally correct.
- [ ] Other Cyclone V strings still in the source: `cpu_mul.vhd:254`, `RamMLAB.vhd:34`, `SyncRamDualByteEnable.vhd:128` (synthesis accepted them; check results)

## 3. Strip MiSTer, build the R2 top level
- [ ] Remove `sys/`, `N64.sv`, MiSTer project files, `releases*/`
- [ ] R2 project file: compile `rtl/ram_sdp.sv` into library `mem` (see Notes); `rtl/N64.qip` is the MiSTer list and sets no libraries
- [ ] R2 top: clocks/PLLs, video to the R2 scanout, audio out, controller input
- [ ] Drop dead savestate code or keep only the reset sequencer

## 4. HyperRAM
- [ ] Base the controller on `~/code/projects/r2-playstation2/rtl/hram/` (2x2 bank-interleaved burst controller, proven on the
      R2 at 200 MHz; chip model in `tb/hram_psram_model.h`). Start at 200 MHz (user, 2026-12-11); 266 MHz only if measurement shows
      memory is the limit. Adapt its access pattern (128 B aligned bursts, 256-bit lines) to the N64's 64-bit words,
      single-word CPU reads and bursts up to 336 words.
- [ ] Replace `DDR3Mux.vhd` (RDRAM on chip 0) keeping the requester interface
- [ ] Replace `SDRamMux.vhd` (9th-bit store, saves, paks on chip 1; ROM on chip 2; overflow / 64DD on chip 3)
- [ ] Loader: HPS writes ROM, saves and disk images into HyperRAM (byte order normalised to .z64)

## 5. Tests on the board (self-checking, no console needed)
- [ ] Dillon's n64-tests (r30 result)
- [ ] n64-systemtest (needs ISViewer capture or screen)
- [ ] Snapper64 (RDP), krom's tests (PNG gold files)

## Later
- Measure RDP memory wait, then merged write bursts / RDRAM region split
- Turbo tiers via CPU clock enable; cycle-accuracy work; console measurements when the N64 arrives
- 043B extras (9th-bit store and saves in block RAM, deeper queues, display extras, savestates)

## Notes
- Local Quartus Pro 26.1.0: `/home/emoon/altera_pro/26.1/quartus/bin`. Run slow builds through `hc run --bg`.
- Files referenced as both `mem.X` and `work.X` (`RamMLAB`, `Shiftreg`) must be compiled into both libraries in Quartus Pro.
  `ram_sdp` is used only from `mem`, `ram_tdp` and `ram_tdp_mixed` only from `work` (and `dpram`, until the D-cache is done).
- Work is on branch `agilex5-blockram` (not pushed).
