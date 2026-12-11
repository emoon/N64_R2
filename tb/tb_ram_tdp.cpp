// ram_tdp and ram_tdp_mixed against RamModel: random reads and writes on both ports.
// Shape comes from TB_ADDR_WIDTH_A / TB_DATA_WIDTH_A / TB_ADDR_WIDTH_B / TB_DATA_WIDTH_B.
// TB_BYTEENA_A, the number of port A write parts, is defined only for a top that has byteena_a.
#include "Vram.h"
#include "ram_model.h"

#ifdef TB_BYTEENA_A
const unsigned parts_a = TB_BYTEENA_A;
const bool has_byteena_a = true;
#else
const unsigned parts_a = 1;
const bool has_byteena_a = false;
#endif

struct Port {
    unsigned addr_width, data_width, parts;
    bool has_enables;
    uint64_t address = 0, data = 0, enables = 0;
    bool wren = false;

    unsigned part_width() const { return data_width / parts; }
    BitRange word() const { return {address * data_width, (address + 1) * data_width}; }
    BitRange part(unsigned i) const {
        const uint64_t lo = address * data_width + i * part_width();
        return {lo, lo + part_width()};
    }
    bool writes_part(unsigned i) const { return wren && ((enables >> i) & 1); }
    bool writes() const { return wren && enables; }

    bool writes_into(const BitRange& range) const {
        for (unsigned i = 0; i < parts; i++)
            if (writes_part(i) && part(i).overlaps(range)) return true;
        return false;
    }

    void randomize(Rng& rng) {
        address = rng.bits(addr_width);
        data = rng.bits(data_width);
        enables = has_enables ? rng.bits(parts) : 1;
        wren = rng.chance(50);
    }

    // q after the clock edge, given the memory before it.
    uint64_t expected_q(const RamModel& model) const {
        uint64_t q = model.read(address, data_width);
        for (unsigned i = 0; i < parts; i++) {
            if (!writes_part(i)) continue;
            const uint64_t part_mask = mask_bits(part_width()) << (i * part_width());
            q = (q & ~part_mask) | (data & part_mask);
        }
        return q;
    }

    void commit(RamModel& model) const {
        for (unsigned i = 0; i < parts; i++)
            if (writes_part(i))
                model.write(address * parts + i, part_width(), data >> (i * part_width()));
    }
};

int main() {
    Port a{TB_ADDR_WIDTH_A, TB_DATA_WIDTH_A, parts_a, has_byteena_a};
    Port b{TB_ADDR_WIDTH_B, TB_DATA_WIDTH_B, 1, false};

    Vram dut;
    RamModel model(uint64_t(a.data_width) << a.addr_width);
    Rng rng;
    unsigned checks = 0, collisions = 0, write_readbacks = 0;

    for (unsigned cycle = 0; cycle < 200000; cycle++) {
        a.randomize(rng);
        b.randomize(rng);
        // Two ports writing the same bits on one edge store unspecified data: never do it.
        if (a.writes_into(b.word())) b.wren = false;

        dut.address_a = a.address;
        dut.data_a = a.data;
        dut.wren_a = a.wren;
#ifdef TB_BYTEENA_A
        dut.byteena_a = a.enables;
#endif
        dut.address_b = b.address;
        dut.data_b = b.data;
        dut.wren_b = b.wren;

        dut.clock = 0;
        dut.eval();
        dut.clock = 1;
        dut.eval();

        if (b.writes_into(a.word())) {
            collisions++;
        } else {
            TB_CHECK(dut.q_a == a.expected_q(model), "cycle %u: q_a=%llx expected %llx", cycle,
                     (unsigned long long)dut.q_a, (unsigned long long)a.expected_q(model));
            checks++;
            write_readbacks += a.writes();
        }
        if (a.writes_into(b.word())) {
            collisions++;
        } else {
            TB_CHECK(dut.q_b == b.expected_q(model), "cycle %u: q_b=%llx expected %llx", cycle,
                     (unsigned long long)dut.q_b, (unsigned long long)b.expected_q(model));
            checks++;
            write_readbacks += b.writes();
        }
        a.commit(model);
        b.commit(model);
    }

    TB_CHECK(checks > 300000, "only %u checks ran", checks);
    TB_CHECK(write_readbacks > 50000, "same-port read-during-write was not exercised");
    TB_CHECK(collisions > 100, "the ports never touched the same word");
    std::printf("PASS %u checks, %u collisions skipped\n", checks, collisions);
    return 0;
}
