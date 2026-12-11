// Passes one word at a time from one clock domain to another, with no relation assumed between the
// two clocks.
//
// i_send stores i_data and flips a request flag. The destination sees the flag through a two flop
// synchroniser, copies the stored word (it has been still for at least two destination clocks by
// then) and raises o_valid for one cycle. One cycle later it flips the flag back as the acknowledge,
// so a register that loads the word on o_valid holds it before the source sees the acknowledge.
// o_busy is high from the send until the acknowledge has returned; a send while busy is dropped and
// reported on o_dropped for one cycle.
//
// Both sides must be reset together. If only one side is reset the two flags disagree and the last
// word is delivered a second time.
//
// Timing exceptions for data_q, req_q and ack_q: n64_r2.sdc.
module n64_cdc_word #(
    parameter int WIDTH = 32
) (
    input  logic             i_clk_src,
    input  logic             i_rst_src,
    input  logic             i_send,
    input  logic [WIDTH-1:0] i_data,
    output logic             o_busy,
    output logic             o_dropped,

    input  logic             i_clk_dst,
    input  logic             i_rst_dst,
    output logic             o_valid,
    output logic [WIDTH-1:0] o_data
);

    logic [WIDTH-1:0] data_q;
    logic             req_q;
    logic             seen_q;
    logic             ack_q;

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] ack_sync;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] req_sync;

    assign o_busy = req_q != ack_sync[1];

    wire accept  = i_send & ~o_busy;
    wire req_new = req_sync[1] != seen_q;

    always_ff @(posedge i_clk_src or posedge i_rst_src) begin
        if (i_rst_src) begin
            req_q     <= 1'b0;
            ack_sync  <= 2'b00;
            o_dropped <= 1'b0;
        end else begin
            ack_sync  <= {ack_sync[0], ack_q};
            o_dropped <= i_send & o_busy;
            if (accept) req_q <= ~req_q;
        end
    end

    // no reset: only read by the destination after a request
    always_ff @(posedge i_clk_src) begin
        if (accept) data_q <= i_data;
    end

    always_ff @(posedge i_clk_dst or posedge i_rst_dst) begin
        if (i_rst_dst) begin
            req_sync <= 2'b00;
            seen_q   <= 1'b0;
            ack_q    <= 1'b0;
            o_valid  <= 1'b0;
        end else begin
            req_sync <= {req_sync[0], req_q};
            o_valid  <= req_new;
            seen_q   <= req_sync[1];
            ack_q    <= seen_q;
        end
    end

    always_ff @(posedge i_clk_dst) begin
        if (req_new) o_data <= data_q;
    end

endmodule
