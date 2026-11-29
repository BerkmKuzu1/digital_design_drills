# dm_cache tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbench, then cocotb tests
#   make vhdl     -> only the plain VHDL testbench
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# The VHDL testbench runs with a few cache shapes and memory latencies.

RTL := ../rtl/dm_cache.vhd
WORK := sim_build/vhdl

.PHONY: sim vhdl cocotb clean
sim: vhdl cocotb

vhdl:
	mkdir -p $(WORK)
	ghdl -a --std=08 --workdir=$(WORK) $(RTL) tb_dm_cache.vhd
	ghdl -e --std=08 --workdir=$(WORK) -o $(WORK)/tb tb_dm_cache
	@echo "--- 16 lines x 4 words, memory latency 0..3"
	$(WORK)/tb -gG_LINES=16 -gG_WORDS_PER_LINE=4 -gG_MAX_LAT=3 -gG_SEED=1
	@echo "--- 4 lines x 2 words, memory latency 0..1"
	$(WORK)/tb -gG_LINES=4 -gG_WORDS_PER_LINE=2 -gG_MAX_LAT=1 -gG_SEED=2
	@echo "--- 8 lines x 8 words, memory latency 0..6"
	$(WORK)/tb -gG_LINES=8 -gG_WORDS_PER_LINE=8 -gG_MAX_LAT=6 -gG_SEED=3

cocotb:
	python3 -m pytest -v test_dm_cache.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
