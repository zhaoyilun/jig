# Spec 15 — Exact Native Backends, Debug Info, Cross-Targets, Verified Network Stdlib & Live TCP `resp_kv` v3.0 (M35–M36)

This specification extends [07_monomorphization_and_native_backends.md](07_monomorphization_and_native_backends.md), [09_complete_tir_and_unified_backends.md](09_complete_tir_and_unified_backends.md), and [10_verified_containers_stdlib_and_flagship.md](10_verified_containers_stdlib_and_flagship.md) to deliver production-complete native backends, zero-copy `traversal_budget` wire framing, verified collision-probing `HashMap`, linear POSIX TCP/poll networking, and a real networked RESP2 server in `examples/resp_kv/`.

---

## 1. Complete Native Types, Source Debug Info, Embedded Runtime, Cross-Targets & `LLVM-18` (M35)

### 1.1 Exact `f32` / `f64` and `i128` / `u128` Codegen (`src/backend/c11.zig`, `src/backend/qbe.zig`)
- **Floating-Point (`f32`, `f64`)**:
  - `c11.zig`: emit `float`/`double` casts and IEEE-754 `+`, `-`, `*`, `/`, `<`, `<=`, `>`, `>=`, `==`, `!=`, unary `-` without casting through `int64_t`. Support float literals, casts (`as`), and `println_f64` runtime helper matching `src/codegen.zig`.
  - `qbe.zig`: emit native QBE `s` (`f32`) and `d` (`f64`) SSA classes (`add`, `sub`, `mul`, `div`, `neg`, `cs*`/`ceqs`/`cd*`, `stosi`/`stoui`/`sltof`/`ultof`/`ext`/`truncd`), never coercing floats to `l`.
- **128-Bit Integers (`i128`, `u128`)**:
  - `c11.zig`: map to `__int128` / `unsigned __int128` (size `16`, align `16` matching `mono.zig:192`) with checked `__builtin_{add,sub,mul}_overflow`, div-by-zero, and signed `INT128_MIN / -1` traps.
  - `qbe.zig`: either lower `i128`/`u128` ops via 16-byte struct-pointer helpers (`jig_add_i128`, etc.) in `jig_qbe_rt_c` — ensuring 100% ABI and trap parity with `c11` and `zig` — never silently truncating to 64-bit `l`.

### 1.2 Source Debug Info (`#line` / DWARF `.loc`) & Panic Locations
- Add optional `span: diag.Span` passthrough on `MonoTir` statements/traps.
- `c11.zig`: emit `#line <start_line> "<file>"` directives before statement sequences when `--debug` (or default Debug builds) is set; pass `(__FILE__, __LINE__)` or explicit Jig source location strings into `jig_m_panic_at(msg, file, line)` so runtime traps report exact `.jig` line numbers!
- `qbe.zig`: under `--debug`, emit `.file` / `.loc` directives (passing `-g` to the assembler/`cc` link step) and pass exact `.jig` source location strings to `jig_panic_at`.

### 1.3 `@embedFile` Runtime Bundling & Standard C FFI ABI (`runtime/jig_ffi.h`)
- **Zero `cwd` Coupling**: replace `std.fs.cwd().readFileAlloc(..., "runtime/jig_os.c")` (`c11.zig:1061-1064`, `qbe.zig:864-867`) with `@embedFile("../../runtime/jig_os.c")` (staged into `/tmp/jig_cu_<id>/jig_os.c` or passed to `cc` alongside generated C/asm). Running `jig build` / `jig run` on `stdlib/{fs,clock,env,net}.jig` must work identically from `/tmp` or any arbitrary working directory!
- **Standard C ABI Header (`runtime/jig_ffi.h`)**:
  ```c
  #ifndef JIG_FFI_H
  #define JIG_FFI_H
  #include <stddef.h>
  #include <stdint.h>
  typedef struct { const uint8_t* ptr; size_t len; } JigConstSliceU8;
  typedef struct { uint8_t* ptr; size_t len; } JigSliceU8;
  #endif
  ```
  Pass slices and aggregates to `extern "c"` functions using documented standard C struct/value ABI (and exact width-matched `w`/`l`/`s`/`d` parameter classes for integer literals in `qbe.zig:705-707`), updating `runtime/jig_os.c` accordingly.

