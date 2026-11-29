# uart tests. Run from this folder after `source env.sh` in the repo root.
#   make          -> VHDL testbenches, then cocotb tests
#   make vhdl     -> only the plain VHDL testbenches
#   make cocotb   -> only the cocotb tests
#   make cocotb WAVES=1 -> also save waveforms in sim_build/
#
# uart_rx uses sync_2ff from drill 01 (compiled from there, not copied).
# The receiver tests run twice:
#   rtl   = the real sync_2ff
#   model = sync_2ff_model.vhd (an rx edge right before a clock edge randomly
#           arrives one clock later, like a metastable flip-flop)

SYNC_RTL   := ../../01_cdc_sync/sync_2ff/rtl/sync_2ff.vhd
SYNC_MODEL := ../../01_cdc_sync/sync_2ff/tb/sync_2ff_model.vhd
RTL        := ../rtl/uart_tx.vhd ../rtl/uart_rx.vhd ../rtl/uart_loopback.vhd
TBS        := tb_uart_tx.vhd tb_uart_rx.vhd tb_uart_loopback.vhd

.PHONY: sim vhdl vhdl-rtl vhdl-model vhdl-baud-check cocotb clean
sim: vhdl cocotb

vhdl: vhdl-rtl vhdl-model vhdl-baud-check

# $(1) = name, $(2) = sync_2ff source file
define build_vhdl
	mkdir -p sim_build/vhdl_$(1)
	ghdl -a --std=08 --workdir=sim_build/vhdl_$(1) $(2) $(RTL) $(TBS)
	ghdl -e --std=08 --workdir=sim_build/vhdl_$(1) -o sim_build/vhdl_$(1)/tb_uart_tx tb_uart_tx
	ghdl -e --std=08 --workdir=sim_build/vhdl_$(1) -o sim_build/vhdl_$(1)/tb_uart_rx tb_uart_rx
	ghdl -e --std=08 --workdir=sim_build/vhdl_$(1) -o sim_build/vhdl_$(1)/tb_uart_loopback tb_uart_loopback
endef

# Generics for the small, fast configurations: 50 MHz clock and
#   1 Mbaud   -> 50 clocks per bit, exact
#   5 Mbaud   -> 10 clocks per bit, exact (few clocks per bit: hardest for rx)
#   921600    -> 54 clocks per bit, -0.47 % rounding error
# and the default 100 MHz / 115200 (868 clocks per bit) with few bytes.
CFG_1M   := -gG_CLK_HZ=50000000 -gG_BAUD=1000000
CFG_5M   := -gG_CLK_HZ=50000000 -gG_BAUD=5000000
CFG_921K := -gG_CLK_HZ=50000000 -gG_BAUD=921600
CFG_DEF  := -gG_CLK_HZ=100000000 -gG_BAUD=115200

vhdl-rtl:
	$(call build_vhdl,rtl,$(SYNC_RTL))
	sim_build/vhdl_rtl/tb_uart_tx $(CFG_1M)
	sim_build/vhdl_rtl/tb_uart_tx $(CFG_5M)
	sim_build/vhdl_rtl/tb_uart_tx $(CFG_921K)
	sim_build/vhdl_rtl/tb_uart_tx $(CFG_DEF) -gG_N_BYTES=10
	sim_build/vhdl_rtl/tb_uart_rx $(CFG_1M)
	sim_build/vhdl_rtl/tb_uart_rx $(CFG_5M)
	sim_build/vhdl_rtl/tb_uart_rx $(CFG_921K)
	sim_build/vhdl_rtl/tb_uart_rx $(CFG_DEF) -gG_N_BYTES=3
	sim_build/vhdl_rtl/tb_uart_loopback $(CFG_1M)
	sim_build/vhdl_rtl/tb_uart_loopback $(CFG_5M)
	sim_build/vhdl_rtl/tb_uart_loopback $(CFG_DEF) -gG_N_BYTES=10

vhdl-model:
	$(call build_vhdl,model,$(SYNC_MODEL))
	sim_build/vhdl_model/tb_uart_rx $(CFG_1M)
	sim_build/vhdl_model/tb_uart_rx $(CFG_5M)
	sim_build/vhdl_model/tb_uart_loopback $(CFG_1M)

# The elaboration check must REJECT a clock / baud pair with too much
# rounding error: 10 MHz / 3 Mbaud = 3.33 -> 3 clocks per bit, -10 %.
# The run below is expected to stop with "baud rate error is 2 % or more".
vhdl-baud-check: vhdl-rtl
	@echo "--- expected failure: 10 MHz / 3 Mbaud must be rejected"
	@if sim_build/vhdl_rtl/tb_uart_tx -gG_CLK_HZ=10000000 -gG_BAUD=3000000 2>&1 \
	        | grep -q "baud rate error is 2 % or more"; then \
	    echo "PASS: bad G_CLK_HZ / G_BAUD rejected at elaboration"; \
	else \
	    echo "FAIL: bad G_CLK_HZ / G_BAUD was not rejected"; exit 1; \
	fi

cocotb:
	python3 -m pytest -v test_uart_tx.py test_uart_rx.py test_uart_loopback.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache *.o e~*.o
