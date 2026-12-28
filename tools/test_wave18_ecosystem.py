#!/usr/bin/env python3
"""Wave 18 (M47-M48) Ecosystem, LSP & MCP End-to-End Verification & Latency Gate (T48.4)."""
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(ROOT, "zig-out", "bin", "jig")


def run(cmd, timeout=30, env=None):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=timeout, env=env)


def test_fmt_idempotence():
    files = sorted(glob.glob(os.path.join(ROOT, "stdlib", "*.jig")) + glob.glob(os.path.join(ROOT, "examples", "**", "*.jig"), recursive=True))
    rel_files = [os.path.relpath(f, ROOT) for f in files]
    with tempfile.TemporaryDirectory(prefix="jig_w18_fmt_") as tmp:
        shutil.copytree(os.path.join(ROOT, "stdlib"), os.path.join(tmp, "stdlib"))
        shutil.copytree(os.path.join(ROOT, "examples"), os.path.join(tmp, "examples"))
        checked = 0
        for rel in rel_files:
            r0 = run([JIG, "interface-summary", rel])
            if r0.returncode != 0:
                continue
            h0 = json.loads(r0.stdout)["interface_hash"]
            dst = os.path.join(tmp, rel)
            p1 = run([JIG, "fmt", dst])
            assert p1.returncode == 0, f"fmt pass 1 failed on {rel}: {p1.stderr}"
            p2 = run([JIG, "fmt", "--check", dst])
            assert p2.returncode == 0, f"fmt pass 2 not idempotent on {rel}:\n{p2.stdout}"
            r1 = run([JIG, "interface-summary", dst])
            assert r1.returncode == 0, f"interface-summary after fmt failed on {rel}: {r1.stderr}"
            h1 = json.loads(r1.stdout)["interface_hash"]
            assert h0 == h1, f"interface_hash changed on {rel}: {h0} != {h1}"
            checked += 1
    print(f"  [PASS] jig fmt double-pass idempotence & interface_hash invariance ({checked}/{len(rel_files)} files)")


def test_docgen():
    with tempfile.TemporaryDirectory(prefix="jig_w18_doc_") as tmp:
        out_dir = os.path.join(tmp, "docs")
        res = run([JIG, "doc", "-o", out_dir, "stdlib"])
        assert res.returncode == 0, f"jig doc failed: {res.stderr}"
        idx = os.path.join(out_dir, "index.html")
        llms = os.path.join(out_dir, "llms.txt")
        assert os.path.isfile(idx), "missing index.html"
        assert os.path.isfile(llms), "missing llms.txt"
        html_files = glob.glob(os.path.join(out_dir, "*.html"))
        assert len(html_files) >= 20, f"too few HTML files: {len(html_files)}"
        for hf in html_files:
            txt = open(hf, encoding="utf-8").read()
            assert "<!DOCTYPE html>" in txt, f"invalid HTML in {hf}"
            assert "http://" not in txt and "https://" not in txt, f"external URL found in {hf}"
        llms_txt = open(llms, encoding="utf-8").read()
        assert not any(ln.lstrip().startswith(("impl fn ", "pub impl fn ")) for ln in llms_txt.splitlines()), "impl fn leaked into llms.txt"
        assert "pub spec fn " in llms_txt, "missing pub spec fn in llms.txt"
    print(f"  [PASS] jig doc offline HTML ({len(html_files)} pages, 0 external URLs) + llms.txt (0 impl bodies)")


def test_bench():
    with tempfile.TemporaryDirectory(prefix="jig_w18_bench_") as tmp:
        bf = os.path.join(tmp, "micro.jig")
        with open(bf, "w", encoding="utf-8") as f:
            f.write(
                'pub impl fn sum_n(in n: i64) -> i64 caps(pure) {\n'
                '    var s: i64 = 0;\n'
                '    var i: i64 = 0;\n'
                '    while (i < n) { s = s +% i; i += 1; }\n'
                '    return s;\n'
                '}\n'
                'bench "sum_100" caps(pure) {\n'
                '    let r: i64 = sum_n(100);\n'
                '    if (r < 0) { return; }\n'
                '}\n'
            )
        res = run([JIG, "bench", bf, "--iters=80", "--warmup=10", "--json"])
        assert res.returncode == 0, f"jig bench failed: {res.stdout}\n{res.stderr}"
        data = json.loads(res.stdout)
        b0 = data["benchmarks"][0]
        assert b0["name"] == "sum_100"
        assert b0["iters"] == 80
        assert b0["min_ns"] <= b0["p50_ns"] <= b0["p99_ns"] <= b0["max_ns"]
        assert b0["ops_per_sec"] > 0
    print(f"  [PASS] jig bench --json (sum_100: p50={b0['p50_ns']}ns, p99={b0['p99_ns']}ns, {b0['ops_per_sec']:,.0f} ops/s)")


def lsp_send(proc, msg):
    body = json.dumps(msg).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    proc.stdin.write(header + body)
    proc.stdin.flush()


