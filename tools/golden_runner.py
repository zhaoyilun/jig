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
JIG_BIN = pathlib.Path(os.environ.get("JIG_BIN", str(ROOT / "zig-out" / "bin" / "jig")))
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
        extra_flags = dirs.get("flags", [])
        rv = subprocess.run([str(JIG_BIN), "verify", "--format=json", *extra_flags, str(f)], capture_output=True, text=True)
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


def run_m9_transitive_dag_test() -> tuple[int, int]:
    with tempfile.TemporaryDirectory() as td:
        d = pathlib.Path(td)
        # Transitive chain: a -> b -> c
        c_file = d / "c.jig"
        b_file = d / "b.jig"
        a_file = d / "a.jig"
        c_file.write_text("spec fn leaf(in x: i64) -> i64 caps(pure);\nimpl fn leaf(in x: i64) -> i64 caps(pure) { return x * 3; }\n", encoding="utf-8")
        b_file.write_text("const c = @import(\"c.jig\");\nspec fn mid(in x: i64) -> i64 caps(pure);\nimpl fn mid(in x: i64) -> i64 caps(pure) { return c.leaf(x); }\n", encoding="utf-8")
        a_file.write_text("const b = @import(\"b.jig\");\nimpl fn main() -> void caps(io.stdout) { println_i64(b.mid(10)); }\n", encoding="utf-8")

        def get_hash(p: pathlib.Path) -> str:
            r = subprocess.run([str(JIG_BIN), "interface-summary", str(p)], capture_output=True, text=True)
            assert r.returncode == 0
            return json.loads(r.stdout)["interface_hash"]

        hc1, hb1, ha1 = get_hash(c_file), get_hash(b_file), get_hash(a_file)
        # Run transitive chain natively
        rr1 = subprocess.run([str(JIG_BIN), "run", str(a_file)], capture_output=True, text=True)
        if rr1.returncode != 0 or rr1.stdout != "30\n":
            print(f"[FAIL] m9-transitive-dag (A->B->C run exit={rr1.returncode}, out={rr1.stdout!r}, err={rr1.stderr!r})")
            return 0, 1

        # Mutate C impl body ONLY -> C, B, A interface_hash must ALL remain identical!
        c_file.write_text("spec fn leaf(in x: i64) -> i64 caps(pure);\nimpl fn leaf(in x: i64) -> i64 caps(pure) { return x + x + x; }\n", encoding="utf-8")
        hc2, hb2, ha2 = get_hash(c_file), get_hash(b_file), get_hash(a_file)
        if (hc1, hb1, ha1) != (hc2, hb2, ha2):
            print("[FAIL] m9-transitive-dag (impl edit in C changed upstream interface_hash!)")
            return 0, 1

        # Diamond import: dm_a -> {dm_b, dm_c} -> dm_d
        dm_d = d / "dm_d.jig"
        dm_b = d / "dm_b.jig"
        dm_c = d / "dm_c.jig"
        dm_a = d / "dm_a.jig"
        dm_d.write_text("spec fn base(in x: i64) -> i64 caps(pure);\nimpl fn base(in x: i64) -> i64 caps(pure) { return x + 1; }\n", encoding="utf-8")
        dm_b.write_text("const dd = @import(\"dm_d.jig\");\nspec fn left(in x: i64) -> i64 caps(pure);\nimpl fn left(in x: i64) -> i64 caps(pure) { return dd.base(x) * 2; }\n", encoding="utf-8")
        dm_c.write_text("const dd = @import(\"dm_d.jig\");\nspec fn right(in x: i64) -> i64 caps(pure);\nimpl fn right(in x: i64) -> i64 caps(pure) { return dd.base(x) * 2; }\n", encoding="utf-8")
        dm_a.write_text("const b = @import(\"dm_b.jig\");\nconst c = @import(\"dm_c.jig\");\nimpl fn main() -> void caps(io.stdout) { println_i64(b.left(10) + c.right(10)); }\n", encoding="utf-8")
        rr2 = subprocess.run([str(JIG_BIN), "run", str(dm_a)], capture_output=True, text=True)
        if rr2.returncode == 0 and rr2.stdout == "44\n":
            print(f"[PASS] m9-transitive-dag-e2e (A->B->C=30, diamond=44, C impl edit kept A/B/C hashes intact)")
            return 1, 0
        print(f"[FAIL] m9-transitive-dag (diamond exit={rr2.returncode}, out={rr2.stdout!r}, err={rr2.stderr!r})")
        return 0, 1


