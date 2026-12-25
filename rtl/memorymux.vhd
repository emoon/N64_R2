library IEEE;
use IEEE.std_logic_1164.all;  
use IEEE.numeric_std.all; 

library mem;
use work.pFunctions.all;

entity memorymux is
   port 
   (
      clk1x                : in  std_logic;
      ce                   : in  std_logic;
      reset                : in  std_logic;
      
      FASTBUS              : in  std_logic;
      FASTRAM              : in  std_logic;
      RAMSIZE8             : in  std_logic := '1';
      
      error                : out std_logic;
     
      mem_request          : in  std_logic;
      mem_rnw              : in  std_logic; 
      mem_address          : in  unsigned(31 downto 0); 
      mem_req64            : in  std_logic; 
      mem_size             : in  unsigned(2 downto 0) := (others => '0');
      mem_writeMask        : in  std_logic_vector(7 downto 0); 
      mem_dataWrite        : in  std_logic_vector(63 downto 0); 
      mem_dataRead         : out std_logic_vector(63 downto 0); 
      mem_done             : out std_logic;
      
      rdram_request        : out std_logic := '0';
      rdram_rnw            : out std_logic := '0'; 
      rdram_address        : out unsigned(27 downto 0):= (others => '0');
      rdram_burstcount     : out unsigned(9 downto 0):= (others => '0');
      rdram_writeMask      : out std_logic_vector(7 downto 0) := (others => '0'); 
      rdram_dataWrite      : out std_logic_vector(63 downto 0) := (others => '0');
      rdram_done           : in  std_logic;
      rdram_dataRead       : in  std_logic_vector(63 downto 0);

      sdram9_request       : out std_logic := '0';
      sdram9_rnw           : out std_logic := '0';
      sdram9_address       : out unsigned(26 downto 0) := (others => '0');
      sdram9_burstcount    : out unsigned(7 downto 0) := (others => '0');
      sdram9_writeMask     : out std_logic_vector(3 downto 0) := (others => '0');
      sdram9_dataWrite     : out std_logic_vector(31 downto 0) := (others => '0');
      sdram9_rmw           : out std_logic := '0';
      sdram9_rmw_retry     : in  std_logic := '0';
      sdram9_done          : in  std_logic := '1';
      sdram9_dataRead      : in  std_logic_vector(31 downto 0) := (others => '0');
      
      bus_RDR_addr         : out unsigned(19 downto 0) := (others => '0'); 
      bus_RDR_dataWrite    : out std_logic_vector(31 downto 0);
      bus_RDR_read         : out std_logic;
      bus_RDR_write        : out std_logic;
      bus_RDR_dataRead     : in  std_logic_vector(31 downto 0);
      bus_RDR_done         : in  std_logic;         
      
      bus_RSP_addr         : out unsigned(19 downto 0) := (others => '0'); 
      bus_RSP_dataWrite    : out std_logic_vector(31 downto 0);
      bus_RSP_read         : out std_logic;
      bus_RSP_write        : out std_logic;
      bus_RSP_dataRead     : in  std_logic_vector(31 downto 0);
      bus_RSP_done         : in  std_logic;           
      
      bus_RDP_addr         : out unsigned(19 downto 0) := (others => '0'); 
      bus_RDP_dps          : out std_logic := '0';
      bus_RDP_dataWrite    : out std_logic_vector(31 downto 0);
      bus_RDP_read         : out std_logic;
      bus_RDP_write        : out std_logic;
      bus_RDP_dataRead     : in  std_logic_vector(31 downto 0);
      bus_RDP_done         : in  std_logic;      
      
      clearRepeat          : out std_logic := '0';
      bus_MI_addr          : out unsigned(19 downto 0) := (others => '0'); 
      bus_MI_dataWrite     : out std_logic_vector(31 downto 0);
      bus_MI_read          : out std_logic;
      bus_MI_write         : out std_logic;
      bus_MI_dataRead      : in  std_logic_vector(31 downto 0);
      bus_MI_done          : in  std_logic;    
      repeatCount          : in  unsigned(6 downto 0);
      repeatOn             : in  std_logic;
      ebusMode             : in  std_logic := '0';
      
      bus_VI_addr          : out unsigned(19 downto 0) := (others => '0'); 
      bus_VI_dataWrite     : out std_logic_vector(31 downto 0);
      bus_VI_read          : out std_logic;
      bus_VI_write         : out std_logic;
      bus_VI_dataRead      : in  std_logic_vector(31 downto 0);
      bus_VI_done          : in  std_logic;
      
      bus_AI_addr          : out unsigned(19 downto 0) := (others => '0'); 
      bus_AI_dataWrite     : out std_logic_vector(31 downto 0);
      bus_AI_read          : out std_logic;
      bus_AI_write         : out std_logic;
      bus_AI_dataRead      : in  std_logic_vector(31 downto 0);
      bus_AI_done          : in  std_logic;      
      
      bus_PIreg_addr       : out unsigned(19 downto 0) := (others => '0'); 
      bus_PIreg_dataWrite  : out std_logic_vector(31 downto 0);
      bus_PIreg_read       : out std_logic;
      bus_PIreg_write      : out std_logic;
      bus_PIreg_dataRead   : in  std_logic_vector(31 downto 0);
      bus_PIreg_done       : in  std_logic;
      
      bus_RI_addr          : out unsigned(19 downto 0) := (others => '0'); 
      bus_RI_dataWrite     : out std_logic_vector(31 downto 0);
      bus_RI_read          : out std_logic;
      bus_RI_write         : out std_logic;
      bus_RI_dataRead      : in  std_logic_vector(31 downto 0);
      bus_RI_done          : in  std_logic;      
      
      bus_SI_addr          : out unsigned(19 downto 0) := (others => '0'); 
      bus_SI_dataWrite     : out std_logic_vector(31 downto 0);
      bus_SI_read          : out std_logic;
      bus_SI_write         : out std_logic;
      bus_SI_dataRead      : in  std_logic_vector(31 downto 0);
      bus_SI_done          : in  std_logic;
      
      bus_PIcart_addr      : out unsigned(31 downto 0) := (others => '0'); 
      bus_PIcart_dataWrite : out std_logic_vector(31 downto 0);
      bus_PIcart_read      : out std_logic;
      bus_PIcart_write     : out std_logic;
      bus_PIcart_dataRead  : in  std_logic_vector(31 downto 0);
      bus_PIcart_done      : in  std_logic;
      
      bus_PIF_addr         : out unsigned(10 downto 0) := (others => '0'); 
      bus_PIF_dataWrite    : out std_logic_vector(31 downto 0);
      bus_PIF_read         : out std_logic;
      bus_PIF_write        : out std_logic;
      bus_PIF_dataRead     : in  std_logic_vector(31 downto 0);
      bus_PIF_done         : in  std_logic
   );
