-- muldiv_pkg: operation codes and small helpers for the RV32M unit (see ../spec.md)
--
-- The op code is simply the funct3 field of the RISC-V "M" instructions
-- (opcode OP, funct7 = 0000001). So the decoder of the CPU can pass
-- instruction bits [14:12] straight into the unit.
--
--   funct3  op       result
--   000     MUL      low  32 bits of a * b
--   001     MULH     high 32 bits of signed(a)   * signed(b)
--   010     MULHSU   high 32 bits of signed(a)   * unsigned(b)
--   011     MULHU    high 32 bits of unsigned(a) * unsigned(b)
--   100     DIV      signed   a / b   (rounded toward zero)
--   101     DIVU     unsigned a / b
--   110     REM      signed   a rem b (sign follows the dividend a)
--   111     REMU     unsigned a rem b
--
-- Bit 2 alone tells multiply (0) from divide (1). That is why the
-- funct3 order is so handy.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package muldiv_pkg is
    constant XLEN : positive := 32;  -- register width of RV32

    subtype word_t is std_logic_vector(XLEN-1 downto 0);
    subtype op_t   is std_logic_vector(2 downto 0);

    constant OP_MUL    : op_t := "000";
    constant OP_MULH   : op_t := "001";
    constant OP_MULHSU : op_t := "010";
    constant OP_MULHU  : op_t := "011";
    constant OP_DIV    : op_t := "100";
    constant OP_DIVU   : op_t := "101";
    constant OP_REM    : op_t := "110";
    constant OP_REMU   : op_t := "111";

    -- Fixed latency of the whole unit, the same for every op and every
    -- operand value: if start is accepted in clock cycle t, done = '1'
    -- in cycle t + LATENCY. (1 load + 32 iterations + 1 sign fix-up.)
    constant LATENCY : positive := XLEN + 2;

    -- Magnitude (absolute value) of x as an UNSIGNED number.
    -- If is_signed = '0', x already is unsigned: return it unchanged.
    -- If is_signed = '1' and x is negative: two's complement negation.
    -- Note: the most negative number -2^31 = 0x80000000 becomes 0x80000000
    -- again, which read as UNSIGNED is +2^31: exactly right. That is why we
    -- keep magnitudes unsigned (a signed 32-bit number could not hold +2^31).
    function magnitude(x : word_t; is_signed : std_logic) return unsigned;

    -- '1' if x is negative when read as a signed number, else '0'.
    function is_negative(x : word_t; is_signed : std_logic) return std_logic;
end package;

package body muldiv_pkg is
    function magnitude(x : word_t; is_signed : std_logic) return unsigned is
    begin
        if is_signed = '1' and x(XLEN-1) = '1' then
            return unsigned(not x) + 1;
        else
            return unsigned(x);
        end if;
    end function;

    function is_negative(x : word_t; is_signed : std_logic) return std_logic is
    begin
        return is_signed and x(XLEN-1);
    end function;
end package body;
