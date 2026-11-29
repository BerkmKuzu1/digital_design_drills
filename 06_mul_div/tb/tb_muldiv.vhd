-- tb_muldiv: plain VHDL self-checking testbench for muldiv (RV32M unit).
--
-- The expected result of every operation is computed here in the testbench
-- with numeric_std on 64-bit numbers (see ref_result). 64 bits are wide
-- enough that nothing overflows, so the RISC-V rule for -2^31 / -1 falls out
-- of the plain math, independently of how the RTL handles it. Only divide by
-- zero needs the explicit RISC-V rule (numeric_std would stop with an error).
--
-- Every operation is checked for:
--   - the right result,
--   - done exactly LATENCY cycles after start, and only for one cycle,
--   - busy = '1' the whole time in between, '0' when idle,
--   - start pulses while busy are ignored (we send random junk then).
--
-- Phases:
--   1. known answers: a few hand-computed results check ref_result itself
--   2. directed: every op x every pair of corner values (0, 1, -1, 0x7fffffff,
--      0x80000000, ...), so divide by zero and -2^31 / -1 always happen
--   3. random: G_N_RANDOM random operand pairs per op
--   4. start held high: a new operation starts in every done cycle
--   5. reset while busy: the operation is dropped, the unit works again after
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the unit acts on the RISING edge. So there are no races.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

use work.muldiv_pkg.all;

entity tb_muldiv is
    generic (
        G_N_RANDOM : positive := 2000;  -- random operations per op
        G_SEED     : positive := 1      -- change it to get other random operands
    );
end entity;

architecture sim of tb_muldiv is
    constant CLK_PERIOD : time := 10 ns;

    type word_arr_t is array (natural range <>) of word_t;
    constant CORNERS : word_arr_t := (
        x"00000000", x"00000001", x"FFFFFFFF", x"7FFFFFFF",   --  0, 1, -1, max
        x"80000000", x"80000001", x"7FFFFFFE", x"00000002",   --  min, min+1, max-1, 2
        x"FFFFFFFE", x"00000003", x"FFFFFFFD", x"0000FFFF",   -- -2, 3, -3, 16 bits
        x"FFFF0000", x"00010000", x"12345678", x"DEADBEEF");  -- big mixed values

    -- Expected RV32M result, computed on 64-bit numbers.
    function ref_result(op : op_t; a, b : word_t) return word_t is
        variable sa, sb : signed(63 downto 0);   -- a, b read as signed
        variable ua, ub : signed(63 downto 0);   -- a, b read as unsigned (>= 0)
        variable p      : signed(127 downto 0);  -- product
        variable q      : signed(63 downto 0);   -- quotient or remainder
    begin
        sa := resize(signed(a), 64);
        sb := resize(signed(b), 64);
        ua := signed(resize(unsigned(a), 64));
        ub := signed(resize(unsigned(b), 64));
        case op is
            when OP_MUL    => p := sa * sb; return std_logic_vector(p(31 downto 0));
            when OP_MULH   => p := sa * sb; return std_logic_vector(p(63 downto 32));
            when OP_MULHSU => p := sa * ub; return std_logic_vector(p(63 downto 32));
            when OP_MULHU  => p := ua * ub; return std_logic_vector(p(63 downto 32));
            when others    =>
                -- Division. RISC-V rule for divide by zero: quotient all ones,
                -- remainder = dividend.
                if unsigned(b) = 0 then
                    if op = OP_DIV or op = OP_DIVU then
                        return x"FFFFFFFF";
                    else
                        return a;
                    end if;
                end if;
                -- numeric_std "/" rounds toward zero and "rem" takes the sign of
                -- the dividend: exactly the RISC-V rules.
                case op is
                    when OP_DIV  => q := sa / sb;
                    when OP_DIVU => q := ua / ub;
                    when OP_REM  => q := sa rem sb;
                    when others  => q := ua rem ub;  -- OP_REMU
                end case;
                return std_logic_vector(q(31 downto 0));
        end case;
    end function;

    function op_name(op : op_t) return string is
    begin
        case op is
            when OP_MUL    => return "MUL";
            when OP_MULH   => return "MULH";
            when OP_MULHSU => return "MULHSU";
            when OP_MULHU  => return "MULHU";
            when OP_DIV    => return "DIV";
            when OP_DIVU   => return "DIVU";
            when OP_REM    => return "REM";
            when others    => return "REMU";
        end case;
    end function;

    signal clk    : std_logic := '0';
    signal rst    : std_logic := '1';
    signal start  : std_logic := '0';
    signal op     : op_t := OP_MUL;
    signal a, b   : word_t := (others => '0');
    signal busy   : std_logic;
    signal done   : std_logic;
    signal result : word_t;

    signal sim_done : boolean := false;
