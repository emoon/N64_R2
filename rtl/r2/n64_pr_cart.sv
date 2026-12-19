// Cartridge / 9th-bit / save memory bridge for the unified R2 PR platform: adapts n64top's
// 32-bit MiSTer SDRAM interface (SDRamMux.vhd, i_clk_core = 62.5 MHz) to the static platform's
// 256-bit HPS DDR4 master (R2_amiga_ram, i_clk_host = 100 MHz, 128 MiB window at 0xE0000000).
//
// Address map (1:1 byte offset inside the 128 MiB DDR4 window):
//   0 .. 16 MiB  (0xE0000000..0xE0FFFFFF): RDRAM 9th bits, saves, controller paks, GB ROM
//   16 .. 80 MiB (0xE1000000..0xE4FFFFFF): Cartridge ROM (up to 64 MiB, loaded by Linux via /dev/mem)
//
// Supports 2-byte unaligned PI accesses (i_sdram_addr[1] == 1), splitting across two 32-byte
// DDR4 lines when byte offset == 30 (i_sdram_addr[4:1] == 4'hF).
module n64_pr_cart (
    // Core SDRAM port (i_clk_core = clk1x, 62.5 MHz)
    input  logic         i_clk_core,
    input  logic         i_rst_core,
    input  logic         i_sdram_ena,
    input  logic         i_sdram_rnw,
    input  logic [26:0]  i_sdram_addr,
    input  logic [3:0]   i_sdram_be,
    input  logic [31:0]  i_sdram_wdata,
    output logic         o_sdram_reqprocessed,
    output logic         o_sdram_done,
    output logic [31:0]  o_sdram_rdata,

    // Platform 256-bit DDR4 port (i_clk_host = 100 MHz)
    input  logic         i_clk_host,
    input  logic         i_rst_host,
    output logic         o_ddr_cmd_valid,
    input  logic         i_ddr_cmd_ready,
    output logic         o_ddr_cmd_we,
    output logic [26:5]  o_ddr_cmd_addr,
    output logic [1:0]   o_ddr_cmd_len,
    output logic [255:0] o_ddr_cmd_wdata,
    output logic [31:0]  o_ddr_cmd_wstrb,
    input  logic         i_ddr_rsp_valid,
    output logic         o_ddr_rsp_ready,
    input  logic [255:0] i_ddr_rsp_data,
    input  logic         i_ddr_rsp_error,

    output logic         o_ddr_error
);
    typedef struct packed {
        logic        rnw;
        logic [25:0] addr;   // 16-bit word address = i_sdram_addr[26:1]
        logic [3:0]  be;
        logic [31:0] data;
    } req_t;

    // ------------------------------------------------------------------
    // Core clock side (same handshake as n64_hram_cart.sv)
    // ------------------------------------------------------------------
    req_t        req, req_out;
    logic        req_waiting, req_push, req_full, req_empty, req_pop;
    logic        read_open, wr_open;
    logic        rsp_push, rsp_full, rsp_empty;
    logic [31:0] rsp_in, rsp_out;

    assign req_push = req_waiting && !req_full && !wr_open && !read_open;

    always_ff @(posedge i_clk_core) begin
        if (i_rst_core) begin
            req                  <= '0;
            req_waiting          <= 1'b0;
            read_open            <= 1'b0;
            wr_open              <= 1'b0;
            o_sdram_reqprocessed <= 1'b0;
            o_sdram_done         <= 1'b0;
            o_sdram_rdata        <= 32'd0;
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
                    wr_open              <= 1'b1;
                end
            end

            if (!rsp_empty) begin
                o_sdram_done <= 1'b1;
                if (wr_open) begin
                    wr_open       <= 1'b0;
                end else begin
                    o_sdram_rdata <= rsp_out;
                    read_open     <= 1'b0;
                end
            end
        end
    end

    logic        req_ovf, rsp_ovf;
    n64_cdc_fifo #(.WIDTH($bits(req_t)), .ABITS(3)) u_req (
        .i_wclk     (i_clk_core),
        .i_wrst     (i_rst_core),
        .i_wen      (req_push),
        .i_wdata    (req),
        .o_wfull    (req_full),
        .o_overflow (req_ovf),
        .i_rclk     (i_clk_host),
        .i_rrst     (i_rst_host),
        .i_ren      (req_pop),
        .o_rdata    (req_out),
        .o_rempty   (req_empty)
    );

    n64_cdc_fifo #(.WIDTH(32), .ABITS(3)) u_rsp (
        .i_wclk     (i_clk_host),
        .i_wrst     (i_rst_host),
        .i_wen      (rsp_push),
        .i_wdata    (rsp_in),
        .o_wfull    (rsp_full),
        .o_overflow (rsp_ovf),
        .i_rclk     (i_clk_core),
        .i_rrst     (i_rst_core),
        .i_ren      (!rsp_empty),
        .o_rdata    (rsp_out),
        .o_rempty   (rsp_empty)
    );

    // ------------------------------------------------------------------
    // Host clock side (256-bit DDR4 master)
    // ------------------------------------------------------------------
    typedef enum logic [2:0] {
        S_IDLE     = 3'd0,
        S_WR_HI    = 3'd1,
        S_RD_WAIT0 = 3'd2,
        S_RD_CMD1  = 3'd3,
        S_RD_WAIT1 = 3'd4
    } state_t;

    state_t      state;
    req_t        cur;
    logic [15:0] split_lo;
    logic        ddr_err_sticky;

    wire       req_split = (req_out.addr[3:0] == 4'hF);   // byte offset 30 -> crosses 32B line
    wire [4:0] req_boff  = {req_out.addr[3:0], 1'b0};
    wire [4:0] cur_boff  = {cur.addr[3:0], 1'b0};
    wire       cur_split = (cur.addr[3:0] == 4'hF);

    always_comb begin
        req_pop         = 1'b0;
        o_ddr_cmd_valid = 1'b0;
        o_ddr_cmd_we    = 1'b0;
        o_ddr_cmd_addr  = 22'd0;
        o_ddr_cmd_len   = 2'd0;
        o_ddr_cmd_wdata = 256'd0;
        o_ddr_cmd_wstrb = 32'd0;
        o_ddr_rsp_ready = !rsp_full;
        rsp_push        = 1'b0;
        rsp_in          = 32'd0;

        case (state)
            S_IDLE: begin
                if (!req_empty) begin
                    o_ddr_cmd_valid = (!req_out.rnw && !req_split) ? !rsp_full : 1'b1;
                    o_ddr_cmd_we    = !req_out.rnw;
                    o_ddr_cmd_addr  = req_out.addr[25:4];
                    o_ddr_cmd_len   = 2'd0;
                    if (!req_out.rnw) begin
                        if (req_split) begin
                            o_ddr_cmd_wdata = {req_out.data[15:0], 240'd0};
                            o_ddr_cmd_wstrb = {req_out.be[1:0], 30'd0};
                        end else begin
                            o_ddr_cmd_wdata = 256'(req_out.data) << {req_boff, 3'b000};
                            o_ddr_cmd_wstrb = 32'(req_out.be) << req_boff;
                            rsp_push        = o_ddr_cmd_valid && i_ddr_cmd_ready;
                        end
                    end
                    req_pop = o_ddr_cmd_valid && i_ddr_cmd_ready;
                end
            end

            S_WR_HI: begin
                o_ddr_cmd_valid = !rsp_full;
                o_ddr_cmd_we    = 1'b1;
                o_ddr_cmd_addr  = cur.addr[25:4] + 22'd1;
                o_ddr_cmd_len   = 2'd0;
                o_ddr_cmd_wdata = {240'd0, cur.data[31:16]};
                o_ddr_cmd_wstrb = {30'd0, cur.be[3:2]};
                rsp_push        = o_ddr_cmd_valid && i_ddr_cmd_ready;
            end

            S_RD_WAIT0: begin
                if (i_ddr_rsp_valid && !rsp_full && !cur_split) begin
                    rsp_push = 1'b1;
                    rsp_in   = i_ddr_rsp_data[cur_boff*8 +: 32];
                end
            end

            S_RD_CMD1: begin
                o_ddr_cmd_valid = 1'b1;
                o_ddr_cmd_we    = 1'b0;
                o_ddr_cmd_addr  = cur.addr[25:4] + 22'd1;
                o_ddr_cmd_len   = 2'd0;
            end

            S_RD_WAIT1: begin
                if (i_ddr_rsp_valid && !rsp_full) begin
                    rsp_push = 1'b1;
                    rsp_in   = {i_ddr_rsp_data[15:0], split_lo};
                end
            end

            default: ;
        endcase
    end

    always_ff @(posedge i_clk_host) begin
        if (i_rst_host) begin
            state          <= S_IDLE;
            cur            <= '0;
            split_lo       <= 16'd0;
            ddr_err_sticky <= 1'b0;
        end else begin
            if ((state == S_RD_WAIT0 || state == S_RD_WAIT1) &&
                i_ddr_rsp_valid && o_ddr_rsp_ready && i_ddr_rsp_error) begin
                ddr_err_sticky <= 1'b1;
            end

            case (state)
                S_IDLE: begin
                    if (o_ddr_cmd_valid && i_ddr_cmd_ready) begin
                        cur <= req_out;
                        if (req_out.rnw) begin
                            state <= S_RD_WAIT0;
                        end else if (req_split) begin
                            state <= S_WR_HI;
                        end
                    end
                end

                S_WR_HI: begin
                    if (o_ddr_cmd_valid && i_ddr_cmd_ready) state <= S_IDLE;
                end

                S_RD_WAIT0: begin
                    if (i_ddr_rsp_valid && o_ddr_rsp_ready) begin
                        if (cur_split) begin
                            split_lo <= i_ddr_rsp_data[255:240];
                            state    <= S_RD_CMD1;
                        end else begin
                            state    <= S_IDLE;
                        end
                    end
                end

                S_RD_CMD1: begin
                    if (i_ddr_cmd_ready) state <= S_RD_WAIT1;
                end

                S_RD_WAIT1: begin
                    if (i_ddr_rsp_valid && o_ddr_rsp_ready) begin
                        state <= S_IDLE;
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

    assign o_ddr_error = ddr_err_sticky;
    wire unused = &{1'b0, i_sdram_addr[0], req_ovf, rsp_ovf, cur.rnw};
endmodule
