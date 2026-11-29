# uart: 8N1 UART transmitter and receiver

## Purpose

Send and receive bytes over a serial line in the most common UART format,
**8N1**: 1 start bit, 8 data bits (LSB first), no parity, 1 stop bit. The line
is high when idle. It is the classic way to talk to a PC through a USB-serial
adapter, and it will be the debug console of the RISC-V core later.

- `uart_tx` turns a byte (valid/ready handshake) into a frame on `tx`.
- `uart_rx` watches the **asynchronous** `rx` pin and outputs every byte it
  receives, or a framing error.
- `uart_loopback` is only a test top: `uart_tx` wired into `uart_rx`.

## Frame

```
 idle   start  d0   d1   d2   d3   d4   d5   d6   d7   stop  idle / next start
 ───────┐    ┌────┬────┬────┬────┬────┬────┬────┬────┬──────────────
        │    │    │    │    │    │    │    │    │    │
        └────┴────┴────┴────┴────┴────┴────┴────┴────┘
        |<-->| one bit = BIT_CLKS clocks = round(G_CLK_HZ / G_BAUD)
        |<------------------- 10 bits ------------------->|
```

## Block diagram

```
 uart_tx
   tx_valid ─►┌───────────────┐   ┌──────────────────────────┐
   tx_data  ─►│ load on       │──►│ 10-bit shift register    │──► tx  (= bit 0, a flip-flop)
   tx_ready ◄─│ valid & ready │   │ stop & d7..d0 & start    │
              └───────────────┘   └────────────▲─────────────┘
                     baud_cnt (BIT_CLKS-1 .. 0) ─┘ shift once per bit, 9 shifts

 uart_rx
          ┌──────────┐ rx_s ┌──────────────┐    ┌────────────────────────┐
   rx ───►│ sync_2ff │──┬──►│ edge detect  │───►│ IDLE → START → DATA×8  │──► rx_valid, rx_data
 (async)  │ drill 01 │  │   │ prev=1, now=0│    │        → STOP          │──► rx_frame_err
          └──────────┘  │   └──────────────┘    │ cnt: half bit, then    │
                        └──────────────────────►│ one bit per sample     │
                                                └────────────────────────┘
```

## Interface

| Generic    | Type     | Default       | Meaning |
|------------|----------|---------------|---------|
| `G_CLK_HZ` | positive | `100_000_000` | Frequency of `clk` in Hz. |
| `G_BAUD`   | positive | `115_200`     | Bits per second on the line. |

Both modules use `BIT_CLKS = round(G_CLK_HZ / G_BAUD)` clocks per bit. An
elaboration assertion stops simulation and synthesis if the rounding error is
2 % or more; `uart_rx` also needs `BIT_CLKS ≥ 8`.

**uart_tx**

| Port       | Dir | Width | Meaning |
|------------|-----|-------|---------|
| `clk`      | in  | 1 | Clock. |
| `rst`      | in  | 1 | Active high, synchronous. The line is high during reset. |
| `tx_valid` | in  | 1 | `tx_data` holds a byte to send. |
| `tx_ready` | out | 1 | The transmitter can take a byte. Low during reset. |
| `tx_data`  | in  | 8 | The byte. Taken on a rising edge with `tx_valid = tx_ready = '1'`. |
| `tx`       | out | 1 | Serial line, idle high. Comes straight from a flip-flop. |

**uart_rx**

| Port           | Dir | Width | Meaning |
|----------------|-----|-------|---------|
| `clk`          | in  | 1 | Clock. |
| `rst`          | in  | 1 | Active high, synchronous. |
| `rx`           | in  | 1 | Serial line, idle high. **Asynchronous** to `clk`. |
| `rx_valid`     | out | 1 | 1-clock pulse: `rx_data` holds a new byte. |
| `rx_data`      | out | 8 | Last good byte. Changes only together with `rx_valid`. |
| `rx_frame_err` | out | 1 | 1-clock pulse: a frame had stop bit `'0'`; its byte is dropped. |

