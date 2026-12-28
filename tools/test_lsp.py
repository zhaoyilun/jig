#!/usr/bin/env python3
"""
Wave 3 M17 E2E test for `jig lsp` (Content-Length stdio Language Server).
Verifies:
  1. initialize / initialized handshake & advertised capabilities
  2. didOpen (fast check) + didSave (real Z3 verify + formatted counterexample)
  3. didChange + didSave after fix clears diagnostics to []
  4. hover on spec fn returns Markdown with spec_hash
  5. definition jumps spec -> impl and cross-module import alias -> target file
  6. codeAction offers impl skeleton generation & lock module specs
  7. workspace/executeCommand `jig.lockSpecs` writes lockfile inside workspace
     and blocks path traversal outside workspace root
  8. clean shutdown + exit (exit code 0, zero stray child processes)
"""
import json
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
JIG_BIN = ROOT / "zig-out" / "bin" / "jig"


def send_lsp(proc: subprocess.Popen, payload: dict) -> None:
    body = json.dumps(payload).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    proc.stdin.write(header + body)
    proc.stdin.flush()


def recv_lsp(proc: subprocess.Popen) -> dict:
    content_length = None
    while True:
        line = proc.stdout.readline()
        if not line:
            stderr = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
            raise RuntimeError(f"LSP exited early: {stderr}")
        s = line.decode("ascii").rstrip("\r\n")
        if s == "":
            break
        if ":" in s:
            k, v = s.split(":", 1)
            if k.strip().lower() == "content-length":
                content_length = int(v.strip())
    assert content_length is not None, "missing Content-Length header"
    raw = proc.stdout.read(content_length)
    assert len(raw) == content_length, f"truncated LSP frame: got {len(raw)}/{content_length}"
    return json.loads(raw.decode("utf-8"))


