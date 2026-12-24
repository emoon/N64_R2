library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all;   
use ieee.math_real.all;  

library mem;
use work.pFunctions.all;

entity cpu_instrcache is
   port 
   (
      clk1x             : in  std_logic;
      clk93             : in  std_logic;
      clk2x             : in  std_logic;
      reset_93          : in  std_logic;
      ce_93             : in  std_logic;
      fifo_block        : in  std_logic;
      
      ram_request       : out std_logic := '0';
      ram_reqAddr       : out unsigned(31 downto 0) := (others => '0');
      ram_active        : in  std_logic := '0';
      ram_grant         : in  std_logic := '0';
      ram_done          : in  std_logic := '0';
      ddr3_DOUT         : in  std_logic_vector(63 downto 0);
      ddr3_DOUT_READY   : in  std_logic;

      writeback_ena     : out std_logic := '0';
      writeback_addr    : out unsigned(31 downto 0) := (others => '0');
      writeback_data    : out std_logic_vector(63 downto 0) := (others => '0');
      
      read_select       : in  std_logic;
      read_addr1        : in  unsigned(31 downto 0);
      read_addr2        : in  unsigned(31 downto 0);
      read_addrCompare1 : in  unsigned(31 downto 0);
      read_addrCompare2 : in  unsigned(31 downto 0);
      read_hit          : out std_logic;
      read_data         : out std_logic_vector(31 downto 0) := (others => '0');
      
      fill_request      : in  std_logic;
      fill_addrData     : in  unsigned(31 downto 0);
      fill_addrTag      : in  unsigned(31 downto 0);
      fill_done         : out std_logic := '0';
      
      CacheCommandEna   : in  std_logic;
      CacheCommand      : in  unsigned(4 downto 0);
      CacheCommandIndex : in  unsigned(8 downto 0);
      CacheCommandAddr  : in  unsigned(31 downto 0);
      CachecommandStall : out std_logic;
      CachecommandDone  : out std_logic := '0';
      CachecommandReload: out std_logic := '0';
      CachecommandRefill: out std_logic := '0';
      
      TagLo_Valid       : in  std_logic;
      TagLo_Addr        : in  unsigned(19 downto 0);

      writeTagEna       : out std_logic := '0';
      writeTagValue     : out unsigned(20 downto 0) := (others => '0');

      SS_reset          : in  std_logic
   );
end entity;

architecture arch of cpu_instrcache is

   -- tags
   signal tag_address_a    : std_logic_vector(8 downto 0) := (others => '0');
   signal tag_data_a       : std_logic_vector(20 downto 0) := (others => '0');
   signal tag_wren_a       : std_logic := '0';
   signal tag_address_b1   : std_logic_vector(8 downto 0);
   signal tag_address_b2   : std_logic_vector(8 downto 0);
   signal tag_q_b1         : std_logic_vector(20 downto 0);
   signal tag_q_b2         : std_logic_vector(20 downto 0);
   signal fill_addrTag_sav : unsigned(13 downto 0) := (others => '0');

   signal read_hit1        : std_logic;
   signal read_hit2        : std_logic;

   -- data
   signal fill_addrTag_1x  : unsigned(8 downto 0) := (others => '0');
   signal fill_addrTag_2x  : unsigned(8 downto 0) := (others => '0');
   signal ram_grant_2x     : std_logic := '0';
   signal cache_addr_a     : unsigned(10 downto 0) := (others => '0');
   signal cache_wr_a       : std_logic;
   
   signal cache_address_b  : std_logic_vector(11 downto 0);
   signal cache_q_b        : std_logic_vector(31 downto 0);
   
   -- state machine
   type tState is
   (
      IDLE,
      CLEARCACHE,
      FILL,
      COMMANDPROCESS,
      COMMANDDONE,
      WB_READ0,
      WB_READ1,
      WB_WRITE,
      WB_DONE
   );
   signal state : tstate := IDLE;
   
   signal fill_latched     : std_logic := '0';
   signal fill_ram_done    : std_logic := '0';
   signal cmd_supported    : std_logic;
   signal cmd_latched      : std_logic := '0';
   signal cmd_op           : unsigned(4 downto 0) := (others => '0');
   signal cmd_index        : unsigned(8 downto 0) := (others => '0');
   signal cmd_addr         : unsigned(31 downto 0) := (others => '0');
   signal cmd_fill_active  : std_logic := '0';
   signal cmd_modified_tag : std_logic := '0';
   signal wb_beat          : unsigned(1 downto 0) := (others => '0');
   signal wb_word0         : std_logic_vector(31 downto 0) := (others => '0');
   
