"""cocotb tests for sync_2ff.

How to run (from this tb/ folder, after `source env.sh` in the repo root):
    make                 # all tests
    make WAVES=1         # same, and also save waveforms in sim_build/

The file has two parts:
  1. cocotb tests   (async functions)  -> they run INSIDE the simulator
  2. pytest runners (test_* functions) -> they build the VHDL and start GHDL
"""

import os
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer
from cocotb_tools.runner import get_results, get_runner

DST_PERIOD_NS = 10.0  # clk_dst = 100 MHz
SRC_PERIOD_NS = 7.3   # d_async changes on a ~137 MHz grid. 10 / 7.3 is not an
                      # integer, so the change lands at a different place
                      # relative to the clk_dst edge each time.
N_CHANGES = 200


# ---------------------------------------------------------------- helpers

async def start(dut):
    """Start clk_dst, set d_async = 0, wait until the chain is all zeros."""
    cocotb.start_soon(Clock(dut.clk_dst, DST_PERIOD_NS, unit="ns").start())
    dut.d_async.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk_dst)


async def change_and_measure(dut, value, wait_src_periods):
    """Wait a few source periods, change d_async, and count how many
    clk_dst edges it takes until q shows the new value."""
    await Timer(SRC_PERIOD_NS * wait_src_periods, unit="ns")
    dut.d_async.value = value
    edges = 0
    while True:
        await RisingEdge(dut.clk_dst)
        edges += 1
        await ReadOnly()  # look at q after everything at this edge has settled
        if int(dut.q.value) == value:
            return edges
        assert edges < 10, "q never followed d_async"


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def latency_is_g_stages(dut):
    """Real RTL: every change must reach q after exactly G_STAGES edges."""
    g = int(os.environ["G_STAGES"])
    await start(dut)
    value = 0
    for i in range(N_CHANGES):
        value ^= 1
        edges = await change_and_measure(dut, value, 1 + i % 9)
        assert edges == g, f"change {i}: latency {edges}, expected {g}"
    dut._log.info("all %d changes arrived after %d edges", N_CHANGES, g)


@cocotb.test()
async def meta_latency_is_g_or_g_plus_1(dut):
    """With the metastability model: latency is G_STAGES or G_STAGES + 1,
    never anything else, and both cases really happen."""
    g = int(os.environ["G_STAGES"])
    await start(dut)
    counts = {}
    value = 0
    for i in range(N_CHANGES):
        value ^= 1
        edges = await change_and_measure(dut, value, 1 + i % 9)
        assert edges in (g, g + 1), f"change {i}: latency {edges}, expected {g} or {g + 1}"
        counts[edges] = counts.get(edges, 0) + 1
    dut._log.info("latency counts: %s", counts)
    assert len(counts) == 2, "the model never produced one of the two latencies"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = [HERE.parent / "rtl" / "sync_2ff.vhd"]
MODEL = [HERE / "sync_2ff_model.vhd"]  # same entity, with the metastability model


def run(sources, test_name, g_stages):
    toplevel = "sync_2ff"
    build_dir = HERE / "sim_build" / f"{sources[0].stem}_g{g_stages}"
    runner = get_runner("ghdl")
    runner.build(
        sources=sources,
        hdl_toplevel=toplevel,
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_sync_2ff",
        hdl_toplevel=toplevel,
        test_filter=test_name,
        parameters={"G_STAGES": g_stages},       # VHDL generic
        extra_env={
            "G_STAGES": str(g_stages),  # so the Python test knows it too
            "PYTHONPATH": str(HERE),    # so the simulator finds this file
        },
        test_args=["--std=08"],
        build_dir=build_dir,
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"


@pytest.mark.parametrize("g_stages", [2, 3])
def test_rtl(g_stages):
    run(RTL, "latency_is_g_stages", g_stages)


@pytest.mark.parametrize("g_stages", [2, 3])
def test_meta_model(g_stages):
    run(MODEL, "meta_latency_is_g_or_g_plus_1", g_stages)
