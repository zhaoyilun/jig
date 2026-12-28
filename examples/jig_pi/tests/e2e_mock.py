#!/usr/bin/env python3
"""
jig-pi v0.1 End-to-End Verification & Differential Parity Suite (c11 & qbe).
Tests:
  1. All 5 core/*.jig modules pass `jig verify --forbid-unsafe --lock-specs` (0 refuted).
  2. Full offline `read -> edit -> bash -> final` loop in `-p` print mode + JSONL session persistence.
  3. `--mode json` stdin/stdout JSON event stream mode.
  4. `bash` output bounded truncation at 50 KB (51,200 bytes) and 2,000 lines.
  5. Exact byte-for-byte behavioral parity between `c11` and `qbe` backends.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
JIG = ROOT / "zig-out" / "bin" / "jig"
PI_DIR = ROOT / "examples" / "jig_pi"
CORE_MODULES = ["state", "edit_core", "trunc_core", "jsonl_core", "protocol"]


def run(cmd, env=None, input_text=None):
    merged_env = os.environ.copy()
    merged_env["PATH"] = f"/home/spark/.local/zig:/home/spark/.local/bin:{merged_env.get('PATH', '')}"
    if env:
        merged_env.update(env)
    p = subprocess.run(
        cmd,
        cwd=str(ROOT),
        env=merged_env,
        input=input_text,
        text=True,
        capture_output=True,
    )
    return p


def verify_core_modules():
    total_proved = 0
    for mod in CORE_MODULES:
        jig_f = PI_DIR / "core" / f"{mod}.jig"
        lock_f = PI_DIR / "core" / f"{mod}.lock.json"
        p = run([str(JIG), "verify", "--forbid-unsafe", f"--lock-specs={lock_f}", "--format=json", str(jig_f)])
        assert p.returncode == 0, f"verify failed for {mod}: {p.stdout}\n{p.stderr}"
        data = json.loads(p.stdout)
        assert data["ok"] is True, f"{mod} not ok: {data}"
        assert data["stats"]["smt_refuted"] == 0, f"{mod} had refuted VCs: {data}"
        proved = data["stats"]["smt_proved"]
        total_proved += proved
        print(f"  [PASS] core/{mod}.jig: proved={proved}, refuted=0, bounds={data['stats']['proven_bounds']}")
    print(f"[GATE 1 PASS] All 5 core modules verified (--forbid-unsafe --lock-specs): {total_proved} VCs proved, 0 refuted.")


def build_backends(tmpdir: Path):
    bins = {}
    for backend in ("c11", "qbe"):
        out_bin = tmpdir / f"jig_pi_{backend}"
        p = run([
            str(JIG), "build",
            f"--backend={backend}",
            f"--link-zig={PI_DIR / 'zig_bridge' / 'pi_bridge.zig'}",
            "-o", str(out_bin),
            str(PI_DIR / "shell" / "main.jig"),
        ])
        assert p.returncode == 0, f"build {backend} failed:\n{p.stdout}\n{p.stderr}"
        bins[backend] = out_bin
        print(f"  [PASS] Built jig-pi ({backend}) -> {out_bin.name}")
    return bins


def test_read_edit_bash_final(bins, tmpdir: Path):
    outputs = {}
    for backend, exe in bins.items():
        target = tmpdir / f"target_{backend}.txt"
        target.write_text("version = 1\nstatus = draft\n")
        session = tmpdir / f"session_{backend}.jsonl"
        sse = tmpdir / f"mock_sse_{backend}.txt"
        sse.write_text(
            f"data: TOOL|read|{target}\n"
            f"data: TOOL|edit|{target}|status = draft|status = verified\n"
            f"data: TOOL|bash|cat {target}\n"
            f"data: FINAL|Updated target to verified.\n"
            f"data: [DONE]\n"
        )

        # Print mode (-p)
        p = run(
            [str(exe), "-p", "update status to verified", "--session", str(session)],
            env={"JIG_PI_MOCK_SSE": str(sse)},
        )
        assert p.returncode == 0, f"{backend} -p failed: {p.stderr}"
        assert p.stdout.strip() == "Updated target to verified.", f"unexpected stdout: {p.stdout!r}"
        assert target.read_text() == "version = 1\nstatus = verified\n", f"file not edited: {target.read_text()!r}"

        # Validate JSONL session log
        lines = [json.loads(ln) for ln in session.read_text().strip().splitlines()]
        assert len(lines) == 5, f"expected 5 JSONL entries (user + 3 tools + assistant), got {len(lines)}"
        assert [x["role"] for x in lines] == ["user", "tool", "tool", "tool", "assistant"]
        assert all(x["tokens"] > 0 for x in lines)
        outputs[backend] = (p.stdout, [x["role"] for x in lines], target.read_text())

    assert outputs["c11"] == outputs["qbe"], f"c11/qbe parity mismatch: {outputs}"
    print("[GATE 2 PASS] Full read -> edit -> bash -> final loop + JSONL session verified on c11 & qbe (identical).")


def test_json_mode_and_truncation(bins, tmpdir: Path):
    trunc_results = {}
    for backend, exe in bins.items():
        # 1. Over 50 KB (70,000 bytes single line)
        sse_bytes = tmpdir / f"sse_bytes_{backend}.txt"
        sse_bytes.write_text(
            "data: TOOL|bash|python3 -c 'import sys; sys.stdout.write(\"A\" * 70000)'\n"
            "data: FINAL|done_bytes\n"
        )
        p1 = run(
            [str(exe), "--mode", "json"],
            env={"JIG_PI_MOCK_SSE": str(sse_bytes)},
            input_text="test 50kb truncation\n",
        )
        assert p1.returncode == 0, f"{backend} bytes trunc failed: {p1.stderr}"
        evs1 = [json.loads(ln) for ln in p1.stdout.strip().splitlines()]
        ev_names1 = [e["event"] for e in evs1]
        assert ev_names1 == ["start", "tool_bash_truncated_bytes", "final"], f"unexpected events: {ev_names1}"
        kept_bytes = len(evs1[1]["data"].encode("utf-8"))
        assert kept_bytes == 51200, f"expected exact 51200 bytes cap, got {kept_bytes}"

        # 2. Over 2,000 lines (2,500 short lines)
        sse_lines = tmpdir / f"sse_lines_{backend}.txt"
        sse_lines.write_text(
            "data: TOOL|bash|python3 -c 'print(\"\\n\".join(f\"L{i}\" for i in range(2500)))'\n"
            "data: FINAL|done_lines\n"
        )
        p2 = run(
            [str(exe), "--mode", "json"],
            env={"JIG_PI_MOCK_SSE": str(sse_lines)},
            input_text="test 2000 line truncation\n",
        )
        assert p2.returncode == 0, f"{backend} lines trunc failed: {p2.stderr}"
        evs2 = [json.loads(ln) for ln in p2.stdout.strip().splitlines()]
        ev_names2 = [e["event"] for e in evs2]
        assert ev_names2 == ["start", "tool_bash_truncated_lines", "final"], f"unexpected events: {ev_names2}"
        kept_lines = evs2[1]["data"].count("\n")
        assert kept_lines == 2000, f"expected exact 2000 lines cap, got {kept_lines}"

        trunc_results[backend] = (p1.stdout, p2.stdout)

    assert trunc_results["c11"] == trunc_results["qbe"], "c11/qbe JSON mode / truncation parity mismatch!"
    print("[GATE 3 PASS] --mode json (stdin/stdout) + 50 KB (51200B) & 2000-line bounded truncation verified on c11 & qbe (byte-identical).")


def main():
    print("=== jig-pi v0.1 End-to-End Verification Suite ===")
    verify_core_modules()
    with tempfile.TemporaryDirectory(prefix="jig_pi_e2e_") as td:
        tmpdir = Path(td)
        bins = build_backends(tmpdir)
        test_read_edit_bash_final(bins, tmpdir)
        test_json_mode_and_truncation(bins, tmpdir)
    print("\nALL JIG-PI V0.1 GATES PASSED (c11 & qbe 100% parity).")


if __name__ == "__main__":
    main()
