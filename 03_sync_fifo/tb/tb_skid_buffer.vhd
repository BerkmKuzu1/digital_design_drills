-- tb_skid_buffer: plain VHDL self-checking testbench for skid_buffer.
--
-- Source sends the numbers 0, 1, 2, ... (following the valid/ready rules:
-- once s_valid is high it stays high with the same data until accepted).
-- Sink checks it receives 0, 1, 2, ... : nothing lost, nothing doubled.
--
-- Valid/ready rates change in phases of PHASE_LEN cycles:
--   0: heavy backpressure    (source busy, sink often not ready)
--   1: light backpressure
--   2: medium
--   3: full speed            (s_valid = m_ready = '1' all the time)
--      -> after the pipeline fills, one word per cycle must come out
--
-- Checked every cycle:
--   - data and order (scoreboard)
--   - protocol: while m_valid = '1' and m_ready = '0', m_valid and m_data
--     must not change until the word is taken
--   - registered s_ready: we change m_ready (and s_valid) on the falling
--     edge, wait 1 ps, and s_ready must still have its old value. A
--     combinational path m_ready -> s_ready would make it change here.
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the DUT acts on the RISING edge.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_skid_buffer is
    generic (
        G_N_CYCLES : positive := 20000;
        G_SEED     : positive := 1
    );
end entity;

architecture sim of tb_skid_buffer is
    constant DW         : positive := 16;
    constant CLK_PERIOD : time     := 10 ns;
    constant PHASE_LEN  : positive := 250;
    constant WARMUP     : positive := 3;  -- cycles at the start of phase 3 before
                                          -- we demand one word per cycle

    constant DRAIN      : positive := 10; -- cycles at the end to empty the buffer

    -- phases 0-3 as described above, 4 = drain at the end
    type prob_t is array (0 to 4) of real;
    constant S_PROB : prob_t := (0.9, 0.5, 0.7, 1.0, 0.0);  -- chance the source offers a word
    constant M_PROB : prob_t := (0.3, 0.9, 0.5, 1.0, 1.0);  -- chance the sink is ready

    signal clk     : std_logic := '0';
    signal rst     : std_logic := '1';
    signal s_valid : std_logic := '0';
    signal s_ready : std_logic;
    signal s_data  : std_logic_vector(DW-1 downto 0) := (others => '0');
    signal m_valid : std_logic;
    signal m_ready : std_logic := '0';
    signal m_data  : std_logic_vector(DW-1 downto 0);

    signal done : boolean := false;

    function word(n : natural) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(n mod 2**DW, DW));
    end function;
