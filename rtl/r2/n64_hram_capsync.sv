// Pointers of the read capture rings (n64_hram_chan), shared by all chips: the write pointer
// counts on the capture clock, the read pointer follows it on i_clk, four entries behind. Logic
// from r2_hram4_ctrl.sv of the r2-playstation2 project.
//
// i_cap_resync places the read pointer again; software asks for it after it moved the phase of
// the capture clock.
module n64_hram_capsync (
    input  logic       i_clk,
    input  logic       i_rst,
    input  logic       i_clk_cap,
    input  logic       i_rst_cap,
    input  logic       i_cap_resync,
    output logic [2:0] o_cap_wr_bin,   // i_clk_cap, falling edge
    output logic [2:0] o_sys_rd_ptr,
    output logic       o_cap_locked
);
    function automatic logic [2:0] bin2gray3(input logic [2:0] b);
        return b ^ {1'b0, b[2:1]};
    endfunction

    function automatic logic [2:0] gray2bin3(input logic [2:0] g);
        return {g[2], g[2] ^ g[1], g[2] ^ g[1] ^ g[0]};
    endfunction

    logic [2:0] cap_wr_gray;

    always_ff @(negedge i_clk_cap) begin
        if (i_rst_cap) begin
            o_cap_wr_bin <= 3'd0;
            cap_wr_gray  <= 3'd0;
        end else begin
            o_cap_wr_bin <= o_cap_wr_bin + 3'd1;
            cap_wr_gray  <= bin2gray3(o_cap_wr_bin + 3'd1);
        end
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] wr_gray_s0;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [2:0] wr_gray_s1;
    logic [2:0] sync_wait;

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            wr_gray_s0   <= 3'd0;
            wr_gray_s1   <= 3'd0;
            o_sys_rd_ptr <= 3'd0;
            sync_wait    <= 3'd7;
            o_cap_locked <= 1'b0;
        end else begin
            wr_gray_s0 <= cap_wr_gray;
            wr_gray_s1 <= wr_gray_s0;
            if (i_cap_resync) begin
                sync_wait    <= 3'd5;
                o_cap_locked <= 1'b0;
            end else if (!o_cap_locked) begin
                if (sync_wait != 3'd0) begin
                    sync_wait <= sync_wait - 3'd1;
                end else begin
                    // wr_gray_s1 is about two clocks old; two more put the read pointer in the
                    // middle of the ring
                    o_sys_rd_ptr <= gray2bin3(wr_gray_s1) - 3'd2;
                    o_cap_locked <= 1'b1;
                end
            end else begin
                o_sys_rd_ptr <= o_sys_rd_ptr + 3'd1;
            end
        end
    end
endmodule
