#!/usr/bin/env python3
"""
Phase 1 Zero-LLVM Optimization Benchmark: Jig (c11/qbe) vs Handwritten C -O3.

Measures real CPU-bound workloads (millions of iterations so process startup is negligible):
  1. dot_saxpy  — Z3-verified inner loop over 2 disjoint `[]i64` slices (4,096 elems x 20,000 rounds = 81.92M ops)
  2. poly_hash  — Z3-verified pure leaf function + tight byte-slice scan (4,096 bytes x 20,000 rounds = 81.92M bytes)

Compares:
  - gcc -O3 (handwritten C11 with restrict)
  - jig --backend=c11 --opt=safe
  - jig --backend=c11 --opt=proven
  - jig --backend=qbe --opt=proven
"""
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JIG = ROOT / "zig-out" / "bin" / "jig"

DOT_SAXPY_JIG = r"""
spec fn dot_step(dst: []i64, a: []const i64, b: []const i64, scale: i64) -> i64 caps(pure)
    requires dst.len == 4096 && a.len == 4096 && b.len == 4096;
    requires scale >= 1 && scale <= 16;
;

impl fn dot_step(dst: []i64, a: []const i64, b: []const i64, scale: i64) -> i64 caps(pure) {
    var i: usize = 0;
    var acc: i64 = 0;
    while (i < 4096)
        invariant i <= 4096 && dst.len == 4096 && a.len == 4096 && b.len == 4096;
    {
        let av: i64 = a[i];
        let bv: i64 = b[i];
        let prod: i64 = (av *% scale) +% bv;
        dst[i] = prod;
        acc = acc +% prod;
        i = i + 1;
    }
    return acc;
}

impl fn main() -> void caps(io.stdout) {
    var a: [4096]i64 = [0; 4096];
    var b: [4096]i64 = [0; 4096];
    var dst: [4096]i64 = [0; 4096];
    var init_i: usize = 0;
    while (init_i < 4096) {
        a[init_i] = @as(i64, init_i % 97) + 1;
        b[init_i] = @as(i64, init_i % 53) + 3;
        init_i = init_i + 1;
    }
    var r: i64 = 0;
    var total: i64 = 0;
    while (r < 20000) {
        total = total +% dot_step(dst[0..4096], a[0..4096], b[0..4096], 7);
        r = r + 1;
    }
    println_i64(total +% dst[4095]);
}
"""

DOT_SAXPY_C = r"""
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>

static int64_t dot_step(int64_t* restrict dst, const int64_t* restrict a, const int64_t* restrict b, int64_t scale) {
    int64_t acc = 0;
    for (size_t i = 0; i < 4096; i++) {
        int64_t prod = (int64_t)((uint64_t)a[i] * (uint64_t)scale + (uint64_t)b[i]);
        dst[i] = prod;
        acc = (int64_t)((uint64_t)acc + (uint64_t)prod);
    }
    return acc;
}

int main(void) {
    int64_t a[4096], b[4096], dst[4096];
    for (size_t i = 0; i < 4096; i++) {
        a[i] = (int64_t)(i % 97) + 1;
        b[i] = (int64_t)(i % 53) + 3;
        dst[i] = 0;
    }
    int64_t total = 0;
    for (int64_t r = 0; r < 20000; r++) {
        total = (int64_t)((uint64_t)total + (uint64_t)dot_step(dst, a, b, 7));
    }
    printf("%lld\n", (long long)(int64_t)((uint64_t)total + (uint64_t)dst[4095]));
    return 0;
}
"""

POLY_HASH_JIG = r"""
spec fn mix_byte(h: u64, b: u8) -> u64 caps(pure);
impl fn mix_byte(h: u64, b: u8) -> u64 caps(pure) {
    return (h *% 1099511628211) ^ @as(u64, b);
}

spec fn hash_buf(buf: []const u8) -> u64 caps(pure)
    requires buf.len == 4096;
;
impl fn hash_buf(buf: []const u8) -> u64 caps(pure) {
    var i: usize = 0;
    var h: u64 = 14695981039346656037;
    while (i < 4096)
        invariant i <= 4096 && buf.len == 4096;
    {
        h = mix_byte(h, buf[i]);
        i = i + 1;
    }
    return h;
}

impl fn main() -> void caps(io.stdout) {
    var buf: [4096]u8 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) {
        buf[i] = @as(u8, (i * 31 + 17) % 251);
        i = i + 1;
    }
    var r: i64 = 0;
    var acc: u64 = 0;
    while (r < 20000) {
        acc = acc ^ hash_buf(buf[0..4096]);
        r = r + 1;
    }
    println_i64(@as(i64, acc & 9223372036854775807));
}
"""

