// n64_hram4 against four chip models (hram_psram_model.h): the four chips are driven at the same
// time with random bursts and every beat read is compared with what was written.
//
// What is checked:
//   - each chip is reset and gets MR0, MR4 and MR8 before its first command
//   - writes with byte strobes and reads of 1 to 256 beats, at both ends of a 1 KiB page, in the first
//     and the last page, with commands waiting so that one starts right behind the other
//   - read beats come in order and only as many as were asked for
//   - the chips never see a protocol violation (the model counts them)
//   - at the end the chip memories hold exactly what the test wrote: every beat written has its
//     value and every other byte is still 0
//   - mode register read and write (one answer per read, a write reaches the chips asked and no
//     other), and a re-init while commands and a mode register read wait: nothing is taken until
//     the chips are set up again
//   - CS# stays low for two clocks after the last clock of a read
#include "Vhram4.h"
#include "hram4_pads.h"

#include <algorithm>
#include <array>
#include <deque>
#include <map>

#ifndef TB_CAP_PHASE
#define TB_CAP_PHASE 1
#endif
#ifndef TB_CAP_DLY
#define TB_CAP_DLY 7
#endif
// Latencies in clocks and the mode register values that set the chips to them.
#ifndef TB_RLAT
#define TB_RLAT 7
#define TB_MR0 0x30  // fixed latency, RLC 7
#define TB_WLAT 7
#define TB_MR4 0x20  // WLC 7
#define TB_TCPH 4
#endif

static const unsigned kChips = 4;
static const unsigned kPageBeats = 256;
static const unsigned kPages = 32768;

struct Beat {
    uint32_t data;
    unsigned strb;
};

// One chip's side of the test: the command on offer, the write beats the engine has yet to take
// and the read beats that must still come.
struct Port {
    bool valid = false, we = false;
    unsigned addr = 0, beats = 0, idle = 0;
    std::vector<Beat> offered;
    std::deque<Beat> write_queue;
    std::deque<uint32_t> expected;
    std::map<unsigned, uint32_t> shadow;  // beat -> value; a beat never written is 0
    unsigned commands = 0, full_pages = 0, back_to_back = 0, waited = 0;

    bool busy() const { return valid || !expected.empty() || !write_queue.empty(); }
};

struct Bench {
    Vhram4 dut;
    Hram4Chips chips;
    std::array<Port, kChips> ports;
    Rng rng;
    uint64_t cycle = 0;
    unsigned mr_valid = 0;
    std::array<unsigned, kChips> mr_data{}, mr_answers{}, read_tail{};

    Bench() {
        dut.i_rst = dut.i_rst_cap = 1;
        dut.i_cfg_mr0 = TB_MR0;
        dut.i_cfg_mr4 = TB_MR4;
        dut.i_cfg_mr8 = 0x43;  // x16
        dut.i_cfg_rlat = TB_RLAT;
        dut.i_cfg_wlat = TB_WLAT;
        dut.i_cfg_tcph = TB_TCPH;
        dut.i_cfg_cap_dly = TB_CAP_DLY;
    }

    // One clock of i_clk in quarters; the capture clock trails by TB_CAP_PHASE quarters and the
    // chips' outputs change at its rising edge.
    void clock() {
        for (int q = 0; q < 4; q++) {
            if (q == TB_CAP_PHASE) HRAM4_PADS_IN(dut, i_pad_, chips);
            dut.i_clk = q < 2;
            dut.i_clk_cap = ((q - TB_CAP_PHASE + 4) & 3) < 2;
            dut.eval();
        }
        cycle++;
    }

    // The last read beat needs CS# low for two more clocks after the clock stops.
    void check_read_tail(unsigned c, const HramPinInputs& in) {
        const bool reading = !dut.i_rst && chips[c].cs_prev_low && chips[c].is_read_cmd();
        if (in.cs_op0_n && reading) TB_CHECK(read_tail[c] >= 2, "chip %u: CS# rises %u clocks after a read's last clock", c, read_tail[c]);
        read_tail[c] = (!in.cs_op0_n && !in.clk_active) ? read_tail[c] + 1 : 0;
    }

