-- Simulation-only behavioral VHDL-2008 model of mem.ram_sdp matching rtl/ram_sdp.sv.
-- Quartus synthesis continues to use rtl/ram_sdp.sv.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity ram_sdp is
   generic (
      addr_width : natural := 8;
      data_width : natural := 8;
      sel_width  : natural := 0
   );
   port (
      wrclock   : in  std_logic;
      wraddress : in  std_logic_vector(addr_width - 1 downto 0);
      data      : in  std_logic_vector(data_width - 1 downto 0);
      wren      : in  std_logic;

      rdclock   : in  std_logic;
      rdclken   : in  std_logic;
      rdaddress : in  std_logic_vector(addr_width + sel_width - 1 downto 0);
      q         : out std_logic_vector((data_width / (2 ** sel_width)) - 1 downto 0)
   );
end entity ram_sdp;

architecture behavioral of ram_sdp is
   constant Q_WIDTH : natural := data_width / (2 ** sel_width);

   type ram_t is array (0 to (2 ** addr_width) - 1) of std_logic_vector(data_width - 1 downto 0);
   signal ram  : ram_t := (others => (others => '0'));
   signal word : std_logic_vector(data_width - 1 downto 0) := (others => '0');
begin

   assert (Q_WIDTH * (2 ** sel_width)) = data_width
      report "ram_sdp: data_width must be a multiple of 2**sel_width"
      severity failure;

   process (wrclock)
   begin
      if rising_edge(wrclock) then
         if wren = '1' then
            ram(to_integer(unsigned(wraddress))) <= data;
         end if;
      end if;
   end process;

   process (rdclock)
   begin
      if rising_edge(rdclock) then
         if rdclken = '1' then
            word <= ram(to_integer(unsigned(rdaddress(addr_width + sel_width - 1 downto sel_width))));
         end if;
      end if;
   end process;

   g_full : if sel_width = 0 generate
      q <= word;
   end generate;

   g_slice : if sel_width > 0 generate
      signal sel : unsigned(sel_width - 1 downto 0) := (others => '0');
   begin
      process (rdclock)
      begin
         if rising_edge(rdclock) then
            if rdclken = '1' then
               sel <= unsigned(rdaddress(sel_width - 1 downto 0));
            end if;
         end if;
      end process;

      q <= word((to_integer(sel) + 1) * Q_WIDTH - 1 downto to_integer(sel) * Q_WIDTH);
   end generate;

end architecture behavioral;