def lsp_recv(proc):
    headers = {}
    while True:
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError("LSP EOF")
        if line in (b"\r\n", b"\n"):
            break
        k, v = line.decode("ascii").split(":", 1)
        headers[k.strip().lower()] = v.strip()
    clen = int(headers["content-length"])
    body = proc.stdout.read(clen)
    return json.loads(body.decode("utf-8"))


def lsp_wait_id(proc, req_id):
    while True:
        msg = lsp_recv(proc)
        if msg.get("id") == req_id:
            return msg


def test_lsp_completion_references_rename():
    with tempfile.TemporaryDirectory(prefix="jig_w18_lsp_") as tmp:
        # Build a 55-module workspace
        for i in range(52):
            with open(os.path.join(tmp, f"mod_{i:02d}.jig"), "w", encoding="utf-8") as f:
                f.write(f"pub spec fn fn_{i:02d}(in x: i64) -> i64 caps(pure);\npub impl fn fn_{i:02d}(in x: i64) -> i64 caps(pure) {{ return x; }}\n")

        lib_path = os.path.join(tmp, "math_lib.jig")
        with open(lib_path, "w", encoding="utf-8") as f:
            f.write(
                "pub struct Point { x: i64, y: i64, }\n"
                "pub spec fn locked_add(in a: i64, in b: i64) -> i64 caps(pure)\n"
                "    requires a >= 0 && b >= 0 && a < 1000 && b < 1000;\n"
                "    ensures result == a + b;\n;\n"
                "pub impl fn locked_add(in a: i64, in b: i64) -> i64 caps(pure) { return a + b; }\n"
                "impl fn helper_inc(in a: i64) -> i64 caps(pure) { return a + 1; }\n"
            )
        # Create adjacent lock file so locked_add is spec-locked
        with open(os.path.join(tmp, "math_lib.lock.json"), "w", encoding="utf-8") as f:
            f.write('{"specs": []}\n')

        main_path = os.path.join(tmp, "main.jig")
        main_src = (
            'import ml = "./math_lib.jig";\n'
            'impl fn demo(in a: i64) -> i64 caps(pure) {\n'
            '    let r: i64 = ml.locked_add(a, 1);\n'
            '    let b: i64 = @byteSwap(r);\n'
            '    return b;\n'
            '}\n'
        )
        with open(main_path, "w", encoding="utf-8") as f:
            f.write(main_src)

        proc = subprocess.Popen([JIG, "lsp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            lsp_send(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"rootUri": f"file://{tmp}"}})
            init_r = lsp_wait_id(proc, 1)
            caps = init_r["result"]["capabilities"]
            assert caps.get("completionProvider") is not None
            assert caps.get("referencesProvider") is True
            assert caps.get("renameProvider") is True

            lsp_send(proc, {"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": f"file://{main_path}", "languageId": "jig", "version": 1, "text": main_src}}})
            # Drain didOpen diagnostics notification
            _ = lsp_recv(proc)

            # Measure 50 completion requests (`.` import summary + `@` builtins + `caps(`)
            latencies_ms = []
            req_id = 10
            for k in range(50):
                req_id += 1
                if k % 3 == 0:
                    pos = {"line": 2, "character": 22}  # after `ml.loc`
                elif k % 3 == 1:
                    pos = {"line": 3, "character": 20}  # after `@by`
                else:
                    pos = {"line": 1, "character": 38}  # inside `caps(pu`
                t0 = time.perf_counter()
                lsp_send(proc, {"jsonrpc": "2.0", "id": req_id, "method": "textDocument/completion", "params": {"textDocument": {"uri": f"file://{main_path}"}, "position": pos}})
                resp = lsp_wait_id(proc, req_id)
                latencies_ms.append((time.perf_counter() - t0) * 1000.0)
                labels = [it["label"] for it in resp["result"]]
                if k == 0:
                    assert "locked_add" in labels, f"missing locked_add in dot completion: {labels}"
                elif k == 1:
                    assert "@byteSwap" in labels, f"missing @byteSwap in @ completion: {labels}"
                elif k == 2:
                    assert "pure" in labels and "thread" in labels, f"missing caps in completion: {labels}"

            latencies_ms.sort()
            p99_ms = latencies_ms[int(len(latencies_ms) * 0.99)]
            assert p99_ms < 15.0, f"LSP completion p99 too slow: {p99_ms:.2f} ms >= 15 ms"

            # Cross-module textDocument/references for locked_add
            req_id += 1
            lsp_send(proc, {"jsonrpc": "2.0", "id": req_id, "method": "textDocument/references", "params": {"textDocument": {"uri": f"file://{main_path}"}, "position": {"line": 2, "character": 23}, "context": {"includeDeclaration": True}}})
            ref_resp = lsp_wait_id(proc, req_id)
            ref_uris = {loc["uri"] for loc in ref_resp["result"]}
            assert f"file://{main_path}" in ref_uris and f"file://{lib_path}" in ref_uris, f"expected cross-module refs, got {ref_uris}"

            # Lock-guarded textDocument/rename on locked_add -> error -32002 E_SPEC_LOCK_MISMATCH
            req_id += 1
            lsp_send(proc, {"jsonrpc": "2.0", "id": req_id, "method": "textDocument/rename", "params": {"textDocument": {"uri": f"file://{lib_path}"}, "position": {"line": 1, "character": 15}, "newName": "renamed_add"}})
            ren_locked = lsp_wait_id(proc, req_id)
            assert "error" in ren_locked and "E_SPEC_LOCK_MISMATCH" in ren_locked["error"]["message"], f"expected lock guard error, got {ren_locked}"

            # Unlocked rename on helper_inc -> WorkspaceEdit
            req_id += 1
            lsp_send(proc, {"jsonrpc": "2.0", "id": req_id, "method": "textDocument/rename", "params": {"textDocument": {"uri": f"file://{lib_path}"}, "position": {"line": 6, "character": 10}, "newName": "helper_inc_v2"}})
            ren_ok = lsp_wait_id(proc, req_id)
            assert "changes" in ren_ok["result"] and f"file://{lib_path}" in ren_ok["result"]["changes"], f"bad WorkspaceEdit: {ren_ok}"

            lsp_send(proc, {"jsonrpc": "2.0", "id": 999, "method": "shutdown", "params": None})
            _ = lsp_wait_id(proc, 999)
            lsp_send(proc, {"jsonrpc": "2.0", "method": "exit", "params": None})
            proc.wait(timeout=3.0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    print(f"  [PASS] LSP 55-module workspace: completion p99={p99_ms:.2f}ms (<15ms), cross-module refs, lock-guarded rename")


def test_mcp_workspace_refactoring():
    with tempfile.TemporaryDirectory(prefix="jig_w18_mcp_") as tmp:
        lib_path = os.path.join(tmp, "lib.jig")
        with open(lib_path, "w", encoding="utf-8") as f:
            f.write(
                "pub spec fn calc(in x: i64) -> i64 caps(pure)\n    ensures result == x;\n;\n"
                "pub impl fn calc(in x: i64) -> i64 caps(pure) { return x; }\n"
            )
        with open(os.path.join(tmp, "lib.lock.json"), "w", encoding="utf-8") as f:
            f.write('{"specs": []}\n')
        with open(os.path.join(tmp, "app.jig"), "w", encoding="utf-8") as f:
            f.write('import l = "./lib.jig";\nimpl fn run(in x: i64) -> i64 caps(pure) { return l.calc(x); }\n')

        proc = subprocess.Popen(
            [JIG, "serve", "--mcp", f"--workspace={tmp}"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            def rpc(obj):
                proc.stdin.write(json.dumps(obj) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline()
                return json.loads(line)

            tl = rpc({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
            tnames = {t["name"] for t in tl["result"]["tools"]}
            assert "jig_find_references" in tnames and "jig_rename_symbol" in tnames

            # Path jail check (-32001)
            jail = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "jig_find_references", "arguments": {"file": "../escape.jig", "symbol": "calc"}}})
            assert jail["error"]["code"] == -32001, f"expected -32001, got {jail}"

            # jig_find_references across lib.jig + app.jig
            refs = rpc({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "jig_find_references", "arguments": {"file": "lib.jig", "symbol": "calc"}}})
            refs_data = json.loads(refs["result"]["content"][0]["text"])
            assert refs_data["ok"] is True
            rfiles = {r["file"] for r in refs_data["references"]}
            assert "lib.jig" in rfiles and "app.jig" in rfiles, f"missing cross-file refs: {refs_data}"

            # jig_rename_symbol blocked without allow_relock
            ren_blk = rpc({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "jig_rename_symbol", "arguments": {"file": "lib.jig", "symbol": "calc", "new_name": "calc_v2", "dry_run": False}}})
            blk_data = json.loads(ren_blk["result"]["content"][0]["text"])
            assert blk_data["ok"] is False and blk_data["error_code"] == "E_SPEC_LOCK_MISMATCH"

            # jig_rename_symbol succeeds with allow_relock=True
            ren_ok = rpc({"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "jig_rename_symbol", "arguments": {"file": "lib.jig", "symbol": "calc", "new_name": "calc_v2", "dry_run": False, "allow_relock": True}}})
            ok_data = json.loads(ren_ok["result"]["content"][0]["text"])
            assert ok_data["ok"] is True and ok_data["applied"] is True and ok_data["files_edited"] == 2
            assert "calc_v2" in open(os.path.join(tmp, "app.jig")).read()
        finally:
            proc.stdin.close()
            proc.wait(timeout=3.0)
    print("  [PASS] MCP jig_find_references & jig_rename_symbol (path jail -32001, allow_relock guard, atomic apply)")


def main():
    test_fmt_idempotence()
    test_docgen()
    test_bench()
    test_lsp_completion_references_rename()
    test_mcp_workspace_refactoring()
    print("PASS: test_wave18_ecosystem.py (all 5 checks passed)")


if __name__ == "__main__":
    main()