    void check_read(unsigned c) {
        Port& p = ports[c];
        TB_CHECK(!p.expected.empty(), "chip %u: a read beat nobody asked for (%08x)", c, dut.o_rdata[c]);
        TB_CHECK(dut.o_rdata[c] == p.expected.front(), "chip %u cycle %llu: read %08x, expected %08x", c,
                 (unsigned long long)cycle, dut.o_rdata[c], p.expected.front());
        p.expected.pop_front();
    }

    void taken(unsigned c) {
        Port& p = ports[c];
        p.commands++;
        p.full_pages += p.beats == kPageBeats;
        p.back_to_back += p.waited >= 3;  // it waited for the one before, so it starts right behind it
        for (unsigned i = 0; i < p.beats; i++) {
            if (!p.we) {
                const auto written = p.shadow.find(p.addr + i);
                p.expected.push_back(written == p.shadow.end() ? 0 : written->second);
                continue;
            }
            const Beat& b = p.offered[i];
            const uint32_t mask = uint32_t(byte_mask(b.strb));
            uint32_t& stored = p.shadow[p.addr + i];
            stored = (stored & ~mask) | (b.data & mask);
            p.write_queue.push_back(b);
        }
        p.valid = false;
        p.waited = 0;
    }

    void drive(unsigned c) {
        const Port& p = ports[c];
        const Beat next = p.write_queue.empty() ? Beat{uint32_t(rng.bits(32)), unsigned(rng.bits(4))} : p.write_queue.front();
        dut.i_wdata[c] = next.data;
        dut.i_wstrb = (dut.i_wstrb & ~(0xfu << (4 * c))) | (next.strb << (4 * c));
        dut.i_cmd_valid = (dut.i_cmd_valid & ~(1u << c)) | (unsigned(p.valid) << c);
        dut.i_cmd_we = (dut.i_cmd_we & ~(1u << c)) | (unsigned(p.we) << c);
        dut.i_cmd_beats = (dut.i_cmd_beats & ~(uint64_t(0x3ff) << (10 * c))) | (uint64_t(p.beats) << (10 * c));
        for (unsigned bit = 0; bit < 24; bit++) {
            const unsigned at = 24 * c + bit;
            const uint32_t one = 1u << (at % 32);
            dut.i_cmd_addr[at / 32] = (dut.i_cmd_addr[at / 32] & ~one) | (((p.addr >> bit) & 1) ? one : 0);
        }
    }

    void step() {
        dut.eval();
        const unsigned ready = dut.o_cmd_ready, wnext = dut.o_wnext, rvalid = dut.o_rvalid;
        mr_valid = dut.o_mr_rvalid;
        TB_CHECK(((ready | dut.o_mr_ready) & ~dut.o_init_done) == 0, "a chip takes work before it is set up (%x, %x, %x)", ready,
                 dut.o_mr_ready, dut.o_init_done);
        const Hram4PadsOut pads = HRAM4_PADS_OUT(dut, o_pad_);
        for (unsigned c = 0; c < kChips; c++) {
            if ((rvalid >> c) & 1) check_read(c);
            if ((mr_valid >> c) & 1) mode_register_answer(c);
            check_read_tail(c, pads.chip(c));
        }
        chips.tick(pads);
        clock();
        for (unsigned c = 0; c < kChips; c++) after_clock(c, (wnext >> c) & 1, (ready >> c) & 1);
    }

    void mode_register_answer(unsigned c) {
        mr_data[c] = (dut.o_mr_rdata >> (8 * c)) & 0xff;
        mr_answers[c]++;
    }

    // What the engine did at the clock edge, and the port's inputs for the next clock.
    void after_clock(unsigned c, bool wnext, bool ready) {
        Port& p = ports[c];
        p.waited += p.valid;
        if (wnext) {
            TB_CHECK(!p.write_queue.empty(), "chip %u: the engine asks for a write beat it was not given", c);
            p.write_queue.pop_front();
        }
        if (p.valid && ready) taken(c);
        drive(c);
    }

    void run(unsigned cycles) {
        for (unsigned i = 0; i < cycles; i++) step();
    }

