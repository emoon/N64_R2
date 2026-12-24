-- Smoke test for the sim-only mem.ram_sdp VHDL-2008 behavioral stub.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

library mem;

entity tb_mem_ram_sdp is
end entity tb_mem_ram_sdp;

architecture sim of tb_mem_ram_sdp is
   -- Instance 1: full-width read (sel_width = 0), shared clock
   signal clk_a    : std_logic := '0';
   signal wraddr_a : std_logic_vector(3 downto 0) := (others => '0');
   signal data_a   : std_logic_vector(31 downto 0) := (others => '0');
   signal wren_a   : std_logic := '0';
   signal rdclken_a : std_logic := '1';
   signal rdaddr_a : std_logic_vector(3 downto 0) := (others => '0');
   signal q_a      : std_logic_vector(31 downto 0);

   -- Instance 2: quarter-width sliced read (sel_width = 2), independent clocks
   signal wrclk_b  : std_logic := '0';
   signal rdclk_b  : std_logic := '0';
   signal wraddr_b : std_logic_vector(3 downto 0) := (others => '0');
   signal data_b   : std_logic_vector(63 downto 0) := (others => '0');
   signal wren_b   : std_logic := '0';
   signal rdclken_b : std_logic := '1';
   signal rdaddr_b : std_logic_vector(5 downto 0) := (others => '0');
   signal q_b      : std_logic_vector(15 downto 0);
begin

   u_full : entity mem.ram_sdp
      generic map (
         addr_width => 4,
         data_width => 32,
         sel_width  => 0
      )
      port map (
         wrclock   => clk_a,
         wraddress => wraddr_a,
         data      => data_a,
         wren      => wren_a,
         rdclock   => clk_a,
         rdclken   => rdclken_a,
         rdaddress => rdaddr_a,
         q         => q_a
      );

   u_slice : entity mem.ram_sdp
      generic map (
         addr_width => 4,
         data_width => 64,
         sel_width  => 2
      )
      port map (
         wrclock   => wrclk_b,
         wraddress => wraddr_b,
         data      => data_b,
         wren      => wren_b,
         rdclock   => rdclk_b,
         rdclken   => rdclken_b,
         rdaddress => rdaddr_b,
         q         => q_b
      );

   stim : process
      procedure tick(signal clk : out std_logic) is
      begin
         clk <= '0';
         wait for 5 ns;
         clk <= '1';
         wait for 5 ns;
      end procedure;
   begin
      -- 1. Full-width write/read and wren/rdclken checks.
      wraddr_a <= x"3";
      data_a   <= x"12345678";
      wren_a   <= '1';
      tick(clk_a);

      wraddr_a <= x"A";
      data_a   <= x"CAFEBABE";
      tick(clk_a);

      -- wren='0' must not overwrite address 0x3.
      wren_a   <= '0';
      wraddr_a <= x"3";
      data_a   <= x"FFFFFFFF";
      rdaddr_a <= x"3";
      rdclken_a <= '1';
      tick(clk_a);
      assert q_a = x"12345678"
         report "full read addr 3 mismatch: got " & to_hstring(q_a)
         severity error;

      -- Read addr 3 on a subsequent edge to confirm the disabled write did not commit.
      tick(clk_a);
      assert q_a = x"12345678"
         report "wren=0 overwrote addr 3: got " & to_hstring(q_a)
         severity error;

      -- rdclken='0' must hold q_a even when rdaddress changes.
      rdclken_a <= '0';
      rdaddr_a  <= x"A";
      tick(clk_a);
      assert q_a = x"12345678"
         report "rdclken=0 failed to hold q_a: got " & to_hstring(q_a)
         severity error;

      rdclken_a <= '1';
      tick(clk_a);
      assert q_a = x"CAFEBABE"
         report "full read addr A mismatch: got " & to_hstring(q_a)
         severity error;

      -- 2. Sliced read (sel_width=2): slice 0 is LSBs, slice 3 is MSBs.
      wraddr_b <= x"5";
      data_b   <= x"DEADBEEFCAFEBABE";
      wren_b   <= '1';
      tick(wrclk_b);
      wren_b   <= '0';

      rdclken_b <= '1';
      rdaddr_b  <= x"5" & "00";
      tick(rdclk_b);
      assert q_b = x"BABE"
         report "slice 0 mismatch: got " & to_hstring(q_b)
         severity error;

      rdaddr_b <= x"5" & "01";
      tick(rdclk_b);
      assert q_b = x"CAFE"
         report "slice 1 mismatch: got " & to_hstring(q_b)
         severity error;

      rdaddr_b <= x"5" & "10";
      tick(rdclk_b);
      assert q_b = x"BEEF"
         report "slice 2 mismatch: got " & to_hstring(q_b)
         severity error;

      -- Hold slice 2 while rdaddress points to slice 3.
      rdclken_b <= '0';
      rdaddr_b  <= x"5" & "11";
      tick(rdclk_b);
      assert q_b = x"BEEF"
         report "rdclken=0 failed to hold sliced q_b: got " & to_hstring(q_b)
         severity error;

      rdclken_b <= '1';
      tick(rdclk_b);
      assert q_b = x"DEAD"
         report "slice 3 mismatch: got " & to_hstring(q_b)
         severity error;

      report "tb_mem_ram_sdp PASSED";
      wait;
   end process;

end architecture sim;
