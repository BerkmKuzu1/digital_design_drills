-- arb_rr: round-robin arbiter (see ../spec.md)
--
-- Idea in one sentence: remember who won last time, and give the highest
-- priority to the requester right AFTER that one (wrapping around at G_N-1).
--
-- Example, G_N = 4, everybody requesting all the time:
--   winners 0, 1, 2, 3, 0, 1, ...   (nobody can be skipped forever)
--
-- How the rotation is built from two plain fixed-priority arbiters:
--   mask       = '1' for every index ABOVE the last winner
--   req_masked = req and mask         -> the requesters that come "next"
--   if req_masked /= 0 : the lowest index in req_masked wins
--   else               : nobody is above the last winner, so wrap around:
--                        the lowest index in req wins
--
-- gnt is combinational: it answers req in the SAME cycle. Only the "last
-- winner" pointer is a register; it moves at the rising edge after a grant.
--
-- hold: while hold = '1', the requester that was granted in the previous cycle
-- keeps the grant (as long as it still requests). Use it for transfers that
-- take several cycles. Tie it to '0' if you do not need it.

library ieee;
use ieee.std_logic_1164.all;

entity arb_rr is
    generic (
        G_N : positive := 4  -- number of requesters
    );
    port (
        clk  : in  std_logic;
        rst  : in  std_logic;                         -- active high, synchronous
        req  : in  std_logic_vector(G_N-1 downto 0);  -- req(i) = '1': requester i wants the resource
        hold : in  std_logic;                         -- '1': keep last cycle's grant
        gnt  : out std_logic_vector(G_N-1 downto 0)   -- one-hot grant, or all zeros when req = 0
    );
end entity;

architecture rtl of arb_rr is
    constant ZERO : std_logic_vector(G_N-1 downto 0) := (others => '0');

    -- State (the only registers in this design).
    -- After reset last = G_N-1, so requester 0 has the highest priority.
    signal last    : natural range 0 to G_N-1 := G_N-1;  -- index of the last winner
    signal had_gnt : std_logic := '0';                    -- '1': somebody was granted last cycle

    signal mask       : std_logic_vector(G_N-1 downto 0);
    signal req_masked : std_logic_vector(G_N-1 downto 0);
    signal gnt_masked : std_logic_vector(G_N-1 downto 0);  -- winner among the requesters after `last`
    signal gnt_plain  : std_logic_vector(G_N-1 downto 0);  -- winner when we wrap around
    signal gnt_i      : std_logic_vector(G_N-1 downto 0);
begin
    -- mask(i) = '1' for every requester that comes after the last winner.
    make_mask : process (last)
    begin
        for i in 0 to G_N-1 loop
            if i > last then
                mask(i) <= '1';
            else
                mask(i) <= '0';
            end if;
        end loop;
    end process;

    req_masked <= req and mask;

    -- Two fixed-priority arbiters (lowest index wins), from the same drill.
    masked_arb : entity work.arb_fixed
        generic map (G_N => G_N)
        port map (req => req_masked, gnt => gnt_masked);

    plain_arb : entity work.arb_fixed
        generic map (G_N => G_N)
        port map (req => req, gnt => gnt_plain);

    decide : process (all)
    begin
        if hold = '1' and had_gnt = '1' and req(last) = '1' then
            -- Locked: last cycle's winner keeps the resource. It must still be
            -- requesting; if it dropped req, we arbitrate normally instead.
            gnt_i       <= ZERO;
            gnt_i(last) <= '1';
        elsif req_masked /= ZERO then
            -- Somebody after the last winner wants it: the nearest one wins.
            gnt_i <= gnt_masked;
        else
            -- Nobody after the last winner: wrap around to the bottom.
            -- (If req = 0 this gives gnt = 0, which is what we want.)
            gnt_i <= gnt_plain;
        end if;
    end process;

    gnt <= gnt_i;

    -- Remember the winner. If nobody was granted, keep the old pointer:
    -- the priority order only moves when somebody actually got the resource.
    pointer : process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                last    <= G_N-1;
                had_gnt <= '0';
            else
                had_gnt <= '0';
                for i in 0 to G_N-1 loop
                    if gnt_i(i) = '1' then
                        last    <= i;
                        had_gnt <= '1';
                    end if;
                end loop;
            end if;
        end if;
    end process;
end architecture;
