"""cocotb tests for arb_rr (round-robin arbiter).

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # cocotb tests of both arbiters
    make                 # VHDL testbenches + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

Same rule as the VHDL testbench: drive req/hold on the FALLING edge. gnt is
combinational, so we read it a quarter period later, still before the RISING
edge where the arbiter moves its "last winner" pointer.

Every cycle is checked twice:
  - against RoundRobinModel, the exact grant order (a loop with "mod",
    a different method from the masks in the RTL);
  - against the guarantees on their own (at most one grant, only to a
    requester, nobody refused while idle, fairness bound). These would still
    catch a bug if the model and the RTL shared the same misunderstanding.
"""

import os
import random
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge, Timer
from cocotb_tools.runner import get_results, get_runner

N = int(os.environ.get("G_N", "4"))
ALL = (1 << N) - 1
CLK_NS = 10


def bits(value):
    return f"{value:0{N}b}"


class RoundRobinModel:
    """Reference model of arb_rr: the same two registers, plain Python logic."""

    def __init__(self, n):
        self.n = n
        self.reset()

    def reset(self):
        self.last = self.n - 1   # so requester 0 has the highest priority after reset
        self.had_grant = False

    def is_locked(self, req, hold):
        """hold keeps last cycle's winner, if it still requests."""
        return bool(hold) and self.had_grant and (req >> self.last) & 1 == 1

    def pick(self, req, hold):
        """Index that should be granted this cycle, or None."""
        if self.is_locked(req, hold):
            return self.last
        for k in range(1, self.n + 1):   # start right after the last winner
            i = (self.last + k) % self.n
            if (req >> i) & 1:
                return i
        return None

    def clock(self, winner):
        """What the DUT does at the rising edge."""
        if winner is not None:
            self.last = winner
        self.had_grant = winner is not None


class Checker:
    """Drives one cycle at a time and checks it. Also keeps the fairness
    and coverage counters."""

    def __init__(self, dut):
        self.dut = dut
        self.model = RoundRobinModel(N)
        self.waited = [0] * N        # grants to OTHERS while requester i keeps waiting
        self.max_waited = 0
        self.granted = [0] * N
        self.wraps = 0               # winner index below the previous winner
        self.all_req = 0             # cycles with every requester asking
        self.held_contested = 0      # hold kept the grant while others waited
        self.cycles = 0
        self.gnt = 0

    async def reset(self):
        await FallingEdge(self.dut.clk)
        self.dut.rst.value = 1
        self.dut.req.value = 0
        self.dut.hold.value = 0
        await FallingEdge(self.dut.clk)
        await FallingEdge(self.dut.clk)
        self.dut.rst.value = 0
        self.model.reset()
        self.waited = [0] * N
        self.gnt = 0

    async def cycle(self, req, hold=0):
        await FallingEdge(self.dut.clk)
        self.dut.req.value = req
        self.dut.hold.value = hold
        await Timer(CLK_NS / 4, unit="ns")   # gnt is combinational: let it settle
        gnt = int(self.dut.gnt.value)
        m = self.model

        # 1. exact order
        winner = m.pick(req, hold)
        expected = 0 if winner is None else 1 << winner
        assert gnt == expected, (
            f"req={bits(req)} hold={hold} last={m.last}: "
            f"got gnt={bits(gnt)}, expected {bits(expected)}")

        # 2. the guarantees, checked on their own
        assert gnt & (gnt - 1) == 0, f"two grants at once: gnt={bits(gnt)}"
        assert gnt & ~req == 0, f"grant to a requester that is not asking: req={bits(req)} gnt={bits(gnt)}"
        assert req == 0 or gnt != 0, f"nobody granted although req={bits(req)}"

        # 3. fairness: count new grants to others while i waits
        is_new = winner is not None and not m.is_locked(req, hold)
        for i in range(N):
            if (req >> i) & 1 and not (gnt >> i) & 1:
                self.waited[i] += is_new
                assert self.waited[i] <= N - 1, (
                    f"fairness: requester {i} saw {self.waited[i]} grants to others")
                self.max_waited = max(self.max_waited, self.waited[i])
            else:
                self.waited[i] = 0

        # 4. coverage
        if winner is not None:
            self.granted[winner] += 1
            if is_new and m.had_grant and winner < m.last:
                self.wraps += 1
            if not is_new and req & ~gnt:
                self.held_contested += 1
        self.all_req += req == ALL
        self.cycles += 1

        # 5. what the DUT does at the next rising edge
        m.clock(winner)
        self.gnt = gnt
        return gnt


