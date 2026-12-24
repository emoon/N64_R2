-- Regression testbench for PI open-bus DMA (hwtest v2 PI_DMA_OPEN_BUS):
-- 1. Priming PI with a 4-byte ROM DMA (0x1000_0000 -> 0x8037_1240) followed by
--    a 64-byte open-bus DMA at 0x1800_0000 returns 0x0000_0000 across all 16
--    words (never stale SDRAM data 0x1240_1240), does not assert sdram_request,
--    and does not assert error_PI.
-- 2. Non-zero open-bus page addresses (0x1800_1234) return the low 16 bits of
--    each AD16 page address and update across page boundaries in both FASTROM=0
--    and FASTROM=1 modes.
-- 3. Unmapped Domain 2 (< 0x0800_0000) and unmapped SRAM/Flash (SAVETYPE=000)
--    also return open-bus page addresses without issuing SDRAM requests.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_pi is
end entity tb_pi;

architecture sim of tb_pi is
   constant PI_REG_DRAM_ADDR : unsigned(19 downto 0) := x"00000";
   constant PI_REG_CART_ADDR : unsigned(19 downto 0) := x"00004";
   constant PI_REG_WR_LEN    : unsigned(19 downto 0) := x"0000C";
   constant PI_REG_STATUS    : unsigned(19 downto 0) := x"00010";
   constant PI_REG_DOM1_LAT  : unsigned(19 downto 0) := x"00014";
   constant PI_REG_DOM1_PWD  : unsigned(19 downto 0) := x"00018";
   constant PI_REG_DOM1_PGS  : unsigned(19 downto 0) := x"0001C";
   constant PI_REG_DOM1_RLS  : unsigned(19 downto 0) := x"00020";

   constant RDRAM_BYTES      : natural := 512;
   type byte_mem_t is array (0 to RDRAM_BYTES - 1) of std_logic_vector(7 downto 0);

   signal clk1x              : std_logic := '0';
   signal reset              : std_logic := '1';
   signal fastrom            : std_logic := '0';

   signal irq_out            : std_logic;
   signal error_pi           : std_logic;

   signal sdram_request      : std_logic;
   signal sdram_address      : unsigned(26 downto 0);
   signal sdram_done         : std_logic := '0';
   signal sdram_dataRead     : std_logic_vector(31 downto 0) := (others => '0');
   signal sdram_req_count    : natural := 0;

   signal PIfifo_Din         : std_logic_vector(92 downto 0);
   signal PIfifo_Wr          : std_logic;

   signal bus_reg_addr       : unsigned(19 downto 0) := (others => '0');
   signal bus_reg_dataWrite  : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_reg_read       : std_logic := '0';
   signal bus_reg_write      : std_logic := '0';
   signal bus_reg_dataRead   : std_logic_vector(31 downto 0);
   signal bus_reg_done       : std_logic;

   signal bus_cart_addr      : unsigned(31 downto 0) := (others => '0');
   signal bus_cart_read      : std_logic := '0';
   signal bus_cart_dataRead  : std_logic_vector(31 downto 0);
   signal bus_cart_done      : std_logic;

   signal rdram              : byte_mem_t := (others => x"A5");
   signal tb_rdram_fill      : std_logic := '0';
   signal tb_rdram_fill_val  : std_logic_vector(7 downto 0) := x"A5";

   function rdram_word_be(mem : byte_mem_t; byte_addr : natural) return std_logic_vector is
   begin
      return mem(byte_addr + 0) & mem(byte_addr + 1) & mem(byte_addr + 2) & mem(byte_addr + 3);
   end function;
