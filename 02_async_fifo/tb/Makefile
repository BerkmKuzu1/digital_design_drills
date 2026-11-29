# async_fifo tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbench, then cocotb tests
#   make vhdl     -> only the plain VHDL testbench
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# Every test runs twice:
#   rtl   = the real sync_2ff (all pointer bits arrive on the same edge)
#   model = sync_2ff_model.vhd (a bit that changed right before the edge
#           randomly arrives one edge later, like real hardware)

SYNC_RTL   := ../../01_cdc_sync/sync_2ff/rtl/sync_2ff.vhd
SYNC_MODEL := ../../01_cdc_sync/sync_2ff/tb/sync_2ff_model.vhd
RTL        := ../rtl/async_fifo.vhd

.PHONY: sim vhdl vhdl-rtl vhdl-model cocotb clean
sim: vhdl cocotb

vhdl: vhdl-rtl vhdl-model

# $(1) = name, $(2) = sync_2ff source file
define run_vhdl
	mkdir -p sim_build/vhdl_$(1)
	ghdl -a --std=08 --workdir=sim_build/vhdl_$(1) $(2) $(RTL) tb_async_fifo.vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl_$(1) -o sim_build/vhdl_$(1)/tb tb_async_fifo
	@echo "--- $(1): write faster than read"
	sim_build/vhdl_$(1)/tb -gG_WR_PERIOD_PS=10000 -gG_RD_PERIOD_PS=13700
	@echo "--- $(1): read faster than write"
	sim_build/vhdl_$(1)/tb -gG_WR_PERIOD_PS=13700 -gG_RD_PERIOD_PS=10000
endef

vhdl-rtl:
	$(call run_vhdl,rtl,$(SYNC_RTL))

vhdl-model:
	$(call run_vhdl,model,$(SYNC_MODEL))

cocotb:
	python3 -m pytest -v test_async_fifo.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
