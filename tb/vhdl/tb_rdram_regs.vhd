-- Regression testbench for RDRAMRegs + MI.upperMode (hwtest v2 & nemu64-test):
-- 1. RDRAM_REGS_RAMSIZE: 4 MiB (< 0x1000) vs 8 MiB (< 0x2000) bank masking.
-- 2. RDRAM_REGS_MODE_RO: MODE (0x0C) reads 0x060080C0 with MI_MODE.UPPER=1
--    and 0x00000000 without UPPER (preserving nemu64-test read-more behavior).
-- 3. RDRAM_REGS_BCAST: REF_ROW (0x14) reads 0x10080300 before write; broadcast
--    write of unimplemented bit 16 (0x00010000) clears REF_ROW to 0x00000000;
--    non-UPPER writes of implemented bits (e.g. restoring 0x10080300) persist
--    and broadcast across all installed chips.
-- 4. Libdragon IPL3 sequence: plain non-UPPER writes to odd MODE (0x0C) store
--    the written word and read back (written xor 0xC0C0C0C0) with UPPER=1.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_rdram_regs is
end entity tb_rdram_regs;

architecture sim of tb_rdram_regs is
   constant MI_REG_MODE       : unsigned(19 downto 0) := x"00000";
   constant MI_MODE_CLR_UPPER : std_logic_vector(31 downto 0) := x"00001000";
   constant MI_MODE_SET_UPPER : std_logic_vector(31 downto 0) := x"00002000";

   constant RDR_REG_TYPE      : unsigned(19 downto 0) := x"00000";
   constant RDR_REG_DELAY     : unsigned(19 downto 0) := x"00008";
   constant RDR_REG_MODE      : unsigned(19 downto 0) := x"0000C";
   constant RDR_REG_REF_ROW   : unsigned(19 downto 0) := x"00014";
   constant RDR_REG_RAS       : unsigned(19 downto 0) := x"00018";
   constant RDR_BCAST         : unsigned(19 downto 0) := x"80000";

   signal clk1x          : std_logic := '0';
   signal ce             : std_logic := '1';
   signal reset          : std_logic := '1';
   signal ramsize8       : std_logic := '0';
   signal upperMode      : std_logic;

   signal mi_addr        : unsigned(19 downto 0) := (others => '0');
   signal mi_dataWrite   : std_logic_vector(31 downto 0) := (others => '0');
   signal mi_write       : std_logic := '0';
   signal mi_done        : std_logic;

   signal rdr_addr       : unsigned(19 downto 0) := (others => '0');
   signal rdr_dataWrite  : std_logic_vector(31 downto 0) := (others => '0');
   signal rdr_read       : std_logic := '0';
   signal rdr_write      : std_logic := '0';
   signal rdr_dataRead   : std_logic_vector(31 downto 0);
   signal rdr_done       : std_logic;
