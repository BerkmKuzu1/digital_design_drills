"""cocotb tests for sync_fifo.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb-fifo     # only these cocotb tests
    make                 # all VHDL + cocotb tests of this drill
    make cocotb WAVES=1  # also save waveforms in sim_build/

A Python reference model (a deque) predicts every output, every cycle:
count, full, empty and rd_data. With one clock the FIFO is deterministic,
so the comparison is exact.

Same rule as the VHDL testbench: drive inputs and look at outputs on the
FALLING edge; the FIFO acts on the RISING edge.
"""

import os
import random
from collections import deque
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge
from cocotb_tools.runner import get_results, get_runner

DATA_W = int(os.environ.get("G_DATA_W", "8"))
ADDR_W = int(os.environ.get("G_ADDR_W", "4"))
DEPTH = 2**ADDR_W

# Chance to write / read in each phase: fill up, drain, medium.
WR_PROB = (0.9, 0.3, 0.6)
RD_PROB = (0.3, 0.9, 0.6)
PHASE_CYCLES = 200


# ---------------------------------------------------------------- helpers

class FifoModel:
    """What the FIFO should contain. The policy from the spec: each side only
    looks at its own flag, so a write while full and a read while empty are
    ignored, even if the other side is active in the same cycle."""

    def __init__(self):
        self.words = deque()

    def step(self, wr, rd, data):
        wr_ok = wr and len(self.words) < DEPTH
        rd_ok = rd and len(self.words) > 0
        if rd_ok:
            self.words.popleft()
        if wr_ok:
            self.words.append(data)


def check(dut, model, where):
    """Compare every output with the model (call on a falling edge)."""
    n = len(model.words)
    count = int(dut.count.value)
    assert count == n, f"{where}: count is {count}, expected {n}"
    assert int(dut.full.value) == (n == DEPTH), f"{where}: full is {dut.full.value} with {n} words"
    assert int(dut.empty.value) == (n == 0), f"{where}: empty is {dut.empty.value} with {n} words"
    if n > 0:
        actual = int(dut.rd_data.value)
        assert actual == model.words[0], (
            f"{where}: rd_data is 0x{actual:x}, expected 0x{model.words[0]:x}")


async def step(dut, model, wr, rd, data=0, where=""):
    """One clock cycle: check, drive, update the model, wait for the next falling edge."""
    check(dut, model, where)
    dut.wr_en.value = int(wr)
    dut.rd_en.value = int(rd)
    dut.wr_data.value = data
    model.step(wr, rd, data)
    await FallingEdge(dut.clk)


async def setup(dut):
    """Start the clock, reset for 3 cycles, return on a falling edge."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.wr_en.value = 0
    dut.rd_en.value = 0
    dut.wr_data.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)


def rand_word():
    return random.randrange(2**DATA_W)


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def fill_to_capacity(dut):
    """Exactly DEPTH words fit; full goes high on the last one, not before."""
    await setup(dut)
    model = FifoModel()
    check(dut, model, "after reset")
    assert dut.empty.value == 1 and dut.full.value == 0 and int(dut.count.value) == 0

    for i in range(DEPTH):
        assert dut.full.value == 0, f"full already after {i} words"
        await step(dut, model, 1, 0, rand_word(), f"fill word {i}")
    assert dut.full.value == 1 and int(dut.count.value) == DEPTH, "not full after DEPTH words"

    # Extra writes while full: ignored, nothing changes.
    for _ in range(3):
        await step(dut, model, 1, 0, 0xEE & (2**DATA_W - 1), "write while full")

    # Drain and check every word.
    while model.words:
        await step(dut, model, 0, 1, where="drain")
    assert dut.empty.value == 1 and int(dut.count.value) == 0

    # Extra reads while empty: ignored.
    for _ in range(3):
        await step(dut, model, 0, 1, where="read while empty")
    check(dut, model, "end")


@cocotb.test()
async def read_write_when_full_or_empty(dut):
    """The two corner cases of a simultaneous read + write (see the spec)."""
    await setup(dut)
    model = FifoModel()

    # Empty + read + write: only the write happens, the word shows up next cycle.
    await step(dut, model, 1, 1, 0x5A & (2**DATA_W - 1), "rd+wr while empty")
    assert int(dut.count.value) == 1 and dut.empty.value == 0, "rd+wr while empty: expected 1 word"

    # Fill up.
    while len(model.words) < DEPTH:
        await step(dut, model, 1, 0, rand_word(), "fill")
    assert dut.full.value == 1

    # Full + read + write: only the read happens.
    await step(dut, model, 1, 1, 0x33 & (2**DATA_W - 1), "rd+wr while full")
    assert int(dut.count.value) == DEPTH - 1 and dut.full.value == 0, (
        "rd+wr while full: expected count DEPTH-1 (the write must be ignored)")

    # Now not full: read + write together keeps the count, both happen.
    for _ in range(2 * DEPTH):
        await step(dut, model, 1, 1, rand_word(), "rd+wr in between")
    assert int(dut.count.value) == DEPTH - 1

    while model.words:
        await step(dut, model, 0, 1, where="drain")
    check(dut, model, "end")


@cocotb.test()
async def random_traffic(dut):
    """Random data and rates in phases; every output checked every cycle."""
    await setup(dut)
    model = FifoModel()
    cov = dict(full=0, empty=0, wr_while_full=0, rd_while_empty=0,
               rdwr_full=0, rdwr_empty=0, rdwr_mid=0)

    for cycle in range(15000):
        ph = (cycle // PHASE_CYCLES) % 3
        wr = random.random() < WR_PROB[ph]
        rd = random.random() < RD_PROB[ph]

        n = len(model.words)
        cov["full"] += n == DEPTH
        cov["empty"] += n == 0
        cov["wr_while_full"] += wr and n == DEPTH
        cov["rd_while_empty"] += rd and n == 0
        if wr and rd:
            key = "rdwr_full" if n == DEPTH else "rdwr_empty" if n == 0 else "rdwr_mid"
            cov[key] += 1

        await step(dut, model, wr, rd, rand_word(), f"cycle {cycle}")
    check(dut, model, "end")

    dut._log.info("depth %d, coverage %s", DEPTH, cov)
    # Coverage: make sure the interesting cases really happened.
    for key, hits in cov.items():
        assert hits > 0, f"coverage hole: {key} never happened"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl" / "sync_fifo.vhd"

# (G_DATA_W, G_ADDR_W)
CONFIGS = [
    (8, 4),   # the default: depth 16
    (8, 1),   # smallest: depth 2, full and empty all the time
    (16, 3),  # wider data, depth 8
]


@pytest.mark.parametrize("data_w,addr_w", CONFIGS)
def test_sync_fifo(data_w, addr_w):
    build_dir = HERE / "sim_build" / f"cocotb_fifo_d{data_w}_a{addr_w}"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL],
        hdl_toplevel="sync_fifo",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_sync_fifo",
        hdl_toplevel="sync_fifo",
        parameters={"G_DATA_W": data_w, "G_ADDR_W": addr_w},
        extra_env={
            "G_DATA_W": str(data_w),
            "G_ADDR_W": str(addr_w),
            "PYTHONPATH": str(HERE),
        },
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
