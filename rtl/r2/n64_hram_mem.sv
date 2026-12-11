// The N64 core's two memories in the four HyperRAM chips of the R2. This is what sits behind the
// memory ports of n64top: RDRAM (DDR3Mux.vhd) in chip 0 and the cartridge side memories
// (SDRamMux.vhd) in chips 1 to 3. The pad cells and the HyperRAM PLL are in the platform.
//
// The i_cfg_* inputs, i_reinit, i_cap_resync and the mode register port belong to the HyperRAM
// clock; software sets them while the core is held in reset.
module n64_hram_mem #(
    parameter int PU_WAIT_CYC  = 30000,
    parameter int RST_WAIT_CYC = 400
) (
    // RDRAM port, memory clock of the core (clk2x)
    input  logic             i_clk_mem,
    input  logic             i_rst_mem,
    output logic             o_ddr3_busy,
    output logic [63:0]      o_ddr3_dout,
    output logic             o_ddr3_dout_ready,
    input  logic [7:0]       i_ddr3_burstcnt,
    input  logic [28:0]      i_ddr3_addr,
    input  logic [63:0]      i_ddr3_din,
    input  logic [7:0]       i_ddr3_be,
    input  logic             i_ddr3_we,
    input  logic             i_ddr3_rd,

    // cartridge / save port, core clock (clk1x)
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

    // HyperRAM clock and its capture clock
    input  logic             i_clk,
    input  logic             i_rst,
    input  logic             i_clk_cap,
    input  logic             i_rst_cap,

    input  logic [7:0]       i_cfg_mr0,
    input  logic [7:0]       i_cfg_mr4,
    input  logic [7:0]       i_cfg_mr8,
    input  logic [3:0]       i_cfg_rlat,
    input  logic [3:0]       i_cfg_wlat,
    input  logic [3:0]       i_cfg_tcph,
    input  logic [4:0]       i_cfg_cap_dly,
    input  logic             i_cfg_cap_swap,
    input  logic             i_reinit,
    input  logic             i_cap_resync,
    output logic [3:0]       o_init_done,
    output logic             o_rsp_overflow,

    input  logic [3:0]       i_mr_req,
    output logic [3:0]       o_mr_ready,
    input  logic             i_mr_we,
    input  logic [3:0]       i_mr_addr,
    input  logic [7:0]       i_mr_wdata,
    output logic [3:0]       o_mr_rvalid,
    output logic [3:0][7:0]  o_mr_rdata,

    output logic [3:0]       o_pad_clk_active,
    output logic [3:0]       o_pad_cs_op0_n,
    output logic [3:0]       o_pad_cs_op1_n,
    output logic [3:0][15:0] o_pad_dq_op0,
    output logic [3:0][15:0] o_pad_dq_op1,
    output logic [3:0]       o_pad_dq_oe,
    input  logic [3:0][15:0] i_pad_dq_ip0,
    input  logic [3:0][15:0] i_pad_dq_ip1,
    output logic [3:0][1:0]  o_pad_dm_op0,
    output logic [3:0][1:0]  o_pad_dm_op1,
    output logic [3:0]       o_pad_dm_oe,
    input  logic [3:0][1:0]  i_pad_dm_ip0,
    input  logic [3:0][1:0]  i_pad_dm_ip1
);
    logic [3:0]       cmd_valid, cmd_ready, cmd_we, wnext, rvalid;
    logic [3:0][22:0] cmd_addr;
    logic [3:0][9:0]  cmd_beats;
    logic [3:0][31:0] wdata, rdata;
    logic [3:0][3:0]  wstrb;

    n64_hram_rdram u_rdram (
        .i_clk_mem         (i_clk_mem),
        .i_rst_mem         (i_rst_mem),
        .o_ddr3_busy       (o_ddr3_busy),
        .o_ddr3_dout       (o_ddr3_dout),
        .o_ddr3_dout_ready (o_ddr3_dout_ready),
        .i_ddr3_burstcnt   (i_ddr3_burstcnt),
        .i_ddr3_addr       (i_ddr3_addr[21:0]),
        .i_ddr3_din        (i_ddr3_din),
        .i_ddr3_be         (i_ddr3_be),
        .i_ddr3_we         (i_ddr3_we),
        .i_ddr3_rd         (i_ddr3_rd),
        .i_clk             (i_clk),
        .i_rst             (i_rst),
        .o_rsp_overflow    (o_rsp_overflow),
        .o_cmd_valid       (cmd_valid[0]),
        .i_cmd_ready       (cmd_ready[0]),
        .o_cmd_we          (cmd_we[0]),
        .o_cmd_addr        (cmd_addr[0]),
        .o_cmd_beats       (cmd_beats[0]),
        .i_wnext           (wnext[0]),
        .o_wdata           (wdata[0]),
        .o_wstrb           (wstrb[0]),
        .i_rvalid          (rvalid[0]),
        .i_rdata           (rdata[0])
    );

    logic        cart_we;
    logic [22:0] cart_addr;
    logic [31:0] cart_wdata;
    logic [3:0]  cart_wstrb;

    n64_hram_cart u_cart (
        .i_clk_core           (i_clk_core),
        .i_rst_core           (i_rst_core),
        .i_sdram_ena          (i_sdram_ena),
        .i_sdram_rnw          (i_sdram_rnw),
        .i_sdram_addr         (i_sdram_addr),
        .i_sdram_be           (i_sdram_be),
        .i_sdram_wdata        (i_sdram_wdata),
        .o_sdram_reqprocessed (o_sdram_reqprocessed),
        .o_sdram_done         (o_sdram_done),
        .o_sdram_rdata        (o_sdram_rdata),
        .i_clk                (i_clk),
        .i_rst                (i_rst),
        .o_cmd_valid          (cmd_valid[3:1]),
        .i_cmd_ready          (cmd_ready[3:1]),
        .o_cmd_we             (cart_we),
        .o_cmd_addr           (cart_addr),
        .i_wnext              (wnext[3:1]),
        .o_wdata              (cart_wdata),
        .o_wstrb              (cart_wstrb),
        .i_rvalid             (rvalid[3:1]),
        .i_rdata              (rdata[3:1])
    );

    for (genvar c = 1; c < 4; ++c) begin : g_cart_chip
        assign cmd_we[c]    = cart_we;
        assign cmd_addr[c]  = cart_addr;
        assign cmd_beats[c] = 10'd1;
        assign wdata[c]     = cart_wdata;
        assign wstrb[c]     = cart_wstrb;
    end

    n64_hram4 #(
        .PU_WAIT_CYC  (PU_WAIT_CYC),
        .RST_WAIT_CYC (RST_WAIT_CYC)
    ) u_hram4 (
        .i_clk            (i_clk),
        .i_rst            (i_rst),
        .i_clk_cap        (i_clk_cap),
        .i_rst_cap        (i_rst_cap),
        .i_cfg_mr0        (i_cfg_mr0),
        .i_cfg_mr4        (i_cfg_mr4),
        .i_cfg_mr8        (i_cfg_mr8),
        .i_cfg_rlat       (i_cfg_rlat),
        .i_cfg_wlat       (i_cfg_wlat),
        .i_cfg_tcph       (i_cfg_tcph),
        .i_cfg_cap_dly    (i_cfg_cap_dly),
        .i_cfg_cap_swap   (i_cfg_cap_swap),
        .i_reinit         (i_reinit),
        .i_cap_resync     (i_cap_resync),
        .o_init_done      (o_init_done),
        .i_cmd_valid      (cmd_valid),
        .o_cmd_ready      (cmd_ready),
        .i_cmd_we         (cmd_we),
        .i_cmd_addr       (cmd_addr),
        .i_cmd_beats      (cmd_beats),
        .o_wnext          (wnext),
        .i_wdata          (wdata),
        .i_wstrb          (wstrb),
        .o_rvalid         (rvalid),
        .o_rdata          (rdata),
        .i_mr_req         (i_mr_req),
        .o_mr_ready       (o_mr_ready),
        .i_mr_we          (i_mr_we),
        .i_mr_addr        (i_mr_addr),
        .i_mr_wdata       (i_mr_wdata),
        .o_mr_rvalid      (o_mr_rvalid),
        .o_mr_rdata       (o_mr_rdata),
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

    wire unused = &{1'b0, i_ddr3_addr[28:22]};
endmodule
