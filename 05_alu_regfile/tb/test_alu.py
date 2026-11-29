"""cocotb tests for alu.

Run (in this folder, after `source env.sh` in the repo root):
    make cocotb          # only the cocotb tests
    make                 # VHDL testbenches + cocotb tests
    make cocotb WAVES=1  # also save waveforms in sim_build/

The ALU has no clock: put a, b, op on the inputs, wait 1 ns, check y
against the Python model of RV32I.
"""

import os
import random
from pathlib import Path

import cocotb
from cocotb.triggers import Timer
from cocotb_tools.runner import get_results, get_runner

MASK = 0xFFFF_FFFF

# RV32I: (funct3, bit 30 of the instruction = funct7[5]) for each operation.
# The ALU op code must be  bit30 & funct3  (see ../spec.md), so we compute
# the codes from this table instead of copying them from alu_pkg.vhd.
# If the package ever drifts from the decoder rule, these tests fail.
RV32I = {
    "ADD":  (0b000, 0), "SUB": (0b000, 1),
    "SLL":  (0b001, 0),
    "SLT":  (0b010, 0), "SLTU": (0b011, 0),
    "XOR":  (0b100, 0),
    "SRL":  (0b101, 0), "SRA": (0b101, 1),
    "OR":   (0b110, 0), "AND": (0b111, 0),
}
OPCODE = {name: (bit30 << 3) | funct3 for name, (funct3, bit30) in RV32I.items()}
UNUSED_CODES = sorted(set(range(16)) - set(OPCODE.values()))

# Values where ALUs usually break.
CORNERS = [
    0x0000_0000, 0x0000_0001, 0x0000_0002, 0xFFFF_FFFF,  # 0, 1, 2, -1
    0x7FFF_FFFF, 0x8000_0000, 0x8000_0001,               # largest, smallest signed
    0x0000_001F, 0x0000_0020, 0x0000_0021, 0x0000_003F,  # shift by 31, 32, 33, 63
    0x5555_5555, 0xAAAA_AAAA,
]


# ------------------------------------------------------------- the model

def to_signed(x):
    """32-bit pattern -> Python int in -2**31 .. 2**31-1."""
    return x - (1 << 32) if x & 0x8000_0000 else x


def alu_model(name, a, b):
    """What RV32I says the result is. a, b, result: 32-bit unsigned ints."""
    sh = b & 0x1F  # only the low 5 bits of b are the shift amount
    if name == "ADD":
        return (a + b) & MASK
    if name == "SUB":
        return (a - b) & MASK
    if name == "SLL":
        return (a << sh) & MASK
    if name == "SRL":
        return a >> sh
    if name == "SRA":
        return (to_signed(a) >> sh) & MASK  # Python >> on a negative int copies the sign
    if name == "SLT":
        return int(to_signed(a) < to_signed(b))
    if name == "SLTU":
        return int(a < b)
    if name == "XOR":
        return a ^ b
    if name == "OR":
        return a | b
    if name == "AND":
        return a & b
    raise ValueError(name)


# --------------------------------------------------------------- helpers

def new_coverage():
    cov = {f"op_{name}": 0 for name in OPCODE}
    cov.update(slt_differs=0, slt_one=0, sltu_one=0, sra_negative=0,
               shift_b_ge_32=0, signed_overflow=0)
    return cov


async def check(dut, name, a, b, cov):
    """Apply one vector, compare with the model, update coverage."""
    dut.a.value = a
    dut.b.value = b
    dut.op.value = OPCODE[name]
    await Timer(1, unit="ns")
    expected = alu_model(name, a, b)
    actual = int(dut.y.value)
    assert actual == expected, (
        f"{name} a=0x{a:08x} b=0x{b:08x}: got 0x{actual:08x}, expected 0x{expected:08x}")

    cov[f"op_{name}"] += 1
    cov["slt_differs"] += alu_model("SLT", a, b) != alu_model("SLTU", a, b)
    cov["slt_one"] += name == "SLT" and expected == 1
    cov["sltu_one"] += name == "SLTU" and expected == 1
    cov["sra_negative"] += name == "SRA" and a >> 31 == 1 and (b & 0x1F) != 0
    cov["shift_b_ge_32"] += name in ("SLL", "SRL", "SRA") and b >= 32
    if name in ("ADD", "SUB"):
        exact = to_signed(a) + to_signed(b) if name == "ADD" else to_signed(a) - to_signed(b)
        cov["signed_overflow"] += exact != to_signed(expected)


def check_coverage(dut, cov, keys):
    dut._log.info("coverage: %s", {k: cov[k] for k in keys})
    for key in keys:
        assert cov[key] > 0, f"coverage hole: {key} never happened"


# ------------------------------------------------------------ cocotb tests

@cocotb.test()
async def corner_values(dut):
    """Every pair of corner values, for every op."""
    cov = new_coverage()
    for name in OPCODE:
        for a in CORNERS:
            for b in CORNERS:
                await check(dut, name, a, b, cov)
    check_coverage(dut, cov, cov.keys())


@cocotb.test()
async def random_vectors(dut):
    """Many random vectors. A quarter of the operands are corner values."""
    n = int(os.environ.get("N_RANDOM", "20000"))
    cov = new_coverage()

    def operand():
        return random.choice(CORNERS) if random.random() < 0.25 else random.getrandbits(32)

    names = list(OPCODE)
    for _ in range(n):
        await check(dut, random.choice(names), operand(), operand(), cov)
    dut._log.info("%d random vectors OK", n)
    check_coverage(dut, cov, cov.keys())


@cocotb.test()
async def unused_codes(dut):
    """The 6 codes a decoder never produces must give 0, not garbage."""
    assert len(UNUSED_CODES) == 6
    for code in UNUSED_CODES:
        for a in CORNERS:
            dut.a.value = a
            dut.b.value = MASK
            dut.op.value = code
            await Timer(1, unit="ns")
            assert int(dut.y.value) == 0, f"unused op {code:04b} gave 0x{int(dut.y.value):08x}"


# ---------------------------------------------------------- pytest runner

HERE = Path(__file__).resolve().parent
RTL = HERE.parent / "rtl"


def test_alu():
    build_dir = HERE / "sim_build" / "cocotb_alu"
    runner = get_runner("ghdl")
    runner.build(
        sources=[RTL / "alu_pkg.vhd", RTL / "alu.vhd"],
        hdl_toplevel="alu",
        build_args=["--std=08"],
        build_dir=build_dir,
        always=True,
    )
    results = runner.test(
        test_module="test_alu",
        hdl_toplevel="alu",
        extra_env={"PYTHONPATH": str(HERE)},
        test_args=["--std=08"],
        build_dir=build_dir,
        results_xml=str(build_dir / "results.xml"),
        waves=os.environ.get("WAVES") == "1",
    )
    total, failed = get_results(results)
    assert total > 0 and failed == 0, f"{failed} of {total} cocotb tests failed"
