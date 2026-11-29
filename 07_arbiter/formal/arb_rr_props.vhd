-- arb_rr_props: formal properties of arb_rr, proven with SymbiYosys (arb_rr.sby).
--
-- The solver drives clk, rst, req and hold with EVERY possible sequence, so a
-- proof here covers cases no random test would ever hit.
--
-- What we prove (for every cycle, every input sequence):
--   P1  gnt is one-hot or zero                       (never two grants)
--   P2  gnt is a subset of req                       (only requesters get it)
--   P3  req /= 0  ->  gnt /= 0                       (work-conserving)
--   P4  hold = '1' and last cycle's winner still requests -> it keeps gnt
--   P5  fairness: while requester i keeps waiting, at most G_N-1 NEW grants
--       go to others (a grant kept by hold is not new)
--   P6  no starvation in cycles: with hold low, a requester that keeps req
--       high is granted within G_N cycles
--
-- Why there is a helper property (H):
--   "mode prove" uses induction: "if the properties held for the last k
--   cycles, they hold in the next one". The solver may start that argument
--   from ANY state, also one the arbiter can never reach, e.g. "requester i
--   already saw G_N-1 grants to others, but the pointer still sits right on
--   i". From such a state P5 really breaks, and holding the bus with hold can
--   stretch it for any number of cycles, so no k is long enough. H states
--   the reason P5 is true: every grant to someone else moves the pointer
--   closer to i, so  waited(i) + distance(pointer, i) <= G_N.  With H the
--   induction works.

library ieee;
use ieee.std_logic_1164.all;

entity arb_rr_props is
    generic (
        G_N : positive := 4
    );
    port (
        clk  : in std_logic;
        rst  : in std_logic;
        req  : in std_logic_vector(G_N-1 downto 0);
        hold : in std_logic
    );
end entity;

architecture formal of arb_rr_props is
    subtype vec_t is std_logic_vector(G_N-1 downto 0);
    constant ZERO     : vec_t := (others => '0');
    constant ALL_ONES : vec_t := (others => '1');

    type count_t is array (0 to G_N-1) of natural range 0 to G_N;

    signal gnt      : vec_t;
    signal gnt_prev : vec_t := ZERO;                      -- gnt one cycle ago
    signal last_w   : natural range 0 to G_N-1 := G_N-1;  -- last winner, seen from outside
    signal new_gnt  : boolean;                            -- a new grant (not kept by hold)
    signal waited   : count_t := (others => 0);           -- new grants to others while i waits
    signal wait_cyc : count_t := (others => 0);           -- cycles i waits with hold low

    function is_onehot0(v : vec_t) return boolean is
        variable n : natural := 0;
    begin
        for i in v'range loop
            if v(i) = '1' then
                n := n + 1;
            end if;
        end loop;
        return n <= 1;
    end function;

    -- Steps forward (0 -> 1 -> ... -> G_N-1 -> 0) from `winner` to `target`:
    -- 1 .. G_N. After `winner` won, `target` is the dist-th in the priority order.
    function dist(winner, target : natural) return natural is
    begin
        if target > winner then
            return target - winner;
        else
            return target - winner + G_N;
        end if;
    end function;
begin
    dut : entity work.arb_rr
        generic map (G_N => G_N)
        port map (clk => clk, rst => rst, req => req, hold => hold, gnt => gnt);

    new_gnt <= gnt /= ZERO and not (hold = '1' and gnt = gnt_prev);

    -- Bookkeeping for the fairness properties. Same reset as the DUT.
    track : process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                gnt_prev <= ZERO;
                last_w   <= G_N-1;
                waited   <= (others => 0);
                wait_cyc <= (others => 0);
            else
                gnt_prev <= gnt;
                for i in 0 to G_N-1 loop
                    if gnt(i) = '1' then
                        last_w <= i;
                    end if;

                    if req(i) = '1' and gnt(i) = '0' then
                        -- i is waiting
                        if new_gnt and waited(i) < G_N then
                            waited(i) <= waited(i) + 1;
                        end if;
                        if hold = '1' then
                            wait_cyc(i) <= 0;  -- P6 only counts cycles without hold
                        elsif wait_cyc(i) < G_N then
                            wait_cyc(i) <= wait_cyc(i) + 1;
                        end if;
                    else
                        -- i got the grant, or stopped asking: start again
                        waited(i)   <= 0;
                        wait_cyc(i) <= 0;
                    end if;
                end loop;
            end if;
        end if;
    end process;

    default clock is rising_edge(clk);

    p1_onehot0 : assert always is_onehot0(gnt);
    p2_subset  : assert always (gnt and not req) = ZERO;
    p3_work    : assert always (req /= ZERO) -> (gnt /= ZERO);
    p4_hold    : assert always (hold = '1' and (gnt_prev and req) /= ZERO) -> (gnt = gnt_prev);

    g_fair : for i in 0 to G_N-1 generate
        p5_fair    : assert always waited(i) <= G_N-1;
        p6_starve  : assert always wait_cyc(i) <= G_N-1;
        h_distance : assert always waited(i) + dist(last_w, i) <= G_N;

        -- Show that the bound is tight: some requester really waits G_N-1 grants.
        c_worst    : cover {waited(i) = G_N-1};
    end generate;

    c_all_req : cover {req = ALL_ONES};
end architecture;
