DRILLS := 01_cdc_sync

.PHONY: sim formal all clean
all: sim formal

sim formal clean:
	@set -e; for d in $(DRILLS); do $(MAKE) -C $$d $@; done
