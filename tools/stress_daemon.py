#!/usr/bin/env python3
"""
Wave 3 M16 T16.4: Long-running stress & memory leak gate for `jig serve --agent`.
Implements Spec 06 §4:
  - 20-module diamond project graph pre-loaded into the daemon cache
  - 50 warm-up iterations before snapshotting RSS_start
  - 5,000 alternating buggy / fixed `patch_impl -> check -> verify` cycles
  - `jig/get_context_slice` every 100th iteration
  - Asserts:
      * (RSS_end - RSS_start) < 5.0 MB
      * incremental check + verify p99 < 50.0 ms
      * zero daemon crashes and zero stray child processes after shutdown
"""
import json
import pathlib
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"

WARMUP_ITERS = 50
TOTAL_ITERS = 5000
MAX_RSS_DRIFT_MB = 5.0
MAX_P99_MS = 50.0


def read_rss_mb(pid: int) -> float:
    status_path = pathlib.Path(f"/proc/{pid}/status")
    for line in status_path.read_text(encoding="utf-8").splitlines():
        if line.startswith("VmRSS:"):
            parts = line.split()
            return int(parts[1]) / 1024.0
    raise RuntimeError(f"VmRSS not found in {status_path}")


def rpc_call(proc: subprocess.Popen, req_id: int, method: str, params: dict) -> tuple[dict, float]:
    t0 = time.perf_counter()
    msg = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n"
    proc.stdin.write(msg)
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            stderr = proc.stderr.read() if proc.stderr else ""
            raise RuntimeError(f"daemon exited early during {method}: {stderr}")
        s = line.strip()
        if not s:
            continue
        dt_ms = (time.perf_counter() - t0) * 1000.0
        return json.loads(s), dt_ms


def percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    idx = int(round((pct / 100.0) * (len(sorted_vals) - 1)))
    idx = max(0, min(len(sorted_vals) - 1, idx))
    return sorted_vals[idx]


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)

        # Build a 20-module diamond project graph (mod_0..mod_19)
        # mod_0: leaf with contract
        # mod_1..mod_18: layers importing earlier modules
        # mod_19: top target module with spec + impl alternated in the stress loop
        (td_path / "mod_0.jig").write_text(
            """spec fn leaf_inc(in x: i64) -> i64 caps(pure)
    requires x >= 0;
    requires x < 1000000;
    ensures result == x + 1;
;
impl fn leaf_inc(in x: i64) -> i64 caps(pure) {
    return x + 1;
}
""",
            encoding="utf-8",
        )
        for i in range(1, 19):
            prev_a = (i - 1) if i == 1 else (i - 2)
            prev_b = i - 1
            imports = f'import a = "./mod_{prev_a}.jig";\n'
            if prev_b != prev_a:
                imports += f'import b = "./mod_{prev_b}.jig";\n'
            (td_path / f"mod_{i}.jig").write_text(
                f"""{imports}impl fn step_{i}(in x: i64) -> i64 caps(pure) {{
    return x + {i};
}}
""",
                encoding="utf-8",
            )

        target = td_path / "mod_19.jig"
        target.write_text(
            """import left = "./mod_17.jig";
import right = "./mod_18.jig";

spec fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure)
    requires x >= 0;
    requires y >= 0;
    requires x + y <= 1000;
    ensures result == x + y;
    ensures result <= 1000;
;

impl fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure) {
    return x + y;
}
""",
            encoding="utf-8",
        )

        buggy_impl = """impl fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure) {
    return x + y + 1;
}"""
        fixed_impl = """impl fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure) {
    return x + y;
}"""

        proc = subprocess.Popen(
            [str(JIG_BIN), "serve", "--agent"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            req_id = 1
            # Pre-load all 20 modules into daemon cache
            for i in range(20):
                r, _ = rpc_call(proc, req_id, "jig/check", {"file": str(td_path / f"mod_{i}.jig")})
                req_id += 1
                assert r["result"]["ok"] is True, f"preload mod_{i} failed: {r}"

            # Get locked spec hash once
            r_spec, _ = rpc_call(proc, req_id, "jig/get_spec", {"file": str(target), "decl_id": "clamped_add"})
            req_id += 1
            spec_hash = r_spec["result"]["spec_hash"]
            assert spec_hash and len(spec_hash) == 64

            # Warm-up cycles before baseline RSS snapshot
            for i in range(WARMUP_ITERS):
                use_buggy = (i % 2 == 0)
                src = buggy_impl if use_buggy else fixed_impl
                r_p, _ = rpc_call(
                    proc, req_id, "jig/patch_impl",
                    {"file": str(target), "decl_id": "clamped_add", "new_impl_source": src},
                )
                req_id += 1
                assert r_p["result"]["applied"] is True
                r_c, _ = rpc_call(proc, req_id, "jig/check", {"file": str(target)})
                req_id += 1
                assert r_c["result"]["ok"] is True
                r_v, _ = rpc_call(proc, req_id, "jig/verify", {"file": str(target)})
                req_id += 1
                if use_buggy:
                    assert r_v["result"]["ok"] is False
                else:
                    assert r_v["result"]["ok"] is True

            rss_start_mb = read_rss_mb(proc.pid)
            t_wall0 = time.perf_counter()
            check_verify_ms: list[float] = []
            rss_samples: list[float] = [rss_start_mb]

            for i in range(TOTAL_ITERS):
                use_buggy = (i % 2 == 0)
                src = buggy_impl if use_buggy else fixed_impl
                r_p, _ = rpc_call(
                    proc, req_id, "jig/patch_impl",
                    {"file": str(target), "decl_id": "clamped_add", "new_impl_source": src},
                )
                req_id += 1
                assert r_p["result"]["applied"] is True, f"iter {i} patch failed: {r_p}"

                r_c, dt_c = rpc_call(proc, req_id, "jig/check", {"file": str(target)})
                req_id += 1
                assert r_c["result"]["ok"] is True, f"iter {i} check failed: {r_c}"

                r_v, dt_v = rpc_call(proc, req_id, "jig/verify", {"file": str(target)})
                req_id += 1
                if use_buggy:
                    assert r_v["result"]["ok"] is False, f"iter {i} buggy verify unexpectedly passed"
                    diags = r_v["result"]["diagnostics"]
                    assert diags and diags[0]["error_code"] == "E_SMT_POSTCONDITION_FAILED", f"iter {i} diag={diags}"
                    assert diags[0]["counterexample"] is not None, f"iter {i} missing counterexample"
                else:
                    assert r_v["result"]["ok"] is True, f"iter {i} fixed verify failed: {r_v}"
                    assert r_v["result"]["stats"]["smt_refuted"] == 0

                check_verify_ms.append(dt_c + dt_v)

                if (i + 1) % 100 == 0:
                    r_sl, _ = rpc_call(
                        proc, req_id, "jig/get_context_slice",
                        {"file": str(target), "decl_id": "clamped_add"},
                    )
                    req_id += 1
                    assert r_sl["result"]["target_decl_id"] == "clamped_add"
                    assert r_sl["result"]["spec_hash"] == spec_hash
                    rss_samples.append(read_rss_mb(proc.pid))

            rss_end_mb = read_rss_mb(proc.pid)
            wall_s = time.perf_counter() - t_wall0
            rss_drift_mb = rss_end_mb - rss_start_mb

            rpc_call(proc, req_id, "shutdown", {})
            proc.wait(timeout=5)
            daemon_pid = proc.pid
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            daemon_pid = proc.pid

        # Ensure zero stray child processes (e.g. hung Z3)
        pgrep = subprocess.run(["pgrep", "-P", str(daemon_pid)], capture_output=True, text=True)
        child_pids = [p for p in pgrep.stdout.strip().splitlines() if p]

        sorted_lat = sorted(check_verify_ms)
        p50 = percentile(sorted_lat, 50)
        p95 = percentile(sorted_lat, 95)
        p99 = percentile(sorted_lat, 99)
        mean_ms = statistics.fmean(sorted_lat)

        print("=== Wave 3 M16 Daemon Stress Benchmark (5,000 cycles, 20-module diamond) ===")
        print(f"Wall time:            {wall_s:.2f} s ({TOTAL_ITERS} cycles)")
        print(f"RSS_start (post-50):  {rss_start_mb:.2f} MB")
        print(f"RSS_end (post-5000):  {rss_end_mb:.2f} MB")
        print(f"RSS_drift:            {rss_drift_mb:+.2f} MB (limit < {MAX_RSS_DRIFT_MB:.1f} MB)")
        print(f"RSS_peak:             {max(rss_samples):.2f} MB")
        print(f"Latency (check+ver):  mean={mean_ms:.2f} ms | p50={p50:.2f} ms | p95={p95:.2f} ms | p99={p99:.2f} ms (limit < {MAX_P99_MS:.1f} ms)")
        print(f"Stray child PIDs:     {len(child_pids)}")

        errors = []
        if rss_drift_mb >= MAX_RSS_DRIFT_MB:
            errors.append(f"RSS drift {rss_drift_mb:.2f} MB >= {MAX_RSS_DRIFT_MB:.1f} MB")
        if p99 >= MAX_P99_MS:
            errors.append(f"p99 latency {p99:.2f} ms >= {MAX_P99_MS:.1f} ms")
        if child_pids:
            errors.append(f"stray child processes remain: {child_pids}")
        if errors:
            for e in errors:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        print("[PASS] stress_daemon.py passed all Spec 06 §4 thresholds")
    return 0


if __name__ == "__main__":
    sys.exit(main())
