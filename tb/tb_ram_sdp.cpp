// ram_sdp against RamModel: random writes and reads on two free-running clocks.
// Shape comes from TB_ADDR_WIDTH / TB_DATA_WIDTH / TB_SEL_WIDTH, clock half-periods (in ticks)
// from TB_WR_HALF / TB_RD_HALF.
#include "Vram.h"
#include "ram_model.h"

const unsigned addr_width = TB_ADDR_WIDTH, data_width = TB_DATA_WIDTH, sel_width = TB_SEL_WIDTH;
const unsigned q_width = data_width >> sel_width;

// What q must show, and how much of the read port's behaviour has been seen.
struct ReadPort {
    uint64_t expected = 0;
    bool expected_known = false;
    unsigned checks = 0, reads = 0, collisions = 0, slices_seen = 0, holds = 0;

    // A read clock edge, given the memory before it and whether the write port writes on this tick.
    void edge(const Vram& dut, const RamModel& model, bool writes) {
        if (!dut.rdclken) {
            holds++;
            return;
        }
        const BitRange read{dut.rdaddress * uint64_t(q_width), (dut.rdaddress + 1) * uint64_t(q_width)};
        const BitRange written{dut.wraddress * uint64_t(data_width),
                               (dut.wraddress + 1) * uint64_t(data_width)};
        expected = model.read(dut.rdaddress, q_width);
        expected_known = !(writes && read.overlaps(written));
        (expected_known ? reads : collisions)++;
        slices_seen |= 1u << (dut.rdaddress & mask_bits(sel_width));
    }

    void check(const Vram& dut, unsigned tick) {
        if (!expected_known) return;
        TB_CHECK(dut.q == expected, "tick %u: q=%llx expected %llx", tick,
                 (unsigned long long)dut.q, (unsigned long long)expected);
        checks++;
    }

    void check_coverage() const {
        TB_CHECK(reads > 20000, "only %u reads were checked", reads);
        TB_CHECK(holds > 1000, "rdclken low was not exercised");
        TB_CHECK(slices_seen == mask_bits(1u << sel_width), "not every read slice was selected");
    }
};

static void randomize_write(Vram& dut, Rng& rng) {
    dut.wraddress = rng.bits(addr_width);
    dut.data = rng.bits(data_width);
    dut.wren = rng.chance(60);
}

static void randomize_read(Vram& dut, Rng& rng) {
    dut.rdaddress = rng.bits(addr_width + sel_width);
    dut.rdclken = rng.chance(75);
}

static void toggle_clocks(Vram& dut, unsigned tick) {
    if (tick % TB_WR_HALF == 0) dut.wrclock = !dut.wrclock;
    if (tick % TB_RD_HALF == 0) dut.rdclock = !dut.rdclock;
}

int main() {
    Vram dut;
    RamModel model(uint64_t(data_width) << addr_width);
    Rng rng;
    ReadPort read_port;

    dut.wrclock = dut.rdclock = 0;
    dut.wren = 0;
    dut.rdclken = 0;
    dut.eval();

    for (unsigned tick = 1; tick <= 400000; tick++) {
        const bool wr_edge = tick % (2 * TB_WR_HALF) == TB_WR_HALF;
        const bool rd_edge = tick % (2 * TB_RD_HALF) == TB_RD_HALF;
        toggle_clocks(dut, tick);

        const bool writes = wr_edge && dut.wren;
        if (rd_edge) read_port.edge(dut, model, writes);
        if (writes) model.write(dut.wraddress, data_width, dut.data);

        dut.eval();
        read_port.check(dut, tick);

        if (wr_edge) randomize_write(dut, rng);
        if (rd_edge) randomize_read(dut, rng);
        dut.eval();
    }

    read_port.check_coverage();
    std::printf("PASS %u reads, %u q checks, %u collisions skipped\n", read_port.reads,
                read_port.checks, read_port.collisions);
    return 0;
}
