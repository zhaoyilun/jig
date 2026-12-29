#!/usr/bin/env python3
"""Phase 4 TIR Optimizer Benchmark (SROA, Trap-Free LICM, Branch-Fact CFG Pruning).

Measures c11-debug, c11-proven, qbe-debug, and qbe-proven on 3 targeted kernels
and verifies 4-way bit-exact output parity.
"""
import os
import statistics
import subprocess
import sys
import tempfile
import time

JIG = "./zig-out/bin/jig"

BENCHMARKS = {
    "sroa_acc4_40m": """
import io = "std/io";

struct Acc4 {
    a: u64,
    b: u64,
    c: u64,
    d: u64,
}

spec fn sroa_mix(n: u64, seed: u64) -> u64 caps(pure);
impl fn sroa_mix(n: u64, seed: u64) -> u64 caps(pure) {
    var st: Acc4 = Acc4 {
        .a = seed ^ 0x9e3779b97f4a7c15,
        .b = seed ^ 0xbf58476d1ce4e5b9,
        .c = seed ^ 0x94d049bb133111eb,
        .d = seed ^ 0x2545f4914f6cdd1d,
    };
    var i: u64 = 0;
    while (i < n) {
        let x: u64 = st.a +% (st.b ^ (i *% 31));
        let y: u64 = st.b +% (st.c ^ (x >> 7));
        let z: u64 = st.c +% (st.d ^ (y >> 11));
        let w: u64 = st.d +% (x ^ (z >> 13));
        st = Acc4 { .a = x, .b = y, .c = z, .d = w };
        i = i + 1;
    }
    return st.a ^ st.b ^ st.c ^ st.d;
}

pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    let r: u64 = sroa_mix(40000000, 123456789);
    io.write_line_i64(@as(i64, r & 0x7fffffff));
    return 0;
}
""",
    "licm_scan_60m": """
import io = "std/io";

spec fn licm_scan(n: u64, k1: u64, k2: u64, k3: u64) -> u64 caps(pure);
impl fn licm_scan(n: u64, k1: u64, k2: u64, k3: u64) -> u64 caps(pure) {
    var acc: u64 = 0;
    var i: u64 = 0;
    while (i < n) {
        let m1: u64 = (k1 ^ k2) & 0xffffffff;
        let m2: u64 = (k2 | k3) ^ 0x55aa55aa;
        let m3: u64 = (m1 ^ m2) & 0x7fffffff;
        let m4: u64 = (m3 | (k1 & 0xffff)) ^ (k3 & 0x0f0f0f0f);
        let m5: u64 = ((m4 ^ m1) | (m2 & 0x00ff00ff)) & 0xffffffff;
        acc = acc +% ((i ^ m5) & 0xffff);
        i = i + 1;
    }
    return acc;
}

pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    let r: u64 = licm_scan(60000000, 0x12345678, 0x9abcdef0, 0x0fedcba9);
    io.write_line_i64(@as(i64, r & 0x7fffffff));
    return 0;
}
""",
    "cfg_prune_60m": """
import io = "std/io";

spec fn cfg_branch_prune(n: u64, mode: u64, seed: u64) -> u64 caps(pure);
impl fn cfg_branch_prune(n: u64, mode: u64, seed: u64) -> u64 caps(pure) {
    var acc: u64 = seed;
    var i: u64 = 0;
    let is_fast: bool = (mode == 7);
    while (i < n) {
        if (is_fast) {
            if (!is_fast) {
                acc = acc +% 999999;
            } else {
                acc = (acc +% (i ^ 0x5a5a)) ^ (acc >> 3);
            }
        } else {
            acc = acc +% i;
        }
        i = i + 1;
    }
    return acc;
}

pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    let r: u64 = cfg_branch_prune(60000000, 7, 42);
    io.write_line_i64(@as(i64, r & 0x7fffffff));
    return 0;
}
""",
}


def build_bin(src_path, out_path, backend, opt):
    cmd = [JIG, "build", f"--backend={backend}", f"--opt={opt}", "-o", out_path, src_path]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"BUILD FAILED ({backend}-{opt}):\n{r.stderr}", file=sys.stderr)
        sys.exit(1)


def bench_one(bin_path, runs=3):
    times = []
    out = None
    for _ in range(runs):
        t0 = time.perf_counter()
        r = subprocess.run([bin_path], capture_output=True, text=True, check=True)
        t1 = time.perf_counter()
        times.append((t1 - t0) * 1000.0)
        out = r.stdout.strip()
    return statistics.median(times), out


def main():
    configs = [
        ("c11-debug", "c11", "debug"),
        ("c11-proven", "c11", "proven"),
        ("qbe-debug", "qbe", "debug"),
        ("qbe-proven", "qbe", "proven"),
    ]
    print(f"{'Benchmark':<16} {'c11-debug':>10} {'c11-proven':>11} {'qbe-debug':>10} {'qbe-proven':>11} {'QBE Speedup':>12} {'Parity':>8}")
    print("-" * 82)
    with tempfile.TemporaryDirectory() as td:
        for name, code in BENCHMARKS.items():
            src = os.path.join(td, f"{name}.jig")
            with open(src, "w") as f:
                f.write(code)
            res = {}
            outs = {}
            for label, backend, opt in configs:
                bp = os.path.join(td, f"{name}_{label}")
                build_bin(src, bp, backend, opt)
                ms, out = bench_one(bp, runs=3)
                res[label] = ms
                outs[label] = out
            vals = list(outs.values())
            parity = "OK" if all(v == vals[0] for v in vals) else f"DIFF({outs})"
            qbe_sp = res["qbe-debug"] / res["qbe-proven"] if res["qbe-proven"] > 0 else 0.0
            print(
                f"{name:<16} {res['c11-debug']:>8.2f}ms {res['c11-proven']:>9.2f}ms "
                f"{res['qbe-debug']:>8.2f}ms {res['qbe-proven']:>9.2f}ms "
                f"{qbe_sp:>11.2f}x {parity:>8}"
            )
            if parity != "OK":
                sys.exit(1)


if __name__ == "__main__":
    main()
