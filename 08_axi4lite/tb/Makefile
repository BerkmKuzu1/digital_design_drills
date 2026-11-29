# axil_regs tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbench, then cocotb tests
#   make vhdl     -> only the plain VHDL testbench
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# Two register maps are tested:
#   G_ADDR_W=5, G_NUM_REGS=4: 8 slots = 4 r/w + ID + 3 unmapped
#   G_ADDR_W=4, G_NUM_REGS=3: 4 slots = 3 r/w + ID (no unmapped slot)

RTL := ../rtl/axil_regs.vhd

.PHONY: sim vhdl cocotb clean
sim: vhdl cocotb

vhdl:
	mkdir -p sim_build/vhdl
	ghdl -a --std=08 --workdir=sim_build/vhdl $(RTL) tb_axil_regs.vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl -o sim_build/vhdl/tb tb_axil_regs
	@echo "--- 8 slots: 4 r/w, ID, 3 unmapped"
	sim_build/vhdl/tb -gG_ADDR_W=5 -gG_NUM_REGS=4 -gG_SEED=1
	@echo "--- 8 slots, other seed"
	sim_build/vhdl/tb -gG_ADDR_W=5 -gG_NUM_REGS=4 -gG_SEED=7
	@echo "--- 4 slots: 3 r/w, ID"
	sim_build/vhdl/tb -gG_ADDR_W=4 -gG_NUM_REGS=3 -gG_SEED=3

cocotb:
	python3 -m pytest -v test_axil_regs.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
