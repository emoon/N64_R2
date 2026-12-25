-- Regression testbench for cpu_cop0 and its instruction/data TLB submodules.
-- Guards COP0 fixes against regressions:
--   1. Nested exceptions while Status.EXL = 1 preserve EPC / Cause.BD and use
--      the General Exception Vector instead of TLB Refill (#12)
--   2. 64-bit COP0 register read/write masking and sign-extension: Context,
--      XContext, EPC, EntryHi, TagLo, TagHi, and unused register latch (#13)
--   3. Privilege checks, segment/fetchAdEL rules, and ERET behavior (#24)
--   4. 3-bit Config.K0 cacheability persistence and decode (#25)

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_cpu_cop0 is
end entity tb_cpu_cop0;

architecture sim of tb_cpu_cop0 is
   constant REG_INDEX     : natural := 0;
   constant REG_RANDOM    : natural := 1;
   constant REG_ENTRYLO0  : natural := 2;
   constant REG_ENTRYLO1  : natural := 3;
   constant REG_CONTEXT   : natural := 4;
   constant REG_PAGEMASK  : natural := 5;
   constant REG_WIRED     : natural := 6;
   constant REG_UNUSED_7  : natural := 7;
   constant REG_BADVADDR  : natural := 8;
   constant REG_COUNT     : natural := 9;
   constant REG_ENTRYHI   : natural := 10;
   constant REG_COMPARE   : natural := 11;
   constant REG_STATUS    : natural := 12;
   constant REG_CAUSE     : natural := 13;
   constant REG_EPC       : natural := 14;
   constant REG_CONFIG    : natural := 16;
   constant REG_WATCHLO   : natural := 18;
   constant REG_WATCHHI   : natural := 19;
   constant REG_XCONTEXT  : natural := 20;
   constant REG_UNUSED_21 : natural := 21;
   constant REG_TAGLO     : natural := 28;
   constant REG_TAGHI     : natural := 29;
   constant REG_ERROREPC  : natural := 30;

   signal clk93                   : std_logic := '0';
   signal stall                   : unsigned(4 downto 0) := (others => '0');
   signal stall4Masked            : unsigned(4 downto 0) := (others => '0');
   signal executeNew              : std_logic := '0';
   signal reset                   : std_logic := '1';

   signal eret                    : std_logic := '0';
   signal fetchAdEL               : std_logic := '0';
   signal stage1Cancel            : std_logic := '0';
   signal exception3              : std_logic := '0';
   signal exceptionCode_3         : unsigned(3 downto 0) := (others => '0');
   signal isDelaySlot             : std_logic := '0';
   signal nextDelaySlot           : std_logic := '0';
   signal fetchPC                 : unsigned(63 downto 0) := (others => '0');
   signal pcOld1                  : unsigned(63 downto 0) := (others => '0');
   signal pcOld2                  : unsigned(63 downto 0) := (others => '0');

   signal eretPC                  : unsigned(63 downto 0);
   signal exceptionPC             : unsigned(63 downto 0);
   signal exception               : std_logic;
   signal exceptionStage1         : std_logic;

   signal COP0_enable             : std_logic;
   signal statusRE                : std_logic;
   signal privilegeMode           : unsigned(1 downto 0);
   signal eretPrivilegeMode       : unsigned(1 downto 0);
   signal bit64region             : std_logic;
   signal eretBit64region         : std_logic;
   signal errorLevel              : std_logic;
   signal kseg0Cached             : std_logic;

   signal writeEnable             : std_logic := '0';
   signal regIndex                : unsigned(4 downto 0) := (others => '0');
   signal writeValue              : unsigned(63 downto 0) := (others => '0');
   signal readValue               : unsigned(63 downto 0);

   signal TagLo_Valid             : std_logic;
   signal TagLo_Dirty             : std_logic;
   signal TagLo_Addr              : unsigned(19 downto 0);

   signal writeDatacacheTagEna    : std_logic := '0';
   signal writeDatacacheTagValue  : unsigned(21 downto 0) := (others => '0');
   signal writeInstrcacheTagEna   : std_logic := '0';
   signal writeInstrcacheTagValue : unsigned(20 downto 0) := (others => '0');

   signal TLBR                    : std_logic := '0';
   signal TLBWI                   : std_logic := '0';
   signal TLBP                    : std_logic := '0';
   signal TLBDone                 : std_logic;

   signal TLB_instrReq            : std_logic := '0';
   signal TLB_instrAddrIn         : unsigned(63 downto 0) := (others => '0');
   signal TLB_instrUseCache       : std_logic;
   signal TLB_instrStall          : std_logic;
   signal TLB_instrUnStall        : std_logic;
   signal TLB_instrAddrOutLookup  : unsigned(31 downto 0);

   signal irqTrigger              : std_logic;
   signal decode_irq              : std_logic := '0';
   signal watchTrigger            : std_logic;
   signal decode_watch            : std_logic := '0';
   signal watchCheckAddr          : unsigned(28 downto 0) := (others => '0');
   signal watchCheckRead          : std_logic := '0';
   signal watchCheckWrite         : std_logic := '0';
   signal watchExc3               : std_logic;

   signal TLB_dataReq             : std_logic := '0';
   signal TLB_dataIsWrite         : std_logic := '0';
   signal TLB_dataWatchEnable     : std_logic := '1';
   signal TLB_dataAddrIn          : unsigned(63 downto 0) := (others => '0');
   signal TLB_dataUseCacheLookup  : std_logic;
   signal TLB_dataStall           : std_logic;
   signal TLB_dataUnStall         : std_logic;
   signal TLB_dataAddrOutLookup   : unsigned(31 downto 0);
   signal error_TLB               : std_logic;

   signal SS_reset                : std_logic := '0';
begin

   dut : entity work.cpu_cop0
      port map (
         clk93                   => clk93,
         ce                      => '1',
         stall                   => stall,
         stall4Masked            => stall4Masked,
         executeNew              => executeNew,
         reset                   => reset,
         preNMI                  => '0',
         RANDOMMISS              => (others => '0'),
         DISABLE_BOOTCOUNT       => '1',
         DISABLE_DTLBMINI        => '0',
         error_exception         => open,
         error_TLB               => error_TLB,
         irqRequest              => '0',
         irqCartRequest          => '0',
         irqTrigger              => irqTrigger,
         decode_irq              => decode_irq,
         watchTrigger            => watchTrigger,
         decode_watch            => decode_watch,
         watchCheckAddr          => watchCheckAddr,
         watchCheckRead          => watchCheckRead,
         watchCheckWrite         => watchCheckWrite,
         watchExc3               => watchExc3,
         cop0_export             => open,
         eret                    => eret,
         fetchAdEL               => fetchAdEL,
         stage1Cancel            => stage1Cancel,
         exception3              => exception3,
         exceptionFPU            => '0',
         exceptionCode_1         => (others => '0'),
         exceptionCode_3         => exceptionCode_3,
         exception_COP           => (others => '0'),
         isDelaySlot             => isDelaySlot,
         nextDelaySlot           => nextDelaySlot,
         fetchPC                 => fetchPC,
         pcOld1                  => pcOld1,
         pcOld2                  => pcOld2,
         eretPC                  => eretPC,
         exceptionPC             => exceptionPC,
         exception               => exception,
         exceptionStage1         => exceptionStage1,
         COP0_enable             => COP0_enable,
         COP1_enable             => open,
         COP2_enable             => open,
         fpuRegMode              => open,
         statusRE                => statusRE,
         privilegeMode           => privilegeMode,
         eretPrivilegeMode       => eretPrivilegeMode,
         bit64region             => bit64region,
         eretBit64region         => eretBit64region,
         errorLevel              => errorLevel,
         kseg0Cached             => kseg0Cached,
         writeEnable             => writeEnable,
         regIndex                => regIndex,
         writeValue              => writeValue,
         readValue               => readValue,
         executeSetLL            => '0',
         executeLLfromTLB        => '0',
         executeLLAddr           => (others => '0'),
         TagLo_Valid             => TagLo_Valid,
         TagLo_Dirty             => TagLo_Dirty,
         TagLo_Addr              => TagLo_Addr,
         writeDatacacheTagEna    => writeDatacacheTagEna,
         writeDatacacheTagValue  => writeDatacacheTagValue,
         writeInstrcacheTagEna   => writeInstrcacheTagEna,
         writeInstrcacheTagValue => writeInstrcacheTagValue,
         TLBR                    => TLBR,
         TLBWI                   => TLBWI,
         TLBWR                   => '0',
         TLBP                    => TLBP,
         TLBDone                 => TLBDone,
         TLB_instrReq            => TLB_instrReq,
         TLB_ss_load             => '0',
         TLB_instrAddrIn         => TLB_instrAddrIn,
         TLB_instrUseCache       => TLB_instrUseCache,
         TLB_instrStall          => TLB_instrStall,
         TLB_instrUnStall        => TLB_instrUnStall,
         TLB_instrAddrOutFound   => open,
         TLB_instrAddrOutLookup  => TLB_instrAddrOutLookup,
         TLB_dataReq             => TLB_dataReq,
         TLB_dataIsWrite         => TLB_dataIsWrite,
         TLB_dataWatchEnable     => TLB_dataWatchEnable,
         TLB_dataAddrIn          => TLB_dataAddrIn,
         TLB_dataUseCacheFound   => open,
         TLB_dataUseCacheLookup  => TLB_dataUseCacheLookup,
         TLB_dataStall           => TLB_dataStall,
         TLB_dataUnStall         => TLB_dataUnStall,
         TLB_dataAddrOutFound    => open,
         TLB_dataAddrOutLookup   => TLB_dataAddrOutLookup,
         SS_reset                => SS_reset,
         loading_savestate       => '0',
         SS_DataWrite            => (others => '0'),
         SS_Adr                  => (others => '0'),
         SS_wren_CPU             => '0',
         SS_rden_CPU             => '0'
      );

   stim : process
      procedure tick is
      begin
         clk93 <= '0';
         wait for 5 ns;
         clk93 <= '1';
         wait for 5 ns;
      end procedure;

      procedure settle is
      begin
         wait for 1 ns;
      end procedure;

      procedure reset_dut is
      begin
         stall                   <= (others => '0');
         stall4Masked            <= (others => '0');
         executeNew              <= '0';
         eret                    <= '0';
         fetchAdEL               <= '0';
         stage1Cancel            <= '0';
         exception3              <= '0';
         exceptionCode_3         <= (others => '0');
         isDelaySlot             <= '0';
         nextDelaySlot           <= '0';
         fetchPC                 <= (others => '0');
         pcOld1                  <= (others => '0');
         pcOld2                  <= (others => '0');
         writeEnable             <= '0';
         regIndex                <= (others => '0');
         writeValue              <= (others => '0');
         writeDatacacheTagEna    <= '0';
         writeDatacacheTagValue  <= (others => '0');
         writeInstrcacheTagEna   <= '0';
         writeInstrcacheTagValue <= (others => '0');
         TLBR                    <= '0';
         TLBWI                   <= '0';
         TLBP                    <= '0';
         TLB_instrReq            <= '0';
         TLB_instrAddrIn         <= (others => '0');
         TLB_dataReq             <= '0';
         TLB_dataIsWrite         <= '0';
         TLB_dataWatchEnable     <= '1';
         TLB_dataAddrIn          <= (others => '0');
         decode_irq              <= '0';
         decode_watch            <= '0';
         watchCheckAddr          <= (others => '0');
         watchCheckRead          <= '0';
         watchCheckWrite         <= '0';

         SS_reset <= '1';
         reset    <= '1';
         tick;
         tick;
         SS_reset <= '0';
         for i in 1 to 34 loop
            tick;
         end loop;
         reset <= '0';
         tick;
      end procedure;

      procedure cop0_write(
         idx : natural;
         val : unsigned(63 downto 0)
      ) is
      begin
         executeNew  <= '1';
         writeEnable <= '1';
         regIndex    <= to_unsigned(idx, 5);
         writeValue  <= val;
         tick;
         executeNew  <= '0';
         writeEnable <= '0';
         settle;
      end procedure;

      procedure cop0_read(
         idx : natural;
         val : out unsigned(63 downto 0)
      ) is
      begin
         regIndex <= to_unsigned(idx, 5);
         settle;
         val := readValue;
      end procedure;

      procedure exec_tlbwi is
      begin
         executeNew <= '1';
         TLBWI      <= '1';
         tick;
         executeNew <= '0';
         TLBWI      <= '0';
         tick;
      end procedure;

      procedure exec_tlbr is
      begin
         executeNew <= '1';
         TLBR       <= '1';
         tick;
         executeNew <= '0';
         TLBR       <= '0';
      end procedure;

      procedure exec_tlbp(label_str : string) is
         variable ok : boolean := false;
      begin
         executeNew <= '1';
         TLBP       <= '1';
         tick;
         executeNew <= '0';
         TLBP       <= '0';
         for i in 1 to 40 loop
            tick;
            if TLBDone = '1' then
               ok := true;
               exit;
            end if;
         end loop;
         assert ok report label_str & ": TLBP timed out" severity failure;
      end procedure;

      procedure write_duplicate_tlb_pair(
         va   : unsigned(63 downto 0);
         idx0 : natural;
         idx1 : natural
      ) is
      begin
         cop0_write(REG_STATUS,   x"00000000_00000000");
         cop0_write(REG_PAGEMASK, x"00000000_00000000");
         cop0_write(REG_ENTRYHI,  va);
         cop0_write(REG_ENTRYLO1, x"00000000_00000001"); -- G=1 so entry is Global
         cop0_write(REG_INDEX,    to_unsigned(idx0, 64));
         cop0_write(REG_ENTRYLO0, x"00000000_0000A017"); -- PFN 0x280, C=2, D=1, V=1, G=1
         exec_tlbwi;
         cop0_write(REG_INDEX,    to_unsigned(idx1, 64));
         cop0_write(REG_ENTRYLO0, x"00000000_0000A057"); -- PFN 0x281, C=2, D=1, V=1, G=1
         exec_tlbwi;
      end procedure;

      procedure check_u(
         label_str : string;
         actual    : unsigned;
         expected  : unsigned
      ) is
      begin
         if actual'length >= 4 then
            assert actual = expected
               report label_str & ": expected 0x" & to_hstring(expected) &
                      ", got 0x" & to_hstring(actual)
               severity error;
         else
            assert actual = expected
               report label_str & ": expected " & to_string(expected) &
                      ", got " & to_string(actual)
               severity error;
         end if;
      end procedure;

      procedure check_bit(
         label_str : string;
         actual    : std_logic;
         expected  : std_logic
      ) is
      begin
         assert actual = expected
            report label_str & ": expected " & std_logic'image(expected) &
                   ", got " & std_logic'image(actual)
            severity error;
      end procedure;

      procedure check_cop0(
         label_str : string;
         idx       : natural;
         expected  : unsigned(63 downto 0)
      ) is
         variable actual : unsigned(63 downto 0);
      begin
         cop0_read(idx, actual);
         check_u(label_str, actual, expected);
      end procedure;

      procedure check_ip7(
         label_str : string;
         expected  : std_logic
      ) is
         variable actual : unsigned(63 downto 0);
      begin
         cop0_read(REG_CAUSE, actual);
         check_bit(label_str, actual(15), expected);
      end procedure;

      procedure drive_cop0_write(
         idx : natural;
         val : unsigned(63 downto 0)
      ) is
      begin
         executeNew  <= '1';
         writeEnable <= '1';
         regIndex    <= to_unsigned(idx, 5);
         writeValue  <= val;
         settle;
      end procedure;

      procedure clear_cop0_write is
      begin
         executeNew  <= '0';
         writeEnable <= '0';
         settle;
      end procedure;

      procedure trigger_stage3_exc(
         code      : unsigned(3 downto 0);
         old1      : unsigned(63 downto 0);
         old2      : unsigned(63 downto 0);
         delay_bit : std_logic
      ) is
      begin
         pcOld1          <= old1;
         pcOld2          <= old2;
         isDelaySlot     <= delay_bit;
         exception3      <= '1';
         exceptionCode_3 <= code;
         tick;
         exception3      <= '0';
         exceptionCode_3 <= (others => '0');
         -- Next cycle commits EPC/BD while exception = '1'
         tick;
         settle;
      end procedure;

      procedure wait_tlb_lookup(
         label_str          : string;
         stall_mask         : unsigned(4 downto 0);
         signal req         : out std_logic;
         signal tlb_stall   : in  std_logic;
         signal tlb_unstall : in  std_logic;
         exc_pc_out         : out unsigned(63 downto 0);
         had_exc_out        : out std_logic
      ) is
         variable done : boolean := false;
      begin
         req <= '1';
         settle;
         if tlb_stall = '1' then
            -- Match cpu.vhd: req is sampled with stall=0 on the launch edge (latching nextEPC_1/
            -- isDelaySlot_1/TLB_instrEPC), and stall asserts on the following cycle.
            tick;
            stall <= stall_mask;
            req   <= '0';
            for i in 1 to 64 loop
               tick;
               if tlb_unstall = '1' then
                  -- cpu.vhd clears stall synchronously on the clock edge that samples unstall='1',
                  -- while cpu_cop0 updates exceptionPC on that same edge with stall still non-zero.
                  tick;
                  exc_pc_out  := exceptionPC;
                  had_exc_out := exception or exceptionStage1;
                  stall <= (others => '0');
                  done := true;
                  exit;
               end if;
            end loop;
            assert done
               report label_str & ": timed out waiting for TLB unstall"
               severity failure;
            tick;
         else
            exc_pc_out  := exceptionPC;
            had_exc_out := exception or exceptionStage1;
            tick;
            req <= '0';
         end if;
         settle;
      end procedure;

      procedure run_dtlb_access(
         vaddr       : unsigned(63 downto 0);
         is_write    : std_logic;
         old1        : unsigned(63 downto 0);
         old2        : unsigned(63 downto 0);
         delay_bit   : std_logic;
         exc_pc_out  : out unsigned(63 downto 0);
         had_exc_out : out std_logic
      ) is
      begin
         pcOld1          <= old1;
         pcOld2          <= old2;
         isDelaySlot     <= delay_bit;
         TLB_dataAddrIn  <= vaddr;
         TLB_dataIsWrite <= is_write;
         wait_tlb_lookup("run_dtlb_access", "00001", TLB_dataReq, TLB_dataStall, TLB_dataUnStall, exc_pc_out, had_exc_out);
      end procedure;

      procedure run_itlb_fetch(
         vaddr       : unsigned(63 downto 0);
         old1        : unsigned(63 downto 0);
         next_delay  : std_logic;
         exc_pc_out  : out unsigned(63 downto 0);
         had_exc_out : out std_logic
      ) is
      begin
         fetchPC         <= vaddr;
         TLB_instrAddrIn <= vaddr;
         pcOld1          <= old1;
         nextDelaySlot   <= next_delay;
         wait_tlb_lookup("run_itlb_fetch", "00010", TLB_instrReq, TLB_instrStall, TLB_instrUnStall, exc_pc_out, had_exc_out);
         nextDelaySlot   <= '0';
      end procedure;

      function sim_random(cycles : natural; wired : natural) return unsigned is
         variable r : natural := 31;
      begin
         for i in 1 to cycles loop
            if r = wired then
               r := 31;
            else
               r := (r + 63) mod 64;
            end if;
         end loop;
         return to_unsigned(r, 64);
      end function;

      type u32_array_t is array (natural range <>) of unsigned(31 downto 0);
      constant COUNT_HAZARD_VALS : u32_array_t(0 to 5) := (
         x"00000000", x"00000064", x"00001234", x"08000000", x"FFFFFFFC", x"FFFFFFFF"
      );

      variable rval     : unsigned(63 downto 0);
      variable exc_vec  : unsigned(63 downto 0);
      variable had_exc  : std_logic;
      variable cfg_v    : unsigned(63 downto 0);
      variable probe_ok : boolean;
      variable cval     : unsigned(31 downto 0);
      variable cnext    : unsigned(31 downto 0);
      variable sw_mask  : unsigned(63 downto 0);
   begin
      -- =======================================================================
      -- Group 1 (#12): Nested exceptions while Status.EXL = 1 preserve EPC and
      -- Cause.BD, and route TLB Refill to the General Exception Vector.
      -- Also verifies TLBWI/TLBP/TLBR and ITLB/DTLB hit translation via RamMLAB.
      -- =======================================================================
      reset_dut;

      -- Clear ERL/EXL/BEV so Status = 0 (32-bit Kernel, normal vectors)
      cop0_write(REG_STATUS, x"00000000_00000000");

      -- 1a. First Stage-3 exception with EXL=0 in a delay slot: latches EPC=pcOld2, BD=1, EXL=1
      trigger_stage3_exc(x"8", x"FFFFFFFF_80001004", x"FFFFFFFF_80001000", '1');
      check_cop0("G1a initial EPC (delay slot)", REG_EPC, x"FFFFFFFF_80001000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1a initial Cause.BD", rval(31), '1');
      check_u("G1a initial Cause.ExcCode", rval(6 downto 2), "01000");
      cop0_read(REG_STATUS, rval);
      check_bit("G1a Status.EXL set", rval(1), '1');

      -- 1b. Nested Stage-3 exception while EXL=1: must preserve EPC and Cause.BD
      trigger_stage3_exc(x"9", x"FFFFFFFF_80005678", x"FFFFFFFF_80005674", '0');
      check_cop0("G1b nested EXL=1 preserves EPC", REG_EPC, x"FFFFFFFF_80001000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1b nested EXL=1 preserves Cause.BD", rval(31), '1');
      check_u("G1b nested Cause.ExcCode", rval(6 downto 2), "01001");
      check_u("G1b general exception vector (32-bit sign-extended)", exceptionPC, x"FFFFFFFF_80000180");

      -- 1c. Nested Data TLB Refill while EXL=1: must use General Exception Vector, NOT TLB Refill,
      -- and must preserve EPC and Cause.BD
      run_dtlb_access(x"00000000_00102000", '0', x"FFFFFFFF_80007777", x"FFFFFFFF_80007773", '0', exc_vec, had_exc);
      check_bit("G1c nested DTLB refill raised exception", had_exc, '1');
      check_u("G1c nested DTLB refill with EXL=1 uses general vector", exc_vec, x"FFFFFFFF_80000180");
      check_cop0("G1c nested DTLB refill preserves EPC", REG_EPC, x"FFFFFFFF_80001000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1c nested DTLB refill preserves Cause.BD", rval(31), '1');
      check_u("G1c nested DTLB Cause.ExcCode", rval(6 downto 2), "00010");

      -- 1d. Data TLB Refill with EXL=0 (BEV=0, 32-bit, non-delay-slot): TLB Refill vector & EPC/BD
      cop0_write(REG_STATUS, x"00000000_00000000");
      run_dtlb_access(x"00000000_00204000", '0', x"FFFFFFFF_80002000", x"FFFFFFFF_80001FFC", '0', exc_vec, had_exc);
      check_bit("G1d DTLB refill raised exception", had_exc, '1');
      check_u("G1d DTLB refill EXL=0 BEV=0 32-bit vector", exc_vec, x"FFFFFFFF_80000000");
      check_cop0("G1d DTLB refill EPC", REG_EPC, x"FFFFFFFF_80002000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1d DTLB refill Cause.BD=0", rval(31), '0');
      check_cop0("G1d DTLB refill BadVAddr", REG_BADVADDR, x"00000000_00204000");

      -- 1e. Data TLB Refill with EXL=0 (BEV=1, 32-bit, delay-slot) vs nested EXL=1 (BEV=1)
      cop0_write(REG_STATUS, x"00000000_00400000"); -- BEV=1, EXL=0
      run_dtlb_access(x"00000000_00206000", '0', x"FFFFFFFF_80002010", x"FFFFFFFF_8000200C", '1', exc_vec, had_exc);
      check_u("G1e DTLB refill EXL=0 BEV=1 vector", exc_vec, x"FFFFFFFF_BFC00200");
      check_cop0("G1e DTLB refill delay-slot EPC=pcOld2", REG_EPC, x"FFFFFFFF_8000200C");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1e DTLB refill delay-slot Cause.BD=1", rval(31), '1');

      -- Now EXL=1 with BEV=1: nested DTLB refill must use 0xFFFFFFFF_BFC00380 and preserve EPC/BD
      run_dtlb_access(x"00000000_00208000", '0', x"FFFFFFFF_80002020", x"FFFFFFFF_8000201C", '0', exc_vec, had_exc);
      check_u("G1e nested DTLB refill EXL=1 BEV=1 uses general vector", exc_vec, x"FFFFFFFF_BFC00380");
      check_cop0("G1e nested DTLB refill preserves EPC", REG_EPC, x"FFFFFFFF_8000200C");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1e nested DTLB refill preserves Cause.BD=1", rval(31), '1');

      -- 1f. 64-bit User XTLB refill (#24) & Stage-1 Cause.BD preservation (#12):
      --     User mode with UX=1, KX=0, EXL=0 (Status=0x30): for Stage-3 DTLB refill, EXL=1 flips
      --     live bit64mode to KX=0 before exceptionPC updates, guarding exceptionBit64 latching.
      cop0_write(REG_STATUS, x"00000000_00000030"); -- KSU=10, UX=1, KX=0, EXL=0, BEV=0
      run_itlb_fetch(x"00000000_00300000", x"00000000_002FFFFC", '1', exc_vec, had_exc);
      check_u("G1f ITLB refill User UX=1 KX=0 uses XTLB vector", exc_vec, x"FFFFFFFF_80000080");
      check_cop0("G1f ITLB refill delay-slot sets EPC=pcOld1", REG_EPC, x"00000000_002FFFFC");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1f ITLB refill delay-slot sets Cause.BD=1", rval(31), '1');

      -- Nested ITLB miss while EXL=1 with nextDelaySlot=0: must preserve EPC and Cause.BD=1
      run_itlb_fetch(x"00000000_00400000", x"00000000_003FFFFC", '0', exc_vec, had_exc);
      check_u("G1f nested ITLB refill EXL=1 uses general vector", exc_vec, x"FFFFFFFF_80000180");
      check_cop0("G1f nested ITLB refill EXL=1 preserves EPC", REG_EPC, x"00000000_002FFFFC");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1f nested ITLB refill EXL=1 preserves Cause.BD=1", rval(31), '1');

      -- Nested ITLB miss while EXL=1 with nextDelaySlot=1 starting from Cause.BD=0: must keep BD=0
      cop0_write(REG_STATUS, x"00000000_00000030"); -- KSU=10, UX=1, KX=0, EXL=0, BEV=0
      run_dtlb_access(x"00000000_00310000", '0', x"00000000_00301000", x"00000000_00300FFC", '0', exc_vec, had_exc);
      check_u("G1f DTLB refill User UX=1 KX=0 uses XTLB vector", exc_vec, x"FFFFFFFF_80000080");
      check_cop0("G1f DTLB refill sets EPC", REG_EPC, x"00000000_00301000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1f DTLB refill sets Cause.BD=0", rval(31), '0');

      run_itlb_fetch(x"00000000_00410000", x"00000000_0040FFFC", '1', exc_vec, had_exc);
      check_u("G1f nested ITLB refill (BD=0->nextDelaySlot=1) uses general vector", exc_vec, x"FFFFFFFF_80000180");
      check_cop0("G1f nested ITLB refill (BD=0->nextDelaySlot=1) preserves EPC", REG_EPC, x"00000000_00301000");
      cop0_read(REG_CAUSE, rval);
      check_bit("G1f nested ITLB refill (BD=0->nextDelaySlot=1) preserves Cause.BD=0", rval(31), '0');

      -- 64-bit User DTLB refill with BEV=1 -> XTLB boot vector 0xFFFFFFFF_BFC00280
      cop0_write(REG_STATUS, x"00000000_00400030"); -- KSU=10, UX=1, KX=0, EXL=0, BEV=1
      run_dtlb_access(x"00000000_00320000", '0', x"00000000_00302000", x"00000000_00301FFC", '0', exc_vec, had_exc);
      check_u("G1f DTLB refill User UX=1 KX=0 BEV=1 uses XTLB boot vector", exc_vec, x"FFFFFFFF_BFC00280");

      -- 1g. Verify RamMLAB-backed TLBWI, TLBP, TLBR, and ITLB/DTLB hit translation
      cop0_write(REG_STATUS, x"00000000_00000000");
      cop0_write(REG_INDEX, x"00000000_00000003");
      cop0_write(REG_PAGEMASK, x"00000000_00000000"); -- 4 KiB pages
      -- EntryHi: VPN2 = 0x0000280 (vaddr 0x00500000), ASID = 0x2A, Region = 0
      cop0_write(REG_ENTRYHI, x"00000000_0050002A");
      -- EntryLo0: PFN = 0x00123 (paddr 0x00123000), C=3 (cached), D=1, V=1, G=1
      cop0_write(REG_ENTRYLO0, x"00000000_000048DF");
      -- EntryLo1: PFN = 0x00124 (paddr 0x00124000), C=2 (uncached), D=0, V=1, G=1
      cop0_write(REG_ENTRYLO1, x"00000000_00004913");

      executeNew <= '1';
      TLBWI      <= '1';
      tick;
      executeNew <= '0';
      TLBWI      <= '0';
      tick;

      -- Probe matching EntryHi -> should find index 3 with probe failure bit 31 = 0
      cop0_write(REG_INDEX, x"00000000_80000000");
      executeNew <= '1';
      TLBP       <= '1';
      tick;
      executeNew <= '0';
      TLBP       <= '0';
      probe_ok := false;
      for i in 1 to 40 loop
         tick;
         if TLBDone = '1' then
            probe_ok := true;
            exit;
         end if;
      end loop;
      assert probe_ok report "G1g TLBP timed out" severity failure;
      check_cop0("G1g TLBP found index 3", REG_INDEX, x"00000000_00000003");

      -- Clobber EntryLo0/EntryLo1/PageMask/EntryHi then TLBR from index 3
      cop0_write(REG_ENTRYLO0, x"00000000_00000000");
      cop0_write(REG_ENTRYLO1, x"00000000_00000000");
      cop0_write(REG_PAGEMASK, x"00000000_00006000");
      cop0_write(REG_ENTRYHI,  x"00000000_00000000");
      executeNew <= '1';
      TLBR       <= '1';
      tick;
      executeNew <= '0';
      TLBR       <= '0';
      check_cop0("G1g TLBR EntryLo0", REG_ENTRYLO0, x"00000000_000048DF");
      check_cop0("G1g TLBR EntryLo1", REG_ENTRYLO1, x"00000000_00004913");
      check_cop0("G1g TLBR PageMask", REG_PAGEMASK, x"00000000_00000000");
      check_cop0("G1g TLBR EntryHi",  REG_ENTRYHI,  x"00000000_0050002A");

      -- DTLB lookup on even page 0x00500345 -> PFN 0x00123 + offset 0x345 = 0x00123345, cached
      run_dtlb_access(x"00000000_00500345", '1', x"FFFFFFFF_80003000", x"FFFFFFFF_80002FFC", '0', exc_vec, had_exc);
      check_u("G1g DTLB lookup paddr", TLB_dataAddrOutLookup, x"00123345");
      check_bit("G1g DTLB lookup cached", TLB_dataUseCacheLookup, '1');
      check_bit("G1g DTLB hit raises no exception", had_exc, '0');
      cop0_read(REG_STATUS, rval);
      check_bit("G1g DTLB hit leaves EXL=0", rval(1), '0');

      -- ITLB lookup on odd page 0x00501ABC -> PFN 0x00124 + offset 0xABC = 0x00124ABC, uncached
      run_itlb_fetch(x"00000000_00501ABC", x"00000000_00501AB8", '0', exc_vec, had_exc);
      check_u("G1g ITLB lookup paddr", TLB_instrAddrOutLookup, x"00124ABC");
      check_bit("G1g ITLB lookup uncached", TLB_instrUseCache, '0');
      check_bit("G1g ITLB hit raises no exceptionStage1", had_exc, '0');
      cop0_read(REG_STATUS, rval);
      check_bit("G1g ITLB hit leaves EXL=0", rval(1), '0');

      -- =======================================================================
      -- Group 2 (#13): 64-bit COP0 register read/write masking & latch
      -- =======================================================================
      reset_dut;

      -- 2a. Context (reg 4): upper 41 bits [63:23] writable without 32-bit sign-extension;
      --     lower [22:0] not writable by MTC0/DMTC0
      cop0_write(REG_CONTEXT, x"12345678_9ABFFFFF");
      check_cop0("G2a Context 64-bit PTEBase mask", REG_CONTEXT, x"12345678_9A800000");

      -- 2b. XContext (reg 20): upper 31 bits [63:33] writable; [32:0] preserved/zero
      cop0_write(REG_XCONTEXT, x"A5A5A5A5_FFFFFFFF");
      check_cop0("G2b XContext 64-bit PTEBase mask", REG_XCONTEXT, x"A5A5A5A4_00000000");

      -- 2c. EPC (reg 14): full 64-bit value preserved (both bit31=1/upper!=all1 and bit31=0/upper!=0)
      cop0_write(REG_EPC, x"12345678_9ABCDEF0");
      check_cop0("G2c EPC full 64-bit (bit31=1)", REG_EPC, x"12345678_9ABCDEF0");

      cop0_write(REG_EPC, x"87654321_01234567");
      check_cop0("G2c EPC full 64-bit (bit31=0)", REG_EPC, x"87654321_01234567");

      -- 2d. EntryHi (reg 10): bits [63:62], [39:13], [7:0] kept; [61:40] and [12:8] masked to 0
      cop0_write(REG_ENTRYHI, x"BFFFFFFF_FFFFFFFF");
      check_cop0("G2d EntryHi 64-bit mask (region=10)", REG_ENTRYHI, x"800000FF_FFFFE0FF");

      cop0_write(REG_ENTRYHI, x"456789AB_CDEF1234");
      check_cop0("G2d EntryHi 64-bit mask (region=01)", REG_ENTRYHI, x"400000AB_CDEF0034");

      -- 2e. TagLo (reg 28): full 32 lower bits stored on MTC0/DMTC0; upper 32 bits 0
      cop0_write(REG_TAGLO, x"DEADBEEF_F12345C7");
      check_cop0("G2e TagLo full 32-bit write/readback", REG_TAGLO, x"00000000_F12345C7");
      check_u("G2e TagLo_Addr", TagLo_Addr, x"12345");
      check_bit("G2e TagLo_Valid", TagLo_Valid, '1');
      check_bit("G2e TagLo_Dirty", TagLo_Dirty, '1');

      -- CACHE Index Load Tag (D-cache): clears [31:28] and [5:0], sets [27:8] and [7:6]
      writeDatacacheTagEna   <= '1';
      writeDatacacheTagValue <= "10" & x"ABCDE";
      tick;
      writeDatacacheTagEna   <= '0';
      check_cop0("G2e TagLo D-cache tag load clears [31:28],[5:0]", REG_TAGLO, x"00000000_0ABCDE80");

      -- CACHE Index Load Tag (I-cache): clears [31:28], bit 6, and [5:0], sets [27:8] and bit 7
      writeInstrcacheTagEna   <= '1';
      writeInstrcacheTagValue <= '1' & x"54321";
      tick;
      writeInstrcacheTagEna   <= '0';
      check_cop0("G2e TagLo I-cache tag load clears [31:28],bit6,[5:0]", REG_TAGLO, x"00000000_05432180");

      -- 2f. TagHi (reg 29): read-only zero, while still updating COP0_LATCH
      cop0_write(REG_TAGHI, x"CAFEBABE_89ABCDEF");
      check_cop0("G2f TagHi read-only zero", REG_TAGHI, x"00000000_00000000");

      -- 2g. Unused register latch (COP0_LATCH): full 64-bit value from last COP0 write
      check_cop0("G2g unused reg 7 reflects 64-bit COP0_LATCH from TagHi write", REG_UNUSED_7, x"CAFEBABE_89ABCDEF");

      cop0_write(REG_UNUSED_7, x"11223344_8899AABB");
      check_cop0("G2g unused reg 21 reflects 64-bit COP0_LATCH from reg 7 write", REG_UNUSED_21, x"11223344_8899AABB");

      -- =======================================================================
      -- Group 3 (#24): Privilege checks, segment/fetchAdEL rules, and ERET
      -- =======================================================================
      reset_dut;

      -- 3a. Kernel mode (KSU=00, EXL=0, ERL=0, CU0=0, KX=1): COP0 enabled even with CU0=0
      cop0_write(REG_STATUS, x"00000000_00000080");
      check_u("G3a Kernel privilegeMode", privilegeMode, "00");
      check_bit("G3a Kernel COP0_enable with CU0=0", COP0_enable, '1');
      check_bit("G3a Kernel bit64region=KX", bit64region, '1');
      check_bit("G3a errorLevel=0", errorLevel, '0');

      -- 3b. Supervisor mode (KSU=01, EXL=0, ERL=0, CU0=0, SX=1): COP0 disabled until CU0=1
      cop0_write(REG_STATUS, x"00000000_00000048");
      check_u("G3b Supervisor privilegeMode", privilegeMode, "01");
      check_bit("G3b Supervisor COP0_enable=0", COP0_enable, '0');
      check_bit("G3b Supervisor bit64region=SX", bit64region, '1');

      cop0_write(REG_STATUS, x"00000000_10000048"); -- CU0=1
      check_bit("G3b Supervisor COP0_enable=1 with CU0=1", COP0_enable, '1');

      -- 3c. User mode (KSU=10, EXL=0, ERL=0, CU0=0, UX=1)
      cop0_write(REG_STATUS, x"00000000_00000030");
      check_u("G3c User privilegeMode", privilegeMode, "10");
      check_bit("G3c User COP0_enable=0", COP0_enable, '0');
      check_bit("G3c User bit64region=UX", bit64region, '1');

      -- 3d. KSU=11 normalized to User ("10"), while raw Status.KSU readback stays "11"
      cop0_write(REG_STATUS, x"00000000_00000038"); -- KSU=11, UX=1, CU0=0
      check_u("G3d KSU=11 normalized to User", privilegeMode, "10");
      check_bit("G3d KSU=11 COP0_enable=0", COP0_enable, '0');
      check_bit("G3d KSU=11 bit64region=UX", bit64region, '1');
      cop0_read(REG_STATUS, rval);
      check_u("G3d raw Status.KSU readback preserved as 11", rval(4 downto 3), "11");

      -- 3e. ERL=1 alone (EXL=0) overrides effective mode to Kernel and ERET returns directly to User
      cop0_write(REG_EPC,      x"FFFFFFFF_8000AAA0");
      cop0_write(REG_ERROREPC, x"FFFFFFFF_8000BBB0");
      -- KSU=10 (User), UX=1, KX=0, CU0=0, ERL=1, EXL=0
      cop0_write(REG_STATUS, x"00000000_00000034");
      check_u("G3e ERL=1&EXL=0 effectiveMode=Kernel", privilegeMode, "00");
      check_bit("G3e ERL=1&EXL=0 COP0_enable=1", COP0_enable, '1');
      check_bit("G3e ERL=1&EXL=0 bit64region=KX(0)", bit64region, '0');
      check_bit("G3e ERL=1&EXL=0 errorLevel=1", errorLevel, '1');
      check_u("G3e ERL=1&EXL=0 eretPC=ErrorEPC", eretPC, x"FFFFFFFF_8000BBB0");
      check_u("G3e ERL=1&EXL=0 eretPrivilegeMode=User", eretPrivilegeMode, "10");
      check_bit("G3e ERL=1&EXL=0 eretBit64region=UX(1)", eretBit64region, '1');

      eret <= '1';
      tick;
      eret <= '0';
      settle;
      cop0_read(REG_STATUS, rval);
      check_bit("G3e ERL=1&EXL=0 after ERET ERL=0", rval(2), '0');
      check_bit("G3e ERL=1&EXL=0 after ERET EXL=0", rval(1), '0');
      check_bit("G3e ERL=1&EXL=0 after ERET errorLevel=0", errorLevel, '0');
      check_u("G3e ERL=1&EXL=0 after ERET privilegeMode=User", privilegeMode, "10");
      check_bit("G3e ERL=1&EXL=0 after ERET bit64region=UX(1)", bit64region, '1');
      check_bit("G3e ERL=1&EXL=0 after ERET COP0_enable=0", COP0_enable, '0');

      -- 3e2. EXL=1 and ERL=1 both set: first ERET clears ERL only, second clears EXL
      -- KSU=10 (User), UX=1, KX=0, CU0=0, ERL=1, EXL=1
      cop0_write(REG_STATUS, x"00000000_00000036");
      check_u("G3e2 ERL=1&EXL=1 effectiveMode=Kernel", privilegeMode, "00");
      check_bit("G3e2 ERL=1&EXL=1 COP0_enable=1", COP0_enable, '1');
      check_bit("G3e2 ERL=1&EXL=1 bit64region=KX(0)", bit64region, '0');
      check_bit("G3e2 errorLevel=1", errorLevel, '1');
      check_u("G3e2 eretPC selects ErrorEPC when ERL=1", eretPC, x"FFFFFFFF_8000BBB0");
      -- First ERET clears ERL while EXL stays 1 -> post-ERET stays Kernel/KX
      check_u("G3e2 eretPrivilegeMode stays Kernel when ERL=1&EXL=1", eretPrivilegeMode, "00");
      check_bit("G3e2 eretBit64region stays KX when ERL=1&EXL=1", eretBit64region, '0');

      -- Pulse ERET #1: clears ERL only
      eret <= '1';
      tick;
      eret <= '0';
      settle;
      cop0_read(REG_STATUS, rval);
      check_bit("G3e2 after ERET #1 ERL=0", rval(2), '0');
      check_bit("G3e2 after ERET #1 EXL=1", rval(1), '1');
      check_bit("G3e2 after ERET #1 errorLevel=0", errorLevel, '0');
      check_u("G3e2 after ERET #1 privilegeMode still Kernel", privilegeMode, "00");
      check_u("G3e2 after ERET #1 eretPC switches to EPC", eretPC, x"FFFFFFFF_8000AAA0");
      check_u("G3e2 after ERET #1 eretPrivilegeMode=User", eretPrivilegeMode, "10");
      check_bit("G3e2 after ERET #1 eretBit64region=UX(1)", eretBit64region, '1');

      -- Pulse ERET #2: clears EXL -> immediate transition to User 64-bit, CU0=0
      eret <= '1';
      tick;
      eret <= '0';
      settle;
      cop0_read(REG_STATUS, rval);
      check_bit("G3e2 after ERET #2 EXL=0", rval(1), '0');
      check_u("G3e2 after ERET #2 privilegeMode=User", privilegeMode, "10");
      check_bit("G3e2 after ERET #2 bit64region=UX(1)", bit64region, '1');
      check_bit("G3e2 after ERET #2 COP0_enable=0", COP0_enable, '0');

      -- 3f. Stage-1 fetchAdEL on ERET returning to User mode at a forbidden kseg0 address
      --     (KSU=10, EXL=1->0, ERL=0): EPC must latch bad target PC, BadVAddr/EntryHi/Context/
      --     XContext update, Cause.ExcCode=4 (AdEL), Status.EXL=1
      cop0_write(REG_CONTEXT,  x"00000000_00000000");
      cop0_write(REG_XCONTEXT, x"00000000_00000000");
      cop0_write(REG_ENTRYHI,  x"00000000_00000055");
      cop0_write(REG_STATUS,   x"00000000_00000012"); -- User (KSU=10), EXL=1, ERL=0
      cop0_write(REG_EPC,      x"FFFFFFFF_8000CCCC");
      eret            <= '1';
      fetchAdEL       <= '1';
      fetchPC         <= x"FFFFFFFF_80004004"; -- forbidden kseg0 fetch in User mode
      TLB_instrAddrIn <= x"FFFFFFFF_80004004";
      tick;
      eret            <= '0';
      fetchAdEL       <= '0';
      -- Commit Stage 1 exception (stall=0, stage1Cancel=0)
      tick;
      -- Next cycle writes BadVAddr/EntryHi/Context/XContext
      tick;
      settle;
      check_cop0("G3f fetchAdEL on ERET target updates EPC", REG_EPC, x"FFFFFFFF_80004004");
      check_cop0("G3f fetchAdEL BadVAddr", REG_BADVADDR, x"FFFFFFFF_80004004");
      check_cop0("G3f fetchAdEL EntryHi updates Region/VPN2, keeps ASID", REG_ENTRYHI, x"C00000FF_80004055");
      check_cop0("G3f fetchAdEL Context updates BadVPN2", REG_CONTEXT, x"00000000_00400020");
      check_cop0("G3f fetchAdEL XContext updates Region/BadVPN2", REG_XCONTEXT, x"00000001_FFC00020");
      cop0_read(REG_CAUSE, rval);
      check_u("G3f fetchAdEL Cause.ExcCode", rval(6 downto 2), "00100");
      cop0_read(REG_STATUS, rval);
      check_bit("G3f fetchAdEL sets EXL=1", rval(1), '1');

      -- 3g. Stage-1 fetchAdEL cancelled by stage1Cancel (e.g. annulled branch-likely / ERET+4)
      cop0_write(REG_STATUS, x"00000000_00000000"); -- EXL=0
      cop0_write(REG_EPC,    x"FFFFFFFF_8000DDDD");
      fetchAdEL       <= '1';
      fetchPC         <= x"FFFFFFFF_80000002";
      TLB_instrAddrIn <= x"FFFFFFFF_80000002";
      tick;
      fetchAdEL       <= '0';
      stage1Cancel    <= '1';
      tick;
      stage1Cancel    <= '0';
      tick;
      settle;
      cop0_read(REG_STATUS, rval);
      check_bit("G3g cancelled fetchAdEL leaves EXL=0", rval(1), '0');
      check_cop0("G3g cancelled fetchAdEL leaves EPC untouched", REG_EPC, x"FFFFFFFF_8000DDDD");

      -- =======================================================================
      -- Group 4 (#25): 3-bit Config.K0 cacheability persistence and decode
      -- =======================================================================
      reset_dut;

      -- 4a. Reset default: K0 = 3 (011, cached writeback), CU = 0, kseg0Cached = '1'
      cop0_read(REG_CONFIG, rval);
      check_u("G4a Config.K0 reset default", rval(2 downto 0), "011");
      check_bit("G4a Config.CU reset default", rval(3), '0');
      check_bit("G4a kseg0Cached reset default", kseg0Cached, '1');

      -- 4b. Sweep all 8 values of 3-bit K0 (0..7) with CU=0 and CU=1
      for cu_i in 0 to 1 loop
         for k0_i in 0 to 7 loop
            cfg_v := (others => '0');
            cfg_v(2 downto 0) := to_unsigned(k0_i, 3);
            if cu_i = 1 then
               cfg_v(3) := '1';
            end if;
            -- Also try flipping read-only bits to verify fixed Config fields remain intact
            cfg_v(23 downto 16) := (others => '1');

            cop0_write(REG_CONFIG, cfg_v);
            cop0_read(REG_CONFIG, rval);

            check_u("G4b Config.K0 persistence (k0=" & integer'image(k0_i) &
                    ", cu=" & integer'image(cu_i) & ")", rval(2 downto 0), to_unsigned(k0_i, 3));
            if cu_i = 1 then
               check_bit("G4b Config.CU=1 persistence", rval(3), '1');
            else
               check_bit("G4b Config.CU=0 persistence", rval(3), '0');
            end if;

            if k0_i = 2 then
               check_bit("G4b kseg0Cached=0 when K0=2", kseg0Cached, '0');
            else
               check_bit("G4b kseg0Cached=1 when K0/=2", kseg0Cached, '1');
            end if;

            check_u("G4b Config fixed bits [14:4]", rval(14 downto 4), "11001000110");
            check_u("G4b Config fixed bits [23:16]", rval(23 downto 16), "00000110");
            check_u("G4b Config read-only EC bits [30:28]", rval(30 downto 28), "111");
         end loop;
      end loop;

      -- Group 5 (#53): Status.RE output tracks Status bit 25 across reset & writes
      reset_dut;
      check_bit("G5 statusRE reset default=0", statusRE, '0');
      cop0_write(REG_STATUS, x"00000000_02000010"); -- RE=1, KSU=user
      settle;
      check_bit("G5 statusRE=1 after MTC0", statusRE, '1');
      cop0_write(REG_STATUS, x"00000000_00000010"); -- RE=0, KSU=user
      settle;
      check_bit("G5 statusRE=0 after MTC0", statusRE, '0');

      -- =======================================================================
      -- Group 6 (#54): TLB_SUPERPAGE_PFN_OR — superpage offset replaces low PFN
      -- bits via masked OR (no carry, no stuck-1), while TLBR preserves raw PFN.
      -- =======================================================================
      reset_dut;
      cop0_write(REG_STATUS,   x"00000000_00000000");
      cop0_write(REG_INDEX,    x"00000000_00000000");
      cop0_write(REG_PAGEMASK, x"00000000_00006000"); -- 16 KiB pages (mask=0x003)
      cop0_write(REG_ENTRYHI,  x"00000000_00100000"); -- VA 0x0010_0000..0x0010_7FFF
      -- EntryLo0: unaligned PFN=0x281 (bit 12 set inside 16 KiB offset), C=2 (uncached), D=1, V=1, G=1
      cop0_write(REG_ENTRYLO0, x"00000000_0000A057");
      -- EntryLo1: aligned PFN=0x280, C=2 (uncached), D=1, V=1, G=1
      cop0_write(REG_ENTRYLO1, x"00000000_0000A017");
      exec_tlbwi;

      -- Verify TLBR preserves raw unmasked PFN 0x281 (el0_pfn_rb=0x281)
      cop0_write(REG_ENTRYLO0, x"00000000_00000000");
      exec_tlbr;
      cop0_read(REG_ENTRYLO0, rval);
      check_u("G6 TLBR preserves unmasked PFN 0x281", rval(25 downto 6), x"00281");

      -- Verify 4 even subpages (v0..v3 -> 0x0028_0000..0x0028_3000) and odd half (0x0028_0000)
      run_dtlb_access(x"00000000_00100000", '0', x"FFFFFFFF_80004000", x"FFFFFFFF_80003FFC", '0', exc_vec, had_exc);
      check_bit("G6 v0 no exc", had_exc, '0');
      check_u("G6 v0 PA=0x00280000 (masked OR, no stuck bit12)", TLB_dataAddrOutLookup, x"00280000");

      run_dtlb_access(x"00000000_00101000", '0', x"FFFFFFFF_80004004", x"FFFFFFFF_80004000", '0', exc_vec, had_exc);
      check_bit("G6 v1 no exc", had_exc, '0');
      check_u("G6 v1 PA=0x00281000 (no carry into bit 13)", TLB_dataAddrOutLookup, x"00281000");

      run_dtlb_access(x"00000000_00102000", '0', x"FFFFFFFF_80004008", x"FFFFFFFF_80004004", '0', exc_vec, had_exc);
      check_bit("G6 v2 no exc", had_exc, '0');
      check_u("G6 v2 PA=0x00282000", TLB_dataAddrOutLookup, x"00282000");

      run_dtlb_access(x"00000000_00103000", '0', x"FFFFFFFF_8000400C", x"FFFFFFFF_80004008", '0', exc_vec, had_exc);
      check_bit("G6 v3 no exc", had_exc, '0');
      check_u("G6 v3 PA=0x00283000", TLB_dataAddrOutLookup, x"00283000");

      run_dtlb_access(x"00000000_00104000", '0', x"FFFFFFFF_80004010", x"FFFFFFFF_8000400C", '0', exc_vec, had_exc);
      check_bit("G6 odd half no exc", had_exc, '0');
      check_u("G6 odd half PA=0x00280000", TLB_dataAddrOutLookup, x"00280000");

      -- ITLB superpage check too
      run_itlb_fetch(x"00000000_00100004", x"00000000_00100000", '0', exc_vec, had_exc);
      check_bit("G6 ITLB v0 no exc", had_exc, '0');
      check_u("G6 ITLB v0 PA=0x00280004", TLB_instrAddrOutLookup, x"00280004");

      run_itlb_fetch(x"00000000_00101004", x"00000000_00101000", '0', exc_vec, had_exc);
      check_bit("G6 ITLB v1 no exc", had_exc, '0');
      check_u("G6 ITLB v1 PA=0x00281004", TLB_instrAddrOutLookup, x"00281004");

      -- =======================================================================
      -- Group 7 (#54): TLB_DUPLICATE_TS — duplicate TLB match sets sticky
      -- read-only Status.TS (bit 21) on TLBP / DTLB / ITLB (not on TLBWI),
      -- and TLBP returns combined matching index (0x1 for entries 0 & 1).
      -- =======================================================================
      reset_dut;
      cop0_read(REG_STATUS, rval);
      check_bit("G7 ts0=0 after reset", rval(21), '0');

      write_duplicate_tlb_pair(x"00000000_00120000", 0, 1);

      -- TLBWI itself must NOT set Status.TS
      cop0_read(REG_STATUS, rval);
      check_bit("G7 ts_tlbwi=0 after duplicate TLBWI", rval(21), '0');

      -- Seed Index=0x3F and probe duplicate EntryHi -> Index=0x1, Status.TS=1
      cop0_write(REG_INDEX, x"00000000_0000003F");
      exec_tlbp("G7");
      check_cop0("G7 tlbp_idx=0x00000001", REG_INDEX, x"00000000_00000001");
      cop0_read(REG_STATUS, rval);
      check_bit("G7 ts_tlbp=1 after duplicate TLBP", rval(21), '1');

      -- Status.TS must be sticky read-only (MTC0 Status cannot clear bit 21)
      cop0_write(REG_STATUS, x"00000000_00000000");
      cop0_read(REG_STATUS, rval);
      check_bit("G7 ts_after_clr=1 (MTC0 cannot clear Status.TS)", rval(21), '1');

      -- Status.TS=1 must NOT continuously invalidate mini-TLBs: a mapped entry stays cached
      cop0_write(REG_INDEX,    x"00000000_00000002");
      cop0_write(REG_PAGEMASK, x"00000000_00000000");
      cop0_write(REG_ENTRYHI,  x"00000000_00180000");
      cop0_write(REG_ENTRYLO0, x"00000000_0000A097");
      cop0_write(REG_ENTRYLO1, x"00000000_00000001");
      exec_tlbwi;
      run_dtlb_access(x"00000000_00180000", '0', x"FFFFFFFF_80005100", x"FFFFFFFF_800050FC", '0', exc_vec, had_exc);
      TLB_dataAddrIn  <= x"00000000_00180000";
      TLB_dataIsWrite <= '0';
      TLB_dataReq     <= '1';
      settle;
      check_bit("G7 mini-TLB still hits when Status.TS=1", TLB_dataStall, '0');
      TLB_dataReq <= '0';
      tick;

      -- Normal single-entry lookup completes early (1 scan cycle on repeat TLB_fetchSource hit,
      -- not 32) and TLBR preempts active TLBCHECKDUP cleanly in 0 cycles
      reset_dut;
      cop0_write(REG_STATUS,   x"00000000_00000000");
      cop0_write(REG_INDEX,    x"00000000_00000000");
      cop0_write(REG_PAGEMASK, x"00000000_00000000");
      cop0_write(REG_ENTRYHI,  x"00000000_001A0000");
      cop0_write(REG_ENTRYLO0, x"00000000_0000A0D7");
      cop0_write(REG_ENTRYLO1, x"00000000_00000001");
      exec_tlbwi;
      -- Prime TLB_fetchSource=0, then invalidate mini-TLB via TLBWI so the next miss starts at entry 0
      run_dtlb_access(x"00000000_001A0000", '0', x"FFFFFFFF_80005200", x"FFFFFFFF_800051FC", '0', exc_vec, had_exc);
      exec_tlbwi;
      TLB_dataAddrIn  <= x"00000000_001A0000";
      TLB_dataIsWrite <= '0';
      TLB_dataReq     <= '1';
      settle;
      check_bit("G7 early-exit initial DTLB miss stalls", TLB_dataStall, '1');
      tick;
      stall       <= "00001";
      TLB_dataReq <= '0';
      probe_ok    := false;
      for i in 1 to 4 loop
         tick;
         if TLB_dataUnStall = '1' then
            probe_ok := true;
            exit;
         end if;
      end loop;
      assert probe_ok report "G7 single-entry DTLB lookup must complete early (<=4 cycles, not 32)" severity error;
      tick;
      stall <= (others => '0');
      -- Preempt active TLBCHECKDUP with TLBR immediately (0-cycle preemption, error_TLB=0)
      cop0_write(REG_ENTRYLO0, x"00000000_00000000");
      exec_tlbr;
      check_bit("G7 TLBR preempting TLBCHECKDUP does not raise error_TLB", error_TLB, '0');
      cop0_read(REG_ENTRYLO0, rval);
      check_u("G7 TLBR preempting TLBCHECKDUP reads entry 0", rval(25 downto 0), "00" & x"00A0D7");

      -- Reset clears Status.TS; verify direct DTLB duplicate lookup sets Status.TS=1 via background scan
      reset_dut;
      write_duplicate_tlb_pair(x"00000000_00140000", 2, 5);
      run_dtlb_access(x"00000000_00140000", '0', x"FFFFFFFF_80005000", x"FFFFFFFF_80004FFC", '0', exc_vec, had_exc);
      for i in 1 to 32 loop
         tick;
      end loop;
      cop0_read(REG_STATUS, rval);
      check_bit("G7 direct DTLB duplicate sets Status.TS=1", rval(21), '1');

      -- Verify direct ITLB duplicate lookup also sets Status.TS=1 via background scan
      reset_dut;
      write_duplicate_tlb_pair(x"00000000_00160000", 1, 4);
      run_itlb_fetch(x"00000000_00160000", x"00000000_0015FFFC", '0', exc_vec, had_exc);
      for i in 1 to 32 loop
         tick;
      end loop;
      cop0_read(REG_STATUS, rval);
      check_bit("G7 direct ITLB duplicate sets Status.TS=1", rval(21), '1');

      -- =======================================================================
      -- Group 8 (#54): COP0_WATCH_LO_HI — WatchLo/WatchHi masks, R/W match on
      -- 8-byte doubleword, WatchHi ignored, EXL/ERL postponement, and DTLB Watch.
      -- =======================================================================
      reset_dut;
      cop0_write(REG_STATUS, x"00000000_00000000");

      -- 8a. Register masks
      cop0_write(REG_WATCHLO, x"00000000_FFFFFFFF");
      cop0_write(REG_WATCHHI, x"00000000_FFFFFFFF");
      check_cop0("G8a WatchLo mask=0xFFFFFFFB", REG_WATCHLO, x"00000000_FFFFFFFB");
      check_cop0("G8a WatchHi mask=0x0000000F", REG_WATCHHI, x"00000000_0000000F");
      cop0_write(REG_WATCHHI, x"00000000_00000000");

      -- 8b. Write-only watch (W=1, R=0) at PA 0x0028_B000
      cop0_write(REG_WATCHLO, x"00000000_0028B001");
      watchCheckAddr  <= to_unsigned(16#0028B000# / 8, 29);
      watchCheckRead  <= '1';
      watchCheckWrite <= '0';
      settle;
      check_bit("G8b r_on_w=0", watchExc3, '0');
      watchCheckRead  <= '0';
      watchCheckWrite <= '1';
      pcOld1          <= x"FFFFFFFF_80006000";
      settle;
      check_bit("G8b w_on_w=1", watchExc3, '1');
      tick;
      watchCheckWrite <= '0';
      tick;
      settle;
      cop0_read(REG_CAUSE, rval);
      check_u("G8b w_on_w ExcCode=Watch(23)", rval(6 downto 2), "10111");
      check_cop0("G8b w_on_w EPC", REG_EPC, x"FFFFFFFF_80006000");
      check_cop0("G8b Watch leaves BadVAddr untouched", REG_BADVADDR, x"00000000_00000000");

      -- 8c. Read-only watch (R=1, W=0) + WatchHi=1 (ignored on VR4300i)
      cop0_write(REG_STATUS,  x"00000000_00000000");
      cop0_write(REG_WATCHHI, x"00000000_00000001");
      cop0_write(REG_WATCHLO, x"00000000_0028B002");
      watchCheckAddr  <= to_unsigned(16#0028B004# / 8, 29); -- +4 inside same 8-byte doubleword
      watchCheckWrite <= '1';
      watchCheckRead  <= '0';
      settle;
      check_bit("G8c w_on_r=0", watchExc3, '0');
      watchCheckWrite <= '0';
      watchCheckRead  <= '1';
      pcOld1          <= x"FFFFFFFF_80006010";
      settle;
      check_bit("G8c r4_on_r with WatchHi=1 triggers Watch", watchExc3, '1');
      tick;
      watchCheckRead <= '0';
      tick;
      settle;
      cop0_read(REG_CAUSE, rval);
      check_u("G8c r4_on_r ExcCode=Watch(23)", rval(6 downto 2), "10111");

      -- 8d. EXL=1 postpones Watch until EXL clears; ERL=1 also postpones until ERL clears
      cop0_write(REG_WATCHHI, x"00000000_00000000");
      cop0_write(REG_WATCHLO, x"00000000_0028B002");
      cop0_write(REG_STATUS,  x"00000000_00000002"); -- EXL=1
      watchCheckAddr <= to_unsigned(16#0028B000# / 8, 29);
      watchCheckRead <= '1';
      settle;
      check_bit("G8d EXL=1 suppresses immediate watchExc3", watchExc3, '0');
      tick;
      watchCheckRead <= '0';
      settle;
      check_bit("G8d EXL=1 holds watchTrigger=0", watchTrigger, '0');
      cop0_write(REG_STATUS, x"00000000_00000000"); -- clear EXL
      settle;
      check_bit("G8d watchTrigger=1 once EXL cleared", watchTrigger, '1');
      pcOld1       <= x"FFFFFFFF_80006020";
      decode_watch <= '1';
      tick;
      decode_watch <= '0';
      tick;
      settle;
      cop0_read(REG_CAUSE, rval);
      check_u("G8d postponed Watch ExcCode=23", rval(6 downto 2), "10111");
      check_cop0("G8d postponed Watch EPC", REG_EPC, x"FFFFFFFF_80006020");
      cop0_write(REG_STATUS, x"00000000_00000000");
      settle;
      check_bit("G8d watchTrigger cleared after taking Watch", watchTrigger, '0');

      -- ERL=1 also postpones Watch until ERL clears
      cop0_write(REG_STATUS, x"00000000_00000004"); -- ERL=1, EXL=0
      watchCheckAddr <= to_unsigned(16#0028B000# / 8, 29);
      watchCheckRead <= '1';
      settle;
      check_bit("G8d ERL=1 suppresses immediate watchExc3", watchExc3, '0');
      tick;
      watchCheckRead <= '0';
      settle;
      check_bit("G8d ERL=1 holds watchTrigger=0", watchTrigger, '0');
      cop0_write(REG_STATUS, x"00000000_00000000"); -- clear ERL
      settle;
      check_bit("G8d watchTrigger=1 once ERL cleared", watchTrigger, '1');
      pcOld1       <= x"FFFFFFFF_80006028";
      decode_watch <= '1';
      tick;
      decode_watch <= '0';
      tick;
      settle;
      cop0_read(REG_CAUSE, rval);
      check_u("G8d ERL-postponed Watch ExcCode=23", rval(6 downto 2), "10111");
      check_cop0("G8d ERL-postponed Watch EPC", REG_EPC, x"FFFFFFFF_80006028");
      cop0_write(REG_STATUS, x"00000000_00000000");
      settle;
      check_bit("G8d watchTrigger cleared after ERL-postponed Watch", watchTrigger, '0');

      -- 8e. TLB-mapped DTLB Watch (miss path) & WatchEnable=0 suppression (CACHE)
      cop0_write(REG_WATCHLO,  x"00000000_00000000");
      cop0_write(REG_PAGEMASK, x"00000000_00000000");
      cop0_write(REG_ENTRYHI,  x"00000000_00300000");
      cop0_write(REG_ENTRYLO0, x"00000000_0000A2D7"); -- PFN 0x28B (PA 0x0028B000), C=2, D=1, V=1, G=1
      cop0_write(REG_ENTRYLO1, x"00000000_00000001");
      cop0_write(REG_INDEX,    x"00000000_00000000");
      exec_tlbwi;

      cop0_write(REG_WATCHLO, x"00000000_0028B002"); -- R=1 on PA 0x0028B000
      TLB_dataWatchEnable <= '1';
      run_dtlb_access(x"00000000_00300004", '0', x"FFFFFFFF_80006030", x"FFFFFFFF_8000602C", '0', exc_vec, had_exc);
      check_bit("G8e DTLB Watch raised exception", had_exc, '1');
      check_u("G8e DTLB Watch uses general vector", exc_vec, x"FFFFFFFF_80000180");
      cop0_read(REG_CAUSE, rval);
      check_u("G8e DTLB Watch ExcCode=23", rval(6 downto 2), "10111");

      -- With TLB_dataWatchEnable=0 (e.g. CACHE op), DTLB lookup must NOT trigger Watch
      cop0_write(REG_STATUS, x"00000000_00000000");
      TLB_dataWatchEnable <= '0';
      run_dtlb_access(x"00000000_00300004", '0', x"FFFFFFFF_80006040", x"FFFFFFFF_8000603C", '0', exc_vec, had_exc);
      check_bit("G8e CACHE (WatchEnable=0) raises no Watch", had_exc, '0');
      TLB_dataWatchEnable <= '1';

      -- =======================================================================
      -- Group 9 (#54): COP0_ADEL_SIDE_EFFECTS — shared Context/XContext PTEBase
      -- matches Real PAL N64 (ctx=0xffffffff80c01720 vs 0xffffffff80800000).
      -- =======================================================================
      reset_dut;
      cop0_write(REG_STATUS,   x"00000000_00000000");
      cop0_write(REG_ENTRYHI,  x"00000000_1234A055");
      cop0_write(REG_CONTEXT,  x"FFFFFFFF_80550000");
      cop0_write(REG_XCONTEXT, x"FFFFFFFF_80AA0000");
      check_cop0("G9 before_ehi", REG_ENTRYHI, x"00000000_1234A055");
      check_cop0("G9 before_ctx reflects shared PTEBase from XContext write", REG_CONTEXT, x"FFFFFFFF_80800000");
      check_cop0("G9 before_xctx", REG_XCONTEXT, x"FFFFFFFE_00000000");

      -- Trigger Stage-3 AdEL at 0xFFFFFFFF_802E4002
      TLB_dataAddrIn <= x"FFFFFFFF_802E4002";
      trigger_stage3_exc(x"4", x"FFFFFFFF_80007000", x"FFFFFFFF_80006FFC", '0');
      check_cop0("G9 after_badv", REG_BADVADDR, x"FFFFFFFF_802E4002");
      check_cop0("G9 after_ehi",  REG_ENTRYHI,  x"C00000FF_802E4055");
      check_cop0("G9 after_ctx=0xffffffff80c01720", REG_CONTEXT, x"FFFFFFFF_80C01720");
      check_cop0("G9 after_xctx", REG_XCONTEXT, x"FFFFFFFF_FFC01720");

      -- Reverse direction: writing Context also updates XContext.PTEBase[63:33]
      cop0_write(REG_CONTEXT, x"12345678_9A800000");
      cop0_read(REG_XCONTEXT, rval);
      check_u("G9 Context write updates XContext.PTEBase[63:33]", rval(63 downto 33), unsigned'(31x"091A2B3C"));

      -- =======================================================================
      -- Group 10 (#59): Random decrement, 6-bit Wired masking, read-only
      -- Random masking, and early-read hazard after MTC0 Wired.
      -- =======================================================================
      reset_dut;
      -- reset_dut runs 1 post-reset tick with Wired=0, so Random decrements 31 -> 30
      check_cop0("G10 reset initializes Random=31 then decrements once to 30", REG_RANDOM, to_unsigned(30, 64));

      -- 10a. Full 6-bit Wired sweep (0..63): matches VR4300i RandomDecrement at +1, +16, +31, +100
      for w in 0 to 63 loop
         -- Include upper garbage bits to verify Wired masks to 6 bits
         cop0_write(REG_WIRED, x"FFFFFFFF_FFFFFC00" or to_unsigned(w, 64));
         check_cop0("G10a Wired 6-bit mask w=" & integer'image(w), REG_WIRED, to_unsigned(w, 64));
         -- 1 cycle after MTC0 Wired: Random resets to 31
         tick;
         check_cop0("G10a d=1 resets Random to 31 (w=" & integer'image(w) & ")", REG_RANDOM, to_unsigned(31, 64));
         -- Step 1..100 cycles and verify exact silicon values at 1, 16, 31, 100
         for step in 1 to 100 loop
            tick;
            if step = 1 or step = 16 or step = 31 or step = 100 then
               check_cop0("G10a Random after " & integer'image(step) & " (w=" & integer'image(w) & ")",
                          REG_RANDOM, sim_random(step, w));
            end if;
         end loop;
      end loop;

      -- 10b. Random is read-only (MTC0 Random updates COP0_LATCH but is ignored by Random)
      cop0_write(REG_WIRED, x"00000000_00000000");
      tick; -- Random <= 31
      tick; -- 30
      cop0_write(REG_RANDOM, x"FFFFFFFF_FFFFFFFF"); -- 29 (write ignored by Random)
      check_cop0("G10b MTC0 Random still latches COP0_LATCH", REG_UNUSED_7, x"FFFFFFFF_FFFFFFFF");
      tick; -- 28
      tick; -- 27
      check_cop0("G10b RandomMasking expects 27", REG_RANDOM, to_unsigned(27, 64));

      -- 10c. Early-read hazard after MTC0 Wired (d=0 continues old sequence; d=1 resets to 31)
      cop0_write(REG_WIRED, to_unsigned(20, 64));
      tick; -- 31
      for i in 1 to 10 loop
         tick;
      end loop;
      check_cop0("G10c RandomReadEarly start=21", REG_RANDOM, to_unsigned(21, 64));
      tick; -- 20
      tick; -- wraps at old Wired=20 -> 31
      tick; -- 30
      cop0_write(REG_WIRED, to_unsigned(5, 64)); -- d=0: decrements 30 -> 29 using old Wired
      check_cop0("G10c RandomReadEarly d=0 readback=29", REG_RANDOM, to_unsigned(29, 64));
      tick; -- d=1: resets to 31
      check_cop0("G10c RandomReadEarly d=1 readback=31", REG_RANDOM, to_unsigned(31, 64));
      tick; -- d=2: 30
      check_cop0("G10c RandomReadEarly d=2 readback=30", REG_RANDOM, to_unsigned(30, 64));

      -- 10d. Wrap-on-write-cycle: Random=old_Wired on MTC0 Wired cycle still wraps using old Wired
      cop0_write(REG_WIRED, to_unsigned(20, 64));
      tick; -- 31
      for i in 1 to 11 loop
         tick; -- reaches 20
      end loop;
      check_cop0("G10d Random at old Wired=20", REG_RANDOM, to_unsigned(20, 64));
      cop0_write(REG_WIRED, to_unsigned(5, 64)); -- old Wired=20 matches 20 -> wraps to 31 on d=0
      check_cop0("G10d wrap on MTC0 Wired cycle uses old Wired", REG_RANDOM, to_unsigned(31, 64));
      tick; -- d=1 resets to 31
      check_cop0("G10d d=1 resets to 31", REG_RANDOM, to_unsigned(31, 64));

      -- 10e. Stall freezes Random and pending Wired->Random reset; back-to-back MTC0 Wired
      cop0_write(REG_WIRED, to_unsigned(5, 64));
      tick; -- 31
      tick; -- 30
      tick; -- 29
      cop0_write(REG_WIRED, to_unsigned(10, 64)); -- d=0: 28, pending reset=1
      check_cop0("G10e pre-stall d=0=28", REG_RANDOM, to_unsigned(28, 64));
      stall <= "00100";
      tick;
      tick;
      check_cop0("G10e stalled Random stays 28", REG_RANDOM, to_unsigned(28, 64));
      stall <= (others => '0');
      tick; -- first unstalled cycle applies reset to 31
      check_cop0("G10e first unstalled cycle resets Random to 31", REG_RANDOM, to_unsigned(31, 64));

      -- Back-to-back MTC0 Wired: second write keeps pending reset active for 1 more cycle
      cop0_write(REG_WIRED, to_unsigned(10, 64));
      cop0_write(REG_WIRED, to_unsigned(25, 64)); -- consumes first reset (31), arms second reset
      check_cop0("G10e back-to-back after 2nd write=31", REG_RANDOM, to_unsigned(31, 64));
      tick; -- consumes second reset (still 31)
      check_cop0("G10e back-to-back d=1 after 2nd write=31", REG_RANDOM, to_unsigned(31, 64));
      for i in 1 to 7 loop
         tick; -- 30, 29, 28, 27, 26, 25, wrap->31
      end loop;
      check_cop0("G10e back-to-back wraps at 2nd Wired=25", REG_RANDOM, to_unsigned(31, 64));

      -- =======================================================================
      -- Group 11 (#59): MTC0/MFC0 Count hazard — 3 readbacks return V+0,
      -- 4th returns V+1 (wrapping), then +1 every 2 cycles.
      -- =======================================================================
      reset_dut;
      for i in COUNT_HAZARD_VALS'range loop
         cval  := COUNT_HAZARD_VALS(i);
         cnext := cval + 1;
         cop0_write(REG_COUNT, x"DEADBEEF" & cval);
         check_cop0("G11 out0 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & cval);
         tick;
         check_cop0("G11 out1 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & cval);
         tick;
         check_cop0("G11 out2 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & cval);
         tick;
         check_cop0("G11 out3 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & cnext);
         tick;
         check_cop0("G11 out4 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & cnext);
         tick;
         check_cop0("G11 out5 (val=" & to_hstring(cval) & ")", REG_COUNT, x"00000000" & (cnext + 1));
      end loop;

      -- Back-to-back MTC0 Count preserves 1-cycle freeze from second write
      cop0_write(REG_COUNT, x"00000000_00000010");
      cop0_write(REG_COUNT, x"00000000_00000020");
      check_cop0("G11 back-to-back out0=0x20", REG_COUNT, x"00000000_00000020");
      tick;
      check_cop0("G11 back-to-back out1=0x20", REG_COUNT, x"00000000_00000020");
      tick;
      check_cop0("G11 back-to-back out2=0x20", REG_COUNT, x"00000000_00000020");
      tick;
      check_cop0("G11 back-to-back out3=0x21", REG_COUNT, x"00000000_00000021");

      -- =======================================================================
      -- Group 12 (#59): Compare interrupt signaling & clear timing (including
      -- single-check-per-tick semantics).
      -- =======================================================================
      reset_dut;
      -- Enable IM7 + IE (EXL=0, ERL=0) so irqTrigger mirrors Cause.IP7
      cop0_write(REG_STATUS,  x"00000000_00008001");
      cop0_write(REG_COMPARE, x"00000000_00000105");
      cop0_write(REG_COUNT,   x"00000000_00000100");

      -- 12a. IP7 stays 0 while Count < Compare, then asserts on the EXACT cycle Count reaches Compare
      -- Cycle budget from MTC0 Count=0x100: 1 freeze tick + 2*5 ticks = 11 ticks to reach 0x105.0
      for cyc in 1 to 10 loop
         check_ip7("G12a IP7=0 before match cyc=" & integer'image(cyc), '0');
         check_bit("G12a irqTrigger=0 before match cyc=" & integer'image(cyc), irqTrigger, '0');
         tick;
      end loop;
      check_cop0("G12a Count=0x104 before transition edge", REG_COUNT, x"00000000_00000104");
      check_ip7("G12a IP7=0 at 0x104.1", '0');
      tick; -- transitions 0x104.1 -> 0x105.0
      check_cop0("G12a Count=0x105 on transition edge", REG_COUNT, x"00000000_00000105");
      check_ip7("G12a IP7=1 simultaneously with Count=0x105", '1');
      check_bit("G12a irqTrigger=1 when IP7=1 and unmasked", irqTrigger, '1');

      -- 12b. Single-check-per-tick: clearing IP7 via MTC0 Compare=0x105 while Count is still 0x105.0
      -- must NOT spuriously re-trigger on the second half-cycle (0x105.1 -> 0x106.0)
      cop0_write(REG_COMPARE, x"00000000_00000105");
      check_ip7("G12b IP7 cleared immediately by MTC0 Compare", '0');
      check_bit("G12b irqTrigger cleared immediately", irqTrigger, '0');
      check_cop0("G12b Count still 0x105 (second half-cycle)", REG_COUNT, x"00000000_00000105");
      tick; -- 0x105.1 -> 0x106.0
      check_cop0("G12b Count advanced to 0x106", REG_COUNT, x"00000000_00000106");
      check_ip7("G12b IP7 stays 0 after second half-cycle (single-check-per-tick)", '0');

      -- Clearing on the exact match cycle (0x109.1 -> 0x10A.0 while writing Compare=0x10A)
      cop0_write(REG_COMPARE, x"00000000_0000010A");
      cop0_write(REG_COUNT,   x"00000000_00000109");
      tick; -- freeze
      tick; -- 0x109.1
      cop0_write(REG_COMPARE, x"00000000_0000010A"); -- simultaneous with 0x109.1 -> 0x10A.0
      check_cop0("G12b exact-cycle Count=0x10A", REG_COUNT, x"00000000_0000010A");
      check_ip7("G12b exact-cycle MTC0 Compare clears IP7", '0');
      tick; -- 0x10A.0 -> 0x10A.1
      check_ip7("G12b exact-cycle IP7 stays 0 on second half-cycle", '0');
      tick; -- 0x10A.1 -> 0x10B.0
      check_ip7("G12b exact-cycle IP7 stays 0 after passing 0x10A", '0');

      -- 12c. Compare in the past does not fire
      cop0_write(REG_COMPARE, x"00000000_00000100");
      for i in 1 to 20 loop
         tick;
         check_ip7("G12c Compare in past keeps IP7=0", '0');
      end loop;

      -- 12d. 32-bit wraparound (0xFFFFFFFF -> 0x00000000) matches Compare=0
      cop0_write(REG_COMPARE, x"00000000_00000000");
      cop0_write(REG_COUNT,   x"00000000_FFFFFFFE");
      tick; -- freeze (0xFFFFFFFE.0)
      tick; -- 0xFFFFFFFE.1
      tick; -- 0xFFFFFFFF.0
      tick; -- 0xFFFFFFFF.1
      check_ip7("G12d IP7=0 at 0xFFFFFFFF.1", '0');
      tick; -- wraps 0xFFFFFFFF.1 -> 0x00000000.0
      check_cop0("G12d Count wrapped to 0", REG_COUNT, x"00000000_00000000");
      check_ip7("G12d IP7=1 on wraparound match Compare=0", '1');

      -- 12e. Simultaneous MTC0 Count suppresses false Compare match on old Count transition
      cop0_write(REG_COMPARE, x"00000000_00000201");
      cop0_write(REG_COUNT,   x"00000000_00000200");
      tick; -- freeze (0x200.0)
      tick; -- 0x200.1 (next tick would cross 0x201)
      cop0_write(REG_COUNT,   x"00000000_00000010");
      check_cop0("G12e Count overwritten to 0x10", REG_COUNT, x"00000000_00000010");
      check_ip7("G12e simultaneous MTC0 Count does not fire Compare=0x201", '0');

      -- =======================================================================
      -- Group 13 (#62): SoftwareInterrupt1 (Cause.IP0 / Cause.IP1) write-to-take
      -- hazard timing and Stage-4 COP0 write forwarding into irqTrigger.
      -- =======================================================================
      reset_dut;

      -- 13a. Stage-4 MTC0 Cause forwarding for IP0 (0x100), IP1 (0x200), and IP0|IP1 (0x300):
      --      irqTrigger asserts on the committing Stage-4 cycle (so Stage 2 interrupts the
      --      2nd instruction after MTC0 Cause, matching VR4300i silicon), respects IM0/IM1
      --      and IE/EXL/ERL masking, and is gated on cop0WriteActive.
      for sw_bit in 0 to 1 loop
         sw_mask := shift_left(to_unsigned(16#100#, 64), sw_bit);
         cop0_write(REG_CAUSE,  x"00000000_00000000");
         cop0_write(REG_STATUS, x"00000000_24000001" or sw_mask); -- matching IM + IE
         check_bit("G13a pre-write irqTrigger=0 sw=" & integer'image(sw_bit), irqTrigger, '0');

         -- Drive Stage-4 MTC0 Cause (not yet clocked): irqTrigger must assert immediately
         drive_cop0_write(REG_CAUSE, sw_mask);
         check_bit("G13a Stage-4 forwarding irqTrigger=1 sw=" & integer'image(sw_bit), irqTrigger, '1');

         -- Gating checks: executeNew=0 or stall4Masked/=0 must suppress forwarding
         executeNew <= '0';
         settle;
         check_bit("G13a executeNew=0 suppresses forwarding sw=" & integer'image(sw_bit), irqTrigger, '0');
         executeNew   <= '1';
         stall4Masked <= "00001";
         settle;
         check_bit("G13a stall4Masked/=0 suppresses forwarding sw=" & integer'image(sw_bit), irqTrigger, '0');
         stall4Masked <= (others => '0');
         settle;
         check_bit("G13a restored active write irqTrigger=1 sw=" & integer'image(sw_bit), irqTrigger, '1');

         -- Commit write while Stage 2 latches decode_irq for addr0 (2nd instruction after MTC0)
         tick;
         clear_cop0_write;
         pcOld1     <= x"FFFFFFFF_80004048";
         decode_irq <= '1';
         tick; -- cpu_cop0 accepts decode_irq -> exception=1, EXL=1, ExcCode=0
         decode_irq <= '0';
         check_bit("G13a exception raised on addr0 sw=" & integer'image(sw_bit), exception, '1');
         tick; -- commits EPC=addr0, Cause.BD=0
         settle;
         check_cop0("G13a EPC=addr0 sw=" & integer'image(sw_bit), REG_EPC, x"FFFFFFFF_80004048");
         cop0_read(REG_CAUSE, rval);
         check_u("G13a Cause.ExcCode=Int(0) sw=" & integer'image(sw_bit), rval(6 downto 2), "00000");
         check_u("G13a Cause.IP preserved sw=" & integer'image(sw_bit), rval(9 downto 8), sw_mask(9 downto 8));
         check_bit("G13a Cause.BD=0 sw=" & integer'image(sw_bit), rval(31), '0');
         cop0_read(REG_STATUS, rval);
         check_bit("G13a Status.EXL=1 sw=" & integer'image(sw_bit), rval(1), '1');

         -- 13b. Back-to-back Stage-4 enable-then-disable forwarding (mtc0 fire, $13; mtc0 dontfire, $13):
         --      Unit-level check of cpu_cop0's two consecutive Stage-4 writes with decode_irq held 0
         --      (modeling cpu.vhd suppressing Stage-2 IRQ sampling on cycle 0 while dontfire is in
         --      Stage 3). On cycle 1, dontfire moves directly into Stage 4 and its forwarded write
         --      must drop irqTrigger=0 before the clock edge so no exception/EPC update occurs.
         cop0_write(REG_CAUSE,  x"00000000_00000000");
         cop0_write(REG_EPC,    x"FFFFFFFF_80005550");
         cop0_write(REG_STATUS, x"00000000_24000001" or sw_mask);
         check_bit("G13b pre-fire irqTrigger=0 sw=" & integer'image(sw_bit), irqTrigger, '0');
         drive_cop0_write(REG_CAUSE, sw_mask); -- Cycle 0: fire in Stage 4 (decode_irq held 0)
         check_bit("G13b fire-cycle irqTrigger=1 sw=" & integer'image(sw_bit), irqTrigger, '1');
         tick; -- commits Cause.IP <= sw_mask with decode_irq=0
         drive_cop0_write(REG_CAUSE, x"00000000_00000000"); -- Cycle 1: dontfire immediately in Stage 4
         check_bit("G13b back-to-back clear drops irqTrigger=0 sw=" & integer'image(sw_bit), irqTrigger, '0');
         tick; -- commits Cause.IP <= 0 with decode_irq=0
         clear_cop0_write;
         check_bit("G13b no exception raised sw=" & integer'image(sw_bit), exception, '0');
         check_bit("G13b post-clear irqTrigger=0 sw=" & integer'image(sw_bit), irqTrigger, '0');
         check_cop0("G13b EPC untouched sw=" & integer'image(sw_bit), REG_EPC, x"FFFFFFFF_80005550");
         cop0_read(REG_STATUS, rval);
         check_bit("G13b Status.EXL stays 0 sw=" & integer'image(sw_bit), rval(1), '0');
         cop0_read(REG_CAUSE, rval);
         check_u("G13b Cause.IP cleared sw=" & integer'image(sw_bit), rval(9 downto 8), "00");
      end loop;

      -- Cross-masking & Status gating checks (IM0 vs IP1, IM1 vs IP0, IE=0, EXL=1, ERL=1, exceptionStage1=1)
      cop0_write(REG_CAUSE,  x"00000000_00000000");
      cop0_write(REG_STATUS, x"00000000_24000101"); -- IM0=1, IM1=0, IE=1
      drive_cop0_write(REG_CAUSE, x"00000000_00000200"); -- IP1=1 (masked)
      check_bit("G13a IP1 masked by IM0-only keeps irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_CAUSE, x"00000000_00000300"); -- IP0|IP1 (IP0 unmasked)
      check_bit("G13a IP0|IP1 with IM0=1 asserts irqTrigger=1", irqTrigger, '1');
      clear_cop0_write;

      cop0_write(REG_STATUS, x"00000000_24000201"); -- IM0=0, IM1=1, IE=1
      drive_cop0_write(REG_CAUSE, x"00000000_00000100"); -- IP0=1 (masked)
      check_bit("G13a IP0 masked by IM1-only keeps irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_CAUSE, x"00000000_00000300"); -- IP0|IP1 (IP1 unmasked)
      check_bit("G13a IP0|IP1 with IM1=1 asserts irqTrigger=1", irqTrigger, '1');
      clear_cop0_write;

      cop0_write(REG_STATUS, x"00000000_24000300"); -- IE=0
      drive_cop0_write(REG_CAUSE, x"00000000_00000300");
      check_bit("G13a IE=0 suppresses forwarded SWI", irqTrigger, '0');
      clear_cop0_write;

      cop0_write(REG_STATUS, x"00000000_24000303"); -- EXL=1
      drive_cop0_write(REG_CAUSE, x"00000000_00000300");
      check_bit("G13a EXL=1 suppresses forwarded SWI", irqTrigger, '0');
      clear_cop0_write;

      cop0_write(REG_STATUS, x"00000000_24000305"); -- ERL=1
      drive_cop0_write(REG_CAUSE, x"00000000_00000300");
      check_bit("G13a ERL=1 suppresses forwarded SWI", irqTrigger, '0');
      clear_cop0_write;

      -- exceptionStage1=1 suppresses forwarded SWI
      cop0_write(REG_STATUS, x"00000000_24000301"); -- IE=1, IM0=1, IM1=1
      fetchAdEL       <= '1';
      fetchPC         <= x"FFFFFFFF_80000002";
      TLB_instrAddrIn <= x"FFFFFFFF_80000002";
      tick;
      fetchAdEL       <= '0';
      settle;
      check_bit("G13a exceptionStage1=1 latched", exceptionStage1, '1');
      drive_cop0_write(REG_CAUSE, x"00000000_00000300");
      check_bit("G13a exceptionStage1=1 suppresses forwarded SWI", irqTrigger, '0');
      clear_cop0_write;
      stage1Cancel <= '1';
      tick;
      stage1Cancel <= '0';
      tick;

      -- 13c. Stage-4 MTC0 Status & MTC0 Compare forwarding, plus unrelated MTC0 transparency
      -- Masked/disabled IP1 -> MTC0 Status enabling IM1+IE asserts irqTrigger on the write cycle
      cop0_write(REG_STATUS, x"00000000_24000001"); -- IE=1, IM1=0
      cop0_write(REG_CAUSE,  x"00000000_00000200"); -- IP1=1 (masked)
      check_bit("G13c masked IP1 keeps irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_STATUS, x"00000000_24000201"); -- unmask IM1=1
      check_bit("G13c Stage-4 MTC0 Status unmask asserts irqTrigger=1", irqTrigger, '1');
      tick;
      clear_cop0_write;
      check_bit("G13c post-unmask irqTrigger=1", irqTrigger, '1');

      -- Unrelated Stage-4 MTC0 (e.g. EPC) must NOT mask an already-pending SWI
      drive_cop0_write(REG_EPC, x"FFFFFFFF_80009000");
      check_bit("G13c unrelated MTC0 EPC keeps irqTrigger=1", irqTrigger, '1');
      clear_cop0_write;

      -- Pending IP1 -> Stage-4 MTC0 Status disabling IE, setting EXL, setting ERL, or masking IM1
      -- must immediately drop irqTrigger=0 on the write cycle
      drive_cop0_write(REG_STATUS, x"00000000_24000200"); -- IE=0
      check_bit("G13c Stage-4 MTC0 Status IE=0 drops irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_STATUS, x"00000000_24000203"); -- EXL=1
      check_bit("G13c Stage-4 MTC0 Status EXL=1 drops irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_STATUS, x"00000000_24000205"); -- ERL=1
      check_bit("G13c Stage-4 MTC0 Status ERL=1 drops irqTrigger=0", irqTrigger, '0');
      drive_cop0_write(REG_STATUS, x"00000000_24000001"); -- IM1=0
      check_bit("G13c Stage-4 MTC0 Status IM1=0 drops irqTrigger=0", irqTrigger, '0');
      clear_cop0_write;

      -- Pending IP7 (Compare match) -> Stage-4 MTC0 Compare immediately drops irqTrigger=0
      cop0_write(REG_CAUSE,   x"00000000_00000000");
      cop0_write(REG_STATUS,  x"00000000_00008001"); -- IM7=1, IE=1
      cop0_write(REG_COMPARE, x"00000000_00000301");
      cop0_write(REG_COUNT,   x"00000000_00000300");
      tick; -- freeze
      tick; -- 0x300.1
      tick; -- 0x301.0 -> IP7=1
      check_bit("G13c Compare match asserts irqTrigger=1", irqTrigger, '1');
      drive_cop0_write(REG_COMPARE, x"00000000_00000400");
      check_bit("G13c Stage-4 MTC0 Compare clears irqTrigger=0 immediately", irqTrigger, '0');
      tick;
      clear_cop0_write;
      check_bit("G13c post-Compare-write irqTrigger=0", irqTrigger, '0');

      report "tb_cpu_cop0: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
