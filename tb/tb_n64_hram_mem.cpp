// n64_hram_mem against four chip models: the two memory ports of the N64 core, driven the way
// DDR3Mux.vhd and SDRamMux.vhd drive them, on the core's clocks (125 and 62.5 MHz) next to the
// 200 MHz HyperRAM clock.
//
// What is checked:
//   - RDRAM port: word writes with byte enables, one after the other without a gap, and reads
//     of 1 to 255 words; every word read is compared, and none comes that was not asked for
//   - reads that leave a 1 KiB page (a burst must stay in one), also twice, and reads of words written just before
//   - cartridge port: writes and bursts of reads with the handshake of SDRamMux (the next read
//     goes out on reqprocessed), at aligned addresses and at addresses with bit 1 set, on both
//     chips, across both borders of the map, at the last word of the map and with the halves of a
//     word in two pages
//   - a re-init of the chips while both ports are busy loses nothing
//   - the same write offered twice, as the core's reset sequence does when no answer came in time:
//     how many answers come back on each port, and that the memory holds the word
//   - at the end the chip memories hold exactly what the test wrote, at the documented places,
//     and every other byte is still 0
//   - the chips see no protocol violation
//   - with the memory clock stopped a long RDRAM read overruns its FIFO and o_rsp_overflow says so
//   - a reset of all four clock sides with requests in flight on both ports: nothing answers
//     afterwards, a write and a read on each port work, and no byte was written anywhere else
#include "Vmem.h"
#include "hram4_pads.h"

#include <algorithm>
#include <array>
#include <deque>
#include <initializer_list>
#include <map>
#include <utility>

#ifndef TB_CORE_PHASE
#define TB_CORE_PHASE 0
#endif
// How far the capture clock trails the HyperRAM clock, in quarter nanoseconds, and the read delay
// setting that goes with it.
#ifndef TB_CAP_PHASE
#define TB_CAP_PHASE 5
#define TB_CAP_DLY 7
#endif

// Time in quarter nanoseconds.
static const unsigned kHramPeriod = 20, kMemPeriod = 32, kCorePeriod = 64, kCapPhase = TB_CAP_PHASE;
static const unsigned kChips = 4;
static const unsigned kPageWords = 128, kPageBytes = 1024, kLastPage = 32767;
static const uint32_t kMiB = 1u << 20;

// What DDR3Mux does on the RDRAM port.
struct RdramDriver {
    struct Op {
        bool we;
        unsigned addr, words, be;
        uint64_t data;
    };
    Rng rng{};
    std::map<unsigned, uint64_t> shadow;  // word -> value
    std::deque<uint64_t> expected;
    std::deque<Op> script;  // commands to offer before any random one
    Op op{};
    bool offering = false;
    unsigned idle = 0, streak = 0;  // streak: writes still to come without a gap, as from a full FIFO of the core
    unsigned writes = 0, reads = 0, page_crossings = 0, busy_seen = 0, back_to_back = 0;
    unsigned two_page_crossings = 0;  // reads that take three chip commands
    bool last_was_write = false;

    uint64_t value(unsigned word) const {
        const auto it = shadow.find(word);
        return it == shadow.end() ? 0 : it->second;
    }

    // Addresses stay in a few pages so that reads meet written words; 0x100000 is the word the
    // mux reads for an address behind the RAM.
    bool pick_write() {
        if (streak == 0 && rng.chance(3)) streak = 40;
        if (streak == 0) return rng.chance(60);
        streak--;
        return true;
    }

    unsigned pick_address(unsigned words) {
        static const unsigned pages[] = {0, 1, 2, 4095, 0x100000 / kPageWords, kLastPage};
        const unsigned page = pages[rng.bits(8) % std::size(pages)];
        const unsigned first = unsigned(rng.bits(8));
        const bool chip_end = page == kLastPage && first + words > kPageWords;
        return page * kPageWords + (chip_end ? kPageWords - words : first);
    }

    void offer_scripted() {
        op = script.front();
        script.pop_front();
        offering = true;
    }

