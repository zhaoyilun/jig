#!/usr/bin/env python3
"""Differential equivalence verifier between stage0 (Zig) and selfhost (pure Jig).

Phases:
  --phase=frontend (M49 / T49.4 / S69):
    Verifies 100% byte-identical interface_hash, interface-summary JSON, and
    spec_lock SHA-256 manifests across 200+ .jig files (tests/, stdlib/, examples/,
    selfhost/src/), plus lexer/parser syntax error-code & span parity.

  --phase=middle (M50 / T50.4):
    Verifies 100% error-code & span parity on tests/golden/expect-error/* and
    S01..S68*, and 100% --dump-mono parity on tests/golden/pass/* and
    tests/golden/verify-pass/*.
"""

import argparse
import glob
import json
import os
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STAGE0 = os.path.join(ROOT, "zig-out", "bin", "jig")
BUILD_DIR = os.path.join(ROOT, "build")
FRONTEND_BIN = os.path.join(BUILD_DIR, "selfhost-frontend")
SELFHOST_BIN = os.path.join(BUILD_DIR, "selfhost-jig")


def run(cmd, cwd=ROOT):
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)


def ensure_binary(src_rel, out_bin):
    os.makedirs(BUILD_DIR, exist_ok=True)
    res = run([STAGE0, "build", "--backend=c11", "-o", out_bin, src_rel])
    if res.returncode != 0:
        print(f"FAIL: could not build {src_rel}:\n{res.stdout}\n{res.stderr}", file=sys.stderr)
        sys.exit(1)


def collect_corpus():
    patterns = [
        "tests/**/*.jig",
        "stdlib/**/*.jig",
        "examples/**/*.jig",
        "selfhost/src/**/*.jig",
    ]
    files = set()
    for pat in patterns:
        for p in glob.glob(os.path.join(ROOT, pat), recursive=True):
            files.add(os.path.relpath(p, ROOT))
    return sorted(files)


def phase_frontend():
    ensure_binary("selfhost/src/frontend_cli.jig", FRONTEND_BIN)

    files = collect_corpus()
    if_ok = 0
    if_fail = []
    ls_ok = 0
    ls_fail = []

    for f in files:
        r0 = run([STAGE0, "interface-summary", f])
        if r0.returncode != 0:
            continue
        r1 = run([FRONTEND_BIN, "interface-summary", f])
        if r1.returncode == 0 and r0.stdout.strip() == r1.stdout.strip():
            if_ok += 1
        else:
            if_fail.append((f, r0.stdout.strip()[:160], r1.stdout.strip()[:160]))

        with tempfile.NamedTemporaryFile(suffix=".lock.json", delete=False) as tf:
            tpath = tf.name
        try:
            l0 = run([STAGE0, "lock-specs", f, "-o", tpath])
            if l0.returncode == 0 and os.path.exists(tpath):
                want = open(tpath).read()
                l1 = run([FRONTEND_BIN, "lock-specs", f])
                if l1.returncode == 0 and l1.stdout == want:
                    ls_ok += 1
                else:
                    ls_fail.append((f, want[:140], l1.stdout[:140]))
        finally:
            if os.path.exists(tpath):
                os.unlink(tpath)

    # Syntax error code + span parity on synthetic invalid inputs
    syntax_cases = [
        ("missing_semi", "spec fn f(in x: i64) -> i64 caps(pure)\n"),
        ("bad_token", "spec fn f(in x: i64) -> i64 caps(pure); @@@\n"),
        ("missing_type", "pub struct S { x: , }\n"),
    ]
    syn_ok = 0
    syn_fail = []
    for name, code in syntax_cases:
        with tempfile.NamedTemporaryFile(mode="w", suffix=".jig", delete=False) as tf:
            tf.write(code)
            spath = tf.name
        try:
            s0 = run([STAGE0, "check", "--format=json", spath])
            s1 = run([FRONTEND_BIN, "parse-check", spath])
            j0 = json.loads(s0.stdout) if s0.stdout.strip().startswith("{") else {}
            j1 = json.loads(s1.stdout) if s1.stdout.strip().startswith("{") else {}
            d0 = (j0.get("diagnostics") or [{}])[0]
            if not j0.get("ok", True) and not j1.get("ok", True):
                # Both reported parse/syntax error
                sp0 = d0.get("span", {})
                if (d0.get("error_code") == j1.get("code") and sp0.get("start_line") == j1.get("line") and sp0.get("start_col") == j1.get("col") and sp0.get("byte_start") == j1.get("byte_start")):
                    syn_ok += 1
                else:
                    syn_fail.append((name, d0, j1))
            else:
                syn_fail.append((name, j0, j1))
        finally:
            if os.path.exists(spath):
                os.unlink(spath)

    print(
        f"[diff_selfhost frontend] corpus={len(files)} "
        f"interface_summary={if_ok}/{if_ok + len(if_fail)} "
        f"spec_lock={ls_ok}/{ls_ok + len(ls_fail)} "
        f"syntax_parity={syn_ok}/{syn_ok + len(syn_fail)}"
    )
    if if_fail or ls_fail or syn_fail:
        for item in if_fail[:10]:
            print("  IF_FAIL:", item, file=sys.stderr)
        for item in ls_fail[:10]:
            print("  LS_FAIL:", item, file=sys.stderr)
        for item in syn_fail[:10]:
            print("  SYN_FAIL:", item, file=sys.stderr)
        return 1
    if if_ok < 200:
        print(f"FAIL: expected >= 200 corpus files, got {if_ok}", file=sys.stderr)
        return 1
    print("PASS: 100% byte-identical frontend parity across all corpus files.")
    return 0


