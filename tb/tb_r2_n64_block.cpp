// R2_N64_Block with a stand-in for the VHDL core (n64top_stub.sv): what the block adds around the
// core. The test writes registers through the host bus and looks at the core's input ports, and
// sets the core's outputs and looks at the block's.
//
// What is checked:
//   - the block answers only in the first 256 bytes of its window (0x300..0x3FF is the platform's)
//   - every documented bit of CTRL, SYS and PADn reaches the core port it is documented for
//   - PIF ROM writes, including the address wrap
//   - the core's clocks and the switches the block fixes
//   - video and audio as the platform expects them
//   - memory: the chips are set up from the HyperRAM registers, a mode register read comes back
//     (also with a chip missing), and a word written through each of the core's two memory ports
//     lands in the right chip
//   - host memory access (MEM_ADDR, MEM_DATA, MEM_CTRL): beats written and read in all four chips
//     over their whole 32 MiB, the address steps, a read at the end of a longer burst, an access
//     sent too early is dropped and shown, and the core's memory ports hear nothing of it
//   - HRAM_STATUS shows lost RDRAM read data, and a reset clears that
//   - STATUS shows the core's memory_quiet, and the DBG registers the core's debug ports, the
//     RDRAM port and the memory at the documented bit positions; TRACE_CTL reaches the PC trace,
//     DBG_TRACE returns its entries, and a core reset empties it
//   - a lock loss at any point of a host memory access: the host port, both core ports and the
//     chips work afterwards
//   - neither memory port answers when nothing was asked, also not after a reset
//   - reset: the core is held until software releases it; losing the PLL lock at any point of a
//     write resets both sides and delivers nothing afterwards; a write sent once STATUS shows the
//     lock arrives exactly once
#include "Vblock.h"
#include "Vblock___024root.h"
#include "hram4_pads.h"
#include "r2_n64_regmap.h"

#include <algorithm>
#include <array>
#include <functional>
#include <iterator>
#include <string>
#include <utility>
#include <vector>

// The stand-in core's ports.
#define CORE(name) dut.rootp->R2_N64_Block__DOT__u_n64__DOT__##name

struct PifWrite {
    unsigned addr;
    uint32_t data;
    bool operator==(const PifWrite& o) const { return addr == o.addr && data == o.data; }
};

struct Bench {
    Vblock dut;
    unsigned tick = 0;
    std::vector<PifWrite> pif_writes;
    Hram4Chips chips;
    bool rdram_open = false, cart_open = false;  // a request is out on that memory port
    bool mem_clock_stopped = false;

    // Ticks per half period of the clocks the tests wait on.
    static constexpr unsigned HOST_HALF = 15, VID_HALF = 31, CORE_HALF = 24, CLK93_HALF = 16, MEM_HALF = 12, HRAM_HALF = 7;

    // The HyperRAM clock (about 200 MHz) and its capture clock, a quarter behind. The chips see
    // the pads at the rising edge of the HyperRAM clock and answer a quarter later.
    void hram_clocks() {
        const unsigned phase = tick % (2 * HRAM_HALF);
        if (phase == 0) chips.tick(HRAM4_PADS_OUT(dut, o_hram_));
        if (phase == 3) HRAM4_PADS_IN(dut, i_hram_, chips);
        dut.i_clk_hram = phase < HRAM_HALF;
        dut.i_clk_hram_cap = (phase + 2 * HRAM_HALF - 3) % (2 * HRAM_HALF) < HRAM_HALF;
    }

    // The core's clocks: 62.5 / 93.75 / 125 MHz with shared edges.
    void core_clocks() {
        if (tick % CORE_HALF == 0) dut.i_clk_1x = !dut.i_clk_1x;
        if (tick % CLK93_HALF == 0) dut.i_clk_93 = !dut.i_clk_93;
        if (tick % MEM_HALF == 0 && !mem_clock_stopped) dut.i_clk_2x = !dut.i_clk_2x;
    }

    // host 100 MHz; video and HyperRAM have no relation to the core clocks
    void step() {
        tick++;
        const bool core_rises = tick % (2 * CORE_HALF) == CORE_HALF;
        hram_clocks();
        core_clocks();
        if (tick % HOST_HALF == 0) dut.i_clk_host = !dut.i_clk_host;
        if (tick % VID_HALF == 0) dut.i_clk_vid = !dut.i_clk_vid;
        dut.eval();
        if (core_rises && CORE(pifrom_wren)) pif_writes.push_back({CORE(pifrom_wraddress), CORE(pifrom_wrdata)});
        check_memory_quiet();
    }

    void check_memory_quiet() {
        TB_CHECK(rdram_open || !CORE(ddr3_DOUT_READY), "tick %u: the RDRAM port answers and nothing was asked", tick);
        TB_CHECK(cart_open || !CORE(sdram_done), "tick %u: the cartridge port answers and nothing was asked", tick);
    }

    void run(unsigned ticks) {
        for (unsigned i = 0; i < ticks; i++) step();
    }

    // Runs to the next rising edge of `clk`.
    void edge(const CData& clk, unsigned half) {
        do step();
        while (!(clk && tick % half == 0));
    }

    void host_edge() { edge(dut.i_clk_host, HOST_HALF); }
    void vid_edge() { edge(dut.i_clk_vid, VID_HALF); }
    void core_edge() { edge(dut.i_clk_1x, CORE_HALF); }
    void mem_edge() { edge(dut.i_clk_2x, MEM_HALF); }

    // A write to a register that lives on the host clock.
    void host_write(unsigned addr, uint32_t data) {
        start_write(addr, data);
        host_edge();
    }

    void wait_hram_status(uint32_t mask, uint32_t value, const char* what) {
        for (unsigned i = 0; i < 40000 && (read(reg::HRAM_STATUS) & mask) != value; i++) host_edge();
        TB_CHECK((read(reg::HRAM_STATUS) & mask) == value, "HRAM_STATUS is %x, waiting for %s", read(reg::HRAM_STATUS), what);
    }

    uint32_t read(unsigned addr) {
        dut.i_addr = addr;
        dut.eval();
        return dut.o_rdata;
    }

    // One bus write; returns without waiting for it to cross.
    void start_write(unsigned addr, uint32_t data) {
        dut.i_addr = addr;
        dut.i_wdata = data;
        dut.i_we = 1;
        host_edge();
        dut.i_we = 0;
    }

    void write(unsigned addr, uint32_t data) {
        start_write(addr, data);
        for (unsigned i = 0; read(reg::STATUS) & reg::STATUS_BUSY; i++) {
            TB_CHECK(i < 100, "write %03x: STATUS stays busy", addr);
            host_edge();
        }
    }

    void reset() {
        dut.i_pll_locked = reg::PLLS_ALL;
        dut.i_rst_host = 1;
        run(400);
        dut.i_rst_host = 0;
        run(400);
        pif_writes.clear();
    }
};

// A register bit and the core port bit it must reach.
struct Field {
    std::string name;
    unsigned bit;
    std::function<bool(Vblock&)> seen;
};

// Core port `port` from bit `shift` up, as a getter for add().
#define PORT(port, shift) [=](Vblock& dut) { return unsigned(CORE(port)) >> (shift); }

// Register bits first .. first + width - 1 reach bits 0 .. width - 1 of what `get` returns.
static void add(std::vector<Field>& fields, const std::string& name, unsigned first,
                const std::function<unsigned(Vblock&)>& get, unsigned width = 1) {
    for (unsigned i = 0; i < width; i++)
        fields.push_back({name + "[" + std::to_string(i) + "]", first + i, [=](Vblock& dut) { return bool((get(dut) >> i) & 1); }});
}

