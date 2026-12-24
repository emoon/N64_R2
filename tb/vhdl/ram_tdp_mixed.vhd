-- Simulation-only behavioral VHDL-2008 model of work.ram_tdp_mixed matching
-- rtl/ram_tdp_mixed.sv. Quartus synthesis and Verilator continue to use the SV RTL.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity ram_tdp_mixed is
   generic (
      addr_width_a    : natural := 8;
      data_width_a    : natural := 8;
      addr_width_b    : natural := 8;
      data_width_b    : natural := 8;
      width_byteena_a : natural := 1
   );
   port (
      clock     : in  std_logic;

      address_a : in  std_logic_vector(addr_width_a - 1 downto 0);
      data_a    : in  std_logic_vector(data_width_a - 1 downto 0);
      byteena_a : in  std_logic_vector(width_byteena_a - 1 downto 0);
      wren_a    : in  std_logic;
      q_a       : out std_logic_vector(data_width_a - 1 downto 0) := (others => '0');

      address_b : in  std_logic_vector(addr_width_b - 1 downto 0);
      data_b    : in  std_logic_vector(data_width_b - 1 downto 0);
      wren_b    : in  std_logic;
      q_b       : out std_logic_vector(data_width_b - 1 downto 0) := (others => '0')
   );
end entity ram_tdp_mixed;

architecture behavioral of ram_tdp_mixed is
   constant PART_WIDTH_A : natural := data_width_a / width_byteena_a;
   constant UNIT_WIDTH   : natural := minimum(PART_WIDTH_A, data_width_b);
   constant UNITS_A      : natural := data_width_a / UNIT_WIDTH;
   constant UNITS_B      : natural := data_width_b / UNIT_WIDTH;
   constant SEL_WIDTH    : integer := integer(addr_width_b) - integer(addr_width_a);

   type ram_t is array (0 to (2 ** addr_width_a) - 1) of std_logic_vector(data_width_a - 1 downto 0);
begin

   assert PART_WIDTH_A * width_byteena_a = data_width_a
      and UNITS_A * UNIT_WIDTH = data_width_a
      and UNITS_B * UNIT_WIDTH = data_width_b
      and SEL_WIDTH >= 0
      and UNITS_B * (2 ** SEL_WIDTH) = UNITS_A
      report "ram_tdp_mixed: the two ports do not describe the same memory"
      severity failure;

   process (clock)
      variable mem    : ram_t := (others => (others => '0'));
      variable idx_a  : natural;
      variable idx_b  : natural;
      variable sel_b  : natural;
      variable word_a : std_logic_vector(data_width_a - 1 downto 0);
   begin
      if rising_edge(clock) then
         idx_a  := to_integer(unsigned(address_a));
         word_a := mem(idx_a);
         if wren_a = '1' then
            for i in 0 to width_byteena_a - 1 loop
               if byteena_a(i) = '1' then
                  word_a((i + 1) * PART_WIDTH_A - 1 downto i * PART_WIDTH_A) :=
                     data_a((i + 1) * PART_WIDTH_A - 1 downto i * PART_WIDTH_A);
               end if;
            end loop;
            mem(idx_a) := word_a;
         end if;
         q_a <= word_a;

         if SEL_WIDTH > 0 then
            idx_b := to_integer(unsigned(address_b(addr_width_b - 1 downto SEL_WIDTH)));
            sel_b := to_integer(unsigned(address_b(SEL_WIDTH - 1 downto 0)));
         else
            idx_b := to_integer(unsigned(address_b));
            sel_b := 0;
         end if;
         if wren_b = '1' then
            mem(idx_b)((sel_b + 1) * data_width_b - 1 downto sel_b * data_width_b) := data_b;
            q_b <= data_b;
         else
            q_b <= mem(idx_b)((sel_b + 1) * data_width_b - 1 downto sel_b * data_width_b);
         end if;
      end if;
   end process;

end architecture behavioral;
