// A bring-up aid: a trace of the values the CPU's program counter takes after the core leaves reset.
//
// i_ctl (REG_TRACE_CTL):
//   [9:0] entry that o_entry returns, 0 = oldest; past the last entry o_entry is all ones
//   [10]  record jumps only: not a value that is the one before plus 4
//   [11]  skip a value that is among the last four recorded, so a loop takes a few entries
//   [12]  keep the last 1024 entries instead of the first
//   [13]  stop recording; set it before reading
// i_ctl comes from another clock without a synchroniser: change bits [12:10] only while i_rst is high, and read
// o_entry only once it holds still.
module n64_pc_trace (
    input  logic        i_clk,    // the CPU's clock
    input  logic        i_rst,    // the core is in reset: the trace starts again
    input  logic [31:0] i_pc,
    input  logic [13:0] i_ctl,
    output logic [31:0] o_entry
);

    logic [31:0]      mem [1024];
    logic [9:0]       wr;
    logic             full;
    logic [31:0]      pc, prev, step;
    logic [3:0][31:0] recent;
    logic [31:0]      rd;
    logic             rd_valid;

    wire jumps = i_ctl[10], fold = i_ctl[11], ring = i_ctl[12], stop = i_ctl[13];
    wire seen  = pc == recent[0] || pc == recent[1] || pc == recent[2] || pc == recent[3];
    wire take  = pc != prev && !(jumps && pc == step) && !(fold && seen) && (ring || !full) && !stop;

    wire [10:0] count = full ? 11'd1024 : {1'b0, wr};
    wire [9:0]  first = ring && full ? wr : 10'd0;
    wire [9:0]  rd_at = first + i_ctl[9:0];

    always_ff @(posedge i_clk) begin
        pc <= i_pc;
        if (i_rst) begin
            wr     <= '0;
            full   <= 1'b0;
            prev   <= '1;
            step   <= '1;
            recent <= '1;
        end else begin
            prev <= pc;
            step <= pc + 32'd4;
            if (take) begin
                mem[wr] <= pc;
                recent  <= {recent[2:0], pc};
                wr      <= wr + 1'b1;
                if (&wr) full <= 1'b1;
            end
        end
        rd       <= mem[rd_at];
        rd_valid <= {1'b0, i_ctl[9:0]} < count;
    end

    assign o_entry = rd_valid ? rd : '1;

endmodule
