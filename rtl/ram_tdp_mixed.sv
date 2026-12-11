// True dual-port block RAM on a single clock whose port B may be narrower than port A.
//
// The memory is one flat little-endian bit array: the word at address x of a port that is
// D bits wide covers bits [x*D, (x+1)*D). So port B's low address bits select a slice of the
// port A word, slice 0 being the least significant bits.
// byteena_a splits a port A write into width_byteena_a equal parts. On a write, q_a returns
// the new data in the enabled parts and the stored data in the others.
// Timing and same-edge collisions between the ports are as in ram_tdp.
//
// Agilex 5 block RAM has no mixed-width true dual-port mode, so the array is stored as
// UNITS_A RAMs of UNIT_WIDTH bits, the smallest piece either port can write.
module ram_tdp_mixed #(
    parameter int addr_width_a    = 8,
    parameter int data_width_a    = 8,
    parameter int addr_width_b    = 8,
    parameter int data_width_b    = 8,
    parameter int width_byteena_a = 1
) (
    input  logic                       clock,

    input  logic [addr_width_a-1:0]    address_a,
    input  logic [data_width_a-1:0]    data_a,
    input  logic [width_byteena_a-1:0] byteena_a,
    input  logic                       wren_a,
    output logic [data_width_a-1:0]    q_a,

    input  logic [addr_width_b-1:0]    address_b,
    input  logic [data_width_b-1:0]    data_b,
    input  logic                       wren_b,
    output logic [data_width_b-1:0]    q_b
);
    localparam int PART_WIDTH_A = data_width_a / width_byteena_a;
    localparam int UNIT_WIDTH   = (PART_WIDTH_A < data_width_b) ? PART_WIDTH_A : data_width_b;
    localparam int UNITS_A      = data_width_a / UNIT_WIDTH;
    localparam int UNITS_B      = data_width_b / UNIT_WIDTH;
    localparam int SEL_WIDTH    = addr_width_b - addr_width_a;

    if (PART_WIDTH_A * width_byteena_a != data_width_a
        || UNITS_A * UNIT_WIDTH != data_width_a
        || UNITS_B * UNIT_WIDTH != data_width_b
        || SEL_WIDTH < 0
        || (UNITS_B << SEL_WIDTH) != UNITS_A) begin : g_bad_shape
        $error("ram_tdp_mixed: the two ports do not describe the same memory");
    end

    // Which port B word of the port A word is addressed: the low SEL_WIDTH address bits.
    localparam int SEL_BITS = (SEL_WIDTH > 0) ? SEL_WIDTH : 1;
    logic [SEL_BITS-1:0] word_sel;
    assign word_sel = (SEL_WIDTH > 0) ? address_b[SEL_BITS-1:0] : '0;

    logic [UNITS_A-1:0][UNIT_WIDTH-1:0] unit_q_b;

    for (genvar i = 0; i < UNITS_A; i++) begin : g_unit
        ram_tdp #(
            .addr_width(addr_width_a),
            .data_width(UNIT_WIDTH)
        ) u_ram (
            .clock    (clock),
            .address_a(address_a),
            .data_a   (data_a[i*UNIT_WIDTH +: UNIT_WIDTH]),
            .wren_a   (wren_a && byteena_a[i * UNIT_WIDTH / PART_WIDTH_A]),
            .q_a      (q_a[i*UNIT_WIDTH +: UNIT_WIDTH]),
            .address_b(address_b[SEL_WIDTH +: addr_width_a]),
            .data_b   (data_b[(i % UNITS_B)*UNIT_WIDTH +: UNIT_WIDTH]),
            .wren_b   (wren_b && word_sel == SEL_BITS'(i / UNITS_B)),
            .q_b      (unit_q_b[i])
        );
    end

    if (SEL_WIDTH == 0) begin : g_full
        assign q_b = unit_q_b;
    end else begin : g_slice
        logic [SEL_BITS-1:0] read_sel;
        always_ff @(posedge clock) read_sel <= word_sel;
        assign q_b = unit_q_b[read_sel*UNITS_B +: UNITS_B];
    end
endmodule