end entity;

architecture arch of memorymux is
  
   type tState is
   (
      IDLE,
      WAITSLOW,
      WAITBUS,
      WAITRAM,
      REPEATWRITE
   );
   signal state                  : tState := IDLE;
   
   type tRam9State is
   (
      RAM9_IDLE,
      RAM9_RMW_READ,
      RAM9_WRITE
   );
   signal ram9_state             : tRam9State := RAM9_IDLE;
   signal rdram_done_seen        : std_logic := '0';

   signal dataFromBusses : std_logic_vector(31 downto 0);
   signal bus_done       : std_logic;
   
   signal last_addr      : unsigned(31 downto 0) := (others => '0');
   signal last_req64     : std_logic := '0';
   signal last_rnw       : std_logic := '0';
   signal last_ebus      : std_logic := '0';
   signal bus_read_hi    : std_logic := '0';
   signal bus_read_hi_req: std_logic := '0';
   
   signal bus_slow       : integer range 0 to 4095;
   
   signal repeat_first   : std_logic := '0';
   signal repeat_count   : integer range -8 to 128 := 0;
   signal repeat_skip    : integer range 0 to 7 := 0;

   function ram9_in_bounds(addr : unsigned(27 downto 0); ram8 : std_logic) return boolean is
   begin
      if (ram8 = '1') then
         return addr(27 downto 23) = 0;
      else
         return addr(27 downto 22) = 0;
      end if;
   end function;

   function sub8_to_be(sub8 : unsigned(1 downto 0)) return std_logic_vector is
   begin
      case (sub8) is
         when "00"   => return "0001";
         when "01"   => return "0010";
         when "10"   => return "0100";
         when others => return "1000";
      end case;
   end function;

   function extract_ram9_byte(word : std_logic_vector(31 downto 0); sub8 : unsigned(1 downto 0)) return std_logic_vector is
   begin
      case (sub8) is
         when "00"   => return word( 7 downto  0);
         when "01"   => return word(15 downto  8);
         when "10"   => return word(23 downto 16);
         when others => return word(31 downto 24);
      end case;
   end function;

   -- Each 16-bit pair p stores even byte (2*p) at bit 2*p+1 and odd byte (2*p+1) at bit 2*p.
   -- Normal mode drives both bytes of pair p from the odd byte's bit 0 (0 for even-only writes).
   -- EBUS mode maps each 32-bit word's low nibble (byte 3/7 bits 3:0) across its four bytes.
   function merge_ram9_byte(
      old_b9 : std_logic_vector(7 downto 0);
      data64 : std_logic_vector(63 downto 0);
      wmask  : std_logic_vector(7 downto 0);
      ebus   : std_logic
   ) return std_logic_vector is
      variable res      : std_logic_vector(7 downto 0);
      variable pair_bit : std_logic;
      variable ebus_nib : std_logic_vector(3 downto 0);
   begin
      res := old_b9;
      if (ebus = '1') then
         for w in 0 to 1 loop
            if (wmask(4 * w + 3) = '1') then
               ebus_nib := data64(32 * w + 27 downto 32 * w + 24);
            else
               ebus_nib := (others => '0');
            end if;
            if (wmask(4 * w + 0) = '1') then res(4 * w + 1) := ebus_nib(3); end if;
            if (wmask(4 * w + 1) = '1') then res(4 * w + 0) := ebus_nib(2); end if;
            if (wmask(4 * w + 2) = '1') then res(4 * w + 3) := ebus_nib(1); end if;
            if (wmask(4 * w + 3) = '1') then res(4 * w + 2) := ebus_nib(0); end if;
         end loop;
      else
         for p in 0 to 3 loop
            pair_bit := data64(16 * p + 8) and wmask(2 * p + 1);
            if (wmask(2 * p)     = '1') then res(2 * p + 1) := pair_bit; end if;
            if (wmask(2 * p + 1) = '1') then res(2 * p)     := pair_bit; end if;
         end loop;
      end if;
      return res;
   end function;

   function ebus_word64_from_b9(b9 : std_logic_vector(7 downto 0)) return std_logic_vector is
      variable nib0 : std_logic_vector(3 downto 0);
      variable nib1 : std_logic_vector(3 downto 0);
   begin
      nib0 := b9(1) & b9(0) & b9(3) & b9(2);
      nib1 := b9(5) & b9(4) & b9(7) & b9(6);
      return ("0000" & nib1) & x"000000" & ("0000" & nib0) & x"000000";
   end function;

