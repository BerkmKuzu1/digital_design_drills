# dm_cache: direct-mapped cache

## Purpose

A first cache for my RISC-V core: it sits between the CPU and a slow memory
and answers repeated accesses to the same small region from fast local
storage. It uses the simplest correct policy:

- **direct-mapped**: every address can live in exactly one line,
- **write-through**: every write goes to memory, so memory is always up to date,
- **no-write-allocate**: a write miss does not load the line.

It is meant to be extended later (write-back, write buffer, I-cache and
D-cache versions), so it is kept as a plain textbook design.

## Block diagram

```
            CPU side                                         memory side
                     ┌──────────────────────────────────┐
  cpu_req   ────────►│  address split                   │
  cpu_we    ────────►│  tag | index | offset | byte     │
  cpu_addr  ────────►│          │                       │
  cpu_wdata ────────►│          ▼                       │
  cpu_be    ────────►│  ┌───────┬──────────┬─────────┐  │
                     │  │ valid │   tags   │  data   │  │
                     │  │ LINES │  LINES   │ LINES x │  │───► mem_req
                     │  │ x 1   │ x TAG_W  │ WORDS x │  │───► mem_we
  cpu_done  ◄────────│  │       │          │ 32 bits │  │───► mem_addr
  cpu_rdata ◄────────│  └───┬───┴────┬─────┴────┬────┘  │───► mem_wdata, mem_be
                     │      └─ and = ┘ = hit    │       │
  flush     ────────►│                          │       │◄─── mem_ack
                     │   FSM: LOOKUP / REFILL / WRITE   │◄─── mem_rdata
  hit_count ◄────────│   refill counter, hit/miss count │
  miss_count◄────────│                                  │
                     └──────────────────────────────────┘
```

## Address split

32-bit byte addresses. Only word accesses (for byte and halfword stores the
CPU sends the word address plus byte enables, see `cpu_be`).

```
 31                            TAG_LO  INDEX_LO   2  1   0
 +----------------------------+--------+---------+------+
 |            tag             | index  | offset  | byte |
 +----------------------------+--------+---------+------+
    TAG_W = 32-INDEX_W-OFFSET_W-2       INDEX_W = log2(G_LINES)
                                        OFFSET_W = log2(G_WORDS_PER_LINE)
```

- **byte** (2 bits): byte inside the word. Ignored (always `00` towards memory).
- **offset**: which word of the line.
- **index**: which line. This is the only place the address can go.
- **tag**: the rest. Stored with the line, so we know *which* of the many
  addresses with this index the line holds.

**Worked example**, `G_LINES = 16`, `G_WORDS_PER_LINE = 4` (16 x 4 x 4 bytes =
256-byte cache): INDEX_W = 4, OFFSET_W = 2, TAG_W = 24.

```
 address 0x8000_1234 = 1000 0000 0000 0000 0001 0010 | 0011 | 01 | 00
                       └──────── tag 0x800012 ──────┘  index offset byte
                                                         = 3    = 1
```

- It lives in line 3, word 1 of that line; in the flat data array that is
  word 3 x 4 + 1 = 13.
- It hits if `valid(3) = '1'` and `tags(3) = 0x800012`.
- On a read miss the cache reads the whole line: `0x8000_1230`, `0x8000_1234`,
  `0x8000_1238`, `0x8000_123C` (in that order) into data words 12..15.
- `0x8000_1334` has the same index and offset but tag `0x800013`: the two
  addresses **conflict**. Reading them in turn evicts the other every time.

## Interface

| Generic            | Default | Meaning |
|--------------------|---------|---------|
| `G_LINES`          | 16      | Number of lines. Power of 2, at least 2. |
| `G_WORDS_PER_LINE` | 4       | 32-bit words per line. Power of 2, at least 2. |

Cache size = `G_LINES * G_WORDS_PER_LINE * 4` bytes.

