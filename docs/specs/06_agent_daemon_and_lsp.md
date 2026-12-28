# Spec 06 — Incremental `Session`, Transactional Agent Daemon v1.0 & `jig lsp`

This specification upgrades **`src/agent/server.zig`** into an industrial-strength daemon backed by a shared incremental session (**`src/driver/session.zig`**), aligns every RPC method with **`docs/agent_protocol.json`**, and defines the **`jig lsp`** Language Server (**`src/lsp/server.zig`**).

**Target Milestones**: M16 (`Session` + transactional daemon v1.0) and M17 (`jig lsp`).

---

## 1. Shared Incremental Compiler Session (`src/driver/session.zig`)

### 1.1 Two-Tier Allocator Architecture (Fixing Unbounded RSS Growth)
The M4 `src/agent/server.zig` shares a single `ArenaAllocator` across all RPC calls — every parse, Z3 query string, and JSON buffer leaks until the daemon restarts.

**v1.0 Architecture**:
```zig
pub const Session = struct {
    /// Long-lived cache allocator: ONLY owns source buffers, ModuleInterfaceSummary,
    /// and SHA-256 spec hash maps. Freed explicitly on eviction/replacement.
    cache_alloc: std.mem.Allocator,

    /// Ephemeral per-request arena: owns ASTs, TypePool, TIR, SMT queries, JSON buffers.
    /// Reset with `.reset(.retain_capacity)` in a `defer` at the end of every RPC/LSP turn.
    req_arena: std.heap.ArenaAllocator,

    files: std.StringHashMap(CachedModule),
    forbid_unsafe: bool = false,
    default_timeout_ms: u32 = 500,

    pub const CachedModule = struct {
        path: []const u8, // canonical absolute path (cache_alloc)
        version: u64,
        source: []const u8, // cache_alloc
        content_hash: [32]u8,
        summary: iface_sum.ModuleInterfaceSummary, // cache_alloc
        spec_hashes: std.StringHashMap([]const u8), // cache_alloc
        fn_verify_cache: std.StringHashMap(CachedVerifyResult), // keyed by impl body SHA-256
    };
};
```
**Memory Invariant**: After a 5,000-iteration `patch_impl -> check -> verify` stress run, RSS growth must stay `< 5 MB` (`tools/stress_daemon.py`).

### 1.2 DAG Incremental Invalidation (`interface_hash` Keyed)
When file `M` is updated (via `didChange`, `patch_impl`, or disk mtime change):
1. Re-lex & re-parse `M` into `req_arena`.
2. Recompute `new_summary = iface_sum.buildSummary(M)`.
3. **Fast Path (90% of AI repair iterations)**: If `new_summary.interface_hash == old_summary.interface_hash`:
   - Zero downstream importers are invalidated!
   - Re-run `Sema` + `TIR` + `Borrow` + `VCGen` **only** for `M`.
   - For functions within `M`, skip Z3 re-verification on any `impl fn` whose `(body_hash, spec_hash, callee_spec_hashes)` tuple matches `fn_verify_cache`!
   - Target latency: **`< 25 ms`** end-to-end (`patch_impl -> check -> verify`).
4. **Interface-Changed Path**: If `interface_hash` changed, evict `fn_verify_cache` for every direct and transitive importer of `M` (computed from the reverse DAG adjacency map).

---

## 2. Transactional AST-Span `jig/patch_impl` & `jig/patch_batch`

### 2.1 Why M4 String Search Fails
M4 `server.zig` lines 139–158 search for literal `"impl fn <name>("` and count raw `{`/`}` bytes. That breaks on:
- Generic functions: `impl fn foo(T: HasVal)(in x: T)`
- Methods with spacing/comments: `pub impl fn Foo.bar(...)`
- String literals or comments containing `{` or `}`
- Multi-function edits requiring all-or-nothing atomicity

