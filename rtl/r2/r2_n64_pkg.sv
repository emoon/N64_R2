// Types shared by the R2 wrapper of the N64 core: what the register file hands to the core.
package r2_n64_pkg;

    // One controller, as software writes it to a PADn register (bit 0 = c_right).
    typedef struct packed {
        logic [7:0] analog_v;   // [31:24] signed, up is positive
        logic [7:0] analog_h;   // [23:16] signed, right is positive
        logic [1:0] unused;     // [15:14]
        logic       a;          // [13]
        logic       b;          // [12]
        logic       z;          // [11]
        logic       start;      // [10]
        logic       dpad_up;    // [9]
        logic       dpad_down;  // [8]
        logic       dpad_left;  // [7]
        logic       dpad_right; // [6]
        logic       l;          // [5]
        logic       r;          // [4]
        logic       c_up;       // [3]
        logic       c_down;     // [2]
        logic       c_left;     // [1]
        logic       c_right;    // [0]
    } pad_t;

    // CTRL register
    typedef struct packed {
        logic fps_count;    // [4] frame rate overlay
        logic error_codes;  // [3] error code overlay
        logic soft_reset;   // [2] the console's reset button
        logic pause;        // [1]
        logic reset;        // [0] holds the whole core in reset
    } ctrl_t;

    localparam ctrl_t CTRL_RESET = '{reset: 1'b1, default: 1'b0};

    // SYS register: what the loader knows about the game. Values are those of n64top's ports.
    typedef struct packed {
        logic       dpad_swap;       // [27] swap the d-pad and the analog stick
        logic [2:0] pad3_type;       // [26:24]
        logic [2:0] pad2_type;       // [23:21]
        logic [2:0] pad1_type;       // [20:18]
        logic [2:0] pad0_type;       // [17:15] 0 pad, 1 none, 2 controller pak, 3 rumble pak, 5 transfer pak
        logic [1:0] unused;          // [14:13]
        logic       cart_available;  // [12] a cartridge image is in memory
        logic       transfer_pak;    // [11]
        logic       controller_pak;  // [10]
        logic [2:0] save_type;       // [9:7] 0 none, 1 EEPROM 4k, 2 EEPROM 16k, 3 SRAM 32k, 4 SRAM 96k, 5 flash
        logic       ram_8mb;         // [6] expansion pak fitted
        logic [3:0] cic;             // [5:2]
        logic [1:0] region;          // [1:0] 0 NTSC, 1 PAL, 2 MPAL
    } sys_t;

    localparam sys_t SYS_RESET = '{ram_8mb: 1'b1, default: '0};

    // PIF ROM write port: three 2 KB images (NTSC, PAL, MPAL) of 512 big-endian words each.
    typedef struct packed {
        logic        we;
        logic [10:0] addr;  // [10:9] image, [8:0] word
        logic [31:0] data;
    } pif_write_t;

    // Register offsets inside the block's window (bytes). 0x300..0x3FF belongs to the platform's
    // video capture stage and never reaches the block.
    localparam logic [7:0] REG_ID       = 8'h00;  // R  ID_VALUE
    localparam logic [7:0] REG_STATUS   = 8'h04;  // R  [0] PLL locked, writes are accepted [1] write in flight [2] a write was dropped (sticky) [7:4] rumble
    localparam logic [7:0] REG_CTRL     = 8'h08;  // W  ctrl_t
    localparam logic [7:0] REG_SYS      = 8'h0C;  // W  sys_t
    localparam logic [7:0] REG_PAD0     = 8'h10;  // W  pad_t, PAD1..3 follow at 0x14, 0x18, 0x1C (decoded as one 16 byte block)
    localparam logic [7:0] REG_PIF_ADDR = 8'h20;  // W  [10:0] next PIF ROM word to write
    localparam logic [7:0] REG_PIF_DATA = 8'h24;  // W  stores the word at PIF_ADDR, then PIF_ADDR + 1

    // 0x40..0x5F are the HyperRAM registers on the host clock: map in n64_hram_regs_pkg.sv.

    localparam logic [31:0] ID_VALUE = 32'h4E36_3401;  // "N64", version 1

endpackage
