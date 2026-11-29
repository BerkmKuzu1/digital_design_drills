-- multiplier: sequential shift-and-add multiplier, 1 bit per clock (see ../spec.md)
--
-- Computes the full 64-bit product of two 32-bit numbers. Each operand can be
-- read as signed or unsigned, so the same block serves MUL, MULH, MULHSU and
-- MULHU.
--
-- Method: "magnitudes, then fix the sign".
--   1. load: take |a| and |b| (unsigned), remember if the result is negative
--      (exactly one of the two operands was negative).
--   2. run : 32 steps of plain UNSIGNED shift-and-add, like long
--      multiplication on paper but in binary (one bit of |b| per step).
--   3. fix : if the result must be negative, negate the 64-bit product.
-- Why not multiply signed numbers directly? Signed shift-and-add needs a
-- special last step (the top bit of a two's complement number has negative
-- weight). Magnitudes keep the loop the same for all three signed/unsigned
-- mixes, and the sign rule is the one from school: minus times plus is minus.
--
-- The 64-bit register acc holds two things at once:
--   acc(63 downto 32) = the running partial sum (grows from the top)
--   acc(31 downto 0)  = the bits of |b| that are still to be used (bit 0 next)
-- Every step adds |a| to the upper half if bit 0 is '1', then shifts the
-- whole thing right by one. After 32 steps all bits of |b| have been shifted
-- out and acc holds the 64-bit product |a| * |b|.
--
-- Timing (same for every operand value): the edge that accepts start does the
-- load, the next 32 edges do the steps, the edge after that does the fix-up
-- and raises done. So start accepted at edge N -> done = '1' after edge N+33.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.muldiv_pkg.all;

entity multiplier is
    port (
        clk      : in  std_logic;
        rst      : in  std_logic;   -- active high, synchronous
        start    : in  std_logic;   -- begin a multiplication; ignored unless idle
        a        : in  word_t;      -- multiplicand
        b        : in  word_t;      -- multiplier
        a_signed : in  std_logic;   -- '1': read a as signed
        b_signed : in  std_logic;   -- '1': read b as signed
        busy     : out std_logic;   -- '1' while working
        done     : out std_logic;   -- one-cycle pulse: product is valid
        product  : out std_logic_vector(2*XLEN-1 downto 0)
    );
end entity;

architecture rtl of multiplier is
    type state_t is (IDLE, RUN, FIX);
    signal state : state_t := IDLE;

    signal mcand  : unsigned(XLEN-1 downto 0) := (others => '0');    -- |a|
    signal acc    : unsigned(2*XLEN-1 downto 0) := (others => '0');  -- see header
    signal negate : std_logic := '0';                                -- result must be negative
    signal count  : natural range 0 to XLEN-1 := 0;                  -- step number in RUN
    signal done_i : std_logic := '0';
begin
    process (clk)
        variable sum : unsigned(XLEN downto 0);  -- 33 bits: upper half + |a| can carry out
    begin
        if rising_edge(clk) then
            done_i <= '0';  -- default: done is a single-cycle pulse

            if rst = '1' then
                state <= IDLE;
            else
                case state is
                    when IDLE =>
                        if start = '1' then
                            mcand  <= magnitude(a, a_signed);
                            -- upper half 0, lower half |b|
                            acc    <= resize(magnitude(b, b_signed), 2*XLEN);
                            negate <= is_negative(a, a_signed) xor is_negative(b, b_signed);
                            count  <= 0;
                            state  <= RUN;
                        end if;

                    when RUN =>
                        -- One step of long multiplication.
                        -- Bit 0 of acc is the current bit of |b|.
                        sum := resize(acc(2*XLEN-1 downto XLEN), XLEN+1);
                        if acc(0) = '1' then
                            sum := sum + mcand;
                        end if;
                        -- Shift right by one: the carry (sum's top bit) moves into
                        -- bit 63, the used bit of |b| falls out at the bottom.
                        acc <= sum & acc(XLEN-1 downto 1);

                        if count = XLEN-1 then
                            state <= FIX;   -- that was the 32nd step
                        else
                            count <= count + 1;
                        end if;

                    when FIX =>
                        -- Sign fix-up: two's complement negation of all 64 bits.
                        if negate = '1' then
                            acc <= (not acc) + 1;
                        end if;
                        done_i <= '1';
                        state  <= IDLE;
                end case;
            end if;
        end if;
    end process;

    busy    <= '0' when state = IDLE else '1';
    done    <= done_i;
    product <= std_logic_vector(acc);  -- valid while done = '1'
end architecture;
