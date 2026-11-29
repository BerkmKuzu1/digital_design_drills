"""cocotb tests for uart_tx.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # all cocotb tests (tx, rx, loopback)
    python3 -m pytest -v test_uart_tx.py   # only these

The tx line is decoded by TxLineChecker (uart_models.py), a reference
receiver that is exact to the clock cycle. Same rule as the VHDL testbench:
drive inputs and look at outputs on the FALLING edge; the DUT acts on the
RISING edge.
"""

import os
import random
from collections import deque

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge

from uart_models import TxLineChecker, bit_clks, config, run_cocotb, use_gap

CLK_HZ, BAUD = config()
N_BIT = bit_clks(CLK_HZ, BAUD)
N_BYTES = int(os.environ.get("N_BYTES", "200"))


# ---------------------------------------------------------------- helpers

async def setup(dut):
    """Start the clock, reset, check the line during reset, start the checker."""
    cocotb.start_soon(Clock(dut.clk, 10**12 // CLK_HZ, unit="ps").start())
    dut.rst.value = 1
    dut.tx_valid.value = 0
    dut.tx_data.value = 0
    for _ in range(5):
        await FallingEdge(dut.clk)
        assert dut.tx.value == 1, "tx is not 1 during reset"
        assert dut.tx_ready.value == 0, "tx_ready is high during reset"
    dut.rst.value = 0
    await FallingEdge(dut.clk)  # from here tx_ready shows its real value

    expected = deque()
    checker = TxLineChecker(dut.clk, dut.tx, N_BIT, expected)
    cocotb.start_soon(checker.run())
    return expected, checker


async def send_byte(dut, byte, expected, stats):
    """Offer one byte (we are on a falling edge) and hold it until taken."""
    dut.tx_valid.value = 1
    dut.tx_data.value = byte
    expected.append(byte)
    # tx_ready only changes on a rising edge: what we see now is its value
    # at the next rising edge.
    while dut.tx_ready.value != 1:
        stats["waits_not_ready"] += 1
        await FallingEdge(dut.clk)
    await FallingEdge(dut.clk)  # the rising edge in between took the byte
    dut.tx_valid.value = 0
    dut.tx_data.value = 0xEE    # junk: must never appear on the line


async def idle_gap(dut, n_clks):
    """Let the current frame finish, then keep the line idle for n_clks."""
    while dut.tx_ready.value != 1:
        await FallingEdge(dut.clk)
    for _ in range(n_clks):
        await FallingEdge(dut.clk)


async def wait_all_sent(dut, expected, checker, n_frames):
    """Wait until the checker decoded n_frames, then check the line stays idle."""
    while checker.frames < n_frames:
        await FallingEdge(dut.clk)
    for _ in range(3 * N_BIT):
        await FallingEdge(dut.clk)
        assert dut.tx.value == 1, "line not idle after the last byte"
    assert not expected, f"{len(expected)} bytes never appeared on the line"


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def random_bytes_and_gaps(dut):
    """Random bytes; half back-to-back, half after a random idle gap."""
    expected, checker = await setup(dut)
    stats = dict(waits_not_ready=0)
    for i in range(N_BYTES):
        if use_gap(i):
            await idle_gap(dut, random.randint(1, 3 * N_BIT))
        await send_byte(dut, random.randrange(256), expected, stats)
    await wait_all_sent(dut, expected, checker, N_BYTES)

    dut._log.info("%d bytes OK, %d clocks/bit, back-to-back %d, with gap %d, %s",
                  checker.frames, N_BIT, checker.back_to_back, checker.gaps, stats)
    # Coverage: make sure the interesting cases really happened.
    assert checker.back_to_back > 0, "coverage hole: no back-to-back frames"
    assert checker.gaps > 0, "coverage hole: no idle gaps"
    assert stats["waits_not_ready"] > 0, "coverage hole: tx_valid never waited for tx_ready"


@cocotb.test()
async def directed_bytes(dut):
    """Corner-case bytes back-to-back, then a 1-clock gap (shortest possible)."""
    expected, checker = await setup(dut)
    stats = dict(waits_not_ready=0)
    corner = [0x00, 0xFF, 0x55, 0xAA, 0x01, 0x80, 0x7F, 0xFE]
    for byte in corner:
        await send_byte(dut, byte, expected, stats)
    await idle_gap(dut, 1)
    await send_byte(dut, 0x00, expected, stats)  # start bit right after a 1-clock idle
    await wait_all_sent(dut, expected, checker, len(corner) + 1)
    assert checker.back_to_back == len(corner) - 1
    assert checker.gaps == 1


@cocotb.test()
async def idle_without_valid(dut):
    """No tx_valid: tx_data may wiggle, the line must stay high, ready high."""
    await setup(dut)
    for _ in range(3 * 10 * N_BIT):
        await FallingEdge(dut.clk)
        dut.tx_data.value = random.randrange(256)
        assert dut.tx.value == 1, "line moved although tx_valid = 0"
        assert dut.tx_ready.value == 1, "tx_ready low while idle"
    await ClockCycles(dut.clk, 2)


# ---------------------------------------------------------- pytest runners

# (clk Hz, baud, bytes in the random test)
CONFIGS = [
    (50_000_000, 1_000_000, 200),    # 50 clocks per bit
    (50_000_000, 5_000_000, 200),    # 10 clocks per bit
    (50_000_000, 921_600, 100),      # 54 clocks per bit, -0.47 % rounding error
    (100_000_000, 115_200, 5),       # the defaults: 868 clocks per bit, a few bytes
]


@pytest.mark.parametrize("clk_hz,baud,n_bytes", CONFIGS)
def test_uart_tx(clk_hz, baud, n_bytes):
    # At the default 868 clocks per bit only the random test runs (speed).
    test_filter = "random_bytes_and_gaps" if n_bytes < 20 else None
    run_cocotb("test_uart_tx", "uart_tx", clk_hz, baud, n_bytes=n_bytes, test_filter=test_filter)