    void offer() {
        static const unsigned lengths[] = {1, 1, 1, 2, 4, 16, 100, 255};
        op.we = pick_write();
        op.words = op.we ? 1 : lengths[rng.bits(8) % std::size(lengths)];
        op.addr = pick_address(op.words);
        op.be = rng.chance(50) ? 0xff : unsigned(rng.bits(8));
        op.data = rng.bits(64);
        offering = true;
    }

    void write_taken() {
        const uint64_t mask = byte_mask(op.be);
        shadow[op.addr] = (value(op.addr) & ~mask) | (op.data & mask);
        writes++;
        back_to_back += last_was_write && idle == 0;
    }

    void read_taken() {
        for (unsigned i = 0; i < op.words; i++) expected.push_back(value(op.addr + i));
        reads++;
        const unsigned page_ends = (op.addr + op.words - 1) / kPageWords - op.addr / kPageWords;
        page_crossings += page_ends >= 1;
        two_page_crossings += page_ends >= 2;
    }

    void taken() {
        offering = false;
        if (op.we) write_taken();
        else read_taken();
        last_was_write = op.we;
        idle = (streak || rng.chance(70)) ? 0 : unsigned(rng.bits(5));
    }

    // Before the clock edge: what the port shows now.
    void sample(const Vmem& dut) {
        if (dut.o_ddr3_dout_ready) {
            TB_CHECK(!expected.empty(), "RDRAM: a word nobody asked for (%016llx)", (unsigned long long)dut.o_ddr3_dout);
            TB_CHECK(dut.o_ddr3_dout == expected.front(), "RDRAM: read %016llx, expected %016llx (%zu still open)",
                     (unsigned long long)dut.o_ddr3_dout, (unsigned long long)expected.front(), expected.size());
            expected.pop_front();
        }
        busy_seen += offering && dut.o_ddr3_busy;
        if (offering && !dut.o_ddr3_busy) taken();
    }

    // Like the mux, nothing new while a read is open. While not `active` only scripted commands.
    void offer_next(bool active) {
        if (offering || !expected.empty()) return;
        if (!script.empty()) offer_scripted();
        else if (!active) return;
        else if (idle) idle--;
        else offer();
    }

    // After the edge.
    void drive(Vmem& dut, bool active) {
        offer_next(active);
        dut.i_ddr3_we = offering && op.we;
        dut.i_ddr3_rd = offering && !op.we;
        dut.i_ddr3_addr = op.addr | (3u << 25);  // the mux sets bits 28:25 to 0011
        dut.i_ddr3_burstcnt = op.words;
        dut.i_ddr3_din = op.data;
        dut.i_ddr3_be = op.be;
    }

    bool quiet() const { return !offering && expected.empty() && script.empty(); }

    // The mux after a reset of the core: nothing on offer, nothing expected.
    void reset() {
        offering = false;
        expected.clear();
        script.clear();
        idle = streak = 0;
    }
};

// What SDRamMux does on the cartridge port.
struct CartDriver {
    struct Op {
        bool rnw;
        uint32_t addr, wdata;
    };
    Rng rng{};
    std::map<uint32_t, uint8_t> shadow;  // byte address -> value
    std::deque<uint32_t> open_reads;     // addresses sent out and not yet answered
    std::deque<Op> script;               // single words to ask for before anything random
    enum { IDLE, WRITE, READ } state = IDLE;
    uint32_t addr = 0, wdata = 0;
    unsigned be = 0, remain = 0, idle = 0;
    bool ena = false, rnw = false;
    unsigned writes = 0, reads = 0, split = 0, chip3 = 0, border_1_2 = 0, border_2_3 = 0, last_word = 0, page_split = 0;

    uint32_t word(uint32_t at) const {
        uint32_t value = 0;
        for (unsigned k = 0; k < 4; k++) {
            const auto it = shadow.find(at + k);
            value |= uint32_t(it == shadow.end() ? 0 : it->second) << (8 * k);
        }
        return value;
    }

