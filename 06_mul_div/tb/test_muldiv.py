"""cocotb tests for muldiv (RV32M multiply/divide unit).

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbench + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/
    N_RANDOM=500 make cocotb   # fewer random operations per op (default 2000)

Every result is compared with rv32m(), a Python model of the RISC-V "M"
rules. Every operation is also checked for: done exactly LATENCY cycles after
start and only for one cycle, busy high in between, starts while busy ignored.

Same rule as the VHDL testbench: drive inputs and look at outputs on the
FALLING edge; the unit acts on the RISING edge.
"""

import os
import random
from collections import Counter
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import FallingEdge
from cocotb_tools.runner import get_results, get_runner

XLEN = 32
MASK = (1 << XLEN) - 1
LATENCY = XLEN + 2  # must match LATENCY in muldiv_pkg.vhd
N_RANDOM = int(os.environ.get("N_RANDOM", "2000"))

# op code = funct3 of the M instruction
MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU = range(8)
OP_NAMES = ["MUL", "MULH", "MULHSU", "MULHU", "DIV", "DIVU", "REM", "REMU"]
DIV_OPS = (DIV, DIVU, REM, REMU)

MOST_NEG = 0x80000000  # -2^31
CORNERS = [
    0x00000000, 0x00000001, 0xFFFFFFFF, 0x7FFFFFFF,  # 0, 1, -1, max
    0x80000000, 0x80000001, 0x7FFFFFFE, 0x00000002,  # min, min+1, max-1, 2
    0xFFFFFFFE, 0x00000003, 0xFFFFFFFD, 0x0000FFFF,  # -2, 3, -3, 16 bits
    0xFFFF0000, 0x00010000, 0x12345678, 0xDEADBEEF,  # big mixed values
]


# ------------------------------------------------------- reference model

def to_signed(x):
    """Read a 32-bit pattern as a signed number."""
    return x - (1 << XLEN) if x & (1 << (XLEN - 1)) else x


def rv32m(op, a, b):
    """Result of one RV32M instruction. a and b are 32-bit patterns (0..2^32-1),
    the result is a 32-bit pattern too.

    Careful with Python: ints never overflow (good for products), but // and %
    round toward MINUS infinity, while RISC-V rounds toward ZERO. So we divide
    the magnitudes and put the sign back by hand.
    """
    sa, sb = to_signed(a), to_signed(b)
    if op == MUL:
        r = sa * sb                 # low 32 bits are the same for any signedness
    elif op == MULH:
        r = (sa * sb) >> XLEN       # >> on a negative int keeps the sign: bits 63..32
    elif op == MULHSU:
        r = (sa * b) >> XLEN
    elif op == MULHU:
        r = (a * b) >> XLEN
    elif b == 0:                    # divide by zero: no trap, fixed results
        r = MASK if op in (DIV, DIVU) else a
    elif op in (DIVU, REMU):
        r = a // b if op == DIVU else a % b   # both >= 0: no rounding trouble
    else:                           # DIV, REM
        q = abs(sa) // abs(sb)      # round toward zero ...
        if (sa < 0) != (sb < 0):
            q = -q                  # ... then the sign
        # -2^31 / -1 gives q = +2^31, which wraps to 0x80000000 below: the
        # RISC-V overflow rule. The remainder is then 0, also as required.
        r = q if op == DIV else sa - q * sb   # remainder takes the sign of a
    return r & MASK


def test_reference_model():
    """Hand-computed answers: is the Python model itself right?"""
    m = lambda x: x & MASK
    assert rv32m(DIV, m(-7), 2) == m(-3)
    assert rv32m(REM, m(-7), 2) == m(-1)
    assert rv32m(REM, 7, m(-2)) == 1
    assert rv32m(DIV, 7, m(-2)) == m(-3)
    assert rv32m(DIV, MOST_NEG, MASK) == MOST_NEG      # overflow
    assert rv32m(REM, MOST_NEG, MASK) == 0
    assert rv32m(DIV, m(-5), 0) == MASK                # divide by zero
    assert rv32m(REM, m(-5), 0) == m(-5)
    assert rv32m(DIVU, 5, 0) == MASK
    assert rv32m(REMU, 5, 0) == 5
    assert rv32m(DIVU, MOST_NEG, MASK) == 0
    assert rv32m(MULH, MASK, MASK) == 0                # -1 * -1 = 1
    assert rv32m(MULHSU, MASK, MASK) == MASK           # -1 * (2^32 - 1)
    assert rv32m(MULHU, MASK, MASK) == 0xFFFFFFFE
    assert rv32m(MUL, MOST_NEG, MASK) == MOST_NEG
    # and a = q * b + r must hold for random signed values
    for _ in range(10000):
        a, b = random.randrange(1 << XLEN), random.randrange(1, 1 << XLEN)
        q, r = to_signed(rv32m(DIV, a, b)), to_signed(rv32m(REM, a, b))
        if not (a == MOST_NEG and b == MASK):
            assert q * to_signed(b) + r == to_signed(a)
            assert abs(r) < abs(to_signed(b))
            assert r == 0 or (r < 0) == (to_signed(a) < 0)


