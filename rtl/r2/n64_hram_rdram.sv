// RDRAM in HyperRAM chip 0: the memory port that DDR3Mux.vhd drives (the MiSTer DDR3 interface,
// 64 bit words, on the core's memory clock) in front of one n64_hram_chip.
//
// A command is taken on a clock with i_ddr3_we or i_ddr3_rd high and o_ddr3_busy low. Commands
// and read data cross to the HyperRAM clock and back through FIFOs, so they keep their order and
// a write followed by a read of the same word reads the new value.
//   - Write: one word with byte enables (i_ddr3_burstcnt is not looked at).
//   - Read: i_ddr3_burstcnt words (1..255), one o_ddr3_dout_ready per word. A read that leaves
//     its 1 KiB page (where the chip wraps a burst) is continued with further chip commands.
// Word w is beats 2w (bits 31:0) and 2w + 1 of the chip. Address bits above the chip's 32 MiB
// are not looked at.
//
// The read data FIFO cannot hold the chip back. The memory clock takes a word per clock and the
// chip gives one every two of its clocks, so it does not fill as long as the memory clock is
// faster than half the HyperRAM clock; o_rsp_overflow says so if it ever did.
module n64_hram_rdram (
    input  logic        i_clk_mem,
    input  logic        i_rst_mem,
    output logic        o_ddr3_busy,
    output logic [63:0] o_ddr3_dout,
    output logic        o_ddr3_dout_ready,
    input  logic [7:0]  i_ddr3_burstcnt,
    input  logic [21:0] i_ddr3_addr,
    input  logic [63:0] i_ddr3_din,
    input  logic [7:0]  i_ddr3_be,
    input  logic        i_ddr3_we,
    input  logic        i_ddr3_rd,

    input  logic        i_clk,
    input  logic        i_rst,
    output logic        o_rsp_overflow,
    output logic [4:0]  o_dbg,             // bring-up aid: [1:0] state, [2] command fifo empty, [3] waiting for write data, [4] command fifo overflowed

    output logic        o_cmd_valid,
    input  logic        i_cmd_ready,
    output logic        o_cmd_we,
    output logic [22:0] o_cmd_addr,
    output logic [9:0]  o_cmd_beats,
    input  logic        i_wnext,
    output logic [31:0] o_wdata,
    output logic [3:0]  o_wstrb,
    input  logic        i_rvalid,
    input  logic [31:0] i_rdata
);
    typedef struct packed {
        logic        we;
        logic [21:0] addr;
        logic [7:0]  words;
        logic [63:0] data;
        logic [7:0]  be;
    } cmd_t;

    // ------------------------------------------------------------------
    // Memory clock side
    // ------------------------------------------------------------------
    cmd_t cmd_in, cmd_out;
    logic cmd_empty, cmd_pop, cmd_overflow;
    assign cmd_in = '{we: i_ddr3_we, addr: i_ddr3_addr, words: i_ddr3_burstcnt, data: i_ddr3_din, be: i_ddr3_be};

    n64_cdc_fifo #(.WIDTH($bits(cmd_t)), .ABITS(4)) u_cmd (
        .i_wclk     (i_clk_mem),
        .i_wrst     (i_rst_mem),
        .i_wen      ((i_ddr3_we | i_ddr3_rd) & ~o_ddr3_busy),  // a command held while busy is not one more command
        .i_wdata    (cmd_in),
        .o_wfull    (o_ddr3_busy),
        .o_overflow (cmd_overflow),
        .i_rclk     (i_clk),
        .i_rrst     (i_rst),
        .i_ren      (cmd_pop),
        .o_rdata    (cmd_out),
        .o_rempty   (cmd_empty)
    );

    logic        rsp_push, rsp_empty;
    logic [63:0] rsp_in, rsp_out;

    n64_cdc_fifo #(.WIDTH(64), .ABITS(4)) u_rsp (
        .i_wclk     (i_clk),
        .i_wrst     (i_rst),
        .i_wen      (rsp_push),
        .i_wdata    (rsp_in),
        .o_wfull    (),
        .o_overflow (o_rsp_overflow),
        .i_rclk     (i_clk_mem),
        .i_rrst     (i_rst_mem),
        .i_ren      (1'b1),
        .o_rdata    (rsp_out),
        .o_rempty   (rsp_empty)
    );

    always_ff @(posedge i_clk_mem) begin
        if (i_rst_mem) begin
            o_ddr3_dout_ready <= 1'b0;
            o_ddr3_dout       <= '0;
        end else begin
            o_ddr3_dout_ready <= !rsp_empty;
            o_ddr3_dout       <= rsp_out;
        end
    end

    // ------------------------------------------------------------------
    // HyperRAM clock side
    // ------------------------------------------------------------------
    typedef enum logic [1:0] {
        S_IDLE,
        S_CMD,
        S_WDATA
    } state_t;

    state_t      st;
    logic        cur_we;
    logic [63:0] cur_data;
    logic [7:0]  cur_be;
    logic [22:0] beat_addr;
    logic [8:0]  beats_left;   // of a read, at most 510
    logic        second_half;

    // What the next chip command covers: both beats of a write, or as much of a read as its 1 KiB page holds.
    wire [9:0] page_room = 10'd256 - 10'(beat_addr[7:0]);
    wire       fits_page = 10'(beats_left) <= page_room;
    wire [9:0] chunk    = cur_we ? 10'd2 : (fits_page ? 10'(beats_left) : page_room);

    assign cmd_pop     = (st == S_IDLE) && !cmd_empty;
    assign o_dbg       = {cmd_overflow, st == S_WDATA, cmd_empty, st};
    assign o_cmd_valid = (st == S_CMD);
    assign o_cmd_we    = cur_we;
    assign o_cmd_addr  = beat_addr;
    assign o_cmd_beats = chunk;
    assign o_wdata     = second_half ? cur_data[63:32] : cur_data[31:0];
    assign o_wstrb     = second_half ? cur_be[7:4] : cur_be[3:0];

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            st          <= S_IDLE;
            cur_we      <= 1'b0;
            cur_data    <= '0;
            cur_be      <= '0;
            beat_addr   <= '0;
            beats_left  <= '0;
            second_half <= 1'b0;
        end else begin
            case (st)
                S_IDLE: begin
                    if (!cmd_empty) begin
                        cur_we      <= cmd_out.we;
                        cur_data    <= cmd_out.data;
                        cur_be      <= cmd_out.be;
                        beat_addr   <= {cmd_out.addr, 1'b0};
                        beats_left  <= {cmd_out.words, 1'b0};
                        second_half <= 1'b0;
                        st          <= S_CMD;
                    end
                end
                S_CMD: begin
                    if (i_cmd_ready) begin
                        beat_addr  <= beat_addr + 23'(chunk);
                        beats_left <= beats_left - chunk[8:0];
                        if (cur_we) st <= S_WDATA;
                        else if (fits_page) st <= S_IDLE;
                    end
                end
                S_WDATA: begin
                    if (i_wnext) begin
                        second_half <= 1'b1;
                        if (second_half) st <= S_IDLE;
                    end
                end
                default: st <= S_IDLE;
            endcase
        end
    end

    // two beats make a word
    logic        have_low;
    logic [31:0] low;

    assign rsp_push = i_rvalid && have_low;
    assign rsp_in   = {i_rdata, low};

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            have_low <= 1'b0;
            low      <= '0;
        end else if (i_rvalid) begin
            have_low <= !have_low;
            low      <= i_rdata;
        end
    end

`ifndef SYNTHESIS
    always_ff @(posedge i_clk_mem) begin
        if (!i_rst_mem && i_ddr3_rd && !o_ddr3_busy) begin
            assert (i_ddr3_burstcnt != 8'd0) else $error("n64_hram_rdram: read of 0 words");
        end
    end
`endif
endmodule
