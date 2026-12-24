-- Regression testbench for SI and PIF (#7 / commit f9b1363):
-- 1. SI_DRAM_ADDR 4-byte alignment (mask ~3) rather than 8-byte truncation.
-- 2. Odd 4-byte-aligned SI Write and Read DMAs transfer exact 64 bytes without
--    corrupting neighboring 32-bit RDRAM words.
-- 3. Joybus channel list executes immediately on SI Write DMA when control byte
--    0x3F bit 0 is set, and bit 0 clears immediately while preserving bits 7:1.
-- 4. Immediately following SI Read DMA returns fresh Joybus responses without
--    double-executing; subsequent SI Read DMA without a new write re-polls.
-- 5. Non-Joybus PIF control commands (e.g. init 0x20) still work without
--    triggering Joybus execution.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_si_pif is
end entity tb_si_pif;

architecture sim of tb_si_pif is
   constant SI_REG_DRAM_ADDR      : unsigned(19 downto 0) := x"00000";
   constant SI_REG_PIF_ADDR_RD64B : unsigned(19 downto 0) := x"00004";
   constant SI_REG_PIF_ADDR_WR4B  : unsigned(19 downto 0) := x"00008";
   constant SI_REG_PIF_ADDR_WR64B : unsigned(19 downto 0) := x"00010";
   constant SI_REG_PIF_ADDR_RD4B  : unsigned(19 downto 0) := x"00014";
   constant SI_REG_STATUS         : unsigned(19 downto 0) := x"00018";

   constant PIF_RAM_BASE_DMA      : std_logic_vector(31 downto 0) := x"1FC007C0";

   constant RDRAM_WORDS           : natural := 128; -- 1024 bytes (0x000..0x3FF)
   type rdram_t is array (0 to RDRAM_WORDS - 1) of std_logic_vector(63 downto 0);

   signal clk1x            : std_logic := '0';
   signal reset            : std_logic := '1';

   -- SI <-> PIF interconnect
   signal sipif_ramreq     : std_logic;
   signal sipif_addr       : unsigned(5 downto 0);
   signal sipif_writeEna   : std_logic;
   signal sipif_writeData  : std_logic_vector(7 downto 0);
   signal sipif_ramgrant   : std_logic;
   signal sipif_readData   : std_logic_vector(7 downto 0);
   signal sipif_writeProc  : std_logic;
   signal sipif_readProc   : std_logic;
   signal sipif_procDone   : std_logic;

   -- SI bus & IRQ
   signal si_irq           : std_logic;
   signal si_bus_addr      : unsigned(19 downto 0) := (others => '0');
   signal si_bus_dataWrite : std_logic_vector(31 downto 0) := (others => '0');
   signal si_bus_read      : std_logic := '0';
   signal si_bus_write     : std_logic := '0';
   signal si_bus_dataRead  : std_logic_vector(31 downto 0);
   signal si_bus_done      : std_logic;

   -- SI <-> RDRAM
   signal rdram_request    : std_logic;
   signal rdram_rnw        : std_logic;
   signal rdram_address    : unsigned(27 downto 0);
   signal rdram_writeMask  : std_logic_vector(7 downto 0);
   signal rdram_dataWrite  : std_logic_vector(63 downto 0);
   signal rdram_done       : std_logic := '0';
   signal rdram_dataRead   : std_logic_vector(63 downto 0) := (others => '0');

   -- Testbench RDRAM model & preload port
   signal rdram            : rdram_t := (others => (others => '0'));
   signal tb_rdram_wr      : std_logic := '0';
   signal tb_rdram_baddr   : natural range 0 to RDRAM_WORDS * 8 - 1 := 0;
   signal tb_rdram_wbyte   : std_logic_vector(7 downto 0) := (others => '0');

   -- PIF CPU bus & status
   signal pif_error         : std_logic;
   signal pif_isIdle        : std_logic;
   signal pif_bus_addr      : unsigned(10 downto 0) := (others => '0');
   signal pif_bus_dataWrite : std_logic_vector(31 downto 0) := (others => '0');
   signal pif_bus_read      : std_logic := '0';
   signal pif_bus_write     : std_logic := '0';
   signal pif_bus_dataRead  : std_logic_vector(31 downto 0);
   signal pif_bus_done      : std_logic;

   -- PIF <-> Joybus mock
   signal command_start      : std_logic;
   signal command_padindex   : unsigned(1 downto 0);
   signal command_receiveCnt : unsigned(5 downto 0);
   signal toPad_ena          : std_logic;
   signal toPad_data         : std_logic_vector(7 downto 0);
   signal toPIF_timeout      : std_logic := '0';
   signal toPIF_ena          : std_logic := '0';
   signal toPIF_data         : std_logic_vector(7 downto 0) := (others => '0');

   signal joybus_exec_count  : natural := 0;
   signal joybus_last_cmd    : std_logic_vector(7 downto 0) := (others => '0');

   function rdram_get_byte(mem : rdram_t; byte_addr : natural) return std_logic_vector is
      constant word_idx : natural := byte_addr / 8;
      constant lane     : natural := byte_addr mod 8;
   begin
      return mem(word_idx)(lane * 8 + 7 downto lane * 8);
   end function;

begin

   u_si : entity work.SI
      port map (
         clk1x            => clk1x,
         ce               => '1',
         reset            => reset,

         irq_out          => si_irq,

         SIPIF_ramreq     => sipif_ramreq,
         SIPIF_addr       => sipif_addr,
         SIPIF_writeEna   => sipif_writeEna,
         SIPIF_writeData  => sipif_writeData,
         SIPIF_ramgrant   => sipif_ramgrant,
         SIPIF_readData   => sipif_readData,

         SIPIF_writeProc  => sipif_writeProc,
         SIPIF_readProc   => sipif_readProc,
         SIPIF_ProcDone   => sipif_procDone,

         bus_addr         => si_bus_addr,
         bus_dataWrite    => si_bus_dataWrite,
         bus_read         => si_bus_read,
         bus_write        => si_bus_write,
         bus_dataRead     => si_bus_dataRead,
         bus_done         => si_bus_done,

         pif_bus_addr     => pif_bus_addr,
         pif_bus_read     => pif_bus_read,
         pif_bus_write    => pif_bus_write,

         rdram_request    => rdram_request,
         rdram_rnw        => rdram_rnw,
         rdram_address    => rdram_address,
         rdram_burstcount => open,
         rdram_writeMask  => rdram_writeMask,
         rdram_dataWrite  => rdram_dataWrite,
         rdram_done       => rdram_done,
         rdram_dataRead   => rdram_dataRead
      );

   u_pif : entity work.pif
      port map (
         clk1x              => clk1x,
         ce                 => '1',
         reset              => reset,
         softreset          => '0',

         second_ena         => '0',
         hpsRTC             => (others => '0'),

         PIFCOMPARE         => '0',
         REGION             => "00",
         CICTYPE            => "0001", -- CIC-NUS-6102
         SAVETYPE           => "000",

         error              => pif_error,
         isIdle             => pif_isIdle,

         command_start      => command_start,
         command_padindex   => command_padindex,
         command_sendCnt    => open,
         command_receiveCnt => command_receiveCnt,
         toPad_ena          => toPad_ena,
         toPad_data         => toPad_data,
         toPad_ready        => '1',
         toPIF_timeout      => toPIF_timeout,
         toPIF_ena          => toPIF_ena,
         toPIF_data         => toPIF_data,

         toPIF_timeout1     => '0',
         toPIF_ena1         => '0',
         toPIF_data1        => (others => '0'),
         toPIF_timeout2     => '0',
         toPIF_ena2         => '0',
         toPIF_data2        => (others => '0'),

         pifrom_wraddress   => (others => '0'),
         pifrom_wrdata      => (others => '0'),
         pifrom_wren        => '0',

         SIPIF_ramreq       => sipif_ramreq,
         SIPIF_addr         => sipif_addr,
         SIPIF_writeEna     => sipif_writeEna,
         SIPIF_writeData    => sipif_writeData,
         SIPIF_ramgrant     => sipif_ramgrant,
         SIPIF_readData     => sipif_readData,

         SIPIF_writeProc    => sipif_writeProc,
         SIPIF_readProc     => sipif_readProc,
         SIPIF_ProcDone     => sipif_procDone,

         bus_addr           => pif_bus_addr,
         bus_dataWrite      => pif_bus_dataWrite,
         bus_read           => pif_bus_read,
         bus_write          => pif_bus_write,
         bus_dataRead       => pif_bus_dataRead,
         bus_done           => pif_bus_done,

         eeprom_addr        => (others => '0'),
         eeprom_wren        => '0',
         eeprom_in          => (others => '0'),
         eeprom_out         => open,
         eeprom_change      => open,

         SS_reset           => '0',
         loading_savestate  => '0',
         SS_DataWrite       => (others => '0'),
         SS_Adr             => (others => '0'),
         SS_wren            => '0',
         SS_rden            => '0',
         SS_DataRead        => open,
         SS_idle            => open
      );

   -- Single-cycle behavioral RDRAM model honoring 8-byte write masks.
   rdram_proc : process (clk1x)
      variable word_idx : natural;
      variable lane     : natural;
   begin
      if rising_edge(clk1x) then
         rdram_done <= '0';

         if tb_rdram_wr = '1' then
            word_idx := tb_rdram_baddr / 8;
            lane     := tb_rdram_baddr mod 8;
            rdram(word_idx)(lane * 8 + 7 downto lane * 8) <= tb_rdram_wbyte;
         end if;

         if rdram_request = '1' then
            assert rdram_address(2 downto 0) = "000"
               report "SI issued non-8-byte-aligned RDRAM address: 0x" & to_hstring(rdram_address)
               severity error;
            word_idx := to_integer(rdram_address(9 downto 3));
            if rdram_rnw = '1' then
               rdram_dataRead <= rdram(word_idx);
            else
               for b in 0 to 7 loop
                  if rdram_writeMask(b) = '1' then
                     rdram(word_idx)(b * 8 + 7 downto b * 8) <= rdram_dataWrite(b * 8 + 7 downto b * 8);
                  end if;
               end loop;
            end if;
            rdram_done <= '1';
         end if;
      end if;
   end process;

   -- Mock Joybus responder for channel 0 status command (0x00, recv 3 bytes).
   -- Returns (0x05, 0x00, poll_number) so every Joybus execution is distinguishable.
   joybus_mock : process (clk1x)
      variable resp_active : boolean := false;
      variable resp_idx    : natural range 0 to 3 := 0;
      variable poll_num    : natural := 0;
   begin
      if rising_edge(clk1x) then
         toPIF_ena     <= '0';
         toPIF_timeout <= '0';

         if reset = '1' then
            resp_active       := false;
            resp_idx          := 0;
            poll_num          := 0;
            joybus_exec_count <= 0;
            joybus_last_cmd   <= (others => '0');
         else
            if resp_active then
               toPIF_ena <= '1';
               case resp_idx is
                  when 0      => toPIF_data <= x"05";
                  when 1      => toPIF_data <= x"00";
                  when others => toPIF_data <= std_logic_vector(to_unsigned(poll_num, 8));
               end case;
               if resp_idx = 2 then
                  resp_active := false;
               else
                  resp_idx := resp_idx + 1;
               end if;
            elsif command_start = '1' and toPad_ena = '1' then
               poll_num          := poll_num + 1;
               joybus_exec_count <= poll_num;
               joybus_last_cmd   <= toPad_data;
               if command_padindex = 0 and toPad_data = x"00" and command_receiveCnt = 3 then
                  resp_active := true;
                  resp_idx    := 0;
               else
                  toPIF_timeout <= '1';
               end if;
            end if;
         end if;
      end if;
   end process;

   stim : process
      procedure tick is
      begin
         clk1x <= '0';
         wait for 5 ns;
         clk1x <= '1';
         wait for 5 ns;
      end procedure;

      procedure rdram_poke_byte(byte_addr : natural; val : std_logic_vector(7 downto 0)) is
      begin
         tb_rdram_wr    <= '1';
         tb_rdram_baddr <= byte_addr;
         tb_rdram_wbyte <= val;
         tick;
         tb_rdram_wr <= '0';
      end procedure;

      procedure rdram_poke_word(byte_addr : natural; val : std_logic_vector(31 downto 0)) is
      begin
         for i in 0 to 3 loop
            rdram_poke_byte(byte_addr + i, val((3 - i) * 8 + 7 downto (3 - i) * 8));
         end loop;
      end procedure;

      procedure si_write(reg : unsigned(19 downto 0); val : std_logic_vector(31 downto 0)) is
      begin
         si_bus_addr      <= reg;
         si_bus_dataWrite <= val;
         si_bus_write     <= '1';
         tick;
         si_bus_write <= '0';
         assert si_bus_done = '1'
            report "SI bus write did not assert bus_done"
            severity error;
      end procedure;

      procedure si_read(reg : unsigned(19 downto 0); variable val : out std_logic_vector(31 downto 0)) is
      begin
         si_bus_addr <= reg;
         si_bus_read <= '1';
         tick;
         si_bus_read <= '0';
         assert si_bus_done = '1'
            report "SI bus read did not assert bus_done"
            severity error;
         val := si_bus_dataRead;
      end procedure;

      procedure pif_read_word(addr : unsigned(10 downto 0); variable val : out std_logic_vector(31 downto 0)) is
         variable guard : natural := 0;
      begin
         pif_bus_addr <= addr;
         pif_bus_read <= '1';
         tick;
         pif_bus_read <= '0';
         while pif_bus_done = '0' loop
            tick;
            guard := guard + 1;
            assert guard < 1000
               report "Timed out waiting for PIF bus read at 0x" & to_hstring(addr)
               severity failure;
         end loop;
         val := pif_bus_dataRead;
      end procedure;

      -- Mirrors memorymux.vhd bus_PIF_dataWrite byte ordering (byte 0 in bits 7..0).
      procedure pif_write_word(addr : unsigned(10 downto 0); val : std_logic_vector(31 downto 0)) is
         variable guard : natural := 0;
      begin
         pif_bus_addr      <= addr;
         pif_bus_dataWrite <= val(7 downto 0) & val(15 downto 8) & val(23 downto 16) & val(31 downto 24);
         pif_bus_write     <= '1';
         tick;
         pif_bus_write <= '0';
         while pif_bus_done = '0' loop
            tick;
            guard := guard + 1;
            assert guard < 1000
               report "Timed out waiting for PIF bus write at 0x" & to_hstring(addr)
               severity failure;
         end loop;
         -- Hold bus_addr/bus_dataWrite for one extra cycle while PIF's registered
         -- pifram_wren commits into iPIFRAM (matching memorymux WAITSLOW hold).
         tick;
      end procedure;

      procedure run_si_dma(
         label_str : string;
         dram_addr : std_logic_vector(31 downto 0);
         cmd_reg   : unsigned(19 downto 0);
         pif_addr  : std_logic_vector(31 downto 0) := PIF_RAM_BASE_DMA
      ) is
         variable guard  : natural := 0;
         variable status : std_logic_vector(31 downto 0);
      begin
         si_write(SI_REG_DRAM_ADDR, dram_addr);
         si_write(cmd_reg, pif_addr);
         while si_irq = '0' loop
            assert pif_error = '0'
               report label_str & ": unexpected pif_error during DMA"
               severity error;
            tick;
            guard := guard + 1;
            assert guard < 40000
               report label_str & ": timed out waiting for SI DMA IRQ"
               severity failure;
         end loop;

         si_read(SI_REG_STATUS, status);
         assert status(0) = '0' and status(12) = '1'
            report label_str & ": expected DMA_busy=0 and IRQ=1 in SI_STATUS, got 0x" & to_hstring(status)
            severity error;

         -- Clear SI interrupt.
         si_write(SI_REG_STATUS, x"00000000");
         assert si_irq = '0'
            report label_str & ": writing SI_STATUS did not clear si_irq"
            severity error;
      end procedure;

      procedure check_rdram_byte(label_str : string; byte_addr : natural; expected : std_logic_vector(7 downto 0)) is
         variable got : std_logic_vector(7 downto 0);
      begin
         got := rdram_get_byte(rdram, byte_addr);
         assert got = expected
            report label_str & ": RDRAM[0x" & to_hstring(to_unsigned(byte_addr, 12)) &
                   "] expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      procedure check_rdram_word(label_str : string; byte_addr : natural; expected : std_logic_vector(31 downto 0)) is
      begin
         for i in 0 to 3 loop
            check_rdram_byte(label_str, byte_addr + i, expected((3 - i) * 8 + 7 downto (3 - i) * 8));
         end loop;
      end procedure;

      procedure poke_joybus_status_block(base_addr : natural; ctrl_byte : std_logic_vector(7 downto 0)) is
      begin
         -- Channel 0: tx=1, rx=3, cmd=0x00 (status), 3 response slots, terminator 0xFE.
         rdram_poke_byte(base_addr + 0, x"01");
         rdram_poke_byte(base_addr + 1, x"03");
         rdram_poke_byte(base_addr + 2, x"00");
         rdram_poke_byte(base_addr + 3, x"AA");
         rdram_poke_byte(base_addr + 4, x"BB");
         rdram_poke_byte(base_addr + 5, x"CC");
         rdram_poke_byte(base_addr + 6, x"FE");
         -- Per-offset pattern across bytes 7..62 so every 32-bit beat is distinguishable.
         for i in 7 to 62 loop
            rdram_poke_byte(base_addr + i, std_logic_vector(to_unsigned(16#30# + i, 8)));
         end loop;
         rdram_poke_byte(base_addr + 63, ctrl_byte);
      end procedure;

      variable reg_val   : std_logic_vector(31 downto 0);
      variable pif_word  : std_logic_vector(31 downto 0);
      variable guard     : natural;
   begin
      -- Reset SI and PIF, then wait for PIF startup RAM clear to finish.
      reset <= '1';
      for i in 0 to 3 loop
         tick;
      end loop;
      reset <= '0';

      guard := 0;
      while pif_isIdle = '0' loop
         tick;
         guard := guard + 1;
         assert guard < 500
            report "Timed out waiting for PIF post-reset idle"
            severity failure;
      end loop;

      -- 1. SI_DRAM_ADDR 4-byte alignment (~3) rather than 8-byte truncation (~7).
      si_write(SI_REG_DRAM_ADDR, x"00000007");
      si_read(SI_REG_DRAM_ADDR, reg_val);
      assert reg_val = x"00000004"
         report "SI_DRAM_ADDR(0x7): expected 0x00000004 (4-byte aligned), got 0x" & to_hstring(reg_val)
         severity error;

      si_write(SI_REG_DRAM_ADDR, x"0012345E");
      si_read(SI_REG_DRAM_ADDR, reg_val);
      assert reg_val = x"0012345C"
         report "SI_DRAM_ADDR(0x12345E): expected 0x0012345C, got 0x" & to_hstring(reg_val)
         severity error;

      -- 2. Prepare a 64-byte Joybus command block at odd 4-byte-aligned RDRAM address 0x004.
      --    Surround with sentinels at 0x000..0x003 and 0x044..0x047 to prove odd alignment
      --    reads bytes 0x004..0x043 rather than truncating to 0x000.
      for i in 0 to 3 loop
         rdram_poke_byte(i, x"A5");
         rdram_poke_byte(16#44# + i, x"5A");
      end loop;
      -- Control byte 0x3F = 0x81 (bit 0 = Joybus execute, bit 7 = preserve check).
      poke_joybus_status_block(16#04#, x"81");

      -- Trigger SI Write DMA from odd 4-byte-aligned address 0x004 (pass 0x007 to also test masking).
      run_si_dma("SI_WRITE_DMA_ODD_ALIGN", x"00000007", SI_REG_PIF_ADDR_WR64B);

      -- 3. Regression check (#7): Joybus MUST have executed during SI Write DMA,
      --    and control byte 0x3F bit 0 MUST already be cleared (0x81 -> 0x80) BEFORE any SI Read DMA.
      assert joybus_exec_count = 1
         report "Joybus did not execute on SI Write DMA: exec_count=" & integer'image(joybus_exec_count)
         severity error;
      assert joybus_last_cmd = x"00"
         report "Unexpected Joybus command byte: 0x" & to_hstring(joybus_last_cmd)
         severity error;

      -- Inspect PIF RAM word 15 (0x7FC..0x7FF) directly over CPU bus before any SI Read DMA.
      -- PIF bus_dataRead is big-endian byte-swapped, so byte 0x3F is in bits (7 downto 0).
      pif_read_word(11x"7FC", pif_word);
      assert pif_word(7 downto 0) = x"80"
         report "PIF control byte 0x3F not cleared immediately on write (or bit 7 clobbered): got 0x" &
                to_hstring(pif_word(7 downto 0))
         severity error;

      -- 4. Prepare odd 4-byte-aligned destination 0x084 surrounded by sentinel words at
      --    0x080..0x083 and 0x0C4..0x0C7, then perform immediately following SI Read DMA.
      for i in 0 to 3 loop
         rdram_poke_byte(16#80# + i, std_logic_vector(to_unsigned(16#C0# + i, 8)));
         rdram_poke_byte(16#C4# + i, std_logic_vector(to_unsigned(16#D0# + i, 8)));
      end loop;
      for i in 0 to 63 loop
         rdram_poke_byte(16#84# + i, x"EE");
      end loop;

      run_si_dma("SI_READ_DMA_ODD_ALIGN", x"00000084", SI_REG_PIF_ADDR_RD64B);

      -- Must NOT double-execute Joybus (joybus_fresh suppresses re-execution on immediate read).
      assert joybus_exec_count = 1
         report "SI Read DMA immediately after Write DMA double-executed Joybus: exec_count=" &
                integer'image(joybus_exec_count)
         severity error;

      -- Verify all 64 transferred bytes: Joybus response, interior pattern across all beats, and control byte.
      check_rdram_byte("READ1_TX",   16#84# + 0,  x"01");
      check_rdram_byte("READ1_RX",   16#84# + 1,  x"03");
      check_rdram_byte("READ1_CMD",  16#84# + 2,  x"00");
      check_rdram_byte("READ1_R0",   16#84# + 3,  x"05");
      check_rdram_byte("READ1_R1",   16#84# + 4,  x"00");
      check_rdram_byte("READ1_R2",   16#84# + 5,  x"01");
      check_rdram_byte("READ1_END",  16#84# + 6,  x"FE");
      for i in 7 to 62 loop
         check_rdram_byte("READ1_PAD", 16#84# + i, std_logic_vector(to_unsigned(16#30# + i, 8)));
      end loop;
      check_rdram_byte("READ1_CTRL", 16#84# + 63, x"80");

      -- Neighboring 32-bit RDRAM words MUST be untouched by masked 32-bit beats.
      for i in 0 to 3 loop
         check_rdram_byte("SENTINEL_LO", 16#80# + i, std_logic_vector(to_unsigned(16#C0# + i, 8)));
         check_rdram_byte("SENTINEL_HI", 16#C4# + i, std_logic_vector(to_unsigned(16#D0# + i, 8)));
      end loop;

      -- 5. Second consecutive SI Read DMA (without an intervening write) MUST re-poll Joybus
      --    (libultra osContStartReadData pattern) and return poll #2's fresh payload.
      for i in 0 to 63 loop
         rdram_poke_byte(16#100# + i, x"77");
      end loop;

      run_si_dma("SI_READ_DMA_REPOLL", x"00000100", SI_REG_PIF_ADDR_RD64B);

      assert joybus_exec_count = 2
         report "Subsequent SI Read DMA without write did not re-poll Joybus: exec_count=" &
                integer'image(joybus_exec_count)
         severity error;
      check_rdram_byte("READ2_R0",   16#100# + 3,  x"05");
      check_rdram_byte("READ2_R1",   16#100# + 4,  x"00");
      check_rdram_byte("READ2_R2",   16#100# + 5,  x"02");
      check_rdram_byte("READ2_CTRL", 16#100# + 63, x"80");

      -- 6. Explicit control byte 0x3F = 0x01 (only bit 0 set) MUST execute Joybus on write
      --    and clear immediately to 0x00 (catches pre-f9b1363 `unsigned(ram_q_b) > 1` gating).
      poke_joybus_status_block(16#140#, x"01");
      run_si_dma("SI_WRITE_DMA_CTRL_01", x"00000140", SI_REG_PIF_ADDR_WR64B);

      assert joybus_exec_count = 3
         report "Control byte 0x01 did not execute Joybus on SI Write DMA: exec_count=" &
                integer'image(joybus_exec_count)
         severity error;

      pif_read_word(11x"7FC", pif_word);
      assert pif_word(7 downto 0) = x"00"
         report "PIF control byte 0x01 not cleared immediately to 0x00 on write: got 0x" &
                to_hstring(pif_word(7 downto 0))
         severity error;

      for i in 0 to 63 loop
         rdram_poke_byte(16#180# + i, x"66");
      end loop;
      run_si_dma("SI_READ_DMA_AFTER_01", x"00000180", SI_REG_PIF_ADDR_RD64B);

      assert joybus_exec_count = 3
         report "SI Read DMA immediately after 0x01 Write DMA double-executed Joybus: exec_count=" &
                integer'image(joybus_exec_count)
         severity error;
      check_rdram_byte("READ3_R0",   16#180# + 3,  x"05");
      check_rdram_byte("READ3_R1",   16#180# + 4,  x"00");
      check_rdram_byte("READ3_R2",   16#180# + 5,  x"03");
      check_rdram_byte("READ3_CTRL", 16#180# + 63, x"00");

      -- 7. Non-Joybus PIF control command (0x20 init) with a valid Joybus channel list
      --    sets bit 7, clears bit 5, and MUST NOT execute Joybus.
      poke_joybus_status_block(16#1C0#, x"20");
      run_si_dma("SI_WRITE_DMA_INIT_CMD", x"000001C0", SI_REG_PIF_ADDR_WR64B);

      assert joybus_exec_count = 3
         report "PIF init command 0x20 unexpectedly triggered Joybus: exec_count=" &
                integer'image(joybus_exec_count)
         severity error;

      pif_read_word(11x"7FC", pif_word);
      assert pif_word(7 downto 0) = x"80"
         report "PIF init command 0x20 expected control byte 0x80, got 0x" &
                to_hstring(pif_word(7 downto 0))
         severity error;

      -- 8. SI_DMA_4B_EXT regression (hwtest v2):
      --    Direct PIF RAM writes latch PIF address (0x7E0 then 0x7E4). Writing
      --    0x1FC007E0 to SI_PIF_AD_WR4B writes that word to the latched address
      --    (0x7E4, leaving 0x7E0 untouched) and asserts SI IRQ. Writing
      --    SI_PIF_AD_RD4B does not overwrite RDRAM and does not raise SI IRQ.
      rdram_poke_word(16#200#, x"24681357");
      pif_write_word(11x"7E0", x"00000000");
      pif_write_word(11x"7E4", x"5A5AA5A5");

      run_si_dma("SI_DMA_4B_EXT", x"00000200", SI_REG_PIF_ADDR_WR4B, x"1FC007E0");

      pif_read_word(11x"7E0", pif_word);
      assert pif_word = x"00000000"
         report "SI_DMA_4B_EXT: expected wr4_pif=0x00000000, got 0x" & to_hstring(pif_word)
         severity error;

      pif_read_word(11x"7E4", pif_word);
      assert pif_word = x"1FC007E0"
         report "SI_DMA_4B_EXT: expected wr4_adj=0x1FC007E0, got 0x" & to_hstring(pif_word)
         severity error;

      -- RD4B leaves RDRAM intact and does not raise SI IRQ.
      pif_write_word(11x"7E4", x"CAFEBABE");
      rdram_poke_word(16#210#, x"DEADBEEF");
      rdram_poke_word(16#214#, x"A5A55A5A");

      si_write(SI_REG_DRAM_ADDR, x"00000210");
      si_write(SI_REG_PIF_ADDR_RD4B, x"1FC007E4");
      for i in 0 to 255 loop
         tick;
      end loop;

      si_read(SI_REG_STATUS, reg_val);
      assert si_irq = '0' and reg_val(0) = '0' and reg_val(12) = '0'
         report "SI_DMA_4B_EXT: expected rd4_irq=0 and DMA_busy=0 after RD4B, got 0x" & to_hstring(reg_val)
         severity error;
      check_rdram_word("RD4B_DRAM", 16#210#, x"DEADBEEF");
      check_rdram_word("RD4B_ADJ",  16#214#, x"A5A55A5A");

      -- WR4B when latched PIF address is in PIF ROM (< 0x7C0) must still raise IRQ
      -- without corrupting PIF RAM word 0x7C0.
      pif_write_word(11x"7C0", x"11223344");
      pif_read_word(11x"000", pif_word); -- latch PIF ROM address 0x000
      run_si_dma("SI_WR4B_PIFROM", x"00000200", SI_REG_PIF_ADDR_WR4B, x"DEADBEEF");
      pif_read_word(11x"7C0", pif_word);
      assert pif_word = x"11223344"
         report "SI_WR4B_PIFROM: PIF RAM word 0x7C0 was clobbered, got 0x" & to_hstring(pif_word)
         severity error;

      -- 9. Overlapping WR4B issued mid-way through a 64-byte WR64B transfer MUST NOT
      --    truncate the active 64-byte transfer; DMA_error (bit 3) flags the overlap
      --    and all 64 bytes still reach PIF RAM intact.
      for i in 0 to 62 loop
         rdram_poke_byte(16#240# + i, std_logic_vector(to_unsigned(16#90# + i, 8)));
      end loop;
      rdram_poke_byte(16#240# + 63, x"00");

      si_write(SI_REG_DRAM_ADDR, x"00000240");
      si_write(SI_REG_PIF_ADDR_WR64B, PIF_RAM_BASE_DMA);
      -- Wait until WR64B is actively streaming bytes into PIF RAM, then issue overlapping WR4B.
      for i in 0 to 12 loop
         tick;
      end loop;
      si_write(SI_REG_PIF_ADDR_WR4B, x"BAD0BEEF");

      guard := 0;
      while si_irq = '0' loop
         assert pif_error = '0'
            report "SI_WR64B_OVERLAP: unexpected pif_error"
            severity error;
         tick;
         guard := guard + 1;
         assert guard < 40000
            report "SI_WR64B_OVERLAP: timed out waiting for 64B write completion"
            severity failure;
      end loop;

      si_read(SI_REG_STATUS, reg_val);
      assert reg_val(0) = '0' and reg_val(3) = '1' and reg_val(12) = '1'
         report "SI_WR64B_OVERLAP: expected DMA_busy=0 DMA_error=1 IRQ=1, got 0x" & to_hstring(reg_val)
         severity error;
      si_write(SI_REG_STATUS, x"00000000");

      -- Read all 16 PIF RAM words directly over CPU bus and verify all 64 bytes
      -- (including final zero control byte 0x3F) arrived intact.
      for w in 0 to 15 loop
         pif_read_word(to_unsigned(16#7C0# + w * 4, 11), pif_word);
         if w < 15 then
            reg_val := std_logic_vector(to_unsigned(16#90# + w * 4 + 0, 8)) &
                       std_logic_vector(to_unsigned(16#90# + w * 4 + 1, 8)) &
                       std_logic_vector(to_unsigned(16#90# + w * 4 + 2, 8)) &
                       std_logic_vector(to_unsigned(16#90# + w * 4 + 3, 8));
         else
            reg_val := std_logic_vector(to_unsigned(16#90# + 60, 8)) &
                       std_logic_vector(to_unsigned(16#90# + 61, 8)) &
                       std_logic_vector(to_unsigned(16#90# + 62, 8)) &
                       x"00";
         end if;
         assert pif_word = reg_val
            report "SI_WR64B_OVERLAP: PIF word " & integer'image(w) &
                   " expected 0x" & to_hstring(reg_val) & ", got 0x" & to_hstring(pif_word)
            severity error;
      end loop;

      report "tb_si_pif PASSED";
      wait;
   end process;

end architecture sim;
