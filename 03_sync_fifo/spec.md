# 03_sync_fifo: single-clock FIFO + skid buffer

Two small building blocks that every pipeline (and later the RISC-V core)
needs:

- **`sync_fifo`**: a single-clock FIFO. Same interface style as
  `02_async_fifo` (first-word fall-through), but with one clock it can also
  give an exact fill level, `count`.
- **`skid_buffer`**: a valid/ready pipeline stage whose `s_ready` comes from
  a flip-flop. It breaks the long combinational ready path of a pipeline
  without losing throughput.

---

## 1. sync_fifo

### Block diagram

```
            ┌──────────────────────────────────────────┐
  wr_en ───►│ do_write = wr_en and not full            │
wr_data ───►│   mem(wr_ptr) <= wr_data, wr_ptr + 1     │
            │                                          │
            │      ┌──────────────┐                    │
            │      │ RAM DEPTH x W│──── mem(rd_ptr) ───┼──► rd_data
            │      └──────────────┘                    │
  rd_en ───►│ do_read  = rd_en and not empty           │
            │   rd_ptr + 1                             │
            │                                          │
            │ count   +1 (write only) / -1 (read only) │──► count
            │ full  = (count_next = DEPTH)  registered │──► full
            │ empty = (count_next = 0)      registered │──► empty
            └──────────────────────────────────────────┘
                              clk, rst
```

### Interface

| Generic    | Default | Meaning |
|------------|---------|---------|
| `G_DATA_W` | 8       | Bits per word. |
| `G_ADDR_W` | 4       | Depth = 2^`G_ADDR_W` words (≥ 1, so depth ≥ 2). |

| Port      | Dir | Width        | Meaning |
|-----------|-----|--------------|---------|
| `clk`     | in  | 1            | Clock. Everything acts on the rising edge. |
| `rst`     | in  | 1            | Active high, synchronous. Empties the FIFO. |
| `wr_en`   | in  | 1            | Write `wr_data` on this edge. Ignored while `full = '1'`. |
| `wr_data` | in  | `G_DATA_W`   | Word to write. |
| `full`    | out | 1            | No free slot. Registered. |
| `rd_en`   | in  | 1            | Pop the word shown on `rd_data`. Ignored while `empty = '1'`. |
| `rd_data` | out | `G_DATA_W`   | The oldest word (first-word fall-through). Valid while `empty = '0'`. |
| `empty`   | out | 1            | No data. Registered. |
| `count`   | out | `G_ADDR_W+1` | Number of stored words, 0 .. DEPTH. Registered. |

### Guarantees

1. **Order and integrity:** words come out in the order they went in,
   unchanged, none lost or duplicated.
2. **No overflow / underflow:** `wr_en` while `full` and `rd_en` while
   `empty` do nothing (no pointer moves, `count` unchanged).
3. **Exact flags, no delay:** `full`, `empty` and `count` are correct on the
   very edge of the write/read that changes them (they are computed from the
   next count). `full = '1'` exactly when `count = DEPTH`, `empty = '1'`
   exactly when `count = 0`.
4. All 2^`G_ADDR_W` slots are usable.
5. **Simultaneous read + write** (the policy, chosen to be simple and safe):

   | State before the edge | `wr_en` `rd_en` | What happens | `count` |
   |-----------------------|-----------------|--------------|---------|
   | not full, not empty   | 1 1 | both: one word in, one out | unchanged |
   | **full**              | 1 1 | **only the read**: the write is ignored | − 1 |
   | **empty**             | 1 1 | **only the write**: there is nothing to read | + 1 |

   The new word written while empty appears on `rd_data` one cycle later
   (with `empty = '0'`).

### Constraints on the user

- Look at `full` before writing and `empty` before reading, both from the
  same cycle. A write while full is dropped, not delayed.
- `rd_data` is a combinational read of the RAM (distributed RAM / registers
  on an FPGA). Fine for small depths; a block-RAM FIFO would need a
  registered read and a prefetch stage for fall-through.

