// n64_host: bring-up tool for the N64 core on the Replay 2, run from Linux on the HPS.
//
// The block's window is at offset 0x1000 of the lightweight HPS bridge (0x20000000). The register
// maps are in rtl/r2/r2_n64_pkg.sv and rtl/r2/n64_hram_regs_pkg.sv. The capture sweep follows
// r2_hram_cal.c of the r2-playstation2 project, whose registers have the same bit layout.
//
// The commands, in the order of the sections below:
//   registers and HyperRAM set-up   status, peek, poke, mr, mrw, reinit, set, probe, sweep
//   host memory access              memtest, memsweep, memrd, memlook, memwr, memfill
//   where the CPU is                pc, dbg, tracemode, trace
//   loading a game                  pif, load, run
//   video                           vstatus, shot, live: the platform's capture stage and scanout, not the block
//
// Two kinds of read go through the capture path: a mode register read (one byte per chip, `sweep`)
// and a data read through MEM_ADDR / MEM_DATA / MEM_CTRL (`memsweep`, `memtest`). A capture setting
// can pass the first and still fail on data bursts. The memory commands overwrite what the chips
// hold and put the core in reset first, since the host may only use the memory then.
//
// Build: tools/r2_host/build.sh (static aarch64 binary in build/r2_host/).
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "capture_eye.h"
#include "rom_format.h"

#define WINDOW_BASE 0x20001000u
#define WINDOW_SIZE 0x1000u

// The block's registers, by offset. The layouts are those of rtl/r2/r2_n64_pkg.sv and, for 0x40 to 0x5F,
// rtl/r2/n64_hram_regs_pkg.sv; tb/check_r2_sources.py compares the offsets with the packages.
#define R_ID     0x00u
#define ID_VALUE 0x4E363401u

// [0] all PLLs locked [1] write in flight [2] a write was dropped (sticky) [3] memory quiet [7:4] rumble
// [10:8] lock of the core, video and HyperRAM PLL
#define R_STATUS          0x04u
#define STATUS_WRITE_BUSY (1u << 1)
#define STATUS_MEM_QUIET  (1u << 3)  // the core's reset sequencer has finished and SDRamMux is idle

#define R_CTRL     0x08u  // ctrl_t
#define CTRL_RESET (1u << 0)

#define R_SYS 0x0Cu  // sys_t: what the loader knows about the game

#define R_PIF_ADDR      0x20u  // [10:9] image (NTSC, PAL, MPAL), [8:0] next word to write
#define PIF_IMAGE_SHIFT 9
#define R_PIF_DATA      0x24u  // write: store this word at PIF_ADDR, which then points at the next one

// The DBG registers are read without a handshake: bits of two values can mix, so sample them.
#define R_DBG_PC 0x28u  // the CPU's program counter

// [4:0] reset sequencer state [5] it holds the CPU [8] RDRAM port busy [9] write [10] read [11] data
// [31:16] cycles the RDRAM port was busy since reset
#define R_DBG_SS 0x2Cu

// The same offset when written: [9:0] entry that DBG_TRACE returns, oldest first, [12:10] mode, [13] stop.
// Mode: [0] jumps only [1] skip a value among the last four recorded [2] keep the last entries, not the first.
#define R_TRACE_CTL      0x2Cu
#define TRACE_MODE_SHIFT 10
#define TRACE_STOP       (1u << 13)

#define R_DBG_TRACE 0x30u  // the selected PC trace entry; all ones past the last one
#define TRACE_END   0xFFFFFFFFu

// Chip 0 as the core sees it: [15:0] commands done [19:16] transmit state [20] valid [21] ready [22] wnext
// [23] the host has the chips; the RDRAM adapter: [25:24] state [26] command fifo empty [27] waiting for
// write data [28] command fifo overflowed
#define R_DBG_MEM 0x34u

#define R_DBG_REQ 0x38u  // [15:0] writes the reset sequencer sent again, [31:16] RDRAM answers it got

// DDR3Mux: [15:7] request waiting per master [6:4] state [3:0] a write fifo holds something.
// SDRamMux: [31:29] state [28:16] writes sent again
#define R_DBG_MUX 0x3Cu

#define R_HRAM_STATUS       0x40u  // [3:0] set-up done per chip [4] read data lost [5] mode register access in flight
#define HRAM_STATUS_MR_BUSY (1u << 5)

#define R_HRAM_CFG0 0x44u  // [7:0] MR0, [15:8] MR4, [23:16] MR8, [27:24] read latency, [31:28] write latency

// [3:0] tCPH, [8:4] capture delay, [13:11] capture phase: [12:11] capture clock tap, [13] half clock later
#define R_HRAM_CFG1      0x48u
#define CFG1_DELAY_SHIFT 4
#define CFG1_DELAY_MASK  0x1Fu
#define CFG1_PHASE_SHIFT 11
#define CFG1_PHASE_MASK  0x7u

// Every bit written as 1 starts something. [16] mode register access [17] it is a write [21:18] number
// [29:22] value
#define R_HRAM_CMD          0x4Cu
#define CMD_REINIT          (1u << 0)
#define CMD_RESYNC          (1u << 1)
#define CMD_MR_ACCESS       (1u << 16)
#define CMD_MR_WRITE        (1u << 17)
#define CMD_MR_NUMBER_SHIFT 18
#define CMD_MR_VALUE_SHIFT  22

#define R_HRAM_MR 0x50u  // last mode register read, chip 0 in [7:0]

#define R_MEM_ADDR          0x54u  // [24:23] chip, [22:0] beat (4 bytes); one further after every access
#define MEM_ADDR_CHIP_SHIFT 23
#define R_MEM_DATA          0x58u  // write: store this beat at MEM_ADDR; read: the beat last read

// write: [0] read the beat at MEM_ADDR, [24:16] beats before it in the burst. read: [0] busy [1] dropped
#define R_MEM_CTRL     0x5Cu
#define MEM_READ       (1u << 0)
#define MEM_LEAD_SHIFT 16
#define MEM_BUSY       (1u << 0)
#define MEM_DROPPED    (1u << 1)

#define R_ROM_SIZE 0x60u  // bytes of the cartridge image; the core answers reads past it as an empty bus does

// The platform's video capture stage (R2_Amiga_Cap), at offset 0x300 of the window; the block never sees these.
#define R_CAP_ID     0x300u  // 0x43415002
#define R_CAP_CFG    0x304u  // [0] store every 2nd pixel [1] store every 2nd line [2] live: scanout shows every frame
#define R_CAP_CTRL   0x308u  // [0] arm [1] force (arm although busy)
#define R_CAP_STATUS 0x30Cu  // [0] done [1] busy [2] truncated (RAM full)
#define R_CAP_SIZE   0x310u  // [15:0] width, [31:16] lines
#define R_CAP_COUNT  0x314u  // stored pixels
#define R_CAP_PTR    0x318u  // read pointer
#define R_CAP_DATA   0x31Cu  // {8'h0, R, G, B} at the pointer; every read advances it
#define R_CAP_FRAMES 0x320u  // vertical syncs seen since reset
#define R_CAP_MEAS   0x324u  // [11:0] de pixels in the last line, [27:16] lines with de in the last frame

#define CAP_ID_VALUE  0x43415002u
#define CAP_CFG_LIVE  (1u << 2)
#define CAP_ARM_FORCE 3u
#define CAP_DONE      (1u << 0)
#define CAP_TRUNCATED (1u << 2)

