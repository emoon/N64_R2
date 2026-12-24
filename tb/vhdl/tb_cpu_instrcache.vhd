-- Regression testbench for cpu_instrcache.
-- Guards primary I-cache behavior and recent fixes against regressions:
--   1. SS_reset CLEARCACHE, 4x64-bit line fill, 8-word byteswap32 readout,
--      dual fetch paths (read_select), VIPT indexing, and ce_93 pause gating
--   2. CACHE tag ops (0x00, 0x04, 0x08, 0x10), stall/done handshake,
--      unsupported opcode rejection, and CachecommandRefill (#27)
--   3. CACHE 0x00 Index Invalidate unconditional PTag update on both valid
--      and invalid lines (#30 / commits dfa88af, 1415fac)
--   4. CACHE 0x14 Fill (RDRAM + fifo_block + CachecommandReload, WAITBUS
--      >= 0x03F00000 skip) and CACHE 0x18 Hit Write Back (4x64-bit word
--      ordering + fifo_block backpressure) (#29 / commit c444596)
--   5. Command queuing across active FILL and reset_93 recovery (#27)

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;

entity tb_cpu_instrcache is
end entity tb_cpu_instrcache;

architecture sim of tb_cpu_instrcache is
   type beat4_t is array (0 to 3) of std_logic_vector(63 downto 0);
   type addr4_t is array (0 to 3) of unsigned(31 downto 0);

   signal clk1x              : std_logic := '0';
   signal clk93              : std_logic := '0';
   signal clk2x              : std_logic := '0';
   signal reset_93           : std_logic := '0';
   signal ce_93              : std_logic := '1';
   signal fifo_block         : std_logic := '0';

   signal ram_request        : std_logic;
   signal ram_reqAddr        : unsigned(31 downto 0);
   signal ram_active         : std_logic := '0';
   signal ram_grant          : std_logic := '0';
   signal ram_done           : std_logic := '0';
   signal ddr3_DOUT          : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY    : std_logic := '0';

   signal writeback_ena      : std_logic;
   signal writeback_addr     : unsigned(31 downto 0);
   signal writeback_data     : std_logic_vector(63 downto 0);

   signal read_select        : std_logic := '0';
   signal read_addr1         : unsigned(31 downto 0) := (others => '0');
   signal read_addr2         : unsigned(31 downto 0) := (others => '0');
   signal read_addrCompare1  : unsigned(31 downto 0) := (others => '0');
   signal read_addrCompare2  : unsigned(31 downto 0) := (others => '0');
   signal read_hit           : std_logic;
   signal read_data          : std_logic_vector(31 downto 0);

   signal fill_request       : std_logic := '0';
   signal fill_addrData      : unsigned(31 downto 0) := (others => '0');
   signal fill_addrTag       : unsigned(31 downto 0) := (others => '0');
   signal fill_done          : std_logic;

   signal CacheCommandEna    : std_logic := '0';
   signal CacheCommand       : unsigned(4 downto 0) := (others => '0');
   signal CacheCommandIndex  : unsigned(8 downto 0) := (others => '0');
   signal CacheCommandAddr   : unsigned(31 downto 0) := (others => '0');
   signal CachecommandStall  : std_logic;
   signal CachecommandDone   : std_logic;
   signal CachecommandReload : std_logic;
   signal CachecommandRefill : std_logic;

   signal TagLo_Valid        : std_logic := '0';
   signal TagLo_Addr         : unsigned(19 downto 0) := (others => '0');

   signal writeTagEna        : std_logic;
   signal writeTagValue      : unsigned(20 downto 0);

   signal SS_reset           : std_logic := '0';
begin

   dut : entity work.cpu_instrcache
      port map (
         clk1x              => clk1x,
         clk93              => clk93,
         clk2x              => clk2x,
         reset_93           => reset_93,
         ce_93              => ce_93,
         fifo_block         => fifo_block,

         ram_request        => ram_request,
         ram_reqAddr        => ram_reqAddr,
         ram_active         => ram_active,
         ram_grant          => ram_grant,
         ram_done           => ram_done,
         ddr3_DOUT          => ddr3_DOUT,
         ddr3_DOUT_READY    => ddr3_DOUT_READY,

         writeback_ena      => writeback_ena,
         writeback_addr     => writeback_addr,
         writeback_data     => writeback_data,

         read_select        => read_select,
         read_addr1         => read_addr1,
         read_addr2         => read_addr2,
         read_addrCompare1  => read_addrCompare1,
         read_addrCompare2  => read_addrCompare2,
         read_hit           => read_hit,
         read_data          => read_data,

         fill_request       => fill_request,
         fill_addrData      => fill_addrData,
         fill_addrTag       => fill_addrTag,
         fill_done          => fill_done,

         CacheCommandEna    => CacheCommandEna,
         CacheCommand       => CacheCommand,
         CacheCommandIndex  => CacheCommandIndex,
         CacheCommandAddr   => CacheCommandAddr,
         CachecommandStall  => CachecommandStall,
         CachecommandDone   => CachecommandDone,
         CachecommandReload => CachecommandReload,
         CachecommandRefill => CachecommandRefill,

         TagLo_Valid        => TagLo_Valid,
         TagLo_Addr         => TagLo_Addr,

         writeTagEna        => writeTagEna,
         writeTagValue      => writeTagValue,

         SS_reset           => SS_reset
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

      procedure tick1x is
      begin
         clk1x <= '0';
         wait for 5 ns;
         clk1x <= '1';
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
         reset_93          <= '0';
         ce_93             <= '1';
         fifo_block        <= '0';
         ram_active        <= '0';
         ram_grant         <= '0';
         ram_done          <= '0';
         ddr3_DOUT         <= (others => '0');
         ddr3_DOUT_READY   <= '0';
         fill_request      <= '0';
         CacheCommandEna   <= '0';
         CacheCommand      <= (others => '0');
         CacheCommandIndex <= (others => '0');
         CacheCommandAddr  <= (others => '0');
         TagLo_Valid       <= '0';
         TagLo_Addr        <= (others => '0');

         SS_reset <= '1';
         tick93;
         SS_reset <= '0';
         for i in 1 to 514 loop
            tick93;
         end loop;
      end procedure;

      -- Stream 4x64-bit beats into icache on clk2x after latching fill_addrTag_sav
      -- across the clk1x -> clk2x registers.
      procedure stream_4_beats(beats : beat4_t) is
      begin
         tick1x;
         tick2x;

         ram_active <= '1';
         ram_grant  <= '1';
         tick2x;
         ram_active <= '0';
         ram_grant  <= '0';

         for b in 0 to 3 loop
            ddr3_DOUT       <= beats(b);
            ddr3_DOUT_READY <= '1';
            tick2x;
         end loop;
         ddr3_DOUT_READY <= '0';
         ddr3_DOUT       <= (others => '0');
         tick2x;
      end procedure;

      procedure start_normal_fill(
         tag_va  : unsigned(31 downto 0);
         data_pa : unsigned(31 downto 0)
      ) is
      begin
         fill_addrTag  <= tag_va;
         fill_addrData <= data_pa;
         tick93; -- latch fill_addrTag_sav in IDLE

         fill_request <= '1';
         tick93;
         fill_request <= '0';
         settle;
         check_bit("normal fill ram_request", ram_request, '1');
         check_u("normal fill ram_reqAddr 32B aligned",
                 ram_reqAddr, data_pa(31 downto 5) & "00000");
      end procedure;

      procedure launch_cache_cmd(
         op        : unsigned(4 downto 0);
         idx       : unsigned(8 downto 0);
         addr      : unsigned(31 downto 0);
         exp_stall : std_logic := '1'
      ) is
      begin
         CacheCommand      <= op;
         CacheCommandIndex <= idx;
         CacheCommandAddr  <= addr;
         CacheCommandEna   <= '1';
         settle;
         check_bit("CachecommandStall for op 0x" & to_hstring(op),
                   CachecommandStall, exp_stall);
         tick93;
         CacheCommandEna <= '0';
      end procedure;

      procedure verify_line_words(
         msg        : string;
         va_base    : unsigned(31 downto 0);
         pa_compare : unsigned(31 downto 0);
         beats      : beat4_t;
         use_path2  : std_logic := '0'
      ) is
         variable expected_word : std_logic_vector(31 downto 0);
         variable word_addr     : unsigned(31 downto 0);
      begin
         read_select <= use_path2;
         for w in 0 to 7 loop
            word_addr := va_base(31 downto 5) & to_unsigned(w, 3) & "00";
            if use_path2 = '1' then
               read_addr2        <= word_addr;
               read_addrCompare2 <= pa_compare;
            else
               read_addr1        <= word_addr;
               read_addrCompare1 <= pa_compare;
            end if;
            tick93;
            settle;
            check_bit(msg & " word " & integer'image(w) & " hit", read_hit, '1');
            if (w mod 2) = 0 then
               expected_word := byteswap32(beats(w / 2)(31 downto 0));
            else
               expected_word := byteswap32(beats(w / 2)(63 downto 32));
            end if;
            check_slv(msg & " word " & integer'image(w) & " data", read_data, expected_word);
         end loop;
      end procedure;

      procedure issue_simple_cmd(
         op           : unsigned(4 downto 0);
         idx          : unsigned(8 downto 0);
         addr         : unsigned(31 downto 0);
         saw_tag_ena  : out std_logic;
         got_tag_val  : out unsigned(20 downto 0);
         got_refill   : out std_logic;
         got_reload   : out std_logic
      ) is
         variable tag_seen : std_logic := '0';
         variable tag_cap  : unsigned(20 downto 0) := (others => '0');
      begin
         launch_cache_cmd(op, idx, addr); -- IDLE -> COMMANDPROCESS

         tick93; -- COMMANDPROCESS -> COMMANDDONE
         settle;
         if writeTagEna = '1' then
            tag_seen := '1';
            tag_cap  := writeTagValue;
         end if;

         tick93; -- COMMANDDONE -> IDLE
         settle;
         check_bit("CachecommandDone for op 0x" & to_hstring(op), CachecommandDone, '1');
         saw_tag_ena := tag_seen;
         got_tag_val := tag_cap;
         got_refill  := CachecommandRefill;
         got_reload  := CachecommandReload;

         tick93; -- clear done pulse
         settle;
         check_bit("CachecommandDone cleared", CachecommandDone, '0');
      end procedure;

      procedure run_tag_cmd(
         msg        : string;
         op         : unsigned(4 downto 0);
         idx        : unsigned(8 downto 0);
         addr       : unsigned(31 downto 0);
         exp_refill : std_logic := '0';
         exp_reload : std_logic := '0'
      ) is
         variable tag_seen : std_logic;
         variable tag_cap  : unsigned(20 downto 0);
         variable refill_v : std_logic;
         variable reload_v : std_logic;
      begin
         issue_simple_cmd(op, idx, addr, tag_seen, tag_cap, refill_v, reload_v);
         check_bit(msg & " writeTagEna=0", tag_seen, '0');
         check_bit(msg & " refill", refill_v, exp_refill);
         check_bit(msg & " reload", reload_v, exp_reload);
      end procedure;

      procedure load_tag(
         idx     : unsigned(8 downto 0);
         tag_out : out unsigned(20 downto 0)
      ) is
         variable tag_seen : std_logic;
         variable refill_v : std_logic;
         variable reload_v : std_logic;
      begin
         issue_simple_cmd(5x"04", idx, (others => '0'), tag_seen, tag_out, refill_v, reload_v);
         check_bit("0x04 Index Load Tag writeTagEna", tag_seen, '1');
         check_bit("0x04 Index Load Tag refill=0", refill_v, '0');
         check_bit("0x04 Index Load Tag reload=0", reload_v, '0');
      end procedure;

      procedure check_tag(
         msg      : string;
         idx      : unsigned(8 downto 0);
         expected : unsigned(20 downto 0)
      ) is
         variable got : unsigned(20 downto 0);
      begin
         load_tag(idx, got);
         check_u(msg, got, expected);
      end procedure;

      constant LINE_A_BEATS : beat4_t := (
         x"01020304_11223344",
         x"05060708_55667788",
         x"090A0B0C_99AABBCC",
         x"0D0E0F10_DDEEFF00"
      );

      constant LINE_B_BEATS : beat4_t := (
         x"A1A2A3A4_B1B2B3B4",
         x"C1C2C3C4_D1D2D3D4",
         x"E1E2E3E4_F1F2F3F4",
         x"12345678_9ABCDEF0"
      );

      variable tag_val   : unsigned(20 downto 0);
      variable wb_count  : natural;
      variable wb_addrs  : addr4_t;
      variable wb_datas  : beat4_t;
      variable done_seen : boolean;
      variable req_seen  : boolean;
   begin
      -- =======================================================================
      -- Group 1: CLEARCACHE, 64-bit VIPT fill, 8-word readout, dual paths, ce_93
      -- =======================================================================
      clear_cache;

      -- Seed a valid line at index 0x055, confirm it hits, then verify SS_reset
      -- CLEARCACHE clears populated (non-zero) tag entries back to invalid.
      TagLo_Valid <= '1';
      TagLo_Addr  <= x"00777";
      run_tag_cmd("G1 seed valid tag before clear", 5x"08", 9x"055", (others => '0'));
      read_select       <= '0';
      read_addr1        <= x"8000_0AA0"; -- index = 0x055
      read_addrCompare1 <= x"0077_7AA0";
      tick93;
      settle;
      check_bit("G1 seeded line hits before SS_reset", read_hit, '1');

      clear_cache;

      -- After SS_reset, previously valid slot 0x055 must miss and read back 0.
      read_select       <= '0';
      read_addr1        <= x"8000_0AA0"; -- index = 0x055
      read_addrCompare1 <= x"0077_7AA0";
      tick93;
      settle;
      check_bit("G1 post-clear read_hit=0", read_hit, '0');
      check_tag("G1 post-clear tag cleared", 9x"055", '0' & x"00000");

      -- VIPT fill: virtual index 0x055 (VA=0x0000_0AA0) mapped to physical
      -- address 0x0012_3AA4 (PTag=0x00123, unaligned low bits to check alignment),
      -- exercising ce_93 pause gating across fill completion.
      start_normal_fill(x"0000_0AA0", x"0012_3AA4");
      stream_4_beats(LINE_A_BEATS);

      ce_93    <= '0';
      ram_done <= '1';
      tick93;
      ram_done <= '0';
      settle;
      check_bit("G1 fill_done suppressed while ce_93=0", fill_done, '0');

      tick93;
      settle;
      check_bit("G1 fill_done still suppressed while ce_93=0", fill_done, '0');

      ce_93 <= '1';
      tick93;
      settle;
      check_bit("G1 fill_done asserted once ce_93 resumes", fill_done, '1');

      ce_93 <= '0';
      tick93;
      settle;
      check_bit("G1 fill_done held across ce_93=0", fill_done, '1');

      ce_93 <= '1';
      tick93;
      settle;
      check_bit("G1 fill_done cleared after ce_93=1", fill_done, '0');

      verify_line_words("G1 path1", x"0000_0AA0", x"0012_3AA0", LINE_A_BEATS, '0');
      verify_line_words("G1 path2", x"0000_0AA0", x"0012_3AA0", LINE_A_BEATS, '1');

      -- Tag mismatch on both fetch paths must miss.
      read_select       <= '0';
      read_addr1        <= x"0000_0AA0";
      read_addrCompare1 <= x"0012_4AA0";
      tick93;
      settle;
      check_bit("G1 path1 tag mismatch miss", read_hit, '0');

      read_select       <= '1';
      read_addr2        <= x"0000_0AA0";
      read_addrCompare2 <= x"0012_4AA0";
      tick93;
      settle;
      check_bit("G1 path2 tag mismatch miss", read_hit, '0');

      -- ce_93=0 holds icache read output even when read_addr changes.
      read_select       <= '0';
      read_addr1        <= x"0000_0AA0"; -- word 0
      read_addrCompare1 <= x"0012_3AA0";
      tick93;
      settle;
      check_slv("G1 word 0 before ce_93 pause", read_data, byteswap32(LINE_A_BEATS(0)(31 downto 0)));

      ce_93      <= '0';
      read_addr1 <= x"0000_0AA4"; -- word 1
      tick93;
      settle;
      check_slv("G1 word 0 held during ce_93=0", read_data, byteswap32(LINE_A_BEATS(0)(31 downto 0)));
      ce_93 <= '1';
      tick93;
      settle;
      check_slv("G1 word 1 after ce_93=1", read_data, byteswap32(LINE_A_BEATS(0)(63 downto 32)));

      -- =======================================================================
      -- Group 2 (#27): Unsupported opcodes, 0x04 Load Tag, 0x08 Store Tag,
      --                0x10 Hit Invalidate, and ce_93 hold on command outputs
      -- =======================================================================
      -- Unsupported opcode must NOT stall or assert CachecommandDone.
      launch_cache_cmd(5x"01", 9x"055", x"0012_3AA0", exp_stall => '0');
      for i in 1 to 3 loop
         tick93;
         settle;
         check_bit("G2 unsupported op done=0", CachecommandDone, '0');
      end loop;

      -- 0x04 Index Load Tag on filled slot 0x055 (with ce_93 pause on writeTagEna and Done).
      launch_cache_cmd(5x"04", 9x"055", (others => '0')); -- IDLE -> COMMANDPROCESS

      ce_93 <= '0';
      tick93; -- held in COMMANDPROCESS while ce_93=0
      settle;
      check_bit("G2 0x04 writeTagEna held off while ce_93=0", writeTagEna, '0');

      ce_93 <= '1';
      tick93; -- COMMANDPROCESS -> COMMANDDONE, writeTagEna <= '1'
      settle;
      check_bit("G2 0x04 writeTagEna=1", writeTagEna, '1');
      check_u("G2 0x04 writeTagValue", writeTagValue, '1' & x"00123");

      ce_93 <= '0';
      tick93; -- writeTagEna must stay asserted while ce_93=0
      settle;
      check_bit("G2 0x04 writeTagEna held during ce_93=0", writeTagEna, '1');
      check_bit("G2 0x04 done not yet asserted", CachecommandDone, '0');

      ce_93 <= '1';
      tick93; -- COMMANDDONE -> IDLE, CachecommandDone <= '1'
      settle;
      check_bit("G2 0x04 writeTagEna cleared", writeTagEna, '0');
      check_bit("G2 0x04 CachecommandDone=1", CachecommandDone, '1');

      ce_93 <= '0';
      tick93; -- CachecommandDone must hold while ce_93=0
      settle;
      check_bit("G2 0x04 CachecommandDone held during ce_93=0", CachecommandDone, '1');

      ce_93 <= '1';
      tick93;
      settle;
      check_bit("G2 0x04 CachecommandDone cleared", CachecommandDone, '0');

      -- 0x08 Index Store Tag: write valid tag 0x54321 to index 0x0AA, verify read_hit & 0x04.
      TagLo_Valid <= '1';
      TagLo_Addr  <= x"54321";
      run_tag_cmd("G2 0x08 valid store", 5x"08", 9x"0AA", (others => '0'));
      check_tag("G2 0x08 stored valid tag", 9x"0AA", '1' & x"54321");

      read_select       <= '0';
      read_addr1        <= x"0000_1540"; -- index = 0x0AA
      read_addrCompare1 <= x"5432_1540";
      tick93;
      settle;
      check_bit("G2 0x08 stored tag hits", read_hit, '1');

      -- 0x10 Hit Invalidate on MISS: tag & valid unchanged, no CachecommandRefill on colliding index.
      fill_addrTag <= x"0000_1540"; -- collides with index 0x0AA
      run_tag_cmd("G2 0x10 miss", 5x"10", 9x"0AA", x"9999_9540", exp_refill => '0');
      check_tag("G2 0x10 miss preserves valid tag", 9x"0AA", '1' & x"54321");

      -- 0x10 Hit Invalidate on HIT: clears valid, preserves PTag, pulses CachecommandRefill.
      run_tag_cmd("G2 0x10 hit", 5x"10", 9x"0AA", x"5432_1540", exp_refill => '1');
      check_tag("G2 0x10 hit clears valid and preserves PTag", 9x"0AA", '0' & x"54321");

      -- 0x08 Index Store Tag with valid=0 on colliding index triggers CachecommandRefill.
      TagLo_Valid <= '0';
      TagLo_Addr  <= x"ABCDE";
      run_tag_cmd("G2 0x08 invalid store", 5x"08", 9x"0AA", (others => '0'), exp_refill => '1');
      check_tag("G2 0x08 stored invalid tag", 9x"0AA", '0' & x"ABCDE");

      -- =======================================================================
      -- Group 3 (#30 / dfa88af, 1415fac): CACHE 0x00 Index Invalidate PTag update
      -- =======================================================================
      -- Case 3a: valid line -> clears valid AND writes cmd_addr(31 downto 12) into PTag.
      fill_addrTag <= x"0000_0AA0"; -- index 0x055 (currently valid, PTag=0x00123)
      run_tag_cmd("G3a 0x00 valid line", 5x"00", 9x"055", x"2222_2AA0", exp_refill => '1');
      check_tag("G3a 0x00 valid line updates PTag and clears valid", 9x"055", '0' & x"22222");

      -- Case 3b: ALREADY INVALID line -> MUST STILL update PTag to cmd_addr(31 downto 12) (1415fac).
      run_tag_cmd("G3b 0x00 invalid line", 5x"00", 9x"055", x"3333_3AA0", exp_refill => '1');
      check_tag("G3b 0x00 invalid line unconditionally updates PTag", 9x"055", '0' & x"33333");

      -- =======================================================================
      -- Group 4 (#29 / c444596): CACHE 0x14 Fill and CACHE 0x18 Hit Write Back
      -- =======================================================================
      -- Case 4a: 0x14 Fill to RDRAM address (< 0x03F00000) with fifo_block stall and
      -- colliding Stage-1 fetch -> CachecommandReload = '1' with reloaded read_data.
      -- Keep read_addr1/2 pointed at a DIFFERENT index (0x0AA) so read_data during
      -- COMMANDDONE can only come from the fill_addrTag reload mux (c444596).
      read_select       <= '0';
      read_addr1        <= x"0000_1540"; -- index 0x0AA
      read_addr2        <= x"0000_1540";
      fill_addrTag      <= x"0000_2008"; -- index 0x100, word 2 (beat 1 low 32b)
      fill_addrData     <= x"0025_6008"; -- same PTag 0x00256 as 0x14 target
      tick93;

      fifo_block <= '1';
      launch_cache_cmd(5x"14", 9x"100", x"0025_601C"); -- IDLE -> COMMANDPROCESS

      for i in 1 to 2 loop
         tick93;
         settle;
         check_bit("G4a 0x14 waits while fifo_block=1", ram_request, '0');
         check_bit("G4a 0x14 done=0 while fifo_block=1", CachecommandDone, '0');
      end loop;

      fifo_block <= '0';
      tick93; -- COMMANDPROCESS -> FILL, ram_request <= '1'
      settle;
      check_bit("G4a 0x14 ram_request=1 after fifo_block=0", ram_request, '1');
      check_u("G4a 0x14 ram_reqAddr 32B aligned", ram_reqAddr, x"0025_6000");

      stream_4_beats(LINE_B_BEATS);

      ram_done <= '1';
      tick93; -- FILL -> COMMANDDONE
      ram_done <= '0';
      settle;
      check_bit("G4a 0x14 fill_done stays 0 for CACHE 0x14", fill_done, '0');

      tick93; -- COMMANDDONE -> IDLE (latches icache word at fill_addrTag(13:2))
      settle;
      check_bit("G4a 0x14 CachecommandDone=1", CachecommandDone, '1');
      check_bit("G4a 0x14 CachecommandReload=1 on matching fetch", CachecommandReload, '1');
      check_bit("G4a 0x14 CachecommandRefill=0", CachecommandRefill, '0');
      check_slv("G4a 0x14 reload read_data word 2", read_data, byteswap32(LINE_B_BEATS(1)(31 downto 0)));
      tick93;

      check_tag("G4a 0x14 installed valid tag", 9x"100", '1' & x"00256");
      verify_line_words("G4a 0x14 line", x"0000_2000", x"0025_6000", LINE_B_BEATS, '0');

      -- Case 4b: 0x14 Fill with colliding index but DIFFERENT fill_addrData PTag -> reload=0.
      fill_addrTag  <= x"0000_2000"; -- index 0x100
      fill_addrData <= x"0077_7000"; -- different PTag
      tick93;
      launch_cache_cmd(5x"14", 9x"100", x"0025_7000");
      tick93; -- COMMANDPROCESS -> FILL
      settle;
      check_bit("G4b 0x14 ram_request=1", ram_request, '1');
      stream_4_beats(LINE_A_BEATS);
      ram_done <= '1';
      tick93;
      ram_done <= '0';
      tick93; -- COMMANDDONE -> IDLE
      settle;
      check_bit("G4b 0x14 CachecommandDone=1", CachecommandDone, '1');
      check_bit("G4b 0x14 CachecommandReload=0 on mismatched PTag", CachecommandReload, '0');
      check_bit("G4b 0x14 CachecommandRefill=0", CachecommandRefill, '0');
      tick93;

      -- Case 4b2: 0x14 Fill with NON-COLLIDING Stage-1 fetch index (fill_addrTag = 0x055,
      -- cmd_index = 0x110) must fill cmd_index and leave fetch index 0x055 unmodified.
      fill_addrTag  <= x"0000_0AA0"; -- index 0x055 (currently '0' & 0x33333 from G3b)
      fill_addrData <= x"0025_9AA0";
      tick93;
      launch_cache_cmd(5x"14", 9x"110", x"0025_9200");
      tick93; -- COMMANDPROCESS -> FILL
      settle;
      check_bit("G4b2 0x14 non-colliding ram_request=1", ram_request, '1');
      stream_4_beats(LINE_B_BEATS);
      ram_done <= '1';
      tick93;
      ram_done <= '0';
      tick93; -- COMMANDDONE -> IDLE
      settle;
      check_bit("G4b2 0x14 non-colliding CachecommandDone=1", CachecommandDone, '1');
      check_bit("G4b2 0x14 non-colliding Reload=0", CachecommandReload, '0');
      check_bit("G4b2 0x14 non-colliding Refill=0", CachecommandRefill, '0');
      tick93;

      check_tag("G4b2 0x14 installed valid tag at cmd_index 0x110", 9x"110", '1' & x"00259");
      verify_line_words("G4b2 0x14 cmd_index 0x110", x"0000_2200", x"0025_9200", LINE_B_BEATS, '0');
      check_tag("G4b2 0x14 left fetch index 0x055 unmodified", 9x"055", '0' & x"33333");

      -- Case 4c: 0x14 Fill to non-RDRAM WAITBUS boundary (>= 0x03F00000) MUST NOT
      -- issue ram_request or validate the invalid slot.
      TagLo_Valid <= '0';
      TagLo_Addr  <= x"00011";
      run_tag_cmd("G4c seed invalid tag", 5x"08", 9x"120", (others => '0'));

      launch_cache_cmd(5x"14", 9x"120", x"03F0_0000"); -- exact WAITBUS boundary
      req_seen  := false;
      done_seen := false;
      for i in 1 to 6 loop
         tick93;
         settle;
         if ram_request = '1' then
            req_seen := true;
         end if;
         if CachecommandDone = '1' then
            done_seen := true;
            exit;
         end if;
      end loop;
      assert not req_seen
         report "G4c 0x14 WAITBUS target must not assert ram_request"
         severity error;
      assert done_seen
         report "G4c 0x14 WAITBUS target did not assert CachecommandDone"
         severity error;
      tick93;

      check_tag("G4c 0x14 WAITBUS target leaves slot invalid", 9x"120", '0' & x"00011");

      -- Case 4d: 0x18 Hit Write Back on MISS -> no writeback_ena, clean done.
      launch_cache_cmd(5x"18", 9x"100", x"0025_8000"); -- slot 0x100 has PTag 0x00257
      wb_count  := 0;
      done_seen := false;
      for i in 1 to 8 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            wb_count := wb_count + 1;
         end if;
         if CachecommandDone = '1' then
            done_seen := true;
            exit;
         end if;
      end loop;
      assert wb_count = 0
         report "G4d 0x18 miss must emit 0 writebacks, got " & integer'image(wb_count)
         severity error;
      assert done_seen
         report "G4d 0x18 miss did not assert CachecommandDone"
         severity error;
      tick93;

      -- Case 4e: 0x18 Hit Write Back on HIT (slot 0x100 has LINE_A_BEATS, PTag=0x00257)
      -- with explicit fifo_block backpressure checks between beats (WB_READ0) and at WB_DONE.
      launch_cache_cmd(5x"18", 9x"100", x"0025_7000");

      -- Capture beat 0.
      wb_count := 0;
      for cyc in 1 to 8 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            wb_addrs(0) := writeback_addr;
            wb_datas(0) := writeback_data;
            wb_count    := 1;
            exit;
         end if;
      end loop;
      assert wb_count = 1
         report "G4e 0x18 did not emit beat 0"
         severity error;

      -- Hold fifo_block=1 for 4 cycles (> 3-cycle unblocked inter-beat latency):
      -- WB_READ0 must not advance to emit beat 1 while blocked.
      fifo_block <= '1';
      for cyc in 1 to 4 loop
         tick93;
         settle;
         check_bit("G4e 0x18 beat 1 suppressed while fifo_block=1", writeback_ena, '0');
         check_bit("G4e 0x18 done=0 during inter-beat fifo_block=1", CachecommandDone, '0');
      end loop;

      -- Release fifo_block and capture remaining beats 1..3.
      fifo_block <= '0';
      for cyc in 1 to 20 loop
         tick93;
         settle;
         if writeback_ena = '1' then
            assert wb_count < 4
               report "G4e 0x18 emitted more than 4 writeback beats"
               severity error;
            wb_addrs(wb_count) := writeback_addr;
            wb_datas(wb_count) := writeback_data;
            wb_count := wb_count + 1;
            exit when wb_count = 4;
         end if;
      end loop;
      assert wb_count = 4
         report "G4e 0x18 hit expected 4 writeback beats, got " & integer'image(wb_count)
         severity error;

      -- Hold fifo_block=1 for 2 cycles in WB_DONE: CachecommandDone must stay 0.
      fifo_block <= '1';
      for cyc in 1 to 2 loop
         tick93;
         settle;
         check_bit("G4e 0x18 no extra beat in WB_DONE", writeback_ena, '0');
         check_bit("G4e 0x18 WB_DONE waits while fifo_block=1", CachecommandDone, '0');
      end loop;

      fifo_block <= '0';
      tick93;
      settle;
      check_bit("G4e 0x18 CachecommandDone=1 after WB_DONE release", CachecommandDone, '1');

      for b in 0 to 3 loop
         check_u("G4e 0x18 wb_addr beat " & integer'image(b),
                 wb_addrs(b), x"0025_7000" + to_unsigned(b * 8, 32));
         -- I-cache packs word0 (beat(31:0)) in upper 32 bits and word1 (beat(63:32))
         -- in lower 32 bits, matching D-cache / memorymux word ordering.
         check_slv("G4e 0x18 wb_data beat " & integer'image(b),
                   wb_datas(b), LINE_A_BEATS(b)(31 downto 0) & LINE_A_BEATS(b)(63 downto 32));
      end loop;
      tick93;

      check_tag("G4e 0x18 keeps line valid", 9x"100", '1' & x"00257");

      -- =======================================================================
      -- Group 5 (#27): Command queued during active FILL + reset_93 recovery
      -- =======================================================================
      -- Start a normal fill for index 0x060, then pulse 0x04 Index Load Tag while
      -- still in FILL; the command must execute immediately after the fill finishes.
      start_normal_fill(x"0000_0C00", x"0033_3C00"); -- index 0x060
      stream_4_beats(LINE_B_BEATS);

      launch_cache_cmd(5x"04", 9x"060", (others => '0')); -- latched while in FILL

      ram_done <= '1';
      tick93;
      ram_done <= '0';
      settle;
      check_bit("G5 queued fill_done=1", fill_done, '1');

      tick93; -- IDLE -> COMMANDPROCESS (picks up cmd_latched)
      tick93; -- COMMANDPROCESS -> COMMANDDONE (writeTagEna=1)
      settle;
      check_bit("G5 queued 0x04 writeTagEna=1", writeTagEna, '1');
      check_u("G5 queued 0x04 reads newly filled tag", writeTagValue, '1' & x"00333");

      tick93; -- COMMANDDONE -> IDLE
      settle;
      check_bit("G5 queued 0x04 CachecommandDone=1", CachecommandDone, '1');
      tick93;

      -- 5b. fill_request latched during an active CACHE command (fill_latched):
      -- must not start until command finishes, then fires automatically in IDLE.
      fill_addrTag  <= x"0000_0C40"; -- index 0x062
      fill_addrData <= x"0033_5C40";
      launch_cache_cmd(5x"04", 9x"060", (others => '0')); -- IDLE -> COMMANDPROCESS

      fill_request <= '1';
      tick93; -- COMMANDPROCESS -> COMMANDDONE (latches fill_latched)
      fill_request <= '0';
      settle;
      check_bit("G5b fill deferred during active command", ram_request, '0');

      tick93; -- COMMANDDONE -> IDLE (CachecommandDone=1)
      settle;
      check_bit("G5b active command completes first", CachecommandDone, '1');
      check_bit("G5b fill still waiting until IDLE sees fill_latched", ram_request, '0');

      tick93; -- IDLE consumes fill_latched -> FILL, ram_request=1
      settle;
      check_bit("G5b latched fill_request fires automatically", ram_request, '1');
      check_u("G5b latched fill ram_reqAddr", ram_reqAddr, x"0033_5C40");
      stream_4_beats(LINE_A_BEATS);
      ram_done <= '1';
      tick93;
      ram_done <= '0';
      settle;
      check_bit("G5b latched fill fill_done=1", fill_done, '1');
      tick93;
      check_tag("G5b latched fill installed valid tag", 9x"062", '1' & x"00335");

      -- 5c. reset_93 aborts an active fill without wiping previously filled tags.
      start_normal_fill(x"0000_0C20", x"0044_4C20"); -- index 0x061

      reset_93 <= '1';
      tick93;
      reset_93 <= '0';
      tick93;

      check_tag("G5c reset_93 preserves existing valid tag", 9x"060", '1' & x"00333");
      load_tag(9x"061", tag_val);
      check_bit("G5c reset_93 aborted fill leaves slot invalid", tag_val(20), '0');

      -- 5d. reset_93 during CLEARCACHE does not abort CLEARCACHE, and a command
      -- queued during CLEARCACHE executes immediately once CLEARCACHE finishes.
      SS_reset <= '1';
      tick93;
      SS_reset <= '0';

      -- Pulse reset_93 mid-CLEARCACHE (before queuing 0x08, since reset_93 clears
      -- cmd_latched); CLEARCACHE must continue and still wipe slot 0x060.
      reset_93 <= '1';
      tick93;
      reset_93 <= '0';

      TagLo_Valid <= '1';
      TagLo_Addr  <= x"00777";
      launch_cache_cmd(5x"08", 9x"063", (others => '0')); -- latched during CLEARCACHE

      done_seen := false;
      for i in 1 to 520 loop
         tick93;
         settle;
         if CachecommandDone = '1' then
            done_seen := true;
            exit;
         end if;
      end loop;
      assert done_seen
         report "G5d command queued during CLEARCACHE did not complete"
         severity error;
      tick93;
      check_tag("G5d queued 0x08 executed after CLEARCACHE", 9x"063", '1' & x"00777");
      check_tag("G5d CLEARCACHE cleared earlier slot 0x060", 9x"060", '0' & x"00000");

      report "tb_cpu_instrcache: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
