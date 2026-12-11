// A toggle from another clock domain: o_level is the toggle as i_clk sees it, o_pulse is high for
// one clock each time it changed.
module n64_toggle_sync (
    input  logic i_clk,
    input  logic i_rst,
    input  logic i_toggle,
    output logic o_level,
    output logic o_pulse
);
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] sync;
    assign o_level = sync[2];

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            sync    <= '0;
            o_pulse <= 1'b0;
        end else begin
            sync    <= {sync[1:0], i_toggle};
            o_pulse <= sync[2] != sync[1];
        end
    end
endmodule