static std::vector<Field> ctrl_fields() {
    std::vector<Field> f;
    add(f, "reset", 0, PORT(reset, 0));
    add(f, "pause", 1, PORT(pause, 0));
    add(f, "soft_reset", 2, PORT(softreset, 0));
    add(f, "error_codes", 3, PORT(errorCodesOn, 0));
    add(f, "fps_count", 4, PORT(fpscountOn, 0));
    return f;
}

static std::vector<Field> sys_fields() {
    std::vector<Field> f;
    add(f, "region", 0, PORT(REGION, 0), 2);
    add(f, "cic", 2, PORT(CICTYPE, 0), 4);
    add(f, "ram_8mb", 6, PORT(RAMSIZE8, 0));
    add(f, "save_type", 7, PORT(SAVETYPE, 0), 3);
    add(f, "controller_pak", 10, PORT(CONTROLLERPAK, 0));
    add(f, "transfer_pak", 11, PORT(TRANSFERPAK, 0));
    add(f, "cart_available", 12, PORT(cartAvailable, 0));
    add(f, "pad0_type", 15, PORT(PADTYPE0, 0), 3);
    add(f, "pad1_type", 18, PORT(PADTYPE1, 0), 3);
    add(f, "pad2_type", 21, PORT(PADTYPE2, 0), 3);
    add(f, "pad3_type", 24, PORT(PADTYPE3, 0), 3);
    add(f, "dpad_swap", 27, PORT(PADDPADSWAP, 0));
    return f;
}

// The buttons of pad `n`: the register bit and the core port whose bit `n` it sets.
static std::vector<Field> pad_fields(unsigned n) {
    std::vector<Field> f;
    add(f, "a", 13, PORT(pad_A, n));
    add(f, "b", 12, PORT(pad_B, n));
    add(f, "z", 11, PORT(pad_Z, n));
    add(f, "start", 10, PORT(pad_START, n));
    add(f, "dpad_up", 9, PORT(pad_DPAD_UP, n));
    add(f, "dpad_down", 8, PORT(pad_DPAD_DOWN, n));
    add(f, "dpad_left", 7, PORT(pad_DPAD_LEFT, n));
    add(f, "dpad_right", 6, PORT(pad_DPAD_RIGHT, n));
    add(f, "l", 5, PORT(pad_L, n));
    add(f, "r", 4, PORT(pad_R, n));
    add(f, "c_up", 3, PORT(pad_C_UP, n));
    add(f, "c_down", 2, PORT(pad_C_DOWN, n));
    add(f, "c_left", 1, PORT(pad_C_LEFT, n));
    add(f, "c_right", 0, PORT(pad_C_RIGHT, n));
    return f;
}

// With only register bit `bit` set (on top of `idle`), exactly the fields at that bit are seen.
static void check_one_hot(Bench& bench, unsigned addr, const std::vector<Field>& fields, uint32_t idle,
                          const std::vector<Field>& elsewhere = {}) {
    for (const Field& hot : fields) {
        bench.write(addr, idle ^ (1u << hot.bit));
        bench.run(100);  // the block registers the core's reset once more
        for (const Field& f : fields) {
            const bool expected = ((idle >> f.bit) & 1) != (f.bit == hot.bit);
            TB_CHECK(f.seen(bench.dut) == expected, "%02x bit %u set: core port for %s is %d", addr, hot.bit, f.name.c_str(),
                     !expected);
        }
        for (const Field& f : elsewhere)
            TB_CHECK(!f.seen(bench.dut), "%02x bit %u set: also reached %s of another pad", addr, hot.bit, f.name.c_str());
    }
    bench.write(addr, idle);
}

// The core gets each clock on the right port, and the fixed switches have the MiSTer reset values.
static void test_core_wiring(Bench& bench) {
    Vblock& dut = bench.dut;
    for (unsigned i = 0; i < 2000; i++) {
        bench.step();
        TB_CHECK(CORE(clk1x) == dut.i_clk_1x && CORE(clk93) == dut.i_clk_93, "clk1x or clk93 is on the wrong port");
        TB_CHECK(CORE(clk2x) == dut.i_clk_2x && CORE(clkvid) == dut.i_clk_vid, "clk2x or clkvid is on the wrong port");
    }
    struct Switch {
        const char* name;
        unsigned value;
    };
#define SWITCH(name) {#name, unsigned(CORE(name))}
    const Switch ones[] = {
        SWITCH(FIXEDBLANKS), SWITCH(VI_7BITPERCOLOR), SWITCH(INSTRCACHEON), SWITCH(DATACACHEON),
        SWITCH(DATACACHETLBON), SWITCH(write9), SWITCH(read9), SWITCH(wait9), SWITCH(writeZ), SWITCH(readZ),
        SWITCH(increaseSSHeaderCount),
    };
    for (const Switch& s : ones) TB_CHECK(s.value == 1, "fixed switch %s is %u, expected 1", s.name, s.value);

    const Switch zeros[] = {
        SWITCH(CROPVERTICAL), SWITCH(VI_BILINEAROFF), SWITCH(VI_DEBLUR), SWITCH(VI_GAMMAOFF), SWITCH(VI_DEDITHEROFF),
        SWITCH(VI_DEDITHERFORCE), SWITCH(VI_AAOFF), SWITCH(VI_DIVOTOFF), SWITCH(VI_NOISEOFF), SWITCH(VI_DIRECTFBMODE),
        SWITCH(FASTRAM), SWITCH(FASTROM), SWITCH(DATACACHESLOW), SWITCH(DATACACHEFORCEWEB), SWITCH(RANDOMMISS),
        SWITCH(DISABLE_BOOTCOUNT), SWITCH(DISABLE_DTLBMINI), SWITCH(DDR3SLOW), SWITCH(DISABLEFILTER),
        SWITCH(DISABLEDITHER), SWITCH(DISABLELOD), SWITCH(save_state), SWITCH(load_state), SWITCH(romcopy_start),
        SWITCH(ddDiskAvailable), SWITCH(ddIplAvailable), SWITCH(MOUSETYPE), SWITCH(PIFCOMPARE), SWITCH(DISABLE_AI),
        SWITCH(DISABLE_AI_IRQ), SWITCH(save), SWITCH(load), SWITCH(mounted),
    };
    for (const Switch& s : zeros) TB_CHECK(s.value == 0, "fixed switch %s is %u, expected 0", s.name, s.value);
#undef SWITCH
}

static void test_window(Bench& bench) {
    Vblock& dut = bench.dut;
    TB_CHECK(bench.read(reg::ID) == reg::ID_VALUE, "ID reads %08x", bench.read(reg::ID));
    for (unsigned addr : {0x100u, 0x144u, 0x300u, 0x304u, 0x800u, 0xf00u, 0xf44u})
        TB_CHECK(bench.read(addr) == 0, "read at %03x gives %08x, the block must not answer there", addr, bench.read(addr));
    for (unsigned addr : {0x144u, 0xf44u}) {
        bench.host_write(addr, ~0u);
        TB_CHECK(bench.read(reg::HRAM_CFG0) == reg::HRAM_CFG0_RESET, "a write at %03x reached HRAM_CFG0", addr);
    }
    const uint32_t mem_addr = bench.read(reg::HRAM_MEM_ADDR);
    for (unsigned addr : {0x158u, 0xf58u, 0x15cu, 0xf5cu}) {
        bench.host_write(addr, ~0u);
        TB_CHECK(!(bench.read(reg::HRAM_MEM_CTRL) & reg::HRAM_MEM_BUSY) && bench.read(reg::HRAM_MEM_ADDR) == mem_addr,
                 "a write at %03x started a host memory access", addr);
    }

    TB_CHECK(CORE(reset), "the core is not held in reset after reset");
    for (unsigned addr : {0x108u, 0x308u, 0xf08u}) {
        bench.start_write(addr, 0);
        bench.run(600);
        TB_CHECK(CORE(reset), "a write at %03x reached CTRL", addr);
    }
    bench.write(reg::CTRL, 0);
    bench.run(100);
    TB_CHECK(!CORE(reset), "CTRL = 0 does not release the core");
}