    void reset() {
        run(8);
        dut.i_rst = dut.i_rst_cap = 0;
        for (unsigned i = 0; i < 2000 && dut.o_init_done != 0xf; i++) step();
        TB_CHECK(dut.o_init_done == 0xf, "init did not finish (%x)", dut.o_init_done);
    }

    // A random burst: pages at both ends of the chip and a few between, lengths from one beat to
    // the whole page, often touching a page end.
    void offer(unsigned c) {
        Port& p = ports[c];
        static const unsigned pages[] = {0, 1, kPages - 1, 4097, 9000, kPages, 2 * kPages - 1};
        static const unsigned lengths[] = {1, 1, 2, 2, 3, 8, 17, 64, 200, kPageBeats};
        p.beats = lengths[rng.bits(16) % std::size(lengths)];
        unsigned first = rng.bits(16) % (kPageBeats - p.beats + 1);
        if (rng.chance(30)) first = 0;
        if (rng.chance(30)) first = kPageBeats - p.beats;
        p.addr = pages[rng.bits(16) % std::size(pages)] * kPageBeats + first;
        p.we = rng.chance(50);
        p.offered.clear();
        for (unsigned i = 0; p.we && i < p.beats; i++)
            p.offered.push_back({uint32_t(rng.bits(32)), rng.chance(50) ? 0xfu : unsigned(rng.bits(4))});
        p.valid = true;
    }

    bool quiet() const {
        return std::none_of(ports.begin(), ports.end(), [](const Port& p) { return p.busy(); });
    }

    void offer_idle_ports() {
        for (unsigned c = 0; c < kChips; c++)
            if (!ports[c].valid) offer(c);
    }

    void settle() {
        for (unsigned i = 0; i < 2000 && !quiet(); i++) step();
        TB_CHECK(quiet(), "commands or read beats are still open");
        run(60);
    }

    void mode_register_ask(unsigned chips_mask, bool we, unsigned addr, unsigned data) {
        dut.i_mr_req = chips_mask;
        dut.i_mr_we = we;
        dut.i_mr_addr = addr;
        dut.i_mr_wdata = data;
        mr_answers.fill(0);
    }

    // One clock with a mode register access on offer; a chip that takes it is not asked again.
    void mode_register_step() {
        dut.eval();
        const unsigned ready = dut.o_mr_ready;
        step();
        dut.i_mr_req &= ~ready;
    }

    // Every chip asked took the access once, and a read was answered once.
    void mode_register_finish(unsigned chips_mask, bool we) {
        for (unsigned i = 0; i < 4000 && dut.i_mr_req; i++) mode_register_step();
        TB_CHECK(dut.i_mr_req == 0, "mode register access was not taken (%x left)", dut.i_mr_req);
        run(100);
        for (unsigned c = 0; c < kChips; c++) {
            const unsigned expected = !we && ((chips_mask >> c) & 1);
            TB_CHECK(mr_answers[c] == expected, "chip %u: %u mode register answers, expected %u", c, mr_answers[c], expected);
        }
    }

    void mode_register(unsigned chips_mask, bool we, unsigned addr, unsigned data) {
        mode_register_ask(chips_mask, we, addr, data);
        mode_register_finish(chips_mask, we);
    }
};

static void test_random(Bench& bench, unsigned cycles) {
    for (unsigned i = 0; i < cycles; i++) {
        for (unsigned c = 0; c < kChips; c++) {
            Port& p = bench.ports[c];
            if (p.valid) continue;
            if (p.idle) p.idle--;
            else {
                bench.offer(c);
                p.idle = bench.rng.chance(60) ? 0 : unsigned(bench.rng.bits(6));
            }
        }
        bench.step();
    }
    bench.settle();
}

// Every chip was reset `resets` times and holds the configured mode registers.
static void check_setup(const Bench& bench, unsigned resets) {
    for (unsigned c = 0; c < kChips; c++) {
        const HramPsramChip& chip = bench.chips[c];
        TB_CHECK(chip.reset_count == resets, "chip %u was reset %u times, expected %u", c, chip.reset_count, resets);
        TB_CHECK(chip.mr[0] == TB_MR0 && chip.mr[4] == TB_MR4 && chip.mr[8] == 0x43,
                 "chip %u: mode registers are %02x %02x %02x", c, chip.mr[0], chip.mr[4], chip.mr[8]);
    }
}

