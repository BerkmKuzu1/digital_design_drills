# 05 ALU + register file

The RV32I integer ALU and the 32 x 32-bit register file, as separate,
tested blocks for my RISC-V core. Full details: [spec.md](spec.md).

- `rtl/alu_pkg.vhd`: ALU op codes. Code = `instr(30) & funct3`, so the
  decoder copies bits instead of using a lookup table.
- `rtl/alu.vhd`: combinational, the ten RV32I ops. Shifts use `b(4:0)` only.
- `rtl/regfile.vhd`: 2 combinational read ports, 1 write port on the rising
  edge, x0 reads 0 and ignores writes, no reset.

## How to run

```sh
source env.sh            # in the repo root, see the root README
make -C 05_alu_regfile sim      # VHDL testbenches, then cocotb
make -C 05_alu_regfile formal   # SymbiYosys: x0 always reads 0
make -C 05_alu_regfile/tb vhdl SEED=7   # VHDL tests with other random vectors
```

## Why I built it this way

- **Op code from instruction bits.** RV32I already picks the operation with
  `funct3` and uses bit 30 only for SUB and SRA. The one trap: I-type
  instructions use bit 30 as an immediate bit, so the decoder must force it
  to 0 except for SRLI/SRAI (otherwise `addi x1, x1, -1024` becomes a SUB).
- **One `numeric_std` line per op.** Easy to check against the spec. Sharing
  one adder and one shifter would save LUTs; later, with these tests as the
  safety net.
- **Read during write returns the OLD value.** This is the only correct choice
  for a single-cycle core (a bypass would make a combinational loop through
  the ALU), and it is what FPGA LUT RAM does anyway. When the core gets a
  pipeline, the WB-to-ID forwarding goes into the core.
- **No reset on the registers.** RISC-V does not require it, LUT RAM cannot be
  reset, and a never-written register reads `'U'` in simulation, so
  read-before-write bugs show up.
- **x0 by a read mux, not by "never write it".** Without a reset `regs(0)`
  would start undefined. The formal proof covers this from any start state.

## What is verified

- ALU: every op, all 13 x 13 corner pairs (0, 1, -1, 0x7fffffff, 0x80000000,
  shift amounts 0/1/31/32/33/63, ...) and 20000 random vectors, in both
  testbenches, against a reference model (VHDL `numeric_std` written
  differently from the RTL; Python integers). The op codes are checked
  against an RV32I funct3/funct7 table. Coverage asserts: every op, SLT vs
  SLTU disagreeing, SRA of negatives, shifts with b >= 32, signed overflow.
- Regfile: model of all 32 registers, both ports checked twice per cycle
  (right after the inputs change and 1 ns before the clock edge), x0 writes,
  every register written and read on both ports, read-during-write directed
  and random, `wr_en = 0`. Coverage asserts for all of it.
- Formal: x0 reads 0 on both ports, proved by k-induction.
- Planted bugs, each in a scratch copy of the RTL; every one fails both
  testbenches:

| Planted bug | VHDL tb | cocotb | formal |
|-------------|---------|--------|--------|
| SRA implemented as SRL | caught | caught | |
| SLT compares unsigned | caught | caught | |
| Shift amount uses 6 bits of b | caught | caught | |
| SUB computes b - a | caught | caught | |
| x0 writable (no read mux, no write guard) | caught | caught | caught |
| x0 only "never written" (no read mux) | caught | caught | caught |
| Write-to-read bypass on rs1 | caught | caught | (not its job) |
| rs2 port reads with rs1_addr | caught | caught | |
| `wr_en` ignored | caught | caught | |

- Synthesis (Yosys + ghdl plugin): no latches. Generic `synth`: ALU 1251
  gates; regfile 1024 flip-flops + muxes. `synth_xilinx`: regfile = 12
  `RAM32M` + 65 LUTs (LUT RAM inferred), ALU = 481 LUTs + 19 `CARRY4`.
  `synth_ecp5`: regfile = 32 `TRELLIS_DPR16X4`. `synth_ice40`: flip-flops
  (iCE40 has no combinational-read RAM). Table in the spec.

## What is NOT verified

- No FPGA run yet, and no timing analysis.
- The decoder is not part of this drill; only the encoding rule it needs is
  tested.
- The ALU is checked by simulation (corners + random), not proved formally.
- The formal check covers x0 only, not "a written value reads back".
