#!/usr/bin/env python3
"""
Fair 5-Language Native & Interpreted Benchmark Suite:
Jig (C11 & QBE) vs Zig vs Rust vs Go vs Python 3

Methodology (audit-hardened):
  1. Dynamic runtime CLI input (`argv[1]`): iteration counts are passed at runtime
     to every binary so no compiler (LLVM/GCC/QBE/Go) can constant-fold or collapse
     loops at compile time.
  2. Long-enough execution (>= 100-300 ms for compiled languages) to keep OS
     fork+exec overhead under ~1% (measured with warmups + median of N runs).
  3. Fair flag parity: compares both baseline-CPU and native-CPU modes across
     Jig (`--cpu=native --lto`), Zig (`-mcpu=native`), Rust (`-C target-cpu=native -C lto`),
     and Go (`GOAMD64=v3`).
  4. Transparent binary sizes: reports both raw and `strip`-ped binary sizes
     (note: Jig C11/QBE dynamically links libc; Zig/Rust/Go include static runtimes).
  5. Diverse workloads:
     - W1_scalar_lcg   : Scalar integer LCG + bitwise mix (CPU-bound, opaque argv[1])
     - W2_slice_dot    : Memory/slice weighted sum over 4096-element i64 buffer (mutates 1 elem/pass)
     - W3_byte_scan    : Non-numeric ASCII byte-stream tokenizer + FNV-1a checksum
"""

import argparse
import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(ROOT, "zig-out", "bin", "jig")


W1_JIG = """import args = "std/args";

spec fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure);
impl fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure) {
    var acc: usize = 0;
    var i: usize = 0;
    while (i < n && i < buf.len) {
        let c: u8 = buf[i];
        if (c >= 48 && c <= 57) {
            acc = acc *% 10 +% @as(usize, c - 48);
        }
        i = i + 1;
    }
    return acc;
}

spec fn scalar_kernel(in n: usize) -> u64 caps(pure);
impl fn scalar_kernel(in n: usize) -> u64 caps(pure) {
    var acc: u64 = 1;
    var i: usize = 0;
    while (i < n) {
        acc = (acc *% 6364136223846793005) +% 1442695040888963407;
        acc = acc ^ (acc >> 17);
        i = i + 1;
    }
    return acc;
}

spec fn main() -> i32 caps(io.stdout, env, unsafe_ffi);
impl fn main() -> i32 caps(io.stdout, env, unsafe_ffi) {
    var buf: [64]u8 = [0; 64];
    let n_bytes: i64 = args.args_get_into(1, buf[0..64]);
    var n: usize = 100000000;
    if (n_bytes > 0) {
        n = parse_u64(buf[0..64], @as(usize, n_bytes));
    }
    let res: u64 = scalar_kernel(n);
    println_i64(@as(i64, res & 2147483647));
    return 0;
}
"""

W1_ZIG = """const std = @import("std");

noinline fn scalarKernel(n: usize) u64 {
    var acc: u64 = 1;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        acc = (acc *% 6364136223846793005) +% 1442695040888963407;
        acc = acc ^ (acc >> 17);
    }
    return acc;
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.next();
    var n: usize = 100000000;
    if (args.next()) |s| {
        n = std.fmt.parseInt(usize, s, 10) catch 100000000;
    }
    const res = scalarKernel(n);
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{res & 2147483647});
}
"""

W1_RUST = """use std::env;

#[inline(never)]
fn scalar_kernel(n: usize) -> u64 {
    let mut acc: u64 = 1;
    let mut i: usize = 0;
    while i < n {
        acc = acc.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        acc ^= acc >> 17;
        i += 1;
    }
    acc
}

fn main() {
    let n: usize = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(100_000_000);
    let res = scalar_kernel(n);
    println!("{}", res & 2147483647);
}
"""

W1_GO = """package main

import (
\t"fmt"
\t"os"
\t"strconv"
)

//go:noinline
func scalarKernel(n uint64) uint64 {
\tvar acc uint64 = 1
\tfor i := uint64(0); i < n; i++ {
\t\tacc = acc*6364136223846793005 + 1442695040888963407
\t\tacc ^= acc >> 17
\t}
\treturn acc
}

func main() {
\tvar n uint64 = 100000000
\tif len(os.Args) > 1 {
\t\tif v, err := strconv.ParseUint(os.Args[1], 10, 64); err == nil {
\t\t\tn = v
\t\t}
\t}
\tres := scalarKernel(n)
\tfmt.Println(res & 2147483647)
}
"""

