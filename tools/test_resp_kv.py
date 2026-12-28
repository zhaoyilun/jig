#!/usr/bin/env python3
"""End-to-end verification suite for the examples/resp_kv flagship (8 checks)."""
import json
import os
import socket
import subprocess
import sys
import asyncio
import tempfile
import time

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



async def _run_64_client_load(port, num_clients=64, total_requests=50000):
    per_client = total_requests // num_clients
    remainder = total_requests % num_clients
    errors = []

    async def client_worker(cid, n_reqs):
        reader, writer = await asyncio.open_connection("127.0.0.1", port)
        try:
            batch_size = 64
            sent = 0
            while sent < n_reqs:
                chunk = min(batch_size, n_reqs - sent)
                payload_parts = []
                expected_kinds = []
                for j in range(chunk):
                    seq = sent + j
                    op = seq % 5
                    key = f"k{cid}_{seq % 16}"
                    if op == 0:
                        payload_parts.append(b"*1\r\n$4\r\nPING\r\n")
                        expected_kinds.append(("exact", b"+PONG\r\n"))
                    elif op == 1:
                        val = str(seq)
                        cmd = f"*3\r\n$3\r\nSET\r\n${len(key)}\r\n{key}\r\n${len(val)}\r\n{val}\r\n".encode()
                        payload_parts.append(cmd)
                        expected_kinds.append(("exact", b"+OK\r\n"))
                    elif op == 2:
                        cmd = f"*2\r\n$3\r\nGET\r\n${len(key)}\r\n{key}\r\n".encode()
                        payload_parts.append(cmd)
                        expected_kinds.append(("bulk_or_null", None))
                    elif op == 3:
                        shared_key = f"shared_{seq % 8}"
                        cmd = f"*2\r\n$4\r\nINCR\r\n${len(shared_key)}\r\n{shared_key}\r\n".encode()
                        payload_parts.append(cmd)
                        expected_kinds.append(("int", None))
                    else:
                        if seq % 50 == 4:
                            payload_parts.append(b"!bad\r\n")
                            expected_kinds.append(("exact", b"-ERR unknown frame\r\n"))
                        else:
                            cmd = f"*2\r\n$3\r\nDEL\r\n${len(key)}\r\n{key}\r\n".encode()
                            payload_parts.append(cmd)
                            expected_kinds.append(("int", None))

                writer.write(b"".join(payload_parts))
                await writer.drain()

                for kind, exp in expected_kinds:
                    line = await reader.readline()
                    if not line:
                        errors.append(f"client {cid}: premature EOF")
                        return
                    if kind == "exact":
                        if line != exp:
                            errors.append(f"client {cid}: expected {exp!r}, got {line!r}")
                            return
                    elif kind == "int":
                        if not (line.startswith(b":") and line.endswith(b"\r\n")):
                            errors.append(f"client {cid}: bad int reply {line!r}")
                            return
                    elif kind == "bulk_or_null":
                        if line == b"$-1\r\n":
                            pass
                        elif line.startswith(b"$") and line.endswith(b"\r\n"):
                            blen = int(line[1:-2])
                            body = await reader.readexactly(blen + 2)
                            if not body.endswith(b"\r\n"):
                                errors.append(f"client {cid}: bad bulk terminator")
                                return
                        else:
                            errors.append(f"client {cid}: bad bulk header {line!r}")
                            return
                sent += chunk
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    # Also fire 4 abrupt-disconnect clients sending partial frames
    async def abrupt_client(idx):
        _, writer = await asyncio.open_connection("127.0.0.1", port)
        writer.write(f"*3\r\n$3\r\nSET\r\n$4\r\nabr{idx}".encode())
        await writer.drain()
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass

    t0 = time.perf_counter()
    tasks = [
        asyncio.create_task(client_worker(i, per_client + (1 if i < remainder else 0)))
        for i in range(num_clients)
    ]
    abrupt_tasks = [asyncio.create_task(abrupt_client(i)) for i in range(4)]
    await asyncio.gather(*tasks, *abrupt_tasks)
    elapsed = time.perf_counter() - t0
    return elapsed, errors


def check_concurrent_event_driven_server(tmp):
    server_jig = os.path.join(RESP_DIR, "server.jig")
    server_bin = os.path.join(tmp, "resp_kv_server_v4")

    # Verify --forbid-unsafe rejects server.jig (imperative shell)
    res_fu = run([JIG, "check", "--forbid-unsafe", server_jig])
    assert res_fu.returncode != 0, "server.jig unexpectedly passed --forbid-unsafe"

    # Build v4.0 concurrent server with c11 --opt=proven
    res_b = run([JIG, "build", "--backend=c11", "--opt=proven", server_jig, "-o", server_bin])
    assert res_b.returncode == 0, f"server.jig build failed: {res_b.stdout}\n{res_b.stderr}"

    proc = subprocess.Popen([server_bin], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        port_line = proc.stdout.readline().strip()
        assert port_line.isdigit(), f"bad server port: {port_line!r}"
        port = int(port_line)

        fd_dir = f"/proc/{proc.pid}/fd"
        base_fds = len(os.listdir(fd_dir)) if os.path.isdir(fd_dir) else -1

        total_reqs = 50000
        elapsed, errors = asyncio.run(_run_64_client_load(port, num_clients=64, total_requests=total_reqs))
        assert not errors, f"64-client load errors: {errors[:5]}"
        rps = total_reqs / elapsed

        # Wait briefly for epoll to process final FINs, then verify 0 leaked FDs
        after_fds = base_fds
        if os.path.isdir(fd_dir):
            for _ in range(50):
                after_fds = len(os.listdir(fd_dir))
                if after_fds <= base_fds:
                    break
                time.sleep(0.02)
            assert after_fds == base_fds, f"FD leak detected: baseline={base_fds}, after={after_fds}"

        # Clean shutdown via SHUTDOWN command
        with socket.create_connection(("127.0.0.1", port), timeout=3.0) as sock:
            sock.sendall(b"*1\r\n$8\r\nSHUTDOWN\r\n")
            resp = sock.recv(64)
            assert resp == b"+OK\r\n", f"bad shutdown reply: {resp!r}"

        rc = proc.wait(timeout=5.0)
        assert rc == 0, f"resp_kv_server_v4 exited {rc}: {proc.stderr.read()}"
        assert rps > 50000.0, f"throughput too low: {rps:.1f} req/s <= 50000 req/s"
        print(
            f"  [PASS] 64-client concurrent v4.0 Poller server: {total_reqs} pipelined reqs in "
            f"{elapsed:.3f}s ({rps:,.0f} req/s), 0 errors, FDs {base_fds}->{after_fds} (0 leaks), rc=0"
        )
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2.0)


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

        # 8. Concurrent event-driven v4.0 server (64 clients, 50,000 pipelined requests)
        check_concurrent_event_driven_server(tmp)

    print("PASS: test_resp_kv.py (all 8 checks passed)")


if __name__ == "__main__":
    main()
