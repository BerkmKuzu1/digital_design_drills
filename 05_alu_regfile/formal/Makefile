# regfile formal check. Run from this folder after `source env.sh` in the repo root.
#   make        -> prove (x0 reads 0) and cover
#   make clean  -> remove the SymbiYosys output folders

.PHONY: formal clean
formal:
	sby -f regfile_x0.sby

clean:
	rm -rf regfile_x0 regfile_x0_prove regfile_x0_cover
