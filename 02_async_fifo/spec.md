# async_fifo: dual-clock FIFO

## Purpose

Move a stream of multi-bit words from the `wr_clk` domain to the unrelated
`rd_clk` domain. The words themselves never cross through a synchronizer: they
sit in a small RAM. Only the read and write **pointers** cross, Gray-coded, each
bit through a `sync_2ff` from drill 01.

Based on the classic design in Cummings, *Simulation and Synthesis Techniques
for Asynchronous FIFO Design* (SNUG 2002).

## Block diagram

```
          wr_clk domain                         rd_clk domain
  wr_en ─►┌──────────────┐    ┌───────────┐    ┌──────────────┐◄─ rd_en
wr_data ─►│ write ptr    │───►│  RAM      │───►│ read ptr     │─► rd_data
   full ◄─│ (bin + Gray) │    │ DEPTH x W │    │ (bin + Gray) │─► empty
          └──────┬───────┘    └───────────┘    └──────┬───────┘
                 │ wgray ──► sync_2ff x (A+1) ──►     │  empty = (rgray == wgray synced)
                 │     ◄── sync_2ff x (A+1) ◄── rgray │
         full = (wgray == rgray synced with top 2 bits inverted)
```

## Interface

| Generic         | Default | Meaning |
|-----------------|---------|---------|
| `G_DATA_W`      | 8       | Bits per word. |
| `G_ADDR_W`      | 4       | Depth = 2^`G_ADDR_W` words. Must be ≥ 2. |
| `G_SYNC_STAGES` | 2       | Flip-flops per pointer bit in each crossing. |

| Port      | Dir | Domain | Meaning |
|-----------|-----|--------|---------|
| `wr_clk`  | in  | wr | Write clock. |
| `wr_rst`  | in  | wr | Active high, synchronous to `wr_clk`. |
| `wr_en`   | in  | wr | Write `wr_data` on this edge. Ignored while `full = '1'`. |
| `wr_data` | in  | wr | Word to write. |
| `full`    | out | wr | No free space. Registered. |
| `rd_clk`  | in  | rd | Read clock. |
| `rd_rst`  | in  | rd | Active high, synchronous to `rd_clk`. |
| `rd_en`   | in  | rd | Pop the word shown on `rd_data`. Ignored while `empty = '1'`. |
| `rd_data` | out | rd | The oldest word (first-word fall-through). Valid while `empty = '0'`. |
| `empty`   | out | rd | No data. Registered. |

## Guarantees

1. **Order and integrity:** words come out in the order they went in, unchanged,
   none lost or duplicated, for any ratio of the two clocks.
2. **No overflow / underflow:** `wr_en` while `full` and `rd_en` while `empty`
   do nothing.
3. **Flags are safe, never wrong in the dangerous direction:**
   - `full = '1'` right after the write that fills the FIFO.
   - `empty = '1'` right after the read that drains it.
   - Releasing them is *late* by `G_SYNC_STAGES` + 1 to 2 cycles of the
     other clock, because the other side's pointer arrives through a
     synchronizer. Late is safe: you just wait a little longer.
4. Up to 2^`G_ADDR_W` words can be stored (all slots usable).

## Constraints on the user

- **Reset both sides together** and hold both resets for at least
  `G_SYNC_STAGES + 2` cycles of the **slower** clock. The pointer
  synchronizers have no reset; this gives them time to fill with zeros.
- `rd_data` is a combinational read of the RAM (distributed RAM on FPGA).
  Fine for small depths; a block-RAM version would need a registered read.

## Design decisions

- **Gray pointers through per-bit `sync_2ff`:** each Gray step changes exactly
  one bit, so the other side sees either the old or the new pointer, never a
  mix. The Gray pointers are registers, so `sync_2ff` sees no glitches.
- **Pointers one bit wider than the address:** the extra top bit counts laps.
  Same address + same lap = empty; same address + different lap = full.
- **Synchronous resets:** simplest choice for now. A proper reset crossing
  uses `reset_sync` from drill 01.

## Verification plan

| What | How |
|------|-----|
| Order and data | Scoreboard, random data, random write/read rates |
| Clock ratios | 10/13.7 ns, 13.7/10 ns, 10/10.3 ns (almost equal), 10/37.1 ns |
| Full / empty reached | Rate phases: fast write + slow read, and the reverse |
| Overflow / underflow ignored | Testbench keeps pushing `wr_en` / `rd_en` while full / empty |
| Exact capacity | Fill until `full`: exactly 2^`G_ADDR_W` words fit |
| Real metastability behaviour | Every test also runs with `sync_2ff_model.vhd` instead of the RTL synchronizer: a bit that changed < 2 ns before the edge randomly arrives one edge later, independently per bit |
| Pointer crossing rule (CDC) | cocotb monitor: every pointer value seen in the other domain must be a value the pointer really had shortly before |
| Two testbench styles | `tb/tb_async_fifo.vhd` (plain VHDL) and `tb/test_async_fifo.py` (cocotb) |

### Why the CDC monitor and the model are both needed

Experiment: replace Gray with plain binary pointers (and the matching binary
`full` rule). Results:

| | real `sync_2ff` (ideal) | `sync_2ff_model` |
|---|---|---|
| data / order checks | pass | **pass** |
| CDC pointer monitor | pass | **fail** (`saw 1111, a value the pointer never had`) |

- With the ideal synchronizer all bits arrive on the same edge, so RTL
  simulation can never show the problem.
- Even with the model, the data checks pass: this FIFO only compares pointers
  for equality and moves one word per clock, so a wrong pointer that lasts one
  cycle never costs data. A FIFO with a fill-level output (`wptr - rptr`,
  `almost_full`) would break.
- The monitor checks the CDC rule directly, so it catches the bug regardless.

The CDC monitor is in cocotb only: VHDL-2008 external names, needed to watch
internal signals from a VHDL testbench, crash the GHDL 7.0-dev build in use.
