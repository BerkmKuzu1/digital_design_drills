"""cocotb tests for uart_rx.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # all cocotb tests (tx, rx, loopback)
    python3 -m pytest -v test_uart_rx.py   # only these

The rx pin is driven by send_frame() (uart_models.py), a reference
transmitter that works in real time (ps), not from the DUT clock. So the
rx edges land at arbitrary moments between clock edges: rx is the one input
that does NOT follow the "drive on the falling edge" rule, on purpose.
Outputs are still read on the falling edge (RxMonitor).
"""

import os
import random

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer

from uart_models import RxMonitor, bit_clks, config, first_difference, run_cocotb, send_frame, use_gap

CLK_HZ, BAUD = config()
N_BIT = bit_clks(CLK_HZ, BAUD)
HALF = N_BIT // 2
CLK_PS = 10**12 // CLK_HZ
# The reference transmitter uses the EXACT bit time 1 / G_BAUD. The DUT uses
# the rounded N_BIT clocks, so its rounding error is part of every test.
NOMINAL_BIT_PS = 10**12 / BAUD
N_BYTES = int(os.environ.get("N_BYTES", "100"))


# ---------------------------------------------------------------- helpers

async def setup(dut):
    """Start the clock and the output monitor (once per test) and reset."""
    cocotb.start_soon(Clock(dut.clk, CLK_PS, unit="ps").start())
    dut.rx.value = 1
    await reset(dut)
    return RxMonitor(dut)


async def reset(dut):
    """Reset with the line idle. Used again between trials of a sweep, so a
    receiver that lost step in one trial starts the next one clean."""
    dut.rx.value = 1
    dut.rst.value = 1
    await ClockCycles(dut.clk, 5)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    await ClockCycles(dut.clk, 3)


async def idle(bits):
    """Keep the line idle for `bits` bit times (any real number)."""
    if bits > 0:
        await Timer(max(1, round(bits * NOMINAL_BIT_PS)), unit="ps")


def expected_result(byte, stop_bit):
    return ("byte", byte) if stop_bit == 1 else ("err", None)


async def trial(dut, monitor, frames, bit_ps, gap_bits):
    """Send frames [(byte, stop_bit), ...] with the given bit time.

    gap_bits(i) gives the idle time after frame i (0 = back-to-back).
    Returns (what the receiver gave, what it should have given).
    No assert here, so the break-point search can use it too.
    """
    first = len(monitor.events)
    await idle(random.random())  # random start phase against the clock
    for i, (byte, stop_bit) in enumerate(frames):
        await send_frame(dut.rx, byte, bit_ps, stop_bit)
        if stop_bit == 0:
            # After a bad stop bit the line must go high for a while, or the
            # receiver never sees the falling edge of the next start bit.
            await idle(1)
        await idle(gap_bits(i))
    await idle(2)  # the last result comes in the middle of the stop bit
    return monitor.events[first:], [expected_result(b, s) for b, s in frames]


def random_frames(n):
    return [(random.randrange(256), 1) for _ in range(n)]


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def random_bytes(dut):
    """Random bytes at the nominal baud rate, random gaps, half back-to-back."""
    monitor = await setup(dut)
    # gaps[i] = idle time AFTER frame i, so frame i+1 has a gap if use_gap(i+1).
    gaps = [2 * random.random() if use_gap(i + 1) else 0 for i in range(N_BYTES)]
    got, want = await trial(dut, monitor, random_frames(N_BYTES), NOMINAL_BIT_PS, lambda i: gaps[i])
    assert got == want, first_difference(got, want)
    back_to_back = gaps[:-1].count(0)
    dut._log.info("%d bytes OK, %d clocks/bit, back-to-back %d", len(got), N_BIT, back_to_back)
    assert back_to_back > 0, "coverage hole: no back-to-back frames"


@cocotb.test()
async def baud_mismatch_sweep(dut):
    """The sender's bit time is -3 % .. +3 % off (step 0.5 %). Must all pass.

    Back-to-back frames: the hardest case, because a late stop-bit sample
    then lands in the next start bit, and a fast sender gives the receiver
    the least time to get back to IDLE.
    """
    monitor = await setup(dut)
    for permille in range(-30, 31, 5):
        bit_ps = NOMINAL_BIT_PS * (1000 + permille) / 1000
        got, want = await trial(dut, monitor, random_frames(30), bit_ps, lambda i: 0)
        assert got == want, f"mismatch {permille / 10:+.1f} %: {first_difference(got, want)}"
    dut._log.info("baud mismatch -3.0 %% .. +3.0 %% OK (%d clocks/bit)", N_BIT)


async def find_break_point(dut, monitor, direction, gap_bits):
    """Increase the mismatch in steps of 0.25 % until the receiver fails.
    Returns the first failing mismatch in % (None if it never failed)."""
    for step in range(12, 61):  # 3.00 % .. 15.00 %
        permille = direction * step * 2.5
        bit_ps = NOMINAL_BIT_PS * (1000 + permille) / 1000
        await reset(dut)
        got, want = await trial(dut, monitor, random_frames(40), bit_ps, lambda i: gap_bits)
        if got != want:
            return permille / 10
    return None


