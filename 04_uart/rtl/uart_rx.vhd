-- uart_rx: 8N1 UART receiver (see ../spec.md)
--
--   rx (async pin) --> sync_2ff --> rx_s --> edge detect --> state machine
--
--   IDLE  : wait for a falling edge on rx_s (a possible start bit)
--   START : wait half a bit, look again. Still '0' -> real start bit.
--           Back to '1' -> it was a glitch, go back to IDLE.
--   DATA  : wait one bit, sample, 8 times (LSB first). Every sample lands
--           in the middle of its bit, as far as possible from both edges.
--   STOP  : wait one bit, sample the stop bit in its middle.
--           '1' -> rx_valid pulse, '0' -> rx_frame_err pulse.
--
-- The receiver goes back to IDLE in the MIDDLE of the stop bit. The half bit
-- that is left gives it time to catch the next start edge, even when the
-- other side sends back-to-back frames and its clock is a little fast.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity uart_rx is
    generic (
        G_CLK_HZ : positive := 100_000_000;  -- clk frequency
        G_BAUD   : positive := 115_200       -- bits per second on the line
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;        -- active high, synchronous
        rx           : in  std_logic;        -- serial line, ASYNCHRONOUS to clk, idle high
        rx_valid     : out std_logic;        -- 1-clock pulse: rx_data holds a new byte
        rx_data      : out std_logic_vector(7 downto 0);
        rx_frame_err : out std_logic         -- 1-clock pulse: a frame had stop bit '0'
    );
end entity;

architecture rtl of uart_rx is
    -- Same rounding and the same 2 % check as uart_tx (see there).
    constant BIT_CLKS  : positive := (G_CLK_HZ + G_BAUD / 2) / G_BAUD;
    constant HALF_CLKS : positive := BIT_CLKS / 2;
    constant BAUD_DIFF : natural  := abs (BIT_CLKS * G_BAUD - G_CLK_HZ);

    type state_t is (IDLE, START, DATA, STOP);
    signal state : state_t := IDLE;

    signal rx_s    : std_logic;          -- rx after the synchronizer (safe to use)
    signal rx_prev : std_logic := '1';   -- rx_s one clock earlier, for the edge detector

    signal cnt     : natural range 0 to BIT_CLKS - 1 := 0;  -- clocks to wait, minus one
    signal bit_idx : natural range 0 to 7 := 0;             -- which data bit comes next
    signal shreg   : std_logic_vector(7 downto 0) := (others => '0');
begin
    assert BAUD_DIFF * 50 < G_CLK_HZ
        report "uart_rx: " & integer'image(G_CLK_HZ) & " Hz / " & integer'image(G_BAUD)
             & " baud rounds to " & integer'image(BIT_CLKS)
             & " clocks per bit, the baud rate error is 2 % or more"
        severity failure;

    -- One clock of uncertainty (where the start edge falls between two clock
    -- edges) must be small against half a bit, or the samples drift too close
    -- to the bit edges. 8 clocks per bit is about the lowest sensible value.
    assert BIT_CLKS >= 8
        report "uart_rx: need at least 8 clocks per bit, got " & integer'image(BIT_CLKS)
        severity failure;

    -- rx comes from another chip: it is not related to clk at all. Never use
    -- it directly. G_INIT = '1' because the idle line is high: no fake start
    -- bit at power-up.
    sync : entity work.sync_2ff
        generic map (G_STAGES => 2, G_INIT => '1')
        port map (clk_dst => clk, d_async => rx, q => rx_s);

    process (clk)
    begin
        if rising_edge(clk) then
            -- Not reset on purpose: it only follows rx_s. If the line is low
            -- when reset ends, we then wait for a real high-to-low edge.
            rx_prev <= rx_s;

            -- Default: the output pulses last one clock.
            rx_valid     <= '0';
            rx_frame_err <= '0';

            if rst = '1' then
                state   <= IDLE;
                cnt     <= 0;
                bit_idx <= 0;
                rx_data <= (others => '0');
            else
                case state is
                    when IDLE =>
                        if rx_prev = '1' and rx_s = '0' then
                            -- Falling edge: maybe a start bit. Go to its middle.
                            cnt   <= HALF_CLKS - 1;
                            state <= START;
                        end if;

                    when START =>
                        if cnt /= 0 then
                            cnt <= cnt - 1;
                        elsif rx_s = '0' then
                            -- Still low in the middle: a real start bit.
                            -- From here, every sample is one full bit later.
                            cnt     <= BIT_CLKS - 1;
                            bit_idx <= 0;
                            state   <= DATA;
                        else
                            -- High again: a glitch shorter than half a bit. Ignore it.
                            state <= IDLE;
                        end if;

                    when DATA =>
                        if cnt /= 0 then
                            cnt <= cnt - 1;
                        else
                            -- Middle of data bit bit_idx. LSB comes first, so
                            -- shift in from the top: after 8 bits d0 is at bit 0.
                            shreg <= rx_s & shreg(7 downto 1);
                            cnt   <= BIT_CLKS - 1;
                            if bit_idx = 7 then
                                state <= STOP;
                            else
                                bit_idx <= bit_idx + 1;
                            end if;
                        end if;

                    when STOP =>
                        if cnt /= 0 then
                            cnt <= cnt - 1;
                        else
                            -- Middle of the stop bit.
                            if rx_s = '1' then
                                rx_data  <= shreg;
                                rx_valid <= '1';
                            else
                                rx_frame_err <= '1';  -- stop bit must be '1'; drop the byte
                            end if;
                            state <= IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
