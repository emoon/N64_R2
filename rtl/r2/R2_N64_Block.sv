// The N64 core as the R2 platform sees it. The platform (replay_common, targets/R2/top/R2_top.sv) owns
// every pin and PLL and gives the block its clocks; the block returns video and audio and is driven
// by the HPS through the platform's register window (r2_n64_regs.sv, map in r2_n64_pkg.sv).
//
// Clocks: i_clk_1x 62.5 MHz, i_clk_93 93.75 MHz and i_clk_2x 125 MHz must come from one PLL with
// aligned edges (2 : 3 : 4). i_clk_vid is the video clock (48.68 MHz for NTSC) and has no relation
// to them, and neither has the host clock.
//
// Not connected yet: memory (r2_n64_mem_standin.sv until the HyperRAM controller exists), saves,
// 64DD, the real time clock (the core reads all zeroes, which is not a valid date), the field flag
// of interlaced video (every field leaves as a frame of its own), mouse, keyboard and SNAC. The
// debug switches of n64top are fixed at the values the MiSTer menu has after a reset.
module R2_N64_Block
    import r2_n64_pkg::*;
(
    input  logic        i_clk_1x,
    input  logic        i_clk_93,
    input  logic        i_clk_2x,
    input  logic        i_clk_vid,
    input  logic        i_pll_locked,   // all four clocks are stable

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
    output logic [23:0] o_audio_r
);

    //
    // resets: everything is held while the host is in reset or a PLL is not locked, so both sides
    // of the register file always reset together
    //
    wire rst_async = i_rst_host | ~i_pll_locked;

    logic [1:0] rst_host_sr;
    logic [1:0] rst_core_sr;
    wire        rst_host = rst_host_sr[1];
    wire        rst_core = rst_core_sr[1];

    always_ff @(posedge i_clk_host or posedge rst_async) begin
        if (rst_async) rst_host_sr <= 2'b11;
        else           rst_host_sr <= {rst_host_sr[0], 1'b0};
    end

    always_ff @(posedge i_clk_1x or posedge rst_async) begin
        if (rst_async) rst_core_sr <= 2'b11;
        else           rst_core_sr <= {rst_core_sr[0], 1'b0};
    end

    //
    // registers: the first 256 bytes of the window, the rest reads 0 and ignores writes
    //
    wire         regs_sel = i_addr[11:8] == 4'h0;
    logic [31:0] regs_rdata;
    assign o_rdata = regs_sel ? regs_rdata : 32'd0;

    ctrl_t      ctrl;
    sys_t       sys;
    pad_t       pad [4];
    pif_write_t pif;
    logic [3:0] rumble;

    r2_n64_regs u_regs (
        .i_clk_host  (i_clk_host),
        .i_rst_host  (rst_host),
        .i_addr      (i_addr[7:0]),
        .i_we        (i_we & regs_sel),
        .i_wdata     (i_wdata),
        .o_rdata     (regs_rdata),
        .i_pll_locked(i_pll_locked),
        .i_rumble    (rumble),
        .i_clk       (i_clk_1x),
        .i_rst       (rst_core),
        .o_ctrl      (ctrl),
        .o_sys       (sys),
        .o_pad       (pad),
        .o_pif       (pif)
    );

    logic core_reset;
    always_ff @(posedge i_clk_1x) core_reset <= rst_core | ctrl.reset;

    //
    // memory (stand-in)
    //
    logic        ddr3_busy;
    logic [63:0] ddr3_dout;
    logic        ddr3_dout_ready;
    logic [7:0]  ddr3_burstcnt;
    logic [28:0] ddr3_addr;
    logic [63:0] ddr3_din;
    logic [7:0]  ddr3_be;
    logic        ddr3_we;
    logic        ddr3_rd;

    logic        sdram_ena;
    logic        sdram_rnw;
    logic [26:0] sdram_addr;
    logic [3:0]  sdram_be;
    logic [31:0] sdram_wdata;
    logic        sdram_reqprocessed;
    logic        sdram_done;
    logic [31:0] sdram_rdata;

    r2_n64_mem_standin u_mem (
        .i_clk_mem           (i_clk_2x),
        .o_ddr3_busy         (ddr3_busy),
        .o_ddr3_dout         (ddr3_dout),
        .o_ddr3_dout_ready   (ddr3_dout_ready),
        .i_ddr3_burstcnt     (ddr3_burstcnt),
        .i_ddr3_addr         (ddr3_addr),
        .i_ddr3_din          (ddr3_din),
        .i_ddr3_be           (ddr3_be),
        .i_ddr3_we           (ddr3_we),
        .i_ddr3_rd           (ddr3_rd),
        .i_clk               (i_clk_1x),
        .i_sdram_ena         (sdram_ena),
        .i_sdram_rnw         (sdram_rnw),
        .i_sdram_addr        (sdram_addr),
        .i_sdram_be          (sdram_be),
        .i_sdram_wdata       (sdram_wdata),
        .o_sdram_reqprocessed(sdram_reqprocessed),
        .o_sdram_done        (sdram_done),
        .o_sdram_rdata       (sdram_rdata)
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

    n64top #(
        .use2Xclock(1'b1)
    ) u_n64 (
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
        .romcopy_size          (27'd0),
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