begin
    clk <= not clk after CLK_PERIOD / 2 when not done;

    dut : entity work.skid_buffer
        generic map (G_DATA_W => DW)
        port map (
            clk => clk, rst => rst,
            s_valid => s_valid, s_ready => s_ready, s_data => s_data,
            m_valid => m_valid, m_ready => m_ready, m_data => m_data);

    stim : process
        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 99;
        variable rnd   : real;
        variable ph    : natural;

        variable sent, got : natural := 0;           -- words accepted at the input / output
        variable s_fire, m_fire : boolean := false;  -- transfers on the coming rising edge
        variable stalled    : boolean := false;      -- last cycle: m_valid = '1', m_ready = '0'
        variable stall_data : std_logic_vector(DW-1 downto 0);
        variable ready_before : std_logic;           -- s_ready right at the falling edge
        variable m_ready_new  : std_logic;
        variable fast_cycles  : natural := 0;

        -- coverage counters
        variable cov_backpressure : natural := 0;  -- m_valid = '1' and m_ready = '0'
        variable cov_skid_full    : natural := 0;  -- s_ready = '0' (skid register in use)
        variable cov_skid_drain   : natural := 0;  -- skid word moves up (s_ready = '0', m_ready = '1')
        variable cov_ready_toggle : natural := 0;  -- m_ready changed while m_valid = 1 (where a comb. path would show)
    begin
        -- Reset for a few cycles (source keeps s_valid low, as the rules say).
        for i in 1 to 3 loop
            wait until falling_edge(clk);
        end loop;
        rst <= '0';

        -- The last DRAIN cycles: no new words, sink always ready, so
        -- everything still inside must come out.
        for cycle in 0 to G_N_CYCLES + DRAIN - 1 loop
            wait until falling_edge(clk);
            if cycle < G_N_CYCLES then
                ph := (cycle / PHASE_LEN) mod 4;
            else
                ph := 4;
            end if;

            -- 1. Protocol: a stalled word must stay put until it is taken.
            if stalled then
                assert m_valid = '1' and m_data = stall_data
                    report "PROTOCOL: m_valid/m_data changed while stalled (cycle "
                         & integer'image(cycle) & ")"
                    severity failure;
            end if;

            -- 2. Drive new inputs.
            ready_before := s_ready;

            if s_valid = '1' and not s_fire then
                null;  -- last offer not taken yet: keep s_valid and s_data (valid/ready rule)
            else
                uniform(seed1, seed2, rnd);
                if rnd < S_PROB(ph) then
                    s_valid <= '1';
                    s_data  <= word(sent);
                else
                    s_valid <= '0';
                    s_data  <= x"DEAD";  -- garbage: must never come out
                end if;
            end if;

            uniform(seed1, seed2, rnd);
            m_ready_new := '1' when rnd < M_PROB(ph) else '0';
            if m_ready_new /= m_ready and m_valid = '1' then
                cov_ready_toggle := cov_ready_toggle + 1;
            end if;
            m_ready <= m_ready_new;

            -- 3. Registered s_ready: let the new inputs settle (1 ps, no
            --    clock edge in between). s_ready must not have moved.
            wait for 1 ps;
            assert s_ready = ready_before
                report "COMBINATIONAL: s_ready changed from " & std_logic'image(ready_before)
                     & " to " & std_logic'image(s_ready)
                     & " without a clock edge (cycle " & integer'image(cycle) & ")"
                severity failure;

            -- 4. What happens on the coming rising edge?
            s_fire := s_valid = '1' and s_ready = '1';
            m_fire := m_valid = '1' and m_ready = '1';
            if s_fire then
                sent := sent + 1;
            end if;
            if m_fire then
                assert m_data = word(got)
                    report "DATA MISMATCH at word " & integer'image(got)
                         & ": got 0x" & to_hstring(m_data)
                         & ", expected 0x" & to_hstring(word(got))
                    severity failure;
                got := got + 1;
            end if;
            stalled    := m_valid = '1' and m_ready = '0';
            stall_data := m_data;

            -- 5. Full speed phase: after warm-up, a word in AND out every cycle.
            if ph = 3 and cycle mod PHASE_LEN >= WARMUP then
                assert s_fire and m_fire
                    report "THROUGHPUT: no transfer in full-speed cycle " & integer'image(cycle)
                         & " (s_fire " & boolean'image(s_fire)
                         & ", m_fire " & boolean'image(m_fire) & ")"
                    severity failure;
                fast_cycles := fast_cycles + 1;
            end if;

            -- coverage
            if stalled then cov_backpressure := cov_backpressure + 1; end if;
            if s_ready = '0' then cov_skid_full := cov_skid_full + 1; end if;
            if s_ready = '0' and m_ready = '1' then cov_skid_drain := cov_skid_drain + 1; end if;

            -- Two registers: at most 2 words can be inside.
            assert sent <= got + 2
                report "more than 2 words inside the skid buffer" severity failure;
        end loop;

        -- After draining: empty, and every accepted word came out exactly once.
        wait until falling_edge(clk);
        assert m_valid = '0' and s_valid = '0'
            report "not empty after draining (duplicate word?)" severity failure;
        assert got = sent
            report "lost words: sent " & integer'image(sent) & ", got " & integer'image(got)
            severity failure;

        -- Coverage: a test that never hit these cases proves little.
        assert cov_backpressure > 0 report "coverage: never saw backpressure" severity failure;
        assert cov_skid_full > 0    report "coverage: skid register never used" severity failure;
        assert cov_skid_drain > 0   report "coverage: skid register never drained" severity failure;
        assert cov_ready_toggle > 0 report "coverage: m_ready never toggled while m_valid = 1" severity failure;
        assert fast_cycles > 0      report "coverage: no full-speed cycles" severity failure;

        report "PASS: skid_buffer seed " & integer'image(G_SEED)
             & " | " & integer'image(got) & " words in order"
             & " | backpressure " & integer'image(cov_backpressure)
             & " | skid full " & integer'image(cov_skid_full)
             & " | skid drained " & integer'image(cov_skid_drain)
             & " | m_ready toggles while m_valid=1 " & integer'image(cov_ready_toggle)
             & " | full-speed cycles at 1 word/cycle " & integer'image(fast_cycles);
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    -- If something gets stuck, fail instead of running forever.
    watchdog : process
    begin
        wait for (G_N_CYCLES + 1000) * CLK_PERIOD;
        assert done report "TIMEOUT: testbench did not finish" severity failure;
        wait;
    end process;
end architecture;
