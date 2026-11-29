"""cocotb tests for skid_buffer.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb-skid     # only these cocotb tests
    make                 # all VHDL + cocotb tests of this drill
    make cocotb WAVES=1  # also save waveforms in sim_build/

What is checked:
  - data and order: a scoreboard (deque) of every word accepted at the input
  - protocol: while m_valid = 1 and m_ready = 0, m_valid and m_data stay put
  - throughput: with s_valid = m_ready = 1, one word per cycle
  - registered s_ready: changing m_ready in the middle of a cycle must not
    move s_ready (no combinational path m_ready -> s_ready)

Same rule as the VHDL testbench: drive inputs and look at outputs on the
FALLING edge; the DUT acts on the RISING edge. After driving we wait 1 ps
so the new inputs settle, and only then decide what the next edge does.
"""

import os
import random
from collections import deque
from pathlib import Path

import cocotb
import pytest
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, Timer
from cocotb_tools.runner import get_results, get_runner

DATA_W = int(os.environ.get("G_DATA_W", "8"))

# (chance the source offers a word, chance the sink is ready) per phase
PHASES = [
    (0.9, 0.3),  # heavy backpressure: the skid register fills often
    (0.5, 0.9),  # light backpressure
    (0.7, 0.5),  # medium
    (0.95, 0.6),
]
PHASE_CYCLES = 250


# ---------------------------------------------------------------- helpers

