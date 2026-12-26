// RDRAM bridge for the unified R2 PR platform: adapts n64top's 64-bit MiSTer DDR3 interface
// (DDR3Mux.vhd, i_clk_mem = 125 MHz) to the static platform's 256-bit striped HyperRAM master
// (R2_hram4_sys, i_clk_hram = i_clk_gpu = 162.5 MHz).
//
// Each 256-bit HyperRAM line holds four 64-bit RDRAM words. Commands cross into i_clk_hram in
// FIFO order and execute strictly in order, preserving read-after-write coherence. Reads issue
// bursts of up to 4 lines (128 bytes = 16 RDRAM words) per HyperRAM command.
module n64_pr_rdram (
    // Core RDRAM port (i_clk_mem = clk2x, 125 MHz)
    input  logic         i_clk_mem,
    input  logic         i_rst_mem,
    output logic         o_ddr3_busy,
    output logic [63:0]  o_ddr3_dout,
    output logic         o_ddr3_dout_ready,
    input  logic [7:0]   i_ddr3_burstcnt,
    input  logic [21:0]  i_ddr3_addr,
    input  logic [63:0]  i_ddr3_din,
    input  logic [7:0]   i_ddr3_be,
    input  logic         i_ddr3_we,
    input  logic         i_ddr3_rd,

    // Platform 256-bit HyperRAM port (i_clk_hram = i_clk_gpu, 162.5 MHz)
    input  logic         i_clk_hram,
    input  logic         i_rst_hram,
    output logic         o_hram_cmd_valid,
    input  logic         i_hram_cmd_ready,
    output logic         o_hram_cmd_we,
    output logic [26:5]  o_hram_cmd_addr,
    output logic [1:0]   o_hram_cmd_len,
    output logic [255:0] o_hram_cmd_wdata,
    output logic [31:0]  o_hram_cmd_wstrb,
    input  logic         i_hram_rsp_valid,
    output logic         o_hram_rsp_ready,
    input  logic [255:0] i_hram_rsp_data,
    input  logic         i_hram_rsp_error,

    output logic         o_rsp_overflow,
    output logic         o_rsp_error,
    output logic [4:0]   o_dbg
);
    typedef struct packed {
        logic        we;
        logic [21:0] addr;
        logic [7:0]  words;
        logic [63:0] data;
        logic [7:0]  be;
    } cmd_t;

    // ------------------------------------------------------------------
    // Core memory clock <-> HyperRAM clock CDC FIFOs
    // ------------------------------------------------------------------
    cmd_t cmd_in, cmd_out;
    logic cmd_empty, cmd_pop, cmd_overflow;
    assign cmd_in = '{
        we:    i_ddr3_we,
        addr:  i_ddr3_addr,
        words: i_ddr3_burstcnt,
        data:  i_ddr3_din,
        be:    i_ddr3_be
    };

    n64_cdc_fifo #(.WIDTH($bits(cmd_t)), .ABITS(4)) u_cmd (
        .i_wclk     (i_clk_mem),
        .i_wrst     (i_rst_mem),
        .i_wen      ((i_ddr3_we | i_ddr3_rd) & ~o_ddr3_busy),
        .i_wdata    (cmd_in),
        .o_wfull    (o_ddr3_busy),
        .o_overflow (cmd_overflow),
        .i_rclk     (i_clk_hram),
        .i_rrst     (i_rst_hram),
        .i_ren      (cmd_pop),
        .o_rdata    (cmd_out),
        .o_rempty   (cmd_empty)
    );

    logic        rsp_push, rsp_full, rsp_empty;
    logic [63:0] rsp_in, rsp_out;

    n64_cdc_fifo #(.WIDTH(64), .ABITS(4)) u_rsp (
        .i_wclk     (i_clk_hram),
        .i_wrst     (i_rst_hram),
        .i_wen      (rsp_push),
        .i_wdata    (rsp_in),
        .o_wfull    (rsp_full),
        .o_overflow (o_rsp_overflow),
        .i_rclk     (i_clk_mem),
        .i_rrst     (i_rst_mem),
        .i_ren      (1'b1),
        .o_rdata    (rsp_out),
        .o_rempty   (rsp_empty)
    );

    assign o_ddr3_dout       = rsp_out;
    assign o_ddr3_dout_ready = !rsp_empty;

    // ------------------------------------------------------------------
    // HyperRAM command / unpack FSM (i_clk_hram)
    // All o_hram_cmd_* outputs are pure flip-flops and o_hram_rsp_ready is
    // constant 1'b1 (backed by an 8-line buffer with at most 8 lines reserved
    // across in-flight + buffered beats), eliminating the 162.5 MHz PR boundary
    // path to u_hram_drain while pipelining up to two 4-line read bursts.
    // ------------------------------------------------------------------
    typedef enum logic [1:0] {
        S_IDLE      = 2'd0,
        S_WR_CMD    = 2'd1,
        S_RD_ACTIVE = 2'd2
    } state_t;

    state_t       state;
    logic [21:0]  cur_addr;
    logic [7:0]   rem_words;
    logic [21:0]  issue_addr;
    logic [6:0]   issue_rem_lines;
    logic [3:0]   in_flight;
    logic         rsp_err_sticky;

    // 8-entry 256-bit response line buffer (holds up to 2x 4-line bursts -> never overflows)
    logic [255:0] line_buf [8];
    logic [2:0]   line_wr_ptr, line_rd_ptr;
    logic [3:0]   line_count;

    // Pure output registers driving the PR boundary
    logic         cmd_valid_r;
    logic         cmd_we_r;
    logic [26:5]  cmd_addr_r;
    logic [1:0]   cmd_len_r;
    logic [255:0] cmd_wdata_r;
    logic [31:0]  cmd_wstrb_r;

    assign o_hram_cmd_valid = cmd_valid_r;
    assign o_hram_cmd_we    = cmd_we_r;
    assign o_hram_cmd_addr  = cmd_addr_r;
    assign o_hram_cmd_len   = cmd_len_r;
    assign o_hram_cmd_wdata = cmd_wdata_r;
    assign o_hram_cmd_wstrb = cmd_wstrb_r;
    assign o_hram_rsp_ready = 1'b1;

    // Total 256-bit lines needed when accepting a read from u_cmd
    wire [7:0] init_words   = (cmd_out.words == 8'd0) ? 8'd1 : cmd_out.words;
    wire [8:0] total_lanes  = {7'd0, cmd_out.addr[1:0]} + {1'b0, init_words};
    wire [6:0] total_lines  = 7'((total_lanes + 9'd3) >> 2);

    // Next pipelined read burst size (1..4 lines) while in S_RD_ACTIVE,
    // capped at the 4 KiB page boundary (128 lines/page, AXI4 invariant)
    wire [3:0] reserved_lines = line_count + in_flight;
    wire [7:0] page_rem_lines = 8'd128 - {1'b0, issue_addr[6:0]};
    wire [2:0] page_cap       = (page_rem_lines > 8'd4) ? 3'd4 : page_rem_lines[2:0];
    wire [2:0] rem_cap        = (issue_rem_lines > 7'd4) ? 3'd4 : issue_rem_lines[2:0];
    wire [2:0] next_burst     = (rem_cap < page_cap) ? rem_cap : page_cap;
    wire       can_issue_rd   = (state == S_RD_ACTIVE) && !cmd_valid_r &&
                                (issue_rem_lines != 7'd0) &&
                                ({1'b0, reserved_lines} + {2'b0, next_burst} <= 5'd8);

    wire line_have    = (line_count != 4'd0);
    wire line_pop     = (state == S_RD_ACTIVE) && line_have && !rsp_full &&
                        (cur_addr[1:0] == 2'd3 || rem_words == 8'd1);
    wire line_push    = (state == S_RD_ACTIVE) && i_hram_rsp_valid;

    always_comb begin
        cmd_pop  = (state == S_IDLE) && !cmd_empty;
        rsp_push = (state == S_RD_ACTIVE) && line_have && !rsp_full;
        rsp_in   = line_buf[line_rd_ptr][cur_addr[1:0]*64 +: 64];
    end

    always_ff @(posedge i_clk_hram) begin
        if (i_rst_hram) begin
            state           <= S_IDLE;
            cur_addr        <= 22'd0;
            rem_words       <= 8'd0;
            issue_addr      <= 22'd0;
            issue_rem_lines <= 7'd0;
            in_flight       <= 4'd0;
            line_wr_ptr     <= 3'd0;
            line_rd_ptr     <= 3'd0;
            line_count      <= 4'd0;
            rsp_err_sticky  <= 1'b0;
            cmd_valid_r     <= 1'b0;
            cmd_we_r        <= 1'b0;
            cmd_addr_r      <= 22'd0;
            cmd_len_r       <= 2'd0;
            cmd_wdata_r     <= 256'd0;
            cmd_wstrb_r     <= 32'd0;
        end else begin
            if (i_hram_rsp_valid && i_hram_rsp_error) rsp_err_sticky <= 1'b1;

            case (state)
                S_IDLE: begin
                    cmd_valid_r <= 1'b0;
                    if (!cmd_empty) begin
                        cur_addr <= cmd_out.addr;
                        if (cmd_out.we) begin
                            cmd_valid_r <= 1'b1;
                            cmd_we_r    <= 1'b1;
                            cmd_addr_r  <= {2'b00, cmd_out.addr[21:2]};
                            cmd_len_r   <= 2'd0;
                            cmd_wdata_r <= {4{cmd_out.data}};
                            cmd_wstrb_r <= 32'(cmd_out.be) << {cmd_out.addr[1:0], 3'b000};
                            state       <= S_WR_CMD;
                        end else begin
                            rem_words       <= init_words;
                            issue_addr      <= {2'b00, cmd_out.addr[21:2]};
                            issue_rem_lines <= total_lines;
                            in_flight       <= 4'd0;
                            line_wr_ptr     <= 3'd0;
                            line_rd_ptr     <= 3'd0;
                            line_count      <= 4'd0;
                            state           <= S_RD_ACTIVE;
                        end
                    end
                end

                S_WR_CMD: begin
                    if (i_hram_cmd_ready) begin
                        cmd_valid_r <= 1'b0;
                        state       <= S_IDLE;
                    end
                end

                S_RD_ACTIVE: begin
                    // Issue side: launch next 1..4-line HyperRAM read whenever buffer has room
                    if (cmd_valid_r && i_hram_cmd_ready) begin
                        cmd_valid_r <= 1'b0;
                    end else if (can_issue_rd) begin
                        cmd_valid_r     <= 1'b1;
                        cmd_we_r        <= 1'b0;
                        cmd_addr_r      <= issue_addr;
                        cmd_len_r       <= 2'(next_burst - 3'd1);
                        cmd_wdata_r     <= 256'd0;
                        cmd_wstrb_r     <= 32'd0;
                        issue_addr      <= issue_addr + {19'd0, next_burst};
                        issue_rem_lines <= issue_rem_lines - {4'd0, next_burst};
                    end

                    // Track in-flight beats (incremented on launch, decremented on response)
                    in_flight <= in_flight
                               + (can_issue_rd ? {1'b0, next_burst} : 4'd0)
                               - {3'd0, line_push};

                    // Receive / drain side
                    if (line_push) begin
                        line_buf[line_wr_ptr] <= i_hram_rsp_data;
                        line_wr_ptr           <= line_wr_ptr + 3'd1;
                    end
                    if (line_pop) begin
                        line_rd_ptr <= line_rd_ptr + 3'd1;
                    end
                    line_count <= line_count + {3'd0, line_push} - {3'd0, line_pop};

                    if (line_have && !rsp_full) begin
                        cur_addr  <= cur_addr + 22'd1;
                        rem_words <= rem_words - 8'd1;
                        if (rem_words == 8'd1) begin
                            state <= S_IDLE;
                        end
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    assign o_rsp_error = rsp_err_sticky;
    assign o_dbg       = {rsp_err_sticky, line_have, cmd_empty, state};
    wire unused = &{1'b0, cmd_overflow};
endmodule
