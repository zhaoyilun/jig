# Spec 18 — Share-Nothing FCIS Non-Blocking I/O (`Poller`) & AI-First Minimal Tooling (M45–M46)

This specification extends [03_tir_and_borrow_escape.md](03_tir_and_borrow_escape.md), [06_agent_daemon_and_lsp.md](06_agent_daemon_and_lsp.md), [11_jig_test_and_package_workspace.md](11_jig_test_and_package_workspace.md), and [15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md) — **intentionally streamlined** to preserve Jig's sequential determinism, single-threaded Z3 verification soundness, offline supply-chain integrity, and LLM-first simplicity.

---

## 1. Share-Nothing FCIS Concurrency & Single-Threaded Non-Blocking `Poller` Reactor (M45)

### 1.1 Deliberate Non-Goal: No Shared-Memory Threads, `Mutex`, or `@atomic*` in Core
Shared-memory multithreading, locks, and weak atomic memory orderings are the single largest source of non-deterministic bugs in AI-generated systems code and destroy local single-threaded SMT decidability. Jig therefore adopts the **Functional Core, Imperative Shell (FCIS) + Share-Nothing** concurrency model (analogous to Redis, nginx, and Erlang/OTP isolation):
- **In-Process I/O Concurrency**: Single-threaded non-blocking event-driven `Poller` reactor (`epoll` / `kqueue` / `poll`) — zero data races, zero deadlocks, zero locks, 100% deterministic replay!
- **Multi-Core CPU Parallelism**: Explicit isolated OS worker subprocesses communicating over `stdlib/process.jig` pipes (M39) or Unix domain sockets (`AF_UNIX`) — zero shared mutable address space, keeping `src/smt/vcgen.zig` 100% sound with zero Concurrent Separation Logic.

### 1.2 Runtime Multiplexer & Protocol Families (`runtime/jig_os.c`, `stdlib/aio.jig`, `stdlib/net.jig`)
Extend `runtime/jig_os.c` (guarded cleanly by `#ifdef __unix__`, omitted in `freestanding-c11`):
- **Non-Blocking Reactor (`stdlib/aio.jig`, `caps(io.net)`)**:
  ```jig
  pub linear struct Poller { fd: i32 }
  pub enum PollInterest { Read, Write, ReadWrite }
  pub struct PollEvent {
      token: u64,
      readable: bool,
      writable: bool,
      hup: bool,
      err: bool,
  }
  ```
  - Backend selection: Linux `epoll_create1`/`epoll_ctl`/`epoll_wait`, macOS/BSD `kqueue`/`kevent`, and POSIX `poll` fallback on other Unix targets.
  - Functions: `poller_create() -> NetErr!Poller`, `poller_add(inout p, in fd: i32, in token: u64, in interest: PollInterest) -> NetErr!void`, `poller_mod(...)`, `poller_del(inout p, in fd: i32) -> NetErr!void`, `poller_wait(inout p, inout events: []PollEvent, in timeout_ms: i32) -> NetErr!usize`, `poller_close(sink p) -> void`.
  - Forgetting `poller_close(sink p)` on any normal or `try` error exit triggers compile-time **`E_UNCONSUMED_LINEAR_VALUE`** (`S64`).
- **Extended `stdlib/net.jig` (`caps(io.net)`)**:
  - `tcp_set_nonblocking(inout s: TcpStream, in nb: bool) -> NetErr!void` and `tcp_listener_set_nonblocking`.
  - Dual-stack IPv4/IPv6 listeners & connections (`AF_INET6` with `IPV6_V6ONLY = 0`).
  - `pub linear struct UdpSocket { fd: i32 }` (`udp_bind`, `udp_send_to`, `udp_recv_from`, `udp_close`).
  - `pub linear struct UnixListener` / `UnixStream` (`AF_UNIX`, enabling zero-overhead local IPC between isolated Jig worker processes).

### 1.3 Event-Driven Concurrent Flagship: `examples/resp_kv/` v4.0 (`S65`)
Upgrade `examples/resp_kv/` from single-client blocking TCP to a single-threaded lock-free event-driven KV server:
- **Functional Core (`protocol.jig`, `store.jig`, `router.jig`)**:
  - Remains **100% `--forbid-unsafe --lock-specs`** Z3-verified (`0` refuted, `0` vacuous).
  - Upgrade `store.jig` to back keys/values with resizing `DynMap(ByteBuf, ByteBuf)` (supporting arbitrary key counts beyond 64 slots) while keeping deterministic collision isolation.
