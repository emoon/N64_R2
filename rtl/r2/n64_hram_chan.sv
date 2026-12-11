// One APMemory x16 OPI PSRAM chip: the registers next to the pad cells and the crossing of the
// read data from the capture clock to i_clk. Taken unchanged from the r2-playstation2 project
// (rtl/hram/r2_hram4_chan.sv), where it runs on the R2 at 200 MHz.
//
// The pad cells themselves (DDR output and input registers) are outside, in the platform top
// level, so that this logic simulates as it is built.
//
// Capture crossing (i_clk_cap -> i_clk): both clocks come from one PLL, with the same frequency
// and a phase offset chosen at calibration. The write and read pointers of the eight entry ring
// come from n64_hram_capsync and are shared by all chips, so every chip has the same read latency.
module n64_hram_chan (
    input  logic        i_clk,
    input  logic        i_rst,
    input  logic        i_clk_cap,
    input  logic [2:0]  i_cap_wr_bin,
    input  logic [2:0]  i_sys_rd_ptr,
    input  logic        i_cap_swap,

    // Core-side TX inputs (from n64_hram_chip, i_clk domain)
    input  logic        i_tx_clk_active,
    input  logic        i_tx_cs_op0_n,
    input  logic        i_tx_cs_op1_n,
    input  logic [15:0] i_tx_dq_op0,
    input  logic [15:0] i_tx_dq_op1,
    input  logic        i_tx_dq_oe,
    input  logic [1:0]  i_tx_dm_op0,
    input  logic [1:0]  i_tx_dm_op1,
    input  logic        i_tx_dm_oe,

    // Core-side RX outputs (i_clk domain, constant latency from pad)
    output logic [31:0] o_rx_dq,       // {dq_ip1, dq_ip0}
    output logic [3:0]  o_rx_dm,       // {dm_ip1, dm_ip0}

    // Pad-side DDR interface (to R2_DDR_O / R2_DDR_IO or sim model)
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
    // ------------------------------------------------------------------
    // Registered TX stage right next to pad DDIO outputs (200 MHz timing)
    // ------------------------------------------------------------------
    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            o_pad_clk_active <= 1'b0;
            o_pad_cs_op0_n   <= 1'b1;
            o_pad_cs_op1_n   <= 1'b1;
            o_pad_dq_op0     <= 16'h0000;
            o_pad_dq_op1     <= 16'h0000;
            o_pad_dq_oe      <= 1'b0;
            o_pad_dm_op0     <= 2'b00;
            o_pad_dm_op1     <= 2'b00;
            o_pad_dm_oe      <= 1'b0;
        end else begin
            o_pad_clk_active <= i_tx_clk_active;
            o_pad_cs_op0_n   <= i_tx_cs_op0_n;
            o_pad_cs_op1_n   <= i_tx_cs_op1_n;
            o_pad_dq_op0     <= i_tx_dq_op0;
            o_pad_dq_op1     <= i_tx_dq_op1;
            o_pad_dq_oe      <= i_tx_dq_oe;
            o_pad_dm_op0     <= i_tx_dm_op0;
            o_pad_dm_op1     <= i_tx_dm_op1;
            o_pad_dm_oe      <= i_tx_dm_oe;
        end
    end

    // ------------------------------------------------------------------
    // RX capture ring buffer (i_clk_cap write -> i_clk read, shared pointers)
    // ------------------------------------------------------------------
    (* ramstyle = "logic" *)
    logic [35:0] cap_mem [8];

    // Agilex 5 tennm_ph2_ddio_in (MODE_DDR) outputs both regouthi (ip1) and
    // regoutlo (ip0) on negedge i_clk_cap (__nff). Sampling both on negedge
    // i_clk_cap gives every DDIO-in -> cap_mem path a full 5.0 ns cycle at
    // 200 MHz with a single lockstep ring pointer shared across all 4 chips.
    always_ff @(negedge i_clk_cap) begin
        cap_mem[i_cap_wr_bin] <= {i_pad_dm_ip1, i_pad_dm_ip0, i_pad_dq_ip1, i_pad_dq_ip0};
    end

    logic [15:0] prev_dq_hi;
    logic [1:0]  prev_dm_hi;

    wire [35:0] cap_rd_word = cap_mem[i_sys_rd_ptr];
    wire [31:0] cap_rd_dq   = cap_rd_word[31:0];
    wire [3:0]  cap_rd_dm   = cap_rd_word[35:32];

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            prev_dq_hi <= 16'd0;
            prev_dm_hi <= 2'd0;
            o_rx_dq    <= 32'd0;
            o_rx_dm    <= 4'd0;
        end else begin
            prev_dq_hi <= cap_rd_dq[31:16];
            prev_dm_hi <= cap_rd_dm[3:2];
            o_rx_dq    <= i_cap_swap ? {cap_rd_dq[15:0], prev_dq_hi} : cap_rd_dq;
            o_rx_dm    <= i_cap_swap ? {cap_rd_dm[1:0],  prev_dm_hi} : cap_rd_dm;
        end
    end
endmodule