# ---------------------------------------------------------------- helpers

def rand_operand():
    """Random operand, mixed so that small values, corner values and numbers
    of every size come up, not only huge random ones."""
    kind = random.randrange(4)
    if kind == 0:
        return random.randint(-16, 16) & MASK
    if kind == 1:
        return random.choice(CORNERS)
    if kind == 2:
        x = random.randrange(1 << XLEN) >> random.randrange(XLEN)
        return (-x if random.random() < 0.5 else x) & MASK
    return random.randrange(1 << XLEN)


class Stats:
    """Coverage counters."""

    def __init__(self):
        self.ops = Counter()        # op -> count
        self.signs = Counter()      # (op, a < 0, b < 0) -> count
        self.div_zero = Counter()   # op -> count of b = 0
        self.overflow = Counter()   # op -> count of -2^31 / -1
        self.ignored = 0            # start pulses while busy
        self.back_to_back = 0       # start given in the done cycle
        self.resets = 0             # operations aborted by reset

    def check(self, need_overflow=True):
        """Fail if an important case never happened."""
        for op in range(8):
            name = OP_NAMES[op]
            assert self.ops[op] > 0, f"coverage: no {name}"
            for sa in (False, True):
                for sb in (False, True):
                    assert self.signs[op, sa, sb] > 0, \
                        f"coverage: {name} never saw a<0={sa}, b<0={sb}"
            if op in DIV_OPS:
                assert self.div_zero[op] > 0, f"coverage: {name} never divided by zero"
            if op in (DIV, REM) and need_overflow:
                assert self.overflow[op] > 0, f"coverage: {name} never saw -2^31 / -1"
        assert self.ignored > 0, "coverage: no start while busy"
        assert self.back_to_back > 0, "coverage: no back-to-back operation"


async def setup(dut):
    """Start the clock and reset. Returns right after a falling edge."""
    cocotb.start_soon(Clock(dut.clk, 10, unit="ns").start())
    dut.start.value = 0
    dut.op.value = 0
    dut.a.value = 0
    dut.b.value = 0
    dut.rst.value = 1
    for _ in range(5):
        await FallingEdge(dut.clk)
    dut.rst.value = 0
    await idle(dut, 2)


async def idle(dut, n):
    """Stay idle for n cycles: no start, and the unit must show no done, no busy."""
    dut.start.value = 0
    for _ in range(n):
        await FallingEdge(dut.clk)
        assert dut.done.value == 0, "done while idle"
        assert dut.busy.value == 0, "busy while idle"


async def do_op(dut, op, a, b, stats, junk_prob=0.1):
    """Run one operation and check everything about it.

    Call right after a falling edge. Returns right after the falling edge of
    the done cycle, so the next operation can start in that same cycle.
    junk_prob = chance per busy cycle to send a start (with random op/a/b)
    that the unit must ignore.
    """
    name = OP_NAMES[op]
    expected = rv32m(op, a, b)
    if dut.done.value == 1:
        stats.back_to_back += 1
    dut.start.value = 1
    dut.op.value = op
    dut.a.value = a
    dut.b.value = b

    for cycle in range(1, LATENCY + 1):
        await FallingEdge(dut.clk)
        if cycle < LATENCY:
            assert dut.done.value == 0, \
                f"{name}: done came early, after {cycle} cycles instead of {LATENCY}"
            assert dut.busy.value == 1, f"{name}: busy low in cycle {cycle}"
            if random.random() < junk_prob:
                dut.start.value = 1      # the unit is busy: this must be ignored
                dut.op.value = random.randrange(8)
                dut.a.value = random.randrange(1 << XLEN)
                dut.b.value = random.randrange(1 << XLEN)
                stats.ignored += 1
            else:
                dut.start.value = 0
        else:
            assert dut.done.value == 1, f"{name}: no done after {LATENCY} cycles"
            assert dut.busy.value == 0, f"{name}: busy still high in the done cycle"
            got = int(dut.result.value)
            assert got == expected, (
                f"{name} a=0x{a:08x} b=0x{b:08x}: got 0x{got:08x}, expected 0x{expected:08x}")

    stats.ops[op] += 1
    stats.signs[op, bool(a >> 31), bool(b >> 31)] += 1
    if b == 0:
        stats.div_zero[op] += 1
    if a == MOST_NEG and b == MASK:
        stats.overflow[op] += 1


