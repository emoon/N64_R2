-- Regression testbench for RDP Span Test Mode (DPS, 0x04200000-0x042FFFFF) (#58):
-- Instantiates memorymux + RDP + rdp_mem_responder to verify end-to-end bus routing
-- and hardware-accurate span buffer behavior:
-- 1. Bus routing through memorymux: DPC (0x04100000) and DPS (0x04200000) accesses
--    both reach RDP (no dummy WAITSLOW return), including DPS_TBIST, DPS_TEST_MODE,
--    DPS_BUFTEST_ADDR, and DPS_BUFTEST_DATA, plus TEST_ENABLE=0 gating.
-- 2. Snapper64 "RDP Test-Mode - Span R/W": writes 1024 indices (8 pages x 128 words)
--    with 0xFFFFFFFF and pseudorandom data, checking 7-bit address wraparound (mod 128)
--    and per-column masking (col 0/1 = 32-bit, col 2 = 8-bit [7:0], col 3 = 0).
-- 3. Snapper64 "RDP Test-Mode - Span Tri": executes exact shaded RGBA32 triangles
--    (Tri 2|53, Tri 2|52, Tri 2|50 -> Tri 2|51 cross-test staging residual, Tri 0|53,
--    Tri 1|0, Tri 1|1) and asserts bit-exact match on every word (A, B, Cvg, col 3=0)
--    against real N64 hardware golden captures, plus DPS_TEST_MODE cspan0/cspan1 counts.
-- 4. 16-bit RGBA5551 + Z-buffer span readback: verifies 16-bit color + 2-bit coverage
--    packing in rows 0x00..0x3F and exact compressed 18-bit Z packing in rows 0x40..0x7F
--    plus zspan0/zspan1.
-- 5. Two-row same-16B-block Fill-mode regression: 4-pixel-wide RGBA16 framebuffer (stride
--    8 bytes) where rows 0 and 1 share one 16B block, confirming per-scanline commit and
--    cspan=2 instead of merging into 1 entry.
-- 6. 8-bit 1-cycle and 8-bit Copy-mode span readback: verifies SIZE_8BIT pixel/hb packing
--    and copy-mode per-scanline commit across two rows sharing one 16B block.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;
use work.pRDP.all;
use work.rdp_tb_pkg.all;

entity tb_rdp_span_test is
end entity tb_rdp_span_test;

architecture sim of tb_rdp_span_test is
   constant CMD_BASE : natural := 16#00000#;
   constant FB_BASE  : natural := 16#10000#;
   constant ZB_BASE  : natural := 16#20000#;
   constant TEX_BASE : natural := 16#28000#;

   -- Physical MMIO addresses routed through memorymux
   constant ADDR_DPC_START        : unsigned(31 downto 0) := x"04100000";
   constant ADDR_DPC_END          : unsigned(31 downto 0) := x"04100004";
   constant ADDR_DPC_STATUS       : unsigned(31 downto 0) := x"0410000C";
   constant ADDR_DPS_TBIST        : unsigned(31 downto 0) := x"04200000";
   constant ADDR_DPS_TEST_MODE    : unsigned(31 downto 0) := x"04200004";
   constant ADDR_DPS_BUFTEST_ADDR : unsigned(31 downto 0) := x"04200008";
   constant ADDR_DPS_BUFTEST_DATA : unsigned(31 downto 0) := x"0420000C";

   type t_span_slot_expect is record
      a   : std_logic_vector(31 downto 0);
      b   : std_logic_vector(31 downto 0);
      cvg : std_logic_vector(7 downto 0);
   end record;
   type t_span8_expect is array (0 to 7) of t_span_slot_expect;

   -- Snapper64 RDPTestModeSpan common shade words (words 4..11)
   constant SNAPPER_SHADE : rdp_cmd_array_t(0 to 7) := (
      0 => x"00FF0000000000FF",
      1 => x"FFFE0005FFFC0000",
      2 => x"0000000000000000",
      3 => x"42501ED79ED70000",
      4 => x"FFFAFFFF00050000",
      5 => x"FFF9000300030000",
      6 => x"E666FFFF19990000",
      7 => x"DAFC128112810000"
   );

   -- Real N64 golden span buffer dumps for Snapper64 "RDP Test-Mode - Span Tri"
   constant EXP_TRI_2_53 : t_span8_expect := (
      0 => (x"0301F960", x"0402F8A0", x"C0"),
      1 => (x"0207F540", x"000CF120", x"C0"),
      2 => (x"55555555", x"55555555", x"55"),
      3 => (x"55555555", x"55555555", x"55"),
      4 => (x"55555555", x"55555555", x"55"),
      5 => (x"55555555", x"55555555", x"55"),
      6 => (x"55555555", x"55555555", x"55"),
      7 => (x"55555555", x"55555555", x"55")
   );

   constant EXP_TRI_2_52 : t_span8_expect := (
      0 => (x"0600F800", x"0901F3C0", x"0C"),
      1 => (x"0804F2E0", x"0709EEE0", x"0C"),
      2 => (x"050EEBC0", x"0313E780", x"0C"),
      3 => (x"0118E420", x"001DE100", x"0C"),
      4 => (x"0301F960", x"0402F8A0", x"C0"),
      5 => (x"0207F540", x"000CF120", x"C0"),
      6 => (x"55555555", x"55555555", x"55"),
      7 => (x"55555555", x"55555555", x"55")
   );

   constant EXP_TRI_2_50 : t_span8_expect := (
      0 => (x"050EEBC0", x"0313E780", x"0C"),
      1 => (x"0118E420", x"001DE100", x"0C"),
      2 => (x"0301F960", x"0402F8A0", x"C0"),
      3 => (x"0207F540", x"000CF120", x"C0"),
      4 => (x"0A1CD7E0", x"0821D4E0", x"0C"),
      5 => (x"0726D0E0", x"052CCDC0", x"00"),
      6 => (x"0331CA80", x"0136C620", x"C0"),
      7 => (x"003BC300", x"052CCDC0", x"C0")
   );

   constant EXP_TRI_2_51 : t_span8_expect := (
      0 => (x"0301F960", x"0D00F040", x"C0"),
      1 => (x"0E01EEE0", x"0D06EBE0", x"C0"),
      2 => (x"0B0BE8E0", x"0910E4E0", x"C0"),
      3 => (x"0715E1E0", x"061ADEE0", x"C0"),
      4 => (x"041FDAA0", x"0224D740", x"C0"),
      5 => (x"012AD320", x"061ADEE0", x"00"),
      6 => (x"0600F800", x"0901F3C0", x"0C"),
      7 => (x"0804F2E0", x"0709EEE0", x"0C")
   );

   constant EXP_TRI_0_53 : t_span8_expect := (
      0 => (x"E90213E0", x"E8070FE0", x"0C"),
      1 => (x"E60C0CE0", x"E41108E0", x"0C"),
      2 => (x"E21605E0", x"E11B02E0", x"0C"),
      3 => (x"DC220020", x"E41108E0", x"0C"),
      4 => (x"E21605E0", x"E11B02E0", x"0C"),
      5 => (x"E1001C00", x"E50019E0", x"00"),
      6 => (x"E30516E0", x"E10A12E0", x"C0"),
      7 => (x"E00F0FE0", x"DE140BE0", x"C0")
   );

   constant EXP_TRI_1_0 : t_span8_expect := (
      0 => (x"041FDAA0", x"0224D740", x"C0"),
      1 => (x"012AD320", x"061ADEE0", x"00"),
      2 => (x"0600F800", x"0901F3C0", x"0C"),
      3 => (x"0804F2E0", x"0709EEE0", x"0C"),
      4 => (x"050EEBC0", x"0313E780", x"0C"),
      5 => (x"0118E420", x"001DE100", x"0C"),
      6 => (x"0301F960", x"0402F8A0", x"C0"),
      7 => (x"0207F540", x"000CF120", x"C0")
   );

   constant EXP_TRI_1_1 : t_span8_expect := (
      0 => (x"061ADEE0", x"0600F800", x"00"),
      1 => (x"0901F3C0", x"0804F2E0", x"C0"),
      2 => (x"0709EEE0", x"050EEBC0", x"C0"),
      3 => (x"0313E780", x"0118E420", x"C0"),
      4 => (x"001DE100", x"050EEBC0", x"C0"),
      5 => (x"0313E780", x"0118E420", x"C0"),
      6 => (x"001DE100", x"0301F960", x"CC"),
      7 => (x"0402F8A0", x"0207F540", x"0C")
   );

   signal clk1x              : std_logic := '0';
   signal clk2x              : std_logic := '0';
   signal reset              : std_logic := '1';
   signal ss_reset           : std_logic := '1';

   -- CPU-side memorymux signals
   signal mux_error          : std_logic;
   signal mem_request        : std_logic := '0';
   signal mem_rnw            : std_logic := '1';
   signal mem_address        : unsigned(31 downto 0) := (others => '0');
   signal mem_dataWrite      : std_logic_vector(63 downto 0) := (others => '0');
   signal mem_dataRead       : std_logic_vector(63 downto 0);
   signal mem_done           : std_logic;

   -- memorymux <-> RDP bus signals
   signal bus_RDP_addr       : unsigned(19 downto 0);
   signal bus_RDP_dps        : std_logic;
   signal bus_RDP_dataWrite  : std_logic_vector(31 downto 0);
   signal bus_RDP_read       : std_logic;
   signal bus_RDP_write      : std_logic;
   signal bus_RDP_dataRead   : std_logic_vector(31 downto 0);
   signal bus_RDP_done       : std_logic;

   -- RDP status / errors
   signal command_error      : std_logic;
   signal errorCombine       : std_logic;
   signal error_combineAlpha : std_logic;
   signal error_texMode      : std_logic;
   signal error_drawMode     : std_logic;
   signal error_RDPMEMMUX    : std_logic;
   signal irq_out            : std_logic;

   -- RDP <-> rdp_mem_responder signals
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

   function mask_span_word(idx : natural; val : std_logic_vector(31 downto 0)) return std_logic_vector is
   begin
      case (idx mod 4) is
         when 2      => return x"000000" & val(7 downto 0);
         when 3      => return x"00000000";
         when others => return val;
      end case;
   end function;

   function build_snapper_tri_dpl(
      w0 : std_logic_vector(63 downto 0);
      w1 : std_logic_vector(63 downto 0);
      w2 : std_logic_vector(63 downto 0);
      w3 : std_logic_vector(63 downto 0)
   ) return rdp_cmd_array_t is
      variable cmds : rdp_cmd_array_t(0 to 17);
   begin
      -- Exact Snapper64 attach + draw setup: 76x64 RGBA32, scissor (0,0)-(75,63), 1C no-dither no-AA, RGB=SHADE A=1
      cmds(0)  := rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 76 - 1, FB_BASE);
      cmds(1)  := rdp_cmd_set_scissor(0, 0, 75 * 4, 63 * 4);
      cmds(2)  := rdp_cmd_set_other_modes(CYCLE_1 or x"0000F0", x"00000000"); -- rgbDither=3, alphaDither=3
      cmds(3)  := rdp_cmd_set_combine_1c(15, 15, 31, 4, 7, 7, 7, 6);          -- RGB=SHADE, A=1
      cmds(4)  := w0;
      cmds(5)  := w1;
      cmds(6)  := w2;
      cmds(7)  := w3;
      for k in 0 to 7 loop
         cmds(8 + k) := SNAPPER_SHADE(k);
      end loop;
      cmds(16) := rdp_cmd_sync_full;
      cmds(17) := rdp_cmd_nop;
      return cmds;
   end function;