    // 9th bits, saves, paks, Game Boy ROM, and cartridge ROM on both of its chips. Now and then
    // an edge of the map: the last word below 16 MiB and the word that lies half in the ROM, the
    // last word of chip 3, and words whose halves are in two pages (below 16 MiB and in the ROM).
    uint32_t pick_address() {
        static const uint32_t bases[] = {0, 4 * kMiB, 5 * kMiB, 8 * kMiB, 16 * kMiB, 48 * kMiB - 16, 48 * kMiB, 80 * kMiB - 128};
        static const uint32_t edges[] = {16 * kMiB - 4, 16 * kMiB - 2, 80 * kMiB - 4, 4 * kMiB + kPageBytes - 2,
                                         16 * kMiB + kPageBytes - 2};
        if (rng.chance(12)) return edges[rng.bits(8) % std::size(edges)];
        uint32_t at = bases[rng.bits(8) % std::size(bases)] + 4 * uint32_t(rng.bits(4));
        if (rng.chance(25)) at += 2;
        return at;
    }

    void pick() {
        addr = pick_address();
        rnw = rng.chance(50);
        remain = rnw ? std::min(1 + unsigned(rng.bits(3)), unsigned(80 * kMiB - addr) / 4) : 1;  // stays in the map
        wdata = uint32_t(rng.bits(32));
        be = rng.chance(50) ? 0xf : unsigned(rng.bits(4));
    }

    void pick_scripted() {
        addr = script.front().addr;
        rnw = script.front().rnw;
        wdata = script.front().wdata;
        remain = 1;
        be = 0xf;
        script.pop_front();
    }

    void start() {
        if (script.empty()) pick();
        else pick_scripted();
        state = rnw ? READ : WRITE;
        ena = true;
        count();
        if (rnw) open_reads.push_back(addr);
        else store();
    }

    void count() {
        (rnw ? reads : writes)++;
        split += (addr >> 1) & 1;
        chip3 += addr >= 48 * kMiB;
        border_1_2 += addr < 16 * kMiB && addr + 4 * remain > 16 * kMiB;
        border_2_3 += addr < 48 * kMiB && addr + 4 * remain > 48 * kMiB;
        last_word += addr + 4 * remain == 80 * kMiB;
        page_split += addr % kPageBytes == kPageBytes - 2;
    }

    void store() {
        const uint64_t mask = byte_mask(be);
        for (unsigned k = 0; k < 4; k++)
            if ((mask >> (8 * k)) & 1) shadow[addr + k] = uint8_t(wdata >> (8 * k));
    }

    // One clock of the mux's state machine, from what the port shows before the edge. While not
    // `active` it starts scripted requests only.
    void clock(const Vmem& dut, bool active) {
        ena = false;
        if (state == IDLE) idle_clock(dut, active);
        else if (state == READ) read_clock(dut);
        else if (dut.o_sdram_done) finish();
    }

    void idle_clock(const Vmem& dut, bool active) {
        TB_CHECK(!dut.o_sdram_done && !dut.o_sdram_reqprocessed, "cartridge: an answer to nothing");
        if (!script.empty()) start();
        else if (active && idle) idle--;
        else if (active) start();
    }

    void read_clock(const Vmem& dut) {
        if (dut.o_sdram_reqprocessed && remain >= 2) {
            addr += 4;
            ena = true;
            open_reads.push_back(addr);
        }
        if (!dut.o_sdram_done) return;
        const uint32_t at = open_reads.front();
        open_reads.pop_front();
        TB_CHECK(dut.o_sdram_rdata == word(at), "cartridge: %08x reads %08x, expected %08x", at, dut.o_sdram_rdata, word(at));
        if (remain <= 1) finish();
        remain--;
    }

    void finish() {
        TB_CHECK(open_reads.empty(), "cartridge: the mux is done with %zu reads still out", open_reads.size());
        state = IDLE;
        idle = rng.chance(60) ? 0 : unsigned(rng.bits(4));
    }

    void drive(Vmem& dut) const {
        dut.i_sdram_ena = ena;
        dut.i_sdram_rnw = rnw;
        dut.i_sdram_addr = addr;
        dut.i_sdram_be = be;
        dut.i_sdram_wdata = wdata;
    }

    bool quiet() const { return state == IDLE && script.empty(); }

