# Spec 18 — Zero-Race Linear Concurrency, Non-Blocking `epoll`/`kqueue` I/O, Developer Tooling & Semantic LSP/MCP (M45–M48)

This specification extends [03_tir_and_borrow_escape.md](03_tir_and_borrow_escape.md), [06_agent_daemon_and_lsp.md](06_agent_daemon_and_lsp.md), [11_jig_test_and_package_workspace.md](11_jig_test_and_package_workspace.md), and [15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md) to introduce data-race-free multithreading that preserves single-threaded Z3 verification soundness, high-concurrency event-driven networking, canonical formatting/docs/benchmarking/remote packages, and full semantic IDE/MCP refactoring.

---

## 1. Zero-Race Linear Ownership Concurrency (M45)

### 1.1 `CapBit.thread` & Modular Verification Soundness Theorem
Add `thread = 10` (`"thread"`) to `CapBit` in `src/types.zig`:
- Required by `thread.spawn` and `thread.scope`.
- Propagated transitively by `Sema` (`E_CAP_MISSING`) and rejected under `--forbid-unsafe` (`E_FORBIDDEN_UNSAFE`).

**Why Single-Threaded `VcGenerator` Remains 100% Sound**:
Because Jig forbids global mutable variables (`E_GLOBAL_MUT_VAR`), rejects non-`Sendable` references across threads, and enforces unique ownership (`PassMode.sink` + `linear struct`), **no two threads can ever hold active aliases to the same mutable `Place`, `Vec(T)`, or `Arena(T)` simultaneously**. Each thread function's modular `spec fn` proof therefore requires **zero Concurrent Separation Logic (CSL)** inside `src/smt/vcgen.zig`.

### 1.2 Static `TypePool.isSendable(ty)` Predicate (`src/types.zig`, `src/borrow_check.zig`)
A type `ty` satisfies `isSendable(ty)` if and only if:
- `ty` is a scalar (`bool`, `i8..i128`, `u8..u128`, `isize`, `usize`, `f32`, `f64`, `void`, `never`).
- `ty` is `[N]T`, `?T`, `Err!T`, `struct`, or `enum` whose fields/payloads are all recursively `isSendable` and contain **zero** second-class borrows (`!containsSecondClassRef(ty)`).
- `ty` is a unique-ownership linear resource handle (`Arena(T)` where `T` is `Sendable`, `Vec(T)` / `ByteBuf`, `DynMap(K, V)`, `File`, `TcpListener`, `TcpStream`, `UdpSocket`, `Channel(T)`, `Mutex(T)`, `JoinHandle(R)`).
- Raw pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`), mutable slices `[]T`, immutable borrowed slices `[]const T` (except inside lexically joined `thread.scope`), and stack-local slice view structs are **NOT** `Sendable`.

Violations at `thread.spawn`, `Channel.send`, or `Mutex` initialization emit **`E_THREAD_BORROW_ESCAPE`** (if the type carries a borrowed reference) or **`E_NOT_SENDABLE`** (`S63`).

### 1.3 Atomic Builtins (`unsafe`) & OS Thread Runtime (`stdlib/thread.jig`)
Low-level atomic builtins (permitted only inside `unsafe { ... }` blocks, lowered to C11 `<stdatomic.h>` / GCC `__atomic_*`, LLVM `atomicrmw`/`cmpxchg`, and runtime helpers on QBE):
- `pub enum MemOrder { Monotonic, Acquire, Release, AcqRel, SeqCst }`
- `@atomicLoad(p: *const T, order: MemOrder) -> T`
- `@atomicStore(p: *T, val: T, order: MemOrder) -> void`
- `@atomicCas(p: *T, expected: T, desired: T, ok_order: MemOrder, fail_order: MemOrder) -> ?T`
- `@atomicRmw(p: *T, op: AtomicOp, val: T, order: MemOrder) -> T`

Safe linear thread API (`stdlib/thread.jig`, `caps(thread)`):
```jig
pub linear struct JoinHandle(R: Sendable) { tid: u64, state_id: usize }
pub enum ThreadErr { SpawnFailed, JoinFailed, ResourceBusy }

pub spec fn thread_spawn(in worker: fn(sink T) -> R caps(...), sink arg: T) -> ThreadErr!JoinHandle(R) caps(thread);
pub spec fn thread_join(sink h: JoinHandle(R)) -> R caps(thread);
```
- Omitting `thread_join(h)` on any exit path emits **`E_UNCONSUMED_LINEAR_VALUE`** (`S65`).
- Lexically scoped `thread.scope`: joins all spawned workers unconditionally before returning from the scope, safely allowing read-only `[]const T` sharing of `Sendable` immutable values (never mutable `[]T` overlap).
- Backing runtime in `runtime/jig_os.c`: POSIX `pthread_create`/`pthread_join` (with Windows `CreateThread` fallback guarded by `#ifdef _WIN32`).

