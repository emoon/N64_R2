// The documented register map of the N64 block (rtl/r2/r2_n64_pkg.sv and, for the HRAM_ names,
// rtl/r2/n64_hram_regs_pkg.sv), written out for the tests.
#pragma once

#include <cstdint>

namespace reg {
const unsigned ID = 0x00, STATUS = 0x04, CTRL = 0x08, SYS = 0x0c, PAD0 = 0x10, PIF_ADDR = 0x20, PIF_DATA = 0x24;
const uint32_t ID_VALUE = 0x4e363401;
const uint32_t CTRL_MASK = 0x1f, SYS_MASK = 0x0fffffff;
const uint32_t CTRL_RESET = 0x1, SYS_RESET = 0x40;
const uint32_t STATUS_LOCKED = 1, STATUS_BUSY = 2, STATUS_DROPPED = 4, STATUS_FLAGS = 7;
const unsigned STATUS_RUMBLE_SHIFT = 4;
const unsigned HRAM_STATUS = 0x40, HRAM_CFG0 = 0x44, HRAM_CFG1 = 0x48, HRAM_CMD = 0x4c, HRAM_MR = 0x50;
const uint32_t HRAM_STATUS_READY = 0xf, HRAM_STATUS_OVERFLOW = 0x10, HRAM_STATUS_MR_BUSY = 0x20;
const uint32_t HRAM_CFG0_RESET = 0x77432830, HRAM_CFG1_RESET = 0x74;
const uint32_t HRAM_CMD_REINIT = 1, HRAM_CMD_RESYNC = 2, HRAM_CMD_MR_READ = 1u << 16;
}  // namespace reg
