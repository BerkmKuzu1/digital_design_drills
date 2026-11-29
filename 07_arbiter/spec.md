# 07_arbiter: fixed-priority and round-robin arbiters

## Purpose

Several requesters want one shared resource (a bus, a memory port, a FIFO
write port). An **arbiter** looks at all requests in a cycle and grants the
resource to at most one of them.

- `arb_fixed`: fixed priority, the lowest index always wins. Combinational.
- `arb_rr`: round robin. It remembers the last winner and gives the highest
  priority to the requester right after it, so everybody gets a turn.

## Block diagram

```
arb_fixed (combinational)

   req ──► [ lowest '1' bit wins ] ──► gnt


arb_rr
                         mask(i) = '1' when i > last
                                   │
   req ──┬──────────────────────► AND ── req_masked ──► arb_fixed ── gnt_masked ──┐
         │                                                                        ▼
         └────────────────────────────────────────────► arb_fixed ── gnt_plain ─► choose ──┬──► gnt
                                                                                  ▲  ▲     │
   hold ──────────────────────────────────────────────────────────────────────────┘  │     │
                          ┌──────────────────────┐                                   │     │
                          │ registers:           │── last, had_gnt ──────────────────┘     │
                          │ last, had_gnt        │◄── winner index, at the rising edge ────┘
                          └──────────────────────┘

choose (also reads req(last)):
         1. hold = '1' and had_gnt = '1' and req(last) = '1'  ->  onehot(last)   (keep)
         2. req_masked /= 0                                     ->  gnt_masked     (next after last)
         3. otherwise                                           ->  gnt_plain      (wrap around)
```

## Interface

### arb_fixed

| Generic | Default | Meaning |
|---------|---------|---------|
| `G_N`   | 4       | Number of requesters, ≥ 1. |

| Port  | Dir | Meaning |
|-------|-----|---------|
| `req` | in  | `req(i) = '1'`: requester `i` wants the resource. |
| `gnt` | out | One-hot grant to the lowest requesting index, all zeros if `req = 0`. Combinational. |

### arb_rr

| Generic | Default | Meaning |
|---------|---------|---------|
| `G_N`   | 4       | Number of requesters, ≥ 1 (any value, not only powers of 2). |

| Port   | Dir | Meaning |
|--------|-----|---------|
| `clk`  | in  | Clock. The pointer moves on the rising edge. |
| `rst`  | in  | Active high, synchronous. After reset requester 0 has the highest priority. |
| `req`  | in  | `req(i) = '1'`: requester `i` wants the resource in this cycle. |
| `hold` | in  | `'1'`: the requester granted in the previous cycle keeps the grant, if it still requests. Tie to `'0'` if unused. |
| `gnt`  | out | One-hot grant or all zeros. **Combinational** from `req`, `hold` and the registers: it answers in the same cycle. |

## Guarantees

For `arb_rr`, in every cycle:

1. **At most one grant:** `gnt` is one-hot or zero.
2. **Only requesters:** `gnt(i) = '1'` implies `req(i) = '1'`.
3. **Work-conserving:** if `req /= 0` then `gnt /= 0`. The resource is never
   left idle while somebody wants it (also not with `hold`).
4. **Exact order:** after a grant to `k`, the next new grant goes to the first
   requesting index in `k+1, k+2, ..., G_N-1, 0, 1, ..., k`. So when everybody
   requests all the time the winners are `0, 1, ..., G_N-1, 0, ...`.
5. **Hold:** if `hold = '1'` and the requester granted in the previous cycle
   still requests, it is granted again and the pointer does not move. If it
   dropped `req`, the arbiter arbitrates normally in the same cycle.
6. **Fairness (precise):** a requester that keeps `req` high is granted after
   at most **G_N-1 new grants to other requesters**. A grant that is kept by
   `hold` for several cycles counts as one grant.
   Why: when `k` wins while `i` waits, `k` sits between the old winner and
   `i` in the rotation, so the pointer gets strictly closer to `i`. `i` is at
   most `G_N` steps away, so after at most `G_N-1` others it is `i`'s turn.
7. **No starvation in cycles:** with `hold = '0'`, a requester that keeps
   `req` high is granted within **G_N cycles** (it waits at most `G_N-1`
   cycles). This follows from 3 + 6: every waiting cycle is a grant to someone
   else.

`arb_fixed` guarantees 1, 2, 3 and "lowest index wins". It is **not** fair:
requester 0 asking every cycle starves everybody else.

## Constraints on the user

- `gnt` is combinational from `req`. If `req` comes from far away or `gnt`
  drives a lot of logic, register one of them outside the arbiter. Do not
  build a combinational loop (e.g. `req` that depends on `gnt` in the same
  cycle without a register in between).
- `hold` gives the holder the resource for as long as it wants: fairness
  in **cycles** is only as good as the longest hold. Bound your transfers.
- During `rst` the output still follows `req` (it is combinational); the
  pointer is reset at the rising edge. Keep `req` low during reset if that
  matters.

