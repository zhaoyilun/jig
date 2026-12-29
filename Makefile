# Jig Pure Self-Hosted Makefile (L1 Zero-Zig & L2 Zero-CC QBE Toolchain)

CC ?= cc

.PHONY: pure-jig test-pure-jig clean-build

pure-jig:
	sh scripts/build_pure_jig.sh

test-pure-jig:
	python3 tools/test_pure_jig.py

clean-build:
	rm -rf build/jig build/jig-stage1 build/jig-stage2* build/jig-stage3*
