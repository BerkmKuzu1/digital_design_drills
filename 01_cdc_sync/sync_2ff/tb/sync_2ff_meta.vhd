-- sync_2ff_meta: SIMULATION ONLY. The real sync_2ff plus a metastability model.
--
-- In real hardware, when d_async changes close to a clock edge, the first FF
-- can settle to the old value, so the new value arrives one clock later.
-- RTL simulation never does this, so we fake it here:
-- each time d_async changes, flip a coin.
--   heads: pass the change on now        -> normal latency
--   tails: hold it until after the next edge -> one extra clock of latency

library ieee;
use ieee.std_logic_1164.all;
use ieee.math_real.all;  -- uniform()

entity sync_2ff_meta is
    generic (
        G_STAGES : positive := 2;
        G_SEED   : positive := 1   -- use a different seed for each instance
    );
    port (
        clk_dst : in  std_logic;
        d_async : in  std_logic;
        q       : out std_logic
    );
end entity;

architecture sim of sync_2ff_meta is
    signal d_late : std_logic := '0';  -- d_async, sometimes one clock late
begin
    process
        variable seed1 : positive := G_SEED;
        variable seed2 : positive := 12345;
        variable coin  : real;
    begin
        wait on d_async;
        uniform(seed1, seed2, coin);
        if coin >= 0.5 then
            wait until rising_edge(clk_dst);  -- the first FF "misses" this edge
        end if;
        d_late <= d_async;
    end process;

    dut : entity work.sync_2ff
        generic map (G_STAGES => G_STAGES)
        port map (clk_dst => clk_dst, d_async => d_late, q => q);
end architecture;
