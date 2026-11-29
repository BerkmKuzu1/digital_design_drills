-- tb_sync_fifo: plain VHDL self-checking testbench for sync_fifo.
--
-- The testbench keeps its own reference model of the FIFO (a small circular
-- buffer + a count) and, EVERY cycle, compares the DUT with it:
--   count, full, empty, and rd_data (whenever the FIFO is not empty).
-- With one clock the FIFO is fully deterministic, so the check is exact,
-- cycle by cycle.
--
-- Part 1, directed:
--   - reset state
--   - fill to exactly DEPTH words, then one extra write must be ignored
--   - read + write together while full  -> only the read happens
--   - drain to empty, then read + write together while empty -> only the write
-- Part 2, random: write/read rates change in phases (fill, drain, medium) so
--   full, empty and every corner case happen many times.
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the FIFO acts on the RISING edge. So there are no races.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_sync_fifo is
    generic (
        G_ADDR_W   : positive := 3;      -- depth 8: small, so full happens often
        G_N_CYCLES : positive := 20000;  -- random part
        G_SEED     : positive := 1
    );
end entity;

architecture sim of tb_sync_fifo is
    constant DW         : positive := 8;
    constant DEPTH      : positive := 2**G_ADDR_W;
    constant CLK_PERIOD : time     := 10 ns;

    type prob_t is array (0 to 2) of real;
    constant WR_PROB   : prob_t   := (0.9, 0.3, 0.6);  -- fill, drain, medium
    constant RD_PROB   : prob_t   := (0.3, 0.9, 0.6);
    constant PHASE_LEN : positive := 200;              -- cycles per phase

    signal clk     : std_logic := '0';
    signal rst     : std_logic := '1';
    signal wr_en   : std_logic := '0';
    signal rd_en   : std_logic := '0';
    signal wr_data : std_logic_vector(DW-1 downto 0) := (others => '0');
    signal rd_data : std_logic_vector(DW-1 downto 0);
    signal full    : std_logic;
    signal empty   : std_logic;
    signal count   : std_logic_vector(G_ADDR_W downto 0);

    signal done : boolean := false;
