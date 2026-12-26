#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include "verilated.h"
#include "Vn64_pr_rdram.h"

static void check(bool cond, const char* msg) {
    if (cond) return;
    std::fprintf(stderr, "FAIL: %s\n", msg);
    std::exit(1);
}

static uint64_t expected_word(uint32_t word_addr) {
    return 0x1000000000000000ULL | static_cast<uint64_t>(word_addr);
}

struct PipelinedHramHarness {
    struct Beat {
        uint64_t w[4];
        int ready_at;
    };

    std::unique_ptr<Vn64_pr_rdram> dut = std::make_unique<Vn64_pr_rdram>();
    std::deque<Beat> rsp_q;
    uint64_t t_mem = 0;
    uint64_t t_hram = 0;
    int hram_cycle = 0;
    int max_in_flight = 0;

    void enqueue_read(uint32_t line, uint32_t len) {
        check(((line & 0x7Fu) + len) < 128u, "burst crossed 4 KiB page boundary");
        const int nlines = static_cast<int>(len) + 1;
        const int prev_ready = rsp_q.empty() ? 0 : rsp_q.back().ready_at + 1;
        const int first_ready = std::max(hram_cycle + 25, prev_ready);
        for (int k = 0; k < nlines; ++k) {
            Beat b{};
            b.ready_at = first_ready + k;
            for (int lane = 0; lane < 4; ++lane) {
                b.w[lane] = expected_word((line + k) * 4 + lane);
            }
            rsp_q.push_back(b);
        }
        max_in_flight = std::max(max_in_flight, static_cast<int>(rsp_q.size()));
    }

    void drive_rsp() {
        const bool can_rsp = !rsp_q.empty() && rsp_q.front().ready_at <= hram_cycle;
        dut->i_hram_rsp_valid = can_rsp ? 1 : 0;
        if (!can_rsp) return;
        for (int i = 0; i < 4; ++i) {
            dut->i_hram_rsp_data[2 * i] = static_cast<uint32_t>(rsp_q.front().w[i] & 0xFFFFFFFFULL);
            dut->i_hram_rsp_data[2 * i + 1] = static_cast<uint32_t>(rsp_q.front().w[i] >> 32);
        }
    }

    void step_hram() {
        hram_cycle++;
        drive_rsp();
        dut->eval();
        const bool active = !dut->i_rst_hram;
        const bool cmd_fire = active && dut->o_hram_cmd_valid && dut->i_hram_cmd_ready;
        const bool rsp_fire = active && dut->i_hram_rsp_valid && dut->o_hram_rsp_ready;
        const uint32_t cmd_line = dut->o_hram_cmd_addr;
        const uint32_t cmd_len = dut->o_hram_cmd_len;
        dut->i_clk_hram = 1;
        dut->eval();
        if (cmd_fire) enqueue_read(cmd_line, cmd_len);
        if (rsp_fire) rsp_q.pop_front();
        dut->i_clk_hram = 0;
        dut->eval();
    }

    void advance() {
        t_mem += 8000;
        while (t_hram + 6154 <= t_mem) {
            t_hram += 6154;
            step_hram();
        }
        dut->i_clk_mem = 1;
        dut->eval();
        dut->i_clk_mem = 0;
        dut->eval();
    }

    void reset() {
        dut->i_rst_mem = 1;
        dut->i_rst_hram = 1;
        dut->i_ddr3_be = 0xFF;
        dut->i_hram_cmd_ready = 1;
        for (int i = 0; i < 16; ++i) advance();
        dut->i_rst_mem = 0;
        dut->i_rst_hram = 0;
        for (int i = 0; i < 8; ++i) advance();
    }

    int read_burst(uint32_t base, int burst) {
        dut->i_ddr3_rd = 1;
        dut->i_ddr3_addr = base;
        dut->i_ddr3_burstcnt = burst;
        advance();
        dut->i_ddr3_rd = 0;

        int got = 0;
        int mem_cycles = 0;
        while (got < burst && mem_cycles < 1000) {
            if (dut->o_ddr3_dout_ready) {
                check(dut->o_ddr3_dout == expected_word(base + got), "pipelined burst data mismatch");
                got++;
            }
            advance();
            mem_cycles++;
        }
        check(got == burst, "pipelined burst timeout");
        return mem_cycles;
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    PipelinedHramHarness h;
    h.reset();
    const int mem_cycles = h.read_burst(16, 160);
    check(h.max_in_flight >= 5, "n64_pr_rdram did not pipeline multiple 4-line bursts");
    check(mem_cycles <= 260, "n64_pr_rdram 160-word burst exceeded pipelined latency budget");
    // Unaligned 16-word (4-line) read starting at line 0x7F (byte 0xFE0) must split at 4 KiB
    h.read_burst(0x7F * 4, 16);
    h.read_burst(0x7E * 4 + 1, 16);
    std::printf("PASS: n64_pr_rdram_pipe (160 words in %d clk_mem cycles, max_in_flight=%d)\n",
                mem_cycles, h.max_in_flight);
    return 0;
}
