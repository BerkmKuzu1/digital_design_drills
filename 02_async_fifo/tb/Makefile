# async_fifo tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbench, then cocotb tests
#   make vhdl     -> only the plain VHDL testbench (two clock ratios)
#   make cocotb   -> only the cocotb tests (four clock ratios)
#   make cocotb WAVES=1 -> also save waveforms in sim_build/

SYNC_2FF := ../../01_cdc_sync/sync_2ff/rtl/sync_2ff.vhd
RTL      := ../rtl/async_fifo.vhd
WORK     := sim_build/vhdl
TB_EXE   := $(WORK)/tb_async_fifo

.PHONY: sim vhdl cocotb clean
sim: vhdl cocotb

vhdl:
	mkdir -p $(WORK)
	ghdl -a --std=08 --workdir=$(WORK) $(SYNC_2FF) $(RTL) tb_async_fifo.vhd
	ghdl -e --std=08 --workdir=$(WORK) -o $(TB_EXE) tb_async_fifo
	@echo "--- write faster than read"
	$(TB_EXE) -gG_WR_PERIOD_PS=10000 -gG_RD_PERIOD_PS=13700
	@echo "--- read faster than write"
	$(TB_EXE) -gG_WR_PERIOD_PS=13700 -gG_RD_PERIOD_PS=10000

cocotb:
	python3 -m pytest -v test_async_fifo.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