| Port         | Dir | Meaning |
|--------------|-----|---------|
| `clk`        | in  | Clock. Everything happens on the rising edge. |
| `rst`        | in  | Active high, synchronous. Invalidates all lines, clears the counters. |
| `cpu_req`    | in  | A request is present. Hold it (and all `cpu_*` inputs) until `cpu_done = '1'`. |
| `cpu_we`     | in  | `'1'` write, `'0'` read. |
| `cpu_addr`   | in  | Byte address. Bits 1..0 are ignored. |
| `cpu_wdata`  | in  | Write data. |
| `cpu_be`     | in  | Byte enables for writes, bit i = byte i (`"0001"` = byte 0 = bits 7..0). Ignored for reads (a read always returns the whole word). |
| `cpu_done`   | out | The request finishes at the next rising edge. Combinational. |
| `cpu_rdata`  | out | Read data. Valid while `cpu_done = '1'` on a read. |
| `flush`      | in  | Invalidate all lines at the next rising edge. Use only while `cpu_req = '0'`. |
| `mem_req`    | out | Memory transaction present. Held until `mem_ack = '1'`. |
| `mem_we`     | out | `'1'` write, `'0'` read. |
| `mem_addr`   | out | Word-aligned byte address. |
| `mem_wdata`  | out | Write data (= `cpu_wdata`). |
| `mem_be`     | out | Byte enables of a write (= `cpu_be`); `"1111"` for reads. |
| `mem_ack`    | in  | Memory finishes the transaction at the next rising edge. May come in the first cycle of `mem_req` (no wait) or any number of cycles later. |
| `mem_rdata`  | in  | Read data, sampled only while `mem_ack = '1'` on a read. |
| `hit_count`  | out | Requests that hit (reads and writes), since reset. Wraps at 2^32. |
| `miss_count` | out | Requests that missed (reads and writes), since reset. |

### Handshake

The CPU side and the memory side use the **same** simple rule:

> The requester raises `req` and holds everything stable. The responder
> answers with `done` / `ack`. The transaction finishes at the rising edge
> where both are `'1'`. In the next cycle the requester may start a new
> transaction right away (keep `req` high, change the other signals) or drop `req`.

For the CPU this means: **stall = `cpu_req and not cpu_done`**.

## FSM

```
                    rst
                     │
                     ▼
   read hit     ┌──────────┐   read miss:
   cpu_done=1   │          │     valid(line) <= 0, tags(line) <= tag, cnt <= 0
       ┌───────►│  LOOKUP  │─────────────────────────────┐
       └────────│  (idle)  │                             ▼
                │          │◄───────────────────┐  ┌──────────┐  mem_ack, not last word:
                └────┬─────┘  mem_ack, last word│  │  REFILL  │    data(line, cnt) <= mem_rdata
          write      │        data(line,cnt) <= │  │ mem_req=1│    cnt <= cnt + 1
   (hit: update the  │        valid(line) <= 1  └──│          │◄─┐
    cached word now) │        -> retry the lookup  └──────────┘──┘
                     ▼
                ┌──────────┐
                │  WRITE   │◄─┐ no mem_ack
                │ mem_req=1│──┘
                │ mem_we=1 │
                └────┬─────┘
                     │ mem_ack  (cpu_done=1 in this cycle)
                     └──────────► LOOKUP
```

- **LOOKUP** is the idle state *and* the tag compare. When a request comes
  in, the compare happens in the same cycle (combinational), so a read hit
  needs no extra state.
- **REFILL** reads the line word by word (`cnt` = word offset 0, 1, ...).
  Then it goes back to LOOKUP: the same request is looked up again, now hits,
  and is answered from the cache. (The retry is not counted again.)
- **WRITE** waits for memory to accept the write. On a hit the cached word
  was already updated in LOOKUP.

### Timing

Example: `G_WORDS_PER_LINE = 4`. *L* = wait cycles the memory adds before an ack.

