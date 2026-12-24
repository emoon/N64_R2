-- Regression testbench for RSP hwtest v2 behaviors (#56):
-- 1. RSP_SINGLE_STEP: single-step halts after 1 instruction with SP_PC=0x0004
--    and SP_STATUS=0x0023 (HALT|BROKE|SSTEP), and fires irq_out when
--    INTR_ON_BREAK is set.
-- 2. RSP_DMA_FULL_PENDING: while DMA_BUSY=1 and DMA_FULL=1, writes to
--    SP_DMA_SPADDR / SP_DMA_RAMADDR / SP_RD_LEN / SP_WR_LEN are ignored so
--    the queued pending DMA executes intact (both read and write DMAs).
-- 3. RSP_LTV_ADDR3: LTV with addr[3]=1 loads transposed elements from the
--    wrapped 8-byte halves, matching both zero-init (crc=0xcbfbb802) and the
--    warm-boot PAL N64 hwtest v2 capture (crc=0x3ed2e14b,
--    v0=0x10040203,0x04050607,0x08090a0b,0x0c0d0e0f).

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_rsp is
end entity tb_rsp;

architecture sim of tb_rsp is
   constant REG_SP_MEM_ADDR   : unsigned(19 downto 0) := x"40000";
   constant REG_SP_DRAM_ADDR  : unsigned(19 downto 0) := x"40004";
   constant REG_SP_RD_LEN     : unsigned(19 downto 0) := x"40008";
   constant REG_SP_WR_LEN     : unsigned(19 downto 0) := x"4000C";
   constant REG_SP_STATUS     : unsigned(19 downto 0) := x"40010";
   constant REG_SP_DMA_FULL   : unsigned(19 downto 0) := x"40014";
   constant REG_SP_DMA_BUSY   : unsigned(19 downto 0) := x"40018";
   constant REG_SP_PC         : unsigned(19 downto 0) := x"80000";

   constant SP_BUF1_PHYS      : unsigned(31 downto 0) := x"002A0000";
   constant SP_BUF2_PHYS      : unsigned(31 downto 0) := x"002A4000";
   constant SP_BUF3_PHYS      : unsigned(31 downto 0) := x"002A5000";

   constant CLK2X_HALF_PERIOD : time := 5 ns;

   signal clk1x               : std_logic := '0';
   signal clk2x               : std_logic := '0';
   signal clk2xIndex          : std_logic := '0';
   signal reset               : std_logic := '1';

   signal bus_addr            : unsigned(19 downto 0) := (others => '0');
   signal bus_dataWrite       : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_read            : std_logic := '0';
   signal bus_write           : std_logic := '0';
   signal bus_dataRead        : std_logic_vector(31 downto 0);
   signal bus_done            : std_logic;

   signal rdram_request       : std_logic;
   signal rdram_rnw           : std_logic;
   signal rdram_address       : unsigned(27 downto 0);
   signal rdram_burstcount    : unsigned(9 downto 0);
   signal rdram_granted       : std_logic := '0';
   signal rdram_done          : std_logic := '0';
   signal ddr3_DOUT           : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY     : std_logic := '0';

   signal fifoout_Din         : std_logic_vector(84 downto 0);
   signal fifoout_Wr          : std_logic;

   signal irq_out             : std_logic;

   -- Captured SP->RDRAM write DMA records
   type wr_log_addr_t is array (0 to 31) of unsigned(23 downto 0);
   type wr_log_data_t is array (0 to 31) of std_logic_vector(63 downto 0);
   signal wr_log_count        : natural := 0;
   signal wr_log_addrs        : wr_log_addr_t := (others => (others => '0'));
   signal wr_log_data         : wr_log_data_t := (others => (others => '0'));
   signal wr_log_clear        : std_logic := '0';

   signal sim_done            : boolean := false;

   function crc32_step(crc_in : unsigned(31 downto 0); b : unsigned(7 downto 0)) return unsigned is
      variable c : unsigned(31 downto 0) := crc_in xor resize(b, 32);
   begin
      for i in 0 to 7 loop
         if c(0) = '1' then
            c := shift_right(c, 1) xor x"EDB88320";
         else
            c := shift_right(c, 1);
         end if;
      end loop;
      return c;
   end function;

   function rdram_word_for_addr(addr : unsigned(27 downto 0)) return std_logic_vector is
      constant region : unsigned(27 downto 0) := addr and x"0FFF000";
   begin
      if region >= x"02A0000" and region < x"02A4000" then
         return x"1111111111111111";
      elsif region >= x"02A4000" and region < x"02A5000" then
         return x"2222222222222222";
      elsif region >= x"02A5000" and region < x"02A6000" then
         return x"3333333333333333";
      else
         return x"DEADBEEFDEADBEEF";
      end if;
   end function;
begin

   -- clk2x runs at 2x clk1x; clk2xIndex='1' aligns with the second clk2x edge of each clk1x cycle.
   clk_proc : process
   begin
      while not sim_done loop
         clk2x <= '0';
         wait for CLK2X_HALF_PERIOD;
         clk2x      <= '1';
         clk1x      <= '1';
         clk2xIndex <= '0';
         wait for CLK2X_HALF_PERIOD;
         clk2x <= '0';
         wait for CLK2X_HALF_PERIOD;
         clk2x      <= '1';
         clk1x      <= '0';
         clk2xIndex <= '1';
         wait for CLK2X_HALF_PERIOD;
      end loop;
      wait;
   end process;

   -- RDRAM read burst responder on clk2x (models multi-cycle burst latency so DMA_BUSY stays high).
   rdram_model : process (clk2x)
      type state_t is (IDLE, DELAY, STREAM, FINISH);
      variable st        : state_t := IDLE;
      variable wait_cnt  : natural := 0;
      variable rem_words : natural := 0;
      variable cur_addr  : unsigned(27 downto 0) := (others => '0');
   begin
      if rising_edge(clk2x) then
         rdram_granted   <= '0';
         rdram_done      <= '0';
         ddr3_DOUT_READY <= '0';

         if reset = '1' then
            st        := IDLE;
            wait_cnt  := 0;
            rem_words := 0;
         else
            case st is
               when IDLE =>
                  if rdram_request = '1' and rdram_rnw = '1' then
                     rdram_granted <= '1';
                     cur_addr      := rdram_address;
                     rem_words     := to_integer(rdram_burstcount);
                     wait_cnt      := 4;
                     st            := DELAY;
                  end if;

               when DELAY =>
                  if wait_cnt > 0 then
                     wait_cnt := wait_cnt - 1;
                  else
                     st := STREAM;
                  end if;

               when STREAM =>
                  if rem_words > 0 then
                     ddr3_DOUT       <= rdram_word_for_addr(cur_addr);
                     ddr3_DOUT_READY <= '1';
                     cur_addr        := cur_addr + 8;
                     rem_words       := rem_words - 1;
                     if rem_words = 0 then
                        wait_cnt := 2;
                        st       := FINISH;
                     end if;
                  else
                     wait_cnt := 2;
                     st       := FINISH;
                  end if;

               when FINISH =>
                  -- Hold rdram_done for two clk2x ticks (one full clk1x period) so clk1x samples it once.
                  rdram_done <= '1';
                  if wait_cnt > 1 then
                     wait_cnt := wait_cnt - 1;
                  else
                     st := IDLE;
                  end if;
            end case;
         end if;
      end if;
   end process;

   -- Capture SP->RDRAM write DMA traffic emitted to fifoout.
   fifoout_model : process (clk1x)
   begin
      if rising_edge(clk1x) then
         if reset = '1' or wr_log_clear = '1' then
            wr_log_count <= 0;
         elsif fifoout_Wr = '1' then
            if wr_log_count < 32 then
               wr_log_addrs(wr_log_count) <= unsigned(fifoout_Din(84 downto 64)) & "000";
               wr_log_data(wr_log_count)  <= fifoout_Din(63 downto 0);
               wr_log_count               <= wr_log_count + 1;
            end if;
         end if;
      end if;
   end process;

   dut : entity work.RSP
      generic map (
         use2Xclock => '0'
      )
      port map (
         clk1x               => clk1x,
         clk2x               => clk2x,
         clk2xIndex          => clk2xIndex,
         ce                  => '1',
         reset               => reset,

         irq_out             => irq_out,

         error_instr         => open,
         error_stall         => open,
         error_Fifo          => open,
         error_Addr          => open,
         error_PCON          => open,

         bus_addr            => bus_addr,
         bus_dataWrite       => bus_dataWrite,
         bus_read            => bus_read,
         bus_write           => bus_write,
         bus_dataRead        => bus_dataRead,
         bus_done            => bus_done,

         rdram_request       => rdram_request,
         rdram_rnw           => rdram_rnw,
         rdram_address       => rdram_address,
         rdram_burstcount    => rdram_burstcount,
         rdram_writeMask     => open,
         rdram_granted       => rdram_granted,
         rdram_done          => rdram_done,
         ddr3_DOUT           => ddr3_DOUT,
         ddr3_DOUT_READY     => ddr3_DOUT_READY,

         RSP_RDP_reg_addr    => open,
         RSP_RDP_reg_dataOut => open,
         RSP_RDP_reg_read    => open,
         RSP_RDP_reg_write   => open,
         RSP_RDP_reg_dataIn  => (others => '0'),

         RSP2RDP_rdaddr      => (others => '0'),
         RSP2RDP_len         => (others => '0'),
         RSP2RDP_req         => '0',
         RSP2RDP_data        => open,
         RSP2RDP_we          => open,
         RSP2RDP_done        => open,

         fifoout_req         => open,
         fifoout_reset       => open,
         fifoout_Din         => fifoout_Din,
         fifoout_Wr          => fifoout_Wr,
         fifoout_nearfull    => '0',
         fifoout_empty       => '1',

         SS_reset            => '0',
         SS_DataWrite        => (others => '0'),
         SS_Adr              => (others => '0'),
         SS_wren_RSP         => '0',
         SS_rden_RSP         => '0',
         SS_wren_IMEM        => '0',
         SS_rden_IMEM        => '0',
         SS_wren_DMEM        => '0',
         SS_rden_DMEM        => '0',
         SS_DataRead         => open,
         SS_idle             => open
      );

   stim : process
      type u32_array_t is array (natural range <>) of std_logic_vector(31 downto 0);

      procedure pulse_reset is
      begin
         reset <= '1';
         for i in 0 to 5 loop
            wait until rising_edge(clk1x);
         end loop;
         reset <= '0';
         for i in 0 to 2 loop
            wait until rising_edge(clk1x);
         end loop;
      end procedure;

      procedure bus_wr(addr : unsigned(19 downto 0); val : std_logic_vector(31 downto 0)) is
         variable timeout : natural := 0;
      begin
         wait until rising_edge(clk1x);
         bus_addr      <= addr;
         bus_dataWrite <= val;
         bus_write     <= '1';
         wait until rising_edge(clk1x);
         bus_write     <= '0';
         while bus_done = '0' loop
            wait until rising_edge(clk1x);
            timeout := timeout + 1;
            assert timeout < 200
               report "bus_wr timeout at addr=0x" & to_hstring(addr)
               severity failure;
         end loop;
      end procedure;

      procedure bus_rd(addr : unsigned(19 downto 0); val : out std_logic_vector(31 downto 0)) is
         variable timeout : natural := 0;
      begin
         wait until rising_edge(clk1x);
         bus_addr <= addr;
         bus_read <= '1';
         wait until rising_edge(clk1x);
         bus_read <= '0';
         while bus_done = '0' loop
            wait until rising_edge(clk1x);
            timeout := timeout + 1;
            assert timeout < 200
               report "bus_rd timeout at addr=0x" & to_hstring(addr)
               severity failure;
         end loop;
         val := bus_dataRead;
      end procedure;

      procedure expect_bus_rd(
         addr      : unsigned(19 downto 0);
         expected  : std_logic_vector(31 downto 0);
         label_str : string
      ) is
         variable got : std_logic_vector(31 downto 0);
      begin
         bus_rd(addr, got);
         assert got = expected
            report label_str & ": mismatch at 0x" & to_hstring(addr) & ": got 0x"
                   & to_hstring(got) & " expected 0x" & to_hstring(expected)
            severity failure;
      end procedure;

      procedure start_dma(
         mem_addr  : std_logic_vector(31 downto 0);
         dram_addr : std_logic_vector(31 downto 0);
         len_reg   : unsigned(19 downto 0);
         len_val   : natural
      ) is
      begin
         bus_wr(REG_SP_MEM_ADDR, mem_addr);
         bus_wr(REG_SP_DRAM_ADDR, dram_addr);
         bus_wr(len_reg, std_logic_vector(to_unsigned(len_val, 32)));
      end procedure;

      procedure wait_halt(label_str : string; max_polls : natural := 500) is
         variable st : std_logic_vector(31 downto 0);
      begin
         for k in 0 to max_polls loop
            bus_rd(REG_SP_STATUS, st);
            if st(0) = '1' then
               return;
            end if;
         end loop;
         assert false report label_str & ": timed out waiting for HALT" severity failure;
      end procedure;

      procedure load_imem(prog : u32_array_t) is
      begin
         for i in prog'range loop
            bus_wr(to_unsigned(16#1000# + (i - prog'low) * 4, 20), prog(i));
         end loop;
      end procedure;

      procedure run_and_wait(pc : unsigned(11 downto 0)) is
      begin
         bus_wr(REG_SP_PC, std_logic_vector(resize(pc, 32)));
         bus_wr(REG_SP_STATUS, x"00000089"); -- CLR_HALT | CLR_INTR | CLR_INTR_ON_BREAK
         wait_halt("RSP run_and_wait");
      end procedure;

      procedure wait_dma_idle is
         variable st : std_logic_vector(31 downto 0);
      begin
         for k in 0 to 4000 loop
            bus_rd(REG_SP_STATUS, st);
            if st(2) = '0' and st(3) = '0' then
               return;
            end if;
         end loop;
         assert false report "RSP wait_dma_idle timed out" severity failure;
      end procedure;

      procedure run_ltv_addr3(
         expected_crc : unsigned(31 downto 0);
         expected_v0  : u32_array_t(0 to 3);
         label_str    : string
      ) is
         constant PROG_LTV : u32_array_t(0 to 12) := (
            x"34000000", -- ori  $0,  $0, 0
            x"34080008", -- ori  $t0, $0, 0x0008 (addr[3] = 1)
            x"C9005800", -- ltv  $v0[0], 0($t0)
            x"34090100", -- ori  $t1, $0, 0x0100
            x"E9202000", -- sqv  $v0[0], 0x00($t1)
            x"E9212001", -- sqv  $v1[0], 0x10($t1)
            x"E9222002", -- sqv  $v2[0], 0x20($t1)
            x"E9232003", -- sqv  $v3[0], 0x30($t1)
            x"E9242004", -- sqv  $v4[0], 0x40($t1)
            x"E9252005", -- sqv  $v5[0], 0x50($t1)
            x"E9262006", -- sqv  $v6[0], 0x60($t1)
            x"E9272007", -- sqv  $v7[0], 0x70($t1)
            x"0000000D"  -- break
         );
         variable w   : std_logic_vector(31 downto 0);
         variable crc : unsigned(31 downto 0);
      begin
         for i in 0 to 15 loop
            bus_wr(to_unsigned(i * 4, 20),
                   std_logic_vector(to_unsigned(16#10000000# + i * 65536 + i * 16#111#, 32)));
         end loop;
         for i in 0 to 31 loop
            bus_wr(to_unsigned(16#100# + i * 4, 20), x"00000000");
         end loop;

         load_imem(PROG_LTV);
         run_and_wait(x"000");

         crc := x"FFFFFFFF";
         for i in 0 to 31 loop
            bus_rd(to_unsigned(16#100# + i * 4, 20), w);
            if i < 4 then
               assert w = expected_v0(i)
                  report label_str & ": v0(" & integer'image(i) & ") mismatch: got 0x"
                         & to_hstring(w) & " expected 0x" & to_hstring(expected_v0(i))
                  severity failure;
            end if;
            crc := crc32_step(crc, unsigned(w(31 downto 24)));
            crc := crc32_step(crc, unsigned(w(23 downto 16)));
            crc := crc32_step(crc, unsigned(w(15 downto 8)));
            crc := crc32_step(crc, unsigned(w(7 downto 0)));
         end loop;
         crc := not crc;
         assert crc = expected_crc
            report label_str & ": CRC mismatch: got 0x" & to_hstring(crc)
                   & " expected 0x" & to_hstring(expected_crc)
            severity failure;
      end procedure;

      constant PROG_SSTEP : u32_array_t(0 to 4) := (
         x"00000000", -- 0x00: nop
         x"00000000", -- 0x04: nop
         x"00000000", -- 0x08: nop
         x"00000000", -- 0x0C: nop
         x"0000000D"  -- 0x10: break
      );

      constant PROG_LOAD_STV_V0_V7 : u32_array_t(0 to 9) := (
         x"34080000", -- ori  $t0, $0, 0x0000
         x"C9002000", -- lqv  $v0[0], 0x00($t0)
         x"C9012001", -- lqv  $v1[0], 0x10($t0)
         x"C9022002", -- lqv  $v2[0], 0x20($t0)
         x"C9032003", -- lqv  $v3[0], 0x30($t0)
         x"C9042004", -- lqv  $v4[0], 0x40($t0)
         x"C9052005", -- lqv  $v5[0], 0x50($t0)
         x"C9062006", -- lqv  $v6[0], 0x60($t0)
         x"C9072007", -- lqv  $v7[0], 0x70($t0)
         x"0000000D"  -- break
      );

      constant PROG_RESET_SENTINEL : u32_array_t(0 to 5) := (
         x"34080080", -- ori   $t0, $0, 0x0080
         x"C9012000", -- lqv   $v1[0], 0x00($t0)
         x"C9022001", -- lqv   $v2[0], 0x10($t0)
         x"4A0110C7", -- vmudh $v3, $v2, $v1
         x"4A0208CE", -- vmadn $v3, $v1, $v2
         x"0000000D"  -- break
      );

      constant SENTINEL_V1 : u32_array_t(0 to 3) := (
         x"12342345", x"34564567", x"56786789", x"789A0ABC"
      );
      constant SENTINEL_V2 : u32_array_t(0 to 3) := (
         x"00030005", x"00070009", x"000B000D", x"000F0011"
      );

      variable v       : std_logic_vector(31 downto 0);
      variable st      : std_logic_vector(31 downto 0);
      variable pc_val  : std_logic_vector(31 downto 0);
      variable f2      : std_logic_vector(31 downto 0);
      variable b2      : std_logic_vector(31 downto 0);
      variable f3      : std_logic_vector(31 downto 0);
      variable byte_w  : unsigned(31 downto 0);
   begin
      pulse_reset;

      -- =====================================================================
      -- Test 1: RSP_LTV_ADDR3 (clean zero-init V0..V7, then warm-boot golden)
      -- =====================================================================
      run_ltv_addr3(
         expected_crc => x"CBFBB802",
         expected_v0  => (x"10040000", x"00000000", x"00000000", x"00000000"),
         label_str    => "RSP_LTV_ADDR3 (zero-init)"
      );
      -- Verify diagonal elements V1[1]..V7[7] explicitly.
      expect_bus_rd(x"00110", x"00000444", "LTV V1[1]");
      expect_bus_rd(x"00124", x"10050000", "LTV V2[2]");
      expect_bus_rd(x"00134", x"00000555", "LTV V3[3]");
      expect_bus_rd(x"00148", x"10020000", "LTV V4[4]");
      expect_bus_rd(x"00158", x"00000222", "LTV V5[5]");
      expect_bus_rd(x"0016C", x"10030000", "LTV V6[6]");
      expect_bus_rd(x"0017C", x"00000333", "LTV V7[7]");

      -- Reproduce the exact warm-boot V0..V7 state from hwtest-v2-pal-n64.log:
      -- test_rsp_stv_unaligned loads V0..V7 with (r<<4)|b, then arm_rsp_reset_sentinel
      -- updates V1/V2/V3, followed by a soft reset and test_rsp_ltv_addr3.
      for r in 0 to 7 loop
         for w in 0 to 3 loop
            byte_w := (to_unsigned(r * 16 + w * 4, 8) &
                       to_unsigned(r * 16 + w * 4 + 1, 8) &
                       to_unsigned(r * 16 + w * 4 + 2, 8) &
                       to_unsigned(r * 16 + w * 4 + 3, 8));
            bus_wr(to_unsigned(r * 16 + w * 4, 20), std_logic_vector(byte_w));
         end loop;
      end loop;
      load_imem(PROG_LOAD_STV_V0_V7);
      run_and_wait(x"000");

      for i in 0 to 3 loop
         bus_wr(to_unsigned(16#80# + i * 4, 20), SENTINEL_V1(i));
         bus_wr(to_unsigned(16#90# + i * 4, 20), SENTINEL_V2(i));
      end loop;
      load_imem(PROG_RESET_SENTINEL);
      run_and_wait(x"000");

      -- Soft reset preserves V0..V7 on real N64 silicon.
      pulse_reset;

      run_ltv_addr3(
         expected_crc => x"3ED2E14B",
         expected_v0  => (x"10040203", x"04050607", x"08090A0B", x"0C0D0E0F"),
         label_str    => "RSP_LTV_ADDR3 (PAL N64 warm-boot)"
      );
      report "PASS: RSP_LTV_ADDR3";

      -- =====================================================================
      -- Test 2: RSP_SINGLE_STEP (st=0x0023, pc=0x0004, and IRQ on break)
      -- =====================================================================
      load_imem(PROG_SSTEP);
      -- SET_HALT | CLR_BROKE | CLR_INTR | CLR_INTR_ON_BREAK
      bus_wr(REG_SP_STATUS, x"0000008E");
      bus_wr(REG_SP_PC, x"00000000");
      -- SET_SSTEP (bit 6) | CLR_HALT (bit 0)
      bus_wr(REG_SP_STATUS, x"00000041");
      wait_halt("RSP_SINGLE_STEP", 100);

      bus_rd(REG_SP_PC, pc_val);
      bus_rd(REG_SP_STATUS, st);
      assert pc_val(11 downto 0) = x"004"
         report "RSP_SINGLE_STEP: PC mismatch: got 0x" & to_hstring(pc_val)
         severity failure;
      assert st = x"00000023"
         report "RSP_SINGLE_STEP: SP_STATUS mismatch: got 0x" & to_hstring(st) & " expected 0x00000023"
         severity failure;
      assert irq_out = '0'
         report "RSP_SINGLE_STEP: unexpected irq_out with INTR_ON_BREAK=0"
         severity failure;

      -- Step once more with INTR_ON_BREAK enabled (mirrors BREAK path; golden log runs with INTR_ON_BREAK=0).
      -- CLR_BROKE (bit 2) | SET_INTR_ON_BREAK (bit 8) | CLR_HALT (bit 0)
      bus_wr(REG_SP_STATUS, x"00000105");
      wait_halt("RSP_SINGLE_STEP step 2", 100);

      bus_rd(REG_SP_PC, pc_val);
      bus_rd(REG_SP_STATUS, st);
      assert pc_val(11 downto 0) = x"008"
         report "RSP_SINGLE_STEP step 2: PC mismatch: got 0x" & to_hstring(pc_val)
         severity failure;
      assert st = x"00000063"
         report "RSP_SINGLE_STEP step 2: SP_STATUS mismatch: got 0x" & to_hstring(st) & " expected 0x00000063"
         severity failure;
      assert irq_out = '1'
         report "RSP_SINGLE_STEP step 2: expected irq_out=1 with INTR_ON_BREAK=1"
         severity failure;

      -- Clean up SSTEP / INTR_ON_BREAK / BROKE / IRQ / HALT
      bus_wr(REG_SP_STATUS, x"000000AE");
      assert irq_out = '0' report "RSP_SINGLE_STEP cleanup: irq_out did not clear" severity failure;
      report "PASS: RSP_SINGLE_STEP";

      -- =====================================================================
      -- Test 3: RSP_DMA_FULL_PENDING (DMA 3 ignored while DMA_FULL=1)
      -- =====================================================================
      for i in 0 to 191 loop
         bus_wr(to_unsigned(i * 4, 20), x"AAAAAAAA");
      end loop;

      -- DMA 1: 2 lines x 768 bytes (skip=0) from buf1 (0x11111111) -> DMEM 0x000
      start_dma(x"00000000", std_logic_vector(SP_BUF1_PHYS), REG_SP_RD_LEN, (1 * 4096) + (768 - 1));

      -- Immediately active: DMA_BUSY=1, DMA_FULL=0
      bus_rd(REG_SP_STATUS, st);
      assert st(2) = '1' and st(3) = '0'
         report "RSP_DMA_FULL_PENDING: expected active1 (DMA_BUSY=1, DMA_FULL=0), got SP_STATUS=0x"
                & to_hstring(st)
         severity failure;

      -- DMA 2 (pending slot): 64 bytes of 0x22222222 -> DMEM 0x000
      start_dma(x"00000000", std_logic_vector(SP_BUF2_PHYS), REG_SP_RD_LEN, 64 - 1);

      bus_rd(REG_SP_DMA_FULL, f2);
      bus_rd(REG_SP_DMA_BUSY, b2);
      assert f2(0) = '1' and b2(0) = '1'
         report "RSP_DMA_FULL_PENDING: expected full2=1 busy2=1, got full2=" & to_hstring(f2)
                & " busy2=" & to_hstring(b2)
         severity failure;

      -- DMA 3 while DMA_FULL=1: 64 bytes of 0x33333333 -> DMEM 0x100 (must be ignored!)
      start_dma(x"00000100", std_logic_vector(SP_BUF3_PHYS), REG_SP_RD_LEN, 64 - 1);

      bus_rd(REG_SP_DMA_FULL, f3);
      assert f3(0) = '1'
         report "RSP_DMA_FULL_PENDING: expected full3=1, got " & to_hstring(f3)
         severity failure;

      wait_dma_idle;

      -- Verify completed length register reads 0xFF8
      bus_rd(REG_SP_RD_LEN, v);
      assert v(11 downto 3) = "111111111"
         report "RSP_DMA_FULL_PENDING: expected SP_RD_LEN[11:3]=0x1FF after idle, got 0x" & to_hstring(v)
         severity failure;

      -- Verify DMEM contents match Real PAL N64: dmem0=0x22222222, dmem100=0x11111111, dmem200=0x11111111
      expect_bus_rd(x"00000", x"22222222", "RSP_DMA_FULL_PENDING dmem0");
      expect_bus_rd(x"0003C", x"22222222", "RSP_DMA_FULL_PENDING dmem3C");
      expect_bus_rd(x"00040", x"11111111", "RSP_DMA_FULL_PENDING dmem40");
      expect_bus_rd(x"00100", x"11111111", "RSP_DMA_FULL_PENDING dmem100");
      expect_bus_rd(x"00200", x"11111111", "RSP_DMA_FULL_PENDING dmem200");

      -- Also verify pending SP->RDRAM write DMA (SP_WR_LEN) is protected while DMA_FULL=1,
      -- including direction (dma_next_isWrite) and length against an ignored SP_RD_LEN:
      -- DMA 1: RDRAM->DMEM read (512 bytes of 0x11111111 -> DMEM 0x200)
      -- DMA 2 (pending): DMEM 0x000 (0x22222222) -> RDRAM 0x002A6000 (16 bytes)
      -- DMA 3 (ignored): RDRAM buf3 (0x33333333) -> DMEM 0x100 (64 bytes, opposite direction & length)
      wait until rising_edge(clk1x);
      wr_log_clear <= '1';
      wait until rising_edge(clk1x);
      wr_log_clear <= '0';

      start_dma(x"00000200", std_logic_vector(SP_BUF1_PHYS), REG_SP_RD_LEN, 512 - 1);
      start_dma(x"00000000", x"002A6000", REG_SP_WR_LEN, 16 - 1);

      bus_rd(REG_SP_DMA_FULL, f2);
      assert f2(0) = '1' report "RSP_DMA_FULL_PENDING write: expected full2=1" severity failure;

      start_dma(x"00000100", std_logic_vector(SP_BUF3_PHYS), REG_SP_RD_LEN, 64 - 1);

      wait_dma_idle;

      assert wr_log_count = 2
         report "RSP_DMA_FULL_PENDING write: expected 2 64-bit writes, got " & integer'image(wr_log_count)
         severity failure;
      assert wr_log_addrs(0) = x"2A6000" and wr_log_addrs(1) = x"2A6008"
         report "RSP_DMA_FULL_PENDING write: wrong RDRAM target addr 0x" & to_hstring(wr_log_addrs(0))
         severity failure;
      assert wr_log_data(0) = x"2222222222222222" and wr_log_data(1) = x"2222222222222222"
         report "RSP_DMA_FULL_PENDING write: wrong write data 0x" & to_hstring(wr_log_data(0))
         severity failure;
      expect_bus_rd(x"00100", x"11111111", "RSP_DMA_FULL_PENDING write ignored rd dmem100");

      -- Verify immediate SP->RDRAM write DMA launch from idle (dma_isWrite='1' direct path).
      wait until rising_edge(clk1x);
      wr_log_clear <= '1';
      wait until rising_edge(clk1x);
      wr_log_clear <= '0';

      start_dma(x"00000000", x"002A8000", REG_SP_WR_LEN, 8 - 1);
      wait_dma_idle;

      assert wr_log_count = 1
         report "RSP idle write DMA: expected 1 64-bit write, got " & integer'image(wr_log_count)
         severity failure;
      assert wr_log_addrs(0) = x"2A8000"
         report "RSP idle write DMA: wrong RDRAM addr 0x" & to_hstring(wr_log_addrs(0))
         severity failure;
      assert wr_log_data(0) = x"2222222222222222"
         report "RSP idle write DMA: wrong write data 0x" & to_hstring(wr_log_data(0))
         severity failure;
      report "PASS: RSP_DMA_FULL_PENDING";

      report "ALL RSP REGRESSION TESTS PASSED";
      sim_done <= true;
      wait;
   end process;

end architecture sim;
