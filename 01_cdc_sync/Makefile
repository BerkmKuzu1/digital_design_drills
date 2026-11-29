# Each module has tb/Makefile (cocotb) and formal/*.sby (SymbiYosys).
# Add a module to MODULES once its tb/ and formal/ exist.
MODULES := sync_2ff

.PHONY: sim formal clean
sim:
	@set -e; for m in $(MODULES); do $(MAKE) -C $$m/tb; done

formal:
	@set -e; for m in $(MODULES); do \
	    for f in $$m/formal/*.sby; do [ -e "$$f" ] || continue; \
	        (cd $$m/formal && sby -f $$(basename $$f)); done; \
	done

clean:
	@for m in $(MODULES); do $(MAKE) -C $$m/tb clean 2>/dev/null; \
	    find $$m/formal -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +; done; true
