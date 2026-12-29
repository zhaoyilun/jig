#!/usr/bin/env python3
"""Unified CI runner for Jig examples/ (Cookbook + Net Async + Verified Gateway).
Modeled after odin-lang/examples CI:
  1. Verifies Z3 --forbid-unsafe --lock-specs on verified core modules
  2. Compiles & runs all 8 Cookbook examples on c11 and qbe
  3. Runs live end-to-end tests for async_chat, tls_proxy, https_monitor, and verified_gateway
"""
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
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG = os.path.join(ROOT, "zig-out", "bin", "jig")
BACKENDS = ["c11", "qbe"]


def run_cmd(cmd, cwd=ROOT, env=None, timeout=30):
    res = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
    return res.returncode, res.stdout, res.stderr


def build_example(jig_file, backend, out_bin):
    rc, out, err = run_cmd([JIG, "build", f"--backend={backend}", "-o", out_bin, jig_file], timeout=60)
    if rc != 0:
        raise RuntimeError(f"build failed ({backend}) for {jig_file}:\n{out}\n{err}")


def gen_self_signed_cert(tmpdir):
    cert = os.path.join(tmpdir, "cert.pem")
    key = os.path.join(tmpdir, "key.pem")
    rc, out, err = run_cmd([
        "openssl", "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", key, "-out", cert, "-days", "1", "-nodes",
        "-subj", "/CN=127.0.0.1"
    ])
    if rc != 0:
        raise RuntimeError(f"openssl cert gen failed: {err}")
    return cert, key


class LoopbackHttpsHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"hello-tls13-cookbook" if self.path == "/hello" else b"{\"ok\":true}"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


class LoopbackUpstreamHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"{\"upstream\":\"echo-ok\",\"path\":\"" + self.path.encode() + b"\"}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


def start_https_server(cert, key):
    httpd = http.server.HTTPServer(("127.0.0.1", 0), LoopbackHttpsHandler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert, keyfile=key)
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    return httpd, httpd.server_address[1]


def start_http_server():
    httpd = http.server.HTTPServer(("127.0.0.1", 0), LoopbackUpstreamHandler)
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    return httpd, httpd.server_address[1]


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


def test_z3_locks():
    print("[Gate 1] Z3 --forbid-unsafe --lock-specs on verified_gateway/policy.jig ...")
    rc, out, err = run_cmd([JIG, "check", "--forbid-unsafe", "--lock-specs=examples/verified_gateway/policy.lock.json", "examples/verified_gateway/policy.jig"])
    if rc != 0:
        raise RuntimeError(f"Z3 lock check failed:\n{out}\n{err}")
    print("  PASS: examples/verified_gateway/policy.jig (Z3 locked)")