def recv_response(proc: subprocess.Popen, target_id: int) -> tuple[dict, list[dict]]:
    notifications: list[dict] = []
    while True:
        msg = recv_lsp(proc)
        if msg.get("id") == target_id:
            return msg, notifications
        notifications.append(msg)


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        td_path = pathlib.Path(td).resolve()
        math_file = td_path / "math.jig"
        math_file.write_text(
            "impl fn inc(in x: i64) -> i64 caps(pure) { return x + 1; }\n",
            encoding="utf-8",
        )
        main_file = td_path / "main.jig"
        buggy_src = """import math = "./math.jig";

spec fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure)
    requires x >= 0;
    requires y >= 0;
    requires x + y <= 1000;
    ensures result == x + y;
;

impl fn clamped_add(in x: i64, in y: i64) -> i64 caps(pure) {
    return x + y + 1;
}

spec fn todo_fn(in a: i64) -> i64 caps(pure)
    ensures result == a;
;
"""
        fixed_src = buggy_src.replace("return x + y + 1;", "return x + y;")
        main_file.write_text(buggy_src, encoding="utf-8")
        main_uri = f"file://{main_file}"
        math_uri = f"file://{math_file}"
        root_uri = f"file://{td_path}"

        proc = subprocess.Popen(
            [str(JIG_BIN), "lsp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            # 1. Initialize handshake
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"processId": None, "rootUri": root_uri, "capabilities": {}},
            })
            r_init, _ = recv_response(proc, 1)
            caps = r_init["result"]["capabilities"]
            assert caps["textDocumentSync"] == 1
            assert caps["hoverProvider"] is True
            assert caps["definitionProvider"] is True
            assert caps["codeActionProvider"] is True
            print("[PASS] initialize handshake & capabilities")

            send_lsp(proc, {"jsonrpc": "2.0", "method": "initialized", "params": {}})

            # 2. didOpen (fast check -> 0 errors)
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didOpen",
                "params": {"textDocument": {"uri": main_uri, "languageId": "jig", "version": 1, "text": buggy_src}},
            })
            n_open = recv_lsp(proc)
            assert n_open["method"] == "textDocument/publishDiagnostics"
            assert n_open["params"]["uri"] == main_uri
            print(f"[PASS] didOpen publishDiagnostics (count={len(n_open['params']['diagnostics'])})")

            # 3. didSave (real Z3 verify -> E_SMT_POSTCONDITION_FAILED + counterexample)
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didSave",
                "params": {"textDocument": {"uri": main_uri}, "text": buggy_src},
            })
            n_save_bug = recv_lsp(proc)
            assert n_save_bug["method"] == "textDocument/publishDiagnostics"
            diags_bug = n_save_bug["params"]["diagnostics"]
            assert diags_bug, f"expected Z3 diagnostic on buggy didSave, got {n_save_bug}"
            assert diags_bug[0]["code"] == "E_SMT_POSTCONDITION_FAILED", f"unexpected diag: {diags_bug[0]}"
            assert "counterexample:" in diags_bug[0]["message"], f"missing counterexample: {diags_bug[0]['message']}"
            print(f"[PASS] didSave buggy -> {diags_bug[0]['code']} with counterexample")

            # 4. didChange + didSave with fix -> diagnostics cleared
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didChange",
                "params": {
                    "textDocument": {"uri": main_uri, "version": 2},
                    "contentChanges": [{"text": fixed_src}],
                },
            })
            _ = recv_lsp(proc)  # didChange publishDiagnostics

            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didSave",
                "params": {"textDocument": {"uri": main_uri}, "text": fixed_src},
            })
            n_save_fix = recv_lsp(proc)
            assert n_save_fix["method"] == "textDocument/publishDiagnostics"
            assert n_save_fix["params"]["diagnostics"] == [], f"expected clean diagnostics after fix: {n_save_fix}"
            print("[PASS] didSave fixed -> diagnostics cleared (0 errors)")

            # 5. hover on `clamped_add` spec line (line 2, char 10)
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "textDocument/hover",
                "params": {"textDocument": {"uri": main_uri}, "position": {"line": 2, "character": 10}},
            })
            r_hover, _ = recv_response(proc, 2)
            hover_md = r_hover["result"]["contents"]["value"]
            assert "spec_hash" in hover_md and "clamped_add" in hover_md, f"unexpected hover: {hover_md}"
            print("[PASS] hover returns Markdown contract + spec_hash")

            # 6a. definition on `clamped_add` spec -> jumps to impl line (line 9, 0-indexed)
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 3,
                "method": "textDocument/definition",
                "params": {"textDocument": {"uri": main_uri}, "position": {"line": 2, "character": 10}},
            })
            r_def_same, _ = recv_response(proc, 3)
            assert r_def_same["result"]["uri"] == main_uri
            assert r_def_same["result"]["range"]["start"]["line"] == 9, f"expected impl line 9, got {r_def_same}"
            print("[PASS] definition spec -> impl (same file)")

            # 6b. definition on `math` import alias (line 0, char 8) -> math.jig
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "textDocument/definition",
                "params": {"textDocument": {"uri": main_uri}, "position": {"line": 0, "character": 8}},
            })
            r_def_mod, _ = recv_response(proc, 4)
            assert r_def_mod["result"]["uri"] == math_uri, f"expected {math_uri}, got {r_def_mod}"
            print("[PASS] definition cross-module import alias -> math.jig")

            # 7. codeAction offers impl skeleton for `todo_fn` and Lock module specs
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "textDocument/codeAction",
                "params": {
                    "textDocument": {"uri": main_uri},
                    "range": {"start": {"line": 13, "character": 0}, "end": {"line": 13, "character": 10}},
                    "context": {"diagnostics": []},
                },
            })
            r_ca, _ = recv_response(proc, 5)
            titles = [a["title"] for a in r_ca["result"]]
            assert any("todo_fn" in t for t in titles), f"missing skeleton action: {titles}"
            assert any("Lock module specs" in t for t in titles), f"missing lock action: {titles}"
            print(f"[PASS] codeAction ({len(titles)} actions: {titles})")

            # 8a. executeCommand jig.lockSpecs inside workspace succeeds
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 6,
                "method": "workspace/executeCommand",
                "params": {"command": "jig.lockSpecs", "arguments": [main_uri]},
            })
            r_lock_ok, _ = recv_response(proc, 6)
            assert r_lock_ok["result"]["ok"] is True
            assert pathlib.Path(r_lock_ok["result"]["lockfile_path"]).exists()
            print("[PASS] executeCommand jig.lockSpecs wrote .lock.json")

            # 8b. executeCommand jig.lockSpecs path traversal rejected
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "id": 7,
                "method": "workspace/executeCommand",
                "params": {"command": "jig.lockSpecs", "arguments": [f"file://{td_path}/../etc/passwd"]},
            })
            r_lock_bad, _ = recv_response(proc, 7)
            assert "error" in r_lock_bad and r_lock_bad["error"]["code"] == -32001, f"expected traversal block: {r_lock_bad}"
            print("[PASS] path traversal outside workspace root blocked (-32001)")

            # 8b. Acceptance fix regression: LSP publishDiagnostics MUST run tir_lower + borrow_check
            sink_src = (
                "impl fn consume(sink x: i64) -> void caps(pure) { let _y: i64 = x; }\n"
                "impl fn bad_sink(in c: bool, in v: i64) -> void caps(pure) {\n"
                "    let s: i64 = v;\n"
                "    if (c) { consume(s); }\n"
                "    consume(s);\n"
                "}\n"
            )
            sink_file = td_path / "bad_sink.jig"
            sink_file.write_text(sink_src, encoding="utf-8")
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didOpen",
                "params": {"textDocument": {"uri": f"file://{sink_file}", "languageId": "jig", "version": 1, "text": sink_src}},
            })
            msg_sink = recv_lsp(proc)
            assert msg_sink["method"] == "textDocument/publishDiagnostics"
            assert any(d.get("code") == "E_USE_AFTER_SINK" for d in msg_sink["params"]["diagnostics"]), f"LSP missed E_USE_AFTER_SINK: {msg_sink}"
            print("[PASS] LSP publishDiagnostics catches E_USE_AFTER_SINK")

            alias_src = (
                "impl fn swap_pair(inout a: i64, in b: i64) -> void caps(pure) { return; }\n"
                "impl fn bad_alias(inout x: i64) -> void caps(pure) { swap_pair(x, x); }\n"
            )
            alias_file = td_path / "bad_alias.jig"
            alias_file.write_text(alias_src, encoding="utf-8")
            send_lsp(proc, {
                "jsonrpc": "2.0",
                "method": "textDocument/didOpen",
                "params": {"textDocument": {"uri": f"file://{alias_file}", "languageId": "jig", "version": 1, "text": alias_src}},
            })
            msg_alias = recv_lsp(proc)
            assert msg_alias["method"] == "textDocument/publishDiagnostics"
            assert any(d.get("code") == "E_MUT_ALIAS" for d in msg_alias["params"]["diagnostics"]), f"LSP missed E_MUT_ALIAS: {msg_alias}"
            print("[PASS] LSP publishDiagnostics catches E_MUT_ALIAS")

            # 9. Clean shutdown + exit
            send_lsp(proc, {"jsonrpc": "2.0", "id": 8, "method": "shutdown", "params": None})
            r_shut, _ = recv_response(proc, 8)
            assert r_shut["result"] is None
            send_lsp(proc, {"jsonrpc": "2.0", "method": "exit"})
            rc = proc.wait(timeout=5)
            assert rc == 0, f"expected clean exit 0, got {rc}"
            daemon_pid = proc.pid
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
            daemon_pid = proc.pid

        pgrep = subprocess.run(["pgrep", "-P", str(daemon_pid)], capture_output=True, text=True)
        assert not pgrep.stdout.strip(), f"stray child processes: {pgrep.stdout.strip()}"
        print("[PASS] shutdown + exit clean (rc=0, 0 stray child processes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