static void test_fields(Bench& bench) {
    Vblock& dut = bench.dut;
    check_one_hot(bench, reg::CTRL, ctrl_fields(), 0);
    TB_CHECK(CORE(RAMSIZE8) && !CORE(REGION), "SYS reset value is wrong");
    check_one_hot(bench, reg::SYS, sys_fields(), reg::SYS_RESET);
    for (unsigned n = 0; n < 4; n++) check_one_hot(bench, reg::PAD0 + 4 * n, pad_fields(n), 0, pad_fields((n + 1) % 4));

    for (uint32_t size : {0x05a5a5a5u, 0x02d2d2d2u, 0u}) {
        bench.write(reg::ROM_SIZE, size | ~reg::ROM_SIZE_MASK);
        bench.run(100);
        TB_CHECK(CORE(romcopy_size) == size, "ROM_SIZE %07x reads %07x at the core", size, CORE(romcopy_size));
    }

    for (unsigned flip : {0x00u, 0xffu}) {
        for (unsigned n = 0; n < 4; n++) bench.write(reg::PAD0 + 4 * n, ((0xa0u + n) ^ flip) << 24 | ((0x50u + n) ^ flip) << 16);
        const unsigned h[] = {CORE(pad_0_analog_h), CORE(pad_1_analog_h), CORE(pad_2_analog_h), CORE(pad_3_analog_h)};
        const unsigned v[] = {CORE(pad_0_analog_v), CORE(pad_1_analog_v), CORE(pad_2_analog_v), CORE(pad_3_analog_v)};
        for (unsigned n = 0; n < 4; n++)
            TB_CHECK(h[n] == ((0x50 + n) ^ flip) && v[n] == ((0xa0 + n) ^ flip), "pad %u analog reads h=%02x v=%02x", n, h[n], v[n]);
    }
}

static void test_pif(Bench& bench) {
    bench.pif_writes.clear();
    bench.write(reg::PIF_ADDR, 0x7fe);
    for (uint32_t data : {0x11111111u, 0x22222222u, 0x33333333u}) bench.write(reg::PIF_DATA, data);
    bench.write(reg::PIF_ADDR, 0x200);
    bench.write(reg::PIF_DATA, 0x44444444);
    const std::vector<PifWrite> expected = {{0x7fe, 0x11111111}, {0x7ff, 0x22222222}, {0x000, 0x33333333}, {0x200, 0x44444444}};
    TB_CHECK(bench.pif_writes == expected, "PIF ROM writes are wrong (%zu seen)", bench.pif_writes.size());
}

static void test_video(Bench& bench) {
    Vblock& dut = bench.dut;
    struct Case {
        bool ce, hblank, vblank, hsync, vsync, de;
    };
    const Case cases[] = {{1, 0, 0, 0, 0, 1}, {0, 0, 0, 0, 0, 0}, {1, 1, 0, 1, 0, 0}, {1, 0, 1, 0, 1, 0}, {1, 1, 1, 1, 1, 0}};
    for (const Case& c : cases) {
        CORE(video_ce) = c.ce;
        CORE(video_hblank) = c.hblank;
        CORE(video_vblank) = c.vblank;
        CORE(video_hsync) = c.hsync;
        CORE(video_vsync) = c.vsync;
        CORE(video_r) = 0x12;
        CORE(video_g) = 0x34;
        CORE(video_b) = 0x56;
        bench.run(200);
        TB_CHECK(bench.dut.o_vid_de == c.de, "o_vid_de is %d with ce=%d hblank=%d vblank=%d", bench.dut.o_vid_de, c.ce, c.hblank,
                 c.vblank);
        TB_CHECK(bench.dut.o_vid_hs == !c.hsync && bench.dut.o_vid_vs == !c.vsync, "sync is not active low");
        TB_CHECK(bench.dut.o_vid_rgb == 0x123456, "o_vid_rgb is %06x", bench.dut.o_vid_rgb);
    }

    // one core pixel every third clock: de marks exactly that cycle and the pixel is the one given with it
    CORE(video_hblank) = CORE(video_vblank) = 0;
    for (unsigned i = 0; i < 30; i++) {
        CORE(video_ce) = i % 3 == 0;
        CORE(video_r) = i;
        CORE(video_g) = i + 1;
        CORE(video_b) = i + 2;
        bench.vid_edge();
        TB_CHECK(dut.o_vid_de == (i % 3 == 0), "clock %u: o_vid_de is %d", i, dut.o_vid_de);
        TB_CHECK(dut.o_vid_rgb == (i << 16 | (i + 1) << 8 | (i + 2)), "clock %u: o_vid_rgb is %06x", i, dut.o_vid_rgb);
    }
    CORE(video_ce) = 0;
}

static void test_audio(Bench& bench) {
    Vblock& dut = bench.dut;
    const std::pair<unsigned, unsigned> cases[] = {{0x8000, 0xc00000}, {0x0000, 0x000000}, {0x7fff, 0x3fff80}, {0xffff, 0xffff80}};
    for (const auto& [left, left_out] : cases) {
        for (const auto& [right, right_out] : cases) {
            CORE(sound_out_left) = left;
            CORE(sound_out_right) = right;
            bench.dut.eval();
            TB_CHECK(dut.o_audio_l == left_out && dut.o_audio_r == right_out, "audio %04x / %04x leaves as %06x / %06x", left,
                     right, dut.o_audio_l, dut.o_audio_r);
        }
    }
    CORE(rumble) = 0x9;
    bench.run(200);
    TB_CHECK(((bench.read(reg::STATUS) >> reg::STATUS_RUMBLE_SHIFT) & 0xf) == 0x9, "STATUS does not show rumble");
}

// The chips are set up with the reset values of CFG0, and a mode register read comes back.
static void test_hram_setup(Bench& bench) {
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "all chips set up");
    TB_CHECK(bench.read(reg::HRAM_CFG0) == reg::HRAM_CFG0_RESET && bench.read(reg::HRAM_CFG1) == reg::HRAM_CFG1_RESET,
             "HyperRAM config resets to %08x / %08x", bench.read(reg::HRAM_CFG0), bench.read(reg::HRAM_CFG1));
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.reset_count == 1 && chip.mr[0] == 0x30 && chip.mr[4] == 0x28 && chip.mr[8] == 0x43,
                 "a chip is not set up from CFG0 (%02x %02x %02x)", chip.mr[0], chip.mr[4], chip.mr[8]);

    bench.host_write(reg::HRAM_CMD, reg::HRAM_CMD_MR_READ | 1u << 18);
    bench.wait_hram_status(reg::HRAM_STATUS_MR_BUSY, 0, "the mode register read");
    TB_CHECK(bench.read(reg::HRAM_MR) == 0xedcdad8d, "MR1 of the four chips reads %08x", bench.read(reg::HRAM_MR));
}

