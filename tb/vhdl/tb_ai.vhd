-- Regression testbench for AI_STATUS live counters/clocks and 8 KiB carry (hwtest v2):
-- Because AI_STATUS exposes free-running clkvid counters (COUNT, WC, BC, and the
-- 4-bit bitrate counter), the exact 32-bit value read on silicon is phase-dependent.
-- Each case below sets a fixed, status-independent starting phase BEFORE launching
-- the hwtest sequence from tools/hwtest/src/hwtests/ai.rs, asserts the exact PAL
-- N64 status word on the single scheduled read (0x031802A4 after spin_ticks(10_000)
-- and 0xC3F001F3 immediately after the crossing AI_LEN write), and follows up with
-- phase-independent liveness/toggle sweeps and 8 KiB crossing DMA drain verification.
-- Note: in case 2, the two stalled-DMA timeout windows (3M + 2M ticks in ai.rs,
-- ~6.67M clk1x cycles -> ~54s in mcode GHDL) are scaled to 30,000 + 20,000 clk1x
-- cycles (~5x a full 64-byte drain at dacrate=0x200) while verifying BUSY=1 and
-- AI_LEN=0x30 remain stalled across both waits.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_ai is
end entity tb_ai;

architecture sim of tb_ai is
   constant AI_REG_DRAM_ADDR : unsigned(19 downto 0) := x"00000";
   constant AI_REG_LEN       : unsigned(19 downto 0) := x"00004";
   constant AI_REG_CONTROL   : unsigned(19 downto 0) := x"00008";
   constant AI_REG_STATUS    : unsigned(19 downto 0) := x"0000C";
   constant AI_REG_DACRATE   : unsigned(19 downto 0) := x"00010";
   constant AI_REG_BITRATE   : unsigned(19 downto 0) := x"00014";

   -- 10,000 VR4300 c0_count ticks (46.875 MHz) = 13,333 clk1x cycles (62.5 MHz).
   constant SPIN_10000_CLK1X : natural := 13333;
   -- Scaled two-stage stall waits for brF timeout + wait_ai_idle (~5x full 64B drain).
   constant BRF_TIMEOUT_CLK1X: natural := 30000;
   constant WAIT_IDLE_CLK1X  : natural := 20000;

   -- Status-independent pre-test phase waits (placed before each test sequence)
   -- for the PAL clk1x/clkvid pair (16 ns / 20.138 ns) so the single scheduled
   -- reads land on the exact PAL N64 counter phases (0x031802A4 and 0xC3F001F3).
   constant LEN0_PHASE_WAIT  : natural := 92316;
   constant BRF_PHASE_WAIT   : natural := 74340;

   signal clk1x            : std_logic := '0';
   signal clkvid           : std_logic := '0';
   signal reset            : std_logic := '1';
   signal sim_done         : boolean := false;

   signal irq_out          : std_logic;
   signal bus_addr         : unsigned(19 downto 0) := (others => '0');
   signal bus_dataWrite    : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_read         : std_logic := '0';
   signal bus_write        : std_logic := '0';
   signal bus_dataRead     : std_logic_vector(31 downto 0);
   signal bus_done         : std_logic;

   signal rdram_request    : std_logic;
   signal rdram_address    : unsigned(27 downto 0);
   signal rdram_done       : std_logic := '0';

   type addr_log_t is array (0 to 15) of unsigned(27 downto 0);
   signal fetch_addrs      : addr_log_t := (others => (others => '0'));
   signal fetch_count      : natural := 0;