**uart_loopback** has the ports of both (without `tx`/`rx`) plus `line`, the
wire between them, so a test can watch it.

## Guarantees

**uart_tx**

1. Frames are exactly 8N1, LSB first, every bit exactly `BIT_CLKS` clocks.
2. A byte offered while a frame is going out is taken in the last clock of
   that frame's stop bit: back-to-back frames are exactly 10 bits long, with
   no idle time between them.
3. The line is `'1'` whenever no frame is being sent, including during reset.
4. `tx_ready` does not depend on `tx_valid` (no combinational path), so a
   source may wait for `tx_ready` before raising `tx_valid`.

**uart_rx**

1. Every frame whose start, data and stop bits are sampled correctly gives one
   `rx_valid` pulse with the right `rx_data`, about 9.5 bit times after the
   start edge.
2. A frame with stop bit `'0'` gives one `rx_frame_err` pulse and no `rx_valid`.
   `rx_data` keeps the last good byte.
3. A low pulse on the idle line shorter than half a bit (about `BIT_CLKS/2`
   clocks) never produces an output. A longer one looks exactly like a start
   bit and is received as a byte (`0xFF` if the line stays high).
4. Back-to-back frames are received, also when the sender is a few % fast.
5. Baud mismatch (sender vs. `BIT_CLKS`): tolerated up to about **-5 % / +5.5 %**
   with ideal edges (see below). The design target is ±3 %.

## Baud rate error from rounding

`BIT_CLKS` must be an integer, so the real bit time is a little off. The
relative error is `(BIT_CLKS · G_BAUD − G_CLK_HZ) / G_CLK_HZ` (negative =
bit slightly too short = baud slightly too fast).

| `G_CLK_HZ` | `G_BAUD`  | exact ratio | `BIT_CLKS` | error |
|------------|-----------|-------------|------------|-------|
| 100 MHz    | 115 200   | 868.06      | 868        | −0.0064 % |
| 12 MHz     | 115 200   | 104.17      | 104        | −0.16 % |
| 50 MHz     | 921 600   | 54.25       | 54         | −0.47 % |
| 50 MHz     | 1 000 000 | 50          | 50         | 0 |
| 50 MHz     | 5 000 000 | 10          | 10         | 0 |
| 10 MHz     | 3 000 000 | 3.33        | 3          | **−10 %: rejected** |

The check is done in integers, `|BIT_CLKS · G_BAUD − G_CLK_HZ| · 50 < G_CLK_HZ`,
so it needs no `real` type and cannot overflow (the left side is at most
`25 · G_BAUD`). Both GHDL simulation and Yosys synthesis stop on it.

## Why mid-bit sampling tolerates a few % mismatch

Nothing in a UART carries a clock: the receiver only knows where the start
bit began, and from there it counts its **own** clocks. Any difference
between the two clocks adds up from bit to bit. Sampling in the middle of
each bit leaves half a bit of room on each side for that drift.

Put the falling edge of the start bit at `t = 0`. Let `N = BIT_CLKS` and
`T` the clock period.

- The receiver catches the edge at the first clock edge after it, at
  `δ ∈ (0, T]`. (The sync_2ff and the edge detector add a fixed delay of a
  few clocks, but every later sample goes through the same chain, so that
  delay cancels.)
- It samples bit `k` (0 = start, 1..8 = data, 9 = stop) at
  `s_k = δ + (⌊N/2⌋ + k·N)·T`, i.e. the middle of bit `k`, plus `δ`.
- A sender with mismatch `e` (`e > 0`: sender slower) puts bit `k` on the line
  from `k·B` to `(k+1)·B`, with `B = N·T·(1+e)`.

All samples are right if `k·B < s_k < (k+1)·B` for every `k`. The drift grows
with `k`, so the stop bit (`k = 9`) is the worst:

| Sender | Condition at `k = 9` | Limit |
|--------|----------------------|-------|
| slow (`e > 0`) | sample after the stop bit starts: `9(1+e) < 9.5 + δ/(N·T)` | `e < 1/18 ≈ +5.56 %` |
| fast (`e < 0`) | sample before the stop bit ends: `9.5 + δ/(N·T) < 10(1+e)` | `e > −5 % + δ/(10·N·T)` |

- With few clocks per bit, `δ` (up to one clock) matters: for `N = 10` the
  fast limit is `−5 % + 1 %` ≈ **−4 %**.
- If the line is idle after the frame, a late stop sample still reads `'1'`,
  so the fast limit moves to the last data bit, `−1/18 ≈ −5.56 %`.
  **Back-to-back frames are the hard case** (the late stop sample lands in
  the next start bit), so the tests use them.
- Returning to IDLE in the middle of the stop bit is what lets back-to-back
  frames work with a fast sender: the receiver is waiting again before the
  next start edge arrives (`9.5·N·T < 10·B` is the same condition as above).

**Measured** by `mismatch_break_points` in `tb/test_uart_rx.py`: the
mismatch is increased in 0.25 % steps until 40 random bytes no longer all
arrive correctly. The table shows the first failing step (several seeds, real
sync_2ff and metastability model give the same numbers ±0.25 %):

| Clocks per bit | sender fast, back-to-back | sender slow, back-to-back | fast, 1-bit gaps | slow, 1-bit gaps |
|----------------|------|--------|-------|--------|
| 868 (100 MHz / 115 200) | −5.00 % | +5.75 % | −5.75 % | +5.75 % |
| 50 (50 MHz / 1 M)       | −5.00 % | +5.75 % | −5.50 % | +5.75 % |
| 54 (50 MHz / 921 600)   | −5.25 .. −5.50 % | +5.25 % | −6.00 % | +5.25 % |
| 10 (50 MHz / 5 M)       | −4.25 % | +5.75 .. +6.25 % | −4.75 % | +5.75 .. +6.25 % |

This matches the calculation. The 54-clock row is shifted by the receiver's
own −0.47 % rounding error (the test sender uses the exact 921 600 baud).

**In practice** the budget is smaller: the ±5 % is shared by the clock errors
of *both* ends, real edges are slow and noisy, and the receive edge has extra
uncertainty. The usual rule is to keep each side within ±2 %, which is why
the elaboration check rejects a rounding error of 2 % or more.

## Constraints on the user

- **TX handshake:** keep `tx_data` stable and `tx_valid` high until the byte
  is taken (`tx_valid = tx_ready = '1'` on a rising edge).
- **RX output:** `rx_valid` is a 1-clock pulse and there is no buffer or
  overrun flag. Take the byte in that clock (or use `rx_data` until the next
  `rx_valid`, at least 9.5 bit times later). Put a FIFO after it if needed.
- **rx pin:** asynchronous. Declare the path into the first sync_2ff stage as
  a false path (`set_false_path -from [get_ports rx]`), and keep `ASYNC_REG`
  on the synchronizer (sync_2ff already sets it).
- After a framing error the receiver waits for the line to go high and fall
  again. A line held low (a "break") gives one `rx_frame_err`, then nothing.
- Choose `G_CLK_HZ` / `G_BAUD` with `BIT_CLKS ≥ 8` and rounding error < 2 %
  (checked at elaboration).

## Design decisions

- **TX is a shift register:** load `'1' & data & '0'` and shift right once
  per bit. `tx` is bit 0, a flip-flop, so the pin never glitches.
- **No separate busy flag in TX:** "current bit in its last clock and no bits
  left" means both "idle" and "last clock of the stop bit". In both cases a
  new byte may be loaded, so one condition gives `tx_ready` and back-to-back
  frames have no gap.
- **`tx_ready` is low during reset** (`ready and not rst`), so a handshake the
  DUT would ignore can never be seen as accepted.
- **RX counts clocks directly** instead of using a 16× oversampling baud tick.
  The sample point is then within one clock of the true bit middle (with 16×
  oversampling it is within 1/16 bit), and the design is smaller.