// Chip 3 is not fitted. Neither the set-up nor a mode register access waits for a chip, so
// HRAM_STATUS shows all four ready and the read ends, with 0 from the chip that drives nothing.
static void test_absent_chip() {
    Bench bench;
    bench.chips.missing = 1u << 3;
    bench.reset();
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the set-up without chip 3");
    bench.host_write(reg::HRAM_CMD, reg::HRAM_CMD_MR_READ | 1u << 18);
    bench.wait_hram_status(reg::HRAM_STATUS_MR_BUSY, 0, "the mode register read without chip 3");
    TB_CHECK(bench.read(reg::HRAM_MR) == 0x00cdad8d, "MR1 without chip 3 reads %08x", bench.read(reg::HRAM_MR));
}

// CFG0 and CFG1 read back, CMD[0] sets the chips up again from CFG0, and CFG1 selects the phase
// of the capture clock.
static void test_hram_config(Bench& bench) {
    const uint32_t other_mr4 = (reg::HRAM_CFG0_RESET & ~0xff00u) | 0x2000;
    bench.host_write(reg::HRAM_CFG0, other_mr4);
    bench.host_write(reg::HRAM_CFG0, ~0u);
    TB_CHECK(bench.read(reg::HRAM_CFG0) == ~0u, "CFG0 reads back %08x", bench.read(reg::HRAM_CFG0));
    bench.host_write(reg::HRAM_CFG0, other_mr4);
    bench.host_write(reg::HRAM_CMD, reg::HRAM_CMD_REINIT);
    bench.run(200);
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the second set-up");
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.reset_count == 2 && chip.mr[4] == 0x20, "CMD[0] did not set a chip up again (%u resets, MR4 %02x)",
                 chip.reset_count, chip.mr[4]);

    for (unsigned sel = 0; sel < 4; sel++) {
        bench.host_write(reg::HRAM_CFG1, reg::HRAM_CFG1_RESET | sel << 11);
        TB_CHECK(bench.dut.o_hram_cap_sel == sel, "CFG1 capture phase %u gives o_hram_cap_sel %u", sel, bench.dut.o_hram_cap_sel);
    }
    bench.host_write(reg::HRAM_CFG1, 0x3fff);
    TB_CHECK(bench.read(reg::HRAM_CFG1) == 0x3fff, "CFG1 reads back %08x", bench.read(reg::HRAM_CFG1));
    bench.host_write(reg::HRAM_CFG1, reg::HRAM_CFG1_RESET);
    TB_CHECK((bench.read(reg::STATUS) & reg::STATUS_FLAGS) == reg::STATUS_LOCKED, "HyperRAM register writes reached the core's write channel");
}

// One word through the core's RDRAM port, on the memory clock.
static void rdram_write(Bench& bench, unsigned word, uint64_t value) {
    Vblock& dut = bench.dut;
    bench.mem_edge();
    CORE(ddr3_ADDR) = 0x6000000 | word;
    CORE(ddr3_DIN) = value;
    CORE(ddr3_BE) = 0xff;
    CORE(ddr3_BURSTCNT) = 1;
    CORE(ddr3_WE) = 1;
    bench.mem_edge();
    CORE(ddr3_WE) = 0;
}

// Sends a read of `words` words from the core's RDRAM port and leaves it open.
static void rdram_start_read(Bench& bench, unsigned word, unsigned words) {
    Vblock& dut = bench.dut;
    bench.mem_edge();
    CORE(ddr3_ADDR) = 0x6000000 | word;
    CORE(ddr3_BURSTCNT) = words;
    CORE(ddr3_RD) = 1;
    bench.rdram_open = true;
    bench.mem_edge();
    CORE(ddr3_RD) = 0;
}

static uint64_t rdram_read(Bench& bench, unsigned word) {
    Vblock& dut = bench.dut;
    rdram_start_read(bench, word, 1);
    for (unsigned i = 0; i < 200 && !CORE(ddr3_DOUT_READY); i++) bench.mem_edge();
    TB_CHECK(CORE(ddr3_DOUT_READY), "the RDRAM port did not answer a read");
    const uint64_t value = CORE(ddr3_DOUT);
    bench.mem_edge();
    bench.rdram_open = false;
    return value;
}

// A word through the core's RDRAM port lands in chip 0 and reads back.
static void test_rdram_port(Bench& bench) {
    const uint64_t value = 0x0123456789abcdefull;
    rdram_write(bench, 0x123, value);
    const uint64_t read = rdram_read(bench, 0x123);
    TB_CHECK(read == value, "RDRAM port reads %016llx", (unsigned long long)read);
    const uint64_t stored = bench.chips.read(0, 0x123 * 8, 8);
    TB_CHECK(stored == value, "chip 0 holds %016llx for RDRAM word 0x123", (unsigned long long)stored);
}

static uint32_t mem_at(unsigned chip, uint32_t beat) { return chip << reg::HRAM_MEM_CHIP_SHIFT | beat; }

// Waits for the host memory access in flight; returns the host clocks it took.
static unsigned mem_wait(Bench& bench) {
    unsigned clocks = 0;
    for (; bench.read(reg::HRAM_MEM_CTRL) & reg::HRAM_MEM_BUSY; clocks++) {
        TB_CHECK(clocks < 2000, "the host memory access does not end");
        bench.host_edge();
    }
    return clocks;
}

static void mem_write(Bench& bench, uint32_t value) {
    bench.host_write(reg::HRAM_MEM_DATA, value);
    mem_wait(bench);
}

// Reads the beat at MEM_ADDR as the last one of a burst of `lead` + 1.
static uint32_t mem_read(Bench& bench, unsigned lead = 0) {
    bench.host_write(reg::HRAM_MEM_CTRL, reg::HRAM_MEM_READ | lead << reg::HRAM_MEM_LEAD_SHIFT);
    mem_wait(bench);
    return bench.read(reg::HRAM_MEM_DATA);
}

// What the host memory tests write: beats at both ends of a chip, at a row end and in the upper
// half (row address bit 13), a different value in each.
static const uint32_t kHostLast = 0x7fffff;
static const uint32_t kHostBeats[] = {0x000000, 0x000001, 0x0001ff, 0x000200, 0x400000, 0x400001, kHostLast};
static uint32_t host_value(unsigned chip, uint32_t beat) { return 0x9e3779b9u * (beat + 1) ^ 0x01010101u * (chip + 1); }

// The beat at MEM_ADDR reads as the one written to `beat` of `chip`.
static void check_mem_read(Bench& bench, unsigned chip, uint32_t beat) {
    const uint32_t got = mem_read(bench);
    TB_CHECK(got == host_value(chip, beat), "chip %u beat %x reads %08x", chip, beat, got);
}