| Request    | Cycles from `cpu_req` to the finishing edge | Memory transactions |
|------------|------|------|
| read hit   | **1** (`cpu_done` in the same cycle; back-to-back hits: 1 per cycle) | none |
| read miss  | 1 + Σ(1 + *L*ᵢ) + 1 = **6** with *L* = 0 | 4 reads of the line, offset 0 → 3 |
| write      | 1 + (1 + *L*) = **2** with *L* = 0 (hit or miss) | 1 write |

Read miss, memory without wait states:

| cycle | state  | `mem_req` | `mem_addr` | `mem_ack` | `cpu_done` | |
|-------|--------|-----------|------------|-----------|------------|--|
| 0     | LOOKUP | 0 |        | | 0 | miss: line invalid, tag written |
| 1     | REFILL | 1 | line+0 | 1 | 0 | |
| 2     | REFILL | 1 | line+4 | 1 | 0 | |
| 3     | REFILL | 1 | line+8 | 1 | 0 | |
| 4     | REFILL | 1 | line+C | 1 | 0 | last word: line valid |
| 5     | LOOKUP | 0 |        | | 1 | retry hits, `cpu_rdata` valid |

## Guarantees

1. **Correct data:** a read returns the last value written to that address
   (through this cache), or the memory contents if never written.
2. **Hits never touch memory.** A read hit finishes in the cycle it is presented.
3. **A read miss reads exactly the `G_WORDS_PER_LINE` words of its line**, in
   order, once each, then answers.
4. **Every write reaches memory**, exactly once, with the CPU's address
   (bits 1..0 = `00`), data and byte enables. A write hit also updates the
   cached word (only the enabled bytes). A write miss leaves the cache unchanged.
5. **Memory is always up to date** (write-through), so there are no dirty lines.
6. After `rst` or `flush`, every line is invalid: the next access to any
   address misses.
7. `mem_*` outputs are held stable until `mem_ack`; `mem_req` is `'0'` while idle.
8. `hit_count + miss_count` = number of requests since reset; each request is
   counted once.

## Constraints on the user

- Hold `cpu_req`, `cpu_we`, `cpu_addr`, `cpu_wdata`, `cpu_be` stable from
  raising `cpu_req` until `cpu_done = '1'`. The cache does **not** copy the
  request into its own registers; it uses the CPU's signals directly (the
  memory address during a refill is built from `cpu_addr`). A pipelined CPU
  does this naturally: the stalled pipeline register holds its value.
- Do not withdraw a request (`cpu_req` must stay `'1'` until `cpu_done`).
- `cpu_done` is combinational from `cpu_req`, `cpu_we`, `cpu_addr` and
  `mem_ack`. The CPU must drive `cpu_*` from registers, not combinationally
  from `cpu_done`, or there is a combinational loop. (The memory may drive
  `mem_ack` combinationally from `mem_req` for a zero-wait memory: `mem_req`
  comes only from the state register.)
- Assert `flush` only while `cpu_req = '0'`.
- Only one master writes the memory region through this cache. If something
  else (DMA, the other cache of a Harvard CPU) changes memory, `flush` before
  reading it again.
- **No uncached region.** Memory-mapped I/O must not go through this cache
  (a read of a status register would be answered from a stale line). Route
  I/O addresses around it.

## Design decisions

- **Write-through, no-write-allocate.** The simplest correct policy: memory
  is always up to date, so lines are never dirty, eviction is free (just
  overwrite), flush and reset just clear valid bits. The price: every write
  waits for memory.
- **Only the valid bits are reset.** A line whose valid bit is `'0'` is never
  used, whatever its tag and data contain. So tags and data need no reset,
  which also keeps them RAM-like (FPGA RAMs cannot be reset).
- **Invalidate at the start of a refill.** The tag is written and the valid
  bit cleared when the miss is detected, and the line becomes valid only
  after the last word arrived. A half-filled line can never hit.
- **Retry the lookup after a refill** (as in Patterson & Hennessy's cache
  FSM) instead of forwarding the word from memory. One extra cycle per miss,
  but only one place produces read data, and the retry is itself a check that
  the refill worked.
