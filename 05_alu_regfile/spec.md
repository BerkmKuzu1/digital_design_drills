# alu + regfile: RV32I integer ALU and register file

## Purpose

The two datapath blocks every RV32I core needs, built and tested on their
own before they go into the core:

- `alu`: combinational 32-bit ALU with the ten RV32I integer operations
  (ADD, SUB, SLL, SLT, SLTU, XOR, SRL, SRA, OR, AND).
- `regfile`: 32 x 32-bit register file, two combinational read ports, one
  clocked write port, `x0` hard-wired to zero.
- `alu_pkg`: the ALU operation codes, chosen so the decoder can copy them
  straight out of the instruction.

Reference: *The RISC-V Instruction Set Manual, Volume I: Unprivileged ISA*,
chapter "RV32I Base Integer Instruction Set" (integer computational
instructions, and the description of `x0`).

## Block diagram

```
                        regfile                                  alu
              ┌───────────────────────────┐
 rs1_addr ───►│ x0 ? 0 : regs(rs1_addr)   │──► rs1_data ──► a ┌────────────┐
 rs2_addr ───►│ x0 ? 0 : regs(rs2_addr)   │──► rs2_data ──► b │ y = a op b │──► y
              │                           │   (or imm)     op │            │
 wr_en    ───►│ regs(wr_addr) <= wr_data  │                ──►└────────────┘
 wr_addr  ───►│ on rising_edge(clk),      │
 wr_data  ───►│ unless wr_addr = 0        │     (no clock in the ALU)
 clk      ───►└───────────────────────────┘
```

## Interface

### `alu_pkg`

| Name | Value | funct3 | instr(30) | Result |
|------|-------|--------|-----------|--------|
| `ALU_ADD`  | `0000` | 000 | 0 | a + b, wraps around (no overflow flag, RISC-V has none) |
| `ALU_SUB`  | `1000` | 000 | 1 | a - b, wraps around |
| `ALU_SLL`  | `0001` | 001 | 0 | a << b(4:0) |
| `ALU_SLT`  | `0010` | 010 | 0 | 1 if signed(a) < signed(b), else 0 |
| `ALU_SLTU` | `0011` | 011 | 0 | 1 if unsigned(a) < unsigned(b), else 0 |
| `ALU_XOR`  | `0100` | 100 | 0 | a xor b |
| `ALU_SRL`  | `0101` | 101 | 0 | a >> b(4:0), zeros shifted in |
| `ALU_SRA`  | `1101` | 101 | 1 | a >> b(4:0), sign bit shifted in |
| `ALU_OR`   | `0110` | 110 | 0 | a or b |
| `ALU_AND`  | `0111` | 111 | 0 | a and b |
| (unused)   | `1001 1010 1011 1100 1110 1111` | | | 0 |

`alu_op_t` is `std_logic_vector(3 downto 0)`. `alu_op_name(op)` returns the
name as a string (for testbench messages).

### `alu`

| Port | Dir | Width | Meaning |
|------|-----|-------|---------|
| `a`  | in  | 32 | First operand (rs1, or pc for AUIPC / jump targets). |
| `b`  | in  | 32 | Second operand (rs2 or the immediate). For shifts only `b(4:0)` is used. |
| `op` | in  | 4  | One of the `ALU_*` codes. |
| `y`  | out | 32 | Result. Compares give `x"00000000"` or `x"00000001"`. |

No generics: RV32I is 32 bit. (An `G_XLEN` generic would only matter for RV64,
which also changes the shift amount to 6 bits, so it is not a drop-in change.)

### `regfile`

| Port | Dir | Width | Meaning |
|------|-----|-------|---------|
| `clk`      | in  | 1  | Write clock. |
| `rs1_addr` | in  | 5  | Read port 1 address. |
| `rs1_data` | out | 32 | Read port 1 data, combinational (follows `rs1_addr` with no clock). |
| `rs2_addr` | in  | 5  | Read port 2 address. |
| `rs2_data` | out | 32 | Read port 2 data, combinational. |
| `wr_en`    | in  | 1  | Write `wr_data` into `wr_addr` on the rising edge. |
| `wr_addr`  | in  | 5  | Write address (`rd`). Address 0 is ignored. |
| `wr_data`  | in  | 32 | Write data. |

No reset port, see design decisions.

## Guarantees

ALU:
1. Every operation gives exactly the RV32I result for every input. ADD/SUB
   wrap modulo 2^32.
2. Shifts use only `b(4:0)`: a shift by 32 is a shift by 0, a shift by 33 is
   a shift by 1. (A shift by 32 does NOT give 0.)
3. SLT compares signed, SLTU unsigned: `SLT(-1, 1) = 1`, `SLTU(-1, 1) = 0`.
4. Unused op codes give 0. `y` is never undefined for defined inputs.
5. Purely combinational, no latches.

