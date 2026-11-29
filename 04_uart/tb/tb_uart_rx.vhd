-- tb_uart_rx: plain VHDL self-checking testbench for uart_rx.
--
-- stimulus : a reference UART transmitter (procedure send_frame). It drives
--            the rx pin with "wait for <bit time>", in real time, NOT from the
--            DUT clock: the edges land at arbitrary moments between clock
--            edges, like a real line from another chip. Phases:
--              1. random bytes at the nominal baud rate, random idle gaps
--                 (often none: back-to-back frames)
--              2. baud mismatch sweep: the sender's bit time is -3 % .. +3 %
--                 off, back-to-back frames (the hardest case)
--              3. framing errors: some frames have stop bit '0'
--              4. glitches: short low pulses on the idle line
-- monitor  : looks at rx_valid / rx_frame_err on every falling edge and
--            compares each output with the list of expected results
--            (exp_data / exp_err), in order. A glitch expects nothing.
--
-- The rx pin is the one input that is NOT driven on the falling edge: it is
-- asynchronous by definition, so testing it at random times is the point.
-- All other inputs follow the usual rule (drive and sample on the falling
-- edge, the DUT acts on the rising edge).
--
-- Run:  make vhdl   (in this folder). The Makefile runs it twice: with the
-- real sync_2ff and with sync_2ff_model.vhd (random metastability delay).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform(), floor()

entity tb_uart_rx is
    generic (
        G_CLK_HZ  : positive := 50_000_000;
        G_BAUD    : positive := 1_000_000;
        G_N_BYTES : positive := 30          -- frames per phase / per sweep point
    );
end entity;

