-- Regression testbench for cpu_datacache (with sim-only work.dcache_data).
-- Guards primary D-cache behavior and recent fixes against regressions:
--   1. SS_reset CLEARCACHE, read-miss 2x64-bit fill, sub-word read offsets,
--      partial/64-bit write hits, write-then-read READWAIT, and write-miss merge
--   2. Dirty eviction writeback (word swap, old PTag, fifo_block backpressure)
--      and invalid-but-dirty ("10") lines MUST NOT write back (#28)
--   3. All 7 CACHE commands (0x01, 0x05, 0x09, 0x0D, 0x11, 0x15, 0x19):
--      VR4300i TagLo PState ("11"/"00"), internal dirty-bit preservation across
--      0x01/0x09/0x11/0x15, 0x01 valid-only PTag update, and 0x0D clean-miss /
--      dirty-preserving hit semantics (#28 / commit 1954fa7)
--   4. ce_93 pause gating on command issue/completion/writeTagEna, tag_newEna
--      index-match forwarding guard, and force_wb_in write-through (#28)

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_cpu_datacache is
end entity tb_cpu_datacache;

architecture sim of tb_cpu_datacache is
   type beat2_t is array (0 to 1) of std_logic_vector(63 downto 0);
   type addr2_t is array (0 to 1) of unsigned(31 downto 0);

   signal clk93             : std_logic := '0';
   signal clk2x             : std_logic := '0';
   signal reset_93          : std_logic := '0';
   signal ce_93             : std_logic := '1';
   signal stall             : unsigned(4 downto 0) := (others => '0');
   signal stall4            : std_logic := '0';
   signal fifo_block        : std_logic := '0';
   signal force_wb_in       : std_logic := '0';

   signal ram_request       : std_logic;
   signal ram_reqAddr       : unsigned(31 downto 0);
   signal ram_active        : std_logic := '0';
   signal ram_grant         : std_logic := '0';
   signal ram_done          : std_logic := '0';
   signal ddr3_DOUT         : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY   : std_logic := '0';

   signal writeback_ena     : std_logic;
   signal writeback_addr    : unsigned(31 downto 0);
   signal writeback_data    : std_logic_vector(63 downto 0);

   signal tag_addr          : unsigned(31 downto 0) := (others => '0');

   signal read_ena          : std_logic := '0';
   signal RW_addr           : unsigned(31 downto 0) := (others => '0');
   signal RW_64             : std_logic := '0';
   signal read_busy         : std_logic;
   signal read_done         : std_logic;
   signal read_data         : std_logic_vector(63 downto 0);

   signal write_ena         : std_logic := '0';
   signal write_be          : std_logic_vector(7 downto 0) := (others => '0');
   signal write_data        : std_logic_vector(63 downto 0) := (others => '0');
   signal write_done        : std_logic;

   signal CacheCommandEna   : std_logic := '0';
   signal CacheCommand      : unsigned(4 downto 0) := (others => '0');
   signal CachecommandStall : std_logic;
   signal CachecommandDone  : std_logic;

   signal TagLo_Valid       : std_logic := '0';
   signal TagLo_Dirty       : std_logic := '0';
   signal TagLo_Addr        : unsigned(19 downto 0) := (others => '0');

   signal writeTagEna       : std_logic;
   signal writeTagValue     : unsigned(21 downto 0);

   signal SS_reset          : std_logic := '0';

   function swap32_halves(w : std_logic_vector(63 downto 0)) return std_logic_vector is
   begin
      return w(31 downto 0) & w(63 downto 32);
   end function;
begin

   dut : entity work.cpu_datacache
      port map (
         clk1x             => '0',
         clk93             => clk93,
         clk2x             => clk2x,
         reset_93          => reset_93,
         ce_93             => ce_93,
         stall             => stall,
         stall4            => stall4,
         fifo_block        => fifo_block,

         slow_in           => (others => '0'),
         force_wb_in       => force_wb_in,

         ram_request       => ram_request,
         ram_reqAddr       => ram_reqAddr,
         ram_active        => ram_active,
         ram_grant         => ram_grant,
         ram_done          => ram_done,
         ddr3_DOUT         => ddr3_DOUT,
         ddr3_DOUT_READY   => ddr3_DOUT_READY,

         writeback_ena     => writeback_ena,
         writeback_addr    => writeback_addr,
         writeback_data    => writeback_data,

         tag_addr          => tag_addr,

         read_ena          => read_ena,
         RW_addr           => RW_addr,
         RW_64             => RW_64,
         read_busy         => read_busy,
         read_done         => read_done,
         read_data         => read_data,

         write_ena         => write_ena,
         write_be          => write_be,
         write_data        => write_data,
         write_done        => write_done,

         CacheCommandEna   => CacheCommandEna,
         CacheCommand      => CacheCommand,
         CachecommandStall => CachecommandStall,
         CachecommandDone  => CachecommandDone,

         TagLo_Valid       => TagLo_Valid,
         TagLo_Dirty       => TagLo_Dirty,
         TagLo_Addr        => TagLo_Addr,

         writeTagEna       => writeTagEna,
         writeTagValue     => writeTagValue,

         SS_reset          => SS_reset
      );

   stim : process
      procedure check_bit(msg : string; actual : std_logic; expected : std_logic) is
      begin
         assert actual = expected
            report msg & ": expected " & std_logic'image(expected) &
                   ", got " & std_logic'image(actual)
            severity error;
      end procedure;

      procedure check_slv(msg : string; actual : std_logic_vector; expected : std_logic_vector) is
      begin
         assert actual = expected
            report msg & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(actual)
            severity error;
      end procedure;

      procedure check_u(msg : string; actual : unsigned; expected : unsigned) is
      begin
         assert actual = expected
            report msg & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(actual)
            severity error;
      end procedure;

      procedure tick93 is
      begin
         clk93 <= '0';
         wait for 5 ns;
         clk93 <= '1';
         wait for 5 ns;
      end procedure;

      procedure tick2x is
      begin
         clk2x <= '0';
         wait for 2 ns;
         clk2x <= '1';
         wait for 2 ns;
      end procedure;

      procedure settle is
      begin
         wait for 1 ns;
      end procedure;

      procedure clear_cache is
      begin
         reset_93        <= '0';
         ce_93           <= '1';
         stall           <= (others => '0');
         stall4          <= '0';
         fifo_block      <= '0';
         force_wb_in     <= '0';
         ram_active      <= '0';
         ram_grant       <= '0';
         ram_done        <= '0';
         ddr3_DOUT       <= (others => '0');
         ddr3_DOUT_READY <= '0';
         tag_addr        <= (others => '0');
         read_ena        <= '0';
         RW_addr         <= (others => '0');
         RW_64           <= '0';
         write_ena       <= '0';
         write_be        <= (others => '0');
         write_data      <= (others => '0');
         CacheCommandEna <= '0';
         CacheCommand    <= (others => '0');
         TagLo_Valid     <= '0';
         TagLo_Dirty     <= '0';
         TagLo_Addr      <= (others => '0');

         SS_reset <= '1';
         tick93;
         SS_reset <= '0';
         for i in 1 to 514 loop
            tick93;
         end loop;
      end procedure;

      -- Fetch tag & data RAMs for `addr` on the cycle prior to access (ce_fetch = 1).
      procedure prefetch_addr(addr : unsigned(31 downto 0)) is
      begin
         tag_addr <= addr;
         stall    <= (others => '0');
         ce_93    <= '1';
         tick93;
      end procedure;

      -- Stream 2x64-bit fill words on clk2x, wait two clk93 edges to satisfy
      -- dcache_data's CDC commit assertion, commit via ram_done, and unstall.
      procedure complete_fill(
         beats    : beat2_t;
         data_out : out std_logic_vector(63 downto 0);
         is_write : boolean := false
      ) is
      begin
         ram_active <= '1';
         ram_grant  <= '1';
         tick2x;
         ram_active <= '0';
         ram_grant  <= '0';

         -- Let cpu_datacache's simulation trace process observe ram_grant_2x='1'
         -- before ddr3_DOUT_READY rises, then stream both 64-bit beats.
         tick93;

         for b in 0 to 1 loop
            ddr3_DOUT       <= beats(b);
            ddr3_DOUT_READY <= '1';
            tick2x;
         end loop;
         ddr3_DOUT_READY <= '0';
         ddr3_DOUT       <= (others => '0');
         tick2x;

         tick93;
         tick93;

         ram_done <= '1';
         settle;
         if is_write then
            check_bit("complete_fill write_done=1 on ram_done", write_done, '1');
            data_out := (others => '0');
         else
            check_bit("complete_fill read_done=1 on ram_done", read_done, '1');
            data_out := read_data;
         end if;
         tick93; -- FILL -> IDLE, commits fill_waiting
         ram_done <= '0';
         stall    <= (others => '0');
         stall4   <= '0';
         tick93;
      end procedure;

      -- Read a clean/invalid miss (must bypass WRITEBACK1ADDR) and return committed data.
      procedure do_read_miss(
         addr     : unsigned(31 downto 0);
         beats    : beat2_t;
         data_out : out std_logic_vector(63 downto 0)
      ) is
      begin
         prefetch_addr(addr);
         RW_addr  <= addr;
         RW_64    <= '0';
         read_ena <= '1';
         settle;
         check_bit("do_read_miss initial read_done=0", read_done, '0');

         tick93; -- IDLE -> FILL, ram_request <= '1'
         read_ena <= '0';
         stall    <= 5x"10";
         stall4   <= '1';
         settle;
         check_bit("do_read_miss ram_request=1", ram_request, '1');
         check_bit("do_read_miss no writeback", writeback_ena, '0');
         check_u("do_read_miss ram_reqAddr", ram_reqAddr, addr);

         complete_fill(beats, data_out);
      end procedure;

      procedure do_read_hit(
         addr     : unsigned(31 downto 0);
         data_out : out std_logic_vector(63 downto 0)
      ) is
      begin
         prefetch_addr(addr);
         RW_addr  <= addr;
         RW_64    <= '0';
         read_ena <= '1';
         settle;
         check_bit("do_read_hit read_done=1", read_done, '1');
         data_out := read_data;
         tick93;
         read_ena <= '0';
         tick93;
      end procedure;

      procedure do_write_hit(
         addr : unsigned(31 downto 0);
         be   : std_logic_vector(7 downto 0);
         wdat : std_logic_vector(63 downto 0);
         is64 : std_logic := '0'
      ) is
      begin
         prefetch_addr(addr);
         RW_addr    <= addr;
         RW_64      <= is64;
         write_be   <= be;
         write_data <= wdat;
         write_ena  <= '1';
         settle;
         check_bit("do_write_hit write_done=1", write_done, '1');
         tick93;
         write_ena <= '0';
         tick93;
      end procedure;

      -- Issue a CACHE command, capturing any writeback beats and writeTagEna pulse.
      procedure run_cache_cmd_raw(
         op           : unsigned(4 downto 0);
         addr         : unsigned(31 downto 0);
         wb_cnt       : out natural;
         wb_addrs     : out addr2_t;
         wb_datas     : out beat2_t;
         tag_ena_seen : out std_logic;
         tag_val_out  : out unsigned(21 downto 0);
         inject_fb    : boolean := false
      ) is
         variable wbc     : natural := 0;
         variable wba     : addr2_t := (others => (others => '0'));
         variable wbd     : beat2_t := (others => (others => '0'));
         variable t_seen  : std_logic := '0';
         variable t_val   : unsigned(21 downto 0) := (others => '0');
         variable done_ok : boolean := false;

         procedure sample_tag is
         begin
            if writeTagEna = '1' then
               t_seen := '1';
               t_val  := writeTagValue;
            end if;
         end procedure;
      begin
         prefetch_addr(addr);
         RW_addr         <= addr;
         CacheCommand    <= op;
         CacheCommandEna <= '1';
         settle;
         check_bit("CachecommandStall=1 for op 0x" & to_hstring(op),
                   CachecommandStall, '1');

         tick93; -- IDLE accepts command
         CacheCommandEna <= '0';
         stall           <= 5x"10";
         stall4          <= '1';
         settle;
         sample_tag;

         if inject_fb then
            -- Hold fifo_block=1 for 3 cycles in WRITEBACK1ADDR (> 2-cycle unblocked
            -- latency to WRITEBACK1WRITE) and verify writeback_ena stays 0.
            fifo_block <= '1';
            for cyc in 1 to 3 loop
               tick93;
               settle;
               sample_tag;
               check_bit("inject_fb WRITEBACK1ADDR blocks writeback_ena", writeback_ena, '0');
               check_bit("inject_fb WRITEBACK1ADDR blocks CachecommandDone", CachecommandDone, '0');
            end loop;

            -- Release and capture both writeback beats (entering WRITEBACKDONE).
            fifo_block <= '0';
            for cyc in 1 to 10 loop
               tick93;
               settle;
               sample_tag;
               if writeback_ena = '1' then
                  assert wbc < 2
                     report "D-cache command 0x" & to_hstring(op) & " emitted >2 writebacks"
                     severity error;
                  wba(wbc) := writeback_addr;
                  wbd(wbc) := writeback_data;
                  wbc := wbc + 1;
                  exit when wbc = 2;
               end if;
            end loop;

            -- Hold fifo_block=1 for 2 cycles in WRITEBACKDONE: CachecommandDone must wait.
            fifo_block <= '1';
            for cyc in 1 to 2 loop
               tick93;
               settle;
               sample_tag;
               check_bit("inject_fb WRITEBACKDONE blocks extra beat", writeback_ena, '0');
               check_bit("inject_fb WRITEBACKDONE blocks CachecommandDone", CachecommandDone, '0');
            end loop;

            fifo_block <= '0';
            tick93;
            settle;
            sample_tag;
            if CachecommandDone = '1' then
               done_ok := true;
            end if;
         else
            for cyc in 1 to 24 loop
               tick93;
               settle;
               sample_tag;
               if writeback_ena = '1' then
                  assert wbc < 2
                     report "D-cache command 0x" & to_hstring(op) & " emitted >2 writebacks"
                     severity error;
                  wba(wbc) := writeback_addr;
                  wbd(wbc) := writeback_data;
                  wbc := wbc + 1;
               end if;
               if CachecommandDone = '1' then
                  done_ok := true;
                  exit;
               end if;
            end loop;
         end if;
         fifo_block <= '0';
         stall      <= (others => '0');
         stall4     <= '0';

         assert done_ok
            report "D-cache command 0x" & to_hstring(op) & " timed out waiting for CachecommandDone"
            severity error;

         tick93; -- clear CachecommandDone
         settle;
         check_bit("CachecommandDone cleared for op 0x" & to_hstring(op), CachecommandDone, '0');

         wb_cnt       := wbc;
         wb_addrs     := wba;
         wb_datas     := wbd;
         tag_ena_seen := t_seen;
         tag_val_out  := t_val;
      end procedure;

      procedure run_cache_cmd_wb(
         msg       : string;
         op        : unsigned(4 downto 0);
         addr      : unsigned(31 downto 0);
         wb_addrs  : out addr2_t;
         wb_datas  : out beat2_t;
         inject_fb : boolean := false
      ) is
         variable wbc    : natural;
         variable t_seen : std_logic;
         variable t_val  : unsigned(21 downto 0);
      begin
         run_cache_cmd_raw(op, addr, wbc, wb_addrs, wb_datas, t_seen, t_val, inject_fb);
         assert wbc = 2
            report msg & ": expected 2 writeback beats, got " & integer'image(wbc)
            severity error;
         check_bit(msg & " writeTagEna=0", t_seen, '0');
      end procedure;

      procedure exec_cache_cmd(
         msg         : string;
         op          : unsigned(4 downto 0);
         addr        : unsigned(31 downto 0);
         expected_wb : natural := 0
      ) is
         variable wbc    : natural;
         variable wba    : addr2_t;
         variable wbd    : beat2_t;
         variable t_seen : std_logic;
         variable t_val  : unsigned(21 downto 0);
      begin
         run_cache_cmd_raw(op, addr, wbc, wba, wbd, t_seen, t_val);
         assert wbc = expected_wb
            report msg & ": expected " & integer'image(expected_wb) &
                   " writeback beats, got " & integer'image(wbc)
            severity error;
         check_bit(msg & " writeTagEna=0", t_seen, '0');
      end procedure;

      procedure store_tag(
         addr  : unsigned(31 downto 0);
         valid : std_logic;
         dirty : std_logic;
         ptag  : unsigned(19 downto 0)
      ) is
      begin
         TagLo_Valid <= valid;
         TagLo_Dirty <= dirty;
         TagLo_Addr  <= ptag;
         exec_cache_cmd("0x09 Index Store Tag", 5x"09", addr, expected_wb => 0);
      end procedure;

      procedure check_tag(
         msg      : string;
         addr     : unsigned(31 downto 0);
         expected : unsigned(21 downto 0)
      ) is
         variable wbc    : natural;
         variable wba    : addr2_t;
         variable wbd    : beat2_t;
         variable t_seen : std_logic;
         variable t_val  : unsigned(21 downto 0);
      begin
         run_cache_cmd_raw(5x"05", addr, wbc, wba, wbd, t_seen, t_val);
         assert wbc = 0
            report msg & ": 0x05 Index Load Tag must not write back"
            severity error;
         check_bit(msg & " 0x05 writeTagEna", t_seen, '1');
         check_u(msg, t_val, expected);
      end procedure;

      constant LINE_A : beat2_t := (
         x"11223344_55667788",
         x"99AABBCC_DDEEFF00"
      );
      constant LINE_B : beat2_t := (
         x"CAFEBABE_DEADBEEF",
         x"01234567_89ABCDEF"
      );
      constant LINE_C : beat2_t := (
         x"A0A1A2A3_A4A5A6A7",
         x"B0B1B2B3_B4B5B6B7"
      );

      variable rdat     : std_logic_vector(63 downto 0);
      variable wbc      : natural;
      variable wba      : addr2_t;
      variable wbd      : beat2_t;
      variable got_done : boolean;
   begin
      -- =======================================================================
      -- Group 1: CLEARCACHE, read miss fill, sub-word reads, partial/64-bit
      --          write hits, write-then-read READWAIT, and write-miss merge
      -- =======================================================================
      clear_cache;

      -- Seed a valid line at index 0x010, then verify SS_reset CLEARCACHE wipes it.
      store_tag(x"0000_0100", valid => '1', dirty => '0', ptag => x"00123");
      check_tag("G1 seeded valid tag before SS_reset", x"0000_0100", "11" & x"00123");
      clear_cache;
      check_tag("G1 SS_reset cleared populated tag", x"0000_0100", "00" & x"00000");

      do_read_miss(x"0010_0100", LINE_A, rdat);
      check_slv("G1 read miss word 0", rdat, LINE_A(0));

      do_read_hit(x"0010_0100", rdat);
      check_slv("G1 read hit word 0", rdat, LINE_A(0));

      do_read_hit(x"0010_0108", rdat);
      check_slv("G1 read hit word 1", rdat, LINE_A(1));

      do_read_hit(x"0010_0103", rdat);
      check_slv("G1 read hit byte offset 3", rdat, x"000000" & LINE_A(0)(63 downto 24));

      do_read_hit(x"0010_010C", rdat);
      check_slv("G1 read hit word 1 offset 4", rdat, x"00000000" & LINE_A(1)(63 downto 32));

      -- Partial write hit to low 32-bit word (RW_addr(2)='0', RW_64='0').
      do_write_hit(x"0010_0100", "00000110", x"00000000_00AABB00", '0');
      do_read_hit(x"0010_0100", rdat);
      check_slv("G1 partial low-word write hit", rdat, x"11223344_55AABB88");

      -- Partial write hit to high 32-bit half (RW_addr(2)='1', RW_64='0' rotates halves).
      do_write_hit(x"0010_0104", "00001001", x"00000000_EE0000FF", '0');
      do_read_hit(x"0010_0100", rdat);
      check_slv("G1 rotated high-word write hit", rdat, x"EE2233FF_55AABB88");

      -- 64-bit write hit to word 1 (RW_64='1' swaps 32-bit halves).
      do_write_hit(x"0010_0108", "11111111", x"44332211_88776655", '1');
      do_read_hit(x"0010_0108", rdat);
      check_slv("G1 64-bit write hit word 1", rdat, x"88776655_44332211");

      -- Immediately follow a write hit with a read hit (write_ena_1='1') -> READWAIT.
      prefetch_addr(x"0010_0100");
      RW_addr    <= x"0010_0100";
      RW_64      <= '0';
      write_be   <= "00000001";
      write_data <= x"00000000_000000CC";
      write_ena  <= '1';
      settle;
      check_bit("G1 back-to-back write_done=1", write_done, '1');
      tick93; -- write commits, write_ena_1 <= '1'
      write_ena <= '0';

      read_ena <= '1';
      settle;
      check_bit("G1 write-then-read defers read_done=0", read_done, '0');
      tick93; -- IDLE -> READWAIT
      read_ena <= '0';
      settle;
      check_bit("G1 READWAIT read_busy=1", read_busy, '1');
      check_bit("G1 READWAIT read_done=1", read_done, '1');
      check_slv("G1 READWAIT returns newly written byte", read_data, x"EE2233FF_55AABBCC");
      tick93; -- READWAIT -> IDLE

      -- Write miss at index 0x020 (PA = 0x0020_0208, word 1, low half):
      -- commits both fill words with CPU byte write overlaid on word 1.
      prefetch_addr(x"0020_0208");
      RW_addr    <= x"0020_0208";
      RW_64      <= '0';
      write_be   <= "00001111";
      write_data <= x"00000000_76543210";
      write_ena  <= '1';
      settle;
      check_bit("G1 write miss initial write_done=0", write_done, '0');
      tick93; -- IDLE -> FILL
      write_ena <= '0';
      stall     <= 5x"10";
      stall4    <= '1';
      settle;
      check_bit("G1 write miss ram_request=1", ram_request, '1');

      complete_fill(LINE_B, rdat, is_write => true);

      do_read_hit(x"0020_0200", rdat);
      check_slv("G1 write miss preserved word 0", rdat, LINE_B(0));
      do_read_hit(x"0020_0208", rdat);
      check_slv("G1 write miss merged word 1", rdat, LINE_B(1)(63 downto 32) & x"76543210");

      -- =======================================================================
      -- Group 2 (#28): Dirty eviction writeback + fifo_block backpressure +
      --                invalid-but-dirty ("10") line MUST NOT write back
      -- =======================================================================
      -- Index 0x010 is valid+dirty (PTag=0x00100); trigger read miss to PTag=0x00300.
      prefetch_addr(x"0030_0100");
      RW_addr  <= x"0030_0100";
      RW_64    <= '0';
      read_ena <= '1';
      settle;
      check_bit("G2 dirty eviction miss read_done=0", read_done, '0');
      tick93; -- IDLE -> WRITEBACK1ADDR
      read_ena <= '0';
      stall    <= 5x"10";
      stall4   <= '1';

      -- Hold fifo_block=1 for 4 cycles in WRITEBACK1ADDR (> 2-cycle unblocked
      -- latency): neither writeback_ena nor ram_request may fire while blocked.
      fifo_block <= '1';
      for cyc in 1 to 4 loop
         tick93;
         settle;
         check_bit("G2 WRITEBACK1ADDR blocks writeback_ena", writeback_ena, '0');
         check_bit("G2 WRITEBACK1ADDR blocks ram_request", ram_request, '0');
      end loop;

      -- Release and capture both writeback beats (entering WRITEBACKDONE).
      fifo_block <= '0';
      wbc        := 0;
      for cyc in 1 to 10 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            assert wbc < 2
               report "G2 dirty eviction emitted >2 writebacks"
               severity error;
            wba(wbc) := writeback_addr;
            wbd(wbc) := writeback_data;
            wbc := wbc + 1;
            exit when wbc = 2;
         end if;
         check_bit("G2 ram_request deferred until writeback finishes", ram_request, '0');
      end loop;
      assert wbc = 2
         report "G2 dirty eviction expected 2 writeback beats, got " & integer'image(wbc)
         severity error;

      -- Hold fifo_block=1 for 2 cycles in WRITEBACKDONE: ram_request must wait.
      fifo_block <= '1';
      for cyc in 1 to 2 loop
         tick93;
         settle;
         check_bit("G2 WRITEBACKDONE blocks extra beat", writeback_ena, '0');
         check_bit("G2 WRITEBACKDONE blocks ram_request", ram_request, '0');
      end loop;

      fifo_block <= '0';
      tick93;
      settle;
      check_bit("G2 eviction transitions to FILL ram_request=1 after release", ram_request, '1');
      check_u("G2 eviction wb_addr 0 uses old PTag", wba(0), x"0010_0100");
      check_u("G2 eviction wb_addr 1 uses old PTag + 8", wba(1), x"0010_0108");
      check_slv("G2 eviction wb_data 0", wbd(0), swap32_halves(x"EE2233FF_55AABBCC"));
      check_slv("G2 eviction wb_data 1", wbd(1), swap32_halves(x"88776655_44332211"));
      check_u("G2 eviction fill ram_reqAddr uses new PTag", ram_reqAddr, x"0030_0100");

      complete_fill(LINE_C, rdat);
      check_slv("G2 post-eviction read_data", rdat, LINE_C(0));

      -- =======================================================================
      -- Group 3 (#28 / 1954fa7): All 7 CACHE commands & dirty/valid/PTag rules
      -- =======================================================================
      CacheCommand    <= 5x"00"; -- I-cache op, unsupported by D-cache
      CacheCommandEna <= '1';
      settle;
      check_bit("G3 unsupported op stall=0", CachecommandStall, '0');
      CacheCommandEna <= '0';

      -- 3a. 0x05 Index Load Tag: valid CLEAN line at index 0x010 (PTag 0x00300)
      -- MUST report VR4300i PState = "11" (valid & valid), NOT "01".
      check_tag("G3a 0x05 valid clean line reports PState=11", x"0000_0100", "11" & x"00300");

      -- 3b. 0x11 Hit Invalidate on dirty line (index 0x020, PTag 0x00200):
      -- MISS (wrong PTag, same index 0x020) -> line stays valid.
      exec_cache_cmd("G3b 0x11 miss", 5x"11", x"0099_8200", expected_wb => 0);
      check_tag("G3b 0x11 miss preserves valid tag", x"0000_0200", "11" & x"00200");

      -- HIT -> NO writeback, clears valid, preserves PTag AND preserves internal dirty=1.
      exec_cache_cmd("G3b 0x11 hit", 5x"11", x"0020_0200", expected_wb => 0);
      check_tag("G3b 0x11 hit invalidates with PState=00 and preserves PTag",
                x"0000_0200", "00" & x"00200");

      -- 3c. Verify internal dirty preservation across 0x11 + 0x09 (TagLo_Dirty=0 ignored):
      -- re-validate with 0x09 and run 0x19 Hit Write Back -> must emit 2 writebacks.
      store_tag(x"0000_0200", valid => '1', dirty => '0', ptag => x"00200");
      run_cache_cmd_wb("G3c 0x19 after 0x11+0x09", 5x"19", x"0020_0200", wba, wbd, inject_fb => true);
      check_u("G3c 0x19 wb_addr 0", wba(0), x"0020_0200");
      check_u("G3c 0x19 wb_addr 1", wba(1), x"0020_0208");
      check_slv("G3c 0x19 wb_data 0", wbd(0), swap32_halves(LINE_B(0)));
      check_slv("G3c 0x19 wb_data 1", wbd(1), swap32_halves(LINE_B(1)(63 downto 32) & x"76543210"));

      -- After 0x19, line is valid + CLEAN -> a second 0x19 MUST NOT write back.
      check_tag("G3c 0x19 keeps line valid", x"0000_0200", "11" & x"00200");
      exec_cache_cmd("G3c second 0x19 on clean line", 5x"19", x"0020_0200", expected_wb => 0);

      -- 3d. Invalid-but-dirty ("10") line MUST go straight to FILL with ZERO writeback (#28).
      do_write_hit(x"0020_0200", "00000001", x"00000000_0000005A", '0');
      exec_cache_cmd("G3d 0x11 make invalid-but-dirty", 5x"11", x"0020_0200", expected_wb => 0);
      do_read_miss(x"0040_0200", LINE_A, rdat);
      check_slv("G3d invalid-but-dirty read miss data", rdat, LINE_A(0));

      -- 3e. 0x01 Index Write Back Invalidate (#28):
      -- Valid + dirty line at index 0x020 (PTag 0x00400):
      do_write_hit(x"0040_0200", "00001111", x"00000000_13579BDF", '0');
      run_cache_cmd_wb("G3e 0x01 valid+dirty", 5x"01", x"0077_6200", wba, wbd, inject_fb => true);
      check_u("G3e 0x01 wb uses old PTag 0x00400", wba(0), x"0040_0200");
      check_slv("G3e 0x01 wb_data 0", wbd(0), swap32_halves(LINE_A(0)(63 downto 32) & x"13579BDF"));
      check_tag("G3e 0x01 valid line updates PTag to PA and clears valid",
                x"0000_0200", "00" & x"00776");

      -- 0x01 on an ALREADY INVALID line MUST NOT overwrite PTag and MUST NOT write back.
      exec_cache_cmd("G3e 0x01 invalid line", 5x"01", x"0088_8200", expected_wb => 0);
      check_tag("G3e 0x01 invalid line preserves existing PTag 0x00776",
                x"0000_0200", "00" & x"00776");

      -- Verify 0x01 preserved internal dirty=1: re-validate with 0x09 (TagLo_Dirty=0) and hit 0x19.
      store_tag(x"0000_0200", valid => '1', dirty => '0', ptag => x"00776");
      exec_cache_cmd("G3e 0x01 preserved dirty verified by 0x19", 5x"19", x"0077_6200", expected_wb => 2);

      -- 0x01 on a VALID + CLEAN line: NO writeback, updates PTag, preserves dirty=0.
      exec_cache_cmd("G3e 0x01 valid+clean", 5x"01", x"0055_4200", expected_wb => 0);
      check_tag("G3e 0x01 valid+clean updates PTag", x"0000_0200", "00" & x"00554");

      -- 0x09 with TagLo_Dirty='1' on a clean line MUST preserve dirty='0'.
      store_tag(x"0000_0200", valid => '1', dirty => '1', ptag => x"00554");
      exec_cache_cmd("G3e 0x09 ignores TagLo_Dirty on clean line", 5x"19", x"0055_4200", expected_wb => 0);

      -- 3f. 0x15 Hit Write Back Invalidate (#28):
      exec_cache_cmd("G3f 0x15 miss", 5x"15", x"0099_8200", expected_wb => 0);
      check_tag("G3f 0x15 miss preserves valid line", x"0000_0200", "11" & x"00554");

      do_write_hit(x"0055_4200", "00000011", x"00000000_0000BEEF", '0');
      run_cache_cmd_wb("G3f 0x15 dirty hit", 5x"15", x"0055_4200", wba, wbd);
      check_u("G3f 0x15 wb_addr 0", wba(0), x"0055_4200");
      check_tag("G3f 0x15 invalidates and preserves PTag", x"0000_0200", "00" & x"00554");

      -- Explicitly verify 0x15 preserved internal dirty=1 (#28): re-validate with
      -- 0x09 (TagLo_Dirty=0) and require 2 writebacks from 0x19.
      store_tag(x"0000_0200", valid => '1', dirty => '0', ptag => x"00554");
      exec_cache_cmd("G3f 0x15 preserved dirty verified by 0x19", 5x"19", x"0055_4200", expected_wb => 2);

      -- 0x15 on valid+clean hit (after 0x19 cleared dirty): 0 writebacks, invalidates.
      exec_cache_cmd("G3f 0x15 clean hit", 5x"15", x"0055_4200", expected_wb => 0);
      check_tag("G3f 0x15 clean hit invalidates and preserves PTag", x"0000_0200", "00" & x"00554");

      -- Re-seed dirty + invalidate via 0x15 so index 0x020 enters G3g genuinely in
      -- state "10" (invalid-but-dirty).
      store_tag(x"0000_0200", valid => '1', dirty => '0', ptag => x"00554");
      do_write_hit(x"0055_4200", "00000001", x"00000000_00000055", '0');
      run_cache_cmd_wb("G3f re-seed invalid-but-dirty for G3g", 5x"15", x"0055_4200", wba, wbd);

      -- 3g. 0x0D Create Dirty Exclusive (#28):
      -- Currently index 0x020 is INVALID-but-DIRTY ("10", PTag 0x00554).
      -- Miss over ("10") MUST NOT write back and allocates CLEAN valid ("01" & new PTag).
      exec_cache_cmd("G3g 0x0D miss over invalid-but-dirty", 5x"0D", x"0060_0200", expected_wb => 0);
      check_tag("G3g 0x0D miss installs valid new PTag", x"0000_0200", "11" & x"00600");
      exec_cache_cmd("G3g 0x0D miss allocates clean line", 5x"19", x"0060_0200", expected_wb => 0);

      -- 0x0D on HIT (clean): no writeback, leaves dirty=0 unchanged.
      exec_cache_cmd("G3g 0x0D clean hit", 5x"0D", x"0060_0200", expected_wb => 0);
      exec_cache_cmd("G3g 0x0D clean hit leaves dirty=0", 5x"19", x"0060_0200", expected_wb => 0);

      -- 0x0D on HIT (dirty): no writeback, leaves dirty=1 unchanged.
      do_write_hit(x"0060_0200", "00000001", x"00000000_000000AA", '0');
      exec_cache_cmd("G3g 0x0D dirty hit", 5x"0D", x"0060_0200", expected_wb => 0);

      -- 0x0D on MISS over VALID + DIRTY ("11"): writes back old PTag 0x00600,
      -- then allocates clean valid PTag 0x00610.
      run_cache_cmd_wb("G3g 0x0D miss over valid+dirty", 5x"0D", x"0061_0200", wba, wbd);
      check_u("G3g 0x0D eviction wb uses old PTag 0x00600", wba(0), x"0060_0200");
      check_tag("G3g 0x0D eviction installs new PTag 0x00610", x"0000_0200", "11" & x"00610");
      exec_cache_cmd("G3g 0x0D eviction allocates clean line", 5x"19", x"0061_0200", expected_wb => 0);

      -- =======================================================================
      -- Group 4 (#28): ce_93 pause gating, tag_newData index-match forwarding,
      --                and force_wb_in write-through
      -- =======================================================================
      -- 4a. ce_93=0 gates COMMANDPROCESS, COMMANDDONE, writeTagEna, and CachecommandDone.
      prefetch_addr(x"0000_0200");
      RW_addr         <= x"0000_0200";
      CacheCommand    <= 5x"05";
      CacheCommandEna <= '1';
      tick93; -- IDLE -> COMMANDPROCESS, writeTagEna <= '1'
      CacheCommandEna <= '0';
      stall           <= 5x"10";
      settle;
      check_bit("G4a 0x05 writeTagEna=1", writeTagEna, '1');

      ce_93 <= '0';
      tick93; -- must hold writeTagEna=1 and stay in COMMANDPROCESS
      settle;
      check_bit("G4a 0x05 writeTagEna held during ce_93=0", writeTagEna, '1');
      check_bit("G4a 0x05 done=0 during ce_93=0", CachecommandDone, '0');

      ce_93 <= '1';
      tick93; -- COMMANDPROCESS -> COMMANDDONE, writeTagEna <= '0'
      settle;
      check_bit("G4a 0x05 writeTagEna cleared on ce_93=1", writeTagEna, '0');
      check_bit("G4a 0x05 done=0 before COMMANDDONE edge", CachecommandDone, '0');

      -- Pause ce_93=0 in COMMANDDONE: completion must wait until ce_93=1.
      ce_93 <= '0';
      for cyc in 1 to 2 loop
         tick93;
         settle;
         check_bit("G4a 0x05 COMMANDDONE waits while ce_93=0", CachecommandDone, '0');
      end loop;

      ce_93 <= '1';
      tick93; -- COMMANDDONE -> IDLE, CachecommandDone <= '1'
      settle;
      check_bit("G4a 0x05 CachecommandDone=1", CachecommandDone, '1');

      ce_93 <= '0';
      tick93; -- CachecommandDone must stay held while ce_93=0
      settle;
      check_bit("G4a 0x05 CachecommandDone held during ce_93=0", CachecommandDone, '1');

      -- reset_93 must clear CachecommandDone even when ce_93=0.
      reset_93 <= '1';
      tick93;
      reset_93 <= '0';
      ce_93    <= '1';
      stall    <= (others => '0');
      settle;
      check_bit("G4a reset_93 clears CachecommandDone while ce_93=0", CachecommandDone, '0');

      -- 4a2. ce_93=0 in WRITEBACKDONE for a writeback CACHE command (0x19) must hold
      -- completion even when fifo_block=0 (`elsif (isCommand = '0' or ce_93 = '1')`).
      do_write_hit(x"0061_0200", "00000001", x"00000000_00000033", '0');
      prefetch_addr(x"0061_0200");
      RW_addr         <= x"0061_0200";
      CacheCommand    <= 5x"19";
      CacheCommandEna <= '1';
      tick93; -- IDLE -> WRITEBACK1ADDR
      CacheCommandEna <= '0';
      stall           <= 5x"10";
      stall4          <= '1';

      wbc := 0;
      for cyc in 1 to 10 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            wbc := wbc + 1;
            exit when wbc = 2;
         end if;
      end loop;
      assert wbc = 2
         report "G4a2 0x19 expected 2 writeback beats before WRITEBACKDONE"
         severity error;

      -- Now in WRITEBACKDONE with fifo_block=0: drop ce_93=0 for 2 cycles.
      ce_93 <= '0';
      for cyc in 1 to 2 loop
         tick93;
         settle;
         check_bit("G4a2 0x19 WRITEBACKDONE waits while ce_93=0", CachecommandDone, '0');
      end loop;
      ce_93 <= '1';
      tick93;
      settle;
      check_bit("G4a2 0x19 CachecommandDone=1 once ce_93 resumes", CachecommandDone, '1');
      stall  <= (others => '0');
      stall4 <= '0';
      tick93;

      -- 4b. tag_newData index-match guard when ce_fetch=0 and tag_newEna=1 (#28):
      -- Seed index 0x1FF with a non-zero valid tag (0x00FFF) before SS_reset so the
      -- synchronous tag RAM read on the CLEARCACHE->IDLE edge still latches old
      -- tag_q_b="01"&0x00FFF while tag_newEna=1 forwards tag_newData=0. Launching a
      -- FILL at index 0x010 ("01"&0x00ABC) with ce_fetch=0 then distinguishes all 3
      -- outcomes: missing bypass ("11"&0x00FFF), pre-1954fa7 clobber ("11"&0x00ABC),
      -- and fixed index-matched bypass ("00"&0x00000).
      store_tag(x"0000_1FF0", valid => '1', dirty => '0', ptag => x"00FFF");
      prefetch_addr(x"0000_0100"); -- tag_addr_1 = index 0x010
      stall    <= 5x"10";
      SS_reset <= '1';
      tick93; -- state <= CLEARCACHE, clearAddr <= 0x000
      SS_reset <= '0';
      for cyc in 1 to 512 loop
         tick93; -- cyc 512: clearAddr=0x1FF -> state<=IDLE, tag_wren_cmd<=1, tag_addr_cmd<=0x1FF
      end loop;

      -- Single IDLE cycle with tag_wren_cmd=1 (addr 0x1FF, data 0): fetch index 0x1FF
      -- (sets tag_newEna<=1, tag_newData<=0, tag_addr_1<=0x1FF) while missing on old
      -- tag_addr_1=0x010 (enters FILL with tag_addr_cmd<=0x010, tag_data_cmd="01"&0x00ABC).
      stall    <= (others => '0');
      ce_93    <= '1';
      tag_addr <= x"0000_1FF0";
      RW_addr  <= x"00AB_C100";
      RW_64    <= '0';
      read_ena <= '1';
      tick93;
      read_ena <= '0';
      stall    <= 5x"10"; -- hold ce_fetch=0 across entire FILL and following 0x05
      stall4   <= '1';
      settle;
      check_bit("G4b cross-index FILL ram_request=1", ram_request, '1');

      -- Stream beats and commit FILL while keeping stall=5x"10" (ce_fetch=0) so
      -- tag_newEna stays 1 and tag_addr_1 stays 0x1FF.
      ram_active <= '1';
      ram_grant  <= '1';
      tick2x;
      ram_active <= '0';
      ram_grant  <= '0';
      tick93; -- FILL with ram_request=1 -> tag_wren_cmd<=1 for 0x010
      for b in 0 to 1 loop
         ddr3_DOUT       <= LINE_C(b);
         ddr3_DOUT_READY <= '1';
         tick2x;
      end loop;
      ddr3_DOUT_READY <= '0';
      ddr3_DOUT       <= (others => '0');
      tick2x;
      tick93; -- tag_wren_a=1 for 0x010 while ce_fetch=0 and tag_addr_1=0x1FF!
      tick93;
      ram_done <= '1';
      tick93; -- FILL -> IDLE (stall still held so tag_newEna stays 1)
      ram_done <= '0';
      stall4   <= '0';

      -- Immediately probe held index 0x1FF via 0x05 without re-prefetching.
      RW_addr         <= x"0000_1FF0";
      CacheCommand    <= 5x"05";
      CacheCommandEna <= '1';
      tick93;
      CacheCommandEna <= '0';
      settle;
      check_bit("G4b cross-index writeTagEna=1", writeTagEna, '1');
      check_u("G4b stalled cross-index tag write did not corrupt held index 0x1FF",
              writeTagValue, "00" & x"00000");
      tick93;
      tick93;
      stall <= (others => '0');
      tick93;
      check_tag("G4b FILL legitimately installed index 0x010", x"0000_0100", "11" & x"00ABC");

      -- 4c. force_wb_in='1': write hit writes back immediately with updated data
      -- and pulses write_done upon completion.
      force_wb_in <= '1';
      tick93; -- latch force_wb <= '1'
      prefetch_addr(x"00AB_C100");
      RW_addr    <= x"00AB_C100";
      RW_64      <= '0';
      write_be   <= "00000001";
      write_data <= x"00000000_00000077";
      write_ena  <= '1';
      settle;
      check_bit("G4c force_wb write_done deferred until wb completes", write_done, '0');
      tick93; -- IDLE -> WRITEBACK1ADDR
      write_ena <= '0';
      stall     <= 5x"10";
      stall4    <= '1';

      wbc      := 0;
      got_done := false;
      for cyc in 1 to 12 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            assert wbc < 2
               report "G4c force_wb emitted >2 writebacks"
               severity error;
            wba(wbc) := writeback_addr;
            wbd(wbc) := writeback_data;
            wbc := wbc + 1;
         end if;
         if write_done = '1' then
            got_done := true;
            exit;
         end if;
      end loop;
      force_wb_in <= '0';
      stall       <= (others => '0');
      stall4      <= '0';
      assert wbc = 2
         report "G4c force_wb expected 2 writeback beats, got " & integer'image(wbc)
         severity error;
      assert got_done
         report "G4c force_wb did not pulse write_done after writeback"
         severity error;
      check_u("G4c force_wb wb_addr 0", wba(0), x"00AB_C100");
      check_u("G4c force_wb wb_addr 1", wba(1), x"00AB_C108");
      check_slv("G4c force_wb wb_data 0 carries written byte 0x77",
                wbd(0), swap32_halves(LINE_C(0)(63 downto 8) & x"77"));
      check_slv("G4c force_wb wb_data 1", wbd(1), swap32_halves(LINE_C(1)));

      report "tb_cpu_datacache: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
