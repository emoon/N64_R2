// The N64 core as the R2 platform sees it. The platform (replay_common, targets/R2/top/R2_top.sv) owns
// every pin and PLL and gives the block its clocks; the block returns video and audio and is driven
// by the HPS through the platform's register window (r2_n64_regs.sv, map in r2_n64_pkg.sv, and
// n64_hram_regs.sv and n64_hram_host.sv, map in n64_hram_regs_pkg.sv).
//
// Clocks: i_clk_1x 62.5 MHz, i_clk_93 93.75 MHz and i_clk_2x 125 MHz must come from one PLL with
// aligned edges (2 : 3 : 4). i_clk_vid is the video clock (48.68 MHz for NTSC) and has no relation
// to them, and neither have the host clock and the HyperRAM clock.
//
// Memory: RDRAM and the cartridge side memories are in the four HyperRAM chips (n64_hram_mem.sv).
// The block gets the 200 MHz HyperRAM clock and a capture clock of the same frequency whose phase
// it selects with o_hram_cap_sel; the pad cells are the platform's.
//
// Not connected yet: saves, 64DD, the real time clock (the core reads all zeroes, which is not a
// valid date), the field flag of interlaced video (every field leaves as a frame of its own),
// mouse, keyboard and SNAC. The debug switches of n64top are fixed at the values the MiSTer menu
// has after a reset.
module R2_N64_Block
    import r2_n64_pkg::*;
