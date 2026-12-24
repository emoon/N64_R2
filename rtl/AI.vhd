library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all; 
use STD.textio.all;

entity AI is
   port 
   (
      clk1x            : in  std_logic;
      clkvid           : in  std_logic;
      ce               : in  std_logic;
      reset            : in  std_logic;
      
      DISABLE_AI       : in  std_logic;
      DISABLE_AI_IRQ   : in  std_logic;
      
      irq_out          : out std_logic := '0';
      
      sound_out_left   : out std_logic_vector(15 downto 0) := (others => '0');
      sound_out_right  : out std_logic_vector(15 downto 0) := (others => '0');
      
      bus_addr         : in  unsigned(19 downto 0); 
      bus_dataWrite    : in  std_logic_vector(31 downto 0);
      bus_read         : in  std_logic;
      bus_write        : in  std_logic;
      bus_dataRead     : out std_logic_vector(31 downto 0) := (others => '0');
      bus_done         : out std_logic := '0';
      
      rdram_request    : out std_logic := '0';
      rdram_rnw        : out std_logic := '0'; 
      rdram_address    : out unsigned(27 downto 0):= (others => '0');
      rdram_burstcount : out unsigned(9 downto 0):= (others => '0');
      rdram_writeMask  : out std_logic_vector(7 downto 0) := (others => '0'); 
      rdram_dataWrite  : out std_logic_vector(63 downto 0) := (others => '0');
      rdram_done       : in  std_logic;
      rdram_dataRead   : in  std_logic_vector(63 downto 0);
      
      SS_reset         : in  std_logic;
      SS_DataWrite     : in  std_logic_vector(63 downto 0);
      SS_Adr           : in  unsigned(1 downto 0);
      SS_wren          : in  std_logic;
      SS_rden          : in  std_logic;
      SS_DataRead      : out std_logic_vector(63 downto 0);
      SS_idle          : out std_logic
   );
end entity;