    // The mux after a reset of the core.
    void reset() {
        state = IDLE;
        ena = false;
        open_reads.clear();
        script.clear();
    }
};

// Where the documented map puts a byte of the cartridge port.
struct CartPlace {
    unsigned chip;
    uint32_t offset;
};

static CartPlace cart_place(uint32_t at) {
    if (at >= 48 * kMiB) return {3, at - 48 * kMiB};
    if (at >= 16 * kMiB) return {2, at - 16 * kMiB};
    return {2, 32 * kMiB + at};  // chip 1 is bad: the first 16 MiB sit in the upper half of chip 2
}

// The byte address on the cartridge port that the map puts at `offset` of chip 2 or 3.
static uint32_t cart_address(unsigned chip, uint32_t offset) {
    if (chip == 3) return 48 * kMiB + offset;
    return offset >= 32 * kMiB ? offset - 32 * kMiB : 16 * kMiB + offset;
}

struct Bench {
    Vmem dut;
    Hram4Chips chips;
    RdramDriver rdram;
    CartDriver cart;
    Rng rng{};
    uint64_t now = 0;
    bool active = false;             // the drivers make random requests
    bool in_reset = false;           // the drivers do not look at the ports
    bool mem_clock_stopped = false;
    bool manual = false;             // a test drives the ports itself and the drivers stand still

    Bench() {
        cart.rng.gen.seed(0x636172);
        rng.gen.seed(0x72657365);
        dut.i_cfg_mr0 = 0x30;
        dut.i_cfg_mr4 = 0x20;
        dut.i_cfg_mr8 = 0x43;
        dut.i_cfg_rlat = dut.i_cfg_wlat = 7;
        dut.i_cfg_tcph = 4;
        dut.i_cfg_cap_dly = TB_CAP_DLY;
    }

    // The HyperRAM clock and its capture clock. The chips see the pads at the rising edge.
    void hram_clocks() {
        const unsigned hram = now % kHramPeriod;
        if (hram == 0) chips.tick(HRAM4_PADS_OUT(dut, o_pad_));
        if (hram == kCapPhase) HRAM4_PADS_IN(dut, i_pad_, chips);
        dut.i_clk = hram < kHramPeriod / 2;
        dut.i_clk_cap = (hram + kHramPeriod - kCapPhase) % kHramPeriod < kHramPeriod / 2;
    }

    // What the muxes see just before their clock edges.
    void sample_ports(bool mem_edge, bool core_edge) {
        if (manual) return;
        if (mem_edge) rdram.sample(dut);
        if (core_edge) cart.clock(dut, active);
    }

    // What the muxes put on the ports just after their clock edges.
    void drive_ports(bool mem_edge, bool core_edge) {
        if (manual) return;
        if (mem_edge) rdram.drive(dut, active);
        if (core_edge) cart.drive(dut);
        dut.eval();
    }

    // One quarter nanosecond. The core clocks share their edges with each other and are
    // TB_CORE_PHASE quarter nanoseconds away from the HyperRAM clock's.
    void tick() {
        const uint64_t core_time = now + TB_CORE_PHASE;
        const bool mem_edge = core_time % kMemPeriod == 0 && !mem_clock_stopped, core_edge = core_time % kCorePeriod == 0;
        hram_clocks();
        if (!in_reset) sample_ports(mem_edge, core_edge);
        dut.i_clk_mem = core_time % kMemPeriod < kMemPeriod / 2 && !mem_clock_stopped;
        dut.i_clk_core = core_time % kCorePeriod < kCorePeriod / 2;
        dut.eval();
        if (mem_edge || core_edge) drive_ports(mem_edge, core_edge);
        now++;
    }

    // Through the next rising edge of the core clock with this period.
    void to_edge(unsigned period) {
        bool edge;
        do {
            edge = (now + TB_CORE_PHASE) % period == 0;
            tick();
        } while (!edge);
    }

    void run(uint64_t ticks) {
        for (uint64_t i = 0; i < ticks; i++) tick();
    }

