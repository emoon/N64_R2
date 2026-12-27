-- Regression testbench for issue #60:
--   Model RDP No-Sync primitive pipeline hazard (SetEnvColor / SetFillColor without SyncPipe).
-- Mirrors tools/hwtest/src/hwtests/rsp_rdp.rs::test_rdp_nosync_env (64x4 RGBA32, white -> red).

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pRDP.all;
use work.rdp_tb_pkg.all;

entity tb_rdp_nosync_env is
end entity tb_rdp_nosync_env;

architecture sim of tb_rdp_nosync_env is
   constant CMD_BASE : natural := 16#00000#;
   constant FB_BASE  : natural := 16#10000#;
   constant W        : natural := 64;
   constant H        : natural := 4;
   constant N_PIXELS : natural := W * H;

   signal clk1x              : std_logic := '0';
   signal clk2x              : std_logic := '0';
   signal reset              : std_logic := '1';
   signal ss_reset           : std_logic := '1';

   signal command_error      : std_logic;
   signal errorCombine       : std_logic;
   signal error_combineAlpha : std_logic;
   signal error_texMode      : std_logic;
   signal error_drawMode     : std_logic;
   signal error_RDPMEMMUX    : std_logic;
   signal irq_out            : std_logic;

   signal bus_addr           : unsigned(19 downto 0) := (others => '0');
   signal bus_dataWrite      : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_read           : std_logic := '0';
   signal bus_write          : std_logic := '0';
   signal bus_done           : std_logic;

   signal rdram_request      : std_logic;
   signal rdram_address      : unsigned(27 downto 0);
   signal rdram_burstcount   : unsigned(9 downto 0);
   signal rdram_granted      : std_logic;
   signal rdram_done         : std_logic;
   signal ddr3_DOUT          : std_logic_vector(63 downto 0);
   signal ddr3_DOUT_READY    : std_logic;

   signal fifoout_Din        : std_logic_vector(91 downto 0);
   signal fifoout_Wr         : std_logic;
   signal fifoout_nearfull   : std_logic;
   signal fifoout_empty      : std_logic;

   signal fifooutZ_Din       : std_logic_vector(91 downto 0);
   signal fifooutZ_Wr        : std_logic;
   signal fifooutZ_nearfull  : std_logic;
   signal fifooutZ_empty     : std_logic;

   signal sdram_request      : std_logic;
   signal sdram_address      : unsigned(26 downto 0);
   signal sdram_burstcount   : unsigned(7 downto 0);
   signal sdram_granted      : std_logic;
   signal sdram_done         : std_logic;
   signal sdram_dataRead     : std_logic_vector(31 downto 0);
   signal sdram_valid        : std_logic;

   signal rdp9fifo_Din       : std_logic_vector(53 downto 0);
   signal rdp9fifo_Wr        : std_logic;
   signal rdp9fifo_nearfull  : std_logic;
   signal rdp9fifo_empty     : std_logic;

   signal rdp9fifoZ_Din      : std_logic_vector(49 downto 0);
   signal rdp9fifoZ_Wr       : std_logic;
   signal rdp9fifoZ_nearfull : std_logic;
   signal rdp9fifoZ_empty    : std_logic;

