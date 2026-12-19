#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>
#include "verilated.h"
#include "Vn64_pr_rdram.h"
#include "Vn64_pr_cart.h"

static void fail(const char* msg) {
    std::fprintf(stderr, "FAIL: %s\n", msg);
    std::exit(1);
}

// -----------------------------------------------------------------------------
// Test 1: n64_pr_rdram (125 MHz core <-> 162.5 MHz 256-bit HyperRAM)
// -----------------------------------------------------------------------------
static void test_rdram() {
    auto* dut = new Vn64_pr_rdram;
    const size_t NUM_WORDS = 4096; // 32 KiB backing store
    std::vector<uint64_t> mem(NUM_WORDS, 0);
    std::vector<uint64_t> golden(NUM_WORDS, 0);

    struct RspBeat { uint64_t w[4]; int delay; bool err; };
    std::deque<RspBeat> rsp_q;
    bool inject_next_rsp_err = false;
    bool prev_cmd_valid = false;
    uint32_t prev_cmd_addr = 0, prev_cmd_len = 0, prev_cmd_wstrb = 0;
    bool prev_cmd_we = false;

    dut->i_clk_mem = 0; dut->i_clk_hram = 0;
    dut->i_rst_mem = 1; dut->i_rst_hram = 1;
    dut->i_ddr3_we = 0; dut->i_ddr3_rd = 0;
    dut->i_ddr3_burstcnt = 1; dut->i_ddr3_addr = 0; dut->i_ddr3_din = 0; dut->i_ddr3_be = 0xFF;
    dut->i_hram_cmd_ready = 1;
    dut->i_hram_rsp_valid = 0;
    dut->i_hram_rsp_error = 0;

    uint64_t t_mem = 0, t_hram = 0;
    uint32_t rng = 0x12345678u;
    auto next_rng = [&]() { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; };

    auto step_hram = [&]() {
        // Apply ready/rsp before rising edge
        dut->i_hram_cmd_ready = ((next_rng() % 3) != 0) ? 1 : 0; // random backpressure
        if (!rsp_q.empty() && rsp_q.front().delay == 0) {
            dut->i_hram_rsp_valid = 1;
            dut->i_hram_rsp_error = rsp_q.front().err ? 1 : 0;
            for (int i = 0; i < 4; ++i) {
                dut->i_hram_rsp_data[2*i]     = (uint32_t)(rsp_q.front().w[i] & 0xFFFFFFFFULL);
                dut->i_hram_rsp_data[2*i + 1] = (uint32_t)(rsp_q.front().w[i] >> 32);
            }
        } else {
            dut->i_hram_rsp_valid = 0;
            dut->i_hram_rsp_error = 0;
        }
        dut->eval();
        // Verify o_hram_cmd_* stays stable while stalled (!i_hram_cmd_ready)
        if (!dut->i_rst_hram && prev_cmd_valid) {
            if (!dut->o_hram_cmd_valid || dut->o_hram_cmd_addr != prev_cmd_addr ||
                dut->o_hram_cmd_we != prev_cmd_we || dut->o_hram_cmd_len != prev_cmd_len ||
                dut->o_hram_cmd_wstrb != prev_cmd_wstrb) {
                fail("n64_pr_rdram o_hram_cmd_* changed while stalled");
            }
        }
        bool cmd_fire = !dut->i_rst_hram && dut->o_hram_cmd_valid && dut->i_hram_cmd_ready;
        bool rsp_fire = !dut->i_rst_hram && dut->i_hram_rsp_valid && dut->o_hram_rsp_ready;
        prev_cmd_valid = !dut->i_rst_hram && dut->o_hram_cmd_valid && !dut->i_hram_cmd_ready;
        prev_cmd_addr  = dut->o_hram_cmd_addr;
        prev_cmd_we    = dut->o_hram_cmd_we;
        prev_cmd_len   = dut->o_hram_cmd_len;
        prev_cmd_wstrb = dut->o_hram_cmd_wstrb;
        uint32_t cmd_line = dut->o_hram_cmd_addr;
        bool cmd_we = dut->o_hram_cmd_we;
        uint32_t cmd_len = dut->o_hram_cmd_len;
        uint32_t cmd_wstrb = dut->o_hram_cmd_wstrb;
        uint32_t cmd_wdata[8];
        for (int i = 0; i < 8; ++i) cmd_wdata[i] = dut->o_hram_cmd_wdata[i];

        dut->i_clk_hram = 1; dut->eval();
        if (cmd_fire) {
            if (cmd_we) {
                for (int lane = 0; lane < 4; ++lane) {
                    uint64_t wdata = (uint64_t)cmd_wdata[2*lane] |
                                     ((uint64_t)cmd_wdata[2*lane + 1] << 32);
                    uint8_t be = (cmd_wstrb >> (lane * 8)) & 0xFF;
                    uint32_t idx = cmd_line * 4 + lane;
                    if (idx < NUM_WORDS) {
                        uint64_t mask = 0;
                        for (int b = 0; b < 8; ++b) if (be & (1u << b)) mask |= (0xFFULL << (b * 8));
                        mem[idx] = (mem[idx] & ~mask) | (wdata & mask);
                    }
                }
            } else {
                int nlines = cmd_len + 1;
                for (int k = 0; k < nlines; ++k) {
                    RspBeat beat{};
                    beat.delay = (k == 0) ? (int)(next_rng() % 3) : 0;
                    beat.err   = inject_next_rsp_err && (k == nlines - 1);
                    for (int lane = 0; lane < 4; ++lane) {
                        uint32_t idx = (cmd_line + k) * 4 + lane;
                        beat.w[lane] = (idx < NUM_WORDS) ? mem[idx] : 0;
                    }
                    rsp_q.push_back(beat);
                }
                inject_next_rsp_err = false;
            }
        }
        if (rsp_fire) {
            rsp_q.pop_front();
        } else if (!rsp_q.empty() && rsp_q.front().delay > 0) {
            rsp_q.front().delay--;
        }
        dut->i_clk_hram = 0; dut->eval();
    };

    auto step_mem = [&]() {
        dut->i_clk_mem = 1; dut->eval();
        dut->i_clk_mem = 0; dut->eval();
    };

    auto advance_mem_cycle = [&]() {
        // 125 MHz (8000 ps) vs 162.5 MHz (6154 ps)
        t_mem += 8000;
        while (t_hram + 6154 <= t_mem) {
            t_hram += 6154;
            step_hram();
        }
        step_mem();
    };

    for (int i = 0; i < 20; ++i) advance_mem_cycle();
    dut->i_rst_mem = 0; dut->i_rst_hram = 0;
    for (int i = 0; i < 10; ++i) advance_mem_cycle();

    // Write 320 words with full, partial, and zero byte enables (supports burstcnt=255 at align=3)
    for (uint32_t a = 0; a < 320; ++a) {
        uint64_t v = ((uint64_t)(0xA5000000u + a) << 32) | (0x5A000000u + (a ^ 0xFF));
        uint8_t be = (a == 19) ? 0x00 : ((a % 5 == 0) ? 0x0F : ((a % 5 == 1) ? 0xF0 : ((a % 5 == 2) ? 0x5A : 0xFF)));
        uint64_t mask = 0;
        for (int b = 0; b < 8; ++b) if (be & (1u << b)) mask |= (0xFFULL << (b * 8));
        golden[a] = (golden[a] & ~mask) | (v & mask);

        while (dut->o_ddr3_busy) advance_mem_cycle();
        dut->i_ddr3_we = 1; dut->i_ddr3_rd = 0;
        dut->i_ddr3_addr = a; dut->i_ddr3_din = v; dut->i_ddr3_be = be;
        advance_mem_cycle();
        dut->i_ddr3_we = 0;
    }

    // Test bursts of various lengths (0->clamped to 1, 1..64, 255) at all alignments (0..3)
    const int lengths[] = {0, 1, 2, 3, 4, 5, 7, 16, 17, 33, 64, 255};
    for (int align = 0; align < 4; ++align) {
        for (int len : lengths) {
            int exp_words = (len == 0) ? 1 : len;
            uint32_t base = 4 + align;
            while (dut->o_ddr3_busy) advance_mem_cycle();
            dut->i_ddr3_rd = 1; dut->i_ddr3_we = 0;
            dut->i_ddr3_addr = base; dut->i_ddr3_burstcnt = len;
            advance_mem_cycle();
            dut->i_ddr3_rd = 0;

            int got = 0;
            int timeout = 10000;
            while (got < exp_words && timeout-- > 0) {
                if (dut->o_ddr3_dout_ready) {
                    uint64_t exp = golden[base + got];
                    if (dut->o_ddr3_dout != exp) {
                        std::fprintf(stderr, "RDRAM mismatch align=%d len=%d idx=%d got=%016llx exp=%016llx\n",
                                     align, len, got, (unsigned long long)dut->o_ddr3_dout, (unsigned long long)exp);
                        fail("n64_pr_rdram data mismatch");
                    }
                    got++;
                }
                advance_mem_cycle();
            }
            if (got != exp_words) fail("n64_pr_rdram read timeout");
        }
    }

    // Interleaved RAW/WAR coherence on same address
    for (int iter = 0; iter < 8; ++iter) {
        uint32_t a = 20 + iter;
        uint64_t v = 0xDEAD0000BEEF0000ULL | (uint64_t)iter;
        golden[a] = v;
        while (dut->o_ddr3_busy) advance_mem_cycle();
        dut->i_ddr3_we = 1; dut->i_ddr3_rd = 0;
        dut->i_ddr3_addr = a; dut->i_ddr3_din = v; dut->i_ddr3_be = 0xFF;
        advance_mem_cycle();
        dut->i_ddr3_we = 0;

        while (dut->o_ddr3_busy) advance_mem_cycle();
        dut->i_ddr3_rd = 1; dut->i_ddr3_addr = a; dut->i_ddr3_burstcnt = 1;
        advance_mem_cycle();
        dut->i_ddr3_rd = 0;

        int timeout = 2000;
        bool got = false;
        while (!got && timeout-- > 0) {
            if (dut->o_ddr3_dout_ready) {
                if (dut->o_ddr3_dout != v) fail("n64_pr_rdram RAW coherence mismatch");
                got = true;
            }
            advance_mem_cycle();
        }
        if (!got) fail("n64_pr_rdram RAW timeout");
    }

    // Inject i_hram_rsp_error and verify sticky o_rsp_error latches and clears on reset
    if (dut->o_rsp_error) fail("n64_pr_rdram unexpected o_rsp_error before injection");
    inject_next_rsp_err = true;
    while (dut->o_ddr3_busy) advance_mem_cycle();
    dut->i_ddr3_rd = 1; dut->i_ddr3_addr = 8; dut->i_ddr3_burstcnt = 1;
    advance_mem_cycle();
    dut->i_ddr3_rd = 0;
    {
        int timeout = 2000;
        while (!dut->o_ddr3_dout_ready && timeout-- > 0) advance_mem_cycle();
        if (timeout <= 0) fail("n64_pr_rdram error-injection read timeout");
    }
    if (!dut->o_rsp_error) fail("n64_pr_rdram o_rsp_error did not latch");
    if (dut->o_rsp_overflow) fail("n64_pr_rdram rsp overflow");

    // Assert reset after error injection and verify sticky o_rsp_error clears and reads recover
    dut->i_rst_mem = 1; dut->i_rst_hram = 1;
    rsp_q.clear();
    prev_cmd_valid = false;
    for (int i = 0; i < 10; ++i) advance_mem_cycle();
    dut->i_rst_mem = 0; dut->i_rst_hram = 0;
    for (int i = 0; i < 10; ++i) advance_mem_cycle();
    if (dut->o_rsp_error) fail("n64_pr_rdram o_rsp_error did not clear on reset");
    while (dut->o_ddr3_busy) advance_mem_cycle();
    dut->i_ddr3_rd = 1; dut->i_ddr3_addr = 8; dut->i_ddr3_burstcnt = 1;
    advance_mem_cycle();
    dut->i_ddr3_rd = 0;
    {
        int timeout = 2000;
        while (!dut->o_ddr3_dout_ready && timeout-- > 0) advance_mem_cycle();
        if (timeout <= 0 || dut->o_ddr3_dout != golden[8]) fail("n64_pr_rdram post-reset recovery failed");
    }
    delete dut;
    std::printf("PASS: n64_pr_rdram\n");
}