W1_PY = """import sys
MASK = (1 << 64) - 1
n = int(sys.argv[1]) if len(sys.argv) > 1 else 100000000
acc = 1
for _ in range(n):
    acc = (acc * 6364136223846793005 + 1442695040888963407) & MASK
    acc ^= (acc >> 17)
print(acc & 2147483647)
"""

W2_JIG = """import args = "std/args";

spec fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure);
impl fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure) {
    var acc: usize = 0;
    var i: usize = 0;
    while (i < n && i < buf.len) {
        let c: u8 = buf[i];
        if (c >= 48 && c <= 57) {
            acc = acc *% 10 +% @as(usize, c - 48);
        }
        i = i + 1;
    }
    return acc;
}

spec fn dot_pass(in a: []const i64, in b: []const i64, in n: usize) -> i64 caps(pure)
    requires n <= a.len && n <= b.len;
;
impl fn dot_pass(in a: []const i64, in b: []const i64, in n: usize) -> i64 caps(pure) {
    var acc: i64 = 0;
    var i: usize = 0;
    while (i < n) {
        acc = acc +% (a[i] *% b[i]);
        i = i + 1;
    }
    return acc;
}

spec fn main() -> i32 caps(io.stdout, env, unsafe_ffi);
impl fn main() -> i32 caps(io.stdout, env, unsafe_ffi) {
    var abuf: [64]u8 = [0; 64];
    let n_bytes: i64 = args.args_get_into(1, abuf[0..64]);
    var reps: usize = 100000;
    if (n_bytes > 0) {
        reps = parse_u64(abuf[0..64], @as(usize, n_bytes));
    }
    var a: [4096]i64 = [0; 4096];
    var b: [4096]i64 = [0; 4096];
    var k: usize = 0;
    while (k < 4096) {
        a[k] = @as(i64, k *% 3 +% 1);
        b[k] = @as(i64, k *% 7 +% 5);
        k = k + 1;
    }
    var total: i64 = 0;
    var r: usize = 0;
    while (r < reps) {
        a[r & 4095] = a[r & 4095] +% 1;
        total = total +% dot_pass(a[0..4096], b[0..4096], 4096);
        r = r + 1;
    }
    println_i64(total & 2147483647);
    return 0;
}
"""

W2_ZIG = """const std = @import("std");

noinline fn dotPass(a: []const i64, b: []const i64, n: usize) i64 {
    var acc: i64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        acc = acc +% (a[i] *% b[i]);
    }
    return acc;
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.next();
    var reps: usize = 100000;
    if (args.next()) |s| {
        reps = std.fmt.parseInt(usize, s, 10) catch 100000;
    }
    var a: [4096]i64 = undefined;
    var b: [4096]i64 = undefined;
    for (0..4096) |k| {
        a[k] = @intCast(k *% 3 +% 1);
        b[k] = @intCast(k *% 7 +% 5);
    }
    var total: i64 = 0;
    var r: usize = 0;
    while (r < reps) : (r += 1) {
        a[r & 4095] +%= 1;
        total = total +% dotPass(a[0..4096], b[0..4096], 4096);
    }
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{total & 2147483647});
}
"""

W2_RUST = """use std::env;

#[inline(never)]
fn dot_pass(a: &[i64], b: &[i64], n: usize) -> i64 {
    let mut acc: i64 = 0;
    let mut i: usize = 0;
    while i < n {
        acc = acc.wrapping_add(a[i].wrapping_mul(b[i]));
        i += 1;
    }
    acc
}

fn main() {
    let reps: usize = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(100_000);
    let mut a = [0i64; 4096];
    let mut b = [0i64; 4096];
    for k in 0..4096usize {
        a[k] = (k.wrapping_mul(3).wrapping_add(1)) as i64;
        b[k] = (k.wrapping_mul(7).wrapping_add(5)) as i64;
    }
    let mut total: i64 = 0;
    for r in 0..reps {
        a[r & 4095] = a[r & 4095].wrapping_add(1);
        total = total.wrapping_add(dot_pass(&a, &b, 4096));
    }
    println!("{}", total & 2147483647);
}
"""

