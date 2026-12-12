// Behavioural model of one APMemory x16 OPI PSRAM chip, taken unchanged from the r2-playstation2
// project (tb/hram_psram_model.h).
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <vector>

// Pad-side DDR half-cycle pin bundle driven into a single APMemory x16 OPI PSRAM chip.
struct HramPinInputs {
    bool     clk_active = false;
    bool     cs_op0_n   = true;
    bool     cs_op1_n   = true;
    uint16_t dq_op0     = 0;
    uint16_t dq_op1     = 0;
    bool     dq_oe      = false;
    uint8_t  dm_op0     = 0;
    uint8_t  dm_op1     = 0;
    bool     dm_oe      = false;
};

// Cycle-accurate behavioral model of a single APMemory x16 OPI PSRAM chip
// (APS256XXN / APS512XXN, 64 MiB modeled, 2 KiB rows, DDR x16 DQ + 2-bit DQSDM).
// A burst that crosses a 1 KiB boundary counts as an error: the chips on the R2 wrap a burst there.
struct HramPsramChip {
    static constexpr uint32_t kMemBytes = 64u << 20;  // 64 MiB per chip
    static constexpr uint32_t kRowBytes = 2048u;      // 2 KiB per row (8 KiB x4)
    static constexpr uint32_t kBurstBytes = 1024u;    // a burst stays inside one of these

    std::vector<uint8_t> mem;
    std::array<uint8_t, 16> mr{};

    // Configurable model parameters
    uint32_t min_tcph = 3;
    uint32_t max_tcem = 800;
    uint32_t rt_delay = 2;
    bool inject_refresh = false;
    uint32_t extra_rlat = 0;  // variable pushout cycles (0..RLC) when !fixed_latency()

    // Protocol violation counters
    uint32_t err_tcph = 0;
    uint32_t err_tcem = 0;
    uint32_t err_row_overflow = 0;
    uint32_t err_not_x16 = 0;
    uint32_t err_bad_cmd = 0;
    uint32_t err_not_reset = 0;

    // Stats
    uint32_t reset_count = 0;
    uint32_t mr_writes = 0;
    uint32_t mr_reads = 0;
    uint32_t array_reads = 0;
    uint32_t array_writes = 0;

    // Internal state
    bool was_reset = false;
    bool cs_prev_low = false;
    uint32_t cs_high_cnt = 100;
    uint32_t cs_low_cnt = 0;
    uint32_t cyc_in_tx = 0;
    uint8_t cmd = 0;
    uint32_t addr = 0;
    uint32_t cur_col = 0;
    uint32_t row_base = 0;
    uint32_t burst_end = 0;  // column where the burst would wrap
    uint32_t active_rlat = 0;
    uint32_t active_wlat = 0;
    bool cur_refresh_2x = false;
    bool in_reset_cmd = false;
    uint8_t chip_id_val = 0;

    struct RdOut {
        uint16_t dq0 = 0;
        uint16_t dq1 = 0;
        uint8_t  dm0 = 0;
        uint8_t  dm1 = 0;
    };
    std::deque<RdOut> rd_pipe;

    explicit HramPsramChip(uint8_t chip_id = 0) : mem(kMemBytes, 0) {
        reset_regs(chip_id);
        for (uint32_t i = 0; i < rt_delay; ++i) rd_pipe.push_back(RdOut{});
    }

    void reset_regs(uint8_t chip_id) {
        chip_id_val = chip_id;
        mr.fill(0);
        mr[0] = 0x08;  // Default RL=5, variable latency
        mr[1] = uint8_t(0x8D | ((chip_id & 0x3u) << 5));  // APMemory vendor 01101 + chip tag
        mr[2] = 0xAB;  // Density / KGD ID
        mr[4] = 0x40;  // Default WL=5
        mr[8] = 0x00;  // Default x8 mode until host sets MR8[6]=1
    }

    uint32_t decode_rlc() const {
        static constexpr std::array<uint32_t, 8> kRlcTable = {3, 4, 5, 6, 7, 8, 9, 7};
        return kRlcTable[(mr[0] >> 2) & 0x7u];
    }