- **One sample per bit, no majority vote:** simplest correct receiver. A
  glitch that hits a data bit exactly at its middle is not filtered (a 3-sample
  majority vote would fix that; not needed on a clean line).
- **Start-bit check at mid-bit** rejects glitches shorter than half a bit,
  and the **falling-edge detector** (not a level check) keeps a line stuck
  low from producing a stream of framing errors.
- **sync_2ff from drill 01 with `G_INIT = '1'`:** the idle level, so there is
  no fake start edge at power-up. `rx_prev` is not reset for the same reason.
- **`rx_data` only changes on a good frame,** so it always holds a real byte.
- **The rounding formula and the 2 % check are repeated in both files**
  (instead of a package): each file can be read and reused on its own.
- **Synchronous active-high reset,** as in all drills.

## Verification plan

| What | VHDL tb | cocotb |
|------|---------|--------|
| TX frame format, bit timing exact to the clock | `tb_uart_tx` monitor: every bit exactly `BIT_CLKS` samples | `TxLineChecker` (same idea, Python) |
| TX random bytes, random gaps (1 clock .. 3 bits), back-to-back, valid held while not ready | `tb_uart_tx` | `random_bytes_and_gaps` |
| TX corner bytes 0x00, 0xFF, 0x55 …, 1-clock gap | – | `directed_bytes` |
| TX idle: line high, ready high, no frame without `tx_valid`; line high and ready low during reset | `tb_uart_tx` (reset) | `idle_without_valid`, setup |
| RX random bytes, random gaps, back-to-back, edges at arbitrary times (fs/ps resolution) | `tb_uart_rx` phase 1 | `random_bytes` |
| RX baud mismatch −3 % .. +3 %, back-to-back (must pass) | 7 points, 1 % steps | 13 points, 0.5 % steps |
| RX break points (documented, not pass/fail) | – | `mismatch_break_points` |
| RX framing errors, `rx_data` unchanged | phase 3 | `framing_errors` |
| RX glitches: 2 .. `HALF−1` clocks rejected; `HALF+3` clocks .. 0.9 bit taken as start | phase 4 (short) | `glitches` (both) |
| RX with real metastability behaviour | every rx run also with `sync_2ff_model.vhd` | same |
| Loopback tx → rx, random bytes | `tb_uart_loopback` | `random_loopback` (+ line checker) |
| Rounding check rejects 10 MHz / 3 Mbaud | `make vhdl-baud-check` | – |
| Configs | 50 MHz / 1 M, 5 M, 921 600; 100 MHz / 115 200 (few bytes) | same |

Coverage asserts (a test fails if the case never happened): back-to-back
frames, idle gaps, `tx_valid` waiting for `tx_ready`, framing error seen,
glitches sent and (cocotb) each glitch really reached `rx_s` past the
synchronizer, and the break-point search really found a failure.

### Planted bugs (proof that the tests work)

Each bug was put into a scratch copy of the RTL (sed in a temp folder) and
all testbenches were run at 50 MHz / 1 Mbaud:

| Bug | VHDL tb | cocotb |
|-----|---------|--------|
| RX samples at the start of each bit (`cnt <= 0` instead of half a bit) | `tb_uart_rx` fails at +1 % mismatch | `baud_mismatch_sweep` (+0.5 %), `glitches`, `mismatch_break_points` fail |
| RX stop bit not checked | `tb_uart_rx` (framing phase) | `framing_errors` |
| RX off by one: 7 data bits | `tb_uart_rx`, `tb_uart_loopback` | all rx tests, `random_loopback` |
| TX off by one: 9-bit frame | `tb_uart_tx`, `tb_uart_loopback` | tx tests, `random_loopback` |
| TX ignores `tx_ready` (reloads mid-frame) | `tb_uart_tx`, `tb_uart_loopback` | tx tests, `random_loopback` |

The first bug passes at the nominal baud rate: only the mismatch sweep and
the glitch test find it. This is why both exist.