W2_GO = """package main

import (
\t"fmt"
\t"os"
\t"strconv"
)

//go:noinline
func dotPass(a []int64, b []int64, n int) int64 {
\tvar acc int64 = 0
\tfor i := 0; i < n; i++ {
\t\tacc += a[i] * b[i]
\t}
\treturn acc
}

func main() {
\treps := 100000
\tif len(os.Args) > 1 {
\t\tif v, err := strconv.Atoi(os.Args[1]); err == nil {
\t\t\treps = v
\t\t}
\t}
\ta := make([]int64, 4096)
\tb := make([]int64, 4096)
\tfor k := 0; k < 4096; k++ {
\t\ta[k] = int64(k*3 + 1)
\t\tb[k] = int64(k*7 + 5)
\t}
\tvar total int64 = 0
\tfor r := 0; r < reps; r++ {
\t\ta[r&4095]++
\t\ttotal += dotPass(a, b, 4096)
\t}
\tfmt.Println(total & 2147483647)
}
"""

W2_PY = """import sys
reps = int(sys.argv[1]) if len(sys.argv) > 1 else 100000
a = [k * 3 + 1 for k in range(4096)]
b = [k * 7 + 5 for k in range(4096)]
total = 0
for r in range(reps):
    a[r & 4095] += 1
    acc = 0
    for x, y in zip(a, b):
        acc += x * y
    total += acc
print(total & 2147483647)
"""

W3_JIG = """import args = "std/args";

spec fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure);
impl fn parse_u64(in buf: []const u8, in n: usize) -> usize caps(pure) {
    var acc: usize = 0;
    var i: usize = 0;
    while (i < n && i < buf.len) {
        let c: u8 = buf[i];
        if (c >= 48 && c <= 57) {
            acc = acc *% 10 +% @as(usize, c - 48);
        }
        i = i + 1;
    }
    return acc;
}

spec fn scan_tokens(in data: []const u8, in n: usize, in seed: u64) -> u64 caps(pure)
    requires n <= data.len;
;
impl fn scan_tokens(in data: []const u8, in n: usize, in seed: u64) -> u64 caps(pure) {
    var h: u64 = seed;
    var in_tok: u64 = 0;
    var tok_cnt: u64 = 0;
    var digit_cnt: u64 = 0;
    var i: usize = 0;
    while (i < n) {
        let b: u8 = data[i];
        if (b == 32 || b == 10 || b == 44 || b == 58) {
            if (in_tok == 1) {
                tok_cnt = tok_cnt +% 1;
                in_tok = 0;
            }
        } else {
            if (in_tok == 0) {
                in_tok = 1;
            }
            if (b >= 48 && b <= 57) {
                digit_cnt = digit_cnt +% 1;
            }
            h = (h ^ @as(u64, b)) *% 1099511628211;
        }
        i = i + 1;
    }
    return h ^ (tok_cnt *% 1315423911) ^ (digit_cnt *% 2654435761);
}

spec fn main() -> i32 caps(io.stdout, env, unsafe_ffi);
impl fn main() -> i32 caps(io.stdout, env, unsafe_ffi) {
    var abuf: [64]u8 = [0; 64];
    let n_bytes: i64 = args.args_get_into(1, abuf[0..64]);
    var reps: usize = 50000;
    if (n_bytes > 0) {
        reps = parse_u64(abuf[0..64], @as(usize, n_bytes));
    }
    var buf: [4096]u8 = [0; 4096];
    var k: usize = 0;
    while (k < 4096) {
        let m: usize = k % 16;
        if (m == 0) { buf[k] = 32; }
        else if (m == 5) { buf[k] = 58; }
        else if (m == 11) { buf[k] = 44; }
        else if (m == 15) { buf[k] = 10; }
        else if (m >= 6 && m <= 10) { buf[k] = @as(u8, 48 + ((k +% m) % 10)); }
        else { buf[k] = @as(u8, 97 + ((k +% m) % 26)); }
        k = k + 1;
    }
    var h: u64 = 14695981039346656037;
    var r: usize = 0;
    while (r < reps) {
        h = scan_tokens(buf[0..4096], 4096, h);
        r = r + 1;
    }
    println_i64(@as(i64, h & 2147483647));
    return 0;
}
"""

