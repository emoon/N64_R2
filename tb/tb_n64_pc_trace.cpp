// Test of rtl/r2/n64_pc_trace.sv: what it records in each mode, against a model fed the same program counter.
#include <algorithm>
#include <deque>
#include <vector>

#include "Vtrace.h"
#include "ram_model.h"

namespace {

const unsigned kEntries = 1024, kModes = 8, kModeShift = 10, kStop = 1u << 13;
const unsigned kJumps = 1, kFold = 2, kRing = 4;
const uint32_t kEnd = 0xffffffff;

// The trace: what it holds, oldest first, after the program counter took the values given to `clock`.
struct Model {
    unsigned mode;
    std::deque<uint32_t> kept{};
    std::deque<uint32_t> recent{};
    uint32_t prev = kEnd;
    bool full = false;

    bool has(unsigned flag) const { return (mode & flag) != 0; }

    bool records(uint32_t pc) const {
        const bool seen = std::find(recent.begin(), recent.end(), pc) != recent.end();
        const bool step = has(kJumps) && pc == prev + 4, folded = has(kFold) && seen, room = has(kRing) || !full;
        return pc != prev && !step && !folded && room;
    }

    void clock(uint32_t pc) {
        if (records(pc)) {
            kept.push_back(pc);
            recent.push_back(pc);
            if (recent.size() > 4) recent.pop_front();
            if (kept.size() > kEntries) kept.pop_front();
            full = full || kept.size() == kEntries;
        }
        prev = pc;
    }
};

std::vector<uint32_t> expected(const std::vector<uint32_t>& values, unsigned mode) {
    Model model{mode};
    for (uint32_t pc : values) model.clock(pc);
    return {model.kept.begin(), model.kept.end()};
}

// `run` instructions in a row from `head`, some of them held for a few clocks.
void straight(Rng& rng, std::vector<uint32_t>& values, uint32_t head, unsigned run) {
    for (unsigned i = 0; i < run; i++) values.insert(values.end(), 1 + (rng.chance(20) ? rng.bits(2) : 0), head + 4 * i);
}

// A loop of `run` instructions from `head`, `rounds` times; with `call`, each round also visits a far address.
void loop(Rng& rng, std::vector<uint32_t>& values, uint32_t head, unsigned run, unsigned rounds, bool call) {
    for (unsigned r = 0; r < rounds; r++) {
        straight(rng, values, head, run);
        if (call) values.push_back(head + 0x1000);
    }
}

// A program: straight runs, loops with and without a call inside, far jumps.
std::vector<uint32_t> program(Rng& rng, unsigned length) {
    std::vector<uint32_t> values;
    uint32_t pc = 0xbfc00000;
    while (values.size() < length) {
        const unsigned kind = (unsigned)rng.bits(3), run = 1 + (unsigned)rng.bits(4);
        const unsigned rounds = kind < 3 ? 1 + (unsigned)rng.bits(5) : 1;
        if (kind == 0) pc = (uint32_t)rng.bits(30) << 2;
        loop(rng, values, pc, run, rounds, kind == 2);
        pc += 4 * run;
    }
    return values;
}

struct Bench {
    Vtrace dut;

    void clock() {
        dut.i_clk = 0;
        dut.eval();
        dut.i_clk = 1;
        dut.eval();
    }

    void run(const std::vector<uint32_t>& values, unsigned mode) {
        dut.i_ctl = mode << kModeShift;
        dut.i_rst = 1;
        dut.i_pc = values.front();
        for (int i = 0; i < 4; i++) clock();
        dut.i_rst = 0;
        for (uint32_t pc : values) {
            dut.i_pc = pc;
            clock();
        }
    }

    uint32_t entry(unsigned mode, unsigned index) {
        dut.i_ctl = kStop | (mode << kModeShift) | index;
        clock();
        clock();
        return dut.o_entry;
    }

    void check(const std::vector<uint32_t>& values, unsigned mode, const char* what) {
        run(values, mode);
        const std::vector<uint32_t> want = expected(values, mode);
        for (int i = 0; i < 4; i++) clock();  // the last value passes the input register
        dut.i_ctl = kStop | (mode << kModeShift);
        dut.i_pc = 0x12345678;  // not recorded: the trace is stopped
        for (int i = 0; i < 4; i++) clock();
        for (unsigned i = 0; i < kEntries; i++) {
            const uint32_t got = entry(mode, i), exp = i < want.size() ? want[i] : kEnd;
            TB_CHECK(got == exp, "%s, mode %u, entry %u of %zu: %08x, expected %08x", what, mode, i, want.size(), got, exp);
        }
    }
};

}  // namespace

int main() {
    Bench bench;
    Rng rng;
    for (unsigned mode = 0; mode < kModes; mode++) {
        bench.check(program(rng, 300), mode, "short program");  // does not fill the trace
        bench.check(program(rng, 20000), mode, "long program");
        bench.check(program(rng, 300), mode, "short program after a long one");  // a reset empties it
    }
    std::printf("PASS\n");
    return 0;
}