async def random_gap(dut):
    """Usually start the next operation right away (back-to-back),
    sometimes wait a few idle cycles first."""
    if random.randrange(3) == 0:
        await idle(dut, random.randint(1, 3))


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def directed_corners(dut):
    """Every op x every pair of corner values: 0, 1, -1, 0x7fffffff, 0x80000000, ...
    This always includes divide by zero and -2^31 / -1."""
    stats = Stats()
    await setup(dut)
    for op in range(8):
        for a in CORNERS:
            for b in CORNERS:
                await do_op(dut, op, a, b, stats)
                await random_gap(dut)
    await idle(dut, 1)
    dut._log.info("directed: %d operations, %d ignored starts, %d back-to-back",
                  sum(stats.ops.values()), stats.ignored, stats.back_to_back)
    stats.check()


@cocotb.test()
async def random_operands(dut):
    """N_RANDOM random operand pairs for every op, in random op order."""
    stats = Stats()
    await setup(dut)
    ops = [op for op in range(8) for _ in range(N_RANDOM)]
    random.shuffle(ops)
    for op in ops:
        await do_op(dut, op, rand_operand(), rand_operand(), stats)
        await random_gap(dut)
    await idle(dut, 1)
    dut._log.info("random: %d operations, ops %s, div by zero %s, overflow %s",
                  sum(stats.ops.values()), dict(stats.ops), dict(stats.div_zero),
                  dict(stats.overflow))
    for op in range(8):
        assert stats.ops[op] == N_RANDOM
    # The one overflow pair comes up only by luck here; directed_corners covers it.
    stats.check(need_overflow=False)


@cocotb.test()
async def start_held_high(dut):
    """start stays high all the time: the unit must ignore it while busy and
    start a new operation in every done cycle, with the op/a/b of that cycle."""
    stats = Stats()
    await setup(dut)
    for _ in range(100):
        await do_op(dut, random.randrange(8), rand_operand(), rand_operand(), stats,
                    junk_prob=1.0)
    await idle(dut, 3)
    assert stats.back_to_back == 99
    assert stats.ignored == 100 * (LATENCY - 1)


@cocotb.test()
async def reset_while_busy(dut):
    """Reset in the middle of an operation: it is dropped (no done), busy goes
    low, and the next operation works normally."""
    stats = Stats()
    await setup(dut)
    for op in range(8):
        dut.start.value = 1
        dut.op.value = op
        dut.a.value = random.randrange(1 << XLEN)
        dut.b.value = random.randrange(1 << XLEN)
        for _ in range(random.randint(1, LATENCY - 1)):
            await FallingEdge(dut.clk)
            dut.start.value = 0
        assert dut.busy.value == 1, "reset test: unit not busy"
        dut.rst.value = 1
        await FallingEdge(dut.clk)
        dut.rst.value = 0
        stats.resets += 1
        await idle(dut, LATENCY + 2)   # no late done, busy stays low
        await do_op(dut, op, rand_operand(), rand_operand(), stats, junk_prob=0.0)
        await idle(dut, 1)
    assert stats.resets == 8 and sum(stats.ops.values()) == 8


# ---------------------------------------------------------- pytest runners

HERE = Path(__file__).resolve().parent
RTL_DIR = HERE.parent / "rtl"
SOURCES = [RTL_DIR / f for f in ("muldiv_pkg.vhd", "multiplier.vhd", "divider.vhd", "muldiv.vhd")]


def test_muldiv():
    build_dir = HERE / "sim_build" / "cocotb"
    runner = get_runner("ghdl")
    runner.build(
        sources=SOURCES,
        hdl_toplevel="muldiv",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_muldiv",
        hdl_toplevel="muldiv",
        extra_env={"N_RANDOM": str(N_RANDOM), "PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