W3_ZIG = """const std = @import("std");

noinline fn scanTokens(data: []const u8, n: usize, seed: u64) u64 {
    var h: u64 = seed;
    var in_tok: u64 = 0;
    var tok_cnt: u64 = 0;
    var digit_cnt: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const b: u8 = data[i];
        if (b == 32 or b == 10 or b == 44 or b == 58) {
            if (in_tok == 1) {
                tok_cnt +%= 1;
                in_tok = 0;
            }
        } else {
            if (in_tok == 0) {
                in_tok = 1;
            }
            if (b >= 48 and b <= 57) {
                digit_cnt +%= 1;
            }
            h = (h ^ @as(u64, b)) *% 1099511628211;
        }
    }
    return h ^ (tok_cnt *% 1315423911) ^ (digit_cnt *% 2654435761);
}

pub fn main() !void {
    var args = std.process.args();
    _ = args.next();
    var reps: usize = 50000;
    if (args.next()) |s| {
        reps = std.fmt.parseInt(usize, s, 10) catch 50000;
    }
    var buf: [4096]u8 = undefined;
    for (0..4096) |k| {
        const m = k % 16;
        if (m == 0) {
            buf[k] = 32;
        } else if (m == 5) {
            buf[k] = 58;
        } else if (m == 11) {
            buf[k] = 44;
        } else if (m == 15) {
            buf[k] = 10;
        } else if (m >= 6 and m <= 10) {
            buf[k] = @intCast(48 + ((k +% m) % 10));
        } else {
            buf[k] = @intCast(97 + ((k +% m) % 26));
        }
    }
    var h: u64 = 14695981039346656037;
    var r: usize = 0;
    while (r < reps) : (r += 1) {
        h = scanTokens(buf[0..4096], 4096, h);
    }
    const out = std.io.getStdOut().writer();
    try out.print("{d}\\n", .{h & 2147483647});
}
"""

W3_RUST = """use std::env;

#[inline(never)]
fn scan_tokens(data: &[u8], n: usize, seed: u64) -> u64 {
    let mut h: u64 = seed;
    let mut in_tok: u64 = 0;
    let mut tok_cnt: u64 = 0;
    let mut digit_cnt: u64 = 0;
    let mut i: usize = 0;
    while i < n {
        let b = data[i];
        if b == 32 || b == 10 || b == 44 || b == 58 {
            if in_tok == 1 {
                tok_cnt = tok_cnt.wrapping_add(1);
                in_tok = 0;
            }
        } else {
            if in_tok == 0 {
                in_tok = 1;
            }
            if b >= 48 && b <= 57 {
                digit_cnt = digit_cnt.wrapping_add(1);
            }
            h = (h ^ (b as u64)).wrapping_mul(1099511628211);
        }
        i += 1;
    }
    h ^ tok_cnt.wrapping_mul(1315423911) ^ digit_cnt.wrapping_mul(2654435761)
}

fn main() {
    let reps: usize = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(50_000);
    let mut buf = [0u8; 4096];
    for k in 0..4096usize {
        let m = k % 16;
        buf[k] = if m == 0 {
            32
        } else if m == 5 {
            58
        } else if m == 11 {
            44
        } else if m == 15 {
            10
        } else if (6..=10).contains(&m) {
            (48 + ((k + m) % 10)) as u8
        } else {
            (97 + ((k + m) % 26)) as u8
        };
    }
    let mut h: u64 = 14695981039346656037;
    for _ in 0..reps {
        h = scan_tokens(&buf, 4096, h);
    }
    println!("{}", h & 2147483647);
}
"""