(
    input  logic        i_clk_1x,
    input  logic        i_clk_93,
    input  logic        i_clk_2x,
    input  logic        i_clk_vid,
    input  logic        i_clk_hram,     // 200 MHz
    input  logic        i_clk_hram_cap, // 200 MHz, phase o_hram_cap_sel x 45 degrees behind i_clk_hram
    input  logic [2:0]  i_pll_locked,   // [0] core clocks, [1] video clock, [2] HyperRAM clocks; shown in STATUS[10:8]
                                        // The platform must drive all three: a 1 bit connection leaves [2:1] at 0 and
                                        // the block stays in reset.

    // register window (host clock)
    input  logic        i_clk_host,
    input  logic        i_rst_host,     // active high, asynchronous assert
    input  logic [11:0] i_addr,         // byte offset in the block's 4 KB window, word aligned
    input  logic        i_we,
    input  logic [31:0] i_wdata,
    output logic [31:0] o_rdata,        // follows i_addr combinationally

    // video (i_clk_vid): every cycle with o_vid_de high carries one pixel. The core makes a pixel
    // every few cycles, so o_vid_de is high for single cycles with gaps between. Sync is active low.
    output logic [23:0] o_vid_rgb,
    output logic        o_vid_de,
    output logic        o_vid_hs,
    output logic        o_vid_vs,

    // audio (i_clk_vid, where the core's audio output stage runs): signed, half of full scale
    output logic [23:0] o_audio_l,
    output logic [23:0] o_audio_r,

    // HyperRAM chips 0 to 3, pad side (i_clk_hram): the two values of a DDR pair per clock. The
    // chip clock runs in the clocks with o_hram_clk_active high. Inputs come from DDR input
    // registers on i_clk_hram_cap.
    output logic [1:0]       o_hram_cap_sel,
    output logic [3:0]       o_hram_clk_active,
    output logic [3:0]       o_hram_cs_op0_n,
    output logic [3:0]       o_hram_cs_op1_n,
    output logic [3:0][15:0] o_hram_dq_op0,
    output logic [3:0][15:0] o_hram_dq_op1,
    output logic [3:0]       o_hram_dq_oe,
    input  logic [3:0][15:0] i_hram_dq_ip0,
    input  logic [3:0][15:0] i_hram_dq_ip1,
    output logic [3:0][1:0]  o_hram_dm_op0,
    output logic [3:0][1:0]  o_hram_dm_op1,
    output logic [3:0]       o_hram_dm_oe,
    input  logic [3:0][1:0]  i_hram_dm_ip0,
    input  logic [3:0][1:0]  i_hram_dm_ip1
);

    //
    // resets: everything is held while the host is in reset or a PLL is not locked, so both sides
    // of the register file always reset together
    //
    wire pll_locked = &i_pll_locked;
    wire rst_async  = i_rst_host | ~pll_locked;

    logic rst_host, rst_core, rst_mem, rst_hram, rst_cap_rise, rst_cap;

    n64_reset_sync u_rst_host (.i_clk(i_clk_host),     .i_rst_async(rst_async), .o_rst(rst_host));
    n64_reset_sync u_rst_core (.i_clk(i_clk_1x),       .i_rst_async(rst_async), .o_rst(rst_core));
    n64_reset_sync u_rst_mem  (.i_clk(i_clk_2x),       .i_rst_async(rst_async), .o_rst(rst_mem));
    n64_reset_sync u_rst_hram (.i_clk(i_clk_hram),     .i_rst_async(rst_async), .o_rst(rst_hram));
    n64_reset_sync u_rst_cap  (.i_clk(i_clk_hram_cap), .i_rst_async(rst_async), .o_rst(rst_cap_rise));

    // the capture side of the memory works on the falling edge
    always_ff @(negedge i_clk_hram_cap) rst_cap <= rst_cap_rise;

    //
    // registers: the first 256 bytes of the window, the rest reads 0 and ignores writes.
    // 0x40..0x5F are the HyperRAM registers on the host clock, the rest are the core's.
    //
    wire         regs_sel      = i_addr[11:8] == 4'h0;
    wire         hram_regs_sel = regs_sel && i_addr[7:5] == 3'b010;
    wire         core_regs_sel = regs_sel && !hram_regs_sel;
    logic [31:0] regs_rdata;
    logic [31:0] hram_regs_rdata;
    logic [31:0] hram_host_rdata;

    always_comb begin
        o_rdata = 32'd0;
        if (core_regs_sel) o_rdata = regs_rdata;
        if (hram_regs_sel) o_rdata = hram_regs_rdata | hram_host_rdata;  // each reads 0 at the other's offsets
    end

    ctrl_t      ctrl;
    sys_t       sys;
    pad_t       pad [4];
    pif_write_t pif;
    logic [3:0] rumble;
    logic       mem_quiet;
    logic [31:0] cpu_pc, dbg_mem;
    logic [5:0]  ss_dbg;
    logic [31:0] ss_cnt_dbg;
    logic [15:0] mux_dbg, sdr_dbg;
    logic [15:0] ddr3_busy_cycles;
    logic [26:0] rom_size;
    logic [13:0] trace_ctl;
    logic [31:0] trace_q;

    // the RDRAM port of the core (DDR3Mux.vhd)
    logic        ddr3_busy;
    logic [63:0] ddr3_dout;
    logic        ddr3_dout_ready;
    logic [7:0]  ddr3_burstcnt;
    logic [28:0] ddr3_addr;
    logic [63:0] ddr3_din;
    logic [7:0]  ddr3_be;
    logic        ddr3_we;
    logic        ddr3_rd;

    // how many clocks the RDRAM port has been busy (memory clock): a bring-up aid
    always_ff @(posedge i_clk_2x) begin
        if (rst_mem) ddr3_busy_cycles <= '0;
        else if (ddr3_busy) ddr3_busy_cycles <= ddr3_busy_cycles + 1'b1;
    end

    r2_n64_regs u_regs (
        .i_clk_host  (i_clk_host),
        .i_rst_host  (rst_host),
        .i_addr      (i_addr[7:0]),
        .i_we        (i_we & core_regs_sel),
        .i_wdata     (i_wdata),
        .o_rdata     (regs_rdata),
        .i_pll_locked(i_pll_locked),
        .i_rumble    (rumble),
        .i_mem_quiet (mem_quiet),
        .i_dbg_pc    (cpu_pc),
        .i_dbg_ss    ({ddr3_busy_cycles, 4'd0, ddr3_dout_ready, ddr3_rd, ddr3_we, ddr3_busy, 2'd0, ss_dbg}),
        .i_dbg_trace (trace_q),
        .i_dbg_mem   (dbg_mem),
        .i_dbg_req   (ss_cnt_dbg),
        .i_dbg_mux   ({sdr_dbg, mux_dbg}),
        .i_clk       (i_clk_1x),
        .i_rst       (rst_core),
        .o_ctrl      (ctrl),
        .o_sys       (sys),
        .o_pad       (pad),
        .o_pif       (pif),
        .o_rom_size  (rom_size),
        .o_trace_ctl (trace_ctl)
    );

    logic core_reset;
    always_ff @(posedge i_clk_1x) core_reset <= rst_core | ctrl.reset;

    n64_pc_trace u_trace (
        .i_clk  (i_clk_93),
        .i_rst  (core_reset),
        .i_pc   (cpu_pc),
        .i_ctl  (trace_ctl),
        .o_entry(trace_q)
    );

    //
    // memory
    //
    logic        sdram_ena;
    logic        sdram_rnw;
    logic [26:0] sdram_addr;
    logic [3:0]  sdram_be;
    logic [31:0] sdram_wdata;
    logic        sdram_reqprocessed;
    logic        sdram_done;
    logic [31:0] sdram_rdata;

    logic [7:0]      hram_mr0, hram_mr4, hram_mr8;
    logic [3:0]      hram_rlat, hram_wlat, hram_tcph;
    logic [4:0]      hram_cap_dly;
    logic            hram_cap_swap, hram_reinit, hram_cap_resync, hram_rsp_overflow;
    logic [3:0]      hram_init_done;
    logic [3:0]      hram_mr_req, hram_mr_ready, hram_mr_rvalid, hram_mr_addr;
    logic            hram_mr_we;
    logic [7:0]      hram_mr_wdata;
    logic [3:0][7:0] hram_mr_rdata;

    n64_hram_regs u_hram_regs (
        .i_clk_host    (i_clk_host),
        .i_rst_host    (rst_host),
        .i_addr        (i_addr[7:0]),
        .i_we          (i_we & hram_regs_sel),
        .i_wdata       (i_wdata),
        .o_rdata       (hram_regs_rdata),
        .o_cap_sel     (o_hram_cap_sel),
        .i_clk         (i_clk_hram),
        .i_rst         (rst_hram),
        .o_cfg_mr0     (hram_mr0),
        .o_cfg_mr4     (hram_mr4),
        .o_cfg_mr8     (hram_mr8),
        .o_cfg_rlat    (hram_rlat),
        .o_cfg_wlat    (hram_wlat),
        .o_cfg_tcph    (hram_tcph),
        .o_cfg_cap_dly (hram_cap_dly),
        .o_cfg_cap_swap(hram_cap_swap),
        .o_reinit      (hram_reinit),
        .o_cap_resync  (hram_cap_resync),
        .i_init_done   (hram_init_done),
        .i_rsp_overflow(hram_rsp_overflow),
        .o_mr_req      (hram_mr_req),
        .i_mr_ready    (hram_mr_ready),
        .o_mr_we       (hram_mr_we),
        .o_mr_addr     (hram_mr_addr),
        .o_mr_wdata    (hram_mr_wdata),
        .i_mr_rvalid   (hram_mr_rvalid),
        .i_mr_rdata    (hram_mr_rdata)
    );

    logic        host_active, host_cmd_valid, host_cmd_ready, host_cmd_we, host_wnext, host_rvalid;
    logic [1:0]  host_cmd_chip;
    logic [22:0] host_cmd_addr;
    logic [9:0]  host_cmd_beats;
    logic [31:0] host_wdata, host_rdata;

    n64_hram_host u_hram_host (
        .i_clk_host  (i_clk_host),
        .i_rst_host  (rst_host),
        .i_addr      (i_addr[7:0]),
        .i_we        (i_we & hram_regs_sel),
        .i_wdata     (i_wdata),
        .o_rdata     (hram_host_rdata),
        .i_clk       (i_clk_hram),
        .i_rst       (rst_hram),
        .o_active    (host_active),
        .o_cmd_valid (host_cmd_valid),
        .i_cmd_ready (host_cmd_ready),
        .o_cmd_chip  (host_cmd_chip),
        .o_cmd_we    (host_cmd_we),
        .o_cmd_addr  (host_cmd_addr),
        .o_cmd_beats (host_cmd_beats),
        .i_wnext     (host_wnext),
        .o_wdata     (host_wdata),
        .i_rvalid    (host_rvalid),
        .i_rdata     (host_rdata)
    );

    n64_hram_mem u_mem (
        .i_clk_mem           (i_clk_2x),
        .i_rst_mem           (rst_mem),
        .o_ddr3_busy         (ddr3_busy),
        .o_ddr3_dout         (ddr3_dout),
        .o_ddr3_dout_ready   (ddr3_dout_ready),
        .i_ddr3_burstcnt     (ddr3_burstcnt),
        .i_ddr3_addr         (ddr3_addr),
        .i_ddr3_din          (ddr3_din),
        .i_ddr3_be           (ddr3_be),
        .i_ddr3_we           (ddr3_we),
        .i_ddr3_rd           (ddr3_rd),
        .i_clk_core          (i_clk_1x),
        .i_rst_core          (rst_core),
        .i_sdram_ena         (sdram_ena),
        .i_sdram_rnw         (sdram_rnw),
        .i_sdram_addr        (sdram_addr),
        .i_sdram_be          (sdram_be),
        .i_sdram_wdata       (sdram_wdata),
        .o_sdram_reqprocessed(sdram_reqprocessed),
        .o_sdram_done        (sdram_done),
        .o_sdram_rdata       (sdram_rdata),
        .i_clk               (i_clk_hram),
        .i_rst               (rst_hram),
        .i_clk_cap           (i_clk_hram_cap),
        .i_rst_cap           (rst_cap),
        .i_cfg_mr0           (hram_mr0),
        .i_cfg_mr4           (hram_mr4),
        .i_cfg_mr8           (hram_mr8),
        .i_cfg_rlat          (hram_rlat),
        .i_cfg_wlat          (hram_wlat),
        .i_cfg_tcph          (hram_tcph),
        .i_cfg_cap_dly       (hram_cap_dly),
        .i_cfg_cap_swap      (hram_cap_swap),
        .i_reinit            (hram_reinit),
        .i_cap_resync        (hram_cap_resync),
        .o_init_done         (hram_init_done),
        .o_rsp_overflow      (hram_rsp_overflow),
        .o_dbg               (dbg_mem),
        .i_mr_req            (hram_mr_req),
        .o_mr_ready          (hram_mr_ready),
        .i_mr_we             (hram_mr_we),
        .i_mr_addr           (hram_mr_addr),
        .i_mr_wdata          (hram_mr_wdata),
        .o_mr_rvalid         (hram_mr_rvalid),
        .o_mr_rdata          (hram_mr_rdata),
        .i_host_active       (host_active),
        .i_host_cmd_valid    (host_cmd_valid),
        .o_host_cmd_ready    (host_cmd_ready),
        .i_host_cmd_chip     (host_cmd_chip),
        .i_host_cmd_we       (host_cmd_we),
        .i_host_cmd_addr     (host_cmd_addr),
        .i_host_cmd_beats    (host_cmd_beats),
        .o_host_wnext        (host_wnext),
        .i_host_wdata        (host_wdata),
        .o_host_rvalid       (host_rvalid),
        .o_host_rdata        (host_rdata),
        .o_pad_clk_active    (o_hram_clk_active),
        .o_pad_cs_op0_n      (o_hram_cs_op0_n),
        .o_pad_cs_op1_n      (o_hram_cs_op1_n),
        .o_pad_dq_op0        (o_hram_dq_op0),
        .o_pad_dq_op1        (o_hram_dq_op1),
        .o_pad_dq_oe         (o_hram_dq_oe),
        .i_pad_dq_ip0        (i_hram_dq_ip0),
        .i_pad_dq_ip1        (i_hram_dq_ip1),
        .o_pad_dm_op0        (o_hram_dm_op0),
        .o_pad_dm_op1        (o_hram_dm_op1),
        .o_pad_dm_oe         (o_hram_dm_oe),
        .i_pad_dm_ip0        (i_hram_dm_ip0),
        .i_pad_dm_ip1        (i_hram_dm_ip1)
    );

    //
    // core
    //
    logic        video_hsync;
    logic        video_vsync;
    logic        video_hblank;
    logic        video_vblank;
    logic        video_ce;
    logic [7:0]  video_r;
    logic [7:0]  video_g;
    logic [7:0]  video_b;
    logic [15:0] sound_l;
    logic [15:0] sound_r;

    // use2Xclock keeps the default of the VHDL entity ('1'). A parameter set from here arrives as 'X': Quartus maps
    // a SystemVerilog 1'b1 to the enumeration position 1 of std_logic.
    n64top u_n64 (
        .clk1x                 (i_clk_1x),
        .clk93                 (i_clk_93),
        .clk2x                 (i_clk_2x),
        .clkvid                (i_clk_vid),
        .reset                 (core_reset),
        .softreset             (ctrl.soft_reset),
        .pause                 (ctrl.pause),
        .errorCodesOn          (ctrl.error_codes),
        .fpscountOn            (ctrl.fps_count),

        .REGION                (sys.region),
        .FIXEDBLANKS           (1'b1),
        .CROPVERTICAL          (2'd0),
        .VI_BILINEAROFF        (1'b0),
        .VI_DEBLUR             (1'b0),
        .VI_GAMMAOFF           (1'b0),
        .VI_DEDITHEROFF        (1'b0),
        .VI_DEDITHERFORCE      (1'b0),
        .VI_AAOFF              (1'b0),
        .VI_DIVOTOFF           (1'b0),
        .VI_NOISEOFF           (1'b0),
        .VI_7BITPERCOLOR       (1'b1),
        .VI_DIRECTFBMODE       (1'b0),

        .CICTYPE               (sys.cic),
        .RAMSIZE8              (sys.ram_8mb),
        .FASTRAM               (1'b0),
        .FASTROM               (1'b0),
        .INSTRCACHEON          (1'b1),
        .DATACACHEON           (1'b1),
        .DATACACHESLOW         (4'd0),
        .DATACACHEFORCEWEB     (1'b0),
        .DATACACHETLBON        (1'b1),
        .RANDOMMISS            (4'd0),
        .DISABLE_BOOTCOUNT     (1'b0),
        .DISABLE_DTLBMINI      (1'b0),
        .DDR3SLOW              (4'd0),
        .DISABLEFILTER         (1'b0),
        .DISABLEDITHER         (1'b0),
        .DISABLELOD            (1'b0),

        .write9                (1'b1),
        .read9                 (1'b1),
        .wait9                 (1'b1),
        .writeZ                (1'b1),
        .readZ                 (1'b1),

        // savestates are not used on the R2; the core keeps its reset sequencer
        .increaseSSHeaderCount (1'b1),
        .save_state            (1'b0),
        .load_state            (1'b0),
        .savestate_number      (2'd0),
        .state_loaded          (),

        .pifrom_wraddress      (pif.addr),
        .pifrom_wrdata         (pif.data),
        .pifrom_wren           (pif.we),

        .ddr3_BUSY             (ddr3_busy),
        .ddr3_DOUT             (ddr3_dout),
        .ddr3_DOUT_READY       (ddr3_dout_ready),
        .ddr3_BURSTCNT         (ddr3_burstcnt),
        .ddr3_ADDR             (ddr3_addr),
        .ddr3_DIN              (ddr3_din),
        .ddr3_BE               (ddr3_be),
        .ddr3_WE               (ddr3_we),
        .ddr3_RD               (ddr3_rd),

        .cartAvailable         (sys.cart_available),
        .romcopy_start         (1'b0),
        .romcopy_size          (rom_size),  // the core takes the size of the cartridge image from here (PI.vhd)
        .ddDiskAvailable       (1'b0),
        .ddIplAvailable        (1'b0),
        .ddDevMode             (1'b0),
        .hpsRTC                (65'd0),

        .sdram_ena             (sdram_ena),
        .sdram_rnw             (sdram_rnw),
        .sdram_Adr             (sdram_addr),
        .sdram_be              (sdram_be),
        .sdram_dataWrite       (sdram_wdata),
        .sdram_reqprocessed    (sdram_reqprocessed),
        .sdram_done            (sdram_done),
        .sdram_dataRead        (sdram_rdata),

        .PADTYPE0              (sys.pad0_type),
        .PADTYPE1              (sys.pad1_type),
        .PADTYPE2              (sys.pad2_type),
        .PADTYPE3              (sys.pad3_type),
        .MOUSETYPE             (3'd0),
        .PADDPADSWAP           (sys.dpad_swap),
        .rumble                (rumble),
        .debug_pc              (cpu_pc),
        .debug_ss              (ss_dbg),
        .debug_ss_cnt          (ss_cnt_dbg),
        .debug_mux             (mux_dbg),
        .debug_sdr             (sdr_dbg),
        .memory_quiet          (mem_quiet),
        .pad_A                 ({pad[3].a,          pad[2].a,          pad[1].a,          pad[0].a}),
        .pad_B                 ({pad[3].b,          pad[2].b,          pad[1].b,          pad[0].b}),
        .pad_Z                 ({pad[3].z,          pad[2].z,          pad[1].z,          pad[0].z}),
        .pad_START             ({pad[3].start,      pad[2].start,      pad[1].start,      pad[0].start}),
        .pad_DPAD_UP           ({pad[3].dpad_up,    pad[2].dpad_up,    pad[1].dpad_up,    pad[0].dpad_up}),
        .pad_DPAD_DOWN         ({pad[3].dpad_down,  pad[2].dpad_down,  pad[1].dpad_down,  pad[0].dpad_down}),
        .pad_DPAD_LEFT         ({pad[3].dpad_left,  pad[2].dpad_left,  pad[1].dpad_left,  pad[0].dpad_left}),
        .pad_DPAD_RIGHT        ({pad[3].dpad_right, pad[2].dpad_right, pad[1].dpad_right, pad[0].dpad_right}),
        .pad_L                 ({pad[3].l,          pad[2].l,          pad[1].l,          pad[0].l}),
        .pad_R                 ({pad[3].r,          pad[2].r,          pad[1].r,          pad[0].r}),
        .pad_C_UP              ({pad[3].c_up,       pad[2].c_up,       pad[1].c_up,       pad[0].c_up}),
        .pad_C_DOWN            ({pad[3].c_down,     pad[2].c_down,     pad[1].c_down,     pad[0].c_down}),
        .pad_C_LEFT            ({pad[3].c_left,     pad[2].c_left,     pad[1].c_left,     pad[0].c_left}),
        .pad_C_RIGHT           ({pad[3].c_right,    pad[2].c_right,    pad[1].c_right,    pad[0].c_right}),
        .pad_0_analog_h        (pad[0].analog_h),
        .pad_0_analog_v        (pad[0].analog_v),
        .pad_1_analog_h        (pad[1].analog_h),
        .pad_1_analog_v        (pad[1].analog_v),
        .pad_2_analog_h        (pad[2].analog_h),
        .pad_2_analog_v        (pad[2].analog_v),
        .pad_3_analog_h        (pad[3].analog_h),
        .pad_3_analog_v        (pad[3].analog_v),

        .MouseEvent            (1'b0),
        .MouseLeft             (1'b0),
        .MouseRight            (1'b0),
        .MouseMiddle           (1'b0),
        .MouseX                (9'd0),
        .MouseY                (9'd0),
        .KeyboardPS2Key        (11'd0),
        .KeyBoardLED           (),

        .PIFCOMPARE            (1'b0),
        .snac                  (),
        .command_startSNAC     (),
        .command_padindexSNAC  (),
        .command_sendCntSNAC   (),
        .command_receiveCntSNAC(),
        .toPad_enaSNAC         (),
        .toPad_dataSNAC        (),
        .toPad_readySNAC       (1'b0),
        .toPIF_timeoutSNAC     (1'b0),
        .toPIF_enaSNAC         (1'b0),
        .toPIF_dataSNAC        (8'd0),

        .DISABLE_AI            (1'b0),
        .DISABLE_AI_IRQ        (1'b0),
        .sound_out_left        (sound_l),
        .sound_out_right       (sound_r),

        .SAVETYPE              (sys.save_type),
        .CONTROLLERPAK         (sys.controller_pak),
        .TRANSFERPAK           (sys.transfer_pak),

        .save                  (1'b0),
        .load                  (1'b0),
        .mounted               (1'b0),
        .changePending         (),
        .save_ongoing          (),
        .save_rd               (),
        .save_wr               (),
        .save_lba              (),
        .save_ack              (1'b0),
        .save_write            (1'b0),
        .save_addr             (8'd0),
        .save_dataIn           (16'd0),
        .save_dataOut          (),

        .video_hsync           (video_hsync),
        .video_vsync           (video_vsync),
        .video_hblank          (video_hblank),
        .video_vblank          (video_vblank),
        .video_ce              (video_ce),
        .video_interlace       (),
        .video_r               (video_r),
        .video_g               (video_g),
        .video_b               (video_b),

        .video_FB_en           (),
        .video_FB_base         (),
        .video_FB_sizeX        (),
        .video_FB_sizeY        ()
    );

    //
    // video: the core holds a pixel for several clocks and marks one of them with video_ce
    //
    always_ff @(posedge i_clk_vid) begin
        o_vid_rgb <= {video_r, video_g, video_b};
        o_vid_de  <= video_ce & ~video_hblank & ~video_vblank;
        o_vid_hs  <= ~video_hsync;
        o_vid_vs  <= ~video_vsync;
    end

    //
    // audio: 16 bit signed, sign extended by one bit to half scale
    //
    assign o_audio_l = {sound_l[15], sound_l, 7'd0};
    assign o_audio_r = {sound_r[15], sound_r, 7'd0};

endmodule