    // The memory clock stops and starts where it is low, a whole number of its periods apart.
    void stop_mem_clock(unsigned periods) {
        while ((now + TB_CORE_PHASE) % kMemPeriod != kMemPeriod / 2) tick();
        mem_clock_stopped = true;
        run(uint64_t(periods) * kMemPeriod);
        mem_clock_stopped = false;
    }

    // What the block does when a PLL loses lock: all four sides are reset at the same moment and
    // each leaves reset on its own clock. The core is reset with them, so the drivers forget what
    // they had open. Afterwards the chips are set up again and nobody asks for anything.
    void reset() {
        dut.i_rst = dut.i_rst_cap = dut.i_rst_mem = dut.i_rst_core = 1;
        in_reset = true;
        active = false;
        rdram.reset();
        cart.reset();
        run(40 * kHramPeriod);
        dut.i_rst = dut.i_rst_cap = 0;
        run(kMemPeriod);
        dut.i_rst_mem = 0;
        run(kCorePeriod);
        dut.i_rst_core = 0;
        in_reset = false;
        for (unsigned i = 0; i < 4000 && dut.o_init_done != 0xf; i++) run(kHramPeriod);
        TB_CHECK(dut.o_init_done == 0xf, "init did not finish (%x)", dut.o_init_done);
    }

    // No new random requests; runs until the open ones and the scripted ones are done.
    void settle() {
        active = false;
        for (unsigned i = 0; i < 20000 && !(rdram.quiet() && cart.quiet()); i++) run(kHramPeriod);
        TB_CHECK(rdram.quiet() && cart.quiet(), "requests are still open");
        run(16 * 60 * kHramPeriod);  // the RDRAM port answers a write when it is queued: up to 16 are still on their way
    }

    // A reset may have cut writes that the drivers had counted as made: the words the test has
    // written so far are taken from the chips as they are now.
    void shadows_from_chips() {
        for (auto& [word, value] : rdram.shadow) value = rdram_word(word);
        for (auto& [at, value] : cart.shadow) value = chips[cart_place(at).chip].mem.at(cart_place(at).offset);
    }

    uint64_t rdram_word(unsigned word) const { return chips.read(0, word * 8, 8); }
};

static void check_rdram_chip(const Bench& bench) {
    for (const auto& [word, value] : bench.rdram.shadow)
        TB_CHECK(bench.rdram_word(word) == value, "chip 0 holds %016llx for word %x, expected %016llx",
                 (unsigned long long)bench.rdram_word(word), word, (unsigned long long)value);
    bench.chips.check_no_stray_bytes(0, [&](uint32_t at) { return bench.rdram.shadow.count(at / 8) != 0; });
}

static void check_cart_chips(const Bench& bench) {
    for (const auto& [at, value] : bench.cart.shadow) {
        const CartPlace place = cart_place(at);
        TB_CHECK(bench.chips[place.chip].mem.at(place.offset) == value, "chip %u holds %02x for byte %08x, expected %02x",
                 place.chip, bench.chips[place.chip].mem.at(place.offset), at, value);
    }
    // chip 1 is not used at all; chips 2 and 3 hold only what the port wrote (chip 2 up to 48 MiB)
    bench.chips.check_no_stray_bytes(1, [](uint32_t) { return false; });
    for (unsigned chip = 2; chip < kChips; chip++)
        bench.chips.check_no_stray_bytes(chip, [&](uint32_t offset) {
            return bench.cart.shadow.count(cart_address(chip, offset)) != 0;
        });
}

static void check_chip_use(const Bench& bench, unsigned resets) {
    for (unsigned i = 0; i < kChips; i++) {
        const HramPsramChip& chip = bench.chips[i];
        TB_CHECK(chip.total_errors() == 0, "chip %u saw %u protocol violations (tcph %u, tcem %u, page %u)", i,
                 chip.total_errors(), chip.err_tcph, chip.err_tcem, chip.err_row_overflow);
        if (i == 1) TB_CHECK(chip.array_reads == 0 && chip.array_writes == 0, "the core used chip 1 (%u reads, %u writes)", chip.array_reads, chip.array_writes);
        else TB_CHECK(chip.array_reads > 50 && chip.array_writes > 50, "chip %u was hardly used", i);
        TB_CHECK(chip.reset_count == resets, "chip %u was reset %u times, expected %u", i, chip.reset_count, resets);
    }
}

