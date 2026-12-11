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
//   - reset: the core is held until software releases it; losing the PLL lock at any point of a
//     write resets both sides and delivers nothing afterwards; a write sent once STATUS shows the
//     lock arrives exactly once
#include "Vblock.h"
#include "Vblock___024root.h"
#include "r2_n64_regmap.h"
#include "ram_model.h"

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

    // Ticks per half period of the two clocks the tests wait on.
    static constexpr unsigned HOST_HALF = 15, VID_HALF = 31;

    // host 100 MHz, core clocks 62.5 / 93.75 / 125 MHz with shared edges, video unrelated
    void step() {
        tick++;
        const bool core_rises = tick % 48 == 24;
        if (tick % HOST_HALF == 0) dut.i_clk_host = !dut.i_clk_host;
        if (tick % 24 == 0) dut.i_clk_1x = !dut.i_clk_1x;
        if (tick % 16 == 0) dut.i_clk_93 = !dut.i_clk_93;
        if (tick % 12 == 0) dut.i_clk_2x = !dut.i_clk_2x;
        if (tick % VID_HALF == 0) dut.i_clk_vid = !dut.i_clk_vid;
        dut.eval();
        if (core_rises && CORE(pifrom_wren)) pif_writes.push_back({CORE(pifrom_wraddress), CORE(pifrom_wrdata)});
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
    for (unsigned addr : {0x100u, 0x300u, 0x304u, 0x800u, 0xf00u})
        TB_CHECK(bench.read(addr) == 0, "read at %03x gives %08x, the block must not answer there", addr, bench.read(addr));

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
    Bench bench;
    bench.reset();
    test_core_wiring(bench);
    test_window(bench);
    test_fields(bench);
    test_pif(bench);
    test_video(bench);
    test_audio(bench);
    test_lock_loss(bench);
    std::printf("PASS %u ticks\n", bench.tick);
    return 0;
}
