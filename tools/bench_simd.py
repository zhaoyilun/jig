#!/usr/bin/env python3
"""Phase 3 Zero-LLVM SIMD & Hot-Kernel Benchmark Suite (c11-proven, qbe-proven, vs scalar & C11 -O3)."""
import os
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JIG = ROOT / "zig-out/bin/jig"

BENCHMARKS = {
    "sha256_50k": {
        "desc": "SHA-256 50,000 x 64B blocks (SHA-NI / FIPS 180-4)",
        "jig": """
import sha = "std/sha256";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var ctx: sha.Sha256Ctx = sha.sha256_init();
    var blk: [64]u8 = [0; 64];
    var i: usize = 0;
    while (i < 64) { blk[i] = @as(u8, (i * 3 + 7) & 255); i = i + 1; }
    var k: usize = 0;
    while (k < 50000) {
        sha.sha256_compress(ctx, blk[0..64]);
        k = k + 1;
    }
    let d: sha.Sha256Digest = sha.sha256_final(ctx);
    io.write_line_i64(@as(i64, d.bytes[0]) * 65536 + @as(i64, d.bytes[1]) * 256 + @as(i64, d.bytes[2]));
    return 0;
}
""",
    },
    "crc32_16m": {
        "desc": "CRC-32 IEEE 4,096B x 4,000 (16 MB, slice-by-8)",
        "jig": """
import crypto = "std/crypto";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var buf: [4096]u8 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) { buf[i] = @as(u8, (i * 13 + 5) & 255); i = i + 1; }
    var acc: u32 = 0;
    var k: usize = 0;
    while (k < 4000) {
        acc = acc ^ crypto.crc32_ieee(buf[0..4096]);
        buf[k & 4095] = buf[k & 4095] +% 1;
        k = k + 1;
    }
    io.write_line_i64(@as(i64, acc));
    return 0;
}
""",
    },
    "xor_bytes_64m": {
        "desc": "simd.xor_bytes 4,096B x 16,000 (64 MB, AVX2)",
        "jig": """
import simd = "std/simd";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var dst: [4096]u8 = [0; 4096];
    var src: [4096]u8 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) {
        dst[i] = @as(u8, (i * 7 + 1) & 255);
        src[i] = @as(u8, (i * 11 + 3) & 255);
        i = i + 1;
    }
    var dst_sl: []u8 = dst[0..4096];
    var k: usize = 0;
    while (k < 16000) {
        let _n: usize = simd.xor_bytes(dst_sl, src[0..4096]);
        k = k + 1;
    }
    io.write_line_i64(@as(i64, simd.sum_u8(dst[0..4096])));
    return 0;
}
""",
    },
    "count_byte_64m": {
        "desc": "simd.count_byte 4,096B x 16,000 (64 MB, AVX2)",
        "jig": """
import simd = "std/simd";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var buf: [4096]u8 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) { buf[i] = @as(u8, i & 63); i = i + 1; }
    var total: usize = 0;
    var k: usize = 0;
    while (k < 16000) {
        total = total + simd.count_byte(buf[0..4096], 42);
        k = k + 1;
    }
    io.write_line_i64(@as(i64, total));
    return 0;
}
""",
    },
    "sum_u8_64m": {
        "desc": "simd.sum_u8 4,096B x 16,000 (64 MB, AVX2 sad_epu8)",
        "jig": """
import simd = "std/simd";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var buf: [4096]u8 = [0; 4096];
    var i: usize = 0;
    while (i < 4096) { buf[i] = @as(u8, (i * 17 + 9) & 255); i = i + 1; }
    var total: u64 = 0;
    var k: usize = 0;
    while (k < 16000) {
        total = total +% simd.sum_u8(buf[0..4096]);
        k = k + 1;
    }
    io.write_line_i64(@as(i64, total));
    return 0;
}
""",
    },
    "dot_f32_32m": {
        "desc": "simd_f32.dot_f32 4,096 x 8,000 (32M f32, SSE2)",
        "jig": """
import sf32 = "std/simd_f32";
import io = "std/io";
pub spec fn main() -> i32 caps(io.stdout);
pub impl fn main() -> i32 caps(io.stdout) {
    var a: [4096]f32 = [0.0; 4096];
    var b: [4096]f32 = [0.0; 4096];
    var i: usize = 0;
    var x: f32 = 1.0;
    while (i < 4096) {
        a[i] = x;
        b[i] = @as(f32, 0.5);
        x = x + @as(f32, 0.00025);
        i = i + 1;
    }
    var acc: f32 = 0.0;
    var k: usize = 0;
    while (k < 8000) {
        acc = acc + sf32.dot_f32(a[0..4096], b[0..4096]);
        k = k + 1;
    }
    io.write_line_i64(@as(i64, @bitCast(u32, acc)));
    return 0;
}
""",
    },
}


def run_med(exe, trials=5):
    times = []
    out = None
    for _ in range(trials):
        t0 = time.perf_counter()
        r = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
        t1 = time.perf_counter()
        times.append((t1 - t0) * 1000.0)
        out = r.stdout.strip()
    return statistics.median(times), out


def main():
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        print(f"{'Benchmark':<18} {'c11-debug(scalar)':>18} {'c11-proven(SIMD)':>18} {'qbe-proven(SIMD)':>18} {'Speedup(c11)':>14} {'Parity':>8}")
        print("-" * 98)
        for name, spec in BENCHMARKS.items():
            src = td / f"{name}.jig"
            src.write_text(spec["jig"])
            exes = {}
            for tag, backend, opt in [
                ("c11-debug", "c11", "debug"),
                ("c11-proven", "c11", "proven"),
                ("qbe-proven", "qbe", "proven"),
            ]:
                out_bin = td / f"{name}_{tag}"
                subprocess.run(
                    [str(JIG), "build", f"--backend={backend}", f"--opt={opt}", "-o", str(out_bin), str(src)],
                    check=True,
                    capture_output=True,
                )
                exes[tag] = out_bin

            t_dbg, o_dbg = run_med(exes["c11-debug"], trials=3)
            t_c11, o_c11 = run_med(exes["c11-proven"], trials=5)
            t_qbe, o_qbe = run_med(exes["qbe-proven"], trials=5)
            parity = "OK" if (o_dbg == o_c11 == o_qbe) else f"DIFF({o_dbg}/{o_c11}/{o_qbe})"
            sp = t_dbg / t_c11 if t_c11 > 0 else 0.0
            print(f"{name:<18} {t_dbg:>15.2f} ms {t_c11:>15.2f} ms {t_qbe:>15.2f} ms {sp:>13.1f}x {parity:>8}")
            if parity != "OK":
                raise SystemExit(1)


if __name__ == "__main__":
    main()
