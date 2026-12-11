// Bring-up and calibration registers of the HyperRAM (host clock), at 0x40..0x5F of the block's
// window. Unlike the core's registers these are read back. Map and fields: n64_hram_regs_pkg.sv.
//
// CFG0 and CFG1 are read by the HyperRAM clock as they are: software changes them only while the
// memory is idle (the core held in reset), and writes CMD.reinit afterwards to set the chips up
// again. CMD bits cross as toggles. A mode register access goes to all four chips;
// STATUS.mr_busy is set until all have taken it and a read has its four answers, and HRAM_MR then
// holds one byte from each chip. The controller does not wait for anything a chip sends, so an
// access ends even with no chip fitted.
module n64_hram_regs
    import n64_hram_regs_pkg::*;
(
    input  logic            i_clk_host,
    input  logic            i_rst_host,
    input  logic [7:0]      i_addr,
    input  logic            i_we,
    input  logic [31:0]     i_wdata,
    output logic [31:0]     o_rdata,       // follows i_addr combinationally
    output logic [1:0]      o_cap_sel,     // phase of the capture clock, for the platform's clock mux

    input  logic            i_clk,         // HyperRAM clock
    input  logic            i_rst,
    output logic [7:0]      o_cfg_mr0,
    output logic [7:0]      o_cfg_mr4,
    output logic [7:0]      o_cfg_mr8,
    output logic [3:0]      o_cfg_rlat,
    output logic [3:0]      o_cfg_wlat,
    output logic [3:0]      o_cfg_tcph,
    output logic [4:0]      o_cfg_cap_dly,
    output logic            o_cfg_cap_swap,
    output logic            o_reinit,
    output logic            o_cap_resync,
    input  logic [3:0]      i_init_done,
    input  logic            i_rsp_overflow,

    output logic [3:0]      o_mr_req,
    input  logic [3:0]      i_mr_ready,
    output logic            o_mr_we,
    output logic [3:0]      o_mr_addr,
    output logic [7:0]      o_mr_wdata,
    input  logic [3:0]      i_mr_rvalid,
    input  logic [3:0][7:0] i_mr_rdata
);
    // ------------------------------------------------------------------
    // Host clock
    // ------------------------------------------------------------------
    wire hram_cmd_t cmd = hram_cmd_t'(i_wdata);

    hram_cfg0_t      cfg0;
    hram_cfg1_t      cfg1;
    logic            reinit_tog, resync_tog, mr_tog;
    logic            mr_ack;        // HyperRAM clock
    logic [3:0][7:0] mr_rdata;      // HyperRAM clock, stable while not busy

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [5:0] status_s0;
    logic [5:0] status_s1;
    wire        mr_busy = mr_tog != status_s1[5];
    wire hram_status_t status = '{mr_busy: mr_busy, rsp_overflow: status_s1[4], ready: status_s1[3:0]};

    assign {o_cfg_wlat, o_cfg_rlat, o_cfg_mr8, o_cfg_mr4, o_cfg_mr0} = cfg0;
    assign o_cfg_tcph     = cfg1.tcph;
    assign o_cfg_cap_dly  = cfg1.cap_dly;
    assign o_cap_sel      = cfg1.cap_sel;
    assign o_cfg_cap_swap = cfg1.cap_swap;

    always_ff @(posedge i_clk_host or posedge i_rst_host) begin
        if (i_rst_host) begin
            cfg0       <= HRAM_CFG0_RESET;
            cfg1       <= HRAM_CFG1_RESET;
            reinit_tog <= 1'b0;
            resync_tog <= 1'b0;
            mr_tog     <= 1'b0;
            o_mr_we    <= 1'b0;
            o_mr_addr  <= '0;
            o_mr_wdata <= '0;
            status_s0  <= '0;
            status_s1  <= '0;
        end else begin
            status_s0 <= {mr_ack, i_rsp_overflow, i_init_done};
            status_s1 <= status_s0;
            if (i_we) begin
                case (i_addr)
                    REG_HRAM_CFG0: cfg0 <= i_wdata;
                    REG_HRAM_CFG1: cfg1 <= i_wdata[$bits(hram_cfg1_t)-1:0];
                    REG_HRAM_CMD: begin
                        if (cmd.reinit) reinit_tog <= ~reinit_tog;
                        if (cmd.resync) resync_tog <= ~resync_tog;
                        if (cmd.mr_access && !mr_busy) begin
                            o_mr_we    <= cmd.mr_we;
                            o_mr_addr  <= cmd.mr_addr;
                            o_mr_wdata <= cmd.mr_wdata;
                            mr_tog     <= ~mr_tog;
                        end
                    end
                    default: ;
                endcase
            end
        end
    end

    always_comb begin
        case (i_addr)
            REG_HRAM_STATUS: o_rdata = 32'(status);
            REG_HRAM_CFG0:   o_rdata = cfg0;
            REG_HRAM_CFG1:   o_rdata = 32'(cfg1);
            REG_HRAM_MR:     o_rdata = mr_rdata;
            default:         o_rdata = 32'd0;
        endcase
    end

    // ------------------------------------------------------------------
    // HyperRAM clock
    // ------------------------------------------------------------------
    logic       mr_wanted;   // mr_tog as this clock sees it
    logic       mr_asking;
    logic [3:0] mr_got;

    n64_toggle_sync u_reinit (.i_clk(i_clk), .i_rst(i_rst), .i_toggle(reinit_tog), .o_level(), .o_pulse(o_reinit));
    n64_toggle_sync u_resync (.i_clk(i_clk), .i_rst(i_rst), .i_toggle(resync_tog), .o_level(), .o_pulse(o_cap_resync));
    n64_toggle_sync u_mr     (.i_clk(i_clk), .i_rst(i_rst), .i_toggle(mr_tog),     .o_level(mr_wanted), .o_pulse());

    wire [3:0] mr_req_left = o_mr_req & ~i_mr_ready;
    wire [3:0] mr_got_now  = mr_got | i_mr_rvalid;

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            o_mr_req     <= '0;
            mr_asking    <= 1'b0;
            mr_got       <= '0;
            mr_ack       <= 1'b0;
            mr_rdata     <= '0;
        end else begin
            for (int c = 0; c < 4; c++)
                if (i_mr_rvalid[c]) mr_rdata[c] <= i_mr_rdata[c];

            if (!mr_asking) begin
                if (mr_wanted != mr_ack) begin
                    o_mr_req  <= 4'hf;
                    mr_got    <= '0;
                    mr_asking <= 1'b1;
                end
            end else begin
                o_mr_req <= mr_req_left;
                mr_got   <= mr_got_now;
                if (mr_req_left == '0 && (o_mr_we || mr_got_now == 4'hf)) begin
                    mr_ack    <= mr_wanted;
                    mr_asking <= 1'b0;
                end
            end
        end
    end
endmodule
