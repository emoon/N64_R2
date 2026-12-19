#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include "verilated.h"
#include "Vpersona.h"

static void fail(const char* msg) {
    std::fprintf(stderr, "FAIL: %s\n", msg);
    std::exit(1);
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vpersona;

    // Initialize inputs
    dut->i_ddr_cmd_ready  = 1;
    dut->i_ddr_rsp_valid  = 0;
    dut->i_ddr_rsp_error  = 0;
    dut->i_ddr_wrsp_valid = 0;
    dut->i_ddr_wrsp_error = 0;
    dut->i_ddr_wrsp_lines = 0;
    dut->i_hram_cmd_ready  = 1;
    dut->i_hram_rsp_valid  = 0;
    dut->i_hram_rsp_error  = 0;
    dut->i_hram_wrsp_valid = 0;
    dut->i_hram_wrsp_error = 0;
    dut->i_hram_wrsp_lines = 0;
    dut->i_hram_init_done  = 1;

    dut->i_clk_ram = 0; dut->i_clk_sys = 0; dut->i_clk_cpu = 0; dut->i_clk_gpu = 0;
    dut->i_clk_n64_1x = 0; dut->i_clk_n64_93 = 0; dut->i_clk_n64_2x = 0; dut->i_clk_n64_vid = 0;
    dut->i_n64_pll_locked = 3;
    dut->i_pll_locked = 1;
    dut->i_rst_n = 0;
    dut->i_clk_host = 0;
    dut->i_rst_host = 1;
    dut->i_addr = 0; dut->i_we = 0; dut->i_wdata = 0; dut->i_re = 0;
    dut->i_sdram_clk_fb = 0;
    dut->i_sdr_dq_q_neg = 0; dut->i_sdr_dq_q_hi = 0; dut->i_sdr_dq_raw = 0;

    auto tick = [&]() {
        // Toggle all clocks in lockstep for smoke verification of persona glue
        dut->i_clk_host = 1; dut->i_clk_gpu = 1;
        dut->i_clk_n64_1x = 1; dut->i_clk_n64_93 = 1; dut->i_clk_n64_2x = 1; dut->i_clk_n64_vid = 1;
        dut->eval();
        dut->i_clk_host = 0; dut->i_clk_gpu = 0;
        dut->i_clk_n64_1x = 0; dut->i_clk_n64_93 = 0; dut->i_clk_n64_2x = 0; dut->i_clk_n64_vid = 0;
        dut->eval();
    };

    auto reg_rd = [&](uint16_t addr) -> uint32_t {
        dut->i_addr = addr;
        dut->i_re = 1;
        dut->eval();
        uint32_t v = dut->o_rdata;
        tick();
        dut->i_re = 0;
        return v;
    };

    for (int i = 0; i < 10; ++i) tick();
    dut->i_rst_host = 0;
    dut->i_rst_n = 1;
    for (int i = 0; i < 20; ++i) tick();

    // 1. REG_ID and regs_sel decode
    uint32_t id = reg_rd(0x000);
    if (id != 0x4E363401u) {
        std::fprintf(stderr, "REG_ID got 0x%08x exp 0x4E363401\n", id);
        fail("r2_n64_persona REG_ID mismatch");
    }
    if (reg_rd(0x100) != 0u) fail("r2_n64_persona unmapped window 0x100 non-zero");

    // 2. STATUS (0x04) [10:8] (hram, video, core) and o_locked
    uint32_t st = reg_rd(0x004);
    if (((st >> 8) & 7u) != 7u) {
        std::fprintf(stderr, "STATUS=0x%08x expected [10:8]=7\n", st);
        fail("r2_n64_persona STATUS pll_locked_bus mismatch");
    }
    if (!dut->o_locked) fail("r2_n64_persona o_locked low when PLLs locked");

    // 3. Inject HyperRAM + DDR write-response errors and verify REG_DBG_MEM (0x34) [3:0]
    if ((reg_rd(0x034) & 0xFu) != 0u) fail("r2_n64_persona unexpected initial fault bits");
    dut->i_hram_wrsp_valid = 1; dut->i_hram_wrsp_error = 1;
    dut->i_ddr_wrsp_valid  = 1; dut->i_ddr_wrsp_error  = 1;
    tick();
    dut->i_hram_wrsp_valid = 0; dut->i_hram_wrsp_error = 0;
    dut->i_ddr_wrsp_valid  = 0; dut->i_ddr_wrsp_error  = 0;
    for (int i = 0; i < 6; ++i) tick();
    uint32_t dbg = reg_rd(0x034);
    if ((dbg & 0xAu) != 0xAu) {
        std::fprintf(stderr, "REG_DBG_MEM=0x%08x expected bits 1 and 3 set\n", dbg);
        fail("r2_n64_persona wrsp error bits not latched");
    }

    // 4. Drop i_hram_init_done: u_regs must stay responsive, STATUS[10] drops to 0,
    //    and host-latched sticky fault bits must survive HyperRAM re-init!
    dut->i_hram_init_done = 0;
    for (int i = 0; i < 8; ++i) tick();
    if (reg_rd(0x000) != 0x4E363401u) fail("r2_n64_persona u_regs unresponsive during hram reinit");
    st = reg_rd(0x004);
    if (((st >> 10) & 1u) != 0u) fail("r2_n64_persona STATUS[10] did not reflect hram_init_done=0");
    dbg = reg_rd(0x034);
    if ((dbg & 0xAu) != 0xAu) fail("r2_n64_persona sticky fault bits lost during hram reinit");

    dut->i_hram_init_done = 1;
    for (int i = 0; i < 8; ++i) tick();
    st = reg_rd(0x004);
    if (((st >> 10) & 1u) != 1u) fail("r2_n64_persona STATUS[10] did not recover after hram_init_done=1");

    // 5. Verify SDRAM pad outputs stay idle
    if (!dut->o_sdr_ras_l || !dut->o_sdr_cas_l || !dut->o_sdr_we_l || !dut->o_sdr_cs_l || !dut->o_sdr_rst) {
        fail("r2_n64_persona SDRAM outputs not idle");
    }

    delete dut;
    std::printf("PASS: r2_n64_persona\n");
    return 0;
}