W3_GO = """package main

import (
\t"fmt"
\t"os"
\t"strconv"
)

//go:noinline
func scanTokens(data []byte, n int, seed uint64) uint64 {
\th := seed
\tvar inTok uint64 = 0
\tvar tokCnt uint64 = 0
\tvar digitCnt uint64 = 0
\tfor i := 0; i < n; i++ {
\t\tb := data[i]
\t\tif b == 32 || b == 10 || b == 44 || b == 58 {
\t\t\tif inTok == 1 {
\t\t\t\ttokCnt++
\t\t\t\tinTok = 0
\t\t\t}
\t\t} else {
\t\t\tif inTok == 0 {
\t\t\t\tinTok = 1
\t\t\t}
\t\t\tif b >= 48 && b <= 57 {
\t\t\t\tdigitCnt++
\t\t\t}
\t\t\th = (h ^ uint64(b)) * 1099511628211
\t\t}
\t}
\treturn h ^ (tokCnt * 1315423911) ^ (digitCnt * 2654435761)
}

func main() {
\treps := 50000
\tif len(os.Args) > 1 {
\t\tif v, err := strconv.Atoi(os.Args[1]); err == nil {
\t\t\treps = v
\t\t}
\t}
\tbuf := make([]byte, 4096)
\tfor k := 0; k < 4096; k++ {
\t\tm := k % 16
\t\tswitch {
\t\tcase m == 0:
\t\t\tbuf[k] = 32
\t\tcase m == 5:
\t\t\tbuf[k] = 58
\t\tcase m == 11:
\t\t\tbuf[k] = 44
\t\tcase m == 15:
\t\t\tbuf[k] = 10
\t\tcase m >= 6 && m <= 10:
\t\t\tbuf[k] = byte(48 + ((k + m) % 10))
\t\tdefault:
\t\t\tbuf[k] = byte(97 + ((k + m) % 26))
\t\t}
\t}
\tvar h uint64 = 14695981039346656037
\tfor r := 0; r < reps; r++ {
\t\th = scanTokens(buf, 4096, h)
\t}
\tfmt.Println(h & 2147483647)
}
"""

W3_PY = """import sys
MASK = (1 << 64) - 1
reps = int(sys.argv[1]) if len(sys.argv) > 1 else 50000
buf = bytearray(4096)
for k in range(4096):
    m = k % 16
    if m == 0:
        buf[k] = 32
    elif m == 5:
        buf[k] = 58
    elif m == 11:
        buf[k] = 44
    elif m == 15:
        buf[k] = 10
    elif 6 <= m <= 10:
        buf[k] = 48 + ((k + m) % 10)
    else:
        buf[k] = 97 + ((k + m) % 26)
h = 14695981039346656037
for _ in range(reps):
    in_tok = 0
    tok_cnt = 0
    digit_cnt = 0
    for b in buf:
        if b == 32 or b == 10 or b == 44 or b == 58:
            if in_tok == 1:
                tok_cnt += 1
                in_tok = 0
        else:
            if in_tok == 0:
                in_tok = 1
            if 48 <= b <= 57:
                digit_cnt += 1
            h = ((h ^ b) * 1099511628211) & MASK
    h = (h ^ ((tok_cnt * 1315423911) & MASK) ^ ((digit_cnt * 2654435761) & MASK)) & MASK
print(h & 2147483647)
"""


def find_tool(name, extra_dirs=()):
    p = shutil.which(name)
    if p:
        return p
    for d in extra_dirs:
        cand = os.path.join(os.path.expanduser(d), name)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def run_timed(cmd, warmups=1, runs=5):
    for _ in range(warmups):
        subprocess.run(cmd, capture_output=True, text=True, check=True)
    times = []
    out = ""
    for _ in range(runs):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, capture_output=True, text=True, check=True)
        t1 = time.perf_counter()
        times.append((t1 - t0) * 1000.0)
        out = r.stdout.strip()
    return statistics.median(times), min(times), out


def stripped_size_kb(bin_path, strip_bin):
    raw_kb = os.path.getsize(bin_path) / 1024.0
    if not strip_bin:
        return raw_kb, raw_kb
    tmp_copy = bin_path + ".strip_tmp"
    shutil.copy2(bin_path, tmp_copy)
    try:
        subprocess.run([strip_bin, tmp_copy], capture_output=True, check=True)
        strip_kb = os.path.getsize(tmp_copy) / 1024.0
    except subprocess.CalledProcessError:
        strip_kb = raw_kb
    finally:
        if os.path.exists(tmp_copy):
            os.remove(tmp_copy)
    return raw_kb, strip_kb


