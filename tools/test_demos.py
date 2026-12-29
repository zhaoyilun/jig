#!/usr/bin/env python3
"""Unified CI & live end-to-end verification suite for Jig Flagship Demos (demos/).
Tests all 4 demos across Z3 --forbid-unsafe --lock-specs, c11, and qbe backends:
  1. demos/jig_redis  — Live RESP + inline TCP commands, INCR, PX TTL expiry, INFO, SHUTDOWN
  2. demos/jig_cron   — TOML config, TLSv1.3 webhook, 500->retry backoff, HMAC-SHA256 verification, JSON log
  3. demos/jig_serve  — Live TLSv1.3 static files, MIME + SHA-256 ETag, ../../etc/passwd -> 403 block, 404
  4. demos/jig_waldb  — Multi-process PUT/DEL/GET + injected corrupt WAL tail + crash-safe replay recovery
"""
import hashlib
import hmac
import http.server
import json
import os
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(ROOT, "zig-out", "bin", "jig")
BACKENDS = ["c11", "qbe"]


def run_cmd(cmd, cwd=ROOT, env=None, timeout=30):
    res = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    return res.returncode, res.stdout, res.stderr


def build_demo(jig_file, backend, out_bin):
    rc, out, err = run_cmd([JIG, "build", f"--backend={backend}", "-o", out_bin, jig_file], timeout=60)
    if rc != 0:
        raise RuntimeError(f"build failed ({backend}) for {jig_file}:\n{out}\n{err}")


def gen_cert(tmpdir):
    cert = os.path.join(tmpdir, "cert.pem")
    key = os.path.join(tmpdir, "key.pem")
    rc, _, err = run_cmd([
        "openssl", "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", key, "-out", cert, "-days", "1", "-nodes",
        "-subj", "/CN=127.0.0.1"
    ])
    if rc != 0:
        raise RuntimeError(f"openssl failed: {err}")
    return cert, key


def tls_http_get(port, path):
    ctx = ssl._create_unverified_context()
    with socket.create_connection(("127.0.0.1", port), timeout=5) as raw:
        with ctx.wrap_socket(raw, server_hostname="127.0.0.1") as ssock:
            proto = ssock.version()
            req = f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".encode()
            ssock.sendall(req)
            chunks = []
            while True:
                data = ssock.recv(4096)
                if not data:
                    break
                chunks.append(data)
            return proto, b"".join(chunks).decode("utf-8", errors="replace")


def gate_z3_locks():
    print("[Gate 1] Z3 --forbid-unsafe --lock-specs on all 4 demo cores ...")
    cores = [
        ("demos/jig_redis/core.jig", "demos/jig_redis/core.lock.json"),
        ("demos/jig_cron/core.jig", "demos/jig_cron/core.lock.json"),
        ("demos/jig_serve/core.jig", "demos/jig_serve/core.lock.json"),
        ("demos/jig_waldb/core.jig", "demos/jig_waldb/core.lock.json"),
    ]
    for src, lock in cores:
        rc, out, err = run_cmd([JIG, "check", "--forbid-unsafe", f"--lock-specs={lock}", src])
        if rc != 0:
            raise RuntimeError(f"Z3 lock failed for {src}:\n{out}\n{err}")
        print(f"  PASS: {src} (Z3 locked)")


