"""cocotb tests for regfile.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbenches + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

Same timing as the VHDL testbench. In every cycle:
    falling edge : drive the write port and both read addresses
    +1 ns        : check both read ports against the model  } OLD values,
    just before  : check them again                         } also for the
      the rising edge                                       } register being written
    rising edge  : the regfile writes, then the model does the same

The tests run one after the other in the SAME simulation, and the regfile
has no reset, so register contents carry over from test to test. The model
therefore lives at module level and is shared by all tests, and
`uninitialised` must stay the first test.
"""

import os
import random
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer
from cocotb_tools.runner import get_results, get_runner

PERIOD_NS = 10
MASK = 0xFFFF_FFFF

# The model: value of each register, or None = never written (reads 'U').
model = [None] * 32
# Coverage, counted over all tests.
cov = dict(
    written=[0] * 32,       # cycles with wr_en = 1, per address (x0 included)
    read1=[0] * 32,         # reads on rs1, per address
    read2=[0] * 32,         # reads on rs2, per address
    rdw1=0, rdw2=0,         # read-during-write on rs1 / rs2
    we_off=0,               # cycles with wr_en = 0
)


def expected(n):
    """What a read of register n must show (None = undefined, all 'U')."""
    return 0 if n == 0 else model[n]


def check_port(port, addr, signal, when):
    exp = expected(addr)
    if exp is None:
        # Never written: no reset, so the simulator shows 'U' in every bit.
        assert str(signal.value) == "U" * 32, (
            f"{port} x{addr} {when}: never written, expected all 'U', got {signal.value}")
    else:
        assert signal.value.is_resolvable, f"{port} x{addr} {when}: got {signal.value}"
        got = int(signal.value)
        assert got == exp, f"{port} x{addr} {when}: got 0x{got:08x}, expected 0x{exp:08x}"


async def start(dut):
    """Start the clock. cocotb stops every task (the clock too) at the end of
    each test, so each test starts its own clock."""
    cocotb.start_soon(Clock(dut.clk, PERIOD_NS, unit="ns").start())


async def cycle(dut, we, wa, wd, ra1, ra2):
    """One clock cycle: drive, check twice (old values), the edge writes."""
    await FallingEdge(dut.clk)
    dut.wr_en.value = we
    dut.wr_addr.value = wa
    dut.wr_data.value = wd
    dut.rs1_addr.value = ra1
    dut.rs2_addr.value = ra2

    await Timer(1, unit="ns")
    check_port("rs1", ra1, dut.rs1_data, "after the inputs changed")
    check_port("rs2", ra2, dut.rs2_data, "after the inputs changed")
    await Timer(PERIOD_NS / 2 - 2, unit="ns")  # 1 ns before the rising edge
    check_port("rs1", ra1, dut.rs1_data, "just before the clock edge")
    check_port("rs2", ra2, dut.rs2_data, "just before the clock edge")

    cov["read1"][ra1] += 1
    cov["read2"][ra2] += 1
    if we:
        cov["written"][wa] += 1
        cov["rdw1"] += wa != 0 and wa == ra1
        cov["rdw2"] += wa != 0 and wa == ra2
    else:
        cov["we_off"] += 1

    # The rising edge writes the register; the model does the same.
    if we and wa != 0:
        model[wa] = wd


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def uninitialised(dut):
    """Before any write: x0 reads 0, every other register reads 'U' (no reset)."""
    await start(dut)
    for i in range(32):
        await cycle(dut, 0, 0, 0, i, 31 - i)


@cocotb.test()
async def x0_ignores_writes(dut):
    """Writes to x0 are thrown away; x0 reads 0 during and after them."""
    await start(dut)
    for value in (MASK, 0x1234_5678, random.getrandbits(32)):
        await cycle(dut, 1, 0, value, 0, 0)
    await cycle(dut, 0, 0, 0, 0, 0)


@cocotb.test()
async def all_registers(dut):
    """Write every register with a different value, read each back on both ports."""
    await start(dut)
    values = random.sample(range(1, 2**32), 31)
    for i in range(1, 32):
        await cycle(dut, 1, i, values[i - 1], i, 0)
    for i in range(32):
        await cycle(dut, 0, 0, 0, i, 31 - i)
    for i in range(1, 32):
        assert model[i] == values[i - 1]


@cocotb.test()
async def read_during_write(dut):
    """Reading the register being written shows the old value until the edge."""
    await start(dut)
    for reg in (1, 5, 31):
        old = random.getrandbits(32)
        new = old ^ MASK  # every bit different, so any mix-up is visible
        await cycle(dut, 1, reg, old, 0, 0)
        await cycle(dut, 1, reg, new, reg, reg)  # checks: still old
        await cycle(dut, 0, 0, 0, reg, reg)      # checks: now new
        assert int(dut.rs1_data.value) == new and int(dut.rs2_data.value) == new
    # Two writes in a row to the same register.
    await cycle(dut, 1, 9, 0x1111_1111, 9, 9)
    await cycle(dut, 1, 9, 0x2222_2222, 9, 9)
    await cycle(dut, 0, 0, 0, 9, 9)


@cocotb.test()
async def write_enable_off(dut):
    """wr_en = 0 must not write, even with a valid address and data."""
    await start(dut)
    for reg in range(1, 32):
        await cycle(dut, 0, reg, random.getrandbits(32), reg, reg)
        await cycle(dut, 0, 0, 0, reg, reg)  # after the edge: still the old value?


@cocotb.test()
async def random_traffic(dut):
    """Random writes and reads. Reads often hit the write address."""
    await start(dut)
    n = int(os.environ.get("N_RANDOM", "5000"))
    for _ in range(n):
        wa = random.randrange(32)
        ra1 = wa if random.random() < 0.25 else random.randrange(32)
        ra2 = wa if random.random() < 0.25 else random.randrange(32)
        await cycle(dut, random.randint(0, 1), wa, random.getrandbits(32), ra1, ra2)

    # Coverage over all tests: a test that passes by luck proves nothing.
    for i in range(32):
        assert cov["written"][i] > 0, f"coverage hole: x{i} never written"
        assert cov["read1"][i] > 0, f"coverage hole: x{i} never read on rs1"
        assert cov["read2"][i] > 0, f"coverage hole: x{i} never read on rs2"
    for key in ("rdw1", "rdw2", "we_off"):
        assert cov[key] > 0, f"coverage hole: {key} never happened"
    dut._log.info("%d random cycles OK | x0 write attempts %d | read-during-write rs1 %d rs2 %d",
                  n, cov["written"][0], cov["rdw1"], cov["rdw2"])


# ---------------------------------------------------------- pytest runner

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl"


def test_regfile():
    build_dir = HERE / "sim_build" / "cocotb_regfile"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL / "regfile.vhd"],
        hdl_toplevel="regfile",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_regfile",
        hdl_toplevel="regfile",
        extra_env={"PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
