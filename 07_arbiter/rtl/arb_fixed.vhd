-- arb_fixed: fixed-priority arbiter (see ../spec.md)
--
-- Many requesters, one shared resource. Every requester whose req bit is '1'
-- wants the resource; at most one of them gets gnt = '1'. The rule never
-- changes: the LOWEST index wins. Purely combinational: no clock, no state.
--
--   req = 0110  ->  gnt = 0010   (requester 1 beats requester 2)
--   req = 1000  ->  gnt = 1000
--   req = 0000  ->  gnt = 0000   (nobody asks, nobody gets it)
--
-- The spec also explains the one-line formula  gnt = req and (not req + 1).
-- It computes the same thing; the loop below is easier to read, so the RTL
-- uses the loop and the VHDL testbench uses the formula as its reference.

library ieee;
use ieee.std_logic_1164.all;

entity arb_fixed is
    generic (
        G_N : positive := 4  -- number of requesters
    );
    port (
        req : in  std_logic_vector(G_N-1 downto 0);  -- req(i) = '1': requester i wants the resource
        gnt : out std_logic_vector(G_N-1 downto 0)   -- one-hot grant, or all zeros when req = 0
    );
end entity;

architecture rtl of arb_fixed is
begin
    pick_lowest : process (req)
    begin
        gnt <= (others => '0');  -- default: nobody gets it

        -- Walk from index 0 upwards. The first request we meet wins.
        for i in 0 to G_N-1 loop
            if req(i) = '1' then
                gnt(i) <= '1';
                exit;  -- stop here: every requester above i loses
            end if;
        end loop;
    end process;
end architecture;
