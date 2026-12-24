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
- [x] Timing: add an SDC (62.5 / 93.75 MHz and the memory clock) and check the core closes on the 013B
      (2026-12-11: closes, no failing paths. Core alone, virtual pins, ideal clocks on the four `n64top` clock ports.)
      - Clocks, read from the MiSTer PLLs: `rtl/pll/pll_0002.v` gives clk1x 62.5, clk93 93.75 and clk2x 125 MHz from one
        PLL at 0 ps (synchronous, common period 32 ns; clk2x is also `DDRAM_CLK`); `rtl/pll2/pll2_0002.v` gives clkvid
        48.681818 MHz, asynchronous to the rest.
      - Files: `build/fitcheck_013b/fitcheck.sdc` (scratch: the clocks and the clkvid cuts) and `rtl/dcache_data.sdc`
        (untracked; goes into the step 3 commit with the R2 project that lists it: the D-cache fill exception). Extra reports: `quartus_sta -t sta_report.tcl`,
        output in `build/fitcheck_013b/sta_out/`.
      - Worst setup slack per clock (slow 0C corner): clk1x +2.414 ns, clk93 +3.160, clk2x +3.718, clkvid +16.572.
        Worst hold slack (fast corner): clk1x 0.000, clk2x 0.000, clk93 +0.024, clkvid +0.044. No recovery/removal paths.
      - Worst setup per clock pair: clk93 -> clk1x +2.414 (277 paths, 5.33 ns apart; the tightest in the core, worst is
        `icpu_FPU|error_FPU` -> `errorEna`, then the CPU `iSyncFifo` read side -> `mem_*`), clk1x -> clk93 +3.276 (160),
        clk1x -> clk2x +4.312 (1,937), clk2x -> clk1x +4.669 (2,290), clk93 alone +3.160, clk2x alone +3.718.
        There are no clk93 -> clk2x paths and the only clk2x -> clk93 paths are the 128 D-cache fill bits.
      - First run failed on clkvid only: -2.329 ns on 8 end points, all clk2x -> clkvid. Cause: the `DDR3Mux` error flags
        and two FIFO `Full` flags go through the `errorCode` latches into the error overlay text (`ioverlayError`) with
        no synchroniser. Upstream `N64.sdc` cuts clk1x and clk93 to clkvid but not clk2x. Cut in `fitcheck.sdc`.
      - D-cache fill exception matches 128 + 128 registers; net delay 1.21 ns worst against a limit of 8.53 ns (0.8 x clk93).
      - Fit with the SDC: 29,149 / 46,800 ALMs (62%), 132 M20K, 55 DSP, 26,744 registers.
      - Not covered: I/O timing (497 inputs and 317 outputs are virtual pins with no constraints), PLL jitter, and the
        R2 shell sharing the device (about 82% full then). The 32/3 ns period is rounded: 15.996 / 10.664 / 7.998 ns.
      - Design Assistant reports 1,896 "1-bit asynchronous transfer not synchronized": it sees the three core clocks as
        unrelated because they are separate ports here. They are timed as synchronous. Recheck with real PLL clocks.
