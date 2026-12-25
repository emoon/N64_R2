-- Regression testbench for VR4300 Status.RE (Reverse-Endian user mode, #53).
-- Instantiates end-to-end cpu + memorymux (with I-cache, D-cache, TLB, FPU)
-- and verifies all Status.RE behaviors matching real PAL N64 hardware:
--   G1. RE user mode execute from uncached and cached code pages (UX=0/1),
--       plus Kernel/Supervisor mode immunity when Status.RE=1
--   G2. RE user mode loads: cached/uncached + COP1 (LB/LBU/LH/LHU/LW/LWU/LD/LWC1/LDC1)
--   G3. RE user mode stores: cached/uncached + COP1 (SB/SH/SW/SD/SWC1/SDC1)
--   G4. RE user mode LL/LLD/SC/SCD: swap + link (LLAddr ignored)
--   G5. RE user mode partial loads matrix (LWL/LWR 0..3, LDL/LDR 0..7, cached/uncached)
--   G6. RE user mode partial stores matrix (SWL/SWR 0..3, SDL/SDR 0..7, cached/uncached)
--   G7. RE unmapped access keeps raw BadVAddr (no xor tweak) + unaligned AdEL raw BadVAddr
--   G8. RE dcache single-pass: fill(RE=1) then writeback(RE=0)
--   G9. RE icache single-pass: fill(RE=1) then writeback(RE=0)
--   G10. Savestate reset resume directly in User mode with Status.RE=1 (cached & uncached)

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_cpu_re is
end entity tb_cpu_re;

architecture sim of tb_cpu_re is
   -- RDRAM size: 32 KiB (4096 x 64-bit words, physical 0x0000_0000 .. 0x0000_7FFF)
   constant RAM_WORDS          : natural := 4096;

   -- Virtual page bases (matching nemu64-test EndianHarness)
   constant CODE_CACHED_VA     : unsigned(31 downto 0) := x"00020000";
   constant CODE_UNCACHED_VA   : unsigned(31 downto 0) := x"00021000";
   constant DATA_CACHED_VA     : unsigned(31 downto 0) := x"00022000";
   constant DATA_UNCACHED_VA   : unsigned(31 downto 0) := x"00023000";
   constant UNMAPPED_DATA_VA   : unsigned(31 downto 0) := x"00026000";

   -- Physical page bases inside 32 KiB RDRAM
   constant CODE_CACHED_PA     : natural := 16#4000#;
   constant CODE_UNCACHED_PA   : natural := 16#5000#;
   constant DATA_CACHED_PA     : natural := 16#6000#;
   constant DATA_UNCACHED_PA   : natural := 16#7000#;

   constant DATA_OFFSET        : natural := 16#0200#;
   constant STORE_OFFSET       : natural := 16#0300#;

   -- Kernel / mailbox physical addresses
   constant KERNEL_TRAMP_PA    : natural := 16#0400#;
   constant EXC_COMMON_PA      : natural := 16#0200#;
   constant MAILBOX_PA         : natural := 16#0800#;
   constant CFG_PA             : natural := 16#0900#;

   -- Mailbox offsets (64-bit doubleword slots at 0xA000_0800 + offset)
   constant MB_CAUSE           : natural := 16#00#;
   constant MB_EPC             : natural := 16#08#;
   constant MB_STATUS          : natural := 16#10#;
   constant MB_BADVADDR        : natural := 16#18#;
   constant MB_V0              : natural := 16#20#;
   constant MB_T1              : natural := 16#28#;
   constant MB_T3              : natural := 16#30#;
   constant MB_DONE            : natural := 16#F8#;

   -- Config offsets (32-bit words at 0xA000_0900 + offset)
   constant CFG_ENTRY_VA       : natural := 16#00#;
   constant CFG_STATUS         : natural := 16#04#;
   constant CFG_WB_ADDR        : natural := 16#08#;

   constant DONE_MAGIC         : unsigned(31 downto 0) := x"CAFEBABE";

   constant EXC_TLBL           : unsigned(4 downto 0) := "00010"; -- 0x2
   constant EXC_ADEL           : unsigned(4 downto 0) := "00100"; -- 0x4
   constant EXC_SYS            : unsigned(4 downto 0) := "01000"; -- 0x8

   -- Status register field constants
   -- Base: CU1=1 (bit 29), FR=1 (bit 26), EXL=1 (bit 1, cleared by ERET)
   constant SR_CU0             : unsigned(31 downto 0) := x"10000000";
   constant SR_CU1             : unsigned(31 downto 0) := x"20000000";
   constant SR_FR              : unsigned(31 downto 0) := x"04000000";
   constant SR_RE              : unsigned(31 downto 0) := x"02000000";
   constant SR_KX_SX_UX        : unsigned(31 downto 0) := x"000000E0";
   constant SR_KSU_USER        : unsigned(31 downto 0) := x"00000010";
   constant SR_KSU_SUPER       : unsigned(31 downto 0) := x"00000008";
   constant SR_EXL             : unsigned(31 downto 0) := x"00000002";

   type u8_arr_t is array (natural range <>) of unsigned(7 downto 0);
   type u32_arr_t is array (natural range <>) of unsigned(31 downto 0);
   type u64_arr_t is array (natural range <>) of unsigned(63 downto 0);
   type ram_t is array (0 to RAM_WORDS - 1) of std_logic_vector(63 downto 0);

   constant RE_FIXTURE : u8_arr_t(0 to 15) := (
      x"08", x"07", x"06", x"05", x"04", x"03", x"02", x"01",
      x"10", x"0F", x"0E", x"0D", x"0C", x"0B", x"0A", x"09"
   );

   -- Golden expected tables verified on real PAL N64 (nemu64-test)
   constant LWL_EXPECTED : u64_arr_t(0 to 3) := (
      x"0000000001EF0102",
      x"0000000002010102",
      x"0000000003020102",
      x"0000000004030201"
   );
   constant LWR_EXPECTED : u64_arr_t(0 to 3) := (
      x"0000000004030201",
      x"0000000000040302",
      x"0000000000EF0403",
      x"0000000000EF0104"
   );
   constant LDL_EXPECTED : u64_arr_t(0 to 7) := (
      x"0122334455667788",
      x"0201334455667788",
      x"0302014455667788",
      x"0403020155667788",
      x"0504030201667788",
      x"0605040302017788",
      x"0706050403020188",
      x"0807060504030201"
   );
   constant LDR_EXPECTED : u64_arr_t(0 to 7) := (
      x"0807060504030201",
      x"1108070605040302",
      x"1122080706050403",
      x"1122330807060504",
      x"1122334408070605",
      x"1122334455080706",
      x"1122334455660807",
      x"1122334455667708"
   );

   constant SWL_EXPECTED : u64_arr_t(0 to 3) := (
      x"AAAAAAAAAAAAAA50",
      x"AAAAAAAAAAAA5060",
      x"AAAAAAAAAA506070",
      x"AAAAAAAA50607080"
   );
   constant SWR_EXPECTED : u64_arr_t(0 to 3) := (
      x"AAAAAAAA50607080",
      x"AAAAAAAA607080AA",
      x"AAAAAAAA7080AAAA",
      x"AAAAAAAA80AAAAAA"
   );
   constant SDL_EXPECTED : u64_arr_t(0 to 7) := (
      x"AAAAAAAAAAAAAA10",
      x"AAAAAAAAAAAA1020",
      x"AAAAAAAAAA102030",
      x"AAAAAAAA10203040",
      x"AAAAAA1020304050",
      x"AAAA102030405060",
      x"AA10203040506070",
      x"1020304050607080"
   );
   constant SDR_EXPECTED : u64_arr_t(0 to 7) := (
      x"1020304050607080",
      x"20304050607080AA",
      x"304050607080AAAA",
      x"4050607080AAAAAA",
      x"50607080AAAAAAAA",
      x"607080AAAAAAAAAA",
      x"7080AAAAAAAAAAAA",
      x"80AAAAAAAAAAAAAA"
   );

   -- DUT signals
   signal clk               : std_logic := '0';
   signal cpu_reset         : std_logic := '1';
   signal cpu_ss_reset      : std_logic := '1';
   signal ss_load           : std_logic := '0';
   signal ss_data           : std_logic_vector(63 downto 0) := (others => '0');
   signal ss_adr            : unsigned(11 downto 0) := (others => '0');
   signal ss_wren           : std_logic := '0';

   signal mem_request       : std_logic;
   signal mem_rnw           : std_logic;
   signal mem_address       : unsigned(31 downto 0);
   signal mem_req64         : std_logic;
   signal mem_size          : unsigned(2 downto 0);
   signal mem_writeMask     : std_logic_vector(7 downto 0);
   signal mem_dataWrite     : std_logic_vector(63 downto 0);
   signal mem_dataRead      : std_logic_vector(63 downto 0);
   signal mem_done          : std_logic;

   signal rdram_request     : std_logic;
   signal rdram_rnw         : std_logic;
   signal rdram_address     : unsigned(27 downto 0);
   signal rdram_burstcount  : unsigned(9 downto 0);
   signal rdram_writeMask   : std_logic_vector(7 downto 0);
   signal rdram_dataWrite   : std_logic_vector(63 downto 0);
   signal rdram_done        : std_logic := '0';
   signal rdram_dataRead    : std_logic_vector(63 downto 0) := (others => '0');
   signal rdram_granted2x   : std_logic := '0';
   signal ddr3_DOUT         : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY   : std_logic := '0';

   signal bus_PIF_addr      : unsigned(10 downto 0);
   signal bus_PIF_read      : std_logic;
   signal bus_PIF_write     : std_logic;
   signal bus_PIF_dataRead  : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_PIF_done      : std_logic := '0';

   -- Protected RDRAM storage (VHDL-2008 compliant shared variable)
   type rdram_pt is protected
      procedure write_word(idx : natural; val : std_logic_vector(63 downto 0));
      impure function read_word(idx : natural) return std_logic_vector;
   end protected rdram_pt;

   type rdram_pt is protected body
      variable mem : ram_t := (others => (others => '0'));
      procedure write_word(idx : natural; val : std_logic_vector(63 downto 0)) is
      begin
         mem(idx) := val;
      end procedure;
      impure function read_word(idx : natural) return std_logic_vector is
      begin
         return mem(idx);
      end function;
   end protected body rdram_pt;

   shared variable rdram : rdram_pt;

   -- MIPS III instruction encoders
   constant MIPS_NOP     : unsigned(31 downto 0) := x"00000000";
   constant MIPS_ERET    : unsigned(31 downto 0) := x"42000018";
   constant MIPS_TLBWI   : unsigned(31 downto 0) := x"42000002";
   constant MIPS_SYSCALL : unsigned(31 downto 0) := x"0000000C";
   constant MIPS_SPIN    : unsigned(31 downto 0) := x"1000FFFF";

   function mips_i(op : natural; rs, rt : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return to_unsigned(op, 6) & to_unsigned(rs, 5) & to_unsigned(rt, 5) & imm;
   end function;

   function mips_lui(rt : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return mips_i(16#0F#, 0, rt, imm);
   end function;

   function mips_ori(rt, rs : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return mips_i(16#0D#, rs, rt, imm);
   end function;

   function mips_addiu(rt, rs : natural; imm : unsigned(15 downto 0)) return unsigned is
   begin
      return mips_i(16#09#, rs, rt, imm);
   end function;

   function mips_sll(rd, rt, sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "000000";
   end function;

   function mips_or(rd, rs, rt : natural) return unsigned is
   begin
      return "000000" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & to_unsigned(rd, 5) & "00000" & "100101";
   end function;

   function mips_dsll32(rd, rt, sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "111100";
   end function;

   function mips_dsrl32(rd, rt, sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "111110";
   end function;

   function mips_jr(rs : natural) return unsigned is
   begin
      return "000000" & to_unsigned(rs, 5) & 15x"0" & "001000";
   end function;

   function mips_j(target_va : unsigned(31 downto 0)) return unsigned is
   begin
      return "000010" & target_va(27 downto 2);
   end function;

   function mips_beq(rs, rt : natural; off : unsigned(15 downto 0)) return unsigned is
   begin
      return mips_i(16#04#, rs, rt, off);
   end function;

   function mips_bne(rs, rt : natural; off : integer) return unsigned is
   begin
      return mips_i(16#05#, rs, rt, unsigned(to_signed(off, 16)));
   end function;

   function mips_addu(rd, rs, rt : natural) return unsigned is
   begin
      return "000000" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & to_unsigned(rd, 5) & "00000" & "100001";
   end function;

   function mips_srl(rd, rt, sa : natural) return unsigned is
   begin
      return "000000" & "00000" & to_unsigned(rt, 5) & to_unsigned(rd, 5) & to_unsigned(sa, 5) & "000010";
   end function;

   function mips_mult(rs, rt : natural) return unsigned is
   begin
      return "000000" & to_unsigned(rs, 5) & to_unsigned(rt, 5) & 10x"0" & "011000";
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

   function mips_mfc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00000" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_dmfc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00001" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_mtc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00100" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_dmtc1(rt, fs : natural) return unsigned is
   begin
      return "010001" & "00101" & to_unsigned(rt, 5) & to_unsigned(fs, 5) & 11x"0";
   end function;

   function mips_cache(op : natural; base : natural; off : unsigned(15 downto 0)) return unsigned is
   begin
      return mips_i(16#2F#, base, op, off);
   end function;

   -- RDRAM byte/word/dword helpers (in N64_R2, byte[k] sits at rdram_word(8*k+7 downto 8*k))
   procedure ram_write_byte(paddr : natural; val : unsigned(7 downto 0)) is
      variable widx : natural := paddr / 8;
      variable lane : natural := paddr mod 8;
      variable w    : std_logic_vector(63 downto 0);
   begin
      w := rdram.read_word(widx);
      w(lane * 8 + 7 downto lane * 8) := std_logic_vector(val);
      rdram.write_word(widx, w);
   end procedure;

   impure function ram_read_byte(paddr : natural) return unsigned is
      variable widx : natural := paddr / 8;
      variable lane : natural := paddr mod 8;
      variable w    : std_logic_vector(63 downto 0);
      variable res  : unsigned(7 downto 0);
   begin
      w   := rdram.read_word(widx);
      res := unsigned(w(lane * 8 + 7 downto lane * 8));
      return res;
   end function;

   procedure ram_write_word_be(paddr : natural; val : unsigned(31 downto 0)) is
   begin
      ram_write_byte(paddr + 0, val(31 downto 24));
      ram_write_byte(paddr + 1, val(23 downto 16));
      ram_write_byte(paddr + 2, val(15 downto  8));
      ram_write_byte(paddr + 3, val( 7 downto  0));
   end procedure;

   impure function ram_read_word_be(paddr : natural) return unsigned is
      variable res : unsigned(31 downto 0);
   begin
      res := ram_read_byte(paddr + 0) & ram_read_byte(paddr + 1) &
             ram_read_byte(paddr + 2) & ram_read_byte(paddr + 3);
      return res;
   end function;

   impure function ram_read_dword_be(paddr : natural) return unsigned is
      variable res : unsigned(63 downto 0);
   begin
      res := ram_read_word_be(paddr + 0) & ram_read_word_be(paddr + 4);
      return res;
   end function;

   -- Swap adjacent 32-bit instruction words in each 64-bit pair (VR4300 RE=1 fetch layout)
   procedure write_program_re(paddr : natural; prog : u32_arr_t; swap_pairs : boolean) is
      variable n    : natural := prog'length;
      variable w0   : unsigned(31 downto 0);
      variable w1   : unsigned(31 downto 0);
      variable i    : natural := 0;
   begin
      while i < n loop
         w0 := prog(prog'left + i);
         if i + 1 < n then
            w1 := prog(prog'left + i + 1);
         else
            w1 := MIPS_NOP;
         end if;
         if swap_pairs then
            ram_write_word_be(paddr + i * 4,     w1);
            ram_write_word_be(paddr + i * 4 + 4, w0);
         else
            ram_write_word_be(paddr + i * 4,     w0);
            ram_write_word_be(paddr + i * 4 + 4, w1);
         end if;
         i := i + 2;
      end loop;
   end procedure;

   function re_xor_addr(vaddr : unsigned(31 downto 0); nbytes : natural) return unsigned is
   begin
      case nbytes is
         when 8      => return vaddr;
         when 4      => return vaddr xor x"00000004";
         when 2      => return vaddr xor x"00000006";
         when 1      => return vaddr xor x"00000007";
         when others => return vaddr;
      end case;
   end function;

   function read_fixture_be(off : natural; nbytes : natural; is_signed : boolean) return unsigned is
      variable val : unsigned(63 downto 0) := (others => '0');
   begin
      for b in 0 to nbytes - 1 loop
         val := val(55 downto 0) & RE_FIXTURE(off + b);
      end loop;
      if is_signed then
         case nbytes is
            when 1      => return unsigned(resize(signed(val(7 downto 0)), 64));
            when 2      => return unsigned(resize(signed(val(15 downto 0)), 64));
            when 4      => return unsigned(resize(signed(val(31 downto 0)), 64));
            when others => return val;
         end case;
      else
         return val;
      end if;
   end function;

begin

   dut_cpu : entity work.cpu
      port map (
         clk1x             => clk,
         clk93             => clk,
         clk2x             => clk,
         ce_1x             => '1',
         ce_93             => '1',
         reset_1x          => cpu_reset,
         reset_93          => cpu_reset,
         preNMI            => '0',
         INSTRCACHEON      => '1',
         DATACACHEON       => '1',
         DATACACHESLOW     => "0000",
         DATACACHEFORCEWEB => '0',
         DATACACHETLBON    => '1',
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
         mem_request       => mem_request,
         mem_rnw           => mem_rnw,
         mem_address       => mem_address,
         mem_req64         => mem_req64,
         mem_size          => mem_size,
         mem_writeMask     => mem_writeMask,
         mem_dataWrite     => mem_dataWrite,
         mem_dataRead      => mem_dataRead,
         mem_done          => mem_done,
         rdram_granted2x   => rdram_granted2x,
         rdram_done        => rdram_done,
         ddr3_DOUT         => ddr3_DOUT,
         ddr3_DOUT_READY   => ddr3_DOUT_READY,
         ram_done          => '0',
         ram_rnw           => '1',
         ram_dataRead      => (others => '0'),
         cpu_done          => open,
         cpu_export        => open,
         SS_reset          => cpu_ss_reset,
         loading_savestate => ss_load,
         SS_DataWrite      => ss_data,
         SS_Adr            => ss_adr,
         SS_wren_CPU       => ss_wren,
         SS_rden_CPU       => '0',
         SS_DataRead_CPU   => open,
         SS_idle           => open,
         debug_pc          => open
      );

   dut_mux : entity work.memorymux
      port map (
         clk1x                => clk,
         ce                   => '1',
         reset                => cpu_reset,
         FASTBUS              => '1',
         FASTRAM              => '1',
         error                => open,
         mem_request          => mem_request,
         mem_rnw              => mem_rnw,
         mem_address          => mem_address,
         mem_req64            => mem_req64,
         mem_size             => mem_size,
         mem_writeMask        => mem_writeMask,
         mem_dataWrite        => mem_dataWrite,
         mem_dataRead         => mem_dataRead,
         mem_done             => mem_done,
         rdram_request        => rdram_request,
         rdram_rnw            => rdram_rnw,
         rdram_address        => rdram_address,
         rdram_burstcount     => rdram_burstcount,
         rdram_writeMask      => rdram_writeMask,
         rdram_dataWrite      => rdram_dataWrite,
         rdram_done           => rdram_done,
         rdram_dataRead       => rdram_dataRead,
         bus_RDR_addr         => open,
         bus_RDR_dataWrite    => open,
         bus_RDR_read         => open,
         bus_RDR_write        => open,
         bus_RDR_dataRead     => (others => '0'),
         bus_RDR_done         => '0',
         bus_RSP_addr         => open,
         bus_RSP_dataWrite    => open,
         bus_RSP_read         => open,
         bus_RSP_write        => open,
         bus_RSP_dataRead     => (others => '0'),
         bus_RSP_done         => '0',
         bus_RDP_addr         => open,
         bus_RDP_dataWrite    => open,
         bus_RDP_read         => open,
         bus_RDP_write        => open,
         bus_RDP_dataRead     => (others => '0'),
         bus_RDP_done         => '0',
         clearRepeat          => open,
         bus_MI_addr          => open,
         bus_MI_dataWrite     => open,
         bus_MI_read          => open,
         bus_MI_write         => open,
         bus_MI_dataRead      => (others => '0'),
         bus_MI_done          => '0',
         repeatCount          => (others => '0'),
         repeatOn             => '0',
         bus_VI_addr          => open,
         bus_VI_dataWrite     => open,
         bus_VI_read          => open,
         bus_VI_write         => open,
         bus_VI_dataRead      => (others => '0'),
         bus_VI_done          => '0',
         bus_AI_addr          => open,
         bus_AI_dataWrite     => open,
         bus_AI_read          => open,
         bus_AI_write         => open,
         bus_AI_dataRead      => (others => '0'),
         bus_AI_done          => '0',
         bus_PIreg_addr       => open,
         bus_PIreg_dataWrite  => open,
         bus_PIreg_read       => open,
         bus_PIreg_write      => open,
         bus_PIreg_dataRead   => (others => '0'),
         bus_PIreg_done       => '0',
         bus_RI_addr          => open,
         bus_RI_dataWrite     => open,
         bus_RI_read          => open,
         bus_RI_write         => open,
         bus_RI_dataRead      => (others => '0'),
         bus_RI_done          => '0',
         bus_SI_addr          => open,
         bus_SI_dataWrite     => open,
         bus_SI_read          => open,
         bus_SI_write         => open,
         bus_SI_dataRead      => (others => '0'),
         bus_SI_done          => '0',
         bus_PIcart_addr      => open,
         bus_PIcart_dataWrite => open,
         bus_PIcart_read      => open,
         bus_PIcart_write     => open,
         bus_PIcart_dataRead  => (others => '0'),
         bus_PIcart_done      => '0',
         bus_PIF_addr         => bus_PIF_addr,
         bus_PIF_dataWrite    => open,
         bus_PIF_read         => bus_PIF_read,
         bus_PIF_write        => bus_PIF_write,
         bus_PIF_dataRead     => bus_PIF_dataRead,
         bus_PIF_done         => bus_PIF_done
      );

   -- RDRAM + tiny PIF boot-trampoline responder
   mem_responder : process (clk)
      type rstate_t is (R_IDLE, R_WAIT_SINGLE, R_BURST_STREAM, R_BURST_COMMIT, R_BURST_DONE);
      variable rstate     : rstate_t := R_IDLE;
      variable wait_cnt   : natural range 0 to 4 := 0;
      variable req_word   : natural := 0;
      variable req_burst  : natural := 1;
      variable req_rnw    : std_logic := '1';
      variable req_wmask  : std_logic_vector(7 downto 0) := (others => '0');
      variable req_wdata  : std_logic_vector(63 downto 0) := (others => '0');
      variable beat       : natural range 0 to 7 := 0;
      variable tmp_word   : std_logic_vector(63 downto 0);

      variable pif_pend   : boolean := false;
      variable pif_cnt    : natural range 0 to 3 := 0;
      variable pif_addr_v : unsigned(10 downto 0) := (others => '0');
      variable pif_word   : unsigned(31 downto 0);
   begin
      if rising_edge(clk) then
         rdram_done      <= '0';
         rdram_granted2x <= '0';
         ddr3_DOUT_READY <= '0';
         bus_PIF_done    <= '0';

         if cpu_reset = '1' then
            rstate   := R_IDLE;
            pif_pend := false;
         else
            -- PIF boot ROM stub at 0x1FC0_0000: jump straight to uncached kernel trampoline 0xA000_0400
            if bus_PIF_read = '1' or bus_PIF_write = '1' then
               pif_pend   := true;
               pif_cnt    := 2;
               pif_addr_v := bus_PIF_addr;
            elsif pif_pend then
               if pif_cnt > 1 then
                  pif_cnt := pif_cnt - 1;
               else
                  pif_pend     := false;
                  bus_PIF_done <= '1';
                  case to_integer(pif_addr_v(5 downto 2)) is
                     when 0      => pif_word := mips_lui(26, x"A000");
                     when 1      => pif_word := mips_ori(26, 26, to_unsigned(KERNEL_TRAMP_PA, 16));
                     when 2      => pif_word := mips_jr(26);
                     when others => pif_word := MIPS_NOP;
                  end case;
                  bus_PIF_dataRead <= std_logic_vector(pif_word);
               end if;
            end if;

            -- RDRAM responder (single-beat uncached R/W + 2-beat D-cache / 4-beat I-cache fills)
            case rstate is
               when R_IDLE =>
                  if rdram_request = '1' then
                     req_word  := to_integer(rdram_address(14 downto 3));
                     req_burst := to_integer(rdram_burstcount);
                     req_rnw   := rdram_rnw;
                     req_wmask := rdram_writeMask;
                     req_wdata := rdram_dataWrite;
                     if rdram_rnw = '1' and req_burst > 1 then
                        rdram_granted2x <= '1';
                        beat            := 0;
                        rstate          := R_BURST_STREAM;
                     else
                        wait_cnt := 2;
                        rstate   := R_WAIT_SINGLE;
                     end if;
                  end if;

               when R_WAIT_SINGLE =>
                  if wait_cnt > 1 then
                     wait_cnt := wait_cnt - 1;
                  else
                     if req_rnw = '0' then
                        tmp_word := rdram.read_word(req_word);
                        for b in 0 to 7 loop
                           if req_wmask(b) = '1' then
                              tmp_word(b * 8 + 7 downto b * 8) := req_wdata(b * 8 + 7 downto b * 8);
                           end if;
                        end loop;
                        rdram.write_word(req_word, tmp_word);
                     else
                        rdram_dataRead <= rdram.read_word(req_word);
                     end if;
                     rdram_done <= '1';
                     rstate     := R_IDLE;
                  end if;

               when R_BURST_STREAM =>
                  ddr3_DOUT       <= rdram.read_word(req_word + beat);
                  ddr3_DOUT_READY <= '1';
                  if beat + 1 = req_burst then
                     rstate := R_BURST_COMMIT;
                  else
                     beat := beat + 1;
                  end if;

               when R_BURST_COMMIT =>
                  -- Extra cycle so dcache_data fill buffer settles before ram_done
                  rstate := R_BURST_DONE;

               when R_BURST_DONE =>
                  rdram_dataRead <= rdram.read_word(req_word);
                  rdram_done     <= '1';
                  rstate         := R_IDLE;
            end case;
         end if;
      end if;
   end process;

   stim : process
      procedure tick is
      begin
         clk <= '0';
         wait for 5 ns;
         clk <= '1';
         wait for 5 ns;
      end procedure;

      procedure check_u(label_str : string; actual, expected : unsigned) is
      begin
         assert actual = expected
            report label_str & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(actual)
            severity error;
      end procedure;

      -- Install kernel trampoline (TLB setup + ERET) and exception handlers into RDRAM
      procedure install_kernel_firmware is
         variable pc : natural;
         procedure emit(w : unsigned(31 downto 0)) is
         begin
            ram_write_word_be(pc, w);
            pc := pc + 4;
         end procedure;
         procedure emit_tlb(idx : natural; vpn2 : unsigned(31 downto 0); pa0, pa1 : natural; c0, c1 : natural) is
            variable elo0 : unsigned(31 downto 0);
            variable elo1 : unsigned(31 downto 0);
         begin
            elo0 := to_unsigned((pa0 / 4096) * 64 + c0 * 8 + 7, 32); -- D=1, V=1, G=1
            elo1 := to_unsigned((pa1 / 4096) * 64 + c1 * 8 + 7, 32);
            emit(mips_addiu(8, 0, to_unsigned(idx, 16)));
            emit(mips_mtc0(8, 0)); -- Index
            emit(mips_mtc0(0, 5)); -- PageMask = 4K
            emit(mips_lui(8, vpn2(31 downto 16)));
            emit(mips_ori(8, 8, vpn2(15 downto 0)));
            emit(mips_mtc0(8, 10)); -- EntryHi
            emit(mips_lui(8, elo0(31 downto 16)));
            emit(mips_ori(8, 8, elo0(15 downto 0)));
            emit(mips_mtc0(8, 2)); -- EntryLo0
            emit(mips_lui(8, elo1(31 downto 16)));
            emit(mips_ori(8, 8, elo1(15 downto 0)));
            emit(mips_mtc0(8, 3)); -- EntryLo1
            emit(MIPS_NOP);
            emit(MIPS_NOP);
            emit(MIPS_TLBWI);
            emit(MIPS_NOP);
            emit(MIPS_NOP);
         end procedure;
      begin
         -- Exception vectors at 0x8000_0000, 0x8000_0080, 0x8000_0180 -> jump to 0x8000_0200
         pc := 16#0000#;
         emit(mips_j(x"80000200")); emit(MIPS_NOP);
         pc := 16#0080#;
         emit(mips_j(x"80000200")); emit(MIPS_NOP);
         pc := 16#0180#;
         emit(mips_j(x"80000200")); emit(MIPS_NOP);

         -- Common exception handler @ 0x8000_0200 (runs in Kernel mode, EXL=1, RE inactive)
         pc := EXC_COMMON_PA;
         emit(mips_lui(26, x"A000"));                                          -- $k0 = 0xA000_0000
         emit(mips_dmfc0(27, 13)); emit(mips_i(16#3F#, 26, 27, to_unsigned(MAILBOX_PA + MB_CAUSE, 16)));
         emit(mips_dmfc0(27, 14)); emit(mips_i(16#3F#, 26, 27, to_unsigned(MAILBOX_PA + MB_EPC, 16)));
         emit(mips_dmfc0(27, 12)); emit(mips_i(16#3F#, 26, 27, to_unsigned(MAILBOX_PA + MB_STATUS, 16)));
         emit(mips_dmfc0(27,  8)); emit(mips_i(16#3F#, 26, 27, to_unsigned(MAILBOX_PA + MB_BADVADDR, 16)));
         emit(mips_i(16#3F#, 26,  2, to_unsigned(MAILBOX_PA + MB_V0, 16)));    -- sd $v0
         emit(mips_i(16#3F#, 26,  9, to_unsigned(MAILBOX_PA + MB_T1, 16)));    -- sd $t1
         emit(mips_i(16#3F#, 26, 11, to_unsigned(MAILBOX_PA + MB_T3, 16)));    -- sd $t3
         -- Optional D-cache writeback-invalidate (2 x 16B lines) if CFG_WB_ADDR /= 0
         emit(mips_i(16#23#, 26, 27, to_unsigned(CFG_PA + CFG_WB_ADDR, 16)));  -- lw $k1, CFG_WB_ADDR
         emit(mips_beq(27, 0, x"0004"));                                       -- skip 3 instrs if 0
         emit(MIPS_NOP);
         emit(mips_cache(16#15#, 27, x"0000"));                                -- DataHitWriteBackInvalidate +0
         emit(mips_cache(16#15#, 27, x"0010"));                                -- DataHitWriteBackInvalidate +16
         emit(MIPS_NOP);
         -- Write completion magic
         emit(mips_lui(27, DONE_MAGIC(31 downto 16)));
         emit(mips_ori(27, 27, DONE_MAGIC(15 downto 0)));
         emit(mips_i(16#2B#, 26, 27, to_unsigned(MAILBOX_PA + MB_DONE, 16)));  -- sw magic
         emit(MIPS_SPIN);
         emit(MIPS_NOP);

         -- Kernel trampoline @ 0xA000_0400
         pc := KERNEL_TRAMP_PA;
         -- Status: CU1=1, FR=1, BEV=0, EXL=1, ERL=0, KX=SX=UX=1 (kernel mode)
         emit(mips_lui(8, x"2400"));
         emit(mips_ori(8, 8, x"00E2"));
         emit(mips_mtc0(8, 12));
         emit(MIPS_NOP); emit(MIPS_NOP); emit(MIPS_NOP);
         -- Map TLB entries 20 (code cached/uncached) and 21 (data cached/uncached)
         emit_tlb(20, CODE_CACHED_VA, CODE_CACHED_PA, CODE_UNCACHED_PA, 3, 2);
         emit_tlb(21, DATA_CACHED_VA, DATA_CACHED_PA, DATA_UNCACHED_PA, 3, 2);
         -- Load EPC and target Status from CFG_PA and ERET into user/target mode
         emit(mips_lui(26, x"A000"));
         emit(mips_i(16#23#, 26, 8, to_unsigned(CFG_PA + CFG_ENTRY_VA, 16)));
         emit(mips_mtc0(8, 14)); -- EPC
         emit(mips_i(16#23#, 26, 8, to_unsigned(CFG_PA + CFG_STATUS, 16)));
         emit(mips_mtc0(8, 12)); -- Status (with EXL=1, ERET clears EXL)
         emit(MIPS_NOP); emit(MIPS_NOP); emit(MIPS_NOP); emit(MIPS_NOP);
         emit(MIPS_ERET);
         emit(MIPS_NOP);
      end procedure;

      procedure init_fixture is
      begin
         for i in 0 to 15 loop
            ram_write_byte(DATA_CACHED_PA   + DATA_OFFSET + i, RE_FIXTURE(i));
            ram_write_byte(DATA_UNCACHED_PA + DATA_OFFSET + i, RE_FIXTURE(i));
         end loop;
      end procedure;

      procedure init_pages is
         constant AA64 : std_logic_vector(63 downto 0) := x"AAAAAAAAAAAAAAAA";
      begin
         for i in (MAILBOX_PA / 8) to ((MAILBOX_PA + 256) / 8 - 1) loop
            rdram.write_word(i, (others => '0'));
         end loop;
         for i in 0 to 15 loop
            rdram.write_word(CODE_CACHED_PA / 8 + i,   (others => '0'));
            rdram.write_word(CODE_UNCACHED_PA / 8 + i, (others => '0'));
         end loop;
         for i in 0 to 3 loop
            rdram.write_word((DATA_CACHED_PA   + STORE_OFFSET) / 8 + i, AA64);
            rdram.write_word((DATA_UNCACHED_PA + STORE_OFFSET) / 8 + i, AA64);
         end loop;
      end procedure;

      procedure run_case(
         label_str  : string;
         entry_va   : unsigned(31 downto 0);
         status_val : unsigned(31 downto 0);
         wb_addr    : unsigned(31 downto 0) := x"00000000";
         exp_exc    : unsigned(4 downto 0)  := EXC_SYS
      ) is
         variable done : boolean := false;
      begin
         ram_write_word_be(CFG_PA + CFG_ENTRY_VA, entry_va);
         ram_write_word_be(CFG_PA + CFG_STATUS,   status_val);
         ram_write_word_be(CFG_PA + CFG_WB_ADDR,  wb_addr);
         ram_write_word_be(MAILBOX_PA + MB_DONE,  x"00000000");

         -- Reset CPU & caches cleanly (CLEARCACHE needs 512 cycles during SS_reset)
         cpu_ss_reset <= '1';
         cpu_reset    <= '1';
         tick;
         tick;
         cpu_ss_reset <= '0';
         for i in 1 to 520 loop
            tick;
         end loop;
         cpu_reset <= '0';

         for cyc in 1 to 4000 loop
            tick;
            if ram_read_word_be(MAILBOX_PA + MB_DONE) = DONE_MAGIC then
               done := true;
               exit;
            end if;
         end loop;

         assert done
            report label_str & ": timed out waiting for exception mailbox"
            severity failure;

         check_u(label_str & " Cause.ExcCode",
                 ram_read_dword_be(MAILBOX_PA + MB_CAUSE)(6 downto 2), exp_exc);
      end procedure;

      function user_re_status(
         mode64 : boolean;
         cu0_en : boolean := false;
         fr_en  : boolean := true;
         re_en  : boolean := true
      ) return unsigned is
         variable s : unsigned(31 downto 0);
      begin
         s := SR_CU1 or SR_KSU_USER or SR_EXL;
         if re_en then
            s := s or SR_RE;
         end if;
         if fr_en then
            s := s or SR_FR;
         end if;
         if mode64 then
            s := s or SR_KX_SX_UX;
         end if;
         if cu0_en then
            s := s or SR_CU0;
         end if;
         return s;
      end function;

      variable prog       : u32_arr_t(0 to 63);
      variable plen       : natural := 0;
      variable loop_idx   : natural := 0;
      variable base_va    : unsigned(31 downto 0);
      variable base_pa    : natural;
      variable wb_va      : unsigned(31 downto 0);
      variable eff_va     : unsigned(31 downto 0);
      variable eff_off    : natural;
      variable exp64      : unsigned(63 downto 0);
      variable act64      : unsigned(63 downto 0);
      variable line_orig  : u8_arr_t(0 to 31);
      variable ss_pc      : unsigned(31 downto 0);
      variable ss_status  : unsigned(31 downto 0);
      variable tlb_w0     : std_logic_vector(63 downto 0);
      variable tlb_w1     : std_logic_vector(63 downto 0);
      variable ss_done    : boolean;

      procedure emit(w : unsigned(31 downto 0)) is
      begin
         prog(plen) := w;
         plen := plen + 1;
      end procedure;

      procedure emit_u32(reg : natural; val : unsigned(31 downto 0)) is
      begin
         emit(mips_lui(reg, val(31 downto 16)));
         emit(mips_ori(reg, reg, val(15 downto 0)));
      end procedure;

      procedure emit_u64(reg, tmp : natural; val : unsigned(63 downto 0)) is
      begin
         emit_u32(reg, val(63 downto 32));
         emit(mips_dsll32(reg, reg, 0));
         emit_u32(tmp, val(31 downto 0));
         emit(mips_dsll32(tmp, tmp, 0));
         emit(mips_dsrl32(tmp, tmp, 0));
         emit(mips_or(reg, reg, tmp));
      end procedure;

      procedure load_prog(paddr : natural; swap_pairs : boolean := true) is
      begin
         write_program_re(paddr, prog(0 to plen - 1), swap_pairs);
         plen := 0;
      end procedure;

      procedure run_partial_loads(
         label_str : string;
         opcode    : natural;
         is_64     : boolean;
         cached    : boolean;
         mode64    : boolean;
         seed      : unsigned(63 downto 0);
         expected  : u64_arr_t
      ) is
         variable va : unsigned(31 downto 0);
      begin
         if cached then
            va := DATA_CACHED_VA + DATA_OFFSET;
         else
            va := DATA_UNCACHED_VA + DATA_OFFSET;
         end if;
         for off in expected'range loop
            init_pages;
            emit_u32(8, va);
            if is_64 then
               emit_u64(9, 10, seed);
            else
               emit_u32(9, seed(31 downto 0));
            end if;
            emit(mips_i(opcode, 8, 9, to_unsigned(off, 16)));
            emit(MIPS_SYSCALL);
            load_prog(CODE_CACHED_PA);
            run_case(label_str & " off=" & integer'image(off), CODE_CACHED_VA, user_re_status(mode64));
            check_u(label_str & " off=" & integer'image(off),
                    ram_read_dword_be(MAILBOX_PA + MB_T1), expected(off));
         end loop;
      end procedure;

      procedure run_partial_stores(
         label_str : string;
         opcode    : natural;
         is_64     : boolean;
         cached    : boolean;
         mode64    : boolean;
         val       : unsigned(63 downto 0);
         expected  : u64_arr_t
      ) is
         variable va  : unsigned(31 downto 0);
         variable pa  : natural;
         variable wb  : unsigned(31 downto 0);
      begin
         if cached then
            va := DATA_CACHED_VA + STORE_OFFSET;
            pa := DATA_CACHED_PA + STORE_OFFSET;
            wb := va;
         else
            va := DATA_UNCACHED_VA + STORE_OFFSET;
            pa := DATA_UNCACHED_PA + STORE_OFFSET;
            wb := x"00000000";
         end if;
         for off in expected'range loop
            init_pages;
            emit_u32(8, va);
            if is_64 then
               emit_u64(9, 10, val);
            else
               emit_u32(9, val(31 downto 0));
            end if;
            emit(mips_i(opcode, 8, 9, to_unsigned(off, 16)));
            emit(MIPS_SYSCALL);
            load_prog(CODE_CACHED_PA);
            run_case(label_str & " off=" & integer'image(off), CODE_CACHED_VA, user_re_status(mode64), wb);
            check_u(label_str & " off=" & integer'image(off), ram_read_dword_be(pa), expected(off));
            check_u(label_str & " qword1 untouched", ram_read_dword_be(pa + 8), x"AAAAAAAAAAAAAAAA");
         end loop;
      end procedure;

      procedure write_re_switch_prefix(
         va        : unsigned(31 downto 0);
         fill_insn : unsigned(31 downto 0);
         mode64    : boolean
      ) is
      begin
         emit_u32(8, va);
         emit(fill_insn);
         emit_u32(10, user_re_status(mode64, cu0_en => true, re_en => false));
         emit(mips_mtc0(10, 12)); -- clear RE=0, set EXL=1
         emit(MIPS_NOP); emit(MIPS_NOP); emit(MIPS_NOP); emit(MIPS_NOP);
         load_prog(CODE_CACHED_PA, true);
      end procedure;

      type load_spec_t is record
         opcode  : natural;
         nbytes  : natural;
         is_sgn  : boolean;
         is_cop1 : boolean;
         only64  : boolean;
      end record;
      type load_spec_arr_t is array (natural range <>) of load_spec_t;
      constant LOAD_SPECS : load_spec_arr_t(0 to 8) := (
         (16#20#, 1, true,  false, false), -- LB
         (16#24#, 1, false, false, false), -- LBU
         (16#21#, 2, true,  false, false), -- LH
         (16#25#, 2, false, false, false), -- LHU
         (16#23#, 4, true,  false, false), -- LW
         (16#27#, 4, false, false, true ), -- LWU
         (16#37#, 8, false, false, true ), -- LD
         (16#31#, 4, true,  true,  false), -- LWC1
         (16#35#, 8, false, true,  true )  -- LDC1
      );

      type store_spec_t is record
         opcode  : natural;
         nbytes  : natural;
         is_cop1 : boolean;
         only64  : boolean;
         val     : unsigned(63 downto 0);
      end record;
      type store_spec_arr_t is array (natural range <>) of store_spec_t;
      constant STORE_SPECS : store_spec_arr_t(0 to 5) := (
         (16#28#, 1, false, false, x"0000000000000081"), -- SB
         (16#29#, 2, false, false, x"00000000000092A3"), -- SH
         (16#2B#, 4, false, false, x"00000000B4C5D6E7"), -- SW
         (16#3F#, 8, false, true,  x"1122334455667788"), -- SD
         (16#39#, 4, true,  false, x"0000000089ABCDEF"), -- SWC1
         (16#3D#, 8, true,  true,  x"0123456789ABCDEF")  -- SDC1
      );
   begin
      install_kernel_firmware;
      init_fixture;

      -- =======================================================================
      -- G1: RE user mode execute from uncached and cached code pages (UX=0/1)
      --     + Supervisor / Kernel mode immunity + taken branches
      -- =======================================================================
      for m64 in 0 to 1 loop
         init_pages;
         emit(mips_addiu(2, 0, x"0001")); -- v0 = 1
         emit(mips_sll(2, 2, 1));         -- v0 = 2
         emit(mips_addiu(2, 2, x"0003")); -- v0 = 5
         emit(MIPS_SYSCALL);
         write_program_re(CODE_CACHED_PA,   prog(0 to plen - 1), true);
         load_prog(CODE_UNCACHED_PA, true);

         run_case("G1 cached UX=" & integer'image(m64),   CODE_CACHED_VA,   user_re_status(m64 = 1));
         check_u("G1 cached v0",   ram_read_dword_be(MAILBOX_PA + MB_V0),  x"0000000000000005");
         check_u("G1 cached EPC",  ram_read_dword_be(MAILBOX_PA + MB_EPC)(31 downto 0), CODE_CACHED_VA + 12);

         run_case("G1 uncached UX=" & integer'image(m64), CODE_UNCACHED_VA, user_re_status(m64 = 1));
         check_u("G1 uncached v0", ram_read_dword_be(MAILBOX_PA + MB_V0),  x"0000000000000005");
         check_u("G1 uncached EPC", ram_read_dword_be(MAILBOX_PA + MB_EPC)(31 downto 0), CODE_UNCACHED_VA + 12);
      end loop;

      -- Supervisor and Kernel modes with Status.RE=1 must NOT swap fetches or loads
      for priv_i in 0 to 1 loop
         init_pages;
         emit_u32(8, DATA_CACHED_VA + DATA_OFFSET);
         emit(mips_i(16#23#, 8, 9, x"0000")); -- lw $t1, 0($t0) -> raw BE 0x08070605
         emit(MIPS_SYSCALL);
         load_prog(CODE_CACHED_PA, false); -- NOT swapped
         if priv_i = 0 then
            run_case("G1 supervisor RE=1 no-swap", CODE_CACHED_VA, SR_CU1 or SR_FR or SR_RE or SR_KSU_SUPER or SR_EXL);
         else
            run_case("G1 kernel RE=1 no-swap",     CODE_CACHED_VA, SR_CU1 or SR_FR or SR_RE or SR_EXL);
         end if;
         check_u("G1 non-user RE=1 LW raw", ram_read_dword_be(MAILBOX_PA + MB_T1), x"0000000008070605");
      end loop;

      -- G1b: Taken conditional branch (exercises FetchAddr2_re) on cached & uncached pages
      for cached in 0 to 1 loop
         init_pages;
         emit(mips_addiu(2, 0, x"0010")); -- v0 = 0x10
         emit(mips_beq(0, 0, x"0002"));   -- branch to index 4 (+16, even)
         emit(mips_addiu(2, 2, x"0001")); -- delay slot: v0 = 0x11
         emit(mips_addiu(2, 2, x"00FF")); -- skipped
         emit(mips_beq(0, 0, x"0002"));   -- branch to index 7 (+28, odd!)
         emit(mips_addiu(2, 2, x"0002")); -- delay slot: v0 = 0x13
         emit(mips_addiu(2, 2, x"00EE")); -- skipped
         emit(mips_addiu(2, 2, x"0004")); -- target at odd word: v0 = 0x17
         emit(MIPS_SYSCALL);
         if cached = 1 then
            load_prog(CODE_CACHED_PA);
            run_case("G1b branch cached", CODE_CACHED_VA, user_re_status(false));
            check_u("G1b branch cached EPC", ram_read_dword_be(MAILBOX_PA + MB_EPC)(31 downto 0), CODE_CACHED_VA + 32);
         else
            load_prog(CODE_UNCACHED_PA);
            run_case("G1b branch uncached", CODE_UNCACHED_VA, user_re_status(false));
            check_u("G1b branch uncached EPC", ram_read_dword_be(MAILBOX_PA + MB_EPC)(31 downto 0), CODE_UNCACHED_VA + 32);
         end if;
         check_u("G1b branch v0", ram_read_dword_be(MAILBOX_PA + MB_V0), x"0000000000000017");
      end loop;

      -- =======================================================================
      -- G2: RE user mode loads: cached/uncached + COP1 (UX=0/1)
      -- =======================================================================
      for m64 in 0 to 1 loop
         for cached in 0 to 1 loop
            if cached = 1 then
               base_va := DATA_CACHED_VA + DATA_OFFSET;
            else
               base_va := DATA_UNCACHED_VA + DATA_OFFSET;
            end if;
            for i in LOAD_SPECS'range loop
               if LOAD_SPECS(i).only64 and m64 = 0 then
                  next;
               end if;
               init_pages;
               emit_u32(8, base_va);
               emit(mips_i(LOAD_SPECS(i).opcode, 8, 9, x"0000"));
               if LOAD_SPECS(i).is_cop1 then
                  if LOAD_SPECS(i).nbytes = 8 then
                     emit(mips_dmfc1(9, 9));
                  else
                     emit(mips_mfc1(9, 9));
                  end if;
               end if;
               emit(MIPS_SYSCALL);
               load_prog(CODE_CACHED_PA);
               run_case("G2 load op=" & integer'image(LOAD_SPECS(i).opcode),
                        CODE_CACHED_VA, user_re_status(m64 = 1));
               eff_off := to_integer(re_xor_addr(base_va, LOAD_SPECS(i).nbytes) - base_va);
               exp64   := read_fixture_be(eff_off, LOAD_SPECS(i).nbytes, LOAD_SPECS(i).is_sgn);
               check_u("G2 load op=" & integer'image(LOAD_SPECS(i).opcode) &
                       " cached=" & integer'image(cached) & " ux=" & integer'image(m64),
                       ram_read_dword_be(MAILBOX_PA + MB_T1), exp64);
            end loop;
         end loop;
      end loop;

      -- G2b: Non-zero offset byte/half/word loads
      init_pages;
      emit_u32(8, DATA_CACHED_VA + DATA_OFFSET);
      emit(mips_i(16#24#, 8,  2, x"0001")); -- lbu $v0, 1($t0) -> 1 xor 7 = 6 -> 0x02
      emit(mips_i(16#25#, 8,  9, x"0002")); -- lhu $t1, 2($t0) -> 2 xor 6 = 4 -> 0x0403
      emit(mips_i(16#23#, 8, 11, x"0004")); -- lw  $t3, 4($t0) -> 4 xor 4 = 0 -> 0x08070605
      emit(MIPS_SYSCALL);
      load_prog(CODE_CACHED_PA);
      run_case("G2b non-zero offsets", CODE_CACHED_VA, user_re_status(false));
      check_u("G2b LBU +1", ram_read_dword_be(MAILBOX_PA + MB_V0), x"0000000000000002");
      check_u("G2b LHU +2", ram_read_dword_be(MAILBOX_PA + MB_T1), x"0000000000000403");
      check_u("G2b LW +4",  ram_read_dword_be(MAILBOX_PA + MB_T3), x"0000000008070605");

      -- G2c: Warm D-cache hit on LWL (+5 -> 5 xor 7 = 2 -> word 0 bytes [2..3] = 0x0605)
      --      and LWC1/SWC1 with FR=0 on odd FPU register $f9 (MEMWRITETYPE_COP1H) + sub-offset stores
      init_pages;
      eff_va := DATA_CACHED_VA + STORE_OFFSET;
      emit_u32(8, DATA_CACHED_VA + DATA_OFFSET);
      emit(mips_i(16#23#, 8, 2, x"0000")); -- warm cache line (LW +0 -> 0x04030201)
      emit_u32(9, x"00EF0102");
      emit(mips_i(16#22#, 8, 9, x"0005")); -- LWL +5 (warm hit) -> 0x06050102
      emit(mips_i(16#31#, 8, 9, x"0000")); -- LWC1 $f9, 0($t0) (FR=0 odd -> 0x04030201)
      emit_u32(10, eff_va);
      emit(mips_i(16#39#, 10, 9, x"0000")); -- SWC1 $f9, 0($t2) (MEMWRITETYPE_COP1H -> +4)
      emit(mips_i(16#28#, 10, 2, x"0001")); -- SB 0x01 at +1 -> 1 xor 7 = +6
      emit(mips_i(16#29#, 10, 2, x"0002")); -- SH 0x0201 at +2 -> 2 xor 6 = +4 (overwrites +4..+5)
      emit(MIPS_SYSCALL);
      load_prog(CODE_CACHED_PA);
      run_case("G2c warm LWL + FR=0 SWC1 + sub-offset stores",
               CODE_CACHED_VA, user_re_status(false, fr_en => false), eff_va);
      check_u("G2c warm LWL +5", ram_read_dword_be(MAILBOX_PA + MB_T1), x"0000000006050102");
      check_u("G2c FR=0 SWC1 + SB +1 + SH +2", ram_read_word_be(DATA_CACHED_PA + STORE_OFFSET + 4), x"02010101");

      -- =======================================================================
      -- G3: RE user mode stores: cached/uncached + COP1 (UX=0/1)
      -- =======================================================================
      for m64 in 0 to 1 loop
         for cached in 0 to 1 loop
            if cached = 1 then
               base_va := DATA_CACHED_VA + STORE_OFFSET;
               base_pa := DATA_CACHED_PA + STORE_OFFSET;
               wb_va   := base_va;
            else
               base_va := DATA_UNCACHED_VA + STORE_OFFSET;
               base_pa := DATA_UNCACHED_PA + STORE_OFFSET;
               wb_va   := x"00000000";
            end if;
            for i in STORE_SPECS'range loop
               if STORE_SPECS(i).only64 and m64 = 0 then
                  next;
               end if;
               init_pages;
               emit_u32(8, base_va);
               if STORE_SPECS(i).nbytes = 8 then
                  emit_u64(9, 10, STORE_SPECS(i).val);
               else
                  emit_u32(9, STORE_SPECS(i).val(31 downto 0));
               end if;
               if STORE_SPECS(i).is_cop1 then
                  if STORE_SPECS(i).nbytes = 8 then
                     emit(mips_dmtc1(9, 8));
                  else
                     emit(mips_mtc1(9, 8));
                  end if;
                  emit(mips_i(STORE_SPECS(i).opcode, 8, 8, x"0000"));
               else
                  emit(mips_i(STORE_SPECS(i).opcode, 8, 9, x"0000"));
               end if;
               emit(MIPS_SYSCALL);
               load_prog(CODE_CACHED_PA);
               run_case("G3 store op=" & integer'image(STORE_SPECS(i).opcode),
                        CODE_CACHED_VA, user_re_status(m64 = 1), wb_va);
               eff_va  := re_xor_addr(base_va, STORE_SPECS(i).nbytes);
               eff_off := to_integer(eff_va - base_va);
               exp64   := x"AAAAAAAAAAAAAAAA";
               for b in 0 to STORE_SPECS(i).nbytes - 1 loop
                  exp64((7 - (eff_off + b)) * 8 + 7 downto (7 - (eff_off + b)) * 8) :=
                     STORE_SPECS(i).val((STORE_SPECS(i).nbytes - 1 - b) * 8 + 7 downto
                                        (STORE_SPECS(i).nbytes - 1 - b) * 8);
               end loop;
               check_u("G3 store op=" & integer'image(STORE_SPECS(i).opcode) &
                       " cached=" & integer'image(cached) & " ux=" & integer'image(m64) & " qword0",
                       ram_read_dword_be(base_pa), exp64);
               check_u("G3 store op=" & integer'image(STORE_SPECS(i).opcode) & " qword1 untouched",
                       ram_read_dword_be(base_pa + 8), x"AAAAAAAAAAAAAAAA");
            end loop;
         end loop;
      end loop;

      -- =======================================================================
      -- G4: RE user mode LL/LLD/SC/SCD: swap + link (LLAddr ignored)
      -- =======================================================================
      for m64 in 0 to 1 loop
         for cached in 0 to 1 loop
            for is_64op in 0 to 1 loop
               if is_64op = 1 and m64 = 0 then
                  next;
               end if;
               init_pages;
               if cached = 1 then
                  base_va := DATA_CACHED_VA;
                  base_pa := DATA_CACHED_PA;
                  wb_va   := DATA_CACHED_VA + STORE_OFFSET;
               else
                  base_va := DATA_UNCACHED_VA;
                  base_pa := DATA_UNCACHED_PA;
                  wb_va   := x"00000000";
               end if;
               emit_u32(8, base_va + DATA_OFFSET);
               if is_64op = 0 then
                  emit(mips_i(16#30#, 8, 9, x"0000")); -- LL
               else
                  emit(mips_i(16#34#, 8, 9, x"0000")); -- LLD
               end if;
               emit(mips_or(11, 9, 0)); -- $t3 = loaded value
               emit_u32(8, base_va + STORE_OFFSET);
               if is_64op = 0 then
                  emit_u32(9, x"B4C5D6E7");
                  emit(mips_i(16#38#, 8, 9, x"0000")); -- SC
               else
                  emit_u64(9, 10, x"1122334455667788");
                  emit(mips_i(16#3C#, 8, 9, x"0000")); -- SCD
               end if;
               emit(MIPS_SYSCALL);
               load_prog(CODE_CACHED_PA);
               run_case("G4 linked 64=" & integer'image(is_64op),
                        CODE_CACHED_VA, user_re_status(m64 = 1), wb_va);

               check_u("G4 SC/SCD success", ram_read_dword_be(MAILBOX_PA + MB_T1), x"0000000000000001");
               if is_64op = 0 then
                  check_u("G4 LL loaded", ram_read_dword_be(MAILBOX_PA + MB_T3), x"0000000004030201");
                  check_u("G4 SC stored", ram_read_word_be(base_pa + STORE_OFFSET + 4), x"B4C5D6E7");
               else
                  check_u("G4 LLD loaded", ram_read_dword_be(MAILBOX_PA + MB_T3), x"0807060504030201");
                  check_u("G4 SCD stored", ram_read_dword_be(base_pa + STORE_OFFSET), x"1122334455667788");
               end if;
            end loop;
         end loop;
      end loop;

      -- =======================================================================
      -- G5: RE user mode partial loads matrix (all offsets, cached/uncached, UX=0/1)
      -- =======================================================================
      for m64 in 0 to 1 loop
         for cached in 0 to 1 loop
            run_partial_loads("G5 LWL", 16#22#, false, cached = 1, m64 = 1, x"0000000000EF0102", LWL_EXPECTED);
            run_partial_loads("G5 LWR", 16#26#, false, cached = 1, m64 = 1, x"0000000000EF0102", LWR_EXPECTED);
            if m64 = 1 then
               run_partial_loads("G5 LDL", 16#1A#, true, cached = 1, true, x"1122334455667788", LDL_EXPECTED);
               run_partial_loads("G5 LDR", 16#1B#, true, cached = 1, true, x"1122334455667788", LDR_EXPECTED);
            end if;
         end loop;
      end loop;

      -- =======================================================================
      -- G6: RE user mode partial stores matrix (all offsets, cached/uncached, UX=0/1)
      -- =======================================================================
      for m64 in 0 to 1 loop
         for cached in 0 to 1 loop
            run_partial_stores("G6 SWL", 16#2A#, false, cached = 1, m64 = 1, x"0000000050607080", SWL_EXPECTED);
            run_partial_stores("G6 SWR", 16#2E#, false, cached = 1, m64 = 1, x"0000000050607080", SWR_EXPECTED);
            if m64 = 1 then
               run_partial_stores("G6 SDL", 16#2C#, true, cached = 1, true, x"1020304050607080", SDL_EXPECTED);
               run_partial_stores("G6 SDR", 16#2D#, true, cached = 1, true, x"1020304050607080", SDR_EXPECTED);
            end if;
         end loop;
      end loop;

      -- =======================================================================
      -- G7: RE unmapped access keeps raw BadVAddr (no xor tweak) + AdEL + ifetch
      -- =======================================================================
      for m64 in 0 to 1 loop
         for i in 0 to 3 loop
            if i = 3 and m64 = 0 then
               next;
            end if;
            init_pages;
            emit_u32(8, UNMAPPED_DATA_VA);
            case i is
               when 0      => emit(mips_i(16#20#, 8, 9, x"0000")); -- LB
               when 1      => emit(mips_i(16#21#, 8, 9, x"0000")); -- LH
               when 2      => emit(mips_i(16#23#, 8, 9, x"0000")); -- LW
               when others => emit(mips_i(16#37#, 8, 9, x"0000")); -- LD
            end case;
            emit(MIPS_NOP);
            load_prog(CODE_CACHED_PA);
            run_case("G7 TLBL raw BadVAddr i=" & integer'image(i),
                     CODE_CACHED_VA, user_re_status(m64 = 1), x"00000000", EXC_TLBL);
            act64 := ram_read_dword_be(MAILBOX_PA + MB_BADVADDR);
            check_u("G7 BadVAddr raw i=" & integer'image(i) & " ux=" & integer'image(m64),
                    act64, x"00000000" & UNMAPPED_DATA_VA);
         end loop;
      end loop;

      -- G7b: Unaligned LW at DATA_CACHED_VA + 0x0201 -> AdEL with raw BadVAddr (no xor)
      init_pages;
      base_va := DATA_CACHED_VA + DATA_OFFSET + 1;
      emit_u32(8, base_va);
      emit(mips_i(16#23#, 8, 9, x"0000"));
      emit(MIPS_NOP);
      load_prog(CODE_CACHED_PA);
      run_case("G7b AdEL raw BadVAddr", CODE_CACHED_VA, user_re_status(false), x"00000000", EXC_ADEL);
      check_u("G7b AdEL BadVAddr raw", ram_read_dword_be(MAILBOX_PA + MB_BADVADDR), x"00000000" & base_va);

      -- G7c: Unmapped instruction fetch -> TLBL with raw BadVAddr & EPC (no xor 4)
      init_pages;
      run_case("G7c unmapped ifetch raw BadVAddr", UNMAPPED_DATA_VA, user_re_status(false), x"00000000", EXC_TLBL);
      check_u("G7c ifetch BadVAddr raw", ram_read_dword_be(MAILBOX_PA + MB_BADVADDR), x"00000000" & UNMAPPED_DATA_VA);
      check_u("G7c ifetch EPC raw",      ram_read_dword_be(MAILBOX_PA + MB_EPC),      x"00000000" & UNMAPPED_DATA_VA);

      -- =======================================================================
      -- G8: RE dcache single-pass: fill(RE=1) then writeback(RE=0)
      --     Overwrites backing RDRAM via KSEG1 with 0xEE after RE=1 fill and
      --     before RE=0 SB/writeback so a skipped fill or second RE=0 fill fails.
      -- =======================================================================
      for m64 in 0 to 1 loop
         init_pages;
         init_fixture;
         write_re_switch_prefix(DATA_CACHED_VA + DATA_OFFSET, mips_i(16#23#, 8, 9, x"0000"), m64 = 1);
         emit(mips_or(11, 9, 0));              -- save RE=1 LW result into $t3
         emit_u32(12, x"A0000000" + to_unsigned(DATA_CACHED_PA + DATA_OFFSET, 32));
         emit_u32(13, x"EEEEEEEE");
         for w in 0 to 3 loop
            emit(mips_i(16#2B#, 12, 13, to_unsigned(w * 4, 16))); -- clobber backing 16B line with 0xEE
         end loop;
         emit(mips_addiu(9, 0, x"005A"));
         emit(mips_i(16#28#, 8, 9, x"0000"));  -- sb 0x5A, 0($t0) hits RE=1-filled line under RE=0
         emit(mips_cache(16#19#, 8, x"0000")); -- DataHitWriteBack over 0xEE backing sentinel
         emit(MIPS_SYSCALL);
         load_prog(CODE_CACHED_PA + 40, false);

         run_case("G8 dcache RE1->RE0 ux=" & integer'image(m64),
                  CODE_CACHED_VA, user_re_status(m64 = 1, cu0_en => true));
         check_u("G8 RE=1 LW returned swapped word", ram_read_dword_be(MAILBOX_PA + MB_T3), x"0000000004030201");
         check_u("G8 dcache byte 0 = 0x5A", ram_read_byte(DATA_CACHED_PA + DATA_OFFSET), x"5A");
         for b in 1 to 15 loop
            check_u("G8 dcache byte " & integer'image(b),
                    ram_read_byte(DATA_CACHED_PA + DATA_OFFSET + b), RE_FIXTURE(b));
         end loop;
      end loop;

      -- =======================================================================
      -- G9: RE icache single-pass: fill(RE=1) then writeback(RE=0)
      --     Overwrites backing RDRAM via KSEG1 with 0xEE after RE=1 InstructionFill
      --     so a skipped fill or missed writeback leaves 0xEE and fails.
      -- =======================================================================
      for m64 in 0 to 1 loop
         init_pages;
         for b in 0 to 31 loop
            line_orig(b) := to_unsigned(16#40# + b, 8);
            ram_write_byte(CODE_CACHED_PA + 16#0200# + b, line_orig(b));
         end loop;
         write_re_switch_prefix(CODE_CACHED_VA + 16#0200#, mips_cache(16#14#, 8, x"0000"), m64 = 1);
         emit_u32(12, x"A0000000" + to_unsigned(CODE_CACHED_PA + 16#0200#, 32));
         emit_u32(13, x"EEEEEEEE");
         for w in 0 to 7 loop
            emit(mips_i(16#2B#, 12, 13, to_unsigned(w * 4, 16))); -- clobber backing 32B line with 0xEE
         end loop;
         emit(mips_cache(16#18#, 8, x"0000")); -- InstructionHitWriteBack under RE=0 over 0xEE
         emit(MIPS_SYSCALL);
         load_prog(CODE_CACHED_PA + 40, false);

         run_case("G9 icache RE1->RE0 ux=" & integer'image(m64),
                  CODE_CACHED_VA, user_re_status(m64 = 1, cu0_en => true));
         for b in 0 to 31 loop
            check_u("G9 icache byte " & integer'image(b),
                    ram_read_byte(CODE_CACHED_PA + 16#0200# + b), line_orig(b));
         end loop;
      end loop;

      -- =======================================================================
      -- G10: Savestate reset directly into User mode with Status.RE=1 (EXL=0, ERL=0)
      --      Verifies first fetched instruction uses RE word swap on both cached
      --      and uncached TLB-mapped pages while preserving raw PC/EPC.
      -- =======================================================================
      for cached in 0 to 1 loop
         ss_done := false;
         init_pages;
         -- Lane 0 (vAddr +0 -> phys +4): v0 = 0x11; Lane 1 (vAddr +4 -> phys +0): v0 += 0x22
         -- If the very first fetch failed to apply RE, it would execute +0 (0x22) then +4 (0x11)
         -- and leave v0 = 0x11 instead of 0x33!
         emit(mips_addiu(2, 0, x"0011")); -- PC+0: v0 = 0x11 (overwrites $v0)
         emit(mips_addiu(2, 2, x"0022")); -- PC+4: v0 = v0 + 0x22 = 0x33
         emit(MIPS_SYSCALL);              -- PC+8: trap with EPC = ss_pc + 8
         if cached = 1 then
            load_prog(CODE_CACHED_PA, true);
            ss_pc := CODE_CACHED_VA;
         else
            load_prog(CODE_UNCACHED_PA, true);
            ss_pc := CODE_UNCACHED_VA;
         end if;
         ram_write_word_be(CFG_PA + CFG_WB_ADDR, x"00000000");
         ram_write_word_be(MAILBOX_PA + MB_DONE, x"00000000");

         -- Reset caches & state, then load savestate registers + TLB entry 20 while reset='1'
         cpu_ss_reset <= '1';
         cpu_reset    <= '1';
         ss_load      <= '1';
         tick;
         tick;
         cpu_ss_reset <= '0';
         for i in 1 to 520 loop
            tick;
         end loop;

         -- ss_in(0) = PC
         ss_wren <= '1';
         ss_adr  <= to_unsigned(0, 12);
         ss_data <= x"00000000" & std_logic_vector(ss_pc);
         tick;
         -- cop0 ss_in(12) = Status: CU1=1, FR=1, RE=1, KSU=User, BEV=0, EXL=0, ERL=0
         ss_status := SR_CU1 or SR_FR or SR_RE or SR_KSU_USER;
         ss_adr  <= to_unsigned(64 + 12, 12);
         ss_data <= x"00000000" & std_logic_vector(ss_status);
         tick;
         -- TLB entry 20 (even word = phyAddr0/1 + cache0/1; odd word = virtAddr + G/V/D)
         tlb_w0 := (others => '0');
         tlb_w0(19 downto  0) := std_logic_vector(to_unsigned(CODE_CACHED_PA / 4096, 20));
         tlb_w0(51 downto 32) := std_logic_vector(to_unsigned(CODE_UNCACHED_PA / 4096, 20));
         tlb_w0(60 downto 58) := "011"; -- page 0 cached
         tlb_w0(63 downto 61) := "010"; -- page 1 uncached
         tlb_w1 := (others => '0');
         tlb_w1(26 downto 0)  := std_logic_vector(resize(CODE_CACHED_VA(31 downto 13), 27));
         tlb_w1(56)           := '1'; -- global
         tlb_w1(57)           := '1'; -- valid0
         tlb_w1(58)           := '1'; -- valid1
         tlb_w1(59)           := '1'; -- dirty0
         tlb_w1(60)           := '1'; -- dirty1
         ss_adr  <= to_unsigned(256 + 20 * 2, 12);
         ss_data <= tlb_w0;
         tick;
         ss_adr  <= to_unsigned(256 + 20 * 2 + 1, 12);
         ss_data <= tlb_w1;
         tick;
         ss_wren <= '0';
         -- Hold reset high 3 more ticks so cpu_cop0 loads ss_in(12) and cpu captures
         -- reverseEndian into fetch_is_re and fill_addrTag before releasing reset
         tick;
         tick;
         tick;
         cpu_reset <= '0';
         ss_load   <= '0';

         for cyc in 1 to 4000 loop
            tick;
            if ram_read_word_be(MAILBOX_PA + MB_DONE) = DONE_MAGIC then
               ss_done := true;
               exit;
            end if;
         end loop;
         assert ss_done
            report "G10 savestate RE=1 resume cached=" & integer'image(cached) & ": timed out"
            severity failure;
         check_u("G10 savestate ExcCode cached=" & integer'image(cached),
                 ram_read_dword_be(MAILBOX_PA + MB_CAUSE)(6 downto 2), EXC_SYS);
         check_u("G10 savestate v0=0x33 cached=" & integer'image(cached),
                 ram_read_dword_be(MAILBOX_PA + MB_V0), x"0000000000000033");
         check_u("G10 savestate EPC cached=" & integer'image(cached),
                 ram_read_dword_be(MAILBOX_PA + MB_EPC)(31 downto 0), ss_pc + 8);
      end loop;

      -- =======================================================================
      -- G11 (#59): CPU-level cached KSEG0 COP0 MFC0 interlock & forwarding
      --   11a. MTC0 Count=V + 6 distinct MFC0 Count -> V,V,V,V+1,V+1,V+2;
      --        reused dest ($14,$15,$15,$16), non-RAW MTC0 (rs=4), and LUI (rt=dest)
      --        must NOT insert false stalls.
      --   11b. Immediate RAW consumer (rs, rt, SW, LWL) stalls 1 cycle and forwards;
      --        1-away consumer forwards across normal ALU, LW stall, and MULT stall.
      -- =======================================================================
      init_pages;
      emit(mips_lui(1, x"A000"));  -- uncached output base (+0x7000)
      emit(mips_ori(2, 0, x"1000"));
      emit(mips_ori(3, 0, x"0002")); -- 2 iterations so iteration 2 runs hot from I-cache
      loop_idx := plen;
      emit(MIPS_NOP);
      emit(mips_mtc0(2, 9));       -- Count <= 0x1000
      emit(mips_mfc0(8,  9));      -- out0 = 0x1000
      emit(mips_mfc0(9,  9));      -- out1 = 0x1000
      emit(mips_mfc0(10, 9));      -- out2 = 0x1000
      emit(mips_mfc0(11, 9));      -- out3 = 0x1001
      emit(mips_mfc0(12, 9));      -- out4 = 0x1001
      emit(mips_mfc0(13, 9));      -- out5 = 0x1002
      -- Reused destination ($14, $15, $15, $16): no false stall between $15 writes
      emit(mips_mtc0(2, 9));
      emit(mips_mfc0(14, 9));      -- 0x1000
      emit(mips_mfc0(15, 9));      -- 0x1000
      emit(mips_mfc0(15, 9));      -- 0x1000 (would be 0x1001 if false stall)
      emit(mips_mfc0(16, 9));      -- 0x1001
      -- Non-RAW COP0 rs=4 selector (mfc0 $4, Count; mtc0 $2, Compare; mfc0 $17, Count)
      emit(mips_mtc0(2, 9));
      emit(mips_mfc0(4,  9));      -- T+1: 0x1000
      emit(mips_mtc0(2, 11));      -- T+2: rs=4 is MTC0 subopcode, NOT GPR $4
      emit(mips_mfc0(17, 9));      -- T+3: 0x1000 (would be 0x1001 if false stall)
      -- Non-RAW LUI rt=dest (mfc0 $18, Count; lui $18, 0x1234; mfc0 $19, Count)
      emit(mips_mtc0(2, 9));
      emit(mips_mfc0(18, 9));      -- T+1: 0x1000
      emit(mips_lui(18, x"1234")); -- T+2: writes $18 without reading $18
      emit(mips_mfc0(19, 9));      -- T+3: 0x1000 (would be 0x1001 if false stall)
      emit(mips_addiu(3, 3, x"FFFF"));
      emit(mips_bne(3, 0, integer(loop_idx) - integer(plen) - 1));
      emit(MIPS_NOP);
      emit(mips_i(16#2B#, 1,  8, to_unsigned(DATA_UNCACHED_PA +  0, 16)));
      emit(mips_i(16#2B#, 1,  9, to_unsigned(DATA_UNCACHED_PA +  4, 16)));
      emit(mips_i(16#2B#, 1, 10, to_unsigned(DATA_UNCACHED_PA +  8, 16)));
      emit(mips_i(16#2B#, 1, 11, to_unsigned(DATA_UNCACHED_PA + 12, 16)));
      emit(mips_i(16#2B#, 1, 12, to_unsigned(DATA_UNCACHED_PA + 16, 16)));
      emit(mips_i(16#2B#, 1, 13, to_unsigned(DATA_UNCACHED_PA + 20, 16)));
      emit(mips_i(16#2B#, 1, 14, to_unsigned(DATA_UNCACHED_PA + 24, 16)));
      emit(mips_i(16#2B#, 1, 15, to_unsigned(DATA_UNCACHED_PA + 28, 16)));
      emit(mips_i(16#2B#, 1, 16, to_unsigned(DATA_UNCACHED_PA + 32, 16)));
      emit(mips_i(16#2B#, 1, 17, to_unsigned(DATA_UNCACHED_PA + 36, 16)));
      emit(mips_i(16#2B#, 1, 18, to_unsigned(DATA_UNCACHED_PA + 40, 16)));
      emit(mips_i(16#2B#, 1, 19, to_unsigned(DATA_UNCACHED_PA + 44, 16)));
      emit(MIPS_SYSCALL);
      load_prog(CODE_CACHED_PA, false);

      run_case("G11a MFC0 Count cadence & non-RAW",
               x"8000" & to_unsigned(CODE_CACHED_PA, 16), SR_CU0 or SR_EXL);
      check_u("G11a out0=0x1000",     ram_read_word_be(DATA_UNCACHED_PA +  0), x"00001000");
      check_u("G11a out1=0x1000",     ram_read_word_be(DATA_UNCACHED_PA +  4), x"00001000");
      check_u("G11a out2=0x1000",     ram_read_word_be(DATA_UNCACHED_PA +  8), x"00001000");
      check_u("G11a out3=0x1001",     ram_read_word_be(DATA_UNCACHED_PA + 12), x"00001001");
      check_u("G11a out4=0x1001",     ram_read_word_be(DATA_UNCACHED_PA + 16), x"00001001");
      check_u("G11a out5=0x1002",     ram_read_word_be(DATA_UNCACHED_PA + 20), x"00001002");
      check_u("G11a reused $14",      ram_read_word_be(DATA_UNCACHED_PA + 24), x"00001000");
      check_u("G11a reused $15",      ram_read_word_be(DATA_UNCACHED_PA + 28), x"00001000");
      check_u("G11a reused $16",      ram_read_word_be(DATA_UNCACHED_PA + 32), x"00001001");
      check_u("G11a non-RAW MTC0",    ram_read_word_be(DATA_UNCACHED_PA + 36), x"00001000");
      check_u("G11a LUI overwrote",   ram_read_word_be(DATA_UNCACHED_PA + 40), x"12340000");
      check_u("G11a non-RAW LUI",     ram_read_word_be(DATA_UNCACHED_PA + 44), x"00001000");

      -- G11b: Immediate RAW consumer (rs, rt, SW, LWL) + 1-cycle stall cadence +
      --       1-away consumer across normal ALU, LW stall, and MULT stall.
      init_pages;
      ram_write_word_be(DATA_UNCACHED_PA + 64, x"11223344");
      emit(mips_lui(1, x"A000"));
      emit(mips_ori(2, 0, x"0015")); -- Wired = 0x15
      emit(mips_ori(3, 0, x"0240")); -- Compare = 0x0240
      emit(mips_ori(4, 0, x"2000")); -- Count seed = 0x2000
      emit(mips_ori(5, 0, x"0002")); -- 2 iterations (hot I-cache)
      emit(mips_mtc0(2, 6));
      emit(mips_mtc0(3, 11));
      emit(MIPS_NOP);
      emit(MIPS_NOP);
      loop_idx := plen;
      -- Immediate rs consumer + cadence check (1-cycle RAW stall pushes 2nd MFC0 to T+4 = 0x2001)
      emit(mips_mtc0(4, 9));
      emit(mips_mfc0(8, 9));         -- T+1: 0x2000
      emit(mips_addu(9, 8, 0));      -- T+2 stall, T+3 exec: $9 = 0x2000 (rs RAW)
      emit(mips_mfc0(10, 9));        -- T+4: 0x2001 (would be 0x2000 without 1-cyc RAW stall)
      -- Immediate rt consumer (SRL), SW rt consumer, LWL rt merge consumer
      -- Each MFC0 loads a different value into $8 than its prior value so stale data fails
      emit(mips_mfc0(8, 11));        -- $8 = 0x0240 (was 0x2000)
      emit(mips_srl(11, 8, 4));      -- rt RAW: $11 = 0x0024
      emit(mips_mfc0(8, 6));         -- $8 = 0x0015 (was 0x0240)
      emit(mips_i(16#2B#, 1, 8, to_unsigned(DATA_UNCACHED_PA + 12, 16))); -- SW rt RAW
      emit(mips_mfc0(8, 11));        -- $8 = 0x0240 (was 0x0015)
      emit(mips_i(16#22#, 1, 8, to_unsigned(DATA_UNCACHED_PA + 65, 16))); -- LWL rt RAW -> 0x22334440
      emit(mips_addu(12, 8, 0));
      -- 1-away consumer across: (a) normal ALU, (b) LW stall, (c) MULT stall
      emit(mips_mfc0(8, 11));        -- $8 = 0x0240 (was 0x22334440; no stall)
      emit(mips_ori(13, 0, x"0007"));
      emit(mips_addu(14, 8, 13));    -- $14 = 0x0247
      emit(mips_mfc0(8, 6));         -- $8 = 0x0015 (was 0x0240; no stall)
      emit(mips_i(16#23#, 1, 15, to_unsigned(DATA_UNCACHED_PA + 64, 16))); -- LW stall ($15 = 0x11223344)
      emit(mips_addu(16, 8, 15));    -- $16 = 0x11223359
      emit(mips_mfc0(8, 11));        -- $8 = 0x0240 (was 0x0015; no stall)
      emit(mips_mult(13, 13));       -- MULT stall (7 cycles)
      emit(mips_addu(17, 8, 13));    -- $17 = 0x0247
      emit(mips_addiu(5, 5, x"FFFF"));
      emit(mips_bne(5, 0, integer(loop_idx) - integer(plen) - 1));
      emit(MIPS_NOP);
      emit(mips_i(16#2B#, 1,  9, to_unsigned(DATA_UNCACHED_PA +  0, 16)));
      emit(mips_i(16#2B#, 1, 10, to_unsigned(DATA_UNCACHED_PA +  4, 16)));
      emit(mips_i(16#2B#, 1, 11, to_unsigned(DATA_UNCACHED_PA +  8, 16)));
      emit(mips_i(16#2B#, 1, 12, to_unsigned(DATA_UNCACHED_PA + 16, 16)));
      emit(mips_i(16#2B#, 1, 14, to_unsigned(DATA_UNCACHED_PA + 20, 16)));
      emit(mips_i(16#2B#, 1, 16, to_unsigned(DATA_UNCACHED_PA + 24, 16)));
      emit(mips_i(16#2B#, 1, 17, to_unsigned(DATA_UNCACHED_PA + 28, 16)));
      emit(MIPS_SYSCALL);
      load_prog(CODE_CACHED_PA, false);

      run_case("G11b MFC0 RAW stall & 1-away forwarding",
               x"8000" & to_unsigned(CODE_CACHED_PA, 16), SR_CU0 or SR_EXL);
      check_u("G11b immediate rs RAW",       ram_read_word_be(DATA_UNCACHED_PA +  0), x"00002000");
      check_u("G11b RAW 1-cyc stall cadence", ram_read_word_be(DATA_UNCACHED_PA +  4), x"00002001");
      check_u("G11b immediate rt SRL",       ram_read_word_be(DATA_UNCACHED_PA +  8), x"00000024");
      check_u("G11b immediate rt SW",        ram_read_word_be(DATA_UNCACHED_PA + 12), x"00000015");
      check_u("G11b immediate rt LWL",       ram_read_word_be(DATA_UNCACHED_PA + 16), x"22334440");
      check_u("G11b 1-away ALU fwd",         ram_read_word_be(DATA_UNCACHED_PA + 20), x"00000247");
      check_u("G11b 1-away LW stall fwd",    ram_read_word_be(DATA_UNCACHED_PA + 24), x"11223359");
      check_u("G11b 1-away MULT stall fwd",  ram_read_word_be(DATA_UNCACHED_PA + 28), x"00000247");

      report "tb_cpu_re: ALL TESTS PASSED" severity note;
      wait;
   end process;

end architecture sim;