async def setup(dut):
    """Start the clock and reset the arbiter."""
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.rst.value = 1
    dut.req.value = 0
    dut.hold.value = 0
    chk = Checker(dut)
    await chk.reset()
    return chk


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def rotation_all_requesting(dut):
    """Everybody requests all the time: grants rotate 0, 1, ..., N-1, 0, ..."""
    chk = await setup(dut)
    for k in range(3 * N):
        gnt = await chk.cycle(ALL)
        assert gnt == 1 << (k % N), f"rotation cycle {k}: gnt={bits(gnt)}"
    # Every requester waited for exactly N-1 others: the worst case is tight.
    assert chk.max_waited == N - 1


@cocotb.test()
async def single_requester(dut):
    """One requester at a time gets the grant at once, every cycle."""
    chk = await setup(dut)
    for i in range(N):
        for _ in range(3):
            gnt = await chk.cycle(1 << i)
            assert gnt == 1 << i, f"single requester {i}: gnt={bits(gnt)}"


@cocotb.test()
async def hold_and_drop(dut):
    """hold keeps the grant; when the holder drops req, the grant moves on."""
    chk = await setup(dut)
    assert await chk.cycle(ALL) == 1          # requester 0 wins (first after reset)
    for _ in range(5):
        gnt = await chk.cycle(ALL, hold=1)
        assert gnt == 1, f"hold: requester 0 lost the grant, gnt={bits(gnt)}"
    # 0 drops its request while hold is still 1: the grant must move on at once.
    gnt = await chk.cycle(ALL & ~1, hold=1)
    assert gnt == (0b10 if N > 1 else 0), f"drop while held: gnt={bits(gnt)}"
    # hold with nobody granted in the previous cycle changes nothing
    await chk.cycle(0, hold=1)
    gnt = await chk.cycle(1 << (N - 1), hold=1)
    assert gnt == 1 << (N - 1), "hold after an idle cycle blocked a new grant"


@cocotb.test()
async def random_traffic(dut):
    """Random requests and random hold, in 4 phases. Coverage checked at the end."""
    chk = await setup(dut)
    # (chance a requester asks, sticky = keeps asking until granted)
    phases = [(0.2, False), (0.6, False), (0.3, True), (0.9, True)]
    cycles_per_phase = 1000
    req = 0
    for density, sticky in phases:
        for _ in range(cycles_per_phase):
            for i in range(N):
                ask = random.random() < density
                if sticky:
                    if (chk.gnt >> i) & 1:
                        req &= ~(1 << i)      # granted: this request is done
                    if ask:
                        req |= 1 << i
                else:
                    req = (req | (1 << i)) if ask else (req & ~(1 << i))
            hold = int(random.random() < 0.25)
            await chk.cycle(req, hold)

    dut._log.info("G_N=%d: %d cycles, granted %s, wraps %d, all-request %d, "
                  "contested holds %d, worst wait %d grants",
                  N, chk.cycles, chk.granted, chk.wraps, chk.all_req,
                  chk.held_contested, chk.max_waited)
    # Coverage: fail if an important case never happened.
    for i in range(N):
        assert chk.granted[i] > 0, f"coverage: requester {i} was never granted"
    assert chk.all_req > 0, "coverage: never saw all requesters at once"
    if N > 1:
        assert chk.wraps > 0, "coverage: the pointer never wrapped around"
        assert chk.held_contested > 0, "coverage: hold never kept a contested grant"
    assert chk.max_waited == N - 1, "coverage: the worst-case wait never happened"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = [HERE.parent / "rtl" / "arb_fixed.vhd", HERE.parent / "rtl" / "arb_rr.vhd"]


@pytest.mark.parametrize("n", [1, 2, 4, 5, 8])
def test_arb_rr(n):
    build_dir = HERE / "sim_build" / f"cocotb_rr_n{n}"
    runner = get_runner("ghdl")
    runner.build(
        sources=RTL,
        hdl_toplevel="arb_rr",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_arb_rr",
        hdl_toplevel="arb_rr",
        parameters={"G_N": n},
        extra_env={"G_N": str(n), "PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
