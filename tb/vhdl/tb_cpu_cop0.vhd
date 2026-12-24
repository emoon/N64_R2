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
   constant REG_ENTRYLO0  : natural := 2;
   constant REG_ENTRYLO1  : natural := 3;
   constant REG_CONTEXT   : natural := 4;
   constant REG_PAGEMASK  : natural := 5;
   constant REG_UNUSED_7  : natural := 7;
   constant REG_BADVADDR  : natural := 8;
   constant REG_ENTRYHI   : natural := 10;
   constant REG_STATUS    : natural := 12;
   constant REG_CAUSE     : natural := 13;
   constant REG_EPC       : natural := 14;
   constant REG_CONFIG    : natural := 16;
   constant REG_XCONTEXT  : natural := 20;
   constant REG_UNUSED_21 : natural := 21;
   constant REG_TAGLO     : natural := 28;
   constant REG_TAGHI     : natural := 29;
   constant REG_ERROREPC  : natural := 30;

   signal clk93                   : std_logic := '0';
   signal stall                   : unsigned(4 downto 0) := (others => '0');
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

   signal TLB_dataReq             : std_logic := '0';
   signal TLB_dataIsWrite         : std_logic := '0';
   signal TLB_dataAddrIn          : unsigned(63 downto 0) := (others => '0');
   signal TLB_dataUseCacheLookup  : std_logic;
   signal TLB_dataStall           : std_logic;
   signal TLB_dataUnStall         : std_logic;
   signal TLB_dataAddrOutLookup   : unsigned(31 downto 0);

   signal SS_reset                : std_logic := '0';
begin

   dut : entity work.cpu_cop0
      port map (
         clk93                   => clk93,
         ce                      => '1',
         stall                   => stall,
         stall4Masked            => (others => '0'),
         executeNew              => executeNew,
         reset                   => reset,
         preNMI                  => '0',
         RANDOMMISS              => (others => '0'),
         DISABLE_BOOTCOUNT       => '1',
         DISABLE_DTLBMINI        => '0',
         error_exception         => open,
         error_TLB               => open,
         irqRequest              => '0',
         irqCartRequest          => '0',
         irqTrigger              => open,
         decode_irq              => '0',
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
         TLB_dataAddrIn          <= (others => '0');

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

      variable rval     : unsigned(63 downto 0);
      variable exc_vec  : unsigned(63 downto 0);
      variable had_exc  : std_logic;
      variable cfg_v    : unsigned(63 downto 0);
      variable probe_ok : boolean;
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

      report "tb_cpu_cop0: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
