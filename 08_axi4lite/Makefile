.PHONY: sim formal clean
sim:
	$(MAKE) -C tb

# k-induction proof + cover traces (SymbiYosys, ghdl plugin)
formal:
	cd formal && sby -f axil_regs.sby

clean:
	$(MAKE) -C tb clean
	rm -rf formal/axil_regs formal/axil_regs_prove formal/axil_regs_cover
