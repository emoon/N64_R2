-- Reusable top-level RDP testbench package and behavioral memory responder.
-- Provides:
--   - DPC register offsets, DP_STATUS masks/bits, and CIC constants.
--   - 64-bit RDP command builders (reusing FORMAT_* / SIZE_* from work.pRDP).
--   - Backing store (256 KiB RDRAM + 32 KiB 9th-bit SDRAM) with N64 big-endian helpers.
--   - Clock, reset, DPC register bus, and command-list execution procedures.
--   - Entity rdp_mem_responder handling RDRAM/SDRAM burst reads and output FIFO writes.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pFunctions.all;
use work.pRDP.all;

package rdp_tb_pkg is

   -- DPC MMIO register offsets (relative to 0x04100000)
   constant DPC_REG_START    : unsigned(19 downto 0) := x"00000";
   constant DPC_REG_END      : unsigned(19 downto 0) := x"00004";
   constant DPC_REG_CURRENT  : unsigned(19 downto 0) := x"00008";
   constant DPC_REG_STATUS   : unsigned(19 downto 0) := x"0000C";
   constant DPC_REG_CLOCK    : unsigned(19 downto 0) := x"00010";
   constant DPC_REG_BUFBUSY  : unsigned(19 downto 0) := x"00014";
   constant DPC_REG_PIPEBUSY : unsigned(19 downto 0) := x"00018";
   constant DPC_REG_TMEM     : unsigned(19 downto 0) := x"0001C";

   -- DPC_STATUS write bit masks
   constant DPC_STATUS_CLR_XBUS         : std_logic_vector(31 downto 0) := x"00000001";
   constant DPC_STATUS_SET_XBUS         : std_logic_vector(31 downto 0) := x"00000002";
   constant DPC_STATUS_CLR_FREEZE       : std_logic_vector(31 downto 0) := x"00000004";
   constant DPC_STATUS_SET_FREEZE       : std_logic_vector(31 downto 0) := x"00000008";
   constant DPC_STATUS_CLR_FLUSH        : std_logic_vector(31 downto 0) := x"00000010";
   constant DPC_STATUS_SET_FLUSH        : std_logic_vector(31 downto 0) := x"00000020";
   constant DPC_STATUS_CLR_TMEM         : std_logic_vector(31 downto 0) := x"00000040";
   constant DPC_STATUS_CLR_PIPE         : std_logic_vector(31 downto 0) := x"00000080";
   constant DPC_STATUS_CLR_BUF          : std_logic_vector(31 downto 0) := x"00000100";
   constant DPC_STATUS_CLR_CLOCK        : std_logic_vector(31 downto 0) := x"00000200";
   constant DPC_STATUS_CLR_ALL_COUNTERS : std_logic_vector(31 downto 0) := x"000003C0";

   -- DPC_STATUS read bit indices
   constant DPC_STAT_BIT_XBUS          : natural := 0;
   constant DPC_STAT_BIT_FREEZE        : natural := 1;
   constant DPC_STAT_BIT_FLUSH         : natural := 2;
   constant DPC_STAT_BIT_START_GCLK    : natural := 3;
   constant DPC_STAT_BIT_TMEM_BUSY     : natural := 4;
   constant DPC_STAT_BIT_PIPE_BUSY     : natural := 5;
   constant DPC_STAT_BIT_BUF_BUSY      : natural := 6;
   constant DPC_STAT_BIT_CBUF_READY    : natural := 7;
   constant DPC_STAT_BIT_DMA_BUSY      : natural := 8;
   constant DPC_STAT_BIT_END_PENDING   : natural := 9;
   constant DPC_STAT_BIT_START_PENDING : natural := 10;

   -- CIC types (matching rtl/PIF.vhd and rtl/RDP.vhd)
   constant CIC_6101 : std_logic_vector(3 downto 0) := "0000";
   constant CIC_6102 : std_logic_vector(3 downto 0) := "0001";
   constant CIC_6103 : std_logic_vector(3 downto 0) := "0100";
   constant CIC_6105 : std_logic_vector(3 downto 0) := "0110";
   constant CIC_7105 : std_logic_vector(3 downto 0) := "0111";

   -- OtherModes cycle type (placed in hi24 bits 21:20)
   constant CYCLE_1    : std_logic_vector(23 downto 0) := x"000000";
   constant CYCLE_2    : std_logic_vector(23 downto 0) := x"100000";
   constant CYCLE_COPY : std_logic_vector(23 downto 0) := x"200000";
   constant CYCLE_FILL : std_logic_vector(23 downto 0) := x"300000";

   -- Backing store geometry (256 KiB RDRAM + matching 32 KiB 9th-bit SDRAM)
   constant RDRAM_BYTES  : natural := 256 * 1024;
   constant RDRAM_WORDS  : natural := RDRAM_BYTES / 8;
   constant SDRAM9_WORDS : natural := RDRAM_BYTES / 32;

   type rdp_cmd_array_t is array (natural range <>) of std_logic_vector(63 downto 0);

   -- Backing store accessors (64-bit little-endian lane layout matching DDR3/RDP fifoout
   -- and byteswap64 command/texture fetches; *_be helpers handle N64 big-endian values).
   procedure rdp_mem_clear;
   procedure rdp_mem_clear_range(byte_addr : natural; byte_len : natural);

   procedure rdp_mem_write_word64_raw(word_idx : natural; data : std_logic_vector(63 downto 0); be : std_logic_vector(7 downto 0));
   impure function rdp_mem_read_word64_raw(word_idx : natural) return std_logic_vector;

   procedure rdp_mem_write_u64_be(byte_addr : natural; val : std_logic_vector(63 downto 0));
   impure function rdp_mem_read_u64_be(byte_addr : natural) return std_logic_vector;

   procedure rdp_mem_write_u32_be(byte_addr : natural; val : std_logic_vector(31 downto 0));
   impure function rdp_mem_read_u32_be(byte_addr : natural) return std_logic_vector;

   procedure rdp_mem_write_u16_be(byte_addr : natural; val : std_logic_vector(15 downto 0));
   impure function rdp_mem_read_u16_be(byte_addr : natural) return std_logic_vector;

   procedure rdp_mem_write_u8(byte_addr : natural; val : std_logic_vector(7 downto 0));
   impure function rdp_mem_read_u8(byte_addr : natural) return std_logic_vector;

   procedure rdp_mem_write_cmds(base_addr : natural; cmds : rdp_cmd_array_t);

   procedure rdp_mem_write_sdram9_word(word_idx : natural; data : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0));
   impure function rdp_mem_read_sdram9_word(word_idx : natural) return std_logic_vector;
   procedure rdp_mem_write_pixel9_bits(byte_addr : natural; bits : std_logic_vector(1 downto 0));
   impure function rdp_mem_read_pixel9_bits(byte_addr : natural) return std_logic_vector;

   -- Fixed 64-bit RDP commands
   constant rdp_cmd_nop       : std_logic_vector(63 downto 0) := x"0000000000000000";
   constant rdp_cmd_sync_load : std_logic_vector(63 downto 0) := x"2600000000000000";
   constant rdp_cmd_sync_pipe : std_logic_vector(63 downto 0) := x"2700000000000000";
   constant rdp_cmd_sync_tile : std_logic_vector(63 downto 0) := x"2800000000000000";
   constant rdp_cmd_sync_full : std_logic_vector(63 downto 0) := x"2900000000000000";

   -- Parameterized 64-bit RDP command builders
   function rdp_cmd_set_color_image(
      fmt       : unsigned(2 downto 0);
      siz       : unsigned(1 downto 0);
      width_m1  : natural;
      base_addr : natural
   ) return std_logic_vector;

   function rdp_cmd_set_z_image(base_addr : natural) return std_logic_vector;

   function rdp_cmd_set_texture_image(
      fmt       : unsigned(2 downto 0);
      siz       : unsigned(1 downto 0);
      width_m1  : natural;
      base_addr : natural
   ) return std_logic_vector;

   function rdp_cmd_set_scissor(
      x0_q2 : natural;
      y0_q2 : natural;
      x1_q2 : natural;
      y1_q2 : natural;
      field : std_logic := '0';
      odd   : std_logic := '0'
   ) return std_logic_vector;

   function rdp_cmd_set_other_modes(
      hi24 : std_logic_vector(23 downto 0);
      lo32 : std_logic_vector(31 downto 0)
   ) return std_logic_vector;

   function rdp_cmd_set_combine(
      hi24 : std_logic_vector(23 downto 0);
      lo32 : std_logic_vector(31 downto 0)
   ) return std_logic_vector;

   function rdp_cmd_set_combine_1c(
      a, b, c, d     : natural;
      aa, ab, ac, ad : natural
   ) return std_logic_vector;

   function rdp_cmd_set_combine_2c(
      a0, b0, c0, d0     : natural;
      aa0, ab0, ac0, ad0 : natural;
      a1, b1, c1, d1     : natural;
      aa1, ab1, ac1, ad1 : natural
   ) return std_logic_vector;

   function rdp_cmd_set_convert(k0, k1, k2, k3, k4, k5 : integer) return std_logic_vector;
   function rdp_cmd_set_key_r(width_r, center_r, scale_r : natural) return std_logic_vector;
   function rdp_cmd_set_key_gb(
      width_g, width_b : natural;
      center_g, scale_g : natural;
      center_b, scale_b : natural
   ) return std_logic_vector;
   function rdp_cmd_load_tlut(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector;

   function rdp_crc32_step(crc : std_logic_vector(31 downto 0); b : std_logic_vector(7 downto 0)) return std_logic_vector;
   impure function rdp_mem_crc32_words(base_addr : natural; num_words : natural) return std_logic_vector;

   function rdp_cmd_set_fill_color(val32 : std_logic_vector(31 downto 0)) return std_logic_vector;

   function rdp_cmd_set_prim_color(
      rgba32     : std_logic_vector(31 downto 0);
      min_level  : natural := 0;
      level_frac : natural := 0
   ) return std_logic_vector;

   function rdp_cmd_set_env_color(rgba32 : std_logic_vector(31 downto 0)) return std_logic_vector;
   function rdp_cmd_set_blend_color(rgba32 : std_logic_vector(31 downto 0)) return std_logic_vector;

   function rdp_cmd_set_tile(
      fmt     : unsigned(2 downto 0);
      siz     : unsigned(1 downto 0);
      line    : natural;
      tmem    : natural;
      tile    : natural;
      palette : natural := 0;
      ct      : std_logic := '0';
      mt      : std_logic := '0';
      mask_t  : natural := 0;
      shift_t : natural := 0;
      cs      : std_logic := '0';
      ms      : std_logic := '0';
      mask_s  : natural := 0;
      shift_s : natural := 0
   ) return std_logic_vector;

   function rdp_cmd_set_tile_size(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector;
   function rdp_cmd_load_tile(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector;
   function rdp_cmd_load_block(tile, sl, tl, sh, dxt : natural) return std_logic_vector;
   function rdp_cmd_fill_rect(x0_q2, y0_q2, x1_q2, y1_q2 : natural) return std_logic_vector;

   function rdp_cmd_tex_rect(
      x0_q2      : natural;
      y0_q2      : natural;
      x1_q2      : natural;
      y1_q2      : natural;
      tile       : natural;
      s_s10_5    : integer;
      t_s10_5    : integer;
      dsdx_s5_10 : integer;
      dtdy_s5_10 : integer;
      flip       : boolean := false
   ) return rdp_cmd_array_t;

   -- Simulation stepping, reset, DPC bus, and command-list helpers
   procedure rdp_tick(
      signal clk1x : out std_logic;
      signal clk2x : out std_logic;
      cycles       : positive := 1
   );

   procedure rdp_reset(
      signal clk1x    : out std_logic;
      signal clk2x    : out std_logic;
      signal reset    : out std_logic;
      signal ss_reset : out std_logic
   );

   procedure rdp_bus_write(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      addr                 : unsigned(19 downto 0);
      val                  : std_logic_vector(31 downto 0)
   );

   procedure rdp_bus_read(
      signal clk1x        : out std_logic;
      signal clk2x        : out std_logic;
      signal bus_addr     : out unsigned(19 downto 0);
      signal bus_read     : out std_logic;
      signal bus_write    : out std_logic;
      signal bus_done     : in  std_logic;
      signal bus_dataRead : in  std_logic_vector(31 downto 0);
      addr                : unsigned(19 downto 0);
      variable val_out    : out std_logic_vector(31 downto 0)
   );

   procedure rdp_submit_cmds(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      cmd_base             : natural;
      num_words            : positive
   );

   procedure rdp_wait_sync_full(
      signal clk1x   : out std_logic;
      signal clk2x   : out std_logic;
      signal irq_out : in  std_logic;
      label_str      : string;
      max_cycles     : positive := 20000
   );

   procedure rdp_run_cmds(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      signal irq_out       : in  std_logic;
      cmd_base             : natural;
      cmds                 : rdp_cmd_array_t;
      label_str            : string;
      max_cycles           : positive := 20000
   );

end package rdp_tb_pkg;

package body rdp_tb_pkg is

   -- Protected backing store declared in the package body so the shared variable
   -- is elaborated strictly after its protected body (IEEE 1076-2008 / GHDL).
   type rdp_mem_t is protected
      procedure clear;
      procedure write_word64_raw(word_idx : natural; data : std_logic_vector(63 downto 0); be : std_logic_vector(7 downto 0));
      impure function read_word64_raw(word_idx : natural) return std_logic_vector;
      procedure write_sdram9_word(word_idx : natural; data : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0));
      impure function read_sdram9_word(word_idx : natural) return std_logic_vector;
      procedure clear_pixel9_pair(byte_addr : natural);
      procedure write_pixel9_pair(byte_addr : natural; bits : std_logic_vector(1 downto 0));
   end protected rdp_mem_t;

   type rdp_mem_t is protected body
      type rdram_array_t  is array (0 to RDRAM_WORDS - 1) of std_logic_vector(63 downto 0);
      type sdram9_array_t is array (0 to SDRAM9_WORDS - 1) of std_logic_vector(31 downto 0);

      variable rdram  : rdram_array_t  := (others => (others => '0'));
      variable sdram9 : sdram9_array_t := (others => (others => '0'));

      procedure clear is
      begin
         rdram  := (others => (others => '0'));
         sdram9 := (others => (others => '0'));
      end procedure;

      procedure write_word64_raw(word_idx : natural; data : std_logic_vector(63 downto 0); be : std_logic_vector(7 downto 0)) is
      begin
         assert word_idx < RDRAM_WORDS
            report "rdp_mem.write_word64_raw: word_idx out of bounds: " & integer'image(word_idx)
            severity failure;
         for b in 0 to 7 loop
            if be(b) = '1' then
               rdram(word_idx)(b * 8 + 7 downto b * 8) := data(b * 8 + 7 downto b * 8);
            end if;
         end loop;
      end procedure;

      impure function read_word64_raw(word_idx : natural) return std_logic_vector is
      begin
         assert word_idx < RDRAM_WORDS
            report "rdp_mem.read_word64_raw: word_idx out of bounds: " & integer'image(word_idx)
            severity failure;
         return rdram(word_idx);
      end function;

      procedure write_sdram9_word(word_idx : natural; data : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0)) is
      begin
         assert word_idx < SDRAM9_WORDS
            report "rdp_mem.write_sdram9_word: word_idx out of bounds: " & integer'image(word_idx)
            severity failure;
         for b in 0 to 3 loop
            if be(b) = '1' then
               sdram9(word_idx)(b * 8 + 7 downto b * 8) := data(b * 8 + 7 downto b * 8);
            end if;
         end loop;
      end procedure;

      impure function read_sdram9_word(word_idx : natural) return std_logic_vector is
      begin
         assert word_idx < SDRAM9_WORDS
            report "rdp_mem.read_sdram9_word: word_idx out of bounds: " & integer'image(word_idx)
            severity failure;
         return sdram9(word_idx);
      end function;

      procedure clear_pixel9_pair(byte_addr : natural) is
      begin
         write_pixel9_pair(byte_addr, "00");
      end procedure;

      procedure write_pixel9_pair(byte_addr : natural; bits : std_logic_vector(1 downto 0)) is
         variable word_idx : natural := byte_addr / 32;
         variable pair_idx : natural := (byte_addr mod 32) / 2;
      begin
         sdram9(word_idx)(pair_idx * 2 + 1 downto pair_idx * 2) := bits;
      end procedure;
   end protected body rdp_mem_t;

   shared variable rdp_mem : rdp_mem_t;

   procedure rdp_mem_clear is
   begin
      rdp_mem.clear;
   end procedure;

   procedure rdp_mem_clear_range(byte_addr : natural; byte_len : natural) is
      variable cur      : natural := byte_addr;
      variable end_addr : natural := byte_addr + byte_len;
      variable a9       : natural;
   begin
      assert end_addr <= RDRAM_BYTES
         report "rdp_mem_clear_range: range exceeds modeled RDRAM"
         severity failure;
      if byte_len = 0 then
         return;
      end if;
      while cur < end_addr and (cur mod 8) /= 0 loop
         rdp_mem_write_u8(cur, x"00");
         cur := cur + 1;
      end loop;
      while cur + 8 <= end_addr loop
         rdp_mem.write_word64_raw(cur / 8, (others => '0'), x"FF");
         cur := cur + 8;
      end loop;
      while cur < end_addr loop
         rdp_mem_write_u8(cur, x"00");
         cur := cur + 1;
      end loop;

      -- Also clear paired 2-bit 9th-bit SDRAM slots covering [byte_addr, end_addr).
      a9 := (byte_addr / 2) * 2;
      while a9 < end_addr loop
         rdp_mem.clear_pixel9_pair(a9);
         a9 := a9 + 2;
      end loop;
   end procedure;

   procedure rdp_mem_write_word64_raw(word_idx : natural; data : std_logic_vector(63 downto 0); be : std_logic_vector(7 downto 0)) is
   begin
      rdp_mem.write_word64_raw(word_idx, data, be);
   end procedure;

   impure function rdp_mem_read_word64_raw(word_idx : natural) return std_logic_vector is
   begin
      return rdp_mem.read_word64_raw(word_idx);
   end function;

   procedure rdp_mem_write_u64_be(byte_addr : natural; val : std_logic_vector(63 downto 0)) is
   begin
      assert (byte_addr mod 8) = 0 and byte_addr + 8 <= RDRAM_BYTES
         report "rdp_mem_write_u64_be: invalid address " & integer'image(byte_addr)
         severity failure;
      rdp_mem.write_word64_raw(byte_addr / 8, byteswap64(val), x"FF");
   end procedure;

   impure function rdp_mem_read_u64_be(byte_addr : natural) return std_logic_vector is
   begin
      assert (byte_addr mod 8) = 0 and byte_addr + 8 <= RDRAM_BYTES
         report "rdp_mem_read_u64_be: invalid address " & integer'image(byte_addr)
         severity failure;
      return byteswap64(rdp_mem.read_word64_raw(byte_addr / 8));
   end function;

   procedure rdp_mem_write_u32_be(byte_addr : natural; val : std_logic_vector(31 downto 0)) is
      variable w  : std_logic_vector(63 downto 0) := (others => '0');
      variable be : std_logic_vector(7 downto 0)  := (others => '0');
   begin
      assert (byte_addr mod 4) = 0 and byte_addr + 4 <= RDRAM_BYTES
         report "rdp_mem_write_u32_be: invalid address " & integer'image(byte_addr)
         severity failure;
      if (byte_addr mod 8) = 0 then
         w(31 downto 0) := byteswap32(val);
         be := x"0F";
      else
         w(63 downto 32) := byteswap32(val);
         be := x"F0";
      end if;
      rdp_mem.write_word64_raw(byte_addr / 8, w, be);
   end procedure;

   impure function rdp_mem_read_u32_be(byte_addr : natural) return std_logic_vector is
      variable w   : std_logic_vector(63 downto 0);
      variable off : natural;
   begin
      assert (byte_addr mod 4) = 0 and byte_addr + 4 <= RDRAM_BYTES
         report "rdp_mem_read_u32_be: invalid address " & integer'image(byte_addr)
         severity failure;
      w   := rdp_mem.read_word64_raw(byte_addr / 8);
      off := (byte_addr mod 8) * 8;
      return byteswap32(w(off + 31 downto off));
   end function;

   procedure rdp_mem_write_u16_be(byte_addr : natural; val : std_logic_vector(15 downto 0)) is
      variable w      : std_logic_vector(63 downto 0) := (others => '0');
      variable be     : std_logic_vector(7 downto 0)  := (others => '0');
      variable lane   : natural;
   begin
      assert (byte_addr mod 2) = 0 and byte_addr + 2 <= RDRAM_BYTES
         report "rdp_mem_write_u16_be: invalid address " & integer'image(byte_addr)
         severity failure;
      lane := byte_addr mod 8;
      w(lane * 8 + 15 downto lane * 8) := byteswap16(val);
      be(lane + 1 downto lane)         := "11";
      rdp_mem.write_word64_raw(byte_addr / 8, w, be);
   end procedure;

   impure function rdp_mem_read_u16_be(byte_addr : natural) return std_logic_vector is
      variable w   : std_logic_vector(63 downto 0);
      variable off : natural;
   begin
      assert (byte_addr mod 2) = 0 and byte_addr + 2 <= RDRAM_BYTES
         report "rdp_mem_read_u16_be: invalid address " & integer'image(byte_addr)
         severity failure;
      w   := rdp_mem.read_word64_raw(byte_addr / 8);
      off := (byte_addr mod 8) * 8;
      return byteswap16(w(off + 15 downto off));
   end function;

   procedure rdp_mem_write_u8(byte_addr : natural; val : std_logic_vector(7 downto 0)) is
      variable w    : std_logic_vector(63 downto 0) := (others => '0');
      variable be   : std_logic_vector(7 downto 0)  := (others => '0');
      variable lane : natural;
   begin
      assert byte_addr < RDRAM_BYTES
         report "rdp_mem_write_u8: invalid address " & integer'image(byte_addr)
         severity failure;
      lane := byte_addr mod 8;
      w(lane * 8 + 7 downto lane * 8) := val;
      be(lane)                        := '1';
      rdp_mem.write_word64_raw(byte_addr / 8, w, be);
   end procedure;

   impure function rdp_mem_read_u8(byte_addr : natural) return std_logic_vector is
      variable w   : std_logic_vector(63 downto 0);
      variable off : natural;
   begin
      assert byte_addr < RDRAM_BYTES
         report "rdp_mem_read_u8: invalid address " & integer'image(byte_addr)
         severity failure;
      w   := rdp_mem.read_word64_raw(byte_addr / 8);
      off := (byte_addr mod 8) * 8;
      return w(off + 7 downto off);
   end function;

   procedure rdp_mem_write_cmds(base_addr : natural; cmds : rdp_cmd_array_t) is
      variable idx : natural := 0;
   begin
      assert (base_addr mod 8) = 0 and base_addr + cmds'length * 8 <= RDRAM_BYTES
         report "rdp_mem_write_cmds: invalid range"
         severity failure;
      for i in cmds'range loop
         rdp_mem_write_u64_be(base_addr + idx * 8, cmds(i));
         idx := idx + 1;
      end loop;
   end procedure;

   procedure rdp_mem_write_sdram9_word(word_idx : natural; data : std_logic_vector(31 downto 0); be : std_logic_vector(3 downto 0)) is
   begin
      rdp_mem.write_sdram9_word(word_idx, data, be);
   end procedure;

   impure function rdp_mem_read_sdram9_word(word_idx : natural) return std_logic_vector is
   begin
      return rdp_mem.read_sdram9_word(word_idx);
   end function;

   procedure rdp_mem_write_pixel9_bits(byte_addr : natural; bits : std_logic_vector(1 downto 0)) is
   begin
      assert (byte_addr mod 2) = 0 and byte_addr + 2 <= RDRAM_BYTES
         report "rdp_mem_write_pixel9_bits: invalid address " & integer'image(byte_addr)
         severity failure;
      rdp_mem.write_pixel9_pair(byte_addr, bits);
   end procedure;

   impure function rdp_mem_read_pixel9_bits(byte_addr : natural) return std_logic_vector is
      variable w        : std_logic_vector(31 downto 0);
      variable pair_idx : natural;
   begin
      assert (byte_addr mod 2) = 0 and byte_addr + 2 <= RDRAM_BYTES
         report "rdp_mem_read_pixel9_bits: invalid address " & integer'image(byte_addr)
         severity failure;
      w        := rdp_mem.read_sdram9_word(byte_addr / 32);
      pair_idx := (byte_addr mod 32) / 2;
      return w(pair_idx * 2 + 1 downto pair_idx * 2);
   end function;

   -- Shared 64-bit command packing helpers
   function pack_image_cmd(
      op        : natural;
      fmt       : unsigned(2 downto 0);
      siz       : unsigned(1 downto 0);
      width_m1  : natural;
      base_addr : natural
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(op, 6));
      w(55 downto 53) := std_logic_vector(fmt);
      w(52 downto 51) := std_logic_vector(siz);
      w(41 downto 32) := std_logic_vector(to_unsigned(width_m1, 10));
      w(24 downto  0) := std_logic_vector(to_unsigned(base_addr, 25));
      return w;
   end function;

   function pack_rect_cmd(
      op   : natural;
      hi_a : natural;
      hi_b : natural;
      lo_a : natural;
      lo_b : natural;
      mid3 : natural := 0
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(op, 6));
      w(55 downto 44) := std_logic_vector(to_unsigned(hi_a, 12));
      w(43 downto 32) := std_logic_vector(to_unsigned(hi_b, 12));
      w(26 downto 24) := std_logic_vector(to_unsigned(mid3, 3));
      w(23 downto 12) := std_logic_vector(to_unsigned(lo_a, 12));
      w(11 downto  0) := std_logic_vector(to_unsigned(lo_b, 12));
      return w;
   end function;

   function rdp_cmd_set_color_image(
      fmt       : unsigned(2 downto 0);
      siz       : unsigned(1 downto 0);
      width_m1  : natural;
      base_addr : natural
   ) return std_logic_vector is
   begin
      return pack_image_cmd(16#3F#, fmt, siz, width_m1, base_addr);
   end function;

   function rdp_cmd_set_z_image(base_addr : natural) return std_logic_vector is
   begin
      return pack_image_cmd(16#3E#, "000", "00", 0, base_addr);
   end function;

   function rdp_cmd_set_texture_image(
      fmt       : unsigned(2 downto 0);
      siz       : unsigned(1 downto 0);
      width_m1  : natural;
      base_addr : natural
   ) return std_logic_vector is
   begin
      return pack_image_cmd(16#3D#, fmt, siz, width_m1, base_addr);
   end function;

   function rdp_cmd_set_scissor(
      x0_q2 : natural;
      y0_q2 : natural;
      x1_q2 : natural;
      y1_q2 : natural;
      field : std_logic := '0';
      odd   : std_logic := '0'
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0);
   begin
      w     := pack_rect_cmd(16#2D#, x0_q2, y0_q2, x1_q2, y1_q2);
      w(25) := field;
      w(24) := odd;
      return w;
   end function;

   function rdp_cmd_set_other_modes(
      hi24 : std_logic_vector(23 downto 0);
      lo32 : std_logic_vector(31 downto 0)
   ) return std_logic_vector is
   begin
      return x"2F" & hi24 & lo32;
   end function;

   function rdp_cmd_set_combine(
      hi24 : std_logic_vector(23 downto 0);
      lo32 : std_logic_vector(31 downto 0)
   ) return std_logic_vector is
   begin
      return x"3C" & hi24 & lo32;
   end function;

   function rdp_cmd_set_combine_1c(
      a, b, c, d     : natural;
      aa, ab, ac, ad : natural
   ) return std_logic_vector is
   begin
      return rdp_cmd_set_combine_2c(a, b, c, d, aa, ab, ac, ad, a, b, c, d, aa, ab, ac, ad);
   end function;

   function rdp_cmd_set_combine_2c(
      a0, b0, c0, d0     : natural;
      aa0, ab0, ac0, ad0 : natural;
      a1, b1, c1, d1     : natural;
      aa1, ab1, ac1, ad1 : natural
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#3C#, 6));
      w(55 downto 52) := std_logic_vector(to_unsigned(a0, 4));
      w(51 downto 47) := std_logic_vector(to_unsigned(c0, 5));
      w(46 downto 44) := std_logic_vector(to_unsigned(aa0, 3));
      w(43 downto 41) := std_logic_vector(to_unsigned(ac0, 3));
      w(40 downto 37) := std_logic_vector(to_unsigned(a1, 4));
      w(36 downto 32) := std_logic_vector(to_unsigned(c1, 5));
      w(31 downto 28) := std_logic_vector(to_unsigned(b0, 4));
      w(27 downto 24) := std_logic_vector(to_unsigned(b1, 4));
      w(23 downto 21) := std_logic_vector(to_unsigned(aa1, 3));
      w(20 downto 18) := std_logic_vector(to_unsigned(ac1, 3));
      w(17 downto 15) := std_logic_vector(to_unsigned(d0, 3));
      w(14 downto 12) := std_logic_vector(to_unsigned(ab0, 3));
      w(11 downto  9) := std_logic_vector(to_unsigned(ad0, 3));
      w( 8 downto  6) := std_logic_vector(to_unsigned(d1, 3));
      w( 5 downto  3) := std_logic_vector(to_unsigned(ab1, 3));
      w( 2 downto  0) := std_logic_vector(to_unsigned(ad1, 3));
      return w;
   end function;

   function rdp_cmd_set_convert(k0, k1, k2, k3, k4, k5 : integer) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#2C#, 6));
      w(53 downto 45) := std_logic_vector(to_signed(k0, 9));
      w(44 downto 36) := std_logic_vector(to_signed(k1, 9));
      w(35 downto 27) := std_logic_vector(to_signed(k2, 9));
      w(26 downto 18) := std_logic_vector(to_signed(k3, 9));
      w(17 downto  9) := std_logic_vector(to_signed(k4, 9));
      w( 8 downto  0) := std_logic_vector(to_signed(k5, 9));
      return w;
   end function;

   function rdp_cmd_set_key_r(width_r, center_r, scale_r : natural) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#2B#, 6));
      w(27 downto 16) := std_logic_vector(to_unsigned(width_r, 12));
      w(15 downto  8) := std_logic_vector(to_unsigned(center_r, 8));
      w( 7 downto  0) := std_logic_vector(to_unsigned(scale_r, 8));
      return w;
   end function;

   function rdp_cmd_set_key_gb(
      width_g, width_b  : natural;
      center_g, scale_g : natural;
      center_b, scale_b : natural
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#2A#, 6));
      w(55 downto 44) := std_logic_vector(to_unsigned(width_g, 12));
      w(43 downto 32) := std_logic_vector(to_unsigned(width_b, 12));
      w(31 downto 24) := std_logic_vector(to_unsigned(center_g, 8));
      w(23 downto 16) := std_logic_vector(to_unsigned(scale_g, 8));
      w(15 downto  8) := std_logic_vector(to_unsigned(center_b, 8));
      w( 7 downto  0) := std_logic_vector(to_unsigned(scale_b, 8));
      return w;
   end function;

   function rdp_cmd_load_tlut(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector is
   begin
      return pack_rect_cmd(16#30#, sl_q2, tl_q2, sh_q2, th_q2, tile);
   end function;

   function rdp_crc32_step(crc : std_logic_vector(31 downto 0); b : std_logic_vector(7 downto 0)) return std_logic_vector is
      variable c : std_logic_vector(31 downto 0) := crc;
   begin
      c(7 downto 0) := c(7 downto 0) xor b;
      for bit_idx in 0 to 7 loop
         if c(0) = '1' then
            c := ('0' & c(31 downto 1)) xor x"EDB88320";
         else
            c := '0' & c(31 downto 1);
         end if;
      end loop;
      return c;
   end function;

   impure function rdp_mem_crc32_words(base_addr : natural; num_words : natural) return std_logic_vector is
      variable crc : std_logic_vector(31 downto 0) := x"FFFFFFFF";
      variable w   : std_logic_vector(31 downto 0);
   begin
      for i in 0 to num_words - 1 loop
         w   := rdp_mem_read_u32_be(base_addr + i * 4);
         crc := rdp_crc32_step(crc, w(31 downto 24));
         crc := rdp_crc32_step(crc, w(23 downto 16));
         crc := rdp_crc32_step(crc, w(15 downto 8));
         crc := rdp_crc32_step(crc, w(7 downto 0));
      end loop;
      return not crc;
   end function;

   function rdp_cmd_set_fill_color(val32 : std_logic_vector(31 downto 0)) return std_logic_vector is
   begin
      return x"37000000" & val32;
   end function;

   function rdp_cmd_set_prim_color(
      rgba32     : std_logic_vector(31 downto 0);
      min_level  : natural := 0;
      level_frac : natural := 0
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#3A#, 6));
      w(44 downto 40) := std_logic_vector(to_unsigned(min_level, 5));
      w(39 downto 32) := std_logic_vector(to_unsigned(level_frac, 8));
      w(31 downto  0) := rgba32;
      return w;
   end function;

   function rdp_cmd_set_env_color(rgba32 : std_logic_vector(31 downto 0)) return std_logic_vector is
   begin
      return x"3B000000" & rgba32;
   end function;

   function rdp_cmd_set_blend_color(rgba32 : std_logic_vector(31 downto 0)) return std_logic_vector is
   begin
      return x"39000000" & rgba32;
   end function;

   function rdp_cmd_set_tile(
      fmt     : unsigned(2 downto 0);
      siz     : unsigned(1 downto 0);
      line    : natural;
      tmem    : natural;
      tile    : natural;
      palette : natural := 0;
      ct      : std_logic := '0';
      mt      : std_logic := '0';
      mask_t  : natural := 0;
      shift_t : natural := 0;
      cs      : std_logic := '0';
      ms      : std_logic := '0';
      mask_s  : natural := 0;
      shift_s : natural := 0
   ) return std_logic_vector is
      variable w : std_logic_vector(63 downto 0) := (others => '0');
   begin
      w(61 downto 56) := std_logic_vector(to_unsigned(16#35#, 6));
      w(55 downto 53) := std_logic_vector(fmt);
      w(52 downto 51) := std_logic_vector(siz);
      w(49 downto 41) := std_logic_vector(to_unsigned(line, 9));
      w(40 downto 32) := std_logic_vector(to_unsigned(tmem, 9));
      w(26 downto 24) := std_logic_vector(to_unsigned(tile, 3));
      w(23 downto 20) := std_logic_vector(to_unsigned(palette, 4));
      w(19)           := ct;
      w(18)           := mt;
      w(17 downto 14) := std_logic_vector(to_unsigned(mask_t, 4));
      w(13 downto 10) := std_logic_vector(to_unsigned(shift_t, 4));
      w(9)            := cs;
      w(8)            := ms;
      w( 7 downto  4) := std_logic_vector(to_unsigned(mask_s, 4));
      w( 3 downto  0) := std_logic_vector(to_unsigned(shift_s, 4));
      return w;
   end function;

   function rdp_cmd_set_tile_size(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector is
   begin
      return pack_rect_cmd(16#32#, sl_q2, tl_q2, sh_q2, th_q2, tile);
   end function;

   function rdp_cmd_load_tile(tile, sl_q2, tl_q2, sh_q2, th_q2 : natural) return std_logic_vector is
   begin
      return pack_rect_cmd(16#34#, sl_q2, tl_q2, sh_q2, th_q2, tile);
   end function;

   function rdp_cmd_load_block(tile, sl, tl, sh, dxt : natural) return std_logic_vector is
   begin
      return pack_rect_cmd(16#33#, sl, tl, sh, dxt, tile);
   end function;

   function rdp_cmd_fill_rect(x0_q2, y0_q2, x1_q2, y1_q2 : natural) return std_logic_vector is
   begin
      return pack_rect_cmd(16#36#, x1_q2, y1_q2, x0_q2, y0_q2);
   end function;

   function rdp_cmd_tex_rect(
      x0_q2      : natural;
      y0_q2      : natural;
      x1_q2      : natural;
      y1_q2      : natural;
      tile       : natural;
      s_s10_5    : integer;
      t_s10_5    : integer;
      dsdx_s5_10 : integer;
      dtdy_s5_10 : integer;
      flip       : boolean := false
   ) return rdp_cmd_array_t is
      variable res : rdp_cmd_array_t(0 to 1) := (others => (others => '0'));
      variable op  : natural := 16#24#;
   begin
      if flip then
         op := 16#25#;
      end if;
      res(0)              := pack_rect_cmd(op, x1_q2, y1_q2, x0_q2, y0_q2, tile);
      res(1)(63 downto 48) := std_logic_vector(to_signed(s_s10_5, 16));
      res(1)(47 downto 32) := std_logic_vector(to_signed(t_s10_5, 16));
      res(1)(31 downto 16) := std_logic_vector(to_signed(dsdx_s5_10, 16));
      res(1)(15 downto  0) := std_logic_vector(to_signed(dtdy_s5_10, 16));
      return res;
   end function;

   -- Staggered clk1x/clk2x tick (2 clk2x edges per clk1x cycle, avoiding simultaneous races).
   procedure rdp_tick(
      signal clk1x : out std_logic;
      signal clk2x : out std_logic;
      cycles       : positive := 1
   ) is
   begin
      for i in 1 to cycles loop
         clk1x <= '0';
         clk2x <= '0';
         wait for 2 ns;
         clk2x <= '1';
         wait for 2 ns;
         clk1x <= '1';
         clk2x <= '0';
         wait for 2 ns;
         clk2x <= '1';
         wait for 2 ns;
      end loop;
   end procedure;

   procedure rdp_reset(
      signal clk1x    : out std_logic;
      signal clk2x    : out std_logic;
      signal reset    : out std_logic;
      signal ss_reset : out std_logic
   ) is
   begin
      reset    <= '1';
      ss_reset <= '1';
      rdp_tick(clk1x, clk2x, 4);
      ss_reset <= '0';
      rdp_tick(clk1x, clk2x, 4);
      reset <= '0';
      rdp_tick(clk1x, clk2x, 4);
   end procedure;

   procedure rdp_bus_write(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      addr                 : unsigned(19 downto 0);
      val                  : std_logic_vector(31 downto 0)
   ) is
      variable done_seen : boolean := false;
   begin
      bus_addr      <= addr;
      bus_dataWrite <= val;
      bus_read      <= '0';
      bus_write     <= '1';
      rdp_tick(clk1x, clk2x);
      bus_write     <= '0';
      for i in 1 to 8 loop
         if bus_done = '1' then
            done_seen := true;
            exit;
         end if;
         rdp_tick(clk1x, clk2x);
      end loop;
      assert done_seen or bus_done = '1'
         report "rdp_bus_write 0x" & to_hstring(addr) & ": timed out waiting for bus_done"
         severity failure;
   end procedure;

   procedure rdp_bus_read(
      signal clk1x        : out std_logic;
      signal clk2x        : out std_logic;
      signal bus_addr     : out unsigned(19 downto 0);
      signal bus_read     : out std_logic;
      signal bus_write    : out std_logic;
      signal bus_done     : in  std_logic;
      signal bus_dataRead : in  std_logic_vector(31 downto 0);
      addr                : unsigned(19 downto 0);
      variable val_out    : out std_logic_vector(31 downto 0)
   ) is
      variable done_seen : boolean := false;
   begin
      bus_addr  <= addr;
      bus_read  <= '1';
      bus_write <= '0';
      rdp_tick(clk1x, clk2x);
      bus_read  <= '0';
      for i in 1 to 8 loop
         if bus_done = '1' then
            done_seen := true;
            exit;
         end if;
         rdp_tick(clk1x, clk2x);
      end loop;
      assert done_seen or bus_done = '1'
         report "rdp_bus_read 0x" & to_hstring(addr) & ": timed out waiting for bus_done"
         severity failure;
      val_out := bus_dataRead;
   end procedure;

   procedure rdp_submit_cmds(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      cmd_base             : natural;
      num_words            : positive
   ) is
      variable cmd_end : natural := cmd_base + num_words * 8;
   begin
      rdp_bus_write(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                    DPC_REG_START, std_logic_vector(to_unsigned(cmd_base, 32)));
      rdp_bus_write(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                    DPC_REG_END, std_logic_vector(to_unsigned(cmd_end, 32)));
   end procedure;

   procedure rdp_wait_sync_full(
      signal clk1x   : out std_logic;
      signal clk2x   : out std_logic;
      signal irq_out : in  std_logic;
      label_str      : string;
      max_cycles     : positive := 20000
   ) is
      variable seen : boolean := false;
   begin
      for i in 1 to max_cycles loop
         rdp_tick(clk1x, clk2x);
         if irq_out = '1' then
            seen := true;
            exit;
         end if;
      end loop;
      assert seen
         report label_str & ": timed out waiting for RDP SyncFull irq_out"
         severity failure;
   end procedure;

   procedure rdp_run_cmds(
      signal clk1x         : out std_logic;
      signal clk2x         : out std_logic;
      signal bus_addr      : out unsigned(19 downto 0);
      signal bus_dataWrite : out std_logic_vector(31 downto 0);
      signal bus_read      : out std_logic;
      signal bus_write     : out std_logic;
      signal bus_done      : in  std_logic;
      signal irq_out       : in  std_logic;
      cmd_base             : natural;
      cmds                 : rdp_cmd_array_t;
      label_str            : string;
      max_cycles           : positive := 20000
   ) is
   begin
      rdp_mem_write_cmds(cmd_base, cmds);
      rdp_submit_cmds(clk1x, clk2x, bus_addr, bus_dataWrite, bus_read, bus_write, bus_done,
                      cmd_base, cmds'length);
      rdp_wait_sync_full(clk1x, clk2x, irq_out, label_str, max_cycles);
   end procedure;

end package body rdp_tb_pkg;

--------------------------------------------------------------------------------
-- Behavioral memory responder for top-level RDP simulation.
-- Services RDRAM burst reads (clk2x), SDRAM 9th-bit burst reads (clk1x),
-- and immediate commit of color/Z/9th-bit pixel output FIFOs into rdp_mem.
--------------------------------------------------------------------------------
library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.rdp_tb_pkg.all;

entity rdp_mem_responder is
   port (
      clk1x              : in  std_logic;
      clk2x              : in  std_logic;
      reset              : in  std_logic;

      rdram_request      : in  std_logic;
      rdram_address      : in  unsigned(27 downto 0);
      rdram_burstcount   : in  unsigned(9 downto 0);
      rdram_granted      : out std_logic := '0';
      rdram_done         : out std_logic := '0';
      ddr3_DOUT          : out std_logic_vector(63 downto 0) := (others => '0');
      ddr3_DOUT_READY    : out std_logic := '0';

      fifoout_Din        : in  std_logic_vector(91 downto 0);
      fifoout_Wr         : in  std_logic;
      fifoout_nearfull   : out std_logic := '0';
      fifoout_empty      : out std_logic := '1';

      fifooutZ_Din       : in  std_logic_vector(91 downto 0);
      fifooutZ_Wr        : in  std_logic;
      fifooutZ_nearfull  : out std_logic := '0';
      fifooutZ_empty     : out std_logic := '1';

      sdram_request      : in  std_logic;
      sdram_address      : in  unsigned(26 downto 0);
      sdram_burstcount   : in  unsigned(7 downto 0);
      sdram_granted      : out std_logic := '0';
      sdram_done         : out std_logic := '0';
      sdram_dataRead     : out std_logic_vector(31 downto 0) := (others => '0');
      sdram_valid        : out std_logic := '0';

      rdp9fifo_Din       : in  std_logic_vector(53 downto 0);
      rdp9fifo_Wr        : in  std_logic;
      rdp9fifo_nearfull  : out std_logic := '0';
      rdp9fifo_empty     : out std_logic := '1';

      rdp9fifoZ_Din      : in  std_logic_vector(49 downto 0);
      rdp9fifoZ_Wr       : in  std_logic;
      rdp9fifoZ_nearfull : out std_logic := '0';
      rdp9fifoZ_empty    : out std_logic := '1'
   );
end entity rdp_mem_responder;

architecture behavioral of rdp_mem_responder is
   type rdram_state_t is (RD_IDLE, RD_GRANT1, RD_STREAM, RD_DONE1, RD_DONE2);
   signal rd_state    : rdram_state_t := RD_IDLE;
   signal rd_req_prev : std_logic := '0';
   signal rd_req_pend : std_logic := '0';
   signal rd_pend_adr : unsigned(27 downto 0) := (others => '0');
   signal rd_pend_cnt : unsigned(9 downto 0) := (others => '0');
   signal rd_word_idx : natural := 0;
   signal rd_rem      : natural := 0;

   type sdram_state_t is (SD_IDLE, SD_STREAM, SD_DONE);
   signal sd_state    : sdram_state_t := SD_IDLE;
   signal sd_word_idx : natural := 0;
   signal sd_rem      : natural := 0;
begin

   fifoout_nearfull   <= '0';
   fifoout_empty      <= '1';
   fifooutZ_nearfull  <= '0';
   fifooutZ_empty     <= '1';
   rdp9fifo_nearfull  <= '0';
   rdp9fifo_empty     <= '1';
   rdp9fifoZ_nearfull <= '0';
   rdp9fifoZ_empty    <= '1';

   -- RDRAM burst read responder on clk2x.
   -- rdram_granted and rdram_done are held for 2 clk2x cycles (1 full clk1x cycle)
   -- so both clk1x and clk2x processes inside rtl/RDP.vhd sample them cleanly.
   p_rdram : process (clk2x)
      variable start_req : boolean;
      variable start_adr : unsigned(27 downto 0);
      variable start_cnt : unsigned(9 downto 0);
   begin
      if rising_edge(clk2x) then
         if reset = '1' then
            rd_state        <= RD_IDLE;
            rd_req_prev     <= '0';
            rd_req_pend     <= '0';
            rd_pend_adr     <= (others => '0');
            rd_pend_cnt     <= (others => '0');
            rd_word_idx     <= 0;
            rd_rem          <= 0;
            rdram_granted   <= '0';
            rdram_done      <= '0';
            ddr3_DOUT       <= (others => '0');
            ddr3_DOUT_READY <= '0';
         else
            rd_req_prev <= rdram_request;

            -- Latch any rising edge of rdram_request so a back-to-back request
            -- emitted while rdram_done is finishing is never missed.
            if rdram_request = '1' and rd_req_prev = '0' then
               rd_req_pend <= '1';
               rd_pend_adr <= rdram_address;
               rd_pend_cnt <= rdram_burstcount;
            end if;

            case rd_state is
               when RD_IDLE =>
                  rdram_granted   <= '0';
                  rdram_done      <= '0';
                  ddr3_DOUT_READY <= '0';

                  start_req := false;
                  if rd_req_pend = '1' then
                     start_req   := true;
                     start_adr   := rd_pend_adr;
                     start_cnt   := rd_pend_cnt;
                     rd_req_pend <= '0';
                  elsif rdram_request = '1' and rd_req_prev = '0' then
                     start_req   := true;
                     start_adr   := rdram_address;
                     start_cnt   := rdram_burstcount;
                     rd_req_pend <= '0';
                  end if;

                  if start_req then
                     rd_word_idx   <= to_integer(start_adr(27 downto 3));
                     rd_rem        <= to_integer(start_cnt);
                     rdram_granted <= '1';
                     rd_state      <= RD_GRANT1;
                  end if;

               when RD_GRANT1 =>
                  rdram_granted <= '1';
                  rd_state      <= RD_STREAM;

               when RD_STREAM =>
                  rdram_granted <= '0';
                  if rd_rem = 0 then
                     ddr3_DOUT_READY <= '0';
                     rdram_done      <= '1';
                     rd_state        <= RD_DONE1;
                  else
                     ddr3_DOUT       <= rdp_mem_read_word64_raw(rd_word_idx);
                     ddr3_DOUT_READY <= '1';
                     rd_word_idx     <= rd_word_idx + 1;
                     rd_rem          <= rd_rem - 1;
                  end if;

               when RD_DONE1 =>
                  rdram_done <= '1';
                  rd_state   <= RD_DONE2;

               when RD_DONE2 =>
                  rdram_done <= '0';
                  rd_state   <= RD_IDLE;
            end case;
         end if;
      end if;
   end process;

   -- SDRAM 9th-bit read responder and immediate pixel/Z/9th-bit FIFO sink on clk1x.
   p_sdram_and_fifos : process (clk1x)
      procedure commit_word64(wr : std_logic; din : std_logic_vector(91 downto 0)) is
      begin
         if wr = '1' then
            rdp_mem_write_word64_raw(
               to_integer(unsigned(din(83 downto 64))),
               din(63 downto 0),
               din(91 downto 84)
            );
         end if;
      end procedure;

      procedure commit_sdram9(wr : std_logic; addr_data : std_logic_vector(49 downto 0); be : std_logic_vector(3 downto 0)) is
      begin
         if wr = '1' then
            rdp_mem_write_sdram9_word(
               to_integer(unsigned(addr_data(49 downto 32))),
               addr_data(31 downto 0),
               be
            );
         end if;
      end procedure;
   begin
      if rising_edge(clk1x) then
         if reset = '1' then
            sd_state       <= SD_IDLE;
            sd_word_idx    <= 0;
            sd_rem         <= 0;
            sdram_granted  <= '0';
            sdram_done     <= '0';
            sdram_dataRead <= (others => '0');
            sdram_valid    <= '0';
         else
            commit_word64(fifoout_Wr, fifoout_Din);
            commit_word64(fifooutZ_Wr, fifooutZ_Din);
            commit_sdram9(rdp9fifo_Wr, rdp9fifo_Din(49 downto 0), rdp9fifo_Din(53 downto 50));
            commit_sdram9(rdp9fifoZ_Wr, rdp9fifoZ_Din, x"F");

            case sd_state is
               when SD_IDLE =>
                  sdram_granted <= '0';
                  sdram_done    <= '0';
                  sdram_valid   <= '0';
                  if sdram_request = '1' then
                     sd_word_idx   <= to_integer(sdram_address(26 downto 2));
                     sd_rem        <= to_integer(sdram_burstcount);
                     sdram_granted <= '1';
                     sd_state      <= SD_STREAM;
                  end if;

               when SD_STREAM =>
                  sdram_granted <= '0';
                  if sd_rem = 0 then
                     sdram_valid <= '0';
                     sdram_done  <= '1';
                     sd_state    <= SD_DONE;
                  else
                     sdram_dataRead <= rdp_mem_read_sdram9_word(sd_word_idx);
                     sdram_valid    <= '1';
                     sd_word_idx    <= sd_word_idx + 1;
                     sd_rem         <= sd_rem - 1;
                  end if;

               when SD_DONE =>
                  sdram_done <= '0';
                  sd_state   <= SD_IDLE;
            end case;
         end if;
      end if;
   end process;

end architecture behavioral;
