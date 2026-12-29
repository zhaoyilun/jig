# Jig Examples

Idiomatic, CI-verified examples for the Jig programming language, organized into three tiers:

## 1. Standard Library Cookbook (`examples/cookbook/`)

Self-contained single-file recipes demonstrating core `std/*` modules (modeled after *Go by Example* and `odin-lang/examples`):

| File | Modules | Topic |
| :--- | :--- | :--- |
| `01_cli_args.jig` | `std/cli`, `std/mem` | CLI argument & flag parsing, stdout/stderr |
| `02_fs_and_paths.jig` | `std/fs`, `std/path` | Path joining/spans + linear `File` open/write/seek/read/stat/unlink |
| `03_json_roundtrip.jig` | `std/json_writer`, `std/json` | Stack-buffer JSON serialization + zero-copy lexing |
| `04_crypto_hmac_hex.jig` | `std/sha256`, `std/crypto`, `std/base64`, `std/hex` | SHA-256, HMAC-SHA256, constant-time compare, Base64 & Hex |
| `05_threads_and_atomics.jig` | `std/thread`, `std/atomic`, `std/sync` | OS threads (`@fnAddr`), `AtomicI64` SeqCst, linear `MutexI64` |
| `06_event_loop_timers.jig` | `std/event_loop`, `std/timer_queue` | Linear `EventLoop`, `eventfd` wakeup, one-shot/repeating/cancel timers |
| `07_https_client.jig` | `std/https`, `std/tls`, `std/env` | Real TLS 1.2/1.3 HTTPS/1.1 GET client |
| `08_tls_server.jig` | `std/tls`, `std/net` | Minimal TLS 1.3 HTTPS/1.1 server with linear `TlsServerCtx` & `TlsStream` |

## 2. Async & TLS Network Benchmarks (`examples/net_async/`)

Real-world concurrent network services (modeled after `tokio/examples` and `golang/example/outyet`):

- **`async_chat/main.jig`** — Single-threaded non-blocking broadcast chat server over `epoll` `EventLoop` + `TimerQueue64` heartbeat.
- **`tls_proxy/main.jig`** — TLS 1.3 terminating reverse proxy forwarding traffic to an upstream TCP backend with linear handle safety.
- **`https_monitor/main.jig`** — Periodic HTTPS health-check prober (`TimerQueue64` + `std/https`) paired with a local non-blocking JSON `/status` HTTP server in one `EventLoop`.

## 3. Flagship Verified Showcase (`examples/verified_gateway/`)

Demonstrates Jig's core differentiator—**Z3-verified pure policy core + linear TLS 1.3 / EventLoop shell**:

- **`policy.jig` + `policy.lock.json`** — 100% pure, `--forbid-unsafe --lock-specs` Z3-verified `TokenBucket` rate limiter, 3-state `CircuitBreaker` state machine (`Closed`/`Open`/`HalfOpen`), and bounded route dispatcher (`10/10` specs locked).
- **`main.jig`** — Linear `TlsServerCtx` + `EventLoop` + `TimerQueue64` HTTPS/1.1 reverse proxy serving `/health`, `/api/echo` (enforcing Z3-proven rate limit `429` & circuit breaker `503`), and `/metrics`.

## Running the CI Verification Suite

```bash
python3 tools/test_examples.py
```

Verifies Z3 `--forbid-unsafe --lock-specs` locks, compiles all examples on both `c11` and `qbe` backends, and runs live loopback TCP/TLSv1.3 end-to-end tests.
