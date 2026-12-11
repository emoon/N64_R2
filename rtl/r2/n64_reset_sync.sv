// Reset of one clock domain: asserted at once with i_rst_async, released on the second edge of
// i_clk after it ends.
module n64_reset_sync (
    input  logic i_clk,
    input  logic i_rst_async,
    output logic o_rst
);
    logic [1:0] sr;
    assign o_rst = sr[1];

    always_ff @(posedge i_clk or posedge i_rst_async) begin
        if (i_rst_async) sr <= 2'b11;
        else             sr <= {sr[0], 1'b0};
    end
endmodule
