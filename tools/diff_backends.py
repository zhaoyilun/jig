#!/usr/bin/env python3
"""
Wave 4 M19/M20 differential backend parity harness (`tools/diff_backends.py`).
Compiles and executes Jig programs across selected backends (e.g. `zig,c11,qbe,llvm`)
and asserts 100% exit-code and stdout parity.
"""
import argparse
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"


def run_backend(backend: str, jig_file: pathlib.Path, out_bin: pathlib.Path) -> tuple[int, str, str]:
    bld = subprocess.run(
        [str(JIG_BIN), "build", f"--backend={backend}", "-o", str(out_bin), str(jig_file)],
        capture_output=True,
        text=True,
    )
    if bld.returncode != 0:
        return (1000 + bld.returncode, "", f"BUILD_FAIL: {bld.stderr.strip()}")
    run = subprocess.run([str(out_bin)], capture_output=True, text=True, timeout=10)
    return (run.returncode, run.stdout, run.stderr)


def collect_fixtures() -> list[pathlib.Path]:
    fixtures: list[pathlib.Path] = []
    for folder in ("tests/golden/pass", "tests/golden/verify-pass"):
        p = ROOT / folder
        if p.exists():
            fixtures.extend(sorted(p.glob("*.jig")))
    fd = ROOT / "examples" / "frame_decoder.jig"
    if fd.exists():
        fixtures.append(fd)
    return fixtures


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--backends", default="zig,c11", help="Comma-separated backends")
    args = ap.parse_args()
    backends = [b.strip() for b in args.backends.split(",") if b.strip()]
    if len(backends) < 2:
        print("Need at least 2 backends to diff", file=sys.stderr)
        return 2

    fixtures = collect_fixtures()
    passed = 0
    failed = 0

    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)

        # Positive parity fixtures
        for idx, fx in enumerate(fixtures):
            results: dict[str, tuple[int, str, str]] = {}
            for b in backends:
                out_bin = td_path / f"fx_{idx}_{b}"
                results[b] = run_backend(b, fx, out_bin)
            ref = backends[0]
            ref_rc, ref_out, ref_err = results[ref]
            mismatch = False
            for b in backends[1:]:
                b_rc, b_out, b_err = results[b]
                if b_rc != ref_rc or b_out != ref_out:
                    mismatch = True
                    print(f"[DIFF FAIL] {fx.relative_to(ROOT)}")
                    print(f"  {ref}: rc={ref_rc} stdout={ref_out!r} stderr={ref_err!r}")
                    print(f"  {b}:   rc={b_rc} stdout={b_out!r} stderr={b_err!r}")
            if not mismatch:
                passed += 1
                print(f"[PARITY OK] {fx.relative_to(ROOT)} ({','.join(backends)} rc={ref_rc})")
            else:
                failed += 1

        # Negative runtime trap parity fixtures (both backends must trap non-zero)
        traps = [
            (
                "trap_div_zero.jig",
                "impl fn f(a: i64, b: i64) -> i64 caps(pure) { return a / b; }\n"
                "impl fn main() -> void caps(io.stdout) { println_i64(f(10, 0)); }\n",
            ),
            (
                "trap_overflow.jig",
                "impl fn f(a: i64, b: i64) -> i64 caps(pure) { return a + b; }\n"
                "impl fn main() -> void caps(io.stdout) { println_i64(f(9223372036854775807, 1)); }\n",
            ),
            (
                "trap_slice_oob.jig",
                "impl fn f(s: []const i64, i: usize) -> i64 caps(pure) { return s[i]; }\n"
                "impl fn main() -> void caps(io.stdout) { let data: [2]i64 = [1, 2]; println_i64(f(data[0..2], 5)); }\n",
            ),
        ]
        for tname, tsrc in traps:
            tf = td_path / tname
            tf.write_text(tsrc, encoding="utf-8")
            results = {}
            for b in backends:
                results[b] = run_backend(b, tf, td_path / f"{tname}_{b}")
            ok = all(r[0] != 0 and r[0] < 1000 for r in results.values())
            if ok:
                passed += 1
                rcs = ", ".join(f"{b}={results[b][0]}" for b in backends)
                print(f"[TRAP OK]   {tname} ({rcs})")
            else:
                failed += 1
                print(f"[TRAP FAIL] {tname}: {results}")

    print(f"\nDifferential Backend Parity Summary ({','.join(backends)}): {passed}/{passed + failed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
