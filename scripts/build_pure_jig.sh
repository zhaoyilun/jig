#!/usr/bin/env sh
# Build Pure Jig (L1 Zero-Zig self-hosted compiler) from bootstrap/jig-seed.c
# Requires ONLY a C11 compiler (`cc`) for stage1 seed; ZERO Zig dependency.
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"

mkdir -p build
rm -f build/jig-stage2 build/jig-stage3 build/jig-stage2.c build/jig-stage3.c
CC="${CC:-cc}"

echo "[pure-jig] Stage 0 (seed) -> Stage 1 (ZERO Zig): compiling bootstrap/jig-seed.c ..."
"$CC" -O2 -std=c11 -fwrapv -fno-ident -frandom-seed=jig -Wl,--build-id=none \
    -Wno-unused-variable -Wno-unused-function \
    -o build/jig-stage1 bootstrap/jig-seed.c runtime/jig_os.c -lpthread -lm

echo "[pure-jig] Stage 1 -> Stage 2 (self-hosted): compiling selfhost/src/main.jig ..."
./build/jig-stage1 build --backend=c11 -o build/jig-stage2 selfhost/src/main.jig

echo "[pure-jig] Stage 2 -> Stage 3 (fixed-point): compiling selfhost/src/main.jig ..."
./build/jig-stage2 build --backend=c11 -o build/jig-stage3 selfhost/src/main.jig

cmp -s build/jig-stage2.c build/jig-stage3.c
cmp -s build/jig-stage2 build/jig-stage3
cp build/jig-stage2 build/jig
chmod +x build/jig

SIZE="$(wc -c < build/jig | tr -d ' ')"
echo "[pure-jig] PASS: stage2 == stage3 bit-identical! Installed build/jig (${SIZE} bytes, ZERO Zig)"
