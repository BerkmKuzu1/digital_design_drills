-- tb_arb_fixed: plain VHDL self-checking testbench for arb_fixed.
--
-- arb_fixed is combinational and has only 2**G_N possible inputs, so we
-- simply try ALL of them. The expected grant is computed with the formula
--     gnt = req and (not req + 1)        ("keep only the lowest '1' bit")
-- which is a different method from the loop in the RTL. If both agree on
-- every input, the RTL is right.
--
-- No clock here, so nothing can hang: the stimulus process just ends.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_arb_fixed is
    generic (
        G_N : positive := 4
    );
end entity;

architecture sim of tb_arb_fixed is
    subtype vec_t is std_logic_vector(G_N-1 downto 0);

    signal req : vec_t := (others => '0');
    signal gnt : vec_t;

    -- Reference: two's complement trick. not req + 1 = -req. Adding 1 turns the
    -- trailing zeros of (not req) into zeros and the first zero into a one;
    -- AND-ing with req keeps exactly that one bit: the lowest request.
    function lowest_bit(r : vec_t) return vec_t is
    begin
        return r and std_logic_vector(unsigned(not r) + 1);
    end function;
begin
    dut : entity work.arb_fixed
        generic map (G_N => G_N)
        port map (req => req, gnt => gnt);

    stim : process
        variable expected : vec_t;
    begin
        for value in 0 to 2**G_N - 1 loop
            req <= std_logic_vector(to_unsigned(value, G_N));
            wait for 1 ns;  -- combinational: let it settle
            expected := lowest_bit(req);
            assert gnt = expected
                report "req = " & to_string(req) & ": got gnt = " & to_string(gnt)
                     & ", expected " & to_string(expected)
                severity failure;
        end loop;

        report "PASS: arb_fixed G_N=" & integer'image(G_N)
             & " | all " & integer'image(2**G_N) & " request patterns checked";
        wait;
    end process;
end architecture;