architecture arch of AI is

   signal bus_read_latch      : std_logic := '0';
   signal bus_write_latch     : std_logic := '0';

   signal AI_DRAM_ADDR        : unsigned(23 downto 0) := (others => '0'); -- 0x04500000 (W): [23:0] starting RDRAM address (8B-aligned)
   signal AI_LEN              : unsigned(17 downto 0) := (others => '0'); -- 0x04500004 (RW) : [14:0] transfer length(v1.0) - Bottom 3 bits are ignored [17:0] transfer length(v2.0) - Bottom 3 bits are ignored
   signal AI_CONTROL_DMAON    : std_logic := '0';                         -- 0x04500008 (W): [0] DMA enable - if LSB == 1, DMA is enabled
   signal AI_DACRATE          : unsigned(13 downto 0) := (others => '0'); -- 0x04500010 (W): [13:0] dac rate      -vid_clock / (dperiod + 1) is the DAC sample rate      -(dperiod + 1) >= 64 * (aclockhp + 1) required to shift 32-bit stereo sample
   signal AI_BITRATE          : unsigned(3 downto 0)  := (others => '0'); -- 0x04500014 (W): [3:0] bit rate (abus clock half period register - aclockhp)   -vid_clock / (2 * (aclockhp + 1)) is the DAC clock rate
   
   signal AI_DRAM_ADDR_next   : unsigned(23 downto 0) := (others => '0');
   signal AI_LEN_next         : unsigned(17 downto 0) := (others => '0');
   
   signal carry               : std_logic := '0';
   signal fillcount           : integer range 0 to 2 := 0;

   type tState is
   (
      IDLE,
      NEXTDMA,
      FETCHNEXT
   );
   signal state               : tState := IDLE;
         
   signal dataNext            : std_logic_vector(63 downto 0) := (others => '0');
   signal dma_pending         : std_logic := '0';
   signal data_launch         : std_logic := '0';

   -- clock domain crossing (clk1x <-> clkvid)
   signal reset_stretch       : std_logic_vector(11 downto 0) := (others => '0');
   signal reset_clkvid        : std_logic_vector(2 downto 0) := (others => '0');

   signal data_req_clk1x      : std_logic := '0';
   signal data_req_sync       : std_logic_vector(2 downto 0) := (others => '0');
   signal data_ack_clkvid     : std_logic := '0';
   signal data_ack_sync       : std_logic_vector(2 downto 0) := (others => '0');

   signal cfg_dirty           : std_logic := '0';
   signal cfg_launch          : std_logic := '0';
   signal cfg_dacrate_hold    : unsigned(13 downto 0) := (others => '1');
   signal cfg_bitrate_hold    : unsigned(3 downto 0)  := (others => '0');
   signal cfg_req_clk1x       : std_logic := '0';
   signal cfg_req_sync        : std_logic_vector(2 downto 0) := (others => '0');
   signal cfg_ack_clkvid      : std_logic := '0';
   signal cfg_ack_sync        : std_logic_vector(2 downto 0) := (others => '0');

   -- live AI_STATUS counter/clock snapshot CDC (clkvid -> clk1x)
   signal stat_launch_vid     : std_logic := '0';
   signal stat_snap_hold      : std_logic_vector(19 downto 0) := (others => '0');
   signal stat_req_clkvid     : std_logic := '0';
   signal stat_req_sync       : std_logic_vector(2 downto 0) := (others => '0');
   signal stat_ack_clk1x      : std_logic := '0';
   signal stat_ack_sync       : std_logic_vector(2 downto 0) := (others => '0');
   signal stat_snap_clk1x     : std_logic_vector(19 downto 0) := (others => '0');

   -- clkvid signals
   signal dacrate_clkvid      : unsigned(13 downto 0) := (others => '1');
   signal bitrate_clkvid      : unsigned(3 downto 0)  := (others => '0');
   signal waittime            : unsigned(14 downto 0) := (others => '0');
   signal bc_cnt              : unsigned(3 downto 0)  := (others => '0');
   signal bc_clk              : std_logic := '0';
   signal soundFifoTimeout    : integer range 0 to 2047 := 0;
   signal sample_buf0         : std_logic_vector(31 downto 0) := (others => '0');
   signal sample_buf1         : std_logic_vector(31 downto 0) := (others => '0');
   signal sample_buf2         : std_logic_vector(31 downto 0) := (others => '0');
   signal sample_buf3         : std_logic_vector(31 downto 0) := (others => '0');
   signal sample_count        : integer range 0 to 4 := 0;

   attribute altera_attribute : string;
   attribute altera_attribute of reset_clkvid  : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of data_req_sync : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of data_ack_sync : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of cfg_req_sync  : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of cfg_ack_sync  : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of stat_req_sync : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of stat_ack_sync : signal is "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS";
   attribute altera_attribute of arch : architecture is
      "-name SDC_STATEMENT ""set_data_delay -from [get_registers -nowarn {*cfg_dacrate_hold[*]}] -to [get_registers -nowarn {*dacrate_clkvid[*]}] -get_value_from_clock_period dst_clock_period -value_multiplier 0.8"";" &
      "-name SDC_STATEMENT ""set_data_delay -from [get_registers -nowarn {*cfg_bitrate_hold[*]}] -to [get_registers -nowarn {*bitrate_clkvid[*]}] -get_value_from_clock_period dst_clock_period -value_multiplier 0.8"";" &
      "-name SDC_STATEMENT ""set_data_delay -from [get_registers -nowarn {*dataNext[*]}] -to [get_registers -nowarn {*sample_buf0[*] *sample_buf1[*] *sample_buf2[*] *sample_buf3[*]}] -get_value_from_clock_period dst_clock_period -value_multiplier 0.8"";" &
      "-name SDC_STATEMENT ""set_data_delay -from [get_registers -nowarn {*stat_snap_hold[*]}] -to [get_registers -nowarn {*stat_snap_clk1x[*]}] -get_value_from_clock_period dst_clock_period -value_multiplier 0.8""";
   
   -- savestates
   type t_ssarray is array(0 to 3) of std_logic_vector(63 downto 0);
   signal ss_in  : t_ssarray := (others => (others => '0'));  
   signal ss_out : t_ssarray := (others => (others => '0'));     