begin

   u_mi : entity work.MI
      port map (
         clk1x        => clk1x,
         ce           => ce,
         reset        => reset,
         irq_in       => (others => '0'),
         irq_out      => open,
         clearRepeat  => '0',
         repeatCount  => open,
         repeatOn     => open,
         upperMode    => upperMode,
         bus_addr     => mi_addr,
         bus_dataWrite=> mi_dataWrite,
         bus_read     => '0',
         bus_write    => mi_write,
         bus_dataRead => open,
         bus_done     => mi_done,
         SS_reset     => '0',
         SS_DataWrite => (others => '0'),
         SS_wren      => '0',
         SS_rden      => '0',
         SS_DataRead  => open,
         SS_idle      => open
      );

   u_rdr : entity work.RDRAMRegs
      port map (
         clk1x         => clk1x,
         ce            => ce,
         reset         => reset,
         RAMSIZE8      => ramsize8,
         upperMode     => upperMode,
         bus_addr      => rdr_addr,
         bus_dataWrite => rdr_dataWrite,
         bus_read      => rdr_read,
         bus_write     => rdr_write,
         bus_dataRead  => rdr_dataRead,
         bus_done      => rdr_done
      );

   stim : process
      procedure tick is
      begin
         clk1x <= '0';
         wait for 5 ns;
         clk1x <= '1';
         wait for 5 ns;
      end procedure;

      procedure do_reset(size8 : std_logic) is
      begin
         ramsize8 <= size8;
         reset    <= '1';
         ce       <= '1';
         for i in 0 to 2 loop
            tick;
         end loop;
         reset <= '0';
         tick;
      end procedure;

      procedure set_upper(en : boolean) is
      begin
         mi_addr <= MI_REG_MODE;
         if en then
            mi_dataWrite <= MI_MODE_SET_UPPER;
         else
            mi_dataWrite <= MI_MODE_CLR_UPPER;
         end if;
         mi_write <= '1';
         tick;
         mi_write <= '0';
         assert mi_done = '1'
            report "MI write did not assert bus_done"
            severity error;
      end procedure;

      procedure rdr_rd(addr : unsigned(19 downto 0); variable val : out std_logic_vector(31 downto 0)) is
      begin
         rdr_addr <= addr;
         rdr_read <= '1';
         tick;
         rdr_read <= '0';
         tick;
         assert rdr_done = '1'
            report "RDRAMRegs read did not assert bus_done at 0x" & to_hstring(addr)
            severity error;
         val := rdr_dataRead;
      end procedure;

      procedure rdr_wr(addr : unsigned(19 downto 0); val : std_logic_vector(31 downto 0)) is
      begin
         rdr_addr      <= addr;
         rdr_dataWrite <= val;
         rdr_write     <= '1';
         tick;
         rdr_write <= '0';
         assert rdr_done = '1'
            report "RDRAMRegs write did not assert bus_done at 0x" & to_hstring(addr)
            severity error;
      end procedure;

      procedure check_eq(label_str : string; got : std_logic_vector(31 downto 0); expected : std_logic_vector(31 downto 0)) is
      begin
         assert got = expected
            report label_str & ": expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      procedure expect_rdr(
         label_str : string;
         addr      : unsigned(19 downto 0);
         expected  : std_logic_vector(31 downto 0);
         use_upper : boolean := false
      ) is
         variable got : std_logic_vector(31 downto 0);
      begin
         if use_upper then
            set_upper(true);
            rdr_rd(addr, got);
            set_upper(false);
         else
            rdr_rd(addr, got);
         end if;
         check_eq(label_str, got, expected);
      end procedure;
   begin
      -- 1. 4 MiB mode: RDRAM_REGS_RAMSIZE, RDRAM_REGS_MODE_RO, RDRAM_REGS_BCAST (exact PAL N64 oracle)
      do_reset('0');

      expect_rdr("4M_t0",    x"00000", x"B4190010");
      expect_rdr("4M_t400",  x"00400", x"B4190010");
      expect_rdr("4M_t800",  x"00800", x"B4190010");
      expect_rdr("4M_t1000", x"01000", x"00000000");
      expect_rdr("4M_t2000", x"02000", x"00000000");
      expect_rdr("4M_t4000", x"04000", x"00000000");
      expect_rdr("4M_t6000", x"06000", x"00000000");

      -- nemu64-test compatibility: reading regs 0x00..0x1C with MI_MODE.UPPER=0
      expect_rdr("NO_UPPER_00", x"00000", x"B4190010");
      expect_rdr("NO_UPPER_04", x"00004", x"00000000");
      expect_rdr("NO_UPPER_08", x"00008", x"2B3B1A0B");
      expect_rdr("NO_UPPER_0C", x"0000C", x"00000000");
      expect_rdr("NO_UPPER_10", x"00010", x"00000000");
      expect_rdr("NO_UPPER_14", x"00014", x"00000000");
      expect_rdr("NO_UPPER_18", x"00018", x"101C0A04");
      expect_rdr("NO_UPPER_1C", x"0001C", x"00000000");

      -- RDRAM_REGS_MODE_RO with MI_MODE.UPPER=1
      expect_rdr("4M_m0",    RDR_REG_MODE,            x"060080C0", true);
      expect_rdr("4M_m2000", x"02000" + RDR_REG_MODE, x"00000000", true);
      expect_rdr("4M_m4000", x"04000" + RDR_REG_MODE, x"00000000", true);

      -- RDRAM_REGS_BCAST: orig0=0x10080300, broadcast 0x00010000 (bit 16 unimplemented -> 0),
      -- then restore orig0=0x10080300 without UPPER (as vi.rs does) and verify readback.
      expect_rdr("4M_orig0", RDR_REG_REF_ROW,            x"10080300", true);
      rdr_wr(RDR_BCAST + RDR_REG_REF_ROW, x"00010000");
      expect_rdr("4M_r0",    RDR_REG_REF_ROW,            x"00000000", true);
      expect_rdr("4M_r400",  x"00400" + RDR_REG_REF_ROW, x"00000000", true);
      expect_rdr("4M_r800",  x"00800" + RDR_REG_REF_ROW, x"00000000", true);
      expect_rdr("4M_r2000", x"02000" + RDR_REG_REF_ROW, x"00000000", true);
      expect_rdr("4M_r4000", x"04000" + RDR_REG_REF_ROW, x"00000000", true);
      rdr_wr(RDR_BCAST + RDR_REG_REF_ROW, x"10080300");
      expect_rdr("4M_restore0",   RDR_REG_REF_ROW,            x"10080300", true);
      expect_rdr("4M_restore800", x"00800" + RDR_REG_REF_ROW, x"10080300", true);

      -- 2. 8 MiB mode: 0x0000..0x1C00 mapped, >= 0x2000 unmapped; broadcast updates all 4 chips
      do_reset('1');

      expect_rdr("8M_t0",    x"00000", x"B4190010");
      expect_rdr("8M_t400",  x"00400", x"B4190010");
      expect_rdr("8M_t800",  x"00800", x"B4190010");
      expect_rdr("8M_t1000", x"01000", x"B4190010");
      expect_rdr("8M_t2000", x"02000", x"00000000");
      expect_rdr("8M_t4000", x"04000", x"00000000");

      expect_rdr("8M_m0",    RDR_REG_MODE,            x"060080C0", true);
      expect_rdr("8M_m2000", x"02000" + RDR_REG_MODE, x"00000000", true);
      expect_rdr("8M_m4000", x"04000" + RDR_REG_MODE, x"00000000", true);

      -- Broadcast write of REF_ROW (without UPPER, matching real hardware) updates chips 0..3
      -- with implemented mask 0xFFF8FF00; broadcast read returns 0.
      rdr_wr(RDR_BCAST + RDR_REG_REF_ROW, x"12385678");
      expect_rdr("8M_bcast_c0",       x"00000" + RDR_REG_REF_ROW, x"12385600", true);
      expect_rdr("8M_bcast_c1",       x"00800" + RDR_REG_REF_ROW, x"12385600", true);
      expect_rdr("8M_bcast_c2",       x"01000" + RDR_REG_REF_ROW, x"12385600", true);
      expect_rdr("8M_bcast_c3",       x"01800" + RDR_REG_REF_ROW, x"12385600", true);
      expect_rdr("8M_bcast_unmapped", x"02000" + RDR_REG_REF_ROW, x"00000000", true);
      expect_rdr("8M_bcast_rd_zero",  RDR_BCAST + RDR_REG_TYPE,   x"00000000");

      -- Libdragon IPL3 sequence: write odd MODE with UPPER=0, read with UPPER=1 (xor 0xC0C0C0C0)
      -- and verify per-chip isolation and non-UPPER odd read still returning 0.
      rdr_wr(x"00800" + RDR_REG_MODE, x"C4C04000");
      expect_rdr("MODE_XOR_C1_UPPER",   x"00800" + RDR_REG_MODE, x"040080C0", true);
      expect_rdr("MODE_XOR_C1_NOUPPER", x"00800" + RDR_REG_MODE, x"00000000", false);
      expect_rdr("MODE_ISO_C0",         x"00000" + RDR_REG_MODE, x"060080C0", true);

      -- Even register 0x40 mirroring & ce=0 pipeline hold
      rdr_wr(RDR_REG_DELAY, x"18082838");
      rdr_addr <= x"00040" + RDR_REG_DELAY;
      rdr_read <= '1';
      tick;
      rdr_read <= '0';
      ce       <= '0';
      tick;
      tick;
      ce <= '1';
      tick;
      assert rdr_done = '1'
         report "RDRAMRegs read did not complete after ce=0 pause"
         severity error;
      check_eq("MIRROR_CE_HOLD", rdr_dataRead, x"18082838");

      -- Reset clears written state back to defaults
      do_reset('0');
      expect_rdr("RST_MODE",   RDR_REG_MODE,    x"060080C0", true);
      expect_rdr("RST_REFROW", RDR_REG_REF_ROW, x"10080300", true);
      expect_rdr("RST_DELAY",  RDR_REG_DELAY,   x"2B3B1A0B");
      expect_rdr("RST_RAS",    RDR_REG_RAS,     x"101C0A04");

      report "tb_rdram_regs PASSED";
      wait;
   end process;

end architecture sim;