// A write lands in the chip and at the beat of MEM_ADDR, nowhere else, and MEM_ADDR is one
// further after it.
static void test_host_memory_write(Bench& bench) {
    for (unsigned n = 0; n < 4 * std::size(kHostBeats); n++) {
        const unsigned chip = n / std::size(kHostBeats);
        const uint32_t beat = kHostBeats[n % std::size(kHostBeats)];
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(chip, beat));
        TB_CHECK(bench.read(reg::HRAM_MEM_ADDR) == mem_at(chip, beat), "MEM_ADDR reads back %08x", bench.read(reg::HRAM_MEM_ADDR));
        mem_write(bench, host_value(chip, beat));
        const uint32_t next = (mem_at(chip, beat) + 1) & 0x1ffffff;
        TB_CHECK(bench.read(reg::HRAM_MEM_ADDR) == next, "MEM_ADDR is %08x after a write at chip %u beat %x",
                 bench.read(reg::HRAM_MEM_ADDR), chip, beat);
    }
    for (unsigned n = 0; n < 4 * std::size(kHostBeats); n++) {
        const unsigned chip = n / std::size(kHostBeats);
        const uint32_t beat = kHostBeats[n % std::size(kHostBeats)];
        const uint32_t stored = uint32_t(bench.chips.read(chip, beat * 4, 4));
        TB_CHECK(stored == host_value(chip, beat), "chip %u holds %08x at beat %x", chip, stored, beat);
    }
    for (unsigned chip : {1u, 3u})  // no test before this one writes to these two
        bench.chips.check_no_stray_bytes(chip, [](uint32_t at) {
            return std::find(std::begin(kHostBeats), std::end(kHostBeats), at / 4) != std::end(kHostBeats);
        });
}

// Reads give what was written; the address steps by itself, also from the last beat of a chip to
// the first of the next.
static void test_host_memory_read(Bench& bench) {
    for (unsigned chip = 0; chip < 4; chip++) {
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(chip, 0x1ff));
        check_mem_read(bench, chip, 0x1ff);
        check_mem_read(bench, chip, 0x200);
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(chip, kHostLast));
        check_mem_read(bench, chip, kHostLast);
        check_mem_read(bench, (chip + 1) % 4, 0);
    }
    bench.host_write(reg::HRAM_MEM_ADDR, mem_at(2, 0x400000));
    check_mem_read(bench, 2, 0x400000);
    check_mem_read(bench, 2, 0x400001);
}

// A read as the last beat of a longer burst gives the same beat and takes that much longer. A
// lead that would start before the 1 KiB page is cut at its start (the chips count bursts that leave
// their page).
static void test_host_memory_burst(Bench& bench) {
    unsigned clocks[2];
    const unsigned leads[] = {0, 200};
    for (unsigned i = 0; i < 2; i++) {
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(3, 0x3ff));
        bench.host_write(reg::HRAM_MEM_CTRL, reg::HRAM_MEM_READ | leads[i] << reg::HRAM_MEM_LEAD_SHIFT);
        clocks[i] = mem_wait(bench);
    }
    const unsigned extra = 200 * Bench::HRAM_HALF / Bench::HOST_HALF;  // 200 HyperRAM clocks in host clocks
    TB_CHECK(clocks[1] >= clocks[0] + extra - 4 && clocks[1] <= clocks[0] + extra + 4,
             "a read with 200 beats before it takes %u host clocks, one alone %u", clocks[1], clocks[0]);

    const uint32_t tail[] = {0x11112222, 0x33334444, 0x55556666};
    bench.host_write(reg::HRAM_MEM_ADDR, mem_at(3, 0x200));
    for (uint32_t value : tail) mem_write(bench, value);
    const unsigned tail_leads[] = {0, 1, 2, 3, 300, 511};
    for (unsigned n = 0; n < 3 * std::size(tail_leads); n++) {
        const unsigned lead = tail_leads[n / 3], k = n % 3;
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(3, 0x200 + k));
        const uint32_t got = mem_read(bench, lead);
        TB_CHECK(got == tail[k], "chip 3 beat %x with %u beats before it reads %08x", 0x200 + k, lead, got);
    }
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.err_row_overflow == 0, "a host read left its page (%u)", chip.err_row_overflow);
}

// An access sent while one is in flight is dropped: it changes nothing but the flag, which stays.
// MEM_CTRL written without the read bit starts nothing.
static void test_host_memory_dropped(Bench& bench) {
    bench.host_write(reg::HRAM_MEM_ADDR, mem_at(1, 0x10));
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == 0, "MEM_CTRL reads %x before anything was dropped", bench.read(reg::HRAM_MEM_CTRL));
    const uint32_t last_read = bench.read(reg::HRAM_MEM_DATA);
    bench.host_write(reg::HRAM_MEM_DATA, 0xaaaa0001);
    bench.host_write(reg::HRAM_MEM_DATA, 0xbbbb0002);
    bench.host_write(reg::HRAM_MEM_CTRL, reg::HRAM_MEM_READ);
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == (reg::HRAM_MEM_BUSY | reg::HRAM_MEM_DROPPED), "MEM_CTRL reads %x with a dropped access",
             bench.read(reg::HRAM_MEM_CTRL));
    mem_wait(bench);
    TB_CHECK(bench.read(reg::HRAM_MEM_ADDR) == mem_at(1, 0x11), "a dropped access moved MEM_ADDR to %08x", bench.read(reg::HRAM_MEM_ADDR));
    TB_CHECK(bench.read(reg::HRAM_MEM_DATA) == last_read, "a dropped read changed MEM_DATA to %08x", bench.read(reg::HRAM_MEM_DATA));
    TB_CHECK(bench.chips.read(1, 0x40, 8) == 0xaaaa0001, "chip 1 holds %016llx after a dropped write",
             (unsigned long long)bench.chips.read(1, 0x40, 8));
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == reg::HRAM_MEM_DROPPED, "the dropped flag does not stay");

    bench.host_write(reg::HRAM_MEM_CTRL, 0xfffffffe);
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == reg::HRAM_MEM_DROPPED && bench.read(reg::HRAM_MEM_ADDR) == mem_at(1, 0x11),
             "MEM_CTRL without the read bit started an access");
}

// The host reaches every chip while the core is held in reset.
static void test_host_memory(Bench& bench) {
    Vblock& dut = bench.dut;
    TB_CHECK(CORE(reset), "the host memory test needs the core in reset");
    test_host_memory_write(bench);
    test_host_memory_read(bench);
    test_host_memory_burst(bench);
    test_host_memory_dropped(bench);
}

// The capture settings reach the read path: CMD[1] places the capture pointers again (the chips
// are not ready meanwhile), and CFG1[13] takes the read data half a clock later, which here is
// wrong: every 16 bits read are the 16 bits before the ones asked for.
static void test_hram_capture(Bench& bench) {
    const uint64_t value = 0xfedcba9876543210ull;
    rdram_write(bench, 0x200, value);
    bench.host_write(reg::HRAM_CMD, reg::HRAM_CMD_RESYNC);
    bench.wait_hram_status(reg::HRAM_STATUS_READY, 0, "the chips to stop for the new capture pointers");
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the chips after the new capture pointers");
    TB_CHECK(rdram_read(bench, 0x200) == value, "RDRAM reads wrong after CMD[1]");

    bench.host_write(reg::HRAM_CFG1, reg::HRAM_CFG1_RESET | 1u << 13);
    bench.run(100);
    const uint64_t late = rdram_read(bench, 0x200);
    TB_CHECK(late >> 16 == (value & 0xffffffffffffull), "with CFG1[13] set RDRAM reads %016llx", (unsigned long long)late);
    bench.host_write(reg::HRAM_CFG1, reg::HRAM_CFG1_RESET);
    bench.run(100);
    TB_CHECK(rdram_read(bench, 0x200) == value, "RDRAM reads wrong with CFG1 back at its reset value");
}