begin 

   -- use two tag rams, so different fetch paths can be calculated in parallel to improve timing

   read_hit          <= read_hit2 when (read_select = '1') else read_hit1;
   cmd_supported     <= '1' when (CacheCommand = 5x"00" or CacheCommand = 5x"04" or CacheCommand = 5x"08" or CacheCommand = 5x"10" or CacheCommand = 5x"14" or CacheCommand = 5x"18") else '0';
   CachecommandStall <= CacheCommandEna and cmd_supported;

   ------------------ tags
   itagram1 : entity mem.RamMLAB
   generic map
   (
      width      => 21, -- 20 bits(31..12) of address + 1 bit valid
      widthad    => 9
   )
   port map
   (
      inclock    => clk93,
      wren       => tag_wren_a,
      data       => tag_data_a,
      wraddress  => tag_address_a,
      rdaddress  => tag_address_b1,
      q          => tag_q_b1
   );
   
   tag_address_b1 <= std_logic_vector(read_addr1(13 downto 5));
   read_hit1      <= '1' when (unsigned(tag_q_b1(19 downto 0)) = read_addrCompare1(31 downto 12) and tag_q_b1(20) = '1') else '0';
   
   itagram2 : entity mem.RamMLAB
   generic map
   (
      width      => 21, -- 20 bits(31..12) of address + 1 bit valid
      widthad    => 9
   )
   port map
   (
      inclock    => clk93,
      wren       => tag_wren_a,
      data       => tag_data_a,
      wraddress  => tag_address_a,
      rdaddress  => tag_address_b2,
      q          => tag_q_b2
   );
   
   tag_address_b2 <= std_logic_vector(cmd_index) when (state = COMMANDPROCESS) else
                     std_logic_vector(read_addr2(13 downto 5));
   read_hit2      <= '1' when (unsigned(tag_q_b2(19 downto 0)) = read_addrCompare2(31 downto 12) and tag_q_b2(20) = '1') else '0';

   --------- data
   
   process (clk1x)
   begin
      if rising_edge(clk1x) then
         fill_addrTag_1x <= fill_addrTag_sav(13 downto 5);
      end if;
   end process;
   
   process (clk2x)
   begin
      if rising_edge(clk2x) then
      
         fill_addrTag_2x <= fill_addrTag_1x;
      
         if (ram_grant = '1'and ram_active = '1') then
            ram_grant_2x <= '1';
         end if;
         
         if (ram_grant = '1') then
            cache_addr_a <= fill_addrTag_2x & "00";
         elsif (ddr3_DOUT_READY = '1') then
            cache_addr_a <= cache_addr_a + 1;
            if (ram_grant_2x = '1' and cache_addr_a(1 downto 0) = "11") then
               ram_grant_2x <= '0';
            end if;
         end if;
         
      end if;
   end process;

   cache_wr_a    <= ram_grant_2x and ddr3_DOUT_READY;

   icache: entity mem.ram_sdp
   generic map 
   ( 
      addr_width    => 11,
      data_width    => 64,
      sel_width     => 1
   )
   port map
   (
      wrclock     => clk2x,
      wraddress   => std_logic_vector(cache_addr_a),
      data        => ddr3_DOUT,
      wren        => cache_wr_a,
      
      rdclock     => clk93,
      rdclken     => ce_93,
      rdaddress   => cache_address_b,
      q           => cache_q_b
   );
   
   cache_address_b <= std_logic_vector(cmd_index) & std_logic_vector(wb_beat) & '0' when (state = WB_READ0) else
                      std_logic_vector(cmd_index) & std_logic_vector(wb_beat) & '1' when (state = WB_READ1) else
                      std_logic_vector(fill_addrTag(13 downto 2))                   when (state = COMMANDDONE) else
                      std_logic_vector(fill_addrTag_sav(13 downto 2))               when (state = FILL) else
                      std_logic_vector(read_addr2(13 downto 2))                     when (read_select = '1') else
                      std_logic_vector(read_addr1(13 downto 2));
   
   read_data       <= byteswap32(cache_q_b);
   
   process (clk93)
   begin
      if rising_edge(clk93) then

         tag_wren_a    <= '0';
         ram_request   <= '0';
         writeback_ena <= '0';
         if (ce_93 = '1') then
            fill_done          <= '0';
            CachecommandDone   <= '0';
            CachecommandReload <= '0';
            CachecommandRefill <= '0';
            writeTagEna        <= '0';
         end if;
         
         if (fill_request = '1') then
            fill_latched <= '1';
         end if;

         if (CacheCommandEna = '1' and cmd_supported = '1') then
            cmd_latched <= '1';
            cmd_op      <= CacheCommand;
            cmd_index   <= CacheCommandIndex;
            cmd_addr    <= CacheCommandAddr;
         end if;

         if (SS_reset = '1' or reset_93 = '1') then
            fill_latched       <= '0';
            fill_ram_done      <= '0';
            fill_done          <= '0';
            cmd_latched        <= '0';
            cmd_fill_active    <= '0';
            cmd_modified_tag   <= '0';
            wb_beat            <= (others => '0');
            CachecommandDone   <= '0';
            CachecommandReload <= '0';
            CachecommandRefill <= '0';
            writeTagEna        <= '0';
         end if;

         if (SS_reset = '1') then
            state            <= CLEARCACHE;
            tag_data_a       <= (others => '0');
            tag_address_a    <= (others => '0');
            tag_wren_a       <= '1';
         elsif (reset_93 = '1' and state /= CLEARCACHE) then
            state            <= IDLE;
            fill_addrTag_sav <= fill_addrTag(13 downto 0);
         else

            case(state) is
            
               when IDLE =>
                  fill_addrTag_sav <= fill_addrTag(13 downto 0);
                  if ((CacheCommandEna = '1' and cmd_supported = '1') or cmd_latched = '1') then
                     state       <= COMMANDPROCESS;
                     cmd_latched <= '0';
                  elsif (fill_request = '1' or fill_latched = '1') then
                     state           <= FILL;
                     cmd_fill_active <= '0';
                     ram_request     <= '1';
                     ram_reqAddr     <= fill_addrData(31 downto 5) & "00000";
                     fill_latched    <= '0';
                  end if;
                  
               when CLEARCACHE =>
                  tag_wren_a     <= '1';
                  if (tag_address_a /= 9x"1FF") then
                     tag_address_a <= std_logic_vector(unsigned(tag_address_a) + 1);
                  else
                     state          <= IDLE;
                  end if;
                  
               when FILL =>
                  if (ram_done = '1' or fill_ram_done = '1') then
                     if (ce_93 = '1') then
                        fill_ram_done <= '0';
                        tag_wren_a    <= '1';
                        if (cmd_fill_active = '1') then
                           state           <= COMMANDDONE;
                           cmd_fill_active <= '0';
                           tag_data_a      <= '1' & std_logic_vector(cmd_addr(31 downto 12));
                           tag_address_a   <= std_logic_vector(cmd_index);
                        else
                           state         <= IDLE;
                           tag_data_a    <= '1' & std_logic_vector(fill_addrData(31 downto 12));
                           tag_address_a <= std_logic_vector(fill_addrTag_sav(13 downto 5));
                           fill_done     <= '1';
                        end if;
                     else
                        fill_ram_done <= '1';
                     end if;
                  end if;

               when COMMANDPROCESS =>
                  if (ce_93 = '1') then
                     tag_address_a    <= std_logic_vector(cmd_index);
                     cmd_modified_tag <= '0';
                     case (cmd_op) is
                        when 5x"00" => -- icache index invalidate
                           state            <= COMMANDDONE;
                           tag_wren_a       <= '1';
                           if (tag_q_b2(20) = '1') then
                              tag_data_a    <= '0' & std_logic_vector(cmd_addr(31 downto 12));
                           else
                              tag_data_a    <= '0' & tag_q_b2(19 downto 0);
                           end if;
                           cmd_modified_tag <= '1';

                        when 5x"04" => -- icache index load tag
                           state          <= COMMANDDONE;
                           writeTagEna    <= '1';
                           writeTagValue  <= unsigned(tag_q_b2);

                        when 5x"08" => -- icache index store tag
                           state            <= COMMANDDONE;
                           tag_wren_a       <= '1';
                           tag_data_a       <= TagLo_Valid & std_logic_vector(TagLo_Addr);
                           cmd_modified_tag <= '1';

                        when 5x"10" => -- icache hit invalidate
                           state <= COMMANDDONE;
                           if (tag_q_b2(20) = '1' and unsigned(tag_q_b2(19 downto 0)) = cmd_addr(31 downto 12)) then
                              tag_wren_a       <= '1';
                              tag_data_a       <= '0' & tag_q_b2(19 downto 0);
                              cmd_modified_tag <= '1';
                           end if;

                        when 5x"14" => -- icache fill
                           if (cmd_addr(31 downto 20) < x"03F") then
                              if (fifo_block = '0') then
                                 state                         <= FILL;
                                 cmd_fill_active               <= '1';
                                 cmd_modified_tag              <= '1';
                                 fill_addrTag_sav(13 downto 5) <= cmd_index;
                                 ram_reqAddr                   <= cmd_addr(31 downto 5) & "00000";
                                 ram_request                   <= '1';
                              end if;
                           else
                              -- memorymux WAITBUS targets do not supply 4x64b RDRAM burst beats; do not validate stale slot data
                              state <= COMMANDDONE;
                           end if;

                        when 5x"18" => -- icache hit write back
                           if (tag_q_b2(20) = '1' and unsigned(tag_q_b2(19 downto 0)) = cmd_addr(31 downto 12)) then
                              wb_beat <= "00";
                              state   <= WB_READ0;
                           else
                              state <= COMMANDDONE;
                           end if;

                        when others =>
                           state <= COMMANDDONE;
                     end case;
                  end if;

               when WB_READ0 =>
                  if (ce_93 = '1' and fifo_block = '0' and writeback_ena = '0') then
                     state <= WB_READ1;
                  end if;

               when WB_READ1 =>
                  if (ce_93 = '1') then
                     wb_word0 <= cache_q_b;
                     state    <= WB_WRITE;
                  end if;

               when WB_WRITE =>
                  if (ce_93 = '1') then
                     writeback_ena  <= '1';
                     writeback_addr <= cmd_addr(31 downto 5) & wb_beat & "000";
                     writeback_data <= wb_word0 & cache_q_b;
                     if (wb_beat /= "11") then
                        wb_beat <= wb_beat + 1;
                        state   <= WB_READ0;
                     else
                        state <= WB_DONE;
                     end if;
                  end if;

               when WB_DONE =>
                  if (ce_93 = '1' and fifo_block = '0' and writeback_ena = '0') then
                     state            <= IDLE;
                     CachecommandDone <= '1';
                  end if;

               when COMMANDDONE =>
                  if (ce_93 = '1') then
                     state            <= IDLE;
                     cmd_modified_tag <= '0';
                     CachecommandDone <= '1';
                     if (cmd_modified_tag = '1' and cmd_index = fill_addrTag(13 downto 5)) then
                        if (tag_data_a(20) = '0') then
                           CachecommandRefill <= '1';
                        elsif (cmd_op = 5x"14" and unsigned(tag_data_a(19 downto 0)) = fill_addrData(31 downto 12)) then
                           CachecommandReload <= '1';
                        end if;
                     end if;
                  end if;
                  
            end case;  
            
         end if;

      end if;
   end process;

   
end architecture;




