def run_soundness_tests() -> tuple[int, int]:
    passed = 0
    failed = 0
    sdir = GOLDEN_DIR / "soundness"
    if not sdir.exists():
        return 0, 0
    for f in sorted(sdir.glob("*.jig")):
        dirs = parse_directives(f)
        expect_verify = dirs.get("expect-verify", [""])[0]
        extra_flags = dirs.get("flags", [])
        rv = subprocess.run([str(JIG_BIN), "verify", "--format=json", *extra_flags, str(f)], capture_output=True, text=True)
        try:
            vp = json.loads(rv.stdout)
        except json.JSONDecodeError:
            print(f"[FAIL] {f.relative_to(ROOT)} (invalid JSON: {rv.stdout!r}, stderr: {rv.stderr!r})")
            failed += 1
            continue
        if expect_verify == "pass":
            st = vp.get("stats", {})
            if rv.returncode == 0 and vp.get("ok") is True and st.get("smt_refuted", 1) == 0 and st.get("smt_proved", 0) >= 1:
                print(f"[PASS] {f.relative_to(ROOT)} (proved={st['smt_proved']}, bounds={st.get('proven_bounds', 0)})")
                passed += 1
            else:
                print(f"[FAIL] {f.relative_to(ROOT)} (expected verify-pass, got: {rv.stdout.strip()})")
                failed += 1
        else:
            if "expect-error" not in dirs or not dirs["expect-error"]:
                print(f"[FAIL] {f.relative_to(ROOT)} (missing //@ expect-error directive)")
                failed += 1
                continue
            expected_code = dirs["expect-error"][0]
            diags = vp.get("diagnostics", [])
            exempt_ce = (expected_code in ("E_SMT_UNSUPPORTED_CONSTRUCT", "E_SMT_VACUOUS_SPEC") or not expected_code.startswith("E_SMT_"))
            matching = [
                d for d in diags
                if d.get("error_code") == expected_code
                and (exempt_ce or (isinstance(d.get("counterexample"), dict) and d["counterexample"].get("solver") == "z3" and "model" in d["counterexample"]))
            ]
            if rv.returncode != 0 and vp.get("ok") is False and matching:
                ce_info = "explicit-unsupported" if exempt_ce else f"ce={matching[0]['counterexample']['model']}"
                print(f"[PASS] {f.relative_to(ROOT)} -> {expected_code} ({ce_info})")
                passed += 1
            else:
                print(f"[FAIL] {f.relative_to(ROOT)} (expected {expected_code}, got: {rv.stdout.strip()})")
                failed += 1
    return passed, failed


