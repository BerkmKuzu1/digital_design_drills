# 06_mul_div: RV32M multiply / divide unit

The "M" extension unit for my RISC-V core: MUL, MULH, MULHSU, MULHU, DIV,
DIVU, REM, REMU, with the RISC-V rules for divide by zero and `-2^31 / -1`
(no traps). Sequential on purpose: a shift-and-add multiplier and a
restoring divider, 1 bit per clock, fixed latency of 34 cycles.

Full description: [spec.md](spec.md).

| File | What |
|------|------|
| `rtl/muldiv_pkg.vhd` | op codes (= funct3), `LATENCY`, `magnitude()` helper |
| `rtl/multiplier.vhd` | 32x32 -> 64 shift-and-add, signed/unsigned via magnitudes |
| `rtl/divider.vhd`    | 32 / 32 restoring division, signed via magnitudes, special cases |
| `rtl/muldiv.vhd`     | top: start/busy/done handshake, picks the unit and the result |
| `tb/tb_muldiv.vhd`   | plain VHDL self-checking testbench |
| `tb/test_muldiv.py`  | cocotb testbench with a Python RV32M model |

## How to run

```sh
source env.sh        # in the repo root
make -C 06_mul_div   # VHDL testbench (2 seeds) + cocotb tests, about 20 s
make -C 06_mul_div/tb vhdl     # only the VHDL testbench
make -C 06_mul_div/tb cocotb   # only cocotb (N_RANDOM=500 for a faster run)
```

## Design notes (why I built it this way)

- **Op code = funct3**, so the CPU decoder passes instruction bits [14:12]
  straight in. Bit 2 picks multiplier or divider.
- **Magnitudes, then fix the sign.** Both loops only do unsigned math; signs
  are handled once before (absolute values) and once after (negate). The
  magnitude of `-2^31` is `2^31`, which fits only as an *unsigned* 32-bit
  number, so magnitudes are unsigned.
- **One 64-bit register in the multiplier** holds both the growing partial
  sum (top half) and the bits of `b` still to use (bottom half). Shift right
  each step; after 32 steps it is the product.
- **Divide by zero needs explicit handling**: the loop gives all ones and
  `|a|`, but the sign fix-up would spoil that for a negative `a`.
  **`-2^31 / -1` comes out right by itself** (`2^31` negated wraps to
  `0x80000000`); I still wrote it as its own branch so the RTL reads like the
  spec. A planted-bug run confirms it is redundant, and it costs ~220 generic
  cells; it could be removed for area.
- **Fixed latency (34 cycles)** for everything, also the special cases: the
  CPU around it stays simple. `busy` is low in the `done` cycle, so a new
  operation can start right then. Starts while busy are ignored.

## What is verified

Both testbenches check the same things against an independent reference
(VHDL: numeric_std on 64-bit numbers; cocotb: Python model `rv32m`):

- all 8 ops on every pair of 16 corner values (2048 ops), plus 2000 random
  operand pairs per op (small, corner, random-length and full-random values);
- `done` exactly 34 cycles after start and for one cycle, `busy` in every
  cycle, junk starts while busy ignored, `start` held high, back-to-back
  operations, reset in the middle of an operation;
- coverage asserts: every op, every sign combination per op, `b = 0` for all
  four divide ops, `-2^31 / -1` for DIV and REM, ignored starts, back-to-back.

Results: VHDL tb PASS with seeds 1 and 12345 (18106 operations each);
cocotb 4/4 tests PASS, repeated 3 times with new random seeds; the Python
model itself is checked with hand-computed answers and `a = q*b + r`.

### Planted bugs (scratch copies, both testbenches)

| Bug | VHDL tb | cocotb |
|-----|---------|--------|
| REM sign taken from the divisor | caught | caught (3/4 tests fail) |
| MULHSU treated as MULHU | caught | caught (4/4) |
| divide by zero gives quotient 0 | caught | caught (3/4) |
| multiplier does 31 iterations (off by one) | caught (done early) | caught (4/4) |
| `-2^31 / -1` saturates to `0x7fffffff` | caught | caught (directed test) |
| divider `busy` drops one cycle early | caught | caught (4/4) |
| explicit overflow branch removed | passes | passes: equivalent, see above |

## Synthesis

`yosys -m ghdl -p "ghdl --std=08 rtl/muldiv_pkg.vhd rtl/multiplier.vhd rtl/divider.vhd rtl/muldiv.vhd -e muldiv; synth -top muldiv; stat"`:
no latches, `check -assert` clean. 2623 generic cells: multiplier 949,
divider 1432, top (mostly the 4:1 result mux) 242. 248 flip-flops (matches
the registers in the RTL). For scale, `synth_ice40`: 1062 LUT4, 253 carry,
248 DFF.

## Not verified / not done yet

- No formal proof (could check `a = q*b + r` and the latency with SymbiYosys).
- Not run on an FPGA; no timing numbers.
- Not yet connected to a CPU pipeline.