begin 

   rdram_rnw        <= '1';
   rdram_address    <= x"0" & AI_DRAM_ADDR(23 downto 3) & "000";
   rdram_burstcount <= 10x"001";
   rdram_writeMask  <= (others => '0');
   rdram_dataWrite  <= (others => '0');
   
   process (clk1x)
   begin
      if rising_edge(clk1x) then
      
         rdram_request <= '0';
         
         data_ack_sync <= data_ack_sync(1 downto 0) & data_ack_clkvid;
         cfg_ack_sync  <= cfg_ack_sync(1 downto 0) & cfg_ack_clkvid;
         stat_req_sync <= stat_req_sync(1 downto 0) & stat_req_clkvid;
         if (reset_stretch /= x"000") then
            reset_stretch <= '0' & reset_stretch(11 downto 1);
         end if;
      
         if (reset = '1') then
            
            bus_read_latch       <= '0';
            bus_write_latch      <= '0';
            bus_done             <= '0';
            irq_out              <= '0';

            AI_DRAM_ADDR         <= unsigned(ss_in(0)(23 downto  3)) & "000"; -- (others => '0');
            AI_LEN               <= unsigned(ss_in(0)(41 downto 27)) & "000"; -- (others => '0');
            AI_CONTROL_DMAON     <= ss_in(1)(42);                     -- '0';
            AI_DACRATE           <= unsigned(ss_in(0)(55 downto 42)); -- (others => '1');
            AI_BITRATE           <= unsigned(ss_in(0)(59 downto 56)); -- (others => '0');
               
            AI_DRAM_ADDR_next    <= unsigned(ss_in(1)(23 downto 0)); -- (others => '0');
            AI_LEN_next          <= unsigned(ss_in(1)(41 downto 27)) & "000"; -- (others => '0');
                 
            carry                <= ss_in(1)(43); --'0';
            fillcount            <= to_integer(unsigned(ss_in(1)(45 downto 44))); -- 0 
            state                <= IDLE;
            
            dma_pending          <= '0';
            data_launch          <= '0';
            reset_stretch        <= (others => '1');
            data_req_clk1x       <= '0';
            cfg_req_clk1x        <= '0';
            cfg_launch           <= '0';
            cfg_dirty            <= '1';
            stat_ack_clk1x       <= '0';
            stat_snap_clk1x      <= (others => '0');
            
         elsif (ce = '1') then
         
            bus_done     <= '0';
            bus_dataRead <= (others => '0');

            if (reset_stretch = x"000" and stat_req_sync(2) /= stat_ack_clk1x) then
               stat_snap_clk1x <= stat_snap_hold;
               stat_ack_clk1x  <= stat_req_sync(2);
            end if;
            
            if (bus_read = '1') then
               bus_read_latch <= '1';
            end if;            
            if (bus_write = '1') then
               bus_write_latch <= '1';
            end if;
            
            -- Toggle req 1 clk1x cycle after payload registers latch for extra CDC setup margin
            if (cfg_launch = '1') then
               cfg_req_clk1x <= not cfg_req_clk1x;
               cfg_launch    <= '0';
            elsif (cfg_dirty = '1' and reset_stretch = x"000" and cfg_req_clk1x = cfg_ack_sync(2)) then
               cfg_dacrate_hold <= AI_DACRATE;
               cfg_bitrate_hold <= AI_BITRATE;
               cfg_launch       <= '1';
               cfg_dirty        <= '0';
            end if;

            if (data_launch = '1') then
               data_req_clk1x <= not data_req_clk1x;
               data_launch    <= '0';
            end if;

            case (state) is
            
               when IDLE => 
                  if (bus_read_latch = '1') then
                     bus_done       <= '1';
                     bus_read_latch <= '0';
                     case (bus_addr(19 downto 2) & "00") is   
                        when x"0000C" => -- AI_STATUS [0] ai_full(addr & len buffer full) [30] ai_busy Note that a 1 to0 transition in ai_full will set interrupt (W) : clear audio interrupt
                           if (fillcount > 1) then bus_dataRead(31) <= '1'; end if;
                           if (fillcount > 0) then bus_dataRead(30) <= '1'; end if;
                           bus_dataRead(25)           <= AI_CONTROL_DMAON;
                           bus_dataRead(24)           <= '1';
                           bus_dataRead(23 downto 20) <= stat_snap_clk1x(19 downto 16);
                           bus_dataRead(19)           <= stat_snap_clk1x(15);
                           bus_dataRead(16)           <= stat_snap_clk1x(14);
                           bus_dataRead(14 downto 1)  <= stat_snap_clk1x(13 downto 0);
                           if (fillcount > 1) then bus_dataRead(0) <= '1'; end if;
                        when others   => bus_dataRead(17 downto 0) <= std_logic_vector(AI_LEN);                  
                     end case;
                     
                  elsif (bus_write_latch = '1') then
                  
                     bus_done        <= '1';
                     bus_write_latch <= '0';
                     case (bus_addr(19 downto 2) & "00") is
                        when x"00000" => 
                           if (fillcount = 0) then
                              AI_DRAM_ADDR <= unsigned(bus_dataWrite(23 downto 3)) & "000";
                           elsif (fillcount = 1) then
                              AI_DRAM_ADDR_next <= unsigned(bus_dataWrite(23 downto 3)) & "000";
                           end if;
                        
                        when x"00004" => 
                           if (fillcount = 0) then
                              AI_LEN    <= unsigned(bus_dataWrite(17 downto 3)) & "000";
                              fillcount <= 1;
                              irq_out   <= not DISABLE_AI_IRQ;
                           elsif (fillcount = 1) then
                              AI_LEN_next <= unsigned(bus_dataWrite(17 downto 3)) & "000";
                              fillcount   <= 2;
                           end if;
                        
                        when x"00008" => AI_CONTROL_DMAON <= bus_dataWrite(0);
                        when x"0000C" => irq_out <= '0';
                        when x"00010" =>
                           AI_DACRATE <= unsigned(bus_dataWrite(13 downto 0));
                           cfg_dirty  <= '1';
                        when x"00014" =>
                           AI_BITRATE <= unsigned(bus_dataWrite(3 downto 0));
                           cfg_dirty  <= '1';
                        
                        when others   => null;                  
                     end case;
                     
                  elsif (dma_pending = '1') then
                     -- Retire the 8-byte burst once clkvid accepts it into the 2-burst sample buffer
                     if (data_launch = '0' and data_ack_sync(2) = data_req_clk1x) then
                        dma_pending <= '0';

                        AI_DRAM_ADDR(12 downto 0) <= AI_DRAM_ADDR(12 downto 0) + 8;
                        carry <= '0';
                        if (AI_DRAM_ADDR(12 downto 3) = 10x"3FF") then
                           carry <= '1';
                        end if;

                        AI_LEN <= AI_LEN - 8;
                        if (AI_LEN = 8) then
                           state <= NEXTDMA;
                        end if;
                     end if;

                  elsif (fillcount > 0 and DISABLE_AI = '0' and reset_stretch = x"000") then
                  
                     if (AI_LEN > 0 and AI_CONTROL_DMAON = '1') then
                        if (data_ack_sync(2) = data_req_clk1x and cfg_dirty = '0' and cfg_launch = '0' and cfg_req_clk1x = cfg_ack_sync(2)) then
                           state         <= FETCHNEXT;
                           rdram_request <= '1';
                           if (carry = '1') then
                              carry        <= '0';
                              AI_DRAM_ADDR <= AI_DRAM_ADDR + 16#2000#;
                           end if;
                        end if;
                     elsif (AI_LEN = 0) then
                        state <= NEXTDMA;
                     end if;
                     
                  end if;
                  
               when NEXTDMA =>
                  state <= IDLE;
                  if (fillcount > 1) then
                     AI_DRAM_ADDR <= AI_DRAM_ADDR_next;
                     AI_LEN       <= AI_LEN_next;
                     irq_out      <= not DISABLE_AI_IRQ;
                  end if;
                  fillcount <= fillcount - 1;
                  
               when FETCHNEXT =>
                  if (rdram_done = '1') then
                     dataNext    <= rdram_dataRead;
                     data_launch <= '1';
                     dma_pending <= '1';
                     state       <= IDLE;
                  end if;
                  
            end case;

         end if;
      end if;
   end process;


   process (clkvid)
      variable soundSignedL       : signed(15 downto 0);
      variable soundSignedR       : signed(15 downto 0);
      variable eff_dacrate        : unsigned(13 downto 0);
      variable dacrate_period     : unsigned(14 downto 0);
      variable dac_half_period    : unsigned(13 downto 0);
      variable v_waittime         : unsigned(14 downto 0);
      variable v_dac_cnt          : unsigned(13 downto 0);
      variable v_wc               : std_logic;
      variable bitrate_min_period : unsigned(14 downto 0);
      variable bitrate_ok         : boolean;
      variable v_buf0             : std_logic_vector(31 downto 0);
      variable v_buf1             : std_logic_vector(31 downto 0);
      variable v_buf2             : std_logic_vector(31 downto 0);
      variable v_buf3             : std_logic_vector(31 downto 0);
      variable v_cnt              : integer range 0 to 4;
   begin
      if rising_edge(clkvid) then

         reset_clkvid  <= reset_clkvid(1 downto 0) & reset_stretch(0);
         data_req_sync <= data_req_sync(1 downto 0) & data_req_clk1x;
         cfg_req_sync  <= cfg_req_sync(1 downto 0) & cfg_req_clk1x;
         stat_ack_sync <= stat_ack_sync(1 downto 0) & stat_ack_clk1x;

         if (reset_clkvid(2) = '1') then
            dacrate_clkvid   <= (others => '1');
            bitrate_clkvid   <= (others => '0');
            waittime         <= (others => '0');
            bc_cnt           <= (others => '0');
            bc_clk           <= '0';
            soundFifoTimeout <= 0;
            sample_buf0      <= (others => '0');
            sample_buf1      <= (others => '0');
            sample_buf2      <= (others => '0');
            sample_buf3      <= (others => '0');
            sample_count     <= 0;
            data_ack_clkvid  <= '0';
            cfg_ack_clkvid   <= '0';
            stat_launch_vid  <= '0';
            stat_req_clkvid  <= '0';
            stat_snap_hold   <= (others => '0');
            sound_out_left   <= (others => '0');
            sound_out_right  <= (others => '0');
         else
            v_buf0 := sample_buf0;
            v_buf1 := sample_buf1;
            v_buf2 := sample_buf2;
            v_buf3 := sample_buf3;
            v_cnt  := sample_count;

            -- Receive synchronized AI_DACRATE / AI_BITRATE updates
            if (cfg_req_sync(2) /= cfg_ack_clkvid) then
               dacrate_clkvid <= cfg_dacrate_hold;
               bitrate_clkvid <= cfg_bitrate_hold;
               cfg_ack_clkvid <= cfg_req_sync(2);
            end if;

            -- Effective DAC rate (hardware minimum 0x84) and BITRATE serial constraint
            if (dacrate_clkvid < 16#84#) then
               eff_dacrate := 14x"0084";
            else
               eff_dacrate := dacrate_clkvid;
            end if;
            dacrate_period     := resize(eff_dacrate, 15) + 1;
            dac_half_period    := dacrate_period(14 downto 1);
            bitrate_min_period := shift_left(resize(bitrate_clkvid, 15) + 1, 6);
            bitrate_ok         := (dacrate_period >= bitrate_min_period);

            -- 4-bit bitrate down-counter and serial bit-clock readback
            if (bitrate_clkvid = 0) then
               bc_cnt <= (others => '0');
            elsif (bc_cnt > bitrate_clkvid) then
               bc_cnt <= bitrate_clkvid;
            elsif (bc_cnt > 0) then
               bc_cnt <= bc_cnt - 1;
            else
               bc_cnt <= bitrate_clkvid;
               bc_clk <= not bc_clk;
            end if;

            -- timing for readout (reloads dacrate_period per upstream commit bfda567 for PD/JFG/Conker)
            if (waittime > dacrate_period) then
               v_waittime := dacrate_period;
            elsif (waittime > 0) then
               v_waittime := waittime - 1;
            else
               v_waittime := dacrate_period;
            end if;
            waittime <= v_waittime;

            if (v_waittime > resize(dac_half_period, 15)) then
               v_wc      := '0';
               v_dac_cnt := resize(v_waittime - resize(dac_half_period, 15) - 1, 14);
            else
               v_wc      := '1';
               v_dac_cnt := resize(v_waittime, 14);
            end if;

            if (stat_launch_vid = '1') then
               stat_req_clkvid <= not stat_req_clkvid;
               stat_launch_vid <= '0';
            elsif (stat_req_clkvid = stat_ack_sync(2)) then
               stat_snap_hold  <= std_logic_vector(bc_cnt) & v_wc & bc_clk & std_logic_vector(v_dac_cnt);
               stat_launch_vid <= '1';
            end if;

            if (waittime = 0) then

               if (bitrate_ok and v_cnt > 0) then

                  soundFifoTimeout <= 0;

                  soundSignedL := signed(v_buf0( 7 downto  0)) & signed(v_buf0(15 downto  8));
                  soundSignedR := signed(v_buf0(23 downto 16)) & signed(v_buf0(31 downto 24));

                  if (soundSignedL = -32768) then soundSignedL := to_signed(32767, 16); else soundSignedL := -soundSignedL; end if;
                  if (soundSignedR = -32768) then soundSignedR := to_signed(32767, 16); else soundSignedR := -soundSignedR; end if;

                  sound_out_left  <= std_logic_vector(soundSignedL);
                  sound_out_right <= std_logic_vector(soundSignedR);

                  v_buf0 := v_buf1;
                  v_buf1 := v_buf2;
                  v_buf2 := v_buf3;
                  v_cnt  := v_cnt - 1;

               elsif (soundFifoTimeout < 2047) then
                  soundFifoTimeout <= soundFifoTimeout + 1;
               else

                  if (signed(sound_out_left) <= -16) then
                     sound_out_left <= std_logic_vector(signed(sound_out_left) + 16);
                  elsif (signed(sound_out_left) >= 16) then
                     sound_out_left <= std_logic_vector(signed(sound_out_left) - 16);
                  else
                     sound_out_left  <= (others => '0');
                  end if;

                  if (signed(sound_out_right) <= -16) then
                     sound_out_right <= std_logic_vector(signed(sound_out_right) + 16);
                  elsif (signed(sound_out_right) >= 16) then
                     sound_out_right <= std_logic_vector(signed(sound_out_right) - 16);
                  else
                     sound_out_right  <= (others => '0');
                  end if;

               end if;
            end if;

            -- Accept incoming 8-byte (2 stereo sample) burst into the 2-burst sample buffer
            if (v_cnt <= 2 and data_req_sync(2) /= data_ack_clkvid) then
               case v_cnt is
                  when 0 =>
                     v_buf0 := dataNext(31 downto 0);
                     v_buf1 := dataNext(63 downto 32);
                  when 1 =>
                     v_buf1 := dataNext(31 downto 0);
                     v_buf2 := dataNext(63 downto 32);
                  when others =>
                     v_buf2 := dataNext(31 downto 0);
                     v_buf3 := dataNext(63 downto 32);
               end case;
               v_cnt           := v_cnt + 2;
               data_ack_clkvid <= data_req_sync(2);
            end if;

            sample_buf0  <= v_buf0;
            sample_buf1  <= v_buf1;
            sample_buf2  <= v_buf2;
            sample_buf3  <= v_buf3;
            sample_count <= v_cnt;
         end if;

      end if;
   end process;
   
--##############################################################
--############################### savestates
--##############################################################

   SS_idle <= '1';

   process (clk1x)
   begin
      if (rising_edge(clk1x)) then
      
         if (SS_reset = '1') then
         
            for i in 0 to 2 loop
               ss_in(i) <= (others => '0');
            end loop;
            
            ss_in(0) <= x"00FFFC0000000000";
            
         elsif (SS_wren = '1') then
            ss_in(to_integer(SS_Adr)) <= SS_DataWrite;
         end if;
         
         if (SS_rden = '1') then
            SS_DataRead <= ss_out(to_integer(SS_Adr));
         end if;
      
      end if;
   end process;
   
--##############################################################
--############################### export
--##############################################################
   
   -- synthesis translate_off
   goutput : if 1 = 1 generate
      signal out_count        : unsigned(31 downto 0) := (others => '0');
   begin
   
      process
         file outfile          : text;
         variable f_status     : FILE_OPEN_STATUS;
         variable line_out     : line;
         variable stringbuffer : string(1 to 31);
      begin
   
         file_open(f_status, outfile, "R:\\AI_n64_sim.txt", write_mode);
         file_close(outfile);
         file_open(f_status, outfile, "R:\\AI_n64_sim.txt", append_mode);
         
         while (true) loop
         
            if (reset = '1') then
               file_close(outfile);
               file_open(f_status, outfile, "R:\\AI_n64_sim.txt", write_mode);
               file_close(outfile);
               file_open(f_status, outfile, "R:\\AI_n64_sim.txt", append_mode);
               out_count <= (others => '0');
            end if;
            
            wait until rising_edge(clkvid);

            if (waittime = 0) then
               wait until rising_edge(clkvid);
               wait until rising_edge(clkvid);
               
               write(line_out, to_hstring(sound_out_left & sound_out_right));
               writeline(outfile, line_out);
               out_count <= out_count + 1;
            end if;
            
         end loop;
         
      end process;
   
   end generate goutput;

   -- synthesis translate_on  

end architecture;





