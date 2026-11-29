-- uart_loopback: uart_tx wired straight into uart_rx (see ../spec.md)
--
--   tx_valid/tx_data --> uart_tx --line--> uart_rx --> rx_valid/rx_data
--                                    |
--                                    +--> line (output, so a test can watch it)
--
-- Only a test top: it proves that our transmitter and our receiver agree,
-- and gives synthesis one top that contains both. In a real design the line
-- would leave the chip on one pin and come back on another.

library ieee;
use ieee.std_logic_1164.all;

entity uart_loopback is
    generic (
        G_CLK_HZ : positive := 100_000_000;
        G_BAUD   : positive := 115_200
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;  -- active high, synchronous
        tx_valid     : in  std_logic;
        tx_ready     : out std_logic;
        tx_data      : in  std_logic_vector(7 downto 0);
        rx_valid     : out std_logic;
        rx_data      : out std_logic_vector(7 downto 0);
        rx_frame_err : out std_logic;
        line         : out std_logic   -- the serial line between the two
    );
end entity;

architecture rtl of uart_loopback is
    signal line_i : std_logic;
begin
    tx_inst : entity work.uart_tx
        generic map (G_CLK_HZ => G_CLK_HZ, G_BAUD => G_BAUD)
        port map (clk => clk, rst => rst, tx_valid => tx_valid, tx_ready => tx_ready,
                  tx_data => tx_data, tx => line_i);

    rx_inst : entity work.uart_rx
        generic map (G_CLK_HZ => G_CLK_HZ, G_BAUD => G_BAUD)
        port map (clk => clk, rst => rst, rx => line_i, rx_valid => rx_valid,
                  rx_data => rx_data, rx_frame_err => rx_frame_err);

    line <= line_i;
end architecture;
