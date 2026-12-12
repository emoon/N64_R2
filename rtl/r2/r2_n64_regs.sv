// Register file of the N64 block on the R2: the HPS writes configuration, controller state and the
// PIF ROM through the platform's register bus (host clock); the registers themselves live in the
// core clock domain. Map and field layout: r2_n64_pkg.sv.
//
// Writes are accepted once STATUS[0] reads 1; one sent while the block is still in reset is lost.
// Every write crosses to the core clock as one {offset, data} word (n64_cdc_word), so a register
// changes all its bits in the same core clock cycle. Only one write can be in flight: software
// waits for STATUS[1] = 0 before the next one, and the write has taken effect by then. A write
// that arrives earlier is dropped and sets STATUS[2], which stays set until reset. Registers are
// write only; reads of anything but ID, STATUS and the DBG registers return 0.
//
// STATUS[10:8] show the lock of each PLL (i_pll_locked) and are not reset, so they can be read
// while a missing lock holds the block in reset. Everything else in STATUS reads 0 then. STATUS[0]
// is all three of them, taken from the same synchronised bits.
module r2_n64_regs
    import r2_n64_pkg::*;
(
    // host side
    input  logic        i_clk_host,
    input  logic        i_rst_host,
    input  logic [7:0]  i_addr,       // byte offset, word aligned
    input  logic        i_we,
    input  logic [31:0] i_wdata,
    output logic [31:0] o_rdata,      // follows i_addr combinationally

    // status, from other clock domains
    input  logic [2:0]  i_pll_locked,   // each PLL
    input  logic [3:0]  i_rumble,
    input  logic        i_mem_quiet,    // the core has finished with the memories, core clock
    input  logic [31:0] i_dbg_pc,       // CPU program counter, core clock
    input  logic [31:0] i_dbg_ss,       // reset sequencer and RDRAM port levels, any clock
    input  logic [31:0] i_dbg_trace,    // trace entry that o_trace_ctl selects
    input  logic [31:0] i_dbg_mem,
    input  logic [31:0] i_dbg_req,
    input  logic [31:0] i_dbg_mux,

    // core side
    input  logic        i_clk,
    input  logic        i_rst,
    output ctrl_t       o_ctrl,
    output sys_t        o_sys,
    output pad_t        o_pad [4],
    output pif_write_t  o_pif,
    output logic [26:0] o_rom_size,
    output logic [13:0] o_trace_ctl
);

    //
    // host clock
    //
    logic busy;
    logic dropped;
    logic dropped_sticky;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] plls_s0;
    logic [2:0] plls_s1;

    always_ff @(posedge i_clk_host) begin
        plls_s0 <= i_pll_locked;
        plls_s1 <= plls_s0;
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [5:0] status_s0;
    logic [5:0] status_s1;

    always_ff @(posedge i_clk_host or posedge i_rst_host) begin
        if (i_rst_host) begin
            dropped_sticky <= 1'b0;
            status_s0      <= '0;
            status_s1      <= '0;
        end else begin
            dropped_sticky <= dropped_sticky | dropped;
            status_s0      <= {i_rumble, i_mem_quiet, &plls_s1};
            status_s1      <= status_s0;
        end
    end

    // bring-up aids: values that change every few clocks and are not held, so a read can show bits of two
    // values; software samples them repeatedly
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [5:0][31:0] dbg_s0;
    logic [5:0][31:0] dbg_s1;

    always_ff @(posedge i_clk_host) begin
        dbg_s0 <= {i_dbg_mux, i_dbg_req, i_dbg_mem, i_dbg_trace, i_dbg_ss, i_dbg_pc};
        dbg_s1 <= dbg_s0;
    end

    always_comb begin
        case (i_addr)
            REG_ID:     o_rdata = ID_VALUE;
            REG_DBG_PC:  o_rdata = dbg_s1[0];
            REG_DBG_SS:  o_rdata = dbg_s1[1];
            REG_DBG_TRACE: o_rdata = dbg_s1[2];
            REG_DBG_MEM: o_rdata = dbg_s1[3];
            REG_DBG_REQ: o_rdata = dbg_s1[4];
            REG_DBG_MUX: o_rdata = dbg_s1[5];
            REG_STATUS: o_rdata = {21'd0, plls_s1, status_s1[5:1], dropped_sticky, busy, status_s1[0]};
            default:    o_rdata = 32'd0;
        endcase
    end

    //
    // host clock -> core clock
    //
    logic        wr_valid;
    logic [7:0]  wr_addr;
    logic [31:0] wr_data;

    n64_cdc_word #(
        .WIDTH(40)
    ) u_write (
        .i_clk_src(i_clk_host),
        .i_rst_src(i_rst_host),
        .i_send   (i_we),
        .i_data   ({i_addr, i_wdata}),
        .o_busy   (busy),
        .o_dropped(dropped),
        .i_clk_dst(i_clk),
        .i_rst_dst(i_rst),
        .o_valid  (wr_valid),
        .o_data   ({wr_addr, wr_data})
    );

    //
    // core clock
    //
    logic [10:0] pif_next;
    logic        pif_we;

    // wr_data holds until the next write has crossed, which is several cycles after pif_we
    assign o_pif = '{we: pif_we, addr: pif_next, data: wr_data};

    always_ff @(posedge i_clk or posedge i_rst) begin
        if (i_rst) begin
            o_ctrl   <= CTRL_RESET;
            o_sys    <= SYS_RESET;
            o_pad    <= '{default: '0};
            pif_next <= '0;
            pif_we   <= 1'b0;
            o_rom_size  <= '0;
            o_trace_ctl <= '0;
        end else begin
            pif_we   <= 1'b0;
            if (pif_we) pif_next <= pif_next + 11'd1;
            if (wr_valid) begin
                case (wr_addr)
                    REG_CTRL:     o_ctrl   <= ctrl_t'(wr_data[$bits(ctrl_t)-1:0]);
                    REG_SYS:      o_sys    <= sys_t'(wr_data[$bits(sys_t)-1:0]);
                    REG_PIF_ADDR: pif_next <= wr_data[10:0];
                    REG_PIF_DATA: pif_we   <= 1'b1;
                    REG_ROM_SIZE: o_rom_size  <= wr_data[26:0];
                    REG_TRACE_CTL: o_trace_ctl <= wr_data[13:0];
                    default: begin
                        if (wr_addr[7:4] == REG_PAD0[7:4] && wr_addr[1:0] == 2'b00)
                            o_pad[wr_addr[3:2]] <= pad_t'(wr_data);
                    end
                endcase
            end
        end
    end

endmodule