// MR1 holds the vendor code and, in the model, the chip's number.
static void check_mr1_answers(const Bench& bench) {
    for (unsigned c = 0; c < kChips; c++)
        TB_CHECK(bench.mr_data[c] == (0x8du | (c << 5)), "chip %u: MR1 reads %02x", c, bench.mr_data[c]);
}

// MR4 of every chip, in the chip and as a mode register read gives it: `written` in the chips of
// `chips_mask`, the value from the set-up in the others.
static void check_mr4(Bench& bench, unsigned chips_mask, unsigned written) {
    bench.mode_register(0xf, false, 4, 0);
    for (unsigned c = 0; c < kChips; c++) {
        const unsigned expected = ((chips_mask >> c) & 1) ? written : TB_MR4;
        TB_CHECK(bench.chips[c].mr[4] == expected && bench.mr_data[c] == expected,
                 "chip %u: MR4 is %02x and reads %02x, expected %02x", c, bench.chips[c].mr[4], bench.mr_data[c], expected);
    }
}

// A write goes to the chips asked and to no other. The value written differs from the set-up's
// in the refresh bits only, so the write latency stays.
static void test_mode_registers(Bench& bench) {
    bench.mode_register(0xf, false, 1, 0);
    check_mr1_answers(bench);
    bench.mode_register(0x5, true, 4, TB_MR4 | 0x08);
    check_mr4(bench, 0x5, TB_MR4 | 0x08);
    bench.mode_register(0x5, true, 4, TB_MR4);
    check_mr4(bench, 0, TB_MR4);
}

// A re-init with commands on offer: they wait, every chip is reset once more and set up again.
static void test_reinit(Bench& bench) {
    bench.offer_idle_ports();
    bench.run(3);
    bench.mode_register_ask(0xf, false, 1, 0);
    bench.dut.i_reinit = 1;
    bench.mode_register_step();
    bench.dut.i_reinit = 0;
    bench.mode_register_step();
    TB_CHECK(bench.dut.o_init_done == 0, "init_done stays up through a re-init (%x)", bench.dut.o_init_done);
    for (unsigned i = 0; i < 2000 && bench.dut.o_init_done != 0xf; i++) {
        bench.offer_idle_ports();
        bench.mode_register_step();
    }
    TB_CHECK(bench.dut.o_init_done == 0xf, "re-init did not finish with commands waiting");
    bench.mode_register_finish(0xf, false);  // the read that waited through it
    check_mr1_answers(bench);
    check_setup(bench, 2);
    bench.settle();
}

static void check_chips(const Bench& bench) {
    for (unsigned c = 0; c < kChips; c++) {
        const HramPsramChip& chip = bench.chips[c];
        const Port& p = bench.ports[c];
        TB_CHECK(chip.total_errors() == 0, "chip %u saw %u protocol violations (tcph %u, tcem %u, page %u, x16 %u, cmd %u, reset %u)",
                 c, chip.total_errors(), chip.err_tcph, chip.err_tcem, chip.err_row_overflow, chip.err_not_x16,
                 chip.err_bad_cmd, chip.err_not_reset);
        for (const auto& [beat, value] : p.shadow) {
            const uint32_t stored = uint32_t(bench.chips.read(c, beat * 4, 4));
            TB_CHECK(stored == value, "chip %u beat %u holds %08x, expected %08x", c, beat, stored, value);
        }
        bench.chips.check_no_stray_bytes(c, [&p](uint32_t at) { return p.shadow.count(at / 4) != 0; });
        TB_CHECK(p.commands > 100 && p.full_pages > 3 && p.back_to_back > 20,
                 "chip %u: the run is too thin (%u commands, %u full pages, %u back to back)", c, p.commands, p.full_pages,
                 p.back_to_back);
    }
}

int main() {
    Bench bench;
    bench.reset();
    check_setup(bench, 1);
    test_random(bench, 60000);
    test_mode_registers(bench);
    test_reinit(bench);
    test_random(bench, 30000);
    check_chips(bench);
    std::printf("PASS %llu cycles, %u commands on chip 0\n", (unsigned long long)bench.cycle, bench.ports[0].commands);
    return 0;
}
