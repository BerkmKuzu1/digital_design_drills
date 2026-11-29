# 07_arbiter

Two arbiters in VHDL-2008: who gets the shared resource this cycle?

- `rtl/arb_fixed.vhd`: fixed priority, lowest index wins (combinational).
- `rtl/arb_rr.vhd`: round robin with a registered "last winner" pointer and an
  optional `hold` input for multi-cycle transfers. Built from two `arb_fixed`.

Full description, guarantees and the formal property list: [spec.md](spec.md).

## How to run

```sh
source env.sh          # in the repo root (needs OSS_CAD_SUITE)
cd 07_arbiter
make sim               # VHDL testbenches + cocotb, G_N = 1, 2, 4, 5, 8
make formal            # SymbiYosys proof for G_N = 2, 3, 4, 5, 8 + cover
make -C tb vhdl        # only the VHDL testbenches
make -C tb cocotb      # only cocotb (WAVES=1 saves waveforms)
```

## Design notes (why I built it this way)

- **Fixed priority as a loop with `exit`**, because it reads like the rule.
  The shorter `req and (not req + 1)` trick is explained in the spec and
  used as the *reference* in the VHDL testbench, so the RTL and the check
  use two different methods.
- **Round robin = mask + two fixed-priority arbiters.** Requesters above the
  last winner go first; if there are none, wrap around. No rotators, works for
  any `G_N` (5 is tested and proven too).
- **The pointer moves only on a grant**, and resets to `G_N-1` so requester 0
  is first after reset.
- **`gnt` is combinational**, so a request can be granted in the same cycle.
- **`hold`** is three lines: if the previous winner (`last`, valid when
  `had_gnt = '1'`) still requests, it keeps the grant. If it drops `req`, the
  arbiter goes on in the same cycle, so the bus is never idle by mistake.

## What is verified

| Check | Result |
|-------|--------|
| VHDL tb `tb_arb_fixed` | all `2^G_N` inputs, `G_N` = 1, 2, 4, 5, 8: PASS |
| VHDL tb `tb_arb_rr` | ~4000 cycles each (directed + 4 random phases), `G_N` = 1, 2, 4, 5, 8: PASS, worst wait = `G_N-1` grants reached |
| cocotb | 10 pytest runs (25 cocotb tests): pass; repeated 6 times with new random seeds: all pass |
| Formal | `mode prove` (k-induction, bitwuzla): P1-P6 + helper H proven for `G_N` = 2, 3, 4, 5, 8; cover task reaches the worst-case wait for every requester (`G_N` = 4); whole run ≈ 2 s |
| Synthesis | `yosys -m ghdl ... synth -flatten`: no latches, `check -assert` clean |

Yosys generic gate counts (after `synth -flatten`, flip-flops listed separately):

| `G_N` | `arb_fixed` gates | `arb_rr` gates | `arb_rr` flip-flops |
|-------|-------------------|----------------|---------------------|
| 1 | 0 | 0 | 0 (everything optimizes to `gnt = req`) |
| 2 | 1 | 8 | 2 |
| 4 | 5 | 45 | 3 (2-bit `last` + `had_gnt`) |
| 5 | 7 | 73 | 4 |
| 8 | 13 | 147 | 4 |

### Do the tests find bugs?

Five bugs planted with `sed` in scratch copies (real files unchanged), run at
`G_N` = 2, 4, 5:

| Bug | VHDL tb | cocotb | formal |
|-----|---------|--------|--------|
| B1 pointer never updated (`last <= i` removed) | FAIL (rotation) | FAIL (3 of 4 tests) | FAIL P4 |
| B2 priority starts AT the last winner (`i >= last`) | FAIL | FAIL (3 of 4) | FAIL H; without H: P5 at step 4 |
| B3 two grants at once (`exit` removed in `arb_fixed`) | FAIL (both tbs) | FAIL (`arb_fixed` test + 3 of 4) | FAIL P1 |
| B4 `hold` ignores whether the holder still requests | FAIL | FAIL (2 of 4) | FAIL P2 |
| B5 `arb_fixed` lets the highest index win | FAIL (both tbs) | FAIL (`arb_fixed` test + 3 of 4) | FAIL H; without H: P5 at step 4 |

("3 of 4": the `arb_rr` tests that fail; `single_requester` cannot see these
bugs because with one requester there is nothing to arbitrate.)

Also tried: removing the helper property H from the correct design makes the
proof `UNKNOWN` (induction fails at depth 12 and 30). See the spec for why.

## What is NOT verified

- No FPGA run and no timing analysis yet (the `gnt` path is combinational:
  `req` → two priority chains → mux).
- The formal proof is per value of `G_N`; `G_N = 1` is only simulated (it is
  just `gnt = req`).
- Fairness in **cycles** is only guaranteed while `hold = '0'`; with `hold`
  the guarantee is in grants (see spec). Nothing limits how long a master holds.
