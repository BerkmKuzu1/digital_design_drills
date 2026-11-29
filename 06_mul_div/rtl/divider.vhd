-- divider: sequential restoring divider, 1 quotient bit per clock (see ../spec.md)
--
-- Computes quotient and remainder of two 32-bit numbers, both read as signed
-- (DIV, REM) or both as unsigned (DIVU, REMU), with the RISC-V "M" rules:
--   - the quotient is rounded toward zero:     -7 / 2 = -3
--   - the remainder has the sign of the dividend: -7 rem 2 = -1, 7 rem -2 = 1
--     (so that a = q * b + r always holds)
--   - divide by zero:  quotient = all ones (-1 / 0xFFFFFFFF), remainder = a
--   - signed overflow -2^31 / -1: quotient = -2^31, remainder = 0
--   - no traps, no exceptions: the unit always returns a value.
--
-- Method: "magnitudes, then fix the signs" (like the multiplier).
--   1. load: take |a| and |b| (unsigned), remember the signs and the two
--      special cases.
--   2. run : 32 steps of UNSIGNED restoring division, like long division on
--      paper in binary: bring down the next bit of |a|, try to subtract |b|,
--      if the result went negative "restore" (keep the old value) and write
--      a 0 quotient bit, else keep the difference and write a 1.
--   3. fix : apply the sign rules, or the special-case results.
--
-- Registers used during the steps:
--   quot : starts as |a|. Each step shifts it left by one: the top bit (the
--          next dividend bit to bring down) leaves at the top, the new
--          quotient bit enters at the bottom. After 32 steps it is |a| / |b|.
--   rem  : the partial remainder, always < |b|. After 32 steps it is |a| rem |b|.
--
-- Timing (same for every operand value, also for the special cases): start
-- accepted at edge N -> done = '1' after edge N+33. The special cases could
-- finish early, but a fixed latency is simpler for the CPU around it.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.muldiv_pkg.all;

entity divider is
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;   -- active high, synchronous
        start     : in  std_logic;   -- begin a division; ignored unless idle
        a         : in  word_t;      -- dividend
        b         : in  word_t;      -- divisor
        is_signed : in  std_logic;   -- '1': DIV/REM, '0': DIVU/REMU
        busy      : out std_logic;   -- '1' while working
        done      : out std_logic;   -- one-cycle pulse: quotient/remainder valid
        quotient  : out word_t;
        remainder : out word_t
    );
end entity;

architecture rtl of divider is
    type state_t is (IDLE, RUN, FIX);
    signal state : state_t := IDLE;

    signal divisor  : unsigned(XLEN-1 downto 0) := (others => '0');  -- |b|
    signal quot     : unsigned(XLEN-1 downto 0) := (others => '0');  -- see header
    signal rem_r    : unsigned(XLEN-1 downto 0) := (others => '0');  -- partial remainder
    signal dividend : word_t := (others => '0');  -- original a, for the divide-by-zero result
    signal neg_q    : std_logic := '0';  -- quotient must be negative
    signal neg_r    : std_logic := '0';  -- remainder must be negative
    signal div_zero : std_logic := '0';  -- b = 0
    signal overflow : std_logic := '0';  -- signed -2^31 / -1
    signal count    : natural range 0 to XLEN-1 := 0;
    signal done_i   : std_logic := '0';

    constant ALL_ONES : unsigned(XLEN-1 downto 0) := (others => '1');
    constant MOST_NEG : word_t := (XLEN-1 => '1', others => '0');  -- -2^31 = 0x80000000
    constant MINUS_1  : word_t := (others => '1');                 -- -1    = 0xFFFFFFFF
begin
    process (clk)
        variable shifted : unsigned(XLEN downto 0);    -- 33 bits: 2 * rem + next bit
        variable trial   : unsigned(XLEN+1 downto 0);  -- 34 bits: shifted - |b|, top bit = borrow
    begin
        if rising_edge(clk) then
            done_i <= '0';  -- default: done is a single-cycle pulse

            if rst = '1' then
                state <= IDLE;
            else
                case state is
                    when IDLE =>
                        if start = '1' then
                            divisor  <= magnitude(b, is_signed);
                            quot     <= magnitude(a, is_signed);
                            rem_r    <= (others => '0');
                            dividend <= a;
                            -- Sign rules (only used when no special case applies):
                            --   quotient negative  <=> the signs of a and b differ
                            --   remainder negative <=> a is negative
                            neg_q    <= is_negative(a, is_signed) xor is_negative(b, is_signed);
                            neg_r    <= is_negative(a, is_signed);
                            -- Special cases, decided now from the original operands.
                            if b = (b'range => '0') then
                                div_zero <= '1';
                            else
                                div_zero <= '0';
                            end if;
                            if is_signed = '1' and a = MOST_NEG and b = MINUS_1 then
                                overflow <= '1';
                            else
                                overflow <= '0';
                            end if;
                            count <= 0;
                            state <= RUN;
                        end if;

                    when RUN =>
                        -- Bring down the next dividend bit (the top bit of quot).
                        shifted := rem_r & quot(XLEN-1);
                        -- Try to subtract the divisor. Both operands are made 34 bits
                        -- wide with zeros on top, so trial(33) = '1' means "went negative".
                        trial := ('0' & shifted) - ("00" & divisor);
                        if trial(XLEN+1) = '1' then
                            -- Negative: |b| did not fit. Restore = keep the shifted value.
                            -- (It is < |b|, so it fits in 32 bits.)
                            rem_r <= shifted(XLEN-1 downto 0);
                            quot  <= quot(XLEN-2 downto 0) & '0';
                        else
                            -- |b| fitted once: keep the difference, quotient bit 1.
                            rem_r <= trial(XLEN-1 downto 0);
                            quot  <= quot(XLEN-2 downto 0) & '1';
                        end if;

                        if count = XLEN-1 then
                            state <= FIX;   -- that was the 32nd step
                        else
                            count <= count + 1;
                        end if;

                    when FIX =>
                        if div_zero = '1' then
                            -- RISC-V rule for x / 0: quotient all ones, remainder = a.
                            -- (Needed explicitly: for a negative a the sign fix-up below
                            -- would turn the loop's all-ones quotient into +1.)
                            quot  <= ALL_ONES;
                            rem_r <= unsigned(dividend);
                        elsif overflow = '1' then
                            -- RISC-V rule for -2^31 / -1 (the true answer +2^31 does not
                            -- fit): quotient -2^31, remainder 0. The normal path would
                            -- give the same bits (2^31 negated wraps to 0x80000000), but
                            -- we spell the rule out instead of relying on wrap-around.
                            quot  <= unsigned(MOST_NEG);
                            rem_r <= (others => '0');
                        else
                            -- Normal case: two's complement negation where needed.
                            if neg_q = '1' then
                                quot <= (not quot) + 1;
                            end if;
                            if neg_r = '1' then
                                rem_r <= (not rem_r) + 1;
                            end if;
                        end if;
                        done_i <= '1';
                        state  <= IDLE;
                end case;
            end if;
        end if;
    end process;

    busy      <= '0' when state = IDLE else '1';
    done      <= done_i;
    quotient  <= std_logic_vector(quot);   -- valid while done = '1'
    remainder <= std_logic_vector(rem_r);  -- valid while done = '1'
end architecture;