// The display scanout in the platform's own registers (page 0x20000000 of the bridge)
#define LW_BASE        0x20000000u
#define LW_SCANOUT     0x38u  // [0] enable, [1] reset
#define LW_SCANOUT_FB  0x3Cu  // frame base address
#define LW_SCANOUT_STS 0x40u
#define FB0_BASE       0xF0000000u

#define COUNT_OF(a) (sizeof(a) / sizeof((a)[0]))

enum { kPhases = kEyePhases, kDelays = kEyeDelays, kChips = 4 };
// A chip wraps a burst at the end of a page.
enum { kChipBeats = 1 << 23, kPageBeats = 256, kBeatsPerMiB = 1 << 18 };

// MR1[4:0] of an APMemory chip
#define VENDOR_APMEMORY 0x0Du

static volatile uint32_t *g_regs;
static int g_pr_mode;

static uint32_t rd(uint32_t off) { return g_regs[off >> 2]; }
static void wr(uint32_t off, uint32_t v) { g_regs[off >> 2] = v; }

static double seconds_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

static double milliseconds_now(void) { return seconds_now() * 1e3; }

enum { kAccessTimeoutMs = 100 };

// Polls a register until its bits in `mask` read `want`; -1 when they do not within timeout_ms.
static int wait_for(uint32_t off, uint32_t mask, uint32_t want, double timeout_ms) {
    if ((rd(off) & mask) == want) return 0;
    const double end = milliseconds_now() + timeout_ms;
    while (milliseconds_now() < end)
        if ((rd(off) & mask) == want) return 0;
    return -1;
}

// Waits for a busy bit to clear and says so when it does not: `what` names the access.
static int wait_idle(uint32_t off, uint32_t busy, const char *what) {
    if (wait_for(off, busy, 0, kAccessTimeoutMs) == 0) return 0;
    printf("%s did not finish\n", what);
    return -1;
}

// The commands get the numbers after the command name: `count` of them in `args`, each inside the range the
// command table gives it. They return kDone or kFailed; these are also the exit codes.
enum { kDone = 0, kFailed = 1, kBadArguments = 2 };
typedef int command_fn(int count, const uint32_t *args);

// ---- registers and HyperRAM set-up ----

static int check_reg_offset(uint32_t off) {
    const uint32_t max_off = g_pr_mode ? (WINDOW_SIZE - 0x800u - 4u) : (WINDOW_SIZE - 4u);
    if (off > max_off) {
        fprintf(stderr, "offset 0x%x out of range (max 0x%x in %s mode)\n",
                off, max_off, g_pr_mode ? "PR" : "standalone");
        return -1;
    }
    return 0;
}

static int cmd_peek(int count, const uint32_t *args) {
    (void)count;
    const uint32_t off = args[0] & ~3u;
    if (check_reg_offset(off) != 0) return kBadArguments;
    printf("0x%03x = 0x%08x\n", off, rd(off));
    return kDone;
}

static int cmd_poke(int count, const uint32_t *args) {
    (void)count;
    const uint32_t off = args[0] & ~3u;
    if (check_reg_offset(off) != 0) return kBadArguments;
    wr(off, args[1]);
    return kDone;
}

static int wait_mr_done(void) { return wait_idle(R_HRAM_STATUS, HRAM_STATUS_MR_BUSY, "a mode register access"); }

static uint32_t cfg1_delay(uint32_t cfg1) { return (cfg1 >> CFG1_DELAY_SHIFT) & CFG1_DELAY_MASK; }
static uint32_t cfg1_phase(uint32_t cfg1) { return (cfg1 >> CFG1_PHASE_SHIFT) & CFG1_PHASE_MASK; }

static void set_capture(uint32_t dly, uint32_t phase) {
    uint32_t cfg1 = rd(R_HRAM_CFG1);
    cfg1 &= ~((CFG1_DELAY_MASK << CFG1_DELAY_SHIFT) | (CFG1_PHASE_MASK << CFG1_PHASE_SHIFT));
    cfg1 |= ((dly & CFG1_DELAY_MASK) << CFG1_DELAY_SHIFT) | ((phase & CFG1_PHASE_MASK) << CFG1_PHASE_SHIFT);
    wr(R_HRAM_CFG1, cfg1);
    usleep(5);
    wr(R_HRAM_CMD, CMD_RESYNC);
    usleep(10);
}

// Sets the capture setting that a CFG1 value read earlier holds.
static void restore_capture(uint32_t cfg1) { set_capture(cfg1_delay(cfg1), cfg1_phase(cfg1)); }

static int cmd_set(int count, const uint32_t *args) {
    (void)count;
    set_capture(args[0], args[1]);
    return kDone;
}

// Returns 0 and the four bytes in *out, or -1 when the access does not finish.
static int read_mr(uint32_t number, uint32_t *out) {
    wr(R_HRAM_CMD, CMD_MR_ACCESS | ((number & 0xFu) << CMD_MR_NUMBER_SHIFT));
    if (wait_mr_done() != 0) return -1;
    *out = rd(R_HRAM_MR);
    return 0;
}

static int write_mr(uint32_t number, uint32_t value) {
    wr(R_HRAM_CMD, CMD_MR_ACCESS | CMD_MR_WRITE | ((number & 0xFu) << CMD_MR_NUMBER_SHIFT) | ((value & 0xFFu) << CMD_MR_VALUE_SHIFT));
    return wait_mr_done();
}

// Returns 0, or -1 when the access does not finish.
static int print_mr(uint32_t number) {
    uint32_t v;
    if (read_mr(number, &v) != 0) return -1;
    printf("MR%u (chip 3..0) = 0x%08x\n", number, v);
    return 0;
}

static int cmd_mr(int count, const uint32_t *args) {
    (void)count;
    return print_mr(args[0]) == 0 ? kDone : kFailed;
}

static int cmd_mrw(int count, const uint32_t *args) {
    (void)count;
    return write_mr(args[0], args[1]) == 0 ? kDone : kFailed;
}

static int cmd_reinit(int count, const uint32_t *args) {
    (void)count, (void)args;
    wr(R_HRAM_CMD, CMD_REINIT);
    usleep(100000);
    printf("HRAM_STATUS = 0x%08x\n", rd(R_HRAM_STATUS));
    return kDone;
}

// One bit per chip whose MR1 shows the vendor code.
static unsigned chips_answering(void) {
    uint32_t mr1;
    unsigned mask = 0;
    if (read_mr(1, &mr1) != 0) return 0;
    for (int c = 0; c < kChips; ++c) {
        if (((mr1 >> (c * 8)) & 0x1Fu) == VENDOR_APMEMORY) mask |= 1u << c;
    }
    return mask;
}

