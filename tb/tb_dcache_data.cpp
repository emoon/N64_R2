// dcache_data against a word array: random CPU reads and byte writes, with line fills that
// arrive on a second clock. Clock half-periods (in ticks) come from TB_CLOCK_HALF / TB_FILL_HALF,
// the fill clock's lead from TB_FILL_PHASE.
//
// TB_HELD_MIN is how many clock edges must have sampled both fill words before a commit. The
// module asks for 2; a build with less commits as early as it may and passes only if the
// module's own check stops the run. With 0 the first word settles first and the commit is given
// while the second is still on its way in, so some commits store a word no clock edge has sampled.
#include "Vdcache.h"
#include "ram_model.h"

#include <array>

const bool expect_stop = TB_HELD_MIN < 2;

// Verilator calls this when an assertion in the module fails (the build defines VL_USER_STOP).
void vl_stop(const char* filename, int linenum, const char*) {
    if (expect_stop) {
        std::printf("PASS the module stopped an early commit\n");
        std::exit(0);
    }
    std::fprintf(stderr, "FAIL assertion at %s:%d\n", filename, linenum);
    std::exit(1);
}

static uint64_t overlay_bytes(uint64_t word, uint64_t data, unsigned byteena) {
    for (unsigned i = 0; i < 8; i++) {
        const uint64_t byte_mask = uint64_t(0xff) << (i * 8);
        if ((byteena >> i) & 1) word = (word & ~byte_mask) | (data & byte_mask);
    }
    return word;
}

struct Model {
    std::vector<uint64_t> words = std::vector<uint64_t>(1024, 0);
    std::array<uint64_t, 2> arrived{}, waiting{};
    uint64_t stored_q = 0;
    unsigned q_word = 0;
    unsigned held = 0;  // clock edges that have sampled the words as they are now

    // A `clock` edge with the inputs the DUT has now.
    void clock_edge(const Vdcache& dut) {
        const unsigned line = dut.address & ~1u;
        if (dut.fill_commit) {
            words[line] = waiting[0];
            words[line + 1] = waiting[1];
        }
        if (dut.wren) words[dut.address] = overlay_bytes(words[dut.address], dut.data, dut.byteena);
        stored_q = words[dut.address];
        q_word = dut.address & 1;
        held = waiting == arrived ? held + 1 : 1;
        waiting = arrived;
    }

    void fill_edge(const Vdcache& dut) {
        if (!dut.fill_wren) return;
        arrived[dut.fill_word] = dut.fill_data;
        held = 0;
    }

    uint64_t q(const Vdcache& dut) const { return dut.fill_active ? waiting[q_word] : stored_q; }
};

// One line fill at a time: both words arrive on fill_clock, then the CPU side commits them once
// they have been held long enough, half of the time with a write on the same edge. The next fill
// often starts on the cycle after a commit, on the same line.
struct Fill {
    enum Step { IDLE, ARRIVE0, ARRIVE1, REST, COMMIT } step = IDLE;
    std::array<uint64_t, 2> words{};
    unsigned line = 0;
    unsigned commits = 0, commits_with_write = 0, back_to_back = 0;

    bool active() const { return step != IDLE; }
    bool may_arrive(unsigned held) const {
        if (step == ARRIVE0) return true;
        const bool first_word_settled = TB_HELD_MIN > 0 || held >= 2;
        return step == ARRIVE1 && first_word_settled;
    }

    // The fill inputs that follow a fill_clock edge; `held` is the model's count.
    void after_fill_edge(Vdcache& dut, Rng& rng, unsigned held) {
        dut.fill_wren = 0;
        if (!may_arrive(held) || !rng.chance(50)) return;
        dut.fill_wren = 1;
        dut.fill_word = step == ARRIVE1;
        dut.fill_data = words[dut.fill_word];
        step = step == ARRIVE0 ? ARRIVE1 : REST;
    }

    void start(Vdcache& dut, Rng& rng) {
        step = ARRIVE0;
        words = {rng.bits(64), rng.bits(64)};
        line = dut.address & ~1u;
        dut.fill_active = 1;
    }

