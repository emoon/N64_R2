-- Regression testbench for top-level RDP rendering fixes:
--   1. 8-bit Copy Mode (#20 / 034df45):
--      - Exact PAL N64 RDP_COPY_MODE_8B oracle (8x8 I8 -> 8-bit FB), no error_drawMode,
--        and 9th-bit RDRAM preservation (gated on SIZE_16BIT).
--      - Unaligned start (x0 = 5) and 5-pixel partial span across an 8-byte boundary.
--      - 8-bit Copy Mode alpha-compare threshold masking against the low dword.
--      - 4-bit CI Copy Mode texel byte packing (copy_texel_byte SIZE_4BIT path).
--      - 16-bit Copy Mode non-regression.
--   2. Undefined Shade on non-shaded triangles (#21 / 5bd06ac):
--      - Non-shaded 0x08 triangle reading SHADE RGB in 1-cycle combiner: verifies w0 header
--        loading into shade_* registers and RDP_RGBACorrection 9-bit wrap/clamp.
--      - Non-shaded 0x08 triangle reading SHADE_ALPHA via combiner mux 11: verifies
--        shade_Color_A / DaDx / DaDe loading from w0(15:0).
--   3. Fill-Mode triangle edge and span quirk (#22 / d84bc65):
--      - Right-major (lft=0) 32-bit Fill-Mode triangle: verifies partial byte-enable masks
--        (0xF8/0x80 start, 0x01/0x1F end) across even and odd scanline edges.
--      - Scissor-clipped right-major 32-bit Fill-Mode triangle (unscissored overflow v_ov=4):
--        verifies multi-scanline 4-slot mask FIFO deferral, mid-span cutout, and POLYFINISH
--        EMIT_FLUSH drain.
--      - Left-major (lft=1) 32-bit and right-major (lft=0) 16-bit Fill-Mode triangles:
--        verifies clean FILLLINE non-regression.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pRDP.all;
use work.rdp_tb_pkg.all;

entity tb_rdp_render is
end entity tb_rdp_render;

architecture sim of tb_rdp_render is
   constant CMD_BASE : natural := 16#00000#;
   constant FB_BASE  : natural := 16#10000#;
   constant TEX_BASE : natural := 16#20000#;

   constant BG32     : std_logic_vector(31 downto 0) := x"AABBCCDD";
   constant FILL32   : std_logic_vector(31 downto 0) := x"12345678";
   constant BG16     : std_logic_vector(15 downto 0) := x"BEEF";
   constant FILL16   : std_logic_vector(15 downto 0) := x"5A3C";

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

   -- Build a 4-word non-shaded triangle command (opcode 0x08).
   -- Y coordinates are S11.2 (q2); X and dX/dY are S15.16 (q16).
   function rdp_cmd_tri_nonshaded(
      lft       : std_logic;
      yl_q2     : integer;
      ym_q2     : integer;
      yh_q2     : integer;
      xl_q16    : integer;
      dxldy_q16 : integer;
      xh_q16    : integer;
      dxhdy_q16 : integer;
      xm_q16    : integer;
      dxmdy_q16 : integer;
      level     : natural := 0;
      tile      : natural := 0
   ) return rdp_cmd_array_t is
      variable res : rdp_cmd_array_t(0 to 3) := (others => (others => '0'));
   begin
      res(0)(61 downto 56) := std_logic_vector(to_unsigned(16#08#, 6));
      res(0)(55)           := lft;
      res(0)(53 downto 51) := std_logic_vector(to_unsigned(level, 3));
      res(0)(50 downto 48) := std_logic_vector(to_unsigned(tile, 3));
      res(0)(45 downto 32) := std_logic_vector(to_signed(yl_q2, 14));
      res(0)(29 downto 16) := std_logic_vector(to_signed(ym_q2, 14));
      res(0)(13 downto  0) := std_logic_vector(to_signed(yh_q2, 14));

      res(1)(63 downto 32) := std_logic_vector(to_signed(xl_q16, 32));
      res(1)(31 downto  0) := std_logic_vector(to_signed(dxldy_q16, 32));

      res(2)(63 downto 32) := std_logic_vector(to_signed(xh_q16, 32));
      res(2)(31 downto  0) := std_logic_vector(to_signed(dxhdy_q16, 32));

      res(3)(63 downto 32) := std_logic_vector(to_signed(xm_q16, 32));
      res(3)(31 downto  0) := std_logic_vector(to_signed(dxmdy_q16, 32));
      return res;
   end function;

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

   -- Fail immediately if any internal RDP error flag asserts after reset
   -- (notably error_drawMode, which asserted on 8-bit Copy Mode prior to #20).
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
      procedure run_list(cmds : rdp_cmd_array_t; label_str : string; max_cycles : positive := 20000) is
      begin
         rdp_run_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                      irq_out, CMD_BASE, cmds, label_str, max_cycles);
      end procedure;

      procedure fill_fb_u8(byte_count : natural; val : std_logic_vector(7 downto 0)) is
      begin
         for i in 0 to byte_count - 1 loop
            rdp_mem_write_u8(FB_BASE + i, val);
         end loop;
      end procedure;

      procedure fill_fb_u16(px_count : natural; val : std_logic_vector(15 downto 0)) is
      begin
         for i in 0 to px_count - 1 loop
            rdp_mem_write_u16_be(FB_BASE + i * 2, val);
         end loop;
      end procedure;

      procedure fill_fb_u32(px_count : natural; val : std_logic_vector(31 downto 0)) is
      begin
         for i in 0 to px_count - 1 loop
            rdp_mem_write_u32_be(FB_BASE + i * 4, val);
         end loop;
      end procedure;

      procedure check_u32(addr : natural; expected : std_logic_vector(31 downto 0); msg : string) is
         variable got : std_logic_vector(31 downto 0);
      begin
         got := rdp_mem_read_u32_be(addr);
         assert got = expected
            report msg & ": expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      procedure check_rgb24(addr : natural; expected : std_logic_vector(23 downto 0); msg : string) is
         variable got : std_logic_vector(31 downto 0);
      begin
         got := rdp_mem_read_u32_be(addr);
         assert got(31 downto 8) = expected
            report msg & ": expected RGB 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      procedure check_u16(addr : natural; expected : std_logic_vector(15 downto 0); msg : string) is
         variable got : std_logic_vector(15 downto 0);
      begin
         got := rdp_mem_read_u16_be(addr);
         assert got = expected
            report msg & ": expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      -- 8-bit Copy Mode (#20): exact RDP_COPY_MODE_8B oracle list (8x8 I8 -> 16px-wide I8 FB)
      constant CMDS_COPY_8B_ORACLE : rdp_cmd_array_t(0 to 10) := (
         0      => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 16 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000000"),
         3      => rdp_cmd_set_texture_image(FORMAT_I, SIZE_8BIT, 8 - 1, TEX_BASE),
         4      => rdp_cmd_set_tile(FORMAT_I, SIZE_8BIT, 1, 0, 0),
         5      => rdp_cmd_sync_load,
         6      => rdp_cmd_load_tile(0, 0, 0, 7 * 4, 7 * 4),
         7      => rdp_cmd_sync_pipe,
         8 to 9 => rdp_cmd_tex_rect(0, 0, 7 * 4, 7 * 4, 0, 0, 0, 4 * 1024, 1 * 1024),
         10     => rdp_cmd_sync_full
      );

      -- 8-bit Copy Mode (#20): unaligned start x0=5, 5px span (bytes 5..9 across qword boundary)
      constant CMDS_COPY_8B_UNALIGNED : rdp_cmd_array_t(0 to 5) := (
         0      => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 16 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000000"),
         3 to 4 => rdp_cmd_tex_rect(5 * 4, 0, 9 * 4, 1 * 4, 0, 0, 0, 4 * 1024, 1 * 1024),
         5      => rdp_cmd_sync_full
      );

      -- 8-bit Copy Mode (#20): alpha-compare (alphaCompare=1, ditherAlpha=0, blend_A=0x13)
      constant CMDS_COPY_8B_ALPHA : rdp_cmd_array_t(0 to 6) := (
         0      => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 16 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000001"), -- alphaCompare=1
         3      => rdp_cmd_set_blend_color(x"00000013"),           -- blend_A = 0x13
         4 to 5 => rdp_cmd_tex_rect(0, 0, 7 * 4, 0, 0, 0, 0, 4 * 1024, 1 * 1024),
         6      => rdp_cmd_sync_full
      );

      -- 8-bit Copy Mode (#20): ditherAlpha=1 LFSR threshold overrides blend_A=0xFF on 0x80 texels
      constant CMDS_COPY_8B_ALPHA_DITHER : rdp_cmd_array_t(0 to 11) := (
         0      => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 16 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000003"), -- alphaCompare=1, ditherAlpha=1
         3      => rdp_cmd_set_blend_color(x"000000FF"),           -- blend_A=0xFF (would mask all 0x80 if ditherAlpha ignored)
         4      => rdp_cmd_set_texture_image(FORMAT_I, SIZE_8BIT, 8 - 1, TEX_BASE),
         5      => rdp_cmd_set_tile(FORMAT_I, SIZE_8BIT, 1, 0, 0),
         6      => rdp_cmd_sync_load,
         7      => rdp_cmd_load_tile(0, 0, 0, 7 * 4, 7 * 4),
         8      => rdp_cmd_sync_pipe,
         9 to 10 => rdp_cmd_tex_rect(0, 0, 7 * 4, 7 * 4, 0, 0, 0, 4 * 1024, 1 * 1024),
         11     => rdp_cmd_sync_full
      );

      -- 8-bit Copy Mode (#20): 4-bit CI texture with palette=5 (tests copy_texel_byte SIZE_4BIT)
      constant CMDS_COPY_8B_CI4 : rdp_cmd_array_t(0 to 10) := (
         0      => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 16 * 4, 4 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000000"),
         3      => rdp_cmd_set_texture_image(FORMAT_CI, SIZE_8BIT, 8 - 1, TEX_BASE),
         4      => rdp_cmd_set_tile(FORMAT_CI, SIZE_4BIT, 1, 0, 0, palette => 5),
         5      => rdp_cmd_sync_load,
         6      => rdp_cmd_load_tile(0, 0, 0, 7 * 4, 0),
         7      => rdp_cmd_sync_pipe,
         8 to 9 => rdp_cmd_tex_rect(0, 0, 3 * 4, 0, 0, 0, 0, 4 * 1024, 1 * 1024),
         10     => rdp_cmd_sync_full
      );

      -- 16-bit Copy Mode non-regression (4x2 RGBA5551)
      constant CMDS_COPY_16B : rdp_cmd_array_t(0 to 10) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 8 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 8 * 4, 4 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000000"),
         3      => rdp_cmd_set_texture_image(FORMAT_RGBA, SIZE_16BIT, 4 - 1, TEX_BASE),
         4      => rdp_cmd_set_tile(FORMAT_RGBA, SIZE_16BIT, 1, 0, 0),
         5      => rdp_cmd_sync_load,
         6      => rdp_cmd_load_tile(0, 0, 0, 3 * 4, 1 * 4),
         7      => rdp_cmd_sync_pipe,
         8 to 9 => rdp_cmd_tex_rect(0, 0, 3 * 4, 1 * 4, 0, 0, 0, 4 * 1024, 1 * 1024),
         10     => rdp_cmd_sync_full
      );

      -- Undefined Shade (#21): non-shaded 0x08 lft=1 triangle (w0 = 0x0880_0030_0020_0010)
      -- Rows y=4..11, x=2..9; shared by the RGB and SHADE_ALPHA subtests.
      constant TRI_UNDEF_SHADE : rdp_cmd_array_t(0 to 3) := rdp_cmd_tri_nonshaded(
         lft => '1', yl_q2 => 12 * 4, ym_q2 => 8 * 4, yh_q2 => 4 * 4,
         xl_q16 => 10 * 65536, dxldy_q16 => 0,
         xh_q16 =>  2 * 65536, dxhdy_q16 => 0,
         xm_q16 => 10 * 65536, dxmdy_q16 => 0
      );

      -- RGB = SHADE (d=4), A = 1, rgbDitherSel = off (0xC0).
      -- Switch OtherModes out of CYCLE_COPY before setting SIZE_32BIT so LINEIDLE never sees
      -- a transient (CYCLE_COPY, SIZE_32BIT) combination.
      constant CMDS_UNDEF_SHADE_RGB : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_other_modes(CYCLE_1 or x"0000C0", x"00000000"),
         1      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 32 - 1, FB_BASE),
         2      => rdp_cmd_set_scissor(0, 0, 32 * 4, 16 * 4),
         3      => rdp_cmd_set_combine_1c(15, 15, 31, 4, 7, 7, 7, 6), -- RGB=SHADE, A=1
         4 to 7 => TRI_UNDEF_SHADE,
         8      => rdp_cmd_sync_full
      );

      -- Undefined Shade (#21): same non-shaded 0x08 triangle, RGB = (1 - 0) * SHADE_ALPHA + 0
      constant CMDS_UNDEF_SHADE_ALPHA : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_other_modes(CYCLE_1 or x"0000C0", x"00000000"),
         1      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 32 - 1, FB_BASE),
         2      => rdp_cmd_set_scissor(0, 0, 32 * 4, 16 * 4),
         3      => rdp_cmd_set_combine_1c(6, 15, 11, 7, 7, 7, 7, 6), -- RGB=SHADE_ALPHA, A=1
         4 to 7 => TRI_UNDEF_SHADE,
         8      => rdp_cmd_sync_full
      );

      -- Fill-Mode Tri (#22): right-major (lft=0) 32-bit in-bounds triangle across 2 rows:
      --   y=0: xStart=2 (even, end 0x01), xEnd=20 (even, start 0xF8)
      --   y=1: xStart=3 (odd,  end 0x1F), xEnd=21 (odd,  start 0x80)
      constant CMDS_FILL_TRI_LFT0_MASKS : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 64 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 64 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3      => rdp_cmd_set_fill_color(FILL32),
         4 to 7 => rdp_cmd_tri_nonshaded(
                      lft => '0', yl_q2 => 2 * 4, ym_q2 => 1 * 4, yh_q2 => 0,
                      xl_q16 =>  3 * 65536, dxldy_q16 => 1 * 65536,
                      xh_q16 => 20 * 65536, dxhdy_q16 => 1 * 65536,
                      xm_q16 =>  2 * 65536, dxmdy_q16 => 1 * 65536
                   ),
         8      => rdp_cmd_sync_full
      );

      -- Fill-Mode Tri (#22): scissor-clipped right-major (lft=0) 32-bit triangle:
      --   Scissor right = 18, unscrx = 22 -> v_ov = 4 on both rows y=0..1.
      --   Exercises multi-scanline mask FIFO carryover, mid-span cutout, and EMIT_FLUSH.
      constant CMDS_FILL_TRI_LFT0_OVF : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 64 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 18 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3      => rdp_cmd_set_fill_color(FILL32),
         4 to 7 => rdp_cmd_tri_nonshaded(
                      lft => '0', yl_q2 => 2 * 4, ym_q2 => 1 * 4, yh_q2 => 0,
                      xl_q16 =>  2 * 65536, dxldy_q16 => 0,
                      xh_q16 => 22 * 65536, dxhdy_q16 => 0,
                      xm_q16 =>  2 * 65536, dxmdy_q16 => 0
                   ),
         8      => rdp_cmd_sync_full
      );

      -- Fill-Mode Tri (#22) non-regression: left-major (lft=1) 32-bit triangle uses clean FILLLINE
      constant CMDS_FILL_TRI_LFT1_32B : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 64 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 64 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3      => rdp_cmd_set_fill_color(FILL32),
         4 to 7 => rdp_cmd_tri_nonshaded(
                      lft => '1', yl_q2 => 2 * 4, ym_q2 => 1 * 4, yh_q2 => 0,
                      xl_q16 => 10 * 65536, dxldy_q16 => 0,
                      xh_q16 =>  2 * 65536, dxhdy_q16 => 0,
                      xm_q16 => 10 * 65536, dxmdy_q16 => 0
                   ),
         8      => rdp_cmd_sync_full
      );

      -- Fill-Mode Tri (#22) non-regression: right-major (lft=0) 16-bit triangle uses clean FILLLINE
      constant CMDS_FILL_TRI_LFT0_16B : rdp_cmd_array_t(0 to 8) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 32 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 32 * 4, 8 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3      => rdp_cmd_set_fill_color(FILL16 & FILL16),
         4 to 7 => rdp_cmd_tri_nonshaded(
                      lft => '0', yl_q2 => 2 * 4, ym_q2 => 1 * 4, yh_q2 => 0,
                      xl_q16 =>  2 * 65536, dxldy_q16 => 0,
                      xh_q16 => 10 * 65536, dxhdy_q16 => 0,
                      xm_q16 =>  2 * 65536, dxmdy_q16 => 0
                   ),
         8      => rdp_cmd_sync_full
      );

      type rgb24_array_t is array (0 to 8) of std_logic_vector(23 downto 0);
      -- Expected RGB sequence for w0 = 0x0880_0030_0020_0010 (DrDe=DrDx, DgDe=DgDx, DbDe=DbDx):
      --   row y=4 uses indices 0..7, row y=5 advances by 1 step and uses indices 1..8.
      --   R: (n+1)*0x0880 wrapped to 9 bits -> 80, FF, 00, 00, 80, FF, 00, 00, 80
      --   G: (n+1)*0x0030 wrapped to 9 bits -> 30, 60, 90, C0, F0, FF, FF, 00, 00
      --   B: (n+1)*0x0020 wrapped to 9 bits -> 20, 40, 60, 80, A0, C0, E0, FF, FF
      constant EXP_SHADE_SEQ : rgb24_array_t := (
         0 => x"803020",
         1 => x"FF6040",
         2 => x"009060",
         3 => x"00C080",
         4 => x"80F0A0",
         5 => x"FFFFC0",
         6 => x"00FFE0",
         7 => x"0000FF",
         8 => x"8000FF"
      );

      variable b0, b2, b4, b6 : std_logic_vector(7 downto 0);
      variable px8            : std_logic_vector(7 downto 0);
      variable dither_written : natural;
      variable exp_a          : std_logic_vector(7 downto 0);
      variable cvg9_bits      : std_logic_vector(1 downto 0);
   begin
      rdp_reset(clk1x, clk2x, reset, ss_reset);

      --------------------------------------------------------------------------
      -- Test 1: 8-bit Copy Mode (#20 / 034df45) — PAL N64 RDP_COPY_MODE_8B oracle
      --------------------------------------------------------------------------
      for i in 0 to 63 loop
         rdp_mem_write_u8(TEX_BASE + i, std_logic_vector(to_unsigned(16#10# + i, 8)));
      end loop;
      fill_fb_u8(16 * 8, x"EE");
      -- Seed non-zero 9th-bit SDRAM slots (odd-byte "00" -> "11" gate check is in T2c below)
      rdp_mem_write_pixel9_bits(FB_BASE + 0, "10");
      rdp_mem_write_pixel9_bits(FB_BASE + 2, "01");

      run_list(CMDS_COPY_8B_ORACLE, "T1_copy_8b_oracle");

      -- Check exact PAL N64 oracle words and all 8 copied rows + untouched sentinel columns
      check_u32(FB_BASE + 0,  x"10121212", "T1 r0_0 oracle");
      check_u32(FB_BASE + 4,  x"14161616", "T1 r0_1 oracle");
      check_u32(FB_BASE + 16, x"181A1A1A", "T1 r1_0 oracle");
      for y in 0 to 7 loop
         b0 := std_logic_vector(to_unsigned(16#10# + y * 8 + 0, 8));
         b2 := std_logic_vector(to_unsigned(16#10# + y * 8 + 2, 8));
         b4 := std_logic_vector(to_unsigned(16#10# + y * 8 + 4, 8));
         b6 := std_logic_vector(to_unsigned(16#10# + y * 8 + 6, 8));
         check_u32(FB_BASE + y * 16 + 0,  b0 & b2 & b2 & b2, "T1 row " & integer'image(y) & " w0");
         check_u32(FB_BASE + y * 16 + 4,  b4 & b6 & b6 & b6, "T1 row " & integer'image(y) & " w1");
         check_u32(FB_BASE + y * 16 + 8,  x"EEEEEEEE",       "T1 row " & integer'image(y) & " w2 untouched");
         check_u32(FB_BASE + y * 16 + 12, x"EEEEEEEE",       "T1 row " & integer'image(y) & " w3 untouched");
      end loop;

      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + 0);
      assert cvg9_bits = "10"
         report "T1: 8-bit Copy Mode clobbered 9th-bit SDRAM at FB_BASE+0: got " & to_string(cvg9_bits)
         severity error;
      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + 2);
      assert cvg9_bits = "01"
         report "T1: 8-bit Copy Mode clobbered 9th-bit SDRAM at FB_BASE+2: got " & to_string(cvg9_bits)
         severity error;

      --------------------------------------------------------------------------
      -- Test 2: 8-bit Copy Mode (#20) — unaligned/partial span, alpha-compare,
      --         4-bit CI texel packing, and 16-bit Copy Mode non-regression
      --------------------------------------------------------------------------
      -- 2a: Unaligned start x0=5, 5 pixels wide (bytes 5..9 across 64-bit qword boundary)
      fill_fb_u8(16 * 4, x"EE");
      run_list(CMDS_COPY_8B_UNALIGNED, "T2a_copy_8b_unaligned");

      -- Row 0: bytes 0..4 = EE, bytes 5..8 = [10, 12, 12, 12], byte 9 = 14, bytes 10..15 = EE
      check_u32(FB_BASE + 0,  x"EEEEEEEE", "T2a r0 w0");
      check_u32(FB_BASE + 4,  x"EE101212", "T2a r0 w1");
      check_u32(FB_BASE + 8,  x"1214EEEE", "T2a r0 w2");
      check_u32(FB_BASE + 12, x"EEEEEEEE", "T2a r0 w3");
      -- Row 1: bytes 5..8 = [18, 1A, 1A, 1A], byte 9 = 1C
      check_u32(FB_BASE + 16, x"EEEEEEEE", "T2a r1 w0");
      check_u32(FB_BASE + 20, x"EE181A1A", "T2a r1 w1");
      check_u32(FB_BASE + 24, x"1A1CEEEE", "T2a r1 w2");
      check_u32(FB_BASE + 28, x"EEEEEEEE", "T2a r1 w3");
      -- Row 2 untouched
      check_u32(FB_BASE + 32, x"EEEEEEEE", "T2a r2 untouched");

      -- 2b: 8-bit Copy Mode alpha-compare against low dword bytes (blend_A = 0x13)
      -- First 4px low dword = 0x12131213 (< 0x13 masks lanes 0,2 -> EE12EE12)
      -- Next  4px low dword = 0x16171617 (all >= 0x13 -> 14161616)
      fill_fb_u8(16 * 2, x"EE");
      run_list(CMDS_COPY_8B_ALPHA, "T2b_copy_8b_alpha");
      check_u32(FB_BASE + 0, x"EE12EE12", "T2b alpha-compare w0");
      check_u32(FB_BASE + 4, x"14161616", "T2b alpha-compare w1");
      check_u32(FB_BASE + 8, x"EEEEEEEE", "T2b alpha-compare w2 untouched");

      -- 2b-dither: ditherAlpha=1 LFSR threshold overrides blend_A=0xFF on 0x80 I8 texels
      for i in 0 to 63 loop
         rdp_mem_write_u8(TEX_BASE + i, x"80");
      end loop;
      fill_fb_u8(16 * 8, x"EE");
      run_list(CMDS_COPY_8B_ALPHA_DITHER, "T2b_copy_8b_alpha_dither");
      dither_written := 0;
      for y in 0 to 7 loop
         for x in 0 to 7 loop
            px8 := rdp_mem_read_u8(FB_BASE + y * 16 + x);
            assert px8 = x"80" or px8 = x"EE"
               report "T2b ditherAlpha unexpected byte at (" & integer'image(x) & "," &
                      integer'image(y) & "): 0x" & to_hstring(px8)
               severity error;
            if px8 = x"80" then
               dither_written := dither_written + 1;
            end if;
         end loop;
         check_u32(FB_BASE + y * 16 + 8, x"EEEEEEEE", "T2b ditherAlpha untouched x=8..11");
      end loop;
      assert dither_written > 0 and dither_written < 64
         report "T2b ditherAlpha: expected partial LFSR masking (0 < written < 64), got " &
                integer'image(dither_written)
         severity error;

      -- 2c: 4-bit CI texture (palette=5) onto 8-bit FB -> exercises copy_texel_byte SIZE_4BIT
      -- AND guards the rtl/RDP.vhd SIZE_16BIT gate on 9th-bit RDRAM updates (#20 / 034df45).
      -- Bytes at TEX_BASE: [0x13, 0x57, ...] -> nibbles 1,3,5,7 in TMEM word 0x1357.
      -- With palette=5, copy_texel_byte produces 0x51, 0x53, 0x55, 0x57 in hi32;
      -- low32 gets raw tex_in2/tex_in3 = 0x1357 (high byte 0x13) -> 0x51551313.
      -- Odd bytes 0x55 (FB_BASE+1) and 0x13 (FB_BASE+3) set copyData(8)=1 and copyData(24)=1;
      -- without the SIZE_16BIT gate in rtl/RDP.vhd, seeded "00" 9th-bit pairs would become "11".
      rdp_mem_write_u8(TEX_BASE + 0, x"13");
      rdp_mem_write_u8(TEX_BASE + 1, x"57");
      rdp_mem_write_u8(TEX_BASE + 2, x"9B");
      rdp_mem_write_u8(TEX_BASE + 3, x"DF");
      fill_fb_u8(16, x"EE");
      rdp_mem_write_pixel9_bits(FB_BASE + 0, "00");
      rdp_mem_write_pixel9_bits(FB_BASE + 2, "00");
      run_list(CMDS_COPY_8B_CI4, "T2c_copy_8b_ci4");
      check_u32(FB_BASE + 0, x"51551313", "T2c CI4 palette=5 copy");
      check_u32(FB_BASE + 4, x"EEEEEEEE", "T2c CI4 w1 untouched");
      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + 0);
      assert cvg9_bits = "00"
         report "T2c: 8-bit Copy Mode wrote 9th-bit SDRAM at FB_BASE+0 (SIZE_16BIT gate broken): got " &
                to_string(cvg9_bits)
         severity error;
      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + 2);
      assert cvg9_bits = "00"
         report "T2c: 8-bit Copy Mode wrote 9th-bit SDRAM at FB_BASE+2 (SIZE_16BIT gate broken): got " &
                to_string(cvg9_bits)
         severity error;

      -- 2d: 16-bit Copy Mode non-regression (4x2 RGBA5551)
      for i in 0 to 7 loop
         rdp_mem_write_u16_be(TEX_BASE + i * 2, std_logic_vector(to_unsigned(16#8421# + i * 16#0102#, 16)));
      end loop;
      fill_fb_u16(8 * 4, BG16);
      run_list(CMDS_COPY_16B, "T2d_copy_16b_nonreg");
      for y in 0 to 1 loop
         for x in 0 to 3 loop
            check_u16(
               FB_BASE + (y * 8 + x) * 2,
               std_logic_vector(to_unsigned(16#8421# + (y * 4 + x) * 16#0102#, 16)),
               "T2d 16b copy (" & integer'image(x) & "," & integer'image(y) & ")"
            );
         end loop;
         check_u16(FB_BASE + (y * 8 + 4) * 2, BG16, "T2d 16b untouched x=4");
      end loop;

      --------------------------------------------------------------------------
      -- Test 3: Undefined Shade on non-shaded triangles (#21 / 5bd06ac)
      --------------------------------------------------------------------------
      -- 3a: RGB = SHADE on non-shaded 0x08 triangle (w0 = 0x0880_0030_0020_0010)
      fill_fb_u32(32 * 16, BG32);
      run_list(CMDS_UNDEF_SHADE_RGB, "T3a_undef_shade_rgb");

      for k in 0 to 7 loop
         check_rgb24(FB_BASE + (4 * 32 + 2 + k) * 4, EXP_SHADE_SEQ(k),
                     "T3a row4 px " & integer'image(2 + k));
         check_rgb24(FB_BASE + (5 * 32 + 2 + k) * 4, EXP_SHADE_SEQ(k + 1),
                     "T3a row5 px " & integer'image(2 + k));
      end loop;
      -- Exterior pixels must stay background
      check_u32(FB_BASE + (4 * 32 + 1) * 4,  BG32, "T3a outside left (1,4)");
      check_u32(FB_BASE + (4 * 32 + 10) * 4, BG32, "T3a outside right (10,4)");
      check_u32(FB_BASE + (3 * 32 + 2) * 4,  BG32, "T3a outside top (2,3)");

      -- 3b: RGB = SHADE_ALPHA on same non-shaded 0x08 triangle (w0(15:0) = YH = 0x0010)
      fill_fb_u32(32 * 16, BG32);
      run_list(CMDS_UNDEF_SHADE_ALPHA, "T3b_undef_shade_alpha");
      for k in 0 to 7 loop
         exp_a := std_logic_vector(to_unsigned((k + 1) * 16#10#, 8));
         check_rgb24(FB_BASE + (4 * 32 + 2 + k) * 4, exp_a & exp_a & exp_a,
                     "T3b row4 alpha px " & integer'image(2 + k));
         exp_a := std_logic_vector(to_unsigned((k + 2) * 16#10#, 8));
         check_rgb24(FB_BASE + (5 * 32 + 2 + k) * 4, exp_a & exp_a & exp_a,
                     "T3b row5 alpha px " & integer'image(2 + k));
      end loop;

      --------------------------------------------------------------------------
      -- Test 4: Fill-Mode triangle edge and span quirk (#22 / d84bc65)
      --------------------------------------------------------------------------
      -- 4a: Right-major (lft=0) 32-bit in-bounds triangle — verifies 0xF8/0x80 start
      --     masks, 0x01/0x1F end masks, and interior 0xFF qwords across 2 blocks.
      fill_fb_u32(64 * 4, BG32);
      run_list(CMDS_FILL_TRI_LFT0_MASKS, "T4a_fill_tri_lft0_masks");

      -- Row 0 (xStart=2 even -> end 0x01; xEnd=20 even -> start 0xF8)
      check_u32(FB_BASE + (0 * 64 + 0) * 4,  BG32,        "T4a r0 px0 outside");
      check_u32(FB_BASE + (0 * 64 + 1) * 4,  BG32,        "T4a r0 px1 outside");
      check_u32(FB_BASE + (0 * 64 + 2) * 4,  x"12BBCCDD", "T4a r0 px2 end 0x01");
      check_u32(FB_BASE + (0 * 64 + 3) * 4,  BG32,        "T4a r0 px3 end 0x01 cutout");
      for x in 4 to 19 loop
         check_u32(FB_BASE + (0 * 64 + x) * 4, FILL32, "T4a r0 interior px " & integer'image(x));
      end loop;
      check_u32(FB_BASE + (0 * 64 + 20) * 4, x"AABBCC78", "T4a r0 px20 start 0xF8");
      check_u32(FB_BASE + (0 * 64 + 21) * 4, FILL32,      "T4a r0 px21 start 0xF8");
      check_u32(FB_BASE + (0 * 64 + 22) * 4, BG32,        "T4a r0 px22 outside");

      -- Row 1 (xStart=3 odd -> end 0x1F; xEnd=21 odd -> start 0x80)
      check_u32(FB_BASE + (1 * 64 + 1) * 4,  BG32,        "T4a r1 px1 outside");
      check_u32(FB_BASE + (1 * 64 + 2) * 4,  FILL32,      "T4a r1 px2 end 0x1F");
      check_u32(FB_BASE + (1 * 64 + 3) * 4,  x"12BBCCDD", "T4a r1 px3 end 0x1F");
      for x in 4 to 19 loop
         check_u32(FB_BASE + (1 * 64 + x) * 4, FILL32, "T4a r1 interior px " & integer'image(x));
      end loop;
      check_u32(FB_BASE + (1 * 64 + 20) * 4, BG32,        "T4a r1 px20 start 0x80 cutout");
      check_u32(FB_BASE + (1 * 64 + 21) * 4, x"AABBCC78", "T4a r1 px21 start 0x80");
      check_u32(FB_BASE + (1 * 64 + 22) * 4, BG32,        "T4a r1 px22 outside");
      for x in 0 to 23 loop
         check_u32(FB_BASE + (2 * 64 + x) * 4, BG32, "T4a r2 untouched px " & integer'image(x));
      end loop;

      -- 4b: Scissor-clipped right-major (lft=0) 32-bit triangle (v_ov = 4):
      --     Exercises unscissored overflow, multi-scanline mask FIFO carryover,
      --     mid-span cutout on row 1, and POLYFINISH EMIT_FLUSH drain.
      fill_fb_u32(64 * 4, BG32);
      run_list(CMDS_FILL_TRI_LFT0_OVF, "T4b_fill_tri_lft0_ovf");

      -- Row 0: end mask overflows into fill0_buf(0), so px 2..17 are full FILL32 and px 18..19 get 0xF8
      check_u32(FB_BASE + (0 * 64 + 1) * 4,  BG32,        "T4b r0 px1 outside");
      for x in 2 to 17 loop
         check_u32(FB_BASE + (0 * 64 + x) * 4, FILL32, "T4b r0 px " & integer'image(x));
      end loop;
      check_u32(FB_BASE + (0 * 64 + 18) * 4, x"AABBCC78", "T4b r0 px18 start 0xF8");
      check_u32(FB_BASE + (0 * 64 + 19) * 4, FILL32,      "T4b r0 px19 start 0xF8");
      check_u32(FB_BASE + (0 * 64 + 20) * 4, BG32,        "T4b r0 px20 outside scissor");

      -- Row 1: deferred FIFO carryover shifts start 0xF8 to px 2..3, leaves cutout on px 4..13,
      --        and POLYFINISH EMIT_FLUSH writes 0x01 at px 14..15 and full 0xFF at px 16..19.
      check_u32(FB_BASE + (1 * 64 + 1) * 4,  BG32,        "T4b r1 px1 outside");
      check_u32(FB_BASE + (1 * 64 + 2) * 4,  x"AABBCC78", "T4b r1 px2 deferred 0xF8");
      check_u32(FB_BASE + (1 * 64 + 3) * 4,  FILL32,      "T4b r1 px3 deferred 0xF8");
      for x in 4 to 13 loop
         check_u32(FB_BASE + (1 * 64 + x) * 4, BG32, "T4b r1 cutout px " & integer'image(x));
      end loop;
      check_u32(FB_BASE + (1 * 64 + 14) * 4, x"12BBCCDD", "T4b r1 px14 flush 0x01");
      check_u32(FB_BASE + (1 * 64 + 15) * 4, BG32,        "T4b r1 px15 flush 0x01");
      for x in 16 to 19 loop
         check_u32(FB_BASE + (1 * 64 + x) * 4, FILL32, "T4b r1 flush px " & integer'image(x));
      end loop;
      check_u32(FB_BASE + (1 * 64 + 20) * 4, BG32,        "T4b r1 px20 outside scissor");
      for x in 0 to 23 loop
         check_u32(FB_BASE + (2 * 64 + x) * 4, BG32, "T4b r2 untouched px " & integer'image(x));
      end loop;

      -- 4c: Non-regression — left-major (lft=1) 32-bit Fill-Mode triangle uses clean FILLLINE
      fill_fb_u32(64 * 4, BG32);
      run_list(CMDS_FILL_TRI_LFT1_32B, "T4c_fill_tri_lft1_32b");
      for y in 0 to 1 loop
         check_u32(FB_BASE + (y * 64 + 1) * 4, BG32, "T4c lft=1 outside left");
         for x in 2 to 10 loop
            check_u32(FB_BASE + (y * 64 + x) * 4, FILL32,
                      "T4c lft=1 px (" & integer'image(x) & "," & integer'image(y) & ")");
         end loop;
         check_u32(FB_BASE + (y * 64 + 11) * 4, BG32, "T4c lft=1 outside right");
      end loop;
      for x in 0 to 15 loop
         check_u32(FB_BASE + (2 * 64 + x) * 4, BG32, "T4c r2 untouched px " & integer'image(x));
      end loop;

      -- 4d: Non-regression — right-major (lft=0) 16-bit Fill-Mode triangle uses clean FILLLINE
      fill_fb_u16(32 * 4, BG16);
      run_list(CMDS_FILL_TRI_LFT0_16B, "T4d_fill_tri_lft0_16b");
      for y in 0 to 1 loop
         check_u16(FB_BASE + (y * 32 + 1) * 2, BG16, "T4d 16b outside left");
         for x in 2 to 10 loop
            check_u16(FB_BASE + (y * 32 + x) * 2, FILL16,
                      "T4d 16b px (" & integer'image(x) & "," & integer'image(y) & ")");
         end loop;
         check_u16(FB_BASE + (y * 32 + 11) * 2, BG16, "T4d 16b outside right");
      end loop;
      for x in 0 to 15 loop
         check_u16(FB_BASE + (2 * 32 + x) * 2, BG16, "T4d r2 untouched px " & integer'image(x));
      end loop;

      report "tb_rdp_render: ALL TESTS PASSED";
      std.env.stop;
   end process;

end architecture sim;