// HRAM_STATUS[4]: with the memory clock stopped a long read on the RDRAM port overruns the read
// data FIFO. The flag stays until the block is reset, here by a lost PLL lock.
static void test_hram_overflow(Bench& bench) {
    Vblock& dut = bench.dut;
    TB_CHECK(!(bench.read(reg::HRAM_STATUS) & reg::HRAM_STATUS_OVERFLOW), "HRAM_STATUS shows lost read data before any was lost");
    rdram_start_read(bench, 0, 100);
    bench.mem_clock_stopped = true;
    bench.run(400 * 2 * Bench::MEM_HALF);
    bench.mem_clock_stopped = false;
    TB_CHECK(bench.read(reg::HRAM_STATUS) & reg::HRAM_STATUS_OVERFLOW, "HRAM_STATUS does not show the lost read data");

    dut.i_pll_locked = 0;
    bench.run(400);
    bench.rdram_open = false;
    dut.i_pll_locked = reg::PLLS_ALL;
    bench.wait_hram_status(reg::HRAM_STATUS_READY | reg::HRAM_STATUS_OVERFLOW, reg::HRAM_STATUS_READY, "the reset to clear the lost data flag");
}

// One request on the core's cartridge port, on the core clock; returns the word read.
static uint32_t cart_request(Bench& bench, bool read, uint32_t addr, uint32_t value) {
    Vblock& dut = bench.dut;
    bench.core_edge();
    CORE(sdram_Adr) = addr;
    CORE(sdram_dataWrite) = value;
    CORE(sdram_be) = 0xf;
    CORE(sdram_rnw) = read;
    CORE(sdram_ena) = 1;
    bench.cart_open = true;
    bench.core_edge();
    CORE(sdram_ena) = 0;
    for (unsigned i = 0; i < 200 && !CORE(sdram_done); i++) bench.core_edge();
    TB_CHECK(CORE(sdram_done), "the cartridge port did not answer a %s", read ? "read" : "write");
    const uint32_t answer = CORE(sdram_dataRead);
    bench.core_edge();
    bench.cart_open = false;
    return answer;
}

// A word through the core's cartridge port lands in the chip that holds the ROM and reads back.
static void test_cart_port(Bench& bench) {
    const uint32_t rom_0x40 = 0x1000040;
    cart_request(bench, false, rom_0x40, 0xcafe1234);
    const uint32_t read = cart_request(bench, true, rom_0x40, 0);
    TB_CHECK(read == 0xcafe1234, "cartridge port reads %08x", read);
    const uint32_t stored = uint32_t(bench.chips.read(2, 0x40, 4));
    TB_CHECK(stored == 0xcafe1234, "chip 2 holds %08x for ROM offset 0x40", stored);
}

// A request on one of the core's ports that arrives during a host access waits for its end and
// is then served; the host's read is not disturbed and no chip gets a command of its own from it.
static void test_host_memory_holds_core_ports(Bench& bench) {
    const uint32_t long_read = reg::HRAM_MEM_READ | 400u << reg::HRAM_MEM_LEAD_SHIFT;
    for (unsigned host_chip : {0u, 2u, 3u}) {
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(host_chip, 0x5ff));
        mem_write(bench, 0xc0de0000 + host_chip);
        const uint64_t rdram_value = 0x1122334455667700ull + host_chip;
        const uint32_t cart_value = 0x99aabb00 + host_chip, rom_0x80 = 0x1000080;
        std::array<unsigned, 4> reads, writes;
        for (unsigned c = 0; c < 4; c++) reads[c] = bench.chips[c].array_reads, writes[c] = bench.chips[c].array_writes;

        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(host_chip, 0x5ff));
        bench.host_write(reg::HRAM_MEM_CTRL, long_read);
        rdram_write(bench, 0x300, rdram_value);
        cart_request(bench, false, rom_0x80, cart_value);
        TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) & reg::HRAM_MEM_BUSY, "the host access ended before the core's requests were out");
        mem_wait(bench);
        TB_CHECK(bench.read(reg::HRAM_MEM_DATA) == 0xc0de0000 + host_chip, "host chip %u: the host read %08x with the core asking",
                 host_chip, bench.read(reg::HRAM_MEM_DATA));
        bench.run(2000);
        for (unsigned c = 0; c < 4; c++) {
            const unsigned expect_reads = reads[c] + (c == host_chip), expect_writes = writes[c] + (c == 0 || c == 2);
            TB_CHECK(bench.chips[c].array_reads == expect_reads && bench.chips[c].array_writes == expect_writes,
                     "host chip %u: chip %u saw %u reads and %u writes more", host_chip, c, bench.chips[c].array_reads - reads[c],
                     bench.chips[c].array_writes - writes[c]);
        }
        TB_CHECK(rdram_read(bench, 0x300) == rdram_value, "host chip %u: an RDRAM write during a host access is lost", host_chip);
        TB_CHECK(cart_request(bench, true, rom_0x80, 0) == cart_value, "host chip %u: a cartridge write during a host access is lost", host_chip);
    }
}

// STATUS[3] follows the core's memory_quiet and leaves the rumble bits beside it alone.
static void test_mem_quiet(Bench& bench) {
    Vblock& dut = bench.dut;
    CORE(rumble) = 0x9;
    for (unsigned quiet : {1u, 0u, 1u, 0u}) {
        CORE(memory_quiet) = quiet;
        bench.run(200);
        const uint32_t status = bench.read(reg::STATUS);
        TB_CHECK(bool(status & reg::STATUS_MEM_QUIET) == bool(quiet) && ((status >> reg::STATUS_RUMBLE_SHIFT) & 0xf) == 0x9,
                 "STATUS is %08x with the core's memory_quiet at %u and rumble 9", status, quiet);
    }
}

// The core's debug ports read at their documented places, with every bit both ways.
static void test_debug_ports(Bench& bench) {
    Vblock& dut = bench.dut;
    for (uint32_t flip : {0u, ~0u}) {
        const uint32_t pc = 0x80246810 ^ flip, ss = (0x2e ^ flip) & reg::DBG_SS_CORE_MASK, req = 0xbeef1234 ^ flip;
        const uint32_t mux = (0xa5c3 ^ flip) & 0xffff, sdr = (0x6b17 ^ flip) & 0xffff;
        CORE(debug_pc) = pc;
        CORE(debug_ss) = ss;
        CORE(debug_ss_cnt) = req;
        CORE(debug_mux) = mux;
        CORE(debug_sdr) = sdr;
        bench.run(200);
        TB_CHECK(bench.read(reg::DBG_PC) == pc, "DBG_PC reads %08x, the core shows %08x", bench.read(reg::DBG_PC), pc);
        TB_CHECK((bench.read(reg::DBG_SS) & 0xffff) == ss, "DBG_SS reads %08x, the core shows %02x", bench.read(reg::DBG_SS), ss);
        TB_CHECK(bench.read(reg::DBG_REQ) == req, "DBG_REQ reads %08x, the core shows %08x", bench.read(reg::DBG_REQ), req);
        TB_CHECK(bench.read(reg::DBG_MUX) == (sdr << 16 | mux), "DBG_MUX reads %08x, the core shows %04x and %04x",
                 bench.read(reg::DBG_MUX), sdr, mux);
    }
}

// The RDRAM port levels in DBG_SS that were seen set in any of `samples` reads. The port's busy
// and data lines come and go, so one read does not show them. The first reads are left out: the
// register is still on its way from what the port showed before.
static uint32_t rdram_levels_seen(Bench& bench, unsigned samples) {
    uint32_t seen = 0;
    bench.run(8 * Bench::HOST_HALF);
    for (unsigned i = 0; i < samples; i++) {
        bench.host_edge();
        seen |= bench.read(reg::DBG_SS) & reg::DBG_SS_RDRAM_MASK;
    }
    return seen;
}

