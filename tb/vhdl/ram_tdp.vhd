-- Simulation-only behavioral VHDL-2008 model of work.ram_tdp matching
-- rtl/ram_tdp.sv. Quartus synthesis and Verilator continue to use the SV RTL.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity ram_tdp is
   generic (
      addr_width : natural := 8;
      data_width : natural := 8
   );
   port (
      clock     : in  std_logic;

      address_a : in  std_logic_vector(addr_width - 1 downto 0);
      data_a    : in  std_logic_vector(data_width - 1 downto 0);
      wren_a    : in  std_logic;
      q_a       : out std_logic_vector(data_width - 1 downto 0) := (others => '0');

      address_b : in  std_logic_vector(addr_width - 1 downto 0);
      data_b    : in  std_logic_vector(data_width - 1 downto 0);
      wren_b    : in  std_logic;
      q_b       : out std_logic_vector(data_width - 1 downto 0) := (others => '0')
   );
end entity ram_tdp;

architecture behavioral of ram_tdp is
   type ram_t is array (0 to (2 ** addr_width) - 1) of std_logic_vector(data_width - 1 downto 0);
begin

   process (clock)
      variable mem   : ram_t := (others => (others => '0'));
      variable idx_a : natural;
      variable idx_b : natural;
   begin
      if rising_edge(clock) then
         idx_a := to_integer(unsigned(address_a));
         if wren_a = '1' then
            mem(idx_a) := data_a;
            q_a        <= data_a;
         else
            q_a <= mem(idx_a);
         end if;

         idx_b := to_integer(unsigned(address_b));
         if wren_b = '1' then
            mem(idx_b) := data_b;
            q_b        <= data_b;
         else
            q_b <= mem(idx_b);
         end if;
      end if;
   end process;

end architecture behavioral;
