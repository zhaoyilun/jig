#!/usr/bin/env python3
"""PATH-Jailed Three-Stage Fixed-Point Bootstrap Verifier (Spec 19 §4.2, T52.3, S71, S72).

Stages:
  Stage 0 -> Stage 1: zig-out/bin/jig builds build/jig-stage1 from selfhost/src/main.jig
  [ANTI-CHEAT JAIL]:
    - Strip `zig` completely from PATH (assert shutil.which("zig", path=jail_path) is None)
    - Rename `zig-out/` -> `zig-out.jailed/` so no binary can shell out to stage0
  Stage 1 -> Stage 2: build/jig-stage1 builds build/jig-stage2 (ZERO zig, ZERO stage0)
  Stage 2 -> Stage 3: build/jig-stage2 builds build/jig-stage3 (ZERO zig, ZERO stage0)
  Fixed-Point Assert (S72): cmp -s build/jig-stage2 build/jig-stage3 == 0 && sha256 identical
  Jail CLI & Self-Verify (S71): build/jig-stage2 executes check, verify (--forbid-unsafe
    --lock-specs), interface-summary, lock-specs, fmt, doc, build --dump-mono,
    build --backend=qbe, serve --agent, serve --mcp, lsp inside the jail.
"""

import argparse
import hashlib
import json
import tempfile
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD_DIR = os.path.join(ROOT, "build")
STAGE0 = os.path.join(ROOT, "zig-out", "bin", "jig")
ZIG_OUT = os.path.join(ROOT, "zig-out")
ZIG_OUT_JAILED = os.path.join(ROOT, "zig-out.jailed")
STAGE1 = os.path.join(BUILD_DIR, "jig-stage1")
STAGE2 = os.path.join(BUILD_DIR, "jig-stage2")
STAGE3 = os.path.join(BUILD_DIR, "jig-stage3")


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def run(cmd, env=None, check=True):
    r = subprocess.run(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if check and r.returncode != 0:
        print(f"FAIL: {' '.join(cmd)} (rc={r.returncode})\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}", file=sys.stderr)
        sys.exit(1)
    return r


def make_jailed_env():
    # Keep system /usr/bin:/bin and tool dirs if zig is NOT inside them; exclude any dir containing zig.
    # If qbe or z3 lives in the same dir as zig (e.g. ~/.local/bin or /usr/local/bin), expose ONLY those tools via a temp shim dir.
    orig_path = os.environ.get("PATH", "/usr/bin:/bin")
    extra_search = [p for p in ("/usr/local/bin", os.path.expanduser("~/.local/bin")) if os.path.isdir(p)]
    full_search_path = ":".join([orig_path] + extra_search)
    orig_tools = {name: shutil.which(name, path=full_search_path) for name in ("qbe", "z3")}
    safe_dirs = []
    for d in orig_path.split(":") + ["/usr/bin", "/bin", "/usr/local/bin", os.path.expanduser("~/.local/bin")]:
        if not d or d in safe_dirs or not os.path.isdir(d):
            continue
        if os.path.exists(os.path.join(d, "zig")):
            continue
        safe_dirs.append(d)
    shim_dir = os.path.join(BUILD_DIR, "_jail_tool_bin")
    need_shim = False
    for name, bin_path in orig_tools.items():
        if bin_path and shutil.which(name, path=":".join(safe_dirs)) is None:
            os.makedirs(shim_dir, exist_ok=True)
            dst = os.path.join(shim_dir, name)
            if os.path.lexists(dst):
                os.remove(dst)
            os.symlink(bin_path, dst)
            need_shim = True
    if need_shim:
        safe_dirs.insert(0, shim_dir)
    jailed_path = ":".join(safe_dirs)
    assert shutil.which("zig", path=jailed_path) is None, f"JAIL BREACH: zig found in {jailed_path}"
    env = {
        "PATH": jailed_path,
        "HOME": os.environ.get("HOME", "/tmp"),
        "LANG": "C",
        "LC_ALL": "C",
    }
    return env


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backends", default="c11,qbe")
    args = ap.parse_args()
    backends = [b.strip() for b in args.backends.split(",") if b.strip()]

    os.makedirs(BUILD_DIR, exist_ok=True)
    if not os.path.exists(STAGE0):
        print(f"FAIL: stage0 binary not found at {STAGE0}", file=sys.stderr)
        sys.exit(1)

    # Anti-cheat Route B check: 0 references to selfhost_main.c in selfhost/src/
    for dirpath, _, fnames in os.walk(os.path.join(ROOT, "selfhost", "src")):
        for fn in fnames:
            if fn.endswith(".jig"):
                txt = open(os.path.join(dirpath, fn), encoding="utf-8").read()
                assert "selfhost_main.c" not in txt, f"ROUTE B VIOLATION: selfhost_main.c found in {fn}"
    legacy_c = os.path.join(BUILD_DIR, "selfhost_main.c")
    if os.path.exists(legacy_c):
        os.remove(legacy_c)

    # Stage 0 -> Stage 1 (NO JIG_EMIT_C / NO selfhost_main.c bridge!)
    print("[bootstrap] Stage 0 -> Stage 1: building build/jig-stage1 ...")
    run([STAGE0, "build", "--backend=c11", "-o", STAGE1, "selfhost/src/main.jig"])
    assert os.path.exists(STAGE1), "build/jig-stage1 not created"
    print(f"[bootstrap] Stage 1 ready: {sha256_file(STAGE1)}")

    jailed_env = make_jailed_env()
    print(f"[bootstrap] Engaging Anti-Cheat PATH Jail (zig=None, PATH={jailed_env['PATH']})")

    # Rename zig-out/ -> zig-out.jailed/ so stage1/stage2 cannot possibly touch stage0
    jailed_zig_out = False
    try:
        if os.path.exists(ZIG_OUT):
            os.rename(ZIG_OUT, ZIG_OUT_JAILED)
            jailed_zig_out = True
        assert not os.path.exists(STAGE0), "JAIL BREACH: stage0 still accessible"

        # Stage 1 -> Stage 2 (inside jail)
        for stale in (STAGE2, STAGE3, STAGE2 + ".c", STAGE3 + ".c"):
            if os.path.exists(stale):
                os.remove(stale)
        print("[bootstrap] Stage 1 -> Stage 2 (JAILED): building build/jig-stage2 ...")
        run([STAGE1, "build", "--backend=c11", "-o", STAGE2, "selfhost/src/main.jig"], env=jailed_env)
        assert os.path.exists(STAGE2), "build/jig-stage2 not created"

        # Stage 2 -> Stage 3 (inside jail)
        print("[bootstrap] Stage 2 -> Stage 3 (JAILED): building build/jig-stage3 ...")
        run([STAGE2, "build", "--backend=c11", "-o", STAGE3, "selfhost/src/main.jig"], env=jailed_env)
        assert os.path.exists(STAGE3), "build/jig-stage3 not created"

        # Route B Fixed-point identity check (S72): BOTH generated C11 AND native ELF must be bit-identical!
        assert not os.path.exists(legacy_c), "ROUTE B VIOLATION: build/selfhost_main.c reappeared!"
        stage2_c = STAGE2 + ".c"
        stage3_c = STAGE3 + ".c"
        assert os.path.exists(stage2_c) and os.path.getsize(stage2_c) > 500000, f"expected full multi-module C11 at {stage2_c}"
        assert os.path.exists(stage3_c) and os.path.getsize(stage3_c) > 500000, f"expected full multi-module C11 at {stage3_c}"
        hc2 = sha256_file(stage2_c)
        hc3 = sha256_file(stage3_c)
        print(f"[bootstrap] sha256(build/jig-stage2.c) = {hc2} ({os.path.getsize(stage2_c)} bytes)")
        print(f"[bootstrap] sha256(build/jig-stage3.c) = {hc3} ({os.path.getsize(stage3_c)} bytes)")
        if hc2 != hc3:
            print("FAIL (S72): build/jig-stage2.c and build/jig-stage3.c differ!", file=sys.stderr)
            sys.exit(1)

        h2 = sha256_file(STAGE2)
        h3 = sha256_file(STAGE3)
        cmp_rc = subprocess.run(["cmp", "-s", STAGE2, STAGE3]).returncode
        print(f"[bootstrap] sha256(build/jig-stage2)   = {h2} ({os.path.getsize(STAGE2)} bytes)")
        print(f"[bootstrap] sha256(build/jig-stage3)   = {h3} ({os.path.getsize(STAGE3)} bytes)")
        if cmp_rc != 0 or h2 != h3:
            print("FAIL (S72): build/jig-stage2 and build/jig-stage3 differ!", file=sys.stderr)
            sys.exit(1)
        print("[PASS S72] stage2.c == stage3.c AND jig-stage2 == jig-stage3 (TRUE ROUTE-B BIT-FOR-BIT FIXED POINT)")

        # Verify real native C11 codegen & runtime stdout parity inside ZERO-ZIG jail
        c11_runtime_cases = [
            ("tests/golden/pass/01_hello.jig", "hello jig"),
            ("tests/golden/pass/02_spec_impl_add.jig", "42"),
            ("tests/golden/pass/03_struct_point.jig", "15"),
            ("tests/golden/pass/04_while_sum.jig", "55"),
            ("tests/golden/pass/05_if_else.jig", "100"),
        ]
        for idx, (jfile, expected_out) in enumerate(c11_runtime_cases):
            bin_out = os.path.join(BUILD_DIR, f"jail_c11_case_{idx}")
            run([STAGE2, "build", "--backend=c11", "-o", bin_out, jfile], env=jailed_env)
            assert os.path.exists(bin_out), f"jail c11 binary not created for {jfile}"
            rr = run([bin_out], env=jailed_env)
            got = rr.stdout.strip()
            assert got == expected_out, f"jail c11 stdout mismatch on {jfile}: expected {expected_out!r}, got {got!r}"
        print(f"[PASS jail-c11-exec] jig-stage2 compiled & executed {len(c11_runtime_cases)}/{len(c11_runtime_cases)} golden programs with exact stdout parity")

        # Verify QBE backend real codegen & runtime stdout inside jail as well (if requested)
        if "qbe" in backends:
            if shutil.which("qbe", path=jailed_env["PATH"]) is None:
                print("FAIL: `qbe` binary not found in PATH. Install qbe or run with `--backends=c11`.", file=sys.stderr)
                sys.exit(1)
            qbe_out = os.path.join(BUILD_DIR, "jail_qbe_smoke")
            run([STAGE2, "build", "--backend=qbe", "-o", qbe_out, "tests/golden/pass/01_hello.jig"], env=jailed_env)
            assert os.path.exists(qbe_out), "jail qbe smoke binary not created"
            rq = run([qbe_out], env=jailed_env)
            assert rq.stdout.strip() == "hello jig", f"jail qbe stdout mismatch: expected 'hello jig', got {rq.stdout.strip()!r}"
            print("[PASS jail-qbe-exec] jig-stage2 compiled QBE SSA IL -> native binary with exact stdout ('hello jig')")

        # Verify real multi-request stdio daemon loop inside jail (5 sequential JSON-RPC requests)
        req_stream = "".join(f'{{"jsonrpc":"2.0","id":{i},"method":"ping"}}\n' for i in range(1, 6))
        r_ag = subprocess.run([STAGE2, "serve", "--agent"], cwd=ROOT, env=jailed_env, input=req_stream, capture_output=True, text=True)
        assert r_ag.returncode == 0, f"jail agent daemon failed: {r_ag.stderr}"
        ag_lines = [ln for ln in r_ag.stdout.strip().splitlines() if ln.strip()]
        assert len(ag_lines) == 5, f"expected 5 agent responses, got {len(ag_lines)}: {r_ag.stdout}"
        last_ag = json.loads(ag_lines[-1])
        assert last_ag.get("result", {}).get("requests_served") == 5, f"expected requests_served==5, got {last_ag}"
        print("[PASS jail-daemon-stdio] jig-stage2 serve --agent handled 5/5 live stdio JSON-RPC requests cleanly")

        # Verify full CLI & honest Z3 soundness inside PATH jail (S71)
        for mod, lock in [
            ("selfhost/src/types.jig", "selfhost/src/types.lock.json"),
            ("selfhost/src/borrow_check.jig", "selfhost/src/borrow_check.lock.json"),
            ("selfhost/src/spec_lock.jig", "selfhost/src/spec_lock.lock.json"),
        ]:
            rv = run([STAGE2, "verify", "--forbid-unsafe", f"--lock-specs={lock}", "--format=json", mod], env=jailed_env)
            jv = json.loads(rv.stdout)
            diags_v = jv.get("diagnostics", [])
            assert not any(d.get("error_code") == "E_SPEC_LOCK_MISMATCH" for d in diags_v), f"lock mismatch on {mod}: {rv.stdout}"
            st = jv.get("stats", {})
            expected_ok = (
                st.get("smt_refuted", 1) == 0
                and st.get("smt_unknown", 1) == 0
                and st.get("smt_errors", 1) == 0
                and st.get("smt_proved", -1) == st.get("smt_obligations", -2)
            )
            assert jv.get("ok") is expected_ok, f"soundness violation: verify ok={jv.get('ok')} != expected {expected_ok} on {mod}: {rv.stdout}"

        # Verify live Z3 pipe in jig-stage2 proves valid obligations and refutes invalid ones
        with tempfile.TemporaryDirectory() as ztmp:
            ok_jig = os.path.join(ztmp, "z3_ok.jig")
            bad_jig = os.path.join(ztmp, "z3_bad.jig")
            with open(ok_jig, "w", encoding="utf-8") as f:
                f.write("spec fn id_nonneg(in x: i64) -> i64 caps(pure) requires x >= 0; ensures x >= 0;\nimpl fn id_nonneg(in x: i64) -> i64 caps(pure) { return x; }\n")
            with open(bad_jig, "w", encoding="utf-8") as f:
                f.write("spec fn bad_neg(in x: i64) -> i64 caps(pure) requires x >= 0; ensures x < 0;\nimpl fn bad_neg(in x: i64) -> i64 caps(pure) { return x; }\n")
            r_ok = run([STAGE2, "verify", "--format=json", ok_jig], env=jailed_env)
            j_ok = json.loads(r_ok.stdout)
            assert j_ok.get("ok") is True and j_ok["stats"]["smt_proved"] == 1 and j_ok["stats"]["smt_errors"] == 0, f"expected proved=1: {r_ok.stdout}"
            r_bad = run([STAGE2, "verify", "--format=json", bad_jig], env=jailed_env)
            j_bad = json.loads(r_bad.stdout)
            assert j_bad.get("ok") is False and j_bad["stats"]["smt_refuted"] == 1, f"expected refuted=1: {r_bad.stdout}"

        for cli_cmd in [
            [STAGE2, "check", "--format=json", "tests/golden/pass/01_hello.jig"],
            [STAGE2, "interface-summary", "selfhost/src/types.jig"],
            [STAGE2, "lock-specs", "selfhost/src/types.jig"],
            [STAGE2, "fmt", "tests/golden/pass/01_hello.jig"],
            [STAGE2, "doc", "selfhost/src/types.jig"],
            [STAGE2, "build", "--dump-mono", "tests/golden/pass/01_hello.jig"],
            [STAGE2, "serve", "--agent"],
            [STAGE2, "serve", "--mcp"],
            [STAGE2, "lsp"],
        ]:
            run(cli_cmd, env=jailed_env)

        # Verify LLVM remains retired in self-hosted compiler
        r_llvm = run([STAGE2, "build", "--backend=llvm", "tests/golden/pass/01_hello.jig"], env=jailed_env)
        assert "E_BACKEND_UNSUPPORTED" in r_llvm.stdout, f"expected E_BACKEND_UNSUPPORTED, got {r_llvm.stdout}"

        print("[PASS S71] jig-stage2 passed full CLI & self-verification inside ZERO-ZIG PATH jail")
    finally:
        if jailed_zig_out and os.path.exists(ZIG_OUT_JAILED):
            os.rename(ZIG_OUT_JAILED, ZIG_OUT)

    print("PASS: Three-stage PATH-jailed fixed-point bootstrap succeeded (stage2 == stage3).")


if __name__ == "__main__":
    main()