// DBG_SS shows the four lines of the RDRAM port and counts the clocks it was busy. The port is
// kept asking, as DDR3Mux does with a full queue: first writes (of what word 0x123 holds), then
// reads.
static void test_debug_rdram_port(Bench& bench) {
    Vblock& dut = bench.dut;
    TB_CHECK(rdram_levels_seen(bench, 20) == 0, "DBG_SS shows the idle RDRAM port as %x", rdram_levels_seen(bench, 20));
    const uint32_t busy_clocks = bench.read(reg::DBG_SS) >> reg::DBG_SS_BUSY_CLOCKS_SHIFT;
    bench.mem_edge();
    CORE(ddr3_ADDR) = 0x6000000 | 0x123;
    CORE(ddr3_DIN) = bench.chips.read(0, 0x123 * 8, 8);
    CORE(ddr3_BE) = 0xff;
    CORE(ddr3_BURSTCNT) = 1;
    CORE(ddr3_WE) = 1;
    const uint32_t writing = rdram_levels_seen(bench, 200);
    bench.mem_edge();
    CORE(ddr3_WE) = 0;
    CORE(ddr3_RD) = 1;
    bench.rdram_open = true;
    const uint32_t reading = rdram_levels_seen(bench, 200);
    bench.mem_edge();
    CORE(ddr3_RD) = 0;
    bench.run(8000);  // the queued reads answer
    bench.rdram_open = false;
    TB_CHECK(writing == (reg::DBG_SS_RDRAM_BUSY | reg::DBG_SS_RDRAM_WE), "DBG_SS shows %x while the RDRAM port writes", writing);
    TB_CHECK(reading == (reg::DBG_SS_RDRAM_BUSY | reg::DBG_SS_RDRAM_RD | reg::DBG_SS_RDRAM_DATA),
             "DBG_SS shows %x while the RDRAM port reads", reading);
    TB_CHECK(bench.read(reg::DBG_SS) >> reg::DBG_SS_BUSY_CLOCKS_SHIFT > busy_clocks, "DBG_SS does not count the busy clocks");
}

// DBG_MEM: the RDRAM adapter idle, one more command to chip 0 after a write, and the chips on
// loan while a host access runs.
static void test_debug_mem(Bench& bench) {
    const uint32_t state_bits = reg::DBG_MEM_RDRAM_MASK | reg::DBG_MEM_HOST | reg::DBG_MEM_WAITING;
    const uint32_t idle = bench.read(reg::DBG_MEM);
    TB_CHECK((idle & state_bits) == reg::DBG_MEM_RDRAM_FIFO_EMPTY, "DBG_MEM reads %08x with the memory idle", idle);
    rdram_write(bench, 0x123, bench.chips.read(0, 0x123 * 8, 8));
    bench.run(2000);
    const uint32_t commands = (bench.read(reg::DBG_MEM) - idle) & reg::DBG_MEM_COMMANDS_MASK;
    TB_CHECK(commands == 1, "DBG_MEM counts %u commands for one RDRAM write", commands);

    bench.host_write(reg::HRAM_MEM_ADDR, mem_at(3, 0x3ff));
    bench.host_write(reg::HRAM_MEM_CTRL, reg::HRAM_MEM_READ | 255u << reg::HRAM_MEM_LEAD_SHIFT);
    bench.run(600);
    TB_CHECK(bench.read(reg::DBG_MEM) & reg::DBG_MEM_HOST, "DBG_MEM does not show the chips on loan to the host");
    mem_wait(bench);
    bench.run(200);
    TB_CHECK(!(bench.read(reg::DBG_MEM) & reg::DBG_MEM_HOST), "DBG_MEM shows the chips on loan after the host access");
}

// Entry `index` of the PC trace, with the trace stopped.
static uint32_t trace_entry(Bench& bench, unsigned index) {
    bench.write(reg::TRACE_CTL, reg::TRACE_CTL_STOP | index);
    bench.run(200);
    return bench.read(reg::DBG_TRACE);
}

// The PC trace records what the core shows on debug_pc from the release of the core's reset on,
// TRACE_CTL selects the entry and stops it, and a core reset empties it.
static void test_debug_trace(Bench& bench) {
    Vblock& dut = bench.dut;
    const uint32_t pcs[] = {0x80000400, 0x80000404, 0xa4000040, 0x80001000};
    const unsigned count = std::size(pcs);
    bench.write(reg::CTRL, reg::CTRL_RESET);
    bench.write(reg::TRACE_CTL, 0);
    for (uint32_t pc : pcs) {
        CORE(debug_pc) = pc;
        bench.write(reg::CTRL, 0);  // the first of these releases the core
        bench.run(200);
    }
    for (unsigned i = 0; i < count; i++)
        TB_CHECK(trace_entry(bench, i) == pcs[i], "trace entry %u reads %08x, expected %08x", i, trace_entry(bench, i), pcs[i]);
    CORE(debug_pc) = 0x80002000;  // not recorded: the trace is stopped
    bench.run(200);
    for (unsigned past : {count, count + 1, 1023u})
        TB_CHECK(trace_entry(bench, past) == ~0u, "trace entry %u, past the end, reads %08x", past, trace_entry(bench, past));

    bench.write(reg::CTRL, reg::CTRL_RESET);
    bench.run(200);
    TB_CHECK(trace_entry(bench, 0) == ~0u, "the trace still holds %08x after a core reset", trace_entry(bench, 0));
    bench.write(reg::TRACE_CTL, 0);
    bench.write(reg::CTRL, 0);
}

static void test_debug(Bench& bench) {
    test_debug_ports(bench);
    test_debug_rdram_port(bench);
    test_debug_mem(bench);
    test_debug_trace(bench);
}

// The host port, both core ports and the chips after a reset that cut a host access.
static void check_memory_works(Bench& bench, uint32_t value) {
    for (unsigned n = 0; n < 2; n++) {
        bench.host_write(reg::HRAM_MEM_ADDR, mem_at(1, 0x40));
        if (n == 0) mem_write(bench, value);
    }
    const uint32_t got = mem_read(bench);
    TB_CHECK(got == value, "the host reads %08x after a reset during a host access, expected %08x", got, value);
    test_rdram_port(bench);
    test_cart_port(bench);
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.total_errors() == 0, "a chip saw %u protocol violations after a reset during a host access", chip.total_errors());
}

// The PLL loses lock `ticks` ticks after the register write that starts a host memory access.
// Both sides of the host port reset: nothing is left busy or dropped, and the memory works.
static void lose_lock_during_host_access(Bench& bench, unsigned start_reg, uint32_t start_data, unsigned ticks) {
    bench.host_write(reg::HRAM_MEM_ADDR, mem_at(3, 0x3ff));
    bench.start_write(start_reg, start_data);
    bench.run(ticks);
    bench.dut.i_pll_locked = 0;
    bench.run(400);
    bench.dut.i_pll_locked = reg::PLLS_ALL;
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the chips after a lock loss during a host access");
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == 0 && bench.read(reg::HRAM_MEM_ADDR) == 0,
             "%u ticks into a host access: MEM_CTRL is %x and MEM_ADDR %08x after the reset", ticks, bench.read(reg::HRAM_MEM_CTRL),
             bench.read(reg::HRAM_MEM_ADDR));
    check_memory_works(bench, 0x51ed0000 + ticks);
}