static int cmd_status(int count, const uint32_t *args) {
    (void)count, (void)args;
    uint32_t st = rd(R_STATUS);
    printf("ID          = 0x%08x\n", rd(R_ID));
    printf("STATUS      = 0x%08x (pll_locked=%u: core=%u video=%u hram=%u mem_quiet=%u)\n", st, st & 1u, (st >> 8) & 1u,
           (st >> 9) & 1u, (st >> 10) & 1u, (st & STATUS_MEM_QUIET) != 0u);
    if (g_pr_mode) {
        printf("PR mode: HyperRAM is owned by the static platform (use r2_hram_cal for HyperRAM telemetry).\n");
        return kDone;
    }
    uint32_t hs = rd(R_HRAM_STATUS);
    uint32_t c0 = rd(R_HRAM_CFG0);
    uint32_t c1 = rd(R_HRAM_CFG1);
    printf("HRAM_STATUS = 0x%08x (ready=0x%x overflow=%u mr_busy=%u)\n", hs, hs & 0xFu, (hs >> 4) & 1u,
           (hs >> 5) & 1u);
    printf("HRAM_CFG0   = 0x%08x (MR0=0x%02x MR4=0x%02x MR8=0x%02x rlat=%u wlat=%u)\n", c0, c0 & 0xFFu,
           (c0 >> 8) & 0xFFu, (c0 >> 16) & 0xFFu, (c0 >> 24) & 0xFu, (c0 >> 28) & 0xFu);
    printf("HRAM_CFG1   = 0x%08x (tcph=%u cap_dly=%u phase=%u)\n", c1, c1 & 0xFu, cfg1_delay(c1), cfg1_phase(c1));
    static const uint32_t numbers[] = {0, 1, 2, 4, 8};
    int failed = 0;
    for (unsigned i = 0; i < COUNT_OF(numbers); ++i) failed |= print_mr(numbers[i]);
    printf("MR1 [4:0] is 0x0d on an APMemory chip.\n");
    return failed ? kFailed : kDone;
}

// Raw MR1 at every capture setting.
static int cmd_probe(int count, const uint32_t *args) {
    (void)count, (void)args;
    uint32_t saved = rd(R_HRAM_CFG1);
    printf("MR1 (chip 3..0) per capture delay (rows) and phase 0..7 (columns):\n");
    for (uint32_t d = 0; d < kDelays; ++d) {
        printf("dly=%2u:", d);
        for (uint32_t p = 0; p < kPhases; ++p) {
            uint32_t v;
            set_capture(d, p);
            if (read_mr(1, &v) != 0) {
                restore_capture(saved);
                return kFailed;
            }
            printf(" %08x", v);
        }
        putchar('\n');
    }
    restore_capture(saved);
    return kDone;
}

// The chips whose MR1 shows the vendor code in every one of `repeats` reads, a bit per chip.
static unsigned chips_passing_mr(uint32_t repeats) {
    unsigned mask = 0xFu;
    for (uint32_t i = 0; i < repeats && mask != 0u; ++i) mask &= chips_answering();
    return mask;
}

// Tries every capture setting with `chips_passing` (a bit per chip that passed `repeats` reads),
// prints the grid and sets the middle of the widest run of settings that pass on all four chips.
// The character is the number of chips that passed ('#' for all four).
static int sweep_capture(const char *what, unsigned (*chips_passing)(uint32_t repeats), uint32_t repeats) {
    static unsigned char pass[kDelays * kPhases];
    uint32_t saved = rd(R_HRAM_CFG1);
    printf("Chips with %s, %u reads per setting (# = all four):\n", what, repeats);
    printf("        p0 p1 p2 p3 p4 p5 p6 p7\n");
    for (uint32_t d = 0; d < kDelays; ++d) {
        printf("dly=%2u:", d);
        for (uint32_t p = 0; p < kPhases; ++p) {
            set_capture(d, p);
            unsigned mask = chips_passing(repeats);
            pass[d * kPhases + p] = (mask == 0xFu);
            printf("  %c", mask == 0xFu ? '#' : (char)('0' + __builtin_popcount(mask)));
        }
        putchar('\n');
    }
    int len = 0;
    int slot = eye_best_slot(pass, &len);
    if (slot < 0) {
        printf("No setting where all four chips pass. Left at the setting from before.\n");
        restore_capture(saved);
        return kFailed;
    }
    set_capture((uint32_t)(slot / kPhases), (uint32_t)(slot % kPhases));
    printf("Set cap_dly=%d phase=%d, the middle of %d passing phases at that delay (%d ps).\n", slot / kPhases,
           slot % kPhases, len, len * 625);
    return kDone;
}

// Each setting is tried `repeats` times (16 when not given).
static int cmd_sweep(int count, const uint32_t *args) {
    return sweep_capture("the vendor code in MR1", chips_passing_mr, count > 0 ? args[0] : 16);
}

// ---- host memory access ----

// Writes to the core's registers cross to its clock one at a time: wait until the last one is done.
static int wait_write_done(void) { return wait_idle(R_STATUS, STATUS_WRITE_BUSY, "a register write"); }

static int write_core_reg(uint32_t off, uint32_t value) {
    if (wait_write_done() != 0) return -1;
    wr(off, value);
    return wait_write_done();
}

enum { kQuietReads = 3, kQuietTimeoutMs = 20000 };

// The host may use the memory only while the core is held in reset and has finished clearing the memory:
// the reset sequencer and the cartridge mux use it for that, and a host access takes the chips away from
// them. STATUS shows when both are done; it has to stay so for a few reads, since the sequencer starts a
// moment after the reset.
static int hold_core_in_reset(void) {
    if (write_core_reg(R_CTRL, CTRL_RESET) != 0) return -1;
    const double end = milliseconds_now() + kQuietTimeoutMs;
    for (int quiet = 0; quiet < kQuietReads;) {
        usleep(1000);
        if (wait_for(R_STATUS, STATUS_MEM_QUIET, STATUS_MEM_QUIET, 0) == 0) {
            ++quiet;
            continue;
        }
        quiet = 0;
        if (wait_for(R_STATUS, STATUS_MEM_QUIET, STATUS_MEM_QUIET, end - milliseconds_now()) != 0) {
            printf("the core's memory did not go quiet within %d s of the reset (STATUS bit 3, see dbg).\n"
                   "An FPGA image without that bit never shows it: this tool needs one that has it.\n",
                   kQuietTimeoutMs / 1000);
            return -1;
        }
    }
    return 0;
}

static void mem_seek(uint32_t chip, uint32_t beat) { wr(R_MEM_ADDR, (chip << MEM_ADDR_CHIP_SHIFT) | beat); }

static int mem_wait(void) { return wait_idle(R_MEM_CTRL, MEM_BUSY, "a memory access"); }

// Stores a beat at MEM_ADDR, which then points at the next one.
static int mem_put(uint32_t value) {
    wr(R_MEM_DATA, value);
    return mem_wait();
}

// Reads the beat at MEM_ADDR as the last one of a burst with `lead` beats before it.
static int mem_get(uint32_t lead, uint32_t *out) {
    wr(R_MEM_CTRL, MEM_READ | (lead << MEM_LEAD_SHIFT));
    if (mem_wait() != 0) return -1;
    *out = rd(R_MEM_DATA);
    return 0;
}

// A different value for every beat of every chip.
static uint32_t pattern(uint32_t chip, uint32_t beat) {
    uint32_t x = ((chip << MEM_ADDR_CHIP_SHIFT) | beat) * 0x9E3779B9u + 0x7F4A7C15u;
    x ^= x >> 15;
    x *= 0x85EBCA6Bu;
    x ^= x >> 13;
    return x;
}

// Stores the pattern in `beats` beats of a chip, from beat `first` on.
static int put_pattern(uint32_t chip, uint32_t first, uint32_t beats) {
    mem_seek(chip, first);
    for (uint32_t b = 0; b < beats; ++b)
        if (mem_put(pattern(chip, first + b)) != 0) return -1;
    return 0;
}

enum { kMismatchesShown = 8 };

// Reads the beat at MEM_ADDR and compares: 0 when it is right, 1 when it is wrong, -1 when the access did
// not finish. A wrong beat is printed while `errors_before` is under kMismatchesShown.
static int check_beat(uint32_t chip, uint32_t beat, uint32_t lead, uint32_t errors_before) {
    uint32_t got;
    if (mem_get(lead, &got) != 0) return -1;
    if (got == pattern(chip, beat)) return 0;
    if (errors_before < kMismatchesShown)
        printf("  chip %u beat 0x%06x: read 0x%08x, wrote 0x%08x\n", chip, beat, got, pattern(chip, beat));
    return 1;
}

