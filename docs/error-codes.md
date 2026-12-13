# Core Error Codes

When the N64 core detects an internal error, the on-screen error overlay displays a hexadecimal bitmask. Multiple bits can be set at once.

| Bit | Meaning |
|---|---|
| 0 | Memory access to an unmapped area |
| 1 | CPU instruction not implemented (currently cache commands only) |
| 2 | CPU stall timeout |
| 3 | DDR3 timeout |
| 4 | FPU internal exception |
| 5 | PI error |
| 6 | Critical exception occurred (heuristic; may be a false positive) |
| 7 | PIF used all 64 bytes for external communication, or unusual EEPROM command length |
| 8 | RSP instruction not implemented |
| 9 | RSP stall timeout |
| 10 | RDP command not implemented |
| 11 | RDP combine mode not implemented |
| 12 | RDP combine alpha function not implemented |
| 13 | SDRAM mux timeout |
| 14 | Texture mode not implemented |
| 15 | Render mode not implemented (two-pass or copy) |
| 16 | RSP read FIFO overflow |
| 17 | DDR3/RSP write FIFO overflow |
| 18 | RSP IMEM/DMEM write/read address collision |
| 19 | DDR3 requester attempted to read or write outside RDRAM |
| 20 | RSP DMA attempted to write outside RDRAM |
| 21 | RDP pixel writeback attempted to write outside RDRAM |
| 22 | RDP Z writeback attempted to write outside RDRAM |
| 23 | RSP PC modified by register access while RSP is running |
| 24 | VI line processing did not complete in time |
| 25 | RDP mux missed a request |
| 26 | CPU write FIFO full (internal CPU logic error) |
| 27 | Simultaneous TLB access from multiple sources |
| 28 | PI DMA attempted to write outside RDRAM |