def run_m27_m28_e2e_tests() -> tuple[int, int]:
    passed = 0
    failed = 0
    with tempfile.TemporaryDirectory() as td:
        d = pathlib.Path(td)

        # 1. Native `test` block execution + interface_hash invariance
        base_src = (
            "pub spec fn dbl(in x: i64) -> i64 caps(pure)\n"
            "    requires x >= -1000 && x <= 1000;\n"
            "    ensures result == x + x;\n;\n"
            "pub impl fn dbl(in x: i64) -> i64 caps(pure) { return x * 2; }\n"
        )
        f_base = d / "mod_t.jig"
        f_base.write_text(base_src, encoding="utf-8")
        h1 = json.loads(subprocess.run([str(JIG_BIN), "interface-summary", str(f_base)], capture_output=True, text=True).stdout)["interface_hash"]

        f_base.write_text(
            base_src
            + '\ntest "dbl ok" caps(pure) { assert(dbl(21) == 42); }\n',
            encoding="utf-8",
        )
        h2 = json.loads(subprocess.run([str(JIG_BIN), "interface-summary", str(f_base)], capture_output=True, text=True).stdout)["interface_hash"]
        rt_ok = subprocess.run([str(JIG_BIN), "test", "--json", str(f_base)], capture_output=True, text=True)

        f_fail = d / "mod_fail.jig"
        f_fail.write_text(base_src + '\ntest "dbl bad assert" caps(pure) { assert(dbl(2) == 5); }\n', encoding="utf-8")
        rt_fail = subprocess.run([str(JIG_BIN), "test", "--json", str(f_fail)], capture_output=True, text=True)
        if h1 == h2 and rt_ok.returncode == 0 and json.loads(rt_ok.stdout)["passed"] == 1 and rt_fail.returncode != 0 and json.loads(rt_fail.stdout)["failed"] == 1:
            print("[PASS] m27-native-test-e2e (pass=1, failing assert caught, interface_hash invariant)")
            passed += 1
        else:
            print(f"[FAIL] m27-native-test-e2e (h1==h2:{h1==h2}, ok={rt_ok.returncode}:{rt_ok.stdout}, fail={rt_fail.returncode}:{rt_fail.stdout})")
            failed += 1

        # 2. S28: Target-driven SplitMix64 contract fuzzing (clamp_ok PASS, S28 FAIL)
        clamp_ok = GOLDEN_DIR / "verify-pass" / "clamp_ok.jig"
        s28 = GOLDEN_DIR / "fuzz" / "S28_fuzz_catches_nonlinear_bug.jig"
        fz_ok = subprocess.run([str(JIG_BIN), "test", str(clamp_ok), "--fuzz=100", "--json"], capture_output=True, text=True)
        fz_bad = subprocess.run([str(JIG_BIN), "test", str(s28), "--fuzz=200", "--json"], capture_output=True, text=True)
        if fz_ok.returncode == 0 and json.loads(fz_ok.stdout)["failed"] == 0 and fz_bad.returncode != 0 and json.loads(fz_bad.stdout)["failed"] >= 1:
            print("[PASS] S28-fuzz-e2e (clamp_ok=pass, S28_fuzz_catches_nonlinear_bug=caught)")
            passed += 1
        else:
            print(f"[FAIL] S28-fuzz-e2e (clamp_ok={fz_ok.returncode}:{fz_ok.stdout}, s28={fz_bad.returncode}:{fz_bad.stdout})")
            failed += 1

        # 3. S29: Native Z3 counterexample replay (REPRODUCED vs SPURIOUS_MODEL)
        clamp_bug = GOLDEN_DIR / "verify-fail" / "clamp_bug.jig"
        rv = subprocess.run([str(JIG_BIN), "verify", "--format=json", str(clamp_bug)], capture_output=True, text=True)
        ce_path = d / "clamp_ce.json"
        ce_path.write_text(rv.stdout, encoding="utf-8")
        rp_ok = subprocess.run([str(JIG_BIN), "test", str(clamp_bug), f"--replay-ce={ce_path}", "--json"], capture_output=True, text=True)

        spurious = json.loads(rv.stdout)
        spurious["diagnostics"][0]["counterexample"]["model"] = {"x": 5, "lo": 0, "hi": 10}
        sp_path = d / "spurious.json"
        sp_path.write_text(json.dumps(spurious), encoding="utf-8")
        rp_sp = subprocess.run([str(JIG_BIN), "test", str(clamp_bug), f"--replay-ce={sp_path}", "--json"], capture_output=True, text=True)
        if rp_ok.returncode == 0 and json.loads(rp_ok.stdout)["replay"] == "REPRODUCED" and rp_sp.returncode != 0 and json.loads(rp_sp.stdout)["replay"] == "SPURIOUS_MODEL":
            print("[PASS] S29-replay-ce-e2e (real Z3 model=REPRODUCED, forged valid model=SPURIOUS_MODEL)")
            passed += 1
        else:
            print(f"[FAIL] S29-replay-ce-e2e (ok={rp_ok.returncode}:{rp_ok.stdout}, sp={rp_sp.returncode}:{rp_sp.stdout})")
            failed += 1

        # 4. S30: 2-package jig.toml + jig.lock Merkle enforcement & <dep>/<mod> import
        ws_app = d / "app"
        ws_dep = d / "codec"
        ws_app.mkdir()
        ws_dep.mkdir()
        dep_mod = ws_dep / "frame.jig"
        dep_mod.write_text(
            "pub spec fn magic() -> i64 caps(pure) ensures result == 7;;\n"
            "pub impl fn magic() -> i64 caps(pure) { return 7; }\n",
            encoding="utf-8",
        )
        toml_p = ws_app / "jig.toml"
        lock_p = ws_app / "jig.lock"
        toml_p.write_text(
            '[package]\nname = "app"\nversion = "0.1.0"\nentry = "main.jig"\n\n'
            '[dependencies]\ncodec = { path = "../codec" }\n\n'
            '[policy]\nforbid_unsafe = true\nrequire_spec_lock = true\n',
            encoding="utf-8",
        )
        app_main = ws_app / "main.jig"
        app_main.write_text(
            'import c = "codec/frame";\n'
            'impl fn main() -> void caps(io.stdout) { println_i64(c.magic()); }\n',
            encoding="utf-8",
        )
        pl = subprocess.run([str(JIG_BIN), "pkg", "lock", str(toml_p), str(lock_p)], capture_output=True, text=True)
        chk1 = subprocess.run([str(JIG_BIN), "check", "--format=json", str(app_main)], capture_output=True, text=True)
        run1 = subprocess.run([str(JIG_BIN), "run", str(app_main)], capture_output=True, text=True)
        # Impl-only edit keeps lock valid
        dep_mod.write_text(
            "pub spec fn magic() -> i64 caps(pure) ensures result == 7;;\n"
            "pub impl fn magic() -> i64 caps(pure) { let k: i64 = 3; return k + 4; }\n",
            encoding="utf-8",
        )
        chk2 = subprocess.run([str(JIG_BIN), "check", "--format=json", str(app_main)], capture_output=True, text=True)
        # Spec edit triggers E_PKG_LOCK_MISMATCH
        dep_mod.write_text(
            "pub spec fn magic() -> i64 caps(pure) ensures result == 9;;\n"
            "pub impl fn magic() -> i64 caps(pure) { return 9; }\n",
            encoding="utf-8",
        )
        chk3 = subprocess.run([str(JIG_BIN), "check", "--format=json", str(app_main)], capture_output=True, text=True)
        chk3_codes = [dg.get("error_code") for dg in json.loads(chk3.stdout).get("diagnostics", [])]
        if pl.returncode == 0 and chk1.returncode == 0 and run1.returncode == 0 and run1.stdout == "7\n" and chk2.returncode == 0 and chk3.returncode != 0 and "E_PKG_LOCK_MISMATCH" in chk3_codes:
            print("[PASS] S30-pkg-lock-e2e (<dep>/<mod> run=7, impl edit ok, spec edit -> E_PKG_LOCK_MISMATCH)")
            passed += 1
        else:
            print(f"[FAIL] S30-pkg-lock-e2e (pl={pl.returncode}, c1={chk1.returncode}, r1={run1.returncode}:{run1.stdout!r}, c2={chk2.returncode}, c3={chk3.returncode}:{chk3_codes})")
            failed += 1

    # S68: Remote file:// git + file:// tarball content-addressed cache & tamper -> E_PKG_LOCK_MISMATCH
    with tempfile.TemporaryDirectory(prefix="jig_s68_") as td:
        import hashlib, tarfile
        from pathlib import Path
        base = Path(td)
        cache_dir = base / "pkg_cache"
        env = dict(os.environ)
        env["JIG_PKG_CACHE"] = str(cache_dir)

        # 1. Create a local git repo dependency
        git_repo = base / "remote_codec_git"
        git_repo.mkdir()
        (git_repo / "jig.toml").write_text('[package]\nname = "codec"\nversion = "1.0.0"\nentry = "codec.jig"\n')
        (git_repo / "codec.jig").write_text(
            "pub spec fn double(in x: i64) -> i64 caps(pure)\n"
            "    requires x >= 0 && x < 1000;\n"
            "    ensures result == x * 2;\n;\n"
            "pub impl fn double(in x: i64) -> i64 caps(pure) { return x * 2; }\n"
        )
        subprocess.run(["git", "init", "-q"], cwd=git_repo, check=True)
        subprocess.run(["git", "config", "user.email", "ci@jig.local"], cwd=git_repo, check=True)
        subprocess.run(["git", "config", "user.name", "Jig CI"], cwd=git_repo, check=True)
        subprocess.run(["git", "add", "."], cwd=git_repo, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=git_repo, check=True)
        rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=git_repo, capture_output=True, text=True, check=True).stdout.strip()

        # 2. Create a local tarball dependency
        tar_src = base / "tar_src"
        tar_src.mkdir()
        (tar_src / "jig.toml").write_text('[package]\nname = "hashlib"\nversion = "1.0.0"\nentry = "hash.jig"\n')
        (tar_src / "hash.jig").write_text(
            "pub spec fn mix(in x: i64) -> i64 caps(pure)\n"
            "    requires x >= 0 && x < 1000;\n"
            "    ensures result == x + 7;\n;\n"
            "pub impl fn mix(in x: i64) -> i64 caps(pure) { return x + 7; }\n"
        )
        tar_path = base / "hashlib.tar.gz"
        with tarfile.open(tar_path, "w:gz") as tf:
            tf.add(tar_src / "jig.toml", arcname="jig.toml")
            tf.add(tar_src / "hash.jig", arcname="hash.jig")
        tar_sha = hashlib.sha256(tar_path.read_bytes()).hexdigest()

        # 3. Consumer app pinning both git+rev and url+sha256
        app_dir = base / "app"
        app_dir.mkdir()
        (app_dir / "jig.toml").write_text(
            '[package]\nname = "s68_app"\nversion = "0.1.0"\nentry = "main.jig"\n\n'
            '[dependencies]\n'
            f'codec = {{ git = "file://{git_repo}", rev = "{rev}" }}\n'
            f'hashlib = {{ url = "file://{tar_path}", sha256 = "{tar_sha}" }}\n\n'
            '[policy]\nforbid_unsafe = true\nrequire_spec_lock = true\n'
        )
        (app_dir / "main.jig").write_text(
            'import c = "codec/codec";\n'
            'import h = "hashlib/hash";\n'
            'impl fn main() -> void caps(io.stdout) {\n'
            '    println_i64(c.double(h.mix(3)));\n'
            '}\n'
        )
        pl = subprocess.run([str(JIG_BIN), "pkg", "lock", str(app_dir / "jig.toml"), str(app_dir / "jig.lock")], capture_output=True, text=True, env=env)
        pv1 = subprocess.run([str(JIG_BIN), "pkg", "verify", str(app_dir / "jig.toml"), str(app_dir / "jig.lock")], capture_output=True, text=True, env=env)
        chk1 = subprocess.run([str(JIG_BIN), "check", str(app_dir / "main.jig"), "--format=json"], capture_output=True, text=True, env=env)

        # 4. Tamper one `ensures` clause inside the cached tarball package!
        cached_hash_jig = cache_dir / tar_sha / "hash.jig"
        tampered_ok = False
        pv2_code = ""
        chk2_codes = []
        if cached_hash_jig.exists():
            orig = cached_hash_jig.read_text()
            cached_hash_jig.write_text(orig.replace("ensures result == x + 7;", "ensures result >= 0;"))
            pv2 = subprocess.run([str(JIG_BIN), "pkg", "verify", str(app_dir / "jig.toml"), str(app_dir / "jig.lock")], capture_output=True, text=True, env=env)
            pv2_code = pv2.stdout + pv2.stderr
            chk2 = subprocess.run([str(JIG_BIN), "check", str(app_dir / "main.jig"), "--format=json"], capture_output=True, text=True, env=env)
            try:
                chk2_codes = [d.get("error_code") for d in json.loads(chk2.stdout).get("diagnostics", [])]
            except Exception:
                chk2_codes = []
            tampered_ok = (pv2.returncode != 0 and "E_PKG_LOCK_MISMATCH" in pv2_code and chk2.returncode != 0 and "E_PKG_LOCK_MISMATCH" in chk2_codes)

        if pl.returncode == 0 and pv1.returncode == 0 and chk1.returncode == 0 and tampered_ok:
            print("[PASS] S68-remote-pkg-tampered-spec-merkle-e2e (git+tarball cached, tamper -> E_PKG_LOCK_MISMATCH)")
            passed += 1
        else:
            print(f"[FAIL] S68-remote-pkg-tampered-spec-merkle-e2e (pl={pl.returncode}:{pl.stderr}, pv1={pv1.returncode}, chk1={chk1.returncode}, tampered_ok={tampered_ok}, pv2={pv2_code!r}, chk2={chk2_codes})")
            failed += 1

    # S71-S74 live zero-zig PATH-jailed 3-stage bootstrap + real C11/QBE exec + stdio daemon E2E
    boot = subprocess.run(
        [sys.executable, str(ROOT / "tools" / "bootstrap_verify.py"), "--backends=c11,qbe"],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if boot.returncode == 0 and "[PASS S72]" in boot.stdout and "[PASS jail-c11-exec]" in boot.stdout and "[PASS jail-qbe-exec]" in boot.stdout and "[PASS jail-daemon-stdio]" in boot.stdout and "[PASS S71]" in boot.stdout:
        print("[PASS] S71-S74-selfhost-bootstrap-e2e (zero-zig jail, stage2==stage3, 5/5 C11 exec, QBE exec, 5/5 stdio daemon)")
        passed += 1
    else:
        print(f"[FAIL] S71-S74-selfhost-bootstrap-e2e (rc={boot.returncode})\n{boot.stdout}\n{boot.stderr}")
        failed += 1

    return passed, failed


def main() -> int:
    if not JIG_BIN.exists():
        print(f"error: jig binary not found at {JIG_BIN}", file=sys.stderr)
        return 1
    p1, f1 = run_pass_tests()
    p2, f2 = run_error_tests()
    p3, f3 = run_spec_lock_test()
    p4, f4 = run_verify_tests()
    p5, f5 = run_m8_cross_module_test()
    p6, f6 = run_m9_transitive_dag_test()
    p7, f7 = run_soundness_tests()
    p8, f8 = run_m27_m28_e2e_tests()
    total_p = p1 + p2 + p3 + p4 + p5 + p6 + p7 + p8
    total_f = f1 + f2 + f3 + f4 + f5 + f6 + f7 + f8
    print(f"\nGolden Test Summary: {total_p}/{total_p + total_f} passed, {total_f} failed")
    return 0 if total_f == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
