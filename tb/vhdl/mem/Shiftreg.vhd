-- Simulation-only behavioral VHDL-2008 model of mem.Shiftreg matching rtl/Shiftreg.vhd.
-- Quartus synthesis continues to use rtl/Shiftreg.vhd (altshift_taps).

library IEEE;
use IEEE.std_logic_1164.all;

entity Shiftreg is
   generic (
      USE_BRAM : std_logic;
      DEPTH    : natural;
      BITS     : natural
   );
   port (
      clk      : in  std_logic;
      clk_en   : in  std_logic;
      data_in  : in  std_logic_vector(BITS - 1 downto 0);
      data_out : out std_logic_vector(BITS - 1 downto 0)
   );
end entity Shiftreg;

architecture behavioral of Shiftreg is
   type t_shift is array (0 to DEPTH - 1) of std_logic_vector(BITS - 1 downto 0);
   signal shift : t_shift := (others => (others => '0'));
begin

   assert DEPTH >= 1 and BITS >= 1
      report "Shiftreg: DEPTH and BITS must be >= 1"
      severity failure;

   process (clk)
   begin
      if rising_edge(clk) then
         if clk_en = '1' then
            shift(0) <= data_in;
            if DEPTH > 1 then
               for i in 1 to DEPTH - 1 loop
                  shift(i) <= shift(i - 1);
               end loop;
            end if;
         end if;
      end if;
   end process;

   data_out <= shift(DEPTH - 1);

end architecture behavioral;
