-- End-to-end CPU regression testbench for #54 TLB & COP0 hwtest v2 fixes:
--   1. COP0_ADEL_SIDE_EFFECTS: shared Context/XContext PTEBase on DMTC0 + AdEL
--      (before_ctx=0xFFFFFFFF80800000, after_ctx=0xFFFFFFFF80C01720, after_ehi=0xC00000FF802E4055)
--   2. TLB_SUPERPAGE_PFN_OR: 16 KiB superpage with unaligned PFN (base+1) loads
--      v0..v3=0x50000000..3 and ctrl_odd=0x50000000 while TLBR keeps raw PFN
--   3. COP0_WATCH_LO_HI: WatchLo/WatchHi masks, r_on_w=NONE, w_on_w=Watch (store
--      suppressed), w_on_r=NONE, r0_on_r=Watch (load suppressed), r4_on_r=Watch,
--      hi_probe=Watch (WatchHi ignored), exl1_postpone=(Watch, 1), and TLB-mapped Watch
--   4. TLB_DUPLICATE_TS: duplicate TLBWI leaves Status.TS=0, TLBP returns Index=1
--      with Status.TS=1, and MTC0 Status cannot clear Status.TS

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;

entity tb_cpu_watch_tlb is
end entity tb_cpu_watch_tlb;

