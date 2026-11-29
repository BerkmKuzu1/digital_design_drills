-- tb_arb_rr: plain VHDL self-checking testbench for arb_rr.
--
-- Every cycle the testbench
--   1. drives req and hold on the FALLING edge,
--   2. waits a quarter period (gnt is combinational, let it settle),
--   3. compares gnt with a reference model of the exact round-robin order,
--   4. checks the guarantees on their own (one grant at most, only to a
--      requester, nobody refused while idle, fairness bound),
--   5. updates the model the way the DUT will update at the next RISING edge.
--
-- Test sequence:
--   a. everybody requests: grants must rotate 0, 1, ..., G_N-1, 0, ...
--   b. one requester at a time: it gets the grant at once, every cycle
--   c. hold: the winner keeps the grant; when it drops req the grant moves on
--   d. random traffic in 4 phases (sparse, dense, "sticky" masters)
--   Coverage asserts at the end make sure the interesting cases happened.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_arb_rr is
    generic (
        G_N      : positive := 4;
        G_CYCLES : positive := 4000;  -- random cycles (phase d)
        G_SEED   : positive := 1
    );
end entity;

architecture sim of tb_arb_rr is
    constant PERIOD : time    := 10 ns;
    constant NONE   : integer := -1;  -- "nobody granted"

    subtype vec_t is std_logic_vector(G_N-1 downto 0);
    constant ZERO     : vec_t := (others => '0');
    constant ALL_ONES : vec_t := (others => '1');

    type count_t is array (0 to G_N-1) of natural;

    -- Random phases: chance that a requester asks, and whether masters are
    -- "sticky" (keep asking until they get the grant, like a real bus master).
    type real_arr_t is array (0 to 3) of real;
    type bool_arr_t is array (0 to 3) of boolean;
    constant DENSITY   : real_arr_t := (0.2, 0.6, 0.3, 0.9);
    constant STICKY    : bool_arr_t := (false, false, true, true);
    constant HOLD_PROB : real       := 0.25;

    signal clk  : std_logic := '0';
    signal rst  : std_logic := '1';
    signal req  : vec_t     := (others => '0');
    signal hold : std_logic := '0';
    signal gnt  : vec_t;
    signal done : boolean   := false;

    function onehot(i : integer) return vec_t is
        variable v : vec_t := ZERO;
    begin
        if i /= NONE then
            v(i) := '1';
        end if;
        return v;
    end function;

    function count_ones(v : vec_t) return natural is
        variable n : natural := 0;
    begin
        for i in v'range loop
            if v(i) = '1' then
                n := n + 1;
            end if;
        end loop;
        return n;
    end function;