Register file:
1. Reading address 0 gives 0 on both ports, always, whatever was written.
2. A write to address 0 does nothing.
3. With `wr_en = '1'` and `wr_addr /= 0`, `regs(wr_addr)` takes `wr_data`
   at the rising edge. With `wr_en = '0'` nothing changes.
4. **Read during write:** in the cycle a register is being written, a read
   of that register shows the **old** value; the new value appears right
   after the rising edge. No write-to-read bypass.
5. A register that was never written reads as `'U'` in simulation (in
   hardware: whatever the FPGA initialised it to).

## Constraints on the user

- Software must write a register before reading it (true for any RISC-V
  program: the startup code sets `sp`, `gp`, ...). The hardware does not
  clear the registers.
- The decoder must build `op` as described below. In particular it must
  force the top bit to `'0'` for I-type instructions except SRLI/SRAI.
- A pipelined core must forward a value that is being written back to an
  instruction reading it in the same cycle (guarantee 4).

## Design decisions

### ALU op code = instr(30) & funct3

RV32I chooses the operation with `funct3`, and uses instruction bit 30
(`funct7(5)`) only to pick SUB over ADD and SRA over SRL. Using those four
bits as the op code means the decoder does no translation:

| Instruction | opcode | `op` built by the decoder |
|-------------|--------|---------------------------|
| ADD SUB SLL SLT SLTU XOR SRL SRA OR AND | `0110011` (OP) | `instr(30) & funct3` |
| SRLI SRAI | `0010011` (OP-IMM), funct3 = `101` | `instr(30) & funct3` |
| ADDI SLTI SLTIU XORI ORI ANDI SLLI | `0010011` (OP-IMM), other funct3 | `'0' & funct3` |
| LB/LH/LW/LBU/LHU, SB/SH/SW | LOAD / STORE | `ALU_ADD` (rs1 + imm = address) |
| AUIPC | `0010111` | `ALU_ADD` (a = pc) |
| JAL, JALR | | `ALU_ADD` if the ALU computes the target (JALR then clears bit 0) |
| LUI | `0110111` | `ALU_ADD` with a = 0 (or bypass the ALU) |

Why bit 30 must be forced to `'0'` for most I-type instructions: there bit 30
is bit 10 of the immediate. `addi x1, x1, -1024` has bit 30 set; copying it
would turn the ADDI into a SUB. There is no SUBI, so the only I-type ops that
look at bit 30 are SRLI/SRAI. In VHDL:

```vhdl
if opcode = OPCODE_OP or (opcode = OPCODE_OP_IMM and funct3 = "101") then
    alu_op <= instr(30) & funct3;
elsif opcode = OPCODE_OP_IMM then
    alu_op <= '0' & funct3;
else
    alu_op <= ALU_ADD;  -- loads, stores, AUIPC, jumps
end if;
```

(SLLI/SRLI/SRAI with other funct7 bits set are illegal instructions; spotting
those is the decoder's job, not the ALU's.)

A plain `std_logic_vector` subtype instead of an enumeration type: the decoder
can concatenate bits into it. The cost is less readable waveforms, which
`alu_op_name()` helps with in testbench messages.

### No branch outputs

Branches can use the ALU as it is: BEQ/BNE = SUB and test `y = 0`, BLT/BGE =
SLT and test `y(0)`, BLTU/BGEU = SLTU and test `y(0)`. Branch funct3 bit 0
inverts the condition (BNE, BGE, BGEU). A separate comparator (so the ALU can
add pc + imm at the same time) is a core-level decision; adding it later does
not change this ALU.

### Simple, separate operations

Each op is one line of `numeric_std`. Yosys builds separate adder, subtractor
and three shifters. A smaller ALU would share one adder for ADD/SUB/SLT/SLTU
and one shifter for all three shifts (bit-reverse for SLL); that is an
optimisation to try later, once the core works, with these tests as a safety
net.

### Register file read during write: old value, no bypass

The question: in the cycle where register `k` is being written, what does a
read of `k` return? Our choice: the **old** value. The write happens at the
rising edge, like every other register.

