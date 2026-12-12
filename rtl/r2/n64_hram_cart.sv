// The cartridge side memories in HyperRAM chips 2 and 3: the memory port that SDRamMux.vhd drives
// (the MiSTer SDRAM interface, 32 bit words at byte addresses, on the core clock) in front of
// two n64_hram_chip. Chip 1 of board 3 is bad and is not used.
//
//   byte address        what the core keeps there          chip, byte in the chip
//   0 .. 16 MiB         9th bits of RDRAM, saves, paks,    2, 32 .. 48 MiB
//                       Game Boy ROM
//   16 .. 48 MiB        cartridge ROM, first 32 MiB        2, 0 .. 32 MiB
//   48 .. 80 MiB        cartridge ROM, second 32 MiB       3, 0 .. 32 MiB
//
// Handshake, as sdram.sv gave it: a request is one clock of i_sdram_ena. A write answers with
// o_sdram_done. A read answers with o_sdram_reqprocessed once it is on its way and with
// o_sdram_done when o_sdram_rdata holds the word; SDRamMux sends the next read of a burst on
// reqprocessed, and counts on that one coming after the done of the read before. Here a read
// is only sent on once the read before it has answered, which keeps that order.
//
// A word is the four bytes from the address, little endian. The core also asks for words at
// addresses with bit 1 set (PI.vhd); those take two chip accesses, one for each half.
module n64_hram_cart (
    input  logic             i_clk_core,
    input  logic             i_rst_core,
    input  logic             i_sdram_ena,
    input  logic             i_sdram_rnw,
    input  logic [26:0]      i_sdram_addr,
    input  logic [3:0]       i_sdram_be,
    input  logic [31:0]      i_sdram_wdata,
    output logic             o_sdram_reqprocessed,
    output logic             o_sdram_done,
    output logic [31:0]      o_sdram_rdata,

    input  logic             i_clk,
    input  logic             i_rst,

    // chips 2 and 3 are elements 0 and 1
    output logic [1:0]       o_cmd_valid,
    input  logic [1:0]       i_cmd_ready,
    output logic             o_cmd_we,
    output logic [23:0]      o_cmd_addr,
    input  logic [1:0]       i_wnext,
    output logic [31:0]      o_wdata,
    output logic [3:0]       o_wstrb,
    input  logic [1:0]       i_rvalid,
    input  logic [1:0][31:0] i_rdata
);
    typedef struct packed {
        logic        rnw;
        logic [25:0] addr;   // in 16 bit words
        logic [3:0]  be;
        logic [31:0] data;
    } req_t;

    // ------------------------------------------------------------------
    // Core clock side
    // ------------------------------------------------------------------
    req_t        req, req_out;
    logic        req_waiting, req_push, req_full, req_empty, req_pop;
    logic        read_open;
    logic        rsp_push, rsp_empty;
    logic [31:0] rsp_in, rsp_out;

    assign req_push = req_waiting && !req_full && !(req.rnw && read_open);

    always_ff @(posedge i_clk_core) begin
        if (i_rst_core) begin
            req                  <= '0;
            req_waiting          <= 1'b0;
            read_open            <= 1'b0;
            o_sdram_reqprocessed <= 1'b0;
            o_sdram_done         <= 1'b0;
            o_sdram_rdata        <= '0;
        end else begin
            o_sdram_reqprocessed <= 1'b0;
            o_sdram_done         <= 1'b0;

            if (i_sdram_ena) begin
                req         <= '{rnw: i_sdram_rnw, addr: i_sdram_addr[26:1], be: i_sdram_be, data: i_sdram_wdata};
                req_waiting <= 1'b1;
            end

            if (req_push) begin
                req_waiting <= 1'b0;
                if (req.rnw) begin
                    o_sdram_reqprocessed <= 1'b1;
                    read_open            <= 1'b1;
                end else begin
                    o_sdram_done <= 1'b1;
                end
            end

            if (!rsp_empty) begin
                o_sdram_done  <= 1'b1;
                o_sdram_rdata <= rsp_out;
                read_open     <= 1'b0;
            end
        end
    end

    n64_cdc_fifo #(.WIDTH($bits(req_t)), .ABITS(2)) u_req (
        .i_wclk     (i_clk_core),
        .i_wrst     (i_rst_core),
        .i_wen      (req_push),
        .i_wdata    (req),
        .o_wfull    (req_full),
        .o_overflow (),
        .i_rclk     (i_clk),
        .i_rrst     (i_rst),
        .i_ren      (req_pop),
        .o_rdata    (req_out),
        .o_rempty   (req_empty)
    );

    n64_cdc_fifo #(.WIDTH(32), .ABITS(2)) u_rsp (
        .i_wclk     (i_clk),
        .i_wrst     (i_rst),
        .i_wen      (rsp_push),
        .i_wdata    (rsp_in),
        .o_wfull    (),
        .o_overflow (),
        .i_rclk     (i_clk_core),
        .i_rrst     (i_rst_core),
        .i_ren      (1'b1),
        .o_rdata    (rsp_out),
        .o_rempty   (rsp_empty)
    );

    // ------------------------------------------------------------------
    // HyperRAM clock side: one chip access for an aligned word, two for the other kind
    // ------------------------------------------------------------------
    typedef enum logic [2:0] {
        S_IDLE,
        S_PREP,
        S_CMD,
        S_WDATA,
        S_RDATA,
        S_NEXT
    } state_t;

    state_t      st;
    req_t        cur;
    logic        second;       // second access of a split word; means nothing for an aligned one
    logic        port;         // element of the chip ports in use: 0 or 1 for chips 2 and 3
    logic [31:0] got;

    wire        split     = cur.addr[0];
    wire [25:0] half_at   = cur.addr + 26'(second);        // the 16 bit word this access starts at
    wire        below_16m = half_at[25:23] == 3'd0;
    wire [25:0] rom_at    = half_at - 26'h80_0000;         // 16 bit words into the cartridge ROM
    wire        port_d    = !below_16m && rom_at[24];
    wire [23:0] beat_d    = below_16m ? {2'b10, half_at[22:1]} : {1'b0, rom_at[23:1]};

    // An access of a split word carries one half: the first the upper half of its beat, the
    // second the lower half.
    logic [31:0] wdata_d;
    logic [3:0]  wstrb_d;
    always_comb begin
        if (!split) begin
            wdata_d = cur.data;
            wstrb_d = cur.be;
        end else if (!second) begin
            wdata_d = {cur.data[15:0], 16'h0000};
            wstrb_d = {cur.be[1:0], 2'b00};
        end else begin
            wdata_d = {16'h0000, cur.data[31:16]};
            wstrb_d = {2'b00, cur.be[3:2]};
        end
    end

    assign req_pop  = (st == S_IDLE) && !req_empty;
    assign o_cmd_we = !cur.rnw;
    assign rsp_push = (st == S_NEXT) && cur.rnw && (!split || second);
    assign rsp_in   = got;

    always_comb begin
        o_cmd_valid       = 2'b00;
        o_cmd_valid[port] = (st == S_CMD);
    end

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            st         <= S_IDLE;
            cur        <= '0;
            second     <= 1'b0;
            port       <= 1'b0;
            got        <= '0;
            o_cmd_addr <= '0;
            o_wdata    <= '0;
            o_wstrb    <= '0;
        end else begin
            case (st)
                S_IDLE: begin
                    if (!req_empty) begin
                        cur    <= req_out;
                        second <= 1'b0;
                        st     <= S_PREP;
                    end
                end
                S_PREP: begin
                    port       <= port_d;
                    o_cmd_addr <= beat_d;
                    o_wdata    <= wdata_d;
                    o_wstrb    <= wstrb_d;
                    st         <= S_CMD;
                end
                S_CMD: if (i_cmd_ready[port]) st <= cur.rnw ? S_RDATA : S_WDATA;
                S_WDATA: if (i_wnext[port]) st <= S_NEXT;
                S_RDATA: begin
                    if (i_rvalid[port]) begin
                        if (!split) got <= i_rdata[port];
                        else if (!second) got[15:0] <= i_rdata[port][31:16];
                        else got[31:16] <= i_rdata[port][15:0];
                        st <= S_NEXT;
                    end
                end
                S_NEXT: begin
                    second <= 1'b1;
                    st     <= (split && !second) ? S_PREP : S_IDLE;
                end
                default: st <= S_IDLE;
            endcase
        end
    end

    wire unused = &{1'b0, i_sdram_addr[0], rom_at[25], rom_at[0]};
endmodule