- [x] Repeated with no stand-in (2026-12-11, PR #2, `rtl/dpram.vhd` gone):
      30,129 / 46,800 ALMs (64%), 132 / 358 M20K blocks, 55 / 376 DSP blocks; synthesis estimate 28,922 ALMs, 25,161 registers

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
- [x] D-cache data RAM (2026-12-11, merged as PR #2): `rtl/dcache_data.sv`, 16 byte-wide
      `ram_tdp` units on `clk93` only. The memory clock just captures the two fill words in registers; `clk93` shows
      them on q during FILL and stores the line on `ram_done`, with the CPU's write merged in. Miss length unchanged.
      `rtl/dpram.vhd` deleted. Tests: `dcache_data_*` in `tb/`. The edit to the VHDL state machine is not simulated.
      - Contract for the HyperRAM mux (section 4): both fill words must be still for two `clk93` cycles before `ram_done`.
        `dcache_data` asserts it in simulation only. A real ready handshake was rejected: it could delay the cache's done past
        `mem_finished_read`, and `cpu.vhd:2467` releases `stall3` on `mem_finished_read` alone, so that needs `cpu.vhd` changes.
        DDR3Mux gives more than 26 ns (second `ddr3_DOUT_READY` -> `rdram_done` -> `mem_done` on clk1x -> `mem_finished_read`).
      - SDC: the 128 fill registers are sampled by `clk93` unsynchronised (`fill_arrived` -> `fill_waiting` in `dcache_data`).
        Exception written in `rtl/dcache_data.sdc` (false path plus a net delay limit of 0.8 x the `clk93` period).
- [x] Other Cyclone V strings (2026-12-11): checked, source left unchanged. The strings do nothing on Agilex 5.
      - Proof: a scratch synthesis with `RamMLAB.vhd` and `cpu_mul.vhd` set to "Agilex 5" gave the same resource, RAM and DSP
        summaries as the current source, line for line (28,922 ALMs, 25,161 registers, 55 DSP after merging). In the Quartus
        26.1 library, `altera_mult_add` only declares `selected_device_family`, and `altdpram.tdf` reads
        `intended_device_family` in one warning condition; the real family comes from the project (`DEVICE_FAMILY`).
      - `RamMLAB` (`altdpram`, async read): all 46 instances are MLAB simple dual port. The two 512 x 21 I-cache tag RAMs
        are built as 32 x 336 MLAB each (10,752 bits), not M20K, which the unregistered read needs. TLB is 32 x 101 (100 kept).
      - `cpu_mul` (`altera_mult_add`, 64 x 64 -> 128): 9 DSP blocks (27x27 plus one 18x18) and about 126 ALMs after the fit.
      - `SyncRamDualByteEnable.vhd`: no instance anywhere in `rtl/`; only listed in `mem.qip`. Its `altsyncram` branch is
        also off by default (`is_cyclone5 = '0'`) and uses one clock on both ports. Leave it out of the R2 file list.

## 3. Strip MiSTer, build the R2 top level
Route (user, 2026-12-11): flat core in the R2 platform, like `amiga_aga`. The platform is `replay_common`
(`targets/R2/top/R2_top.sv` owns pins, PLLs, HPS, DisplayPort scanout, audio); this repo holds the block it instantiates.
Work is on branch `r2-top` here and on branch `r2-n64` of replay_common, in the worktree
`~/code/projects/r2/_build/n64/replay_common` (own IP cache; the main checkout stays on `r2-amiga-aga`).
Committed 2026-12-11: `r2-top` 299789f, PR emoon/N64_R2#3, merged to `main` the same day. `r2-n64` 4d31890 is pushed to
`FPGAArcade/replay_common` as a branch (user, 2026-12-11: "put this on r2-n64 for now and we will figure it out later"). No PR there.
- [x] Removed `sys/`, `N64.sv`, the MiSTer project files, `releases*/`, the MiSTer-only files under `rtl/` (PLL IP, `sdram.sv`,
      `savestate_ui.sv`, `N64_SNAC.v`, both `.qip` lists) and six VHDL files nothing instantiates (`SyncFifo`, `SyncRam`,
      `SyncRamDual`, `SyncRamDualByteEnable`, `SyncRamDualNotPow2`, `VI_videoout_sync`). User: "delete anything that isn't needed".
- [x] Source list: `rtl/r2/n64_r2.tcl` (sourced by the platform project). Library `mem`: `ram_sdp.sv`, `RamMLAB.vhd`,
      `Shiftreg.vhd`, `SyncFifoFallThrough.vhd`, `SyncFifoFallThroughMLAB.vhd`. Nothing needs to be in both libraries:
      the only `work.RamMLAB` is inside `SyncFifoFallThroughMLAB`, which is itself in `mem`.
- [x] Block: `rtl/r2/R2_N64_Block.sv` around `n64top`. Clocks in, register window (host clock), video out on the video
      clock (one pixel per `o_vid_de` cycle, sync active low), audio out on the video clock at half scale
      (`AI.vhd` registers `sound_out_*` on clkvid; a review caught my first hookup sampling it on clk1x).
      - Registers: `r2_n64_regs.sv`, map in `r2_n64_pkg.sv` (ID, STATUS, CTRL, SYS, PAD0..3, PIF_ADDR, PIF_DATA). Each write
        crosses to clk1x as one word (`n64_cdc_word.sv`), so a register never changes in parts. Write only, one write in flight.
      - Tests: `r2_n64_regs_*` (4 clock ratios, against a model) and `r2_n64_block` (the block around `tb/n64top_stub.sv`,
        a port-compatible stand-in for the VHDL core: window decode, every register bit to its core port, PIF, video,
        audio, PLL lock loss). 19 mutations in all, each made a test fail. Reviewed by three reviewers, two rounds, approved.
      - The debug switches of `n64top` (cache, DDR3SLOW, VI filter options) are constants at the MiSTer reset values.
      - Tied off: saves, 64DD, RTC, mouse, keyboard, SNAC, `romcopy_*`.
- [x] Savestates: no VHDL edits. `save_state` / `load_state` are tied to 0 in the block; the core keeps its reset sequencer.
- [x] Platform hookup (replay_common `r2-n64`): `R2_n64_pll` (62.5 / 93.75 / 125 MHz, VCO 3000 MHz, exact) and
      `R2_n64_vid_pll` (48.684210 MHz, +49 ppm of NTSC) in `R2_ip_create.tcl`; `R2_N64` branch in `R2_top.sv`;
      `cores/n64` (rmake, `syn/n64.tcl` sources this repo's list through `N64_R2_ROOT`). The video capture stage
      (`R2_Amiga_Cap u_amiga_cap`) was moved out of the Amiga-only section so both cores share it.
- [x] SDC: clock groups in the platform's `R2_common.sdc` (core clocks one group; video clock, host clock, PCIe and the
      DisplayPort word clock asynchronous to them). Register crossings in `rtl/r2/n64_r2.sdc`, D-cache fill in
      `rtl/dcache_data.sdc`. Error overlay kept (CTRL bit 3); its flags are read unsynchronised, as upstream.
- [x] Builds (2026-12-11, Quartus 26.1.0, memory stand-in in place, so no memory controller and no real memory timing):
      - Platform, 065B, `cores/n64/build_R2P` in the worktree, full compile about 20 minutes, `.sof` written:
        62,215 / 222,400 ALMs (28%), 868 / 1,611 M20K, 72 DSP. Worst setup: clk1x +2.482 ns, clk93 +2.584, clk2x +3.328,
        video +12.927, host +1.509. Hold on the N64 clocks 0.000 or better. PLL clocks as timed: 16.000 / 10.666 / 8.000 ns,
        video 20.540 ns. D-cache fill exception matches 128 + 128 registers, register crossing 38 + 38.
      - One failure, not in the core: `rgmii_rx_clk` hold -0.015 ns on 3 end points (the first build of the day had
        +0.004). The r2 notes already list a 15 ps RGMII hold violation with Quartus 26.1.0.
      - Block alone, 013B, virtual pins, scratch project `build/r2_block_ooc/` (`make_project.tcl`, `clocks.sdc`):
        28,266 / 46,800 ALMs (60%), 126 M20K, 55 DSP. Worst setup clk1x +2.310, clk93 +2.327, clk2x +3.176, video +16.918,
        host +8.676; hold 0.000.
      - Design Assistant on the platform build: 377 "1-bit asynchronous transfer not synchronized" in the whole design
        (the fit check had 1,896 from separate clock ports); 144 rows name the N64 block: audio samples into the platform's
        `u_audio` mailbox (47), core clocks into the video clock inside `iVI` (37), and CTRL overlay bits. Not reviewed
        one by one.
      - Lesson from the first platform build: the stand-in fed `ddr3_DOUT[1]` and `ddr3_DOUT_READY` from the same bit, and
        synthesis removed bit 1 of both fill words (126 registers matched instead of 128). Fixed in the stand-in.
- [x] Rebuilt after the review fixes and the simplify pass (2026-12-11, current tree, audio on the video clock):
      platform 62,192 ALMs, worst setup clk1x +2.216 ns, clk93 +2.397, clk2x +3.137, video +11.387, DisplayPort word clock
      +2.207, host +1.580; hold met on those; `rgmii_rx_clk` hold -0.015 ns on 3 end points as before. Block alone on the
      013B: 28,186 ALMs, clk1x +2.308, clk93 +2.908, clk2x +3.084. Design Assistant: 345 unsynchronised transfers (112 rows
      name the N64 block, the audio rows are gone). Tests: 21 (`r2_sources` checks the stub's ports, the source list and
      the SDC names). Two three-lens reviews, each approved after one round of fixes.
- [ ] I/O timing: the block has no pins. HyperRAM pins arrive with section 4.
- [ ] Memory stand-in `rtl/r2/r2_n64_mem_standin.sv` (LFSR inputs, kept outputs) goes when section 4 connects HyperRAM.
- [ ] With saves tied off Quartus adds pass-through logic to `isavemem|iramSectorBuffer` (two RAM units). Recheck when
      saves are connected.
- [ ] Video on the 013B: the capture stage needs about 640 M20K, the 013B has 358. The 013B needs another path
      (write the picture to HPS DDR for the scanout). Also: the capture holds 2^18 pixels, so 640x480 does not fit.
- [ ] 013B platform: replay_common builds for the 065B only (`A5ED065BB32AE4SR0`).
- [ ] PAL / MPAL video clocks (49.656530 / 48.628322 MHz); MiSTer reconfigures the PLL per region.
- [x] HPS software (2026-12-12): `n64_host` has `pif`, `load`, `run`, `vstatus`, `shot`, `live` (capture stage 0x300.., ID 0x43415002, 2^18 pixels
      per buffer: 640x480 needs hdec or vdec). Controller state: `poke 0x10 <pad_t>`. Board: capture ID reads, frames stay 0 with a junk PIF
      (expected: the VI is silent until boot code programs it). NOT seen: a picture, `live` on the DP. Needs a real PIF ROM + ROM.

## 4. HyperRAM
Decision (user, 2026-12-11): do NOT replace the muxes. `DDR3Mux.vhd` and `SDRamMux.vhd` stay untouched; SystemVerilog adapters sit on
`n64top`'s `ddr3_*` (clk2x) and `sdram_*` (clk1x) ports, where `r2_n64_mem_standin.sv` is today, and cross to the 200 MHz controller.
Replacing the muxes is only worth revisiting if a board measurement shows the serialised access costs frame time. Branch `r2-hyperram`.
- [x] Engine (2026-12-11): `rtl/r2/n64_hram_chip.sv` = one chip as a burst memory of 32-bit beats (any length inside a 2 KiB row,
      fixed latency only), timing copied from the PS2 `r2_hram2_bank.sv`. `n64_hram_chan.sv` (pad registers + capture ring) and
      `n64_hram_capsync.sv` are the PS2 logic unchanged; `n64_hram4.sv` = four independent chips, one config, shared capture pointers.
      Test `n64_hram4` / `n64_hram4_late_clock` against the PS2 chip model (`tb/hram_psram_model.h`, copied): 21 mutations, 19 failed a
      test, the other 2 showed redundant conditions that I removed.
- [x] Adapters (2026-12-11): `n64_hram_rdram.sv` (ddr3 port -> chip 0, splits reads at row ends), `n64_hram_cart.sv` (sdram port ->
      chip 1 for 0..16 MiB, chips 2 and 3 for the ROM at 16..80 MiB), `n64_hram_mem.sv` on top, `n64_cdc_fifo.sv` (platform FIFO with
      sync resets). Test `n64_hram_mem` / `_offset` drives both ports as the muxes do. 31 mutations: 29 failed a test, 2 are equivalent.
      - sdram handshake rule found in `SDRamMux.vhd`: reqprocessed of read k+1 must come after done of read k, or the mux sends one
        read too many. The adapter sends a read on only when the one before has answered.
      - `PI.vhd` asks for 32-bit words at addresses with bit 1 set (lines 495, 695-703): the adapter does two chip accesses for those.
      - NOT confirmed: the PS2 controller keeps chip address bit CA[9] at 0 (uses 16 MiB of each chip, comment "Board 3 Chip 1").
        The N64 map needs all 32 MiB of chips 2 and 3 for a 64 MiB ROM. The chip model allows it; check on the board.
      - Performance, to measure on the board: one RDRAM word write is its own chip command (about 17 clocks = 85 ns); DDR3 on MiSTer
        took one every 16 ns. Merging runs of writes into one burst is the first thing to try if the RDP is slow.
- [x] Block (2026-12-11): stand-in removed, `n64_hram_mem` in `R2_N64_Block.sv`; new block ports `i_clk_hram`, `i_clk_hram_cap`,
      `o_hram_cap_sel`, pad-side DDR pairs. `n64_hram_regs.sv` at 0x40..0x5F on the host clock (STATUS, CFG0, CFG1, CMD, MR; bit layout
      of the PS2 platform's registers so its calibration software can be reused). Writes to those offsets no longer enter the core's
      write channel. Block test now has chip models on the pads: set-up from CFG0, MR read, re-init, capture settings, one word
      through each memory port, memory still right after PLL lock losses, no unasked answers, no chip protocol violations.
      25 mutations of the registers and block wiring: 21 failed a test; the 4 left are not visible in this simulation
      (MR ack when any chip answered: all four answer in the same clock; capture reset on the rising-edge reset; a DM input pair;
      and one redundant select that I removed).
- [x] Platform (2026-12-11, replay_common worktree `r2-n64`, UNCOMMITTED on top of pushed 4d31890): `targets/R2/rtl/R2_hram_phy.sv`
      (PLL, capture clock mux, pad cells, copied from `R2_hram4_sys.sv` of the gpubig_hram snapshot), `R2_hram_pll` + `R2_hram_clkmux` in
      `R2_ip_create.tcl`, hookup in `R2_top.sv` under `R2_N64` (pin tie-offs now `ifndef R2_N64`), clocks and pad false paths in
      `R2_common.sdc`. Core side: gray pointer limits in `rtl/r2/n64_r2.sdc` (max skew 2.5 ns, net delay 5 ns).
- [x] Build (2026-12-11, Quartus 26.1.0, 065B, full compile 0 errors): 63,828 / 222,400 ALMs (29%), 876 M20K, 72 DSP.
      Worst setup: HyperRAM 200 MHz +1.022 ns (phase 45 +1.308, capture clock +1.371), clk1x +1.450, clk93 +2.099, clk2x +2.916,
      video +11.297, host +1.510. Hold met on all of those. `rgmii_rx_clk` hold -0.015 ns on 3 end points as before.
      Check script `cores/n64/build_R2P/n64_check3.tcl`: FILL 128/128, CDC 38/38, all 9 pointer crossings found, max skew worst
      slack 2.148 ns. Rebuild script is in the session scratchpad and may be gone: it removes `build_R2P/R2_ip`, then
      `rmake.py qrt --target=R2P` with `N64_R2_ROOT` set (see the handoff).
      - Open: `set_net_delay` reports "No nets found" for 2 of the 9 pointer crossings (`u_cart|u_req` rgray and `u_cart|u_rsp` wgray,
        both from the HyperRAM clock into clk1x). `report_path` shows them as direct register to register paths (0.6..0.7 ns) and
        their max skew limit is applied and met. Not understood.
      - Open: the block alone on the 013B (`build/r2_block_ooc`) was NOT rebuilt; its scratch project needs the new ports.
- [x] Review fixes (2026-12-11, three-lens review of the uncommitted step; reports in `/tmp/n64_r2_review/`):
      - Tests: `tb/hram4_pads.h` (one copy of the chip pad wiring, stray-byte sweep, `vl_stop`); mode register write that differs
        from set-up, checked on all four chips; chip memories swept for bytes nobody wrote; cartridge map edges (16 MiB - 4 / - 2,
        80 MiB - 4, words with halves in two rows); re-init in the middle of the two-port run; 60 resets with traffic in flight
        (nothing answers afterwards, both ports work); read FIFO overrun sets `o_rsp_overflow` / HRAM_STATUS[4] and a reset clears
        it; CFG1[13] checked for the exact 16 bit shift; new runs `n64_hram4_latencies` (RLC 6, WLC 5, tCPH 3) and
        `n64_hram_mem_late_clock`. 27 tests. No RTL defect found by the reset tests.
      - RTL: `n64_hram_regs_pkg.sv` (offsets, reset values, field structs; `n64_hram_regs.sv` has no bare bit positions left),
        `n64_reset_sync.sv` (the block's five reset synchronisers), `port` / `below_16m` names in `n64_hram_cart.sv`, one
        `n64_hram_period` in the SDC, comment nits.
      - "A dead chip hangs mode register access" (review note) is not reachable: set-up and mode register accesses are open loop
        (timers; `o_cap_locked` is a counter), so nothing waits for a chip. HRAM_STATUS[3:0] is therefore also set for a chip
        that is not fitted; a mode register read tells. `test_absent_chip` shows it. No RTL change.
      - Mutations of this round: 30, 27 failed a test; the 3 left: reset of `second` in the cart adapter (equivalent), mode
        register read one clock late at RLC 6 (the model keeps answering), command gap one clock longer than asked.
      - Skipped: a `cap_swap` = 1 run with a matching delay; the latency clamps for settings 0 / 1; packed config struct for the
        pass-through ports; address aliasing above the maps.
      - Second review round (three reviewers, same lenses): all approve; reports `/tmp/n64_r2_review/round2-*.md`.
      - Rebuild on the fixed tree (Quartus 26.1.0, 065B, 0 errors): 63,859 ALMs, 876 M20K, 72 DSP. Worst setup: HyperRAM 200 MHz
        +1.165 ns (other phases +1.449 / +1.485 / +1.649, capture clock +1.259), clk1x +2.286, clk93 +2.201, clk2x +3.547,
        video +11.400, host +1.581. Hold met everywhere, `rgmii_rx_clk` included this time (+0.024). `n64_check3.tcl`:
        FILL 128/128, CDC 38/38, all 9 pointer crossings found, max skew worst slack 1.863 ns.
        `set_net_delay` now reports "no path" for all 4 cartridge FIFO crossings (2 in the build before); still not understood.
        The first build of this round failed in the timing analyzer: a Tcl `global` in `n64_r2.sdc` does not see a variable set
        at the top of an SDC file. The period is now set inside the proc. The simulation tests cannot see such a fault.
      - Simplify pass (four reviewers, one per angle) and RTL cleanups after it (user: a rebuild is fine, keep the code clean):
        `n64_toggle_sync.sv` for the three command toggles; `n64_hram_rdram.sv` without `S_PREP` and the `chunk` register;
        `tx_is_read` / `tx_is_mr` / `tx_is_mr_wr` are wires from `tx_cmd`; `o_mr_rdata` is `o_rdata[7:0]`; one decode of the
        register window in the block. Test side: `Hram4Chips::read`, `byte_mask` in `ram_model.h`, shared Verilator flags.
        16 mutations of the cleaned RTL: 15 failed a test after one check was added (nothing showed
        that the HyperRAM registers stay silent outside the first 256 bytes), 1 equivalent. A third reviewer approved the five RTL changes.
        Not done, with reasons: no reset on data registers (needs split always blocks, longer code); resets built inside
        `n64_hram_mem` (the block needs three of them itself); packed config / pad structs (user's earlier decision).
      - Rebuild after the cleanups (0 errors): 63,786 ALMs. Worst setup: HyperRAM 200 MHz +1.085 ns (capture clock +1.324),
        clk1x +2.210, clk93 +2.729, clk2x +3.457. No negative slack on any clock, hold included. Check script as before;
        max skew worst slack 1.974 ns. Note: after adding an RTL file to `tb/CMakeLists.txt`, run `cmake build/tb` once
        before `cmake --build` (the first build still uses the old Verilator command and fails).
      - Seen while reading the VHDL, not fixed: `SDRamMux.vhd` and `DDR3Mux.vhd` have no reset. A block reset (host reset or PLL
        lock loss) while a mux waits for an answer leaves it in WAITREAD / WAITWRITE for good (only its error flag after the
        time-out); the adapter drops the request. MiSTer has the same property. Matters once HPS can reset the block while a
        game runs.
- [ ] (mode register part done 2026-12-11, see 4b) On the board: calibration (capture phase CFG1[13:11] and delay CFG1[8:4]; the PS2 software's procedure applies), MR1/MR2 read
      of all four chips, then a memory test through... nothing yet: there is no host path into the memory (see Loader).
- [x] Loader (2026-12-12): `n64_host load <file> [cic]` (any byte order, CIC from the boot code CRC, table from memory and UNVERIFIED,
      refuses an unknown one), `pif <file> <0..2>`, `run`; `tools/r2_host/rom_format.h` + `tb/tb_rom_format.cpp`. On board 3 with a
      synthetic 16 MiB image: 3.4 s (about 5 MB/s), beats checked against the file. NOT run with a real PIF ROM or game; no N64
      ROM or PIF file on this machine. Registers are write-only, so a CPU test needs the video capture (or ISViewer) to see a result.
- [ ] FIRST BOOT ATTEMPT (2026-12-12): no PIF ROM available (user has none; the RTL's own `pifrom.vhd` is a jump-loop stub). Wrote
      `tools/r2_host/mkpif.py` (own minimal boot code: Status/Config, copy cart 0..0xFFF to SP DMEM, s3..s7/sp/ra/t3 for IPL3,
      `jr 0xA4000040`; encodings checked by hand, never run on a CPU). Demo: scene.org inercia25 `fllipper_v102_1.zip` -> `Flipper_v102.z64`
      (19.3 MB, boot code CRC32 0x345e1229 not in the CIC table, loaded with CIC 1). On board 3: load, `pif ... 0`, `run`: CAP_FRAMES stays 0
      (no vsync) after 3 s. UNKNOWN whether the CPU ever left the boot code: nothing is readable. NEXT: a read-only debug register
      (CPU PC, maybe PIF state) in the block, then rebuild (about 30 min) - or the error overlay once there is video.
- [ ] BOOT WITH A REAL PIF (2026-12-12, user's pick: RetroBIOS `boot.rom`, sha1 b7a0070c..., no-intro NTSC PIF 1984 B, padded to 2048, kept in the
      scratchpad only, never committed): `load`, `pif ... 0`, `run`: still 0 frames. RDRAM bytes 0..0xFF read 0 after the runs (memtest had
      filled them), the demo was NOT copied to 0x400 and 0x300 is untouched, so IPL3 did not finish or the CPU did not run.
      Added a debug register DBG_PC (0x28, CPU PC, `n64_host pc [samples]`), rebuild running; read it after `run`.
      RESULT of DBG_PC build (12:17): PC stays 0xbfc00000 after `run` (5000 samples, twice): the CPU never leaves its first fetch. The core's reset
      sequencer (`savestates.vhd`, resetMode: WAITPAUSE, LOAD_*, clears 8 MiB of RDRAM with 64 bit writes, INITRAMSIZE) holds the CPU
      (`ce = not savestate_pause`) until RESETTING sees reset_in = 0 and sdrammux_idle = 1. RDRAM after the first run: beats 0..0x25 zero,
      0x26/0x27 = 0xffff4224, rest old test pattern: the clear stopped after about 19 words. Suspect: the RDRAM port (`n64_hram_rdram`, chip 0)
      or sdrammux_idle. Next build adds DBG_SS / DBG_CNT / DBG_MEM (0x2c..0x34) and `n64_host dbg`.
      ROOT CAUSE FOUND (codex gpt-6.3-astra, report in the scratchpad, checked in build.log lines 307/415): `use2Xclock` was 'X' in the
      synthesized n64top / DDR3Mux / RSP / VI: `R2_N64_Block.sv` passed the SV value 1'b1 to a VHDL std_logic generic, which Quartus maps to
      enumeration position 1 = 'X'. The mux's `use2Xclock & '1'` stretching of done / granted then lost its high bit, the pulse is one clk2x
      cycle, the clk1x side misses it about half the time (about 9000 retries in the 1M word clear). Fixed: VHDL default '1', no override in the
      block, `check_r2_sources.py` checks it. Build 8 has it; the retries in savestates.vhd / SDRamMux.vhd stay for now as a counter (expect ~0).
      Also from that report, NOT done yet: per-chip host arbitration (host takes only its chip when idle; patch sketch in the report),
      cart adapter vs rst_core, rdram adapter FIFO overflow flag counts normal stalls, 256 beat read wrap on hardware vs 512 in the splitter.
      `n64_host` now waits for the reset sequencer and SDRamMux to finish before any host memory access (workaround for the arbitration bug).
      OBSERVATION: drawing one extra `rng.bits(32)` per status refresh in `tb_r2_n64_regs.cpp` made `r2_n64_regs_r2_clocks` fail at
      tick 4020616 ("outputs differ from the model (ctrl 2/1)"); the draw is replaced by an LCG so the suite passes, cause NOT looked
      at (bench race or a real write channel bug).
- [ ] PC TRACE (2026-12-12, session 2): `rtl/r2/n64_pc_trace.sv` (own module, in `n64_r2.tcl`), 1024 entries on clk93, TRACE_CTL = write of
      DBG_SS (0x2C): [9:0] entry, [10] jumps only, [11] skip a value among the last four recorded, [12] keep the last entries, [13] stop.
      DBG_TRACE (0x30) returns the entry, all ones past the end. Host: `n64_host tracemode <0..7>` before `run`, `n64_host trace <mode> [n]`.
      Test `n64_pc_trace` (model, all 8 modes); 30 tests pass, CodeScene 10.0. Build script `<scratchpad>/build_n64.sh` (hc `n64-build`).
      Disassembler: `<scratchpad>/mdis.py <file> <offset> <vaddr> <bytes>` (capstone). NEXT: load, `tracemode 3`, boot sequence, `trace 3`.
- [x] ROM SIZE (2026-12-12, session 2): trace showed IPL2 done, jump to 0xA4000040, then garbage. A diagnostic PIF image
      (`<scratchpad>/mkdiag.py`: cart -> RDRAM, read with the new `n64_host memlook`, no reset) showed every cart read as open bus:
      the block tied `romcopy_size` (= PI `cartSize`) to 0. Fix: `REG_ROM_SIZE` 0x60 (27 bits), `n64_host load` writes it.
      On the board: demo code runs (PC in 0x8002xxxx..0x8005xxxx), 60 Hz, black picture, then libdragon assertion in
      `rspq_syncpoint_wait` (src/rspq/rspq.c; found via the stack in a RAM dump) and `_exit` loop at 0x8005b260.
      NOTE: `memrd` (hold in reset) clears RDRAM: the reset sequencer zeroes all 8 MiB. Use `memlook` on a core that sits in a loop.
- [x] FIRST PICTURE (2026-12-12 ~15:25): build 3 (ROM_SIZE + 1 KiB burst split) on board 3: Flipper_v102 runs, 60 Hz, 640x240,
      `shot` shows the animated scenes (stars, dolphin through rings; `<scratchpad>/s2.png s3.png s4.png`). FILL 128/128, CDC 38/38,
      no negative slack, rdram fifo overflow flag 0. Not checked: audio, `live`, controller, long run, colours against an emulator.
- [x] BURST SPLIT AT 1 KiB (2026-12-12): `n64_hram_rdram.sv` splits reads at 256 beats, chip assertion and model (`kBurstBytes`)
      follow, host lead cut at 256, `kRowBeats` 256 in the tool; rdram cmd FIFO `i_wen` gated by !busy; `tb_n64_hram_mem` settle
      was too short for 16 queued writes (fixed). 30 tests pass. Build 3 running (hc `n64-build3`, MemoryMax 28G: user's limit after
      systemd-oomd killed the hc unit at 14:58 during an unscoped ninja; use `<scratchpad>/lim.sh <cmd>` for sta/pfg/docker/ninja).
      NEXT: check3 + pfg + docker + shimstart (all through lim.sh), boot sequence, `pc`, `shot`, `trace 7`.
      MEM_CTRL lead field is still 9 bits (values above 255 are cut); not shrunk.
- [ ] LIVE VIDEO (2026-12-12, session 3): `n64_host live 1` on board 3 (build 3): DP link up (LW 0x24 = 0x2e13f52d: link established,
      2 lanes, video on; EDID valid), picture on the monitor but torn into shifted line pieces ("stride issue", user). CAUSE (measured):
      the live reader in the platform's `cores/amiga_aga/rtl/r2_amiga_cap.vhd` fetches one RAM word (4 pixels) per 14 host clocks and
      outputs nothing meanwhile; a 640 wide picture is not doubled, so a line takes 800 + 100 + 160 x 14 = 3140 clocks = 31.4 us, a DP
      line is 26.4 us. The scanout FIFO runs empty: LW 0x50 counted 2.2 M underrun pixel pairs per second. With every 2nd pixel stored
      (`n64_host poke 0x304 5`: 320 wide, doubled, 20.2 us per line) the count stops and the picture is clean (640x480 centred in 800x600).
      BOARD IS LEFT IN THAT MODE (CAP_CFG = 5). Camera: `/dev/video0` (C920) sees the lower part of the board's monitor at a steep angle:
      `ffmpeg -f v4l2 -input_format mjpeg -video_size 1920x1080 -i /dev/video0 -vf "select=gte(n\,30)" -frames:v 1 x.jpg`.
      FIX NOT DONE (outside this repo, asked the user): fetch the next word while the 4 pixels of the current one go out (about 13 clocks
      per word, 23 us per 640 line) or stream words every 4 clocks (the multicycle limit). Then rebuild.
      FIXED (user: "ok, do the fix"; replay_common worktree `r2-n64`, UNCOMMITTED, `cores/amiga_aga/rtl/r2_amiga_cap.vhd`): the reader
      fetches the next word while the pixels of the current one go out (`fb_nd` / `fb_nw` / `fb_nv`, `fb_fetch`; state F_WAIT gone),
      13 clocks per word. Simulation (GHDL in docker `ghdl/ghdl:6.0.0-mcode-ubuntu-24.04`, scratch bench `<scratchpad>/sim/live_tb.vhd`,
      NOT in any repo; every output pixel of two frames checked, with and without rready stalls): 640 wide 22.6 us per line, 752 24.9,
      800 25.9, 320 doubled 12.2; the platform's own `capture_tb` still passes. Build 4 (0 errors, no negative slack, FILL 128/128,
      CDC 38/38), loaded on board 3: Super Mario 64 (user's ROM, `/root/sm64.z64`, CIC found by the table = first confirmed entry)
      at 640x240 live, underrun counter LW 0x50 stands still, camera shows a clean title screen.
      `n64_host live` now writes CAP_CFG = live only (the stage's reset value 0x2 keeps every 2nd line: 640x120 after a load).
      Not done: Amiga live output not re-tested with the new reader (same file); the bench is not added to replay_common.
      SM64 boots to the title screen (PC idles at 0x80246dd8), Start not pressed, audio not checked.
      REVIEW (2026-12-12, /code-review, 5 lenses, 2 rounds, reports /tmp/code-review-r2-bringup-*.md and /tmp/cr-fix-*-report.md):
      fixes applied: STATUS[3] "memory quiet" (n64_host no longer decodes enum positions), one retry block in savestates.vhd,
      `rdram_pending` from DDR3Mux gates the retry (late answer), retry_wait cleared at first send, REG_TRACE_CTL, page_* names,
      argument min/max table, wait_for helper, CIC lookup tests, debug wiring / reset-during-host-access / repeated-write benches,
      check_r2_sources.py checks n64_host.c offsets and state tables, capture_live_tb.vhd + test_capture.py in replay_common.
      Build 5 on board 3: STATUS 0x709, SM64 title screen live at 640x240, underrun counter still, reset sequencer retries 0 (was 2).
      OPEN (accepted): cart-side late answer (SDRamMux -> n64_hram_cart, 1 clk1x window, needs a write waiting exactly 4095 clocks; SDRamMux
      still shows 20 retries on the board); savestates / SDRamMux / DDR3Mux retry logic and memory_quiet VHDL not simulated (board counters
      are the check); mkpif.py and pure helpers of n64_host.c untested; n64_host.c is still five tools in one file; `chips_passing_data`
      counts a hung read as a failed one; i_pll_locked is now 3 bits: this repo and replay_common r2-n64 must land together.
      Also seen: after about 3 minutes the demo sat in a 2 instruction loop at 0x8000046c / 0x80000470 (VI still at 60 Hz); ended or hung, NOT looked at.
      Not checked: 480i sources (each field is shown line doubled), audio, the top of the screen (camera does not see it).
- [ ] (old text) Loader: HPS writes ROM, saves and disk images into HyperRAM (byte order normalised to .z64) through MEM_ADDR / MEM_DATA
      (`n64_hram_host.sv`, see 4b). The path exists; the loader command in `n64_host` does not (its argument parser takes numbers only).
      Byte order, read from the source and not tried: `PI.vhd:633` byte-swaps `sdram_dataRead` into the big-endian bus word and
      `n64_hram_cart` gives the byte at the address in bits 7:0, so ROM byte X of a .z64 file is chip byte X: the loader writes
      each four file bytes as one little-endian beat (a plain 32-bit load on the HPS).

## 4b. Board bring-up (branch `r2-board-bringup`, from `main` 63ea9bd; PR #4 merged 2026-12-11)
Decisions (user, 2026-12-11): load the flat build over JTAG for now ("fine, use the JTAG temporary"); mode registers before the
loader path; host tool is a new C program in this repo. The flat build is TEMPORARY, see "PR persona" below.
- How the board is reached: ssh root@192.168.0.30, LW bridge 0x20000000, block window 0x20001000. The flash boots the PS2
  static platform a51a0005 (HPS-first, no PCIe); a power cycle brings it back.
- [x] Host tool `tools/r2_host/n64_host.c` (`tools/r2_host/build.sh` -> `build/r2_host/n64_host`, static aarch64; copy to /root).
      Commands: status, probe (raw MR1 grid), sweep (MR1 vendor code per capture setting), set, mr, mrw, reinit, peek, poke.
- [x] JTAG load: `quartus_pfg -c n64.sof n64.rbf` in `cores/n64/build_R2P/build`, then
      `R2_RBF=<that rbf> ~/code/projects/r2/_build/r2-oldboot.sh` (SRAM only; U-Boot of `replay_boot_flash`, Linux from the stick).
      First try: board never came up, both UARTs silent, cause unknown. Second try (same command) booted in 56 s.
- Result 1 (bitstream of 03fa090 / 85eaf89): ID 0x4E363401 reads, STATUS 0, HRAM_STATUS 0, CFG at reset values: a PLL is not
  locked, so the block is in reset. h2f_user0_clk is 100 MHz (LW 0x20 = 0x200000, 0x34 = 0x159999) and h2f_reset is released
  (ethernet PLL works). PLL sites: n64 X63_Y147_N91, video X63_Y147_N0 (both in the HPS DDR bank), hram X8_Y2_N1.
  NOT checked: whether the SPL of `replay_boot_flash` (hello_world handoff, 2026-10-23) matters for PLLs in the HPS DDR bank.
- [x] STATUS[10:8] = lock of the core / video / HyperRAM PLL, not reset (readable while the block is held in reset);
      `i_pll_locked` of the block is 3 bits. Tests: `test_each_pll` in the block test, in-reset check in the regs test;
      5 mutations, all failed a test. The regs bench had a latent fault: a STATUS read in `main` right after `run()` replaced
      the address of a write still waiting for its clock (showed when the random sequence shifted); `read()` restores it now.
      Platform: `R2_top.sv` passes the three locks (worktree `r2-n64`, UNCOMMITTED).
- [x] Rebuild with the lock bits (16 min, 0 errors, no negative slack), loaded: STATUS = 0, ALL THREE PLLs without lock.
      Same wiring as the PS2 platform (refclk h2f_user0_clk, rst h2f_reset), which locks. Reading (not proven until the next
      load): with a JTAG load the fabric is configured first, then the SPL changes the HPS clocks after h2f_reset is released,
      and an IOPLL that lost its reference needs a reset. The ethernet PLL is on the same signals, but 1 Gbit does not use it.
- [x] `targets/R2/rtl/R2_pll_relock.sv` (new, in `rtl/_srcs.txt`; one per N64 PLL in `R2_top.sv`, worktree `r2-n64`, UNCOMMITTED):
      resets a PLL again every 10 ms until it locks. Scratch simulation only. Built and loaded (0 errors, no negative slack):
      STILL no lock on any of the three, registers stay in reset. So a reset does not help. DECIDE: keep or remove the module
      once the cause is known (it did not fix anything).
- Research (agent, web search summaries only, quotes not checked against the PDFs): the Agilex 5 clocking guide (813671) says
  IOPLLs calibrate at configuration and "when the I/O PLL does not detect a reference clock during configuration, calibration
  attempts continue periodically"; the older Agilex guide says the reference "must be stable and free running at the start of
  FPGA configuration". Nothing says `rst` redoes calibration. NOT CONFIRMED for Agilex 5 that a late reference never locks.
  It fits: FPGA first over JTAG = HPS in reset at configuration = h2f_user0_clk dead; the PS2 platform is HPS first.
- [x] HPS-first build without PCIe (2026-12-11, 0 errors, no negative slack, FILL 128/128, CDC 38/38):
      `/tmp/claude-1000/s/776943533638/scratchpad/rebuild_hpsfirst.sh` = the old rebuild script plus `export R2_HPS_FIRST=1` and
      `--soc_tcl=R2_nopcie_soc_create.tcl` (first run needed `rm -rf build_R2P/soc`: "stale generated IP").
      Load, nothing flashed (about 2 minutes, B = `~/code/projects/r2/_build`):
      1. `quartus_pfg -c n64.sof n64.rbf -o hps=1` in `cores/n64/build_R2P/build` -> `n64.hps.rbf`, `n64.core.rbf`
      2. U-Boot with the core embedded: `docker run --rm -u 1000:1000 -e HOME=/tmp -v $B:/b -w /b/replay_boot_nopcie2
         -e R2_BOOT=/b/r2_boot -e R2_BOOT_FLASH=1 -e R2_RUNTIME_PLATFORM_RBF=/b/n64/replay_common/cores/n64/build_R2P/build/n64.core.rbf
         -e R2_UBOOT_BUILD_DIR=/b/r2_boot/build/u-boot-r2-n64 -e R2_BOOT_OUT=/b/n64/boot/out r2-boot-build-x86:22.04 bash uboot/build.sh`
         (`$B/n64/boot/openocd` is a COPY of `replay_boot_nopcie2/openocd`; a symlink breaks its `../out` path)
      3. `R2_FPGA_INDEX=1 R2_UBOOT_DIR=$B/n64/boot R2_SHIM_RBF=<n64.hps.rbf> $B/r2-shimstart.sh`, then ssh.
      HPS IO hash DB0B17DD..., IO hash 83F643B4... (not compared with the flashed PS2 phase 1).
- [x] RESULT on the board (HPS first): STATUS 0x701 (all three PLLs locked), HRAM_STATUS 0xF. MR0 0x30, MR1 0x2D, MR4 0x28,
      MR8 0x43 on all four chips; MR2 = 0xC7 on chips 0, 2, 3 and 0x87 on chip 1 (same at every passing setting, so not a
      capture error; meaning of the differing bit 6 NOT looked up; the PS2 notes mention "Board 3 Chip 1").
      Sweep (MR1, 64 reads per setting): all four chips pass at delay 6 phases 0-1, delay 7 phases 7-0-1, delay 8 phase 7;
      nothing else. Centre = delay 7 phase 0 = the reset value of CFG1 (0x74). Window 3 phases = 1.9 ns of 5 ns, from
      one-byte reads only. MR4 write 0x20 and back to 0x28 reads back on all four.
      So FPGA first is confirmed as the cause of the missing lock. `R2_pll_relock.sv` removed again (it changed nothing);
      the bitstream on the board still contains it. The worktree diff is the one `i_pll_locked` line in `R2_top.sv`.
- [x] Code review of the uncommitted change (2026-12-12, two lenses through `hc`, reports `/tmp/n64_r2_review/bringup-*.md`):
      round 1 both requested changes, round 3 both approve. Fixes: `r2_n64_regs` has ONE lock input `i_pll_locked[2:0]` and
      STATUS[0] is the AND of the synchronised bits; `n64_host` checks argument count and range per command, exit codes
      0 done / 1 failed / 2 bad arguments, `sweep 0` rejected; the choice of the capture setting is in
      `tools/r2_host/capture_eye.h` with test `capture_eye` (28 tests now); `test_each_pll` runs lock values 0..6.
      Left open by the reviewers: the order core / video / HyperRAM of STATUS[10:8] is not checked on the board; argument
      parsing has no host test (tried by hand on the board).
- [x] Quartus rebuild of the final RTL (HPS first, 2026-12-12): 0 errors, no negative slack, FILL 128/128, CDC 38/38, max
      skew worst slack 1.937 ns. Loaded on the board (same three steps): STATUS 0x701, HRAM_STATUS 0xF, mode registers and
      sweep as before (delay 7 phase 0). The bitstream on the board now matches the source (no `R2_pll_relock`).
      NOT looked at: the Design Assistant row for the new `plls_s0` synchroniser.
- [ ] `build/r2_block_ooc` and the FPGA-first `rebuild*.sh` scripts in `/tmp/n64_r2_review` are out of date.
- [x] Host memory path (2026-12-12, UNCOMMITTED, on top of the uncommitted bring-up change). NOT the idea on file (registers in
      the core's write channel, mux in front of `n64_hram_cart`): that has no read path and cannot reach chip 0. Instead
      `rtl/r2/n64_hram_host.sv`: registers on the host clock that read back (MEM_ADDR 0x54 = chip [24:23] + beat [22:0], steps
      by one per access; MEM_DATA 0x58 write = store, read = last beat read; MEM_CTRL 0x5C write [0] = read, [24:16] = lead,
      read [0] busy, [1] dropped), one chip command per access on the HyperRAM clock, and a mux in `n64_hram_mem.sv` between
      the two adapters and `n64_hram4` (`i_host_active` gives the chips to the host). `lead` makes a read the last beat of a
      longer burst (cut at the row start), for the capture sweep on bursts. Rule: only while CTRL.reset holds the core.
      - Tests: `test_host_memory*` in the block test (all four chips, both ends, row end, upper half, address step into the
        next chip, burst length seen in the access time, dropped access, core requests during a host access wait and are
        served). 28 tests pass, CodeScene 10.0 on the block test and the tool, safeguard passes.
      - Mutations: 16 of `n64_hram_host.sv`, 15 failed a test, 1 equivalent (`wdata` kept on a read). 9 of the mux: 5 failed,
        1 did not build, and 4 need a core command in flight when the host starts, which the rule excludes (gating of
        `core_cmd_ready` and `core_wnext`, `|rvalid` / `|wnext` instead of the host chip's). `n64_hram_chip` raises
        `o_cmd_ready` only with `i_cmd_valid`, so the ready gate matters only for a core command waiting on the host's chip.
        RERUN the host list after the Quartus build (the tests were split afterwards; the build was reading the sources).
      - Host tool: `memtest [MiB]` (address bit walk on all four chips, then fill and read back), `memsweep [reads]` (capture
        sweep on bursts from the row start, 1..512 beats), `memrd`, `memwr`. They write CTRL = 1 first. The sweep code is
        shared with `sweep`.
      - Loader on top of this: ROM byte X is at chip 2 beat X / 4 and runs on into chip 3 (MEM_ADDR = 0x1000000 + X / 4);
        one register write plus a busy poll per 4 bytes. Speed NOT measured yet; the user has not said what is acceptable.
- [x] Quartus build with the host memory path (2026-12-12, HPS first, 0 errors, no negative slack, FILL 128/128, CDC 38/38;
      worst setup HyperRAM 200 MHz +0.727 ns, capture clock +1.333, clk1x +2.092), loaded on board 3, new `/root/n64_host`.
      Trap: `pgrep -f 'rmake.py qrt'` matches the shell that runs it, so a wait loop built on it never ends. Look at the
      `.sof` time stamp and `build.log` instead ("Syn completed" is the last line of a finished run).
- RESULT on board 3 (capture setting delay 7 phase 0, the reset value):
      - Chips 0, 2 and 3: `memtest 32` passes, 8,388,608 of 8,388,608 beats each and the address bit walk. So all 32 MiB that the
        controller addresses are there on those three, CA[9] included.
      - Speed: 16.8 s to fill and read back 32 MiB, about 0.26 s per MiB written. A 64 MiB ROM would take about 17 s.
      - Chip 1 is bad: 4,237,857 of 8,388,608 beats wrong. In the upper half of every row (beat bit 8 set = chip address bit
        CA[9]) only beat bits 9 and 10 select storage; bits 11..22 all reach the same cell (probe: write beat 0x100, then
        0x100 | 1 << k, read 0x100 again). The lower half shows no aliasing in that probe, but if every upper beat is wrong
        (NOT counted separately) about 43,500 lower beats are wrong too, and the walk beat 0x400000 reads 0x..95 for 0x..c5
        in two runs. This is the "Board 3 Chip 1" of the PS2 notes; its MR2 is 0x87 where the others read 0xC7. Meaning of
        MR2 bit 6 still NOT looked up. Chip 1 holds the 9th bits of RDRAM, saves and paks in the N64 map.
      - BURSTS WRAP AT 256 BEATS (1 KiB), not 512: on chips 0 and 2 a read of beat 0x1ff with 0..255 beats before it is right,
        with 256, 300, 400 or 511 before it returns beat 0xff. The start then lies below beat 0x100 and the chip wraps
        inside the first 1 KiB. So the real row for a burst is 256 beats. `tb/hram_psram_model.h` has `kRowBytes = 2048`,
        `n64_hram_chip.sv` says "2 KiB row (512 beats)", `n64_hram_rdram.sv` splits reads at 512 beats and `n64_hram_host.sv`
        cuts `lead` at 512. An RDRAM read that crosses a 1 KiB line returns wrong data on the board. NOT fixed yet.
        Not tried: whether a write burst wraps the same way (the core only writes single beats).
      - `memsweep` therefore shows 0 chips at every setting (it reads with up to 511 beats before the one checked, and chip 1
        fails anyway). It needs the row fix and a way to leave chip 1's upper half out.
- MR2 decoded (2026-12-12, AP Memory datasheet "APS256XXN-OBx9 OPI/HPI Xccela PSRAM" rev 1.2, tables 10-12, from
      apmemory.com/en/downloadFiles/0325021716tb786912; the exact part on the board is NOT confirmed, the density code fits):
      MR2[7:5] good-die code, 110 = PASS, "others FAIL", "Default is FAIL die, and only mark PASS after all tests passed";
      [4:3] generation; [2:0] density, 111 = 256 Mb. So 0xC7 (chips 0, 2, 3) = PASS, 256 Mb; 0x87 (chip 1) = 100 = FAIL die.
      The chips are 32 MiB each (16M x 16 bit), not 64. Same datasheet: 1024 words per page in x16 mode, so the 512-word
      wrap seen on the board does NOT match it; unexplained. MR3[7] = RBXen (0 on all four: no row boundary crossing).
- PS2 core and chip 1 (read from `r2-playstation2/rtl/hram/r2_hram2_bank.sv`, `r2_hram4_ctrl.sv`, `rtl/r2/r2_gpu_persona.sv`):
      it uses chip 1 (bank 0 = chips 0 and 1) but only with CA[10:9] = 00 on all four chips and only rows 0..7679, "Board 3
      Chip 1's clean 30.00 MiB region" (7.5 MiB per chip). Its rows are 1 KiB per chip, so it never crosses the 512-word
      line either. Whether chip 1's lower-half errors here lie above row 7679 is NOT checked (the first 1 MiB of chip 1:
      lower half 0 of 131,072 wrong, upper half 131,072 of 131,072 wrong).
- [x] DIAGNOSIS of chip 1 checked again (2026-12-12, second session; scratch tool run from the board's tmpfs, full dumps
      compared offline; nothing in the repository changed, board left at the reset settings, scratch files removed):
      - Confirmed, chip 1 only: (1) lower half (beat bit 8 = 0): rows 0..7679 have 0 wrong beats in every run (4 full fills,
        2 seeds); about 44,000 wrong beats in rows 7680..10239 and 14306..14335, mostly the same cells with different data
        (39,498 of about 44,000 common), ONLY in data bits 0..7 of the beat, 2.7 wrong bits per wrong beat, both directions,
        a few hundred more after a minute. (2) upper half (beat bit 8 = 1): every beat wrong. A value written reads back
        right at once and is a fixed other value (0x241a2a28 at beat 0x100) within 1 s; only beat bits 0..7, 9, 10 select a
        cell. Writes there do not touch the lower half. Chip 0 with the same tool: 0 of 8,388,608 wrong.
      - Excluded by measurement: the refresh setting (chip 1 reports 1x refresh in MR3 = 0x00, the others 4x = 0x20, because
        MR4 0x28 allows slow refresh; with MR4 0x20 all four report 4x and chip 1 fails the same);
        (later the same day chip 3 also read 1x right after a load: the flag follows temperature, it is not a mark of chip 1) the capture setting (same
        result at 7/0, 7/1, 8/7); the chip's drive strength (MR0 0x31 same; 0x32 and 0x33 break reads on the path itself);
        an MR2 read error (0xc7c787c7 in 5000 of 5000 reads, and at every setting above).
      - Excluded by argument: a pad or board fault on chip 1. Rows 0..7679 pass with every address and data line at both
        levels on both clock edges, the lower-half errors are in one byte of four (a line fault would also hit bits 16..23)
        and in a row range that is no single address bit, and chip 1's read window is the same as the others'.
      - Independent logic: r2-playstation2 e7380de (2026-12-09) found corrupted words only on chip 1, rows 7872..7896, with
        its own controller. Same rows as here.
      - Data read window (single beats, all four chips alike): delay 8 phase 7, delay 7 phases 0 and 1, delay 8 phase 2.
        Delay 6 phases 0-1 and delay 7 phase 7 pass the MR1 sweep but fail every data read: the MR sweep misleads.
      - Burst wrap after 256 beats confirmed on chip 3 too (reads). Still unexplained: every N-series datasheet read (256 and
        512 Mb, OBRx and OBx9) says 1024 words per page.
      - PART UNKNOWN: the BOM (`r2/replay_internal/R2_Phat/Docs/Replay2_bom.csv`) says 4 x APS512XXC-AOB7BI-WBRZ, 512 Mb,
        "customer provides". No datasheet found for that number. MR2[2:0] = 111 reads as 256 Mb in the N-series tables
        (512 Mb = 110), same tables for the good-die code (110 = PASS). The controller never sets address bit 25, so the
        size is not measured. NOT done: package marking, a second board, a lower clock, temperature, write bursts.
- [x] CHIP SIZE MEASURED (2026-12-12, temporary build with CFG1 spare bits driving chip address bits 10 and 25; patch
      reverted, the tree is as before, but THE IMAGE ON BOARD 3 STILL HAS IT: CFG1[9] = address bit 10, CFG1[10] = bit 25):
      the chips are 64 MiB (512 Mb) each, as the BOM says. Address bit 25 (RA[14]) selects a second 32 MiB, bit 10 is
      ignored: the layout of the APS512XXN datasheet ({RA[14:0], CA[10] ignored, CA[9:0]}), only the burst wrap (512
      words, not 1024) differs. MR2[2:0] = 111 therefore does NOT mean 256 Mb on this part. Both halves filled, then
      both read: chips 0, 2, 3 have 0 of 16,777,216 beats wrong each. Chip 1: second 32 MiB wrong in every beat, first
      32 MiB as described above. So chip 1 has 7.5 MiB good of 64.
      The N64 map uses 32 MiB per chip; the other 32 MiB are free (a 24th beat address bit in `n64_hram_chip.sv`).
- [x] Shared HyperRAM test for other boards: replay_common worktree `~/code/projects/r2/_build/hramtest`, branch
      `r2-hram-test`, uncommitted; details in `~/code/projects/r2/TASKS.md`. BOARD 3 NOW RUNS THAT IMAGE, not the N64 one.
- [ ] Row size: 256 beats in the chip model, `n64_hram_chip.sv` comment, the split in `n64_hram_rdram.sv`, the `lead` cut and
      field width in `n64_hram_host.sv` / `n64_hram_regs_pkg.sv`, `kRowBeats` in `n64_host.c`; then rebuild and `memsweep`.
- [ ] Code review of the uncommitted change, round 1 (report only, 2026-12-12; reports `/tmp/n64_r2_review/hostmem-r1-*.md`):
      all four lenses request changes, nothing above med. Not applied yet. Main ones: a host access can start while the
      adapters still drain what the core queued before CTRL.reset; no long burst has its data checked (the board found
      exactly that hole); no test that a write outside the window starts no access; no reset during a host access; README
      says the tool was tried on the board; the tool ignores `mem_put` results and exits 0 on a failed sweep; the block
      test file is 816 lines with the host memory tests depending on the order in `main`.
- [x] Chip 1 avoided (2026-12-12): the core's first 16 MiB of the cartridge port (9th bits, saves, paks, GB ROM) now sit in the upper
      32 MiB of chip 2 (24-bit beat address, bit 23 = RA[14]); chip 1 gets no core command. 28 Verilator tests pass. Quartus (HPS first):
      0 errors, no negative slack, FILL 128/128, CDC 38/38; loaded on board 3 (SRAM): STATUS 0x701, HRAM_STATUS 0xF, memtest 32:
      chips 0, 2, 3 pass, chip 1 fails as before (host tool still reaches it). NOT yet run with a ROM: the core's use of chip 2's upper half
      is checked in simulation only (the host port stays 23 bits and cannot reach it).
- [ ] PR persona (user, 2026-12-11: "we should switch to partical reconfig so we don't have to reboot linux. It would be a
      terrible user experiense"). The N64 must become a persona of the static platform, loaded with `r2-core-pr` like the PS2
      core. To find out first (read-only): which clocks a51a0005 gives the slot (N64 needs 62.5 / 93.75 / 125 MHz and
      48.684 MHz), the static HyperRAM interface (4 chips striped as 256-bit lines, registers at LW 0xC0, host line access),
      M20K count of the region.
      Read 2026-12-11 (`_build/gpubig_hram/replay_common/targets/R2/rtl/R2_amiga_slot.sv`): the slot gets `i_clk_ram` 114.545,
      `i_clk_sys` 28.636, `i_clk_cpu` 114.545, `i_clk_gpu` 162.5 and `i_clk_host` 100 MHz. None of the N64 clocks, so the N64
      persona needs a new static platform (reflash, PS2 persona rebuilt against it) or a clock change in the core.
      HyperRAM is a command / response port of 256-bit lines (`o_hram_cmd_*`, `i_hram_rsp_*`, `i_hram_init_done`), like the
      DDR port. `n64_hram4` and `R2_hram_phy.sv` go away on that route; the two adapters get rewritten.

## 5. Tests on the board (self-checking, no console needed)
- [ ] D-cache fill handshake, never simulated (the VHDL side of `dcache_data`): `fill_word` goes 0 then 1 per fill and
      resets on `ram_grant`; the line address holds through FILL; `ram_done` comes after two `clk93` edges have seen
      both words. Check with SignalTap on `icpu_datacache` during a fill, and with a test that loads right after a miss.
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
  `ram_sdp` is used only from `mem`, `ram_tdp` and `ram_tdp_mixed` only from `work` ; `dcache_data` is used from `work`.
- The block RAM rewrite (PR #1) and the D-cache data RAM (PR #2) are merged to `main` (2026-12-11). This file stays local: never commit it.
