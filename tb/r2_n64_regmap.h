// The documented register map of the N64 block (rtl/r2/r2_n64_pkg.sv and, for the HRAM_ names,
// rtl/r2/n64_hram_regs_pkg.sv), written out for the tests.
#pragma once

#include <cstdint>

namespace reg {
const unsigned ID = 0x00, STATUS = 0x04, CTRL = 0x08, SYS = 0x0c, PAD0 = 0x10, PIF_ADDR = 0x20, PIF_DATA = 0x24, DBG_PC = 0x28, DBG_SS = 0x2c, TRACE_CTL = 0x2c, DBG_TRACE = 0x30, DBG_MEM = 0x34, DBG_REQ = 0x38, DBG_MUX = 0x3c, ROM_SIZE = 0x60;
const uint32_t ID_VALUE = 0x4e363401;
const uint32_t CTRL_MASK = 0x1f, SYS_MASK = 0x0fffffff, ROM_SIZE_MASK = 0x07ffffff, TRACE_CTL_MASK = 0x3fff;
const uint32_t CTRL_RESET = 0x1, SYS_RESET = 0x40;
const uint32_t STATUS_LOCKED = 1, STATUS_BUSY = 2, STATUS_DROPPED = 4, STATUS_FLAGS = 7;  // FLAGS: the three of the write channel
const uint32_t STATUS_MEM_QUIET = 8;
const unsigned STATUS_RUMBLE_SHIFT = 4, STATUS_PLLS_SHIFT = 8, STATUS_END = 11;  // nothing at STATUS_END and above
const uint32_t PLLS_ALL = 7;  // core, video and HyperRAM clocks
const uint32_t TRACE_CTL_STOP = 1u << 13;  // the low 10 bits select the entry DBG_TRACE returns
const uint32_t DBG_SS_CORE_MASK = 0x3f;    // sequencer state and its hold of the CPU, from the core
const uint32_t DBG_SS_RDRAM_BUSY = 1u << 8, DBG_SS_RDRAM_WE = 1u << 9, DBG_SS_RDRAM_RD = 1u << 10, DBG_SS_RDRAM_DATA = 1u << 11;
const uint32_t DBG_SS_RDRAM_MASK = 0xf00;
const unsigned DBG_SS_BUSY_CLOCKS_SHIFT = 16;
const uint32_t DBG_MEM_COMMANDS_MASK = 0xffff, DBG_MEM_WAITING = 1u << 20, DBG_MEM_HOST = 1u << 23;
const uint32_t DBG_MEM_RDRAM_MASK = 0x1fu << 24, DBG_MEM_RDRAM_FIFO_EMPTY = 1u << 26;
const unsigned HRAM_STATUS = 0x40, HRAM_CFG0 = 0x44, HRAM_CFG1 = 0x48, HRAM_CMD = 0x4c, HRAM_MR = 0x50;
const uint32_t HRAM_STATUS_READY = 0xf, HRAM_STATUS_OVERFLOW = 0x10, HRAM_STATUS_MR_BUSY = 0x20;
const uint32_t HRAM_CFG0_RESET = 0x77432830, HRAM_CFG1_RESET = 0x74;
const uint32_t HRAM_CMD_REINIT = 1, HRAM_CMD_RESYNC = 2, HRAM_CMD_MR_READ = 1u << 16;
const unsigned HRAM_MEM_ADDR = 0x54, HRAM_MEM_DATA = 0x58, HRAM_MEM_CTRL = 0x5c;
const unsigned HRAM_MEM_CHIP_SHIFT = 23, HRAM_MEM_LEAD_SHIFT = 16;  // MEM_ADDR: chip above the beat; MEM_CTRL: lead
const uint32_t HRAM_MEM_READ = 1;                                   // MEM_CTRL, written
const uint32_t HRAM_MEM_BUSY = 1, HRAM_MEM_DROPPED = 2;             // MEM_CTRL, read
}  // namespace reg
