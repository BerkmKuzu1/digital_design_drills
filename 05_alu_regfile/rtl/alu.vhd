-- alu: RV32I integer ALU, purely combinational (see ../spec.md)
--
--   y = a <op> b
--
-- a and b are plain bit patterns. Whether they mean signed or unsigned
-- numbers depends on the operation, so each line below casts them to
-- signed or unsigned exactly where it matters:
--
--   ADD, SUB        same bits either way (two's complement), wrap around
--   SLT             signed compare      -> 1 or 0
--   SLTU            unsigned compare    -> 1 or 0
--   SLL, SRL, SRA   shift a by b(4 downto 0); the upper bits of b are ignored
--                   (RV32I spec). SRA copies the sign bit in from the left.
--   XOR, OR, AND    bitwise

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.alu_pkg.all;

entity alu is
    port (
        a  : in  std_logic_vector(31 downto 0);  -- usually rs1 (or pc)
        b  : in  std_logic_vector(31 downto 0);  -- usually rs2 or the immediate
        op : in  alu_op_t;                       -- one of the ALU_* codes in alu_pkg
        y  : out std_logic_vector(31 downto 0)
    );
end entity;

architecture rtl of alu is
    -- Shift amount: only the low 5 bits of b. 32 bits need shifts 0..31,
    -- and the spec says the remaining bits of b are ignored, so a shift by
    -- 32 behaves like a shift by 0 (it does NOT give 0).
    signal shamt : natural range 0 to 31;
begin
    shamt <= to_integer(unsigned(b(4 downto 0)));

    process (all)
    begin
        case op is
            when ALU_ADD  => y <= std_logic_vector(unsigned(a) + unsigned(b));
            when ALU_SUB  => y <= std_logic_vector(unsigned(a) - unsigned(b));

            when ALU_SLL  => y <= std_logic_vector(shift_left(unsigned(a), shamt));
            -- shift_right on UNSIGNED fills with '0', on SIGNED it copies the
            -- sign bit. That is the whole difference between SRL and SRA.
            when ALU_SRL  => y <= std_logic_vector(shift_right(unsigned(a), shamt));
            when ALU_SRA  => y <= std_logic_vector(shift_right(signed(a), shamt));

            -- Compare results are a full 32-bit word: 0 or 1.
            when ALU_SLT  =>
                if signed(a) < signed(b) then
                    y <= (0 => '1', others => '0');
                else
                    y <= (others => '0');
                end if;
            when ALU_SLTU =>
                if unsigned(a) < unsigned(b) then
                    y <= (0 => '1', others => '0');
                else
                    y <= (others => '0');
                end if;

            when ALU_XOR  => y <= a xor b;
            when ALU_OR   => y <= a or b;
            when ALU_AND  => y <= a and b;

            -- Unused codes. A correct decoder never produces them; we still
            -- give a defined value, and every branch assigning y means no latch.
            when others   => y <= (others => '0');
        end case;
    end process;
end architecture;
