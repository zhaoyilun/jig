#!/usr/bin/env python3
"""Head-to-head Benchmark: Jig (c11/qbe, safe/proven) vs Native Zig (Debug/ReleaseSafe/ReleaseFast).

Measures apples-to-apples:
  1. Compile time (ms)
  2. Output binary size (KB)
  3. Runtime execution time (median of 5 runs, ms) on identical workloads with verified identical stdout:
     - W1: Scalar compute loop (20,000,000 iterations, wrapping/checked mix)
     - W2: Slice array kernel (4,096 elements x 10,000 rounds = 40.96M accesses, testing bounds & restrict)
"""

import os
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
    var a: [4096]i64 = [_]i64{0} ** 4096;
    var b: [4096]i64 = [_]i64{0} ** 4096;
    var i: usize = 0;
    while (i < 4096) : (i += 1) {
        a[i] = @as(i64, @intCast(i));
        b[i] = @as(i64, @intCast((i * 7 + 13) % 997));
    }
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{slice_mix(a[0..], b[0..], 10000)});
}
"""


def measure_cmd(cmd, cwd=None):
    t0 = time.perf_counter()
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    dt = (time.perf_counter() - t0) * 1000.0
    if r.returncode != 0:
        raise RuntimeError(f"Command failed ({r.returncode}): {' '.join(cmd)}\n{r.stdout}\n{r.stderr}")
    return dt, r.stdout.strip()


def run_workload(name, jig_src, zig_src, tmpdir, runs=5):
    j_path = os.path.join(tmpdir, f"{name}.jig")
    z_path = os.path.join(tmpdir, f"{name}.zig")
    with open(j_path, "w") as f:
        f.write(jig_src)
    with open(z_path, "w") as f:
        f.write(zig_src)

    configs = [
        ("zig -O Debug",       lambda out: ["zig", "build-exe", "-O", "Debug", f"-femit-bin={out}", z_path]),
        ("zig -O ReleaseSafe", lambda out: ["zig", "build-exe", "-O", "ReleaseSafe", f"-femit-bin={out}", z_path]),
        ("zig -O ReleaseFast", lambda out: ["zig", "build-exe", "-O", "ReleaseFast", f"-femit-bin={out}", z_path]),
        ("jig c11 --opt=safe",   lambda out: [JIG_BIN, "build", "--backend=c11", "--opt=safe", "-o", out, j_path]),
        ("jig c11 --opt=proven", lambda out: [JIG_BIN, "build", "--backend=c11", "--opt=proven", "-o", out, j_path]),
    ]
    if subprocess.run(["which", "qbe"], capture_output=True).returncode == 0:
        configs.append(("jig qbe --opt=safe",   lambda out: [JIG_BIN, "build", "--backend=qbe", "--opt=safe", "-o", out, j_path]))
        configs.append(("jig qbe --opt=proven", lambda out: [JIG_BIN, "build", "--backend=qbe", "--opt=proven", "-o", out, j_path]))

    print(f"\n=== Workload: {name} ===")
    print(f"{'Compiler / Mode':<24} | {'Compile (ms)':>12} | {'Size (KB)':>10} | {'Run median (ms)':>15} | {'Output':>12}")
    print("-" * 86)

    expected_out = None
    for idx, (label, cmd_fn) in enumerate(configs):
        out_bin = os.path.join(tmpdir, f"{name}_{idx}.bin")
        compile_ms, _ = measure_cmd(cmd_fn(out_bin), cwd=ROOT)
        size_kb = os.path.getsize(out_bin) / 1024.0
        times = []
        last_out = ""
        for _ in range(runs):
            rt, out_str = measure_cmd([out_bin])
            times.append(rt)
            last_out = out_str
        if expected_out is None:
            expected_out = last_out
        else:
            assert last_out == expected_out, f"Output mismatch for {label}: {last_out!r} != {expected_out!r}"
        med = statistics.median(times)
        print(f"{label:<24} | {compile_ms:12.1f} | {size_kb:10.1f} | {med:15.2f} | {last_out:>12}")


def main():
    if not os.path.exists(JIG_BIN):
        print(f"ERROR: jig binary not found at {JIG_BIN}", file=sys.stderr)
        sys.exit(1)
    with tempfile.TemporaryDirectory(prefix="jig_vs_zig_") as tmpdir:
        run_workload("W1_scalar_20M", W1_JIG, W1_ZIG, tmpdir)
        run_workload("W2_slice_40M", W2_JIG, W2_ZIG, tmpdir)
    print("\nPASS: All Zig vs Jig benchmark outputs matched 100% identically.")


if __name__ == "__main__":
    main()
