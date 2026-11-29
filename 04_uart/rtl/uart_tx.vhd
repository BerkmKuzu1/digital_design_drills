-- uart_tx: 8N1 UART transmitter (see ../spec.md)
--
-- One frame on the tx line, LSB first, idle high:
--
--   idle | start | d0 | d1 | d2 | d3 | d4 | d5 | d6 | d7 | stop | idle ...
--    1   |   0   |      the byte, lowest bit first       |  1   |  1
--
-- Every bit lasts BIT_CLKS clock cycles. The whole frame is loaded into a
-- 10-bit shift register and shifted out from bit 0. tx is bit 0 of that
-- register, so the pin comes straight from a flip-flop and never glitches.
--
-- Handshake: a byte is taken on a rising edge where tx_valid = '1' and
-- tx_ready = '1'. tx_ready is high while idle and also in the very last
-- clock of the stop bit, so a waiting byte starts right after the stop bit
-- (back-to-back frames are exactly 10 bits long, no gap).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart_tx is
    generic (
        G_CLK_HZ : positive := 100_000_000;  -- clk frequency
        G_BAUD   : positive := 115_200       -- bits per second on the line
    );
    port (
        clk      : in  std_logic;
        rst      : in  std_logic;            -- active high, synchronous
        tx_valid : in  std_logic;            -- tx_data holds a byte to send
        tx_ready : out std_logic;            -- the transmitter can take a byte
        tx_data  : in  std_logic_vector(7 downto 0);
        tx       : out std_logic             -- serial line, idle high
    );
end entity;

architecture rtl of uart_tx is
    -- Clocks per bit, rounded to the nearest integer: round(a / b) = (a + b/2) / b.
    constant BIT_CLKS : positive := (G_CLK_HZ + G_BAUD / 2) / G_BAUD;

    -- The rounding makes the real baud rate (G_CLK_HZ / BIT_CLKS) slightly off.
    -- Relative error = (BIT_CLKS * G_BAUD - G_CLK_HZ) / G_CLK_HZ.
    -- Example: 100 MHz / 115200 = 868.06 -> 868 clocks, error -0.0064 %.
    -- Kept in integers (no reals, no overflow):
    --   |error| < 2 %   <=>   |BIT_CLKS * G_BAUD - G_CLK_HZ| * 50 < G_CLK_HZ
    constant BAUD_DIFF : natural := abs (BIT_CLKS * G_BAUD - G_CLK_HZ);

    -- The frame, sent from bit 0 upwards. Bit 0 is what is on the line now.
    signal shreg : std_logic_vector(9 downto 0) := (others => '1');

    -- Position inside the frame:
    --   baud_cnt  = clocks left in the current bit, minus one
    --   bits_left = bits still to send after the current one
    -- Both 0 means: the current bit is in its last clock, and nothing follows.
    -- That is both "idle" and "last clock of the stop bit" (the line is '1'
    -- in both cases), which is why one condition gives tx_ready.
    signal baud_cnt  : natural range 0 to BIT_CLKS - 1 := 0;
    signal bits_left : natural range 0 to 9 := 0;

    signal ready_i : std_logic;
begin
    -- Checked once at the start of the simulation (and by synthesis):
    -- a wrong G_CLK_HZ / G_BAUD pair stops everything with a clear message.
    assert BAUD_DIFF * 50 < G_CLK_HZ
        report "uart_tx: " & integer'image(G_CLK_HZ) & " Hz / " & integer'image(G_BAUD)
             & " baud rounds to " & integer'image(BIT_CLKS)
             & " clocks per bit, the baud rate error is 2 % or more"
        severity failure;

    ready_i  <= '1' when baud_cnt = 0 and bits_left = 0 else '0';
    tx_ready <= ready_i and not rst;  -- never offer a handshake during reset
    tx       <= shreg(0);

    process (clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                shreg     <= (others => '1');  -- line idle (high)
                baud_cnt  <= 0;
                bits_left <= 0;
            elsif tx_valid = '1' and ready_i = '1' then
                -- Handshake: take the byte. Frame from bit 0 up:
                -- start bit '0', the data LSB first, stop bit '1'.
                shreg     <= '1' & tx_data & '0';
                baud_cnt  <= BIT_CLKS - 1;
                bits_left <= 9;
            elsif baud_cnt /= 0 then
                baud_cnt <= baud_cnt - 1;              -- still inside this bit
            elsif bits_left /= 0 then
                shreg     <= '1' & shreg(9 downto 1);  -- next bit onto the line
                baud_cnt  <= BIT_CLKS - 1;
                bits_left <= bits_left - 1;
            end if;
            -- Otherwise idle: shreg(0) is the old stop bit, so the line stays '1'.
        end if;
    end process;
end architecture;