- **Single-cycle core (the first step of the student's core):** the
  instruction that writes `k` is the same one that reads it, e.g.
  `addi x1, x1, 1`. It must read the old `x1`. A bypass (return `wr_data` when
  `wr_addr = rs1_addr`) would close a combinational loop
  `rs1_data -> ALU -> wr_data -> rs1_data`. So "old value" is the only
  correct behaviour here.
- **5-stage pipeline (later):** the instruction in WB writes `k` while a
  younger instruction in ID reads `k` in the same cycle. With this regfile the
  ID stage gets the old value: a data hazard. The core must forward it: a
  WB-to-ID mux in the core (compare `rs1_addr`/`rs2_addr` with the WB stage's
  `rd`), next to the usual EX/MEM forwarding. The textbook alternative,
  writing on the falling edge, uses both clock edges and halves the timing
  budget; we avoid it.
- **FPGA:** LUT RAM writes on the clock edge and reads combinationally, so it
  shows the old value too. Our behaviour is what the hardware does natively;
  a bypass would add a 5-bit compare and a 32-bit mux per read port.

The testbenches check exactly this: in every cycle they check the read ports
right after the inputs change and again 1 ns before the rising edge (both
must show the old value), and in the next cycle that the new value arrived.

### x0

The read ports return 0 for address 0 without looking at the array, and the
write port skips address 0. The read-side mux is what makes x0 correct; the
write guard only keeps junk out of `regs(0)`. Relying on "never write
`regs(0)`" alone would be wrong: with no reset, `regs(0)` starts undefined
(`'U'` in simulation, random on an ASIC). The formal check proves x0 reads 0
from any start state.

### No reset

RISC-V does not define the integer registers after reset (only `x0`, which is
wired to 0, and the pc). Startup code initialises the registers it uses.
Leaving the reset out:

- lets the array map to LUT RAM, which cannot be reset (a reset would force
  1024 flip-flops plus a big read mux);
- makes "read before write" bugs visible: a never-written register reads `'U'`
  in simulation instead of a plausible 0.

The brief's rule "synchronous reset `rst`" does not apply here for these
reasons; the ALU has no state at all.

### What Yosys builds (Yosys 0.69 + ghdl plugin)

| Target | regfile | alu |
|--------|---------|-----|
| `synth` (generic gates) | 1024 `$_DFFE_PP_` + 1280 `$_MUX_` + ~2250 gates (memory mapped to flip-flops, no RAM cells in the generic library) | 1251 gates, no flip-flops, no latches |
| `synth_xilinx` | **12 `RAM32M`** (distributed RAM) + 65 `LUT6` | 481 LUTs + 19 `CARRY4` |
| `synth_ecp5` | **32 `TRELLIS_DPR16X4`** (distributed RAM) + 266 `LUT4` + 198 muxes | not run |
| `synth_ice40` | 992 `SB_DFFE` (31 x 32, x0 removed) + 1833 `SB_LUT4` | not run |

Before mapping, Yosys reports one `$mem_v2` (32 x 32, 1 write, 2 read ports):
the RAM was inferred. Xilinx and ECP5 have LUT RAM with combinational read, so
the regfile costs a few dozen cells. iCE40 block RAM only reads on a clock
edge, so there the regfile becomes flip-flops; a core for iCE40 would want a
registered-read regfile (and a pipeline stage to match).

## Verification plan

| What | How |
|------|-----|
| ALU semantics | Reference model: in VHDL written differently from the RTL (bit-by-bit shift loops, SUB as `a + not b + 1`, SLT from sign bits); in Python with plain integers |
| ALU corner values | All 13 x 13 pairs of {0, 1, 2, -1, 0x7fffffff, 0x80000000, 0x80000001, 31, 32, 33, 63, 0x55555555, 0xaaaaaaaa}, for every op (shift amounts 0, 1, 2, 10, 21, 31 and b >= 32) |
| ALU random | 20000 random vectors, random op, a quarter of the operands from the corner list |
| Op encoding | Both testbenches check the code of every op equals `instr(30) & funct3` from an RV32I table |
| Unused codes | All 6 give 0 |
| ALU coverage | every op; SLT and SLTU disagree (mixed signs); SLT = 1; SLTU = 1; SRA of a negative number; shift with b >= 32; signed ADD/SUB overflow |
| Regfile model | Testbench copy of all 32 registers, both ports checked twice per cycle |
| Uninitialised | Before any write: x0 = 0, the rest `'U'` |
| x0 | Writes of all-ones and random data to x0, reads during and after |
| All registers | Write each of x1..x31 with a different value, read all 32 back on both ports |
| Read during write | Directed (x1, x5, x31, back-to-back writes to x9) and in random traffic (a read address equals the write address 25 % of the time) |
| Write enable | `wr_en = 0` with valid address and data must not write |
| Regfile coverage | every register written (x0 attempted) and read on both ports; read-during-write on both ports; `wr_en = 0` cycles |
| Formal (regfile) | SymbiYosys k-induction: x0 reads 0 on both ports from any start state with any inputs; cover: write junk to x0, then read it |
| Tests test the tests | Planted bugs in a scratch copy, see README |
| Two testbench styles | `tb/tb_alu.vhd`, `tb/tb_regfile.vhd` (plain VHDL) and `tb/test_alu.py`, `tb/test_regfile.py` (cocotb) |
