#!/usr/bin/env python3
"""
Wave 4 M20 T20.4: Compile latency benchmark across available Jig backends.
Reports live compile wall times for `--backend=c11`, `--backend=zig`, and `--dump-qbe` IL emission.
"""
import pathlib
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"
TARGET = ROOT / "examples" / "frame_decoder.jig"


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)

        # Warm/measure C11 backend (default when `qbe` is absent)
        c11_bin = td_path / "fd_c11"
        t0 = time.perf_counter()
        r_c = subprocess.run([str(JIG_BIN), "build", "--backend=c11", "-o", str(c11_bin), str(TARGET)], capture_output=True, text=True)
        t_c11 = (time.perf_counter() - t0) * 1000.0
        assert r_c.returncode == 0, r_c.stderr

        # Measure Zig reference oracle backend
        zig_bin = td_path / "fd_zig"
        t0 = time.perf_counter()
        r_z = subprocess.run([str(JIG_BIN), "build", "--backend=zig", "-o", str(zig_bin), str(TARGET)], capture_output=True, text=True)
        t_zig = (time.perf_counter() - t0) * 1000.0
        assert r_z.returncode == 0, r_z.stderr

        # Measure QBE SSA IL emission latency
        t0 = time.perf_counter()
        r_q = subprocess.run([str(JIG_BIN), "build", "--dump-qbe", str(TARGET)], capture_output=True, text=True)
        t_qbe = (time.perf_counter() - t0) * 1000.0
        assert r_q.returncode == 0 and "export function w $main()" in r_q.stdout, r_q.stderr

        print("=== Jig v1.0 Backend Compile Latency Benchmark (examples/frame_decoder.jig) ===")
        print(f"  --backend=c11 (gcc -O2):  {t_c11:.2f} ms")
        print(f"  --backend=zig (oracle):   {t_zig:.2f} ms")
        print(f"  --dump-qbe (SSA IL only): {t_qbe:.2f} ms")
        print(f"  Speedup (c11 vs zig):     {t_zig / t_c11:.2f}x faster")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
