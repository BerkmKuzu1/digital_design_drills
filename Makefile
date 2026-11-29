DRILLS := 01_cdc_sync 02_async_fifo 03_sync_fifo 04_uart 05_alu_regfile \
          06_mul_div 07_arbiter 08_axi4lite 09_cache

.PHONY: sim formal all clean
all: sim formal

sim formal clean:
	@set -e; for d in $(DRILLS); do $(MAKE) -C $$d $@; done