### 1.4 Safe Linear Synchronization (`stdlib/sync.jig`)
1. **`Mutex(T: Sendable)` with Hylo Scoped Guard (`S66`)**:
   ```jig
   pub linear struct Mutex(T: Sendable) { lock_id: usize }
   pub project fn mutex_lock(inout m: Mutex(T)) -> inout T caps(thread) { ... }
   ```
   - Call site: `with (inout g = mutex_lock(mtx)) { ... }`
   - Lowering locks the OS mutex before `yield` and unlocks in the post-`yield` epilogue on **every** exit (normal, `break`, `continue`, `return`, `try`).
   - Because `mutex_lock` is a Hylo projection, the mutable guard reference `g` can never be returned, stored in an `Arena`, or escaped out of the `with` block (`E_REF_ESCAPE_RETURN` / `E_MUT_ALIAS`), eliminating lock-escape bugs without lifetime syntax `'a`.
2. **Bounded MPMC Linear `Channel(T: Sendable)` (`S64`, `S67`)**:
   - `pub linear struct Channel(T: Sendable) { ch_id: usize }`
   - `chan_init(in capacity: usize) -> AllocErr!Channel(T) caps(alloc, thread)` (`requires capacity >= 1;`)
   - `chan_send(inout ch: Channel(T), sink msg: T) -> ChanErr!void caps(thread)` (moves `msg` into queue; any subsequent access to `msg` in sender emits **`E_USE_AFTER_SINK`**, `S64`!)
   - `chan_recv(inout ch: Channel(T)) -> ChanErr!T caps(thread)` (transfers unique ownership out to receiver)
   - `chan_try_recv(inout ch: Channel(T)) -> ?T caps(thread)`
   - `chan_close(inout ch: Channel(T)) -> void caps(thread)`
   - `chan_deinit(sink ch: Channel(T)) -> void caps(alloc, thread)`
   - ThreadSanitizer gate (`S67`): 4 producer + 4 consumer threads moving 100,000 `ByteBuf` messages under `-fsanitize=thread` report **0 data races and 0 leaks**.

---

## 2. `epoll`/`kqueue` Non-Blocking Reactor, IPv6/UDP/Unix Sockets & Concurrent `resp_kv` v4.0 (M46)

### 2.1 Runtime Multiplexer & Protocol Families (`runtime/jig_os.c`, `stdlib/net.jig`, `stdlib/aio.jig`)
Extend `runtime/jig_os.c` (guarded cleanly by OS macros, omitted in `freestanding`):
- **Non-blocking Reactor (`stdlib/aio.jig`, `caps(io.net)`)**:
  - `pub linear struct Poller { fd: i32 }`
  - `pub enum PollInterest { Read, Write, ReadWrite }`
  - `pub struct PollEvent { token: u64, readable: bool, writable: bool, hup: bool, err: bool }`
  - Uses Linux `epoll_create1`/`epoll_ctl`/`epoll_wait`, macOS/BSD `kqueue`/`kevent`, and POSIX `poll` fallback on other Unix targets.
  - Exposes `poller_create`, `poller_add`, `poller_mod`, `poller_del`, `poller_wait(inout p, inout events: []PollEvent, in timeout_ms: i32) -> NetErr!usize`, and `poller_close(sink p)`.
- **Extended `stdlib/net.jig`**:
  - Non-blocking socket flag (`tcp_set_nonblocking(inout s, in nb: bool)`).
  - Dual-stack IPv4/IPv6 listeners & connections (`getaddrinfo` / `AF_INET6` with `IPV6_V6ONLY = 0`).
  - `pub linear struct UdpSocket { fd: i32 }` (`udp_bind`, `udp_send_to`, `udp_recv_from`, `udp_close`).
  - `pub linear struct UnixListener` / `UnixStream` (`AF_UNIX`).

### 2.2 Concurrent Flagship: `examples/resp_kv/` v4.0
Upgrade `examples/resp_kv/` from single-client blocking TCP to a production-grade event-driven KV server:
- **Functional Core (`protocol.jig`, `store.jig`, `router.jig`)**:
  - Retain 100% pure/alloc Z3 verification under `jig verify --forbid-unsafe --lock-specs` (`0` refuted, `0` vacuous).
  - Upgrade `store.jig` to back keys/values with resizing `DynMap(ByteBuf, ByteBuf)` (or optional bounded `Arena(KvEntry)` profile) supporting arbitrary key counts beyond 64 slots.
- **Imperative Shell (`server.jig`, `main.jig`)**:
  - Drive all sockets through `linear struct Poller` + `Arena(ClientConn)` tracking per-connection read/write `ByteBuf` state machines (`O_NONBLOCK`, partial reads, pipelined multi-frame responses, clean EOF/error cleanup via `defer`).
  - Acceptance bar in `tools/test_resp_kv.py`: 64 concurrent pipelined TCP clients sending 50,000 total requests complete with `0` framing errors, `0` leaked FDs/PIDs, and `> 50,000 req/s` throughput on loopback.

