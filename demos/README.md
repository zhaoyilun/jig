# Jig Flagship Demos (`demos/`)

Four production-style native applications showcasing Jig's unique combination of **Z3-verified pure cores (`--forbid-unsafe --lock-specs`)**, **linear resource safety**, **epoll `EventLoop` + TLS 1.3**, and **zero-dependency C11/QBE native binaries**.

| Demo | Verified Core (`core.jig` + `.lock.json`) | Runtime & Stdlib Stack | What It Proves / Demonstrates |
| :--- | :--- | :--- | :--- |
| **`demos/jig_redis`** | `KvMeta32` slot/TTL manager + `resp_classify_cmd` | `event_loop`, `timer_queue`, `net`, `time`, `fmt` | Single-threaded non-blocking RESP & inline Mini-Redis (`PING`, `SET [EX/PX]`, `GET`, `DEL`, `INCR`, `INFO`, `SHUTDOWN`) with active TTL eviction |
| **`demos/jig_cron`** | `RetryPolicy` bounded exponential backoff + `CronJobState` | `toml`, `event_loop`, `tls`, `crypto` (HMAC-SHA256), `json_writer`, `fs` | TOML-configured cron scheduler delivering HMAC-SHA256 signed JSON webhooks over TLS 1.3 with Z3-proven retry backoff and JSON audit logs |
| **`demos/jig_serve`** | `is_safe_rel_path` path-traversal guard + `mime_type_id` + `range_clamp` | `tls`, `event_loop`, `fs`, `path`, `sha256`, `http` | Secure HTTPS/1.1 static file server with SHA-256 `ETag` and static proof against `../../etc/passwd` traversal attacks (`403 Forbidden`) |
| **`demos/jig_waldb`** | `WalHeader` 10-byte binary frame encoder/decoder | `fs`, `crypto` (IEEE CRC32), `cli`, `env`, `mem` | Append-only WAL KV database with CRC32 integrity verification and crash recovery across truncated/corrupt tail frames |

## Running the Full End-to-End Verification Suite

```bash
python3 tools/test_demos.py
```

Verifies all 4 Z3 spec-locks (`--forbid-unsafe --lock-specs`), compiles all 4 demos on both `c11` and `qbe` backends, and runs live protocol, TLSv1.3, HMAC signature, path-traversal attack, and WAL crash-recovery end-to-end tests.
