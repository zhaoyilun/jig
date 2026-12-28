#!/usr/bin/env python3
"""Multi-Language Benchmark: Jig vs Zig vs Rust vs Go vs Python 3.

Compares apples-to-apples on identical workloads with 100% verified stdout parity:
  - W1_scalar_20M: 20,000,000-iteration scalar LCG compute loop (expected: 2138596225)
  - W2_slice_40M : 4,096 elements x 10,000 rounds = 40.96M slice updates (expected: 828802144)

Auto-detects installed toolchains on PATH (jig, zig, rustc, go, python3, clang).
"""

import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG_BIN = os.environ.get("JIG_BIN", os.path.join(ROOT, "zig-out", "bin", "jig"))

W1_JIG = """
spec fn compute_scalar(in n: i64) -> i64 caps(pure)
    requires n >= 0 && n <= 50000000;
    ensures true;
;

impl fn compute_scalar(in n: i64) -> i64 caps(pure) {
    var acc: i64 = 1;
    var i: i64 = 1;
    while (i <= n) {
        acc = (acc *% 1103515245 +% 12345 +% i) & 2147483647;
        i = i +% 1;
    }
    return acc;
}

impl fn main() -> void caps(io.stdout) {
    println_i64(compute_scalar(20000000));
}
"""

W1_ZIG = """
const std = @import("std");

noinline fn compute_scalar(n: i64) i64 {
    var acc: i64 = 1;
    var i: i64 = 1;
    while (i <= n) {
        acc = (acc *% 1103515245 +% 12345 +% i) & 2147483647;
        i = i +% 1;
    }
    return acc;
}

pub fn main() !void {
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{compute_scalar(20000000)});
}
"""

W1_RUST = """
use std::hint::black_box;

#[inline(never)]
fn compute_scalar(n: i64) -> i64 {
    let mut acc: i64 = 1;
    let mut i: i64 = 1;
    while i <= n {
        acc = (acc.wrapping_mul(1103515245).wrapping_add(12345).wrapping_add(i)) & 2147483647;
        i = i.wrapping_add(1);
    }
    acc
}

fn main() {
    println!("{}", compute_scalar(black_box(20000000)));
}
"""

W1_GO = """
package main

import "fmt"

//go:noinline
func computeScalar(n int64) int64 {
	var acc int64 = 1
	var i int64 = 1
	for i <= n {
		acc = (acc*1103515245 + 12345 + i) & 2147483647
		i++
	}
	return acc
}

func main() {
	fmt.Println(computeScalar(20000000))
}
"""

W1_PY = """
def compute_scalar(n: int) -> int:
    acc = 1
    i = 1
    while i <= n:
        acc = (acc * 1103515245 + 12345 + i) & 2147483647
        i += 1
    return acc

if __name__ == "__main__":
    print(compute_scalar(20000000))
"""

W2_JIG = """
spec fn slice_mix(inout dst: []i64, in src: []const i64, in rounds: usize) -> i64 caps(pure)
    requires dst.len == 4096 && src.len == 4096;
    requires rounds <= 20000;
    ensures true;
;

impl fn slice_mix(inout dst: []i64, in src: []const i64, in rounds: usize) -> i64 caps(pure) {
    var r: usize = 0;
    while (r < rounds) {
        var i: usize = 0;
        while (i < 4096) {
            dst[i] = (dst[i] +% src[i] *% 3 +% @as(i64, i)) & 2147483647;
            i = i + 1;
        }
        r = r + 1;
    }
    var sum: i64 = 0;
    var k: usize = 0;
    while (k < 4096) {
        sum = (sum +% dst[k]) & 2147483647;
        k = k + 1;
    }
    return sum;
}

impl fn main() -> void caps(io.stdout) {
    var a: [4096]i64 = [0; 4096];
    var b: [4096]i64 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) {
        a[i] = @as(i64, i);
        b[i] = @as(i64, (i * 7 + 13) % 997);
        i = i + 1;
    }
    println_i64(slice_mix(a[0..4096], b[0..4096], 10000));
}
"""