static bool all_above(std::initializer_list<std::pair<unsigned, unsigned>> counts) {
    return std::all_of(counts.begin(), counts.end(), [](const auto& c) { return c.first > c.second; });
}

static void check_coverage(const Bench& bench) {
    const RdramDriver& r = bench.rdram;
    const CartDriver& c = bench.cart;
    TB_CHECK(all_above({{r.writes, 500}, {r.reads, 300}, {r.page_crossings, 20}, {r.busy_seen, 100}, {r.back_to_back, 100}}),
             "the RDRAM run is too thin (%u writes, %u reads, %u page crossings, %u busy, %u back to back)", r.writes, r.reads,
             r.page_crossings, r.busy_seen, r.back_to_back);
    TB_CHECK(r.two_page_crossings > 10, "only %u RDRAM reads crossed two page ends", r.two_page_crossings);
    TB_CHECK(all_above({{c.writes, 300}, {c.reads, 300}, {c.split, 100}, {c.chip3, 100}}),
             "the cartridge run is too thin (%u writes, %u reads, %u split, %u on chip 3)", c.writes, c.reads, c.split, c.chip3);
    TB_CHECK(all_above({{c.border_1_2, 5}, {c.border_2_3, 5}, {c.last_word, 5}, {c.page_split, 5}}),
             "the cartridge run misses an edge (%u and %u across the chip borders, %u at the last word, %u split over pages)",
             c.border_1_2, c.border_2_3, c.last_word, c.page_split);
    TB_CHECK(!bench.dut.o_rsp_overflow, "the RDRAM read data FIFO ran over");
}

// Both ports busy, with a re-init of the chips in the middle: the chips are reset and set up
// once more and no request is lost or wrong.
static void test_random(Bench& bench) {
    bench.active = true;
    bench.run(uint64_t(TB_RUN_NS) * 2);
    bench.dut.i_reinit = 1;
    bench.run(kHramPeriod);
    bench.dut.i_reinit = 0;
    bench.run(uint64_t(TB_RUN_NS) * 2);
    bench.settle();
    check_rdram_chip(bench);
    check_cart_chips(bench);
    check_coverage(bench);
    check_chip_use(bench, 2);
}

// One word written and read back on each port (on the cartridge port in the first 16 MiB and in the ROM),
// at addresses the random run does not use. The drivers compare what is read.
static void check_ports_work(Bench& bench, unsigned n) {
    const unsigned rdram_word = 0x300000 + n;
    const uint32_t cart_at[] = {9 * kMiB + 4 * n, 20 * kMiB + 4 * n};
    const uint64_t value = bench.rng.bits(64) | 1;
    const unsigned rdram_reads = bench.rdram.reads, cart_reads = bench.cart.reads;
    bench.rdram.script = {{true, rdram_word, 1, 0xff, value}, {false, rdram_word, 1, 0xff, 0}};
    for (const uint32_t at : cart_at) {
        bench.cart.script.push_back({false, at, uint32_t(value) + at});
        bench.cart.script.push_back({true, at, 0});
    }
    bench.settle();
    TB_CHECK(bench.rdram.reads == rdram_reads + 1 && bench.cart.reads == cart_reads + 2, "a read after the reset is missing (%u RDRAM, %u cartridge)", bench.rdram.reads - rdram_reads, bench.cart.reads - cart_reads);
    TB_CHECK(bench.rdram_word(rdram_word) == value, "RDRAM word %x holds %016llx after the reset", rdram_word,
             (unsigned long long)bench.rdram_word(rdram_word));
    for (const uint32_t at : cart_at) {
        const CartPlace place = cart_place(at);
        TB_CHECK(bench.chips.read(place.chip, place.offset, 4) == uint32_t(value) + at, "cartridge word %08x is wrong after the reset", at);
    }
}

