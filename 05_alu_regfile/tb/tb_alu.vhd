-- tb_alu: plain VHDL self-checking testbench for alu.
--
-- The ALU has no clock, so every check is: put a, b, op on the inputs,
-- wait 1 ns for the logic to settle, compare y with the expected value.
--
-- The expected value comes from ref_alu() below. It is written on purpose
-- in a DIFFERENT way from the RTL (shifts one bit at a time in a loop, SUB as
-- a + not b + 1, SLT from the sign bits), so a mistake copied from the RTL
-- into the model is unlikely.
--
-- Steps:
--   1. the op codes really are  instr(30) & funct3  (what the decoder relies on)
--   2. every pair of corner values, for every op
--   3. G_N_RANDOM random vectors, random op
--   4. the 6 unused op codes give 0
--   5. coverage: fail if an important case never happened
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform(), floor()

use work.alu_pkg.all;

entity tb_alu is
    generic (
        G_N_RANDOM : positive := 20000;
        G_SEED     : positive := 1      -- change it to get other random vectors
    );
end entity;

architecture sim of tb_alu is
    subtype word_t is std_logic_vector(31 downto 0);

    signal a, b, y : word_t := (others => '0');
    signal op      : alu_op_t := ALU_ADD;
    signal done    : boolean := false;

    -- The 10 real operations, so we can pick one by index.
    type op_list_t is array (natural range <>) of alu_op_t;
    constant OPS : op_list_t(0 to 9) := (ALU_ADD, ALU_SUB, ALU_SLL, ALU_SLT, ALU_SLTU,
                                         ALU_XOR, ALU_SRL, ALU_SRA, ALU_OR, ALU_AND);
    -- The same ops as RV32I defines them: funct3 and bit 30 (funct7(5)).
    type funct3_list_t is array (0 to 9) of std_logic_vector(2 downto 0);
    constant FUNCT3 : funct3_list_t := ("000", "000", "001", "010", "011",
                                        "100", "101", "101", "110", "111");
    constant BIT30  : std_logic_vector(0 to 9) := "0100000100";

    constant UNUSED : op_list_t(0 to 5) := ("1001", "1010", "1011", "1100", "1110", "1111");

    -- Values where ALUs usually break.
    type word_list_t is array (natural range <>) of word_t;
    constant CORNERS : word_list_t := (
        x"00000000", x"00000001", x"00000002", x"FFFFFFFF",  -- 0, 1, 2, -1
        x"7FFFFFFF", x"80000000", x"80000001",               -- largest, smallest signed
        x"0000001F", x"00000020", x"00000021", x"0000003F",  -- shift by 31, 32, 33, 63
        x"55555555", x"AAAAAAAA");

    ---------------------------------------------------------------------------
    -- Reference model (RV32I semantics)
    ---------------------------------------------------------------------------
    function ref_alu(o : alu_op_t; x, z : word_t) return word_t is
        constant SH : natural := to_integer(unsigned(z(4 downto 0)));  -- low 5 bits only
        variable r  : word_t;
    begin
        case o is
            when ALU_ADD => r := std_logic_vector(unsigned(x) + unsigned(z));
            when ALU_SUB => r := std_logic_vector(unsigned(x) + unsigned(not z) + 1);
            when ALU_SLL =>
                r := x;
                for i in 1 to SH loop r := r(30 downto 0) & '0'; end loop;
            when ALU_SRL =>
                r := x;
                for i in 1 to SH loop r := '0' & r(31 downto 1); end loop;
            when ALU_SRA =>
                r := x;
                for i in 1 to SH loop r := x(31) & r(31 downto 1); end loop;
            when ALU_SLT =>
                -- Signs differ: the negative one is smaller.
                -- Same sign: an unsigned compare gives the right answer.
                r := (others => '0');
                if x(31) /= z(31) then
                    r(0) := x(31);
                elsif unsigned(x) < unsigned(z) then
                    r(0) := '1';
                end if;
            when ALU_SLTU =>
                r := (others => '0');
                if unsigned(x) < unsigned(z) then
                    r(0) := '1';
                end if;
            when ALU_XOR => r := x xor z;
            when ALU_OR  => r := x or z;
            when ALU_AND => r := x and z;
            when others  => r := (others => '0');
        end case;
        return r;
    end function;

    -- Random 32-bit word from two 16-bit halves.
    procedure rand_word(variable s1, s2 : inout positive; variable w : out word_t) is
        variable rnd : real;
        variable hi, lo : natural;
    begin
        uniform(s1, s2, rnd); hi := natural(floor(rnd * 65536.0));
        uniform(s1, s2, rnd); lo := natural(floor(rnd * 65536.0));
        w := std_logic_vector(to_unsigned(hi, 16)) & std_logic_vector(to_unsigned(lo, 16));
    end procedure;

    procedure rand_int(variable s1, s2 : inout positive; n : positive; variable k : out natural) is
        variable rnd : real;
    begin
        uniform(s1, s2, rnd);
        k := natural(floor(rnd * real(n)));
    end procedure;