    void commit(Vdcache& dut, Rng& rng) {
        step = COMMIT;
        dut.fill_commit = 1;
        dut.wren = rng.chance(50);
        commits++;
        commits_with_write += dut.wren;
    }

    void finish(Vdcache& dut, Rng& rng) {
        step = IDLE;
        dut.fill_active = 0;
        if (!rng.chance(30)) return;
        start(dut, rng);
        back_to_back++;
    }

    bool may_commit(const Vdcache& dut, unsigned held) const {
        if (step != REST) return false;
        const bool second_word_in = !dut.fill_wren;
        return TB_HELD_MIN == 0 ? !second_word_in : second_word_in && held >= TB_HELD_MIN;
    }

    // The CPU-side fill inputs that follow a clock edge; `held` is the model's count.
    void after_clock_edge(Vdcache& dut, Rng& rng, unsigned held) {
        dut.fill_commit = 0;
        if (step == COMMIT) {
            finish(dut, rng);
        } else if (may_commit(dut, held)) {
            if (expect_stop || rng.chance(50)) commit(dut, rng);
        } else if (step == IDLE && rng.chance(5)) {
            start(dut, rng);
        }
    }
};

struct Bench {
    Vdcache dut;
    Model model;
    Fill fill;
    Rng rng;
    unsigned tick = 0, checks = 0, fill_checks = 0;

    // Advances one tick; true when it held a `clock` edge.
    bool step() {
        tick++;
        const bool clock_edge = tick % (2 * TB_CLOCK_HALF) == TB_CLOCK_HALF;
        const unsigned fill_tick = tick + TB_FILL_PHASE;
        const bool fill_edge = fill_tick % (2 * TB_FILL_HALF) == TB_FILL_HALF;
        if (tick % TB_CLOCK_HALF == 0) dut.clock = !dut.clock;
        if (fill_tick % TB_FILL_HALF == 0) dut.fill_clock = !dut.fill_clock;

        // On a shared edge `clock` samples the words as they were before it, as registers do.
        if (clock_edge) model.clock_edge(dut);
        if (fill_edge) model.fill_edge(dut);
        dut.eval();

        if (fill_edge) fill.after_fill_edge(dut, rng, model.held);
        return clock_edge;
    }

    // Half of the addresses stay in the line filled last, so both of its words are read back.
    unsigned random_address() {
        return rng.chance(50) ? fill.line | rng.bits(1) : rng.bits(10);
    }

    // During a fill the address holds still and only the commit may write, as in the cache.
    void drive_cpu() {
        if (!fill.active()) dut.address = random_address();
        dut.wren = !fill.active() && rng.chance(40);
        dut.data = rng.bits(64);
        dut.byteena = rng.bits(8);
        fill.after_clock_edge(dut, rng, model.held);
        dut.eval();
    }

    void check_q() {
        // Nothing reads q during a fill until the words have been held.
        if (dut.fill_active && model.held < 2) return;
        TB_CHECK(dut.q == model.q(dut), "tick %u: q=%llx expected %llx", tick,
                 (unsigned long long)dut.q, (unsigned long long)model.q(dut));
        checks++;
        fill_checks += dut.fill_active;
    }

    void check_coverage() const {
        TB_CHECK(checks > 100000, "only %u checks ran", checks);
        TB_CHECK(fill_checks > 1000, "only %u reads of a waiting fill word were checked", fill_checks);
        TB_CHECK(fill.commits_with_write > 300, "a write on the commit edge was not exercised");
        TB_CHECK(fill.commits > fill.commits_with_write + 300, "a commit without a write was not exercised");
        TB_CHECK(fill.back_to_back > 300, "a fill right after a commit was not exercised");
    }
};

int main() {
    Bench bench;
    bench.dut.eval();

    for (unsigned cycles = 0; cycles < 200000;) {
        if (!bench.step()) continue;
        cycles++;
        bench.drive_cpu();
        bench.check_q();
    }

    TB_CHECK(!expect_stop, "the module accepted a commit after %d held edge(s)", TB_HELD_MIN);
    bench.check_coverage();
    std::printf("PASS %u checks, %u fills, %u with a write on the commit edge\n", bench.checks,
                bench.fill.commits, bench.fill.commits_with_write);
    return 0;
}
