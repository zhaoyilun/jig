#!/usr/bin/env bash
set -euo pipefail

# Reproducible standalone C99 QBE installer (Spec 09 §4.1, T24.1).
# Builds QBE into ${PREFIX:-$HOME/.local}/bin/qbe with zero external dependencies.

PREFIX="${PREFIX:-$HOME/.local}"
QBE_VER="${QBE_VER:-1.2}"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "Downloading QBE $QBE_VER ..."
if command -v curl >/dev/null 2>&1; then
    curl -fsSL "https://c9x.me/compile/release/qbe-${QBE_VER}.tar.xz" -o "$WORKDIR/qbe.tar.xz"
else
    wget -qO "$WORKDIR/qbe.tar.xz" "https://c9x.me/compile/release/qbe-${QBE_VER}.tar.xz"
fi
tar -xJf "$WORKDIR/qbe.tar.xz" -C "$WORKDIR"
make -C "$WORKDIR/qbe-${QBE_VER}" -j"$(nproc)"
mkdir -p "$PREFIX/bin"
install -m 0755 "$WORKDIR/qbe-${QBE_VER}/qbe" "$PREFIX/bin/qbe"
echo "Installed: $PREFIX/bin/qbe"