W2_ZIG = """
const std = @import("std");

noinline fn slice_mix(dst: []i64, src: []const i64, rounds: usize) i64 {
    var r: usize = 0;
    while (r < rounds) : (r += 1) {
        var i: usize = 0;
        while (i < 4096) : (i += 1) {
            dst[i] = (dst[i] +% src[i] *% 3 +% @as(i64, @intCast(i))) & 2147483647;
        }
    }
    var sum: i64 = 0;
    var k: usize = 0;
    while (k < 4096) : (k += 1) {
        sum = (sum +% dst[k]) & 2147483647;
    }
    return sum;
}

pub fn main() !void {
    var a: [4096]i64 = undefined;
    var b: [4096]i64 = undefined;
    var i: usize = 0;
    while (i < 4096) : (i += 1) {
        a[i] = @as(i64, @intCast(i));
        b[i] = @as(i64, @intCast((i * 7 + 13) % 997));
    }
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{slice_mix(a[0..], b[0..], 10000)});
}
"""

W2_RUST = """
use std::hint::black_box;

#[inline(never)]
fn slice_mix(dst: &mut [i64], src: &[i64], rounds: usize) -> i64 {
    let mut r = 0usize;
    while r < rounds {
        let mut i = 0usize;
        while i < 4096 {
            dst[i] = (dst[i].wrapping_add(src[i].wrapping_mul(3)).wrapping_add(i as i64)) & 2147483647;
            i += 1;
        }
        r += 1;
    }
    let mut sum: i64 = 0;
    for k in 0..4096 {
        sum = sum.wrapping_add(dst[k]) & 2147483647;
    }
    sum
}

fn main() {
    let mut a = [0i64; 4096];
    let mut b = [0i64; 4096];
    for i in 0..4096 {
        a[i] = i as i64;
        b[i] = ((i * 7 + 13) % 997) as i64;
    }
    println!("{}", slice_mix(&mut a, &b, black_box(10000)));
}
"""

W2_GO = """
package main

import "fmt"

//go:noinline
func sliceMix(dst []int64, src []int64, rounds int) int64 {
	for r := 0; r < rounds; r++ {
		for i := 0; i < 4096; i++ {
			dst[i] = (dst[i] + src[i]*3 + int64(i)) & 2147483647
		}
	}
	var sum int64 = 0
	for k := 0; k < 4096; k++ {
		sum = (sum + dst[k]) & 2147483647
	}
	return sum
}

func main() {
	a := make([]int64, 4096)
	b := make([]int64, 4096)
	for i := 0; i < 4096; i++ {
		a[i] = int64(i)
		b[i] = int64((i*7 + 13) % 997)
	}
	fmt.Println(sliceMix(a, b, 10000))
}
"""

W2_PY = """
def slice_mix(dst, src, rounds: int) -> int:
    for _ in range(rounds):
        for i in range(4096):
            dst[i] = (dst[i] + src[i] * 3 + i) & 2147483647
    s = 0
    for k in range(4096):
        s = (s + dst[k]) & 2147483647
    return s

if __name__ == "__main__":
    a = [i for i in range(4096)]
    b = [(i * 7 + 13) % 997 for i in range(4096)]
    print(slice_mix(a, b, 10000))
"""


def bench_cmd(run_cmd, runs=5):
    times = []
    out_val = ""
    for _ in range(runs):
        t0 = time.perf_counter()
        r = subprocess.run(run_cmd, capture_output=True, text=True, check=True)
        times.append((time.perf_counter() - t0) * 1000.0)
        out_val = r.stdout.strip()
    return statistics.median(times), out_val


