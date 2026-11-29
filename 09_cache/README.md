# 09_cache: direct-mapped cache

A small direct-mapped cache, **write-through** and **no-write-allocate**, to put
between my RISC-V core and a slow memory. Generic size (`G_LINES` lines of
`G_WORDS_PER_LINE` 32-bit words), byte enables for SB/SH, a `flush` input and
hit/miss counters. Full description: [spec.md](spec.md).

```
rtl/dm_cache.vhd        the cache
tb/tb_dm_cache.vhd      plain VHDL self-checking testbench
tb/test_dm_cache.py     cocotb testbench + pytest runners
```

## How to run

From the repo root, after `source env.sh`:

```sh
make -C 09_cache sim            # VHDL testbench (3 shapes) + cocotb (4 shapes)
make -C 09_cache/tb vhdl        # only the VHDL testbench
make -C 09_cache/tb cocotb      # only cocotb; WAVES=1 saves waveforms
```

## Design notes (why I built it this way)

- **Simplest correct policy first.** With write-through, memory is always up
  to date: no dirty bits, eviction is just overwriting, flush and reset just
  clear the valid bits. Write-back and write-allocate are explained in the
  spec, for later.
- **Only the valid bits have a reset.** An invalid line is never used, so its
  tag and data can be anything. That keeps the tag and data arrays RAM-like.
- **One cycle per hit.** The tag compare is combinational in the idle state
  (LOOKUP), so a read hit finishes in the cycle it is presented, and
  back-to-back hits run at one per clock. Misses take `G_WORDS_PER_LINE` memory
  reads + 2 cycles; writes take the memory write + 1 cycle.
- **Same handshake on both sides** (req held until done/ack). For the CPU:
  `stall = cpu_req and not cpu_done`.
- **After a refill the request is simply looked up again** (Patterson &
  Hennessy style). Costs one cycle, but only one path produces read data.
- **No copy of the request.** The stalled CPU holds its signals; the cache
  uses them directly. This is a constraint on the user (see the spec).

## What is verified

Both testbenches: a memory model with random ack latency and a transaction
log, plus a reference model (flat memory + the tag each line should hold), so
every request is known to hit or miss beforehand. Checked on every request:
read data, the exact memory traffic (hit: none; read miss: exactly the
`G_WORDS_PER_LINE` words of the line, in order; write: exactly one memory
write with the right address/data/byte enables), the exact cycle count, and
the hit/miss counters. Random streams mix sequential, random, conflict and
hot-set patterns with 30 % writes (word, halfword, byte), idle gaps,
back-to-back requests, flushes after a backdoor memory change, and one reset
halfway. Coverage asserts make the test fail if read/write hit/miss, partial
write hit, conflict eviction, flush, back-to-back requests, or refill words
with latency 0 and > 0 never happened.

Results (6000 random requests per run):

| Testbench | Shapes (lines x words, max latency) | Result |
|-----------|------|------|
| VHDL   | 16x4 (3), 4x2 (1), 8x8 (6); also 32x8 and 2x2 with 5 more seeds | all PASS |
| cocotb | 16x4 (3), 4x2 (1), 8x8 (6), 64x4 (2); 5 runs with new seeds | 4/4 pass every run |

Typical 16x4 run: about 1800 read hits / 2400 read misses, 800 write hits /
1000 write misses, 2000 conflict evictions.

Planted bugs (8, in a scratch copy of the RTL, see the spec): tag not
compared, valid bit ignored, write hit not updating the cached word, refill
into the wrong word offset, byte enables ignored, reset not clearing valid,
refill reading the wrong address, retry counted twice. **Each one makes both
testbenches fail.**

## Synthesis

`yosys -m ghdl -p "ghdl --std=08 rtl/dm_cache.vhd -e dm_cache; synth -top dm_cache; stat"`,
no latches, `check` finds no problems:

| Shape | Cells | Flip-flops | of which arrays |
|-------|-------|------------|-----------------|
| 16 x 4 (256 B) | 6378 | 2517 (2432 `$_DFFE_` + 85 `$_SDFFE_`) | 2048 data + 384 tag |
| 4 x 2 (32 B)   | 1226 | 436 (364 + 72)                       | 256 data + 108 tag |

The 85 flip-flops with reset are the 16 valid bits, 2 x 32 counter bits, the
state, the refill counter and `after_refill`. Everything else is the arrays
and their read multiplexers (2425 `$_MUX_` for 16 x 4). `synth_xilinx` for
16 x 4 gives 2517 FDRE, about 1530 LUTs and **no RAM primitives**.

### FPGA RAM considerations (not done yet)

- As written, GHDL's synthesis does not infer memories: tags and data become
  plain flip-flops. Fine for a 256-byte cache, far too big for a real one.
- **LUTRAM** (distributed RAM) fits this design best: it has an asynchronous
  read, which the 1-cycle hit needs. For inference the data array should be
  written in the vendor's RAM template (its own process, one write port,
  no reset). The byte-enable write may need one RAM per byte lane.
- **Block RAM** has a *registered* read: the address must be given one cycle
  before the data is needed. That means either a 2-cycle hit, or feeding the
  RAM with the *next* address (from the CPU's EX stage), a pipelining change.
- The valid bits must stay flip-flops: reset and flush clear all of them at once.

## What is NOT done / verified

- No FPGA run, no timing analysis. `cpu_done` is combinational
  (address → tag RAM → compare → done), which is the critical path.
- No formal proof (`make formal` just says so).
- No uncached region for memory-mapped I/O, no write buffer, no write-back,
  no critical-word-first refill.
- Not yet connected to a real CPU.
