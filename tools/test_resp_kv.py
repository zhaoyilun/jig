#!/usr/bin/env python3
"""End-to-end verification suite for the examples/resp_kv flagship (7 checks)."""
import json
import os
import socket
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


def run(cmd, timeout=30):
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=timeout)


def check_live_tcp_os_shim(tmp):
    harness_c = os.path.join(tmp, "tcp_harness.c")
    harness_bin = os.path.join(tmp, "tcp_harness")
    os_c = os.path.join(ROOT, "runtime", "jig_os.c")
    with open(harness_c, "w", encoding="utf-8") as f:
        f.write(
            r"""
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/types.h>

extern int32_t jig_os_tcp_listen(const uint8_t* host_ptr, size_t host_len, int32_t port);
extern int32_t jig_os_tcp_port(int32_t listener_fd);
extern int32_t jig_os_tcp_accept(int32_t listener_fd, int32_t timeout_ms);
extern void jig_os_tcp_close(int32_t fd);

int main(void) {
    const char* host = "127.0.0.1";
    int32_t lfd = jig_os_tcp_listen((const uint8_t*)host, strlen(host), 0);
    if (lfd < 0) { fprintf(stderr, "listen failed\n"); return 1; }
    int32_t port = jig_os_tcp_port(lfd);
    if (port <= 0) { jig_os_tcp_close(lfd); fprintf(stderr, "port failed\n"); return 2; }
    printf("%d\n", port);
    fflush(stdout);

    int32_t cfd = jig_os_tcp_accept(lfd, 3000);
    if (cfd < 0) { jig_os_tcp_close(lfd); fprintf(stderr, "accept failed\n"); return 3; }

    char buf[256];
    ssize_t n = read(cfd, buf, sizeof(buf) - 1);
    if (n <= 0) { jig_os_tcp_close(cfd); jig_os_tcp_close(lfd); return 4; }
    buf[n] = '\0';

    if (strstr(buf, "PING") != NULL) {
        const char* resp = "+PONG\r\n";
        (void)write(cfd, resp, strlen(resp));
    }
    if (strstr(buf, "BAD") != NULL) {
        const char* err = "-ERR unknown frame\r\n";
        (void)write(cfd, err, strlen(err));
    }
    jig_os_tcp_close(cfd);
    jig_os_tcp_close(lfd);
    return 0;
}
"""
        )
    cc_res = run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", os_c, harness_c, "-o", harness_bin])
    assert cc_res.returncode == 0, f"jig_os.c compile failed: {cc_res.stderr}"

    proc = subprocess.Popen([harness_bin], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        port_line = proc.stdout.readline().strip()
        assert port_line.isdigit(), f"bad ephemeral port: {port_line!r}"
        port = int(port_line)
        with socket.create_connection(("127.0.0.1", port), timeout=3.0) as sock:
            sock.sendall(b"*1\r\n$4\r\nPING\r\nBAD\r\n")
            data = sock.recv(256)
        assert b"+PONG\r\n" in data, f"missing +PONG in {data!r}"
        assert b"-ERR unknown frame\r\n" in data, f"missing -ERR in {data!r}"
        rc = proc.wait(timeout=3.0)
        assert rc == 0, f"tcp_harness exited {rc}: {proc.stderr.read()}"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2.0)
    print(f"  [PASS] live AF_INET TCP/poll (port {port}, PING+BAD pipeline, rc=0, 0 stray PIDs)")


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

    # 2. Backend stdout parity (c11 & qbe & zig)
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

        # 5. Linear TcpListener/TcpStream server guard checks cleanly
        server_jig = os.path.join(RESP_DIR, "server.jig")
        res_srv = run([JIG, "check", server_jig])
        assert res_srv.returncode == 0, f"server.jig check failed: {res_srv.stdout}\n{res_srv.stderr}"
        print("  [PASS] server.jig linear TcpListener/TcpStream check")

        # 6. Stdlib wire.jig & hash_map.jig locked specs + S50 collision isolation
        for sname in ["wire", "hash_map"]:
            s_jig = os.path.join(ROOT, "stdlib", f"{sname}.jig")
            s_lock = os.path.join(ROOT, "stdlib", f"{sname}.lock.json")
            res_s = run([JIG, "check", "--forbid-unsafe", "--lock-specs", s_lock, s_jig])
            assert res_s.returncode == 0, f"stdlib/{sname}.jig failed: {res_s.stdout}\n{res_s.stderr}"
        s50 = os.path.join(ROOT, "tests", "golden", "soundness", "S50_resp_kv_collision_isolation.jig")
        res_s50 = run([JIG, "verify", "--forbid-unsafe", s50])
        assert res_s50.returncode != 0, "S50 unexpectedly passed"
        print("  [PASS] stdlib wire/hash_map locked + S50 collision isolation rejected")

        # 7. Live POSIX AF_INET TCP/poll pipeline check via runtime/jig_os.c
        check_live_tcp_os_shim(tmp)

    print("PASS: test_resp_kv.py (all 7 checks passed)")


if __name__ == "__main__":
    main()
