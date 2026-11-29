# arbiter tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbenches, then cocotb tests
#   make vhdl     -> only the plain VHDL testbenches
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# Every testbench runs for G_N = 1, 2, 4, 5 (not a power of 2) and 8.

RTL  := ../rtl/arb_fixed.vhd ../rtl/arb_rr.vhd
NS   := 1 2 4 5 8
WORK := sim_build/vhdl

.PHONY: sim vhdl cocotb clean
sim: vhdl cocotb

vhdl:
	mkdir -p $(WORK)
	ghdl -a --std=08 --workdir=$(WORK) $(RTL) tb_arb_fixed.vhd tb_arb_rr.vhd
	ghdl -e --std=08 --workdir=$(WORK) -o $(WORK)/tb_arb_fixed tb_arb_fixed
	ghdl -e --std=08 --workdir=$(WORK) -o $(WORK)/tb_arb_rr tb_arb_rr
	@set -e; for n in $(NS); do \
		echo "--- arb_fixed G_N=$$n"; $(WORK)/tb_arb_fixed -gG_N=$$n; \
	done
	@set -e; for n in $(NS); do \
		echo "--- arb_rr G_N=$$n"; $(WORK)/tb_arb_rr -gG_N=$$n; \
	done

cocotb:
	python3 -m pytest -v test_arb_fixed.py test_arb_rr.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