begin

   dut : entity work.RDP
      port map (
         clk1x               => clk1x,
         clk2x               => clk2x,
         ce                  => '1',
         reset               => reset,

         command_error       => command_error,
         errorCombine        => errorCombine,
         error_combineAlpha  => error_combineAlpha,
         error_texMode       => error_texMode,
         error_drawMode      => error_drawMode,
         error_RDPMEMMUX     => error_RDPMEMMUX,

         CICTYPE             => CIC_6102,

         DISABLEFILTER       => '0',
         DISABLEDITHER       => '0',
         DISABLELOD          => '0',
         write9              => '1',
         read9               => '1',
         wait9               => '1',
         writeZ              => '1',
         readZ               => '1',

         irq_out             => irq_out,

         bus_addr            => bus_addr,
         bus_dataWrite       => bus_dataWrite,
         bus_read            => bus_read,
         bus_write           => bus_write,
         bus_dataRead        => open,
         bus_done            => bus_done,

         rdram_request       => rdram_request,
         rdram_rnw           => open,
         rdram_address       => rdram_address,
         rdram_burstcount    => rdram_burstcount,
         rdram_writeMask     => open,
         rdram_dataWrite     => open,
         rdram_granted       => rdram_granted,
         rdram_done          => rdram_done,
         ddr3_DOUT           => ddr3_DOUT,
         ddr3_DOUT_READY     => ddr3_DOUT_READY,

         fifoout_Din         => fifoout_Din,
         fifoout_Wr          => fifoout_Wr,
         fifoout_nearfull    => fifoout_nearfull,
         fifoout_empty       => fifoout_empty,

         fifooutZ_Din        => fifooutZ_Din,
         fifooutZ_Wr         => fifooutZ_Wr,
         fifooutZ_nearfull   => fifooutZ_nearfull,
         fifooutZ_empty      => fifooutZ_empty,

         sdram_request       => sdram_request,
         sdram_rnw           => open,
         sdram_address       => sdram_address,
         sdram_burstcount    => sdram_burstcount,
         sdram_writeMask     => open,
         sdram_dataWrite     => open,
         sdram_granted       => sdram_granted,
         sdram_done          => sdram_done,
         sdram_dataRead      => sdram_dataRead,
         sdram_valid         => sdram_valid,

         rdp9fifo_Din        => rdp9fifo_Din,
         rdp9fifo_Wr         => rdp9fifo_Wr,
         rdp9fifo_nearfull   => rdp9fifo_nearfull,
         rdp9fifo_empty      => rdp9fifo_empty,

         rdp9fifoZ_Din       => rdp9fifoZ_Din,
         rdp9fifoZ_Wr        => rdp9fifoZ_Wr,
         rdp9fifoZ_nearfull  => rdp9fifoZ_nearfull,
         rdp9fifoZ_empty     => rdp9fifoZ_empty,

         RSP_RDP_reg_addr    => (others => '0'),
         RSP_RDP_reg_dataOut => (others => '0'),
         RSP_RDP_reg_read    => '0',
         RSP_RDP_reg_write   => '0',
         RSP_RDP_reg_dataIn  => open,

         RSP2RDP_rdaddr      => open,
         RSP2RDP_len         => open,
         RSP2RDP_req         => open,
         RSP2RDP_data        => (others => '0'),
         RSP2RDP_we          => '0',
         RSP2RDP_done        => '0',

         commandIsIdle       => open,

         SS_reset            => ss_reset,
         SS_DataWrite        => (others => '0'),
         SS_Adr              => (others => '0'),
         SS_wren             => '0',
         SS_rden             => '0',
         SS_DataRead         => open,
         SS_idle             => open
      );

   mem_resp : entity work.rdp_mem_responder
      port map (
         clk1x              => clk1x,
         clk2x              => clk2x,
         reset              => reset,

         rdram_request      => rdram_request,
         rdram_address      => rdram_address,
         rdram_burstcount   => rdram_burstcount,
         rdram_granted      => rdram_granted,
         rdram_done         => rdram_done,
         ddr3_DOUT          => ddr3_DOUT,
         ddr3_DOUT_READY    => ddr3_DOUT_READY,

         fifoout_Din        => fifoout_Din,
         fifoout_Wr         => fifoout_Wr,
         fifoout_nearfull   => fifoout_nearfull,
         fifoout_empty      => fifoout_empty,

         fifooutZ_Din       => fifooutZ_Din,
         fifooutZ_Wr        => fifooutZ_Wr,
         fifooutZ_nearfull  => fifooutZ_nearfull,
         fifooutZ_empty     => fifooutZ_empty,

         sdram_request      => sdram_request,
         sdram_address      => sdram_address,
         sdram_burstcount   => sdram_burstcount,
         sdram_granted      => sdram_granted,
         sdram_done         => sdram_done,
         sdram_dataRead     => sdram_dataRead,
         sdram_valid        => sdram_valid,

         rdp9fifo_Din       => rdp9fifo_Din,
         rdp9fifo_Wr        => rdp9fifo_Wr,
         rdp9fifo_nearfull  => rdp9fifo_nearfull,
         rdp9fifo_empty     => rdp9fifo_empty,

         rdp9fifoZ_Din      => rdp9fifoZ_Din,
         rdp9fifoZ_Wr       => rdp9fifoZ_Wr,
         rdp9fifoZ_nearfull => rdp9fifoZ_nearfull,
         rdp9fifoZ_empty    => rdp9fifoZ_empty
      );

   error_monitor : process (clk1x)
   begin
      if rising_edge(clk1x) then
         if reset = '0' then
            assert command_error = '0'      report "RDP command_error asserted"      severity error;
            assert errorCombine = '0'       report "RDP errorCombine asserted"       severity error;
            assert error_combineAlpha = '0' report "RDP error_combineAlpha asserted" severity error;
            assert error_texMode = '0'      report "RDP error_texMode asserted"      severity error;
            assert error_drawMode = '0'     report "RDP error_drawMode asserted"     severity error;
            assert error_RDPMEMMUX = '0'    report "RDP error_RDPMEMMUX asserted"    severity error;
         end if;
      end if;
   end process;

   stim : process
      procedure fill_fb(val : std_logic_vector(31 downto 0)) is
      begin
         for i in 0 to N_PIXELS - 1 loop
            rdp_mem_write_u32_be(FB_BASE + i * 4, val);
         end loop;
      end procedure;

      procedure run_case(
         label_str  : string;
         cycle_mode : std_logic_vector(23 downto 0);
         is_fill    : boolean;
         with_sync  : boolean;
         variable white_px   : out natural;
         variable red_px     : out natural;
         variable other_px   : out natural;
         variable leak_px    : out natural;
         variable neutral_px : out natural;
         variable first_red  : out integer;
         variable first_leak : out integer;
         variable last_white : out integer;
         variable p0         : out std_logic_vector(31 downto 0);
         variable pe         : out std_logic_vector(31 downto 0)
      ) is
         constant OM_NO_DITHER : std_logic_vector(23 downto 0) := x"0000C0";
         constant CC_ENV       : std_logic_vector(63 downto 0) := rdp_cmd_set_combine_1c(7, 7, 7, 5, 7, 7, 7, 5);
         variable om_hi        : std_logic_vector(23 downto 0);
         variable cmds         : rdp_cmd_array_t(0 to 9) := (others => rdp_cmd_nop);
         variable n            : natural := 0;
         variable px           : std_logic_vector(31 downto 0);
         variable rgb          : std_logic_vector(23 downto 0);
         variable v_p0, v_pe   : std_logic_vector(31 downto 0);
         variable w_cnt        : natural := 0;
         variable r_cnt        : natural := 0;
         variable o_cnt        : natural := 0;
         variable l_cnt        : natural := 0;
         variable n_cnt        : natural := 0;
         variable fr           : integer := N_PIXELS;
         variable fl           : integer := N_PIXELS;
         variable lw           : integer := -1;
      begin
         fill_fb(x"000000FF");
         om_hi := cycle_mode or OM_NO_DITHER;

         cmds(n) := rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, W - 1, FB_BASE);
         n := n + 1;
         cmds(n) := rdp_cmd_set_scissor(0, 0, W * 4, H * 4);
         n := n + 1;
         cmds(n) := rdp_cmd_set_other_modes(om_hi, x"00000000");
         n := n + 1;

         if is_fill then
            cmds(n) := rdp_cmd_set_fill_color(x"FFFFFFFF");
            n := n + 1;
            cmds(n) := rdp_cmd_fill_rect(0, 0, (W - 1) * 4, (H - 1) * 4);
            n := n + 1;
            if with_sync then
               cmds(n) := rdp_cmd_sync_pipe;
               n := n + 1;
            end if;
            cmds(n) := rdp_cmd_set_fill_color(x"FF0000FF");
            n := n + 1;
         else
            cmds(n) := CC_ENV;
            n := n + 1;
            cmds(n) := rdp_cmd_set_env_color(x"FFFFFFFF");
            n := n + 1;
            cmds(n) := rdp_cmd_fill_rect(0, 0, W * 4, H * 4);
            n := n + 1;
            if with_sync then
               cmds(n) := rdp_cmd_sync_pipe;
               n := n + 1;
            end if;
            cmds(n) := rdp_cmd_set_env_color(x"FF0000FF");
            n := n + 1;
         end if;

         cmds(n) := rdp_cmd_sync_full;
         n := n + 1;

         rdp_run_cmds(
            clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write,
            bus_done, irq_out, CMD_BASE, cmds(0 to n - 1), label_str, 20000
         );

         v_p0 := rdp_mem_read_u32_be(FB_BASE);
         v_pe := rdp_mem_read_u32_be(FB_BASE + (N_PIXELS - 1) * 4);
         p0   := v_p0;
         pe   := v_pe;
         for i in 0 to N_PIXELS - 1 loop
            px  := rdp_mem_read_u32_be(FB_BASE + i * 4);
            rgb := px(31 downto 8);
            if rgb = x"FFFFFF" then
               w_cnt := w_cnt + 1;
               lw := i;
            elsif rgb = x"FF0000" then
               r_cnt := r_cnt + 1;
               if i < fr then
                  fr := i;
               end if;
            else
               o_cnt := o_cnt + 1;
            end if;
            if unsigned(px(31 downto 24)) > unsigned(px(23 downto 16)) and
               unsigned(px(31 downto 24)) > unsigned(px(15 downto 8)) then
               l_cnt := l_cnt + 1;
               if i < fl then
                  fl := i;
               end if;
            elsif px(31 downto 24) = px(23 downto 16) and
                  px(23 downto 16) = px(15 downto 8) and
                  unsigned(px(31 downto 24)) > 0 then
               n_cnt := n_cnt + 1;
            end if;
         end loop;

         white_px   := w_cnt;
         red_px     := r_cnt;
         other_px   := o_cnt;
         leak_px    := l_cnt;
         neutral_px := n_cnt;
         first_red  := fr;
         first_leak := fl;
         last_white := lw;

         report label_str & ": w=" & integer'image(w_cnt) &
                " r=" & integer'image(r_cnt) &
                " o=" & integer'image(o_cnt) &
                " leak=" & integer'image(l_cnt) &
                " fl=" & integer'image(fl) &
                " neut=" & integer'image(n_cnt) &
                " fr=" & integer'image(fr) &
                " lw=" & integer'image(lw) &
                " p0=0x" & to_hstring(v_p0) &
                " pe=0x" & to_hstring(v_pe);
      end procedure;

      procedure test_fill_1row_raw is
         constant OM_NO_DITHER : std_logic_vector(23 downto 0) := x"0000C0";
         variable cmds         : rdp_cmd_array_t(0 to 6) := (
            rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, W - 1, FB_BASE),
            rdp_cmd_set_scissor(0, 0, W * 4, 4),
            rdp_cmd_set_other_modes(CYCLE_FILL or OM_NO_DITHER, x"00000000"),
            rdp_cmd_set_fill_color(x"FFFFFFFF"),
            rdp_cmd_fill_rect(0, 0, (W - 1) * 4, 0),
            rdp_cmd_set_fill_color(x"FF0000FF"),
            rdp_cmd_sync_full
         );
         variable px    : std_logic_vector(31 downto 0);
         variable r_cnt : natural := 0;
      begin
         fill_fb(x"000000FF");
         rdp_run_cmds(
            clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write,
            bus_done, irq_out, CMD_BASE, cmds, "RDP_NOSYNC_FILL_1ROW_RAW", 20000
         );
         for i in 0 to W - 1 loop
            px := rdp_mem_read_u32_be(FB_BASE + i * 4);
            if px = x"FF0000FF" then
               r_cnt := r_cnt + 1;
            end if;
         end loop;
         assert r_cnt = W
            report "RDP_NOSYNC_FILL_1ROW_RAW: expected all " & integer'image(W) &
                   " pixels red (0xFF0000FF), got r=" & integer'image(r_cnt) &
                   " p0=0x" & to_hstring(rdp_mem_read_u32_be(FB_BASE))
            severity error;
      end procedure;

      procedure test_reset_mid_prim_syncfull(
         label_str     : string;
         use_16bpp_z   : boolean;
         single_cycle  : boolean
      ) is
         constant ZB_BASE      : natural := 16#20000#;
         constant OM_NO_DITHER : std_logic_vector(23 downto 0) := x"0000C0";
         constant OM_Z_UPDATE  : std_logic_vector(31 downto 0) := x"00000024"; -- zSourceSel=prim, zUpdate=1
         constant CC_ENV       : std_logic_vector(63 downto 0) := rdp_cmd_set_combine_1c(7, 7, 7, 5, 7, 7, 7, 5);
         variable prim_cmds    : rdp_cmd_array_t(0 to 8) := (others => rdp_cmd_nop);
         variable n            : natural := 0;
         variable sync_only    : rdp_cmd_array_t(0 to 0) := (0 => rdp_cmd_sync_full);
         variable saw_wr       : boolean := false;
      begin
         if use_16bpp_z then
            prim_cmds(n) := rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, W - 1, FB_BASE); n := n + 1;
            prim_cmds(n) := rdp_cmd_set_z_image(ZB_BASE); n := n + 1;
            prim_cmds(n) := x"EE00000012340000"; n := n + 1; -- SetPrimDepth(z=0x1234, dz=0)
            prim_cmds(n) := rdp_cmd_set_scissor(0, 0, W * 4, H * 4); n := n + 1;
            prim_cmds(n) := rdp_cmd_set_other_modes(CYCLE_1 or OM_NO_DITHER, OM_Z_UPDATE); n := n + 1;
         else
            prim_cmds(n) := rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, W - 1, FB_BASE); n := n + 1;
            prim_cmds(n) := rdp_cmd_set_scissor(0, 0, W * 4, H * 4); n := n + 1;
            prim_cmds(n) := rdp_cmd_set_other_modes(CYCLE_1 or OM_NO_DITHER, x"00000000"); n := n + 1;
         end if;
         prim_cmds(n) := CC_ENV; n := n + 1;
         prim_cmds(n) := rdp_cmd_set_env_color(x"FFFFFFFF"); n := n + 1;
         prim_cmds(n) := rdp_cmd_fill_rect(0, 0, W * 4, H * 4); n := n + 1;
         prim_cmds(n) := rdp_cmd_sync_full; n := n + 1;

         for i in 0 to n - 1 loop
            rdp_mem_write_u64_be(CMD_BASE + i * 8, prim_cmds(i));
         end loop;
         rdp_submit_cmds(
            clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write,
            bus_done, CMD_BASE, n
         );
         for cyc in 0 to 2000 loop
            rdp_tick(clk1x, clk2x, 1);
            if fifoout_Wr = '1' then
               saw_wr := true;
               exit;
            end if;
         end loop;
         assert saw_wr report label_str & ": expected fifoout_Wr pulse during 1C draw" severity error;

         -- Assert RDP reset (mirrors Replay 2 core reset via reset_intern -> reset_out_1x)
         -- while pixel*filled / pipeline write strobes are active mid-primitive.
         if single_cycle then
            reset <= '1';
            rdp_tick(clk1x, clk2x, 1);
            reset <= '0';
            rdp_tick(clk1x, clk2x, 1);
         else
            rdp_reset(clk1x, clk2x, reset, ss_reset);
         end if;

         -- Issue a primitive-free SyncFull-only list (mirrors libdragon rspq_init)
         rdp_run_cmds(
            clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write,
            bus_done, irq_out, CMD_BASE, sync_only, label_str, 2000
         );
      end procedure;

      variable w_px, r_px, o_px, l_px, n_px : natural;
      variable fr, fl, lw                   : integer;
      variable p0, pe                       : std_logic_vector(31 downto 0);
   begin
      rdp_mem_clear;
      rdp_reset(clk1x, clk2x, reset, ss_reset);

      -- 1-cycle mode: short trailing leak without SyncPipe (PAL N64: lw=230); zero leaks with SyncPipe.
      run_case("RDP_NOSYNC_1C_RAW", CYCLE_1, false, false, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert l_px > 0 and fl > 230 and n_px > 0
         report "RDP_NOSYNC_1C_RAW: expected trailing red leak (fl>230) and neutral pixels"
         severity error;
      assert p0(23 downto 16) = p0(31 downto 24) and p0(15 downto 8) = p0(31 downto 24) and
             unsigned(pe(31 downto 24)) > unsigned(pe(23 downto 16)) and
             unsigned(pe(31 downto 24)) > unsigned(pe(15 downto 8))
         report "RDP_NOSYNC_1C_RAW: expected neutral leading pixel p0 and red-leaked tail pe"
         severity error;

      run_case("RDP_NOSYNC_1C_SYNC", CYCLE_1, false, true, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert l_px = 0 and n_px > 0
         report "RDP_NOSYNC_1C_SYNC: expected zero red-leaked pixels and rendered neutral region"
         severity error;

      -- 2-cycle mode: short trailing leak without SyncPipe (PAL N64: lw=243); zero leaks with SyncPipe.
      run_case("RDP_NOSYNC_2C_RAW", CYCLE_2, false, false, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert l_px > 0 and fl > 243 and n_px > 0
         report "RDP_NOSYNC_2C_RAW: expected trailing red leak (fl>243) and neutral pixels"
         severity error;
      assert p0(23 downto 16) = p0(31 downto 24) and p0(15 downto 8) = p0(31 downto 24) and
             unsigned(pe(31 downto 24)) > unsigned(pe(23 downto 16)) and
             unsigned(pe(31 downto 24)) > unsigned(pe(15 downto 8))
         report "RDP_NOSYNC_2C_RAW: expected neutral leading pixel p0 and red-leaked tail pe"
         severity error;

      run_case("RDP_NOSYNC_2C_SYNC", CYCLE_2, false, true, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert l_px = 0 and n_px > 0
         report "RDP_NOSYNC_2C_SYNC: expected zero red-leaked pixels and rendered neutral region"
         severity error;

      -- Fill mode: matches real PAL N64 hwtest (rows 0-2 white, row 3 red) and clean with SyncPipe.
      run_case("RDP_NOSYNC_FILL_RAW", CYCLE_FILL, true, false, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert w_px = 192 and r_px = 64 and o_px = 0 and fr = 192 and lw = 191
         report "RDP_NOSYNC_FILL_RAW: expected exact 192 white / 64 red split (fr=192, lw=191)"
         severity error;
      assert p0 = x"FFFFFFFF" and pe = x"FF0000FF"
         report "RDP_NOSYNC_FILL_RAW: expected p0=0xFFFFFFFF and pe=0xFF0000FF"
         severity error;

      run_case("RDP_NOSYNC_FILL_SYNC", CYCLE_FILL, true, true, w_px, r_px, o_px, l_px, n_px, fr, fl, lw, p0, pe);
      assert w_px = N_PIXELS and r_px = 0 and o_px = 0 and fr = N_PIXELS and lw = N_PIXELS - 1
         report "RDP_NOSYNC_FILL_SYNC: expected all 256 pixels white (0xFFFFFFFF)"
         severity error;
      assert p0 = x"FFFFFFFF" and pe = x"FFFFFFFF"
         report "RDP_NOSYNC_FILL_SYNC: expected p0=pe=0xFFFFFFFF"
         severity error;

      -- 1-row fill mode: registered raster_last_row must open before the first fill write.
      test_fill_1row_raw;

      -- Core reset (reset_intern -> reset_out_1x) mid-primitive must clear pixel*filled
      -- and pipeline write strobes (including 1-cycle reset and 16bpp+Z) so a subsequent
      -- primitive-free SyncFull (as in libdragon rspq_init / Flipper) completes.
      test_reset_mid_prim_syncfull("RDP_RESET_MID_PRIM_SYNCFULL_32", false, false);
      test_reset_mid_prim_syncfull("RDP_RESET_MID_PRIM_SYNCFULL_1CYC", false, true);
      test_reset_mid_prim_syncfull("RDP_RESET_MID_PRIM_SYNCFULL_16Z", true, true);

      report "tb_rdp_nosync_env: ALL TESTS PASSED";
      wait;
   end process;

end architecture sim;
