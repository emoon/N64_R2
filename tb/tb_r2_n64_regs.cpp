// r2_n64_regs with the host clock and the core clock in the given half-periods (TB_HOST_HALF,
// TB_CORE_HALF, in ticks; the core clock leads by TB_CORE_PHASE). Random register writes come from
// the host side and the core side outputs are compared with a model on every core clock edge.
//
// What is checked:
//   - a write changes its whole register in one core clock cycle, and nothing else
//   - a PIF_DATA write gives exactly one write pulse, with the address before it was incremented
//   - a write sent while another is in flight is dropped, changes nothing and sets STATUS[2]
//   - STATUS shows the PLL lock, memory quiet and rumble inputs, and the lock of each PLL also during reset
//   - a reset while a write is on its way delivers nothing afterwards, and later writes arrive once
#include "Vregs.h"
#include "r2_n64_regmap.h"
#include "ram_model.h"

#include <array>
#include <optional>

struct Write {
    unsigned addr;
    uint32_t data;
};

// The registers as the core sees them.
struct State {
    uint32_t ctrl = reg::CTRL_RESET;
    uint32_t sys = reg::SYS_RESET;
    std::array<uint32_t, 4> pad{};
    unsigned pif_next = 0;
    uint32_t trace_ctl = 0;
    uint32_t rom_size = 0;

    // pif_next is not an output: it is checked through the address of the next PIF write pulse.
    bool operator==(const State& other) const {
        return ctrl == other.ctrl && sys == other.sys && pad == other.pad && trace_ctl == other.trace_ctl && rom_size == other.rom_size;
    }

    // The registers that keep the low bits of what is written.
    void store_plain(const Write& w) {
        struct Plain {
            unsigned addr;
            uint32_t State::*field;
            uint32_t mask;
        };
        static const Plain kPlain[] = {{reg::CTRL, &State::ctrl, reg::CTRL_MASK},
                                       {reg::SYS, &State::sys, reg::SYS_MASK},
                                       {reg::TRACE_CTL, &State::trace_ctl, reg::TRACE_CTL_MASK},
                                       {reg::ROM_SIZE, &State::rom_size, reg::ROM_SIZE_MASK}};
        for (const Plain& plain : kPlain)
            if (w.addr == plain.addr) this->*plain.field = w.data & plain.mask;
    }

    State after(const Write& w) const {
        State s = *this;
        s.store_plain(w);
        const bool pad = w.addr >= reg::PAD0 && w.addr < reg::PAD0 + 16 && w.addr % 4 == 0;
        if (pad) s.pad[(w.addr - reg::PAD0) / 4] = w.data;
        if (w.addr == reg::PIF_ADDR) s.pif_next = w.data & 0x7ff;
        if (w.addr == reg::PIF_DATA) s.pif_next = (pif_next + 1) & 0x7ff;
        return s;
    }
};

static State outputs(const Vregs& dut) {
    State s;
    s.ctrl = dut.o_ctrl;
    s.sys = dut.o_sys;
    for (unsigned i = 0; i < 4; i++) s.pad[i] = dut.o_pad[i];
    s.trace_ctl = dut.o_trace_ctl;
    s.rom_size = dut.o_rom_size;
    return s;
}

struct Bench {
    Vregs dut;
    Rng rng;
    State model;
    std::optional<Write> in_flight;
    bool arrived = false;    // the write in flight has reached the core side
    bool overlap = false;    // phase 2: also send while a write is in flight
    bool quiet = false;      // send nothing
    unsigned tick = 0, host_edges = 0, rumble_age = 0;
    uint32_t pc_seed = 1;
    unsigned delivered = 0, pif_pulses = 0, dropped = 0, whole_register_changes = 0;

    // Advances one tick and reports which clocks rose.
    struct Edges {
        bool host, core;
    };
    Edges step() {
        tick++;
        const unsigned core_tick = tick + TB_CORE_PHASE;
        const Edges edges{tick % (2 * TB_HOST_HALF) == TB_HOST_HALF, core_tick % (2 * TB_CORE_HALF) == TB_CORE_HALF};
        if (tick % TB_HOST_HALF == 0) dut.i_clk_host = !dut.i_clk_host;
        if (core_tick % TB_CORE_HALF == 0) dut.i_clk = !dut.i_clk;
        dut.eval();
        return edges;
    }

    // Leaves the address as it was: a write sent on the last host edge is still waiting for its clock.
    uint32_t read(unsigned addr) {
        const auto pending = dut.i_addr;
        dut.i_addr = addr;
        dut.eval();
        const uint32_t value = dut.o_rdata;
        dut.i_addr = pending;
        dut.eval();
        return value;
    }

    void reset() {
        dut.i_rst_host = dut.i_rst = 1;
        for (unsigned i = 0; i < 40; i++) step();
        model = State{};
        in_flight.reset();
        check_status_in_reset();
        dut.i_rst_host = dut.i_rst = 0;
        rumble_age = 0;
    }

