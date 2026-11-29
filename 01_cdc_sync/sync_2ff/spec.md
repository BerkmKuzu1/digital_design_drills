# sync_2ff: single-bit level synchronizer

## Purpose

Bring a single, slowly changing **level** signal from any clock domain (or an
asynchronous input pin) into the `clk_dst` domain. It is the basic part that
`pulse_sync`, `handshake_sync` and `reset_sync` are built from.

## Interface

| Generic      | Type      | Default | Meaning |
|--------------|-----------|---------|---------|
| `G_STAGES`   | positive  | 2       | Number of flip-flops in the chain. Must be ≥ 2. |
| `G_INIT`     | std_logic | `'0'`   | Power-up / initial value of every stage. |

| Port       | Dir | Width | Domain     | Meaning |
|------------|-----|-------|------------|---------|
| `clk_dst`  | in  | 1     | dst        | Destination clock. |
| `d_async`  | in  | 1     | src / none | Input. It is asynchronous to `clk_dst`. |
| `q`        | out | 1     | dst        | Synchronized output. |

## Guarantees

1. `q` only changes on a rising edge of `clk_dst`.
2. **Latency:** after `d_async` changes and then holds its value, `q` shows
   the new value `G_STAGES` or `G_STAGES + 1` `clk_dst` edges later. The extra
   edge happens when the first flop goes metastable and settles to the old
   value.
3. **No lost levels:** if `d_async` holds a value for at least
   `1 clk_dst period + t_setup + t_hold`, `q` eventually shows that value.
4. `q` never shows a value that `d_async` never had. On a single wire this is
   automatic.

## What it does *not* guarantee

- A pulse shorter than one `clk_dst` period can be lost (use `pulse_sync`).
- Several `sync_2ff` instances side by side **do not** keep a bus coherent.
  Each bit can settle on a different edge, so the destination can see a value
  that was never sent (use `handshake_sync` or Gray coding).
  `tb/test_bus_skew.py` demonstrates this failure.

## Constraints on the user

- `d_async` must come **straight from a flip-flop** in the source domain. Any
  combinational logic in front of it can glitch, and the synchronizer can
  capture the glitch.
- Mark every stage with `ASYNC_REG = "TRUE"` so Vivado places the stages close
  together and does not replicate them or move logic into the chain.
- The timing path into stage 1 is a false path for normal timing analysis. It
  should still have a bound: use `set_max_delay -datapath_only <T_src>` on
  `d_async → stage[0]`. The bound keeps the routing delay small, so a future
  multi-bit use (Gray codes) does not get extra skew.

## Design decisions

- **No reset.** The chain only copies its input, so after `G_STAGES` clocks
  `q` shows the real input whatever the start value was. `G_INIT` sets the
  FPGA power-up value.
- **Metastability model lives in the testbench, not in the RTL.**
  `tb/sync_2ff_model.vhd` is a drop-in replacement for `rtl/sync_2ff.vhd`
  (same entity). When `d_async` changed less than 2 ns before a `clk_dst`
  edge, the first stage randomly captures the old or the new value, which
  gives the real `G_STAGES` / `G_STAGES + 1` latency jitter. Only changes
  close to the edge are affected, as in real hardware. Designs that use
  `sync_2ff` (like the async FIFO) compile this file instead of the RTL to
  be tested against it. The RTL stays a plain chain.
