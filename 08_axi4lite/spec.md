# axil_regs: AXI4-Lite register file

## Purpose

A small bank of 32-bit registers that a CPU (or any AXI4-Lite master) can
write and read over AXI4-Lite, and that user logic can see directly on
`regs_out`. This is the usual way to give software control over a piece of
hardware: control bits, configuration values, a version/ID register.

AXI4-Lite has five independent channels, each with its own valid/ready
handshake:

| Channel | Direction | Carries |
|---------|-----------|---------|
| AW | master -> slave | write address |
| W  | master -> slave | write data + byte strobes |
| B  | slave -> master | write response |
| AR | master -> slave | read address |
| R  | slave -> master | read data + response |

A transfer happens on a rising edge where both `valid` and `ready` are high.

## Block diagram

```
              write side                                   registers
 AW ─valid─►┌──────────────┐ aw_slot                      ┌───────────┐
    ◄ready──│ park address │────────┐                     │ reg 0     │
            └──────────────┘        ▼                     │ reg 1     ├─► regs_out
 W  ─valid─►┌──────────────┐    ┌────────┐  bytes with    │ ...       │
    ◄ready──│ park data +  │───►│ write  │─ strobe = 1 ──►│ reg N-1   │
            │ strobes      │    │ (both  │                └─────┬─────┘
            └──────────────┘    │ parked)│                      │
 B  ◄valid──────────────────────┤ b_valid│                      │
    ─ready─►                    └────────┘                      │
                                                                ▼
              read side                         ┌──────────────────────┐
 AR ─valid─►┌───────────────┐  decode slot ──►  │ reg / ID / 0+SLVERR  │
    ◄ready──│ take address  │────────────────►  └──────────┬───────────┘
            └───────────────┘                              ▼ latched on the AR edge
 R  ◄valid─────────────────────────────────────── r_valid, r_data, r_resp
    ─ready─►

 awready = not aw_parked and not b_valid      (registers only:
 wready  = not w_parked  and not b_valid       no path from any
 arready = not r_valid                         valid input)
```

## Interface

| Generic      | Default | Meaning |
|--------------|---------|---------|
| `G_ADDR_W`   | 5       | Byte address bits. `2**(G_ADDR_W-2)` word slots. Must be ≥ 3. |
| `G_NUM_REGS` | 4       | Read/write registers. Must be < number of slots (one slot is the ID register). |

Data width is fixed at 32 bits (AXI4-Lite allows 32 or 64).

| Port | Dir | Meaning |
|------|-----|---------|
| `s_axi_aclk` | in | Clock. Everything is synchronous to its rising edge. |
| `s_axi_aresetn` | in | Reset, **active low**, sampled on the clock edge. |
| `s_axi_awaddr[G_ADDR_W]`, `s_axi_awprot[3]`, `s_axi_awvalid` | in | Write address channel. `awprot` is ignored. |
| `s_axi_awready` | out | |
| `s_axi_wdata[32]`, `s_axi_wstrb[4]`, `s_axi_wvalid` | in | Write data channel. `wstrb(b)` = write byte `b`. |
| `s_axi_wready` | out | |
| `s_axi_bresp[2]`, `s_axi_bvalid` | out | Write response: `00` OKAY, `10` SLVERR. |
| `s_axi_bready` | in | |
| `s_axi_araddr[G_ADDR_W]`, `s_axi_arprot[3]`, `s_axi_arvalid` | in | Read address channel. `arprot` is ignored. |
| `s_axi_arready` | out | |
| `s_axi_rdata[32]`, `s_axi_rresp[2]`, `s_axi_rvalid` | out | Read data channel. |
| `s_axi_rready` | in | |
| `regs_out[32*G_NUM_REGS]` | out | Register `i` is bits `32*i+31 .. 32*i`. |

### Address map

Slot = byte address / 4 (the two lowest address bits are ignored).

| Slot | Default byte address | Read | Write |
|------|---------------------|------|-------|
| 0 .. `G_NUM_REGS`-1 | 0x00 .. 0x0C | value, OKAY | bytes with strobe = 1, OKAY |
| `G_NUM_REGS` | 0x10 | `ID_VALUE` = 0xA11E0008, OKAY | ignored, **SLVERR** |
| higher (unmapped) | 0x14 .. 0x1C | 0, **SLVERR** | ignored, **SLVERR** |

## Guarantees

1. **AXI handshake rules, slave side.** `bvalid`/`rvalid` stay high until
   `bready`/`rready`, and `bresp`/`rdata`/`rresp` do not change meanwhile.
   Both are low after reset.
2. **AW and W in any order.** AW before W, W before AW, or both on the same
   edge all work. The write happens only after **both** have been taken.
3. **No answer without a question.** No B response before both the AW and W
   handshakes, no R response before an AR handshake.