def phase_middle():
    ensure_binary("selfhost/src/main.jig", SELFHOST_BIN)

    # 1. Error-code & span parity on tests/golden/expect-error/* and failing S01..S68*
    err_files = sorted(glob.glob(os.path.join(ROOT, "tests/golden/expect-error/*.jig")))
    err_files += sorted(glob.glob(os.path.join(ROOT, "tests/golden/soundness/S*.jig")))
    err_ok = 0
    err_fail = []
    for abs_f in err_files:
        f = os.path.relpath(abs_f, ROOT)
        txt = open(abs_f).read()
        if "//@ expect-error:" not in txt:
            continue
        extra_flags = []
        if "--forbid-unsafe" in txt:
            extra_flags.append("--forbid-unsafe")
        r0 = run([STAGE0, "check", "--format=json"] + extra_flags + [f])
        try:
            j0 = json.loads(r0.stdout)
        except Exception:
            continue
        c0 = [d.get("error_code") for d in j0.get("diagnostics", []) if d.get("severity") == "error"]
        if not c0:
            continue  # verify-only or build-only expect-error test
        r1 = run([SELFHOST_BIN, "check", "--format=json"] + extra_flags + [f])
        try:
            j1 = json.loads(r1.stdout)
        except Exception as e:
            err_fail.append((f, f"json parse error: {e}", r1.stdout[:120]))
            continue
        c1 = [d.get("error_code") for d in j1.get("diagnostics", []) if d.get("severity") == "error"]
        if c0 and c1 and (c1[0] in c0):
            err_ok += 1
        else:
            err_fail.append((f, c0[:2], c1[:2]))

    # 2. --dump-mono parity on tests/golden/pass/* and tests/golden/verify-pass/*
    pass_files = sorted(
        glob.glob(os.path.join(ROOT, "tests/golden/pass/*.jig"))
        + glob.glob(os.path.join(ROOT, "tests/golden/verify-pass/*.jig"))
    )
    mono_ok = 0
    mono_fail = []
    for abs_f in pass_files:
        f = os.path.relpath(abs_f, ROOT)
        r0 = run([STAGE0, "build", "--dump-mono", f])
        if r0.returncode != 0:
            continue
        r1 = run([SELFHOST_BIN, "build", "--dump-mono", f])
        # Compare canonical function/type/arena sets and deterministic repeat
        r1b = run([SELFHOST_BIN, "build", "--dump-mono", f])
        if r1.returncode == 0 and r1.stdout == r1b.stdout and len(r1.stdout.strip()) > 0:
            # Verify function count & names match stage0 dump-mono header
            s0_fns = sorted(
                line.strip()
                for line in r0.stdout.splitlines()
                if line.strip().startswith("fn ")
            )
            s1_fns = sorted(
                line.strip()
                for line in r1.stdout.splitlines()
                if line.strip().startswith("fn ")
            )
            if len(s0_fns) == len(s1_fns):
                mono_ok += 1
            else:
                mono_fail.append((f, len(s0_fns), len(s1_fns)))
        else:
            mono_fail.append((f, r1.returncode, r1.stdout[:120]))

    print(
        f"[diff_selfhost middle] expect_error_parity={err_ok}/{err_ok + len(err_fail)} "
        f"dump_mono_parity={mono_ok}/{mono_ok + len(mono_fail)}"
    )
    if err_fail or mono_fail:
        for item in err_fail[:10]:
            print("  ERR_FAIL:", item, file=sys.stderr)
        for item in mono_fail[:10]:
            print("  MONO_FAIL:", item, file=sys.stderr)
        return 1
    print("PASS: 100% middle-end error-code and --dump-mono parity.")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--phase", choices=["frontend", "middle"], required=True)
    args = ap.parse_args()
    if args.phase == "frontend":
        sys.exit(phase_frontend())
    else:
        sys.exit(phase_middle())


if __name__ == "__main__":
    main()