---

## 3. `jig fmt`, `jig doc` (`llms.txt` + HTML), `jig bench` & Remote Content-Addressed `jig pkg` (M47)

### 3.1 Canonical Lossless Formatter (`src/fmt.zig`, `jig fmt [--check]`)
- Parses token stream + trivia/comments (`///` doc comments, `//` line comments, blank line intent) into a canonical layout printer (4-space indentation, sorted/consistent whitespace around operators, contracts aligned under `spec fn` / `struct`).
- **Idempotence Law**: for every valid `.jig` file `s`, `fmt(fmt(s)) == fmt(s)` byte-for-byte.
- **Semantic Preservation Law**: formatting never alters AST structure or `interface_hash`.
- `--check` exits `0` when already formatted, `1` with unified diff summary otherwise (CI-ready).

### 3.2 Contract-Aware Documentation Generator (`src/docgen.zig`, `jig doc -o <dir>`)
Produces two deterministic offline artifacts:
1. **Static HTML Docs (`<dir>/index.html`, `<dir>/<mod>.html`)**: zero external CDN dependencies; renders module docs, `///` comments, `pub struct`/`enum`/`linear`/`extern`/`packed` layouts, `struct invariant`, `pub spec fn` contracts (`caps`, `requires`, `ensures`, `@example`), and `interface` definitions.
2. **LLM Retrieval Index (`<dir>/llms.txt`)**: compact canonical summary stripping all `impl fn` bodies (mirroring `ModuleInterfaceSummary`), tailored for pasting into coding-agent context windows.

### 3.3 Micro-Benchmark Runner (`jig bench <file.jig> [--json] [--iters=N]`)
- Recognizes `bench "name" caps(...) { ... }` blocks (or `--filter=<pat>`).
- Compiles benchmark binary with `--opt=fast` (`llvm` when enabled, else `c11`/`qbe`), runs configurable warmup iterations, samples monotonic nanoseconds via `jig_os_clock_monotonic_ns`, and emits `min`, `p50`, `p99`, `max`, and `ops_per_sec` in human or JSON format.

### 3.4 Remote Content-Addressed Package Manager (`src/pkg.zig`)
Extend `jig.toml` `[dependencies]` beyond local `{ path = "..." }`:
```toml
[dependencies]
local_util = { path = "../util" }
codec = { git = "https://github.com/org/jig-codec.git", rev = "0123456789abcdef0123456789abcdef01234567" }
hash = { url = "https://example.com/jig-hash-1.2.0.tar.gz", sha256 = "<64-hex>" }
```
- Downloads pinned immutable artifacts into `~/.jig/pkg/cache/<sha256>/` (verifying commit SHA or tarball SHA-256).
- Writes `interface_hash` and `spec_lock_merkle` into `jig.lock`.
- Any local tampering inside `~/.jig/pkg/cache/` affecting a public signature, `struct invariant`, or `spec fn` contract triggers **`E_PKG_LOCK_MISMATCH`** on `jig pkg verify` and `jig build` (`S68`).

---

## 4. Full Semantic LSP & Workspace-Wide MCP Refactoring (M48)

### 4.1 Semantic LSP Upgrades (`src/lsp/server.zig`)
Reuse the persistent incremental `Session` (`src/driver/session.zig`) with zero duplicate parsing pipelines:
- **`textDocument/completion`**:
  - Triggered on `.`, `@`, and identifier prefixes.
  - Offers struct fields, enum variants, `Arena`/`Vec`/`DynMap` methods, imported module public exports (read strictly from `ModuleInterfaceSummary`!), capability names inside `caps(...)`, and builtins (`@cfg`, `@embedFile`, `@byteSwap`, etc.).
  - Performance target: `< 15 ms` p99 on medium workspaces (50+ modules).
- **`textDocument/references`**:
  - Cross-module reference search across all loaded workspace ASTs indexed in `Session`, distinguishing shadowed locals and module-namespaced symbols (`pkg_a::types.Foo` vs `pkg_b::types.Foo`).
- **`textDocument/rename`**:
  - Returns atomic `WorkspaceEdit` updating definition + all references across modules.
  - **Contract-Lock Guard**: if the target symbol belongs to a locked `spec fn`, `pub struct`, or `interface`, returns a warning/error annotation noting that `spec_lock` manifests must be explicitly re-locked (`E_SPEC_LOCK_MISMATCH` guard).

### 4.2 Workspace-Wide MCP Tools (`src/mcp/server.zig`)
Add two workspace-safe refactoring tools alongside existing `jig_check`, `jig_verify`, `jig_patch_impl`, `jig_try_candidates`, etc.:
- `jig_find_references`: returns structured JSON list of `{ file, line, col, kind }` across workspace root (enforcing path jail `-32001`).
- `jig_rename_symbol`: transactional dry-run/apply rename rejecting edits to locked `spec fn` declarations unless `allow_relock = true` is explicitly passed.
