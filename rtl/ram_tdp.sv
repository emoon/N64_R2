// True dual-port block RAM on a single clock: both ports read and write.
//
// Read latency is one clock. A port that writes sees its new data on q; a port that reads a
// word the other port writes on the same edge gets unspecified data, as does a word written
// by both ports at once.
module ram_tdp #(
    parameter int addr_width = 8,
    parameter int data_width = 8
) (
    input  logic                  clock,

    input  logic [addr_width-1:0] address_a,
    input  logic [data_width-1:0] data_a,
    input  logic                  wren_a,
    output logic [data_width-1:0] q_a,

    input  logic [addr_width-1:0] address_b,
    input  logic [data_width-1:0] data_b,
    input  logic                  wren_b,
    output logic [data_width-1:0] q_b
);
    // Without no_rw_check Quartus keeps the simulated old-data result for a cross-port
    // collision, which Agilex 5 true dual-port RAM cannot do, and builds the memory from registers.
    // verilator lint_off MULTIDRIVEN
    (* ramstyle = "no_rw_check" *) logic [data_width-1:0] mem [2**addr_width];
    // verilator lint_on MULTIDRIVEN

    always_ff @(posedge clock) begin
        if (wren_a) begin
            mem[address_a] <= data_a;
            q_a <= data_a;
        end else begin
            q_a <= mem[address_a];
        end
    end

    always_ff @(posedge clock) begin
        if (wren_b) begin
            mem[address_b] <= data_b;
            q_b <= data_b;
        end else begin
            q_b <= mem[address_b];
        end
    end
endmodule
