#!/usr/bin/env python3
"""End-to-end verification suite for the 4-module examples/resp_kv flagship."""
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(ROOT, "zig-out", "bin", "jig")
RESP_DIR = os.path.join(ROOT, "examples", "resp_kv")
MODULES = ["protocol", "store", "router", "main"]
EXPECTED_STDOUT = [
    "+PONG",
    "+OK",
    "11",
    "11",
    "1",
    "$-1",
    "-ERR unknown frame",
]


def run(cmd):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=30)


def main():
    assert os.path.isfile(JIG), f"missing jig binary at {JIG}"

    # 1. Verify all 4 modules under --forbid-unsafe --lock-specs
    for m in MODULES:
        jig_path = os.path.join(RESP_DIR, f"{m}.jig")
        lock_path = os.path.join(RESP_DIR, f"{m}.lock.json")
        res = run([JIG, "verify", "--forbid-unsafe", "--lock-specs", lock_path, jig_path, "--format=json"])
        assert res.returncode == 0, f"{m} verify failed ({res.returncode}): {res.stdout}\n{res.stderr}"
        data = json.loads(res.stdout)
        assert data.get("ok") is True, f"{m} ok != true: {data}"
        assert data["stats"]["smt_refuted"] == 0, f"{m} refuted > 0: {data}"
        print(f"  [PASS] verify {m}.jig ({data['stats']['smt_proved']}/{data['stats']['smt_obligations']} Z3 proved)")

    # 2. Backend stdout parity (c11 & qbe required; zig verified too)
    with tempfile.TemporaryDirectory(prefix="jig_resp_kv_") as tmp:
        outputs = {}
        for backend in ["c11", "qbe", "zig"]:
            out_bin = os.path.join(tmp, f"resp_kv_{backend}")
            res_b = run([JIG, "build", f"--backend={backend}", os.path.join(RESP_DIR, "main.jig"), "-o", out_bin])
            assert res_b.returncode == 0, f"build {backend} failed: {res_b.stdout}\n{res_b.stderr}"
            res_r = run([out_bin])
            assert res_r.returncode == 0, f"run {backend} failed ({res_r.returncode}): {res_r.stderr}"
            lines = [line for line in res_r.stdout.splitlines() if line != ""]
            assert lines == EXPECTED_STDOUT, f"{backend} stdout mismatch: {lines} != {EXPECTED_STDOUT}"
            outputs[backend] = lines
            print(f"  [PASS] backend={backend} stdout matches golden ({len(lines)} lines)")
        assert outputs["c11"] == outputs["qbe"] == outputs["zig"]

        # 3. Editing impl fn body preserves interface_hash
        store_src = os.path.join(RESP_DIR, "store.jig")
        res_h1 = run([JIG, "interface-summary", store_src])
        assert res_h1.returncode == 0, res_h1.stderr
        h1 = json.loads(res_h1.stdout)["interface_hash"]

        store_tmp = os.path.join(tmp, "store.jig")
        with open(store_src, "r", encoding="utf-8") as f:
            src_text = f.read()
        edited = src_text.replace("let next: i64 = cur + 1;", "let step: i64 = 1;\n    let next: i64 = cur + step;")
        assert edited != src_text
        with open(store_tmp, "w", encoding="utf-8") as f:
            f.write(edited)
        res_h2 = run([JIG, "interface-summary", store_tmp])
        assert res_h2.returncode == 0, res_h2.stderr
        h2 = json.loads(res_h2.stdout)["interface_hash"]
        assert h1 == h2, f"interface_hash changed after impl edit: {h1} != {h2}"
        print(f"  [PASS] impl-only edit preserves interface_hash ({h1[:12]}...)")

        # 4. Tampering spec fn triggers E_SPEC_LOCK_MISMATCH
        store_tampered = os.path.join(tmp, "store_tampered.jig")
        tampered = src_text.replace("requires idx.count <= 16;", "requires idx.count <= 32;", 1)
        assert tampered != src_text
        with open(store_tampered, "w", encoding="utf-8") as f:
            f.write(tampered)
        store_lock = os.path.join(RESP_DIR, "store.lock.json")
        res_t = run([JIG, "verify", "--forbid-unsafe", "--lock-specs", store_lock, store_tampered, "--format=json"])
        assert res_t.returncode != 0, "tampered spec unexpectedly succeeded"
        assert "E_SPEC_LOCK_MISMATCH" in (res_t.stdout + res_t.stderr), (
            f"expected E_SPEC_LOCK_MISMATCH, got:\n{res_t.stdout}\n{res_t.stderr}"
        )
        print("  [PASS] tampered spec rejected with E_SPEC_LOCK_MISMATCH")

    print("PASS: test_resp_kv.py (all 4 checks passed)")


if __name__ == "__main__":
    main()