### 2.2 AST-Span Replacement Algorithm
Using `FnDecl.decl_span` (`byte_start..byte_end`, added in Spec 01 Section 2.5):
1. Parse current `old_src` inside `req_arena`. Reject patch immediately if existing file has syntax errors unless explicitly forced.
2. Snapshot `before_hashes` for **every** `spec_fn`, `interface`, and locked `struct` in the module.
3. Locate target `TopDecl.impl_fn` matching `decl_id` (supporting `foo`, `Type.method`, and generic `foo`).
4. Construct `candidate_src` by splicing `old_src[0..decl_span.byte_start] ++ new_impl_source ++ old_src[decl_span.byte_end..]`.
5. Re-parse `candidate_src`:
   - Reject (`applied: false`, `E_SYNTAX`) if parse fails.
   - Verify the spliced region defines **strictly** the expected `impl fn <decl_id>` (forbidding an agent from sneaking a second `spec fn` or `unsafe var` inside `new_impl_source`!).
6. Recompute `after_hashes`:
   - Require `after_hashes` to equal `before_hashes` bit-for-bit AND verify `expected_spec_hash` (when supplied by caller).
   - If any hash differs -> reject with `applied: false`, `spec_hash_verified: false`, `E_SPEC_LOCK_MISMATCH`.
7. If `reverify == true` (optional strict mode), run `check` (+ optional `verify`) before committing to disk.
8. **Atomic Commit**: Write `candidate_src` to `<file>.jig.tmp.<pid>.<seq>`, `fsync`, and `std.posix.rename(tmp, file)`. Update `Session.files` cache.

### 2.3 Multi-Function `jig/patch_batch` (All-or-Nothing Rollback)
Accepts `patches: [{ decl_id, new_body_source, expected_spec_hash }]` across one or more files:
1. Validate and construct `candidate_src` for every target file in memory (sorted descending by `decl_span.byte_start` within the same file so earlier splices never invalidate later byte offsets!).
2. Verify all spec hashes across the entire batch before touching disk.
3. Run cross-module `check` over the in-memory overlay; if **any** error occurs in any file, discard all candidates (zero partial disk writes!).
4. Commit all staged files atomically via `rename`.

---

## 3. Protocol Alignment (`docs/agent_protocol.json` v1.0)

Reconcile the M4 drift between `docs/agent_protocol.json` and `src/agent/server.zig` by accepting both canonical v1.0 keys and legacy aliases during migration, while **always** returning canonical v1.0 envelopes:

| RPC Method | Request Params (v1.0 Canonical) | Response Result |
| :--- | :--- | :--- |
| `jig/check` | `{ files: string[], forbid_unsafe?: bool, lock_specs?: string }` | `CliResultEnvelope` |
| `jig/verify` | `{ files: string[], decl_ids?: string[], timeout_ms?: int }` | `CliResultEnvelope` |
| `jig/get_spec` | `{ file: string, decl_id: string }` | `{ decl_id, spec_hash, signature, caps, requires, ensures }` |
| `jig/get_context_slice` | `{ file: string, decl_id: string }` | `ContextSlice` (see below) |
| `jig/patch_impl` | `{ file: string, decl_id: string, new_impl_source: string, expected_spec_hash?: string, reverify?: bool }` | `{ applied, spec_hash_verified, spec_hash, diagnostics, elapsed_ms }` |
| `jig/patch_batch` | `{ patches: PatchItem[], reverify?: bool }` | `{ applied, spec_hash_verified, files_modified, diagnostics, elapsed_ms }` |
| `jig/lock_specs` | `{ file: string, output_path: string }` | `{ ok, lockfile_path, locked_specs }` |
| `jig/build` | `{ entry_file: string, output_path: string, backend?: "zig"\|"c11"\|"qbe"\|"llvm", forbid_unsafe?: bool, lock_specs?: string }` | `CliResultEnvelope` |
| `shutdown` | `{}` | `{ ok: true }` |

