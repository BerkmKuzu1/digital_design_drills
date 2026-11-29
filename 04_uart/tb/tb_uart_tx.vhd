-- tb_uart_tx: plain VHDL self-checking testbench for uart_tx.
--
-- driver  : offers G_N_BYTES random bytes. Before each byte it either waits a
--           random gap (line idle) or offers the byte at once, so tx_valid is
--           already high while the previous frame is still going out
--           (back-to-back frames, and valid held while tx_ready = '0').
-- monitor : a reference UART receiver that is exact to the clock cycle.
--           It samples tx on every falling edge and checks that
--             - the idle line is '1' (and never 'U' / 'X'),
--             - the start bit is '0', the stop bit is '1',
--             - every bit lasts exactly BIT_CLKS clocks (not one more or less),
--             - the 8 data bits, LSB first, are the byte the driver sent.
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the DUT acts on the RISING edge. So there are no races.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform()

entity tb_uart_tx is
    generic (
        G_CLK_HZ  : positive := 50_000_000;
        G_BAUD    : positive := 1_000_000;
        G_N_BYTES : positive := 200
    );
end entity;

architecture sim of tb_uart_tx is
    constant CLK_PERIOD : time := 1 sec / G_CLK_HZ;
    -- The spec says: bit time = round(G_CLK_HZ / G_BAUD) clocks. Computed here
    -- again on purpose (not taken from the DUT), so a wrong DUT formula fails.
    constant BIT_CLKS : positive := (G_CLK_HZ + G_BAUD / 2) / G_BAUD;

    signal clk      : std_logic := '0';
    signal rst      : std_logic := '1';
    signal tx_valid : std_logic := '0';
    signal tx_ready : std_logic;
    signal tx_data  : std_logic_vector(7 downto 0) := (others => '0');
    signal tx       : std_logic;
    signal done     : boolean := false;

    -- Scoreboard: the driver writes every byte here, the monitor reads it back.
    type byte_array_t is array (0 to G_N_BYTES - 1) of std_logic_vector(7 downto 0);
    signal sent : byte_array_t;

    signal waits_not_ready : natural := 0;  -- driver: clocks with tx_valid = '1' but tx_ready = '0'