begin 

   sdram9_burstcount <= 8x"01";

   process (mem_address, mem_request, mem_rnw, mem_dataWrite, mem_req64, bus_read_hi, bus_read_hi_req, last_addr)
      variable data_rotated : std_logic_vector(31 downto 0);
      variable req_active   : std_logic;
      variable req_addr     : unsigned(31 downto 0);
      variable req_rnw      : std_logic;
   begin
   
      if (bus_read_hi = '1') then
         req_active := bus_read_hi_req;
         req_addr   := last_addr(31 downto 3) & "100";
         req_rnw    := '1';
      else
         req_active := mem_request;
         req_addr   := mem_address;
         req_rnw    := mem_rnw;
      end if;

      if (mem_req64 = '1') then
         data_rotated := byteswap32(mem_dataWrite(63 downto 32));
      else
         data_rotated := byteswap32(mem_dataWrite(31 downto 0));
      end if;
      
      -- RDRAM Regs
      bus_RDR_read       <= '0';
      bus_RDR_write      <= '0';
      bus_RDR_addr       <= req_addr(19 downto 2) & "00";
      bus_RDR_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#03F00000# and req_addr < 16#04000000#) then
         bus_RDR_read    <= req_rnw;
         bus_RDR_write   <= not req_rnw;
      end if;        
      
      -- rsp
      bus_RSP_read       <= '0';
      bus_RSP_write      <= '0';
      bus_RSP_addr       <= req_addr(19 downto 2) & "00";
      bus_RSP_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04000000# and req_addr < 16#04100000#) then
         bus_RSP_read    <= req_rnw;
         bus_RSP_write   <= not req_rnw;
      end if;    

      -- RDP (DPC 0x04100000-0x041FFFFF and DPS 0x04200000-0x042FFFFF)
      bus_RDP_read       <= '0';
      bus_RDP_write      <= '0';
      bus_RDP_addr       <= req_addr(19 downto 2) & "00";
      bus_RDP_dps        <= req_addr(21);
      bus_RDP_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04100000# and req_addr < 16#04300000#) then
         bus_RDP_read    <= req_rnw;
         bus_RDP_write   <= not req_rnw;
      end if;        
            
      -- MI
      bus_MI_read       <= '0';
      bus_MI_write      <= '0';
      bus_MI_addr       <= req_addr(19 downto 2) & "00";
      bus_MI_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04300000# and req_addr < 16#04400000#) then
         bus_MI_read    <= req_rnw;
         bus_MI_write   <= not req_rnw;
      end if;        
      
      -- VI
      bus_VI_read       <= '0';
      bus_VI_write      <= '0';
      bus_VI_addr       <= req_addr(19 downto 2) & "00";
      bus_VI_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04400000# and req_addr < 16#04500000#) then
         bus_VI_read    <= req_rnw;
         bus_VI_write   <= not req_rnw;
      end if;            
      
      -- AI
      bus_AI_read       <= '0';
      bus_AI_write      <= '0';
      bus_AI_addr       <= req_addr(19 downto 2) & "00";
      bus_AI_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04500000# and req_addr < 16#04600000#) then
         bus_AI_read    <= req_rnw;
         bus_AI_write   <= not req_rnw;
      end if;      
      
      -- PI registers
      bus_PIreg_read       <= '0';
      bus_PIreg_write      <= '0';
      bus_PIreg_addr       <= req_addr(19 downto 2) & "00";
      bus_PIreg_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04600000# and req_addr < 16#04700000#) then
         bus_PIreg_read    <= req_rnw;
         bus_PIreg_write   <= not req_rnw;
      end if;
      
      -- RI
      bus_RI_read       <= '0';
      bus_RI_write      <= '0';
      bus_RI_addr       <= req_addr(19 downto 2) & "00";
      bus_RI_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04700000# and req_addr < 16#04800000#) then
         bus_RI_read    <= req_rnw;
         bus_RI_write   <= not req_rnw;
      end if;       
      
      -- SI
      bus_SI_read       <= '0';
      bus_SI_write      <= '0';
      bus_SI_addr       <= req_addr(19 downto 2) & "00";
      bus_SI_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#04800000# and req_addr < 16#04900000#) then
         bus_SI_read    <= req_rnw;
         bus_SI_write   <= not req_rnw;
      end if; 
      
      -- PI cart
      bus_PIcart_read       <= '0';
      bus_PIcart_write      <= '0';
      bus_PIcart_addr       <= req_addr;
      bus_PIcart_dataWrite  <= data_rotated;
      if (req_active = '1' and req_addr >= 16#05000000# and req_addr < 16#1FC00000#) then
         bus_PIcart_read    <= req_rnw;
         bus_PIcart_write   <= not req_rnw;
      end if;
      if (req_active = '1' and req_addr >= 16#1FD00000# and req_addr <= 16#7FFFFFFF#) then
         bus_PIcart_read    <= req_rnw;
         bus_PIcart_write   <= not req_rnw;
      end if;
      
      -- PIF
      bus_PIF_read       <= '0';
      bus_PIF_write      <= '0';
      bus_PIF_addr       <= req_addr(10 downto 2) & "00";
      bus_PIF_dataWrite  <= byteswap32(data_rotated);
      if (req_active = '1' and req_addr >= 16#1FC00000# and req_addr < 16#1FC00800#) then
         bus_PIF_read    <= req_rnw;
         bus_PIF_write   <= not req_rnw;
      end if;

   end process;

   dataFromBusses <= bus_RDR_dataRead or bus_RSP_dataRead or bus_RDP_dataRead or bus_MI_dataRead or bus_VI_dataRead or bus_AI_dataRead or bus_PIreg_dataRead or bus_RI_dataRead or 
                     bus_SI_dataRead or bus_PIcart_dataRead or bus_PIF_dataRead;
   
   bus_done <= bus_RDR_done or bus_RSP_done or bus_RDP_done or bus_MI_done or bus_VI_done or bus_AI_done or bus_PIreg_done or bus_RI_done or 
               bus_SI_done or bus_PIcart_done or bus_PIF_done;

   process (clk1x)
      variable offset     : unsigned(3 downto 0);
      variable wdata64    : std_logic_vector(63 downto 0);
      variable wmask8     : std_logic_vector(7 downto 0);
      variable beat_addr  : unsigned(27 downto 0);
      variable beat_mask  : std_logic_vector(7 downto 0);
      variable read_src64 : std_logic_vector(63 downto 0);
      variable beat_done  : std_logic;

      procedure start_ram9_write(
         addr   : unsigned(27 downto 0);
         data64 : std_logic_vector(63 downto 0);
         wmask  : std_logic_vector(7 downto 0);
         ebus   : std_logic
      ) is
         variable b9_new : std_logic_vector(7 downto 0);
      begin
         if (ram9_in_bounds(addr, RAMSIZE8) and wmask /= x"00") then
            sdram9_address   <= 7x"0" & addr(22 downto 5) & "00";
            sdram9_writeMask <= sub8_to_be(addr(4 downto 3));
            sdram9_rmw       <= '0';
            sdram9_request   <= '1';
            if (wmask = x"FF") then
               b9_new           := merge_ram9_byte(x"00", data64, x"FF", ebus);
               sdram9_dataWrite <= b9_new & b9_new & b9_new & b9_new;
               sdram9_rnw       <= '0';
               ram9_state       <= RAM9_WRITE;
            else
               sdram9_rnw       <= '1';
               ram9_state       <= RAM9_RMW_READ;
            end if;
         else
            sdram9_rmw <= '0';
            ram9_state <= RAM9_IDLE;
         end if;
      end procedure;

      procedure step_write_beat(variable done_out : out std_logic) is
         variable rdram_ok : std_logic;
         variable ram9_ok  : std_logic;
         variable b9_old   : std_logic_vector(7 downto 0);
         variable b9_new   : std_logic_vector(7 downto 0);
      begin
         rdram_ok := rdram_done_seen or rdram_done;
         if (rdram_done = '1') then
            rdram_done_seen <= '1';
         end if;

         ram9_ok := '0';
         case (ram9_state) is
            when RAM9_RMW_READ =>
               if (sdram9_done = '1') then
                  b9_old           := extract_ram9_byte(sdram9_dataRead, rdram_address(4 downto 3));
                  b9_new           := merge_ram9_byte(b9_old, rdram_dataWrite, rdram_writeMask, last_ebus);
                  sdram9_dataWrite <= b9_new & b9_new & b9_new & b9_new;
                  sdram9_rnw       <= '0';
                  sdram9_rmw       <= '1';
                  sdram9_request   <= '1';
                  ram9_state       <= RAM9_WRITE;
               end if;
            when RAM9_WRITE =>
               if (sdram9_rmw_retry = '1') then
                  sdram9_rnw     <= '1';
                  sdram9_rmw     <= '0';
                  sdram9_request <= '1';
                  ram9_state     <= RAM9_RMW_READ;
               elsif (sdram9_done = '1') then
                  sdram9_rmw <= '0';
                  ram9_state <= RAM9_IDLE;
                  ram9_ok    := '1';
               end if;
            when RAM9_IDLE =>
               ram9_ok := '1';
         end case;

         done_out := rdram_ok and ram9_ok;
      end procedure;
   begin
      if rising_edge(clk1x) then
      
         error          <= '0';
         mem_done       <= '0';
         rdram_request  <= '0';
         sdram9_request <= '0';
         clearRepeat    <= '0';
         
         if (bus_slow > 0) then
            bus_slow <= bus_slow - 1;
         end if;
         
         if (reset = '1') then

            state            <= IDLE;
            ram9_state       <= RAM9_IDLE;
            rdram_done_seen  <= '0';
            sdram9_rmw       <= '0';
            bus_read_hi      <= '0';
            bus_read_hi_req  <= '0';
            last_req64       <= '0';
            last_rnw         <= '0';
            last_ebus        <= '0';
           
         else
         
            if (ce = '1') then
               bus_read_hi_req <= '0';
            end if;

            case (state) is
               when IDLE =>
               
                  last_addr  <= mem_address;
                  last_req64 <= mem_req64;
                  last_rnw   <= mem_rnw;
                  last_ebus  <= ebusMode;
                  
                  beat_addr := mem_address(27 downto 3) & "000";
                  rdram_rnw       <= mem_rnw;
                  rdram_address   <= beat_addr;
                  rdram_burstcount<= 7x"00" & mem_size;
                  
                  wdata64 := mem_dataWrite(31 downto 0) & mem_dataWrite(63 downto 32);
                  wmask8  := mem_writeMask(3 downto 0) & mem_writeMask(7 downto 4);
                  if (mem_req64 = '0') then
                     if (mem_address(2) = '1') then
                        wmask8 := mem_writeMask(3 downto 0) & "0000";
                     else
                        wmask8 := "0000" & mem_writeMask(3 downto 0);
                        wdata64(31 downto 0) := mem_dataWrite(31 downto 0);
                     end if;
                  end if;
                  rdram_dataWrite <= wdata64;
                  rdram_writeMask <= wmask8;
               
                  if (mem_request = '1') then
                  
                     if (mem_address < 16#03F00000#) then -- RAM
                        state           <= WAITRAM;
                        rdram_done_seen <= '0';
                        ram9_state      <= RAM9_IDLE;
                        if (mem_rnw = '1') then
                           bus_slow <= 15;
                           -- EBUS applies to uncached single-beat reads; burst cache fills (mem_size > 1)
                           -- route through RDRAM so caches never validate lines without DDR3 fill beats.
                           if (ebusMode = '1' and mem_size(2 downto 1) = "00") then
                              if (ram9_in_bounds(beat_addr, RAMSIZE8)) then
                                 sdram9_request <= '1';
                                 sdram9_rnw     <= '1';
                                 sdram9_rmw     <= '0';
                                 sdram9_address <= 7x"0" & beat_addr(22 downto 5) & "00";
                              else
                                 mem_dataRead <= (others => '0');
                                 if (FASTRAM = '1') then
                                    mem_done <= '1';
                                    state    <= IDLE;
                                 else
                                    state    <= WAITSLOW;
                                 end if;
                              end if;
                           else
                              last_ebus     <= '0';
                              rdram_request <= '1';
                           end if;
                        else
                           bus_slow    <= 6;
                           clearRepeat <= '1';
                           if (repeatOn = '1') then
                              -- Repeat mode takes priority over EBUS write scatter (matching MI/ares).
                              last_ebus     <= '0';
                              state         <= REPEATWRITE;
                              repeat_first  <= '1';
                              repeat_count  <= to_integer(repeatCount) + 1;
                              offset := '0' & mem_address(2 downto 0);
                              if (mem_writeMask = "00000010") then offset := offset + 1; end if;
                              if (mem_writeMask = "00000100") then offset := offset + 2; end if;
                              if (mem_writeMask = "00001000") then offset := offset + 3; end if;
                              if (mem_writeMask = "00001100") then offset := offset + 2; end if;
                              if (mem_req64 = '0') then
                                 rdram_dataWrite <= mem_dataWrite(31 downto 0) & mem_dataWrite(31 downto 0);
                              end if;
                              repeat_skip <= to_integer(offset(2 downto 0));
                           else
                              rdram_request <= '1';
                              start_ram9_write(beat_addr, wdata64, wmask8, ebusMode);
                           end if;
                        end if;                     
                        
                         
                     elsif (mem_address >= 16#03F00000# and mem_address < 16#04000000#) then -- RDRAM Regs
                        state    <= WAITBUS; 
                        if (mem_rnw = '1') then
                           bus_slow <= 15;
                        else
                           bus_slow    <= 3;
                           clearRepeat <= '1';
                        end if;                     
                        
                     elsif (mem_address >= 16#04000000# and mem_address < 16#04040000#) then -- RSP RAMs
                        state    <= WAITBUS; 
                        if (mem_rnw = '1') then
                           bus_slow <= 13;
                        else
                           bus_slow <= 3;
                        end if;
                        
                     elsif (mem_address >= 16#04040000# and mem_address < 16#04100000#) then -- RSP Regs
                        state    <= WAITBUS; 
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;

                     elsif (mem_address >= 16#04100000# and mem_address < 16#04300000#) then -- RDP + DPS
                        state    <= WAITBUS;     
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;

                     elsif (mem_address >= 16#04300000# and mem_address < 16#04400000#) then -- MI
                        state    <= WAITBUS;  
                        if (mem_rnw = '1') then
                           bus_slow <= 2;
                        else
                           bus_slow <= 0;
                        end if;
                        
                     elsif (mem_address >= 16#04400000# and mem_address < 16#04500000#) then -- VI
                        state    <= WAITBUS;    
                        bus_slow <= 9;
                        
                     elsif (mem_address >= 16#04500000# and mem_address < 16#04600000#) then -- AI
                        state    <= WAITBUS;     
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;                        
                        
                     elsif (mem_address >= 16#04600000# and mem_address < 16#04700000#) then -- PI registers
                        state    <= WAITBUS;
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;
                        
                     elsif (mem_address >= 16#04700000# and mem_address < 16#04800000#) then -- RI
                        state    <= WAITBUS;   
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;
                         
                     elsif (mem_address >= 16#04800000# and mem_address < 16#04900000#) then -- SI
                        state    <= WAITBUS;       
                        if (mem_rnw = '1') then
                           bus_slow <= 9;
                        else
                           bus_slow <= 3;
                        end if;

                     elsif (mem_address >= 16#05000000# and mem_address < 16#1FC00000#) then -- PI cart
                        state    <= WAITBUS;   
                        if (mem_rnw = '1') then
                           bus_slow <= 137;
                        else
                           bus_slow <= 3;
                        end if;
                        
                     elsif (mem_address >= 16#1FC00000# and mem_address < 16#1FC007C0#) then -- PIF ROM
                        state    <= WAITBUS;
                        bus_slow <= 230;
                        if (mem_rnw = '1') then
                           bus_slow <= 230;
                        else
                           bus_slow <= 3;
                        end if;
                         
                     elsif (mem_address >= 16#1FC007C0# and mem_address < 16#1FC00800#) then -- PIF RAM
                        state    <= WAITBUS;
                        if (mem_rnw = '1') then
                           bus_slow <= 1910;
                        else
                           bus_slow <= 3;
                        end if;
                        
                     elsif (mem_address >= 16#1FD00000# and mem_address <= 16#7FFFFFFF#) then -- PI cart
                        state    <= WAITBUS;
                        if (mem_rnw = '1') then
                           bus_slow <= 137;
                        else
                           bus_slow <= 3;
                        end if;
                        
                     else
                        -- synthesis translate_off
                        report to_hstring(mem_address);
                        -- synthesis translate_on
                        report "Accessed unmapped memory mux area" severity failure; 
                        error <= '1';
                     end if;
                     
                  end if;
                  
               when WAITSLOW =>
                  if (bus_slow = 0) then
                     mem_done <= '1';
                     state    <= IDLE;
                  end if;
                  
               when WAITBUS =>
                  if (bus_done = '1' and bus_read_hi_req = '0') then
                     if (bus_read_hi = '1') then
                        mem_dataRead(63 downto 32) <= byteswap32(dataFromBusses);
                        bus_read_hi                <= '0';
                     else
                        case (last_addr(1 downto 0)) is
                           when "00" =>
                              mem_dataRead(31 downto 0)  <= byteswap32(dataFromBusses);
                              mem_dataRead(63 downto 32) <= (others => '0');
                           when "01" => mem_dataRead(7 downto 0)  <= dataFromBusses(23 downto 16);
                           when "10" => mem_dataRead(15 downto 0) <= dataFromBusses(7 downto 0) & dataFromBusses(15 downto 8);
                           when "11" => mem_dataRead(7 downto 0)  <= dataFromBusses(7 downto 0);
                           when others => null;
                        end case;
                     end if;
                     if (bus_read_hi = '0' and last_req64 = '1' and last_rnw = '1' and last_addr(2 downto 0) = "000") then
                        bus_read_hi     <= '1';
                        bus_read_hi_req <= '1';
                     elsif (bus_slow = 0 or FASTBUS = '1') then
                        mem_done <= '1';
                        state    <= IDLE;
                     else
                        state    <= WAITSLOW;
                     end if;
                  end if;
                  
               when WAITRAM =>
                  if (last_rnw = '1') then
                     if ((last_ebus = '0' and rdram_done = '1') or (last_ebus = '1' and sdram9_done = '1')) then
                        if (bus_slow = 0 or FASTRAM = '1') then
                           mem_done <= '1';
                           state    <= IDLE;
                        else
                           state    <= WAITSLOW;
                        end if;
                        if (last_ebus = '1') then
                           read_src64   := ebus_word64_from_b9(extract_ram9_byte(sdram9_dataRead, last_addr(4 downto 3)));
                           mem_dataRead <= (others => '0');
                        else
                           read_src64 := rdram_dataRead;
                        end if;
                        case (last_addr(2 downto 0)) is
                           when "000" => mem_dataRead <= read_src64;
                           when "001" => mem_dataRead(7 downto 0)  <= read_src64(15 downto 8);
                           when "010" => mem_dataRead(15 downto 0) <= read_src64(31 downto 16);
                           when "011" => mem_dataRead(7 downto 0)  <= read_src64(31 downto 24);
                           when "100" => mem_dataRead(31 downto 0) <= read_src64(63 downto 32);
                           when "101" => mem_dataRead(7 downto 0)  <= read_src64(47 downto 40);
                           when "110" => mem_dataRead(15 downto 0) <= read_src64(63 downto 48);
                           when "111" => mem_dataRead(7 downto 0)  <= read_src64(63 downto 56);
                           when others => null;
                        end case;
                     end if;
                  else
                     step_write_beat(beat_done);
                     if (beat_done = '1') then
                        rdram_done_seen <= '0';
                        if (bus_slow = 0 or FASTRAM = '1') then
                           mem_done <= '1';
                           state    <= IDLE;
                        else
                           state    <= WAITSLOW;
                        end if;
                     end if;
                  end if;
                  
               when REPEATWRITE =>
                  beat_done := '0';
                  if (repeat_first = '0') then
                     step_write_beat(beat_done);
                  end if;

                  if (repeat_first = '1' or beat_done = '1') then
                     repeat_first    <= '0';
                     rdram_done_seen <= '0';
                     if (repeat_count > 0) then
                        repeat_count <= repeat_count - 8;
                        beat_mask    := (others => '0');
                        if (repeat_count > 0) then beat_mask(0) := '1'; end if;
                        if (repeat_count > 1) then beat_mask(1) := '1'; end if;
                        if (repeat_count > 2) then beat_mask(2) := '1'; end if;
                        if (repeat_count > 3) then beat_mask(3) := '1'; end if;
                        if (repeat_count > 4) then beat_mask(4) := '1'; end if;
                        if (repeat_count > 5) then beat_mask(5) := '1'; end if;
                        if (repeat_count > 6) then beat_mask(6) := '1'; end if;
                        if (repeat_count > 7) then beat_mask(7) := '1'; end if;
                        beat_addr := rdram_address;
                        if (repeat_first = '1') then
                           if (repeat_skip > 0) then beat_mask(0 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 1) then beat_mask(1 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 2) then beat_mask(2 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 3) then beat_mask(3 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 4) then beat_mask(4 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 5) then beat_mask(5 downto 0) := (others => '0'); end if;
                           if (repeat_skip > 6) then beat_mask(6 downto 0) := (others => '0'); end if;
                        else
                           beat_addr(10 downto 0) := rdram_address(10 downto 0) + 8;
                        end if;
                        rdram_address   <= beat_addr;
                        rdram_writeMask <= beat_mask;
                        rdram_request   <= '1';
                        start_ram9_write(beat_addr, rdram_dataWrite, beat_mask, last_ebus);
                     else
                        state    <= IDLE;
                        mem_done <= '1';
                     end if;
                  end if;
                     
            end case;

         end if;
      end if;
   end process;  

end architecture;





