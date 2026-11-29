"""cocotb test for uart_loopback (our uart_tx wired into our uart_rx).

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # all cocotb tests (tx, rx, loopback)
    python3 -m pytest -v test_uart_loopback.py   # only this

Random bytes go into the transmitter and must come out of the receiver in
the same order. The line in between is also decoded by TxLineChecker, so a
bug shows up both on the wire and at the receiver output.
"""

import os
import random
from collections import deque

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge

from uart_models import (RxMonitor, TxLineChecker, bit_clks, config, first_difference,
                         run_cocotb, use_gap)

CLK_HZ, BAUD = config()
N_BIT = bit_clks(CLK_HZ, BAUD)
N_BYTES = int(os.environ.get("N_BYTES", "200"))


@cocotb.test()
async def random_loopback(dut):
    """Random bytes, half back-to-back, half after an idle gap."""
    cocotb.start_soon(Clock(dut.clk, 10**12 // CLK_HZ, unit="ps").start())
    dut.rst.value = 1
    dut.tx_valid.value = 0
    dut.tx_data.value = 0
    for _ in range(5):
        await FallingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)

    on_line = deque()
    checker = TxLineChecker(dut.clk, dut.line, N_BIT, on_line)
    cocotb.start_soon(checker.run())
    monitor = RxMonitor(dut)

    sent = []
    for i in range(N_BYTES):
        if use_gap(i):
            while dut.tx_ready.value != 1:          # let the frame finish
                await FallingEdge(dut.clk)
            for _ in range(random.randint(1, 3 * N_BIT)):
                await FallingEdge(dut.clk)
        byte = random.randrange(256)
        dut.tx_valid.value = 1
        dut.tx_data.value = byte
        sent.append(byte)
        on_line.append(byte)
        while dut.tx_ready.value != 1:              # value at the next rising edge
            await FallingEdge(dut.clk)
        await FallingEdge(dut.clk)                  # taken
        dut.tx_valid.value = 0

    # Wait for the last byte at the receiver (plus some idle time).
    for _ in range(12 * N_BIT):
        await FallingEdge(dut.clk)

    want = [("byte", b) for b in sent]
    assert monitor.events == want, first_difference(monitor.events, want)
    assert checker.frames == N_BYTES
    dut._log.info("%d bytes looped back, back-to-back %d, with gap %d",
                  N_BYTES, checker.back_to_back, checker.gaps)
    assert checker.back_to_back > 0, "coverage hole: no back-to-back frames"
    assert checker.gaps > 0, "coverage hole: no idle gaps"


# ---------------------------------------------------------- pytest runners

CONFIGS = [
    (50_000_000, 1_000_000, 200),
    (50_000_000, 921_600, 100),     # both sides have the same -0.47 % error: it cancels
    (100_000_000, 115_200, 5),      # the defaults, a few bytes
]


@pytest.mark.parametrize("clk_hz,baud,n_bytes", CONFIGS)
def test_uart_loopback(clk_hz, baud, n_bytes):
    run_cocotb("test_uart_loopback", "uart_loopback", clk_hz, baud, n_bytes=n_bytes)