- **No request register.** The CPU holds the request (it is stalled anyway),
  so copying it would only add 69 flip-flops and a cycle.
- **Asynchronous array read** (combinational from `cpu_addr`). Needed for a
  1-cycle hit with an address that only arrives in this cycle. On an FPGA this
  means flip-flops or distributed (LUT) RAM, not block RAM (see README).
- **Counters count requests, not memory traffic.** A miss is counted once; the
  retry after the refill is not counted again (`after_refill` flag).

### What write-back + write-allocate would change

| | write-through, no-write-allocate (this design) | write-back, write-allocate |
|---|---|---|
| write hit | update cache **and** memory | update cache only, set the line's **dirty** bit; no memory traffic |
| write miss | memory only | refill the line first (like a read miss), then write into it |
| evicting a line | free (memory already has it) | if dirty: write the whole line back first (new WRITEBACK state, up to `G_WORDS_PER_LINE` extra writes) |
| extra state | none | one dirty bit per line |
| flush / reset | clear valid bits | must first write back every dirty line (walk over all lines); a reset loses dirty data |
| memory traffic | one write per CPU store | only on eviction; much less for loops writing the same data |

A cheaper first step is to keep write-through and add a small **write
buffer**: the CPU continues while the buffer drains to memory.

## Verification plan

Both testbenches use the same method: a **memory model** behind the cache
(random wait 0 .. *max* cycles before every ack, 40 % of acks without wait,
backing store with known contents, a log of every transaction) and a
**reference model** of what the cache *should* contain (flat memory +
expected tag of every line). From the model each request is known to be a
hit or a miss *before* it is sent, so the checks are exact.

| What | How |
|------|-----|
| Read data | Every read compared with the flat reference memory |
| Hit: no memory access, 1 cycle | Transaction log empty for that request; `cpu_done` on the first cycle |
| Miss: exactly the right line | Log holds exactly `G_WORDS_PER_LINE` reads, line base + 4·k, k = 0, 1, ... |
| Writes reach memory | Log holds exactly one write with the CPU's address, data and byte enables |
| No wasted cycles | read miss = memory busy cycles + 2, write = busy cycles + 1 |
| No-write-allocate | after a write miss the model still expects a miss |
| Write hit updates the cache, byte enables | Byte / halfword / word writes to hot words, read back |
| Flush, reset | Backdoor write to memory (an "external writer"), then flush: the next read must see the new value. One reset halfway: everything misses again, counters restart |
| Counters | `hit_count` / `miss_count` compared with the model before every request |
| Handshake | memory model: `mem_*` stable until ack, no dropped request, only known addresses; idle cycles: no `cpu_done`, no `mem_req`, garbage on `cpu_addr` ignored |
| Access patterns | streams of 8..40 requests: sequential, random, conflict (same index, 3 tags), hot set (8 words); 30 % writes; random idle gaps or back-to-back |
| Shapes | VHDL: 16x4 (lat 0..3), 4x2 (0..1), 8x8 (0..6); cocotb: same plus 64x4 (0..2) |
| Coverage asserts | read hit, read miss, write hit, write miss, partial write hit, conflict eviction, flush, back-to-back, refill word with latency 0 and > 0 (and reset in cocotb) |

The VHDL testbench uses 4 regions of 4 KiB spread over the address space
(`0x0000_0xxx`, `0x8000_0xxx`, `0xFFFF_Fxxx`, `0x1234_5xxx`); cocotb uses any
32-bit address (sparse memory).

### Planted bugs (both testbenches must fail)

| Bug | Caught by |
|-----|-----------|
| tag not compared | wrong read data / counters |
| valid bit ignored | stale data after flush (backdoor write), refill traffic missing |
| write hit does not update the cached word | stale read |
| refill writes word k into offset k+1 | wrong read data |
| byte enables ignored on a write hit | wrong read data |
| reset does not clear the valid bits | "read miss: 0 memory transactions" after the mid-run reset |
| refill reads the requested word 4 times | refill traffic check |
| retry after refill counted as a hit | counter check |
