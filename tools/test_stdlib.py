#!/usr/bin/env python3
"""Phased Jig Standard Library Verification & Multi-Backend Gate Runner (Waves 21-29)."""

import argparse
import os
import subprocess
import sys
import socket
import ssl
import tempfile
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
JIG_BIN = os.environ.get("JIG_BIN", os.path.join(ROOT, "zig-out", "bin", "jig"))

# Ensure zig and qbe are on PATH when available locally
EXTRA_PATHS = ["/home/spark/.local/zig", "/home/spark/.local/bin"]
ENV = os.environ.copy()
ENV["PATH"] = ":".join(p for p in EXTRA_PATHS if os.path.isdir(p)) + ":" + ENV.get("PATH", "")

PHASES = {
    0: {
        "name": "Phase 0 (Wave 21): Runtime Unlock, Bit/Atomic/TestingAlloc & Float Parity",
        "verify_pure": [
            ("stdlib/bit.jig", "stdlib/bit.lock.json"),
            ("stdlib/alloc.jig", "stdlib/alloc.lock.json"),
        ],
        "check_only": [
            "stdlib/atomic.jig",
            "stdlib/cli.jig",
        ],
        "tests": [
            ("tests/stdlib/phase0_bit.jig", "24\n", "", ["zig", "c11", "qbe"]),
            ("tests/stdlib/phase0_atomic.jig", "777\n", "", ["c11", "qbe"]),
            ("tests/stdlib/phase0_alloc.jig", "384\n", "", ["c11", "qbe"]),
            ("tests/stdlib/phase0_cli.jig", "ok_out\n", "ok_err\n", ["c11", "qbe"]),
            ("tests/stdlib/phase0_float.jig", "7\n", "", ["zig", "c11", "qbe"]),
        ],
    },
    1: {
        "name": "Phase 1 (Wave 22): Core Memory & Verified Data Structures",
        "verify_pure": [
            ("stdlib/mem.jig", "stdlib/mem.lock.json"),
            ("stdlib/bitset.jig", "stdlib/bitset.lock.json"),
            ("stdlib/deque.jig", "stdlib/deque.lock.json"),
            ("stdlib/prio_queue.jig", "stdlib/prio_queue.lock.json"),
            ("stdlib/hash_set.jig", "stdlib/hash_set.lock.json"),
        ],
        "check_only": [],
        "tests": [
            ("tests/stdlib/phase1_core.jig", "22\n", "", ["c11", "qbe"]),
        ],
    },
    2: {
        "name": "Phase 2 (Wave 23): Math, Libm F64 & PRNG",
        "verify_pure": [
            ("stdlib/math_ext.jig", "stdlib/math_ext.lock.json"),
            ("stdlib/rand.jig", "stdlib/rand.lock.json"),
        ],
        "check_only": [
            "stdlib/math_f64.jig",
        ],
        "tests": [
            ("tests/stdlib/phase2_math_rand.jig", "17\n", "", ["c11", "qbe"]),
        ],
    },
    3: {
        "name": "Phase 3 (Wave 24): ASCII, Unicode & Buffered IO",
        "verify_pure": [
            ("stdlib/ascii.jig", "stdlib/ascii.lock.json"),
            ("stdlib/unicode.jig", "stdlib/unicode.lock.json"),
            ("stdlib/io_buf.jig", "stdlib/io_buf.lock.json"),
        ],
        "check_only": [],
        "tests": [
            ("tests/stdlib/phase3_text_io.jig", "12\n", "", ["c11", "qbe"]),
        ],
    },
    4: {
        "name": "Phase 4 (Wave 25): Path, Time/CivilDate & OS Primitives",
        "verify_pure": [
            ("stdlib/path.jig", "stdlib/path.lock.json"),
        ],
        "check_only": [
            "stdlib/time.jig",
            "stdlib/os.jig",
        ],
        "tests": [
            ("tests/stdlib/phase4_os_path_time.jig", "19\n", "", ["c11", "qbe"]),
        ],
    },
    5: {
        "name": "Phase 5 (Wave 26): Concurrency Primitives (RwLock/Once/WaitGroup)",
        "verify_pure": [],
        "check_only": [
            "stdlib/sync_ext.jig",
        ],
        "tests": [
            ("tests/stdlib/phase5_sync.jig", "7\n", "", ["c11", "qbe"]),
        ],
    },
    6: {
        "name": "Phase 6 (Wave 27): Cryptography & Compression (RFC Vectors)",
        "verify_pure": [
            ("stdlib/crypto.jig", "stdlib/crypto.lock.json"),
            ("stdlib/compress.jig", "stdlib/compress.lock.json"),
        ],
        "check_only": [],
        "tests": [
            ("tests/stdlib/phase6_crypto_compress.jig", "15\n", "", ["c11", "qbe"]),
        ],
    },
    7: {
        "name": "Phase 7 (Wave 28): Network, HTTP/1.1 & Encodings (Hex/Base64/URI/CSV/TOML/Regex/JSON)",
        "verify_pure": [
            ("stdlib/hex.jig", "stdlib/hex.lock.json"),
            ("stdlib/base64.jig", "stdlib/base64.lock.json"),
            ("stdlib/uri.jig", "stdlib/uri.lock.json"),
            ("stdlib/csv.jig", "stdlib/csv.lock.json"),
            ("stdlib/toml.jig", "stdlib/toml.lock.json"),
            ("stdlib/regex.jig", "stdlib/regex.lock.json"),
            ("stdlib/json_writer.jig", "stdlib/json_writer.lock.json"),
            ("stdlib/http.jig", "stdlib/http.lock.json"),
        ],
        "check_only": [
            "stdlib/net.jig",
        ],
        "tests": [
            ("tests/stdlib/phase7_net_encoding.jig", "19\n", "", ["c11", "qbe"]),
        ],
    },
    8: {
        "name": "Phase 8 (Wave 29): Ecosystem (SemVer, Testing, Log, Target, Debug)",
        "verify_pure": [
            ("stdlib/semver.jig", "stdlib/semver.lock.json"),
            ("stdlib/testing.jig", "stdlib/testing.lock.json"),
            ("stdlib/target.jig", "stdlib/target.lock.json"),
            ("stdlib/debug.jig", "stdlib/debug.lock.json"),
        ],
        "check_only": [
            "stdlib/log.jig",
        ],
        "tests": [
            ("tests/stdlib/phase8_eco.jig", "13\n", "", ["c11", "qbe"]),
        ],
    },
    9: {
        "name": "Phase 9 (Wave 30): Full Async EventLoop Reactor & TLS 1.3 / HTTPS/1.1",
        "verify_pure": [
            ("stdlib/timer_queue.jig", "stdlib/timer_queue.lock.json"),
        ],
        "check_only": [
            "stdlib/event_loop.jig",
            "stdlib/tls.jig",
            "stdlib/https.jig",
        ],
        "tests": [
            ("tests/stdlib/phase9_event_loop.jig", "24\n", "", ["c11", "qbe"]),
        ],
        "tls_e2e_test": ("tests/stdlib/phase9_tls_https.jig", ["c11", "qbe"]),
    },
    11: {
        "name": "Phase 11 (Wave 31): Gap Closure (DEFLATE/Gzip, AEAD/HKDF/PBKDF2/SHA-512, Thompson NFA, HTTP/1.1, RFC 3339, Strict UTF-8/16)",
        "verify_pure": [],
        "check_only": [
            "stdlib/deflate.jig",
            "stdlib/aead.jig",
            "stdlib/regex_nfa.jig",
            "stdlib/http_ext.jig",
            "stdlib/unicode_ext.jig",
        ],
        "tests": [
            ("tests/stdlib/phase11_gap_closure.jig", "PHASE11_GAP_CLOSURE\n6\n", "", ["c11", "qbe"]),
        ],
    },
}