architecture sim of tb_uart_rx is
    constant CLK_PERIOD  : time     := 1 sec / G_CLK_HZ;
    constant BIT_CLKS    : positive := (G_CLK_HZ + G_BAUD / 2) / G_BAUD;
    constant HALF_CLKS   : positive := BIT_CLKS / 2;
    -- The sender uses the EXACT bit time 1 / G_BAUD. The DUT uses the rounded
    -- BIT_CLKS, so its rounding error is part of the mismatch we test.
    constant NOMINAL_BIT : time     := 1 sec / G_BAUD;

    -- Sweep points, in per mille of the nominal bit time (+30 = sender 3 % slower).
    type int_array_t is array (natural range <>) of integer;
    constant SWEEP : int_array_t := (-30, -20, -10, 0, 10, 20, 30);

    constant MAX_EVENTS : positive := (4 + SWEEP'length) * G_N_BYTES;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal rx           : std_logic := '1';  -- idle high
    signal rx_valid     : std_logic;
    signal rx_data      : std_logic_vector(7 downto 0);
    signal rx_frame_err : std_logic;
    signal done         : boolean := false;

    -- Scoreboard: one entry per frame sent, in order.
    type byte_array_t is array (0 to MAX_EVENTS - 1) of std_logic_vector(7 downto 0);
    type bool_array_t is array (0 to MAX_EVENTS - 1) of boolean;
    signal exp_data : byte_array_t;
    signal exp_err  : bool_array_t;   -- true: this frame must give rx_frame_err
    signal n_exp    : natural := 0;   -- entries written by the stimulus
    signal n_got    : natural := 0;   -- outputs checked by the monitor
    signal n_errs   : natural := 0;   -- rx_frame_err pulses seen
begin
    clk <= not clk after CLK_PERIOD / 2 when not done;

    dut : entity work.uart_rx
        generic map (G_CLK_HZ => G_CLK_HZ, G_BAUD => G_BAUD)
        port map (clk => clk, rst => rst, rx => rx, rx_valid => rx_valid,
                  rx_data => rx_data, rx_frame_err => rx_frame_err);

    stimulus : process
        variable seed1 : positive := 5;
        variable seed2 : positive := 6;
        variable rnd   : real;
        variable n     : natural := 0;  -- local copy of n_exp
        variable byte  : std_logic_vector(7 downto 0);
        variable bad   : boolean;
        variable back_to_back : natural := 0;
        variable glitches     : natural := 0;

        impure function random_byte return std_logic_vector is
        begin
            uniform(seed1, seed2, rnd);
            return std_logic_vector(to_unsigned(integer(floor(rnd * 256.0)), 8));
        end function;

        -- Reference transmitter: one 8N1 frame, LSB first.
        procedure send_frame(data : std_logic_vector(7 downto 0);
                             bit_time : time; stop_bit : std_logic) is
        begin
            rx <= '0';                          -- start bit
            wait for bit_time;
            for i in 0 to 7 loop
                rx <= data(i);
                wait for bit_time;
            end loop;
            rx <= stop_bit;                     -- '1', or '0' for a framing error
            wait for bit_time;
            rx <= '1';                          -- idle
        end procedure;

        -- Write the result this frame must produce into the scoreboard.
        procedure expect(data : std_logic_vector(7 downto 0); is_err : boolean) is
        begin
            exp_data(n) <= data;
            exp_err(n)  <= is_err;
            n := n + 1;
            n_exp <= n;
        end procedure;

        -- Idle line for a random time between 0 and max_bits bit times
        -- (any value, not a multiple of the clock period).
        procedure random_gap(max_bits : real) is
        begin
            uniform(seed1, seed2, rnd);
            wait for rnd * max_bits * NOMINAL_BIT;
        end procedure;
    begin
        wait for 10 * CLK_PERIOD;
        wait until falling_edge(clk);
        rst <= '0';
        random_gap(1.0);

        -- 1. Random bytes, nominal baud, random gaps (half of them none).
        for i in 1 to G_N_BYTES loop
            byte := random_byte;
            expect(byte, false);
            send_frame(byte, NOMINAL_BIT, '1');
            uniform(seed1, seed2, rnd);
            if rnd < 0.5 then
                back_to_back := back_to_back + 1;
            else
                random_gap(2.0);
            end if;
        end loop;

        -- 2. Baud mismatch sweep. Back-to-back frames: then a late stop-bit
        --    sample runs into the next start bit, so mistakes cannot hide.
        for s in SWEEP'range loop
            for i in 1 to G_N_BYTES loop
                byte := random_byte;
                expect(byte, false);
                send_frame(byte, NOMINAL_BIT * (1000 + SWEEP(s)) / 1000, '1');
                back_to_back := back_to_back + 1;
            end loop;
            random_gap(2.0);
        end loop;

        -- 3. Framing errors: about half the frames get stop bit '0'.
        --    After a bad frame the line must go high for a while, or the
        --    receiver never sees the falling edge of the next start bit.
        for i in 1 to G_N_BYTES loop
            byte := random_byte;
            uniform(seed1, seed2, rnd);
            bad := rnd < 0.5 or i = 1;  -- at least one bad frame
            expect(byte, bad);
            if bad then
                send_frame(byte, NOMINAL_BIT, '0');
                wait for NOMINAL_BIT;
            else
                send_frame(byte, NOMINAL_BIT, '1');
            end if;
            random_gap(1.0);
        end loop;

        -- 4. Glitches on the idle line: low pulses from 2 clocks (long enough
        --    to get through the synchronizer, so the receiver really starts)
        --    up to HALF_CLKS - 1 clocks (still shorter than half a bit).
        --    None of them may produce a byte. A good byte after each one
        --    shows the receiver is still in step.
        for i in 1 to G_N_BYTES loop
            uniform(seed1, seed2, rnd);
            rx <= '0';
            wait for CLK_PERIOD * 2 + rnd * real(HALF_CLKS - 3) * CLK_PERIOD;
            rx <= '1';
            glitches := glitches + 1;
            wait for NOMINAL_BIT;
            random_gap(1.0);

            byte := random_byte;
            expect(byte, false);
            send_frame(byte, NOMINAL_BIT, '1');
            random_gap(1.0);
        end loop;

        -- Everything is out: wait for the last result, then check the count.
        wait for 2 * NOMINAL_BIT;
        wait until falling_edge(clk);
        assert n_got = n_exp
            report "expected " & integer'image(n_exp) & " results, the receiver gave "
                 & integer'image(n_got) severity failure;

        -- Coverage: make sure the interesting cases really happened.
        assert back_to_back > 0 report "coverage: no back-to-back frames" severity failure;
        assert n_errs > 0 report "coverage: no framing error seen" severity failure;
        assert glitches > 0 report "coverage: no glitch sent" severity failure;

        report "PASS: " & integer'image(n_got) & " frames"
             & " | " & integer'image(G_CLK_HZ) & " Hz, " & integer'image(G_BAUD) & " baud, "
             & integer'image(BIT_CLKS) & " clocks per bit"
             & " | mismatch -3 % .. +3 % ok"
             & " | back-to-back " & integer'image(back_to_back)
             & " | frame errors " & integer'image(n_errs)
             & " | glitches rejected " & integer'image(glitches);
        done <= true;  -- stops the clock, the simulation ends
        wait;
    end process;

    monitor : process
    begin
        wait until falling_edge(clk);
        if rx_valid = '1' or rx_frame_err = '1' then
            assert not (rx_valid = '1' and rx_frame_err = '1')
                report "rx_valid and rx_frame_err at the same time" severity failure;
            assert n_got < n_exp
                report "unexpected output (glitch accepted?): rx_valid=" & std_logic'image(rx_valid)
                     & " rx_data=0x" & to_hstring(rx_data) severity failure;

            if exp_err(n_got) then
                assert rx_frame_err = '1'
                    report "frame " & integer'image(n_got) & ": stop bit was '0', expected rx_frame_err, got byte 0x"
                         & to_hstring(rx_data) severity failure;
                n_errs <= n_errs + 1;
            else
                assert rx_valid = '1'
                    report "frame " & integer'image(n_got) & ": unexpected rx_frame_err, expected 0x"
                         & to_hstring(exp_data(n_got)) severity failure;
                assert rx_data = exp_data(n_got)
                    report "frame " & integer'image(n_got) & ": got 0x" & to_hstring(rx_data)
                         & ", expected 0x" & to_hstring(exp_data(n_got)) severity failure;
            end if;
            n_got <= n_got + 1;
        end if;
    end process;

    -- If the receiver gets stuck, fail instead of running forever.
    watchdog : process
    begin
        wait for MAX_EVENTS * 20 * NOMINAL_BIT;
        assert done report "TIMEOUT: uart_rx test got stuck" severity failure;
        wait;
    end process;
end architecture;
