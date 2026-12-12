// The four HyperRAM chips of the R2 as four independent burst memories (n64_hram_chip) with one
// configuration and one pair of capture pointers. Port element c belongs to chip c.
module n64_hram4 #(
    parameter int PU_WAIT_CYC  = 30000,
    parameter int RST_WAIT_CYC = 400
) (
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
    output logic [3:0][3:0]  o_dbg_tx_state,

    input  logic [3:0]       i_cmd_valid,
    output logic [3:0]       o_cmd_ready,
    input  logic [3:0]       i_cmd_we,
    input  logic [3:0][23:0] i_cmd_addr,
    input  logic [3:0][9:0]  i_cmd_beats,
    output logic [3:0]       o_wnext,
    input  logic [3:0][31:0] i_wdata,
    input  logic [3:0][3:0]  i_wstrb,
    output logic [3:0]       o_rvalid,
    output logic [3:0][31:0] o_rdata,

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
    logic [2:0] cap_wr_bin, sys_rd_ptr;
    logic       cap_locked;

    n64_hram_capsync u_capsync (
        .i_clk        (i_clk),
        .i_rst        (i_rst),
        .i_clk_cap    (i_clk_cap),
        .i_rst_cap    (i_rst_cap),
        .i_cap_resync (i_cap_resync),
        .o_cap_wr_bin (cap_wr_bin),
        .o_sys_rd_ptr (sys_rd_ptr),
        .o_cap_locked (cap_locked)
    );

    for (genvar c = 0; c < 4; ++c) begin : g_chip
        n64_hram_chip #(
            .PU_WAIT_CYC  (PU_WAIT_CYC),
            .RST_WAIT_CYC (RST_WAIT_CYC)
        ) u_chip (
            .i_clk            (i_clk),
            .i_rst            (i_rst),
            .i_clk_cap        (i_clk_cap),
            .i_cap_wr_bin     (cap_wr_bin),
            .i_sys_rd_ptr     (sys_rd_ptr),
            .i_cap_locked     (cap_locked),
            .i_cfg_mr0        (i_cfg_mr0),
            .i_cfg_mr4        (i_cfg_mr4),
            .i_cfg_mr8        (i_cfg_mr8),
            .i_cfg_rlat       (i_cfg_rlat),
            .i_cfg_wlat       (i_cfg_wlat),
            .i_cfg_tcph       (i_cfg_tcph),
            .i_cfg_cap_dly    (i_cfg_cap_dly),
            .i_cfg_cap_swap   (i_cfg_cap_swap),
            .i_reinit         (i_reinit),
            .o_init_done      (o_init_done[c]),
            .o_dbg_tx_state   (o_dbg_tx_state[c]),
            .i_cmd_valid      (i_cmd_valid[c]),
            .o_cmd_ready      (o_cmd_ready[c]),
            .i_cmd_we         (i_cmd_we[c]),
            .i_cmd_addr       (i_cmd_addr[c]),
            .i_cmd_beats      (i_cmd_beats[c]),
            .o_wnext          (o_wnext[c]),
            .i_wdata          (i_wdata[c]),
            .i_wstrb          (i_wstrb[c]),
            .o_rvalid         (o_rvalid[c]),
            .o_rdata          (o_rdata[c]),
            .i_mr_req         (i_mr_req[c]),
            .o_mr_ready       (o_mr_ready[c]),
            .i_mr_we          (i_mr_we),
            .i_mr_addr        (i_mr_addr),
            .i_mr_wdata       (i_mr_wdata),
            .o_mr_rvalid      (o_mr_rvalid[c]),
            .o_mr_rdata       (o_mr_rdata[c]),
            .o_pad_clk_active (o_pad_clk_active[c]),
            .o_pad_cs_op0_n   (o_pad_cs_op0_n[c]),
            .o_pad_cs_op1_n   (o_pad_cs_op1_n[c]),
            .o_pad_dq_op0     (o_pad_dq_op0[c]),
            .o_pad_dq_op1     (o_pad_dq_op1[c]),
            .o_pad_dq_oe      (o_pad_dq_oe[c]),
            .i_pad_dq_ip0     (i_pad_dq_ip0[c]),
            .i_pad_dq_ip1     (i_pad_dq_ip1[c]),
            .o_pad_dm_op0     (o_pad_dm_op0[c]),
            .o_pad_dm_op1     (o_pad_dm_op1[c]),
            .o_pad_dm_oe      (o_pad_dm_oe[c]),
            .i_pad_dm_ip0     (i_pad_dm_ip0[c]),
            .i_pad_dm_ip1     (i_pad_dm_ip1[c])
        );
    end
endmodule