def run_cmd(cmd, cwd=ROOT):
    return subprocess.run(cmd, cwd=cwd, env=ENV, capture_output=True, text=True)


def run_phase(phase_id):
    if phase_id not in PHASES:
        print(f"ERROR: Phase {phase_id} not yet registered in tools/test_stdlib.py", file=sys.stderr)
        return 1
    cfg = PHASES[phase_id]
    print(f"=== {cfg['name']} ===")
    failures = 0

    # Gate 1: Pure module Z3 verification + spec-lock
    for mod, lock in cfg["verify_pure"]:
        cmd = [JIG_BIN, "verify", "--forbid-unsafe", f"--lock-specs={lock}", mod]
        res = run_cmd(cmd)
        if res.returncode != 0:
            print(f"  [FAIL] verify {mod}: {res.stdout.strip()} {res.stderr.strip()}")
            failures += 1
        else:
            print(f"  [PASS] verify --forbid-unsafe --lock-specs {mod}")

    # Gate 2: Check OS / unsafe modules
    for mod in cfg["check_only"]:
        res = run_cmd([JIG_BIN, "check", mod])
        if res.returncode != 0:
            print(f"  [FAIL] check {mod}: {res.stdout.strip()} {res.stderr.strip()}")
            failures += 1
        else:
            print(f"  [PASS] check {mod}")

    # Gate 3: Multi-backend differential build & execution
    with tempfile.TemporaryDirectory(prefix=f"jig_stdlib_p{phase_id}_") as tmp:
        for test_path, exp_out, exp_err, backends in cfg["tests"]:
            base = os.path.splitext(os.path.basename(test_path))[0]
            for backend in backends:
                out_bin = os.path.join(tmp, f"{base}_{backend}")
                bres = run_cmd([JIG_BIN, "build", test_path, f"--backend={backend}", "-o", out_bin])
                if bres.returncode != 0:
                    print(f"  [FAIL] build ({backend}) {test_path}: {bres.stdout.strip()} {bres.stderr.strip()}")
                    failures += 1
                    continue
                rres = run_cmd([out_bin])
                if rres.returncode != 0 or rres.stdout != exp_out or rres.stderr != exp_err:
                    print(
                        f"  [FAIL] run ({backend}) {test_path}: rc={rres.returncode} "
                        f"stdout={rres.stdout!r} (exp {exp_out!r}) stderr={rres.stderr!r} (exp {exp_err!r})"
                    )
                    failures += 1
                else:
                    print(f"  [PASS] {base} [{backend}]")


    # Gate 4: Optional live TLS 1.3 Client + Server loopback e2e harness
    if "tls_e2e_test" in cfg:
        test_path, backends = cfg["tls_e2e_test"]
        base = os.path.splitext(os.path.basename(test_path))[0]
        with tempfile.TemporaryDirectory(prefix="jig_tls_e2e_") as tmp:
            cert = os.path.join(tmp, "cert.pem")
            key = os.path.join(tmp, "key.pem")
            gen = run_cmd([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost"
            ])
            if gen.returncode != 0:
                print(f"  [FAIL] openssl cert gen: {gen.stderr.strip()}")
                failures += 1
            else:
                srv_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                srv_ctx.load_cert_chain(certfile=cert, keyfile=key)
                lsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                lsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                lsock.bind(("127.0.0.1", 0))
                https_port = lsock.getsockname()[1]
                lsock.listen(len(backends) + 2)

                def _serve():
                    for _ in range(len(backends)):
                        try:
                            conn, _ = lsock.accept()
                            with srv_ctx.wrap_socket(conn, server_side=True) as tc:
                                _ = tc.recv(4096)
                                tc.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\nhello-tls13-jig")
                        except Exception:
                            break

                t = threading.Thread(target=_serve, daemon=True)
                t.start()
                for backend in backends:
                    out_bin = os.path.join(tmp, f"{base}_{backend}")
                    bres = run_cmd([JIG_BIN, "build", test_path, f"--backend={backend}", "-o", out_bin])
                    if bres.returncode != 0:
                        print(f"  [FAIL] build ({backend}) {test_path}: {bres.stdout.strip()} {bres.stderr.strip()}")
                        failures += 1
                        continue
                    run_env = dict(ENV, JIG_HTTPS_PORT=str(https_port), JIG_TLS_CERT=cert, JIG_TLS_KEY=key)
                    proc = subprocess.Popen([out_bin], env=run_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    try:
                        port_line = proc.stdout.readline().strip()
                        jig_port = int(port_line)
                        cli_ctx = ssl._create_unverified_context()
                        with socket.create_connection(("127.0.0.1", jig_port), timeout=5) as raw:
                            with cli_ctx.wrap_socket(raw, server_hostname="localhost") as ss:
                                ver = ss.version()
                                ss.sendall(b"GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n")
                                resp = ss.recv(4096)
                        rest, err = proc.communicate(timeout=5)
                        if proc.returncode != 0 or rest.strip() != "20" or b"jig-tls-srv-ok!" not in resp:
                            print(f"  [FAIL] {base} [{backend}]: rc={proc.returncode} rest={rest!r} resp={resp!r} err={err!r}")
                            failures += 1
                        else:
                            print(f"  [PASS] {base} [{backend}] ({ver} client+server)")
                    except Exception as ex:
                        proc.kill()
                        print(f"  [FAIL] {base} [{backend}]: {ex}")
                        failures += 1
                lsock.close()

    if failures == 0:
        print(f"=== Phase {phase_id} ALL GATES PASSED ===")
        return 0
    print(f"=== Phase {phase_id} FAILED ({failures} failures) ===", file=sys.stderr)
    return 1


def main():
    parser = argparse.ArgumentParser(description="Run phased Jig stdlib test gates.")
    parser.add_argument("--phase", default="0", help="Phase number (0..8) or 'all'")
    args = parser.parse_args()
    if args.phase == "all":
        rc = 0
        for p in sorted(PHASES.keys()):
            rc |= run_phase(p)
        sys.exit(rc)
    sys.exit(run_phase(int(args.phase)))


if __name__ == "__main__":
    main()