// -----------------------------------------------------------------------------
// Test 2: n64_pr_cart (62.5 MHz core <-> 100 MHz 256-bit DDR4, incl. unaligned)
// -----------------------------------------------------------------------------
static void test_cart() {
    auto* dut = new Vn64_pr_cart;
    const size_t MEM_BYTES = 4096;
    std::vector<uint8_t> mem(MEM_BYTES, 0);
    std::vector<uint8_t> golden(MEM_BYTES, 0);

    struct RspBeat { uint8_t b[32]; int delay; bool err; };
    std::deque<RspBeat> rsp_q;
    bool inject_next_ddr_err = false;
    bool stall_ddr_cmd = false;
    uint32_t ddr_wr_cmds = 0;
    std::vector<uint32_t> fired_rd_addrs;
    bool prev_ddr_cmd_valid = false;
    uint32_t prev_ddr_cmd_addr = 0, prev_ddr_cmd_wstrb = 0;
    bool prev_ddr_cmd_we = false;

    dut->i_clk_core = 0; dut->i_clk_host = 0;
    dut->i_rst_core = 1; dut->i_rst_host = 1;
    dut->i_sdram_ena = 0; dut->i_sdram_rnw = 1;
    dut->i_sdram_addr = 0; dut->i_sdram_be = 0xF; dut->i_sdram_wdata = 0;
    dut->i_ddr_cmd_ready = 1; dut->i_ddr_rsp_valid = 0; dut->i_ddr_rsp_error = 0;

    uint64_t t_core = 0, t_host = 0;
    uint32_t rng = 0xCAFEBABEu;
    auto next_rng = [&]() { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; };

    auto step_host = [&]() {
        dut->i_ddr_cmd_ready = stall_ddr_cmd ? 0 : (((next_rng() % 3) != 0) ? 1 : 0);
        if (!rsp_q.empty() && rsp_q.front().delay == 0) {
            dut->i_ddr_rsp_valid = 1;
            dut->i_ddr_rsp_error = rsp_q.front().err ? 1 : 0;
            for (int w = 0; w < 8; ++w) {
                uint32_t v = 0;
                for (int j = 0; j < 4; ++j) v |= (uint32_t)rsp_q.front().b[w*4 + j] << (j * 8);
                dut->i_ddr_rsp_data[w] = v;
            }
        } else {
            dut->i_ddr_rsp_valid = 0;
            dut->i_ddr_rsp_error = 0;
        }
        dut->eval();
        if (!dut->i_rst_host && prev_ddr_cmd_valid) {
            if (!dut->o_ddr_cmd_valid || dut->o_ddr_cmd_addr != prev_ddr_cmd_addr ||
                dut->o_ddr_cmd_we != prev_ddr_cmd_we || dut->o_ddr_cmd_wstrb != prev_ddr_cmd_wstrb) {
                fail("n64_pr_cart o_ddr_cmd_* changed while stalled");
            }
        }
        bool cmd_fire = !dut->i_rst_host && dut->o_ddr_cmd_valid && dut->i_ddr_cmd_ready;
        bool rsp_fire = !dut->i_rst_host && dut->i_ddr_rsp_valid && dut->o_ddr_rsp_ready;
        prev_ddr_cmd_valid = !dut->i_rst_host && dut->o_ddr_cmd_valid && !dut->i_ddr_cmd_ready;
        prev_ddr_cmd_addr  = dut->o_ddr_cmd_addr;
        prev_ddr_cmd_we    = dut->o_ddr_cmd_we;
        prev_ddr_cmd_wstrb = dut->o_ddr_cmd_wstrb;
        uint32_t base = dut->o_ddr_cmd_addr * 32;
        bool cmd_we = dut->o_ddr_cmd_we;
        uint32_t wstrb = dut->o_ddr_cmd_wstrb;
        uint32_t wdata[8];
        for (int i = 0; i < 8; ++i) wdata[i] = dut->o_ddr_cmd_wdata[i];

        dut->i_clk_host = 1; dut->eval();
        if (cmd_fire) {
            uint32_t off = base % MEM_BYTES;
            if (cmd_we) {
                ddr_wr_cmds++;
                for (int i = 0; i < 32; ++i) {
                    if ((wstrb & (1u << i)) && (off + i < MEM_BYTES)) {
                        uint32_t w = wdata[i / 4];
                        mem[off + i] = (w >> ((i % 4) * 8)) & 0xFF;
                    }
                }
            } else {
                fired_rd_addrs.push_back(base);
                RspBeat beat{};
                beat.delay = 3;
                beat.err   = inject_next_ddr_err;
                inject_next_ddr_err = false;
                for (int i = 0; i < 32; ++i) beat.b[i] = (off + i < MEM_BYTES) ? mem[off + i] : 0;
                rsp_q.push_back(beat);
            }
        }
        if (rsp_fire) {
            rsp_q.pop_front();
        } else if (!rsp_q.empty() && rsp_q.front().delay > 0) {
            rsp_q.front().delay--;
        }
        dut->i_clk_host = 0; dut->eval();
    };

    auto advance_core_cycle = [&]() {
        // 62.5 MHz (16000 ps) vs 100 MHz (10000 ps)
        t_core += 16000;
        while (t_host + 10000 <= t_core) {
            t_host += 10000;
            step_host();
        }
        dut->i_clk_core = 1; dut->eval();
        dut->i_clk_core = 0; dut->eval();
    };

    for (int i = 0; i < 20; ++i) advance_core_cycle();
    dut->i_rst_core = 0; dut->i_rst_host = 0;
    for (int i = 0; i < 10; ++i) advance_core_cycle();

    // Write every 2-byte aligned offset across multiple 32-byte lines (including byte 30!)
    for (uint32_t addr = 0; addr < 256; addr += 2) {
        uint32_t val = 0x10203040u + addr * 0x01010101u;
        uint8_t be = (addr % 6 == 0) ? 0x3 : ((addr % 6 == 2) ? 0xC : 0xF);
        for (int b = 0; b < 4; ++b) {
            if (be & (1u << b)) golden[addr + b] = (val >> (b * 8)) & 0xFF;
        }
        dut->i_sdram_ena = 1; dut->i_sdram_rnw = 0;
        dut->i_sdram_addr = addr; dut->i_sdram_be = be; dut->i_sdram_wdata = val;
        advance_core_cycle();
        dut->i_sdram_ena = 0;
        int timeout = 500;
        while (!dut->o_sdram_done && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart write timeout");
    }

    // Read back every 2-byte aligned offset (including byte 30, 62, 94 crossing 32B boundaries!)
    for (uint32_t addr = 0; addr < 256; addr += 2) {
        uint32_t exp = 0;
        for (int b = 0; b < 4; ++b) exp |= (uint32_t)golden[addr + b] << (b * 8);
        dut->i_sdram_ena = 1; dut->i_sdram_rnw = 1;
        dut->i_sdram_addr = addr; dut->i_sdram_be = 0xF;
        advance_core_cycle();
        dut->i_sdram_ena = 0;
        int timeout = 500;
        while (!dut->o_sdram_done && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart read timeout");
        if (dut->o_sdram_rdata != exp) {
            std::fprintf(stderr, "CART mismatch addr=0x%x got=%08x exp=%08x\n", addr, dut->o_sdram_rdata, exp);
            fail("n64_pr_cart data mismatch");
        }
    }

    // Verify split write at byte 30 does NOT assert o_sdram_done while DDR commands are stalled
    stall_ddr_cmd = true;
    uint32_t wr_before = ddr_wr_cmds;
    dut->i_sdram_ena = 1; dut->i_sdram_rnw = 0;
    dut->i_sdram_addr = 30; dut->i_sdram_be = 0xF; dut->i_sdram_wdata = 0xAABBCCDDu;
    advance_core_cycle();
    dut->i_sdram_ena = 0;
    for (int i = 0; i < 20; ++i) {
        if (dut->o_sdram_done) fail("n64_pr_cart acknowledged split write before DDR accepted both halves");
        advance_core_cycle();
    }
    stall_ddr_cmd = false;
    {
        int timeout = 500;
        while (!dut->o_sdram_done && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart split write completion timeout");
        if (ddr_wr_cmds - wr_before != 2) fail("n64_pr_cart split write did not issue 2 DDR writes");
    }
    // Immediately read back byte 30 (interleaved split write -> split read)
    dut->i_sdram_ena = 1; dut->i_sdram_rnw = 1;
    dut->i_sdram_addr = 30; dut->i_sdram_be = 0xF;
    advance_core_cycle();
    dut->i_sdram_ena = 0;
    {
        int timeout = 500;
        while (!dut->o_sdram_done && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart split readback timeout");
        if (dut->o_sdram_rdata != 0xAABBCCDDu) fail("n64_pr_cart split write->read mismatch");
    }

    // Pipelined reads on o_sdram_reqprocessed (exercises read_open gating) + high cart address (>= 16 MiB)
    {
        fired_rd_addrs.clear();
        const uint32_t hi_addr = 0x0100001Eu; // 16 MiB + 30 (aliases to byte 30 in our 4 KiB model)
        dut->i_sdram_ena = 1; dut->i_sdram_rnw = 1;
        dut->i_sdram_addr = hi_addr; dut->i_sdram_be = 0xF;
        advance_core_cycle();
        dut->i_sdram_ena = 0;
        int timeout = 500;
        while (!dut->o_sdram_reqprocessed && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart reqprocessed timeout");
        // Immediately pipeline a second read while first is still in flight
        dut->i_sdram_ena = 1; dut->i_sdram_rnw = 1;
        dut->i_sdram_addr = 30; dut->i_sdram_be = 0xF;
        advance_core_cycle();
        dut->i_sdram_ena = 0;

        int done_cnt = 0;
        timeout = 1000;
        while (done_cnt < 2 && timeout-- > 0) {
            if (dut->o_sdram_done) {
                if (dut->o_sdram_rdata != 0xAABBCCDDu) fail("n64_pr_cart pipelined read mismatch");
                done_cnt++;
            }
            advance_core_cycle();
        }
        if (done_cnt != 2) fail("n64_pr_cart pipelined reads did not complete");
        const uint32_t exp_addrs[4] = {0x01000000u, 0x01000020u, 0x00000000u, 0x00000020u};
        if (fired_rd_addrs.size() != 4) fail("n64_pr_cart unexpected pipelined DDR read count");
        for (size_t i = 0; i < 4; ++i) {
            if (fired_rd_addrs[i] != exp_addrs[i]) fail("n64_pr_cart unexpected pipelined DDR read address");
        }
    }

    // Inject i_ddr_rsp_error on a split read and verify sticky o_ddr_error latches
    if (dut->o_ddr_error) fail("n64_pr_cart unexpected o_ddr_error before injection");
    inject_next_ddr_err = true;
    dut->i_sdram_ena = 1; dut->i_sdram_rnw = 1;
    dut->i_sdram_addr = 30; dut->i_sdram_be = 0xF;
    advance_core_cycle();
    dut->i_sdram_ena = 0;
    {
        int timeout = 500;
        while (!dut->o_sdram_done && timeout-- > 0) advance_core_cycle();
        if (timeout <= 0) fail("n64_pr_cart error-injection read timeout");
    }
    if (!dut->o_ddr_error) fail("n64_pr_cart o_ddr_error did not latch");
    delete dut;
    std::printf("PASS: n64_pr_cart\n");
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    test_rdram();
    test_cart();
    return 0;
}
