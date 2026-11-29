-- alu_pkg: ALU operation codes for an RV32I core (see ../spec.md)
--
-- The 4-bit code is simply   instr(30) & funct3
--
--   funct3 picks the operation family (add, shift left, slt, ...).
--   instr(30) is bit 5 of funct7. RV32I uses it only to tell
--   ADD from SUB and SRL from SRA.
--
-- So the decoder copies bits straight out of the instruction and needs no
-- lookup table. The one catch: in I-type instructions bit 30 is part of the
-- immediate, so the decoder must force the top bit to '0' for every I-type
-- ALU instruction except SRLI/SRAI (funct3 = "101"). Otherwise
-- "addi x1, x1, -1024" would turn into a subtract. Full table in the spec.

library ieee;
use ieee.std_logic_1164.all;

package alu_pkg is
    -- A plain vector, not an enumeration: the decoder can build it by
    -- concatenating instruction bits, without a case statement.
    subtype alu_op_t is std_logic_vector(3 downto 0);

    --                                     bit30 funct3
    constant ALU_ADD  : alu_op_t := "0000";  -- 0   000
    constant ALU_SUB  : alu_op_t := "1000";  -- 1   000
    constant ALU_SLL  : alu_op_t := "0001";  -- 0   001
    constant ALU_SLT  : alu_op_t := "0010";  -- 0   010
    constant ALU_SLTU : alu_op_t := "0011";  -- 0   011
    constant ALU_XOR  : alu_op_t := "0100";  -- 0   100
    constant ALU_SRL  : alu_op_t := "0101";  -- 0   101
    constant ALU_SRA  : alu_op_t := "1101";  -- 1   101
    constant ALU_OR   : alu_op_t := "0110";  -- 0   110
    constant ALU_AND  : alu_op_t := "0111";  -- 0   111
    -- The other 6 codes (1001, 1010, 1011, 1100, 1110, 1111) are unused.
    -- The ALU outputs 0 for them, so the output is never undefined.

    -- Name of an operation, for testbench messages, e.g. "SRA".
    function alu_op_name(op : alu_op_t) return string;
end package;

package body alu_pkg is
    function alu_op_name(op : alu_op_t) return string is
    begin
        case op is
            when ALU_ADD  => return "ADD";
            when ALU_SUB  => return "SUB";
            when ALU_SLL  => return "SLL";
            when ALU_SLT  => return "SLT";
            when ALU_SLTU => return "SLTU";
            when ALU_XOR  => return "XOR";
            when ALU_SRL  => return "SRL";
            when ALU_SRA  => return "SRA";
            when ALU_OR   => return "OR";
            when ALU_AND  => return "AND";
            when others   => return "unused";
        end case;
    end function;
end package body;
