"""Shared parts of the UART cocotb tests.

1. Reference models (8N1, LSB first, idle high), written independently of the RTL:
     send_frame()   - reference TRANSMITTER, drives a line in real time
     TxLineChecker  - reference RECEIVER, exact to the clock cycle
     RxMonitor      - collects what uart_rx outputs
2. run_cocotb()     - the pytest -> GHDL runner used by all test files
"""

import os
import random
from pathlib import Path

import cocotb
from cocotb.triggers import FallingEdge, First, RisingEdge, Timer
from cocotb.utils import get_sim_time
from cocotb_tools.runner import get_results, get_runner


# ------------------------------------------------------------ configuration

def config():
    """Clock / baud of the current run (the runner passes them as env vars)."""
    clk_hz = int(os.environ.get("G_CLK_HZ", "50000000"))
    baud = int(os.environ.get("G_BAUD", "1000000"))
    return clk_hz, baud


def bit_clks(clk_hz, baud):
    """Clocks per bit, as the spec defines it: round(clk_hz / baud)."""
    return (clk_hz + baud // 2) // baud


def use_gap(i):
    """Idle gap before byte i? Random, but bytes 1..3 are fixed (gap, none,
    gap), so even a 5-byte run has both cases and the coverage checks hold."""
    return i % 2 == 1 if i < 4 else random.random() < 0.5


def frame_bits(byte, stop_bit=1):
    """The 10 bits of one frame in line order: start, d0..d7, stop."""
    return [0] + [(byte >> i) & 1 for i in range(8)] + [stop_bit]


# ---------------------------------------------------- reference transmitter

async def send_frame(line, byte, bit_ps, stop_bit=1):
    """Drive one frame onto `line` (e.g. dut.rx).

    The timing comes from Timer, NOT from the DUT clock, so the edges land at
    arbitrary moments between clock edges, like a line from another chip.
    bit_ps may be a fraction: bit k starts at start + round(k * bit_ps), so
    the rounding never adds up over a frame.
    """
    start = get_sim_time(unit="ps")
    for k, value in enumerate(frame_bits(byte, stop_bit)):
        line.value = value
        end = start + round((k + 1) * bit_ps)
        await Timer(max(1, round(end - get_sim_time(unit="ps"))), unit="ps")
    line.value = 1  # back to idle


# ------------------------------------------------------- reference receiver

class TxLineChecker:
    """Reference receiver for uart_tx, exact to the clock cycle.

    Samples the line on every FALLING edge (the DUT changes it on rising
    edges) and checks:
      - idle is '1', never 'U' / 'X'
      - start bit '0', stop bit '1'
      - every bit lasts exactly n_bit clocks
      - the data bits (LSB first) equal the next byte in `expected`
    Errors raise AssertionError inside the task, which fails the test.
    """

    def __init__(self, clk, line, n_bit, expected):
        self.clk = clk
        self.line = line
        self.n_bit = n_bit
        self.expected = expected  # deque of bytes, filled by the driver
        self.frames = 0
        self.back_to_back = 0     # frames that started right after a stop bit
        self.gaps = 0             # frames that started after an idle gap

    async def sample(self):
        await FallingEdge(self.clk)
        value = str(self.line.value)
        assert value in ("0", "1"), f"frame {self.frames}: line is '{value}'"
        return int(value)

    async def read_bit(self, n_samples, name):
        """n_samples falling edges in a row, all equal. Returns the value."""
        first = None
        for i in range(n_samples):
            value = await self.sample()
            if first is None:
                first = value
            assert value == first, (
                f"frame {self.frames} {name}: line changed after {i} clocks, "
                f"a bit must last {self.n_bit}")
        return first

    async def run(self):
        while True:
            idle = 0
            while await self.sample() == 1:  # wait for a start bit
                idle += 1
            if self.frames > 0:
                if idle == 0:
                    self.back_to_back += 1
                else:
                    self.gaps += 1

            # We already have the first sample of the start bit.
            assert await self.read_bit(self.n_bit - 1, "start bit") == 0
            byte = 0
            for i in range(8):
                byte |= await self.read_bit(self.n_bit, f"data bit {i}") << i
            stop = await self.read_bit(self.n_bit, "stop bit")
            assert stop == 1, f"frame {self.frames}: stop bit is 0"

            assert self.expected, f"frame {self.frames} (0x{byte:02x}) on the line, but nothing was sent"
            want = self.expected.popleft()
            assert byte == want, f"frame {self.frames}: got 0x{byte:02x}, expected 0x{want:02x}"
            self.frames += 1


# ------------------------------------------------------------- rx monitor

class RxMonitor:
    """Collects every output of uart_rx as ("byte", value) or ("err", None).

    Waits for a rising edge of rx_valid or rx_frame_err (cheap: no Python
    work on every clock), then reads the outputs on the next FALLING edge.
    Start one per test; it runs until the test ends. To look at one part of
    a test only, remember len(events) before it and slice afterwards.
    """

    def __init__(self, dut):
        self.dut = dut
        self.events = []
        cocotb.start_soon(self.run())

    async def run(self):
        dut = self.dut
        while True:
            await First(RisingEdge(dut.rx_valid), RisingEdge(dut.rx_frame_err))
            await FallingEdge(dut.clk)
            valid = int(dut.rx_valid.value)
            err = int(dut.rx_frame_err.value)
            assert valid + err == 1, f"rx_valid={valid} rx_frame_err={err}: expected exactly one"
            self.events.append(("err", None) if err else ("byte", int(dut.rx_data.value)))


def first_difference(got, expected):
    """Readable description of where two event lists differ ('' if equal)."""
    for i, (g, e) in enumerate(zip(got, expected)):
        if g != e:
            return f"result {i}: got {g}, expected {e}"
    if len(got) != len(expected):
        return f"got {len(got)} results, expected {len(expected)}"
    return ""


# ------------------------------------------------------------ pytest runner

HERE = Path(__file__).resolve().parent
RTL_DIR = HERE.parent / "rtl"
SYNC_DIR = HERE.parents[1] / "01_cdc_sync" / "sync_2ff"
SYNC_FILES = {
    "rtl": SYNC_DIR / "rtl" / "sync_2ff.vhd",           # the real synchronizer
    "model": SYNC_DIR / "tb" / "sync_2ff_model.vhd",    # with random metastability delay
}
UART_FILES = [RTL_DIR / "uart_tx.vhd", RTL_DIR / "uart_rx.vhd", RTL_DIR / "uart_loopback.vhd"]


def run_cocotb(test_module, toplevel, clk_hz, baud, sync="rtl", n_bytes=None, test_filter=None):
    """Build the UART sources with GHDL and run one cocotb test module."""
    build_dir = HERE / "sim_build" / f"cocotb_{toplevel}_{sync}_{clk_hz}_{baud}"
    env = {
        "G_CLK_HZ": str(clk_hz),  # so the Python test knows the generics too
        "G_BAUD": str(baud),
        "PYTHONPATH": str(HERE),  # so the simulator finds the test files
    }
    if n_bytes is not None:
        env["N_BYTES"] = str(n_bytes)

    runner = get_runner("ghdl")
    runner.build(
        sources=[SYNC_FILES[sync], *UART_FILES],
        hdl_toplevel=toplevel,
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module=test_module,
        hdl_toplevel=toplevel,
        test_filter=test_filter,
        parameters={"G_CLK_HZ": clk_hz, "G_BAUD": baud},  # VHDL generics
        extra_env=env,
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