// Checks `beats` beats of a chip from beat `first` on. Returns the number of wrong beats, or -1 when an
// access did not finish.
static int check_pattern(uint32_t chip, uint32_t first, uint32_t beats) {
    int errors = 0;
    mem_seek(chip, first);
    for (uint32_t b = 0; b < beats; ++b) {
        const int wrong = check_beat(chip, first + b, 0, (uint32_t)errors);
        if (wrong < 0) return -1;
        errors += wrong;
    }
    return errors;
}

// Beat 0, every beat with one address bit set and the last beat of a chip.
enum { kWalkBeats = 25 };
static uint32_t walk_beat(uint32_t i) { return i == 0 ? 0u : (i == kWalkBeats - 1 ? kChipBeats - 1u : 1u << (i - 1)); }

static int put_walk_beats(void) {
    for (uint32_t n = 0; n < kChips * kWalkBeats; ++n)
        if (put_pattern(n / kWalkBeats, walk_beat(n % kWalkBeats), 1) != 0) return -1;
    return 0;
}

// Writes the walk beats of all chips, then reads them: an address bit that is stuck or that two
// places share shows as a wrong value. Returns the number of wrong beats, or -1 when an access did not finish.
static int test_address_bits(void) {
    int errors = 0;
    if (put_walk_beats() != 0) return -1;
    for (uint32_t n = 0; n < kChips * kWalkBeats && errors >= 0; ++n) {
        const int wrong = check_pattern(n / kWalkBeats, walk_beat(n % kWalkBeats), 1);
        errors = wrong < 0 ? -1 : errors + wrong;
    }
    return errors;
}

// Fills the first `beats` beats of a chip, then reads them back. Returns the number of wrong beats, or -1
// when an access did not finish.
static int test_chip(uint32_t chip, uint32_t beats) {
    const double start = seconds_now();
    if (put_pattern(chip, 0, beats) != 0) return -1;
    const int errors = check_pattern(chip, 0, beats);
    if (errors >= 0) printf("chip %u: %d of %u beats wrong (%.1f s)\n", chip, errors, beats, seconds_now() - start);
    return errors;
}

// test_chip on all four chips. Returns the number of wrong beats, or -1 when an access did not finish.
static int test_chips(uint32_t beats) {
    int errors = 0;
    for (uint32_t c = 0; c < kChips && beats != 0u && errors >= 0; ++c) {
        const int wrong = test_chip(c, beats);
        errors = wrong < 0 ? -1 : errors + wrong;
    }
    return errors;
}

// Address bits of all four chips, then the first `MiB` MiB of each (32 when not given, 0 for the
// address bits alone).
static int cmd_memtest(int count, const uint32_t *args) {
    const uint32_t beats = (count > 0 ? args[0] : 32u) * kBeatsPerMiB;
    if (hold_core_in_reset() != 0) return kFailed;
    const int walk_errors = test_address_bits();
    if (walk_errors < 0) return kFailed;
    printf("address bits: %d of %d beats wrong\n", walk_errors, kWalkBeats * kChips);
    const int data_errors = test_chips(beats);
    if (data_errors < 0) return kFailed;
    if (rd(R_MEM_CTRL) & MEM_DROPPED) {
        printf("MEM_CTRL shows a dropped access: the test did not do what it reports\n");
        return kFailed;
    }
    const int pass = walk_errors + data_errors == 0;
    printf(pass ? "PASS\n" : "FAIL\n");
    return pass ? kDone : kFailed;
}

// The chips whose first page reads right in `repeats` reads, each the end of a burst from the page
// start, of a different length every time. cmd_memsweep has written the page.
static unsigned chips_passing_data(uint32_t repeats) {
    unsigned mask = 0;
    for (uint32_t c = 0; c < kChips; ++c) {
        int wrong = 0;
        for (uint32_t i = 0; i < repeats && wrong == 0; ++i) {
            const uint32_t beat = (i * 61u + 7u) % kPageBeats;
            mem_seek(c, beat);
            wrong = check_beat(c, beat, beat, kMismatchesShown);
        }
        if (wrong == 0) mask |= 1u << c;
    }
    return mask;
}

// The capture sweep on data bursts: `repeats` reads per chip and setting (16 when not given).
static int cmd_memsweep(int count, const uint32_t *args) {
    if (hold_core_in_reset() != 0) return kFailed;
    for (uint32_t c = 0; c < kChips; ++c)
        if (put_pattern(c, 0, kPageBeats) != 0) return kFailed;
    return sweep_capture("the first page read right in bursts", chips_passing_data, count > 0 ? args[0] : 16);
}

// Prints beats of chip args[0] from beat args[1] on: args[2] of them, or 1 when that is not given.
static int print_beats(int count, const uint32_t *args) {
    const uint32_t beats = count > 2 ? args[2] : 1;
    mem_seek(args[0], args[1]);
    for (uint32_t i = 0; i < beats; ++i) {
        uint32_t v;
        if (mem_get(0, &v) != 0) return kFailed;
        printf("chip %u beat 0x%06x = 0x%08x\n", args[0], args[1] + i, v);
    }
    return kDone;
}

static int cmd_memrd(int count, const uint32_t *args) {
    if (hold_core_in_reset() != 0) return kFailed;
    return print_beats(count, args);
}

// memlook <chip> <beat> [count]: memrd without the reset, which clears RDRAM. Only while the running core
// leaves the memory alone (a program in a loop that touches neither RDRAM nor the cartridge).
static int cmd_memlook(int count, const uint32_t *args) { return print_beats(count, args); }

// memfill <chip> <MiB> [value]: the first MiB MiB of a chip set to one value (0 when not given).
static int cmd_memfill(int count, const uint32_t *args) {
    const uint32_t value = count > 2 ? args[2] : 0u, beats = args[1] * kBeatsPerMiB;
    if (hold_core_in_reset() != 0) return kFailed;
    mem_seek(args[0], 0);
    for (uint32_t b = 0; b < beats; ++b)
        if (mem_put(value) != 0) return kFailed;
    printf("chip %u: %u MiB set to 0x%08x\n", args[0], args[1], value);
    return kDone;
}

static int cmd_memwr(int count, const uint32_t *args) {
    (void)count;
    if (hold_core_in_reset() != 0) return kFailed;
    mem_seek(args[0], args[1]);
    return mem_put(args[2]) == 0 ? kDone : kFailed;
}

// ---- where the CPU is ----

enum { kPcMaxSamples = 100000, kPcShown = 12 };

