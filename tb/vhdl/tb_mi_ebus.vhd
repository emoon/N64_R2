-- Regression testbench for MI_MODE_EBUS and 9th-bit RDRAM coherence (#61).
-- Instantiates MI + memorymux + SDRamMux + RDP to verify end-to-end behavior:
-- 1. MI_MODE_EBUS register set/clear/readback and ebusMode export through memorymux.
-- 2. Snapper64 "RAM 9th Bit - CPU->CPU": writeHiddenU16 (SH + odd-byte SB) followed
--    by MI_MODE_EBUS 32-bit reads across 36 halfwords (multiple 32B SDRAM9 words).
-- 3. Direct CPU reads/writes with MI_MODE_EBUS=1 across SB/SH/SW/SD sizes and alignments,
--    verifying both 9th-bit plane and normal RDRAM coherence without neighbor clobber.
-- 4. Normal CPU writes (even/odd SB, SH, SW, SD, MI_MODE_REPEAT) + combined REPEAT+EBUS.
-- 5. Out-of-bounds RDRAM access with RAMSIZE8=0 (no alias/clobber, EBUS reads 0).
-- 6. Snapper64 "RAM 9th Bit - RDP->CPU" and CPU->RDP (FillRectangle, 1C tri, imageRead).
-- 7. Cache-line burst fills (mem_size=2/4) under MI_MODE_EBUS=1 route through RDRAM.
-- 8. FASTRAM=0 (WAITSLOW) and asymmetric RDRAM/SDRAM9 completion latencies (single mem_done).
-- 9. Live SDRamMux FIFO ordering (1-cycle Empty lag on rdp9fifo/rdp9fifoZ), atomic RMW retry
--    on intervening RDP update in the same 8B block, and bounded wait under continuous fills.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;
use work.pRDP.all;
use work.pSDRAM.all;
use work.rdp_tb_pkg.all;

entity tb_mi_ebus is
end entity tb_mi_ebus;

architecture sim of tb_mi_ebus is
   -- Physical MMIO addresses
   constant PHYS_DPC_BASE      : unsigned(31 downto 0) := x"04100000";
   constant PHYS_MI_MODE       : unsigned(31 downto 0) := x"04300000";

   -- MI_MODE write masks
   constant MI_WMODE_SET_RPT   : std_logic_vector(31 downto 0) := x"00000100";
   constant MI_WMODE_CLR_EBUS  : std_logic_vector(31 downto 0) := x"00000200";
   constant MI_WMODE_SET_EBUS  : std_logic_vector(31 downto 0) := x"00000400";
   constant MI_WMODE_CLR_DP    : std_logic_vector(31 downto 0) := x"00000800";

   -- RDRAM buffers (within rdp_tb_pkg 256 KiB backing store)
   constant CMD_BASE           : natural := 16#00001000#;
   constant CPU_BUF_BASE       : natural := 16#00002000#;
   constant FB_BASE            : natural := 16#00004000#;

   signal clk1x                : std_logic := '0';
   signal clk2x                : std_logic := '0';
   signal reset                : std_logic := '1';
   signal ss_reset             : std_logic := '1';
   signal fastram_s            : std_logic := '1';
   signal ramsize8             : std_logic := '1';
   signal rdram_lat            : positive  := 2;
   signal sdram_lat            : positive  := 2;
   signal mux_error            : std_logic;
   signal sdrammux_error       : std_logic;

   -- CPU-side memorymux signals
   signal mem_request          : std_logic := '0';
   signal mem_rnw              : std_logic := '1';
   signal mem_address          : unsigned(31 downto 0) := (others => '0');
   signal mem_req64            : std_logic := '0';
   signal mem_size             : unsigned(2 downto 0) := "001";
   signal mem_writeMask        : std_logic_vector(7 downto 0) := (others => '0');
   signal mem_dataWrite        : std_logic_vector(63 downto 0) := (others => '0');
   signal mem_dataRead         : std_logic_vector(63 downto 0);
   signal mem_done             : std_logic;

   -- Transaction monitors
   signal rdram_req_seen       : std_logic := '0';
   signal rdram_req_burst_seen : unsigned(9 downto 0) := (others => '0');
   signal sdram9_req_seen      : std_logic := '0';
   signal rmw_retry_seen       : std_logic := '0';
   signal clear_monitors       : std_logic := '0';
   signal rdram_done_cnt       : natural := 0;
   signal sdram9_done_cnt      : natural := 0;

   -- memorymux <-> RDRAM model signals
   signal mux_rdram_request    : std_logic;
   signal mux_rdram_rnw        : std_logic;
   signal mux_rdram_address    : unsigned(27 downto 0);
   signal mux_rdram_burstcount : unsigned(9 downto 0);
   signal mux_rdram_writeMask  : std_logic_vector(7 downto 0);
   signal mux_rdram_dataWrite  : std_logic_vector(63 downto 0);
   signal mux_rdram_done       : std_logic := '0';
   signal mux_rdram_dataRead   : std_logic_vector(63 downto 0) := (others => '0');

   -- memorymux <-> MI signals
   signal clearRepeat          : std_logic;
   signal repeatCount          : unsigned(6 downto 0);
   signal repeatOn             : std_logic;
   signal ebusMode             : std_logic;
   signal bus_MI_addr          : unsigned(19 downto 0);
   signal bus_MI_dataWrite     : std_logic_vector(31 downto 0);
   signal bus_MI_read          : std_logic;
   signal bus_MI_write         : std_logic;
   signal bus_MI_dataRead      : std_logic_vector(31 downto 0);
   signal bus_MI_done          : std_logic;

   -- memorymux <-> RDP signals
   signal bus_RDP_addr         : unsigned(19 downto 0);
   signal bus_RDP_dps          : std_logic;
   signal bus_RDP_dataWrite    : std_logic_vector(31 downto 0);
   signal bus_RDP_read         : std_logic;
   signal bus_RDP_write        : std_logic;
   signal bus_RDP_dataRead     : std_logic_vector(31 downto 0);
   signal bus_RDP_done         : std_logic;
   signal rdp_irq              : std_logic;

   -- RDP <-> RDRAM responder signals
   signal rdp_rdram_request    : std_logic;
   signal rdp_rdram_address    : unsigned(27 downto 0);
   signal rdp_rdram_burstcount : unsigned(9 downto 0);
   signal rdp_rdram_granted    : std_logic;
   signal rdp_rdram_done       : std_logic;
   signal rdp_ddr3_DOUT        : std_logic_vector(63 downto 0);
   signal rdp_ddr3_DOUT_READY  : std_logic;

   signal fifoout_Din          : std_logic_vector(91 downto 0);
   signal fifoout_Wr           : std_logic;
   signal fifoout_nearfull     : std_logic;
   signal fifoout_empty        : std_logic;

   signal fifooutZ_Din         : std_logic_vector(91 downto 0);
   signal fifooutZ_Wr          : std_logic;
   signal fifooutZ_nearfull    : std_logic;
   signal fifooutZ_empty       : std_logic;

   -- SDRamMux signals (shared by memorymux and RDP)
   signal sdram_ena            : std_logic;
   signal sdram_rnw            : std_logic;
   signal sdram_Adr            : std_logic_vector(26 downto 0);
   signal sdram_be             : std_logic_vector(3 downto 0);
   signal sdram_dataWrite      : std_logic_vector(31 downto 0);
   signal sdram_reqprocessed   : std_logic := '0';
   signal sdram_done           : std_logic := '0';
   signal sdram_dataRead       : std_logic_vector(31 downto 0) := (others => '0');

   signal sdramMux_request     : tSDRAMSingle := (others => '0');
   signal sdramMux_rnw         : tSDRAMSingle := (others => '0');
   signal sdramMux_address     : tSDRAMReqAddr := (others => (others => '0'));
   signal sdramMux_burstcount  : tSDRAMBurstcount := (others => (others => '0'));
   signal sdramMux_writeMask   : tSDRAMBwriteMask := (others => (others => '0'));
   signal sdramMux_dataWrite   : tSDRAMBwriteData := (others => (others => '0'));
   signal sdramMux_granted     : tSDRAMSingle;
   signal sdramMux_done        : tSDRAMSingle;
   signal sdramMux_dataRead    : std_logic_vector(31 downto 0);
   signal memmux_sdram9_rmw    : std_logic;
   signal memmux_sdram9_retry  : std_logic;

   signal rdp9fifo_Din         : std_logic_vector(53 downto 0);
   signal rdp9fifo_Wr          : std_logic;
   signal rdp9fifo_nearfull    : std_logic;
   signal rdp9fifo_empty       : std_logic;

   signal rdp9fifoZ_Din        : std_logic_vector(49 downto 0);
   signal rdp9fifoZ_Wr         : std_logic;
   signal rdp9fifoZ_nearfull   : std_logic;
   signal rdp9fifoZ_empty      : std_logic;

   -- TB injection mux for live SDRamMux FIFO concurrency tests (T9)
   signal inj_fifo_wr          : std_logic := '0';
   signal inj_fifo_din         : std_logic_vector(53 downto 0) := (others => '0');
   signal inj_fifoZ_wr         : std_logic := '0';
   signal inj_fifoZ_din        : std_logic_vector(49 downto 0) := (others => '0');
   signal mux_rdp9fifo_Wr      : std_logic;
   signal mux_rdp9fifo_Din     : std_logic_vector(53 downto 0);
   signal mux_rdp9fifoZ_Wr     : std_logic;
   signal mux_rdp9fifoZ_Din    : std_logic_vector(49 downto 0);

begin

   mux_rdp9fifo_Wr   <= inj_fifo_wr  or rdp9fifo_Wr;
   mux_rdp9fifo_Din  <= inj_fifo_din when inj_fifo_wr = '1' else rdp9fifo_Din;
   mux_rdp9fifoZ_Wr  <= inj_fifoZ_wr or rdp9fifoZ_Wr;
   mux_rdp9fifoZ_Din <= inj_fifoZ_din when inj_fifoZ_wr = '1' else rdp9fifoZ_Din;

   dut_mi : entity work.MI
      port map (
         clk1x         => clk1x,
         ce            => '1',
         reset         => reset,
         irq_in        => rdp_irq & "00000",
         irq_out       => open,
         clearRepeat   => clearRepeat,
         repeatCount   => repeatCount,
         repeatOn      => repeatOn,
         ebusMode      => ebusMode,
         upperMode     => open,
         bus_addr      => bus_MI_addr,
         bus_dataWrite => bus_MI_dataWrite,
         bus_read      => bus_MI_read,
         bus_write     => bus_MI_write,
         bus_dataRead  => bus_MI_dataRead,
         bus_done      => bus_MI_done,
         SS_reset      => ss_reset,
         SS_DataWrite  => (others => '0'),
         SS_wren       => '0',
         SS_rden       => '0',
         SS_DataRead   => open,
         SS_idle       => open
      );

   dut_mux : entity work.memorymux
      port map (
         clk1x                => clk1x,
         ce                   => '1',
         reset                => reset,
         FASTBUS              => '1',
         FASTRAM              => fastram_s,
         RAMSIZE8             => ramsize8,
         error                => mux_error,
         mem_request          => mem_request,
         mem_rnw              => mem_rnw,
         mem_address          => mem_address,
         mem_req64            => mem_req64,
         mem_size             => mem_size,
         mem_writeMask        => mem_writeMask,
         mem_dataWrite        => mem_dataWrite,
         mem_dataRead         => mem_dataRead,
         mem_done             => mem_done,
         rdram_request        => mux_rdram_request,
         rdram_rnw            => mux_rdram_rnw,
         rdram_address        => mux_rdram_address,
         rdram_burstcount     => mux_rdram_burstcount,
         rdram_writeMask      => mux_rdram_writeMask,
         rdram_dataWrite      => mux_rdram_dataWrite,
         rdram_done           => mux_rdram_done,
         rdram_dataRead       => mux_rdram_dataRead,
         sdram9_request       => sdramMux_request(SDRAMMUX_MEMMUX),
         sdram9_rnw           => sdramMux_rnw(SDRAMMUX_MEMMUX),
         sdram9_address       => sdramMux_address(SDRAMMUX_MEMMUX),
         sdram9_burstcount    => sdramMux_burstcount(SDRAMMUX_MEMMUX),
         sdram9_writeMask     => sdramMux_writeMask(SDRAMMUX_MEMMUX),
         sdram9_dataWrite     => sdramMux_dataWrite(SDRAMMUX_MEMMUX),
         sdram9_rmw           => memmux_sdram9_rmw,
         sdram9_rmw_retry     => memmux_sdram9_retry,
         sdram9_done          => sdramMux_done(SDRAMMUX_MEMMUX),
         sdram9_dataRead      => sdramMux_dataRead,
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
         clearRepeat          => clearRepeat,
         bus_MI_addr          => bus_MI_addr,
         bus_MI_dataWrite     => bus_MI_dataWrite,
         bus_MI_read          => bus_MI_read,
         bus_MI_write         => bus_MI_write,
         bus_MI_dataRead      => bus_MI_dataRead,
         bus_MI_done          => bus_MI_done,
         repeatCount          => repeatCount,
         repeatOn             => repeatOn,
         ebusMode             => ebusMode,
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

   dut_sdrammux : entity work.SDRamMux
      generic map (
         FASTSIM => '1'
      )
      port map (
         clk1x               => clk1x,
         reset               => reset,
         ss_reset            => '0',
         error               => sdrammux_error,
         isIdle              => open,
         debug               => open,
         sdram_ena           => sdram_ena,
         sdram_rnw           => sdram_rnw,
         sdram_Adr           => sdram_Adr,
         sdram_be            => sdram_be,
         sdram_dataWrite     => sdram_dataWrite,
         sdram_reqprocessed  => sdram_reqprocessed,
         sdram_done          => sdram_done,
         sdram_dataRead      => sdram_dataRead,
         sdramMux_request    => sdramMux_request,
         sdramMux_rnw        => sdramMux_rnw,
         sdramMux_address    => sdramMux_address,
         sdramMux_burstcount => sdramMux_burstcount,
         sdramMux_writeMask  => sdramMux_writeMask,
         sdramMux_dataWrite  => sdramMux_dataWrite,
         sdramMux_granted    => sdramMux_granted,
         sdramMux_done       => sdramMux_done,
         sdramMux_dataRead   => sdramMux_dataRead,
         memmux_rmw          => memmux_sdram9_rmw,
         memmux_rmw_retry    => memmux_sdram9_retry,
         romcopy_dataNew     => '0',
         romcopy_dataRead    => (others => '0'),
         romcopy_active      => '0',
         romcopy_nearFull    => open,
         rdp9fifo_Din        => mux_rdp9fifo_Din,
         rdp9fifo_Wr         => mux_rdp9fifo_Wr,
         rdp9fifo_nearfull   => rdp9fifo_nearfull,
         rdp9fifo_empty      => rdp9fifo_empty,
         rdp9fifoZ_Din       => mux_rdp9fifoZ_Din,
         rdp9fifoZ_Wr        => mux_rdp9fifoZ_Wr,
         rdp9fifoZ_nearfull  => rdp9fifoZ_nearfull,
         rdp9fifoZ_empty     => rdp9fifoZ_empty
      );

   dut_rdp : entity work.RDP
      port map (
         clk1x               => clk1x,
         clk2x               => clk2x,
         ce                  => '1',
         reset               => reset,
         command_error       => open,
         errorCombine        => open,
         error_combineAlpha  => open,
         error_texMode       => open,
         error_drawMode      => open,
         error_RDPMEMMUX     => open,
         CICTYPE             => CIC_6102,
         DISABLEFILTER       => '0',
         DISABLEDITHER       => '0',
         DISABLELOD          => '0',
         write9              => '1',
         read9               => '1',
         wait9               => '1',
         writeZ              => '1',
         readZ               => '1',
         irq_out             => rdp_irq,
         bus_addr            => bus_RDP_addr,
         bus_dps             => bus_RDP_dps,
         bus_dataWrite       => bus_RDP_dataWrite,
         bus_read            => bus_RDP_read,
         bus_write           => bus_RDP_write,
         bus_dataRead        => bus_RDP_dataRead,
         bus_done            => bus_RDP_done,
         rdram_request       => rdp_rdram_request,
         rdram_rnw           => open,
         rdram_address       => rdp_rdram_address,
         rdram_burstcount    => rdp_rdram_burstcount,
         rdram_writeMask     => open,
         rdram_dataWrite     => open,
         rdram_granted       => rdp_rdram_granted,
         rdram_done          => rdp_rdram_done,
         ddr3_DOUT           => rdp_ddr3_DOUT,
         ddr3_DOUT_READY     => rdp_ddr3_DOUT_READY,
         fifoout_Din         => fifoout_Din,
         fifoout_Wr          => fifoout_Wr,
         fifoout_nearfull    => fifoout_nearfull,
         fifoout_empty       => fifoout_empty,
         fifooutZ_Din        => fifooutZ_Din,
         fifooutZ_Wr         => fifooutZ_Wr,
         fifooutZ_nearfull   => fifooutZ_nearfull,
         fifooutZ_empty      => fifooutZ_empty,
         sdram_request       => sdramMux_request(SDRAMMUX_RDP),
         sdram_rnw           => sdramMux_rnw(SDRAMMUX_RDP),
         sdram_address       => sdramMux_address(SDRAMMUX_RDP),
         sdram_burstcount    => sdramMux_burstcount(SDRAMMUX_RDP),
         sdram_writeMask     => sdramMux_writeMask(SDRAMMUX_RDP),
         sdram_dataWrite     => sdramMux_dataWrite(SDRAMMUX_RDP),
         sdram_granted       => sdramMux_granted(SDRAMMUX_RDP),
         sdram_done          => sdramMux_done(SDRAMMUX_RDP),
         sdram_dataRead      => sdram_dataRead,
         sdram_valid         => (sdram_done and sdram_rnw),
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
         SS_reset            => ss_reset,
         SS_DataWrite        => (others => '0'),
         SS_Adr              => (others => '0'),
         SS_wren             => '0',
         SS_rden             => '0',
         SS_DataRead         => open
      );

   -- Reuse rdp_mem_responder for RDP's RDRAM burst reads and 64-bit color/Z output FIFOs.
   -- SDRAM9 is served by the real SDRamMux + p_sdram_model below.
   u_rdp_rdram : entity work.rdp_mem_responder
      port map (
         clk1x              => clk1x,
         clk2x              => clk2x,
         reset              => reset,
         rdram_request      => rdp_rdram_request,
         rdram_address      => rdp_rdram_address,
         rdram_burstcount   => rdp_rdram_burstcount,
         rdram_granted      => rdp_rdram_granted,
         rdram_done         => rdp_rdram_done,
         ddr3_DOUT          => rdp_ddr3_DOUT,
         ddr3_DOUT_READY    => rdp_ddr3_DOUT_READY,
         fifoout_Din        => fifoout_Din,
         fifoout_Wr         => fifoout_Wr,
         fifoout_nearfull   => fifoout_nearfull,
         fifoout_empty      => fifoout_empty,
         fifooutZ_Din       => fifooutZ_Din,
         fifooutZ_Wr        => fifooutZ_Wr,
         fifooutZ_nearfull  => fifooutZ_nearfull,
         fifooutZ_empty     => fifooutZ_empty,
         sdram_request      => '0',
         sdram_address      => (others => '0'),
         sdram_burstcount   => (others => '0'),
         sdram_granted      => open,
         sdram_done         => open,
         sdram_dataRead     => open,
         sdram_valid        => open,
         rdp9fifo_Din       => (others => '0'),
         rdp9fifo_Wr        => '0',
         rdp9fifo_nearfull  => open,
         rdp9fifo_empty     => open,
         rdp9fifoZ_Din      => (others => '0'),
         rdp9fifoZ_Wr       => '0',
         rdp9fifoZ_nearfull => open,
         rdp9fifoZ_empty    => open
      );

   -- CPU/memorymux RDRAM responder (2-cycle latency, shares rdp_mem backing store)
   p_mux_rdram : process (clk1x)
      variable pending  : boolean := false;
      variable wait_cnt : natural := 0;
      variable req_rnw  : std_logic := '1';
      variable req_addr : unsigned(27 downto 0) := (others => '0');
      variable req_mask : std_logic_vector(7 downto 0) := (others => '0');
      variable req_data : std_logic_vector(63 downto 0) := (others => '0');
      variable in_range : boolean;
   begin
      if rising_edge(clk1x) then
         mux_rdram_done <= '0';
         if reset = '1' then
            pending            := false;
            wait_cnt           := 0;
            mux_rdram_dataRead <= (others => '0');
         else
            if mux_rdram_request = '1' then
               pending  := true;
               wait_cnt := rdram_lat;
               req_rnw  := mux_rdram_rnw;
               req_addr := mux_rdram_address;
               req_mask := mux_rdram_writeMask;
               req_data := mux_rdram_dataWrite;
            end if;
            if pending then
               if wait_cnt > 1 then
                  wait_cnt := wait_cnt - 1;
               else
                  pending := false;
                  in_range := (to_integer(req_addr(27 downto 3)) < RDRAM_WORDS)
                              and ((ramsize8 = '1' and req_addr(27 downto 23) = 0)
                                   or (ramsize8 = '0' and req_addr(27 downto 22) = 0));
                  if req_rnw = '1' then
                     if in_range then
                        mux_rdram_dataRead <= rdp_mem_read_word64_raw(to_integer(req_addr(27 downto 3)));
                     else
                        mux_rdram_dataRead <= (others => '0');
                     end if;
                  else
                     if in_range then
                        rdp_mem_write_word64_raw(to_integer(req_addr(27 downto 3)), req_data, req_mask);
                     end if;
                  end if;
                  mux_rdram_done <= '1';
               end if;
            end if;
         end if;
      end if;
   end process;

   -- Physical SDRAM responder behind SDRamMux (models 0..1 MiB 9th-bit store in rdp_mem)
   p_sdram_model : process (clk1x)
      variable pending  : boolean := false;
      variable wait_cnt : natural := 0;
      variable req_rnw  : std_logic := '1';
      variable req_adr  : unsigned(26 downto 0) := (others => '0');
      variable req_be   : std_logic_vector(3 downto 0) := (others => '0');
      variable req_data : std_logic_vector(31 downto 0) := (others => '0');
      variable word_idx : natural;
   begin
      if rising_edge(clk1x) then
         sdram_done         <= '0';
         sdram_reqprocessed <= '0';
         if reset = '1' then
            pending        := false;
            wait_cnt       := 0;
            sdram_dataRead <= (others => '0');
         else
            if sdram_ena = '1' then
               pending  := true;
               wait_cnt := sdram_lat;
               req_rnw  := sdram_rnw;
               req_adr  := unsigned(sdram_Adr);
               req_be   := sdram_be;
               req_data := sdram_dataWrite;
            end if;
            if pending then
               if wait_cnt > 1 then
                  wait_cnt := wait_cnt - 1;
               else
                  pending  := false;
                  word_idx := to_integer(req_adr(19 downto 2));
                  assert req_adr(26 downto 20) = 0
                     report "SDRamMux accessed outside 0..1 MiB 9th-bit window: 0x" & to_hstring(req_adr)
                     severity error;
                  if req_rnw = '1' then
                     if word_idx < SDRAM9_WORDS then
                        sdram_dataRead <= rdp_mem_read_sdram9_word(word_idx);
                     else
                        sdram_dataRead <= (others => '0');
                     end if;
                     sdram_reqprocessed <= '1';
                     sdram_done         <= '1';
                  else
                     if word_idx < SDRAM9_WORDS then
                        rdp_mem_write_sdram9_word(word_idx, req_data, req_be);
                     end if;
                     sdram_done <= '1';
                  end if;
               end if;
            end if;
         end if;
      end if;
   end process;

   p_err : process (clk1x)
   begin
      if rising_edge(clk1x) then
         if reset = '1' or clear_monitors = '1' then
            rdram_req_seen       <= '0';
            rdram_req_burst_seen <= (others => '0');
            sdram9_req_seen      <= '0';
            rmw_retry_seen       <= '0';
            rdram_done_cnt       <= 0;
            sdram9_done_cnt      <= 0;
         else
            assert mux_error = '0'      report "memorymux error asserted" severity error;
            assert sdrammux_error = '0' report "SDRamMux error asserted"  severity error;
            if mux_rdram_request = '1' then
               rdram_req_seen       <= '1';
               rdram_req_burst_seen <= mux_rdram_burstcount;
            end if;
            if sdramMux_request(SDRAMMUX_MEMMUX) = '1' then
               sdram9_req_seen <= '1';
            end if;
            if memmux_sdram9_retry = '1' then
               rmw_retry_seen <= '1';
            end if;
            if mux_rdram_done = '1' then
               rdram_done_cnt <= rdram_done_cnt + 1;
            end if;
            if sdramMux_done(SDRAMMUX_MEMMUX) = '1' then
               sdram9_done_cnt <= sdram9_done_cnt + 1;
            end if;
         end if;
      end if;
   end process;

   stim : process
      procedure cpu_tx(
         addr      : unsigned(31 downto 0);
         rnw       : std_logic;
         req64     : std_logic;
         wmask     : std_logic_vector(7 downto 0);
         wdata     : std_logic_vector(63 downto 0);
         label_str : string;
         size      : unsigned(2 downto 0) := "001"
      ) is
      begin
         mem_address   <= addr;
         mem_rnw       <= rnw;
         mem_req64     <= req64;
         mem_size      <= size;
         mem_writeMask <= wmask;
         mem_dataWrite <= wdata;
         mem_request   <= '1';
         rdp_tick(clk1x, clk2x);
         mem_request   <= '0';
         for i in 1 to 200 loop
            exit when mem_done = '1';
            rdp_tick(clk1x, clk2x);
         end loop;
         assert mem_done = '1'
            report label_str & " 0x" & to_hstring(addr) & ": timed out waiting for mem_done"
            severity failure;
      end procedure;

      procedure reset_monitors is
      begin
         clear_monitors <= '1';
         rdp_tick(clk1x, clk2x);
         clear_monitors <= '0';
      end procedure;

      procedure cpu_write_u32(addr : unsigned(31 downto 0); val : std_logic_vector(31 downto 0)) is
      begin
         cpu_tx(addr(31 downto 2) & "00", '0', '0', x"0F", x"00000000" & byteswap32(val), "cpu_write_u32");
      end procedure;

      procedure cpu_read_u32(addr : unsigned(31 downto 0); variable val_out : out std_logic_vector(31 downto 0)) is
      begin
         cpu_tx(addr, '1', '0', (others => '0'), (others => '0'), "cpu_read_u32");
         val_out := byteswap32(mem_dataRead(31 downto 0));
      end procedure;

      procedure cpu_write_u64(addr : unsigned(31 downto 0); val : std_logic_vector(63 downto 0)) is
      begin
         cpu_tx(addr(31 downto 3) & "000", '0', '1', x"FF",
                byteswap32(val(63 downto 32)) & byteswap32(val(31 downto 0)), "cpu_write_u64");
      end procedure;

      procedure cpu_read_u64(addr : unsigned(31 downto 0); variable val_out : out std_logic_vector(63 downto 0)) is
      begin
         cpu_tx(addr(31 downto 3) & "000", '1', '1', (others => '0'), (others => '0'), "cpu_read_u64");
         val_out := byteswap32(mem_dataRead(31 downto 0)) & byteswap32(mem_dataRead(63 downto 32));
      end procedure;

      procedure cpu_write_u16(addr : unsigned(31 downto 0); val : std_logic_vector(15 downto 0)) is
         variable sw : std_logic_vector(15 downto 0) := byteswap16(val);
      begin
         if addr(1) = '0' then
            cpu_tx(addr(31 downto 2) & "00", '0', '0', "00000011", x"000000000000" & sw, "cpu_write_u16");
         else
            cpu_tx(addr(31 downto 2) & "00", '0', '0', "00001100", x"00000000" & sw & x"0000", "cpu_write_u16");
         end if;
      end procedure;

      procedure cpu_read_u16(addr : unsigned(31 downto 0); variable val_out : out std_logic_vector(15 downto 0)) is
      begin
         cpu_tx(addr, '1', '0', (others => '0'), (others => '0'), "cpu_read_u16");
         val_out := byteswap16(mem_dataRead(15 downto 0));
      end procedure;

      procedure cpu_write_u8(addr : unsigned(31 downto 0); val : std_logic_vector(7 downto 0)) is
         variable mask  : std_logic_vector(7 downto 0)  := (others => '0');
         variable wdata : std_logic_vector(63 downto 0) := (others => '0');
         variable lane  : natural := to_integer(addr(1 downto 0));
      begin
         mask(lane) := '1';
         wdata(lane * 8 + 7 downto lane * 8) := val;
         cpu_tx(addr(31 downto 2) & "00", '0', '0', mask, wdata, "cpu_write_u8");
      end procedure;

      procedure cpu_read_u8(addr : unsigned(31 downto 0); variable val_out : out std_logic_vector(7 downto 0)) is
      begin
         cpu_tx(addr, '1', '0', (others => '0'), (others => '0'), "cpu_read_u8");
         val_out := mem_dataRead(7 downto 0);
      end procedure;

      procedure set_ebus(en : boolean) is
      begin
         if en then
            cpu_write_u32(PHYS_MI_MODE, MI_WMODE_SET_EBUS);
         else
            cpu_write_u32(PHYS_MI_MODE, MI_WMODE_CLR_EBUS);
         end if;
      end procedure;

      -- Exact Snapper64 MiMem::writeHiddenU16 sequence
      procedure write_hidden_u16(addr : unsigned(31 downto 0); val : std_logic_vector(15 downto 0); hidden_bit : std_logic) is
      begin
         if hidden_bit = '1' then
            cpu_write_u16(addr, val or x"0001");
         else
            cpu_write_u16(addr, val and x"FF00");
         end if;
         cpu_write_u8(addr + 1, val(7 downto 0));
      end procedure;

      procedure run_dpl(cmds : rdp_cmd_array_t; label_str : string) is
         variable cmd_end : natural := CMD_BASE + cmds'length * 8;
      begin
         rdp_mem_write_cmds(CMD_BASE, cmds);
         cpu_write_u32(PHYS_MI_MODE, MI_WMODE_CLR_DP);
         cpu_write_u32(PHYS_DPC_BASE + resize(DPC_REG_START, 32), std_logic_vector(to_unsigned(CMD_BASE, 32)));
         cpu_write_u32(PHYS_DPC_BASE + resize(DPC_REG_END,   32), std_logic_vector(to_unsigned(cmd_end,  32)));
         rdp_wait_sync_full(clk1x, clk2x, rdp_irq, label_str, 50000);
      end procedure;

      procedure check_eq(label_str : string; got : std_logic_vector; expected : std_logic_vector) is
      begin
         assert got = expected
            report label_str & ": expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      type u16_arr_t is array (natural range <>) of std_logic_vector(15 downto 0);
      constant U16_COUNT : natural := 36;
      variable vals      : u16_arr_t(0 to U16_COUNT - 1);
      variable hbits     : std_logic_vector(0 to U16_COUNT - 1);
      variable prng      : unsigned(31 downto 0) := x"12349876";

      variable got32     : std_logic_vector(31 downto 0);
      variable got64     : std_logic_vector(63 downto 0);
      variable got16     : std_logic_vector(15 downto 0);
      variable got8      : std_logic_vector(7 downto 0);
      variable exp32     : std_logic_vector(31 downto 0);
      variable addr      : unsigned(31 downto 0);

      -- RDP test variables
      constant FB_W      : natural := 32;
      constant FB_H      : natural := 16;
      variable dpl_fill  : rdp_cmd_array_t(0 to 7);
      variable dpl_tri   : rdp_cmd_array_t(0 to 11);
      variable dpl_img   : rdp_cmd_array_t(0 to 6);
      variable px0       : std_logic_vector(15 downto 0);
      variable px1       : std_logic_vector(15 downto 0);
      variable sdram_p0  : std_logic_vector(1 downto 0);
      variable sdram_p1  : std_logic_vector(1 downto 0);
      variable cvg_hi    : std_logic_vector(1 downto 0);
      variable seen_partial_cvg : boolean := false;
      variable seen_full_cvg    : boolean := false;
      variable seen_zero_cvg    : boolean := false;
   begin
      rdp_mem_clear;
      -- Pre-seed SDRAM9 with all-1s (matching SDRamMux RESETBIT9 power-on state)
      for w in 0 to 1023 loop
         rdp_mem_write_sdram9_word(w, x"FFFFFFFF", x"F");
      end loop;

      rdp_reset(clk1x, clk2x, reset, ss_reset);

      --------------------------------------------------------------------------
      -- 1. MI_MODE_EBUS register & export through memorymux
      --------------------------------------------------------------------------
      cpu_read_u32(PHYS_MI_MODE, got32);
      assert got32(8) = '0' and ebusMode = '0'
         report "T1: expected MI_MODE_EBUS=0 after reset" severity error;

      set_ebus(true);
      cpu_read_u32(PHYS_MI_MODE, got32);
      assert got32(8) = '1' and ebusMode = '1'
         report "T1: expected MI_MODE_EBUS=1 after SET_EBUS" severity error;

      set_ebus(false);
      cpu_read_u32(PHYS_MI_MODE, got32);
      assert got32(8) = '0' and ebusMode = '0'
         report "T1: expected MI_MODE_EBUS=0 after CLR_EBUS" severity error;

      --------------------------------------------------------------------------
      -- 2. Snapper64 "RAM 9th Bit - CPU->CPU" (36 halfwords across multiple 32B words)
      --------------------------------------------------------------------------
      for i in 0 to U16_COUNT - 1 loop
         prng := prng xor shift_left(prng, 13);
         prng := prng xor shift_right(prng, 17);
         prng := prng xor shift_left(prng, 5);
         vals(i)  := std_logic_vector(prng(15 downto 0));
         hbits(i) := prng(16);
      end loop;

      -- Clear visible data & hidden bits via normal 16-bit writes (must overwrite RESETBIT9 1s)
      for i in 0 to U16_COUNT - 1 loop
         cpu_write_u16(to_unsigned(CPU_BUF_BASE + i * 2, 32), x"0000");
      end loop;

      set_ebus(true);
      for w in 0 to (U16_COUNT / 2) - 1 loop
         cpu_read_u32(to_unsigned(CPU_BUF_BASE + w * 4, 32), got32);
         check_eq("T2_clear_w" & integer'image(w), got32, x"00000000");
      end loop;
      set_ebus(false);

      -- Apply exact writeHiddenU16 sequence
      for i in 0 to U16_COUNT - 1 loop
         write_hidden_u16(to_unsigned(CPU_BUF_BASE + i * 2, 32), vals(i), hbits(i));
      end loop;

      -- Read back 9th bits with MI_MODE_EBUS=1
      set_ebus(true);
      for w in 0 to (U16_COUNT / 2) - 1 loop
         cpu_read_u32(to_unsigned(CPU_BUF_BASE + w * 4, 32), got32);
         exp32 := (others => '0');
         exp32(3) := hbits(w * 2 + 0);
         exp32(2) := vals(w * 2 + 0)(0);
         exp32(1) := hbits(w * 2 + 1);
         exp32(0) := vals(w * 2 + 1)(0);
         check_eq("T2_ebus_w" & integer'image(w), got32, exp32);
      end loop;
      set_ebus(false);

      -- Verify normal RDRAM reads still return exact visible 16-bit data
      for i in 0 to U16_COUNT - 1 loop
         cpu_read_u16(to_unsigned(CPU_BUF_BASE + i * 2, 32), got16);
         check_eq("T2_vis_u16_" & integer'image(i), got16, vals(i));
      end loop;

      --------------------------------------------------------------------------
      -- 3. Direct CPU reads/writes with MI_MODE_EBUS=1 (SW, SD, SH, SB + sub-word reads)
      --------------------------------------------------------------------------
      addr := to_unsigned(CPU_BUF_BASE + 16#100#, 32);
      -- Seed 32 bytes (4 doublewords) to known normal values & 9th bits = 0
      for i in 0 to 3 loop
         cpu_write_u64(addr + to_unsigned(i * 8, 32), x"AAA0BBB0CCC0DDD0");
      end loop;

      set_ebus(true);
      -- 3a. SW to word 0 (+0) with low nibble 0xA and word 1 (+4) with low nibble 0x5
      cpu_write_u32(addr + 0, x"1234560A");
      cpu_write_u32(addr + 4, x"87654305");
      cpu_read_u32(addr + 0, got32); check_eq("T3_sw_w0", got32, x"0000000A");
      cpu_read_u32(addr + 4, got32); check_eq("T3_sw_w1", got32, x"00000005");
      -- Neighboring doubleword (+8) must remain 0
      cpu_read_u32(addr + 8, got32); check_eq("T3_sw_nbr", got32, x"00000000");

      -- 3b. SD to +8 with nibbles 0x9 (hi word) and 0x6 (lo word) -> LD readback
      cpu_write_u64(addr + 8, x"FEDCBA09_01234506");
      cpu_read_u64(addr + 8, got64);
      check_eq("T3_sd_ld", got64, x"00000009_00000006");

      -- 3c. Sub-word EBUS reads across all 8 byte offsets and all 4 halfword offsets
      cpu_read_u8(addr + 0, got8); check_eq("T3_lb0", got8, x"00");
      cpu_read_u8(addr + 1, got8); check_eq("T3_lb1", got8, x"00");
      cpu_read_u8(addr + 2, got8); check_eq("T3_lb2", got8, x"00");
      cpu_read_u8(addr + 3, got8); check_eq("T3_lb3", got8, x"0A");
      cpu_read_u8(addr + 4, got8); check_eq("T3_lb4", got8, x"00");
      cpu_read_u8(addr + 5, got8); check_eq("T3_lb5", got8, x"00");
      cpu_read_u8(addr + 6, got8); check_eq("T3_lb6", got8, x"00");
      cpu_read_u8(addr + 7, got8); check_eq("T3_lb7", got8, x"05");

      cpu_read_u16(addr + 0, got16); check_eq("T3_lh0", got16, x"0000");
      cpu_read_u16(addr + 2, got16); check_eq("T3_lh2", got16, x"000A");
      cpu_read_u16(addr + 4, got16); check_eq("T3_lh4", got16, x"0000");
      cpu_read_u16(addr + 6, got16); check_eq("T3_lh6", got16, x"0005");

      -- 3d. Sub-word EBUS writes (SH and SB)
      -- Start with nibble 0xF at addr+16
      cpu_write_u32(addr + 16, x"0000000F");
      -- SH at +16 (even halfword): clears bits 3..2, preserves bits 1..0 -> 0x3
      cpu_write_u16(addr + 16, x"FFFF");
      cpu_read_u32(addr + 16, got32); check_eq("T3_sh_even", got32, x"00000003");
      -- SH at +18 (odd halfword): writes bits 1..0 from val[1:0]="10", preserves bits 3..2="00" -> 0x2
      cpu_write_u16(addr + 18, x"1232");
      cpu_read_u32(addr + 16, got32); check_eq("T3_sh_odd", got32, x"00000002");
      -- SB at +19 (byte 3): writes bit 0 from val[0]='1', preserves bits 3..1 -> 0x3
      cpu_write_u8(addr + 19, x"55");
      cpu_read_u32(addr + 16, got32); check_eq("T3_sb3", got32, x"00000003");
      -- Restore 0xF then SB at +16 (byte 0): clears bit 3, preserves bits 2..0 -> 0x7
      cpu_write_u32(addr + 16, x"0000000F");
      cpu_write_u8(addr + 16, x"FF");
      cpu_read_u32(addr + 16, got32); check_eq("T3_sb0", got32, x"00000007");
      set_ebus(false);

      -- Confirm normal RDRAM also received the EBUS-mode writes
      cpu_read_u32(addr + 0, got32); check_eq("T3_rdram_w0", got32, x"1234560A");
      cpu_read_u32(addr + 4, got32); check_eq("T3_rdram_w1", got32, x"87654305");
      cpu_read_u64(addr + 8, got64); check_eq("T3_rdram_d2", got64, x"FEDCBA09_01234506");

      --------------------------------------------------------------------------
      -- 4. Normal CPU writes (even SB, SW, SD, and MI_MODE_REPEAT)
      --------------------------------------------------------------------------
      addr := to_unsigned(CPU_BUF_BASE + 16#200#, 32);
      -- Seed all 9th bits to 1 via SW with odd halfwords
      cpu_write_u32(addr + 0, x"00010001");
      -- Even byte SB at +0 must clear only byte 0's 9th bit (bit 3 of nibble), preserving bits 2..0
      cpu_write_u8(addr + 0, x"FF");
      -- SW at +4 with hi-halfword LSB=1, lo-halfword LSB=0 -> nibble = 1100 = 0xC
      cpu_write_u32(addr + 4, x"00010002");
      -- SD at +8 with halfword LSBs (0, 1, 1, 0) -> hi nibble = 0011 (0x3), lo nibble = 1100 (0xC)
      cpu_write_u64(addr + 8, x"10001001_20012000");

      set_ebus(true);
      cpu_read_u32(addr + 0, got32); check_eq("T4_even_sb", got32, x"00000007");
      cpu_read_u32(addr + 4, got32); check_eq("T4_sw",      got32, x"0000000C");
      cpu_read_u64(addr + 8, got64); check_eq("T4_sd",      got64, x"00000003_0000000C");
      set_ebus(false);

      -- MI_MODE_REPEAT: write 20 bytes (count=19) starting at +24 (unaligned tail beat)
      -- Seed +16..+47 to 0xF first so we verify exact boundaries
      set_ebus(true);
      for w in 4 to 11 loop
         cpu_write_u32(addr + to_unsigned(w * 4, 32), x"0000000F");
      end loop;
      set_ebus(false);

      -- Repeat 20 bytes starting at addr+24: pattern 0x0000_0001 -> nibble 0x3 per 32-bit word
      -- Beat 0 (+24..+31): 8 bytes -> nibbles 0x3, 0x3
      -- Beat 1 (+32..+39): 8 bytes -> nibbles 0x3, 0x3
      -- Beat 2 (+40..+43): 4 bytes -> nibble 0x3; +44..+47 untouched (0xF)!
      cpu_write_u32(PHYS_MI_MODE, MI_WMODE_SET_RPT or std_logic_vector(to_unsigned(19, 32)));
      cpu_write_u32(addr + 24, x"00000001");

      set_ebus(true);
      cpu_read_u32(addr + 20, got32); check_eq("T4_rpt_before", got32, x"0000000F");
      cpu_read_u32(addr + 24, got32); check_eq("T4_rpt_w0",     got32, x"00000003");
      cpu_read_u32(addr + 28, got32); check_eq("T4_rpt_w1",     got32, x"00000003");
      cpu_read_u32(addr + 32, got32); check_eq("T4_rpt_w2",     got32, x"00000003");
      cpu_read_u32(addr + 36, got32); check_eq("T4_rpt_w3",     got32, x"00000003");
      cpu_read_u32(addr + 40, got32); check_eq("T4_rpt_w4",     got32, x"00000003");
      cpu_read_u32(addr + 44, got32); check_eq("T4_rpt_after",  got32, x"0000000F");

      -- Combined MI_MODE_REPEAT + MI_MODE_EBUS=1: repeat takes priority over EBUS write scatter
      -- (0x00000001 derives normal hidden pair "11" -> nibble 0x3 per word, not EBUS scatter 0x1).
      cpu_write_u32(PHYS_MI_MODE, MI_WMODE_SET_RPT or std_logic_vector(to_unsigned(7, 32)));
      cpu_write_u32(addr + 48, x"00000001");
      cpu_read_u32(addr + 48, got32); check_eq("T4_rpt_ebus_w0", got32, x"00000003");
      cpu_read_u32(addr + 52, got32); check_eq("T4_rpt_ebus_w1", got32, x"00000003");
      set_ebus(false);

      --------------------------------------------------------------------------
      -- 5. Out-of-bounds RDRAM with RAMSIZE8=0 (4 MiB limit, no SDRAM9 aliasing)
      --------------------------------------------------------------------------
      ramsize8 <= '0';
      rdp_tick(clk1x, clk2x);
      set_ebus(true);
      cpu_write_u32(x"00000000", x"0000000A");
      cpu_write_u32(x"00400000", x"00000005"); -- behind 4 MiB: must be ignored
      cpu_read_u32(x"00400000", got32); check_eq("T5_oob_read",  got32, x"00000000");
      cpu_read_u32(x"00000000", got32); check_eq("T5_no_alias",  got32, x"0000000A");
      set_ebus(false);
      ramsize8 <= '1';
      rdp_tick(clk1x, clk2x);

      --------------------------------------------------------------------------
      -- 6. Snapper64 "RAM 9th Bit - RDP->CPU" & CPU->RDP coherence
      --------------------------------------------------------------------------
      -- 6a. Clear 32x16 RGBA16 framebuffer to 0 via RDP FillRectangle (0x0000 -> 9th bits = 0)
      --     then fill a stripe with LSB=1 (0xF801 -> 9th bits = 11) and verify via EBUS read.
      dpl_fill := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, FB_W - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, FB_W * 4, FB_H * 4),
         2 => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3 => rdp_cmd_set_fill_color(x"00000000"),
         4 => rdp_cmd_fill_rect(0, 0, (FB_W - 1) * 4, (FB_H - 1) * 4),
         5 => rdp_cmd_set_fill_color(x"F801F801"),
         6 => rdp_cmd_fill_rect(0, 0, 7 * 4, 0),
         7 => rdp_cmd_sync_full
      );
      run_dpl(dpl_fill, "T6a_fill");

      set_ebus(true);
      -- Row 0 pixels 0..7 filled with 0xF801 -> all 9th bits = 1 -> nibble 0xF
      for w in 0 to 3 loop
         cpu_read_u32(to_unsigned(FB_BASE + w * 4, 32), got32);
         check_eq("T6a_fill_hi_w" & integer'image(w), got32, x"0000000F");
      end loop;
      -- Row 0 pixels 8..15 filled with 0x0000 -> all 9th bits = 0 -> nibble 0x0
      for w in 4 to 7 loop
         cpu_read_u32(to_unsigned(FB_BASE + w * 4, 32), got32);
         check_eq("T6a_fill_lo_w" & integer'image(w), got32, x"00000000");
      end loop;
      set_ebus(false);

      -- 6b. Render a sloped 1-cycle RGBA16 triangle (matching Snapper64 RAM9thBitRDP setup)
      --     producing both full-coverage interior pixels and partial-coverage edge pixels,
      --     then read back all 9th bits via MI_MODE_EBUS and verify bit-for-bit match
      --     against the SDRamMux-committed 9th-bit plane (plus distinct coverage values).
      dpl_tri := (
         0  => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, FB_W - 1, FB_BASE),
         1  => rdp_cmd_set_scissor(0, 0, FB_W * 4, FB_H * 4),
         2  => rdp_cmd_set_other_modes(CYCLE_FILL, x"00000000"),
         3  => rdp_cmd_set_fill_color(x"00000000"),
         4  => rdp_cmd_fill_rect(0, 0, (FB_W - 1) * 4, (FB_H - 1) * 4),
         5  => rdp_cmd_set_other_modes(CYCLE_1 or x"0000F0", x"00000000"), -- 1C, no dither, no AA, imageRead=0
         6  => rdp_cmd_set_combine_1c(15, 15, 31, 6, 7, 7, 7, 6),          -- RGB=1, A=1
         -- Non-shaded right-major triangle: (14,1) -> (26,7) -> (3,13)
         -- YH=1.0 (4), YM=7.0 (28), YL=13.0 (52); XL=14.0, XH=14.0, XM=14.0
         -- DxLDy = (3-26)/6 = -3.8333 -> 0xFFFC2AAA, DxHDy = (3-14)/12 = -0.9167 -> 0xFFFF1555, DxMDy = (26-14)/6 = +2.0 -> 0x00020000
         7  => x"08800034001C0004", -- Non-shaded Tri, lft=1, YL=52, YM=28, YH=4
         8  => x"001A0000FFFC2AAA", -- XL=26.0, DxLDy=-3.8333
         9  => x"000E0000FFFF1555", -- XH=14.0, DxHDy=-0.9167
         10 => x"000E000000020000", -- XM=14.0, DxMDy=+2.0
         11 => rdp_cmd_sync_full
      );
      run_dpl(dpl_tri, "T6b_tri");

      set_ebus(true);
      for y in 0 to FB_H - 1 loop
         for xw in 0 to (FB_W / 2) - 1 loop
            addr := to_unsigned(FB_BASE + (y * FB_W + xw * 2) * 2, 32);
            cpu_read_u32(addr, got32);
            -- Expected nibble from SDRAM9 backing store written by RDP via SDRamMux rdp9fifo
            sdram_p0 := rdp_mem_read_pixel9_bits(to_integer(addr));
            sdram_p1 := rdp_mem_read_pixel9_bits(to_integer(addr) + 2);
            exp32 := x"0000000" & sdram_p0(1) & sdram_p0(0) & sdram_p1(1) & sdram_p1(0);
            check_eq("T6b_rdp_ebus_y" & integer'image(y) & "_w" & integer'image(xw), got32, exp32);

            px0 := rdp_mem_read_u16_be(to_integer(addr));
            px1 := rdp_mem_read_u16_be(to_integer(addr) + 2);
            -- Track coverage variety across pixels (full "111", partial non-0/non-7, and background "000")
            cvg_hi := got32(3 downto 2);
            if px0(0) = '1' and cvg_hi = "11" then
               seen_full_cvg := true;
            elsif px0(0) = '0' and cvg_hi = "00" then
               seen_zero_cvg := true;
            else
               seen_partial_cvg := true;
            end if;
            cvg_hi := got32(1 downto 0);
            if px1(0) = '1' and cvg_hi = "11" then
               seen_full_cvg := true;
            elsif px1(0) = '0' and cvg_hi = "00" then
               seen_zero_cvg := true;
            else
               seen_partial_cvg := true;
            end if;
         end loop;
      end loop;
      set_ebus(false);

      assert seen_full_cvg and seen_partial_cvg and seen_zero_cvg
         report "T6b: triangle did not exercise full, partial, and zero 9th-bit coverage"
         severity error;

      -- 6c. CPU->RDP coherence: set pixel (0,0) RDRAM LSB=1 and 9th-bit pair="10" via EBUS write,
      --     then run RDP 1-cycle FillRectangle with imageRead=1 and cvgDest="11" (SAVE) -> must preserve "10"!
      set_ebus(true);
      cpu_write_u32(to_unsigned(FB_BASE, 32), x"F83F0008"); -- px0=0xF83F (LSB=1), nib=0b1000 -> px0 9th="10", px1 9th="00"
      set_ebus(false);

      dpl_img := (
         0 => rdp_cmd_set_color_image(FORMAT_RGBA, SIZE_16BIT, FB_W - 1, FB_BASE),
         1 => rdp_cmd_set_scissor(0, 0, FB_W * 4, FB_H * 4),
         -- 1C, imageRead=1 (bit 6), cvgDest=SAVE ("11" -> bits 9:8 = "11", i.e. 0x00000340)
         2 => rdp_cmd_set_other_modes(CYCLE_1 or x"0000F0", x"00000340"),
         3 => rdp_cmd_set_combine_1c(15, 15, 31, 3, 7, 7, 7, 6), -- RGB=PRIM, A=1
         4 => rdp_cmd_set_prim_color(x"00FF00FF"),
         5 => rdp_cmd_fill_rect(0, 0, 1 * 4, 1 * 4),
         6 => rdp_cmd_sync_full
      );
      run_dpl(dpl_img, "T6c_cpu_to_rdp");

      -- With cvgDest=SAVE and imageRead=1, RDP read our CPU-written 9th-bit pair "10" for px0
      -- and must have saved it back unchanged (nibble bits 3:2 = "10") while writing green color!
      cpu_read_u16(to_unsigned(FB_BASE, 32), got16);
      assert got16(15 downto 1) = "000001111100000" and got16(0) = '1'
         report "T6c: expected green pixel with preserved LSB=1 at (0,0), got 0x" & to_hstring(got16)
         severity error;
      set_ebus(true);
      cpu_read_u32(to_unsigned(FB_BASE, 32), got32);
      check_eq("T6c_cpu_to_rdp_cvg", got32, x"00000008");
      set_ebus(false);

      --------------------------------------------------------------------------
      -- 7. Cache-line burst fills (mem_size="010" D-cache / "100" I-cache) under EBUS=1
      --    Must route through RDRAM (not SDRAM9) so caches never validate empty lines.
      --------------------------------------------------------------------------
      addr := to_unsigned(CPU_BUF_BASE + 16#300#, 32);
      cpu_write_u64(addr, x"11223344_55667788");
      set_ebus(true);

      reset_monitors;
      cpu_tx(addr, '1', '0', (others => '0'), (others => '0'), "T7_dcache_fill", "010");
      assert rdram_req_seen = '1' and rdram_req_burst_seen = 2 and sdram9_req_seen = '0'
         report "T7: D-cache fill (mem_size=2) under EBUS=1 did not route to RDRAM burst=2"
         severity error;
      check_eq("T7_dcache_data", byteswap32(mem_dataRead(31 downto 0)), x"11223344");

      reset_monitors;
      cpu_tx(addr, '1', '0', (others => '0'), (others => '0'), "T7_icache_fill", "100");
      assert rdram_req_seen = '1' and rdram_req_burst_seen = 4 and sdram9_req_seen = '0'
         report "T7: I-cache fill (mem_size=4) under EBUS=1 did not route to RDRAM burst=4"
         severity error;
      check_eq("T7_icache_data", byteswap32(mem_dataRead(31 downto 0)), x"11223344");
      set_ebus(false);

      --------------------------------------------------------------------------
      -- 8. FASTRAM=0 (WAITSLOW) & asymmetric completion latencies (single mem_done)
      --------------------------------------------------------------------------
      addr := to_unsigned(CPU_BUF_BASE + 16#400#, 32);
      -- 8a. Slow RDRAM (6) + fast SDRAM9 (1) with FASTRAM=0: hidden write completes BEFORE RDRAM
      fastram_s <= '0';
      rdram_lat <= 6;
      sdram_lat <= 1;
      rdp_tick(clk1x, clk2x);

      -- Full-mask SD write + partial SH write + EBUS read (in-bounds & OOB) + multi-beat REPEAT
      reset_monitors;
      cpu_write_u64(addr, x"00000001_00010000"); -- nib0=0x3, nib1=0xC
      assert rdram_done_cnt = 1 and sdram9_done_cnt = 1
         report "T8a_sd: expected 1 rdram_done and 1 sdram9_done" severity error;
      rdp_tick(clk1x, clk2x);
      assert mem_done = '0' report "T8a_sd: spurious second mem_done" severity error;

      reset_monitors;
      cpu_write_u16(addr + 0, x"0001"); -- partial RMW: sets px0 pair="11" -> nib0=0xF
      assert rdram_done_cnt = 1 and sdram9_done_cnt = 2 -- 1 read + 1 write
         report "T8a_sh: expected 1 rdram_done and 2 sdram9_done (RMW)" severity error;
      rdp_tick(clk1x, clk2x);
      assert mem_done = '0' report "T8a_sh: spurious second mem_done" severity error;

      set_ebus(true);
      reset_monitors;
      cpu_read_u32(addr + 0, got32);
      check_eq("T8a_ebus_rd", got32, x"0000000F");
      assert rdram_done_cnt = 0 and sdram9_done_cnt = 1
         report "T8a_ebus_rd: expected 0 rdram_done and 1 sdram9_done" severity error;
      rdp_tick(clk1x, clk2x);
      assert mem_done = '0' report "T8a_ebus_rd: spurious second mem_done" severity error;

      -- OOB EBUS read with FASTRAM=0 exercises WAITSLOW path
      ramsize8 <= '0';
      rdp_tick(clk1x, clk2x);
      reset_monitors;
      cpu_read_u32(x"00400000", got32);
      check_eq("T8a_oob_slow", got32, x"00000000");
      assert rdram_done_cnt = 0 and sdram9_done_cnt = 0
         report "T8a_oob_slow: OOB EBUS read must not access RDRAM or SDRAM9" severity error;
      ramsize8 <= '1';
      set_ebus(false);
      rdp_tick(clk1x, clk2x);

      -- Multi-beat repeat with slow RDRAM / fast SDRAM9
      reset_monitors;
      cpu_write_u32(PHYS_MI_MODE, MI_WMODE_SET_RPT or std_logic_vector(to_unsigned(15, 32)));
      reset_monitors;
      cpu_write_u32(addr + 8, x"00010000"); -- 2 full 8-byte beats -> nib = 0xC per word
      assert rdram_done_cnt = 2 and sdram9_done_cnt = 2
         report "T8a_rpt: expected 2 rdram_done and 2 sdram9_done across 2 repeat beats" severity error;
      rdp_tick(clk1x, clk2x);
      assert mem_done = '0' report "T8a_rpt: spurious second mem_done" severity error;

      -- 8b. Fast RDRAM (1) + slow SDRAM9 (6) with FASTRAM=1: RDRAM completes BEFORE hidden RMW
      fastram_s <= '1';
      rdram_lat <= 1;
      sdram_lat <= 6;
      rdp_tick(clk1x, clk2x);

      reset_monitors;
      cpu_write_u16(addr + 8, x"0000"); -- clears px0 pair -> nib0: 0xC -> 0x0
      assert rdram_done_cnt = 1 and sdram9_done_cnt = 2
         report "T8b_sh: expected 1 rdram_done and 2 sdram9_done (RMW)" severity error;
      rdp_tick(clk1x, clk2x);
      assert mem_done = '0' report "T8b_sh: spurious second mem_done" severity error;

      set_ebus(true);
      cpu_read_u32(addr + 8,  got32); check_eq("T8b_w0", got32, x"00000000");
      cpu_read_u32(addr + 12, got32); check_eq("T8b_w1", got32, x"0000000C");
      cpu_read_u32(addr + 16, got32); check_eq("T8b_w2", got32, x"0000000C");
      cpu_read_u32(addr + 20, got32); check_eq("T8b_w3", got32, x"0000000C");
      set_ebus(false);

      rdram_lat <= 2;
      sdram_lat <= 2;
      rdp_tick(clk1x, clk2x);

      --------------------------------------------------------------------------
      -- 9. Live SDRamMux FIFO lag, atomic RMW retry, and bounded wait
      --------------------------------------------------------------------------
      -- 9a. Immediate EBUS read overlapping the first enqueue into EMPTY rdp9fifo:
      --     Drive mem_request and inj_fifo_wr on edge N so memorymux registers sdram9_request
      --     at N+1 while SyncFifoFallThrough still holds rdp9fifo_empty='1' (old Empty-only gate fails).
      addr := to_unsigned(CPU_BUF_BASE + 16#500#, 32);
      cpu_write_u64(addr, x"00000000_00000000"); -- clear SDRAM9 word at addr
      set_ebus(true);
      -- b9 = "00001110" -> b9(1:0)="10", b9(3:2)="11" -> nib0 = 1011 = 0xB
      inj_fifo_din  <= "0001" & std_logic_vector(addr(22 downto 5)) & x"0000000E";
      inj_fifo_wr   <= '1';
      mem_address   <= addr;
      mem_rnw       <= '1';
      mem_req64     <= '0';
      mem_size      <= "001";
      mem_writeMask <= (others => '0');
      mem_request   <= '1';
      rdp_tick(clk1x, clk2x);
      inj_fifo_wr   <= '0';
      mem_request   <= '0';
      -- At N+1, SDRamMux samples sdramMux_request(MEMMUX)='1' while rdp9fifo_empty is still '1'
      assert sdramMux_request(SDRAMMUX_MEMMUX) = '1' and rdp9fifo_empty = '1'
         report "T9a: expected sdram9_request='1' while rdp9fifo_empty='1' on lag cycle" severity error;
      for i in 1 to 200 loop
         exit when mem_done = '1';
         rdp_tick(clk1x, clk2x);
      end loop;
      assert mem_done = '1' report "T9a: timed out waiting for mem_done" severity failure;
      check_eq("T9a_fifo_lag_color", byteswap32(mem_dataRead(31 downto 0)), x"0000000B");

      -- 9b. Same N / N+1 overlap check for rdp9fifoZ
      addr := to_unsigned(CPU_BUF_BASE + 16#520#, 32);
      set_ebus(false);
      cpu_write_u64(addr, x"00000000_00000000");
      set_ebus(true);
      -- b9 = "00000110" -> b9(1:0)="10", b9(3:2)="01" -> nib0 = 1001 = 0x9
      inj_fifoZ_din <= std_logic_vector(addr(22 downto 5)) & x"00000006";
      inj_fifoZ_wr  <= '1';
      mem_address   <= addr;
      mem_rnw       <= '1';
      mem_req64     <= '0';
      mem_size      <= "001";
      mem_writeMask <= (others => '0');
      mem_request   <= '1';
      rdp_tick(clk1x, clk2x);
      inj_fifoZ_wr  <= '0';
      mem_request   <= '0';
      assert sdramMux_request(SDRAMMUX_MEMMUX) = '1' and rdp9fifoZ_empty = '1'
         report "T9b: expected sdram9_request='1' while rdp9fifoZ_empty='1' on lag cycle" severity error;
      for i in 1 to 200 loop
         exit when mem_done = '1';
         rdp_tick(clk1x, clk2x);
      end loop;
      assert mem_done = '1' report "T9b: timed out waiting for mem_done" severity failure;
      check_eq("T9b_fifo_lag_z", byteswap32(mem_dataRead(31 downto 0)), x"00000009");
      set_ebus(false);

      -- 9c. Atomic RMW retry: CPU partial halfword store at +0 while an intervening rdp9fifo
      --     (and rdp9fifoZ) update at +2 (same 8-byte block!) arrives DURING RAM9_RMW_READ.
      --     Both CPU's +0 pair ("11") and RDP's +2 pair ("01") must survive -> nib0 = 1101 = 0xD!
      addr := to_unsigned(CPU_BUF_BASE + 16#540#, 32);
      cpu_write_u64(addr, x"00000000_00000000"); -- start with b9 = 0x00
      sdram_lat <= 4; -- wide enough window during RAM9_RMW_READ to inject intervening RDP entry
      rdp_tick(clk1x, clk2x);
      reset_monitors;

      -- Issue CPU halfword store of 0x0001 at addr+0 (wants pair 0 = "11", leaves pair 1 untouched)
      mem_address   <= addr;
      mem_rnw       <= '0';
      mem_req64     <= '0';
      mem_size      <= "001";
      mem_writeMask <= "00000011";
      mem_dataWrite <= x"0000000000000100"; -- byteswap16(0x0001) = 0x0100
      mem_request   <= '1';
      rdp_tick(clk1x, clk2x);
      mem_request   <= '0';
      -- Wait 1 cycle so SDRamMux is mid-WAITREAD for RAM9_RMW_READ, then inject RDP update at +2
      -- (pair 1 = "01" -> bits 3:2 = "01" -> byte 0 = 0x04)
      rdp_tick(clk1x, clk2x);
      inj_fifo_din <= "0001" & std_logic_vector(addr(22 downto 5)) & x"00000004";
      inj_fifo_wr  <= '1';
      rdp_tick(clk1x, clk2x);
      inj_fifo_wr  <= '0';

      for i in 1 to 200 loop
         exit when mem_done = '1';
         rdp_tick(clk1x, clk2x);
      end loop;
      assert mem_done = '1' report "T9c: timed out waiting for atomic RMW store (color)" severity failure;
      assert rmw_retry_seen = '1'
         report "T9c: expected SDRamMux to trigger memmux_rmw_retry on conflicting color RDP write"
         severity error;

      -- Repeat RMW retry test with an intervening rdp9fifoZ write at +2 (pair 1 = "10" -> byte 0 = 0x08)
      -- in a distinct 32-byte SDRAM9 word (+0x560, since rdp9fifoZ writes full 32-bit words with be=x"F")
      -- while CPU stores 0x0001 at +0 -> nib0 = 1110 = 0xE
      addr := to_unsigned(CPU_BUF_BASE + 16#560#, 32);
      cpu_write_u64(addr, x"00000000_00000000");
      reset_monitors;
      mem_address   <= addr;
      mem_rnw       <= '0';
      mem_req64     <= '0';
      mem_size      <= "001";
      mem_writeMask <= "00000011";
      mem_dataWrite <= x"0000000000000100";
      mem_request   <= '1';
      rdp_tick(clk1x, clk2x);
      mem_request   <= '0';
      rdp_tick(clk1x, clk2x);
      inj_fifoZ_din <= std_logic_vector(addr(22 downto 5)) & x"00000008";
      inj_fifoZ_wr  <= '1';
      rdp_tick(clk1x, clk2x);
      inj_fifoZ_wr  <= '0';
      for i in 1 to 200 loop
         exit when mem_done = '1';
         rdp_tick(clk1x, clk2x);
      end loop;
      assert mem_done = '1' report "T9c_z: timed out waiting for atomic RMW store (Z)" severity failure;
      assert rmw_retry_seen = '1'
         report "T9c_z: expected SDRamMux to trigger memmux_rmw_retry on conflicting Z RDP write"
         severity error;

      sdram_lat <= 2;
      rdp_tick(clk1x, clk2x);
      set_ebus(true);
      cpu_read_u32(to_unsigned(CPU_BUF_BASE + 16#540#, 32), got32);
      check_eq("T9c_both_survive_color", got32, x"0000000D");
      cpu_read_u32(to_unsigned(CPU_BUF_BASE + 16#560#, 32), got32);
      check_eq("T9c_both_survive_z",     got32, x"0000000E");
      set_ebus(false);

      -- 9d. Bounded wait with a queued Z entry under sustained color rdp9fifo traffic:
      --     Prefill 4 color entries + 1 Z entry (at +0x5A0, byte 0 = 0x06 -> nib0 = 0x9),
      --     then keep pushing new color entries every 2 cycles while a CPU partial RMW store runs.
      --     Z must drain ahead of post-snapshot color traffic once v_wait_c=0, and the CPU store
      --     must finish in bounded cycles with both the Z value and CPU store committed.
      addr := to_unsigned(CPU_BUF_BASE + 16#580#, 32);
      cpu_write_u64(addr, x"00000000_00000000");
      cpu_write_u64(to_unsigned(CPU_BUF_BASE + 16#5A0#, 32), x"00000000_00000000");
      for k in 0 to 3 loop
         inj_fifo_din <= "0001" & std_logic_vector(to_unsigned((CPU_BUF_BASE + 16#600# + k * 32) / 32, 18)) & x"000000FF";
         inj_fifo_wr  <= '1';
         if k = 0 then
            inj_fifoZ_din <= std_logic_vector(to_unsigned((CPU_BUF_BASE + 16#5A0#) / 32, 18)) & x"00000006";
            inj_fifoZ_wr  <= '1';
         else
            inj_fifoZ_wr  <= '0';
         end if;
         rdp_tick(clk1x, clk2x);
      end loop;
      inj_fifo_wr  <= '0';
      inj_fifoZ_wr <= '0';

      -- Issue a partial CPU RMW store (SH 0x0001 at addr+0 -> nib0 = 0xC) under sustained color traffic
      mem_address   <= addr;
      mem_rnw       <= '0';
      mem_req64     <= '0';
      mem_size      <= "001";
      mem_writeMask <= "00000011";
      mem_dataWrite <= x"0000000000000100";
      mem_request   <= '1';
      rdp_tick(clk1x, clk2x);
      mem_request   <= '0';

      for cyc in 1 to 100 loop
         exit when mem_done = '1';
         if (cyc mod 2) = 0 then
            inj_fifo_din <= "0001" & std_logic_vector(to_unsigned((CPU_BUF_BASE + 16#700# + (cyc mod 8) * 32) / 32, 18)) & x"000000AA";
            inj_fifo_wr  <= '1';
         else
            inj_fifo_wr  <= '0';
         end if;
         rdp_tick(clk1x, clk2x);
      end loop;
      inj_fifo_wr <= '0';
      assert mem_done = '1'
         report "T9d: CPU RMW write starved with queued Z entry under sustained color rdp9fifo stream"
         severity failure;
      -- Drain remaining streamed entries cleanly, then verify both queued Z entry and CPU write committed
      rdp_tick(clk1x, clk2x, 200);
      set_ebus(true);
      cpu_read_u32(to_unsigned(CPU_BUF_BASE + 16#5A0#, 32), got32);
      check_eq("T9d_queued_z_committed", got32, x"00000009");
      cpu_read_u32(addr, got32);
      check_eq("T9d_bounded_rmw",        got32, x"0000000C");
      set_ebus(false);

      report "tb_mi_ebus PASSED";
      wait;
   end process;

end architecture sim;
