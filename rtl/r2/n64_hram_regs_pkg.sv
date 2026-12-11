// Register map of the HyperRAM bring-up and calibration registers (n64_hram_regs.sv), which are
// at 0x40..0x5F of the block's window. The rest of the window is in r2_n64_pkg.sv.
// The fields have the bit positions of the R2 platform's HyperRAM registers (R2_hram4_sys.sv), so
// calibration software written for those works here.
package n64_hram_regs_pkg;

    localparam logic [7:0] REG_HRAM_STATUS = 8'h40;  // R  hram_status_t
    localparam logic [7:0] REG_HRAM_CFG0   = 8'h44;  // RW hram_cfg0_t
    localparam logic [7:0] REG_HRAM_CFG1   = 8'h48;  // RW hram_cfg1_t
    localparam logic [7:0] REG_HRAM_CMD    = 8'h4C;  // W  hram_cmd_t
    localparam logic [7:0] REG_HRAM_MR     = 8'h50;  // R  last mode register read, a byte per chip (chip 0 in [7:0])

    // STATUS. Set-up runs on timers and does not hear from the chip, so `ready` is also set for a
    // chip that is not fitted or does not work; a mode register read tells (MR1 holds the vendor
    // code).
    typedef struct packed {
        logic       mr_busy;       // [5] a mode register access is in flight
        logic       rsp_overflow;  // [4] RDRAM read data was lost (sticky until reset)
        logic [3:0] ready;         // [3:0] the set-up of chip 0..3 is done
    } hram_status_t;

    // CFG0: what the chips are set up with, and the latencies the controller then uses.
    typedef struct packed {
        logic [3:0] wlat;  // [31:28] write latency in clocks
        logic [3:0] rlat;  // [27:24] read latency code in clocks (the fixed latency is twice that)
        logic [7:0] mr8;   // [23:16]
        logic [7:0] mr4;   // [15:8]
        logic [7:0] mr0;   // [7:0]
    } hram_cfg0_t;

    // 200 MHz: fixed read latency 7 (MR0 0x30), write latency 7 (MR4 0x28), 16 bit data (MR8 0x43)
    localparam hram_cfg0_t HRAM_CFG0_RESET = '{wlat: 4'd7, rlat: 4'd7, mr8: 8'h43, mr4: 8'h28, mr0: 8'h30};

    // CFG1: timing and read capture.
    typedef struct packed {
        logic       cap_swap;  // [13] read data arrives half a clock later
        logic [1:0] cap_sel;   // [12:11] phase of the capture clock, 45 degree steps
        logic [1:0] spare;     // [10:9] stored, no effect
        logic [4:0] cap_dly;   // [8:4] clocks from a read clock leaving to its data arriving
        logic [3:0] tcph;      // [3:0] clocks between commands
    } hram_cfg1_t;

    localparam hram_cfg1_t HRAM_CFG1_RESET = '{cap_dly: 5'd7, tcph: 4'd4, default: '0};

    // CMD: every bit written as 1 starts something.
    typedef struct packed {
        logic [1:0]  unused_hi;  // [31:30]
        logic [7:0]  mr_wdata;   // [29:22] value for a mode register write
        logic [3:0]  mr_addr;    // [21:18] mode register number
        logic        mr_we;      // [17] the access is a write
        logic        mr_access;  // [16] mode register access on all four chips; ignored while one is in flight
        logic [13:0] unused_lo;  // [15:2]
        logic        resync;     // [1] place the capture pointers again
        logic        reinit;     // [0] reset the chips and set them up again from CFG0
    } hram_cmd_t;

endpackage
