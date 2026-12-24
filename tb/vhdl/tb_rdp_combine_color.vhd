-- Regression testbench for RDP_CombineColor:
-- verifies 9-bit signed K4/K5 sign-extension (#18), combiner overflow/underflow
-- clamping, and 2-cycle combiner feedback.

library IEEE;
use IEEE.std_logic_1164.all;
use IEEE.numeric_std.all;

use work.pRDP.all;

entity tb_rdp_combine_color is
end entity tb_rdp_combine_color;

architecture sim of tb_rdp_combine_color is
   constant SUB1_COMBINED : unsigned(3 downto 0) := to_unsigned(0, 4);
   constant SUB1_PRIM     : unsigned(3 downto 0) := to_unsigned(3, 4);
   constant SUB1_ONE      : unsigned(3 downto 0) := to_unsigned(6, 4);
   constant SUB1_NOISE    : unsigned(3 downto 0) := to_unsigned(7, 4);
   constant SUB1_ZERO     : unsigned(3 downto 0) := to_unsigned(8, 4);

   constant SUB2_PRIM     : unsigned(3 downto 0) := to_unsigned(3, 4);
   constant SUB2_CENTER   : unsigned(3 downto 0) := to_unsigned(6, 4);
   constant SUB2_K4       : unsigned(3 downto 0) := to_unsigned(7, 4);
   constant SUB2_ZERO     : unsigned(3 downto 0) := to_unsigned(8, 4);

   constant MUL_PRIM      : unsigned(4 downto 0) := to_unsigned(3, 5);
   constant MUL_ENV       : unsigned(4 downto 0) := to_unsigned(5, 5);
   constant MUL_SCALE     : unsigned(4 downto 0) := to_unsigned(6, 5);
   constant MUL_PRIM_A    : unsigned(4 downto 0) := to_unsigned(10, 5);
   constant MUL_K5        : unsigned(4 downto 0) := to_unsigned(15, 5);

   constant ADD_ENV       : unsigned(2 downto 0) := to_unsigned(5, 3);
   constant ADD_PRIM      : unsigned(2 downto 0) := to_unsigned(3, 3);
   constant ADD_ZERO      : unsigned(2 downto 0) := to_unsigned(7, 3);

   signal clk1x                : std_logic := '0';
   signal trigger              : std_logic := '0';
   signal mode2                : std_logic := '0';
   signal step2                : std_logic := '0';
   signal errorCombine_out     : std_logic;

   signal settings_otherModes  : tsettings_otherModes := SETTINGSOTHERMODESINIT;
   signal settings_combineMode : tsettings_combineMode := (others => (others => '0'));
   signal settings_primcolor   : tsettings_primcolor := (others => (others => '0'));
   signal settings_envcolor    : tsettings_envcolor := (others => (others => '0'));
   signal settings_KEYRGB      : tsettings_KEYRGB := (others => (others => '0'));
   signal settings_Convert     : tsettings_Convert := (others => (others => '0'));

   signal pipeInColor          : tcolor4_u9 := (others => (others => '0'));
   signal texture_color        : tcolor3_u9 := (others => (others => '0'));
   signal tex_alpha            : unsigned(7 downto 0) := (others => '0');
   signal texture2_color       : tcolor3_u9 := (others => (others => '0'));
   signal tex2_alpha           : unsigned(7 downto 0) := (others => '0');
   signal lod_frac             : unsigned(8 downto 0) := (others => '0');
   signal combine_alpha        : signed(9 downto 0) := (others => '0');
   signal random3              : unsigned(2 downto 0) := (others => '0');

   signal export_Comb_R_All    : unsigned(63 downto 0);
   signal key_alpha            : unsigned(7 downto 0);
   signal combine_color        : tcolor3_u8;
begin

   dut : entity work.RDP_CombineColor
      port map (
         clk1x                => clk1x,
         trigger              => trigger,
         mode2                => mode2,
         step2                => step2,
         errorCombine_out     => errorCombine_out,
         settings_otherModes  => settings_otherModes,
         settings_combineMode => settings_combineMode,
         settings_primcolor   => settings_primcolor,
         settings_envcolor    => settings_envcolor,
         settings_KEYRGB      => settings_KEYRGB,
         settings_Convert     => settings_Convert,
         pipeInColor          => pipeInColor,
         texture_color        => texture_color,
         tex_alpha            => tex_alpha,
         texture2_color       => texture2_color,
         tex2_alpha           => tex2_alpha,
         lod_frac             => lod_frac,
         combine_alpha        => combine_alpha,
         random3              => random3,
         export_Comb_R_All    => export_Comb_R_All,
         key_alpha            => key_alpha,
         combine_color        => combine_color
      );

   stim : process
      procedure tick is
      begin
         clk1x <= '0';
         wait for 5 ns;
         clk1x <= '1';
         wait for 5 ns;
      end procedure;

      procedure set_rgb(
         signal dst : out tsettings_primcolor;
         r, g, b, a : natural
      ) is
      begin
         dst.prim_R         <= to_unsigned(r, 8);
         dst.prim_G         <= to_unsigned(g, 8);
         dst.prim_B         <= to_unsigned(b, 8);
         dst.prim_A         <= to_unsigned(a, 8);
         dst.prim_levelFrac <= (others => '0');
         dst.prim_minLevel  <= (others => '0');
      end procedure;

      procedure set_env(
         signal dst : out tsettings_envcolor;
         r, g, b    : natural
      ) is
      begin
         dst.env_R <= to_unsigned(r, 8);
         dst.env_G <= to_unsigned(g, 8);
         dst.env_B <= to_unsigned(b, 8);
         dst.env_A <= (others => '0');
      end procedure;

      procedure set_mode1(
         sub1 : unsigned(3 downto 0);
         sub2 : unsigned(3 downto 0);
         mul  : unsigned(4 downto 0);
         add  : unsigned(2 downto 0)
      ) is
      begin
         mode2 <= '0';
         step2 <= '0';
         settings_combineMode.combine_sub_a_R_1 <= sub1;
         settings_combineMode.combine_sub_b_R_1 <= sub2;
         settings_combineMode.combine_mul_R_1   <= mul;
         settings_combineMode.combine_add_R_1   <= add;
      end procedure;

      procedure check_rgb(
         label_str  : string;
         er, eg, eb : natural
      ) is
      begin
         trigger <= '1';
         tick;
         trigger <= '0';

         assert errorCombine_out = '0'
            report label_str & ": unexpected errorCombine_out"
            severity error;
         assert combine_color(0) = to_unsigned(er, 8)
            report label_str & ": R expected 0x" & to_hstring(to_unsigned(er, 8)) &
                   ", got 0x" & to_hstring(combine_color(0))
            severity error;
         assert combine_color(1) = to_unsigned(eg, 8)
            report label_str & ": G expected 0x" & to_hstring(to_unsigned(eg, 8)) &
                   ", got 0x" & to_hstring(combine_color(1))
            severity error;
         assert combine_color(2) = to_unsigned(eb, 8)
            report label_str & ": B expected 0x" & to_hstring(to_unsigned(eb, 8)) &
                   ", got 0x" & to_hstring(combine_color(2))
            severity error;
      end procedure;

      procedure check_key_alpha(
         label_str   : string;
         r, g, b, ex : natural
      ) is
      begin
         set_rgb(settings_primcolor, r, g, b, 16#FF#);
         wait for 1 ns;
         assert key_alpha = to_unsigned(ex, 8)
            report label_str & ": expected 0x" & to_hstring(to_unsigned(ex, 8)) &
                   ", got 0x" & to_hstring(key_alpha)
            severity error;
      end procedure;

      variable noise_exp : natural;
   begin
      -- 1. Negative K4 in [-128, -1] (K4(8 downto 7) = "11") must sign-extend.
      -- (prim - (-64)) * 128 / 256 = (100+64)/2 = 82, (20+64)/2 = 42, (0+64)/2 = 32
      set_mode1(SUB1_PRIM, SUB2_K4, MUL_PRIM_A, ADD_ZERO);
      set_rgb(settings_primcolor, 100, 20, 0, 128);
      settings_Convert.K4 <= to_signed(-64, 9);
      check_rgb("K4=-64", 82, 42, 32);

      -- Boundary K4 = -1 (0x1FF): (100 - (-1)) * 128 + 128 >> 8 = (101*128+128)>>8 = 51
      settings_Convert.K4 <= to_signed(-1, 9);
      check_rgb("K4=-1", 51, 11, 1);

      -- Boundary K4 = -128 (0x180): (100 - (-128)) * 128 + 128 >> 8 = 114
      settings_Convert.K4 <= to_signed(-128, 9);
      check_rgb("K4=-128", 114, 74, 64);

      -- 2. K4 in 0x100..0x17F (K4(8 downto 7) = "10") stays positive (+256..+383) per RDP CC quirk.
      -- K4 = 0x100 (-256 signed -> +256): (200 - 256) * 128 + 100*256 + 128 >> 8 = 72
      set_mode1(SUB1_PRIM, SUB2_K4, MUL_PRIM_A, ADD_ENV);
      set_rgb(settings_primcolor, 200, 180, 160, 128);
      set_env(settings_envcolor, 100, 100, 100);
      settings_Convert.K4 <= to_signed(-256, 9);
      check_rgb("K4=0x100(+256)", 72, 62, 52);

      -- 3. Positive K4 (0..255).
      set_mode1(SUB1_PRIM, SUB2_K4, MUL_PRIM_A, ADD_ZERO);
      set_rgb(settings_primcolor, 200, 120, 40, 128);
      settings_Convert.K4 <= to_signed(40, 9);
      check_rgb("K4=+40", 80, 40, 0);

      -- 4. Negative K5 in [-128, -1] must sign-extend.
      -- (prim - 0) * (-64) + env*256 + 128 >> 8:
      -- R: (128 * -64 + 100*256 + 128) >> 8 = 68
      -- G: (64  * -64 + 100*256 + 128) >> 8 = 84
      -- B: (0   * -64 + 100*256 + 128) >> 8 = 100
      set_mode1(SUB1_PRIM, SUB2_ZERO, MUL_K5, ADD_ENV);
      set_rgb(settings_primcolor, 128, 64, 0, 0);
      set_env(settings_envcolor, 100, 100, 100);
      settings_Convert.K5 <= to_signed(-64, 9);
      check_rgb("K5=-64", 68, 84, 100);

      -- 5. Negative K5 in [-256, -129] uses full 9-bit signed extension.
      -- K5 = -200: (64 * -200 + 100*256 + 128) >> 8 = 50
      set_rgb(settings_primcolor, 64, 32, 0, 0);
      settings_Convert.K5 <= to_signed(-200, 9);
      check_rgb("K5=-200", 50, 75, 100);

      -- 6. Positive K5.
      set_rgb(settings_primcolor, 100, 50, 0, 0);
      set_env(settings_envcolor, 20, 20, 20);
      settings_Convert.K5 <= to_signed(128, 9);
      check_rgb("K5=+128", 70, 45, 20);

      -- 7. Combined negative K4 and negative K5.
      -- (40 - (-24)) * (-128) + 100*256 + 128 >> 8 = 68
      set_mode1(SUB1_PRIM, SUB2_K4, MUL_K5, ADD_ENV);
      set_rgb(settings_primcolor, 40, 8, 0, 0);
      set_env(settings_envcolor, 100, 100, 100);
      settings_Convert.K4 <= to_signed(-24, 9);
      settings_Convert.K5 <= to_signed(-128, 9);
      check_rgb("K4=-24,K5=-128", 68, 84, 88);

      -- 8. Positive overflow saturates to 255 (cut in 256..383, bits 8..7 = "10").
      -- (256 - 0) * 255 + 100*256 + 128 >> 8 = 355 -> 255
      set_mode1(SUB1_ONE, SUB2_ZERO, MUL_ENV, ADD_PRIM);
      set_rgb(settings_primcolor, 100, 100, 100, 0);
      set_env(settings_envcolor, 255, 200, 128);
      check_rgb("overflow_clamp_255", 255, 255, 228);

      -- 9. Negative underflow clamps to 0 (cut in -128..-1, bits 8..7 = "11").
      -- (0 - 100) * 128 + 128 >> 8 = -50 -> 0
      set_mode1(SUB1_ZERO, SUB2_PRIM, MUL_ENV, ADD_ZERO);
      set_rgb(settings_primcolor, 100, 60, 20, 0);
      set_env(settings_envcolor, 128, 128, 128);
      check_rgb("underflow_clamp_0", 0, 0, 0);

      -- 10. Two-cycle mode: cycle 0 computes (prim - K4) * 128 >> 8, cycle 1 adds env.
      -- Cycle 0: (80 - (-40)) * 128 + 128 >> 8 = 60
      -- Cycle 1: (60 - 0) * 128 + 50*256 + 128 >> 8 = 80
      mode2 <= '1';
      settings_combineMode.combine_sub_a_R_0 <= SUB1_PRIM;
      settings_combineMode.combine_sub_b_R_0 <= SUB2_K4;
      settings_combineMode.combine_mul_R_0   <= MUL_PRIM_A;
      settings_combineMode.combine_add_R_0   <= ADD_ZERO;
      settings_combineMode.combine_sub_a_R_1 <= SUB1_COMBINED;
      settings_combineMode.combine_sub_b_R_1 <= SUB2_ZERO;
      settings_combineMode.combine_mul_R_1   <= MUL_PRIM_A;
      settings_combineMode.combine_add_R_1   <= ADD_ENV;
      set_rgb(settings_primcolor, 80, 40, 0, 128);
      set_env(settings_envcolor, 50, 50, 50);
      settings_Convert.K4 <= to_signed(-40, 9);

      step2   <= '1';
      trigger <= '0';
      tick;

      step2 <= '0';
      check_rgb("two_cycle_k4_feedback", 80, 70, 60);

      -- 11. 3-bit NOISE levels (0..7) with 9-bit combiner sign-extension for levels 6 (-96) and 7 (-32).
      -- (NOISE - 0) * PRIM(0x80) + ENV(0x40) maps levels 0..7 to 0x50..0xF0, 0x10, 0x30.
      set_mode1(SUB1_NOISE, SUB2_ZERO, MUL_PRIM, ADD_ENV);
      set_rgb(settings_primcolor, 16#80#, 16#80#, 16#80#, 16#FF#);
      set_env(settings_envcolor, 16#40#, 16#40#, 16#40#);
      for n in 0 to 7 loop
         random3   <= to_unsigned(n, 3);
         noise_exp := (16#50# + n * 16#20#) mod 256;
         check_rgb("noise_level_" & integer'image(n), noise_exp, noise_exp, noise_exp);
      end loop;

      -- 12. Chroma Key key_alpha computation: min_c(clamp((width_c << 4) - abs((PRIM - center) * scale + 0x80), 0, 255)).
      set_mode1(SUB1_PRIM, SUB2_CENTER, MUL_SCALE, ADD_ZERO);
      settings_KEYRGB.center_R <= to_unsigned(16#80#, 8);
      settings_KEYRGB.center_G <= to_unsigned(16#80#, 8);
      settings_KEYRGB.center_B <= to_unsigned(16#80#, 8);
      settings_KEYRGB.scale_R  <= to_unsigned(16#10#, 8);
      settings_KEYRGB.scale_G  <= to_unsigned(16#10#, 8);
      settings_KEYRGB.scale_B  <= to_unsigned(16#10#, 8);
      settings_KEYRGB.width_R  <= to_unsigned(16#016#, 12);
      settings_KEYRGB.width_G  <= to_unsigned(16#016#, 12);
      settings_KEYRGB.width_B  <= to_unsigned(16#016#, 12);

      -- Exact center (diff=0) -> 352 - 128 = 224 (0xE0)
      check_key_alpha("chroma_key center", 16#80#, 16#80#, 16#80#, 16#E0#);
      -- Positive distance on R (diff=+6) -> 352 - (96 + 128) = 128 (0x80)
      check_key_alpha("chroma_key pos_diff", 16#86#, 16#80#, 16#80#, 16#80#);
      -- Negative distance on G (diff=-20) -> 352 - abs(-20*16 + 128) = 160 (0xA0)
      check_key_alpha("chroma_key neg_diff_min_G", 16#80#, 16#6C#, 16#82#, 16#A0#);
      -- Large distance on B (diff=+64) -> clamped to 0x00
      check_key_alpha("chroma_key clamp_zero", 16#80#, 16#80#, 16#C0#, 16#00#);
      -- Large width (0x100 << 4 = 4096) clamps to 0xFF
      settings_KEYRGB.width_R <= to_unsigned(16#100#, 12);
      settings_KEYRGB.width_G <= to_unsigned(16#100#, 12);
      settings_KEYRGB.width_B <= to_unsigned(16#100#, 12);
      check_key_alpha("chroma_key clamp_255", 16#80#, 16#80#, 16#80#, 16#FF#);

      report "tb_rdp_combine_color PASSED";
      wait;
   end process;

end architecture sim;
