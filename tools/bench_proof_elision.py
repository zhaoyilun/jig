#!/usr/bin/env python3
"""
T43.4: Proof-Guided Check Elision & C99 restrict Differential Parity Benchmark.

Verifies identical stdout and exit codes across:
  1. zig (reference)
  2. c11 --opt=safe
  3. c11 --opt=proven
  4. qbe --opt=safe
  5. qbe --opt=proven

Workloads:
  - tests/golden/soundness/S62_c11_restrict_and_proven_parity.jig
  - examples/resp_kv/main.jig
  - tests/golden/pass/37_sha256_nist_parity.jig (stdlib/sha256.jig)

Also verifies S61_proven_elision_keeps_unproved_trap.jig:
  - elides proved checks under --opt=proven (elided_bounds_checks >= 1,
    elided_overflow_checks >= 1, elided_div_checks >= 1)
  - STILL traps with non-zero exit code on unproved OOB access under both c11 and qbe.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JIG = ROOT / "zig-out" / "bin" / "jig"

CONFIGS = [
    ("zig", ["--backend=zig"]),
    ("c11-safe", ["--backend=c11", "--opt=safe"]),
    ("c11-proven", ["--backend=c11", "--opt=proven"]),
    ("qbe-safe", ["--backend=qbe", "--opt=safe"]),
    ("qbe-proven", ["--backend=qbe", "--opt=proven"]),
]

WORKLOADS = [
    ("S62_restrict_proven", ROOT / "tests/golden/soundness/S62_c11_restrict_and_proven_parity.jig"),
    ("resp_kv_core", ROOT / "examples/resp_kv/main.jig"),
    ("stdlib_sha256", ROOT / "tests/golden/pass/37_sha256_nist_parity.jig"),
]

S61_PATH = ROOT / "tests/golden/soundness/S61_proven_elision_keeps_unproved_trap.jig"


def run_build_and_exec(jig_file: Path, label: str, flags: list[str], tmpdir: Path, iters: int = 5):
    bin_path = tmpdir / f"{jig_file.stem}_{label}"
    cmd = [str(JIG), "build", "--format=json", *flags, "-o", str(bin_path), str(jig_file)]
    res = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"build failed for {jig_file.name} [{label}]:\nstdout={res.stdout}\nstderr={res.stderr}")
    data = json.loads(res.stdout)
    if not data.get("ok", False):
        raise RuntimeError(f"build ok=false for {jig_file.name} [{label}]: {res.stdout}")
    stats = data.get("stats", {})

    times_ms = []
    out_stdout = None
    out_rc = None
    for _ in range(iters):
        t0 = time.perf_counter()
        run = subprocess.run([str(bin_path)], cwd=str(ROOT), capture_output=True, text=True)
        t1 = time.perf_counter()
        times_ms.append((t1 - t0) * 1000.0)
        if out_stdout is None:
            out_stdout = run.stdout
            out_rc = run.returncode
        elif run.stdout != out_stdout or run.returncode != out_rc:
            raise RuntimeError(f"non-deterministic execution for {jig_file.name} [{label}]")
    median_ms = sorted(times_ms)[len(times_ms) // 2]
    return {
        "rc": out_rc,
        "stdout": out_stdout,
        "median_ms": median_ms,
        "stats": stats,
    }


def main() -> int:
    if not JIG.exists():
        print(f"ERROR: jig binary not found at {JIG}", file=sys.stderr)
        return 1

    failures = 0
    with tempfile.TemporaryDirectory(prefix="jig_bench_elision_") as td:
        tmpdir = Path(td)

        # 1. Verify S61 unproved trap retention under --opt=proven
        print("=== S61 Unproved Trap Soundness Check ===")
        for label, flags in [("c11-proven", ["--backend=c11", "--opt=proven"]),
                             ("qbe-proven", ["--backend=qbe", "--opt=proven"])]:
            r = run_build_and_exec(S61_PATH, label, flags, tmpdir, iters=1)
            st = r["stats"]
            elided_total = st.get("elided_bounds_checks", 0) + st.get("elided_overflow_checks", 0) + st.get("elided_div_checks", 0)
            ok = (
                r["rc"] != 0
                and st.get("elided_bounds_checks", 0) >= 1
                and st.get("elided_overflow_checks", 0) >= 1
                and st.get("elided_div_checks", 0) >= 1
                and st.get("retained_checks", 0) >= 1
            )
            status = "PASS" if ok else "FAIL"
            if not ok:
                failures += 1
            print(
                f"  [{status}] S61 ({label}): rc={r['rc']} (expected !=0), "
                f"elided(bounds={st.get('elided_bounds_checks', 0)}, ovf={st.get('elided_overflow_checks', 0)}, div={st.get('elided_div_checks', 0)}), "
                f"retained={st.get('retained_checks', 0)}, total_elided={elided_total}"
            )

        # 2. Verify 5-way parity across S62, resp_kv core, and stdlib/sha256
        print("\n=== 5-Way Differential Parity & Proof-Elision Telemetry ===")
        for wname, wpath in WORKLOADS:
            results = {}
            for label, flags in CONFIGS:
                results[label] = run_build_and_exec(wpath, label, flags, tmpdir, iters=5)

            ref = results["zig"]
            parity_ok = True
            for label, _ in CONFIGS[1:]:
                cur = results[label]
                if cur["rc"] != ref["rc"] or cur["stdout"] != ref["stdout"]:
                    parity_ok = False
                    failures += 1
                    print(f"  [FAIL] {wname}: {label} diverged from zig! rc={cur['rc']} vs {ref['rc']}")

            if wname == "S62_restrict_proven":
                c11_p = results["c11-proven"]["stats"]
                qbe_p = results["qbe-proven"]["stats"]
                if c11_p.get("proved_restrict_params", 0) < 3:
                    parity_ok = False
                    failures += 1
                    print(f"  [FAIL] S62 expected proved_restrict_params >= 3 on c11-proven, got {c11_p.get('proved_restrict_params', 0)}")
                if c11_p.get("elided_bounds_checks", 0) < 2 or qbe_p.get("elided_bounds_checks", 0) < 2:
                    parity_ok = False
                    failures += 1
                    print("  [FAIL] S62 expected elided_bounds_checks >= 2 on both c11-proven and qbe-proven")

            status = "PASS" if parity_ok else "FAIL"
            print(f"  [{status}] {wname} (exit={ref['rc']}, 5/5 identical stdout):")
            for label, _ in CONFIGS:
                r = results[label]
                st = r["stats"]
                print(
                    f"      {label:11s}: {r['median_ms']:6.2f} ms | "
                    f"elided(b={st.get('elided_bounds_checks', 0)}, o={st.get('elided_overflow_checks', 0)}, d={st.get('elided_div_checks', 0)}) | "
                    f"retained={st.get('retained_checks', 0)} | restrict={st.get('proved_restrict_params', 0)}"
                )

    print(f"\nProof-Elision Parity Benchmark Summary: {'ALL PASSED' if failures == 0 else f'{failures} FAILED'}")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