- **Imperative Shell (`server.jig`, `main.jig`)**:
  - Drives all sockets through `linear struct Poller` + `Arena(ClientConn)` tracking per-connection read/write `ByteBuf` state machines (`O_NONBLOCK`, partial reads, pipelined multi-frame responses, clean EOF/error cleanup via `defer`).
  - Acceptance test (`S65` inside `tools/test_resp_kv.py`): **64 concurrent pipelined TCP clients sending 50,000 total requests** complete with `0` framing errors, `0` leaked FDs/PIDs, zero locks, and `> 50,000 req/s` throughput on loopback.

---

## 2. AI-First Minimal Tooling: `jig fmt`, `jig doc --llms-txt`, Offline Vendoring & Semantic LSP/MCP (M46)

### 2.1 Deliberate Non-Goals: No Network Package Fetcher & No HTML Site Generator
To preserve minimal TCB, offline reproducibility, and supply-chain security:
- **No network Git/HTTPS downloading inside `jig pkg`**: Dependencies live locally or vendored in-repo (`vendor/`), verified offline against Merkle `jig.lock` (`interface_hash` + `spec_lock_merkle`).
- **No bloated static HTML docs site**: Documentation output targets **AI context windows** directly (`llms.txt` / stripped contract digests), saving massive token overhead compared to shipping full `impl fn` bodies.

### 2.2 Canonical Idempotent Formatter (`src/fmt.zig`, `jig fmt [--check]`)
- Parses token stream + trivia/comments (`///` doc comments, `//` line comments, blank-line grouping) into a canonical layout printer (4-space indentation, deterministic operator spacing, aligned contract clauses under `spec fn` / `struct`).
- **Idempotence Law**: For every valid `.jig` file `s`, `fmt(fmt(s)) == fmt(s)` byte-for-byte.
- **Semantic Invariance**: Formatting never alters AST structure or `interface_hash`.
- `--check` exits `0` if already formatted, `1` with diff summary otherwise.

### 2.3 Token-Minimal Contract Index (`src/docgen.zig`, `jig doc [--llms-txt] [-o <file>]`)
- Walks workspace modules (stripping **all** `impl fn` bodies, mirroring `ModuleInterfaceSummary`).
- Emits deterministic Markdown/plain-text `llms.txt` listing module paths, `interface_hash`, `///` doc comments, `pub struct`/`enum`/`linear`/`extern`/`packed` layouts, `struct invariant`, `interface` contracts, `pub spec fn` (`caps`, `requires`, `ensures`, `@example`), and `pub extern "c"` declarations.
- Enables coding agents to read an entire multi-module codebase contract surface in a fraction of the tokens required by raw source files.

### 2.4 Reproducible Offline Vendoring & Frozen Lockfiles (`src/pkg.zig`, `S66`)
- Extend `jig pkg` with:
  - `jig pkg verify --frozen-lockfile`: fails immediately (`E_PKG_LOCK_MISMATCH`) if `jig.lock` is missing, stale, or if any dependency's `interface_hash` or `spec_lock_merkle` differs by a single byte (`S66`).
  - `jig pkg vendor [out_dir]`: copies all transitive local path dependencies deterministically into `<out_dir>` (`vendor/` by default) and rewrites a self-contained reproducible `jig.lock` so builds stay 100% offline and hermetic.

### 2.5 Full Semantic LSP & Workspace-Wide MCP Refactoring (`src/lsp/server.zig`, `src/mcp/server.zig`)
Reuse the persistent incremental `Session` (`src/driver/session.zig`) with zero duplicate parsing pipelines:
- **`textDocument/completion`**: Triggered on `.`, `@`, and identifier prefixes — offers struct fields, enum variants, `Arena`/`Vec`/`DynMap` methods, imported module public exports (read strictly from `ModuleInterfaceSummary`), capability names inside `caps(...)`, and builtins. Target: **`< 15 ms` p99** on a 50-module workspace.
- **`textDocument/references`**: Cross-module reference search across all loaded workspace ASTs distinguishing shadowed locals and namespaced modules (`pkg_a::types` vs `pkg_b::types`).
- **`textDocument/rename`**: Atomic `WorkspaceEdit` updating definition + all references with a **Contract-Lock Guard** warning/blocking edits to locked `spec fn`, `pub struct`, or `interface` declarations (`E_SPEC_LOCK_MISMATCH` protection).
- **MCP Tools (`src/mcp/server.zig`)**: Add `jig_find_references` and `jig_rename_symbol` (enforcing path jail `-32001` and requiring explicit `allow_relock = true` for locked public specs).