// One write on the RDRAM port, held until the port takes it, as DDR3Mux holds it.
static void rdram_send_write(Bench& bench, unsigned word, uint64_t value) {
    Vmem& dut = bench.dut;
    dut.i_ddr3_addr = word | (3u << 25);
    dut.i_ddr3_din = value;
    dut.i_ddr3_be = 0xff;
    dut.i_ddr3_burstcnt = 1;
    dut.i_ddr3_we = 1;
    dut.eval();
    bool busy;
    do {
        busy = dut.o_ddr3_busy;
        bench.to_edge(kMemPeriod);
    } while (busy);
    dut.i_ddr3_we = 0;
}

// The RDRAM port has no answer to a write (DDR3Mux makes rdram_done itself), so a write sent again is
// one more write of the same word.
static void rdram_repeated_write(Bench& bench) {
    const unsigned word = 0x380000;
    const uint64_t value = 0x0badc0de12345678ull;
    const unsigned writes = bench.chips[0].array_writes;
    unsigned answers = 0;
    for (unsigned n = 0; n < 2; n++) {
        rdram_send_write(bench, word, value);
        bench.to_edge(kMemPeriod);
    }
    for (unsigned i = 0; i < 400; i++) {
        bench.to_edge(kMemPeriod);
        answers += bench.dut.o_ddr3_dout_ready;
    }
    bench.rdram.shadow[word] = value;
    TB_CHECK(answers == 0, "the RDRAM port answered a write offered twice (%u)", answers);
    TB_CHECK(bench.chips[0].array_writes == writes + 2, "an RDRAM write offered twice gave %u chip writes",
             bench.chips[0].array_writes - writes);
    TB_CHECK(bench.rdram_word(word) == value, "RDRAM word %x holds %016llx after a write offered twice", word,
             (unsigned long long)bench.rdram_word(word));
}

// `clocks` core clocks; returns how many of them showed o_sdram_done.
static unsigned cart_count_done(Bench& bench, unsigned clocks) {
    unsigned done = 0;
    for (unsigned i = 0; i < clocks; i++) {
        bench.to_edge(kCorePeriod);
        done += bench.dut.o_sdram_done;
    }
    return done;
}

// One clock of i_sdram_ena with a write; returns the answers up to `wait` core clocks after it.
static unsigned cart_send_write(Bench& bench, uint32_t addr, uint32_t value, unsigned wait) {
    Vmem& dut = bench.dut;
    dut.i_sdram_addr = addr;
    dut.i_sdram_wdata = value;
    dut.i_sdram_be = 0xf;
    dut.i_sdram_rnw = 0;
    dut.i_sdram_ena = 1;
    bench.to_edge(kCorePeriod);
    dut.i_sdram_ena = 0;
    for (unsigned k = 0; k < 4; k++) bench.cart.shadow[addr + k] = uint8_t(value >> (8 * k));
    return dut.o_sdram_done + cart_count_done(bench, wait);
}

static void check_cart_word(const Bench& bench, uint32_t addr, uint32_t value) {
    const CartPlace place = cart_place(addr);
    const uint32_t stored = uint32_t(bench.chips.read(place.chip, place.offset, 4));
    TB_CHECK(stored == value, "cartridge word %08x holds %08x, expected %08x", addr, stored, value);
}

// A write that is still waiting to be taken (the queue is full: the chips are on loan to the host)
// and is offered again stays one write with one answer.
static void cart_repeated_waiting(Bench& bench) {
    const uint32_t base = 10 * kMiB, seed = 0x5eed0000;
    const unsigned writes = bench.chips[2].array_writes;
    bench.dut.i_host_active = 1;
    unsigned sent = 0, answers = 0, got = 1;
    for (; sent < 12 && got; sent++) {
        got = cart_send_write(bench, base + 4 * sent, seed + sent, 8);
        answers += got;
    }
    TB_CHECK(sent >= 2 && got == 0, "the cartridge port answers every write with the chips on loan (%u sent)", sent);
    answers += cart_send_write(bench, base + 4 * (sent - 1), seed + sent - 1, 8);
    TB_CHECK(answers == sent - 1, "a waiting cartridge write was answered when it was offered again");
    bench.dut.i_host_active = 0;
    answers += cart_count_done(bench, 600);
    TB_CHECK(answers == sent, "%u cartridge writes, the last offered twice while it waited, got %u answers", sent, answers);
    TB_CHECK(bench.chips[2].array_writes == writes + sent, "%u cartridge writes gave %u chip writes", sent,
             bench.chips[2].array_writes - writes);
    for (unsigned n = 0; n < sent; n++) check_cart_word(bench, base + 4 * n, seed + n);
}