def bench_workload(name, arg_val, py_arg_val, jig_src, zig_src, rust_src, go_src, py_src, tools, runs, skip_python):
    print(f"\n=== Workload: {name} (runtime argv[1]={arg_val}) ===")
    print(
        f"{'Compiler / Mode':<44} | {'Compile':>8} | {'Raw KB':>7} | {'Strip KB':>8} | {'Median ms':>9} | {'Output':>12} | Notes"
    )
    print("-" * 124)

    rows = []
    with tempfile.TemporaryDirectory() as td:
        jf = os.path.join(td, f"{name}.jig")
        zf = os.path.join(td, f"{name}.zig")
        rf = os.path.join(td, f"{name}.rs")
        gf = os.path.join(td, f"{name}.go")
        pf = os.path.join(td, f"{name}.py")
        for fp, src in [(jf, jig_src), (zf, zig_src), (rf, rust_src), (gf, go_src), (pf, py_src)]:
            with open(fp, "w", encoding="utf-8") as f:
                f.write(src)

        jig_modes = [
            ("jig c11 --opt=safe (-O2)", ["--backend=c11", "--opt=safe"]),
            ("jig c11 --opt=proven (-O3+Z3)", ["--backend=c11", "--opt=proven"]),
            ("jig c11 --opt=proven --cpu=native --lto", ["--backend=c11", "--opt=proven", "--cpu=native", "--lto"]),
        ]
        if tools["qbe"]:
            jig_modes.extend([
                ("jig qbe --opt=safe", ["--backend=qbe", "--opt=safe"]),
                ("jig qbe --opt=proven", ["--backend=qbe", "--opt=proven"]),
            ])

        for label, flags in jig_modes:
            out_bin = os.path.join(td, "jig_" + "".join(c if c.isalnum() else "_" for c in label))
            t0 = time.perf_counter()
            r = subprocess.run(
                [JIG, "build", "--format=json", *flags, "-o", out_bin, jf],
                cwd=ROOT, capture_output=True, text=True, check=True,
            )
            c_ms = (time.perf_counter() - t0) * 1000.0
            note = ""
            try:
                j = json.loads(r.stdout)
                st = j.get("stats", {})
                eb = st.get("elided_bounds_checks", 0)
                eo = st.get("elided_overflow_checks", 0)
                ret = st.get("retained_checks", 0)
                note = f"elided(b={eb},o={eo}), ret={ret} [dyn libc]"
            except Exception:
                note = "[dyn libc]"
            raw_kb, str_kb = stripped_size_kb(out_bin, tools["strip"])
            med_ms, _, out = run_timed([out_bin, str(arg_val)], warmups=1, runs=runs)
            rows.append((label, c_ms, raw_kb, str_kb, med_ms, out, note))

        if tools["zig"]:
            zig_modes = [
                ("zig -O ReleaseSafe", ["-OReleaseSafe"]),
                ("zig -O ReleaseSafe -mcpu=native", ["-OReleaseSafe", "-mcpu=native"]),
                ("zig -O ReleaseFast", ["-OReleaseFast"]),
                ("zig -O ReleaseFast -mcpu=native", ["-OReleaseFast", "-mcpu=native"]),
            ]
            for label, flags in zig_modes:
                out_bin = os.path.join(td, "zig_" + "".join(c if c.isalnum() else "_" for c in label))
                t0 = time.perf_counter()
                subprocess.run(
                    [tools["zig"], "build-exe", *flags, f"-femit-bin={out_bin}", zf],
                    cwd=td, capture_output=True, text=True, check=True,
                )
                c_ms = (time.perf_counter() - t0) * 1000.0
                raw_kb, str_kb = stripped_size_kb(out_bin, tools["strip"])
                med_ms, _, out = run_timed([out_bin, str(arg_val)], warmups=1, runs=runs)
                rows.append((label, c_ms, raw_kb, str_kb, med_ms, out, "[static std]"))

        if tools["rustc"]:
            rust_modes = [
                ("rustc -O (opt-level=3)", ["-C", "opt-level=3"]),
                ("rustc -O -C target-cpu=native -C lto", ["-C", "opt-level=3", "-C", "target-cpu=native", "-C", "lto"]),
            ]
            for label, flags in rust_modes:
                out_bin = os.path.join(td, "rs_" + "".join(c if c.isalnum() else "_" for c in label))
                t0 = time.perf_counter()
                subprocess.run(
                    [tools["rustc"], *flags, "-o", out_bin, rf],
                    cwd=td, capture_output=True, text=True, check=True,
                )
                c_ms = (time.perf_counter() - t0) * 1000.0
                raw_kb, str_kb = stripped_size_kb(out_bin, tools["strip"])
                med_ms, _, out = run_timed([out_bin, str(arg_val)], warmups=1, runs=runs)
                rows.append((label, c_ms, raw_kb, str_kb, med_ms, out, "[static std]"))

        if tools["go"]:
            for label, extra_env in [
                ("go build (default GOAMD64)", {}),
                ("go build (GOAMD64=v3)", {"GOAMD64": "v3"}),
            ]:
                out_bin = os.path.join(td, "go_" + "".join(c if c.isalnum() else "_" for c in label))
                env = os.environ.copy()
                env.update(extra_env)
                t0 = time.perf_counter()
                subprocess.run(
                    [tools["go"], "build", "-o", out_bin, gf],
                    cwd=td, env=env, capture_output=True, text=True, check=True,
                )
                c_ms = (time.perf_counter() - t0) * 1000.0
                raw_kb, str_kb = stripped_size_kb(out_bin, tools["strip"])
                med_ms, _, out = run_timed([out_bin, str(arg_val)], warmups=1, runs=runs)
                rows.append((label, c_ms, raw_kb, str_kb, med_ms, out, "[static runtime]"))

        if tools["python3"] and not skip_python:
            med_ms, _, out = run_timed([tools["python3"], pf, str(py_arg_val)], warmups=0, runs=1)
            scale_note = f"argv[1]={py_arg_val} (1/{arg_val // py_arg_val} scale)" if py_arg_val != arg_val else "exact 1x"
            rows.append(("python3 (CPython interpreted)", 0.0, None, None, med_ms, out, scale_note))

    compiled_outputs = set()
    for label, c_ms, raw_kb, str_kb, med_ms, out, note in rows:
        raw_s = f"{raw_kb:7.1f}" if raw_kb is not None else "      -"
        str_s = f"{str_kb:8.1f}" if str_kb is not None else "       -"
        print(f"{label:<44} | {c_ms:8.1f} | {raw_s} | {str_s} | {med_ms:9.2f} | {out:>12} | {note}")
        if not label.startswith("python3") or py_arg_val == arg_val:
            compiled_outputs.add(out)

    assert len(compiled_outputs) == 1, f"OUTPUT MISMATCH on {name}: {compiled_outputs}"
    return rows


