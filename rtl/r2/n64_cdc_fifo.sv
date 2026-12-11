// Dual-clock FIFO with gray-code pointers, first-word fall-through. From the R2 platform
// (replay_common, R2_hram_cdc_fifo.sv), with synchronous resets.
//
//   * no word is lost, duplicated or reordered;
//   * o_wfull / o_rempty are conservative: a push while o_wfull and a pop while o_rempty are
//     ignored;
//   * o_overflow is sticky (write domain) until the write side is reset: use it where the
//     producer cannot be stopped, so an overrun is reported instead of silent;
//   * each pointer crosses as one gray word through two flops, so a sampled pointer is at worst
//     one step old.
//
// Both sides must be reset together, each for at least one of its clocks. Either side may
// leave reset first.
//
// The SDC must not put the gray pointer paths in a false path or an asynchronous clock group
// without a maximum delay on them (rtl/r2/n64_r2.sdc), or the skew between the bits is
// unconstrained.
module n64_cdc_fifo #(
    parameter int unsigned WIDTH = 32,
    parameter int unsigned ABITS = 4            // depth = 2**ABITS
) (
    input  logic             i_wclk,
    input  logic             i_wrst,            // synchronous to i_wclk
    input  logic             i_wen,
    input  logic [WIDTH-1:0] i_wdata,
    output logic             o_wfull,
    output logic             o_overflow,

    input  logic             i_rclk,
    input  logic             i_rrst,
    input  logic             i_ren,             // pop; ignored while o_rempty
    output logic [WIDTH-1:0] o_rdata,           // valid while !o_rempty
    output logic             o_rempty
);
    localparam int unsigned DEPTH = 1 << ABITS;

    logic [WIDTH-1:0] mem [DEPTH];

    // ---- write side
    logic [ABITS:0] wbin, wgray;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [ABITS:0] rgray_w1, rgray_w2;      // read pointer in the write domain
    logic [ABITS:0] wbin_next, wgray_next;
    logic           do_write;

    assign o_wfull   = wgray == {~rgray_w2[ABITS:ABITS-1], rgray_w2[ABITS-2:0]};
    assign do_write  = i_wen && !o_wfull;
    assign wbin_next = wbin + (ABITS+1)'(do_write);
    assign wgray_next = wbin_next ^ (wbin_next >> 1);

    always_ff @(posedge i_wclk) if (do_write) mem[wbin[ABITS-1:0]] <= i_wdata;

    always_ff @(posedge i_wclk) begin
        if (i_wrst) begin
            wbin <= '0; wgray <= '0; rgray_w1 <= '0; rgray_w2 <= '0; o_overflow <= 1'b0;
        end else begin
            wbin <= wbin_next; wgray <= wgray_next;
            rgray_w1 <= rgray; rgray_w2 <= rgray_w1;
            if (i_wen && o_wfull) o_overflow <= 1'b1;
        end
    end

    // ---- read side
    logic [ABITS:0] rbin, rgray;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [ABITS:0] wgray_r1, wgray_r2;      // write pointer in the read domain
    logic [ABITS:0] rbin_next, rgray_next;
    logic           do_read;

    assign o_rempty  = rgray == wgray_r2;
    assign do_read   = i_ren && !o_rempty;
    assign rbin_next = rbin + (ABITS+1)'(do_read);
    assign rgray_next = rbin_next ^ (rbin_next >> 1);
    assign o_rdata   = mem[rbin[ABITS-1:0]];

    always_ff @(posedge i_rclk) begin
        if (i_rrst) begin
            rbin <= '0; rgray <= '0; wgray_r1 <= '0; wgray_r2 <= '0;
        end else begin
            rbin <= rbin_next; rgray <= rgray_next;
            wgray_r1 <= wgray; wgray_r2 <= wgray_r1;
        end
    end
endmodule
