# muldiv: RV32M multiply / divide unit

## Purpose

Execute the eight instructions of the RISC-V **"M" extension** for RV32
(MUL, MULH, MULHSU, MULHU, DIV, DIVU, REM, REMU) exactly as the
specification defines them, including divide by zero and signed overflow
(no traps). This will become the M unit of my own RISC-V core.

The unit is **iterative on purpose**: one shift-and-add multiplier and one
restoring divider, each doing 1 bit per clock. A single-cycle 32x32
multiplier would be one `*` in VHDL; the point of this drill is to build and
verify a small sequential datapath (state machine + shift registers).

## Block diagram

```
            ┌──────────────────────────── muldiv ─────────────────────────────┐
  start ───►│ accept = start and not busy                                     │
  op    ───►│   op(2) = 0 ──► multiplier                                      │
  a, b  ───►│                 load |a|,|b| ─► 32 x shift-and-add ─► negate?   │── product (64)
            │   op(2) = 1 ──► divider                                         │      │
            │                 load |a|,|b| ─► 32 x subtract/restore ─► signs, │── quotient,
            │                                  x/0 and -2^31/-1 rules         │   remainder
            │   op_q (op latched at accept) ──► result mux ◄──────────────────│──────┘
            │   busy = mul.busy or div.busy, done = mul.done or div.done      │
            └─────────────────────────────────────────────────────────────────┘──► result, busy, done

  each unit:  IDLE ──start──► RUN (count 0..31, 1 bit per cycle) ──► FIX (1 cycle, done) ──► IDLE
```

## Interface

No generics: the width is RV32 (`XLEN = 32` in `muldiv_pkg`).

| Port     | Dir | Width | Meaning |
|----------|-----|-------|---------|
| `clk`    | in  | 1     | Clock. Everything happens on the rising edge. |
| `rst`    | in  | 1     | Active high, synchronous. Aborts a running operation (no `done`). |
| `start`  | in  | 1     | Start an operation. Accepted only on an edge where `busy = '0'`. |
| `op`     | in  | 3     | Operation = funct3 of the M instruction (table below). Sampled with `start`. |
| `a`      | in  | 32    | rs1 (multiplicand / dividend). Sampled with `start`. |
| `b`      | in  | 32    | rs2 (multiplier / divisor). Sampled with `start`. |
| `busy`   | out | 1     | `'1'` while an operation is running. |
| `done`   | out | 1     | `'1'` for exactly one cycle when `result` is valid. |
| `result` | out | 32    | rd. Valid while `done = '1'`. |

| `op` (funct3) | Name   | `result` |
|---------------|--------|----------|
| `000` | MUL    | low 32 bits of `a * b` (same for any signedness) |
| `001` | MULH   | high 32 bits of `signed(a) * signed(b)` |
| `010` | MULHSU | high 32 bits of `signed(a) * unsigned(b)` |
| `011` | MULHU  | high 32 bits of `unsigned(a) * unsigned(b)` |
| `100` | DIV    | `signed(a) / signed(b)`, rounded toward zero |
| `101` | DIVU   | `unsigned(a) / unsigned(b)` |
| `110` | REM    | `signed(a) rem signed(b)`, sign of the dividend `a` |
| `111` | REMU   | `unsigned(a) rem unsigned(b)` |

Special cases (RISC-V unprivileged spec, "M" chapter, no exceptions):

| Case | DIV / DIVU quotient | REM / REMU remainder |
|------|---------------------|----------------------|
| `b = 0` | all ones (`0xFFFFFFFF`, = -1 for DIV) | `a` |
| signed overflow `a = -2^31`, `b = -1` (DIV/REM only) | `-2^31` (`0x80000000`) | `0` |

## Handshake and timing

```
 clk     _/‾\_/‾\_/‾\_/‾\_ ... _/‾\_/‾\_/‾\_/‾\_
 start   _/‾‾‾\___________ ... _______/‾‾‾\____   (2nd start is in the done cycle)
 op,a,b  =X op1 X========= ... =======X op2 X==
 busy    _____/‾‾‾‾‾‾‾‾‾‾‾ ... ‾‾‾‾‾‾\_____/‾‾‾
 done    _________________ ... _______/‾‾‾\____
 result  ----------------- ... -------< r1 >---
         cycle t  t+1               t+34
```

- **Fixed latency `LATENCY = 34`**: if `start` is accepted in cycle *t*,
  `done = '1'` in cycle *t* + 34. Same for every op and every operand value,
  special cases included. (1 load edge + 32 step edges + 1 fix-up edge.)
- `busy = '1'` in cycles *t*+1 ... *t*+33, `'0'` in the `done` cycle.
- **Back-to-back:** because `busy` is already low in the `done` cycle, the
  next `start` may be given in that same cycle. Throughput: one operation per
  34 cycles.
- **`start` while `busy = '1'` is ignored**: not queued, not an error, the
  running operation is not disturbed. So `start` can be a 1-cycle pulse, or
  held high like a "valid": then a new operation starts every time the unit is
  idle, with the `op`/`a`/`b` present on that edge.