// A write takes about 30 HyperRAM clocks, the read with 255 beats before it about 280.
static void test_lock_loss_during_host_access(Bench& bench) {
    const uint32_t long_read = reg::HRAM_MEM_READ | 255u << reg::HRAM_MEM_LEAD_SHIFT;
    for (unsigned ticks : {0u, 20u, 45u, 70u, 100u, 140u, 200u, 300u, 450u})
        lose_lock_during_host_access(bench, reg::HRAM_MEM_DATA, 0xdead0000 + ticks, ticks);
    for (unsigned ticks : {0u, 50u, 150u, 400u, 1000u, 2000u, 3000u, 3600u, 4000u})
        lose_lock_during_host_access(bench, reg::HRAM_MEM_CTRL, long_read, ticks);
}

// After the lock was lost and came back, both memory ports work again and the chips saw nothing
// in the whole run that their protocol forbids.
static void test_memory_at_end(Bench& bench) {
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the chips after the lock losses");
    TB_CHECK(bench.read(reg::HRAM_MEM_CTRL) == 0 && bench.read(reg::HRAM_MEM_ADDR) == 0, "a reset does not clear the host memory registers");
    test_rdram_port(bench);
    test_cart_port(bench);
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.total_errors() == 0, "a chip saw %u protocol violations (tcph %u)", chip.total_errors(), chip.err_tcph);
}

// Any PLL without lock holds the block in reset, and STATUS shows which are locked.
static void test_each_pll(Bench& bench) {
    Vblock& dut = bench.dut;
    bench.write(reg::CTRL, 0);
    bench.run(100);
    for (uint32_t locked = 0; locked < reg::PLLS_ALL; locked++) {
        dut.i_pll_locked = locked;
        bench.run(600);
        TB_CHECK(CORE(reset), "the core runs with PLL locks %x", locked);
        TB_CHECK(bench.read(reg::STATUS) == locked << reg::STATUS_PLLS_SHIFT, "STATUS is %08x with PLL locks %x", bench.read(reg::STATUS), locked);
        TB_CHECK(bench.read(reg::HRAM_STATUS) == 0, "HRAM_STATUS is %x with PLL locks %x", bench.read(reg::HRAM_STATUS), locked);
        dut.i_pll_locked = reg::PLLS_ALL;
        bench.run(1500);
        TB_CHECK((bench.read(reg::STATUS) >> reg::STATUS_PLLS_SHIFT) == reg::PLLS_ALL && (bench.read(reg::STATUS) & reg::STATUS_LOCKED),
                 "STATUS is %08x with all PLLs locked", bench.read(reg::STATUS));
    }
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the chips after the single lock losses");
}

// The PLL loses lock `ticks_into_write` ticks after a PIF write was sent. Everything resets, nothing
// is delivered once the lock is gone, and the next writes arrive once each.
static void lose_lock_during_write(Bench& bench, unsigned ticks_into_write) {
    Vblock& dut = bench.dut;
    bench.write(reg::PAD0, 0x2000);
    bench.write(reg::CTRL, 0);
    bench.run(100);
    TB_CHECK(CORE(pad_A) == 1 && !CORE(reset), "setup for the lock loss failed");

    bench.start_write(reg::PIF_DATA, 0xdead0000);
    bench.run(ticks_into_write);
    dut.i_pll_locked = 0;
    bench.run(100);
    bench.pif_writes.clear();
    bench.run(600);
    TB_CHECK(CORE(reset) && CORE(pad_A) == 0, "losing the PLL lock did not reset the registers");
    dut.i_pll_locked = reg::PLLS_ALL;
    bench.run(1500);
    TB_CHECK(bench.pif_writes.empty(), "a PIF write came out after the lock was lost (%zu)", bench.pif_writes.size());
    TB_CHECK((bench.read(reg::STATUS) & reg::STATUS_FLAGS) == reg::STATUS_LOCKED, "STATUS after the lock came back is %x", bench.read(reg::STATUS) & reg::STATUS_FLAGS);

    bench.write(reg::PIF_DATA, 0x55555555);
    bench.write(reg::PAD0 + 4, 0x1000);
    bench.run(300);
    TB_CHECK(bench.pif_writes == std::vector<PifWrite>({{0x000, 0x55555555}}), "PIF write after the lock loss: %zu seen",
             bench.pif_writes.size());
    TB_CHECK(CORE(pad_B) == 2 && CORE(pad_A) == 0, "pad write after the lock loss did not arrive");
}

// The lock comes back and software writes `ticks_after_lock` ticks later, while one or both sides
// may still be in reset. The write is lost or arrives once, never twice; if STATUS showed the lock
// when it was sent it must arrive. The write after it always arrives, at the address that follows.
// Returns whether STATUS showed the lock.
static bool write_during_reset_release(Bench& bench, unsigned ticks_after_lock) {
    Vblock& dut = bench.dut;
    dut.i_pll_locked = 0;
    bench.run(400);
    dut.i_pll_locked = reg::PLLS_ALL;
    bench.pif_writes.clear();
    bench.run(ticks_after_lock);
    const bool lock_shown = bench.read(reg::STATUS) & reg::STATUS_LOCKED;
    bench.start_write(reg::PIF_DATA, 0x11110000 + ticks_after_lock);
    bench.run(1500);
    const size_t first = bench.pif_writes.size();
    TB_CHECK(first <= 1, "offset %u: the early write arrived %zu times", ticks_after_lock, first);
    TB_CHECK(first == 1 || !lock_shown, "offset %u: STATUS showed the lock but the write was lost", ticks_after_lock);
    TB_CHECK((bench.read(reg::STATUS) & reg::STATUS_FLAGS) == reg::STATUS_LOCKED, "offset %u: STATUS is %x", ticks_after_lock, bench.read(reg::STATUS) & reg::STATUS_FLAGS);

    bench.write(reg::PIF_DATA, 0x22220000);
    bench.run(300);
    TB_CHECK(bench.pif_writes.size() == first + 1 && bench.pif_writes.back() == PifWrite({unsigned(first), 0x22220000}),
             "offset %u: the write after the early one did not arrive once at address %zu", ticks_after_lock, first);
    return lock_shown;
}

static void test_lock_loss(Bench& bench) {
    for (unsigned ticks = 0; ticks < 260; ticks += 7) lose_lock_during_write(bench, ticks);
    unsigned lost = 0, shown = 0;
    for (unsigned ticks = 0; ticks < 400; ticks += 3) {
        shown += write_during_reset_release(bench, ticks);
        lost += bench.pif_writes.size() == 1;
    }
    TB_CHECK(lost > 3, "no write fell into the reset window (%u), the sweep does not cover it", lost);
    TB_CHECK(shown > 0, "no write was sent with the lock shown in STATUS (%u), the sweep does not cover it", shown);
}

int main() {
    test_absent_chip();
    Bench bench;
    bench.reset();
    test_core_wiring(bench);
    test_hram_setup(bench);
    test_hram_config(bench);
    test_rdram_port(bench);
    test_cart_port(bench);
    test_host_memory(bench);
    test_host_memory_holds_core_ports(bench);
    test_hram_capture(bench);
    test_hram_overflow(bench);
    test_window(bench);
    test_fields(bench);
    test_pif(bench);
    test_video(bench);
    test_audio(bench);
    test_mem_quiet(bench);
    test_debug(bench);
    test_lock_loss_during_host_access(bench);
    test_each_pll(bench);
    test_lock_loss(bench);
    test_memory_at_end(bench);
    std::printf("PASS %u ticks\n", bench.tick);
    return 0;
}
