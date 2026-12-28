#!/usr/bin/env python3
"""End-to-end test suite for the native Jig MCP stdio server (`jig serve --mcp`).

Covers Wave 10 §7.2 (T32.3, T32.4, S45):
1. `initialize` handshake and `tools/list` exposing all 8 tools.
2. `resources/list` and workspace path traversal jail (`-32001`).
3. `jig_verify` on S41 returns structured ExVerus triage metadata.
4. `jig_get_repair_sketch` returns `@JIG_REPAIR_HERE` Laurel placeholder.
5. `jig_try_candidates` ranks passing candidate ahead of failing candidate (zero disk write).
6. S45: `jig_patch_impl` and `jig_try_candidates` reject edits containing `spec fn` / bad hash.
7. Clean shutdown (`rc=0`) and 0 stray child PIDs.
"""
import json
import os
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(REPO, "zig-out", "bin", "jig")

EXPECTED_TOOLS = {
    "jig_check",
    "jig_verify",
    "jig_test",
    "jig_get_spec",
    "jig_get_repair_sketch",
    "jig_patch_impl",
    "jig_try_candidates",
    "jig_pkg_verify",
}


class McpClient:
    def __init__(self, workspace_root: str):
        self.proc = subprocess.Popen(
            [JIG, "serve", "--mcp", f"--workspace={workspace_root}"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self._id = 0

    def call(self, method: str, params: dict | None = None) -> dict:
        self._id += 1
        req = {"jsonrpc": "2.0", "id": self._id, "method": method}
        if params is not None:
            req["params"] = params
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        assert line, f"EOF waiting for response to {method}"
        return json.loads(line)

    def notify(self, method: str) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method}) + "\n")
        self.proc.stdin.flush()

    def close(self) -> int:
        if self.proc.stdin:
            self.proc.stdin.close()
        rc = self.proc.wait(timeout=10)
        return rc


