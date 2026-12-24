-- Regression testbench for COP1 / FPU invalid format and reserved encodings (#52).
-- Guards:
--   1. Direct cpu_FPU unit checks:
--      - Invalid COP1 compute formats (fmt=18, 19, 22..31) complete immediately
--        (command_done='1', no hang), raise exceptionFPU='1', clear stale FCSR
--        Cause bits, and set FCSR.Cause.Unimplemented (fcsr=0x01020800 from
--        FCSR::DEFAULT=0x01000800) with FPUWriteEnable='0'.
--      - Reserved COP1 transfer codes (3, 7, 9..15) raise exceptionFPU='1',
--        clear stale FCSR Cause bits, and set FCSR.Cause.Unimplemented.
--      - Normal FPU compute (ADD.S) still succeeds cleanly after invalid ops.
--   2. End-to-end cpu + cpu_cop0 + cpu_FPU execution:
--      - FPU_INVALID_FMT_PROBE encodings fmt=18 (0x46400000), fmt=22 (0x46C00000),
--        fmt=31 (0x47E00000) raise FPE (0xF) with Cause.CE=0, Status.EXL=1,
--        EPC=faulting PC, and FCSR=0x01020800 (no hang).
--      - All 7 reserved COP1 encodings (0x45200000..0x45E00000) with CU1=1
--        raise FPE (0xF) unimplemented (FCSR=0x01020800), NOT CopUnusable (0xB).
--      - With CU1=0, both invalid fmt and all 7 reserved COP1 encodings still
--        raise CopUnusable (0xB) with Cause.CE=1 and leave FCSR untouched.
--      - Recovery via ERET after FPE followed by ADD.S completes cleanly.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;

entity tb_cpu_fpu is
end entity tb_cpu_fpu;

architecture sim of tb_cpu_fpu is
   constant FCSR_DEFAULT       : unsigned(31 downto 0) := x"01000800"; -- FS=1, Enable.V=1
   constant FCSR_UNIMPL        : unsigned(31 downto 0) := x"01020800"; -- + Cause.E=1
   constant FCSR_STALE_INEXACT : unsigned(31 downto 0) := x"01001800"; -- + Cause.I=1 (bit 12)

   constant EXC_COP_UNUSABLE   : unsigned(4 downto 0) := "01011"; -- 0xB
   constant EXC_FPE            : unsigned(4 downto 0) := "01111"; -- 0xF

   -- =========================================================================
   -- DUT 1: standalone cpu_FPU
   -- =========================================================================
   signal fpu_clk          : std_logic := '0';
   signal fpu_reset        : std_logic := '1';
   signal fpu_cmd_ena      : std_logic := '0';
   signal fpu_cmd_code     : unsigned(31 downto 0) := (others => '0');
   signal fpu_cmd_op1      : unsigned(63 downto 0) := (others => '0');
   signal fpu_cmd_op2      : unsigned(63 downto 0) := (others => '0');
   signal fpu_cmd_done     : std_logic;
   signal fpu_xfer_ena     : std_logic := '0';
   signal fpu_xfer_code    : unsigned(3 downto 0) := (others => '0');
   signal fpu_xfer_rd      : unsigned(4 downto 0) := (others => '0');
   signal fpu_xfer_val     : unsigned(63 downto 0) := (others => '0');
   signal fpu_xfer_data    : unsigned(63 downto 0);
   signal fpu_exc          : std_logic;
   signal fpu_wr_ena       : std_logic;
   signal fpu_wr_data      : unsigned(63 downto 0);

   -- =========================================================================
   -- DUT 2: full cpu (cpu + cpu_cop0 + cpu_FPU)
   -- =========================================================================
   signal cpu_clk          : std_logic := '0';
   signal cpu_reset        : std_logic := '1';
   signal cpu_ss_reset     : std_logic := '1';
   signal cpu_mem_req      : std_logic;
   signal cpu_mem_rnw      : std_logic;
   signal cpu_mem_addr     : unsigned(31 downto 0);
   signal cpu_mem_wdata    : std_logic_vector(63 downto 0);
   signal cpu_mem_rdata    : std_logic_vector(63 downto 0) := (others => '0');
   signal cpu_mem_done     : std_logic := '0';

   type rom_array_t is array (0 to 255) of unsigned(31 downto 0);
   signal boot_rom : rom_array_t := (others => (others => '0'));

   -- Captured MMIO writes from the MIPS exception handler / recovery epilogue
   -- Physical 0x00000100 = Cause, 0x104 = EPC, 0x108 = Status, 0x10C = FCSR, 0x110 = post-ERET result
   type scratch_array_t is array (0 to 7) of unsigned(31 downto 0);
   signal scratch_words    : scratch_array_t := (others => (others => '0'));
   signal scratch_seen     : std_logic_vector(7 downto 0) := (others => '0');
   signal scratch_clear    : std_logic := '0';

   -- Instruction encoder helpers (MIPS III)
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

   function mips_mfc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_mtc0(rt, rd : natural) return unsigned is
   begin
      return "010000" & "00100" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & 11x"0";
   end function;

   function mips_mfc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00000" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_mtc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00100" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_cfc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00010" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_ctc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00110" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_sw(rt, base : natural; off : unsigned(15 downto 0)) return unsigned is
   begin
      return "101011" & to_unsigned(base, 5) & to_unsigned(rt, 5) & off;
   end function;

   function mips_add_s(fd, fs, ft : natural) return unsigned is
   begin
      return "010001" & "10000" & to_unsigned(ft, 5) & to_unsigned(fs, 5) & to_unsigned(fd, 5) & "000000";
   end function;

   constant MIPS_NOP  : unsigned(31 downto 0) := x"00000000";
   constant MIPS_ERET : unsigned(31 downto 0) := x"42000018";
   constant MIPS_SPIN : unsigned(31 downto 0) := x"1000FFFF"; -- beq $0, $0, -1

   type u32_array_t is array (natural range <>) of unsigned(31 downto 0);
   constant INVALID_FMT_PROBES : u32_array_t(0 to 2) := (
      x"46400000", -- fmt = 18
      x"46C00000", -- fmt = 22
      x"47E00000"  -- fmt = 31
   );
   constant RESERVED_COP1_WORDS : u32_array_t(0 to 6) := (
      x"45200000", -- rs = 9
      x"45400000", -- rs = 10
      x"45600000", -- rs = 11
      x"45800000", -- rs = 12
      x"45A00000", -- rs = 13
      x"45C00000", -- rs = 14
      x"45E00000"  -- rs = 15
   );
   constant CU1_OFF_PROBES : u32_array_t(0 to 9) := INVALID_FMT_PROBES & RESERVED_COP1_WORDS;

   type nat_array_t is array (natural range <>) of natural;
   constant ALL_INVALID_FMTS : nat_array_t(0 to 11) := (
      18, 19, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
   );
   constant ALL_RESERVED_XFERS : nat_array_t(0 to 8) := (
      3, 7, 9, 10, 11, 12, 13, 14, 15
   );
begin

   dut_fpu : entity work.cpu_FPU
      port map (
         clk93          => fpu_clk,
         reset          => fpu_reset,
         error_FPU      => open,
         csr_export     => open,
         fpuRegMode     => '1',
         command_ena    => fpu_cmd_ena,
         command_code   => fpu_cmd_code,
         command_op1    => fpu_cmd_op1,
         command_op2    => fpu_cmd_op2,
         command_done   => fpu_cmd_done,
         transfer_ena   => fpu_xfer_ena,
         transfer_code  => fpu_xfer_code,
         transfer_RD    => fpu_xfer_rd,
         transfer_value => fpu_xfer_val,
         transfer_data  => fpu_xfer_data,
         mul_result     => (others => '0'),
         exceptionFPU   => fpu_exc,
         FPU_CF         => open,
         FPUWriteTarget => open,
         FPUWriteData   => fpu_wr_data,
         FPUWriteEnable => fpu_wr_ena,
         FPUWriteMask   => open,
         SS_FPU_CF      => '0',
         SS_CSR         => (others => '0')
      );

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

   -- Uncached bus responder for dut_cpu (ROM at 0x1FC00000..0x1FC003FC, scratch write sink
   -- at 0x00000100..0x0000011C). The 3-cycle latency ensures cpu.vhd's writefifo_rd_1x ->
   -- writefifo_Rd -> SyncFifoFallThroughMLAB drain completes before MEMSTATE_IDLE re-samples Empty.
   bus_responder : process (cpu_clk)
      variable delay_cnt  : natural range 0 to 3 := 0;
      variable pending    : boolean := false;
      variable pend_rnw   : std_logic := '1';
      variable pend_addr  : unsigned(31 downto 0) := (others => '0');
      variable pend_wdata : std_logic_vector(31 downto 0) := (others => '0');
      variable rom_idx    : natural;
      variable scr_idx    : natural;
      variable word_be    : unsigned(31 downto 0);
   begin
      if rising_edge(cpu_clk) then
         cpu_mem_done <= '0';

         if scratch_clear = '1' then
            scratch_words <= (others => (others => '0'));
            scratch_seen  <= (others => '0');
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
                     if pend_addr >= x"1FC00000" and pend_addr < x"1FC00400" then
                        rom_idx := to_integer(pend_addr(9 downto 2));
                        word_be := boot_rom(rom_idx);
                     else
                        word_be := MIPS_NOP;
                     end if;
                     cpu_mem_rdata <= x"00000000" & std_logic_vector(byteswap32(word_be));
                  else
                     if pend_addr >= x"00000100" and pend_addr < x"00000120" then
                        scr_idx := to_integer(pend_addr(4 downto 2));
                        scratch_words(scr_idx) <= byteswap32(unsigned(pend_wdata));
                        scratch_seen(scr_idx)  <= '1';
                     end if;
                  end if;
               end if;
            end if;
         end if;
      end if;
   end process;

   stim : process
      procedure fpu_tick is
      begin
         fpu_clk <= '0';
         wait for 5 ns;
         fpu_clk <= '1';
         wait for 5 ns;
      end procedure;

      procedure cpu_tick is
      begin
         cpu_clk <= '0';
         wait for 5 ns;
         cpu_clk <= '1';
         wait for 5 ns;
      end procedure;

      procedure settle is
      begin
         wait for 1 ns;
      end procedure;

      procedure check_u(label_str : string; actual, expected : unsigned) is
      begin
         assert actual = expected
            report label_str & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(actual)
            severity error;
      end procedure;

      procedure check_bit(label_str : string; actual, expected : std_logic) is
      begin
         assert actual = expected
            report label_str & ": expected " & std_logic'image(expected) &
                   ", got " & std_logic'image(actual)
            severity error;
      end procedure;

      procedure fpu_set_csr(val : unsigned(31 downto 0)) is
      begin
         fpu_xfer_ena  <= '1';
         fpu_xfer_code <= x"6"; -- ctc1
         fpu_xfer_rd   <= to_unsigned(31, 5);
         fpu_xfer_val  <= x"00000000" & val;
         fpu_tick;
         fpu_xfer_ena  <= '0';
         fpu_xfer_code <= x"0";
         fpu_xfer_rd   <= (others => '0');
         fpu_xfer_val  <= (others => '0');
         settle;
      end procedure;

      procedure fpu_read_csr(val : out unsigned(31 downto 0)) is
      begin
         fpu_xfer_ena  <= '0';
         fpu_xfer_code <= x"2"; -- cfc1
         fpu_xfer_rd   <= to_unsigned(31, 5);
         settle;
         val := fpu_xfer_data(31 downto 0);
      end procedure;

      procedure load_cpu_probe_rom(
         cu1_en        : std_logic;
         initial_fcsr  : unsigned(31 downto 0);
         probe_word    : unsigned(31 downto 0);
         do_eret_after : boolean;
         probe_pc_out  : out unsigned(31 downto 0)
      ) is
         variable r   : rom_array_t := (others => MIPS_NOP);
         variable idx : natural := 0;
         variable h   : natural := 224; -- (0x1FC00380 - 0x1FC00000) / 4
      begin
         -- Boot @ 0xBFC00000: enable CU1=1 + BEV=1 so we can initialize FCSR
         r(idx) := mips_lui(8, x"2040"); idx := idx + 1;
         r(idx) := mips_mtc0(8, 12);     idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;

         -- Load initial_fcsr via ctc1 $t1, $31
         r(idx) := mips_lui(9, initial_fcsr(31 downto 16)); idx := idx + 1;
         r(idx) := mips_ori(9, 9, initial_fcsr(15 downto 0)); idx := idx + 1;
         r(idx) := mips_ctc1(9, 31);     idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;

         -- Optionally disable CU1 before probing
         if cu1_en = '0' then
            r(idx) := mips_lui(8, x"0040"); idx := idx + 1;
            r(idx) := mips_mtc0(8, 12);     idx := idx + 1;
            r(idx) := MIPS_NOP;             idx := idx + 1;
            r(idx) := MIPS_NOP;             idx := idx + 1;
            r(idx) := MIPS_NOP;             idx := idx + 1;
         end if;

         -- Execute the probed COP1 instruction
         probe_pc_out := x"BFC00000" + to_unsigned(idx * 4, 32);
         r(idx) := probe_word;           idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;

         if do_eret_after then
            -- Verify normal FPU execution works after returning from FPE:
            -- $f2 = 1.5 (0x3FC00000), $f4 = 2.25 (0x40100000), $f6 = $f2 + $f4 = 3.75 (0x40700000)
            r(idx) := mips_lui(10, x"3FC0"); idx := idx + 1;
            r(idx) := mips_mtc1(10, 2);      idx := idx + 1;
            r(idx) := mips_lui(11, x"4010"); idx := idx + 1;
            r(idx) := mips_mtc1(11, 4);      idx := idx + 1;
            r(idx) := MIPS_NOP;              idx := idx + 1;
            r(idx) := MIPS_NOP;              idx := idx + 1;
            r(idx) := mips_add_s(6, 2, 4);   idx := idx + 1;
            r(idx) := MIPS_NOP;              idx := idx + 1;
            r(idx) := MIPS_NOP;              idx := idx + 1;
            r(idx) := mips_mfc1(12, 6);      idx := idx + 1;
            r(idx) := MIPS_NOP;              idx := idx + 1;
            r(idx) := mips_lui(13, x"A000"); idx := idx + 1;
            r(idx) := mips_sw(12, 13, x"0110"); idx := idx + 1;
         end if;

         r(idx) := MIPS_SPIN;            idx := idx + 1;
         r(idx) := MIPS_NOP;             idx := idx + 1;

         -- General exception handler @ 0xBFC00380 (word index 224)
         r(h) := mips_mfc0(16, 13);      h := h + 1; -- $s0 = Cause
         r(h) := mips_mfc0(17, 14);      h := h + 1; -- $s1 = EPC
         r(h) := mips_mfc0(18, 12);      h := h + 1; -- $s2 = Status
         -- Ensure CU1=1 (keep BEV=1, EXL=1) before reading FCSR
         r(h) := mips_lui(8, x"2040");   h := h + 1;
         r(h) := mips_ori(8, 8, x"0002"); h := h + 1;
         r(h) := mips_mtc0(8, 12);       h := h + 1;
         r(h) := MIPS_NOP;               h := h + 1;
         r(h) := MIPS_NOP;               h := h + 1;
         r(h) := MIPS_NOP;               h := h + 1;
         r(h) := mips_cfc1(19, 31);      h := h + 1; -- $s3 = FCSR
         -- Store captured registers to uncached physical 0x00000100..0x0000010C
         r(h) := mips_lui(20, x"A000");  h := h + 1;
         r(h) := mips_sw(16, 20, x"0100"); h := h + 1; -- Cause
         r(h) := mips_sw(17, 20, x"0104"); h := h + 1; -- EPC
         r(h) := mips_sw(18, 20, x"0108"); h := h + 1; -- Status
         r(h) := mips_sw(19, 20, x"010C"); h := h + 1; -- FCSR

         if do_eret_after then
            -- Clear FCSR cause bits, advance EPC by 4, and ERET to continue main code
            r(h) := mips_lui(9, FCSR_DEFAULT(31 downto 16)); h := h + 1;
            r(h) := mips_ori(9, 9, FCSR_DEFAULT(15 downto 0)); h := h + 1;
            r(h) := mips_ctc1(9, 31);    h := h + 1;
            r(h) := mips_addiu(17, 17, x"0004"); h := h + 1;
            r(h) := mips_mtc0(17, 14);   h := h + 1;
            r(h) := MIPS_NOP;            h := h + 1;
            r(h) := MIPS_NOP;            h := h + 1;
            r(h) := MIPS_NOP;            h := h + 1;
            r(h) := MIPS_ERET;           h := h + 1;
            r(h) := MIPS_NOP;            h := h + 1;
         else
            r(h) := MIPS_SPIN;           h := h + 1;
            r(h) := MIPS_NOP;            h := h + 1;
         end if;

         boot_rom <= r;
      end procedure;

      procedure run_cpu_probe(
         label_str     : string;
         cu1_en        : std_logic;
         initial_fcsr  : unsigned(31 downto 0);
         probe_word    : unsigned(31 downto 0);
         exp_exc_code  : unsigned(4 downto 0);
         exp_ce        : unsigned(1 downto 0);
         exp_fcsr      : unsigned(31 downto 0);
         do_eret_after : boolean := false
      ) is
         variable probe_pc : unsigned(31 downto 0);
         variable done     : boolean := false;
         variable wait_bit : natural := 3;
      begin
         if do_eret_after then
            wait_bit := 4;
         end if;

         load_cpu_probe_rom(cu1_en, initial_fcsr, probe_word, do_eret_after, probe_pc);

         scratch_clear <= '1';
         cpu_ss_reset  <= '1';
         cpu_reset     <= '1';
         cpu_tick;
         cpu_tick;
         scratch_clear <= '0';
         cpu_ss_reset  <= '0';
         for i in 1 to 34 loop
            cpu_tick;
         end loop;
         cpu_reset <= '0';

         for cyc in 1 to 1500 loop
            cpu_tick;
            if scratch_seen(wait_bit) = '1' then
               done := true;
               exit;
            end if;
         end loop;

         assert done
            report label_str & ": timed out (CPU hung or exception not taken)"
            severity failure;

         check_u(label_str & " Cause.ExcCode", scratch_words(0)(6 downto 2), exp_exc_code);
         check_u(label_str & " Cause.CE",      scratch_words(0)(29 downto 28), exp_ce);
         check_bit(label_str & " Cause.BD",    scratch_words(0)(31), '0');
         check_u(label_str & " EPC",           scratch_words(1), probe_pc);
         check_bit(label_str & " Status.EXL",  scratch_words(2)(1), '1');
         check_u(label_str & " FCSR",          scratch_words(3), exp_fcsr);

         if do_eret_after then
            check_u(label_str & " post-ERET ADD.S (1.5+2.25=3.75)", scratch_words(4), x"40700000");
         end if;
      end procedure;

      variable csr_val   : unsigned(31 downto 0);
      variable init_fcsr : unsigned(31 downto 0);
      variable add_done  : boolean;
   begin
      -- =======================================================================
      -- Group 1: Standalone cpu_FPU unit checks
      -- =======================================================================
      fpu_reset <= '1';
      fpu_tick;
      fpu_tick;
      fpu_reset <= '0';
      fpu_tick;

      -- 1a. All invalid COP1 compute formats (18, 19, 22..31), rotating funct 0..4 (ADD..SQRT)
      --     with fixed sNaN/denormal operands (low 32 bits are subnormal for even fmts).
      --     Starts from stale Inexact cause to verify causeReset clears prior Cause bits.
      for i in ALL_INVALID_FMTS'range loop
         fpu_set_csr(FCSR_STALE_INEXACT);

         fpu_cmd_ena  <= '1';
         fpu_cmd_code <= "010001" & to_unsigned(ALL_INVALID_FMTS(i), 5) & 15x"0" & to_unsigned(i mod 5, 6);
         fpu_cmd_op1  <= x"7FF00000_00000001"; -- signaling NaN (must NOT trigger InvalidOperation)
         fpu_cmd_op2  <= x"00000000_00000001"; -- denormal
         settle;

         check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " command_done immediate", fpu_cmd_done, '1');
         check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " exceptionFPU immediate", fpu_exc, '1');

         fpu_tick;
         fpu_cmd_ena <= '0';
         settle;
         check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " FPUWriteEnable=0", fpu_wr_ena, '0');

         fpu_read_csr(csr_val);
         check_u("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " FCSR=0x01020800", csr_val, FCSR_UNIMPL);

         -- Confirm no delayed spurious done/exception/writeback on subsequent cycles
         for idle_c in 1 to 4 loop
            fpu_tick;
            settle;
            check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " idle command_done=0", fpu_cmd_done, '0');
            check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " idle exceptionFPU=0", fpu_exc, '0');
            check_bit("G1a fmt=" & integer'image(ALL_INVALID_FMTS(i)) & " idle FPUWriteEnable=0", fpu_wr_ena, '0');
         end loop;
      end loop;

      -- 1b. All reserved COP1 transfer encodings (3, 7, 9..15)
      for i in ALL_RESERVED_XFERS'range loop
         fpu_set_csr(FCSR_STALE_INEXACT);

         fpu_xfer_ena  <= '1';
         fpu_xfer_code <= to_unsigned(ALL_RESERVED_XFERS(i), 4);
         fpu_xfer_rd   <= (others => '0');
         fpu_xfer_val  <= (others => '0');
         settle;

         check_bit("G1b xfer=" & integer'image(ALL_RESERVED_XFERS(i)) & " exceptionFPU=1", fpu_exc, '1');

         fpu_tick;
         fpu_xfer_ena <= '0';
         settle;
         check_bit("G1b xfer=" & integer'image(ALL_RESERVED_XFERS(i)) & " FPUWriteEnable=0", fpu_wr_ena, '0');

         fpu_read_csr(csr_val);
         check_u("G1b xfer=" & integer'image(ALL_RESERVED_XFERS(i)) & " FCSR=0x01020800", csr_val, FCSR_UNIMPL);
      end loop;

      -- 1c. Valid ADD.S after invalid ops still computes 1.5 + 2.25 = 3.75 cleanly
      fpu_set_csr(FCSR_DEFAULT);
      fpu_cmd_ena  <= '1';
      fpu_cmd_code <= mips_add_s(6, 2, 4);
      fpu_cmd_op1  <= x"00000000_3FC00000"; -- 1.5f
      fpu_cmd_op2  <= x"00000000_40100000"; -- 2.25f
      fpu_tick;
      fpu_cmd_ena  <= '0';
      add_done := false;
      for cyc in 1 to 16 loop
         settle;
         if fpu_cmd_done = '1' then
            check_bit("G1c ADD.S exceptionFPU=0", fpu_exc, '0');
            fpu_tick;
            settle;
            check_bit("G1c ADD.S FPUWriteEnable=1", fpu_wr_ena, '1');
            check_u("G1c ADD.S result=3.75", fpu_wr_data(31 downto 0), x"40700000");
            add_done := true;
            exit;
         end if;
         fpu_tick;
      end loop;
      assert add_done report "G1c ADD.S timed out" severity failure;
      fpu_read_csr(csr_val);
      check_u("G1c ADD.S FCSR clean", csr_val, FCSR_DEFAULT);

      -- =======================================================================
      -- Group 2: End-to-end CPU execution (cpu + cpu_cop0 + cpu_FPU)
      -- =======================================================================

      -- 2a. FPU_INVALID_FMT_PROBE: fmt=18 (0x46400000), fmt=22 (0x46C00000), fmt=31 (0x47E00000)
      --     Must NOT hang; must raise FPE (0xF) with fcsr=0x01020800 and recover cleanly via ERET.
      for i in INVALID_FMT_PROBES'range loop
         init_fcsr := FCSR_STALE_INEXACT when (i = 0) else FCSR_DEFAULT;
         run_cpu_probe(
            label_str     => "G2a FPU_INVALID_FMT_PROBE word=0x" & to_hstring(INVALID_FMT_PROBES(i)),
            cu1_en        => '1',
            initial_fcsr  => init_fcsr,
            probe_word    => INVALID_FMT_PROBES(i),
            exp_exc_code  => EXC_FPE,
            exp_ce        => "00",
            exp_fcsr      => FCSR_UNIMPL,
            do_eret_after => (i = 0)
         );
      end loop;

      -- 2b. Reserved COP1 encodings (45200000..45E00000) with CU1=1:
      --     Must raise FPE (0xF) unimplemented (FCSR=0x01020800), NOT CopUnusable (0xB).
      --     First entry also starts from FCSR_STALE_INEXACT and verifies ERET + ADD.S recovery.
      for i in RESERVED_COP1_WORDS'range loop
         init_fcsr := FCSR_STALE_INEXACT when (i = 0) else FCSR_DEFAULT;
         run_cpu_probe(
            label_str     => "G2b reserved COP1 word=0x" & to_hstring(RESERVED_COP1_WORDS(i)),
            cu1_en        => '1',
            initial_fcsr  => init_fcsr,
            probe_word    => RESERVED_COP1_WORDS(i),
            exp_exc_code  => EXC_FPE,
            exp_ce        => "00",
            exp_fcsr      => FCSR_UNIMPL,
            do_eret_after => (i = 0)
         );
      end loop;

      -- 2c. COP1 unusable beats reserved-decode (CU1=0 -> CopUnusable 0xB, CE=1, FCSR untouched)
      for i in CU1_OFF_PROBES'range loop
         run_cpu_probe(
            label_str    => "G2c CU1=0 word=0x" & to_hstring(CU1_OFF_PROBES(i)),
            cu1_en       => '0',
            initial_fcsr => FCSR_DEFAULT,
            probe_word   => CU1_OFF_PROBES(i),
            exp_exc_code => EXC_COP_UNUSABLE,
            exp_ce       => "01",
            exp_fcsr     => FCSR_DEFAULT
         );
      end loop;

      report "tb_cpu_fpu: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
