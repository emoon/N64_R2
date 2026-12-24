-- Regression testbench for top-level RDP DPC performance counters and status flags (#19):
-- 1. Idle baseline: DPC_CLOCK advances while BUFBUSY/PIPEBUSY/TMEM stay 0;
--    DP_STATUS reports CBUF_READY=1 and BUFFER_BUSY=0.
-- 2. Active 1-cycle FillRectangle rendering: verifies real BUFBUSY/PIPEBUSY cycle counting
--    (non-zero, > 1), DP_STATUS.PIPE_BUSY=1 and DP_STATUS.BUFFER_BUSY=0 during the run
--    (commits b8b7eef and 6988c28), persistence across SyncFull, selective DP_STATUS
--    counter clear bits (6..9), and end-to-end RDRAM framebuffer pixel writeback.
-- 3. TMEM load activity: LOAD_TILE increments DPC_TMEM, persists across SyncFull, and
--    clears via DP_STATUS bit 6.
-- 4. CICTYPE gating: DPC_CLOCK ticks on CIC-6103 (not gated by CICTYPE(2)), stays 0 on
--    CIC-6105/7105 while BUFBUSY and PIPEBUSY remain ungated during fill-mode rendering.
-- 5. 16-bit RGBA5551 imageRead=1 render: exercises WAITFBDATA RDRAM/SDRAM9 readback and
--    9th-bit coverage writeback via rdp_mem_responder while checking DPC counters.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pRDP.all;
use work.rdp_tb_pkg.all;

entity tb_rdp_dpc is
end entity tb_rdp_dpc;

architecture sim of tb_rdp_dpc is
   constant CMD_BASE : natural := 16#00000#;
   constant FB_BASE  : natural := 16#10000#;
   constant TEX_BASE : natural := 16#20000#;

   signal clk1x              : std_logic := '0';
   signal clk2x              : std_logic := '0';
   signal reset              : std_logic := '1';
   signal ss_reset           : std_logic := '1';
   signal cictype            : std_logic_vector(3 downto 0) := CIC_6102;

   signal command_error      : std_logic;
   signal errorCombine       : std_logic;
   signal error_combineAlpha : std_logic;
   signal error_texMode      : std_logic;
   signal error_drawMode     : std_logic;
   signal error_RDPMEMMUX    : std_logic;
   signal irq_out            : std_logic;
   signal sync_count         : natural := 0;

   signal bus_addr           : unsigned(19 downto 0) := (others => '0');
   signal bus_dataWrite      : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_read           : std_logic := '0';
   signal bus_write          : std_logic := '0';
   signal bus_dataRead       : std_logic_vector(31 downto 0);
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

         CICTYPE             => cictype,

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
         bus_dataRead        => bus_dataRead,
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

   -- Fail immediately if any internal RDP error flag asserts after reset,
   -- and latch every 1-cycle SyncFull irq_out pulse so MMIO polling cannot miss it.
   error_monitor : process (clk1x)
   begin
      if rising_edge(clk1x) then
         if reset = '1' then
            sync_count <= 0;
         else
            if irq_out = '1' then
               sync_count <= sync_count + 1;
            end if;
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
      variable reg_val        : std_logic_vector(31 downto 0);
      variable clk_val        : natural;
      variable clk_after      : natural;
      variable buf_val        : natural;
      variable buf_after      : natural;
      variable pipe_val       : natural;
      variable pipe_after     : natural;
      variable tmem_val       : natural;
      variable mid_status     : std_logic_vector(31 downto 0);
      variable mid_buf        : natural;
      variable mid_pipe       : natural;
      variable sync_before    : natural;
      variable saw_pipe_run   : boolean;
      variable saw_mid_counts : boolean;
      variable px_in          : std_logic_vector(31 downto 0);
      variable px_out         : std_logic_vector(31 downto 0);
      variable px16_in        : std_logic_vector(15 downto 0);
      variable px16_row2      : std_logic_vector(15 downto 0);
      variable px16_out       : std_logic_vector(15 downto 0);
      variable cvg9_bits      : std_logic_vector(1 downto 0);

      -- 1-cycle 16x16 RGBA32 primitive-color FillRectangle + SyncFull
      constant CMDS_1C_RECT : rdp_cmd_array_t(0 to 6) := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 32 - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, 32 * 4, 32 * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_1 or x"0000C0", x"00000000"), -- 1-cycle, rgbDitherSel=off
         3 => rdp_cmd_set_combine_1c(15, 15, 31, 3, 7, 7, 7, 6), -- RGB=PRIM, A=1
         4 => rdp_cmd_set_prim_color(x"112233FF"),
         5 => rdp_cmd_fill_rect(0, 0, 16 * 4, 16 * 4),
         6 => rdp_cmd_sync_full
      );

      -- TMEM load (16x4 RGBA16) + SyncFull
      constant CMDS_TMEM_LOAD : rdp_cmd_array_t(0 to 3) := (
         0 => rdp_cmd_set_texture_image(FORMAT_RGBA, SIZE_16BIT, 16 - 1, TEX_BASE),
         1 => rdp_cmd_set_tile(FORMAT_RGBA, SIZE_16BIT, 4, 0, 0),
         2 => rdp_cmd_load_tile(0, 0, 0, 15 * 4, 3 * 4),
         3 => rdp_cmd_sync_full
      );

      -- Fill-mode 8x4 RGBA32 FillRectangle + SyncFull (tests fillWrite path & CIC-6105)
      constant CMDS_FILL_RECT : rdp_cmd_array_t(0 to 5) := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_32BIT, 32 - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, 32 * 4, 32 * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3 => rdp_cmd_set_fill_color(x"DEADBEEF"),
         4 => rdp_cmd_fill_rect(0, 0, 7 * 4, 3 * 4),
         5 => rdp_cmd_sync_full
      );

      -- 1-cycle 8x4 RGBA5551 FillRectangle with imageRead=1 and cvgDest="11" (SAVE)
      -- so both RDRAM FB bit-0 and SDRAM 9th-bit coverage are read back and preserved by the DUT.
      constant CMDS_16B_IMRD : rdp_cmd_array_t(0 to 6) := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, 16 - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, 16 * 4, 16 * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_1 or x"0000C0", x"00000340"), -- cvgDest=11, imageRead=1
         3 => rdp_cmd_set_combine_1c(15, 15, 31, 3, 7, 7, 7, 6),          -- RGB=PRIM, A=1
         4 => rdp_cmd_set_prim_color(x"F800F8FF"),                        -- R=31, G=0, B=31 -> 0xF83E | cvg(2)
         5 => rdp_cmd_fill_rect(0, 0, 8 * 4, 4 * 4),
         6 => rdp_cmd_sync_full
      );

      procedure read_reg(addr : unsigned(19 downto 0); variable v : out std_logic_vector(31 downto 0)) is
      begin
         rdp_bus_read(clk1x, clk2x, bus_addr, bus_read, bus_write, bus_done, bus_dataRead, addr, v);
      end procedure;

      procedure write_reg(addr : unsigned(19 downto 0); v : std_logic_vector(31 downto 0)) is
      begin
         rdp_bus_write(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done, addr, v);
      end procedure;

      procedure read_counter(addr : unsigned(19 downto 0); variable n : out natural) is
         variable raw : std_logic_vector(31 downto 0);
      begin
         read_reg(addr, raw);
         n := to_integer(unsigned(raw(23 downto 0)));
      end procedure;
   begin
      cictype <= CIC_6102;
      rdp_reset(clk1x, clk2x, reset, ss_reset);

      --------------------------------------------------------------------------
      -- Test 1: Idle baseline and DPC_STATUS clear bits
      --------------------------------------------------------------------------
      rdp_tick(clk1x, clk2x, 16);

      read_reg(DPC_REG_STATUS, reg_val);
      assert reg_val(DPC_STAT_BIT_CBUF_READY) = '1'
         report "T1: expected DP_STATUS.CBUF_READY=1 after reset" severity error;
      assert reg_val(DPC_STAT_BIT_BUF_BUSY) = '0'
         report "T1: expected DP_STATUS.BUFFER_BUSY=0 while idle" severity error;
      assert reg_val(DPC_STAT_BIT_PIPE_BUSY) = '0'
         report "T1: expected DP_STATUS.PIPE_BUSY=0 while idle" severity error;
      assert reg_val(DPC_STAT_BIT_TMEM_BUSY) = '0'
         report "T1: expected DP_STATUS.TMEM_BUSY=0 while idle" severity error;

      read_counter(DPC_REG_CLOCK, clk_val);
      read_counter(DPC_REG_BUFBUSY, buf_val);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      read_counter(DPC_REG_TMEM, tmem_val);
      assert clk_val >= 16
         report "T1: expected DPC_CLOCK >= 16 on CIC-6102, got " & integer'image(clk_val) severity error;
      assert buf_val = 0 and pipe_val = 0 and tmem_val = 0
         report "T1: expected BUFBUSY/PIPEBUSY/TMEM = 0 while idle" severity error;

      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_CLOCK);
      read_counter(DPC_REG_CLOCK, clk_after);
      assert clk_after < clk_val
         report "T1: expected CLR_CLOCK to reset DPC_CLOCK" severity error;

      --------------------------------------------------------------------------
      -- Test 2: 1-cycle 16x16 render — live DP_STATUS flags, BUFBUSY/PIPEBUSY
      -- counters, persistence across SyncFull, selective clears, and FB output
      --------------------------------------------------------------------------
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      sync_before := sync_count;
      rdp_mem_write_cmds(CMD_BASE, CMDS_1C_RECT);
      rdp_submit_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                      CMD_BASE, CMDS_1C_RECT'length);

      -- Poll DP_STATUS throughout the entire run until SyncFull fires to guard both
      -- b8b7eef (PIPE_BUSY=1 and live counters > 1) and 6988c28 (BUFFER_BUSY stays 0
      -- across command fetch, rasterization, and framebuffer write-drain phases).
      saw_pipe_run   := false;
      saw_mid_counts := false;
      for step in 1 to 2000 loop
         if sync_count > sync_before then
            exit;
         end if;
         read_reg(DPC_REG_STATUS, mid_status);
         assert mid_status(DPC_STAT_BIT_BUF_BUSY) = '0'
            report "T2: DP_STATUS.BUFFER_BUSY must remain 0 during render (6988c28), status=0x" &
                   to_hstring(mid_status)
            severity error;
         if mid_status(DPC_STAT_BIT_PIPE_BUSY) = '1' then
            saw_pipe_run := true;
         end if;
         if not saw_mid_counts then
            read_counter(DPC_REG_BUFBUSY, mid_buf);
            read_counter(DPC_REG_PIPEBUSY, mid_pipe);
            if mid_buf > 1 and mid_pipe > 1 then
               saw_mid_counts := true;
            end if;
         end if;
      end loop;
      assert sync_count = sync_before + 1
         report "T2: timed out waiting for SyncFull irq_out" severity failure;
      assert saw_pipe_run
         report "T2: expected DP_STATUS.PIPE_BUSY=1 during active render" severity error;
      assert saw_mid_counts
         report "T2: expected live BUFBUSY/PIPEBUSY > 1 mid-render" severity error;

      -- Post-SyncFull: counters must be non-zero, realistic, and NOT cleared by SyncFull
      read_counter(DPC_REG_CLOCK, clk_val);
      read_counter(DPC_REG_BUFBUSY, buf_val);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      read_reg(DPC_REG_STATUS, reg_val);

      assert reg_val(DPC_STAT_BIT_PIPE_BUSY) = '0'
         report "T2: expected DP_STATUS.PIPE_BUSY=0 after SyncFull" severity error;
      assert reg_val(DPC_STAT_BIT_START_GCLK) = '0'
         report "T2: expected DP_STATUS.START_GCLK=0 after SyncFull" severity error;
      assert reg_val(DPC_STAT_BIT_BUF_BUSY) = '0'
         report "T2: expected DP_STATUS.BUFFER_BUSY=0 after SyncFull" severity error;
      assert reg_val(DPC_STAT_BIT_DMA_BUSY) = '0'
         report "T2: expected DP_STATUS.DMA_BUSY=0 after SyncFull" severity error;

      assert pipe_val >= 256
         report "T2: expected DPC_PIPEBUSY >= 256 for 16x16 1-cycle rect, got " &
                integer'image(pipe_val) severity error;
      assert buf_val >= 256
         report "T2: expected DPC_BUFBUSY >= 256 for 16x16 1-cycle rect, got " &
                integer'image(buf_val) severity error;
      assert buf_val <= clk_val and pipe_val <= clk_val
         report "T2: expected BUFBUSY (" & integer'image(buf_val) & ") and PIPEBUSY (" &
                integer'image(pipe_val) & ") <= CLOCK (" & integer'image(clk_val) & ")"
         severity error;

      -- Idle cycles after SyncFull: BUFBUSY and PIPEBUSY must freeze while CLOCK advances
      rdp_tick(clk1x, clk2x, 20);
      read_counter(DPC_REG_CLOCK, clk_after);
      read_counter(DPC_REG_BUFBUSY, buf_after);
      read_counter(DPC_REG_PIPEBUSY, pipe_after);
      assert clk_after > clk_val
         report "T2: expected DPC_CLOCK to keep advancing while idle" severity error;
      assert buf_after = buf_val and pipe_after = pipe_val
         report "T2: expected BUFBUSY/PIPEBUSY to hold steady after SyncFull" severity error;

      -- Verify RDRAM framebuffer writeback from the 1-cycle FillRectangle
      px_in  := rdp_mem_read_u32_be(FB_BASE + (7 * 32 + 7) * 4);
      px_out := rdp_mem_read_u32_be(FB_BASE + (7 * 32 + 16) * 4);
      assert px_in(31 downto 8) = x"112233"
         report "T2: expected FB pixel (7,7) RGB=0x112233, got 0x" & to_hstring(px_in)
         severity error;
      assert px_out = x"00000000"
         report "T2: expected outside FB pixel (16,7) = 0x00000000, got 0x" & to_hstring(px_out)
         severity error;

      -- Selective clear bits: bit 8 clears BUFBUSY only, bit 7 clears PIPEBUSY only
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_BUF);
      read_counter(DPC_REG_BUFBUSY, buf_val);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      assert buf_val = 0
         report "T2: expected CLR_BUF to zero DPC_BUFBUSY, got " & integer'image(buf_val) severity error;
      assert pipe_val = pipe_after
         report "T2: expected CLR_BUF not to affect DPC_PIPEBUSY" severity error;

      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_PIPE);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      assert pipe_val = 0
         report "T2: expected CLR_PIPE to zero DPC_PIPEBUSY, got " & integer'image(pipe_val) severity error;

      --------------------------------------------------------------------------
      -- Test 3: TMEM load increments DPC_TMEM, persists across SyncFull, clears on bit 6
      --------------------------------------------------------------------------
      for i in 0 to 63 loop
         rdp_mem_write_u16_be(TEX_BASE + i * 2, std_logic_vector(to_unsigned(16#A000# + i, 16)));
      end loop;
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      rdp_run_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                   irq_out, CMD_BASE, CMDS_TMEM_LOAD, "T3_tmem", 5000);

      read_counter(DPC_REG_TMEM, tmem_val);
      assert tmem_val > 0
         report "T3: expected DPC_TMEM > 0 after LOAD_TILE, got 0" severity error;

      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_TMEM);
      read_counter(DPC_REG_TMEM, tmem_val);
      assert tmem_val = 0
         report "T3: expected CLR_TMEM to zero DPC_TMEM, got " & integer'image(tmem_val) severity error;

      --------------------------------------------------------------------------
      -- Test 4: CICTYPE gating — CIC-6103 advances DPC_CLOCK; CIC-6105/7105 hold
      -- DPC_CLOCK at 0 while BUFBUSY and PIPEBUSY remain ungated (#19 / b8b7eef)
      --------------------------------------------------------------------------
      cictype <= CIC_6103;
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      rdp_tick(clk1x, clk2x, 16);
      read_counter(DPC_REG_CLOCK, clk_val);
      assert clk_val >= 16
         report "T4: expected DPC_CLOCK >= 16 on CIC-6103, got " & integer'image(clk_val) severity error;

      cictype <= CIC_6105;
      rdp_mem_clear_range(FB_BASE, 32 * 8 * 4);
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      rdp_run_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                   irq_out, CMD_BASE, CMDS_FILL_RECT, "T4_cic6105_fill", 5000);

      read_counter(DPC_REG_CLOCK, clk_val);
      read_counter(DPC_REG_BUFBUSY, buf_val);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      assert clk_val = 0
         report "T4: expected DPC_CLOCK=0 on CIC-6105, got " & integer'image(clk_val) severity error;
      assert buf_val > 0 and pipe_val > 0
         report "T4: expected BUFBUSY and PIPEBUSY ungated on CIC-6105, got buf=" &
                integer'image(buf_val) & " pipe=" & integer'image(pipe_val)
         severity error;

      -- Verify fill-mode RDRAM writeback on interior and exterior pixels
      px_in  := rdp_mem_read_u32_be(FB_BASE + (2 * 32 + 5) * 4);
      px_out := rdp_mem_read_u32_be(FB_BASE + (2 * 32 + 8) * 4);
      assert px_in = x"DEADBEEF"
         report "T4: expected fill-mode pixel (5,2)=0xDEADBEEF, got 0x" & to_hstring(px_in)
         severity error;
      assert px_out = x"00000000"
         report "T4: expected outside pixel (8,2)=0x00000000, got 0x" & to_hstring(px_out)
         severity error;

      cictype <= CIC_7105;
      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      rdp_tick(clk1x, clk2x, 16);
      read_counter(DPC_REG_CLOCK, clk_val);
      assert clk_val = 0
         report "T4: expected DPC_CLOCK=0 on CIC-7105, got " & integer'image(clk_val) severity error;

      --------------------------------------------------------------------------
      -- Test 5: 16-bit RGBA5551 imageRead=1 + cvgDest="11" (SAVE) — proves both
      -- RDRAM FB readback and multi-row SDRAM 9th-bit read/RMW through the DUT
      --------------------------------------------------------------------------
      cictype <= CIC_6102;
      rdp_mem_clear_range(FB_BASE, 16 * 8 * 2);

      -- Verify zero-length clear at an odd address does not clobber pixel 0's 9th bits
      rdp_mem_write_pixel9_bits(FB_BASE, "11");
      rdp_mem_clear_range(FB_BASE + 1, 0);
      assert rdp_mem_read_pixel9_bits(FB_BASE) = "11"
         report "T5: zero-length clear at odd address clobbered pixel (0,0) 9th bits" severity error;

      -- Seed distinct RDRAM LSB (cvg bit 2) and SDRAM9 pairs across successive rows:
      --   (3,1) inside rect: RDRAM LSB=1, 9th bits="10" -> must preserve 0xF83F and "10"
      --   (5,2) inside rect: RDRAM LSB=0, 9th bits="01" -> must preserve 0xF83E and "01"
      --   (9,1) outside rect (same 32-byte row-1 SDRAM9 word): RDRAM=0x1234, 9th bits="10" -> must survive full-word RMW
      rdp_mem_write_u16_be(FB_BASE + (1 * 16 + 3) * 2, x"0001");
      rdp_mem_write_pixel9_bits(FB_BASE + (1 * 16 + 3) * 2, "10");
      rdp_mem_write_u16_be(FB_BASE + (2 * 16 + 5) * 2, x"0000");
      rdp_mem_write_pixel9_bits(FB_BASE + (2 * 16 + 5) * 2, "01");
      rdp_mem_write_u16_be(FB_BASE + (1 * 16 + 9) * 2, x"1234");
      rdp_mem_write_pixel9_bits(FB_BASE + (1 * 16 + 9) * 2, "10");

      write_reg(DPC_REG_STATUS, DPC_STATUS_CLR_ALL_COUNTERS);
      rdp_run_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                   irq_out, CMD_BASE, CMDS_16B_IMRD, "T5_16b_imrd", 5000);

      read_counter(DPC_REG_BUFBUSY, buf_val);
      read_counter(DPC_REG_PIPEBUSY, pipe_val);
      assert buf_val > 0 and pipe_val > 0
         report "T5: expected BUFBUSY/PIPEBUSY > 0 during 16-bit imageRead render" severity error;

      px16_in   := rdp_mem_read_u16_be(FB_BASE + (1 * 16 + 3) * 2);
      px16_row2 := rdp_mem_read_u16_be(FB_BASE + (2 * 16 + 5) * 2);
      px16_out  := rdp_mem_read_u16_be(FB_BASE + (1 * 16 + 9) * 2);
      assert px16_in = x"F83F"
         report "T5: expected 16-bit pixel (3,1)=0xF83F (saved cvg bit 2=1), got 0x" & to_hstring(px16_in) severity error;
      assert px16_row2 = x"F83E"
         report "T5: expected 16-bit pixel (5,2)=0xF83E (saved cvg bit 2=0), got 0x" & to_hstring(px16_row2) severity error;
      assert px16_out = x"1234"
         report "T5: expected untouched pixel (9,1)=0x1234, got 0x" & to_hstring(px16_out) severity error;

      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + (1 * 16 + 3) * 2);
      assert cvg9_bits = "10"
         report "T5: expected preserved 9th-bit pair='10' for pixel (3,1), got " & to_string(cvg9_bits) severity error;
      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + (2 * 16 + 5) * 2);
      assert cvg9_bits = "01"
         report "T5: expected preserved 9th-bit pair='01' for pixel (5,2), got " & to_string(cvg9_bits) severity error;
      cvg9_bits := rdp_mem_read_pixel9_bits(FB_BASE + (1 * 16 + 9) * 2);
      assert cvg9_bits = "10"
         report "T5: expected neighbor 9th-bit pair='10' for pixel (9,1) to survive RMW, got " & to_string(cvg9_bits) severity error;

      report "tb_rdp_dpc: ALL TESTS PASSED";
      std.env.stop;
   end process;

end architecture sim;
