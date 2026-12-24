library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all; 

library mem;

entity RDRAMRegs is
   port 
   (
      clk1x            : in  std_logic;
      ce               : in  std_logic;
      reset            : in  std_logic;

      RAMSIZE8         : in  std_logic := '1';
      upperMode        : in  std_logic := '0';
      
      bus_addr         : in  unsigned(19 downto 0); 
      bus_dataWrite    : in  std_logic_vector(31 downto 0);
      bus_read         : in  std_logic;
      bus_write        : in  std_logic;
      bus_dataRead     : out std_logic_vector(31 downto 0) := (others => '0');
      bus_done         : out std_logic := '0'
   );
end entity;

architecture arch of RDRAMRegs is

   type t_chip_q is array(0 to 3) of std_logic_vector(31 downto 0);
   type t_written is array(0 to 3) of std_logic_vector(15 downto 0);

   signal reg_addr     : std_logic_vector(3 downto 0);
   signal is_bcast     : std_logic;
   signal chip_valid   : std_logic;
   signal chip_sel     : integer range 0 to 3;
   signal write_valid  : std_logic;
   signal write_data   : std_logic_vector(31 downto 0);
   signal wren_chip    : std_logic_vector(3 downto 0);
   signal q_chip       : t_chip_q;
   
   signal reg_written  : t_written := (others => (others => '0'));

   signal read_next    : std_logic := '0';
   signal read_ram     : std_logic := '0';
   signal read_xor     : std_logic := '0';
   signal read_config  : std_logic := '0';
   signal read_written : std_logic := '0';
   signal read_reg     : unsigned(3 downto 0) := (others => '0');
   signal read_chip    : integer range 0 to 3 := 0;

begin 

   reg_addr    <= std_logic_vector(bus_addr(5 downto 2));
   is_bcast    <= bus_addr(19);
   chip_valid  <= '1' when (is_bcast = '0' and ((RAMSIZE8 = '1' and bus_addr(18 downto 13) = 0) or (RAMSIZE8 = '0' and bus_addr(18 downto 12) = 0))) else '0';
   chip_sel    <= to_integer(bus_addr(12 downto 11));
   write_valid <= '1' when (reset = '0' and ce = '1' and bus_write = '1' and bus_addr(5 downto 2) >= 1 and bus_addr(5 downto 2) <= 9) else '0';

   -- RefRow (reg 5) masks unimplemented bit 16 (observed as 0 in PAL N64 hwtest
   -- v2 RDRAM_REGS_BCAST) along with reserved bits [18:17] and [7:0] (inferred
   -- from Rambus 18Mb RefRow RowField/BankField layout while preserving 0x10080300).
   -- Odd-register writes store bus_dataWrite directly; only odd reads need UPPER.
   write_data  <= (bus_dataWrite and x"FFF8FF00") when (bus_addr(5 downto 2) = 5) else bus_dataWrite;

   gchips : for c in 0 to 3 generate
   begin
      wren_chip(c) <= '1' when (write_valid = '1' and (is_bcast = '1' or (chip_valid = '1' and chip_sel = c))) else '0';

      iREGRAM: entity mem.ram_sdp
      generic map
      (
         addr_width  => 4,
         data_width  => 32
      )
      port map
      (
         wrclock     => clk1x,
         wraddress   => reg_addr,
         data        => write_data,
         wren        => wren_chip(c),

         rdclock     => clk1x,
         rdclken     => ce,
         rdaddress   => reg_addr,
         q           => q_chip(c)
      );
   end generate;


   process (clk1x)
   begin
      if rising_edge(clk1x) then
      
         if (reset = '1') then
            
            bus_done     <= '0';
            reg_written  <= (others => (others => '0'));
            read_next    <= '0';
            read_ram     <= '0';
            read_xor     <= '0';
            read_config  <= '0';
            read_written <= '0';
            read_reg     <= (others => '0');
            read_chip    <= 0;
            
         elsif (ce = '1') then
         
            bus_done     <= '0';
            bus_dataRead <= (others => '0');
            read_next    <= '0';

            -- bus read
            if (bus_read = '1') then
               read_next    <= '1';
               read_ram     <= '0';
               read_xor     <= '0';
               read_config  <= '0';
               read_chip    <= chip_sel;
               read_written <= reg_written(chip_sel)(to_integer(bus_addr(5 downto 2)));
               read_reg     <= bus_addr(5 downto 2);
               if (chip_valid = '1' and not (bus_addr(2) = '1' and upperMode = '0')) then
                  if (bus_addr(5 downto 2) = 0) then
                     read_config <= '1';
                  elsif (bus_addr(5 downto 2) <= 9) then
                     read_ram <= '1';
                  end if;
                  if (bus_addr(5 downto 2) = 3) then
                     read_xor <= '1';
                  end if;
               end if;
            end if;
            
            if (read_next = '1') then
               bus_done <= '1';
               if (read_config = '1') then
                  bus_dataRead <= x"B4190010";
               elsif (read_ram = '1') then
                  if (read_written = '1') then
                     if (read_xor = '1') then
                        bus_dataRead <= q_chip(read_chip) xor x"C0C0C0C0";
                     else
                        bus_dataRead <= q_chip(read_chip);
                     end if;
                  else
                     case (to_integer(read_reg)) is
                        when 2      => bus_dataRead <= x"2B3B1A0B";
                        when 3      => bus_dataRead <= x"060080C0";
                        when 5      => bus_dataRead <= x"10080300";
                        when 6      => bus_dataRead <= x"101C0A04";
                        when others => bus_dataRead <= (others => '0');
                     end case;
                  end if;
               end if;
            end if;
            
            -- bus write
            if (bus_write = '1') then
               bus_done <= '1';
               for c in 0 to 3 loop
                  if (wren_chip(c) = '1') then
                     reg_written(c)(to_integer(bus_addr(5 downto 2))) <= '1';
                  end if;
               end loop;
            end if;

         end if;
      end if;
   end process;

end architecture;





