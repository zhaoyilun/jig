#!/usr/bin/env python3
"""
Jig Milestone 1 Golden Test Runner.
- Runs `pass/*.jig` through `jig run` and compares exact native stdout.
- Runs `expect-error/*.jig` through `jig check --format=json` and asserts exact `error_code` + JSON schema fields.
- Runs a real end-to-end `lock-specs` tamper detection test (`E_SPEC_LOCK_MISMATCH`).
"""
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"
GOLDEN_DIR = ROOT / "tests" / "golden"

REQUIRED_DIAG_FIELDS = {
    "decl_id",
    "error_code",
    "severity",
    "span",
    "message",
    "conflict_chain",
    "counterexample",
    "context_slice",
}


def parse_directives(path: pathlib.Path) -> dict[str, list[str]]:
    directives: dict[str, list[str]] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s.startswith("//@"):
            continue
        body = s[3:].strip()
        if ":" in body:
            k, v = body.split(":", 1)
            directives.setdefault(k.strip(), []).append(v.strip())
    return directives


def run_pass_tests() -> tuple[int, int]:
    passed = 0
    failed = 0
    for f in sorted((GOLDEN_DIR / "pass").glob("*.jig")):
        dirs = parse_directives(f)
        expected_out = "\n".join(dirs.get("expect-stdout", []))
        if expected_out:
            expected_out += "\n"
        extra_flags = dirs.get("flags", [])
        cmd = [str(JIG_BIN), "run", *extra_flags, str(f)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode == 0 and res.stdout == expected_out:
            print(f"[PASS] {f.relative_to(ROOT)}")
            passed += 1
        else:
            print(f"[FAIL] {f.relative_to(ROOT)} (exit={res.returncode})")
            print(f"  expected stdout: {expected_out!r}")
            print(f"  actual   stdout: {res.stdout!r}")
            if res.stderr:
                print(f"  stderr: {res.stderr.strip()}")
            failed += 1
    return passed, failed


def run_error_tests() -> tuple[int, int]:
    passed = 0
    failed = 0
    for f in sorted((GOLDEN_DIR / "expect-error").glob("*.jig")):
        dirs = parse_directives(f)
        expected_code = dirs["expect-error"][0]
        extra_flags = dirs.get("flags", [])
        cmd = [str(JIG_BIN), "check", "--format=json", *extra_flags, str(f)]
        res = subprocess.run(cmd, capture_output=True, text=True)
        try:
            payload = json.loads(res.stdout)
        except json.JSONDecodeError:
            print(f"[FAIL] {f.relative_to(ROOT)} (invalid JSON stdout: {res.stdout!r}, stderr: {res.stderr!r})")
            failed += 1
            continue

        diags = payload.get("diagnostics", [])
        codes = [d.get("error_code") for d in diags]
        schema_ok = all(REQUIRED_DIAG_FIELDS.issubset(d.keys()) for d in diags)
        if res.returncode != 0 and payload.get("ok") is False and expected_code in codes and schema_ok:
            print(f"[PASS] {f.relative_to(ROOT)} -> {expected_code}")
            passed += 1
        else:
            print(f"[FAIL] {f.relative_to(ROOT)} (expected={expected_code}, got={codes}, exit={res.returncode}, schema_ok={schema_ok})")
            failed += 1
    return passed, failed


def run_spec_lock_test() -> tuple[int, int]:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        orig = GOLDEN_DIR / "pass" / "02_spec_impl_add.jig"
        work_file = td_path / "add.jig"
        tampered_file = td_path / "add_tampered.jig"
        lock_file = td_path / "specs.lock.json"

        shutil.copy2(orig, work_file)
        # 1. Lock original spec
        r1 = subprocess.run([str(JIG_BIN), "lock-specs", str(work_file), "-o", str(lock_file)], capture_output=True, text=True)
        if r1.returncode != 0 or not lock_file.exists():
            print(f"[FAIL] spec-lock-e2e (lock-specs failed: {r1.stderr})")
            return 0, 1

        # 2. Verify unmodified passes
        r2 = subprocess.run([str(JIG_BIN), "check", "--format=json", f"--lock-specs={lock_file}", str(work_file)], capture_output=True, text=True)
        if r2.returncode != 0:
            print(f"[FAIL] spec-lock-e2e (unmodified check failed: {r2.stdout})")
            return 0, 1

        # 3. Tamper with spec contract (weaken ensures)
        src = work_file.read_text(encoding="utf-8")
        tampered = src.replace("ensures result == a + b;", "ensures true;")
        tampered_file.write_text(tampered, encoding="utf-8")
        r3 = subprocess.run([str(JIG_BIN), "check", "--format=json", f"--lock-specs={lock_file}", str(tampered_file)], capture_output=True, text=True)
        payload = json.loads(r3.stdout)
        codes = [d.get("error_code") for d in payload.get("diagnostics", [])]
        if r3.returncode != 0 and "E_SPEC_LOCK_MISMATCH" in codes:
            print("[PASS] spec-lock-e2e (lock -> verify OK -> tamper -> E_SPEC_LOCK_MISMATCH)")
            return 1, 0
        print(f"[FAIL] spec-lock-e2e (expected E_SPEC_LOCK_MISMATCH, got {codes})")
        return 0, 1



def run_verify_tests() -> tuple[int, int]:
    passed = 0
    failed = 0
    for f in sorted((GOLDEN_DIR / "verify-pass").glob("*.jig")):
        dirs = parse_directives(f)
        expected_out = "\n".join(dirs.get("expect-stdout", []))
        if expected_out:
            expected_out += "\n"
        rv = subprocess.run([str(JIG_BIN), "verify", "--format=json", str(f)], capture_output=True, text=True)
        try:
            vp = json.loads(rv.stdout)
        except json.JSONDecodeError:
            print(f"[FAIL] {f.relative_to(ROOT)} (invalid verify JSON: {rv.stdout!r})")
            failed += 1
            continue
        if rv.returncode != 0 or vp.get("ok") is not True:
            print(f"[FAIL] {f.relative_to(ROOT)} (verify failed: {rv.stdout.strip()})")
            failed += 1
            continue
        rr = subprocess.run([str(JIG_BIN), "run", str(f)], capture_output=True, text=True)
        if rr.returncode == 0 and rr.stdout == expected_out:
            print(f"[PASS] {f.relative_to(ROOT)} (Z3 proved={vp['stats']['smt_proved']}, stdout OK)")
            passed += 1
        else:
            print(f"[FAIL] {f.relative_to(ROOT)} (run failed: exit={rr.returncode}, out={rr.stdout!r})")
            failed += 1

    for f in sorted((GOLDEN_DIR / "verify-fail").glob("*.jig")):
        dirs = parse_directives(f)
        expected_code = dirs["expect-error"][0]
        rv = subprocess.run([str(JIG_BIN), "verify", "--format=json", str(f)], capture_output=True, text=True)
        try:
            vp = json.loads(rv.stdout)
        except json.JSONDecodeError:
            print(f"[FAIL] {f.relative_to(ROOT)} (invalid verify JSON: {rv.stdout!r})")
            failed += 1
            continue
        diags = vp.get("diagnostics", [])
        matching = [d for d in diags if d.get("error_code") == expected_code and isinstance(d.get("counterexample"), dict) and d["counterexample"].get("solver") == "z3" and d["counterexample"].get("model")]
        if rv.returncode != 0 and vp.get("ok") is False and matching:
            ce = matching[0]["counterexample"]["model"]
            print(f"[PASS] {f.relative_to(ROOT)} -> {expected_code} (counterexample={ce})")
            passed += 1
        else:
            print(f"[FAIL] {f.relative_to(ROOT)} (expected {expected_code} with Z3 counterexample, got: {rv.stdout.strip()})")
            failed += 1
    return passed, failed


def run_m8_cross_module_test() -> tuple[int, int]:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td)
        src_mod = GOLDEN_DIR / "cross_module" / "math_mod.jig"
        src_app = GOLDEN_DIR / "cross_module" / "app.jig"
        mod_file = td_path / "math_mod.jig"
        app_file = td_path / "app.jig"
        shutil.copy2(src_mod, mod_file)
        shutil.copy2(src_app, app_file)

        # 1. Compute original interface-summary hash
        r1 = subprocess.run([str(JIG_BIN), "interface-summary", str(mod_file)], capture_output=True, text=True)
        if r1.returncode != 0:
            print(f"[FAIL] m8-cross-module (interface-summary failed: {r1.stderr})")
            return 0, 1
        sum1 = json.loads(r1.stdout)

        # 2. Mutate ONLY impl body (keep spec identical) -> interface_hash MUST be unchanged!
        orig_txt = mod_file.read_text(encoding="utf-8")
        mod_file.write_text(orig_txt.replace("return a + a + b;", "return (a * 2) + b;"), encoding="utf-8")
        r2 = subprocess.run([str(JIG_BIN), "interface-summary", str(mod_file)], capture_output=True, text=True)
        sum2 = json.loads(r2.stdout)
        if sum1["interface_hash"] != sum2["interface_hash"]:
            print(f"[FAIL] m8-cross-module (impl edit invalidated interface_hash! {sum1['interface_hash']} != {sum2['interface_hash']})")
            return 0, 1

        # 3. Compile & run cross-module alias.func() natively
        rr = subprocess.run([str(JIG_BIN), "run", str(app_file)], capture_output=True, text=True)
        if rr.returncode == 0 and rr.stdout == "25\n":
            print(f"[PASS] m8-cross-module-e2e (alias.func() stdout=25, impl edit kept interface_hash={sum1['interface_hash'][:12]}...)")
            return 1, 0
        print(f"[FAIL] m8-cross-module (run exit={rr.returncode}, out={rr.stdout!r}, err={rr.stderr!r})")
        return 0, 1

def main() -> int:
    if not JIG_BIN.exists():
        print(f"error: jig binary not found at {JIG_BIN}", file=sys.stderr)
        return 1
    p1, f1 = run_pass_tests()
    p2, f2 = run_error_tests()
    p3, f3 = run_spec_lock_test()
    p4, f4 = run_verify_tests()
    p5, f5 = run_m8_cross_module_test()
    total_p = p1 + p2 + p3 + p4 + p5
    total_f = f1 + f2 + f3 + f4 + f5
    print(f"\nGolden Test Summary: {total_p}/{total_p + total_f} passed, {total_f} failed")
    return 0 if total_f == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