### 3.1 `jig/get_context_slice` Payload Builder
Replace the hardcoded `"dependencies":[]` in `src/diag.zig` line 188!
Given `(file, decl_id)`:
1. Extract target `impl fn` source slice (via `decl_span`) and its paired `spec fn` source/hash.
2. Walk the function's `TirFn` calls and referenced types to collect **only** directly used dependencies:
   - Called local `spec fn` signatures/contracts (never callee `impl fn` bodies!).
   - Called imported `ModuleInterfaceSummary.specs` entries.
   - Referenced `struct` / `enum` / `interface` headers.
3. Return minimal JSON `ContextSlice`:
   ```json
   {
     "target_decl_id": "drain_frames",
     "spec_hash": "a3f9...",
     "dependencies": [
       {
         "decl_id": "math.min_i64",
         "kind": "imported_spec",
         "caps": ["pure"],
         "signature": "spec fn min_i64(in a: i64, in b: i64) -> i64 caps(pure);"
       }
     ],
     "source_excerpt": "impl fn drain_frames(...) { ... }"
   }
   ```
This slashes LLM repair prompt tokens by 5–20x while preserving 100% of contract context!

---

## 4. `jig lsp` Language Server (`src/lsp/server.zig` — M17)

### 4.1 Wire Framing
Unlike `jig serve --agent` (newline-delimited JSON), standard LSP uses HTTP-header framing over stdio:
```text
Content-Length: 123\r\n
\r\n
{"jsonrpc":"2.0","id":1,"method":"initialize",...}
```
Parse `Content-Length` strictly (case-insensitive header, ignore extra headers, enforce max 16 MB frame limit). Never emit debug prints to `stdout` (route logs strictly to `stderr`).

### 4.2 Supported LSP Lifecycle & Features
1. **`initialize` / `initialized` / `shutdown` / `exit`**: Advertise `textDocumentSync: Full (1)`, `hoverProvider: true`, `definitionProvider: true`, `codeActionProvider: true`.
2. **`textDocument/didOpen`, `didChange`, `didSave`**:
   - Update in-memory overlay in `Session.files` (converted from `file://` URI to canonical path).
   - Run fast `check` (lex/parse/sema/tir/borrow) immediately (`< 5 ms`) and emit `textDocument/publishDiagnostics`.
   - On `didSave` (or 250ms debounced after `didChange`), dispatch `vcgen` + Z3 verification and refresh `publishDiagnostics` including formatted counterexamples (`"Counterexample: x = 101 (violates 0 <= x && x <= 100)"`).
3. **`textDocument/hover`**:
   - Look up AST/TIR node at `(line, col)`.
   - Show: resolved `TypeId` (`formatCanonical`), parameter mode (`in`/`inout`/`sink`), `CapSet`, `spec_hash` (first 12 hex chars), doc comment (`///`), and verification badge (`Z3 proved` / `refuted` / `unchecked`).
4. **`textDocument/definition`**:
   - On `spec fn foo` -> jump to `impl fn foo` (and vice versa!).
   - On `alias.func` -> resolve `@import` path and jump to `spec fn func` in target module.
   - On struct/enum/field/local -> jump to declaration `span`.
5. **`textDocument/codeAction`**:
   - Quick fix when `spec fn` lacks `impl fn`: `"Generate impl fn skeleton for '<name>'"` (exact matching signature, modes, return type, and `caps(...)`).
   - Quick fix on `E_SPEC_IMPL_MISMATCH`: `"Align impl fn header with locked spec fn"`.
   - Source action: `"Lock module specs (write .lock.json)"`.

### 4.3 Security & Concurrency Rules
- Reject path traversal (`..` escaping workspace root) on daemon/LSP writes unless explicitly configured.
- All Z3 invocations run with strict `--timeout-ms` (`500 ms` interactive default for LSP) and reap child processes immediately on shutdown or cancellation (`$/cancelRequest`).