def main():
    ap = argparse.ArgumentParser(description="Fair 5-language benchmark for Jig")
    ap.add_argument("--runs", type=int, default=5, help="Timed runs per compiled binary (default: 5)")
    ap.add_argument("--skip-python", action="store_true", help="Skip CPython reference runs")
    args = ap.parse_args()

    if not os.path.exists(JIG):
        print(f"ERROR: {JIG} not found. Run `zig build` first.", file=sys.stderr)
        sys.exit(1)

    extra_dirs = ("~/.local/bin", "~/.local/zig", "~/.local/zig-linux-x86_64-0.13.0", "~/.cargo/bin", "/usr/local/go/bin")
    tools = {
        "zig": find_tool("zig", extra_dirs),
        "rustc": find_tool("rustc", extra_dirs),
        "go": find_tool("go", extra_dirs),
        "qbe": find_tool("qbe", extra_dirs),
        "strip": find_tool("strip", extra_dirs),
        "python3": sys.executable,
    }
    print("Detected toolchains:")
    for k, v in tools.items():
        print(f"  {k:<8}: {v or 'NOT FOUND'}")

    bench_workload(
        "W1_scalar_lcg", 200_000_000, 20_000_000,
        W1_JIG, W1_ZIG, W1_RUST, W1_GO, W1_PY, tools, args.runs, args.skip_python,
    )
    bench_workload(
        "W2_slice_dot", 100_000, 1_000,
        W2_JIG, W2_ZIG, W2_RUST, W2_GO, W2_PY, tools, args.runs, args.skip_python,
    )
    bench_workload(
        "W3_byte_scan", 50_000, 1_000,
        W3_JIG, W3_ZIG, W3_RUST, W3_GO, W3_PY, tools, args.runs, args.skip_python,
    )
    print("\nPASS: All compiled language benchmark outputs matched 100% identically across all 3 workloads.")


if __name__ == "__main__":
    main()
