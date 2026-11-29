# muldiv tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbench, then cocotb tests
#   make vhdl     -> only the plain VHDL testbench
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# The VHDL testbench runs twice with different random seeds.

RTL := ../rtl/muldiv_pkg.vhd ../rtl/multiplier.vhd ../rtl/divider.vhd ../rtl/muldiv.vhd

.PHONY: sim vhdl cocotb clean
sim: vhdl cocotb

vhdl:
	mkdir -p sim_build/vhdl
	ghdl -a --std=08 --workdir=sim_build/vhdl $(RTL) tb_muldiv.vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl -o sim_build/vhdl/tb tb_muldiv
	@echo "--- seed 1"
	sim_build/vhdl/tb -gG_SEED=1
	@echo "--- seed 12345"
	sim_build/vhdl/tb -gG_SEED=12345

cocotb:
	python3 -m pytest -v test_muldiv.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
