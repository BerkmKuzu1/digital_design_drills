-- tb_regfile: plain VHDL self-checking testbench for regfile.
--
-- The testbench keeps its own copy of the 32 registers (the "model") and
-- compares both read ports against it in every cycle.
--
-- One cycle, as done by the procedure cycle():
--   falling edge : drive write port and both read addresses
--   +1 ns        : check both read ports against the model   } both show the
--   just before  : check them again                          } OLD value, also
--     the rising edge                                        } for the register
--   rising edge  : the regfile writes                        } being written
--   then the model is updated, ready for the next cycle.
--
-- So every cycle where a read address equals the write address is a
-- read-during-write check, and the next cycle reading that register checks
-- that the new value arrived.
--
-- Steps:
--   1. before any write: x0 reads 0, the others read 'U' (there is no reset)
--   2. x0: write all ones to it, it must still read 0
--   3. write every register, read every register back on both ports
--   4. directed read-during-write and write-enable-off cycles
--   5. G_N_RANDOM random cycles
--   6. coverage: every register written and read on both ports, x0 write
--      attempted, read-during-write on both ports
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform(), floor()

entity tb_regfile is
    generic (
        G_N_RANDOM : positive := 5000;
        G_SEED     : positive := 1      -- change it to get other random traffic
    );
end entity;