def test_cookbook(tmpdir, cert, key, https_port):
    print("[Gate 2] Cookbook 01..08 (c11 + qbe) ...")
    simple_cases = [
        ("examples/cookbook/01_cli_args.jig", ["--verbose", "demo"], "mode=verbose"),
        ("examples/cookbook/02_fs_and_paths.jig", [], "fs_ok bytes=21"),
        ("examples/cookbook/03_json_roundtrip.jig", [], '"lang":"jig"'),
        ("examples/cookbook/04_crypto_hmac_hex.jig", [], "b64=amlnLXZlcmlmaWVk hex=4a494721"),
        ("examples/cookbook/05_threads_and_atomics.jig", [], "sum=5050"),
        ("examples/cookbook/06_event_loop_timers.jig", [], "event_loop_ok repeats="),
    ]
    for backend in BACKENDS:
        for src, args, expected in simple_cases:
            bin_path = os.path.join(tmpdir, f"{os.path.basename(src)}_{backend}")
            build_example(src, backend, bin_path)
            rc, out, err = run_cmd([bin_path] + args)
            if rc != 0 or expected not in out:
                raise RuntimeError(f"{src} ({backend}) failed: rc={rc}\nout={out}\nerr={err}")
        b07 = os.path.join(tmpdir, f"07_https_client_{backend}")
        build_example("examples/cookbook/07_https_client.jig", backend, b07)
        target_url = "https:" + f"//127.0.0.1:{https_port}/hello"
        env = dict(os.environ, JIG_HTTPS_URL=target_url)
        rc, out, err = run_cmd([b07], env=env)
        if rc != 0 or "200" not in out or "hello-tls13-cookbook" not in out:
            raise RuntimeError(f"07_https_client ({backend}) failed: rc={rc}\nout={out}\nerr={err}")
        b08 = os.path.join(tmpdir, f"08_tls_server_{backend}")
        build_example("examples/cookbook/08_tls_server.jig", backend, b08)
        env = dict(os.environ, JIG_TLS_CERT=cert, JIG_TLS_KEY=key)
        proc = subprocess.Popen([b08], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            proto, resp = tls_http_get(port, "/")
            proc.wait(timeout=5)
            if proc.returncode != 0 or "Hello from Jig!" not in resp:
                raise RuntimeError(f"08_tls_server ({backend}) failed: proto={proto} resp={resp}")
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: cookbook 01..08 ({backend})")


def test_async_chat(tmpdir):
    print("[Gate 3] examples/net_async/async_chat (c11 + qbe) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"async_chat_{backend}")
        build_example("examples/net_async/async_chat/main.jig", backend, b)
        proc = subprocess.Popen([b], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            c1 = socket.create_connection(("127.0.0.1", port), timeout=5)
            c2 = socket.create_connection(("127.0.0.1", port), timeout=5)
            c1.settimeout(3)
            c2.settimeout(3)
            time.sleep(0.05)
            c1.sendall(b"alice: hi bob\n")
            got2 = c2.recv(256)
            if b"alice: hi bob" not in got2:
                raise RuntimeError(f"async_chat ({backend}) c2 did not receive broadcast: {got2!r}")
            c2.sendall(b"bob: hello alice\n")
            got1 = c1.recv(256)
            if b"bob: hello alice" not in got1:
                raise RuntimeError(f"async_chat ({backend}) c1 did not receive broadcast: {got1!r}")
            c1.sendall(b"SHUTDOWN\n")
            c1.close()
            c2.close()
            proc.wait(timeout=5)
            if proc.returncode != 0:
                raise RuntimeError(f"async_chat ({backend}) exit={proc.returncode}")
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: async_chat ({backend})")


def test_tls_proxy(tmpdir, cert, key, upstream_port):
    print("[Gate 4] examples/net_async/tls_proxy (c11 + qbe) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"tls_proxy_{backend}")
        build_example("examples/net_async/tls_proxy/main.jig", backend, b)
        env = dict(os.environ, JIG_TLS_CERT=cert, JIG_TLS_KEY=key,
                   JIG_UPSTREAM_PORT=str(upstream_port), JIG_MAX_CONNS="1")
        proc = subprocess.Popen([b], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            proto, resp = tls_http_get(port, "/proxied")
            proc.wait(timeout=5)
            if proc.returncode != 0 or '"upstream":"echo-ok"' not in resp or '"/proxied"' not in resp:
                raise RuntimeError(f"tls_proxy ({backend}) failed: proto={proto} resp={resp}")
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: tls_proxy ({backend}, {proto})")


def test_https_monitor(tmpdir, https_port):
    print("[Gate 5] examples/net_async/https_monitor (c11 + qbe) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"https_monitor_{backend}")
        build_example("examples/net_async/https_monitor/main.jig", backend, b)
        env = dict(os.environ, JIG_TARGET_PORT=str(https_port))
        proc = subprocess.Popen([b], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            status_port = int(proc.stdout.readline().strip())
            time.sleep(0.15)
            status_url = "http:" + f"//127.0.0.1:{status_port}/status"
            with urllib.request.urlopen(status_url, timeout=5) as r:
                data = json.loads(r.read().decode())
            proc.wait(timeout=5)
            if proc.returncode != 0 or data.get("service") != "jig-https-monitor" or data.get("ok", 0) < 1 or data.get("last_status") != 200:
                raise RuntimeError(f"https_monitor ({backend}) bad status: {data}")
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: https_monitor ({backend}, probes={data['probes']}, ok={data['ok']})")


def test_verified_gateway(tmpdir, cert, key, upstream_port):
    print("[Gate 6] examples/verified_gateway (c11 + qbe, live TLSv1.3 + rate-limit) ...")
    for backend in BACKENDS:
        b = os.path.join(tmpdir, f"verified_gateway_{backend}")
        build_example("examples/verified_gateway/main.jig", backend, b)
        env = dict(os.environ, JIG_TLS_CERT=cert, JIG_TLS_KEY=key,
                   JIG_UPSTREAM_PORT=str(upstream_port), JIG_MAX_REQS="5")
        proc = subprocess.Popen([b], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            port = int(proc.stdout.readline().strip())
            proto, r1 = tls_http_get(port, "/health")
            assert "200 OK" in r1 and '"verified":true' in r1, r1
            _, r2 = tls_http_get(port, "/api/echo")
            assert "200 OK" in r2 and '"upstream":"echo-ok"' in r2, r2
            _, r3 = tls_http_get(port, "/api/echo")
            assert "200 OK" in r3 and '"upstream":"echo-ok"' in r3, r3
            _, r4 = tls_http_get(port, "/api/echo")
            assert "429 Too Many Requests" in r4 and '"rate_limited"' in r4, r4
            _, r5 = tls_http_get(port, "/metrics")
            assert "200 OK" in r5, r5
            body5 = json.loads(r5.split("\r\n\r\n", 1)[1])
            assert body5["allowed"] == 2 and body5["rate_limited"] == 1 and body5["tokens"] == 0, body5
            proc.wait(timeout=5)
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()
        print(f"  PASS: verified_gateway ({backend}, {proto}, metrics={body5})")


def main():
    test_z3_locks()
    with tempfile.TemporaryDirectory(prefix="jig_examples_") as tmpdir:
        cert, key = gen_self_signed_cert(tmpdir)
        https_srv, https_port = start_https_server(cert, key)
        http_srv, upstream_port = start_http_server()
        try:
            test_cookbook(tmpdir, cert, key, https_port)
            test_async_chat(tmpdir)
            test_tls_proxy(tmpdir, cert, key, upstream_port)
            test_https_monitor(tmpdir, https_port)
            test_verified_gateway(tmpdir, cert, key, upstream_port)
        finally:
            https_srv.shutdown()
            http_srv.shutdown()
    print("\nALL EXAMPLE GATES PASSED (Cookbook 01..08 + Net Async 3/3 + Verified Gateway, c11 & qbe)!")
    return 0


if __name__ == "__main__":
    sys.exit(main())