begin
    clk <= not clk after CLK_PERIOD / 2 when not sim_done;

    dut : entity work.muldiv
        port map (clk => clk, rst => rst, start => start, op => op, a => a, b => b,
                  busy => busy, done => done, result => result);

    stimulus : process
        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 7;
        variable rnd   : real;

        -- coverage counters, indexed by the op code
        type count_t is array (0 to 7) of natural;
        variable n_ops      : count_t := (others => 0);
        variable n_div_zero : count_t := (others => 0);
        variable n_overflow : count_t := (others => 0);
        type sign_count_t is array (0 to 7, 0 to 3) of natural;  -- op x (sign a, sign b)
        variable n_signs    : sign_count_t := (others => (others => 0));
        variable n_ignored      : natural := 0;  -- start pulses while busy
        variable n_back_to_back : natural := 0;  -- start given in the done cycle
        variable n_resets       : natural := 0;  -- operations aborted by reset

        -- random integer in 0 .. n-1
        impure function rand_int(n : positive) return natural is
            variable r : real;
        begin
            uniform(seed1, seed2, r);
            return integer(floor(r * real(n))) mod n;
        end function;

        impure function rand_word return word_t is
        begin
            return std_logic_vector(to_unsigned(rand_int(65536), 16))
                 & std_logic_vector(to_unsigned(rand_int(65536), 16));
        end function;

        -- Random operand, mixed so that small values, corner values and
        -- numbers of every size come up, not only huge random ones.
        impure function rand_operand return word_t is
            variable w : word_t;
            variable k : natural;
        begin
            case rand_int(4) is
                when 0 =>       -- small value -16 .. 16
                    return std_logic_vector(to_signed(rand_int(33) - 16, 32));
                when 1 =>       -- one of the corner values
                    return CORNERS(rand_int(CORNERS'length));
                when 2 =>       -- random number of random size, maybe negated
                    k := rand_int(32);
                    w := std_logic_vector(shift_right(unsigned(rand_word), k));
                    if rand_int(2) = 1 then
                        w := std_logic_vector(-signed(w));
                    end if;
                    return w;
                when others =>  -- fully random 32 bits
                    return rand_word;
            end case;
        end function;

        -- Run one operation and check everything about it.
        -- Call it right after a falling edge; it returns right after the
        -- falling edge of the done cycle, so the caller can start the next
        -- operation in that same cycle (back-to-back).
        -- junk_prob = chance per busy cycle to send a start (with random
        -- op/a/b) that the unit must ignore.
        procedure do_op(op_v : op_t; a_v, b_v : word_t; junk_prob : real) is
            constant expected : word_t := ref_result(op_v, a_v, b_v);
            constant i        : natural := to_integer(unsigned(op_v));
            variable s        : natural;  -- sign combination: 2 * (a < 0) + (b < 0)
        begin
            if done = '1' then
                n_back_to_back := n_back_to_back + 1;
            end if;
            start <= '1';
            op    <= op_v;
            a     <= a_v;
            b     <= b_v;

            for cycle in 1 to LATENCY loop
                wait until falling_edge(clk);
                if cycle < LATENCY then
                    assert done = '0'
                        report op_name(op_v) & ": done came early, after " & integer'image(cycle)
                             & " cycles instead of " & integer'image(LATENCY)
                        severity failure;
                    assert busy = '1'
                        report op_name(op_v) & ": busy low in cycle " & integer'image(cycle)
                        severity failure;
                    uniform(seed1, seed2, rnd);
                    if rnd < junk_prob then
                        start <= '1';   -- the unit is busy: this must be ignored
                        op    <= std_logic_vector(to_unsigned(rand_int(8), 3));
                        a     <= rand_word;
                        b     <= rand_word;
                        n_ignored := n_ignored + 1;
                    else
                        start <= '0';
                    end if;
                else
                    assert done = '1'
                        report op_name(op_v) & ": no done after " & integer'image(LATENCY) & " cycles"
                        severity failure;
                    assert busy = '0'
                        report op_name(op_v) & ": busy still high in the done cycle"
                        severity failure;
                    assert result = expected
                        report op_name(op_v) & " a=0x" & to_hstring(a_v) & " b=0x" & to_hstring(b_v)
                             & ": got 0x" & to_hstring(result) & ", expected 0x" & to_hstring(expected)
                        severity failure;
                end if;
            end loop;

            -- coverage
            n_ops(i) := n_ops(i) + 1;
            s := 0;
            if a_v(31) = '1' then s := s + 2; end if;
            if b_v(31) = '1' then s := s + 1; end if;
            n_signs(i, s) := n_signs(i, s) + 1;
            if unsigned(b_v) = 0 then
                n_div_zero(i) := n_div_zero(i) + 1;
            end if;
            if a_v = x"80000000" and b_v = x"FFFFFFFF" then
                n_overflow(i) := n_overflow(i) + 1;
            end if;
        end procedure;

        -- Stay idle for n cycles: no start, no done, not busy.
        procedure idle(n : natural) is
        begin
            start <= '0';
            for cycle in 1 to n loop
                wait until falling_edge(clk);
                assert done = '0' report "done while idle" severity failure;
                assert busy = '0' report "busy while idle" severity failure;
            end loop;
        end procedure;

        -- After an operation: usually start the next one right away
        -- (back-to-back), sometimes wait a few cycles.
        procedure random_gap is
        begin
            if rand_int(3) = 0 then
                idle(1 + rand_int(3));
            end if;
        end procedure;

        procedure check_ref(op_v : op_t; a_v, b_v, expected : word_t) is
        begin
            assert ref_result(op_v, a_v, b_v) = expected
                report "testbench reference model is wrong for " & op_name(op_v)
                severity failure;
        end procedure;
    begin
        -- 1. Known answers, computed by hand: is the reference model right?
        check_ref(OP_DIV,    x"FFFFFFF9", x"00000002", x"FFFFFFFD");  -- -7 / 2   = -3
        check_ref(OP_REM,    x"FFFFFFF9", x"00000002", x"FFFFFFFF");  -- -7 rem 2 = -1
        check_ref(OP_REM,    x"00000007", x"FFFFFFFE", x"00000001");  --  7 rem -2 = 1
        check_ref(OP_DIV,    x"80000000", x"FFFFFFFF", x"80000000");  -- overflow
        check_ref(OP_REM,    x"80000000", x"FFFFFFFF", x"00000000");  -- overflow
        check_ref(OP_DIV,    x"FFFFFFFB", x"00000000", x"FFFFFFFF");  -- -5 / 0
        check_ref(OP_REM,    x"FFFFFFFB", x"00000000", x"FFFFFFFB");  -- -5 rem 0
        check_ref(OP_DIVU,   x"80000000", x"FFFFFFFF", x"00000000");
        check_ref(OP_MULH,   x"FFFFFFFF", x"FFFFFFFF", x"00000000");  -- -1 * -1 = 1
        check_ref(OP_MULHSU, x"FFFFFFFF", x"FFFFFFFF", x"FFFFFFFF");  -- -1 * (2^32-1)
        check_ref(OP_MULHU,  x"FFFFFFFF", x"FFFFFFFF", x"FFFFFFFE");
        check_ref(OP_MUL,    x"80000000", x"FFFFFFFF", x"80000000");

        -- reset
        rst <= '1';
        for i in 1 to 5 loop
            wait until falling_edge(clk);
        end loop;
        rst <= '0';
        idle(2);

        -- 2. Directed: every op x every pair of corner values.
        for o in 0 to 7 loop
            for i in CORNERS'range loop
                for j in CORNERS'range loop
                    do_op(std_logic_vector(to_unsigned(o, 3)), CORNERS(i), CORNERS(j), 0.1);
                    random_gap;
                end loop;
            end loop;
        end loop;

        -- 3. Random operands, every op.
        for n in 1 to G_N_RANDOM loop
            for o in 0 to 7 loop
                do_op(std_logic_vector(to_unsigned(o, 3)), rand_operand, rand_operand, 0.1);
                random_gap;
            end loop;
        end loop;

        -- 4. start held high the whole time (junk_prob = 1.0) and no gaps:
        --    a new operation starts in every done cycle.
        for n in 1 to 50 loop
            do_op(std_logic_vector(to_unsigned(rand_int(8), 3)), rand_operand, rand_operand, 1.0);
        end loop;
        idle(3);

        -- 5. Reset in the middle of an operation: it is dropped (no done),
        --    busy goes low, and the next operation works normally.
        for n in 1 to 8 loop
            start <= '1';
            op    <= std_logic_vector(to_unsigned(n - 1, 3));
            a     <= rand_word;
            b     <= rand_word;
            for cycle in 1 to 1 + rand_int(LATENCY - 1) loop
                wait until falling_edge(clk);
                start <= '0';
            end loop;
            assert busy = '1' report "reset test: unit not busy" severity failure;
            rst <= '1';
            wait until falling_edge(clk);
            rst <= '0';
            n_resets := n_resets + 1;
            idle(LATENCY + 2);  -- checks: no late done, busy stays low
            do_op(std_logic_vector(to_unsigned(n - 1, 3)), rand_operand, rand_operand, 0.0);
            idle(1);
        end loop;

        -- Coverage: fail if an important case never happened.
        for o in 0 to 7 loop
            assert n_ops(o) > 0 report "coverage: no " & op_name(std_logic_vector(to_unsigned(o, 3)))
                severity failure;
            for s in 0 to 3 loop
                assert n_signs(o, s) > 0
                    report "coverage: " & op_name(std_logic_vector(to_unsigned(o, 3)))
                         & " never saw sign combination " & integer'image(s)
                    severity failure;
            end loop;
        end loop;
        for o in 4 to 7 loop  -- DIV, DIVU, REM, REMU
            assert n_div_zero(o) > 0
                report "coverage: " & op_name(std_logic_vector(to_unsigned(o, 3))) & " never divided by zero"
                severity failure;
        end loop;
        assert n_overflow(4) > 0 report "coverage: DIV never saw -2^31 / -1" severity failure;
        assert n_overflow(6) > 0 report "coverage: REM never saw -2^31 / -1" severity failure;
        assert n_ignored > 0      report "coverage: no start while busy" severity failure;
        assert n_back_to_back > 0 report "coverage: no back-to-back operation" severity failure;
        assert n_resets > 0       report "coverage: no reset while busy" severity failure;

        report "PASS: " & integer'image(n_ops(0) + n_ops(1) + n_ops(2) + n_ops(3)
                                      + n_ops(4) + n_ops(5) + n_ops(6) + n_ops(7))
             & " operations, all 8 ops"
             & " | random per op " & integer'image(G_N_RANDOM)
             & " | div by zero " & integer'image(n_div_zero(4) + n_div_zero(5) + n_div_zero(6) + n_div_zero(7))
             & " | -2^31/-1 " & integer'image(n_overflow(4) + n_overflow(6))
             & " | ignored starts " & integer'image(n_ignored)
             & " | back-to-back " & integer'image(n_back_to_back)
             & " | resets while busy " & integer'image(n_resets)
             & " | latency " & integer'image(LATENCY) & " cycles";
        sim_done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    -- If the unit gets stuck (e.g. done never comes), fail instead of running forever.
    watchdog : process
    begin
        wait for (8 * CORNERS'length**2 + 8 * G_N_RANDOM + 500) * (LATENCY + 5) * CLK_PERIOD;
        assert sim_done report "TIMEOUT: the unit got stuck" severity failure;
        wait;
    end process;
end architecture;