## Design decisions

### Fixed priority: loop or `req and (not req + 1)`?

Both compute "keep only the lowest `'1'` bit of `req`":

- **Loop (used in the RTL):** walk from index 0 up, grant the first request,
  `exit`. Reads exactly like the rule. Synthesis builds a ripple chain
  "nobody below me asked" (5 gates for 4 requesters, 13 for 8).
- **Two's complement trick:** `not req + 1` is `-req`. Adding 1 to
  `not req` turns its trailing ones (the zeros of `req` below the lowest
  request) into zeros and the next zero into a one: that is exactly the
  lowest `'1'` of `req`. All higher bits of `-req` are the inverse of `req`,
  so `req and -req` clears them. Example: `req = 0110`, `not req + 1 = 1010`,
  AND = `0010`. One line, but you need to know the trick to read it, and it
  needs `unsigned` arithmetic.

The RTL uses the loop; the VHDL testbench uses the trick as its reference
model (two different methods that must agree on all `2^G_N` inputs).

### Round robin from two fixed-priority arbiters

Instead of a "rotate the request vector, arbitrate, rotate back" design
(barrel shifters, awkward for a non power of 2 `G_N`), the mask method:

- `mask(i) = '1'` for every index above the last winner.
- If any masked request exists, the lowest masked one wins (nearest after
  the last winner). Otherwise wrap around: the lowest request overall wins.

It reuses `arb_fixed`, works for any `G_N`, and every signal has a simple
meaning you can check in a waveform.

### Other decisions

- **Pointer = index of the last winner** (`natural range 0 to G_N-1`). Easy
  to read in a waveform; reset value `G_N-1` makes requester 0 first.
  A one-hot pointer would save the two decoders but cost more flip-flops.
- **Pointer moves only when somebody is granted.** Idle cycles do not change
  the order, so an idle cycle can never make anybody wait longer.
- **Combinational `gnt`** (no output register): the grant is available in
  the cycle of the request, which is what a bus needs; registering it would
  add a cycle of latency to every transfer.
- **`hold` with `had_gnt`:** holding needs to know that the pointer really is
  last cycle's winner (and not just the winner of some older cycle). One
  flip-flop, `had_gnt`, records that.

## Verification plan

| What | How |
|------|-----|
| `arb_fixed`, all inputs | Exhaustive: all `2^G_N` patterns; VHDL reference = `req and (not req + 1)`, Python reference = `req & -req` |
| Exact round-robin order | Every cycle compared with a reference model (VHDL tb and Python), written as a loop with `mod`, not with masks |
| Guarantees 1-3 | Checked on their own every cycle, in both testbenches and in the formal proof |
| Fairness (6) | Counter of new grants to others per waiting requester, must stay ≤ `G_N-1`; coverage: the worst case `G_N-1` is reached |
| Strict rotation | Directed: everybody requests → `0, 1, ..., G_N-1, 0, ...` |
| Single requester | Directed: granted at once, every cycle |
| Hold and drop | Directed: holder keeps grant while all others request; holder drops `req` while `hold = '1'` → grant moves to the next one in the same cycle; `hold` after an idle cycle does nothing |
| Random traffic | 4 phases: density 0.2 and 0.6 (requests change every cycle), 0.3 and 0.9 "sticky" (a master keeps asking until granted); `hold` random 25 % |
| Coverage asserts | every requester granted, pointer wrapped, all-request cycle seen, contested hold seen, worst-case wait reached |
| Sizes | `G_N` = 1, 2, 4, 5 (not a power of 2), 8 in simulation; 2, 3, 4, 5, 8 in the formal proof |
| Formal (`formal/`) | SymbiYosys `mode prove` (k-induction): properties P1-P6 below; `cover` task shows the worst-case wait is reachable |
| Do the tests find bugs? | 5 planted bugs, see README |

### Formal properties (`formal/arb_rr_props.vhd`, PSL)

| Name | Property |
|------|----------|
| P1 | `gnt` one-hot or zero |
| P2 | `gnt and not req = 0` |
| P3 | `req /= 0 -> gnt /= 0` |
| P4 | `hold = '1'` and last cycle's winner still requests → same `gnt` as last cycle |
| P5 | per requester: new grants to others while it waits ≤ `G_N-1` |
| P6 | per requester: waiting cycles with `hold = '0'` ≤ `G_N-1` (a cycle with `hold = '1'` restarts the count) |
| H  | helper: `waited(i) + distance(last winner, i) ≤ G_N` |

Why H is needed: induction may start from an unreachable state ("`i` has
already seen `G_N-1` grants to others but the pointer is right on `i`"). From
there P5 really fails, and `hold` can keep such a state alive for any number
of cycles, so no induction depth is enough. Without H the proof returns
`UNKNOWN` (induction fails at depth 12 and at depth 30). H is the reason P5 is
true (guarantee 6) and it makes the induction go through. H is checked like
any other assertion, so it cannot hide a bug.