4. **One write and one read in flight.** After an AW (or W) handshake the
   slave refuses the next AW (or W) until the master has taken the B
   response. After an AR handshake it refuses the next AR until R is taken.
5. **WSTRB.** Only bytes whose strobe bit is 1 change. `wstrb = 0000` is a
   legal write that changes nothing (OKAY).
6. **Read data** is the register value at the AR handshake edge.
7. **Write timing.** The register (and `regs_out`) changes on the same edge
   that raises `bvalid`. So a read whose AR handshake comes after `bvalid`
   went high sees the new value. AXI itself gives no ordering between the
   read and write channels; a master that needs it waits for B first.
8. **Errors.** Writes to the ID register or to unmapped slots change nothing
   and answer SLVERR. Reads of unmapped slots answer 0 + SLVERR.
9. **Reset** clears all registers to 0 and drops any transfer in flight.

## Constraints on the user (the master)

- Follow AXI: keep `valid` and the payload stable until `ready`; keep all
  `valid`s low during reset.
- Hold `s_axi_aresetn` low for at least one clock edge.
- Performance is **not** a goal: a write takes at least 3 cycles
  (handshakes, write + bvalid, B handshake) and a read at least 2. Fine for
  configuration registers; a high-throughput slave would accept the next
  request while the previous response is still waiting.

## Design decisions

- **Active-low reset.** Every other drill uses `rst` (active high). AXI
  names its reset ARESETn and defines it active low; interconnects, IP
  packagers and verification IP all expect that. Matching the standard
  matters more here than matching the other drills. It is still
  synchronous (sampled on the edge), which AXI allows.
- **Ready from registers only.** `awready = not aw_done and not b_valid`
  etc. There is no combinational path from any `valid` to any `ready`, so
  this slave can never close a combinational loop with a master whose valid
  depends on ready, and timing stays simple. The price is the extra cycle
  (latency) mentioned above.
- **Ready high before valid.** AXI allows a slave to raise ready before
  valid arrives. We do, so an idle slave takes a request on the first edge.
- **Park AW and W separately.** Two small "parking" registers
  (`aw_done`/`aw_slot` and `w_done`/`w_data`/`w_strb`) make the channel
  order irrelevant. The write itself happens one edge after both are parked,
  which keeps the logic in four short, independent steps.
- **SLVERR, not DECERR.** DECERR means "no slave at this address" and is
  normally produced by the interconnect. Here the address did reach this
  slave; the slave just has nothing writable there. That is a slave error.
- **The two byte-offset bits are ignored.** AXI4-Lite transfers are always a
  full bus word; the strobes pick the bytes.
- **`awprot`/`arprot` ignored.** No secure/privileged registers here.

## Verification plan

| What | How |
|------|-----|
| AXI rules, slave side (holds, stable payload, no early B/R, one outstanding) | Formal **proof** (k-induction, unbounded) + both testbenches' monitors |
| Write then read returns the written bytes (WSTRB), decode, ID, SLVERR | Formal proof for an arbitrary slot (`anyconst`); reference model in both testbenches |
| `regs_out` = register contents | Formal proof; checked every cycle in both testbenches |
| AW/W orders, backpressure on B and R, partial/empty strobes, SLVERR, ID read | Formal covers; coverage asserts in both testbenches |
| Reset in the middle of traffic | Both testbenches (reset while a write is parked and a read response waits) |
| Two register maps | 5/4 (8 slots: 4 r/w, ID, 3 unmapped) and 4/3 (4 slots: 3 r/w, ID) |
| The tests can fail | Planted bugs (see README) |

### Formal setup (`formal/`)

- `axil_regs_props.psl` is a PSL **vunit** bound to `axil_regs(rtl)`. GHDL
  inserts it into the architecture, so it sees internal signals without any
  change to the RTL (VHDL has no hierarchical references).
- **Assumptions** (master follows AXI): start in reset; no valid during reset;
  valid stays high and the payload stable until ready. `bready`/`rready` are
  unconstrained.
- **Arbitrary slot:** `f_slot` has the `anyconst` attribute: the solver may
  pick any slot, so the functional proof covers all slots while the checker
  keeps a shadow of only one register.
- **Why helper asserts are needed:** k-induction must also rule out states
  that cannot be reached. Without the six `assert_h_*` lines the proof fails
  for every depth tried (8, 20, 40): the solver starts in a state where the
  slave has parked an AW whose slot differs from the checker's record, and
  since the master may delay W forever, no depth is long enough to reach a
  contradiction. Linking the checker to the parked registers makes the
  properties 1-inductive (the proof passes with `depth 1`; we use 8).
  (For comparison: the `abc pdr` engine, which searches for such invariants
  by itself, proves the version without helpers in about 5 s. We keep
  k-induction + helpers because the helpers document how the design works.)
