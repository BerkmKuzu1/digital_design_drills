# alu + regfile tests. Run from this folder after `source env.sh` in the repo root.
#   make                -> VHDL testbenches, then cocotb tests
#   make vhdl           -> only the plain VHDL testbenches
#   make cocotb         -> only the cocotb tests
#   make vhdl SEED=7    -> other random vectors in the VHDL testbenches
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# cocotb picks a new random seed on every run (printed in the log).

ALU_RTL := ../rtl/alu_pkg.vhd ../rtl/alu.vhd
RF_RTL  := ../rtl/regfile.vhd
SEED    ?= 1

.PHONY: sim vhdl vhdl-alu vhdl-regfile cocotb clean
sim: vhdl cocotb

vhdl: vhdl-alu vhdl-regfile

# $(1) = testbench name, $(2) = RTL files
define run_vhdl
	mkdir -p sim_build/vhdl_$(1)
	ghdl -a --std=08 --workdir=sim_build/vhdl_$(1) $(2) tb_$(1).vhd
	ghdl -e --std=08 --workdir=sim_build/vhdl_$(1) -o sim_build/vhdl_$(1)/tb tb_$(1)
	sim_build/vhdl_$(1)/tb -gG_SEED=$(SEED) --ieee-asserts=disable-at-0
endef

vhdl-alu:
	$(call run_vhdl,alu,$(ALU_RTL))

vhdl-regfile:
	$(call run_vhdl,regfile,$(RF_RTL))

cocotb:
	python3 -m pytest -v test_alu.py test_regfile.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