begin

   -- Independent asynchronous PAL N64 clocks (62.5 MHz clk1x, ~49.657 MHz clkvid)
   clk1x_gen : process
   begin
      while not sim_done loop
         clk1x <= '0';
         wait for 8 ns;
         clk1x <= '1';
         wait for 8 ns;
      end loop;
      wait;
   end process;

   clkvid_gen : process
   begin
      while not sim_done loop
         clkvid <= '0';
         wait for 10069 ps;
         clkvid <= '1';
         wait for 10069 ps;
      end loop;
      wait;
   end process;

   u_ai : entity work.AI
      port map (
         clk1x            => clk1x,
         clkvid           => clkvid,
         ce               => '1',
         reset            => reset,
         DISABLE_AI       => '0',
         DISABLE_AI_IRQ   => '0',
         irq_out          => irq_out,
         sound_out_left   => open,
         sound_out_right  => open,
         bus_addr         => bus_addr,
         bus_dataWrite    => bus_dataWrite,
         bus_read         => bus_read,
         bus_write        => bus_write,
         bus_dataRead     => bus_dataRead,
         bus_done         => bus_done,
         rdram_request    => rdram_request,
         rdram_rnw        => open,
         rdram_address    => rdram_address,
         rdram_burstcount => open,
         rdram_writeMask  => open,
         rdram_dataWrite  => open,
         rdram_done       => rdram_done,
         rdram_dataRead   => (others => '0'),
         SS_reset         => '0',
         SS_DataWrite     => (others => '0'),
         SS_Adr           => (others => '0'),
         SS_wren          => '0',
         SS_rden          => '0',
         SS_DataRead      => open,
         SS_idle          => open
      );

   rdram_model : process (clk1x)
   begin
      if rising_edge(clk1x) then
         rdram_done <= '0';
         if reset = '1' then
            fetch_count <= 0;
         elsif rdram_request = '1' then
            if fetch_count < 16 then
               fetch_addrs(fetch_count) <= rdram_address;
               fetch_count <= fetch_count + 1;
            end if;
            rdram_done <= '1';
         end if;
      end if;
   end process;

   stim : process
      procedure wait_clk1x(n : positive := 1) is
      begin
         if n > 1 then
            wait for (n - 1) * 16 ns;
         end if;
         wait until rising_edge(clk1x);
         wait for 1 ns;
      end procedure;

      procedure ai_write(reg : unsigned(19 downto 0); val : std_logic_vector(31 downto 0)) is
         variable guard : natural := 0;
      begin
         bus_addr      <= reg;
         bus_dataWrite <= val;
         bus_write     <= '1';
         wait_clk1x(1);
         bus_write <= '0';
         while bus_done = '0' loop
            wait_clk1x(1);
            guard := guard + 1;
            assert guard < 1000
               report "AI bus write timed out at 0x" & to_hstring(reg)
               severity failure;
         end loop;
      end procedure;

      procedure ai_read(reg : unsigned(19 downto 0); variable val : out std_logic_vector(31 downto 0)) is
         variable guard : natural := 0;
      begin
         bus_addr <= reg;
         bus_read <= '1';
         wait_clk1x(1);
         bus_read <= '0';
         while bus_done = '0' loop
            wait_clk1x(1);
            guard := guard + 1;
            assert guard < 1000
               report "AI bus read timed out at 0x" & to_hstring(reg)
               severity failure;
         end loop;
         val := bus_dataRead;
      end procedure;

      variable st          : std_logic_vector(31 downto 0);
      variable len_rb      : std_logic_vector(31 downto 0);
      variable prev_cnt    : unsigned(13 downto 0);
      variable cur_cnt     : unsigned(13 downto 0);
      variable cur_bc_cnt  : unsigned(3 downto 0);
      variable saw_wc0     : boolean := false;
      variable saw_wc1     : boolean := false;
      variable saw_bc0     : boolean := false;
      variable saw_bc1     : boolean := false;
      variable saw_cnt_chg : boolean := false;
      variable saw_cnt_nz  : boolean := false;
      variable saw_bc_hi   : boolean := false;
      variable guard       : natural;
      variable base_fetch  : natural;
   begin
      -- 1. AI_LEN0_NO_IRQ (tools/hwtest/src/hwtests/ai.rs:73-89)
      --    Set fixed status-independent starting phase, run the hwtest register
      --    writes + exact 10,000-tick spin, and assert exact PAL status 0x031802A4
      --    on the single scheduled read.
      reset <= '1';
      wait_clk1x(6);
      reset <= '0';
      wait_clk1x(36);

      ai_write(AI_REG_DACRATE, x"000003E8"); -- 1000 -> half_period = 500
      ai_write(AI_REG_BITRATE, x"0000000F"); -- 15
      wait_clk1x(LEN0_PHASE_WAIT);

      ai_write(AI_REG_STATUS,    x"00000000");
      ai_write(AI_REG_CONTROL,   x"00000001");
      ai_write(AI_REG_DACRATE,   x"000003E8");
      ai_write(AI_REG_BITRATE,   x"0000000F");
      ai_write(AI_REG_DRAM_ADDR, x"002C0000");
      ai_write(AI_REG_LEN,       x"00000000");

      wait_clk1x(SPIN_10000_CLK1X);
      assert irq_out = '1'
         report "AI_LEN0_NO_IRQ: expected irq_out=1 after AI_LEN=0 write"
         severity error;

      ai_read(AI_REG_STATUS, st);
      assert st = x"031802A4"
         report "AI_LEN0_NO_IRQ: scheduled read expected exact PAL 0x031802A4, got 0x" & to_hstring(st)
         severity error;

      ai_read(AI_REG_LEN, len_rb);
      assert len_rb = x"00000000"
         report "AI_LEN0_NO_IRQ: expected len_rb=0, got 0x" & to_hstring(len_rb)
         severity error;

      -- Phase-independent liveness sweep across >1 full DAC period (>1001 clkvid cycles)
      prev_cnt := unsigned(st(14 downto 1));
      for s in 0 to 120 loop
         wait_clk1x(16);
         ai_read(AI_REG_STATUS, st);
         assert st(31) = '0' and st(30) = '0' and st(0) = '0'
            report "AI_LEN0_NO_IRQ: expected FULL=0 BUSY=0, got 0x" & to_hstring(st)
            severity error;
         assert st(25) = '1' and st(24) = '1'
            report "AI_LEN0_NO_IRQ: expected DMAON=1 and bit24=1, got 0x" & to_hstring(st)
            severity error;
         assert st(29 downto 26) = "0000" and st(18 downto 17) = "00" and st(15) = '0'
            report "AI_LEN0_NO_IRQ: unexpected reserved bits set in 0x" & to_hstring(st)
            severity error;

         cur_cnt    := unsigned(st(14 downto 1));
         cur_bc_cnt := unsigned(st(23 downto 20));
         assert to_integer(cur_cnt) <= 500
            report "AI_LEN0_NO_IRQ: COUNT=" & integer'image(to_integer(cur_cnt)) & " exceeds dacrate/2 (500)"
            severity error;
         if cur_cnt /= 0 then saw_cnt_nz := true; end if;
         if cur_cnt /= prev_cnt then saw_cnt_chg := true; end if;
         prev_cnt := cur_cnt;

         if st(19) = '0' then saw_wc0 := true; else saw_wc1 := true; end if;
         if st(16) = '0' then saw_bc0 := true; else saw_bc1 := true; end if;
         if to_integer(cur_bc_cnt) > 1 then saw_bc_hi := true; end if;
      end loop;

      assert saw_cnt_nz and saw_cnt_chg
         report "AI_LEN0_NO_IRQ: AI_STATUS COUNT (bits 14:1) did not tick"
         severity error;
      assert saw_wc0 and saw_wc1
         report "AI_LEN0_NO_IRQ: AI_STATUS WC (bit 19) did not toggle"
         severity error;
      assert saw_bc0 and saw_bc1
         report "AI_LEN0_NO_IRQ: AI_STATUS BC (bit 16) did not toggle"
         severity error;
      assert saw_bc_hi
         report "AI_LEN0_NO_IRQ: AI_STATUS bitrate counter (bits 23:20) stuck <= 1"
         severity error;

      -- 2. AI_8KB_CROSS (tools/hwtest/src/hwtests/ai.rs:34-63, 102-110)
      --    Set fixed status-independent starting phase BEFORE launching the
      --    preceding stalled brF 64-byte DMA (dacrate=0x200, bitrate=0x0F ->
      --    513 < 1024), verify BUSY=1 and AI_LEN=0x30 persist across both scaled
      --    stall timeout windows (~5x full 64B drain), then enqueue the 16-byte
      --    crossing DMA at 0x002C1FF8 and assert exact PAL st_immed = 0xC3F001F3
      --    on the very first read after AI_LEN.
      reset <= '1';
      wait_clk1x(6);
      reset <= '0';
      wait_clk1x(36);

      ai_write(AI_REG_DACRATE, x"00000200"); -- 512 -> half_period = 256
      ai_write(AI_REG_BITRATE, x"0000000F");
      wait_clk1x(BRF_PHASE_WAIT);

      base_fetch := fetch_count;
      ai_write(AI_REG_STATUS,    x"00000000");
      ai_write(AI_REG_CONTROL,   x"00000001");
      ai_write(AI_REG_DACRATE,   x"00000200");
      ai_write(AI_REG_BITRATE,   x"0000000F");
      ai_write(AI_REG_DRAM_ADDR, x"002C0000");
      ai_write(AI_REG_LEN,       x"00000040");

      -- Stage 1: scaled brF timeout wait; DMA must remain BUSY with 48 bytes unconsumed
      wait_clk1x(BRF_TIMEOUT_CLK1X);
      ai_read(AI_REG_STATUS, st);
      ai_read(AI_REG_LEN, len_rb);
      assert st(31) = '0' and st(30) = '1' and len_rb = x"00000030"
         report "AI_8KB_CROSS: brF DMA drained or lost BUSY during stage 1 stall: st=0x" &
                to_hstring(st) & " len=0x" & to_hstring(len_rb)
         severity error;

      -- Stage 2: scaled wait_ai_idle wait; DMA must still be stalled at 48 bytes
      wait_clk1x(WAIT_IDLE_CLK1X);
      ai_read(AI_REG_STATUS, st);
      ai_read(AI_REG_LEN, len_rb);
      assert st(31) = '0' and st(30) = '1' and len_rb = x"00000030"
         report "AI_8KB_CROSS: brF DMA drained or lost BUSY during wait_ai_idle: st=0x" &
                to_hstring(st) & " len=0x" & to_hstring(len_rb)
         severity error;

      ai_write(AI_REG_STATUS,    x"00000000");
      ai_write(AI_REG_CONTROL,   x"00000001");
      ai_write(AI_REG_DACRATE,   x"00000200");
      ai_write(AI_REG_BITRATE,   x"0000000F");
      ai_write(AI_REG_DRAM_ADDR, x"002C1FF8");
      ai_write(AI_REG_LEN,       x"00000010");

      -- Immediate st_immed read right after AI_LEN=16 (ai.rs:44)
      ai_read(AI_REG_STATUS, st);
      assert st = x"C3F001F3"
         report "AI_8KB_CROSS: st_immed expected exact PAL 0xC3F001F3, got 0x" & to_hstring(st)
         severity error;

      -- Liveness sweep while stalled FULL|BUSY
      for s in 0 to 60 loop
         wait_clk1x(16);
         ai_read(AI_REG_STATUS, st);
         assert st(31) = '1' and st(30) = '1' and st(0) = '1'
            report "AI_8KB_CROSS: expected FULL=1 BUSY=1, got 0x" & to_hstring(st)
            severity error;
         assert st(25) = '1' and st(24) = '1'
            report "AI_8KB_CROSS: expected DMAON=1 bit24=1, got 0x" & to_hstring(st)
            severity error;
         assert to_integer(unsigned(st(14 downto 1))) <= 256
            report "AI_8KB_CROSS: COUNT exceeds 256, got 0x" & to_hstring(st)
            severity error;
      end loop;

      -- Unstall via bitrate=0 and confirm 64B + 16B (8 KiB crossing) DMAs drain cleanly:
      -- first 8 bursts cover 0x002C0000..0x002C0038; 2nd DMA fetches 0x002C1FF8 then 0x002C2000.
      ai_write(AI_REG_BITRATE, x"00000000");
      guard := 0;
      loop
         ai_read(AI_REG_STATUS, st);
         exit when st(30) = '0';
         wait_clk1x(64);
         guard := guard + 1;
         assert guard < 1000
            report "AI_8KB_CROSS: timed out waiting for unstalled DMAs to drain"
            severity failure;
      end loop;

      assert fetch_count = base_fetch + 10
         report "AI_8KB_CROSS: expected 10 RDRAM bursts (64B + 16B), got " & integer'image(fetch_count - base_fetch)
         severity error;
      assert fetch_addrs(base_fetch + 0) = x"02C0000"
         report "AI_8KB_CROSS: burst 0 expected 0x02C0000, got 0x" & to_hstring(fetch_addrs(base_fetch + 0))
         severity error;
      assert fetch_addrs(base_fetch + 8) = x"02C1FF8"
         report "AI_8KB_CROSS: burst 8 expected 0x02C1FF8, got 0x" & to_hstring(fetch_addrs(base_fetch + 8))
         severity error;
      assert fetch_addrs(base_fetch + 9) = x"02C2000"
         report "AI_8KB_CROSS: burst 9 expected 0x02C2000, got 0x" & to_hstring(fetch_addrs(base_fetch + 9))
         severity error;

      sim_done <= true;
      report "tb_ai PASSED";
      wait;
   end process;

end architecture sim;
