# Spec 11 — Native `jig test`, Contract Fuzzing, Counterexample Replay & `jig.toml` Workspaces (M27–M28)

This specification defines Jig's native testing workflow, contract-guided property fuzzer, Z3 counterexample replay harness, and multi-package workspace manager (`jig.toml` + `jig.lock`).

---

## 1. Native `test` Declarations & `jig test` Runner (M27)

### 1.1 Syntax & Grammar
Extend top-level declarations (`src/ast.zig`, `src/lexer.zig`, `src/parser.zig`):
```ebnf
TestDecl ::= "test" STRING_LIT "caps" "(" CapList ")" Block
```
Example:
```jig
test "byte_cursor reads u16 big-endian" caps(pure) {
    let data: [2]u8 = [0x01, 0x02];
    var pos: usize = 0;
    let v = cursor_read_u16_be(data[0..2], pos) catch {
        assert false;
        return;
    };
    assert v == 258;
    assert pos == 2;
}
```

### 1.2 Semantic & Interface-Hash Rules
- `sema.zig` type-checks and capability-checks each `test` body identically to an `impl fn` returning `void` with declared `caps(...)`.
- `tir_lower.zig` and `borrow_check.zig` check escape, aliasing, and linear `sink` rules inside every `test` body.
- **`interface_hash` invariance**: `src/interface_summary.zig` and `src/spec_lock.zig` **MUST** ignore `test_decl` nodes completely. Adding, deleting, or editing any `test` block leaves `interface_hash` bit-for-bit identical.
- Normal `jig build` omits `test_decl` bodies from release binaries.

### 1.3 CLI & Daemon Interfaces
- CLI: `jig test <file_or_dir> [--backend=auto|zig|c11|qbe|llvm] [--json] [--filter=<substr>]`
  - Generates a temporary harness calling every selected `test` block, compiles via the selected backend, executes each test in isolation (capturing panic exit codes `!= 0` as test failures rather than crashing the runner), and prints summary JSON or human output.
  - JSON output schema:
    ```json
    {
      "schema_version": "1.0",
      "command": "test",
      "passed": 12,
      "failed": 0,
      "cases": [{"name": "...", "status": "pass", "duration_ms": 1.4}]
    }
    ```
- Daemon (`src/agent/server.zig`): expose `jig/test` JSON-RPC method returning the exact same payload using the reusable scratch `ArenaAllocator`.
- LSP (`src/lsp/server.zig`): expose `executeCommand` `"jig.runTests"` returning pass/fail diagnostics anchored to each failing `test_decl` span.

---

## 2. Contract-Guided Property Fuzzing & Counterexample Replay (`src/test_runner.zig`)

### 2.1 Deterministic Property Fuzzer (`jig test --fuzz=N [--seed=S]`)
Targets every `pub impl fn` paired with a `spec fn` whose parameters are fuzzable value types (`bool`, `i8..i64`, `u8..u64`, `isize`, `usize`, small structs/enums of fuzzable fields):
1. Use a deterministic **SplitMix64** PRNG seeded by `--seed` (default `0x9E3779B97F4A7C15`).
2. Always prepend the **boundary corpus** before random draws: `0`, `1`, `-1`, `minInt(T)`, `maxInt(T)`, `minInt(T)+1`, `maxInt(T)-1`.
3. For each drawn input tuple:
   - Evaluate the callee's `requires` predicate at runtime; skip tuples failing `requires`.
   - Call the compiled `impl fn` (catching arithmetic/bounds traps as failures!).
   - Evaluate `ensures` (with `old(x)` captured pre-call and `result` bound to the return value); emit failure with the exact minimal reproducing input tuple if violated.
4. Works seamlessly even for functions where Z3 returns `unknown`/`E_SMT_TIMEOUT` (e.g., complex nonlinear math), giving agents fast concrete counterexamples.

### 2.2 Z3 Counterexample Replay (`jig test --replay-ce <diag.json>`)
1. Parse `diagnostics[*].counterexample` JSON emitted by `jig verify --json`.
2. Generate a single-shot concrete `.jig` harness binding each parameter to the Z3 model value and asserting the violated obligation/postcondition (or trapping on div-by-zero/overflow/bounds).
3. Compile and execute the harness via `--backend=c11` (or selected backend) and verify the bug reproduces natively (reporting `REPRODUCED` vs `SPURIOUS_MODEL` — a direct soundness self-check between Z3 semantics and native backend semantics!).

---

## 3. Package Manifest (`jig.toml`) & Cryptographic `jig.lock` (M28)

### 3.1 Minimal Zero-Dependency TOML Subset (`src/pkg.zig`)
Support the following frozen schema without external libraries:
```toml
[package]
name = "resp_kv"
version = "0.1.0"
entry = "src/main.jig"

[dependencies]
codec = { path = "../codec" }

[policy]
forbid_unsafe = true
require_spec_lock = true
```
- Reject unknown keys or malformed values with `E_PKG_MANIFEST_INVALID`.
- Reject path traversal escaping the workspace or declared dependency root with `E_PKG_MANIFEST_INVALID`.

### 3.2 Canonical Import Resolution (`src/loader.zig`, `src/driver/session.zig`)
Extend `@import(...)` resolution order:
1. `@import("std/<mod>")` -> resolves directly to the compiler's bundled `stdlib/<mod>.jig` (located relative to `exeDir` or `JIG_STDLIB_DIR`).
2. `@import("<dep>/<mod>")` -> resolves to `<manifest.dependencies[dep].path>/<mod>.jig` (or `<path>/src/<mod>.jig`).
3. Relative paths (`./foo.jig`, `../bar.jig`) continue to work unchanged.
4. Preserve DFS cycle detection (`E_CIRCULAR_IMPORT`) across package boundaries.

### 3.3 Cryptographic `jig.lock` & Merkle Integrity
Running `jig pkg lock` (or `jig lock-specs --workspace`) writes a deterministic sorted JSON lockfile `jig.lock`:
```json
{
  "schema_version": "1.0",
  "root_package": "resp_kv",
  "packages": [
    {
      "name": "codec",
      "version": "0.1.0",
      "interface_hash": "<sha256>",
      "spec_lock_merkle": "<sha256>",
      "modules": {
        "frame.jig": "<interface_hash>"
      }
    }
  ]
}
```
- `spec_lock_merkle` is the SHA-256 hash over sorted `module_rel_path + ":" + module_interface_hash + "\n"` entries.
- Editing a dependency's internal `impl fn` body leaves `jig.lock` **valid** (`interface_hash` invariance!).
- Weakening or altering any dependency `spec fn`, public `struct`, `enum`, or `error_set` causes `jig check` / `jig verify` / `jig build` (when `require_spec_lock = true` or `--lock-specs`) to abort with `E_PKG_LOCK_MISMATCH`.
- Add `E_PKG_MANIFEST_INVALID` and `E_PKG_LOCK_MISMATCH` to `docs/agent_protocol.json` error registries as implemented.
