# 08_axi4lite: AXI4-Lite register file

An AXI4-Lite slave with a few 32-bit read/write registers (shown to user
logic on `regs_out`), one read-only ID register, and SLVERR for everything
else. Details: [spec.md](spec.md).

## Files

| File | What |
|------|------|
| `rtl/axil_regs.vhd` | the design |
| `tb/tb_axil_regs.vhd` | plain VHDL testbench: AXI master BFM (one process per channel, `handshake` procedure), monitor + register model |
| `tb/test_axil_regs.py` | cocotb testbench: `AxiLiteMaster` BFM (own code, no cocotbext-axi), monitor + Python model, random and directed tests |
| `formal/axil_regs_props.psl` | formal properties (PSL vunit bound to the RTL) |
| `formal/axil_regs.sby` | SymbiYosys job: `prove` (k-induction) and `cover` tasks |

## How to run

```sh
source env.sh          # in the repo root, with OSS_CAD_SUITE set
make -C 08_axi4lite sim      # VHDL testbench (3 runs) + cocotb (2 register maps)
make -C 08_axi4lite formal   # proof + covers, about 1 s
make -C 08_axi4lite clean
```

## Design notes (why I built it this way)

- **Active-low reset `s_axi_aresetn`**, unlike the other drills: AXI defines
  ARESETn active low and every AXI tool expects it. Still synchronous.
- **No combinational path from valid to ready.** All three ready outputs are
  built only from the slave's own registers. Safe with any master, simple
  timing, at the cost of one extra cycle per transfer.
- **AW and W are parked independently**, so they may arrive in any order.
  The write happens one edge after both are parked; that same edge raises
  `bvalid`. One write and one read in flight at a time: fine for
  configuration registers, not for streaming data.
- **SLVERR** (not DECERR) for writes to the ID register and for any access
  to an unmapped slot: the request did reach this slave.

## What is verified

- **Formal proof (unbounded):** AXI slave rules (B/R held until ready,
  stable payload, no B before AW *and* W, no R before AR, one outstanding per
  channel, quiet after reset) and function (a read of an arbitrary slot
  returns all earlier writes with WSTRB applied, the ID value, or 0+SLVERR;
  correct bresp; `regs_out` matches). `smtbmc bitwuzla`, depth 8: basecase
  and induction PASS in about 1 s. Also passes with yices, boolector, z3 and
  `abc pdr`.
- **Formal covers:** 10 covers reached in ≤ 4 steps (partial-strobe write,
  read of written data, AW first / W first / together, B and R stall,
  SLVERR write and read, ID read). GHDL adds 3 more covers of its own for
  the `|=>` asserts.
- **Simulation (both testbenches):** 1000 random writes + 1000 random reads
  after a reset that hits the bus while a write is parked and a read response
  waits; random gaps, AW/W order, WSTRB, addresses (incl. ID, unmapped, byte
  offsets), bready/rready backpressure. Every response and `regs_out`
  checked every cycle. Coverage asserts fail the test if any of these never
  happened: AW first, W first, together, partial and empty strobes, B and R
  stall, AR waiting, SLVERR write/read, ID read, reset on a busy bus.
  cocotb also has directed tests (all 16 strobe patterns, AW alone and W
  alone get no response, long backpressure, reset clears).
- **The checks can fail:** five planted bugs, each caught by the formal
  proof, the VHDL testbench and the cocotb testbench:

  | Bug (in a scratch copy) | formal | VHDL tb | cocotb |
  |---|---|---|---|
  | `bvalid` dropped without `bready` | `assert_b_hold` | "bvalid dropped before bready" | same |
  | `arready` always 1 (new AR overwrites waiting R) | `assert_one_ar` | read mismatch | "rdata changed while waiting" |
  | AR taken without checking `arready` | `assert_r_needs_ar` | "R response without AR" | same |
  | write done with only AW parked | `assert_regs_out` | regs_out mismatch | "B without W" / regs_out |
  | WSTRB ignored | `assert_regs_out` | regs_out mismatch | same |

- **Synthesis:** `yosys -m ghdl ... synth -top axil_regs` with the defaults:
  399 cells, 205 flip-flops (128 of them the four registers), no latches.

## What is NOT verified

- No FPGA run, no timing analysis.
- Not tested against a real AXI interconnect or CPU, only our own BFMs.
- Only the parameter sets above (formal: 5/4; simulation: 5/4 and 4/3).
- Liveness ("every request is eventually answered") is not proven
  formally; the testbenches' watchdogs/timeouts cover it in simulation.
