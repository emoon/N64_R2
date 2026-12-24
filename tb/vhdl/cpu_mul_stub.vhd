-- Simulation-only behavioral VHDL-2008 model of work.cpu_mul matching the
-- 2-cycle latency of the Cyclone V altera_mult_add in rtl/cpu_mul.vhd.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity cpu_mul is
   port (
      clk       : in  std_logic;
      sign      : in  std_logic;
      value1_in : in  std_logic_vector(63 downto 0);
      value2_in : in  std_logic_vector(63 downto 0);
      result    : out std_logic_vector(127 downto 0) := (others => '0')
   );
end entity cpu_mul;

architecture behavioral of cpu_mul is
   signal prod_d1 : std_logic_vector(127 downto 0) := (others => '0');
begin
   process (clk)
   begin
      if rising_edge(clk) then
         if sign = '1' then
            prod_d1 <= std_logic_vector(signed(value1_in) * signed(value2_in));
         else
            prod_d1 <= std_logic_vector(unsigned(value1_in) * unsigned(value2_in));
         end if;
         result <= prod_d1;
      end if;
   end process;
end architecture behavioral;