architecture sim of tb_cpu_watch_tlb is
   constant REG_INDEX    : natural := 0;
   constant REG_ENTRYLO0 : natural := 2;
   constant REG_ENTRYLO1 : natural := 3;
   constant REG_CONTEXT  : natural := 4;
   constant REG_PAGEMASK : natural := 5;
   constant REG_ENTRYHI  : natural := 10;
   constant REG_STATUS   : natural := 12;
   constant REG_CAUSE    : natural := 13;
   constant REG_EPC      : natural := 14;
   constant REG_WATCHLO  : natural := 18;
   constant REG_WATCHHI  : natural := 19;
   constant REG_XCONTEXT : natural := 20;

   constant EXC_ADEL  : unsigned(4 downto 0) := "00100"; -- 4
   constant EXC_WATCH : unsigned(4 downto 0) := "10111"; -- 23

   signal cpu_clk       : std_logic := '0';
   signal cpu_reset     : std_logic := '1';
   signal cpu_ss_reset  : std_logic := '1';
   signal cpu_mem_req   : std_logic;
   signal cpu_mem_rnw   : std_logic;
   signal cpu_mem_addr  : unsigned(31 downto 0);
   signal cpu_mem_wdata : std_logic_vector(63 downto 0);
   signal cpu_mem_rdata : std_logic_vector(63 downto 0) := (others => '0');
   signal cpu_mem_done  : std_logic := '0';

   -- Boot/exception ROM at physical 0x1FC00000..0x1FC007FC (512 words; BEV=1 handler at 0xBFC00380)
   type rom_array_t is array (0 to 511) of unsigned(31 downto 0);
   signal boot_rom : rom_array_t := (others => (others => '0'));

   -- Result mailbox (32 words at PA 0x0000_0100..0x0000_017C) + Watch scratch pair at 0x0028_B000/4
   type res_array_t is array (0 to 31) of unsigned(31 downto 0);
   signal res_words  : res_array_t := (others => (others => '0'));
   signal res_seen   : std_logic_vector(31 downto 0) := (others => '0');
   signal mem_clear  : std_logic := '0';
   signal watch_ram0 : unsigned(31 downto 0) := x"CAFE0000";
   signal watch_ram1 : unsigned(31 downto 0) := x"CAFE0001";

   constant MIPS_NOP   : unsigned(31 downto 0) := x"00000000";
   constant MIPS_TLBR  : unsigned(31 downto 0) := x"42000001";
   constant MIPS_TLBWI : unsigned(31 downto 0) := x"42000002";
   constant MIPS_TLBP  : unsigned(31 downto 0) := x"42000008";
   constant MIPS_ERET  : unsigned(31 downto 0) := x"42000018";
   constant MIPS_SPIN  : unsigned(31 downto 0) := x"1000FFFF";

   function mips_lui(rt : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return "001111" & "00000" & to_unsigned(rt, 5) & imm;
   end function;

   function mips_ori(rt, rs : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return "001101" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & imm;
   end function;

   function mips_addiu(rt, rs : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return "001001" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & imm;
   end function;

   function mips_sll(rd, rt : natural; sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "000000";
   end function;

   function mips_addu(rd, rs, rt : natural) return unsigned is
   begin
      return "000000" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & to_unsigned(rd, 5) & "00000" & "100001";
   end function;

   function mips_dsrl32(rd, rt : natural; sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "111110";
   end function;

   function mips_mfc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_dmfc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00001" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_mtc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00100" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_dmtc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00101" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_lw(rt, base : natural; off : unsigned(15 downto 0)) return unsigned is
   begin
      return "100011" & to_unsigned(base, 5) & to_unsigned(rt, 5) & off;
   end function;

   function mips_sw(rt, base : natural; off : unsigned(15 downto 0)) return unsigned is
   begin
      return "101011" & to_unsigned(base, 5) & to_unsigned(rt, 5) & off;
   end function;
begin

   dut_cpu : entity work.cpu
      port map (
         clk1x             => cpu_clk,
         clk93             => cpu_clk,
         clk2x             => cpu_clk,
         ce_1x             => '1',
         ce_93             => '1',
         reset_1x          => cpu_reset,
         reset_93          => cpu_reset,
         preNMI            => '0',
         INSTRCACHEON      => '0',
         DATACACHEON       => '0',
         DATACACHESLOW     => "0000",
         DATACACHEFORCEWEB => '0',
         DATACACHETLBON    => '0',
         RANDOMMISS        => (others => '0'),
         DISABLE_BOOTCOUNT => '1',
         DISABLE_DTLBMINI  => '0',
         irqRequest        => '0',
         irqCartRequest    => '0',
         cpuPaused         => '0',
         error_instr       => open,
         error_stall       => open,
         error_FPU         => open,
         error_exception   => open,
         error_fifo        => open,
         error_TLB         => open,
         mem_request       => cpu_mem_req,
         mem_rnw           => cpu_mem_rnw,
         mem_address       => cpu_mem_addr,
         mem_req64         => open,
         mem_size          => open,
         mem_writeMask     => open,
         mem_dataWrite     => cpu_mem_wdata,
         mem_dataRead      => cpu_mem_rdata,
         mem_done          => cpu_mem_done,
         rdram_granted2x   => '0',
         rdram_done        => '0',
         ddr3_DOUT         => (others => '0'),
         ddr3_DOUT_READY   => '0',
         ram_done          => '0',
         ram_rnw           => '1',
         ram_dataRead      => (others => '0'),
         cpu_done          => open,
         cpu_export        => open,
         SS_reset          => cpu_ss_reset,
         loading_savestate => '0',
         SS_DataWrite      => (others => '0'),
         SS_Adr            => (others => '0'),
         SS_wren_CPU       => '0',
         SS_rden_CPU       => '0',
         SS_DataRead_CPU   => open,
         SS_idle           => open,
         debug_pc          => open
      );

   bus_responder : process (cpu_clk)
      variable delay_cnt  : natural range 0 to 3 := 0;
      variable pending    : boolean := false;
      variable pend_rnw   : std_logic := '1';
      variable pend_addr  : unsigned(31 downto 0) := (others => '0');
      variable pend_wdata : std_logic_vector(31 downto 0) := (others => '0');
      variable word_be    : unsigned(31 downto 0);
      variable page_idx   : unsigned(2 downto 0);
      variable idx        : natural;
   begin
      if rising_edge(cpu_clk) then
         cpu_mem_done <= '0';

         if mem_clear = '1' then
            res_words  <= (others => (others => '0'));
            res_seen   <= (others => '0');
            watch_ram0 <= x"CAFE0000";
            watch_ram1 <= x"CAFE0001";
         end if;

         if cpu_reset = '1' then
            pending   := false;
            delay_cnt := 0;
         else
            if cpu_mem_req = '1' then
               pending    := true;
               delay_cnt  := 3;
               pend_rnw   := cpu_mem_rnw;
               pend_addr  := cpu_mem_addr;
               pend_wdata := cpu_mem_wdata(31 downto 0);
            elsif pending then
               if delay_cnt > 1 then
                  delay_cnt := delay_cnt - 1;
               else
                  pending      := false;
                  cpu_mem_done <= '1';
                  if pend_rnw = '1' then
                     if pend_addr >= x"1FC00000" and pend_addr < x"1FC00800" then
                        word_be := boot_rom(to_integer(pend_addr(10 downto 2)));
                     elsif pend_addr >= x"00280000" and pend_addr < x"00288000" and pend_addr(11 downto 0) = x"000" then
                        page_idx := pend_addr(14 downto 12);
                        word_be  := x"5000000" & ('0' & page_idx);
                     elsif pend_addr = x"0028B000" then
                        word_be := watch_ram0;
                     elsif pend_addr = x"0028B004" then
                        word_be := watch_ram1;
                     else
                        word_be := MIPS_NOP;
                     end if;
                     cpu_mem_rdata <= x"00000000" & std_logic_vector(byteswap32(word_be));
                  else
                     if pend_addr >= x"00000100" and pend_addr < x"00000180" then
                        idx := to_integer(pend_addr(6 downto 2));
                        res_words(idx) <= byteswap32(unsigned(pend_wdata));
                        res_seen(idx)  <= '1';
                     elsif pend_addr = x"0028B000" then
                        watch_ram0 <= byteswap32(unsigned(pend_wdata));
                     elsif pend_addr = x"0028B004" then
                        watch_ram1 <= byteswap32(unsigned(pend_wdata));
                     end if;
                  end if;
               end if;
            end if;
         end if;
      end if;
   end process;

   stim : process
      procedure tick is
      begin
         cpu_clk <= '0';
         wait for 5 ns;
         cpu_clk <= '1';
         wait for 5 ns;
      end procedure;

      procedure reset_cpu is
      begin
         mem_clear    <= '1';
         cpu_ss_reset <= '1';
         cpu_reset    <= '1';
         tick;
         tick;
         mem_clear    <= '0';
         cpu_ss_reset <= '0';
         for i in 1 to 34 loop
            tick;
         end loop;
         cpu_reset <= '0';
      end procedure;

      procedure wait_done(slot : natural; label_str : string) is
         variable done : boolean := false;
      begin
         for cyc in 1 to 15000 loop
            tick;
            if res_seen(slot) = '1' then
               done := true;
               exit;
            end if;
         end loop;
         assert done
            report label_str & ": timed out waiting for result slot " & integer'image(slot)
            severity failure;
      end procedure;

      procedure check_u(label_str : string; actual : unsigned; expected : unsigned) is
      begin
         assert actual = expected
            report label_str & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(actual)
            severity error;
      end procedure;

      procedure emit(idx : inout natural; insn : unsigned(31 downto 0)) is
      begin
         boot_rom(idx) <= insn;
         idx := idx + 1;
      end procedure;

      procedure emit_nops(idx : inout natural; n : natural) is
      begin
         for i in 1 to n loop
            emit(idx, MIPS_NOP);
         end loop;
      end procedure;

      procedure emit_prologue(idx : inout natural) is
      begin
         -- $k0 (26) = 0xA0000100 (result mailbox), Status = BEV=1 (0x00400000, EXL=0, ERL=0)
         emit(idx, mips_lui(26, x"A000"));
         emit(idx, mips_ori(26, 26, x"0100"));
         emit(idx, mips_lui(8, x"0040"));
         emit(idx, mips_mtc0(8, REG_STATUS));
         emit_nops(idx, 2);
      end procedure;

      procedure emit_mtc0_u32(idx : inout natural; cop0_reg : natural; val : unsigned(31 downto 0); nops_after : natural := 2) is
      begin
         emit(idx, mips_lui(8, val(31 downto 16)));
         if val(15 downto 0) /= x"0000" then
            emit(idx, mips_ori(8, 8, val(15 downto 0)));
         end if;
         emit(idx, mips_mtc0(8, cop0_reg));
         emit_nops(idx, nops_after);
      end procedure;

      procedure emit_store_cop0_u64(idx : inout natural; tmp : natural; cop0_reg : natural; slot_lo : natural) is
      begin
         emit(idx, mips_dmfc0(tmp, cop0_reg));
         emit(idx, mips_sw(tmp, 26, to_unsigned(slot_lo * 4, 16)));
         emit(idx, mips_dsrl32(tmp, tmp, 0));
         emit(idx, mips_sw(tmp, 26, to_unsigned((slot_lo + 1) * 4, 16)));
      end procedure;

      variable p : natural;
      variable h : natural;
   begin
      -- =======================================================================
      -- Test 1: COP0_ADEL_SIDE_EFFECTS (exact hwtest sequence)
      -- =======================================================================
      boot_rom <= (others => MIPS_NOP);
      p := 0;
      emit_prologue(p);
      emit(p, mips_lui(8, x"1234"));
      emit(p, mips_ori(8, 8, x"A055"));
      emit(p, mips_dmtc0(8, REG_ENTRYHI));
      emit(p, MIPS_NOP);
      emit(p, mips_lui(8, x"8055"));
      emit(p, mips_dmtc0(8, REG_CONTEXT));
      emit(p, MIPS_NOP);
      emit(p, mips_lui(8, x"80AA"));
      emit(p, mips_dmtc0(8, REG_XCONTEXT));
      emit_nops(p, 2);
      emit_store_cop0_u64(p, 9, REG_CONTEXT, 0); -- slots 0..1 = before_ctx
      emit(p, mips_lui(11, x"802E"));
      emit(p, mips_ori(11, 11, x"4002"));
      emit(p, mips_lw(0, 11, x"0000"));          -- AdEL at 0xFFFFFFFF802E4002
      emit(p, MIPS_SPIN);

      h := 16#0E0#;
      emit(h, mips_mfc0(27, REG_CAUSE));
      emit(h, mips_sw(27, 26, x"0008"));         -- slot 2 = Cause
      emit_store_cop0_u64(h, 27, REG_CONTEXT, 3); -- slots 3..4 = after_ctx
      emit_store_cop0_u64(h, 27, REG_ENTRYHI, 5); -- slots 5..6 = after_ehi
      emit(h, MIPS_SPIN);

      reset_cpu;
      wait_done(6, "T1 COP0_ADEL_SIDE_EFFECTS");
      check_u("T1 Cause.ExcCode=AdEL", res_words(2)(6 downto 2), EXC_ADEL);
      check_u("T1 before_ctx=0xFFFFFFFF80800000", res_words(1) & res_words(0), x"FFFFFFFF80800000");
      check_u("T1 after_ctx=0xFFFFFFFF80C01720",  res_words(4) & res_words(3), x"FFFFFFFF80C01720");
      check_u("T1 after_ehi=0xC00000FF802E4055",  res_words(6) & res_words(5), x"C00000FF802E4055");

      -- =======================================================================
      -- Test 2: TLB_SUPERPAGE_PFN_OR + TLB_DUPLICATE_TS end-to-end
      -- =======================================================================
      boot_rom <= (others => MIPS_NOP);
      p := 0;
      emit_prologue(p);

      -- Map entry 0: 16 KiB superpage at 0x0010_0000, el0 PFN=0x281 (0xA057), el1 PFN=0x280 (0xA017)
      emit(p, mips_mtc0(0, REG_INDEX));
      emit(p, mips_ori(8, 0, x"6000"));
      emit(p, mips_mtc0(8, REG_PAGEMASK));
      emit(p, mips_lui(8, x"0010"));
      emit(p, mips_dmtc0(8, REG_ENTRYHI));
      emit(p, mips_ori(8, 0, x"A057"));
      emit(p, mips_mtc0(8, REG_ENTRYLO0));
      emit(p, mips_ori(8, 0, x"A017"));
      emit(p, mips_mtc0(8, REG_ENTRYLO1));
      emit_nops(p, 2);
      emit(p, MIPS_TLBWI);
      emit_nops(p, 2);

      -- Clobber EntryLo0, TLBR back -> slot 0 = el0_pfn_rb
      emit(p, mips_mtc0(0, REG_ENTRYLO0));
      emit(p, MIPS_NOP);
      emit(p, MIPS_TLBR);
      emit(p, MIPS_NOP);
      emit(p, mips_mfc0(9, REG_ENTRYLO0));
      emit(p, mips_sw(9, 26, x"0000"));

      -- Load v0..v3 and ctrl_odd from 0x0010_0000..0x0010_4000 -> slots 1..5
      emit(p, mips_lui(12, x"0010"));
      for k in 0 to 4 loop
         emit(p, mips_lw(13, 12, to_unsigned(k * 16#1000#, 16)));
         emit(p, mips_sw(13, 26, to_unsigned((k + 1) * 4, 16)));
      end loop;

      -- Duplicate TLB entry test: write entry 0 & entry 1 for VA 0x0012_0000 (4 KiB)
      emit(p, mips_mtc0(0, REG_PAGEMASK));
      emit(p, mips_lui(8, x"0012"));
      emit(p, mips_dmtc0(8, REG_ENTRYHI));
      emit(p, mips_ori(8, 0, x"0001"));
      emit(p, mips_mtc0(8, REG_ENTRYLO1));
      emit(p, mips_mtc0(0, REG_INDEX));
      emit(p, mips_ori(8, 0, x"A017"));
      emit(p, mips_mtc0(8, REG_ENTRYLO0));
      emit(p, MIPS_NOP);
      emit(p, MIPS_TLBWI);
      emit(p, mips_ori(8, 0, x"0001"));
      emit(p, mips_mtc0(8, REG_INDEX));
      emit(p, mips_ori(8, 0, x"A057"));
      emit(p, mips_mtc0(8, REG_ENTRYLO0));
      emit(p, MIPS_NOP);
      emit(p, MIPS_TLBWI);
      emit(p, MIPS_NOP);
      emit(p, mips_mfc0(9, REG_STATUS));
      emit(p, mips_sw(9, 26, x"0018"));          -- slot 6 = status after TLBWI
      -- Seed Index=0x3F then TLBP
      emit(p, mips_ori(8, 0, x"003F"));
      emit(p, mips_mtc0(8, REG_INDEX));
      emit(p, MIPS_NOP);
      emit(p, MIPS_TLBP);
      emit_nops(p, 2);
      emit(p, mips_mfc0(9, REG_INDEX));
      emit(p, mips_sw(9, 26, x"001C"));          -- slot 7 = tlbp_idx
      emit(p, mips_mfc0(9, REG_STATUS));
      emit(p, mips_sw(9, 26, x"0020"));          -- slot 8 = status after TLBP
      -- Attempt to clear Status.TS via MTC0
      emit_mtc0_u32(p, REG_STATUS, x"00400000");
      emit(p, mips_mfc0(9, REG_STATUS));
      emit(p, mips_sw(9, 26, x"0024"));          -- slot 9 = status after clear
      emit(p, MIPS_SPIN);

      reset_cpu;
      wait_done(9, "T2 TLB_SUPERPAGE_PFN_OR + TLB_DUPLICATE_TS");
      check_u("T2 el0_pfn_rb=0x281", res_words(0)(25 downto 6), x"00281");
      check_u("T2 v0=0x50000000", res_words(1), x"50000000");
      check_u("T2 v1=0x50000001", res_words(2), x"50000001");
      check_u("T2 v2=0x50000002", res_words(3), x"50000002");
      check_u("T2 v3=0x50000003", res_words(4), x"50000003");
      check_u("T2 ctrl_odd=0x50000000", res_words(5), x"50000000");
      assert res_words(6)(21) = '0' report "T2 ts_tlbwi must be 0" severity error;
      check_u("T2 tlbp_idx=0x00000001", res_words(7), x"00000001");
      assert res_words(8)(21) = '1' report "T2 ts_tlbp must be 1" severity error;
      assert res_words(9)(21) = '1' report "T2 ts_after_clr must be 1" severity error;

      -- =======================================================================
      -- Test 3: COP0_WATCH_LO_HI end-to-end
      -- =======================================================================
      boot_rom <= (others => MIPS_NOP);
      p := 0;
      -- $s0 (16) = 0xA028B000 (watch VA), $s1 (17) = 0x00400000 (BEV=1), $s2 (18) = exc count
      emit_prologue(p);
      emit(p, mips_lui(16, x"A028"));
      emit(p, mips_ori(16, 16, x"B000"));
      emit(p, mips_lui(17, x"0040"));
      emit(p, mips_addiu(18, 0, x"0000"));

      -- 3a. Masks -> slots 0, 1
      emit(p, mips_addiu(8, 0, x"FFFF"));
      emit(p, mips_mtc0(8, REG_WATCHHI));
      emit(p, mips_mtc0(8, REG_WATCHLO));
      emit_nops(p, 2);
      emit(p, mips_mfc0(9, REG_WATCHLO));
      emit(p, mips_mfc0(10, REG_WATCHHI));
      emit(p, mips_mtc0(0, REG_WATCHLO));
      emit(p, mips_mtc0(0, REG_WATCHHI));
      emit(p, mips_sw(9, 26, x"0000"));
      emit(p, mips_sw(10, 26, x"0004"));

      -- 3b. Write-only watch (W=1, R=0): read passes, store traps without overwriting memory
      emit_mtc0_u32(p, REG_WATCHLO, x"0028B001");
      emit(p, mips_lw(11, 16, x"0000"));         -- r_on_w -> NONE
      emit(p, mips_sw(18, 26, x"0008"));         -- slot 2 = 0
      emit(p, mips_lui(12, x"DEAD"));
      emit(p, mips_sw(12, 16, x"0000"));         -- w_on_w -> Watch (#1)
      emit(p, MIPS_NOP);
      emit(p, mips_sw(18, 26, x"000C"));         -- slot 3 = 1
      emit(p, mips_mtc0(0, REG_WATCHLO));
      emit_nops(p, 2);
      emit(p, mips_lw(11, 16, x"0000"));
      emit(p, mips_sw(11, 26, x"0010"));         -- slot 4 = 0xCAFE0000 (store suppressed)

      -- 3c. Read-only watch (R=1, W=0): write passes, +0 and +4 reads trap (load suppressed)
      emit_mtc0_u32(p, REG_WATCHLO, x"0028B002");
      emit(p, mips_lui(12, x"CAFE"));
      emit(p, mips_ori(12, 12, x"0003"));
      emit(p, mips_sw(12, 16, x"0000"));         -- w_on_r -> NONE
      emit(p, mips_sw(18, 26, x"0014"));         -- slot 5 = 1
      emit(p, mips_addiu(13, 0, x"FFFF"));       -- sentinel 0xFFFFFFFF
      emit(p, mips_lw(13, 16, x"0000"));         -- r0_on_r -> Watch (#2)
      emit(p, MIPS_NOP);
      emit(p, mips_sw(13, 26, x"0018"));         -- slot 6 = 0xFFFFFFFF (load suppressed)
      emit(p, mips_sw(18, 26, x"001C"));         -- slot 7 = 2
      emit(p, mips_lw(13, 16, x"0004"));         -- r4_on_r -> Watch (#3)
      emit(p, MIPS_NOP);
      emit(p, mips_sw(18, 26, x"0020"));         -- slot 8 = 3

      -- 3d. WatchHi=1 probe -> still triggers Watch (#4)
      emit(p, mips_ori(8, 0, x"0001"));
      emit(p, mips_mtc0(8, REG_WATCHHI));
      emit_mtc0_u32(p, REG_WATCHLO, x"0028B003");
      emit(p, mips_lw(0, 16, x"0000"));          -- hi_probe -> Watch (#4)
      emit(p, MIPS_NOP);
      emit(p, mips_sw(18, 26, x"0024"));         -- slot 9 = 4
      emit(p, mips_mtc0(0, REG_WATCHHI));

      -- 3e. EXL=1 postponement (exact trigger_watch_exl1_postpone sequence; $v0 = reg 2)
      emit_mtc0_u32(p, REG_WATCHLO, x"0028B002", 0);
      emit(p, mips_ori(8, 17, x"0002"));         -- BEV=1 | EXL=1
      emit(p, mips_mtc0(8, REG_STATUS));
      emit_nops(p, 3);
      emit(p, mips_addiu(2, 0, x"0000"));        -- $v0 = 0
      emit(p, mips_lw(0, 16, x"0000"));          -- Watch hit while EXL=1 -> postponed
      emit(p, MIPS_NOP);
      emit(p, mips_addiu(2, 0, x"0001"));        -- $v0 = 1
      emit(p, mips_mtc0(17, REG_STATUS));        -- Clear EXL=0 -> postponed Watch fires (#5)
      emit_nops(p, 4);
      emit(p, mips_mtc0(0, REG_WATCHLO));
      emit_nops(p, 2);
      emit(p, mips_sw(18, 26, x"0028"));         -- slot 10 = 5

      -- 3f. TLB-mapped Watch (mini-TLB miss path): map VA 0x0030_0000 -> PA 0x0028_B000
      emit(p, mips_mtc0(0, REG_INDEX));
      emit(p, mips_mtc0(0, REG_PAGEMASK));
      emit(p, mips_lui(8, x"0030"));
      emit(p, mips_dmtc0(8, REG_ENTRYHI));
      emit(p, mips_ori(8, 0, x"A2D7"));          -- PFN=0x28B, C=2, D=1, V=1, G=1
      emit(p, mips_mtc0(8, REG_ENTRYLO0));
      emit(p, mips_ori(8, 0, x"0001"));
      emit(p, mips_mtc0(8, REG_ENTRYLO1));
      emit(p, MIPS_NOP);
      emit(p, MIPS_TLBWI);
      emit_mtc0_u32(p, REG_WATCHLO, x"0028B002");
      emit(p, mips_lui(14, x"0030"));
      emit(p, mips_addiu(13, 0, x"FFFF"));       -- sentinel 0xFFFFFFFF
      emit(p, mips_lw(13, 14, x"0004"));         -- TLB-mapped Watch (#6)
      emit(p, MIPS_NOP);
      emit(p, mips_sw(13, 26, x"0060"));         -- slot 24 = 0xFFFFFFFF (load suppressed)
      emit(p, mips_sw(18, 26, x"002C"));         -- slot 11 = 6
      emit(p, MIPS_SPIN);

      -- General exception handler at 0xBFC00380 (word index 0x0E0)
      -- Records per-trap Cause in slots 12..17 and $v0 in slots 18..23 indexed by $s2 (0..5)
      h := 16#0E0#;
      emit(h, mips_sll(1, 18, 2));               -- $at = $s2 * 4
      emit(h, mips_addu(1, 26, 1));              -- $at = mailbox + $s2 * 4
      emit(h, mips_mfc0(27, REG_CAUSE));
      emit(h, mips_sw(27, 1, x"0030"));          -- slots 12..17 = per-trap Cause
      emit(h, mips_sw(2, 1, x"0048"));           -- slots 18..23 = per-trap $v0
      emit(h, mips_addiu(18, 18, x"0001"));
      emit(h, mips_dmfc0(27, REG_EPC));
      emit(h, mips_addiu(27, 27, x"0004"));
      emit(h, mips_dmtc0(27, REG_EPC));
      emit_nops(h, 2);
      emit(h, MIPS_ERET);

      reset_cpu;
      wait_done(11, "T3 COP0_WATCH_LO_HI");
      check_u("T3 lo_mask=0xFFFFFFFB",       res_words(0), x"FFFFFFFB");
      check_u("T3 hi_mask=0x0000000F",       res_words(1), x"0000000F");
      check_u("T3 r_on_w exc count=0",       res_words(2), x"00000000");
      check_u("T3 w_on_w exc count=1",       res_words(3), x"00000001");
      check_u("T3 w_on_w suppressed store",  res_words(4), x"CAFE0000");
      check_u("T3 w_on_r exc count=1",       res_words(5), x"00000001");
      check_u("T3 r0_on_r suppressed load",  res_words(6), x"FFFFFFFF");
      check_u("T3 r0_on_r exc count=2",      res_words(7), x"00000002");
      check_u("T3 r4_on_r exc count=3",      res_words(8), x"00000003");
      check_u("T3 hi_probe exc count=4",     res_words(9), x"00000004");
      check_u("T3 exl1_postpone count=5",    res_words(10), x"00000005");
      check_u("T3 TLB-mapped Watch count=6", res_words(11), x"00000006");
      for k in 0 to 5 loop
         check_u("T3 trap #" & integer'image(k + 1) & " Cause.ExcCode=Watch",
                 res_words(12 + k)(6 downto 2), EXC_WATCH);
      end loop;
      check_u("T3 exl1_postpone trap #5 phase=$v0=1", res_words(22), x"00000001");
      check_u("T3 TLB-mapped Watch suppressed load",  res_words(24), x"FFFFFFFF");

      report "tb_cpu_watch_tlb: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