    uint32_t decode_wlc() const {
        static constexpr std::array<uint32_t, 8> kWlcTable = {3, 7, 5, 9, 4, 8, 6, 7};
        return kWlcTable[(mr[4] >> 5) & 0x7u];
    }

    bool fixed_latency() const { return (mr[0] & 0x20u) != 0; }
    bool x16_enabled() const { return (mr[8] & 0x40u) != 0; }
    bool is_read_cmd() const { return cmd == 0x20u || cmd == 0x00u || cmd == 0x40u; }
    bool is_array_read() const { return cmd == 0x20u || cmd == 0x00u; }
    bool is_array_write() const { return cmd == 0xA0u || cmd == 0x80u; }

    uint32_t total_errors() const {
        return err_tcph + err_tcem + err_row_overflow + err_not_x16 + err_bad_cmd + err_not_reset;
    }

    RdOut tick(const HramPinInputs& in) {
        RdOut out_now{};
        if (in.cs_op0_n) {
            handle_deselected();
        } else {
            track_cs_low();
            if (in.clk_active) {
                step_active_clock(in, out_now);
            }
        }
        rd_pipe.push_back(out_now);
        RdOut ret = rd_pipe.front();
        rd_pipe.pop_front();
        return ret;
    }

private:
    void handle_deselected() {
        if (cs_prev_low) {
            if (in_reset_cmd && cs_low_cnt >= 4) {
                was_reset = true;
                ++reset_count;
                reset_regs(chip_id_val);
            }
            in_reset_cmd = false;
            cs_high_cnt = 1;
        } else {
            ++cs_high_cnt;
        }
        cs_prev_low = false;
        cs_low_cnt = 0;
        cyc_in_tx = 0;
    }

    void track_cs_low() {
        if (!cs_prev_low) {
            if (was_reset && cs_high_cnt < min_tcph) ++err_tcph;
            cs_prev_low = true;
            cs_low_cnt = 1;
            cyc_in_tx = 0;
            return;
        }
        ++cs_low_cnt;
        if (cs_low_cnt > max_tcem) ++err_tcem;
    }

    void drive_ca_dm(RdOut& out_now, bool is_ca2) const {
        if (!is_read_cmd()) return;
        // Real APMemory APS256XXN-OBR: DQS/DM is Hi-Z during CA0..CA1 (inject 0x3 noise
        // to prove the controller ignores it) and driven LOW from CA2 through RLAT preamble.
        const uint8_t dm = is_ca2 ? 0x0u : 0x3u;
        out_now.dm0 = dm;
        out_now.dm1 = dm;
    }

    uint32_t compute_active_rlat(uint32_t rlc, uint32_t push) const {
        if (cmd == 0x40u) return rlc;
        if (fixed_latency()) return 2u * rlc;
        return rlc + std::min(push, rlc);
    }

    void step_ca0(const HramPinInputs& in, RdOut& out_now) {
        cmd = uint8_t(in.dq_op0 & 0xFFu);
        addr = 0;
        in_reset_cmd = (cmd == 0xFFu);
        if (!in_reset_cmd && !was_reset) ++err_not_reset;
        const uint32_t rlc = decode_rlc();
        const uint32_t push = inject_refresh ? rlc : extra_rlat;
        cur_refresh_2x = (cmd != 0x40u) && (fixed_latency() || push > 0u);
        active_rlat = compute_active_rlat(rlc, push);
        active_wlat = decode_wlc();
        drive_ca_dm(out_now, false);
    }

    void step_ca2(const HramPinInputs& in, RdOut& out_now) {
        const bool is_mr = (cmd == 0x40u || cmd == 0xC0u);
        addr |= (uint32_t(in.dq_op0 & 0xFFu) << 8);
        addr |= (uint32_t(in.dq_op1 & (is_mr ? 0xFFu : 0xFEu)));
        row_base = addr & ~(kRowBytes - 1u);
        cur_col  = (addr & 0x3FFu) << 1;  // x16 word addressing: CA[9:0] = 1024 words/row, CA[10] ignored
        burst_end = (cur_col & ~(kBurstBytes - 1u)) + kBurstBytes;
        drive_ca_dm(out_now, true);
        record_command_stats();
    }