def gate_jig_redis(tmpdir):
    print("[Gate 2] demos/jig_redis (c11 + qbe: RESP, inline, INCR, PX TTL, INFO) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"jig_redis_{backend}")
        build_demo("demos/jig_redis/main.jig", backend, b)
        proc = subprocess.Popen([b], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            s = socket.create_connection(("127.0.0.1", port), timeout=5)
            s.settimeout(3)

            def send_recv(payload):
                s.sendall(payload)
                return s.recv(1024).decode()

            assert send_recv(b"*1\r\n$4\r\nPING\r\n") == "+PONG\r\n"
            assert send_recv(b"*3\r\n$3\r\nSET\r\n$4\r\nlang\r\n$3\r\njig\r\n") == "+OK\r\n"
            assert send_recv(b"*2\r\n$3\r\nGET\r\n$4\r\nlang\r\n") == "$3\r\njig\r\n"
            assert send_recv(b"INCR hits\r\n") == ":1\r\n"
            assert send_recv(b"INCR hits\r\n") == ":2\r\n"
            assert send_recv(b"SET ephem bye PX 80\r\n") == "+OK\r\n"
            assert send_recv(b"GET ephem\r\n") == "$3\r\nbye\r\n"
            time.sleep(0.15)
            assert send_recv(b"GET ephem\r\n") == "$-1\r\n"
            assert send_recv(b"DEL lang\r\n") == ":1\r\n"
            info = send_recv(b"INFO\r\n")
            assert "jig_redis keys=1" in info, info
            assert send_recv(b"SHUTDOWN\r\n") == "+OK\r\n"
            s.close()
            proc.wait(timeout=5)
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: jig_redis ({backend})")


def gate_jig_cron(tmpdir, cert, key):
    print("[Gate 3] demos/jig_cron (c11 + qbe: TOML + TLSv1.3 + HMAC-SHA256 + retry backoff) ...")
    secret = b"super-secret-jig-key"
    for backend in BACKENDS:
        received = []
        fail_once = [True]

        class WebhookHandler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                sig = self.headers.get("X-Jig-Signature", "")
                expected = "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest()
                if sig != expected:
                    self.send_response(401)
                    self.end_headers()
                    return
                if fail_once[0]:
                    fail_once[0] = False
                    self.send_response(500)
                    self.send_header("Content-Length", "4")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(b"fail")
                    return
                received.append(json.loads(body.decode()))
                self.send_response(200)
                self.send_header("Content-Length", "2")
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(b"ok")

            def log_message(self, format, *args):
                pass

        httpd = http.server.HTTPServer(("127.0.0.1", 0), WebhookHandler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=cert, keyfile=key)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()

        try:
            cfg_path = os.path.join(tmpdir, f"cron_{backend}.toml")
            log_path = os.path.join(tmpdir, f"cron_{backend}.json")
            with open(cfg_path, "w") as f:
                f.write(f'[job]\ninterval_ms = 20\nmax_runs = 2\ntarget_port = {port}\nsecret = "{secret.decode()}"\n')
            b = os.path.join(tmpdir, f"jig_cron_{backend}")
            build_demo("demos/jig_cron/main.jig", backend, b)
            env = dict(os.environ, JIG_CRON_CFG=cfg_path, JIG_CRON_LOG=log_path)
            rc, out, err = run_cmd([b], env=env, timeout=15)
            assert rc == 0, f"cron rc={rc} out={out} err={err}"
            with open(log_path) as f:
                report = json.load(f)
            assert report == {"delivered": 2, "retries": 1, "runs": 2}, report
            assert len(received) == 2 and received[0]["attempt"] == 2 and received[1]["run"] == 2, received
        finally:
            httpd.shutdown()
        print(f"  PASS: jig_cron ({backend}, delivered=2, retries=1, HMAC-SHA256 verified)")


def gate_jig_serve(tmpdir, cert, key):
    print("[Gate 4] demos/jig_serve (c11 + qbe: TLSv1.3 static files, SHA-256 ETag, 403 traversal guard) ...")
    www = os.path.join(tmpdir, "www")
    os.makedirs(www, exist_ok=True)
    idx_bytes = b"<h1>Jig Secure Server</h1>"
    json_bytes = b'{"ok":true}'
    with open(os.path.join(www, "index.html"), "wb") as f:
        f.write(idx_bytes)
    with open(os.path.join(www, "data.json"), "wb") as f:
        f.write(json_bytes)
    expected_etag = hashlib.sha256(idx_bytes).hexdigest()

    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"jig_serve_{backend}")
        build_demo("demos/jig_serve/main.jig", backend, b)
        env = dict(os.environ, JIG_TLS_CERT=cert, JIG_TLS_KEY=key, JIG_SERVE_ROOT=www, JIG_MAX_REQS="4")
        proc = subprocess.Popen([b], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            proto, r1 = tls_http_get(port, "/")
            assert "200 OK" in r1 and "text/html" in r1 and expected_etag in r1 and "Jig Secure Server" in r1, r1
            _, r2 = tls_http_get(port, "/data.json")
            assert "200 OK" in r2 and "application/json" in r2 and '{"ok":true}' in r2, r2
            _, r3 = tls_http_get(port, "/../../etc/passwd")
            assert "403 Forbidden" in r3, r3
            _, r4 = tls_http_get(port, "/missing.txt")
            assert "404 Not Found" in r4, r4
            proc.wait(timeout=5)
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: jig_serve ({backend}, {proto}, ETag + 403 traversal blocked)")


def gate_jig_waldb(tmpdir):
    print("[Gate 5] demos/jig_waldb (c11 + qbe: WAL CRC32 framing + crash-corrupt tail recovery) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"jig_waldb_{backend}")
        build_demo("demos/jig_waldb/main.jig", backend, b)
        wal = os.path.join(tmpdir, f"db_{backend}.wal")
        env = dict(os.environ, JIG_WAL_PATH=wal)

        rc, out, _ = run_cmd([b, "put", "alpha", "100"], env=env)
        assert rc == 0 and out.strip() == "OK"
        rc, out, _ = run_cmd([b, "put", "beta", "200"], env=env)
        assert rc == 0 and out.strip() == "OK"
        rc, out, _ = run_cmd([b, "del", "alpha"], env=env)
        assert rc == 0 and out.strip() == "OK"

        # Inject simulated power-loss truncated garbage at WAL tail
        with open(wal, "ab") as f:
            f.write(b"JW\x01\x05\x00")

        rc, out, _ = run_cmd([b, "get", "alpha"], env=env)
        assert rc == 0 and out.strip() == "NOT_FOUND", out
        rc, out, _ = run_cmd([b, "get", "beta"], env=env)
        assert rc == 0 and out.strip() == "200", out
        rc, out, _ = run_cmd([b, "stats"], env=env)
        assert rc == 0 and "replayed=3" in out and "active=1" in out and "corrupt_tail=1" in out, out
        print(f"  PASS: jig_waldb ({backend}, replayed=3, active=1, corrupt_tail=1 recovered)")


def main():
    gate_z3_locks()
    with tempfile.TemporaryDirectory(prefix="jig_demos_") as tmpdir:
        cert, key = gen_cert(tmpdir)
        gate_jig_redis(tmpdir)
        gate_jig_cron(tmpdir, cert, key)
        gate_jig_serve(tmpdir, cert, key)
        gate_jig_waldb(tmpdir)
    print("\nALL 4 FLAGSHIP DEMOS PASSED (Z3 locked + live e2e on c11 & qbe)!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
