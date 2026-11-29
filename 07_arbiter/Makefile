.PHONY: sim formal clean
sim:
	$(MAKE) -C tb

# Proves arb_rr for G_N = 2, 3, 4, 5, 8 and runs the cover task (formal/arb_rr.sby).
formal:
	cd formal && sby -f arb_rr.sby

clean:
	$(MAKE) -C tb clean
	rm -rf formal/arb_rr/ formal/arb_rr_*/
