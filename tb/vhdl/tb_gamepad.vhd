-- Regression testbench for Gamepad:
-- verifies a normal controller status query (0x00), a Pak Read (0x02) with no
-- pak attached, and a subsequent status query to ensure the FSM returns cleanly
-- to IDLE instead of hanging with toPIF_timeout stuck high (#6).

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity tb_gamepad is
end entity tb_gamepad;

architecture sim of tb_gamepad is
   constant PADTYPE_NORMAL      : std_logic_vector(2 downto 0) := "000";
   constant BYTE_TIMEOUT_CYCLES : positive := 10000;
   constant IDLE_CHECK_CYCLES   : positive := 2050; -- > slowcnt period (1987 cycles)

   type t_byte_array is array (natural range <>) of std_logic_vector(7 downto 0);

   signal clk1x              : std_logic := '0';
   signal reset              : std_logic := '1';

   signal command_start      : std_logic := '0';
   signal command_sendCnt    : unsigned(5 downto 0) := (others => '0');
   signal command_receiveCnt : unsigned(5 downto 0) := (others => '0');

   signal toPad_ena          : std_logic := '0';
   signal toPad_data         : std_logic_vector(7 downto 0) := (others => '0');
   signal toPad_ready        : std_logic;

   signal toPIF_timeout      : std_logic;
   signal toPIF_ena          : std_logic;
   signal toPIF_data         : std_logic_vector(7 downto 0);

   signal sdram_request      : std_logic;
begin

   dut : entity work.Gamepad
      port map (
         clk1x              => clk1x,
         reset              => reset,
         second_ena         => '0',
         PADTYPE            => PADTYPE_NORMAL,
         padIndex           => "00",
         MOUSETYPE          => "000",
         PADDPADSWAP        => '0',
         command_start      => command_start,
         command_padindex   => "00",
         command_sendCnt    => command_sendCnt,
         command_receiveCnt => command_receiveCnt,
         toPad_ena          => toPad_ena,
         toPad_data         => toPad_data,
         toPad_ready        => toPad_ready,
         toPIF_timeout      => toPIF_timeout,
         toPIF_ena          => toPIF_ena,
         toPIF_data         => toPIF_data,
         pad_A              => (others => '0'),
         pad_B              => (others => '0'),
         pad_Z              => (others => '0'),
         pad_START          => (others => '0'),
         pad_DPAD_UP        => (others => '0'),
         pad_DPAD_DOWN      => (others => '0'),
         pad_DPAD_LEFT      => (others => '0'),
         pad_DPAD_RIGHT     => (others => '0'),
         pad_L              => (others => '0'),
         pad_R              => (others => '0'),
         pad_C_UP           => (others => '0'),
         pad_C_DOWN         => (others => '0'),
         pad_C_LEFT         => (others => '0'),
         pad_C_RIGHT        => (others => '0'),
         pad_0_analog_h     => (others => '0'),
         pad_0_analog_v     => (others => '0'),
         pad_1_analog_h     => (others => '0'),
         pad_1_analog_v     => (others => '0'),
         pad_2_analog_h     => (others => '0'),
         pad_2_analog_v     => (others => '0'),
         pad_3_analog_h     => (others => '0'),
         pad_3_analog_v     => (others => '0'),
         MouseEvent         => '0',
         MouseLeft          => '0',
         MouseRight         => '0',
         MouseMiddle        => '0',
         MouseX             => (others => '0'),
         MouseY             => (others => '0'),
         keyboard_key1      => (others => '0'),
         keyboard_key2      => (others => '0'),
         keyboard_key3      => (others => '0'),
         keyboard_status    => (others => '0'),
         keyboard_led_power => open,
         keyboard_led_caps  => open,
         keyboard_led_num   => open,
         rumble             => open,
         cpak_change        => open,
         tpak_change        => open,
         sdram_request      => sdram_request,
         sdram_rnw          => open,
         sdram_address      => open,
         sdram_burstcount   => open,
         sdram_writeMask    => open,
         sdram_dataWrite    => open,
         sdram_done         => '0',
         sdram_dataRead     => (others => '0')
      );

   stim : process
      procedure tick is
      begin
         clk1x <= '0';
         wait for 5 ns;
         clk1x <= '1';
         wait for 5 ns;
      end procedure;

      procedure check_idle(
         label_str : string;
         cycles    : positive
      ) is
      begin
         for i in 1 to cycles loop
            tick;
            assert toPIF_timeout = '0'
               report label_str & ": unexpected toPIF_timeout while idle at cycle " & integer'image(i)
               severity error;
            assert toPIF_ena = '0'
               report label_str & ": unexpected toPIF_ena while idle at cycle " & integer'image(i)
               severity error;
            assert sdram_request = '0'
               report label_str & ": unexpected sdram_request while idle at cycle " & integer'image(i)
               severity error;
            assert toPad_ready = '1'
               report label_str & ": expected toPad_ready='1' while idle at cycle " & integer'image(i)
               severity error;
         end loop;
      end procedure;

      procedure start_command(
         cmd      : std_logic_vector(7 downto 0);
         send_cnt : positive;
         recv_cnt : positive
      ) is
      begin
         assert toPad_ready = '1'
            report "start_command: DUT not ready before command 0x" & to_hstring(cmd)
            severity error;
         command_start      <= '1';
         command_sendCnt    <= to_unsigned(send_cnt, command_sendCnt'length);
         command_receiveCnt <= to_unsigned(recv_cnt, command_receiveCnt'length);
         toPad_ena          <= '1';
         toPad_data         <= cmd;
         tick;
         command_start <= '0';
         toPad_ena     <= '0';
         toPad_data    <= (others => '0');
      end procedure;

      procedure send_payload_byte(
         label_str : string;
         data      : std_logic_vector(7 downto 0)
      ) is
         variable ready_seen : boolean := false;
      begin
         for i in 1 to BYTE_TIMEOUT_CYCLES loop
            if toPad_ready = '1' then
               ready_seen := true;
               exit;
            end if;
            tick;
            assert toPIF_timeout = '0'
               report label_str & ": unexpected toPIF_timeout waiting for toPad_ready"
               severity error;
            assert toPIF_ena = '0'
               report label_str & ": unexpected toPIF_ena waiting for toPad_ready"
               severity error;
            assert sdram_request = '0'
               report label_str & ": unexpected sdram_request waiting for toPad_ready"
               severity error;
         end loop;
         assert ready_seen
            report label_str & ": timed out waiting for toPad_ready"
            severity failure;

         toPad_ena  <= '1';
         toPad_data <= data;
         tick;
         toPad_ena  <= '0';
         toPad_data <= (others => '0');
      end procedure;

      procedure query_status(
         label_str : string;
         expected  : t_byte_array(0 to 2)
      ) is
         variable rx_idx     : natural := 0;
         variable wait_count : natural := 0;
      begin
         start_command(x"00", 1, 3);

         while rx_idx < expected'length loop
            tick;
            wait_count := wait_count + 1;
            assert toPIF_timeout = '0'
               report label_str & ": unexpected toPIF_timeout during status query"
               severity error;
            assert sdram_request = '0'
               report label_str & ": unexpected sdram_request during status query"
               severity error;
            if toPIF_ena = '1' then
               assert toPIF_data = expected(rx_idx)
                  report label_str & ": byte " & integer'image(rx_idx) &
                         " expected 0x" & to_hstring(expected(rx_idx)) &
                         ", got 0x" & to_hstring(toPIF_data)
                  severity error;
               rx_idx     := rx_idx + 1;
               wait_count := 0;
            elsif wait_count >= BYTE_TIMEOUT_CYCLES then
               assert false
                  report label_str & ": timed out waiting for byte " & integer'image(rx_idx)
                  severity failure;
            end if;
         end loop;

         check_idle(label_str & "_post_idle", IDLE_CHECK_CYCLES);
      end procedure;

      procedure pak_read_no_pak(
         label_str : string;
         addr_hi   : std_logic_vector(7 downto 0);
         addr_lo   : std_logic_vector(7 downto 0)
      ) is
         variable timeout_seen : boolean := false;
      begin
         start_command(x"02", 3, 33);
         send_payload_byte(label_str & "_addr_hi", addr_hi);
         send_payload_byte(label_str & "_addr_lo", addr_lo);

         for i in 1 to BYTE_TIMEOUT_CYCLES loop
            tick;
            assert toPIF_ena = '0'
               report label_str & ": unexpected toPIF_ena during no-pak read"
               severity error;
            assert sdram_request = '0'
               report label_str & ": unexpected sdram_request during no-pak read"
               severity error;
            if toPIF_timeout = '1' then
               timeout_seen := true;
               exit;
            end if;
         end loop;

         assert timeout_seen
            report label_str & ": expected toPIF_timeout pulse for no-pak read"
            severity failure;

         -- Verifies the #6 fix: FSM must return to IDLE immediately with a
         -- single-cycle timeout pulse instead of staying in PAKREAD_READSDRAM.
         check_idle(label_str & "_post_timeout_idle", IDLE_CHECK_CYCLES);
      end procedure;

      constant EXPECT_NORMAL_NO_PAK : t_byte_array(0 to 2) := (x"05", x"00", x"02");
   begin
      reset <= '1';
      for i in 1 to 4 loop
         tick;
      end loop;
      reset <= '0';
      tick;

      check_idle("after_reset", 4);

      -- 1. Normal controller status query before Pak Read.
      query_status("status_before_pak_read", EXPECT_NORMAL_NO_PAK);

      -- 2. Pak Read (0x02) at address 0x8000 (low byte carries CRC bits) with no pak attached.
      pak_read_no_pak("pak_read_no_pak", x"80", x"01");

      -- 3. Subsequent normal controller status query must still succeed.
      query_status("status_after_pak_read", EXPECT_NORMAL_NO_PAK);

      report "tb_gamepad PASSED";
      wait;
   end process;

end architecture sim;