POLY_HASH_C = r"""
#include <stdint.h>
#include <stdio.h>
#include <stddef.h>

static __attribute__((const)) uint64_t mix_byte(uint64_t h, uint8_t b) {
    return (h * 1099511628211ULL) ^ (uint64_t)b;
}

static __attribute__((pure)) uint64_t hash_buf(const uint8_t* restrict buf) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < 4096; i++) {
        h = mix_byte(h, buf[i]);
    }
    return h;
}

int main(void) {
    uint8_t buf[4096];
    for (size_t i = 0; i < 4096; i++) {
        buf[i] = (uint8_t)((i * 31 + 17) % 251);
    }
    uint64_t acc = 0;
    for (int64_t r = 0; r < 20000; r++) {
        acc ^= hash_buf(buf);
    }
    printf("%lld\n", (long long)(int64_t)(acc & 9223372036854775807ULL));
    return 0;
}
"""


def run_timed(bin_path: Path, runs: int = 5):
    times = []
    out = None
    for _ in range(runs):
        t0 = time.perf_counter()
        res = subprocess.run([str(bin_path)], capture_output=True, text=True)
        t1 = time.perf_counter()
        if res.returncode != 0:
            raise RuntimeError(f"{bin_path.name} failed rc={res.returncode}: {res.stderr}")
        if out is None:
            out = res.stdout.strip()
        elif res.stdout.strip() != out:
            raise RuntimeError(f"non-deterministic stdout for {bin_path.name}")
        times.append((t1 - t0) * 1000.0)
    times.sort()
    return times[len(times) // 2], out


def bench_workload(name: str, jig_src: str, c_src: str, tmpdir: Path):
    jig_file = tmpdir / f"{name}.jig"
    c_file = tmpdir / f"{name}.c"
    jig_file.write_text(jig_src)
    c_file.write_text(c_src)

    c_bin = tmpdir / f"{name}_c_O3"
    subprocess.run(["cc", "-std=c11", "-O3", str(c_file), "-o", str(c_bin)], check=True)
    c_ms, c_out = run_timed(c_bin)

    print(f"\n=== Workload: {name} ===")
    print(f"  {'C11 (-O3 ref)':16s}: {c_ms:7.2f} ms | ratio=1.00x | out={c_out}")

    configs = [
        ("jig c11-safe", ["--backend=c11", "--opt=safe"]),
        ("jig c11-proven", ["--backend=c11", "--opt=proven"]),
        ("jig qbe-proven", ["--backend=qbe", "--opt=proven"]),
    ]
    for label, flags in configs:
        b = tmpdir / f"{name}_{label.replace(' ', '_')}"
        res = subprocess.run([str(JIG), "build", *flags, "-o", str(b), str(jig_file)],
                             cwd=str(ROOT), capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"build failed [{label}]:\n{res.stdout}\n{res.stderr}")
        ms, out = run_timed(b)
        if out != c_out:
            raise RuntimeError(f"MISMATCH [{label}]: got {out!r}, expected {c_out!r}")
        ratio = ms / c_ms if c_ms > 0 else 0.0
        print(f"  {label:16s}: {ms:7.2f} ms | ratio={ratio:4.2f}x | out={out}")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="jig_c11_vs_c_") as td:
        tmpdir = Path(td)
        bench_workload("dot_saxpy", DOT_SAXPY_JIG, DOT_SAXPY_C, tmpdir)
        bench_workload("poly_hash", POLY_HASH_JIG, POLY_HASH_C, tmpdir)
    return 0


if __name__ == "__main__":
    sys.exit(main())
