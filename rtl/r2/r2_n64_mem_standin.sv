// Stand-in for the two memories of the N64 core until the HyperRAM controller exists. It is not a
// memory and the core does not run with it: it only keeps the core's memory paths in a build.
// Every core input comes from a free running LFSR and every core output goes into a register that
// synthesis must keep.
//
// Delete this file when the HyperRAM controller is connected.
module r2_n64_mem_standin (
    // RDRAM port (DDR3Mux), memory clock
    input  logic        i_clk_mem,
    output logic        o_ddr3_busy,
    output logic [63:0] o_ddr3_dout,
    output logic        o_ddr3_dout_ready,
    input  logic [7:0]  i_ddr3_burstcnt,
    input  logic [28:0] i_ddr3_addr,
    input  logic [63:0] i_ddr3_din,
    input  logic [7:0]  i_ddr3_be,
    input  logic        i_ddr3_we,
    input  logic        i_ddr3_rd,

    // cartridge / save port (SDRamMux), core clock
    input  logic        i_clk,
    input  logic        i_sdram_ena,
    input  logic        i_sdram_rnw,
    input  logic [26:0] i_sdram_addr,
    input  logic [3:0]  i_sdram_be,
    input  logic [31:0] i_sdram_wdata,
    output logic        o_sdram_reqprocessed,
    output logic        o_sdram_done,
    output logic [31:0] o_sdram_rdata
);

    // A 64 bit LFSR (x^64 + x^63 + x^61 + x^60 + 1) with two more shift stages behind it for the
    // handshake signals: synthesis removes a data register whose bit always equals its enable.
    function automatic logic [65:0] lfsr_next(input logic [64:0] s);
        return {s, s[63] ^ s[62] ^ s[60] ^ s[59]};
    endfunction

    (* preserve *) logic [65:0] mem_lfsr = 66'h1;
    (* preserve *) logic [65:0] core_lfsr = 66'h1;

    (* noprune *) logic [110:0] ddr3_seen;
    (* noprune *) logic [64:0]  sdram_seen;

    always_ff @(posedge i_clk_mem) begin
        mem_lfsr  <= lfsr_next(mem_lfsr[64:0]);
        ddr3_seen <= {i_ddr3_burstcnt, i_ddr3_addr, i_ddr3_din, i_ddr3_be, i_ddr3_we, i_ddr3_rd};
    end

    assign o_ddr3_dout       = mem_lfsr[63:0];
    assign o_ddr3_busy       = mem_lfsr[64];
    assign o_ddr3_dout_ready = mem_lfsr[65];

    always_ff @(posedge i_clk) begin
        core_lfsr  <= lfsr_next(core_lfsr[64:0]);
        sdram_seen <= {i_sdram_ena, i_sdram_rnw, i_sdram_addr, i_sdram_be, i_sdram_wdata};
    end

    assign o_sdram_rdata        = core_lfsr[31:0];
    assign o_sdram_reqprocessed = core_lfsr[64];
    assign o_sdram_done         = core_lfsr[65];

endmodule
