"""cocotb tests for async_fifo.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbench + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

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
from cocotb.triggers import ClockCycles, FallingEdge, Timer
from cocotb.utils import get_sim_time
from cocotb_tools.runner import get_results, get_runner

DATA_W = int(os.environ.get("G_DATA_W", "8"))
ADDR_W = int(os.environ.get("G_ADDR_W", "3"))
SYNC_STAGES = 2
DEPTH = 2**ADDR_W
WR_PERIOD_NS = float(os.environ.get("WR_PERIOD_NS", "10"))
RD_PERIOD_NS = float(os.environ.get("RD_PERIOD_NS", "13.7"))

# Chance to write / read in each phase: fill up, drain, medium.
WR_PROB = (0.9, 0.05, 0.5)
RD_PROB = (0.05, 0.9, 0.5)
# Both sides take the phase from the simulation time, so their phases line up
# even when the clocks are very different. 200 cycles of the slower clock each.
PHASE_NS = 200 * max(WR_PERIOD_NS, RD_PERIOD_NS)


def phase():
    return int(get_sim_time(unit="ns") // PHASE_NS) % 3


# ---------------------------------------------------------------- helpers

async def setup(dut):
    """Start both clocks and reset both sides together."""
    cocotb.start_soon(Clock(dut.wr_clk, WR_PERIOD_NS, unit="ns").start())
    cocotb.start_soon(Clock(dut.rd_clk, RD_PERIOD_NS, unit="ns").start())
    dut.wr_en.value = 0
    dut.rd_en.value = 0
    dut.wr_data.value = 0
    dut.wr_rst.value = 1
    dut.rd_rst.value = 1
    await Timer(10 * (WR_PERIOD_NS + RD_PERIOD_NS), unit="ns")
    dut.wr_rst.value = 0
    dut.rd_rst.value = 0


async def writer(dut, n_words, scoreboard, stats):
    """Write n_words random words at a random rate. Every accepted word
    goes into the scoreboard (a queue of what the reader should get)."""
    sent = 0
    while sent < n_words:
        await FallingEdge(dut.wr_clk)
        is_full = dut.full.value == 1
        stats["full_cycles"] += is_full

        if random.random() < WR_PROB[phase()]:
            dut.wr_en.value = 1
            value = random.randrange(2**DATA_W)
            dut.wr_data.value = value
            if not is_full:
                scoreboard.append(value)  # will be accepted at the next rising edge
                sent += 1
            else:
                stats["writes_while_full"] += 1  # the FIFO must ignore this one
        else:
            dut.wr_en.value = 0

    await FallingEdge(dut.wr_clk)
    dut.wr_en.value = 0


async def reader(dut, n_words, scoreboard, stats):
    """Read n_words at a random rate and compare each one with the scoreboard."""
    got = 0
    while got < n_words:
        await FallingEdge(dut.rd_clk)
        is_empty = dut.empty.value == 1
        stats["empty_cycles"] += is_empty

        if random.random() < RD_PROB[phase()]:
            dut.rd_en.value = 1
            if not is_empty:
                expected = scoreboard.popleft()
                actual = int(dut.rd_data.value)
                assert actual == expected, (
                    f"word {got}: got 0x{actual:02x}, expected 0x{expected:02x}")
                got += 1
            else:
                stats["reads_while_empty"] += 1  # the FIFO must ignore this one
        else:
            dut.rd_en.value = 0

    await FallingEdge(dut.rd_clk)
    dut.rd_en.value = 0


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def random_traffic(dut):
    """Random data, random rates: everything must come out in order."""
    n_words = 2000
    scoreboard = deque()
    stats = dict(full_cycles=0, empty_cycles=0, writes_while_full=0, reads_while_empty=0)

    await setup(dut)
    w = cocotb.start_soon(writer(dut, n_words, scoreboard, stats))
    r = cocotb.start_soon(reader(dut, n_words, scoreboard, stats))
    await w
    await r

    dut._log.info("%d words OK, wr %.1f ns / rd %.1f ns, %s",
                  n_words, WR_PERIOD_NS, RD_PERIOD_NS, stats)
    assert len(scoreboard) == 0, "words left over in the scoreboard"
    # Coverage: make sure the interesting cases really happened.
    for key in stats:
        assert stats[key] > 0, f"coverage hole: {key} never happened"


@cocotb.test()
async def fill_then_drain(dut):
    """Exactly DEPTH words fit; full and empty go high at the right moment."""
    await setup(dut)
    await ClockCycles(dut.rd_clk, 5)
    assert dut.empty.value == 1, "FIFO should be empty after reset"
    assert dut.full.value == 0, "FIFO should not be full after reset"

    # 1. Write until full, nobody reads.
    written = []
    while True:
        await FallingEdge(dut.wr_clk)
        if dut.full.value == 1:
            break
        value = random.randrange(2**DATA_W)
        dut.wr_en.value = 1
        dut.wr_data.value = value
        written.append(value)
        assert len(written) <= DEPTH, "FIFO accepted more than DEPTH words"
    dut.wr_en.value = 0
    assert len(written) == DEPTH, f"full after {len(written)} words, expected {DEPTH}"

    # 2. Nobody reads, so it must stay full.
    await ClockCycles(dut.wr_clk, 20)
    assert dut.full.value == 1, "full dropped although nothing was read"

    # 3. Read everything back.
    read = []
    while len(read) < DEPTH:
        await FallingEdge(dut.rd_clk)
        if dut.empty.value == 0:
            read.append(int(dut.rd_data.value))
            dut.rd_en.value = 1
        else:
            dut.rd_en.value = 0
    await FallingEdge(dut.rd_clk)
    dut.rd_en.value = 0
    assert dut.empty.value == 1, "empty should be high right after the last read"
    assert read == written, f"read {read}, wrote {written}"

    # 4. The write side learns about the free space a few cycles later.
    await ClockCycles(dut.wr_clk, SYNC_STAGES + 3)
    assert dut.full.value == 0, "full never dropped after the FIFO was drained"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
SOURCES = [
    HERE.parents[1] / "01_cdc_sync" / "sync_2ff" / "rtl" / "sync_2ff.vhd",
    HERE.parent / "rtl" / "async_fifo.vhd",
]

# (write period ns, read period ns, G_ADDR_W)
CONFIGS = [
    (10.0, 13.7, 3),  # write faster
    (13.7, 10.0, 3),  # read faster
    (10.0, 10.3, 3),  # almost the same: the phase drifts slowly
    (10.0, 37.1, 4),  # very different, deeper FIFO
]


@pytest.mark.parametrize("wr_ns,rd_ns,addr_w", CONFIGS)
def test_async_fifo(wr_ns, rd_ns, addr_w):
    build_dir = HERE / "sim_build" / f"cocotb_wr{wr_ns}_rd{rd_ns}_a{addr_w}"
    runner = get_runner("ghdl")
    runner.build(
        sources=SOURCES,
        hdl_toplevel="async_fifo",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_async_fifo",
        hdl_toplevel="async_fifo",
        parameters={"G_DATA_W": 8, "G_ADDR_W": addr_w, "G_SYNC_STAGES": SYNC_STAGES},
        extra_env={
            "G_DATA_W": "8",
            "G_ADDR_W": str(addr_w),
            "WR_PERIOD_NS": str(wr_ns),
            "RD_PERIOD_NS": str(rd_ns),
            "PYTHONPATH": str(HERE),
        },
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
