// Simple dual-port block RAM: one write port, one read port, each on its own clock.
//
// The read port may be narrower than the write port: sel_width extra low read-address bits
// pick one of 2**sel_width equal slices of the stored word, slice 0 being the least
// significant bits. Read latency is one rdclock edge, and rdclken holds q.
// A read of a word that is written on the same edge returns unspecified data.
module ram_sdp #(
    parameter int addr_width = 8,
    parameter int data_width = 8,
    parameter int sel_width  = 0
) (
    input  logic                               wrclock,
    input  logic [addr_width-1:0]              wraddress,
    input  logic [data_width-1:0]              data,
    input  logic                               wren,

    input  logic                               rdclock,
    input  logic                               rdclken,
    input  logic [addr_width+sel_width-1:0]    rdaddress,
    output logic [(data_width>>sel_width)-1:0] q
);
    localparam int Q_WIDTH = data_width >> sel_width;

    if ((Q_WIDTH << sel_width) != data_width) begin : g_bad_sel
        $error("ram_sdp: data_width must be a multiple of 2**sel_width");
    end

    logic [data_width-1:0] mem [2**addr_width];
    logic [data_width-1:0] word;

    always_ff @(posedge wrclock) begin
        if (wren) mem[wraddress] <= data;
    end

    always_ff @(posedge rdclock) begin
        if (rdclken) word <= mem[rdaddress[sel_width +: addr_width]];
    end

    if (sel_width == 0) begin : g_full
        assign q = word;
    end else begin : g_slice
        logic [sel_width-1:0] sel;
        always_ff @(posedge rdclock) begin
            if (rdclken) sel <= rdaddress[sel_width-1:0];
        end
        assign q = word[sel*Q_WIDTH +: Q_WIDTH];
    end
endmodule
