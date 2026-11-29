# digital-design-drills

Small, self-contained digital design exercises, built one at a time on the way
to writing my own RISC-V core. Each drill goes through the same steps:

`spec.md` → `rtl/` → `tb/` (cocotb) → `formal/` (SymbiYosys) → `fpga/` → `README.md`

All RTL is VHDL-2008. The tools are all open source: GHDL, Yosys with the
ghdl plugin, SymbiYosys and cocotb.

| # | Drill | Status |
|---|-------|--------|
| 01 | [CDC synchronizer library](01_cdc_sync/) | in progress |
| 02 | [Async FIFO](02_async_fifo/) | in progress |
| 03 | Sync FIFO + skid buffer | planned |
| 04 | UART | planned |
| 05 | ALU / register file | planned |
| 06 | Multiplier / divider | planned |
| 07 | Arbiter | planned |
| 08 | AXI4-Lite slave + formal | planned |
| 09 | Cache | planned |

## Setup

You need [OSS CAD Suite](https://github.com/YosysHQ/oss-cad-suite-build)
(GHDL, Yosys + ghdl plugin, SymbiYosys, solvers) and Python 3.10 or newer.

```sh
export OSS_CAD_SUITE=/path/to/oss-cad-suite   # folder that contains bin/
source env.sh                                 # puts the tools on PATH, activates .venv
python3 -m venv .venv && . .venv/bin/activate # first time only
pip install -r requirements.txt               # first time only

make sim      # all cocotb testbenches
make formal   # all SymbiYosys proofs
```
