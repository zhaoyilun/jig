#!/usr/bin/env python3
"""
Milestone 4 E2E test & incremental latency benchmark for `jig serve --agent`.
Exercises:
  1. Multi-file cache warm-up (5 sibling modules + buggy RingBuf.pushSlice)
  2. `verify` -> real Z3 E_SMT_POSTCONDITION_FAILED + counterexample
  3. `get_spec` -> SHA-256 spec hash
  4. `patch_impl` -> atomic body replacement with spec-lock verification
  5. incremental `check` + `verify` -> Z3 proves 3/3 obligations (0 refuted)
  6. `build` -> real native binary executed, stdout == "10\\n"
"""
import json
import pathlib
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"


def rpc_call(proc: subprocess.Popen, req_id: int, method: str, params: dict) -> tuple[dict, float]:
    t0 = time.perf_counter()
    msg = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}) + "\n"
    proc.stdin.write(msg)
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError(f"daemon exited early during {method}")
        s = line.strip()
        if not s:
            continue
        dt_ms = (time.perf_counter() - t0) * 1000.0
        return json.loads(s), dt_ms


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        # Create 5 sibling modules to simulate a multi-file project in daemon cache
        sibling_files = []
        for idx in range(1, 6):
            sf = td_path / f"mod_{idx}.jig"
            sf.write_text(f"impl fn helper_{idx}(in x: i64) -> i64 caps(pure) {{ return x + {idx}; }}\n", encoding="utf-8")
            sibling_files.append(sf)

        ringbuf_file = td_path / "ringbuf.jig"
        ringbuf_file.write_text(
            """spec fn ringbuf_push_slice(in len: i64, in cap: i64, in n: i64) -> i64 caps(pure)
    requires len >= 0;
    requires cap >= 0;
    requires n >= 0;
    requires len + n <= cap;
    ensures result == old(len) + n;
    ensures result <= cap;
;

impl fn ringbuf_push_slice(in len: i64, in cap: i64, in n: i64) -> i64 caps(pure) {
    let next_len: i64 = len + n + 1;
    if (next_len > cap) {
        return cap;
    } else {
        return next_len;
    }
}

impl fn main() -> void caps(io.stdout) {
    println_i64(ringbuf_push_slice(3, 16, 7));
}
""",
            encoding="utf-8",
        )
        out_bin = td_path / "ringbuf_app"

        proc = subprocess.Popen(
            [str(JIG_BIN), "serve", "--agent"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            # 1. Warm up multi-file cache
            req_id = 1
            for sf in sibling_files:
                r, _ = rpc_call(proc, req_id, "jig/check", {"file": str(sf)})
                req_id += 1
                assert r["result"]["ok"] is True

            # 2. Verify buggy ringbuf -> must get real Z3 counterexample
            r_fail, t_verify_fail = rpc_call(proc, req_id, "jig/verify", {"file": str(ringbuf_file)})
            req_id += 1
            assert r_fail["result"]["ok"] is False
            ce = r_fail["result"]["diagnostics"][0]["counterexample"]
            assert ce and ce["solver"] == "z3" and ce["model"] is not None

            # 3. Get locked spec hash
            r_spec, _ = rpc_call(proc, req_id, "jig/get_spec", {"file": str(ringbuf_file), "decl_id": "ringbuf_push_slice"})
            req_id += 1
            spec_hash = r_spec["result"]["spec_hash"]
            assert spec_hash and len(spec_hash) == 64

            # 4. Atomic patch_impl with fix
            fixed_impl = """impl fn ringbuf_push_slice(in len: i64, in cap: i64, in n: i64) -> i64 caps(pure) {
    let next_len: i64 = len + n;
    if (next_len > cap) {
        return cap;
    } else {
        return next_len;
    }
}"""
            r_patch, t_patch = rpc_call(
                proc,
                req_id,
                "jig/patch_impl",
                {"file": str(ringbuf_file), "decl_id": "ringbuf_push_slice", "new_impl_source": fixed_impl},
            )
            req_id += 1
            assert r_patch["result"]["applied"] is True and r_patch["result"]["spec_hash_verified"] is True

            # 5. Incremental check + verify
            r_chk, t_chk = rpc_call(proc, req_id, "jig/check", {"file": str(ringbuf_file)})
            req_id += 1
            assert r_chk["result"]["ok"] is True

            r_ok, t_verify_ok = rpc_call(proc, req_id, "jig/verify", {"file": str(ringbuf_file)})
            req_id += 1
            assert (
                r_ok["result"]["ok"] is True
                and r_ok["result"]["stats"]["smt_obligations"] >= 3
                and r_ok["result"]["stats"]["smt_proved"] == r_ok["result"]["stats"]["smt_obligations"]
                and r_ok["result"]["stats"]["smt_refuted"] == 0
            )

            # 6. Build native binary & run it
            r_bld, t_bld = rpc_call(proc, req_id, "jig/build", {"file": str(ringbuf_file), "output": str(out_bin)})
            req_id += 1
            assert r_bld["result"]["ok"] is True

            run_res = subprocess.run([str(out_bin)], capture_output=True, text=True)
            assert run_res.returncode == 0 and run_res.stdout == "10\n"

            # 7. M16: get_context_slice returns spec_hash, dependencies, source_excerpt
            r_slice, _ = rpc_call(proc, req_id, "jig/get_context_slice", {"file": str(ringbuf_file), "decl_id": "ringbuf_push_slice"})
            req_id += 1
            assert r_slice["result"]["target_decl_id"] == "ringbuf_push_slice"
            assert r_slice["result"]["spec_hash"] == spec_hash
            assert len(r_slice["result"]["source_excerpt"]) > 0

            # 8. M16: patch_impl anti-injection (extra decl rejected) & spec_hash mismatch rejected
            injected_impl = fixed_impl + "\nspec fn rogue(in x: i64) -> i64 caps(pure) ensures result == x;;"
            r_inj, _ = rpc_call(
                proc,
                req_id,
                "jig/patch_impl",
                {"file": str(ringbuf_file), "decl_id": "ringbuf_push_slice", "new_impl_source": injected_impl},
            )
            req_id += 1
            assert r_inj["result"]["applied"] is False, f"expected anti-injection reject, got {r_inj}"

            r_bad_hash, _ = rpc_call(
                proc,
                req_id,
                "jig/patch_impl",
                {
                    "file": str(ringbuf_file),
                    "decl_id": "ringbuf_push_slice",
                    "new_impl_source": fixed_impl,
                    "expected_spec_hash": "0" * 64,
                },
            )
            req_id += 1
            assert r_bad_hash["result"]["applied"] is False, f"expected spec-hash mismatch reject, got {r_bad_hash}"

            # 9. M16: 2-file patch_batch rolls back completely when second patch fails
            sf1_before = sibling_files[0].read_text(encoding="utf-8")
            rb_before = ringbuf_file.read_text(encoding="utf-8")
            r_batch_fail, _ = rpc_call(
                proc,
                req_id,
                "jig/patch_batch",
                {
                    "patches": [
                        {
                            "file": str(sibling_files[0]),
                            "decl_id": "helper_1",
                            "new_impl_source": "impl fn helper_1(in x: i64) -> i64 caps(pure) { return x + 99; }",
                        },
                        {
                            "file": str(ringbuf_file),
                            "decl_id": "ringbuf_push_slice",
                            "new_impl_source": fixed_impl,
                            "expected_spec_hash": "f" * 64,
                        },
                    ]
                },
            )
            req_id += 1
            assert r_batch_fail["result"]["applied"] is False, f"expected patch_batch rollback, got {r_batch_fail}"
            assert sibling_files[0].read_text(encoding="utf-8") == sf1_before, "file 1 was mutated despite batch failure!"
            assert ringbuf_file.read_text(encoding="utf-8") == rb_before, "file 2 was mutated despite batch failure!"

            # Acceptance fix regression: daemon check MUST run tir_lower + borrow_check
            sink_file = pathlib.Path("tests/golden/expect-error/36_branch_sink_double_use.jig").resolve()
            r_sink, _ = rpc_call(proc, req_id, "jig/check", {"file": str(sink_file)})
            req_id += 1
            assert r_sink["result"]["ok"] is False, f"expected daemon to catch E_USE_AFTER_SINK, got {r_sink}"
            assert any(d["error_code"] == "E_USE_AFTER_SINK" for d in r_sink["result"]["diagnostics"]), f"missing E_USE_AFTER_SINK: {r_sink}"

            alias_file = pathlib.Path("tests/golden/expect-error/11_mut_alias.jig").resolve()
            r_alias, _ = rpc_call(proc, req_id, "jig/check", {"file": str(alias_file)})
            req_id += 1
            assert r_alias["result"]["ok"] is False, f"expected daemon to catch E_MUT_ALIAS, got {r_alias}"
            assert any(d["error_code"] == "E_MUT_ALIAS" for d in r_alias["result"]["diagnostics"]), f"missing E_MUT_ALIAS: {r_alias}"

            rpc_call(proc, req_id, "shutdown", {})
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)

        print("=== Milestone 4 Agent Daemon E2E & Latency Benchmark ===")
        print(f"[PASS] initial verify (buggy RingBuf):  {t_verify_fail:.2f} ms | counterexample={ce['model']}")
        print(f"[PASS] get_spec (SHA-256):              {spec_hash[:16]}...")
        print(f"[PASS] patch_impl (atomic + spec-lock): {t_patch:.2f} ms")
        print(f"[PASS] incremental check:               {t_chk:.2f} ms")
        print(f"[PASS] incremental verify (Z3 {r_ok['result']['stats']['smt_proved']}/{r_ok['result']['stats']['smt_obligations']}):     {t_verify_ok:.2f} ms")
        print(f"[PASS] build native binary:             {t_bld:.2f} ms | stdout={run_res.stdout.strip()!r}")
        print(f"Total patch_impl -> check -> verify:    {t_patch + t_chk + t_verify_ok:.2f} ms")
        print("[PASS] get_context_slice (spec_hash + excerpt)")
        print("[PASS] patch_impl anti-injection & expected_spec_hash reject")
        print("[PASS] patch_batch 2-file atomic rollback")
        print("[PASS] daemon borrow_check parity (E_USE_AFTER_SINK & E_MUT_ALIAS)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
