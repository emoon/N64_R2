// D-cache data store: 512 lines of two 64-bit words, read and written on `clock` alone.
//
// The CPU port takes a word address and byte-wide write enables; q follows one clock later and
// shows a written word as it is after the write.
//
// A line fill arrives on `fill_clock`, one word at a time. `clock` samples the two words on
// every edge without synchronising them, so `fill_commit` may only come once two `clock` edges
// have sampled both words, and q under `fill_active` is good from then on. An assertion checks
// each commit in simulation; nothing checks it in hardware.
module dcache_data (
    input  logic        clock,

    input  logic        fill_clock,
    input  logic        fill_wren,
    input  logic        fill_word,
    input  logic [63:0] fill_data,

    input  logic        fill_active,  // q shows the fill word that `address` selected
    input  logic        fill_commit,  // store both fill words into the line of `address`
    input  logic [9:0]  address,
    input  logic [63:0] data,
    input  logic [7:0]  byteena,
    input  logic        wren,
    output logic [63:0] q
);
    logic [63:0] fill_arrived [2];
    logic [63:0] fill_waiting [2];
    logic [63:0] stored_q [2];
    logic        q_word;

    always_ff @(posedge fill_clock) begin
        if (fill_wren) fill_arrived[fill_word] <= fill_data;
    end

    always_ff @(posedge clock) begin
        fill_waiting <= fill_arrived;
        q_word       <= address[0];
    end

    // One bank per word of the line, in byte-wide units. Port B is the CPU; on a commit it also
    // stores the addressed word, with any CPU write of that edge on top, and port A the other word.
    logic [7:0] cpu_writes;
    assign cpu_writes = {8{wren}} & byteena;

    for (genvar word = 0; word < 2; word++) begin : g_word
        logic addressed;
        assign addressed = address[0] == word;

        for (genvar i = 0; i < 8; i++) begin : g_byte
            // verilator lint_off PINCONNECTEMPTY
            ram_tdp #(.addr_width(9), .data_width(8)) ram (
                .clock    (clock),

                .address_a(address[9:1]),
                .data_a   (fill_waiting[word][i*8 +: 8]),
                .wren_a   (fill_commit && !addressed),
                .q_a      (),

                .address_b(address[9:1]),
                .data_b   (cpu_writes[i] ? data[i*8 +: 8] : fill_waiting[word][i*8 +: 8]),
                .wren_b   (addressed && (fill_commit || cpu_writes[i])),
                .q_b      (stored_q[word][i*8 +: 8])
            );
            // verilator lint_on PINCONNECTEMPTY
        end
    end

    assign q = fill_active ? fill_waiting[q_word] : stored_q[q_word];

    // synthesis translate_off
    logic [63:0] fill_sampled_before [2];

    always_ff @(posedge clock) begin
        fill_sampled_before <= fill_waiting;
        if (fill_commit) begin
            assert (fill_waiting == fill_arrived && fill_waiting == fill_sampled_before)
            else $error("fill_commit before two clock edges sampled both fill words");
        end
    end
    // synthesis translate_on
endmodule
