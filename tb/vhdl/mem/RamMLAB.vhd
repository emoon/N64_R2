-- Simulation-only behavioral VHDL-2008 model of mem.RamMLAB matching rtl/RamMLAB.vhd.
-- Quartus synthesis continues to use rtl/RamMLAB.vhd (altdpram with registered write
-- port and unregistered read address/output).

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity RamMLAB is
   generic (
      width         : natural;
      width_byteena : natural := 1;
      widthad       : natural
   );
   port (
      inclock   : in  std_logic;
      wren      : in  std_logic;
      data      : in  std_logic_vector(width - 1 downto 0);
      wraddress : in  std_logic_vector(widthad - 1 downto 0);
      rdaddress : in  std_logic_vector(widthad - 1 downto 0);
      q         : out std_logic_vector(width - 1 downto 0)
   );
end entity RamMLAB;

architecture behavioral of RamMLAB is
   type ram_t is array (0 to (2 ** widthad) - 1) of std_logic_vector(width - 1 downto 0);
   signal ram : ram_t := (others => (others => '0'));
begin

   process (inclock)
   begin
      if rising_edge(inclock) then
         if wren = '1' then
            ram(to_integer(unsigned(wraddress))) <= data;
         end if;
      end if;
   end process;

   q <= ram(to_integer(unsigned(rdaddress))) when not is_x(rdaddress) else (others => '0');

end architecture behavioral;