@cocotb.test()
async def mismatch_break_points(dut):
    """Not a pass/fail spec check: FIND where the receiver starts to fail.

    The numbers are written to the log (and into spec.md). Asserts only
    that it does break somewhere (else this search proves nothing) and not
    before 3 % (which baud_mismatch_sweep already requires).
    """
    monitor = await setup(dut)
    results = {}
    for mode, gap_bits in (("back-to-back", 0), ("1 bit idle gaps", 1)):
        for direction, name in ((-1, "sender fast"), (+1, "sender slow")):
            point = await find_break_point(dut, monitor, direction, gap_bits)
            results[f"{name}, {mode}"] = point
            assert point is not None, f"{name}, {mode}: never failed up to 15 %"
            assert abs(point) > 3.0, f"{name}, {mode}: failed already at {point} %"
    dut._log.info("BREAK POINTS (%d clocks/bit): %s", N_BIT,
                  ", ".join(f"{k}: {v:+.2f} %" for k, v in results.items()))


@cocotb.test()
async def framing_errors(dut):
    """Frames with stop bit 0 must give rx_frame_err, no byte, and rx_data
    must keep the last good byte. Good frames around them still arrive."""
    monitor = await setup(dut)
    frames = [(random.randrange(256), 0 if random.random() < 0.4 else 1) for _ in range(N_BYTES)]
    frames[0] = (0x5A, 1)
    frames[1] = (0xA5, 0)  # at least one bad frame
    last_good = None
    for byte, stop_bit in frames:
        await send_frame(dut.rx, byte, NOMINAL_BIT_PS, stop_bit)
        await idle(1 + random.random())
        if stop_bit == 1:
            last_good = byte
        else:
            assert int(dut.rx_data.value) == last_good, "rx_data changed on a framing error"
    want = [expected_result(b, s) for b, s in frames]
    assert monitor.events == want, first_difference(monitor.events, want)
    n_err = sum(1 for kind, _ in monitor.events if kind == "err")
    dut._log.info("%d frames, %d framing errors flagged", len(frames), n_err)
    assert n_err > 0, "coverage hole: no framing error seen"


@cocotb.test()
async def glitches(dut):
    """Low pulses on the idle line.

    Short ones (2 .. HALF-1 clocks) must be ignored: the receiver sees the
    falling edge, but the line is high again at the middle of the start bit.
    Long ones (HALF+3 clocks .. 0.9 bit) are real start bits as far as the
    receiver can tell: with the line high afterwards they give byte 0xFF.
    This shows the threshold really is half a bit.
    """
    monitor = await setup(dut)
    rx_s_falls = [0]  # falling edges of rx_s (rx after the synchronizer, internal)

    async def watch_rx_s():
        while True:
            await FallingEdge(dut.rx_s)
            rx_s_falls[0] += 1

    cocotb.start_soon(watch_rx_s())
    want = []
    n_short = 0
    reached = 0  # pulses that got through the synchronizer
    for i in range(N_BYTES):
        long_pulse = i % 4 == 3
        if long_pulse:
            clks = random.uniform(HALF + 3, 0.9 * N_BIT)
            want.append(("byte", 0xFF))
        else:
            clks = random.uniform(2, HALF - 1)
            n_short += 1
        await idle(random.random())
        before = rx_s_falls[0]
        dut.rx.value = 0
        await Timer(round(clks * CLK_PS), unit="ps")
        dut.rx.value = 1
        await idle(1.5 if not long_pulse else 11)
        reached += rx_s_falls[0] > before

        # A good byte after each glitch: the receiver is still in step.
        byte = random.randrange(256)
        await send_frame(dut.rx, byte, NOMINAL_BIT_PS)
        want.append(("byte", byte))
        await idle(1)

    assert monitor.events == want, first_difference(monitor.events, want)
    dut._log.info("%d short glitches rejected, %d long pulses taken as start bits, "
                  "%d pulses reached rx_s", n_short, N_BYTES - n_short, reached)
    # Coverage: every pulse got through the synchronizer. If the short ones
    # had been lost there already, the mid-bit check would not be tested.
    assert reached == N_BYTES, "coverage hole: some glitches never reached the receiver"
    assert n_short > 0, "coverage hole: no short glitch"


# ---------------------------------------------------------- pytest runners

# (clk Hz, baud, bytes per test). Every config with the real sync_2ff and
# with the metastability model, except the slow default config.
CONFIGS = [
    (50_000_000, 1_000_000, 100),   # 50 clocks per bit
    (50_000_000, 5_000_000, 100),   # 10 clocks per bit (coarse sampling)
    (50_000_000, 921_600, 60),      # 54 clocks per bit, -0.47 % rounding error
]


@pytest.mark.parametrize("sync", ["rtl", "model"])
@pytest.mark.parametrize("clk_hz,baud,n_bytes", CONFIGS)
def test_uart_rx(clk_hz, baud, n_bytes, sync):
    run_cocotb("test_uart_rx", "uart_rx", clk_hz, baud, sync=sync, n_bytes=n_bytes)


def test_uart_rx_default_config():
    """The real defaults, 100 MHz / 115200 (868 clocks per bit), a few bytes."""
    run_cocotb("test_uart_rx", "uart_rx", 100_000_000, 115_200, n_bytes=5,
               test_filter="random_bytes|baud_mismatch_sweep")
