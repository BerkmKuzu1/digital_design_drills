# 04_uart: 8N1 UART transmitter and receiver

A UART (8 data bits, no parity, 1 stop bit, LSB first, idle high):

- `rtl/uart_tx.vhd`: byte in (valid/ready handshake), serial frame out.
- `rtl/uart_rx.vhd`: asynchronous serial pin in, byte out (`rx_valid` pulse)
  or `rx_frame_err` when the stop bit is `0`.
- `rtl/uart_loopback.vhd`: tx wired into rx, only for tests and synthesis.

Generics `G_CLK_HZ` (default 100 MHz) and `G_BAUD` (default 115 200). Full
details, the baud error calculation and the mismatch tolerance are in
[spec.md](spec.md).

**Uses from other drills:** `uart_rx` instantiates `sync_2ff` from drill 01.
Every build compiles `../01_cdc_sync/sync_2ff/rtl/sync_2ff.vhd` (and, for the
metastability runs, `../01_cdc_sync/sync_2ff/tb/sync_2ff_model.vhd`) from
there; nothing is copied.

## How to run

From the repo root, after `source env.sh`:

```sh
make -C 04_uart sim            # VHDL testbenches + cocotb tests
make -C 04_uart/tb vhdl        # only the plain VHDL testbenches
make -C 04_uart/tb cocotb      # only cocotb (WAVES=1 saves waveforms)
```

Synthesis check (Yosys + ghdl plugin):

```sh
yosys -m ghdl -p "ghdl --std=08 01_cdc_sync/sync_2ff/rtl/sync_2ff.vhd \
    04_uart/rtl/uart_tx.vhd 04_uart/rtl/uart_rx.vhd 04_uart/rtl/uart_loopback.vhd \
    -e uart_loopback; synth -top uart_loopback; stat"
```

At the defaults: `uart_tx` 111 cells (23 flip-flops), `uart_rx` 130 cells
(36 flip-flops including the 2 synchronizer stages), no latches.

## Design notes (why I built it this way)

- **TX = a 10-bit shift register.** `tx` is its bit 0, so the pin comes
  straight from a flip-flop. `tx_ready` is also high in the last clock of the
  stop bit, so back-to-back frames are exactly 10 bits with no gap.
- **RX counts clocks, no 16× oversampling.** Falling edge → wait half a bit →
  start bit still low? → then one sample per bit, each in the middle. The
  sample point is within one clock of the true middle, which leaves about
  ±5 % for baud mismatch (calculated and measured in the spec).
- **The rx pin goes through `sync_2ff` first** (with `G_INIT = '1'`, the idle
  level). Never use an asynchronous pin directly.
- **Rounding:** `BIT_CLKS = round(G_CLK_HZ / G_BAUD)`. An elaboration check
  (integer only) rejects a pair whose rounding error is 2 % or more; it stops
  both GHDL and Yosys.
- **Return to IDLE in the middle of the stop bit**, so the receiver is ready
  before the next start edge even if the sender is a little fast.

## What is verified

Both testbenches check the same behaviour against reference models written
separately from the RTL (a cycle-exact reference receiver for tx, a real-time
reference transmitter for rx), at 50 MHz with 1 Mbaud, 5 Mbaud (only 10
clocks per bit) and 921 600 baud (−0.47 % rounding), and at the default
100 MHz / 115 200 with a few bytes:

- TX: frame format, every bit exactly `BIT_CLKS` clocks, random bytes with
  random gaps and back-to-back, idle line high, handshake.
- RX: random bytes at arbitrary (not clock-aligned) times, baud mismatch
  −3 % .. +3 % with back-to-back frames, framing errors, glitch rejection.
  Every rx test also runs with the sync_2ff metastability model.
- The break points of the baud mismatch are measured, not just assumed:
  about −5 % / +5.75 % (spec.md has the table).
- Loopback tx → rx with random bytes.
- Coverage asserts make sure back-to-back frames, gaps, framing errors and
  glitches really happened.
- 5 planted bugs (sampling at the start of the bit, stop bit not checked,
  off-by-one bit counts in rx and tx, tx ignoring `tx_ready`): every one is
  caught by the VHDL testbench and by cocotb. Results in spec.md.

## What is NOT verified (yet)

- No FPGA run: never talked to a real USB-serial adapter.
- No formal proofs.
- No parity, no 2 stop bits, no other data widths, no break detection, no
  RX FIFO or overrun flag.
- Noise *inside* a data bit is not filtered (one sample per bit, no majority
  vote); only glitches on the idle line are rejected.

## Lesson learned while writing the testbench

A first version of the tx driver released `rst` and checked `tx_ready` in the
same delta cycle. It read the reset value (`'0'`), waited one extra frame and
then offered the same byte twice. The DUT was fine; the testbench was racing
itself. Fix: after releasing reset, wait for the next falling edge before
looking at any output.
