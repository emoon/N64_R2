-- Portable GHDL simulation stub for VI_overlay.
-- rtl/VI_videoout.vhd binds to_integer(overlay_xpos/ypos) (subtype natural) to
-- VI_overlay.i_pixel_out_x/y, which rtl/VI_overlay.vhd constrains to
-- integer range 0 to 2047 / 0 to 1023. Strict VHDL-2008 in GHDL rejects the
-- wider natural return type on a ranged integer port, so this stub widens those
-- two coordinate ports to natural while keeping the overlay disabled.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

entity VI_overlay is
   generic (
      COLS      : natural;
      OFFSETX   : integer range 0 to 2047;
      OFFSETY   : integer range 0 to 1023;
      RGB_FRONT : std_logic_vector(23 downto 0)
   );
   port (
      clk              : in  std_logic;
      ce               : in  std_logic;
      ena              : in  std_logic;
      i_pixel_out_x    : in  natural;
      i_pixel_out_y    : in  natural;
      o_pixel_out_data : out std_logic_vector(RGB_FRONT'range) := (others => '0');
      o_pixel_out_ena  : out std_logic := '0';
      textstring       : in  unsigned(0 to COLS*8-1)
   );
end entity VI_overlay;

architecture stub of VI_overlay is
begin
   o_pixel_out_data <= (others => '0');
   o_pixel_out_ena  <= '0';
end architecture stub;
