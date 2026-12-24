-- Regression testbench for VI:
-- 1. Register bus read/write round-trip and bus_done handshake.
-- 2. VI_CTRL_TYPE = "00": VI_CURRENT reads as 0, irq_out is suppressed,
--    and video_hsync/video_vsync remain alive (RGB blanking verified in T5a_blank) (#8).
-- 3. Progressive mode: odd and even VI_V_INTR targets fire at VI_CURRENT(9:1)
--    match and clear on VI_CURRENT write (#8).
-- 4. Interlaced mode (VI_CTRL_SERRATE = '1'): even VI_V_INTR fires one half-line
--    early in the odd field, odd VI_V_INTR matches in both fields, and
--    VI_V_INTR = 0 fires at VI_CURRENT = 0 and VI_CURRENT = VI_V_SYNC (#8).
-- 5. Active 32-bit line-fetch and video output pipeline, plus > 2.0x vertical
--    downscale address stride (addressExtraAdv).

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_vi is
end entity tb_vi;

architecture sim of tb_vi is
   constant REG_STATUS    : unsigned(19 downto 0) := x"00000";
   constant REG_ORIGIN    : unsigned(19 downto 0) := x"00004";
   constant REG_WIDTH     : unsigned(19 downto 0) := x"00008";
   constant REG_INTR      : unsigned(19 downto 0) := x"0000C";
   constant REG_CURRENT   : unsigned(19 downto 0) := x"00010";
   constant REG_BURST     : unsigned(19 downto 0) := x"00014";
   constant REG_V_SYNC    : unsigned(19 downto 0) := x"00018";
   constant REG_H_SYNC    : unsigned(19 downto 0) := x"0001C";
   constant REG_H_VIDEO   : unsigned(19 downto 0) := x"00024";
   constant REG_V_VIDEO   : unsigned(19 downto 0) := x"00028";
   constant REG_X_SCALE   : unsigned(19 downto 0) := x"00030";
   constant REG_Y_SCALE   : unsigned(19 downto 0) := x"00034";

   constant PIXEL_R       : std_logic_vector(7 downto 0) := x"AB";
   constant PIXEL_G       : std_logic_vector(7 downto 0) := x"CD";
   constant PIXEL_B       : std_logic_vector(7 downto 0) := x"EF";
   -- 32-bit RGBA layout expected by VI_lineProcess: [7:0]=R, [15:8]=G, [23:16]=B, [31:29]=C
   constant PIXEL_WORD64  : std_logic_vector(63 downto 0) :=
      x"FF" & PIXEL_B & PIXEL_G & PIXEL_R &
      x"FF" & PIXEL_B & PIXEL_G & PIXEL_R;

   signal clk1x           : std_logic := '0';
   signal clk2x           : std_logic := '0';
   signal clkvid          : std_logic := '0';
   signal reset_1x        : std_logic := '1';

   signal error_vi        : std_logic;
   signal irq_out         : std_logic;

   signal rdram_request    : std_logic;
   signal rdram_address    : unsigned(27 downto 0);
   signal rdram_burstcount : unsigned(9 downto 0);
   signal rdram_granted    : std_logic := '0';
   signal rdram_done       : std_logic := '0';
   signal ddr3_DOUT        : std_logic_vector(63 downto 0) := (others => '0');
   signal ddr3_DOUT_READY  : std_logic := '0';

   signal video_hsync      : std_logic;
   signal video_vsync      : std_logic;
   signal video_hblank     : std_logic;
   signal video_vblank     : std_logic;
   signal video_ce         : std_logic;
   signal video_r          : std_logic_vector(7 downto 0);
   signal video_g          : std_logic_vector(7 downto 0);
   signal video_b          : std_logic_vector(7 downto 0);

   signal bus_addr         : unsigned(19 downto 0) := (others => '0');
   signal bus_dataWrite    : std_logic_vector(31 downto 0) := (others => '0');
   signal bus_read         : std_logic := '0';
   signal bus_write        : std_logic := '0';
   signal bus_dataRead     : std_logic_vector(31 downto 0);
   signal bus_done         : std_logic;

   -- RDRAM behavioral responder state
   signal rdram_active     : std_logic := '0';
   signal rdram_remaining  : unsigned(9 downto 0) := (others => '0');
   signal rdram_done_pend  : std_logic := '0';
   signal rdram_req_count  : natural := 0;
   type t_addr_log is array (0 to 15) of unsigned(27 downto 0);
   signal rdram_addr_log   : t_addr_log := (others => (others => '0'));
begin

   dut : entity work.VI
      generic map (
         use2Xclock => '0',
         VITEST     => '1'
      )
      port map (
         clk1x            => clk1x,
         clk2x            => clk2x,
         clkvid           => clkvid,
         ce               => '1',
         reset_1x         => reset_1x,

         error_vi         => error_vi,
         irq_out          => irq_out,
         second_ena       => open,

         ISPAL            => '0',
         FIXEDBLANKS      => '0',
         CROPVERTICAL     => "00",
         VI_BILINEAROFF   => '1',
         VI_DEBLUR        => '0',
         VI_GAMMAOFF      => '1',
         VI_NOISEOFF      => '1',
         VI_DEDITHEROFF   => '1',
         VI_DEDITHERFORCE => '0',
         VI_AAOFF         => '1',
         VI_DIVOTOFF      => '1',
         VI_7BITPERCOLOR  => '0',
         VI_DIRECTFBMODE  => '0',

         errorEna         => '0',
         errorCode        => (others => '0'),
         fpscountOn       => '0',

         rdram_request    => rdram_request,
         rdram_rnw        => open,
         rdram_address    => rdram_address,
         rdram_burstcount => rdram_burstcount,
         rdram_granted    => rdram_granted,
         rdram_done       => rdram_done,
         ddr3_DOUT        => ddr3_DOUT,
         ddr3_DOUT_READY  => ddr3_DOUT_READY,

         VIFBfifo_Din     => open,
         VIFBfifo_Wr      => open,

         sdram_request    => open,
         sdram_rnw        => open,
         sdram_address    => open,
         sdram_burstcount => open,
         sdram_granted    => '0',
         sdram_done       => '0',
         sdram_dataRead   => (others => '0'),
         sdram_valid      => '0',

         video_hsync      => video_hsync,
         video_vsync      => video_vsync,
         video_hblank     => video_hblank,
         video_vblank     => video_vblank,
         video_ce         => video_ce,
         video_interlace  => open,
         video_r          => video_r,
         video_g          => video_g,
         video_b          => video_b,

         video_FB_en      => open,
         video_FB_base    => open,
         video_FB_sizeX   => open,
         video_FB_sizeY   => open,

         bus_addr         => bus_addr,
         bus_dataWrite    => bus_dataWrite,
         bus_read         => bus_read,
         bus_write        => bus_write,
         bus_dataRead     => bus_dataRead,
         bus_done         => bus_done,

         SS_reset         => '0',
         SS_DataWrite     => (others => '0'),
         SS_Adr           => (others => '0'),
         SS_wren          => '0',
         SS_rden          => '0',
         SS_DataRead      => open
      );

   -- Behavioral RDRAM responder on clk2x (grants rdram_request and streams PIXEL_WORD64).
   -- rdram_done is asserted on the clk2x edge where clk1x='0' so both the next clk1x
   -- rising edge and the following clk2x rising edge sample it cleanly without overlap.
   rdram_responder : process (clk2x)
   begin
      if rising_edge(clk2x) then
         rdram_granted   <= '0';
         rdram_done      <= '0';
         ddr3_DOUT_READY <= '0';

         if reset_1x = '1' then
            rdram_active    <= '0';
            rdram_remaining <= (others => '0');
            rdram_done_pend <= '0';
            rdram_req_count <= 0;
            rdram_addr_log  <= (others => (others => '0'));
         elsif rdram_done_pend = '1' then
            if clk1x = '0' then
               rdram_done      <= '1';
               rdram_done_pend <= '0';
            end if;
         elsif rdram_active = '0' then
            if rdram_request = '1' and rdram_done = '0' then
               rdram_granted   <= '1';
               rdram_active    <= '1';
               rdram_remaining <= rdram_burstcount;
               if rdram_req_count <= rdram_addr_log'high then
                  rdram_addr_log(rdram_req_count) <= rdram_address;
               end if;
               rdram_req_count <= rdram_req_count + 1;
            end if;
         else
            ddr3_DOUT       <= PIXEL_WORD64;
            ddr3_DOUT_READY <= '1';
            if rdram_remaining <= 1 then
               rdram_active    <= '0';
               rdram_remaining <= (others => '0');
               if clk1x = '0' then
                  rdram_done <= '1';
               else
                  rdram_done_pend <= '1';
               end if;
            else
               rdram_remaining <= rdram_remaining - 1;
            end if;
         end if;
      end if;
   end process;

   stim : process
      procedure tick is
      begin
         clk1x  <= '0';
         clkvid <= '0';
         clk2x  <= '0';
         wait for 2 ns;
         clk2x  <= '1';
         wait for 2 ns;
         clk1x  <= '1';
         clkvid <= '1';
         clk2x  <= '0';
         wait for 2 ns;
         clk2x  <= '1';
         wait for 2 ns;
      end procedure;

      procedure reset_dut is
      begin
         reset_1x <= '1';
         for i in 1 to 8 loop
            tick;
         end loop;
         reset_1x <= '0';
         for i in 1 to 6 loop
            tick;
         end loop;
      end procedure;

      procedure reg_write(
         addr : unsigned(19 downto 0);
         val  : std_logic_vector(31 downto 0)
      ) is
      begin
         bus_addr      <= addr;
         bus_dataWrite <= val;
         bus_write     <= '1';
         bus_read      <= '0';
         tick;
         assert bus_done = '1'
            report "reg_write 0x" & to_hstring(addr) & ": expected bus_done='1'"
            severity error;
         bus_write     <= '0';
      end procedure;

      procedure reg_read(
         addr     : unsigned(19 downto 0);
         variable data_out : out std_logic_vector(31 downto 0)
      ) is
      begin
         bus_addr  <= addr;
         bus_read  <= '1';
         bus_write <= '0';
         tick;
         assert bus_done = '1'
            report "reg_read 0x" & to_hstring(addr) & ": expected bus_done='1'"
            severity error;
         data_out  := bus_dataRead;
         bus_read  <= '0';
      end procedure;

      procedure reg_expect(
         addr      : unsigned(19 downto 0);
         expected  : std_logic_vector(31 downto 0);
         label_str : string
      ) is
         variable got : std_logic_vector(31 downto 0);
      begin
         reg_read(addr, got);
         assert got = expected
            report label_str & ": expected 0x" & to_hstring(expected) &
                   ", got 0x" & to_hstring(got)
            severity error;
      end procedure;

      procedure clear_irq(label_str : string) is
      begin
         reg_write(REG_CURRENT, x"00000000");
         assert irq_out = '0'
            report label_str & ": irq_out did not clear after VI_CURRENT write"
            severity error;
      end procedure;

      procedure expect_irq_at(
         label_str    : string;
         expected_cur : natural;
         max_cycles   : positive := 1000
      ) is
         variable got  : std_logic_vector(31 downto 0);
         variable cur  : unsigned(9 downto 0);
         variable seen : boolean := false;
      begin
         for i in 1 to max_cycles loop
            tick;
            if irq_out = '1' then
               reg_read(REG_CURRENT, got);
               cur  := unsigned(got(9 downto 0));
               seen := true;
               exit;
            end if;
         end loop;
         assert seen
            report label_str & ": timed out waiting for irq_out"
            severity failure;
         assert cur = to_unsigned(expected_cur, 10)
            report label_str & ": expected VI_CURRENT=" & integer'image(expected_cur) &
                   ", got " & integer'image(to_integer(cur))
            severity error;
         clear_irq(label_str);
      end procedure;

      procedure wait_sync_settle is
      begin
         for i in 1 to 8 loop
            tick;
         end loop;
      end procedure;

      procedure configure_active_32bit(
         origin  : std_logic_vector(31 downto 0);
         y_scale : std_logic_vector(31 downto 0)
      ) is
      begin
         reg_write(REG_ORIGIN,  origin);
         reg_write(REG_WIDTH,   x"00000020"); -- 32 pixels/line -> 128 bytes/line in 32-bit mode
         reg_write(REG_BURST,   x"00020004");
         reg_write(REG_H_SYNC,  x"00000C00"); -- 3073 clkvid cycles/line (hpos 0..0xC00 inclusive)
         reg_write(REG_V_SYNC,  x"00000021"); -- 33 half-lines (progressive, 17 lines/frame)
         reg_write(REG_H_VIDEO, x"00100030"); -- H_START=16, H_END=48 (32 active pixels)
         reg_write(REG_V_VIDEO, x"000E0016"); -- V_START=14 (line 8), V_END=22 (line 12) -> 4 active lines
         reg_write(REG_X_SCALE, x"00000200"); -- 0.5x scale (rdram_burstcount = 0xB0)
         reg_write(REG_Y_SCALE, y_scale);
         reg_write(REG_INTR,    x"0000001E");
         reg_write(REG_STATUS,  x"00000303"); -- TYPE = "11" (32-bit), AA_MODE = "11", SERRATE = '0'
         wait_sync_settle;
      end procedure;

      variable rd              : std_logic_vector(31 downto 0);
      variable cur_val         : unsigned(9 downto 0);
      variable prev_hsync      : std_logic;
      variable prev_vsync      : std_logic;
      variable hsync_rise_cnt  : natural;
      variable vsync_rise_cnt  : natural;
      variable even_hit_0      : boolean;
      variable even_hit_vsync  : boolean;
      variable odd_hit_0       : boolean;
      variable active_pix_cnt  : natural;
      variable matched_pix_cnt : natural;
      variable blank_pix_cnt   : natural;
      variable diff_a          : integer;
      variable diff_b          : integer;
   begin
      -- =====================================================================
      -- Test 1: Register read/write round-trip and bus_done handshake
      -- =====================================================================
      reset_dut;

      reg_write(REG_ORIGIN,  x"00123456");
      reg_write(REG_WIDTH,   x"00000140");
      reg_write(REG_INTR,    x"00000065");
      reg_write(REG_BURST,   x"03E52239");
      reg_write(REG_V_SYNC,  x"0000020D");
      reg_write(REG_H_SYNC,  x"00000C15");
      reg_write(REG_H_VIDEO, x"006C02EC");
      reg_write(REG_V_VIDEO, x"002501FF");
      reg_write(REG_X_SCALE, x"00000200");
      reg_write(REG_Y_SCALE, x"00000400");
      reg_write(REG_STATUS,  x"0001314E");

      reg_expect(REG_ORIGIN,  x"00123456", "T1 VI_ORIGIN");
      reg_expect(REG_WIDTH,   x"00000140", "T1 VI_WIDTH");
      reg_expect(REG_INTR,    x"00000065", "T1 VI_INTR");
      reg_expect(REG_BURST,   x"03E52239", "T1 VI_BURST");
      reg_expect(REG_V_SYNC,  x"0000020D", "T1 VI_V_SYNC");
      reg_expect(REG_H_SYNC,  x"00000C15", "T1 VI_H_SYNC");
      reg_expect(REG_H_VIDEO, x"006C02EC", "T1 VI_H_VIDEO");
      reg_expect(REG_V_VIDEO, x"002501FF", "T1 VI_V_VIDEO");
      reg_expect(REG_X_SCALE, x"00000200", "T1 VI_X_SCALE");
      reg_expect(REG_Y_SCALE, x"00000400", "T1 VI_Y_SCALE");
      reg_expect(REG_STATUS,  x"0001314E", "T1 VI_STATUS");

      -- =====================================================================
      -- Test 2: VI_CTRL_TYPE = "00" gates VI_CURRENT to 0, suppresses irq_out,
      --         and keeps video_hsync / video_vsync alive (#8)
      -- =====================================================================
      reset_dut;

      reg_write(REG_STATUS,  x"00000000"); -- TYPE = "00" (blank)
      reg_write(REG_BURST,   x"00020004"); -- VSYNC_WIDTH=2, HSYNC_WIDTH=4
      reg_write(REG_H_SYNC,  x"00000030"); -- 48 clkvid cycles per line
      reg_write(REG_V_SYNC,  x"00000015"); -- 21 half-lines (progressive)
      reg_write(REG_H_VIDEO, x"00000000");
      reg_write(REG_V_VIDEO, x"00000000");
      reg_write(REG_INTR,    x"00000006");
      wait_sync_settle;

      prev_hsync     := video_hsync;
      prev_vsync     := video_vsync;
      hsync_rise_cnt := 0;
      vsync_rise_cnt := 0;

      -- Run > 2 full frames (~11 lines * 49 cycles * 3 ~ 1600 cycles)
      for i in 1 to 1800 loop
         if (i mod 32) = 0 then
            reg_expect(REG_CURRENT, x"00000000", "T2 VI_CURRENT TYPE=00");
         else
            tick;
         end if;

         assert irq_out = '0'
            report "T2: irq_out must remain 0 while TYPE=00"
            severity error;

         if prev_hsync = '0' and video_hsync = '1' then
            hsync_rise_cnt := hsync_rise_cnt + 1;
         end if;
         if prev_vsync = '0' and video_vsync = '1' then
            vsync_rise_cnt := vsync_rise_cnt + 1;
         end if;
         prev_hsync := video_hsync;
         prev_vsync := video_vsync;
      end loop;

      assert hsync_rise_cnt >= 20
         report "T2: expected >= 20 video_hsync rising edges while TYPE=00, got " &
                integer'image(hsync_rise_cnt)
         severity error;
      assert vsync_rise_cnt >= 2
         report "T2: expected >= 2 video_vsync rising edges while TYPE=00, got " &
                integer'image(vsync_rise_cnt)
         severity error;

      -- =====================================================================
      -- Test 3: Progressive odd & even VI_V_INTR coincidence and clear (#8)
      -- =====================================================================
      reset_dut;

      reg_write(REG_BURST,   x"00020004");
      reg_write(REG_H_SYNC,  x"00000030"); -- 48 cycles/line
      reg_write(REG_V_SYNC,  x"00000015"); -- 21 half-lines (progressive, VI_CURRENT = 0,2,...,20)
      reg_write(REG_H_VIDEO, x"00000000");
      reg_write(REG_V_VIDEO, x"00000000");
      reg_write(REG_INTR,    x"0000000B"); -- Odd target = 11 -> must fire at VI_CURRENT = 10
      reg_write(REG_STATUS,  x"00000303"); -- TYPE = "11", AA_MODE = "11", SERRATE = '0'
      wait_sync_settle;

      expect_irq_at("T3_prog_odd_11", 10);
      expect_irq_at("T3_prog_odd_11_next", 10);

      -- Switch to even target VI_INTR = 14 -> must fire at VI_CURRENT = 14.
      reg_write(REG_INTR, x"0000000E");
      expect_irq_at("T3_prog_even_14", 14);

      -- =====================================================================
      -- Test 4: Interlaced (VI_CTRL_SERRATE='1') VI_V_INTR behavior (#8)
      --   4a) Even VI_INTR = 10: even field hits at 10, odd field hits early at 9
      --   4b) Odd  VI_INTR = 11: odd field hits at 11, even field hits at 10
      --   4c) VI_INTR = 0: hits at 0 and VI_V_SYNC (20) in even field, never in odd field
      -- =====================================================================
      reset_dut;

      reg_write(REG_BURST,   x"00020004");
      reg_write(REG_H_SYNC,  x"00000030"); -- 48 cycles/line
      reg_write(REG_V_SYNC,  x"00000014"); -- 20 half-lines (even, interlaced)
      reg_write(REG_H_VIDEO, x"00000000");
      reg_write(REG_V_VIDEO, x"00000000");
      reg_write(REG_INTR,    x"0000000A"); -- Even target = 10
      reg_write(REG_STATUS,  x"00000343"); -- TYPE = "11", SERRATE = '1', AA_MODE = "11"
      wait_sync_settle;

      -- 4a: Even field hits at 10, odd field hits early at 9.
      expect_irq_at("T4a_interlace_even_field", 10);
      expect_irq_at("T4a_interlace_odd_field", 9);

      -- 4b: Currently at VI_CURRENT = 9 (odd field), so odd VI_INTR = 11 hits
      -- in the odd field at 11 first, then in the even field at 10.
      reg_write(REG_INTR, x"0000000B");
      expect_irq_at("T4b_interlace_odd_intr_odd_field", 11);
      expect_irq_at("T4b_interlace_odd_intr_even_field", 10);

      -- 4c: VI_INTR = 0 -> hits at VI_CURRENT = 0 and VI_CURRENT = VI_V_SYNC (20), never odd field.
      reg_write(REG_INTR, x"00000000");
      even_hit_0     := false;
      even_hit_vsync := false;
      odd_hit_0      := false;

      for i in 1 to 2500 loop
         tick;
         if irq_out = '1' then
            reg_read(REG_CURRENT, rd);
            cur_val := unsigned(rd(9 downto 0));
            if cur_val(0) = '1' then
               odd_hit_0 := true;
            elsif cur_val = to_unsigned(0, 10) then
               even_hit_0 := true;
            elsif cur_val = to_unsigned(20, 10) then
               even_hit_vsync := true;
            else
               assert false
                  report "T4c: unexpected VI_CURRENT=" & integer'image(to_integer(cur_val)) &
                         " for interlaced VI_INTR=0"
                  severity error;
            end if;
            clear_irq("T4c_interlace_intr_0");
         end if;
      end loop;

      assert even_hit_0
         report "T4c: interlaced VI_INTR=0 never fired at VI_CURRENT=0"
         severity error;
      assert even_hit_vsync
         report "T4c: interlaced VI_INTR=0 never fired at VI_CURRENT=VI_V_SYNC (20)"
         severity error;
      assert not odd_hit_0
         report "T4c: interlaced VI_INTR=0 spuriously fired in odd field"
         severity error;

      -- =====================================================================
      -- Test 5: Active 32-bit line-fetch, pixel output, and > 2.0x downscale
      --         stride (addressExtraAdv)
      -- =====================================================================
      reset_dut;
      configure_active_32bit(x"00001000", x"00000400"); -- 1.0x vertical scale (y_diff = 1)

      active_pix_cnt  := 0;
      matched_pix_cnt := 0;

      -- Run 2 full frames (2 * 17 * 3073 ~ 104,500 cycles; newFrame sets gotFirstFrame
      -- before frame 1's active lines, so both frames emit 4 lines x 32 px = 128 px each,
      -- with VI_outProcess 7-px right guard band => >= 24 matching pixels/line).
      for i in 1 to 110000 loop
         tick;
         assert error_vi = '0'
            report "T5a: unexpected error_vi during 1.0x active frame"
            severity error;
         if video_ce = '1' and video_hblank = '0' and video_vblank = '0' then
            active_pix_cnt := active_pix_cnt + 1;
            if video_r = PIXEL_R and video_g = PIXEL_G and video_b = PIXEL_B then
               matched_pix_cnt := matched_pix_cnt + 1;
            else
               assert video_r = x"00" and video_g = x"00" and video_b = x"00"
                  report "T5a: unexpected non-black/non-matching active pixel RGB=0x" &
                         to_hstring(video_r) & to_hstring(video_g) & to_hstring(video_b)
                  severity error;
            end if;
         end if;
      end loop;

      assert rdram_req_count >= 6
         report "T5a: expected >= 6 RDRAM line-fetch requests, got " &
                integer'image(rdram_req_count)
         severity error;
      -- First prefetched line address = VI_ORIGIN - lineWidth - line_prefetch = 0x1000 - 128 - 8 = 0x0F78
      assert rdram_addr_log(0) = x"0000F78"
         report "T5a: first RDRAM fetch address expected 0x0000F78, got 0x" &
                to_hstring(rdram_addr_log(0))
         severity error;
      assert active_pix_cnt = 256
         report "T5a: expected 256 active window pixels (2 frames x 4 lines x 32 px), got " &
                integer'image(active_pix_cnt)
         severity error;
      assert matched_pix_cnt >= 192
         report "T5a: expected >= 192 matching RGB pixels across 2 frames (8 active lines), got " &
                integer'image(matched_pix_cnt)
         severity error;

      -- Switch the active frame (with non-black line RAM and open window) to TYPE = "00"
      -- and verify RGB is blanked across the full active window while video_ce stays active.
      reg_write(REG_STATUS, x"00000000");
      wait_sync_settle;
      blank_pix_cnt := 0;
      for i in 1 to 55000 loop
         tick;
         if video_ce = '1' and video_hblank = '0' and video_vblank = '0' then
            blank_pix_cnt := blank_pix_cnt + 1;
            assert video_r = x"00" and video_g = x"00" and video_b = x"00"
               report "T5a_blank: RGB not blanked after switching active frame to TYPE=00"
               severity error;
         end if;
      end loop;
      assert blank_pix_cnt >= 128
         report "T5a_blank: expected >= 128 active-window pixels while checking TYPE=00 blanking, got " &
                integer'image(blank_pix_cnt)
         severity error;

      -- Test 5b: Vertical downscale > 2.0x (VI_Y_SCALE_FACTOR = 0xC00 => y_diff = 3).
      -- newFrame prefetches 4 lines (indices 0..3). On the first active fetch,
      -- VI_linefetch reads 2 lines (indices 4, 5) and then adds an extra lineWidth
      -- via addressExtraAdv, so addr(5) - addr(4) = 128 and addr(6) - addr(4) = 384.
      reset_dut;
      configure_active_32bit(x"00002000", x"00000C00"); -- 3.0x downscale (y_diff = 3)

      for i in 1 to 60000 loop
         tick;
         assert error_vi = '0'
            report "T5b: unexpected error_vi during 3.0x downscale frame"
            severity error;
         if rdram_req_count >= 7 then
            exit;
         end if;
      end loop;

      assert rdram_req_count >= 7
         report "T5b: expected >= 7 RDRAM requests during 3.0x downscale, got " &
                integer'image(rdram_req_count)
         severity error;
      diff_a := to_integer(rdram_addr_log(5)) - to_integer(rdram_addr_log(4));
      diff_b := to_integer(rdram_addr_log(6)) - to_integer(rdram_addr_log(4));
      assert diff_a = 128
         report "T5b: intra-fetch stride expected 128, got " & integer'image(diff_a)
         severity error;
      assert diff_b = 384
         report "T5b: 3.0x downscale inter-fetch stride expected 384 (3 * 128), got " &
                integer'image(diff_b)
         severity error;

      -- Test 5c: Exact 2.0x downscale boundary (VI_Y_SCALE_FACTOR = 0x800 => y_diff = 2).
      -- Guard the `y_diff > 2` threshold: addressExtraAdv must NOT fire, so
      -- addr(6) - addr(4) = 256 (2 * 128), not 384.
      reset_dut;
      configure_active_32bit(x"00003000", x"00000800"); -- 2.0x downscale (y_diff = 2)

      for i in 1 to 60000 loop
         tick;
         assert error_vi = '0'
            report "T5c: unexpected error_vi during 2.0x downscale frame"
            severity error;
         if rdram_req_count >= 7 then
            exit;
         end if;
      end loop;

      assert rdram_req_count >= 7
         report "T5c: expected >= 7 RDRAM requests during 2.0x downscale, got " &
                integer'image(rdram_req_count)
         severity error;
      diff_a := to_integer(rdram_addr_log(5)) - to_integer(rdram_addr_log(4));
      diff_b := to_integer(rdram_addr_log(6)) - to_integer(rdram_addr_log(4));
      assert diff_a = 128
         report "T5c: intra-fetch stride expected 128, got " & integer'image(diff_a)
         severity error;
      assert diff_b = 256
         report "T5c: 2.0x downscale inter-fetch stride expected 256 (2 * 128), got " &
                integer'image(diff_b)
         severity error;

      report "tb_vi PASSED";
      wait;
   end process;

end architecture sim;
