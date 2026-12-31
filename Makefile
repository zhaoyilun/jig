# Jig Pure Self-Hosted Makefile (L1 Zero-Zig, L2 Zero-CC QBE, L3 Zero-External-Toolchain Native)

CC ?= cc
JIG_NATIVE ?= build/jig-l3

.PHONY: pure-jig pure-jig-l3 test-pure-jig clean-build

pure-jig:
	sh scripts/build_pure_jig.sh

pure-jig-l3:
	$(JIG_NATIVE) build --backend=native -o build/jig-l3-s2 selfhost/src/main.jig
	build/jig-l3-s2 build --backend=native -o build/jig-l3-s3 selfhost/src/main.jig
	sha256sum build/jig-l3-s2 build/jig-l3-s3

test-pure-jig:
	python3 tools/test_pure_jig.py

clean-build:
	rm -rf build/jig build/jig-stage1 build/jig-stage2* build/jig-stage3* build/jig-l3-s2* build/jig-l3-s3*
