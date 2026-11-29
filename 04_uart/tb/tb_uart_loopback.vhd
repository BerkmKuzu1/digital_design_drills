-- tb_uart_loopback: plain VHDL self-checking testbench for uart_loopback
-- (our uart_tx wired into our uart_rx).
--
-- driver  : offers G_N_BYTES random bytes, half of them back-to-back, half
--           after a random idle gap.
-- monitor : every rx_valid must carry the next byte the driver sent, in
--           order; rx_frame_err must never happen.
--
-- Rule used everywhere: drive inputs and look at outputs on the FALLING
-- edge; the DUT acts on the RISING edge.
--
-- Run:  make vhdl   (in this folder)

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;  -- uniform(), floor()

entity tb_uart_loopback is
    generic (
        G_CLK_HZ  : positive := 50_000_000;
        G_BAUD    : positive := 1_000_000;
        G_N_BYTES : positive := 200
    );
end entity;

architecture sim of tb_uart_loopback is
    constant CLK_PERIOD : time     := 1 sec / G_CLK_HZ;
    constant BIT_CLKS   : positive := (G_CLK_HZ + G_BAUD / 2) / G_BAUD;

    signal clk          : std_logic := '0';
    signal rst          : std_logic := '1';
    signal tx_valid     : std_logic := '0';
    signal tx_ready     : std_logic;
    signal tx_data      : std_logic_vector(7 downto 0) := (others => '0');
    signal rx_valid     : std_logic;
    signal rx_data      : std_logic_vector(7 downto 0);
    signal rx_frame_err : std_logic;
    signal line         : std_logic;
    signal done         : boolean := false;

    type byte_array_t is array (0 to G_N_BYTES - 1) of std_logic_vector(7 downto 0);
    signal sent         : byte_array_t;           -- scoreboard
    signal n_sent       : natural := 0;
    signal back_to_back : natural := 0;           -- bytes offered with no gap
begin
    clk <= not clk after CLK_PERIOD / 2 when not done;

    dut : entity work.uart_loopback
        generic map (G_CLK_HZ => G_CLK_HZ, G_BAUD => G_BAUD)
        port map (clk => clk, rst => rst, tx_valid => tx_valid, tx_ready => tx_ready,
                  tx_data => tx_data, rx_valid => rx_valid, rx_data => rx_data,
                  rx_frame_err => rx_frame_err, line => line);

    driver : process
        variable seed1 : positive := 7;
        variable seed2 : positive := 8;
        variable rnd   : real;
        variable byte  : std_logic_vector(7 downto 0);
    begin
        for i in 1 to 5 loop
            wait until falling_edge(clk);
        end loop;
        rst <= '0';
        wait until falling_edge(clk);  -- tx_ready shows the new (non-reset) value from here

        for n in 0 to G_N_BYTES - 1 loop
            uniform(seed1, seed2, rnd);
            if rnd < 0.5 then
                back_to_back <= back_to_back + 1;
            else
                -- Idle gap: let the previous frame finish, then wait a while.
                while tx_ready /= '1' loop
                    wait until falling_edge(clk);
                end loop;
                uniform(seed1, seed2, rnd);
                for i in 1 to 1 + integer(rnd * real(3 * BIT_CLKS)) loop
                    wait until falling_edge(clk);
                end loop;
            end if;

            uniform(seed1, seed2, rnd);
            byte     := std_logic_vector(to_unsigned(integer(floor(rnd * 256.0)), 8));
            tx_data  <= byte;
            tx_valid <= '1';
            sent(n)  <= byte;
            n_sent   <= n + 1;
            while tx_ready /= '1' loop   -- value at the next rising edge
                wait until falling_edge(clk);
            end loop;
            wait until falling_edge(clk);  -- taken
            tx_valid <= '0';
        end loop;
        wait;
    end process;

    monitor : process
        variable got : natural := 0;
    begin
        while got < G_N_BYTES loop
            wait until falling_edge(clk);
            assert rx_frame_err = '0' report "loopback gave a framing error" severity failure;
            if rx_valid = '1' then
                assert got < n_sent report "byte received that was never sent" severity failure;
                assert rx_data = sent(got)
                    report "byte " & integer'image(got) & ": got 0x" & to_hstring(rx_data)
                         & ", expected 0x" & to_hstring(sent(got)) severity failure;
                got := got + 1;
            end if;
        end loop;

        -- Nothing more may arrive.
        for i in 1 to 12 * BIT_CLKS loop
            wait until falling_edge(clk);
            assert rx_valid = '0' and rx_frame_err = '0'
                report "extra output after the last byte" severity failure;
        end loop;

        assert back_to_back > 0 report "coverage: no back-to-back bytes" severity failure;

        report "PASS: " & integer'image(got) & " bytes looped back"
             & " | " & integer'image(G_CLK_HZ) & " Hz, " & integer'image(G_BAUD) & " baud"
             & " | back-to-back " & integer'image(back_to_back);
        done <= true;
        wait;
    end process;

    watchdog : process
    begin
        wait for (G_N_BYTES + 5) * 15 * BIT_CLKS * CLK_PERIOD;
        assert done report "TIMEOUT: loopback got stuck" severity failure;
        wait;
    end process;
end architecture;