architecture sim of tb_regfile is
    constant PERIOD : time := 10 ns;

    subtype word_t is std_logic_vector(31 downto 0);
    subtype addr_t is std_logic_vector(4 downto 0);

    signal clk      : std_logic := '0';
    signal rs1_addr : addr_t := (others => '0');
    signal rs2_addr : addr_t := (others => '0');
    signal rs1_data : word_t;
    signal rs2_data : word_t;
    signal wr_en    : std_logic := '0';
    signal wr_addr  : addr_t := (others => '0');
    signal wr_data  : word_t := (others => '0');
    signal done     : boolean := false;

    constant ZERO      : word_t := (others => '0');
    constant UNDEFINED : word_t := (others => 'U');

    function addr(n : natural) return addr_t is
    begin
        return std_logic_vector(to_unsigned(n, 5));
    end function;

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
    clk <= not clk after PERIOD / 2 when not done;

    dut : entity work.regfile
        port map (
            clk      => clk,
            rs1_addr => rs1_addr, rs1_data => rs1_data,
            rs2_addr => rs2_addr, rs2_data => rs2_data,
            wr_en    => wr_en, wr_addr => wr_addr, wr_data => wr_data);

    stim : process
        -- the model
        type regs_t is array (0 to 31) of word_t;
        variable model   : regs_t := (others => UNDEFINED);  -- never written = 'U'
        variable checks  : natural := 0;

        -- coverage counters
        type count_t is array (0 to 31) of natural;
        variable wr_count  : count_t := (others => 0);  -- writes with wr_en = '1'
        variable rd1_count : count_t := (others => 0);
        variable rd2_count : count_t := (others => 0);
        variable rdw1      : natural := 0;  -- read-during-write on port 1
        variable rdw2      : natural := 0;  -- read-during-write on port 2
        variable we_off    : natural := 0;  -- cycles with wr_en = '0'

        variable s1 : positive := G_SEED;
        variable s2 : positive := 4242;
        variable we_i, wa_i, ra1_i, ra2_i, k : natural;
        variable rnd_data : word_t;

        -- What a read of register n must show.
        impure function expected(n : natural) return word_t is
        begin
            if n = 0 then
                return ZERO;            -- x0 is hard-wired to 0
            else
                return model(n);
            end if;
        end function;

        procedure check_ports(ra1, ra2 : natural; when_str : string) is
        begin
            assert rs1_data = expected(ra1)
                report "rs1 x" & integer'image(ra1) & " " & when_str & ": got 0x"
                     & to_hstring(rs1_data) & ", expected 0x" & to_hstring(expected(ra1))
                severity failure;
            assert rs2_data = expected(ra2)
                report "rs2 x" & integer'image(ra2) & " " & when_str & ": got 0x"
                     & to_hstring(rs2_data) & ", expected 0x" & to_hstring(expected(ra2))
                severity failure;
            checks := checks + 2;
        end procedure;

        -- One clock cycle: drive, check twice (old values), let the edge
        -- write, update the model.
        procedure cycle(we : std_logic; wa : natural; wd : word_t; ra1, ra2 : natural) is
        begin
            wait until falling_edge(clk);
            wr_en    <= we;
            wr_addr  <= addr(wa);
            wr_data  <= wd;
            rs1_addr <= addr(ra1);
            rs2_addr <= addr(ra2);

            wait for 1 ns;
            check_ports(ra1, ra2, "after the inputs changed");
            wait for PERIOD / 2 - 2 ns;  -- 1 ns before the rising edge
            check_ports(ra1, ra2, "just before the clock edge");

            -- coverage
            rd1_count(ra1) := rd1_count(ra1) + 1;
            rd2_count(ra2) := rd2_count(ra2) + 1;
            if we = '1' then
                wr_count(wa) := wr_count(wa) + 1;
                if wa /= 0 and wa = ra1 then rdw1 := rdw1 + 1; end if;
                if wa /= 0 and wa = ra2 then rdw2 := rdw2 + 1; end if;
            else
                we_off := we_off + 1;
            end if;

            -- The rising edge writes the register; the model does the same.
            if we = '1' and wa /= 0 then
                model(wa) := wd;
            end if;
        end procedure;
    begin
        -- 1. Nothing written yet: x0 = 0, the rest 'U'. Port 2 goes backwards.
        for i in 0 to 31 loop
            cycle('0', 0, ZERO, i, 31 - i);
        end loop;

        -- 2. x0 ignores writes.
        cycle('1', 0, x"FFFFFFFF", 0, 0);
        cycle('1', 0, x"12345678", 0, 0);
        cycle('0', 0, ZERO, 0, 0);

        -- 3. Write every register (each gets a different value) ...
        for i in 1 to 31 loop
            cycle('1', i, std_logic_vector(to_unsigned(i * 16#01010101#, 32) xor x"A5A5A5A5"),
                  i, 0);
        end loop;
        -- ... and read every one back on both ports.
        for i in 0 to 31 loop
            cycle('0', 0, ZERO, i, 31 - i);
        end loop;

        -- 4a. Read-during-write on x5: both ports see the old value in the
        --     write cycle, the new value in the next cycle.
        cycle('1', 5, x"CAFEF00D", 5, 5);
        cycle('0', 0, ZERO, 5, 5);
        assert rs1_data = x"CAFEF00D" and rs2_data = x"CAFEF00D"
            report "x5 did not take the new value after the write cycle" severity failure;
        -- 4b. Two writes in a row to the same register, read on both ports.
        cycle('1', 9, x"11111111", 9, 9);
        cycle('1', 9, x"22222222", 9, 9);
        cycle('0', 0, ZERO, 9, 9);
        -- 4c. wr_en = '0' must not write, even with a valid address and data.
        cycle('0', 7, x"DEADBEEF", 7, 7);
        cycle('0', 0, ZERO, 7, 7);

        -- 5. Random traffic. Reads often use the write address, so
        --    read-during-write happens a lot.
        for n in 1 to G_N_RANDOM loop
            rand_int(s1, s2, 2, we_i);
            rand_int(s1, s2, 32, wa_i);
            rand_word(s1, s2, rnd_data);
            rand_int(s1, s2, 32, ra1_i);
            rand_int(s1, s2, 32, ra2_i);
            rand_int(s1, s2, 4, k);
            if k = 0 then ra1_i := wa_i; end if;
            rand_int(s1, s2, 4, k);
            if k = 0 then ra2_i := wa_i; end if;
            if we_i = 1 then
                cycle('1', wa_i, rnd_data, ra1_i, ra2_i);
            else
                cycle('0', wa_i, rnd_data, ra1_i, ra2_i);
            end if;
        end loop;

        -- 6. Coverage.
        for i in 0 to 31 loop
            assert wr_count(i) > 0
                report "coverage: x" & integer'image(i) & " never written" severity failure;
            assert rd1_count(i) > 0
                report "coverage: x" & integer'image(i) & " never read on rs1" severity failure;
            assert rd2_count(i) > 0
                report "coverage: x" & integer'image(i) & " never read on rs2" severity failure;
        end loop;
        assert rdw1 > 0   report "coverage: no read-during-write on rs1" severity failure;
        assert rdw2 > 0   report "coverage: no read-during-write on rs2" severity failure;
        assert we_off > 0 report "coverage: wr_en was never 0"           severity failure;

        report "PASS: " & integer'image(checks) & " read checks"
             & " | seed " & integer'image(G_SEED)
             & " | x0 write attempts " & integer'image(wr_count(0))
             & " | read-during-write rs1 " & integer'image(rdw1)
             & " rs2 " & integer'image(rdw2);
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    watchdog : process
    begin
        wait until done for (G_N_RANDOM + 1000) * PERIOD;
        assert done report "TIMEOUT: testbench did not finish" severity failure;
        wait;
    end process;
end architecture;