## Guarantees

1. `result` equals the RV32M result (table above) for every op and every
   pair of 32-bit operands, including both special cases.
2. Exactly one `done` pulse per accepted `start` (unless `rst` aborts it),
   exactly 34 cycles after it.
3. `busy` is high exactly while an operation is running; `done` and `busy`
   are never high together.
4. Starts while busy have no effect at all.
5. After `rst`: idle, `busy = '0'`, `done = '0'`.

## Constraints on the user

- Read `result` in the `done` cycle. (It happens to stay unchanged until the
  next accepted `start`, but that is not promised.)
- Hold `op`, `a`, `b` stable only on the `start` edge; they are copied in.

## Design decisions

- **Op code = funct3.** The CPU decoder can pass instruction bits [14:12]
  through unchanged; bit 2 alone selects multiplier (0) or divider (1).
- **Magnitudes, then fix the sign** (both units). The loops only do unsigned
  arithmetic, which is easy to read. The signs are handled once at the start
  (take absolute values, remember the signs) and once at the end (negate if
  needed). The magnitudes are kept **unsigned**: `|-2^31| = 2^31` does not fit
  a signed 32-bit number but fits an unsigned one, so the most negative value
  needs no special handling inside the loops.
- **Multiplier register trick:** one 64-bit register holds the partial sum
  (upper half) and the not-yet-used bits of `|b|` (lower half). Each step adds
  `|a|` to the upper half if bit 0 is set, then shifts everything right.
  MULHSU just means "a signed, b unsigned" at the input. MUL uses the low half
  of the product, which does not depend on signedness.
- **Restoring divider:** each step brings down the next dividend bit,
  subtracts `|b|`, and if the result is negative *restores* (keeps the old
  value) and writes quotient bit 0, else keeps the difference and writes 1.
  The quotient bits enter at the bottom of the same register the dividend
  bits leave from the top.
- **Special cases are decided at load time and applied in the fix-up step.**
  - Divide by zero: the loop naturally produces quotient = all ones and
    remainder = `|a|`. But for signed DIV with negative `a` the sign fix-up
    would then turn the quotient into +1 and use `|a|` instead of `a`. So the
    fix-up step overrides with all ones and the original `a` (stored at load).
  - Overflow `-2^31 / -1`: the normal path gives quotient `2^31`, negated in
    32 bits = `0x80000000`, remainder 0: already the right answer. We still
    spell out the rule as its own branch, so the code says what the spec says
    instead of relying on wrap-around. Verification confirms the branch is
    redundant (removing it passes all tests); it costs about 220 generic cells
    (comparator + muxes). For a smaller design it could go.
- **Fixed latency, no early finish.** The special cases could finish in 1-2
  cycles, but a CPU around a fixed-latency unit is simpler (and the timing
  does not leak anything about the operands). Possible later improvement:
  skip leading zero bits, or a radix-4 multiplier.
- **Only one unit busy at a time.** Simpler than running a multiply and a
  divide in parallel, and the CPU stalls on either anyway.
- **Synchronous active-high `rst`**, like the other drills. It resets only
  the control state (state machine, `done`); data registers do not need it.

## Verification plan

| What | How |
|------|-----|
| Results of all 8 ops | Expected value computed independently: VHDL tb with numeric_std on 64-bit numbers, cocotb with a Python model (`rv32m`) |
| The reference models themselves | Hand-computed known answers in both; Python also checks `a = q*b + r`, `|r| < |b|`, sign of `r` on 10,000 random pairs |
| Corner values | Every op x every pair of 16 corner values (0, 1, -1, 2, -2, 3, -3, 0x7fffffff, 0x80000000, 0x80000001, 0x7ffffffe, 0xffff, 0xffff0000, 0x10000, 0x12345678, 0xdeadbeef): 2048 ops, always includes `x/0` and `-2^31/-1` |
| Random operands | 2000 per op (mixed: small values, corner values, numbers of random bit-length and sign, full random) |
| Latency | `done` must come exactly 34 cycles after start, never earlier, only for 1 cycle |
| busy | Checked high in every cycle of an operation, low when idle and in the `done` cycle |
| Starts while busy ignored | Random junk starts (random op/a/b) during 10 % of busy cycles; one phase holds `start` high all the time |
| Back-to-back | Next start given in the `done` cycle about 2/3 of the time |
| Reset while busy | Reset at a random cycle of each op: no `done`, `busy` low, next op works |
| Coverage asserts | Every op; every sign combination (a<0, b<0) per op; `b = 0` for DIV/DIVU/REM/REMU; `-2^31/-1` for DIV and REM; starts while busy; back-to-back; resets |
| Two testbench styles | `tb/tb_muldiv.vhd` (plain VHDL, 2 seeds) and `tb/test_muldiv.py` (cocotb, new seed every run) |
| Testbenches catch bugs | Planted bugs in scratch copies (see README) |
