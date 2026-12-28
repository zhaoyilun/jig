#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH"

echo "=== [1/5] Checking toolchains (zig 0.13.0, cc, qbe, z3) ==="
command -v cc >/dev/null 2>&1 || { echo "ERROR: cc (gcc/clang) not found in PATH"; exit 1; }

# Stage 0 & reference --backend=zig require Zig 0.13.0.
# Cache a local copy in ~/.local/zig-0.13.0 without touching system zig (e.g. 0.17.1).
ZIG_VER="$(zig version 2>/dev/null || echo none)"
if [[ "$ZIG_VER" != 0.13.* ]]; then
    ZIG013_DIR="$HOME/.local/zig-0.13.0"
    if [ ! -x "$ZIG013_DIR/zig" ]; then
        echo "Host zig is $ZIG_VER; fetching Zig 0.13.0 into $ZIG013_DIR (non-destructive)..."
        mkdir -p "$HOME/.local"
        TMP_ZIG="$(mktemp -d)"
        if curl -fL --progress-bar --connect-timeout 15 --speed-limit 30000 --speed-time 15 \
            https://ziglang.org/download/0.13.0/zig-linux-x86_64-0.13.0.tar.xz -o "$TMP_ZIG/zig.tar.xz"; then
            tar -xJf "$TMP_ZIG/zig.tar.xz" -C "$TMP_ZIG"
            rm -rf "$ZIG013_DIR"
            mv "$TMP_ZIG/zig-linux-x86_64-0.13.0" "$ZIG013_DIR"
        else
            echo "ziglang.org slow/unreachable; falling back to pip ziglang==0.13.0.post1 ..."
            rm -rf "$ZIG013_DIR"
            python3 -m pip install --no-deps --target "$ZIG013_DIR/py" ziglang==0.13.0.post1
            ln -sf "$ZIG013_DIR/py/ziglang/zig" "$ZIG013_DIR/zig"
        fi
        rm -rf "$TMP_ZIG"
    fi
    export PATH="$ZIG013_DIR:$PATH"
    ZIG_VER="$(zig version)"
fi

Z3_BIN="$(type -P z3 || true)"
if [ -z "$Z3_BIN" ]; then
    echo "z3 not found in PATH; installing z3 via apt (ignoring broken third-party sources.list.d)..."
    sudo apt-get update -qq -o Dir::Etc::sourcelist="sources.list" -o Dir::Etc::sourceparts="-" -o APT::Get::List-Cleanup="0" || true
    sudo apt-get install -y z3
    Z3_BIN="$(type -P z3)"
fi

QBE_BIN="$(type -P qbe || true)"
if [ -z "$QBE_BIN" ]; then
    echo "qbe not found in PATH; building qbe 1.2 into ~/.local/bin/qbe ..."
    mkdir -p "$HOME/.local/bin"
    TMP_QBE="$(mktemp -d)"
    curl -fsSL https://c9x.me/compile/release/qbe-1.2.tar.xz -o "$TMP_QBE/qbe.tar.xz"
    tar -xJf "$TMP_QBE/qbe.tar.xz" -C "$TMP_QBE"
    make -C "$TMP_QBE/qbe-1.2" -j"$(nproc)"
    cp "$TMP_QBE/qbe-1.2/qbe" "$HOME/.local/bin/qbe"
    rm -rf "$TMP_QBE"
    QBE_BIN="$HOME/.local/bin/qbe"
fi

echo "Toolchains OK: zig=$ZIG_VER ($(type -P zig)), qbe=$QBE_BIN, z3=$Z3_BIN"

echo "=== [2/5] Building & testing Stage 0 (zig build && zig build test) ==="
zig build
zig build test

echo "=== [3/5] Running Route B true 3-stage bootstrap (c11 + qbe) ==="
python3 -u tools/bootstrap_verify.py --backends=c11,qbe

echo "=== [4/5] Running proof-elision & full 186-test golden suite ==="
python3 tools/bench_proof_elision.py
python3 tools/golden_runner.py

echo "=== [5/5] ALL GATES PASSED — git status ==="
git status --short