    Write random_write() {
        static const unsigned addrs[] = {reg::CTRL,     reg::SYS,       reg::PAD0,     reg::PAD0 + 4, reg::PAD0 + 8,
                                         reg::PAD0 + 12, reg::PIF_ADDR, reg::PIF_DATA, reg::PIF_DATA, reg::TRACE_CTL,
                                         reg::ID,        reg::STATUS,   0x30,          reg::ROM_SIZE, 0xfc,
                                         reg::PAD0 + 1,  reg::PAD0 + 3};
        return {addrs[rng.gen() % std::size(addrs)], uint32_t(rng.bits(32))};
    }

    // True on a PIF write pulse, which must belong to the write in flight.
    bool pif_pulse() {
        if (!((dut.o_pif >> 43) & 1)) return false;
        TB_CHECK(in_flight && in_flight->addr == reg::PIF_DATA && !arrived, "tick %u: PIF write pulse with no write behind it",
                 tick);
        const unsigned addr = (dut.o_pif >> 32) & 0x7ff;
        const uint32_t data = uint32_t(dut.o_pif);
        TB_CHECK(addr == model.pif_next && data == in_flight->data, "tick %u: PIF write %03x=%08x, expected %03x=%08x", tick,
                 addr, data, model.pif_next, in_flight->data);
        pif_pulses++;
        return true;
    }

    bool waiting_for_write() const { return in_flight && !arrived; }

    // After a core clock edge. The write in flight has landed when something changes; from then on
    // the outputs must be the model's with that write applied in full.
    void check_core() {
        const State seen = outputs(dut);
        const bool changed = pif_pulse() || !(seen == model);
        if (waiting_for_write() && changed) {
            const State next = model.after(*in_flight);
            whole_register_changes += !(next == model);
            model = next;
            arrived = true;
        }
        TB_CHECK(seen == model, "tick %u: outputs differ from the model (ctrl %x/%x sys %x/%x)", tick, seen.ctrl, model.ctrl,
                 seen.sys, model.sys);
    }

    // The host found the write channel idle: the write in flight must have been applied by now.
    void retire() {
        if (!in_flight) return;
        const State next = model.after(*in_flight);
        if (!arrived) {
            TB_CHECK(next == model && in_flight->addr != reg::PIF_DATA, "tick %u: write %02x=%08x was never applied", tick,
                     in_flight->addr, in_flight->data);
            model = next;  // only pif_next can differ
        }
        delivered++;
        in_flight.reset();
    }

    // In reset STATUS shows the lock of each PLL and nothing else.
    void check_status_in_reset() {
        const bool was_quiet = quiet;
        quiet = true;    // nothing is sent
        rumble_age = 0;  // and the status inputs stay as set here
        dut.i_mem_quiet = 1;
        for (uint32_t plls = 0; plls <= reg::PLLS_ALL; plls++) {
            dut.i_pll_locked = plls;
            for (unsigned i = 0; i < 6 * TB_HOST_HALF; i++) step();
            TB_CHECK(read(reg::STATUS) == plls << reg::STATUS_PLLS_SHIFT, "STATUS in reset is %08x with PLL locks %x", read(reg::STATUS), plls);
        }
        quiet = was_quiet;
    }

    void drive_status_inputs() {
        if (++rumble_age < 64) return;
        const uint32_t status = read(reg::STATUS);
        TB_CHECK(((status >> reg::STATUS_RUMBLE_SHIFT) & 0xf) == dut.i_rumble, "tick %u: STATUS rumble %x, expected %x", tick,
                 status >> reg::STATUS_RUMBLE_SHIFT, dut.i_rumble);
        TB_CHECK(((status >> reg::STATUS_PLLS_SHIFT) & reg::PLLS_ALL) == dut.i_pll_locked, "tick %u: STATUS PLL bits %x, expected %x", tick,
                 status >> reg::STATUS_PLLS_SHIFT, dut.i_pll_locked);
        TB_CHECK((status & reg::STATUS_LOCKED) == (dut.i_pll_locked == reg::PLLS_ALL), "tick %u: STATUS lock bit wrong (%08x)", tick, status);
        TB_CHECK(bool(status & reg::STATUS_MEM_QUIET) == bool(dut.i_mem_quiet), "tick %u: STATUS memory quiet bit wrong (%08x)", tick, status);
        TB_CHECK(status >> reg::STATUS_END == 0, "tick %u: STATUS has upper bits set (%08x)", tick, status);
        TB_CHECK(read(reg::DBG_PC) == dut.i_dbg_pc && read(reg::DBG_SS) == dut.i_dbg_ss && read(reg::DBG_TRACE) == dut.i_dbg_trace &&
                     read(reg::DBG_MEM) == dut.i_dbg_mem && read(reg::DBG_REQ) == dut.i_dbg_req && read(reg::DBG_MUX) == dut.i_dbg_mux,
                 "tick %u: DBG registers %08x %08x %08x %08x %08x %08x", tick, read(reg::DBG_PC), read(reg::DBG_SS), read(reg::DBG_TRACE),
                 read(reg::DBG_MEM), read(reg::DBG_REQ), read(reg::DBG_MUX));
        dut.i_rumble = rng.bits(4);
        pc_seed = pc_seed * 1664525u + 1013904223u;  // not from rng: the stimulus of the other checks stays as it was
        dut.i_dbg_pc = pc_seed;
        dut.i_dbg_ss = ~pc_seed;
        dut.i_dbg_trace = pc_seed >> 3;
        dut.i_dbg_mem = pc_seed << 5;
        dut.i_dbg_req = pc_seed ^ 0x5a5a5a5a;
        dut.i_dbg_mux = pc_seed + 7;
        dut.i_mem_quiet = (pc_seed >> 16) & 1;
        dut.i_pll_locked = rng.chance(50) ? reg::PLLS_ALL : rng.bits(3);
        rumble_age = 0;
    }

