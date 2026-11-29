"""cocotb tests for arb_fixed (fixed-priority arbiter, lowest index wins).

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # cocotb tests of both arbiters
    make                 # VHDL testbenches + cocotb tests

arb_fixed is combinational with only 2**G_N inputs, so the test tries all of
them. The reference is the two's complement trick `req & -req` ("keep only
the lowest set bit"), a different method from the loop in the RTL.
"""

import os
from pathlib import Path

import cocotb
import pytest
from cocotb.triggers import Timer
from cocotb_tools.runner import get_results, get_runner

N = int(os.environ.get("G_N", "4"))


def lowest_bit(req):
    """Reference model: -req flips every bit above the lowest '1', so
    req & -req keeps exactly that lowest '1'. (0 stays 0.)"""
    return req & -req


@cocotb.test()
async def all_patterns(dut):
    """Every possible request pattern gives the lowest-index grant."""
    for req in range(2**N):
        dut.req.value = req
        await Timer(1, unit="ns")  # combinational: let it settle
        gnt = int(dut.gnt.value)
        assert gnt == lowest_bit(req), (
            f"req={req:0{N}b}: got gnt={gnt:0{N}b}, expected {lowest_bit(req):0{N}b}")
    dut._log.info("all %d request patterns OK (G_N=%d)", 2**N, N)


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl" / "arb_fixed.vhd"


@pytest.mark.parametrize("n", [1, 2, 4, 5, 8])
def test_arb_fixed(n):
    build_dir = HERE / "sim_build" / f"cocotb_fixed_n{n}"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL],
        hdl_toplevel="arb_fixed",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_arb_fixed",
        hdl_toplevel="arb_fixed",
        parameters={"G_N": n},
        extra_env={"G_N": str(n), "PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
