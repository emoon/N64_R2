// N64 PR persona for the unified Replay 2 PR platform (slot ABI 0x52325002).
//
// Instantiated as module R2_Amiga_Block inside static R2_Amiga_Slot (u_amiga_slot|u_persona):
//   - LW registers at LW +0x1800..+0x18FF (REG_ID = 0x4E363401 "N64\x01")
//   - RDRAM (8 MiB, n64top ddr3_*) -> static 4-way striped HyperRAM (o_hram_*, i_clk_gpu 162.5 MHz)
//   - Cart ROM (64 MiB) + 9th-bits/saves (16 MiB) (n64top sdram_*) -> static HPS DDR4 (o_ddr_*, 0xE0000000)
//   - Video/audio on i_clk_n64_vid (48.684 MHz NTSC) -> static R2_vid_dma (set VID_CTRL[5]=1)
module R2_Amiga_Block
    import r2_n64_pkg::*;
(
    // DDR master (i_clk_host 100 MHz -> 128 MiB HPS DDR4 @ 0xE0000000)
    output logic         o_ddr_cmd_valid,
    input  logic         i_ddr_cmd_ready,
    output logic         o_ddr_cmd_we,
    output logic [26:5]  o_ddr_cmd_addr,
    output logic [1:0]   o_ddr_cmd_len,
    output logic [255:0] o_ddr_cmd_wdata,
    output logic [31:0]  o_ddr_cmd_wstrb,
    input  logic         i_ddr_rsp_valid,
    output logic         o_ddr_rsp_ready,
    input  logic [255:0] i_ddr_rsp_data,
    input  logic         i_ddr_rsp_error,
    input  logic         i_ddr_wrsp_valid,
    input  logic         i_ddr_wrsp_error,
    input  logic [2:0]   i_ddr_wrsp_lines,
    input  logic [255:0] i_ddr_debug,
    // HyperRAM master (i_clk_gpu 162.5 MHz -> 128 MiB 4-way striped HyperRAM)
    output logic         o_hram_cmd_valid,
    input  logic         i_hram_cmd_ready,
    output logic         o_hram_cmd_we,
    output logic [26:5]  o_hram_cmd_addr,
    output logic [1:0]   o_hram_cmd_len,
    output logic [255:0] o_hram_cmd_wdata,
    output logic [31:0]  o_hram_cmd_wstrb,
    input  logic         i_hram_rsp_valid,
    output logic         o_hram_rsp_ready,
    input  logic [255:0] i_hram_rsp_data,
    input  logic         i_hram_rsp_error,
    input  logic         i_hram_wrsp_valid,
    input  logic         i_hram_wrsp_error,
    input  logic [2:0]   i_hram_wrsp_lines,
    input  logic         i_hram_init_done,
    // Clocks / reset
    input  logic         i_clk_ram, i_clk_sys, i_clk_cpu, i_clk_gpu,
    input  logic         i_clk_n64_1x, i_clk_n64_93, i_clk_n64_2x, i_clk_n64_vid,
    input  logic [1:0]   i_n64_pll_locked,
    input  logic         i_pll_locked,
    input  logic         i_rst_n,
    input  logic         i_clk_host,
    input  logic         i_rst_host,
    // LW window (persona +0x000..+0x7FF -> LW +0x1800..+0x1FFF)
    input  logic [11:0]  i_addr,
    input  logic         i_we,
    input  logic [31:0]  i_wdata,
    input  logic         i_re,
    output logic [31:0]  o_rdata,
    output logic         o_rvalid,
    // Video / audio (i_clk_n64_vid = 48.684 MHz NTSC)
    output logic [23:0]  o_vid_rgb,
    output logic         o_vid_de, o_vid_hs, o_vid_vs, o_vid_oddline, o_vid_progressive,
    output logic [23:0]  o_audio_l, o_audio_r,
    output logic         o_audio_ena,
    output logic         o_locked,
    output logic [2:0]   o_leds,
    // SDRAM pad cells (unused, idle)
    input  logic         i_sdram_clk_fb,
    output logic         o_sdr_ras_l, o_sdr_cas_l, o_sdr_we_l, o_sdr_cs_l, o_sdr_cke,
    output logic [1:0]   o_sdr_ba,
    output logic [12:0]  o_sdr_addr,
    output logic [1:0]   o_sdr_dqm,
    output logic [15:0]  o_sdr_dq_d,
    output logic         o_sdr_dq_oe,
    input  logic [15:0]  i_sdr_dq_q_neg, i_sdr_dq_q_hi, i_sdr_dq_raw,
    output logic         o_sdr_rst
);
    // Unused SDRAM / status outputs: idle
    assign o_vid_oddline     = 1'b0;
    assign o_vid_progressive = 1'b1;
    assign o_audio_ena       = 1'b0;
    assign o_locked          = &i_n64_pll_locked;
    assign o_leds            = 3'b000;
    assign o_sdr_ras_l       = 1'b1;
    assign o_sdr_cas_l       = 1'b1;
    assign o_sdr_we_l        = 1'b1;
    assign o_sdr_cs_l        = 1'b1;
    assign o_sdr_cke         = 1'b0;
    assign o_sdr_ba          = 2'b00;
    assign o_sdr_addr        = 13'd0;
    assign o_sdr_dqm         = 2'b11;
    assign o_sdr_dq_d        = 16'd0;
    assign o_sdr_dq_oe       = 1'b0;
    assign o_sdr_rst         = 1'b1;
    assign o_rvalid          = i_re;

    // Synchronize HyperRAM init_done (i_clk_gpu) into i_clk_host for STATUS[10]
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] hram_init_h_s;
    always_ff @(posedge i_clk_host or posedge i_rst_host) begin
        if (i_rst_host) hram_init_h_s <= 2'b00;
        else            hram_init_h_s <= {hram_init_h_s[0], i_hram_init_done};
    end

    wire [2:0] pll_locked_bus  = {hram_init_h_s[1], i_n64_pll_locked[1], i_n64_pll_locked[0]};
    wire       rst_async       = i_rst_host | ~i_rst_n | ~(&i_n64_pll_locked);
    // Propagate static HyperRAM reset / re-init (~i_hram_init_done) to both domains of u_rdram
    // and to core_reset so an independent HyperRAM PLL unlock cannot leave S_RD_WAIT stalled.
    wire       rst_rdram_async = rst_async | ~i_hram_init_done;

    logic rst_host, rst_core, rst_mem;
    logic rst_rdram_core, rst_rdram_mem, rst_rdram_hram;
    n64_reset_sync u_rst_host       (.i_clk(i_clk_host),   .i_rst_async(rst_async),       .o_rst(rst_host));
    n64_reset_sync u_rst_core       (.i_clk(i_clk_n64_1x), .i_rst_async(rst_async),       .o_rst(rst_core));
    n64_reset_sync u_rst_mem        (.i_clk(i_clk_n64_2x), .i_rst_async(rst_async),       .o_rst(rst_mem));
    n64_reset_sync u_rst_rdram_core (.i_clk(i_clk_n64_1x), .i_rst_async(rst_rdram_async), .o_rst(rst_rdram_core));
    n64_reset_sync u_rst_rdram_mem  (.i_clk(i_clk_n64_2x), .i_rst_async(rst_rdram_async), .o_rst(rst_rdram_mem));
    n64_reset_sync u_rst_rdram_hram (.i_clk(i_clk_gpu),    .i_rst_async(rst_rdram_async), .o_rst(rst_rdram_hram));

    // Register window: 0x000..0x0FF -> r2_n64_regs
    wire         regs_sel = (i_addr[11:8] == 4'h0);
    logic [31:0] regs_rdata;
    assign o_rdata = regs_sel ? regs_rdata : 32'd0;

    ctrl_t       ctrl;
    sys_t        sys;
    pad_t        pad [4];
    pif_write_t  pif;
    logic [3:0]  rumble;
    logic        mem_quiet;
    logic [31:0] cpu_pc;
    logic [5:0]  ss_dbg;
    logic [31:0] ss_cnt_dbg;
    logic [15:0] mux_dbg, sdr_dbg;
    logic [15:0] ddr3_busy_cycles;
    logic [26:0] rom_size;
    logic [13:0] trace_ctl;
    logic [31:0] trace_q;
    logic [4:0]  rdram_dbg;
    logic        rdram_rsp_ovf;
    logic        rdram_rsp_err, hram_wrsp_err;
    logic        cart_ddr_err, ddr_wrsp_err;

    // Latch HyperRAM write-response errors (i_clk_gpu) and DDR write-response errors (i_clk_host)
    always_ff @(posedge i_clk_gpu) begin
        if (rst_rdram_hram)                          hram_wrsp_err <= 1'b0;
        else if (i_hram_wrsp_valid && i_hram_wrsp_error) hram_wrsp_err <= 1'b1;
    end
    always_ff @(posedge i_clk_host) begin
        if (rst_host)                                ddr_wrsp_err <= 1'b0;
        else if (i_ddr_wrsp_valid && i_ddr_wrsp_error) ddr_wrsp_err <= 1'b1;
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    logic [1:0] rdram_rsp_ovf_h_s, rdram_rsp_err_h_s, hram_wrsp_err_h_s;
    logic       rdram_rsp_ovf_sticky_h, rdram_rsp_err_sticky_h, hram_wrsp_err_sticky_h;
    always_ff @(posedge i_clk_host) begin
        if (rst_host) begin
            rdram_rsp_ovf_h_s      <= 2'b00;
            rdram_rsp_err_h_s      <= 2'b00;
            hram_wrsp_err_h_s      <= 2'b00;
            rdram_rsp_ovf_sticky_h <= 1'b0;
            rdram_rsp_err_sticky_h <= 1'b0;
            hram_wrsp_err_sticky_h <= 1'b0;
        end else begin
            rdram_rsp_ovf_h_s <= {rdram_rsp_ovf_h_s[0], rdram_rsp_ovf};
            rdram_rsp_err_h_s <= {rdram_rsp_err_h_s[0], rdram_rsp_err};
            hram_wrsp_err_h_s <= {hram_wrsp_err_h_s[0], hram_wrsp_err};
            // Latch in i_clk_host (cleared only on rst_host) so a HyperRAM re-init does not erase fault evidence
            if (rdram_rsp_ovf_h_s[1]) rdram_rsp_ovf_sticky_h <= 1'b1;
            if (rdram_rsp_err_h_s[1]) rdram_rsp_err_sticky_h <= 1'b1;
            if (hram_wrsp_err_h_s[1]) hram_wrsp_err_sticky_h <= 1'b1;
        end
    end

    // RDRAM port (DDR3Mux.vhd, i_clk_n64_2x)
    logic        ddr3_busy;
    logic [63:0] ddr3_dout;
    logic        ddr3_dout_ready;
    logic [7:0]  ddr3_burstcnt;
    logic [28:0] ddr3_addr;
    logic [63:0] ddr3_din;
    logic [7:0]  ddr3_be;
    logic        ddr3_we;
    logic        ddr3_rd;

    // Cartridge / 9th-bit / save port (SDRamMux.vhd, i_clk_n64_1x)
    logic        sdram_ena;
    logic        sdram_rnw;
    logic [26:0] sdram_addr;
    logic [3:0]  sdram_be;
    logic [31:0] sdram_wdata;
    logic        sdram_reqprocessed;
    logic        sdram_done;
    logic [31:0] sdram_rdata;

    always_ff @(posedge i_clk_n64_2x) begin
        if (rst_mem)        ddr3_busy_cycles <= 16'd0;
        else if (ddr3_busy) ddr3_busy_cycles <= ddr3_busy_cycles + 16'd1;
    end

    r2_n64_regs u_regs (
        .i_clk_host  (i_clk_host),
        .i_rst_host  (rst_host),
        .i_addr      (i_addr[7:0]),
        .i_we        (i_we & regs_sel),
        .i_wdata     (i_wdata),
        .o_rdata     (regs_rdata),
        .i_pll_locked(pll_locked_bus),
        .i_rumble    (rumble),
        .i_mem_quiet (mem_quiet),
        .i_dbg_pc    (cpu_pc),
        .i_dbg_ss    ({ddr3_busy_cycles, 4'd0, ddr3_dout_ready, ddr3_rd, ddr3_we, ddr3_busy, 2'd0, ss_dbg}),
        .i_dbg_trace (trace_q),
        // [28]=rdram_rsp_ovf, [27:24]=rdram_dbg[3:0] (matches n64_host dbg), [3:0]=sticky memory faults
        .i_dbg_mem   ({3'd0, rdram_rsp_ovf_sticky_h, rdram_dbg[3:0], 20'd0,
                       ddr_wrsp_err, cart_ddr_err, hram_wrsp_err_sticky_h, rdram_rsp_err_sticky_h}),
        .i_dbg_req   (ss_cnt_dbg),
        .i_dbg_mux   ({sdr_dbg, mux_dbg}),
        .i_clk       (i_clk_n64_1x),
        .i_rst       (rst_core),
        .o_ctrl      (ctrl),
        .o_sys       (sys),
        .o_pad       (pad),
        .o_pif       (pif),
        .o_rom_size  (rom_size),
        .o_trace_ctl (trace_ctl)
    );

    logic core_reset;
    always_ff @(posedge i_clk_n64_1x) core_reset <= rst_core | rst_rdram_core | ctrl.reset;

    n64_pc_trace u_trace (
        .i_clk  (i_clk_n64_93),
        .i_rst  (core_reset),
        .i_pc   (cpu_pc),
        .i_ctl  (trace_ctl),
        .o_entry(trace_q)
    );

    // RDRAM -> static 4-way striped HyperRAM
    n64_pr_rdram u_rdram (
        .i_clk_mem         (i_clk_n64_2x),
        .i_rst_mem         (rst_rdram_mem),
        .o_ddr3_busy       (ddr3_busy),
        .o_ddr3_dout       (ddr3_dout),
        .o_ddr3_dout_ready (ddr3_dout_ready),
        .i_ddr3_burstcnt   (ddr3_burstcnt),
        .i_ddr3_addr       (ddr3_addr[21:0]),
        .i_ddr3_din        (ddr3_din),
        .i_ddr3_be         (ddr3_be),
        .i_ddr3_we         (ddr3_we),
        .i_ddr3_rd         (ddr3_rd),
        .i_clk_hram        (i_clk_gpu),
        .i_rst_hram        (rst_rdram_hram),
        .o_hram_cmd_valid  (o_hram_cmd_valid),
        .i_hram_cmd_ready  (i_hram_cmd_ready),
        .o_hram_cmd_we     (o_hram_cmd_we),
        .o_hram_cmd_addr   (o_hram_cmd_addr),
        .o_hram_cmd_len    (o_hram_cmd_len),
        .o_hram_cmd_wdata  (o_hram_cmd_wdata),
        .o_hram_cmd_wstrb  (o_hram_cmd_wstrb),
        .i_hram_rsp_valid  (i_hram_rsp_valid),
        .o_hram_rsp_ready  (o_hram_rsp_ready),
        .i_hram_rsp_data   (i_hram_rsp_data),
        .i_hram_rsp_error  (i_hram_rsp_error),
        .o_rsp_overflow    (rdram_rsp_ovf),
        .o_rsp_error       (rdram_rsp_err),
        .o_dbg             (rdram_dbg)
    );

    // Cartridge + 9th-bits + saves -> static HPS DDR4 (0xE0000000..0xE7FFFFFF)
    n64_pr_cart u_cart (
        .i_clk_core          (i_clk_n64_1x),
        .i_rst_core          (rst_core),
        .i_sdram_ena         (sdram_ena),
        .i_sdram_rnw         (sdram_rnw),
        .i_sdram_addr        (sdram_addr),
        .i_sdram_be          (sdram_be),
        .i_sdram_wdata       (sdram_wdata),
        .o_sdram_reqprocessed(sdram_reqprocessed),
        .o_sdram_done        (sdram_done),
        .o_sdram_rdata       (sdram_rdata),
        .i_clk_host          (i_clk_host),
        .i_rst_host          (rst_host),
        .o_ddr_cmd_valid     (o_ddr_cmd_valid),
        .i_ddr_cmd_ready     (i_ddr_cmd_ready),
        .o_ddr_cmd_we        (o_ddr_cmd_we),
        .o_ddr_cmd_addr      (o_ddr_cmd_addr),
        .o_ddr_cmd_len       (o_ddr_cmd_len),
        .o_ddr_cmd_wdata     (o_ddr_cmd_wdata),
        .o_ddr_cmd_wstrb     (o_ddr_cmd_wstrb),
        .i_ddr_rsp_valid     (i_ddr_rsp_valid),
        .o_ddr_rsp_ready     (o_ddr_rsp_ready),
        .i_ddr_rsp_data      (i_ddr_rsp_data),
        .i_ddr_rsp_error     (i_ddr_rsp_error),
        .o_ddr_error         (cart_ddr_err)
    );

    logic        video_hsync, video_vsync, video_hblank, video_vblank, video_ce;
    logic [7:0]  video_r, video_g, video_b;
    logic [15:0] sound_l, sound_r;

    n64top u_n64 (
        .clk1x                 (i_clk_n64_1x),
        .clk93                 (i_clk_n64_93),
        .clk2x                 (i_clk_n64_2x),
        .clkvid                (i_clk_n64_vid),
        .reset                 (core_reset),
        .ddr3_reset            (rst_rdram_mem),
        .core_hard_reset       (rst_core | rst_rdram_core),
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
        .romcopy_size          (rom_size),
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

    // Video output on i_clk_n64_vid (48.684 MHz NTSC)
    always_ff @(posedge i_clk_n64_vid) begin
        o_vid_rgb <= {video_r, video_g, video_b};
        o_vid_de  <= video_ce & ~video_hblank & ~video_vblank;
        o_vid_hs  <= ~video_hsync;
        o_vid_vs  <= ~video_vsync;
    end

    // Audio output (16-bit signed -> 24-bit half-scale)
    assign o_audio_l = {sound_l[15], sound_l, 7'd0};
    assign o_audio_r = {sound_r[15], sound_r, 7'd0};

    wire unused = &{1'b0,
        i_ddr_wrsp_lines, i_ddr_debug,
        i_hram_wrsp_lines, rdram_dbg[4], sys.unused,
        i_clk_ram, i_clk_sys, i_clk_cpu, i_pll_locked, i_sdram_clk_fb,
        i_sdr_dq_q_neg, i_sdr_dq_q_hi, i_sdr_dq_raw, ddr3_addr[28:22]};
endmodule
