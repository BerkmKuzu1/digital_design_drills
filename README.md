# digital-design-drills

Small, self-contained digital design exercises, built one at a time on the way
to writing my own RISC-V core. Each drill goes through the same steps:

`spec.md` → `rtl/` → `tb/` (VHDL + cocotb) → `formal/` (SymbiYosys) → `fpga/` → `README.md`

All RTL is VHDL-2008. The tools are all open source: GHDL, Yosys with the
ghdl plugin, SymbiYosys and cocotb. Every testbench is self-checking, and
each drill's tests were checked against deliberately planted bugs.

| # | Drill | Simulation | Formal | On FPGA |
|---|-------|------------|--------|---------|
| 01 | [CDC synchronizers](01_cdc_sync/) (`sync_2ff` done; pulse, handshake, reset to do) | cocotb | – | not yet |
| 02 | [Async FIFO](02_async_fifo/) | VHDL + cocotb, metastability model | – | not yet |
| 03 | [Sync FIFO + skid buffer](03_sync_fifo/) | VHDL + cocotb | – | not yet |
| 04 | [UART](04_uart/) | VHDL + cocotb | – | not yet |
| 05 | [ALU / register file](05_alu_regfile/) (RV32I) | VHDL + cocotb | x0 always 0 | not yet |
| 06 | [Multiplier / divider](06_mul_div/) (RV32M) | VHDL + cocotb | – | not yet |
| 07 | [Arbiter](07_arbiter/) (fixed + round-robin) | VHDL + cocotb | fairness proof | not yet |
| 08 | [AXI4-Lite slave](08_axi4lite/) | VHDL + cocotb | AXI protocol proof | not yet |
| 09 | [Cache](09_cache/) (direct-mapped, write-through) | VHDL + cocotb | – | not yet |

## Setup

You need [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build)
(GHDL, Yosys + ghdl plugin, SymbiYosys, solvers) and Python 3.10 or newer.

```sh
export OSS_CAD_SUITE=/path/to/oss-cad-suite   # folder that contains bin/
source env.sh                                 # puts the tools on PATH, activates .venv
python3 -m venv .venv && . .venv/bin/activate # first time only
pip install -r requirements.txt               # first time only

make sim      # all VHDL and cocotb testbenches
make formal   # all SymbiYosys proofs

make -C 07_arbiter sim   # or just one drill
```
