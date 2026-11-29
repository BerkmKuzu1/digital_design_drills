-- tb_async_fifo: plain VHDL self-checking testbench for async_fifo.
--
-- Writer sends the numbers 0, 1, 2, ... at a random rate.
-- Reader checks it gets 0, 1, 2, ... in the same order.
-- Rates change in phases so the FIFO goes both full and empty:
--   phase 0: fast write, slow read  -> fills up
--   phase 1: slow write, fast read  -> drains
--   phase 2: both medium
-- Both sides take the phase from the simulation time (now), so the phases
-- line up even when the two clocks are very different.
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the FIFO acts on the RISING edge. So there are no races.
--
-- Run:  make vhdl   (in this folder)
--
-- The pointer-crossing (CDC) check lives only in the cocotb testbench: it
-- needs the FIFO's internal signals, and VHDL-2008 external names
-- (<< signal ... >>) crash the GHDL 7.0-dev build we use.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_async_fifo is
    generic (
        G_WR_PERIOD_PS : positive := 10000;  -- 100 MHz
        G_RD_PERIOD_PS : positive := 13700;  -- ~73 MHz, not a multiple of the write clock
        G_N_WORDS      : positive := 2000
    );
end entity;

architecture sim of tb_async_fifo is
    constant DW : positive := 8;
    constant AW : positive := 3;  -- depth 8: small, so full happens often

    constant WR_PERIOD : time := G_WR_PERIOD_PS * 1 ps;
    constant RD_PERIOD : time := G_RD_PERIOD_PS * 1 ps;

    type prob_t is array (0 to 2) of real;
    constant WR_PROB : prob_t := (0.9, 0.05, 0.5);  -- chance to write in each phase
    constant RD_PROB : prob_t := (0.05, 0.9, 0.5);  -- chance to read in each phase

    -- each phase lasts 200 cycles of the slower clock
    function max_t(a, b : time) return time is
    begin
        if a > b then return a; else return b; end if;
    end function;
    constant PHASE_LEN : time := 200 * max_t(WR_PERIOD, RD_PERIOD);

    impure function phase return natural is
    begin
        return (now / PHASE_LEN) mod 3;
    end function;

    signal wr_clk, rd_clk  : std_logic := '0';
    signal wr_rst, rd_rst  : std_logic := '1';
    signal wr_en, rd_en    : std_logic := '0';
    signal wr_data, rd_data: std_logic_vector(DW-1 downto 0) := (others => '0');
    signal full, empty     : std_logic;

    signal done        : boolean := false;
    signal full_cycles : natural := 0;  -- how many wr_clk cycles we saw full = '1'

    function word(n : natural) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(n mod 2**DW, DW));
    end function;
begin
    wr_clk <= not wr_clk after WR_PERIOD / 2 when not done;
    rd_clk <= not rd_clk after RD_PERIOD / 2 when not done;

    dut : entity work.async_fifo
        generic map (G_DATA_W => DW, G_ADDR_W => AW)
        port map (
            wr_clk => wr_clk, wr_rst => wr_rst, wr_en => wr_en, wr_data => wr_data, full  => full,
            rd_clk => rd_clk, rd_rst => rd_rst, rd_en => rd_en, rd_data => rd_data, empty => empty);

    -- Both resets together, long enough for the pointer synchronizers to fill with zeros.
    reset : process
    begin
        wait for 10 * WR_PERIOD + 10 * RD_PERIOD;
        wr_rst <= '0';
        rd_rst <= '0';
        wait;
    end process;

    writer : process
        variable seed1 : positive := 11;
        variable seed2 : positive := 22;
        variable rnd   : real;
        variable sent  : natural := 0;  -- words the FIFO has accepted (or will, at the next edge)
        variable tries_when_full : natural := 0;
    begin
        wait until wr_rst = '0';
        while sent < G_N_WORDS loop
            wait until falling_edge(wr_clk);
            if full = '1' then
                full_cycles <= full_cycles + 1;
            end if;

            uniform(seed1, seed2, rnd);
            if rnd < WR_PROB(phase) then
                wr_en <= '1';
                if full = '0' then
                    -- full can only change on a rising edge, so this write
                    -- WILL be accepted at the next rising edge.
                    wr_data <= word(sent);
                    sent := sent + 1;
                else
                    -- Try to write while full: the FIFO must ignore it.
                    -- If it doesn't, the reader sees a wrong number.
                    wr_data <= x"EE";
                    tries_when_full := tries_when_full + 1;
                end if;
            else
                wr_en <= '0';
            end if;
        end loop;

        wait until falling_edge(wr_clk);
        wr_en <= '0';
        report "writer: sent " & integer'image(sent) & " words, tried to write while full "
             & integer'image(tries_when_full) & " times";
        wait;
    end process;

    reader : process
        variable seed1 : positive := 33;
        variable seed2 : positive := 44;
        variable rnd   : real;
        variable got   : natural := 0;
        variable empty_cycles     : natural := 0;
        variable tries_when_empty : natural := 0;
    begin
        wait until rd_rst = '0';
        while got < G_N_WORDS loop
            wait until falling_edge(rd_clk);
            if empty = '1' then
                empty_cycles := empty_cycles + 1;
            end if;

            uniform(seed1, seed2, rnd);
            if rnd < RD_PROB(phase) then
                rd_en <= '1';
                if empty = '0' then
                    -- rd_data shows the oldest word right now; it is popped at the next rising edge.
                    assert rd_data = word(got)
                        report "DATA MISMATCH at word " & integer'image(got)
                             & ": got 0x" & to_hstring(rd_data)
                             & ", expected 0x" & to_hstring(word(got))
                        severity failure;
                    got := got + 1;
                else
                    tries_when_empty := tries_when_empty + 1;  -- the FIFO must ignore this
                end if;
            else
                rd_en <= '0';
            end if;
        end loop;

        wait until falling_edge(rd_clk);
        rd_en <= '0';

        -- Coverage: a test that never filled or drained the FIFO proves little.
        assert full_cycles > 0 report "coverage: FIFO was never full" severity failure;
        assert empty_cycles > 0 report "coverage: FIFO was never empty" severity failure;

        report "PASS: " & integer'image(got) & " words in order"
             & " | wr " & integer'image(G_WR_PERIOD_PS) & " ps, rd " & integer'image(G_RD_PERIOD_PS) & " ps"
             & " | full for " & integer'image(full_cycles) & " wr cycles"
             & " | empty for " & integer'image(empty_cycles) & " rd cycles"
             & " | reads while empty " & integer'image(tries_when_empty);
        done <= true;  -- stops the clocks, the simulation ends
        wait;
    end process;

    -- If the FIFO gets stuck (e.g. empty never goes low), fail instead of running forever.
    watchdog : process
    begin
        wait for G_N_WORDS * 100 * (WR_PERIOD + RD_PERIOD);
        assert done report "TIMEOUT: the FIFO got stuck" severity failure;
        wait;
    end process;
end architecture;
