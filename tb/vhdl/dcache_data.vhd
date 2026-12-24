-- Simulation-only behavioral VHDL-2008 model of work.dcache_data matching
-- rtl/dcache_data.sv and rtl/ram_tdp.sv. Quartus synthesis and Verilator
-- continue to use the SV RTL.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity dcache_data is
   port (
      clock       : in  std_logic;

      fill_clock  : in  std_logic;
      fill_wren   : in  std_logic;
      fill_word   : in  std_logic;
      fill_data   : in  std_logic_vector(63 downto 0);

      fill_active : in  std_logic;
      fill_commit : in  std_logic;
      address     : in  std_logic_vector(9 downto 0);
      data        : in  std_logic_vector(63 downto 0);
      byteena     : in  std_logic_vector(7 downto 0);
      wren        : in  std_logic;
      q           : out std_logic_vector(63 downto 0)
   );
end entity dcache_data;

architecture behavioral of dcache_data is
   type fill_buf_t is array (0 to 1) of std_logic_vector(63 downto 0);
   type bank_t is array (0 to 511) of std_logic_vector(63 downto 0);
   type mem_t is array (0 to 1) of bank_t;

   signal fill_arrived        : fill_buf_t := (others => (others => '0'));
   signal fill_waiting        : fill_buf_t := (others => (others => '0'));
   signal fill_sampled_before : fill_buf_t := (others => (others => '0'));
   signal stored_q            : std_logic_vector(63 downto 0) := (others => '0');
   signal q_word              : std_logic := '0';
begin

   process (fill_clock)
   begin
      if rising_edge(fill_clock) then
         if fill_wren = '1' then
            if fill_word = '0' then
               fill_arrived(0) <= fill_data;
            else
               fill_arrived(1) <= fill_data;
            end if;
         end if;
      end if;
   end process;

   process (clock)
      variable mem        : mem_t := (others => (others => (others => '0')));
      variable line_idx   : natural;
      variable addr_word  : natural;
      variable other_word : natural;
      variable word_val   : std_logic_vector(63 downto 0);
   begin
      if rising_edge(clock) then
         fill_waiting        <= fill_arrived;
         fill_sampled_before <= fill_waiting;
         q_word              <= address(0);

         if fill_commit = '1' then
            assert fill_waiting(0) = fill_arrived(0)
               and fill_waiting(1) = fill_arrived(1)
               and fill_waiting(0) = fill_sampled_before(0)
               and fill_waiting(1) = fill_sampled_before(1)
               report "dcache_data: fill_commit before two clock edges sampled both fill words"
               severity error;
         end if;

         if not is_x(address) then
            line_idx := to_integer(unsigned(address(9 downto 1)));
            if address(0) = '0' then
               addr_word  := 0;
               other_word := 1;
            else
               addr_word  := 1;
               other_word := 0;
            end if;

            if fill_commit = '1' then
               mem(other_word)(line_idx) := fill_waiting(other_word);
            end if;

            word_val := mem(addr_word)(line_idx);
            for i in 0 to 7 loop
               if wren = '1' and byteena(i) = '1' then
                  word_val(i * 8 + 7 downto i * 8) := data(i * 8 + 7 downto i * 8);
               elsif fill_commit = '1' then
                  word_val(i * 8 + 7 downto i * 8) := fill_waiting(addr_word)(i * 8 + 7 downto i * 8);
               end if;
            end loop;
            mem(addr_word)(line_idx) := word_val;
            stored_q <= word_val;
         end if;
      end if;
   end process;

   q <= fill_waiting(0) when (fill_active = '1' and q_word = '0') else
        fill_waiting(1) when (fill_active = '1' and q_word = '1') else
        stored_q;

end architecture behavioral;
