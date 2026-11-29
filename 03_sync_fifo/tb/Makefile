# sync_fifo + skid_buffer tests. Run from this folder after `source env.sh`
# in the repo root.
#   make              -> VHDL testbenches, then cocotb tests
#   make vhdl         -> only the plain VHDL testbenches
#   make cocotb       -> only the cocotb tests
#   make vhdl-fifo / vhdl-skid / cocotb-fifo / cocotb-skid -> one block only
#   make cocotb WAVES=1 -> also save waveforms in sim_build/

FIFO_RTL := ../rtl/sync_fifo.vhd
SKID_RTL := ../rtl/skid_buffer.vhd

.PHONY: sim vhdl vhdl-fifo vhdl-skid cocotb cocotb-fifo cocotb-skid clean
sim: vhdl cocotb

vhdl: vhdl-fifo vhdl-skid

vhdl-fifo:
	mkdir -p sim_build/vhdl_fifo
	ghdl -a --std=08 --workdir=sim_build/vhdl_fifo $(FIFO_RTL) tb_sync_fifo.vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl_fifo -o sim_build/vhdl_fifo/tb tb_sync_fifo
	@echo "--- sync_fifo: depth 8"
	sim_build/vhdl_fifo/tb -gG_ADDR_W=3 -gG_SEED=1
	@echo "--- sync_fifo: depth 2 (smallest)"
	sim_build/vhdl_fifo/tb -gG_ADDR_W=1 -gG_SEED=2
	@echo "--- sync_fifo: depth 16"
	sim_build/vhdl_fifo/tb -gG_ADDR_W=4 -gG_SEED=3

vhdl-skid:
	mkdir -p sim_build/vhdl_skid
	ghdl -a --std=08 --workdir=sim_build/vhdl_skid $(SKID_RTL) tb_skid_buffer.vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl_skid -o sim_build/vhdl_skid/tb tb_skid_buffer
	@echo "--- skid_buffer: seed 1"
	sim_build/vhdl_skid/tb -gG_SEED=1
	@echo "--- skid_buffer: seed 2"
	sim_build/vhdl_skid/tb -gG_SEED=2

cocotb: cocotb-fifo cocotb-skid

cocotb-fifo:
	python3 -m pytest -v test_sync_fifo.py

cocotb-skid:
	python3 -m pytest -v test_skid_buffer.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