static int compare_u32(const void *a, const void *b) {
    const uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

struct pc_top {
    uint32_t value[kPcShown], hits[kPcShown];
};

// Keeps the `kPcShown` most frequent values, best first.
static void pc_top_add(struct pc_top *top, uint32_t value, uint32_t hits) {
    uint32_t slot = kPcShown;
    while (slot > 0 && hits > top->hits[slot - 1]) --slot;
    if (slot == kPcShown) return;
    memmove(&top->value[slot + 1], &top->value[slot], (kPcShown - 1 - slot) * sizeof top->value[0]);
    memmove(&top->hits[slot + 1], &top->hits[slot], (kPcShown - 1 - slot) * sizeof top->hits[0]);
    top->value[slot] = value;
    top->hits[slot] = hits;
}

static uint32_t run_length(const uint32_t *sorted, uint32_t at, uint32_t count) {
    uint32_t run = 1;
    while (at + run < count && sorted[at + run] == sorted[at]) ++run;
    return run;
}

// pc [samples]: the values the program counter takes, most frequent first. A CPU in a wait loop shows a few
// addresses, one that never started shows 0xbfc00000 or nothing, one running wild shows many.
static int cmd_pc(int count, const uint32_t *args) {
    const uint32_t samples = count > 0 ? args[0] : 2000u;
    uint32_t *pc = malloc(sizeof(uint32_t) * samples);
    if (pc == NULL) return kFailed;
    for (uint32_t i = 0; i < samples; ++i) pc[i] = rd(R_DBG_PC);
    qsort(pc, samples, sizeof pc[0], compare_u32);
    struct pc_top top = {{0}, {0}};
    uint32_t distinct = 0;
    for (uint32_t i = 0, run; i < samples; i += run) {
        run = run_length(pc, i, samples);
        pc_top_add(&top, pc[i], run);
        distinct++;
    }
    printf("%u samples, %u distinct values\n", samples, distinct);
    for (uint32_t k = 0; k < kPcShown && top.hits[k] != 0u; ++k) printf("  0x%08x  %u\n", top.value[k], top.hits[k]);
    free(pc);
    return kDone;
}

// The state names that dbg prints, in the order of the RTL's enums: tstate of rtl/savestates.vhd, tstate of
// rtl/SDRamMux.vhd and tx_state_t of rtl/r2/n64_hram_chip.sv. tb/check_r2_sources.py compares them.
static const char *const kSequencerNames[] = {"IDLE", "ROMCOPY_REQUEST", "ROMCOPY_READ", "SOFTRESET_START", "WAITPAUSE", "WAITIDLE",
                                              "SAVE_WAITSETTLE", "SAVESIZEAMOUNT", "LOAD_WAITSETTLE", "LOAD_HEADERAMOUNTCHECK",
                                              "LOADMEMORY_NEXT", "LOADMEMORY_READ", "LOADMEMORY_WRITE_RDRAM", "LOADMEMORY_WRITE_NEXT",
                                              "RESETTING", "INITRAMSIZE1", "INITRAMSIZE2"};
static const char *const kSdramMuxNames[] = {"IDLE", "WAITREAD", "WAITWRITE", "WAITFIFOWRITE", "RESETBIT9", "WAITWRITERESET", "ROMCOPY"};
static const char *const kChipStateNames[] = {"IDLE", "RESET", "CA0", "CA1", "CA2", "MR_WR", "WLAT", "WRITE", "RLAT", "READ", "RD_TAIL", "DESEL", "GAP"};

#define NAME_OF(names, i) ((i) < COUNT_OF(names) ? (names)[i] : "?")

// dbg [samples]: the sequencer and RDRAM port registers, a few reads in a row.
static int cmd_dbg(int count, const uint32_t *args) {
    const uint32_t samples = count > 0 ? args[0] : 3u;
    for (uint32_t i = 0; i < samples; ++i) {
        const uint32_t ss = rd(R_DBG_SS), mem = rd(R_DBG_MEM), seq = ss & 0x1Fu, tx = (mem >> 16) & 0xFu;
        printf("PC 0x%08x  sequencer %s%s  RDRAM port busy %u we %u rd %u\n", rd(R_DBG_PC), NAME_OF(kSequencerNames, seq),
               (ss >> 5) & 1u ? " (CPU held)" : "", (ss >> 8) & 1u, (ss >> 9) & 1u, (ss >> 10) & 1u);
        printf("   RDRAM port: busy for %u cycles since reset; adapter fifo overflow %u\n", ss >> 16, (mem >> 28) & 1u);
        if (g_pr_mode) {
            printf("   PR memory faults: rdram_rsp=%u hram_wrsp=%u cart_ddr=%u ddr_wrsp=%u\n",
                   mem & 1u, (mem >> 1) & 1u, (mem >> 2) & 1u, (mem >> 3) & 1u);
        } else {
            printf("   chip 0: %u commands done, state %s, core command valid %u ready %u wnext %u, host has the chips %u\n", mem & 0xFFFFu,
                   NAME_OF(kChipStateNames, tx), (mem >> 20) & 1u, (mem >> 21) & 1u, (mem >> 22) & 1u, (mem >> 23) & 1u);
        }
        const uint32_t req = rd(R_DBG_REQ), mux = rd(R_DBG_MUX);
        const uint32_t sdr = mux >> 16, sdr_state = sdr >> 13;
        printf("   reset sequencer: %u writes sent again, %u answers; mux: waiting 0x%03x state %u fifos 0x%x; adapter 0x%x\n", req & 0xFFFFu, req >> 16,
               (mux >> 7) & 0x1FFu, (mux >> 4) & 7u, mux & 0xFu, (mem >> 24) & 0xFu);
        printf("   SDRamMux: %s, %u writes sent again\n", NAME_OF(kSdramMuxNames, sdr_state), sdr & 0x1FFFu);
        usleep(100000);
    }
    return kDone;
}

enum { kTraceEntries = 1024, kTraceModes = 8, kTraceReadTries = 100 };

// tracemode <mode>: how the PC trace records, from the next reset on. Bit 0: jumps only. Bit 1: skip a value that
// is among the last four recorded (a loop takes a few entries). Bit 2: keep the last 1024 entries, not the first.
// Give it while the core is in reset (before `run`); it also starts the recording again after a `trace`.
static int cmd_tracemode(int count, const uint32_t *args) {
    (void)count;
    return write_core_reg(R_TRACE_CTL, args[0] << TRACE_MODE_SHIFT) == 0 ? kDone : kFailed;
}

// One trace entry. The value crosses from the CPU's clock without a handshake: read until two reads agree.
static int trace_entry(uint32_t control, uint32_t *value) {
    if (write_core_reg(R_TRACE_CTL, control) != 0) return -1;
    for (int i = 0; i < kTraceReadTries; ++i) {
        *value = rd(R_DBG_TRACE);
        if (rd(R_DBG_TRACE) == *value && rd(R_DBG_TRACE) == *value) return 0;
    }
    return -1;
}

// trace <mode> [entries]: stops the recording and prints the trace, oldest entry first. <mode> is the one given
// to tracemode. The recording stays stopped until the next tracemode.
static int cmd_trace(int count, const uint32_t *args) {
    const uint32_t entries = count > 1 ? args[1] : kTraceEntries, control = TRACE_STOP | (args[0] << TRACE_MODE_SHIFT);
    uint32_t shown = 0, pc = 0;
    for (; shown < entries; ++shown) {
        if (trace_entry(control | shown, &pc) != 0) return kFailed;
        if (pc == TRACE_END) break;
        printf("%4u  0x%08x\n", shown, pc);
    }
    if (shown == 0) printf("the trace is empty: give tracemode before run\n");
    return kDone;
}

// ---- loading a game ----

enum { kRomMaxBytes = 2 * (32 << 20), kRomFirstChip = 2, kPifImageBytes = 2048, kPifWords = kPifImageBytes / 4 };

static const char *g_file;  // the file argument of a command that takes one

// The file's bytes, in a buffer of `size` rounded up to a multiple of 4 and zero filled; NULL when it is
// missing, empty or over `max` bytes.
static uint8_t *read_file(size_t max, size_t *size) {
    FILE *f = fopen(g_file, "rb");
    if (f == NULL) {
        perror(g_file);
        return NULL;
    }
    fseek(f, 0, SEEK_END);
    const long length = ftell(f);
    rewind(f);
    uint8_t *data = NULL;
    if (length <= 0 || (size_t)length > max) {
        printf("%s: %ld bytes, expected 1 to %zu\n", g_file, length, max);
    } else if ((data = calloc((size_t)length + 3u, 1)) != NULL && fread(data, 1, (size_t)length, f) != (size_t)length) {
        perror(g_file);
        free(data);
        data = NULL;
    }
    fclose(f);
    if (data != NULL) *size = ((size_t)length + 3u) & ~(size_t)3u;
    return data;
}

static uint32_t le32(const uint8_t *p) { return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint32_t be32(const uint8_t *p) { return p[3] | (uint32_t)p[2] << 8 | (uint32_t)p[1] << 16 | (uint32_t)p[0] << 24; }

// pif <file> <image 0..2>: the 2 KiB PIF ROM image for NTSC (0), PAL (1) or MPAL (2), big-endian words.
static int cmd_pif(int count, const uint32_t *args) {
    (void)count;
    size_t size = 0;
    uint8_t *data = read_file(kPifImageBytes, &size);
    if (data == NULL) return kFailed;
    int result = kFailed;
    if (size != kPifImageBytes) {
        printf("%s: a PIF ROM image is %u bytes\n", g_file, (unsigned)kPifImageBytes);
    } else if (write_core_reg(R_PIF_ADDR, args[0] << PIF_IMAGE_SHIFT) == 0) {
        result = kDone;
        for (unsigned w = 0; w < kPifWords && result == kDone; ++w)
            if (write_core_reg(R_PIF_DATA, be32(data + 4u * w)) != 0) result = kFailed;
    }
    free(data);
    if (result == kDone) printf("PIF ROM image %u written\n", args[0]);
    return result;
}

#define PR_DDR_BASE   0xE0000000u
#define PR_CART_OFF   0x01000000u  // 16 MiB: 0..16 MiB is 9th-bits/saves, 16..80 MiB is cart ROM
#define VDMA_ID_VALUE 0x56444D41u  // "VDMA" (R2_vid_dma at 0x20001B00 = g_regs + 0x300)
#define VDMA_CTRL     0x304u
#define VDMA_STATUS   0x308u
#define VDMA_FRAMES   0x320u
#define VDMA_MEAS     0x324u

// Beat X / 4 of chip 2 holds ROM bytes X to X + 3, little endian; chip 3 follows chip 2.
// In unified PR mode, the cartridge window lives directly in reserved HPS DDR4 at 0xE1000000.
static int store_rom(const uint8_t *z64, size_t size) {
    if (size < 4u || size > kRomMaxBytes || (size & 3u) != 0u) return -1;
    if (g_pr_mode) {
        int fd = open("/dev/mem", O_RDWR | O_SYNC);
        if (fd < 0) {
            perror("open /dev/mem (PR cart)");
            return -1;
        }
        size_t map_len = (size + 0xFFFu) & ~(size_t)0xFFFu;
        void *dst = mmap(NULL, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)(PR_DDR_BASE + PR_CART_OFF));
        close(fd);
        if (dst == MAP_FAILED) {
            perror("mmap PR cart DDR4");
            return -1;
        }
        // Use aligned 32-bit stores on O_SYNC Device memory (aarch64 memcpy can issue unaligned 8/16B stores -> SIGBUS)
        volatile uint32_t *words = (volatile uint32_t *)dst;
        const size_t nwords = size / 4u;
        for (size_t w = 0; w < nwords; ++w) words[w] = le32(z64 + w * 4u);
        __sync_synchronize();
        uint32_t first = words[0];
        uint32_t last  = words[nwords - 1u];
        munmap(dst, map_len);
        return (first == le32(z64) && last == le32(z64 + size - 4u)) ? 0 : -1;
    }
    mem_seek(kRomFirstChip, 0);
    for (size_t i = 0; i < size; i += 4)
        if (mem_put(le32(z64 + i)) != 0) return -1;
    if (rd(R_MEM_CTRL) & MEM_DROPPED) return -1;
    uint32_t first = 0, last = 0;
    mem_seek(kRomFirstChip, 0);
    if (mem_get(0, &first) != 0 || first != le32(z64)) return -1;
    mem_seek(kRomFirstChip, (uint32_t)(size / 4 - 1));
    return mem_get(0, &last) == 0 && last == le32(z64 + size - 4) ? 0 : -1;
}

// What the SYS register needs of the ROM in `rom` (converted to .z64 on the way): the CIC from the
// argument or the boot code. Returns the SYS word, or 0 when the file is no ROM or its CIC is unknown.
static uint32_t sys_word_for(uint8_t *rom, size_t size, int count, const uint32_t *args) {
    const rom_order order = size >= kRomHeaderBytes ? rom_detect_order(rom) : ROM_UNKNOWN;
    if (order == ROM_UNKNOWN) {
        printf("%s: not a ROM image (no header magic)\n", g_file);
        return 0;
    }
    rom_to_z64(rom, size, order);
    const int cic = count > 0 ? (int)args[0] : rom_cic(rom, size);
    if (cic == kCicUnknown) {
        printf("%s: the boot code is not one that is known; give the CIC number\n", g_file);
        return 0;
    }
    printf("%zu bytes, byte order %d, region %u, CIC %d\n", size, (int)order, rom_region(rom), cic);
    return sys_word((unsigned)cic, rom_region(rom));
}

// load <file> [cic 0..14]: a ROM in any byte order into chips 2 and 3, and the SYS and ROM_SIZE registers for it.
// The CIC comes from the boot code unless it is given. The core stays in reset; run starts it.
static int cmd_load(int count, const uint32_t *args) {
    size_t size = 0;
    uint8_t *rom = read_file(kRomMaxBytes, &size);
    if (rom == NULL) return kFailed;
    int result = kFailed;
    const uint32_t sys = sys_word_for(rom, size, count, args);
    if (sys != 0u && hold_core_in_reset() == 0) {
        const double start = seconds_now();
        if (store_rom(rom, size) != 0) printf("the ROM did not reach the memory\n");
        else if (write_core_reg(R_ROM_SIZE, (uint32_t)size) == 0 && write_core_reg(R_SYS, sys) == 0) result = kDone;
        if (result == kDone) printf("loaded in %.1f s\n", seconds_now() - start);
    }
    free(rom);
    return result;
}

// run: lets the core go.
static int cmd_run(int count, const uint32_t *args) {
    (void)count;
    (void)args;
    return write_core_reg(R_CTRL, 0) == 0 ? kDone : kFailed;
}

// ---- video ----

enum { kCapMaxPixels = 1 << 18, kCapTimeoutMs = 1000 };

// The capture stage is part of the platform and answers at its own offsets of the window.
static int capture_present(void) {
    const uint32_t id = rd(R_CAP_ID);
    if (id == CAP_ID_VALUE) return 0;
    if (id == VDMA_ID_VALUE) {
        printf("live/shot are not supported on the VID_DMA backend (ID 0x%08x); use vstatus or R2 framebuffer scanout\n", id);
        return -1;
    }
    printf("no capture stage here: ID 0x%08x, expected 0x%08x\n", id, CAP_ID_VALUE);
    return -1;
}

static int cmd_vstatus(int count, const uint32_t *args) {
    (void)count;
    (void)args;
    if (rd(R_CAP_ID) == VDMA_ID_VALUE) {
        const uint32_t ctrl = rd(VDMA_CTRL), st = rd(VDMA_STATUS), meas = rd(VDMA_MEAS);
        const uint32_t frames = rd(VDMA_FRAMES);
        usleep(200000);
        const uint32_t frames2 = rd(VDMA_FRAMES);
        printf("VID_DMA CTRL=0x%x (en=%u clk_sel=%u) STATUS=0x%08x (ovf=%u bresp=%u wr_frames=%u)\n",
               ctrl, ctrl & 1u, (ctrl >> 5) & 1u, st, (st >> 1) & 1u, (st >> 2) & 1u, st >> 16);
        printf("frames %u (%.1f Hz)\n", frames2, (frames2 - frames) / 0.2);
        printf("video: %u pixels in the last line, %u lines in the last frame\n", meas & 0xFFFu, (meas >> 16) & 0xFFFu);
        return kDone;
    }
    if (capture_present() != 0) return kFailed;
    const uint32_t cfg = rd(R_CAP_CFG), status = rd(R_CAP_STATUS), size = rd(R_CAP_SIZE), meas = rd(R_CAP_MEAS);
    printf("CAP_CFG    = 0x%x (every 2nd pixel %u, every 2nd line %u, live %u)\n", cfg, cfg & 1u, (cfg >> 1) & 1u, (cfg >> 2) & 1u);
    printf("CAP_STATUS = 0x%x (done %u, busy %u, truncated %u)\n", status, status & 1u, (status >> 1) & 1u, (status >> 2) & 1u);
    printf("last capture: %u x %u, %u pixels\n", size & 0xFFFFu, size >> 16, rd(R_CAP_COUNT));
    const uint32_t frames = rd(R_CAP_FRAMES);
    usleep(200000);
    printf("frames %u (%.1f Hz)\n", rd(R_CAP_FRAMES), (rd(R_CAP_FRAMES) - frames) / 0.2);
    printf("video: %u pixels in the last line, %u lines in the last frame\n", meas & 0xFFFu, (meas >> 16) & 0xFFFu);
    return kDone;
}

// Arms one capture and waits for it: the picture from one vertical sync to the next.
static int capture_done_wait(void) {
    wr(R_CAP_CTRL, CAP_ARM_FORCE);
    if (wait_for(R_CAP_STATUS, CAP_DONE, CAP_DONE, kCapTimeoutMs) == 0) return 0;
    printf("no picture within %d ms: is the core running (run)?\n", kCapTimeoutMs);
    return -1;
}

// Reads the stored pixels as 0x00RRGGBB.
static void read_pixels(uint32_t *px, uint32_t width, uint32_t lines) {
    wr(R_CAP_PTR, 0);
    for (uint32_t i = 0; i < width * lines; ++i) px[i] = rd(R_CAP_DATA) & 0xFFFFFFu;
}

static int write_ppm(const char *path, const uint32_t *px, uint32_t width, uint32_t lines) {
    FILE *f = fopen(path, "wb");
    if (f == NULL) {
        perror(path);
        return -1;
    }
    fprintf(f, "P6\n%u %u\n255\n", width, lines);
    for (uint32_t i = 0; i < width * lines; ++i) {
        const uint8_t rgb[3] = {(uint8_t)(px[i] >> 16), (uint8_t)(px[i] >> 8), (uint8_t)px[i]};
        fwrite(rgb, 1, 3, f);
    }
    return fclose(f);
}

// The whole lines the stage kept: all of them unless its memory was full.
static uint32_t kept_lines(uint32_t size, uint32_t pixels) {
    const uint32_t width = size & 0xFFFFu, lines = size >> 16;
    if (width == 0u) return 0;
    return pixels < width * lines ? pixels / width : lines;
}

// Reads the finished capture out of the stage and writes it to g_file.
static int save_capture(void) {
    const uint32_t size = rd(R_CAP_SIZE), pixels = rd(R_CAP_COUNT);
    const uint32_t width = size & 0xFFFFu, lines = kept_lines(size, pixels);
    if (lines == 0u || width * lines > kCapMaxPixels) {
        printf("bad capture: %u x %u, %u pixels\n", width, size >> 16, pixels);
        return -1;
    }
    if (rd(R_CAP_STATUS) & CAP_TRUNCATED) printf("warning: the picture memory is full, %u of %u lines kept\n", lines, size >> 16);
    uint32_t *px = malloc(sizeof(uint32_t) * width * lines);
    if (px == NULL) return -1;
    read_pixels(px, width, lines);
    const int result = write_ppm(g_file, px, width, lines);
    free(px);
    if (result == 0) printf("%u x %u -> %s\n", width, lines, g_file);
    return result;
}

// shot <file> [every 2nd pixel 0..1] [every 2nd line 0..1]: one picture as a PPM. The stage holds 2^18
// pixels, so a 640 x 480 picture needs one of the two halvings.
static int cmd_shot(int count, const uint32_t *args) {
    if (capture_present() != 0) return kFailed;
    if (rd(R_CAP_CFG) & CAP_CFG_LIVE) {
        printf("live scanout is on and owns the picture memory: live 0 first\n");
        return kFailed;
    }
    wr(R_CAP_CFG, (count > 0 ? args[0] : 0u) | (count > 1 ? args[1] << 1 : 0u));
    return capture_done_wait() == 0 && save_capture() == 0 ? kDone : kFailed;
}

static volatile uint32_t *map_scanout_registers(void) {
    const int fd = open("/dev/mem", O_RDWR | O_SYNC);
    void *lw = fd < 0 ? MAP_FAILED : mmap(NULL, 0x1000, PROT_READ | PROT_WRITE, MAP_SHARED, fd, LW_BASE);
    if (lw == MAP_FAILED) perror("scanout registers");
    return lw == MAP_FAILED ? NULL : (volatile uint32_t *)lw;
}

// live <0|1>: every frame goes to the picture memory and the display reads it from there. The scanout
// is held in reset while its read port changes over; off returns it to /dev/fb0. The whole picture is
// stored: the stage's reset value keeps every 2nd line only, which suits a line doubled source.
static int cmd_live(int count, const uint32_t *args) {
    (void)count;
    if (capture_present() != 0) return kFailed;
    volatile uint32_t *lw = map_scanout_registers();
    if (lw == NULL) return kFailed;
    const uint32_t live = args[0] != 0u ? CAP_CFG_LIVE : 0u;
    lw[LW_SCANOUT / 4] = 2;
    usleep(20000);  // a burst in flight finishes
    wr(R_CAP_CFG, live);
    if (lw[LW_SCANOUT_FB / 4] == 0u) lw[LW_SCANOUT_FB / 4] = FB0_BASE;
    lw[LW_SCANOUT / 4] = 1;
    if ((rd(R_CAP_CFG) & CAP_CFG_LIVE) != live) {
        printf("CAP_CFG bit 2 does not stick: this image has no live scanout\n");
        return kFailed;
    }
    printf("live scanout %s, scanout status 0x%08x\n", live != 0u ? "on" : "off", lw[LW_SCANOUT_STS / 4]);
    return kDone;
}

// ---- the command line ----

enum { kMaxArgs = 3 };

// A number argument: what the usage text calls it and the values it may have.
struct arg_spec {
    const char *name;  // NULL: the command has no such argument
    uint32_t min, max;
};

#define ANY_VALUE 0, UINT32_MAX  // the usage text shows no range for it
#define CHIP      {"chip", 0, kChips - 1}
#define BEAT      {"beat", 0, kChipBeats - 1}
#define MR_NUMBER {"number", 0, 15}
#define OFFSET    {"offset", 0, WINDOW_SIZE - 4}

// A command takes its first `required` arguments always and the further ones of `arg` when given.
static const struct {
    const char *name;
    command_fn *run;
    int takes_file;       // the first argument is a file name, the numbers follow it
    int required;
    int standalone_only;  // requires standalone N64 HyperRAM registers (0x40..0x5F), unavailable in PR mode
    struct arg_spec arg[kMaxArgs];
    const char *note;     // added to the usage line, or NULL
} kCommands[] = {
    {"status", cmd_status, 0, 0, 0, {{0}}, NULL},
    {"peek", cmd_peek, 0, 1, 0, {OFFSET}, NULL},
    {"poke", cmd_poke, 0, 2, 0, {OFFSET, {"value", ANY_VALUE}}, NULL},
    {"mr", cmd_mr, 0, 1, 1, {MR_NUMBER}, NULL},
    {"mrw", cmd_mrw, 0, 2, 1, {MR_NUMBER, {"value", 0, 0xFF}}, NULL},
    {"reinit", cmd_reinit, 0, 0, 1, {{0}}, NULL},
    {"set", cmd_set, 0, 2, 1, {{"delay", 0, kDelays - 1}, {"phase", 0, kPhases - 1}}, NULL},
    {"probe", cmd_probe, 0, 0, 1, {{0}}, NULL},
    {"sweep", cmd_sweep, 0, 0, 1, {{"reads per setting", 1, 1000}}, NULL},
    {"memtest", cmd_memtest, 0, 0, 1, {{"MiB per chip", 0, 32}}, "0 = address bits only"},
    {"memsweep", cmd_memsweep, 0, 0, 1, {{"reads per chip and setting", 1, 1000}}, NULL},
    {"memrd", cmd_memrd, 0, 2, 1, {CHIP, BEAT, {"count", 1, 4096}}, NULL},
    {"memlook", cmd_memlook, 0, 2, 1, {CHIP, BEAT, {"count", 1, 4096}}, "no reset, core must be idle"},
    {"memwr", cmd_memwr, 0, 3, 1, {CHIP, BEAT, {"value", ANY_VALUE}}, NULL},
    {"memfill", cmd_memfill, 0, 2, 1, {CHIP, {"MiB", 1, 32}, {"value", ANY_VALUE}}, NULL},
    {"pc", cmd_pc, 0, 0, 0, {{"samples", 1, kPcMaxSamples}}, NULL},
    {"dbg", cmd_dbg, 0, 0, 0, {{"samples", 1, 100}}, NULL},
    {"tracemode", cmd_tracemode, 0, 1, 0, {{"mode", 0, kTraceModes - 1}}, "+1 jumps only, +2 fold loops, +4 keep the last entries"},
    {"trace", cmd_trace, 0, 1, 0, {{"mode", 0, kTraceModes - 1}, {"entries", 1, kTraceEntries}}, "the mode given to tracemode"},
    {"pif", cmd_pif, 1, 1, 0, {{"image", 0, 2}}, "NTSC, PAL, MPAL"},
    {"load", cmd_load, 1, 0, 0, {{"CIC", 0, 14}}, NULL},
    {"run", cmd_run, 0, 0, 0, {{0}}, NULL},
    {"vstatus", cmd_vstatus, 0, 0, 0, {{0}}, NULL},
    {"shot", cmd_shot, 1, 0, 0, {{"every 2nd pixel", 0, 1}, {"every 2nd line", 0, 1}}, NULL},
    {"live", cmd_live, 0, 1, 0, {{"on", 0, 1}}, NULL},
};

// The number of arguments command c has a place for.
static int max_args(int c) {
    int n = 0;
    while (n < kMaxArgs && kCommands[c].arg[n].name != NULL) ++n;
    return n;
}

// One usage line, the arguments with their ranges: <required> and [optional].
static void print_usage_line(int c) {
    fprintf(stderr, "  %s%s", kCommands[c].name, kCommands[c].takes_file ? " <file>" : "");
    for (int i = 0; i < max_args(c); ++i) {
        const struct arg_spec *a = &kCommands[c].arg[i];
        const char *brackets = i < kCommands[c].required ? "<>" : "[]";
        fprintf(stderr, " %c%s", brackets[0], a->name);
        if (a->max != UINT32_MAX) fprintf(stderr, " %u..%u", a->min, a->max);
        fputc(brackets[1], stderr);
    }
    fprintf(stderr, kCommands[c].note != NULL ? "; %s\n" : "\n", kCommands[c].note);
}

static int usage(void) {
    fprintf(stderr, "Usage: n64_host <command>, one of:\n");
    for (unsigned c = 0; c < COUNT_OF(kCommands); ++c) print_usage_line((int)c);
    return kBadArguments;
}

// Whole string a number inside the argument's range.
static int parse_number(const char *text, const struct arg_spec *spec, uint32_t *out) {
    char *end;
    unsigned long long v = strtoull(text, &end, 0);
    const int whole = end != text && *end == '\0';
    if (!whole || text[0] == '-') return -1;
    if (v < spec->min || v > spec->max) return -1;
    *out = (uint32_t)v;
    return 0;
}

// Index in kCommands, or -1.
static int find_command(const char *name) {
    for (unsigned c = 0; c < COUNT_OF(kCommands); ++c)
        if (strcmp(name, kCommands[c].name) == 0) return (int)c;
    return -1;
}

// Checks `count` argument strings against the limits of command c and stores them in args.
static int parse_args(int c, int count, char **texts, uint32_t *args) {
    if (count < kCommands[c].required || count > max_args(c)) return -1;
    for (int i = 0; i < count; ++i)
        if (parse_number(texts[i], &kCommands[c].arg[i], &args[i]) != 0) return -1;
    return 0;
}

// Runs the command named by argv[1] (status when there is none). Returns the exit code.
static int dispatch(int argc, char **argv) {
    const int c = find_command(argc < 2 ? "status" : argv[1]);
    if (c < 0) return usage();
    if (g_pr_mode && kCommands[c].standalone_only) {
        fprintf(stderr, "%s: not available in unified PR mode (HyperRAM is owned by the static platform; use r2_hram_cal)\n",
                kCommands[c].name);
        return kFailed;
    }
    int first = 2;  // the first argument after the command name
    if (kCommands[c].takes_file) {
        if (argc < 3) return usage();
        g_file = argv[first++];
    }
    const int count = argc < first ? 0 : argc - first;
    uint32_t args[kMaxArgs] = {0};
    if (parse_args(c, count, argv + first, args) != 0) return usage();
    return kCommands[c].run(count, args);
}

int main(int argc, char **argv) {
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        perror("open /dev/mem");
        return kFailed;
    }
    void *m = mmap(NULL, WINDOW_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, WINDOW_BASE);
    if (m == MAP_FAILED) {
        perror("mmap");
        return kFailed;
    }
    g_regs = (volatile uint32_t *)m;
    if (rd(R_ID) == ID_VALUE) {
        g_pr_mode = 0;
    } else if (((volatile uint32_t *)m)[0x800u / 4] == ID_VALUE) {
        g_regs = (volatile uint32_t *)m + (0x800u / 4);
        g_pr_mode = 1;
    } else {
        fprintf(stderr, "ID is 0x%08x (PR+0x800: 0x%08x), not 0x%08x: the N64 core is not loaded\n",
                rd(R_ID), ((volatile uint32_t *)m)[0x800u / 4], ID_VALUE);
        return kFailed;
    }
    return dispatch(argc, argv);
}