    void check_x16_mode() {
        if (!x16_enabled()) ++err_not_x16;
    }

    void record_command_stats() {
        if (is_array_read()) {
            ++array_reads;
            check_x16_mode();
        } else if (is_array_write()) {
            ++array_writes;
            check_x16_mode();
        } else if (cmd == 0xC0u) {
            ++mr_writes;
        } else if (cmd == 0x40u) {
            ++mr_reads;
        } else {
            ++err_bad_cmd;
        }
    }

    static bool is_writable_mr(uint32_t reg_idx) {
        return reg_idx == 0u || reg_idx == 4u || reg_idx == 8u;
    }

    void step_mr_write(const HramPinInputs& in) {
        if (cyc_in_tx != 3u || !in.dq_oe) return;
        const uint32_t reg_idx = addr & 0xFu;
        if (is_writable_mr(reg_idx)) {
            mr[reg_idx] = uint8_t(in.dq_op0 & 0xFFu);
        }
    }

    void step_array_read(RdOut& out_now) {
        if (cyc_in_tx < 3u + active_rlat) return;
        if (cur_col + 4u > burst_end) {
            ++err_row_overflow;
            return;
        }
        const uint32_t byte_a = (row_base + cur_col) & (kMemBytes - 1u);
        out_now.dq0 = uint16_t(mem[byte_a]) | (uint16_t(mem[byte_a + 1]) << 8);
        out_now.dq1 = uint16_t(mem[byte_a + 2]) | (uint16_t(mem[byte_a + 3]) << 8);
        out_now.dm0 = 0x3u;
        out_now.dm1 = 0x0u;
        cur_col += 4u;
    }

    void step_array_write(const HramPinInputs& in) {
        if (cyc_in_tx < 2u + active_wlat) return;
        if (cur_col + 4u > burst_end) {
            ++err_row_overflow;
            return;
        }
        if (!in.dq_oe) return;
        const uint32_t byte_a = (row_base + cur_col) & (kMemBytes - 1u);
        if ((in.dm_op0 & 0x1u) == 0) mem[byte_a + 0] = uint8_t(in.dq_op0 & 0xFFu);
        if ((in.dm_op0 & 0x2u) == 0) mem[byte_a + 1] = uint8_t((in.dq_op0 >> 8) & 0xFFu);
        if ((in.dm_op1 & 0x1u) == 0) mem[byte_a + 2] = uint8_t(in.dq_op1 & 0xFFu);
        if ((in.dm_op1 & 0x2u) == 0) mem[byte_a + 3] = uint8_t((in.dq_op1 >> 8) & 0xFFu);
        cur_col += 4u;
    }

    void step_data_phase(const HramPinInputs& in, RdOut& out_now) {
        if (cmd == 0xC0u) {
            step_mr_write(in);
        } else if (cmd == 0x40u) {
            if (cyc_in_tx >= 3u + active_rlat) {
                const uint8_t v = mr[addr & 0xFu];
                out_now = RdOut{v, v, 0x3u, 0x0u};
            }
        } else if (is_array_read()) {
            step_array_read(out_now);
        } else if (is_array_write()) {
            step_array_write(in);
        }
    }

    void step_active_clock(const HramPinInputs& in, RdOut& out_now) {
        if (cyc_in_tx == 0u) {
            step_ca0(in, out_now);
        } else if (!in_reset_cmd) {
            if (cyc_in_tx == 1u) {
                addr |= (uint32_t(in.dq_op0 & 0xFFu) << 24) | (uint32_t(in.dq_op1 & 0xFFu) << 16);
                drive_ca_dm(out_now, false);
            } else if (cyc_in_tx == 2u) {
                step_ca2(in, out_now);
            } else {
                step_data_phase(in, out_now);
            }
        }
        ++cyc_in_tx;
    }
};
