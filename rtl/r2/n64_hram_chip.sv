// One APMemory x16 OPI PSRAM chip (64 MiB, of which the N64 map uses 32 or 64) as a burst memory of 32 bit beats. The command and
// data timing follows r2_hram2_bank.sv of the r2-playstation2 project, which runs on the R2 at
// 200 MHz; this module drives one chip instead of a striped pair and takes bursts of any length
// inside a 1 KiB page. Fixed read latency only (2 x i_cfg_rlat clocks).
//
// A command is `i_cmd_beats` beats (4 bytes each, little endian) from beat `i_cmd_addr`.
//   - A burst must not cross a 1 KiB boundary (256 beats): the caller splits there. The chips on the R2
//     (APS512XXC) wrap a burst at 512 words, although the address has 1024 words to a row.
//     "Page" below is that 1 KiB.
//   - Write: the engine takes one beat with each `o_wnext`. The data must be there when it
//     asks, the first time a few clocks after the command was taken; it cannot wait.
//   - Read: `i_cmd_beats` beats come out on `o_rvalid`, in order, and cannot be held back.
//     The next command may be taken before the last beat is out.
//
// After reset the engine waits PU_WAIT_CYC clocks, resets the chip and writes MR0, MR4 and MR8
// from the i_cfg_* inputs. i_reinit repeats that. A mode register access (i_mr_*) is taken before
// a waiting command.
module n64_hram_chip #(
    parameter int PU_WAIT_CYC  = 30000,  // 150 us at 200 MHz
    parameter int RST_WAIT_CYC = 400     // 2 us at 200 MHz
) (
    input  logic        i_clk,
    input  logic        i_rst,
    input  logic        i_clk_cap,
    input  logic [2:0]  i_cap_wr_bin,
    input  logic [2:0]  i_sys_rd_ptr,
    input  logic        i_cap_locked,

    input  logic [7:0]  i_cfg_mr0,
    input  logic [7:0]  i_cfg_mr4,
    input  logic [7:0]  i_cfg_mr8,
    input  logic [3:0]  i_cfg_rlat,
    input  logic [3:0]  i_cfg_wlat,
    input  logic [3:0]  i_cfg_tcph,      // clocks with CS# high between commands
    input  logic [4:0]  i_cfg_cap_dly,   // clocks from a read clock leaving to its data arriving
    input  logic        i_cfg_cap_swap,  // read data arrives half a clock later
    input  logic        i_reinit,
    output logic        o_init_done,
    output logic [3:0]  o_dbg_tx_state,

    input  logic        i_cmd_valid,
    output logic        o_cmd_ready,
    input  logic        i_cmd_we,
    input  logic [23:0] i_cmd_addr,
    input  logic [9:0]  i_cmd_beats,     // 1..256
    output logic        o_wnext,
    input  logic [31:0] i_wdata,
    input  logic [3:0]  i_wstrb,
    output logic        o_rvalid,
    output logic [31:0] o_rdata,

    input  logic        i_mr_req,
    output logic        o_mr_ready,
    input  logic        i_mr_we,
    input  logic [3:0]  i_mr_addr,
    input  logic [7:0]  i_mr_wdata,
    output logic        o_mr_rvalid,
    output logic [7:0]  o_mr_rdata,

    output logic        o_pad_clk_active,
    output logic        o_pad_cs_op0_n,
    output logic        o_pad_cs_op1_n,
    output logic [15:0] o_pad_dq_op0,
    output logic [15:0] o_pad_dq_op1,
    output logic        o_pad_dq_oe,
    input  logic [15:0] i_pad_dq_ip0,
    input  logic [15:0] i_pad_dq_ip1,
    output logic [1:0]  o_pad_dm_op0,
    output logic [1:0]  o_pad_dm_op1,
    output logic        o_pad_dm_oe,
    input  logic [1:0]  i_pad_dm_ip0,
    input  logic [1:0]  i_pad_dm_ip1
);
    localparam logic [7:0] CMD_LINEAR_READ  = 8'h20;
    localparam logic [7:0] CMD_LINEAR_WRITE = 8'hA0;
    localparam logic [7:0] CMD_MR_READ      = 8'h40;
    localparam logic [7:0] CMD_MR_WRITE     = 8'hC0;
    localparam logic [7:0] CMD_GLOBAL_RESET = 8'hFF;

    // The chip counts 16 bit words: 14 bits of row, one unused bit, then 1024 words in a row.
    // A beat is two words. Beat bit 23 is the 15th row bit: the chip is 64 MiB.
    function automatic logic [31:0] beat_to_chip_addr(input logic [23:0] beat);
        return {6'd0, beat[23:9], 1'b0, beat[8:0], 1'b0};
    endfunction

    // ------------------------------------------------------------------
    // Pad registers and read capture
    // ------------------------------------------------------------------
    logic        tx_clk_active, tx_cs_n, tx_dq_oe, tx_dm_oe;
    logic [15:0] tx_dq_op0, tx_dq_op1;
    logic [1:0]  tx_dm_op0, tx_dm_op1;
    logic [31:0] rx_dq;
    logic [3:0]  rx_dm;

    n64_hram_chan u_chan (
        .i_clk            (i_clk),
        .i_rst            (i_rst),
        .i_clk_cap        (i_clk_cap),
        .i_cap_wr_bin     (i_cap_wr_bin),
        .i_sys_rd_ptr     (i_sys_rd_ptr),
        .i_cap_swap       (i_cfg_cap_swap),
        .i_tx_clk_active  (tx_clk_active),
        .i_tx_cs_op0_n    (tx_cs_n),
        .i_tx_cs_op1_n    (tx_cs_n),
        .i_tx_dq_op0      (tx_dq_op0),
        .i_tx_dq_op1      (tx_dq_op1),
        .i_tx_dq_oe       (tx_dq_oe),
        .i_tx_dm_op0      (tx_dm_op0),
        .i_tx_dm_op1      (tx_dm_op1),
        .i_tx_dm_oe       (tx_dm_oe),
        .o_rx_dq          (rx_dq),
        .o_rx_dm          (rx_dm),
        .o_pad_clk_active (o_pad_clk_active),
        .o_pad_cs_op0_n   (o_pad_cs_op0_n),
        .o_pad_cs_op1_n   (o_pad_cs_op1_n),
        .o_pad_dq_op0     (o_pad_dq_op0),
        .o_pad_dq_op1     (o_pad_dq_op1),
        .o_pad_dq_oe      (o_pad_dq_oe),
        .i_pad_dq_ip0     (i_pad_dq_ip0),
        .i_pad_dq_ip1     (i_pad_dq_ip1),
        .o_pad_dm_op0     (o_pad_dm_op0),
        .o_pad_dm_op1     (o_pad_dm_op1),
        .o_pad_dm_oe      (o_pad_dm_oe),
        .i_pad_dm_ip0     (i_pad_dm_ip0),
        .i_pad_dm_ip1     (i_pad_dm_ip1)
    );

    // ------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------
    typedef enum logic [3:0] {
        TX_IDLE,
        TX_RESET,
        TX_CA0,
        TX_CA1,
        TX_CA2,
        TX_MR_WR,
        TX_WLAT,
        TX_WRITE,
        TX_RLAT,
        TX_READ,
        TX_RD_TAIL,
        TX_DESEL,
        TX_GAP
    } tx_state_t;

    typedef enum logic [2:0] {
        INIT_WAIT_PU,
        INIT_RESET_CMD,
        INIT_WAIT_RST,
        INIT_MR0,
        INIT_MR4,
        INIT_MR8,
        INIT_WAIT_MR8,
        INIT_DONE
    } init_state_t;

    tx_state_t   tx_st;
    init_state_t init_st;
    logic [15:0] init_timer;
    logic        reinit_pending;

    logic [7:0]  tx_cmd;
    logic [31:0] tx_chip_addr;
    logic [9:0]  tx_beats;
    logic [9:0]  tx_cnt;
    logic [7:0]  tx_mr_wdata;
    logic [31:0] wr_data;
    logic [3:0]  wr_strb;

    logic        win_active;
    logic [31:0] cap_rd_pipe;
    logic [31:0] cap_mr_pipe;

    // The command byte says what the transfer is: bit 7 write, bit 6 mode register.
    wire tx_is_read  = !tx_cmd[7];
    wire tx_is_mr    = tx_cmd[6];
    wire tx_is_mr_wr = tx_is_mr && !tx_is_read;

    wire [9:0] wlat_clocks = (i_cfg_wlat > 4'd1) ? (10'(i_cfg_wlat) - 10'd1) : 10'd1;
    wire [9:0] rlat_data   = (i_cfg_rlat > 4'd1) ? {5'd0, i_cfg_rlat, 1'b0} : 10'd2;
    wire [9:0] rlat_mr     = (i_cfg_rlat > 4'd1) ? 10'(i_cfg_rlat) : 10'd1;
    wire [9:0] rlat_clocks = tx_is_mr ? rlat_mr : rlat_data;
    wire [9:0] gap_clocks  = (i_cfg_tcph > 4'd1) ? (10'(i_cfg_tcph) - 10'd1) : 10'd1;

    wire last_beat = tx_cnt == (tx_beats - 10'd1);
    wire gap_done  = (tx_st == TX_GAP) && (tx_cnt == (gap_clocks - 10'd1));
    wire tx_free   = (tx_st == TX_IDLE) || gap_done;

    // What starts next: an init step, then a mode register access, then a command.
    wire init_is_mr = (init_st == INIT_MR0) || (init_st == INIT_MR4) || (init_st == INIT_MR8);
    wire init_op    = (init_st == INIT_RESET_CMD) || init_is_mr;
    wire ops_open   = (init_st == INIT_DONE) && !reinit_pending;
    wire take_init  = tx_free && init_op;
    wire take_mr    = tx_free && ops_open && i_mr_req;
    wire take_cmd   = tx_free && ops_open && !i_mr_req && i_cmd_valid;

    assign o_mr_ready  = take_mr;
    assign o_cmd_ready = take_cmd;
    assign o_init_done = (init_st == INIT_DONE) && i_cap_locked && !reinit_pending;
    assign o_dbg_tx_state = tx_st;

    // One beat ahead of each clock of TX_WRITE.
    assign o_wnext = ((tx_st == TX_WLAT) && (tx_cnt == (wlat_clocks - 10'd1))) ||
                     ((tx_st == TX_WRITE) && !last_beat);

    logic [3:0] init_mr_addr;
    logic [7:0] init_mr_data;
    always_comb begin
        case (init_st)
            INIT_MR4: begin
                init_mr_addr = 4'h4;
                init_mr_data = i_cfg_mr4;
            end
            INIT_MR8: begin
                init_mr_addr = 4'h8;
                init_mr_data = i_cfg_mr8;
            end
            default: begin
                init_mr_addr = 4'h0;
                init_mr_data = i_cfg_mr0;
            end
        endcase
    end

    // ------------------------------------------------------------------
    // Pad side: one DDR pair per clock
    // ------------------------------------------------------------------
    always_comb begin
        logic       ca;
        logic [7:0] ca_b0, ca_b1;

        tx_clk_active = 1'b0;
        tx_cs_n       = 1'b1;
        tx_dq_oe      = 1'b0;
        tx_dm_oe      = 1'b0;
        tx_dq_op0     = 16'h0000;
        tx_dq_op1     = 16'h0000;
        tx_dm_op0     = 2'b00;
        tx_dm_op1     = 2'b00;
        ca            = 1'b0;
        ca_b0         = 8'h00;
        ca_b1         = 8'h00;

        case (tx_st)
            TX_RESET: begin
                ca    = 1'b1;
                ca_b0 = CMD_GLOBAL_RESET;
                ca_b1 = CMD_GLOBAL_RESET;
            end
            TX_CA0: begin
                ca    = 1'b1;
                ca_b0 = tx_cmd;
                ca_b1 = tx_cmd;
            end
            TX_CA1: begin
                ca    = 1'b1;
                ca_b0 = tx_chip_addr[31:24];
                ca_b1 = tx_chip_addr[23:16];
            end
            TX_CA2: begin
                ca    = 1'b1;
                ca_b0 = tx_chip_addr[15:8];
                ca_b1 = tx_chip_addr[7:0];
            end
            TX_MR_WR: begin
                ca    = 1'b1;
                ca_b0 = tx_mr_wdata;
                ca_b1 = tx_mr_wdata;
            end
            TX_WLAT: begin
                tx_clk_active = 1'b1;
                tx_cs_n       = 1'b0;
                tx_dq_oe      = 1'b1;
            end
            TX_WRITE: begin
                tx_clk_active = 1'b1;
                tx_cs_n       = 1'b0;
                tx_dq_oe      = 1'b1;
                tx_dm_oe      = 1'b1;
                tx_dq_op0     = wr_data[15:0];
                tx_dq_op1     = wr_data[31:16];
                tx_dm_op0     = ~wr_strb[1:0];
                tx_dm_op1     = ~wr_strb[3:2];
            end
            TX_RLAT, TX_READ: begin
                tx_clk_active = 1'b1;
                tx_cs_n       = 1'b0;
            end
            TX_RD_TAIL: begin
                tx_cs_n = 1'b0;
            end
            default: ;
        endcase

        if (ca) begin
            tx_clk_active = 1'b1;
            tx_cs_n       = 1'b0;
            tx_dq_oe      = 1'b1;
            tx_dq_op0     = {8'hFF, ca_b0};
            tx_dq_op1     = {8'hFF, ca_b1};
        end
    end

    // ------------------------------------------------------------------
    // Init sequence
    // ------------------------------------------------------------------
    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            init_st        <= INIT_WAIT_PU;
            init_timer     <= 16'(PU_WAIT_CYC);
            reinit_pending <= 1'b0;
        end else begin
            if (i_reinit) reinit_pending <= 1'b1;

            case (init_st)
                INIT_WAIT_PU: begin
                    if (init_timer != 16'd0) init_timer <= init_timer - 16'd1;
                    else if (i_cap_locked) init_st <= INIT_RESET_CMD;
                end
                INIT_RESET_CMD: begin
                    if (take_init) begin
                        init_st    <= INIT_WAIT_RST;
                        init_timer <= 16'(RST_WAIT_CYC);
                    end
                end
                INIT_WAIT_RST: begin
                    if (tx_st == TX_IDLE) begin
                        if (init_timer != 16'd0) init_timer <= init_timer - 16'd1;
                        else init_st <= INIT_MR0;
                    end
                end
                INIT_MR0: if (take_init) init_st <= INIT_MR4;
                INIT_MR4: if (take_init) init_st <= INIT_MR8;
                INIT_MR8: if (take_init) init_st <= INIT_WAIT_MR8;
                INIT_WAIT_MR8: if (tx_st == TX_IDLE) init_st <= INIT_DONE;
                INIT_DONE: begin
                    if (reinit_pending && (tx_st == TX_IDLE)) begin
                        init_st        <= INIT_RESET_CMD;
                        reinit_pending <= 1'b0;
                    end
                end
                default: init_st <= INIT_WAIT_PU;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // Command sequence
    // ------------------------------------------------------------------
    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            tx_st        <= TX_IDLE;
            tx_cmd       <= '0;
            tx_chip_addr <= '0;
            tx_beats     <= 10'd1;
            tx_cnt       <= '0;
            tx_mr_wdata  <= '0;
            wr_data      <= '0;
            wr_strb      <= '0;
        end else begin
            if (o_wnext) begin
                wr_data <= i_wdata;
                wr_strb <= i_wstrb;
            end

            tx_cnt <= tx_cnt + 10'd1;
            case (tx_st)
                TX_RESET: begin
                    if (tx_cnt == 10'd3) begin
                        tx_st  <= TX_DESEL;
                        tx_cnt <= '0;
                    end
                end
                TX_CA0: tx_st <= TX_CA1;
                TX_CA1: tx_st <= TX_CA2;
                TX_CA2: begin
                    tx_cnt <= '0;
                    if (tx_is_mr_wr) tx_st <= TX_MR_WR;
                    else if (tx_is_read) tx_st <= TX_RLAT;
                    else tx_st <= TX_WLAT;
                end
                TX_MR_WR: tx_st <= TX_DESEL;
                TX_WLAT: begin
                    if (tx_cnt == (wlat_clocks - 10'd1)) begin
                        tx_st  <= TX_WRITE;
                        tx_cnt <= '0;
                    end
                end
                TX_WRITE: if (last_beat) tx_st <= TX_DESEL;
                TX_RLAT: begin
                    if (tx_cnt == (rlat_clocks - 10'd1)) begin
                        tx_st  <= TX_READ;
                        tx_cnt <= '0;
                    end
                end
                TX_READ: begin
                    if (last_beat) begin
                        tx_st  <= TX_RD_TAIL;
                        tx_cnt <= '0;
                    end
                end
                TX_RD_TAIL: if (tx_cnt == 10'd1) tx_st <= TX_DESEL;
                TX_DESEL: begin
                    tx_st  <= TX_GAP;
                    tx_cnt <= '0;
                end
                TX_GAP: if (gap_done) tx_st <= TX_IDLE;
                default: ;
            endcase

            if (take_init || take_mr || take_cmd) begin
                tx_st    <= TX_CA0;
                tx_cnt   <= '0;
                tx_beats <= take_cmd ? i_cmd_beats : 10'd1;
                if (take_init) begin
                    // the reset step sends its own bytes from TX_RESET and uses none of these
                    tx_cmd       <= CMD_MR_WRITE;
                    tx_chip_addr <= {28'd0, init_mr_addr};
                    tx_mr_wdata  <= init_mr_data;
                    if (!init_is_mr) tx_st <= TX_RESET;
                end else if (take_mr) begin
                    tx_cmd       <= i_mr_we ? CMD_MR_WRITE : CMD_MR_READ;
                    tx_chip_addr <= {28'd0, i_mr_addr};
                    tx_mr_wdata  <= i_mr_wdata;
                end else begin
                    tx_cmd       <= i_cmd_we ? CMD_LINEAR_WRITE : CMD_LINEAR_READ;
                    tx_chip_addr <= beat_to_chip_addr(i_cmd_addr);
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // Read data: one beat for each clock of TX_READ, i_cfg_cap_dly + 3 clocks later
    // ------------------------------------------------------------------
    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            win_active  <= 1'b0;
            cap_rd_pipe <= '0;
            cap_mr_pipe <= '0;
            o_rvalid    <= 1'b0;
            o_rdata     <= '0;
            o_mr_rvalid <= 1'b0;
        end else begin
            win_active  <= (tx_st == TX_READ);
            cap_rd_pipe <= {cap_rd_pipe[30:0], win_active && !tx_is_mr};
            cap_mr_pipe <= {cap_mr_pipe[30:0], win_active && tx_is_mr};

            o_rvalid <= cap_rd_pipe[i_cfg_cap_dly];
            o_rdata  <= rx_dq;

            o_mr_rvalid <= cap_mr_pipe[i_cfg_cap_dly];
        end
    end

    // A mode register answer is the low byte of what a read beat would be.
    assign o_mr_rdata = o_rdata[7:0];

`ifndef SYNTHESIS
    always_ff @(posedge i_clk) begin
        if (!i_rst && take_cmd) begin
            assert (i_cmd_beats != 10'd0 && (11'(i_cmd_addr[7:0]) + 11'(i_cmd_beats)) <= 11'd256)
            else $error("n64_hram_chip: %0d beats from beat %0d leave the 1 KiB page", i_cmd_beats, i_cmd_addr);
        end
    end
`endif

    wire unused = &{1'b0, rx_dm};
endmodule