begin
    dut : entity work.alu port map (a => a, b => b, op => op, y => y);

    stim : process
        variable s1 : positive := G_SEED;
        variable s2 : positive := 7777;
        variable va, vb, exp : word_t;
        variable k, n        : natural;
        variable checks      : natural := 0;

        -- coverage counters
        type count_t is array (0 to 9) of natural;
        variable op_count    : count_t := (others => 0);
        variable slt_differs : natural := 0;  -- SLT /= SLTU (mixed signs)
        variable slt_one     : natural := 0;  -- SLT gave 1
        variable sltu_one    : natural := 0;  -- SLTU gave 1
        variable sra_neg     : natural := 0;  -- SRA of a negative number, shift > 0
        variable big_shamt   : natural := 0;  -- shift with upper bits of b set
        variable overflow    : natural := 0;  -- ADD/SUB signed overflow

        -- Apply one vector, check it, update the coverage counters.
        procedure check(i : natural; x, z : word_t) is
            variable o : alu_op_t;
        begin
            o  := OPS(i);
            a  <= x;
            b  <= z;
            op <= o;
            wait for 1 ns;
            exp := ref_alu(o, x, z);
            assert y = exp
                report alu_op_name(o) & " a=0x" & to_hstring(x) & " b=0x" & to_hstring(z)
                     & ": got 0x" & to_hstring(y) & ", expected 0x" & to_hstring(exp)
                severity failure;
            checks := checks + 1;

            op_count(i) := op_count(i) + 1;
            if ref_alu(ALU_SLT, x, z) /= ref_alu(ALU_SLTU, x, z) then
                slt_differs := slt_differs + 1;
            end if;
            if o = ALU_SLT and exp(0) = '1' then slt_one := slt_one + 1; end if;
            if o = ALU_SLTU and exp(0) = '1' then sltu_one := sltu_one + 1; end if;
            if o = ALU_SRA and x(31) = '1' and unsigned(z(4 downto 0)) /= 0 then
                sra_neg := sra_neg + 1;
            end if;
            if (o = ALU_SLL or o = ALU_SRL or o = ALU_SRA) and unsigned(z(31 downto 5)) /= 0 then
                big_shamt := big_shamt + 1;
            end if;
            -- Signed overflow: inputs have the same sign (ADD) or different
            -- signs (SUB), and the result has the other sign.
            if (o = ALU_ADD and x(31) = z(31) and exp(31) /= x(31))
               or (o = ALU_SUB and x(31) /= z(31) and exp(31) /= x(31)) then
                overflow := overflow + 1;
            end if;
        end procedure;
    begin
        -- 1. The encoding the decoder relies on: op = bit30 & funct3.
        for i in OPS'range loop
            assert OPS(i) = BIT30(i) & FUNCT3(i)
                report alu_op_name(OPS(i)) & " is not encoded as bit30 & funct3"
                severity failure;
        end loop;

        -- 2. Every corner pair, every op.
        for i in OPS'range loop
            for ia in CORNERS'range loop
                for ib in CORNERS'range loop
                    check(i, CORNERS(ia), CORNERS(ib));
                end loop;
            end loop;
        end loop;
        report "corner vectors done: " & integer'image(checks);

        -- 3. Random vectors. A quarter of the operands are corner values,
        --    the rest are fully random.
        for n_vec in 1 to G_N_RANDOM loop
            rand_word(s1, s2, va);
            rand_word(s1, s2, vb);
            rand_int(s1, s2, 4, n);
            if n = 0 then rand_int(s1, s2, CORNERS'length, k); va := CORNERS(k); end if;
            rand_int(s1, s2, 4, n);
            if n = 0 then rand_int(s1, s2, CORNERS'length, k); vb := CORNERS(k); end if;
            rand_int(s1, s2, OPS'length, k);
            check(k, va, vb);
        end loop;

        -- 4. Unused codes must give 0.
        for i in UNUSED'range loop
            for ia in CORNERS'range loop
                a  <= CORNERS(ia);
                b  <= x"FFFFFFFF";
                op <= UNUSED(i);
                wait for 1 ns;
                assert y = x"00000000"
                    report "unused op " & to_string(UNUSED(i)) & " gave 0x" & to_hstring(y)
                    severity failure;
                checks := checks + 1;
            end loop;
        end loop;

        -- 5. Coverage: a test that never hit these cases proves little.
        for i in OPS'range loop
            assert op_count(i) > 0
                report "coverage: " & alu_op_name(OPS(i)) & " never tested" severity failure;
        end loop;
        assert slt_differs > 0 report "coverage: SLT and SLTU never disagreed" severity failure;
        assert slt_one     > 0 report "coverage: SLT never gave 1"              severity failure;
        assert sltu_one    > 0 report "coverage: SLTU never gave 1"             severity failure;
        assert sra_neg     > 0 report "coverage: no SRA of a negative number"   severity failure;
        assert big_shamt   > 0 report "coverage: no shift with b >= 32"         severity failure;
        assert overflow    > 0 report "coverage: no signed ADD/SUB overflow"    severity failure;

        report "PASS: " & integer'image(checks) & " ALU vectors"
             & " | seed " & integer'image(G_SEED)
             & " | SLT/SLTU differ " & integer'image(slt_differs)
             & " | SRA negative " & integer'image(sra_neg)
             & " | shift b>=32 " & integer'image(big_shamt)
             & " | overflow " & integer'image(overflow);
        done <= true;
        wait;
    end process;

    -- Should never fire: the stimulus has no waits that can hang. It is
    -- here so a future change can never make the simulation run forever.
    watchdog : process
    begin
        wait until done for (G_N_RANDOM + 10000) * 2 ns;
        assert done report "TIMEOUT: testbench did not finish" severity failure;
        wait;
    end process;
end architecture;
