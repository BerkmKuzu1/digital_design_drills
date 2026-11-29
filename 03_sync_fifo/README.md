# 03_sync_fifo: sync FIFO + skid buffer

Two single-clock building blocks for valid/ready pipelines:

- `rtl/sync_fifo.vhd`: FIFO with first-word fall-through and an exact fill
  level (`count`). Same interface style as `02_async_fifo`, so the two can be
  compared side by side.
- `rtl/skid_buffer.vhd`: a two-register valid/ready stage. `s_ready` comes
  straight from a flip-flop, so it breaks the long combinational ready path
  of a pipeline, and it still moves one word per cycle.

Full description: [spec.md](spec.md).

## How to run

```sh
source env.sh          # in the repo root, once per shell
cd 03_sync_fifo
make sim               # VHDL testbenches, then cocotb tests
make -C tb vhdl        # only the plain VHDL testbenches
make -C tb cocotb      # only cocotb
make -C tb cocotb-skid # one block only (also: vhdl-fifo, vhdl-skid, cocotb-fifo)
```

## Design notes (why I built it this way)

- **sync_fifo uses a counter instead of lap bits.** With one clock there is
  nothing to synchronize, so `count` gives `full`, `empty` and the fill
  level directly. The flags are computed from the next count, so they are
  registers and still correct on the very edge that fills or drains the
  FIFO.
- **Read + write while full: only the read happens.** Each side looks only
  at its own registered flag. Letting the write in "because a read frees a
  slot" would create a combinational path from the consumer's `rd_en` to the
  producer's write. Read + write while empty: only the write happens (no
  bypass). Both cases are tested.
- **Skid buffer = output register + one spare register.** When the
  downstream stalls, `s_ready` drops one cycle late (it is a register), so
  one extra word can still arrive; the skid register catches it. "Skid
  register full" and "not ready" are the same flip-flop.
- A plain pipeline register (`s_ready = m_ready or not m_valid`) passes every
  data and throughput check. The testbenches therefore check the timing
  property directly: change `m_ready` in the middle of a cycle, wait 1 ps,
  `s_ready` must not move.

## What is verified

- Plain VHDL testbenches: `sync_fifo` at depth 2, 8, 16 (cycle-by-cycle
  model check of `count`/`full`/`empty`/`rd_data`, directed capacity and
  rd+wr corner cases, 20k random cycles); `skid_buffer` with two seeds (20k
  cycles, scoreboard, protocol, registered `s_ready`, full-speed phases).
- cocotb: same checks with a Python model; `sync_fifo` at (data, depth) =
  (8, 16), (8, 2), (16, 8); `skid_buffer` at 8 and 32 bits, plus directed
  throughput and "wiggle the inputs in every state" tests. Repeated with new
  random seeds: all pass.
- Coverage asserts: every corner case (full, empty, rd+wr while full/empty,
  backpressure, skid register used and drained, ...) must really happen.
- Planted bugs: 3 in the FIFO and 4 in the skid buffer, each caught by both
  testbenches.
- Yosys (`synth`): no latches. `sync_fifo` (8 x 16): 15 control flip-flops +
  128 RAM bits as flip-flops (no RAM primitive in generic synth), 342 cells.
  `skid_buffer` (8 bit): 18 flip-flops, 41 cells.

## What is NOT verified

- No formal proof yet (`make formal` only prints a message). The skid buffer
  would be a good first formal target: "no loss" and "stable while stalled"
  are small properties.
- No FPGA run, no timing numbers. The "breaks the ready path" claim is
  checked as "no combinational path" in simulation, not by static timing.
- The FIFO RAM is a combinational read; a block-RAM version is not covered.
