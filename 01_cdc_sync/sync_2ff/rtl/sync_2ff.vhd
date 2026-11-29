-- sync_2ff: single-bit synchronizer (see ../spec.md)
--
--   d_async --> [FF] --> [FF] --> q      (all FFs on clk_dst)
--
-- The first FF may go metastable. The second one gives it a full
-- clock period to settle. No reset: after G_STAGES clocks the chain
-- shows the real input anyway.

library ieee;
use ieee.std_logic_1164.all;

entity sync_2ff is
    generic (
        G_STAGES : positive  := 2;    -- number of FFs, at least 2
        G_INIT   : std_logic := '0'   -- start value of every FF
    );
    port (
        clk_dst : in  std_logic;
        d_async : in  std_logic;
        q       : out std_logic
    );
end entity;

architecture rtl of sync_2ff is
    -- bit 0 = first FF, bit G_STAGES-1 = last FF
    signal regs : std_logic_vector(G_STAGES-1 downto 0) := (others => G_INIT);

    -- Tell Vivado: these FFs are a synchronizer, keep them together.
    attribute ASYNC_REG : string;
    attribute ASYNC_REG of regs : signal is "TRUE";
begin
    assert G_STAGES >= 2
        report "sync_2ff: G_STAGES must be at least 2"
        severity failure;

    process (clk_dst)
    begin
        if rising_edge(clk_dst) then
            regs <= regs(G_STAGES-2 downto 0) & d_async;  -- shift left, new bit in at 0
        end if;
    end process;

    q <= regs(G_STAGES-1);
end architecture;