begin

   u_pi : entity work.PI
      port map (
         clk1x              => clk1x,
         ce                 => '1',
         reset              => reset,
         second_ena         => '0',
         FASTROM            => fastrom,
         SAVETYPE           => "000",
         fastDecay          => '1',
         cartAvailable      => '1',
         cartSize           => to_unsigned(16#100000#, 27), -- 1 MiB ROM (0x10000000..0x100FFFFF)
         ddDiskAvailable    => '0',
         ddIplAvailable     => '0',
         ddDevMode          => '0',
         hpsRTC             => (others => '0'),
         irq_out            => irq_out,
         dd_irq_out         => open,
         error_PI           => error_pi,
         change_sram        => open,
         change_flash       => open,
         sdram_request      => sdram_request,
         sdram_rnw          => open,
         sdram_address      => sdram_address,
         sdram_burstcount   => open,
         sdram_writeMask    => open,
         sdram_dataWrite    => open,
         sdram_done         => sdram_done,
         sdram_dataRead     => sdram_dataRead,
         rdram_request      => open,
         rdram_rnw          => open,
         rdram_address      => open,
         rdram_burstcount   => open,
         rdram_done         => '0',
         rdram_dataRead     => (others => '0'),
         ddram_request      => open,
         ddram_rnw          => open,
         ddram_address      => open,
         ddram_burstcount   => open,
         ddram_writeMask    => open,
         ddram_dataWrite    => open,
         ddram_done         => '0',
         ddram_dataRead     => (others => '0'),
         PIfifo_Din         => PIfifo_Din,
         PIfifo_Wr          => PIfifo_Wr,
         PIfifo_nearfull    => '0',
         PIfifo_empty       => '1',
         bus_reg_addr       => bus_reg_addr,
         bus_reg_dataWrite  => bus_reg_dataWrite,
         bus_reg_read       => bus_reg_read,
         bus_reg_write      => bus_reg_write,
         bus_reg_dataRead   => bus_reg_dataRead,
         bus_reg_done       => bus_reg_done,
         bus_cart_addr      => bus_cart_addr,
         bus_cart_dataWrite => (others => '0'),
         bus_cart_read      => bus_cart_read,
         bus_cart_write     => '0',
         bus_cart_dataRead  => bus_cart_dataRead,
         bus_cart_done      => bus_cart_done,
         SS_reset           => '0',
         SS_DataWrite       => (others => '0'),
         SS_Adr             => (others => '0'),
         SS_wren            => '0',
         SS_rden            => '0',
         SS_DataRead        => open,
         SS_idle            => open
      );

   -- SDRAM model: ROM starts at SDRAM 0x1000000 with header bytes 80 37 12 40
   -- stored in little-endian SDRAM lane order (halfword +0 = 0x3780, +2 = 0x4012).
   sdram_model : process (clk1x)
   begin
      if rising_edge(clk1x) then
         sdram_done <= '0';
         if reset = '1' then
            sdram_req_count <= 0;
            sdram_dataRead  <= (others => '0');
         elsif sdram_request = '1' then
            sdram_req_count <= sdram_req_count + 1;
            sdram_done      <= '1';
            if sdram_address = to_unsigned(16#1000000#, 27) then
               sdram_dataRead <= x"40123780";
            elsif sdram_address = to_unsigned(16#1000002#, 27) then
               sdram_dataRead <= x"00004012";
            else
               sdram_dataRead <= x"BEEFCAFE";
            end if;
         end if;
      end if;
   end process;

   -- Capture PIfifo writes into byte-addressed RDRAM model.
   rdram_sink : process (clk1x)
      variable base_addr : natural;
      variable mask      : std_logic_vector(7 downto 0);
      variable data64    : std_logic_vector(63 downto 0);
   begin
      if rising_edge(clk1x) then
         if tb_rdram_fill = '1' then
            rdram <= (others => tb_rdram_fill_val);
         elsif PIfifo_Wr = '1' then
            base_addr := to_integer(unsigned(PIfifo_Din(84 downto 64))) * 8;
            mask      := PIfifo_Din(92 downto 85);
            data64    := PIfifo_Din(63 downto 0);
            for b in 0 to 7 loop
               if mask(b) = '1' and (base_addr + b) < RDRAM_BYTES then
                  rdram(base_addr + b) <= data64(b * 8 + 7 downto b * 8);
               end if;
            end loop;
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

      procedure fill_rdram(val : std_logic_vector(7 downto 0)) is
      begin
         tb_rdram_fill_val <= val;
         tb_rdram_fill     <= '1';
         tick;
         tb_rdram_fill <= '0';
      end procedure;

      procedure pi_reg_wr(reg : unsigned(19 downto 0); val : std_logic_vector(31 downto 0)) is
      begin
         bus_reg_addr      <= reg;
         bus_reg_dataWrite <= val;
         bus_reg_write     <= '1';
         tick;
         bus_reg_write <= '0';
         assert bus_reg_done = '1'
            report "PI reg write did not assert bus_reg_done"
            severity error;
      end procedure;

      procedure pi_reg_rd(reg : unsigned(19 downto 0); variable val : out std_logic_vector(31 downto 0)) is
      begin
         bus_reg_addr <= reg;
         bus_reg_read <= '1';
         tick;
         bus_reg_read <= '0';
         assert bus_reg_done = '1'
            report "PI reg read did not assert bus_reg_done"
            severity error;
         val := bus_reg_dataRead;
      end procedure;

      procedure pi_cart_rd(addr : unsigned(31 downto 0); variable val : out std_logic_vector(31 downto 0)) is
         variable guard : natural := 0;
      begin
         bus_cart_addr <= addr;
         bus_cart_read <= '1';
         tick;
         bus_cart_read <= '0';
         while bus_cart_done = '0' loop
            tick;
            guard := guard + 1;
            assert guard < 1000
               report "PI cart direct read timed out at 0x" & to_hstring(addr)
               severity failure;
         end loop;
         val := bus_cart_dataRead;
      end procedure;

      procedure run_pi_dma_cart_to_rdram(
         label_str : string;
         dram_addr : std_logic_vector(31 downto 0);
         cart_addr : std_logic_vector(31 downto 0);
         byte_len  : natural
      ) is
         variable guard  : natural := 0;
         variable status : std_logic_vector(31 downto 0);
      begin
         pi_reg_wr(PI_REG_STATUS,    x"00000002"); -- clear IRQ
         pi_reg_wr(PI_REG_DRAM_ADDR, dram_addr);
         pi_reg_wr(PI_REG_CART_ADDR, cart_addr);
         pi_reg_wr(PI_REG_WR_LEN,    std_logic_vector(to_unsigned(byte_len - 1, 32)));
         while irq_out = '0' loop
            assert error_pi = '0'
               report label_str & ": unexpected error_PI asserted during DMA"
               severity error;
            tick;
            guard := guard + 1;
            assert guard < 20000
               report label_str & ": timed out waiting for PI DMA IRQ"
               severity failure;
         end loop;
         pi_reg_rd(PI_REG_STATUS, status);
         assert status(0) = '0' and status(3) = '1'
            report label_str & ": expected DMAbusy=0 IRQ=1, got 0x" & to_hstring(status)
            severity error;
         pi_reg_wr(PI_REG_STATUS, x"00000002");
      end procedure;

      procedure check_word(label_str : string; byte_addr : natural; expected : std_logic_vector(31 downto 0)) is
         variable got : std_logic_vector(31 downto 0);
      begin
         got := rdram_word_be(rdram, byte_addr);
         assert got = expected
            report label_str & " @0x" & to_hstring(to_unsigned(byte_addr, 12)) &
                   ": expected 0x" & to_hstring(expected) & ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      variable v             : std_logic_vector(31 downto 0);
      variable req_before    : natural;
   begin
      reset <= '1';
      for i in 0 to 3 loop
         tick;
      end loop;
      reset <= '0';
      tick;

      -- Configure Domain 1 timings (PGS=7 -> 256-byte pages, matching real N64 default)
      pi_reg_wr(PI_REG_DOM1_LAT, x"00000008");
      pi_reg_wr(PI_REG_DOM1_PWD, x"00000004");
      pi_reg_wr(PI_REG_DOM1_PGS, x"00000007");
      pi_reg_wr(PI_REG_DOM1_RLS, x"00000001");

      -- 1. Exact PI_DMA_OPEN_BUS sequence from hwtest v2:
      --    Prime with 4-byte ROM DMA (0x1000_0000 -> 0x8037_1240).
      fill_rdram(x"A5");
      run_pi_dma_cart_to_rdram("PRIME_ROM", x"00000000", x"10000000", 4);
      check_word("PRIME_ROM_W0", 0, x"80371240");

      -- Direct open-bus read at 0x1800_0000 returns 0x0000_0000.
      pi_cart_rd(x"18000000", v);
      assert v = x"00000000"
         report "PI_DMA_OPEN_BUS: direct_w0 expected 0x00000000, got 0x" & to_hstring(v)
         severity error;

      -- 64-byte open-bus DMA at 0x1800_0000: must NOT touch SDRAM, must return 0x00000000.
      fill_rdram(x"A5");
      req_before := sdram_req_count;
      run_pi_dma_cart_to_rdram("OPEN_BUS_64B", x"00000000", x"18000000", 64);
      assert sdram_req_count = req_before
         report "PI_DMA_OPEN_BUS: open-bus DMA unexpectedly issued SDRAM request"
         severity error;
      for w in 0 to 15 loop
         check_word("OPEN_BUS_W", w * 4, x"00000000");
      end loop;

      -- 2. Non-zero open-bus page address & page-boundary crossing (PGS=2 -> 16-byte pages):
      --    Start at 0x1800_1234 for 32 bytes:
      --    bytes 0..11  (0x1234..0x123F) -> page 0x1234 -> 0x12341234 x 3
      --    bytes 12..27 (0x1240..0x124F) -> page 0x1240 -> 0x12401240 x 4
      --    bytes 28..31 (0x1250..0x1253) -> page 0x1250 -> 0x12501250 x 1
      pi_reg_wr(PI_REG_DOM1_PGS, x"00000002");

      for mode in 0 to 1 loop
         if mode = 0 then fastrom <= '0'; else fastrom <= '1'; end if;
         tick;
         fill_rdram(x"5A");
         req_before := sdram_req_count;
         run_pi_dma_cart_to_rdram("OPEN_BUS_PAGE_CROSS", x"00000040", x"18001234", 32);
         assert sdram_req_count = req_before
            report "OPEN_BUS_PAGE_CROSS: unexpectedly issued SDRAM request"
            severity error;
         check_word("OB_P0_W0", 16#40# +  0, x"12341234");
         check_word("OB_P0_W1", 16#40# +  4, x"12341234");
         check_word("OB_P0_W2", 16#40# +  8, x"12341234");
         check_word("OB_P1_W0", 16#40# + 12, x"12401240");
         check_word("OB_P1_W1", 16#40# + 16, x"12401240");
         check_word("OB_P1_W2", 16#40# + 20, x"12401240");
         check_word("OB_P1_W3", 16#40# + 24, x"12401240");
         check_word("OB_P2_W0", 16#40# + 28, x"12501250");
      end loop;

      -- 3. Unmapped Domain 2 (< 0x0800_0000) and unmapped SRAM (SAVETYPE=000 at 0x0800_0000).
      --    With reset DOM2_PGS=0 (4-byte pages), bytes 0..3 latch page 0x0000 and bytes 4..7 latch 0x0004.
      fastrom <= '0';
      tick;
      fill_rdram(x"A5");
      req_before := sdram_req_count;
      run_pi_dma_cart_to_rdram("OPEN_BUS_DOM2_LOW", x"00000080", x"06000000", 8);
      run_pi_dma_cart_to_rdram("OPEN_BUS_NOSRAM",   x"00000088", x"08000000", 8);
      assert sdram_req_count = req_before
         report "OPEN_BUS_DOM2: unexpectedly issued SDRAM request"
         severity error;
      check_word("OB_DOM2_W0",   16#80#, x"00000000");
      check_word("OB_DOM2_W1",   16#84#, x"00040004");
      check_word("OB_NOSRAM_W0", 16#88#, x"00000000");
      check_word("OB_NOSRAM_W1", 16#8C#, x"00040004");

      report "tb_pi PASSED";
      wait;
   end process;

end architecture sim;
