// Four chip models (hram_psram_model.h) on the pad-side ports of the RTL: packed vectors with chip
// c in element c. Every test with chips uses this, so the pin mapping is written once.
#pragma once

#include "hram_psram_model.h"
#include "ram_model.h"

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <vector>

#ifdef VL_USER_STOP
// Verilator calls this when an assertion in the RTL fails. Each test is one source file, so the
// definition can live here.
void vl_stop(const char* filename, int linenum, const char*) {
    std::fprintf(stderr, "FAIL: assertion at %s:%d\n", filename, linenum);
    std::exit(1);
}
#endif

// The pad-side outputs of the RTL for all four chips.
struct Hram4PadsOut {
    unsigned clk_active, cs_op0_n, cs_op1_n;
    uint64_t dq_op0, dq_op1;
    unsigned dq_oe, dm_op0, dm_op1, dm_oe;

    HramPinInputs chip(unsigned c) const {
        HramPinInputs in;
        in.clk_active = (clk_active >> c) & 1;
        in.cs_op0_n = (cs_op0_n >> c) & 1;
        in.cs_op1_n = (cs_op1_n >> c) & 1;
        in.dq_op0 = uint16_t(dq_op0 >> (16 * c));
        in.dq_op1 = uint16_t(dq_op1 >> (16 * c));
        in.dq_oe = (dq_oe >> c) & 1;
        in.dm_op0 = (dm_op0 >> (2 * c)) & 3;
        in.dm_op1 = (dm_op1 >> (2 * c)) & 3;
        in.dm_oe = (dm_oe >> c) & 1;
        return in;
    }
};

// The pad outputs of `dut`, whose port names start with `prefix` (o_pad_ or o_hram_).
#define HRAM4_PADS_OUT(dut, prefix)                                                                \
    Hram4PadsOut {                                                                                 \
        (dut).prefix##clk_active, (dut).prefix##cs_op0_n, (dut).prefix##cs_op1_n,                  \
        (dut).prefix##dq_op0, (dut).prefix##dq_op1, (dut).prefix##dq_oe, (dut).prefix##dm_op0,     \
        (dut).prefix##dm_op1, (dut).prefix##dm_oe                                                  \
    }

struct Hram4Chips {
    std::array<HramPsramChip, 4> chips{HramPsramChip(0), HramPsramChip(1), HramPsramChip(2), HramPsramChip(3)};
    unsigned missing = 0;  // bit c: chip c is not fitted, it sees nothing and drives nothing
    uint64_t dq0 = 0, dq1 = 0;  // what the chips drive since the last tick()
    unsigned dm0 = 0, dm1 = 0;

    HramPsramChip& operator[](unsigned c) { return chips[c]; }
    const HramPsramChip& operator[](unsigned c) const { return chips[c]; }
    auto begin() const { return chips.begin(); }
    auto end() const { return chips.end(); }

    // `bytes` bytes of chip `c` from byte `at`, little endian.
    uint64_t read(unsigned c, uint32_t at, unsigned bytes) const {
        uint64_t value = 0;
        for (unsigned k = 0; k < bytes; k++) value |= uint64_t(chips[c].mem.at(at + k)) << (8 * k);
        return value;
    }

    // One rising edge of the HyperRAM clock at the chips.
    void tick(const Hram4PadsOut& pads) {
        dq0 = dq1 = 0;
        dm0 = dm1 = 0;
        for (unsigned c = 0; c < chips.size(); c++) {
            if ((missing >> c) & 1) continue;
            const auto out = chips[c].tick(pads.chip(c));
            dq0 |= uint64_t(out.dq0) << (16 * c);
            dq1 |= uint64_t(out.dq1) << (16 * c);
            dm0 |= (out.dm0 & 3u) << (2 * c);
            dm1 |= (out.dm1 & 3u) << (2 * c);
        }
    }

    // Every byte of chip `c` that is not 0 must be one the test wrote; `wrote(offset)` says which
    // those are. With a check of the written bytes this shows the memory holds nothing else.
    template <class Wrote>
    void check_no_stray_bytes(unsigned c, Wrote wrote) const {
        const std::vector<uint8_t>& mem = chips[c].mem;
        const auto not_zero = [](uint8_t b) { return b != 0; };
        for (auto it = std::find_if(mem.begin(), mem.end(), not_zero); it != mem.end();
             it = std::find_if(it + 1, mem.end(), not_zero)) {
            const uint32_t at = uint32_t(it - mem.begin());
            TB_CHECK(wrote(at), "chip %u holds %02x at byte %x, which the test did not write", c, *it, at);
        }
    }
};

// Puts what `chips` drive on the pad inputs of `dut`, whose port names start with `prefix`.
#define HRAM4_PADS_IN(dut, prefix, chips)   \
    do {                                    \
        (dut).prefix##dq_ip0 = (chips).dq0; \
        (dut).prefix##dq_ip1 = (chips).dq1; \
        (dut).prefix##dm_ip0 = (chips).dm0; \
        (dut).prefix##dm_ip1 = (chips).dm1; \
    } while (0)
