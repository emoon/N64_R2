// The documented register map of the N64 block (rtl/r2/r2_n64_pkg.sv), written out for the tests.
#pragma once

#include <cstdint>

namespace reg {
const unsigned ID = 0x00, STATUS = 0x04, CTRL = 0x08, SYS = 0x0c, PAD0 = 0x10, PIF_ADDR = 0x20, PIF_DATA = 0x24;
const uint32_t ID_VALUE = 0x4e363401;
const uint32_t CTRL_MASK = 0x1f, SYS_MASK = 0x0fffffff;
const uint32_t CTRL_RESET = 0x1, SYS_RESET = 0x40;
const uint32_t STATUS_LOCKED = 1, STATUS_BUSY = 2, STATUS_DROPPED = 4, STATUS_FLAGS = 7;
const unsigned STATUS_RUMBLE_SHIFT = 4;
}  // namespace reg