def run_workload(name, sources, expected_out, tmpdir):
    print(f"\n=== Workload: {name} ===")
    print(f"{'Compiler / Mode':<40} | {'Compile (ms)':>12} | {'Size (KB)':>10} | {'Run median (ms)':>15} | {'Output':>12}")
    print("-" * 102)

    paths = {}
    for ext, code in sources.items():
        p = os.path.join(tmpdir, f"{name}.{ext}")
        with open(p, "w", encoding="utf-8") as f:
            f.write(code)
        paths[ext] = p

    entries = []

    if os.path.exists(JIG_BIN):
        entries.append(("jig c11 --opt=safe", [JIG_BIN, "build", paths["jig"], "--backend=c11", "--opt=safe", "-o"], 5))
        entries.append(("jig c11 --opt=proven", [JIG_BIN, "build", paths["jig"], "--backend=c11", "--opt=proven", "-o"], 5))
        entries.append(("jig c11 --opt=proven --cpu=native --lto", [JIG_BIN, "build", paths["jig"], "--backend=c11", "--opt=proven", "--cpu=native", "--lto", "-o"], 5))
        if shutil.which("clang"):
            entries.append(("jig c11 --cc=clang --opt=proven --cpu=native", [JIG_BIN, "build", paths["jig"], "--backend=c11", "--cc=clang", "--opt=proven", "--cpu=native", "-o"], 5))
        if shutil.which("qbe"):
            entries.append(("jig qbe --opt=proven", [JIG_BIN, "build", paths["jig"], "--backend=qbe", "--opt=proven", "-o"], 5))

    if shutil.which("zig"):
        for opt in ["Debug", "ReleaseSafe", "ReleaseFast"]:
            entries.append((f"zig -O {opt}", ["zig", "build-exe", paths["zig"], "-O", opt, "-femit-bin="], 5))

    if shutil.which("rustc"):
        entries.append(("rustc -O (opt-level=3)", ["rustc", "-C", "opt-level=3", paths["rs"], "-o"], 5))
        entries.append(("rustc -O -C target-cpu=native -C lto", ["rustc", "-C", "opt-level=3", "-C", "target-cpu=native", "-C", "lto", paths["rs"], "-o"], 5))

    if shutil.which("go"):
        entries.append(("go build", ["go", "build", "-o"], 5))

    all_ok = True
    for idx, (label, base_cmd, runs) in enumerate(entries):
        out_bin = os.path.join(tmpdir, f"{name}_bin_{idx}")
        if label.startswith("zig "):
            cmd = base_cmd[:-1] + [f"-femit-bin={out_bin}"]
        elif label == "go build":
            cmd = ["go", "build", "-o", out_bin, paths["go"]]
        else:
            cmd = base_cmd + [out_bin]

        t0 = time.perf_counter()
        cp = subprocess.run(cmd, capture_output=True, text=True)
        ct = (time.perf_counter() - t0) * 1000.0
        if cp.returncode != 0:
            print(f"{label:<40} | {'BUILD FAIL':>12} | {'-':>10} | {'-':>15} | {cp.stderr.strip()[:28]}")
            all_ok = False
            continue
        sz_kb = os.path.getsize(out_bin) / 1024.0
        med_ms, out_val = bench_cmd([out_bin], runs=runs)
        print(f"{label:<40} | {ct:12.1f} | {sz_kb:10.1f} | {med_ms:15.2f} | {out_val:>12}")
        if out_val != expected_out:
            print(f"  [ERROR] output mismatch: got {out_val}, expected {expected_out}")
            all_ok = False

    py_exe = shutil.which("python3") or sys.executable
    med_ms, out_val = bench_cmd([py_exe, paths["py"]], runs=1)
    print(f"{'python3 (CPython interpreted)':<40} | {'0.0':>12} | {'-':>10} | {med_ms:15.2f} | {out_val:>12}")
    if out_val != expected_out:
        print(f"  [ERROR] python3 output mismatch: got {out_val}, expected {expected_out}")
        all_ok = False

    return all_ok


def main():
    detected = [name for name in ["zig", "rustc", "go", "clang", "qbe", "python3"] if shutil.which(name)]
    print(f"Detected toolchains on PATH: {', '.join(detected)}")
    print(f"Jig binary: {JIG_BIN}")
    with tempfile.TemporaryDirectory(prefix="jig_lang_bench_") as tmpdir:
        ok1 = run_workload(
            "W1_scalar_20M",
            {"jig": W1_JIG, "zig": W1_ZIG, "rs": W1_RUST, "go": W1_GO, "py": W1_PY},
            "2138596225",
            tmpdir,
        )
        ok2 = run_workload(
            "W2_slice_40M",
            {"jig": W2_JIG, "zig": W2_ZIG, "rs": W2_RUST, "go": W2_GO, "py": W2_PY},
            "828802144",
            tmpdir,
        )
    if ok1 and ok2:
        print("\nPASS: All language benchmark outputs matched 100% identically.")
    else:
        sys.exit(1)


if __name__ == "__main__":
    main()