    // After a host clock edge.
    void drive_host() {
        host_edges++;
        dut.i_we = 0;
        drive_status_inputs();
        const bool busy = read(reg::STATUS) & reg::STATUS_BUSY;
        if (!busy) retire();
        if (quiet || !rng.chance(30)) return;
        const bool send_anyway = overlap && rng.chance(20);
        if (busy && !send_anyway) return;
        send(random_write(), busy);
    }

    void send(const Write& w, bool busy) {
        dut.i_addr = w.addr;
        dut.i_wdata = w.data;
        dut.i_we = 1;
        dut.eval();
        if (busy) {
            dropped++;
        } else {
            in_flight = w;
            arrived = false;
        }
    }

    // Resets with a PIF write `ticks_after_send` ticks into its crossing. Nothing may come out
    // afterwards (check_core fails on a pulse or a changed register with no write behind it).
    void reset_in_flight(unsigned ticks_after_send) {
        quiet = true;
        run(20);
        send({reg::PIF_DATA, 0x5a5a5a5a}, false);
        for (unsigned i = 0; i < ticks_after_send; i++) step();
        dut.i_we = 0;
        reset();
        run(50);
        TB_CHECK(!(read(reg::STATUS) & reg::STATUS_BUSY), "the write channel stays busy after a reset");
        quiet = false;
    }

    void run(unsigned host_cycles) {
        for (const unsigned end = host_edges + host_cycles; host_edges < end;) {
            const Edges edges = step();
            if (edges.core) check_core();
            if (edges.host) drive_host();
        }
    }
};

int main() {
    Bench bench;
    bench.reset();
    TB_CHECK(bench.read(reg::ID) == reg::ID_VALUE, "ID reads %08x", bench.read(reg::ID));
    for (unsigned addr = reg::CTRL; addr < 0x100; addr += 4)
        TB_CHECK((addr >= reg::DBG_PC && addr <= reg::DBG_MUX) || bench.read(addr) == 0, "offset %02x reads %08x, only ID, STATUS and the DBG registers read back", addr, bench.read(addr));
    TB_CHECK(outputs(bench.dut) == State{}, "reset values are wrong");

    bench.run(200000);
    TB_CHECK(!(bench.read(reg::STATUS) & reg::STATUS_DROPPED), "STATUS reports a dropped write, none was sent");
    TB_CHECK(bench.dropped == 0, "the bench sent a write while busy in phase 1");

    bench.overlap = true;
    bench.run(200000);
    TB_CHECK(bench.dropped > 300, "only %u writes were sent while busy", bench.dropped);
    TB_CHECK(bench.read(reg::STATUS) & reg::STATUS_DROPPED, "STATUS does not report the dropped writes");
    bench.overlap = false;
    bench.run(2000);
    TB_CHECK(bench.read(reg::STATUS) & reg::STATUS_DROPPED, "the dropped flag cleared without a reset");

    TB_CHECK(bench.delivered > 20000, "only %u writes were delivered", bench.delivered);
    TB_CHECK(bench.pif_pulses > 2000, "only %u PIF writes were seen", bench.pif_pulses);
    TB_CHECK(bench.whole_register_changes > 10000, "only %u register changes were checked", bench.whole_register_changes);

    bench.reset();
    TB_CHECK(!(bench.read(reg::STATUS) & reg::STATUS_DROPPED), "reset does not clear the dropped flag");
    TB_CHECK(outputs(bench.dut) == State{}, "reset does not restore the registers");

    // every point of the crossing, then ordinary traffic again
    for (unsigned ticks = 0; ticks < 12 * TB_HOST_HALF + 8 * TB_CORE_HALF; ticks++) {
        bench.reset_in_flight(ticks);
        bench.run(40);
    }
    bench.run(5000);

    std::printf("PASS %u writes delivered, %u dropped, %u PIF writes, %u ticks\n", bench.delivered, bench.dropped,
                bench.pif_pulses, bench.tick);
    return 0;
}
