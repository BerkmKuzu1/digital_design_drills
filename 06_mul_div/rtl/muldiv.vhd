-- muldiv: RV32M multiply/divide unit (see ../spec.md)
--
-- Wraps one sequential multiplier and one sequential divider behind a single
-- start / busy / done handshake. Only one operation runs at a time.
--
-- Handshake (all signals sampled on the rising edge of clk):
--   - Put op, a, b on the inputs and raise start for one cycle.
--     start is ACCEPTED on an edge where busy = '0'. op, a and b are only
--     needed on that edge (they are copied into the unit).
--   - start while busy = '1' is IGNORED (not queued, not an error).
--   - busy = '1' from the cycle after the accepted start until the result is
--     ready. done = '1' for exactly one cycle; result is valid in that cycle.
--   - Fixed latency: start accepted in cycle t -> done = '1' in cycle
--     t + LATENCY (= 34), for every op and every operand value.
--   - In the done cycle busy is already '0', so a new start may be given in
--     that same cycle: back-to-back operations, one every LATENCY cycles.
--   - Holding start high simply starts a new operation every time the unit
--     is idle, with the op/a/b present on that edge.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.muldiv_pkg.all;

entity muldiv is
    port (
        clk    : in  std_logic;
        rst    : in  std_logic;   -- active high, synchronous; aborts a running operation
        start  : in  std_logic;
        op     : in  op_t;        -- funct3 of the M instruction, see muldiv_pkg
        a      : in  word_t;      -- rs1
        b      : in  word_t;      -- rs2
        busy   : out std_logic;
        done   : out std_logic;   -- one-cycle pulse
        result : out word_t       -- valid while done = '1'
    );
end entity;

architecture rtl of muldiv is
    signal op_q      : op_t := OP_MUL;  -- op of the running / last operation, selects the result
    signal busy_i    : std_logic;
    signal accept    : std_logic;       -- start is taken on this edge

    signal mul_start, mul_busy, mul_done : std_logic;
    signal mul_a_signed, mul_b_signed    : std_logic;
    signal product                       : std_logic_vector(2*XLEN-1 downto 0);

    signal div_start, div_busy, div_done : std_logic;
    signal div_signed                    : std_logic;
    signal quotient, remainder           : word_t;
begin
    busy_i <= mul_busy or div_busy;
    accept <= start and not busy_i;

    -- Bit 2 of op: 0 = multiply, 1 = divide.
    mul_start <= accept and not op(2);
    div_start <= accept and op(2);

    -- How to read the operands. MUL only uses the low 32 bits of the product,
    -- and those are the same whatever the signedness, so any choice works there.
    with op select mul_a_signed <=
        '1' when OP_MULH | OP_MULHSU,
        '0' when others;               -- MULHU, MUL
    with op select mul_b_signed <=
        '1' when OP_MULH,
        '0' when others;               -- MULHSU, MULHU, MUL
    with op select div_signed <=
        '1' when OP_DIV | OP_REM,
        '0' when others;               -- DIVU, REMU

    -- Remember the op so we know which part of which result to return.
    remember_op : process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                op_q <= OP_MUL;
            elsif accept = '1' then
                op_q <= op;
            end if;
        end if;
    end process;

    mul : entity work.multiplier
        port map (
            clk => clk, rst => rst, start => mul_start, a => a, b => b,
            a_signed => mul_a_signed, b_signed => mul_b_signed,
            busy => mul_busy, done => mul_done, product => product);

    div : entity work.divider
        port map (
            clk => clk, rst => rst, start => div_start, a => a, b => b,
            is_signed => div_signed,
            busy => div_busy, done => div_done, quotient => quotient, remainder => remainder);

    with op_q select result <=
        product(XLEN-1 downto 0)      when OP_MUL,
        product(2*XLEN-1 downto XLEN) when OP_MULH | OP_MULHSU | OP_MULHU,
        quotient                      when OP_DIV | OP_DIVU,
        remainder                     when others;  -- OP_REM, OP_REMU

    busy <= busy_i;
    done <= mul_done or div_done;
end architecture;
