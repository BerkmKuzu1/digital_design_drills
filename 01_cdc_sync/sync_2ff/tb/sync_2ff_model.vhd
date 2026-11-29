-- sync_2ff SIMULATION MODEL: a drop-in replacement for rtl/sync_2ff.vhd.
--
-- Same entity, same ports, same chain. One difference:
-- if d_async changed shortly before a clk_dst edge (less than WINDOW before
-- it), the first FF randomly captures the OLD or the NEW value. That is what a
-- metastable FF looks like from the outside: it settles one way or the other.
--
-- How to use: compile THIS file INSTEAD OF rtl/sync_2ff.vhd. Every sync_2ff
-- in the design then behaves like real hardware. Never synthesize this file.
--
-- WINDOW is much bigger than a real setup/hold window (tens of ps) so the
-- effect shows up often in a short simulation. It must stay shorter than the
-- fastest source clock period: a correct Gray-coded pointer changes at most
-- one bit per source clock, so at most one bit can be "uncertain" per edge.

library ieee;
use ieee.std_logic_1164.all;
use ieee.math_real.all;  -- uniform()

entity sync_2ff is
    generic (
        G_STAGES : positive  := 2;
        G_INIT   : std_logic := '0'
    );
    port (
        clk_dst : in  std_logic;
        d_async : in  std_logic;
        q       : out std_logic
    );
end entity;

architecture sim_model of sync_2ff is
    constant WINDOW : time := 2 ns;

    signal regs : std_logic_vector(G_STAGES-1 downto 0) := (others => G_INIT);

    -- Every instance gets its own random sequence, made from its name
    -- (e.g. ":async_fifo:g_sync(3):sync_w2r:regs"). Bits must decide independently.
    function seed_from(name : string) return positive is
        variable h : natural := 7;
    begin
        for i in name'range loop
            h := (h * 31 + character'pos(name(i))) mod 1000003;
        end loop;
        return h + 1;
    end function;
begin
    assert G_STAGES >= 2
        report "sync_2ff: G_STAGES must be at least 2"
        severity failure;

    process (clk_dst)
        variable seed1  : positive := seed_from(regs'path_name);
        variable seed2  : positive := 4711;
        variable coin   : real;
        variable sample : std_logic;
    begin
        if rising_edge(clk_dst) then
            sample := d_async;
            if d_async'last_event < WINDOW then
                -- d_async moved right before this edge: metastable, flip a coin.
                uniform(seed1, seed2, coin);
                if coin < 0.5 then
                    sample := d_async'last_value;  -- settled to the OLD value
                end if;
            end if;
            regs <= regs(G_STAGES-2 downto 0) & sample;
        end if;
    end process;

    q <= regs(G_STAGES-1);
end architecture;
