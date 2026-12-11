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
//   - HRAM_STATUS shows lost RDRAM read data, and a reset clears that
//   - neither memory port answers when nothing was asked, also not after a reset
//   - reset: the core is held until software releases it; losing the PLL lock at any point of a
//     write resets both sides and delivers nothing afterwards; a write sent once STATUS shows the
//     lock arrives exactly once
#include "Vblock.h"
#include "Vblock___024root.h"
#include "hram4_pads.h"
#include "r2_n64_regmap.h"

#include <array>
#include <functional>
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
    static constexpr unsigned HOST_HALF = 15, VID_HALF = 31, CORE_HALF = 24, MEM_HALF = 12, HRAM_HALF = 7;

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
        if (tick % 16 == 0) dut.i_clk_93 = !dut.i_clk_93;
        if (tick % MEM_HALF == 0 && !mem_clock_stopped) dut.i_clk_2x = !dut.i_clk_2x;
    }

    // host 100 MHz; video and HyperRAM have no relation to the core clocks
    void step() {
        tick++;
        const bool core_rises = tick % 48 == 24;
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
        dut.i_pll_locked = 1;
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
    dut.i_pll_locked = 1;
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

// After the lock was lost and came back, both memory ports work again and the chips saw nothing
// in the whole run that their protocol forbids.
static void test_memory_at_end(Bench& bench) {
    bench.wait_hram_status(reg::HRAM_STATUS_READY, reg::HRAM_STATUS_READY, "the chips after the lock losses");
    test_rdram_port(bench);
    test_cart_port(bench);
    for (const HramPsramChip& chip : bench.chips)
        TB_CHECK(chip.total_errors() == 0, "a chip saw %u protocol violations (tcph %u)", chip.total_errors(), chip.err_tcph);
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
    dut.i_pll_locked = 1;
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
    dut.i_pll_locked = 1;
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
    test_hram_capture(bench);
    test_hram_overflow(bench);
    test_window(bench);
    test_fields(bench);
    test_pif(bench);
    test_video(bench);
    test_audio(bench);
    test_lock_loss(bench);
    test_memory_at_end(bench);
    std::printf("PASS %u ticks\n", bench.tick);
    return 0;
}