// A write that was answered and is then offered again is a second write with a second answer:
// the port cannot tell it from a new one.
static void cart_repeated_answered(Bench& bench) {
    const uint32_t at = 24 * kMiB, value = 0x0ddba115;
    const unsigned writes = bench.chips[2].array_writes;
    unsigned answers = 0;
    for (unsigned n = 0; n < 2; n++) answers += cart_send_write(bench, at, value, 100);
    answers += cart_count_done(bench, 200);
    TB_CHECK(answers == 2, "a cartridge write offered again after its answer got %u answers", answers);
    TB_CHECK(bench.chips[2].array_writes == writes + 2, "it gave %u chip writes", bench.chips[2].array_writes - writes);
    check_cart_word(bench, at, value);
}

// The core's reset sequence sends a write again when no answer came in time (savestates.vhd on the
// RDRAM port, SDRamMux.vhd on the cartridge port). This is what each port makes of that.
static void test_repeated_writes(Bench& bench) {
    bench.settle();
    bench.manual = true;
    rdram_repeated_write(bench);
    cart_repeated_waiting(bench);
    cart_repeated_answered(bench);
    bench.manual = false;
    check_rdram_chip(bench);
    check_cart_chips(bench);
}

// The read data of the RDRAM port cannot wait. With the memory clock stopped a long read fills
// the FIFO and the overrun is reported, until the reset that is needed after it.
static void test_read_overflow(Bench& bench) {
    const unsigned reads = bench.rdram.reads;
    bench.rdram.script = {{false, 0x300000, 100, 0xff, 0}};
    for (unsigned i = 0; i < 100 && bench.rdram.reads == reads; i++) bench.run(kMemPeriod);
    TB_CHECK(bench.rdram.reads == reads + 1 && !bench.dut.o_rsp_overflow, "the long read was not taken");
    bench.stop_mem_clock(200);
    TB_CHECK(bench.dut.o_rsp_overflow, "the read data FIFO ran over and o_rsp_overflow is not set");
    bench.reset();
    TB_CHECK(!bench.dut.o_rsp_overflow, "o_rsp_overflow is still set after the reset");
    check_ports_work(bench, 0);
}

// Resets at many moments of a busy run. After each: nothing answers (the drivers check that
// while they are idle), both ports work, and the random run goes on.
static void test_reset_in_flight(Bench& bench) {
    const unsigned rounds = 60;
    unsigned cart_open = 0, rdram_open = 0, rdram_full = 0;
    for (unsigned round = 1; round <= rounds; round++) {
        bench.active = true;
        bench.run(1000 + bench.rng.bits(13));
        cart_open += !bench.cart.open_reads.empty();
        rdram_open += !bench.rdram.expected.empty();
        rdram_full += bench.dut.o_ddr3_busy;
        bench.reset();
        bench.shadows_from_chips();
        bench.run(300 * kHramPeriod);
        check_ports_work(bench, round);
    }
    TB_CHECK(all_above({{cart_open, 5}, {rdram_open, 5}, {rdram_full, 3}}),
             "the resets miss a case (%u with a cartridge read open, %u with an RDRAM read open, %u with the RDRAM queue full)",
             cart_open, rdram_open, rdram_full);
    check_rdram_chip(bench);
    check_cart_chips(bench);
    check_chip_use(bench, 3 + rounds);
}

int main() {
    Bench bench;
    bench.reset();
    test_random(bench);
    test_repeated_writes(bench);
    test_read_overflow(bench);
    test_reset_in_flight(bench);
    std::printf("PASS %llu ns, RDRAM %u writes %u reads, cartridge %u writes %u reads\n", (unsigned long long)(bench.now / 4),
                bench.rdram.writes, bench.rdram.reads, bench.cart.writes, bench.cart.reads);
    return 0;
}