begin
    clk <= not clk after CLK_PERIOD / 2 when not done;

    dut : entity work.uart_tx
        generic map (G_CLK_HZ => G_CLK_HZ, G_BAUD => G_BAUD)
        port map (clk => clk, rst => rst, tx_valid => tx_valid, tx_ready => tx_ready,
                  tx_data => tx_data, tx => tx);

    driver : process
        variable seed1 : positive := 1;
        variable seed2 : positive := 2;
        variable rnd   : real;
        variable gap   : natural;
        variable byte  : std_logic_vector(7 downto 0);
    begin
        -- Reset: the line must be idle high and tx_ready low the whole time.
        for i in 1 to 5 loop
            wait until falling_edge(clk);
            assert tx = '1' report "tx is not '1' during reset" severity failure;
            assert tx_ready = '0' report "tx_ready is high during reset" severity failure;
        end loop;
        rst <= '0';
        -- Wait one more falling edge: in THIS delta cycle tx_ready still shows
        -- its reset value, so the handshake check below would read it wrong.
        wait until falling_edge(clk);

        for n in 0 to G_N_BYTES - 1 loop
            -- Half of the bytes are offered at once (back-to-back), the other
            -- half after an idle gap: let the previous frame finish, then
            -- keep the line idle for 1 clock .. 3 bit times.
            uniform(seed1, seed2, rnd);
            if rnd < 0.5 then
                while tx_ready /= '1' loop
                    wait until falling_edge(clk);
                end loop;
                uniform(seed1, seed2, rnd);
                gap := 1 + integer(rnd * real(3 * BIT_CLKS));
                for i in 1 to gap loop
                    wait until falling_edge(clk);
                end loop;
            end if;

            -- Offer a random byte and hold it until the DUT takes it.
            uniform(seed1, seed2, rnd);
            byte     := std_logic_vector(to_unsigned(integer(floor(rnd * 256.0)), 8));
            tx_data  <= byte;
            tx_valid <= '1';
            sent(n)  <= byte;

            -- tx_ready only changes on a rising edge, so the value we see on
            -- this falling edge is the value at the next rising edge.
            while tx_ready /= '1' loop
                waits_not_ready <= waits_not_ready + 1;
                wait until falling_edge(clk);
            end loop;
            wait until falling_edge(clk);  -- the rising edge in between took the byte
            tx_valid <= '0';
            tx_data  <= x"EE";             -- junk: must never appear on the line
        end loop;
        wait;
    end process;

    monitor : process
        variable got          : natural := 0;
        variable idle_clks    : natural;
        variable back_to_back : natural := 0;
        variable gaps         : natural := 0;
        variable value        : std_logic;
        variable byte         : std_logic_vector(7 downto 0);

        -- Sample one bit of the frame: n_samples falling edges in a row, all
        -- equal. The first sample is the bit value, any change after it means
        -- the bit is too short; the next bit's first sample catches "too long".
        procedure read_bit(n_samples : natural; name : string; bit_val : out std_logic) is
            variable first : std_logic;
        begin
            for i in 1 to n_samples loop
                wait until falling_edge(clk);
                if i = 1 then
                    first := tx;
                    assert tx = '0' or tx = '1'
                        report "byte " & integer'image(got) & " " & name & ": tx is "
                             & std_logic'image(tx) severity failure;
                end if;
                assert tx = first
                    report "byte " & integer'image(got) & " " & name & ": line changed after "
                         & integer'image(i - 1) & " clocks, a bit must last "
                         & integer'image(BIT_CLKS) severity failure;
            end loop;
            bit_val := first;
        end procedure;
    begin
        wait until rst = '0';  -- (the driver releases rst on a falling edge)

        while got < G_N_BYTES loop
            -- Idle: the line must be '1' until a start bit begins.
            idle_clks := 0;
            loop
                wait until falling_edge(clk);
                exit when tx = '0';
                assert tx = '1' report "idle line is " & std_logic'image(tx) severity failure;
                idle_clks := idle_clks + 1;
            end loop;
            if got > 0 then
                if idle_clks = 0 then
                    back_to_back := back_to_back + 1;  -- start right after the stop bit
                else
                    gaps := gaps + 1;
                end if;
            end if;

            -- Start bit: we already have its first sample.
            read_bit(BIT_CLKS - 1, "start bit", value);
            assert value = '0' report "start bit too short" severity failure;

            for i in 0 to 7 loop
                read_bit(BIT_CLKS, "data bit " & integer'image(i), value);
                byte(i) := value;  -- LSB first
            end loop;

            read_bit(BIT_CLKS, "stop bit", value);
            assert value = '1'
                report "byte " & integer'image(got) & ": stop bit is not '1'" severity failure;

            assert byte = sent(got)
                report "byte " & integer'image(got) & ": got 0x" & to_hstring(byte)
                     & ", expected 0x" & to_hstring(sent(got)) severity failure;
            got := got + 1;
        end loop;

        -- After the last byte the line must stay idle (no extra frame).
        for i in 1 to 3 * BIT_CLKS loop
            wait until falling_edge(clk);
            assert tx = '1' report "line not idle after the last byte" severity failure;
        end loop;

        -- Coverage: make sure the interesting cases really happened.
        assert back_to_back > 0 report "coverage: no back-to-back frames" severity failure;
        assert gaps > 0 report "coverage: no idle gaps between frames" severity failure;
        assert waits_not_ready > 0 report "coverage: tx_valid never waited for tx_ready" severity failure;

        report "PASS: " & integer'image(got) & " bytes"
             & " | " & integer'image(G_CLK_HZ) & " Hz, " & integer'image(G_BAUD) & " baud, "
             & integer'image(BIT_CLKS) & " clocks per bit"
             & " | back-to-back " & integer'image(back_to_back)
             & " | with gap " & integer'image(gaps)
             & " | clocks waiting for ready " & integer'image(waits_not_ready);
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    -- If something gets stuck (e.g. tx_ready never comes back), fail instead of hanging.
    watchdog : process
    begin
        wait for (G_N_BYTES + 5) * 15 * BIT_CLKS * CLK_PERIOD;
        assert done report "TIMEOUT: uart_tx got stuck" severity failure;
        wait;
    end process;
end architecture;
