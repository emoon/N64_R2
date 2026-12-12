// Host access to the HyperRAM: the HPS reads and writes single 32 bit beats of any of the four
// chips through registers on the host clock (0x54..0x5F of the block's window, map in
// n64_hram_regs_pkg.sv). This is what a memory test and a loader use.
//
// The beat address has 23 bits, so the host reaches the lower 32 MiB of each 64 MiB chip. The upper
// half of chip 2, where the cartridge port's first 16 MiB are (n64_hram_cart.sv), is out of its reach.
//
// A write to MEM_DATA stores that beat at MEM_ADDR; a write to MEM_CTRL with the read bit fetches
// the beat at MEM_ADDR, which MEM_DATA then returns. MEM_ADDR is one further after either. A read
// can be the last beat of a longer burst (MEM_CTRL.lead beats before it, cut at the start of the
// 1 KiB page), so the read capture can be tried on bursts as the core makes them.
//
// One access at a time: MEM_CTRL reads busy until it has ended. An access sent while busy is
// dropped and sets MEM_CTRL.dropped, which stays set until reset.
//
// While an access runs it owns all four chips (o_active): n64_hram_mem cuts the core's two memory
// ports off for that time, and a request of theirs that arrives meanwhile waits. An access that
// starts while one of the core's is in flight breaks both, so software uses this only while
// CTRL.reset holds the core.
module n64_hram_host
    import n64_hram_regs_pkg::*;
(
    input  logic        i_clk_host,
    input  logic        i_rst_host,
    input  logic [7:0]  i_addr,
    input  logic        i_we,
    input  logic [31:0] i_wdata,
    output logic [31:0] o_rdata,      // follows i_addr combinationally

    input  logic        i_clk,        // HyperRAM clock
    input  logic        i_rst,
    output logic        o_active,
    output logic        o_cmd_valid,
    input  logic        i_cmd_ready,
    output logic [1:0]  o_cmd_chip,
    output logic        o_cmd_we,
    output logic [22:0] o_cmd_addr,
    output logic [9:0]  o_cmd_beats,
    input  logic        i_wnext,
    output logic [31:0] o_wdata,
    input  logic        i_rvalid,
    input  logic [31:0] i_rdata
);
    // ------------------------------------------------------------------
    // Host clock
    // ------------------------------------------------------------------
    wire hram_mem_read_t ctrl = hram_mem_read_t'(i_wdata[$bits(hram_mem_read_t)-1:0]);

    hram_mem_addr_t next_at;    // MEM_ADDR
    hram_mem_addr_t at;         // the access in flight; it and the three below hold while busy
    logic           we;
    logic [8:0]     lead;
    logic [31:0]    wdata;
    logic           start_tog;
    logic           dropped;
    logic           ack;        // HyperRAM clock
    logic [31:0]    rdata;      // HyperRAM clock, stable while not busy

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic ack_s0;
    logic ack_s1;
    wire  busy = start_tog != ack_s1;

    wire        start_write = i_we && i_addr == REG_HRAM_MEM_DATA;
    wire        start_read  = i_we && i_addr == REG_HRAM_MEM_CTRL && ctrl.read;
    wire [8:0]  page_beat    = {1'b0, next_at.beat[7:0]};  // beats before it in its 1 KiB page
    wire [8:0]  read_lead   = ctrl.lead > page_beat ? page_beat : ctrl.lead;

    assign o_wdata = wdata;

    always_ff @(posedge i_clk_host or posedge i_rst_host) begin
        if (i_rst_host) begin
            next_at   <= '0;
            at        <= '0;
            we        <= 1'b0;
            lead      <= '0;
            wdata     <= '0;
            start_tog <= 1'b0;
            dropped   <= 1'b0;
            ack_s0    <= 1'b0;
            ack_s1    <= 1'b0;
        end else begin
            ack_s0 <= ack;
            ack_s1 <= ack_s0;
            if (i_we && i_addr == REG_HRAM_MEM_ADDR) next_at <= i_wdata[$bits(hram_mem_addr_t)-1:0];
            if (start_write || start_read) begin
                if (busy) begin
                    dropped <= 1'b1;
                end else begin
                    at        <= next_at;
                    next_at   <= next_at + 1'b1;
                    we        <= start_write;
                    lead      <= start_write ? 9'd0 : read_lead;
                    wdata     <= i_wdata;
                    start_tog <= ~start_tog;
                end
            end
        end
    end

    wire hram_mem_status_t status = '{dropped: dropped, busy: busy};

    always_comb begin
        case (i_addr)
            REG_HRAM_MEM_ADDR: o_rdata = 32'(next_at);
            REG_HRAM_MEM_DATA: o_rdata = rdata;
            REG_HRAM_MEM_CTRL: o_rdata = 32'(status);
            default:           o_rdata = 32'd0;
        endcase
    end

    // ------------------------------------------------------------------
    // HyperRAM clock: one chip command per access
    // ------------------------------------------------------------------
    typedef enum logic [1:0] {
        S_IDLE,
        S_CMD,
        S_WDATA,
        S_RDATA
    } state_t;

    state_t     st;
    logic       wanted;   // start_tog as this clock sees it
    logic [8:0] left;     // beats still to come before the one that is kept

    n64_toggle_sync u_start (.i_clk(i_clk), .i_rst(i_rst), .i_toggle(start_tog), .o_level(wanted), .o_pulse());

    assign o_active    = st != S_IDLE;
    assign o_cmd_valid = st == S_CMD;

    always_ff @(posedge i_clk) begin
        if (i_rst) begin
            st          <= S_IDLE;
            left        <= '0;
            ack         <= 1'b0;
            rdata       <= '0;
            o_cmd_chip  <= '0;
            o_cmd_we    <= 1'b0;
            o_cmd_addr  <= '0;
            o_cmd_beats <= '0;
        end else begin
            case (st)
                S_IDLE: begin
                    if (wanted != ack) begin
                        o_cmd_chip  <= at.chip;
                        o_cmd_we    <= we;
                        o_cmd_addr  <= at.beat - 23'(lead);
                        o_cmd_beats <= 10'(lead) + 10'd1;
                        left        <= lead;
                        st          <= S_CMD;
                    end
                end
                S_CMD: if (i_cmd_ready) st <= o_cmd_we ? S_WDATA : S_RDATA;
                S_WDATA: begin
                    if (i_wnext) begin
                        ack <= wanted;
                        st  <= S_IDLE;
                    end
                end
                S_RDATA: begin
                    if (i_rvalid) begin
                        left <= left - 9'd1;
                        if (left == '0) begin
                            rdata <= i_rdata;
                            ack   <= wanted;
                            st    <= S_IDLE;
                        end
                    end
                end
            endcase
        end
    end

    wire unused = &{1'b0, ctrl.unused};
endmodule