begin
    clk <= not clk after CLK_PERIOD / 2 when not done;

    dut : entity work.sync_fifo
        generic map (G_DATA_W => DW, G_ADDR_W => G_ADDR_W)
        port map (
            clk => clk, rst => rst,
            wr_en => wr_en, wr_data => wr_data, full => full,
            rd_en => rd_en, rd_data => rd_data, empty => empty,
            count => count);

    stim : process
        -- Reference model: model_n words, the oldest at model_mem(model_head).
        type mem_t is array (0 to DEPTH-1) of std_logic_vector(DW-1 downto 0);
        variable model_mem  : mem_t;
        variable model_head : natural := 0;
        variable model_n    : natural := 0;

        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 7;
        variable rnd   : real;
        variable wr, rd : std_logic;
        variable data  : std_logic_vector(DW-1 downto 0);

        -- coverage counters
        variable cov_full, cov_empty         : natural := 0;  -- cycles seen full / empty
        variable cov_wr_full, cov_rd_empty   : natural := 0;  -- ignored write / ignored read
        variable cov_rdwr_full               : natural := 0;  -- read + write while full
        variable cov_rdwr_empty              : natural := 0;  -- read + write while empty
        variable cov_rdwr_mid                : natural := 0;  -- read + write in between

        -- Compare every DUT output with the model. Called on a falling edge.
        procedure check(where : string) is
        begin
            assert to_integer(unsigned(count)) = model_n
                report where & ": count is " & integer'image(to_integer(unsigned(count)))
                     & ", expected " & integer'image(model_n)
                severity failure;
            assert (full = '1') = (model_n = DEPTH)
                report where & ": full is " & std_logic'image(full)
                     & " with " & integer'image(model_n) & " words stored"
                severity failure;
            assert (empty = '1') = (model_n = 0)
                report where & ": empty is " & std_logic'image(empty)
                     & " with " & integer'image(model_n) & " words stored"
                severity failure;
            if model_n > 0 then
                assert rd_data = model_mem(model_head)
                    report where & ": rd_data is 0x" & to_hstring(rd_data)
                         & ", expected 0x" & to_hstring(model_mem(model_head))
                    severity failure;
            end if;
        end procedure;

        -- One clock cycle: check outputs, drive inputs, update the model the
        -- same way the FIFO will update on the next rising edge, wait.
        procedure step(w, r : std_logic; d : std_logic_vector; where : string) is
            variable wr_ok, rd_ok : boolean;
        begin
            check(where);
            wr_en   <= w;
            rd_en   <= r;
            wr_data <= d;

            -- The spec's rule: each side only looks at its own flag.
            wr_ok := w = '1' and model_n < DEPTH;
            rd_ok := r = '1' and model_n > 0;
            if wr_ok then
                model_mem((model_head + model_n) mod DEPTH) := d;  -- append at the tail
            end if;
            if rd_ok then
                model_head := (model_head + 1) mod DEPTH;          -- pop the head
            end if;
            if wr_ok and not rd_ok then model_n := model_n + 1; end if;
            if rd_ok and not wr_ok then model_n := model_n - 1; end if;

            wait until falling_edge(clk);
        end procedure;

        impure function random_word return std_logic_vector is
        begin
            uniform(seed1, seed2, rnd);
            return std_logic_vector(to_unsigned(integer(floor(rnd * 256.0)) mod 256, DW));
        end function;
    begin
        -- Reset for a few cycles. Inputs change only on falling edges.
        wait until falling_edge(clk);
        wait until falling_edge(clk);
        wait until falling_edge(clk);
        rst <= '0';
        wait until falling_edge(clk);

        -------------------------------------------------------------------
        -- Part 1: directed
        -------------------------------------------------------------------
        check("after reset");
        assert empty = '1' and full = '0' and unsigned(count) = 0
            report "wrong state after reset" severity failure;

        -- Fill to exact capacity. full must go high after word DEPTH, not before.
        for i in 1 to DEPTH loop
            assert full = '0'
                report "full already after " & integer'image(i - 1) & " words" severity failure;
            step('1', '0', random_word, "fill");
        end loop;
        assert full = '1' and to_integer(unsigned(count)) = DEPTH
            report "not full after " & integer'image(DEPTH) & " words" severity failure;

        -- One more write while full: must be ignored (count and data unchanged).
        step('1', '0', x"EE", "write while full");
        step('0', '0', x"00", "after write while full");

        -- Read + write together while full: only the read happens.
        step('1', '1', x"5A", "read+write while full");
        assert to_integer(unsigned(count)) = DEPTH - 1 and full = '0'
            report "read+write while full: expected count DEPTH-1 and full = 0" severity failure;

        -- Drain completely.
        while model_n > 0 loop
            step('0', '1', x"00", "drain");
        end loop;
        assert empty = '1' report "not empty after draining" severity failure;

        -- One more read while empty: must be ignored.
        step('0', '1', x"00", "read while empty");

        -- Read + write together while empty: only the write happens.
        step('1', '1', x"A5", "read+write while empty");
        assert to_integer(unsigned(count)) = 1 and empty = '0' and rd_data = x"A5"
            report "read+write while empty: expected exactly the new word" severity failure;
        step('0', '1', x"00", "pop the A5");
        check("directed part done");
        report "directed tests passed (depth " & integer'image(DEPTH) & ")";

        -------------------------------------------------------------------
        -- Part 2: random traffic
        -------------------------------------------------------------------
        for cycle in 0 to G_N_CYCLES - 1 loop
            uniform(seed1, seed2, rnd);
            wr := '1' when rnd < WR_PROB((cycle / PHASE_LEN) mod 3) else '0';
            uniform(seed1, seed2, rnd);
            rd := '1' when rnd < RD_PROB((cycle / PHASE_LEN) mod 3) else '0';
            data := random_word;

            -- coverage (model state BEFORE this cycle's edge)
            if model_n = DEPTH then cov_full  := cov_full + 1;  end if;
            if model_n = 0     then cov_empty := cov_empty + 1; end if;
            if wr = '1' and model_n = DEPTH then cov_wr_full := cov_wr_full + 1; end if;
            if rd = '1' and model_n = 0     then cov_rd_empty := cov_rd_empty + 1; end if;
            if wr = '1' and rd = '1' then
                if model_n = DEPTH then
                    cov_rdwr_full := cov_rdwr_full + 1;
                elsif model_n = 0 then
                    cov_rdwr_empty := cov_rdwr_empty + 1;
                else
                    cov_rdwr_mid := cov_rdwr_mid + 1;
                end if;
            end if;

            step(wr, rd, data, "random cycle " & integer'image(cycle));
        end loop;
        check("end of random part");

        -- Coverage: a test that never hit these cases proves little.
        assert cov_full > 0       report "coverage: never full" severity failure;
        assert cov_empty > 0      report "coverage: never empty" severity failure;
        assert cov_wr_full > 0    report "coverage: never wrote while full" severity failure;
        assert cov_rd_empty > 0   report "coverage: never read while empty" severity failure;
        assert cov_rdwr_full > 0  report "coverage: never read+write while full" severity failure;
        assert cov_rdwr_empty > 0 report "coverage: never read+write while empty" severity failure;
        assert cov_rdwr_mid > 0   report "coverage: never read+write in between" severity failure;

        report "PASS: sync_fifo depth " & integer'image(DEPTH)
             & ", seed " & integer'image(G_SEED)
             & " | " & integer'image(G_N_CYCLES) & " random cycles"
             & " | full " & integer'image(cov_full)
             & " | empty " & integer'image(cov_empty)
             & " | wr while full " & integer'image(cov_wr_full)
             & " | rd while empty " & integer'image(cov_rd_empty)
             & " | rd+wr full/empty/mid " & integer'image(cov_rdwr_full)
             & "/" & integer'image(cov_rdwr_empty) & "/" & integer'image(cov_rdwr_mid);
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