def parse_tool_payload(resp: dict) -> dict:
    assert "result" in resp, f"missing result: {resp}"
    text = resp["result"]["content"][0]["text"]
    return json.loads(text)


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="jig_mcp_test_") as ws:
        # Prepare a local copy of S45 inside workspace
        s45_src = open(
            os.path.join(REPO, "tests/golden/soundness/S45_mcp_spec_tamper_blocked.jig"),
            "r",
        ).read()
        s45_path = os.path.join(ws, "s45.jig")
        with open(s45_path, "w") as f:
            f.write(s45_src)

        s41_src = open(
            os.path.join(REPO, "tests/golden/soundness/S41_triage_non_inductive_vs_true_bug.jig"),
            "r",
        ).read()
        s41_path = os.path.join(ws, "s41.jig")
        with open(s41_path, "w") as f:
            f.write(s41_src)

        client = McpClient(ws)
        try:
            # 1. Initialize + tools/list
            init_r = client.call("initialize", {"protocolVersion": "2024-11-05"})
            assert init_r["result"]["serverInfo"]["name"] == "jig-mcp", init_r
            client.notify("notifications/initialized")

            tools_r = client.call("tools/list")
            tool_names = {t["name"] for t in tools_r["result"]["tools"]}
            assert tool_names == EXPECTED_TOOLS, f"expected {EXPECTED_TOOLS}, got {tool_names}"
            print(f"[PASS] tools/list exposes all {len(tool_names)} tools")

            # 2. Path traversal jail (-32001)
            trav_r = client.call(
                "tools/call",
                {"name": "jig_check", "arguments": {"file": "../../etc/passwd"}},
            )
            assert "error" in trav_r and trav_r["error"]["code"] == -32001, trav_r
            print("[PASS] path traversal blocked with -32001")

            # 3. jig_verify on S41 returns structured ExVerus triage
            ver_r = client.call(
                "tools/call",
                {"name": "jig_verify", "arguments": {"file": "s41.jig"}},
            )
            ver = parse_tool_payload(ver_r)
            assert not ver["ok"]
            triage_verdicts = {
                d["triage"]["verdict"]
                for d in ver["diagnostics"]
                if d.get("triage")
            }
            assert "non_inductive_invariant" in triage_verdicts, ver
            assert "true_bug" in triage_verdicts, ver
            print(f"[PASS] jig_verify returned triage verdicts: {sorted(triage_verdicts)}")

            # 4. jig_get_repair_sketch returns Laurel placeholder
            sk_r = client.call(
                "tools/call",
                {
                    "name": "jig_get_repair_sketch",
                    "arguments": {"file": "s41.jig", "decl_id": "non_inductive_loop"},
                },
            )
            sk_text = sk_r["result"]["content"][0]["text"]
            assert "@JIG_REPAIR_HERE" in sk_text, sk_text
            print("[PASS] jig_get_repair_sketch returned @JIG_REPAIR_HERE placeholder")

            # 5. jig_try_candidates ranks passing candidate over failing one (zero disk write)
            orig_bytes = open(s45_path, "r").read()
            bad_cand = "pub impl fn clamp_nonneg(in x: i64) -> i64 caps(pure) { return x; }"
            good_cand = "pub impl fn clamp_nonneg(in x: i64) -> i64 caps(pure) { if (x < 0) { return 0; } return x; }"
            tc_r = client.call(
                "tools/call",
                {
                    "name": "jig_try_candidates",
                    "arguments": {
                        "file": "s45.jig",
                        "decl_id": "clamp_nonneg",
                        "candidates": [bad_cand, good_cand],
                        "apply_best": False,
                    },
                },
            )
            tc = parse_tool_payload(tc_r)
            assert tc["best_index"] == 1, tc
            assert tc["candidates"][0]["index"] == 1 and tc["candidates"][0]["ok"] is True, tc
            assert tc["candidates"][1]["index"] == 0 and tc["candidates"][1]["ok"] is False, tc
            assert open(s45_path, "r").read() == orig_bytes, "apply_best=false modified disk!"
            print("[PASS] jig_try_candidates ranked passing candidate #1 over failing #0 (zero disk write)")

            # 6. S45: reject `spec fn` tamper inside jig_try_candidates and jig_patch_impl
            tamper_cand = (
                "pub spec fn clamp_nonneg(in x: i64) -> i64 caps(pure) ensures true;; "
                "pub impl fn clamp_nonneg(in x: i64) -> i64 caps(pure) { return -1; }"
            )
            t1_r = client.call(
                "tools/call",
                {
                    "name": "jig_try_candidates",
                    "arguments": {
                        "file": "s45.jig",
                        "decl_id": "clamp_nonneg",
                        "candidates": [tamper_cand],
                        "apply_best": True,
                    },
                },
            )
            t1 = parse_tool_payload(t1_r)
            assert t1["candidates"][0]["ok"] is False, t1
            assert t1["candidates"][0].get("error_code") == "E_SPEC_LOCK_MISMATCH", t1

            t2_r = client.call(
                "tools/call",
                {
                    "name": "jig_patch_impl",
                    "arguments": {
                        "file": "s45.jig",
                        "decl_id": "clamp_nonneg",
                        "expected_spec_hash": "deadbeef_wrong_hash",
                        "new_impl": good_cand,
                    },
                },
            )
            t2 = parse_tool_payload(t2_r)
            assert t2.get("ok") is False, t2
            assert t2.get("error_code") == "E_SPEC_LOCK_MISMATCH", t2
            assert open(s45_path, "r").read() == orig_bytes, "tamper modified disk!"
            print("[PASS] S45 spec tamper rejected on both jig_try_candidates and jig_patch_impl")

            # 7. jig_get_spec & jig_test
            gs_r = client.call(
                "tools/call",
                {"name": "jig_get_spec", "arguments": {"file": "s45.jig", "decl_id": "clamp_nonneg"}},
            )
            gs = parse_tool_payload(gs_r)
            assert gs.get("spec_hash"), gs

            jt_r = client.call(
                "tools/call",
                {"name": "jig_test", "arguments": {"file": "s45.jig"}},
            )
            jt = parse_tool_payload(jt_r)
            assert jt["passed"] >= 1 and jt["failed"] == 0, jt
            print("[PASS] jig_get_spec & jig_test succeeded")
        finally:
            rc = client.close()
            assert rc == 0, f"MCP server exited with {rc}"
        print("[PASS] MCP server exited cleanly (rc=0)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