### 1.4 Cross-Compilation `--target` Flag
Add `--target=<triple>` to `jig build` / `jig run`:
- `native` (default)
- `x86_64-linux` (QBE `-t amd64_sysv` or `c11`)
- `aarch64-linux` (QBE `-t arm64` or `c11`)
- `riscv64-linux` (QBE `-t rv64` or `c11`)
- `freestanding-c11`: emits pure freestanding C11 with zero `<stdio.h>`/`<stdlib.h>`/`malloc` calls (omitting OS/IO shims and `Arena` dynamic allocation unless an allocator hook is supplied), compiling cleanly with `cc -std=c11 -ffreestanding -nostdlib -c`.
- `wasm32-wasi`: emits C11 targetable via `wasi-sdk`/clang (or Zig's built-in `zig cc -target wasm32-wasi` when present), honoring `size_t`/`ptr` 32-bit width in `mono.zig` layout calculation when `--target=wasm32-wasi`!

### 1.5 Real `LLVM-18` Backend & Optional SanitizerCoverage (`src/backend/llvm.zig`)
Built **only** when `-Denable-llvm=true` (`build.zig` links `llvm-18-dev`; default `zig build` remains 100% LLVM-free with zero fake/mocked output):
- Implement `MonoTirModule -> LLVMModuleRef` via LLVM-C 18:
  - Full type mapping (`i1`, `i8..i128`, `float`, `double`, `{ ptr, i64 }` slices, structs, tagged unions, arrays).
  - Checked arithmetic via `llvm.{s,u}{add,sub,mul}.with.overflow.i*` branching to `jig_m_panic_at`.
  - Div/mod traps (`b == 0` and signed `INT_MIN / -1`), bounds/subslice traps, `Arena(T)` runtime helpers, and `extern "c"` linkage.
  - Mandatory `LLVMVerifyModule(mod, LLVMReturnStatusAction, &err)` + `LLVMRunPasses(mod, "default<O2>", tm, opts)`.
  - Optional `--fuzz-coverage` flag inserting SanitizerCoverage trace-pc-guard callbacks for coverage-guided hybrid fuzzing in `jig test --fuzz` when LLVM is enabled.

---

## 2. Verified Stdlib Expansion: `std/wire`, `std/utf8`, `std/hash_map` & Linear `std/net` (M36)

### 2.1 `stdlib/wire.jig` — Zero-Copy Wire Combinators with `traversal_budget` (`caps(pure)`)
Inspired by Cap'n Proto's traversal-limit defense and *Vest* (USENIX Security 2025):
- `WireErr { Truncated, InvalidLength, BudgetExceeded, Overflow }`
- `WireState { pos: usize, budget: usize }` (`invariant self.budget <= 1048576;`)
- Verified combinators taking `in buf: []const u8, inout st: WireState`:
  - `wire_consume(in buf, inout st, in n: usize) -> WireErr!SliceSpan` (proves `result.start + result.len <= buf.len`, `st.pos == old(st.pos) + n`, `st.budget == old(st.budget) - n`, rejecting amplification attacks before any read!).
  - `wire_read_u8`, `wire_read_u16_be`, `wire_read_u32_be`, `wire_read_i64_decimal_crlf` (supports signed `-9223372036854775807..9223372036854775807` with proved overflow rejection!), `wire_read_line_span`.
  - Round-trip property tests in `test "..."` blocks confirming `decode(encode(x)) == x`.
- Must verify **100%** under `jig verify --forbid-unsafe --lock-specs stdlib/wire.jig`.

### 2.2 `stdlib/utf8.jig` — Verified UTF-8 Validator (`caps(pure)`)
- `utf8_seq_len(in lead: u8) -> u8` (returns `1..4` or `0` for invalid leading bytes `0x80..0xBF`, `0xC0..0xC1`, `0xF5..0xFF`).
- `utf8_is_valid(in bytes: []const u8) -> bool` (validates full RFC 3629 rules: continuation bytes `0x80..0xBF`, rejects overlong encodings and UTF-16 surrogates `U+D800..U+DFFF`, bounds-checked in `QF_AUFLIA` with zero `forall`!).

### 2.3 `stdlib/hash_map.jig` — Verified Open-Addressed FNV-1a Hash Map (`caps(alloc)`)
Powered by Wave 9 columnar aggregate slice SMT (`[64]?Handle(MapEntry)`):
- `MapEntry { key: [32]u8, key_len: usize, val: i64 }` (`invariant self.key_len <= 32;`).
- `HashMap64 { slots: [64]?Handle(MapEntry), tombstones: [64]bool, len: usize }` (`invariant self.len <= 64;`).
- `fnv1a_32(in key: []const u8) -> u64 caps(pure)` (using wrapping `*%` and `^` inside an explicit `assert(...) by(bv);` or scoped BV verification).
- `map_set(inout m, inout arena, in key, in val) -> MapErr!void` (linear probing `(hash + probe) & 63`, true byte-by-byte key equality, updates existing key in-place or allocates new `Arena` slot, reclaims tombstones, returns `MapErr.Full` cleanly if full).
- `map_get(in m, in arena, in key) -> ?i64` (never mistakes a hash-colliding key for a match; stale-handle safe via `ArenaGhostState`).
- `map_del(inout m, inout arena, in key) -> bool` (removes entry from `Arena`, sets `slots[i] = null` and `tombstones[i] = true`, decrements `len`).
- Must verify **100%** under `jig verify --forbid-unsafe --lock-specs stdlib/hash_map.jig`.

### 2.4 `stdlib/net.jig` & POSIX TCP/Poll Shims (`runtime/jig_os.c`, `caps(io.net)`)
Audited C11 POSIX wrappers added to `runtime/jig_os.c` (guarded with `#ifdef __unix__` so freestanding builds omit them cleanly):
- `jig_os_tcp_listen(host_ptr, host_len, port) -> i32` (creates `SO_REUSEADDR` TCP socket, binds, listens, returns `fd` or `< 0`).
- `jig_os_tcp_accept(listener_fd, timeout_ms) -> i32` (polls with `poll()`, accepts client `fd`, or returns `0` on timeout / `< 0` on error).
- `jig_os_tcp_read(fd, out_ptr, out_cap, timeout_ms) -> i64` (`> 0` bytes read, `0` EOF, `< 0` error/timeout).
- `jig_os_tcp_write_all(fd, ptr, len) -> i32` (`0` ok, `< 0` error, handles partial writes & `EINTR`, ignores `SIGPIPE` via `MSG_NOSIGNAL` where supported).
- `jig_os_tcp_close(fd) -> void` (closes valid `fd >= 0`).
- `jig_os_tcp_port(listener_fd) -> i32` (returns bound ephemeral port via `getsockname`, supporting `--listen 127.0.0.1:0` in CI tests!).

Wrapped in **`stdlib/net.jig`** with **two-tier capability + linearity protection**:
```jig
pub linear struct TcpListener { fd: i32 }
pub linear struct TcpStream   { fd: i32 }
```
- Every function declares `caps(io.net)` (strictly rejected by `--forbid-unsafe` with `E_UNSAFE_FORBIDDEN`).
- Forgetting `tcp_close(sink stream)` or `tcp_listener_close(sink listener)` on any normal or `try`-error path triggers compile-time **`E_UNCONSUMED_LINEAR_VALUE`**.

---

## 3. Live Networked Flagship: `examples/resp_kv/` v3.0

Upgrade `examples/resp_kv/` from a 7-frame in-memory demo into a 5-module **Functional Core, Imperative Shell (FCIS)** TCP key-value server:

| Module | Caps | Responsibility | Verification Gate |
| :--- | :--- | :--- | :--- |
| `examples/resp_kv/protocol.jig` | `caps(pure)` | Full RESP2 array/bulk-string decoder & encoder using `std/wire` (`traversal_budget`): `PING`, `ECHO`, `SET`, `GET`, `DEL`, `INCR`, `DECR`, `EXISTS`, signed `i64` decimal parsing, zero-copy `SliceSpan` keys | `jig verify --forbid-unsafe --lock-specs` (`0` refuted) |
| `examples/resp_kv/store.jig` | `caps(alloc)` | Generational `Arena(KvEntry)` + FNV-1a hashed open-addressed `[64]?Handle(KvEntry)` table with inline `[32]u8` keys, byte-exact equality, collision linear probing, tombstone reuse, `INCR`/`DECR` overflow protection, and `sink` `store_arena_deinit` | `jig verify --forbid-unsafe --lock-specs` (`0` refuted) |
| `examples/resp_kv/router.jig` | `caps(alloc)` | Pure command dispatch composing `protocol` + `store` strictly via opaque `ModuleInterfaceSummary` contracts; formats exact RESP2 responses (`+PONG\r\n`, `+OK\r\n`, `:<n>\r\n`, `$<len>\r\n<val>\r\n`, `$-1\r\n`, `-ERR ...\r\n`) | `jig verify --forbid-unsafe --lock-specs` (`0` refuted) |
| `examples/resp_kv/server.jig` | `caps(alloc, io.net)` | Imperative shell managing `linear struct TcpListener` / `TcpStream` with `defer tcp_close(...)`, pipelined buffer framing, clean `--max-requests=N` exit, and zero FD leaks | `jig check` (`0` errors; rejected under `--forbid-unsafe`) |
| `examples/resp_kv/main.jig` | `caps(alloc, io.stdout, io.net)` | Dual-mode CLI entrypoint: `--stdio-demo` (deterministic transcript for `zig`/`c11`/`qbe` parity) AND `--listen <ip>:<port> [--max-requests=N]` (real TCP server) | Builds & runs on `c11` & `qbe` (`--stdio-demo` matches across `zig`/`c11`/`qbe`) |

### `tools/test_resp_kv.py` Acceptance Suite (v3.0)
Must pass all 7 automated checks:
1. Z3 verification (`--forbid-unsafe --lock-specs`) on `protocol.jig`, `store.jig`, and `router.jig` (`0` refuted, `0` vacuous).
2. `stdlib/net.jig` / `server.jig` pass `jig check` and fail cleanly under `jig check --forbid-unsafe`.
3. `interface_hash` invariance: editing an `impl fn` inside `store.jig` leaves `store.jig`'s `interface_hash` bit-for-bit identical.
4. Tampered `spec fn` in `protocol.jig` or `store.jig` triggers `E_SPEC_LOCK_MISMATCH`.
5. `jig test --fuzz=500 examples/resp_kv/protocol.jig` and `store.jig` pass with `0` skipped functions and `0` failures.
6. `--stdio-demo` stdout matches golden transcript bit-for-bit across `--backend=zig`, `c11`, and `qbe` (plus `llvm` when `-Denable-llvm=true`).
7. **Live TCP OS Socket Test**: spawns compiled `resp_kv --listen 127.0.0.1:0 --max-requests=N`, reads bound ephemeral port, connects via real Python `socket.create_connection`, exercises `PING`, `ECHO`, `SET`/`GET` (including **deliberate colliding keys** verified to produce identical FNV-1a bucket mod 64!), `DEL` + slot reuse, negative `INCR`/`DECR`, pipelined multi-command packet, malformed RESP2 input (asserting `-ERR` without crashing server), and verifies clean process exit (`rc == 0`) with `0` stray PIDs.
