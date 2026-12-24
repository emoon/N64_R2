-- Simulation-only behavioral VHDL-2008 model of mem.SyncFifoFallThrough
-- matching rtl/SyncFifoFallThrough.vhd cycle-for-cycle.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;
use IEEE.math_real.all;

entity SyncFifoFallThrough is
   generic (
      SIZE              : integer;
      DATAWIDTH         : integer;
      NEARFULLDISTANCE  : integer;
      NEAREMPTYDISTANCE : integer := 0
   );
   port (
      clk       : in  std_logic;
      reset     : in  std_logic;

      Din       : in  std_logic_vector(DATAWIDTH - 1 downto 0);
      Wr        : in  std_logic;
      Full      : out std_logic := '0';
      NearFull  : out std_logic := '0';

      Dout      : out std_logic_vector(DATAWIDTH - 1 downto 0) := (others => '0');
      Rd        : in  std_logic;
      Empty     : out std_logic := '1';
      NearEmpty : out std_logic := '0'
   );
end entity SyncFifoFallThrough;

architecture behavioral of SyncFifoFallThrough is
   constant SIZEBITS : integer := integer(ceil(log2(real(SIZE))));
   constant MAXCOUNT : unsigned(SIZEBITS - 1 downto 0) := (others => '1');

   type t_memory is array (0 to SIZE - 1) of std_logic_vector(DATAWIDTH - 1 downto 0);
   signal memory  : t_memory := (others => (others => '0'));
   signal wrcnt   : unsigned(SIZEBITS - 1 downto 0) := (others => '0');
   signal rdcnt   : unsigned(SIZEBITS - 1 downto 0) := (others => '0');
   signal fifocnt : unsigned(SIZEBITS - 1 downto 0) := (others => '0');

   signal full_wire  : std_logic;
   signal empty_wire : std_logic;
begin

   assert SIZE >= 2 and (2 ** SIZEBITS) = SIZE
      report "SyncFifoFallThrough: SIZE must be a power of 2 >= 2"
      severity failure;

   full_wire  <= '1' when fifocnt = MAXCOUNT else '0';
   empty_wire <= '1' when fifocnt = 0        else '0';

   process (clk)
      variable new_count : unsigned(SIZEBITS - 1 downto 0);
   begin
      if rising_edge(clk) then
         if reset = '1' then
            wrcnt     <= (others => '0');
            rdcnt     <= (others => '0');
            fifocnt   <= (others => '0');
            Full      <= '0';
            Empty     <= '1';
         else
            new_count := fifocnt;
            if Wr = '1' and full_wire = '0' then
               if Rd = '0' or empty_wire = '1' then
                  new_count := new_count + 1;
               end if;
            elsif Rd = '1' and empty_wire = '0' then
               new_count := new_count - 1;
            end if;

            if fifocnt < NEARFULLDISTANCE then
               NearFull <= '0';
            else
               NearFull <= '1';
            end if;

            if fifocnt >= NEAREMPTYDISTANCE then
               NearEmpty <= '0';
            else
               NearEmpty <= '1';
            end if;

            if Wr = '1' and full_wire = '0' then
               memory(to_integer(wrcnt)) <= Din;
               wrcnt <= wrcnt + 1;
            end if;

            if Rd = '1' and empty_wire = '0' then
               rdcnt <= rdcnt + 1;
               Dout  <= memory(to_integer(rdcnt + 1));
            else
               Dout  <= memory(to_integer(rdcnt));
            end if;

            if new_count = 0 or empty_wire = '1' or (fifocnt = 1 and Rd = '1') then
               Empty <= '1';
            else
               Empty <= '0';
            end if;

            if new_count = MAXCOUNT or full_wire = '1' then
               Full <= '1';
            else
               Full <= '0';
            end if;

            fifocnt <= new_count;
         end if;
      end if;
   end process;

end architecture behavioral;