begin

   dut_mux : entity work.memorymux
      port map (
         clk1x                => clk1x,
         ce                   => '1',
         reset                => reset,
         FASTBUS              => '1',
         FASTRAM              => '1',
         error                => mux_error,
         mem_request          => mem_request,
         mem_rnw              => mem_rnw,
         mem_address          => mem_address,
         mem_req64            => '0',
         mem_size             => (others => '0'),
         mem_writeMask        => x"0F",
         mem_dataWrite        => mem_dataWrite,
         mem_dataRead         => mem_dataRead,
         mem_done             => mem_done,
         rdram_request        => open,
         rdram_rnw            => open,
         rdram_address        => open,
         rdram_burstcount     => open,
         rdram_writeMask      => open,
         rdram_dataWrite      => open,
         rdram_done           => '0',
         rdram_dataRead       => (others => '0'),
         bus_RDR_addr         => open,
         bus_RDR_dataWrite    => open,
         bus_RDR_read         => open,
         bus_RDR_write        => open,
         bus_RDR_dataRead     => (others => '0'),
         bus_RDR_done         => '0',
         bus_RSP_addr         => open,
         bus_RSP_dataWrite    => open,
         bus_RSP_read         => open,
         bus_RSP_write        => open,
         bus_RSP_dataRead     => (others => '0'),
         bus_RSP_done         => '0',
         bus_RDP_addr         => bus_RDP_addr,
         bus_RDP_dps          => bus_RDP_dps,
         bus_RDP_dataWrite    => bus_RDP_dataWrite,
         bus_RDP_read         => bus_RDP_read,
         bus_RDP_write        => bus_RDP_write,
         bus_RDP_dataRead     => bus_RDP_dataRead,
         bus_RDP_done         => bus_RDP_done,
         clearRepeat          => open,
         bus_MI_addr          => open,
         bus_MI_dataWrite     => open,
         bus_MI_read          => open,
         bus_MI_write         => open,
         bus_MI_dataRead      => (others => '0'),
         bus_MI_done          => '0',
         repeatCount          => (others => '0'),
         repeatOn             => '0',
         bus_VI_addr          => open,
         bus_VI_dataWrite     => open,
         bus_VI_read          => open,
         bus_VI_write         => open,
         bus_VI_dataRead      => (others => '0'),
         bus_VI_done          => '0',
         bus_AI_addr          => open,
         bus_AI_dataWrite     => open,
         bus_AI_read          => open,
         bus_AI_write         => open,
         bus_AI_dataRead      => (others => '0'),
         bus_AI_done          => '0',
         bus_PIreg_addr       => open,
         bus_PIreg_dataWrite  => open,
         bus_PIreg_read       => open,
         bus_PIreg_write      => open,
         bus_PIreg_dataRead   => (others => '0'),
         bus_PIreg_done       => '0',
         bus_RI_addr          => open,
         bus_RI_dataWrite     => open,
         bus_RI_read          => open,
         bus_RI_write         => open,
         bus_RI_dataRead      => (others => '0'),
         bus_RI_done          => '0',
         bus_SI_addr          => open,
         bus_SI_dataWrite     => open,
         bus_SI_read          => open,
         bus_SI_write         => open,
         bus_SI_dataRead      => (others => '0'),
         bus_SI_done          => '0',
         bus_PIcart_addr      => open,
         bus_PIcart_dataWrite => open,
         bus_PIcart_read      => open,
         bus_PIcart_write     => open,
         bus_PIcart_dataRead  => (others => '0'),
         bus_PIcart_done      => '0',
         bus_PIF_addr         => open,
         bus_PIF_dataWrite    => open,
         bus_PIF_read         => open,
         bus_PIF_write        => open,
         bus_PIF_dataRead     => (others => '0'),
         bus_PIF_done         => '0'
      );

   dut_rdp : entity work.RDP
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

         bus_addr            => bus_RDP_addr,
         bus_dps             => bus_RDP_dps,
         bus_dataWrite       => bus_RDP_dataWrite,
         bus_read            => bus_RDP_read,
         bus_write           => bus_RDP_write,
         bus_dataRead        => bus_RDP_dataRead,
         bus_done            => bus_RDP_done,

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
            assert mux_error = '0'          report "memorymux error asserted"        severity error;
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
      procedure cpu_write32(addr : unsigned(31 downto 0); val : std_logic_vector(31 downto 0)) is
      begin
         mem_address   <= addr;
         mem_rnw       <= '0';
         mem_dataWrite <= x"00000000" & byteswap32(val);
         mem_request   <= '1';
         rdp_tick(clk1x, clk2x, 1);
         mem_request   <= '0';
         for cyc in 1 to 64 loop
            if mem_done = '1' then
               exit;
            end if;
            rdp_tick(clk1x, clk2x, 1);
            assert cyc < 64 report "cpu_write32 timeout at " & to_hstring(addr) severity failure;
         end loop;
         rdp_tick(clk1x, clk2x, 1);
      end procedure;

      procedure cpu_read32(addr : unsigned(31 downto 0); variable val_out : out std_logic_vector(31 downto 0)) is
      begin
         mem_address <= addr;
         mem_rnw     <= '1';
         mem_request <= '1';
         rdp_tick(clk1x, clk2x, 1);
         mem_request <= '0';
         for cyc in 1 to 64 loop
            if mem_done = '1' then
               val_out := byteswap32(mem_dataRead(31 downto 0));
               exit;
            end if;
            rdp_tick(clk1x, clk2x, 1);
            assert cyc < 64 report "cpu_read32 timeout at " & to_hstring(addr) severity failure;
         end loop;
         rdp_tick(clk1x, clk2x, 1);
      end procedure;

      procedure span_write(idx : natural; val : std_logic_vector(31 downto 0)) is
      begin
         cpu_write32(ADDR_DPS_BUFTEST_ADDR, std_logic_vector(to_unsigned(idx, 32)));
         cpu_write32(ADDR_DPS_BUFTEST_DATA, val);
      end procedure;

      procedure span_read(idx : natural; variable val_out : out std_logic_vector(31 downto 0)) is
      begin
         cpu_write32(ADDR_DPS_BUFTEST_ADDR, std_logic_vector(to_unsigned(idx, 32)));
         cpu_read32(ADDR_DPS_BUFTEST_DATA, val_out);
      end procedure;

      procedure run_dpl(cmds : rdp_cmd_array_t; label_str : string; max_cycles : positive := 60000) is
      begin
         rdp_mem_write_cmds(CMD_BASE, cmds);
         cpu_write32(ADDR_DPC_START, std_logic_vector(to_unsigned(CMD_BASE, 32)));
         cpu_write32(ADDR_DPC_END, std_logic_vector(to_unsigned(CMD_BASE + cmds'length * 8, 32)));
         rdp_wait_sync_full(clk1x, clk2x, irq_out, label_str, max_cycles);
      end procedure;

      procedure fill_span_sentinel(pattern : std_logic_vector(31 downto 0)) is
      begin
         cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
         for s in 0 to 127 loop
            span_write(s, pattern);
         end loop;
         cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");
      end procedure;

      procedure verify_span8(label_str : string; exp : t_span8_expect) is
         variable got_a   : std_logic_vector(31 downto 0);
         variable got_b   : std_logic_vector(31 downto 0);
         variable got_cvg : std_logic_vector(31 downto 0);
         variable got_w3  : std_logic_vector(31 downto 0);
      begin
         cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
         for s in 0 to 7 loop
            span_read(s * 4 + 0, got_a);
            span_read(s * 4 + 1, got_b);
            span_read(s * 4 + 2, got_cvg);
            span_read(s * 4 + 3, got_w3);
            assert got_a = exp(s).a
               report label_str & " slot " & integer'image(s) & " A mismatch: got " &
                      to_hstring(got_a) & " expected " & to_hstring(exp(s).a)
               severity failure;
            assert got_b = exp(s).b
               report label_str & " slot " & integer'image(s) & " B mismatch: got " &
                      to_hstring(got_b) & " expected " & to_hstring(exp(s).b)
               severity failure;
            assert got_cvg = (x"000000" & exp(s).cvg)
               report label_str & " slot " & integer'image(s) & " Cvg mismatch: got " &
                      to_hstring(got_cvg) & " expected " & to_hstring(x"000000" & exp(s).cvg)
               severity failure;
            assert got_w3 = x"00000000"
               report label_str & " slot " & integer'image(s) & " col3 non-zero: got " &
                      to_hstring(got_w3)
               severity failure;
         end loop;
         cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");
      end procedure;

      variable reg_val   : std_logic_vector(31 downto 0);
      variable prng      : unsigned(31 downto 0);
      variable exp_word  : std_logic_vector(31 downto 0);
      variable cspan0    : unsigned(3 downto 0);
      variable cspan1    : unsigned(3 downto 0);
      variable zspan0    : unsigned(3 downto 0);
      variable zspan1    : unsigned(3 downto 0);
      type t_u32_arr128 is array (0 to 127) of std_logic_vector(31 downto 0);
      variable last_page : t_u32_arr128;

      -- 16-bit RGBA5551 + Z-buffer 8x2 rectangle (covers 1 color 16B chunk x 2 rows = 2 color chunks, 2 Z chunks)
      constant CMDS_16B_Z : rdp_cmd_array_t(0 to 9) := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 16 - 1, FB_BASE),
         1 => rdp_cmd_set_z_image(ZB_BASE),
         2 => rdp_cmd_set_scissor(0, 0, 16 * 4, 8 * 4),
         -- 1-cycle, rgbDither=off, zSrcSel=1 (primitive Z), zUpdate=1 (bit 5), zCompare=0, AA=0
         3 => rdp_cmd_set_other_modes(CYCLE_1 or x"0000F0", x"00000024"),
         4 => x"2E00000012340020", -- SetPrimDepth: primZ=0x1234, primDeltaZ=0x0020 (dzPixEnc=5 -> zResult=0x0919, zResultH=01)
         5 => rdp_cmd_set_combine_1c(15, 15, 31, 3, 7, 7, 7, 6), -- RGB=PRIM, A=1
         6 => rdp_cmd_set_prim_color(x"F800FFFF"),               -- R=0xF8, G=0x00, B=0xFF -> RGBA5551 0xF83F
         7 => rdp_cmd_fill_rect(0, 0, 7 * 4, 2 * 4), -- x=0..7 (8 px = 16B = 1 chunk), y=0..1 (2 rows -> 2 chunks)
         8 => rdp_cmd_sync_full,
         9 => rdp_cmd_nop
      );

      -- 4-pixel-wide RGBA16 Fill-mode 4x2 rect: stride=8B so rows 0 (bytes 0..7) and 1 (bytes 8..15)
      -- share one 16-byte block; each scanline must still commit its own span chunk (cspan=2).
      constant CMDS_FILL_SAME_BLK : rdp_cmd_array_t(0 to 6) := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 4 - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, 4 * 4, 2 * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3 => rdp_cmd_set_fill_color(x"12355678"), -- even px LSB=1 (hb="11"), odd px LSB=0 (hb="00") -> slot hb=0xCC
         4 => rdp_cmd_fill_rect(0, 0, 3 * 4, 1 * 4),
         5 => rdp_cmd_sync_full,
         6 => rdp_cmd_nop
      );

      -- 8-bit 1-cycle 16x1 rect (1 chunk): even bytes = R (0xA4), odd bytes = G (0x3D, LSB=1 -> hb=0xFF)
      constant CMDS_8B_1C : rdp_cmd_array_t(0 to 7) := (
         0 => rdp_cmd_set_color_image(FORMAT_I, SIZE_8BIT, 16 - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, 16 * 4, 2 * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_1 or x"0000F0", x"00000000"),
         3 => rdp_cmd_set_combine_1c(15, 15, 31, 3, 7, 7, 7, 6), -- RGB=PRIM, A=1
         4 => rdp_cmd_set_prim_color(x"A43D00FF"),
         5 => rdp_cmd_fill_rect(0, 0, 15 * 4, 1 * 4),
         6 => rdp_cmd_sync_full,
         7 => rdp_cmd_nop
      );

      -- 4-pixel-wide RGBA16 Copy-mode 4x2 tex_rect: stride=8B so rows 0 (bytes 0..7) and 1 (bytes 8..15)
      -- share one 16-byte block; copyYOut must trigger a per-scanline commit (cspan=2).
      constant CMDS_COPY_SAME_BLK : rdp_cmd_array_t(0 to 11) := (
         0      => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 4 - 1, FB_BASE),
         1      => rdp_cmd_set_scissor(0, 0, 4 * 4, 2 * 4),
         2      => rdp_cmd_set_other_modes(CYCLE_COPY, x"00000000"),
         3      => rdp_cmd_set_texture_image(FORMAT_RGBA, SIZE_16BIT, 4 - 1, TEX_BASE),
         4      => rdp_cmd_set_tile(FORMAT_RGBA, SIZE_16BIT, 1, 0, 0),
         5      => rdp_cmd_sync_load,
         6      => rdp_cmd_load_tile(0, 0, 0, 3 * 4, 1 * 4),
         7      => rdp_cmd_sync_pipe,
         8 to 9 => rdp_cmd_tex_rect(0, 0, 3 * 4, 1 * 4, 0, 0, 0, 4 * 1024, 1 * 1024),
         10     => rdp_cmd_sync_full,
         11     => rdp_cmd_nop
      );
   begin
      rdp_mem_clear;
      rdp_reset(clk1x, clk2x, reset, ss_reset);

      -- ------------------------------------------------------------------
      -- 1. DPS register routing & TEST_ENABLE gating through memorymux
      -- ------------------------------------------------------------------
      -- Verify DPC still works through memorymux (CBUF_READY bit 7 = 1)
      cpu_read32(ADDR_DPC_STATUS, reg_val);
      assert reg_val(DPC_STAT_BIT_CBUF_READY) = '1'
         report "DPC_STATUS via memorymux did not report CBUF_READY=1: " & to_hstring(reg_val)
         severity failure;

      -- DPS_TBIST: GO sets DONE, CLEAR clears DONE
      cpu_write32(ADDR_DPS_TBIST, x"00000003"); -- CHECK=1, GO=1
      cpu_read32(ADDR_DPS_TBIST, reg_val);
      assert reg_val = x"00000007"
         report "DPS_TBIST after GO mismatch: got " & to_hstring(reg_val)
         severity failure;
      cpu_write32(ADDR_DPS_TBIST, x"00000004"); -- CLEAR=1
      cpu_read32(ADDR_DPS_TBIST, reg_val);
      assert reg_val = x"00000000"
         report "DPS_TBIST after CLEAR mismatch: got " & to_hstring(reg_val)
         severity failure;

      -- DPS_TEST_MODE: bit 0 RW, bits 2 & 7 always 1, cspan1 = cspan0 xor 8, zspan1 = zspan0 xor 8
      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val = x"00808084"
         report "DPS_TEST_MODE reset value mismatch: got " & to_hstring(reg_val)
         severity failure;

      -- Write & read DPS_BUFTEST_DATA while TEST_ENABLE=0 must be ignored / return 0
      cpu_write32(ADDR_DPS_BUFTEST_ADDR, x"00000000");
      cpu_write32(ADDR_DPS_BUFTEST_DATA, x"CAFEBABE");
      cpu_read32(ADDR_DPS_BUFTEST_DATA, reg_val);
      assert reg_val = x"00000000"
         report "DPS_BUFTEST_DATA read with TEST_ENABLE=0 should be 0, got " & to_hstring(reg_val)
         severity failure;

      -- Enable test mode and confirm the gated write did NOT modify slot 0
      cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val(0) = '1'
         report "DPS_TEST_MODE bit 0 did not latch 1"
         severity failure;
      span_read(0, reg_val);
      assert reg_val = x"00000000"
         report "DPS_BUFTEST_DATA write with TEST_ENABLE=0 corrupted slot 0: got " & to_hstring(reg_val)
         severity failure;

      -- Verify DPS_BUFTEST_ADDR masks to 7 bits [6:0]
      cpu_write32(ADDR_DPS_BUFTEST_ADDR, x"FFFFFFA5");
      cpu_read32(ADDR_DPS_BUFTEST_ADDR, reg_val);
      assert reg_val = x"00000025"
         report "DPS_BUFTEST_ADDR did not mask to 7 bits: got " & to_hstring(reg_val)
         severity failure;

      -- ------------------------------------------------------------------
      -- 2. Snapper64 "RDP Test-Mode - Span R/W" (0xFFFFFFFF + PRNG + 1024-idx wrap)
      -- ------------------------------------------------------------------
      for i in 0 to 127 loop
         span_write(i, x"FFFFFFFF");
      end loop;
      for i in 0 to 127 loop
         span_read(i, reg_val);
         exp_word := mask_span_word(i, x"FFFFFFFF");
         assert reg_val = exp_word
            report "Span R/W (0xFFFFFFFF) mismatch at idx " & integer'image(i) &
                   ": got " & to_hstring(reg_val) & " expected " & to_hstring(exp_word)
            severity failure;
      end loop;

      -- Write 8 pages x 128 words = 1024 indices (wrapping mod 128); verify last page survives
      prng := x"13579BDF";
      for i in 0 to 1023 loop
         prng := (prng sll 1) xor (x"00000000" + (prng srl 7)) xor x"A5A55A5A";
         span_write(i, std_logic_vector(prng));
         last_page(i mod 128) := std_logic_vector(prng);
      end loop;
      -- Read back across multiple wrapped index pages (0..127 and 896..1023)
      for i in 0 to 127 loop
         span_read(i, reg_val);
         exp_word := mask_span_word(i, last_page(i));
         assert reg_val = exp_word
            report "Span R/W (PRNG page 0) mismatch at idx " & integer'image(i) &
                   ": got " & to_hstring(reg_val) & " expected " & to_hstring(exp_word)
            severity failure;
         span_read(896 + i, reg_val);
         assert reg_val = exp_word
            report "Span R/W (PRNG page 7 wrap) mismatch at idx " & integer'image(896 + i) &
                   ": got " & to_hstring(reg_val) & " expected " & to_hstring(exp_word)
            severity failure;
      end loop;
      cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");

      -- ------------------------------------------------------------------
      -- 3. Snapper64 "RDP Test-Mode - Span Tri" (real N64 silicon goldens)
      -- ------------------------------------------------------------------
      -- Tri 2 | 53 (1 row: y=0, x=8..11 -> 1 chunk, slots 2..7 remain 0x55555555)
      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8000043FC03F3C", x"00440000FFFC7878",
                                    x"00260000FFFF6666", x"002600000000E8BA"), "Tri 2 | 53");
      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      cspan0 := unsigned(reg_val(27 downto 24));
      cspan1 := unsigned(reg_val(23 downto 20));
      assert cspan0 = x"1" and cspan1 = (cspan0 xor x"8")
         report "Tri 2 | 53 DPS_TEST_MODE cspan mismatch: got " & to_hstring(reg_val)
         severity failure;
      verify_span8("Tri 2 | 53", EXP_TRI_2_53);

      -- Tri 2 | 52 (2 rows -> 3 chunks, slots 6..7 remain 0x55555555)
      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8000083FC43F40", x"00440000FFFC7878",
                                    x"00260000FFFF6666", x"002600000000E8BA"), "Tri 2 | 52");
      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val(27 downto 20) = x"3B"
         report "Tri 2 | 52 DPS_TEST_MODE cspan mismatch: got " & to_hstring(reg_val)
         severity failure;
      verify_span8("Tri 2 | 52", EXP_TRI_2_52);

      -- Tri 2 | 50 followed by Tri 2 | 51 (verifies 16-slot ring wrap AND cross-test
      -- staging register residual 0x0301F960 in Tri 2 | 51 slot 0.A!)
      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8000103FCC3F48", x"00440000FFFC7878",
                                    x"00260000FFFF6666", x"002600000000E8BA"), "Tri 2 | 50");
      verify_span8("Tri 2 | 50", EXP_TRI_2_50);

      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C80000C3FC83F44", x"00440000FFFC7878",
                                    x"00260000FFFF6666", x"002600000000E8BA"), "Tri 2 | 51");
      verify_span8("Tri 2 | 51", EXP_TRI_2_51);

      -- Tri 0 | 53 (top apex clipped at bottom scissor y=62, wraps through chunk 0)
      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8001AC016800E4", x"00440000FFFC7878",
                                    x"00260000FFFF6666", x"002600000000E8BA"), "Tri 0 | 53");
      verify_span8("Tri 0 | 53", EXP_TRI_0_53);

      -- Tri 1 | 0 and Tri 1 | 1 (full 49-row triangles with x_shift=0 and x_shift=1)
      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8000E800A40020", x"00400000FFFC7878",
                                    x"00220000FFFF6666", x"002200000000E8BA"), "Tri 1 | 0");
      verify_span8("Tri 1 | 0", EXP_TRI_1_0);

      fill_span_sentinel(x"55555555");
      run_dpl(build_snapper_tri_dpl(x"0C8000E800A40020", x"00410000FFFC7878",
                                    x"00230000FFFF6666", x"002300000000E8BA"), "Tri 1 | 1");
      verify_span8("Tri 1 | 1", EXP_TRI_1_1);

      -- ------------------------------------------------------------------
      -- 4. 16-bit RGBA5551 + Z-buffer span readback (color 0x00..0x3F & depth 0x40..0x7F)
      -- ------------------------------------------------------------------
      fill_span_sentinel(x"AAAAAAAA");
      run_dpl(CMDS_16B_Z, "16-bit + Z rect");

      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      cspan0 := unsigned(reg_val(27 downto 24));
      cspan1 := unsigned(reg_val(23 downto 20));
      zspan0 := unsigned(reg_val(19 downto 16));
      zspan1 := unsigned(reg_val(15 downto 12));
      assert cspan0 = x"2" and cspan1 = x"A"
         report "16-bit + Z cspan mismatch: got " & to_hstring(reg_val)
         severity failure;
      assert zspan0 = x"2" and zspan1 = x"A"
         report "16-bit + Z zspan mismatch: got " & to_hstring(reg_val)
         severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
      -- Color chunk 0 (row 0, 8 RGBA5551 pixels of 0xF83F with cvg=7 -> hb=0xFF)
      span_read(0, reg_val);
      assert reg_val = x"F83FF83F" report "16-bit color slot 0 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(1, reg_val);
      assert reg_val = x"F83FF83F" report "16-bit color slot 0 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(2, reg_val);
      assert reg_val = x"000000FF" report "16-bit color slot 0 Cvg mismatch: " & to_hstring(reg_val) severity failure;
      -- Color chunk 2 (addr 0x10) untouched -> remains 0xAAAAAAAA
      span_read(16, reg_val);
      assert reg_val = x"AAAAAAAA" report "16-bit color chunk 2 should be untouched: " & to_hstring(reg_val) severity failure;

      -- Depth chunk 0 (addr 0x40..0x47) populated with exact compressed primZ=0x1234, dzPixEnc=5 (0x0919, hb=0x55)
      span_read(16#40#, reg_val);
      assert reg_val = x"09190919" report "Z span slot 0 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16#41#, reg_val);
      assert reg_val = x"09190919" report "Z span slot 0 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16#42#, reg_val);
      assert reg_val = x"00000055" report "Z span slot 0 Cvg/Zhb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16#43#, reg_val);
      assert reg_val = x"00000000" report "Z span col 3 should be 0: " & to_hstring(reg_val) severity failure;
      span_read(16#44#, reg_val);
      assert reg_val = x"09190919" report "Z span slot 1 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16#46#, reg_val);
      assert reg_val = x"00000055" report "Z span slot 1 Cvg/Zhb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16#50#, reg_val);
      assert reg_val = x"AAAAAAAA" report "Z span chunk 2 should be untouched: " & to_hstring(reg_val) severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");

      -- ------------------------------------------------------------------
      -- 5. Two-row same-16B-block Fill-mode regression (per-scanline commit)
      -- ------------------------------------------------------------------
      fill_span_sentinel(x"55555555");
      run_dpl(CMDS_FILL_SAME_BLK, "Fill 2-row same 16B block");

      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val(27 downto 20) = x"2A"
         report "Fill same-block cspan mismatch (expected 2 chunks = 0x2A): got " & to_hstring(reg_val)
         severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
      -- Chunk 0 (row 0 written to upper 64-bit half = slot 0; lower half = slot 1 holds previous staging residual 0xF83F)
      span_read(0, reg_val);
      assert reg_val = x"12355678" report "Fill same-block chunk 0 slot 0 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(1, reg_val);
      assert reg_val = x"12355678" report "Fill same-block chunk 0 slot 0 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(2, reg_val);
      assert reg_val = x"000000CC" report "Fill same-block chunk 0 slot 0 hb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(4, reg_val);
      assert reg_val = x"F83FF83F" report "Fill same-block chunk 0 slot 1 A residual mismatch: " & to_hstring(reg_val) severity failure;
      -- Chunk 1 (row 1 written to lower 64-bit half = slot 3; upper half = slot 2 retains row 0's 0x12355678)
      span_read(8, reg_val);
      assert reg_val = x"12355678" report "Fill same-block chunk 1 slot 2 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(12, reg_val);
      assert reg_val = x"12355678" report "Fill same-block chunk 1 slot 3 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(13, reg_val);
      assert reg_val = x"12355678" report "Fill same-block chunk 1 slot 3 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(14, reg_val);
      assert reg_val = x"000000CC" report "Fill same-block chunk 1 slot 3 hb mismatch: " & to_hstring(reg_val) severity failure;
      -- Chunk 2 (addr 16) untouched -> remains sentinel
      span_read(16, reg_val);
      assert reg_val = x"55555555" report "Fill same-block chunk 2 should be untouched: " & to_hstring(reg_val) severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");

      -- ------------------------------------------------------------------
      -- 6. 8-bit 1-cycle packing & Copy-mode 2-row same-16B-block capture
      -- ------------------------------------------------------------------
      fill_span_sentinel(x"55555555");
      run_dpl(CMDS_8B_1C, "8-bit 1-cycle rect");

      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val(27 downto 20) = x"19"
         report "8-bit 1-cycle cspan mismatch (expected 1 chunk = 0x19): got " & to_hstring(reg_val)
         severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
      span_read(0, reg_val);
      assert reg_val = x"A43DA43D" report "8-bit slot 0 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(1, reg_val);
      assert reg_val = x"A43DA43D" report "8-bit slot 0 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(2, reg_val);
      assert reg_val = x"000000FF" report "8-bit slot 0 hb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(4, reg_val);
      assert reg_val = x"A43DA43D" report "8-bit slot 1 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(6, reg_val);
      assert reg_val = x"000000FF" report "8-bit slot 1 hb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(8, reg_val);
      assert reg_val = x"55555555" report "8-bit chunk 1 should be untouched: " & to_hstring(reg_val) severity failure;
      cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");

      rdp_mem_write_u64_be(TEX_BASE + 0, x"1123456789ABCDEF");
      rdp_mem_write_u64_be(TEX_BASE + 8, x"0102030405060708");
      fill_span_sentinel(x"55555555");
      run_dpl(CMDS_COPY_SAME_BLK, "Copy 2-row same 16B block");

      cpu_read32(ADDR_DPS_TEST_MODE, reg_val);
      assert reg_val(27 downto 20) = x"2A"
         report "Copy same-block cspan mismatch (expected 2 chunks = 0x2A): got " & to_hstring(reg_val)
         severity failure;

      cpu_write32(ADDR_DPS_TEST_MODE, x"00000001");
      -- Chunk 0: row 0 in slot 0 (odd bytes 23,67,AB,EF all LSB=1 -> hb=0xFF); slot 1 retains 8-bit residual 0xA43DA43D
      span_read(0, reg_val);
      assert reg_val = x"11234567" report "Copy same-block chunk 0 slot 0 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(1, reg_val);
      assert reg_val = x"89ABCDEF" report "Copy same-block chunk 0 slot 0 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(2, reg_val);
      assert reg_val = x"000000FF" report "Copy same-block chunk 0 slot 0 hb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(4, reg_val);
      assert reg_val = x"A43DA43D" report "Copy same-block chunk 0 slot 1 A residual mismatch: " & to_hstring(reg_val) severity failure;
      -- Chunk 1: row 1 in slot 3 (odd bytes 02,04,06,08 all LSB=0 -> hb=0x00); slot 2 retains row 0
      span_read(8, reg_val);
      assert reg_val = x"11234567" report "Copy same-block chunk 1 slot 2 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(12, reg_val);
      assert reg_val = x"01020304" report "Copy same-block chunk 1 slot 3 A mismatch: " & to_hstring(reg_val) severity failure;
      span_read(13, reg_val);
      assert reg_val = x"05060708" report "Copy same-block chunk 1 slot 3 B mismatch: " & to_hstring(reg_val) severity failure;
      span_read(14, reg_val);
      assert reg_val = x"00000000" report "Copy same-block chunk 1 slot 3 hb mismatch: " & to_hstring(reg_val) severity failure;
      span_read(16, reg_val);
      assert reg_val = x"55555555" report "Copy same-block chunk 2 should be untouched: " & to_hstring(reg_val) severity failure;
      cpu_write32(ADDR_DPS_TEST_MODE, x"00000000");

      report "PASS: tb_rdp_span_test";
      std.env.stop;
   end process;

end architecture sim;