begin
    clk <= not clk after PERIOD / 2 when not done;

    dut : entity work.arb_rr
        generic map (G_N => G_N)
        port map (clk => clk, rst => rst, req => req, hold => hold, gnt => gnt);

    stim : process
        -- Reference model: a copy of the DUT's two registers.
        variable m_last : natural range 0 to G_N-1 := G_N-1;
        variable m_had  : boolean := false;

        -- Fairness: grants given to OTHERS while requester i keeps waiting.
        variable waited     : count_t := (others => 0);
        variable max_waited : natural := 0;

        -- Coverage counters
        variable granted        : count_t := (others => 0);
        variable wraps          : natural := 0;  -- winner index below the previous winner
        variable all_req        : natural := 0;  -- cycles with every requester asking
        variable held_contested : natural := 0;  -- hold kept the grant while others waited
        variable checked        : natural := 0;

        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 7;
        variable rnd   : real;
        variable r     : vec_t;
        variable h     : std_logic;
        variable ph    : natural;

        -- Who SHOULD win this cycle? Written as a plain loop with "mod", a
        -- different method from the masks in the RTL.
        impure function model_pick(rq : vec_t; hd : std_logic) return integer is
            variable idx : natural;
        begin
            if hd = '1' and m_had and rq(m_last) = '1' then
                return m_last;  -- locked: last winner keeps it
            end if;
            for k in 1 to G_N loop  -- start right after the last winner
                idx := (m_last + k) mod G_N;
                if rq(idx) = '1' then
                    return idx;
                end if;
            end loop;
            return NONE;
        end function;

        -- One clock cycle: drive, check, update the model.
        procedure do_cycle(rq : vec_t; hd : std_logic) is
            variable exp    : integer;
            variable is_new : boolean;  -- a new grant (not one kept by hold)
        begin
            wait until falling_edge(clk);
            req  <= rq;
            hold <= hd;
            wait for PERIOD / 4;

            -- 1. exact order
            exp := model_pick(rq, hd);
            assert gnt = onehot(exp)
                report "req=" & to_string(rq) & " hold=" & std_logic'image(hd)
                     & " last=" & integer'image(m_last)
                     & ": got gnt=" & to_string(gnt) & ", expected " & to_string(onehot(exp))
                severity failure;

            -- 2. the guarantees, checked on their own
            assert count_ones(gnt) <= 1
                report "two grants at once: gnt=" & to_string(gnt) severity failure;
            assert (gnt and not rq) = ZERO
                report "grant to a requester that is not asking: req=" & to_string(rq)
                     & " gnt=" & to_string(gnt) severity failure;
            assert rq = ZERO or gnt /= ZERO
                report "nobody granted although req=" & to_string(rq) severity failure;

            -- 3. fairness: count new grants to others while i waits
            is_new := exp /= NONE and not (hd = '1' and m_had and exp = m_last);
            for i in 0 to G_N-1 loop
                if rq(i) = '1' and gnt(i) = '0' then
                    if is_new then
                        waited(i) := waited(i) + 1;
                    end if;
                    assert waited(i) <= G_N-1
                        report "fairness: requester " & integer'image(i) & " saw "
                             & integer'image(waited(i)) & " grants to others" severity failure;
                    if waited(i) > max_waited then
                        max_waited := waited(i);
                    end if;
                else
                    waited(i) := 0;
                end if;
            end loop;

            -- 4. coverage
            if exp /= NONE then
                granted(exp) := granted(exp) + 1;
                if is_new and m_had and exp < m_last then
                    wraps := wraps + 1;
                end if;
                if not is_new and (rq and not onehot(exp)) /= ZERO then
                    held_contested := held_contested + 1;
                end if;
            end if;
            if rq = ALL_ONES then
                all_req := all_req + 1;
            end if;
            checked := checked + 1;

            -- 5. what the DUT does at the next rising edge
            if exp /= NONE then
                m_last := exp;
                m_had  := true;
            else
                m_had  := false;
            end if;
        end procedure;

        procedure do_reset is
        begin
            wait until falling_edge(clk);
            rst  <= '1';
            req  <= ZERO;
            hold <= '0';
            wait until falling_edge(clk);
            wait until falling_edge(clk);
            rst  <= '0';
            m_last := G_N-1;
            m_had  := false;
            waited := (others => 0);
        end procedure;
    begin
        do_reset;

        -- a. everybody requests: strict rotation 0, 1, ..., G_N-1, 0, ...
        for k in 0 to 3*G_N - 1 loop
            do_cycle(ALL_ONES, '0');
            assert gnt = onehot(k mod G_N)
                report "rotation: cycle " & integer'image(k) & " gnt=" & to_string(gnt)
                severity failure;
        end loop;

        -- b. one requester at a time: granted at once, every cycle
        for i in 0 to G_N-1 loop
            for k in 1 to 3 loop
                do_cycle(onehot(i), '0');
                assert gnt = onehot(i)
                    report "single requester " & integer'image(i) & " not granted" severity failure;
            end loop;
        end loop;

        -- c. hold, then the holder drops its request
        do_reset;
        do_cycle(ALL_ONES, '0');  -- requester 0 wins (first after reset)
        for k in 1 to 5 loop
            do_cycle(ALL_ONES, '1');
            assert gnt = onehot(0) report "hold: requester 0 lost the grant" severity failure;
        end loop;
        -- 0 drops its request while hold is still '1': the grant must move on at once
        do_cycle(ALL_ONES and not onehot(0), '1');
        if G_N > 1 then
            assert gnt = onehot(1) report "drop while held: grant did not move to 1" severity failure;
        else
            assert gnt = ZERO report "drop while held: grant not released" severity failure;
        end if;
        -- hold with nobody granted in the previous cycle changes nothing
        do_cycle(ZERO, '1');
        do_cycle(onehot(G_N-1), '1');
        assert gnt = onehot(G_N-1) report "hold after an idle cycle blocked a new grant" severity failure;

        -- d. random traffic
        do_reset;
        r := ZERO;
        for k in 0 to G_CYCLES - 1 loop
            ph := (k * 4) / G_CYCLES;
            for i in 0 to G_N-1 loop
                uniform(seed1, seed2, rnd);
                if STICKY(ph) then
                    -- keep asking until granted, then maybe ask again
                    if gnt(i) = '1' then
                        r(i) := '0';
                    end if;
                    if rnd < DENSITY(ph) then
                        r(i) := '1';
                    end if;
                else
                    if rnd < DENSITY(ph) then r(i) := '1'; else r(i) := '0'; end if;
                end if;
            end loop;
            uniform(seed1, seed2, rnd);
            if rnd < HOLD_PROB then h := '1'; else h := '0'; end if;
            do_cycle(r, h);
        end loop;

        -- Coverage: fail if an important case never happened.
        for i in 0 to G_N-1 loop
            assert granted(i) > 0
                report "coverage: requester " & integer'image(i) & " was never granted" severity failure;
        end loop;
        assert all_req > 0 report "coverage: never saw all requesters at once" severity failure;
        if G_N > 1 then
            assert wraps > 0 report "coverage: the pointer never wrapped around" severity failure;
            assert held_contested > 0 report "coverage: hold never kept a contested grant" severity failure;
        end if;
        assert max_waited = G_N-1
            report "coverage: the worst-case wait (" & integer'image(G_N-1)
                 & " grants to others) never happened" severity failure;

        report "PASS: arb_rr G_N=" & integer'image(G_N)
             & " | " & integer'image(checked) & " cycles checked"
             & " | wraps " & integer'image(wraps)
             & " | all-request cycles " & integer'image(all_req)
             & " | contested holds " & integer'image(held_contested)
             & " | worst wait " & integer'image(max_waited) & " grants";
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    -- If something gets stuck, fail instead of running forever.
    watchdog : process
    begin
        wait for (G_CYCLES + 100 * G_N + 100) * 2 * PERIOD;
        assert done report "TIMEOUT: testbench got stuck" severity failure;
        wait;
    end process;
end architecture;