### Design decisions

- **A counter, not lap bits.** With one clock nothing has to cross a clock
  domain, so a plain `count` register is simplest: it gives `full`, `empty`
  and the fill level directly. (`async_fifo` cannot have this: its two sides
  see the other pointer late.)
- **"Full blocks the write even when a read happens in the same cycle."**
  The alternative ("a read frees a slot in the same cycle, so allow the
  write") gives 100 % throughput while full, but then the write enable
  depends combinationally on `rd_en`, i.e. on the consumer, through the
  FIFO into the producer. Keeping each side dependent only on its own
  registered flag is the safe choice; the cost is one lost write slot in
  the rare cycle when the FIFO is exactly full.
- **No read-through when empty.** A word written into an empty FIFO is not
  available on `rd_data` in the same cycle (no bypass mux). Simpler, and
  `rd_data` stays a pure RAM read.
- **Synchronous reset**, like the other drills. The RAM contents are not
  reset (not needed: `empty = '1'` says they are not valid).

---

## 2. skid_buffer

### Why

A plain pipeline register stage has `s_ready = m_ready or not m_valid`. In a
chain of N stages, the ready signal of the first stage is a combinational
function of the ready of the last one: a long timing path. Registering
`s_ready` naively loses data (upstream sends one more word before it sees
`s_ready = '0'`) or halves the throughput. The skid buffer adds a second
register that catches that one extra word: the pipeline "skids" one word
further before it stops.

### Block diagram

```
                     s_ready_r (FF) ─────────────────────────────► s_ready
                     '1' = skid register empty

            ┌───────────┐
  s_data ─┬►│ skid_data │──┐
          │ └───────────┘  │ ┌─────┐   ┌──────────┐
          └────────────────┴►│ mux │──►│ m_data_r │──────────────► m_data
                             └─────┘   └──────────┘
                                         m_valid_r (FF) ─────────► m_valid
  s_valid, m_ready ──► control (next-state logic of the 3 FFs)
```

### Interface

| Generic    | Default | Meaning |
|------------|---------|---------|
| `G_DATA_W` | 8       | Bits per word. |

| Port      | Dir | Width      | Meaning |
|-----------|-----|------------|---------|
| `clk`     | in  | 1          | Clock. |
| `rst`     | in  | 1          | Active high, synchronous. Empties the buffer. |
| `s_valid` | in  | 1          | Upstream offers `s_data`. |
| `s_ready` | out | 1          | We can take a word. **Flip-flop output.** |
| `s_data`  | in  | `G_DATA_W` | Upstream word. Transferred when `s_valid = s_ready = '1'` on a rising edge. |
| `m_valid` | out | 1          | We offer `m_data`. Flip-flop output. |
| `m_ready` | in  | 1          | Downstream can take a word. |
| `m_data`  | out | `G_DATA_W` | Downstream word. Transferred when `m_valid = m_ready = '1'`. Flip-flop output. |

### States

| State      | `m_valid` | `s_ready` | Words inside |
|------------|-----------|-----------|--------------|
| EMPTY      | 0 | 1 | 0 |
| ONE        | 1 | 1 | 1 (in the output register) |
| FULL       | 1 | 0 | 2 (output register + skid register) |

| From  | Condition                          | To    | Data move |
|-------|------------------------------------|-------|-----------|
| EMPTY | `s_valid`                          | ONE   | `s_data` → output |
| ONE   | `s_valid` and `m_ready`            | ONE   | `s_data` → output (one in, one out) |
| ONE   | not `s_valid` and `m_ready`        | EMPTY | |
| ONE   | `s_valid` and not `m_ready`        | FULL  | `s_data` → skid |
| FULL  | `m_ready`                          | ONE   | skid → output |

### Guarantees

1. **No loss, no duplication, order kept** under any valid/ready pattern.
2. **Full throughput:** with `s_valid = m_ready = '1'` every cycle, one word
   per cycle goes in and out (latency: 1 cycle). After a stall (FULL state)
   full speed returns after 1 cycle.
3. **No combinational path from any input to any output:** `s_ready`,
   `m_valid` and `m_data` all come straight from flip-flops. In particular,
   `s_ready` does not depend on `m_ready` within a cycle.
4. **Valid/ready (AXI-stream) rules on the output:** once `m_valid = '1'`,
   `m_valid` stays `'1'` and `m_data` stays unchanged until a cycle with
   `m_ready = '1'`. `m_valid` never depends on `m_ready` in the same cycle.
5. At most 2 words inside.

### Constraints on the user

- Upstream must follow the same rules: once `s_valid = '1'`, keep it and
  `s_data` stable until `s_ready = '1'`. (The buffer itself would not lose
  data if upstream broke this, but the protocol says so.)
- Keep `s_valid = '0'` during reset (the AXI rule). `s_ready` is `'1'` from
  the first reset edge on.

### Design decisions

- **The skid register's valid bit is `not s_ready_r`.** "Skid full" and
  "not ready" are the same fact, so one flip-flop holds both; `s_ready` is
  that flip-flop directly, with no gate after it.
- **Invariant: skid full ⇒ output full.** Words only go into the skid
  register when the output register is stalled, so the two-register logic
  needs just three states.
- `m_data_r` only loads on a real transfer, never on garbage `s_data`, so
  `m_data` is easy to read in waveforms. Data registers are not reset
  (only the two control flip-flops are).

---

## Verification plan

Both blocks have a plain VHDL testbench (`tb/tb_*.vhd`) and a cocotb
testbench (`tb/test_*.py`) checking the same behaviour.

| What | sync_fifo | skid_buffer |
|------|-----------|-------------|
| Reference | Model FIFO (VHDL circular buffer / Python deque), outputs compared **every cycle**: `count`, `full`, `empty`, `rd_data` | Scoreboard of accepted words, checked at every output transfer |
| Random traffic | Write/read rates in phases (fill, drain, medium), 15-20k cycles | valid/ready rates in phases (heavy / light / medium backpressure, full speed), 12-20k cycles |
| Exact capacity | Fill from empty: `full` exactly after DEPTH words, extra writes ignored, drain to empty, extra reads ignored | At most 2 words inside (scoreboard length) |
| Corner cases | rd+wr while full (only read), rd+wr while empty (only write), rd+wr in between (count unchanged) | Directed: reach EMPTY, ONE, FULL; recover from a stall |
| Throughput | | `s_valid = m_ready = 1`: one word per cycle after warm-up (VHDL: 4940 cycles per run checked; cocotb: 200 + after-stall) |
| Protocol | | While `m_valid = 1, m_ready = 0`: `m_valid`, `m_data` unchanged next cycle |
| Registered `s_ready` | | Every cycle: sample `s_ready`, change `m_ready`/`s_valid` on the falling edge, wait 1 ps, `s_ready` must be unchanged. cocotb also wiggles all input combinations in each state |
| Configurations | depth 2, 8, 16; 8 and 16-bit data | 8, 16, 32-bit data |
| Coverage asserts | full, empty, write while full, read while empty, rd+wr while full / empty / in between | backpressure, skid register used, skid register drained, `m_ready` toggled while `m_valid = 1`, full-speed cycles |
| Planted bugs | count wrong on rd+wr, write while full not blocked, full one word early | skid word lost, `s_ready or m_ready`, plain pipeline register, output overwritten while stalled |

### Why the registered-`s_ready` check is needed

Experiment: replace the skid buffer by a plain pipeline register
(`s_ready = m_ready or not m_valid`). It is functionally correct: no loss,
full throughput. With the combinational check turned off, the VHDL
testbench's data, protocol and throughput checks all **pass**; only the
coverage assert "skid register never drained" complains. With the check on,
it fails in cycle 3. The whole point of the block is a timing property,
so the testbench must check the timing property directly.
