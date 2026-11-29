# Run all sync_2ff tests:   make
# Also save waveforms:      make WAVES=1   (files end up in sim_build/)
.PHONY: sim clean
sim:
	python3 -m pytest -v test_sync_2ff.py

clean:
	rm -rf sim_build __pycache__ .pytest_cache