async def setup(dut):
    """Start the clock, reset for 3 cycles, return on a falling edge."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.s_valid.value = 0
    dut.s_data.value = 0
    dut.m_ready.value = 0
    dut.rst.value = 1
    await ClockCycles(dut.clk, 3)
    await FallingEdge(dut.clk)
    dut.rst.value = 0
    await FallingEdge(dut.clk)


async def settle():
    """Let inputs driven on this falling edge reach the DUT (no clock edge in 1 ps)."""
    await Timer(1, unit="ps")


class Bench:
    """Source + sink + checkers. Call cycle() once per falling edge."""

    def __init__(self, dut):
        self.dut = dut
        self.scoreboard = deque()  # words accepted at the input, not yet out
        self.s_fire = False        # last cycle's offer was accepted
        self.stalled = None        # m_data of last cycle if it was stalled, else None
        self.received = 0
        self.cov = dict(backpressure=0, skid_full=0, skid_drain=0, ready_toggle_m_valid=0)

    async def cycle(self, p_valid, p_ready):
        dut = self.dut

        # 1. Protocol: a stalled word must stay put until it is taken.
        if self.stalled is not None:
            assert dut.m_valid.value == 1, "PROTOCOL: m_valid dropped while stalled"
            assert int(dut.m_data.value) == self.stalled, (
                f"PROTOCOL: m_data changed while stalled "
                f"(0x{self.stalled:x} -> 0x{int(dut.m_data.value):x})")

        # 2. Drive new inputs.
        ready_before = int(dut.s_ready.value)
        if dut.s_valid.value == 1 and not self.s_fire:
            pass  # last offer not taken yet: keep s_valid and s_data (valid/ready rule)
        elif random.random() < p_valid:
            dut.s_valid.value = 1
            dut.s_data.value = random.randrange(2**DATA_W)
        else:
            dut.s_valid.value = 0
            dut.s_data.value = random.randrange(2**DATA_W)  # garbage: must never come out
        new_ready = int(random.random() < p_ready)
        if new_ready != int(dut.m_ready.value) and dut.m_valid.value == 1:
            self.cov["ready_toggle_m_valid"] += 1
        dut.m_ready.value = new_ready

        # 3. Registered s_ready: after the inputs settle, s_ready must not have moved.
        await settle()
        assert int(dut.s_ready.value) == ready_before, (
            f"COMBINATIONAL: s_ready changed {ready_before} -> {int(dut.s_ready.value)} "
            f"without a clock edge")

        # 4. What happens on the coming rising edge?
        self.s_fire = dut.s_valid.value == 1 and dut.s_ready.value == 1
        m_fire = dut.m_valid.value == 1 and dut.m_ready.value == 1
        if self.s_fire:
            self.scoreboard.append(int(dut.s_data.value))
        if m_fire:
            assert self.scoreboard, "m_valid with no word inside (duplicate or garbage)"
            expected = self.scoreboard.popleft()
            actual = int(dut.m_data.value)
            assert actual == expected, (
                f"word {self.received}: got 0x{actual:x}, expected 0x{expected:x}")
            self.received += 1
        stalled = dut.m_valid.value == 1 and dut.m_ready.value == 0
        self.stalled = int(dut.m_data.value) if stalled else None

        # 5. Two registers: at most two words inside.
        assert len(self.scoreboard) <= 2, "more than 2 words inside the skid buffer"

        self.cov["backpressure"] += stalled
        self.cov["skid_full"] += ready_before == 0
        self.cov["skid_drain"] += ready_before == 0 and dut.m_ready.value == 1

        await FallingEdge(dut.clk)
        return self.s_fire, m_fire

    async def drain(self):
        """No new words, sink always ready: everything inside must come out."""
        for _ in range(10):
            await self.cycle(0.0, 1.0)
        assert self.dut.m_valid.value == 0, "m_valid still high after draining"
        assert not self.scoreboard, f"{len(self.scoreboard)} words lost"


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def random_backpressure(dut):
    """Random valid/ready patterns: no loss, no duplication, protocol kept."""
    await setup(dut)
    bench = Bench(dut)
    for cycle in range(12000):
        p_valid, p_ready = PHASES[(cycle // PHASE_CYCLES) % len(PHASES)]
        await bench.cycle(p_valid, p_ready)
    await bench.drain()

    dut._log.info("%d words OK, coverage %s", bench.received, bench.cov)
    # Coverage: make sure the interesting cases really happened.
    for key, hits in bench.cov.items():
        assert hits > 0, f"coverage hole: {key} never happened"


@cocotb.test()
async def full_throughput(dut):
    """s_valid = m_ready = 1 all the time: one word per cycle after the
    first one comes through (latency 1 cycle)."""
    await setup(dut)
    bench = Bench(dut)
    n_cycles = 200
    for cycle in range(n_cycles):
        s_fire, m_fire = await bench.cycle(1.0, 1.0)
        assert s_fire, f"cycle {cycle}: input did not accept a word"
        if cycle >= 1:  # cycle 0: the first word is still on its way in
            assert m_fire, f"cycle {cycle}: no word came out"
    assert bench.received == n_cycles - 1
    await bench.drain()

    # Also after a stall: once m_ready is back, the skid word drains and
    # full speed must come back after 1 cycle.
    for _ in range(5):
        await bench.cycle(1.0, 0.0)  # stall: both registers fill up
    assert dut.s_ready.value == 0, "skid register should be full after a stall"
    fires = [await bench.cycle(1.0, 1.0) for _ in range(50)]
    # cycle 0: the skid word moves up (output fires, input still blocked)
    assert fires[0] == (False, True), f"first cycle after the stall: {fires[0]}"
    assert all(s and m for s, m in fires[1:]), "full speed did not come back after a stall"
    await bench.drain()


@cocotb.test()
async def ready_is_registered(dut):
    """Directed: in every state, wiggle m_ready (and s_valid) in the middle
    of a cycle. s_ready, m_valid and m_data must not move: they are
    flip-flop outputs."""
    await setup(dut)
    states_seen = set()

    async def wiggle(name):
        before = (int(dut.s_ready.value), int(dut.m_valid.value), dut.m_data.value)
        states_seen.add((before[0], before[1]))
        for m_ready, s_valid in [(0, 0), (1, 0), (0, 1), (1, 1), (0, 0)]:
            dut.m_ready.value = m_ready
            dut.s_valid.value = s_valid
            await settle()
            after = (int(dut.s_ready.value), int(dut.m_valid.value), dut.m_data.value)
            assert after == before, (
                f"{name}: outputs changed with m_ready={m_ready}, s_valid={s_valid} "
                f"and no clock edge: {before} -> {after}")
        dut.s_valid.value = 0
        dut.m_ready.value = 0
        await FallingEdge(dut.clk)

    # State 1: empty (s_ready = 1, m_valid = 0).
    await wiggle("empty")
    # State 2: output register full, skid empty (s_ready = 1, m_valid = 1).
    dut.s_valid.value = 1
    dut.s_data.value = 1
    await FallingEdge(dut.clk)  # word 1 goes into the output register
    dut.s_valid.value = 0
    await wiggle("one word inside")
    # State 3: both full (s_ready = 0, m_valid = 1).
    dut.s_valid.value = 1
    dut.s_data.value = 2
    await FallingEdge(dut.clk)  # word 2 skids into the skid register
    dut.s_valid.value = 0
    await wiggle("two words inside")

    assert states_seen == {(1, 0), (1, 1), (0, 1)}, f"states covered: {states_seen}"

    # And the two words still come out, in order.
    dut.m_ready.value = 1
    out = []
    for _ in range(3):
        await settle()
        if dut.m_valid.value == 1:
            out.append(int(dut.m_data.value))
        await FallingEdge(dut.clk)
    assert out == [1, 2], f"after the wiggling got {out}, expected [1, 2]"


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl" / "skid_buffer.vhd"


@pytest.mark.parametrize("data_w", [8, 32])
def test_skid_buffer(data_w):
    build_dir = HERE / "sim_build" / f"cocotb_skid_d{data_w}"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL],
        hdl_toplevel="skid_buffer",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_skid_buffer",
        hdl_toplevel="skid_buffer",
        parameters={"G_DATA_W": data_w},
        extra_env={"G_DATA_W": str(data_w), "PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
