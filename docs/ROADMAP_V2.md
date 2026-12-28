# Jig v2.0 Roadmap — Horizon 5–8 (Waves 5–8, Milestones M21–M28)

This roadmap continues directly from [docs/ROADMAP.md](ROADMAP.md) (M10–M20) after sign-off of commit `b2bd90c`. It closes the remaining soundness gaps in SMT verification, unifies all native backends on `MonoTirModule`, upgrades `stdlib/*.jig` from scalar stubs to real zero-GC verified containers, and adds `jig test`, contract-guided fuzzing, and `jig.toml` package workspaces.

---

## 1. Verified Baseline Sign-Off (`b2bd90c`)

All six baseline verification gates pass on `origin/master` (`b2bd90c`):

| Gate | Command | Result | Notes |
| :--- | :--- | :--- | :--- |
| Compiler build | `zig build` | `6/6 steps succeeded` | Clean Debug build, zero warnings |
| Unit tests | `zig build test --summary all` | `36/36 passed` | Includes `types`, `tir`, live-Z3 `vcgen`, `tir_bridge`, `stdlib/arena.zig` |
| Golden E2E | `python3 tools/golden_runner.py` | `104/104 passed` | Includes `S01`–`S15`, `46–49`, `21–22`, `for_slice_bounds_ok` |
| Agent daemon | `python3 tools/test_agent_daemon.py` | `10/10 passed` | `167.15 ms` incremental `patch_impl -> check -> verify`; `borrow_check` parity |
| LSP server | `python3 tools/test_lsp.py` | `13/13 passed` | Live diagnostics for `E_USE_AFTER_SINK` and `E_MUT_ALIAS` |
| Backend parity | `python3 tools/diff_backends.py` | `33/33 passed` (`zig,c11`) | Includes 3 runtime trap parity checks (`div_zero`, `overflow`, `slice_oob`) |

### Six Deep Architectural Frontiers Remaining After `b2bd90c`

1. **Unsound & incomplete `forall` `i64` slice element assumption** (`src/smt/vcgen.zig:493-499`, `src/smt/tir_bridge.zig:188,394`): All non-BitVec slices receive a universally quantified `forall ((__ji Int))` asserting `-2^63 <= select(arr, __ji) <= 2^63 - 1`, which is unsound for `[]u64`/`[]usize`, incomplete for `[]u8`, and risks Z3 quantifier timeouts instead of quantifier-free `QF_AUFLIA` per-`select` bounds.
2. **`tir_bridge.zig` bypasses `sema.TypedModule`, swallows unmodeled contracts, and leaves algebraic/`Arena` SMT unwired** (`src/smt/tir_bridge.zig:23,83-90,397-400,554,576,638`, `src/smt/vcgen.zig:209-217,1470-1582`): `tir_bridge.zig` lowers raw `ast.Module` using ad-hoc `inferVcType`; `importContractsFromSummaries` hardcodes `VcType.i64Type()` for every imported parameter/return; `catch continue` silently drops unlowered contract clauses (violating Iron Law #1); `?T`, `Err!T`, `enum`/`match`, `[N]T`, `s[a..b]`, and `ArenaGhostState` are not wired end-to-end.
3. **Five masked placeholder lowerings in `src/tir_lower.zig` (`lines 405-522`)**: `catch_expr` hardcodes `.cond = .{ .const_bool = true }` (dead `err_bb`); `try_expr` emits `.ret = .{ .value = null }` and drops non-call `Err!T` operands; `slice_expr` discards `start`/`end`; `array_lit` discards elements; `variant_lit` drops `payload` without emitting `aggregate_enum`, and `match` arm bindings hardcode `types.i64_ty`.
4. **Split backend pipeline, dead legacy IRs, QBE ABI bug, and LLVM stub**: `src/backend/c11.zig` (1,369 lines) lowers from legacy `src/jir.zig` instead of `mono.MonoTirModule`; dead M3–M9 `src/jir.zig` and `src/smt/verifier.zig` remain in tree; `src/backend/qbe.zig:240,249` hardcodes `l` (64-bit) for all call arguments and has not been live-tested with a `qbe` binary; `src/backend/llvm.zig` returns `error.LlvmIrLoweringNotImplemented` (Ubuntu 24.04 offers `llvm-18-dev` for `-Denable-llvm=true`).
5. **Scalar-only `stdlib/*.jig` stubs and no flagship multi-module verified system**: `stdlib/byte_cursor.jig`, `arena_list.jig`, `ring_buf.jig`, `fixed_vec.jig`, and `io.jig` are 14–58 line scalar `i64` arithmetic helpers rather than real verified zero-GC containers and OS wrappers.
6. **Missing developer & agent ecosystem tooling**: No native `test "name" caps(...) { ... }` runner, no contract-guided fuzzer or Z3 counterexample replay, and no `jig.toml` / `jig.lock` multi-package workspace manager.

---

## 2. Dependency DAG (Waves 5–8)

```mermaid
flowchart LR
    subgraph W5["Wave 5 — Formal Verification Closure"]
        M21["M21: QF Typed Slice SMT,\nTypedModule tir_bridge,\nLossless Summaries"]
        M22["M22: Algebraic Types (?T, Err!T,\nenum/match) & ArenaGhostState"]
        M21 --> M22
    end

    subgraph W6["Wave 6 — Unified MonoTir & Native Backends"]
        M23["M23: Complete tir.Rvalue,\ntir_lower 5-Bug Closure,\nc11 -> MonoTir & Delete jir/verifier"]
        M24["M24: Live QBE 100% Parity,\nReal LLVM-18 Backend,\nauto -> qbe Cutover"]
        M23 --> M24
    end

    subgraph W7["Wave 7 — Zero-GC Stdlib & Flagship App"]
        M25["M25: Real ByteCursor, FixedVec,\nRingBuf, ArenaList & OS Shims"]
        M26["M26: Flagship examples/resp_kv/\n(4-Module Verified RESP2 + Arena KV)"]
        M25 --> M26
    end

    subgraph W8["Wave 8 — Agent Testing & Workspaces"]
        M27["M27: jig test, SplitMix64\n--fuzz=N & --replay-ce"]
        M28["M28: jig.toml, std/* Imports,\njig.lock, S16-S30 & v2.0 Gate"]
        M27 --> M28
    end

    M22 --> M23
    M22 --> M25
    M24 --> M26
    M26 --> M27
```

---

## 3. Milestone Cards (M21–M28)

### M21 — Quantifier-Free Typed Slice SMT, `TypedModule` `tir_bridge`, & Lossless Summaries
- **Goal**: Eliminate the unsound `forall` `i64` slice element assumption, ground all SMT lowering on `sema.TypedModule`, forbid silent contract dropping, and preserve exact types across cross-module `ModuleInterfaceSummary`.
- **Dependencies**: `b2bd90c`.
- **Core Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/interface_summary.zig`, `src/sema.zig`, `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`.
- **Spec**: [docs/specs/08_typed_smt_and_algebraic_vcgen.md](specs/08_typed_smt_and_algebraic_vcgen.md) §1–§2.
- **Key Deliverables**:
  - Remove `forall ((__ji Int))` in `vcgen.zig:493-499`; add element metadata (`elem_is_bv`, `elem_bits`, `elem_is_signed`, `elem_min`, `elem_max`, `fixed_len`) to `SmtSort.slice_sort`, `offset_smt` to `SymVal.slice`, and lazy deduplicated per-`select` quantifier-free bounds.
  - Switch `tir_bridge.verifyModule` to consume `typed: *const sema.TypedModule` (`ExprTypeMap` + `TypePool`) and delete `inferVcType` heuristics.
  - Remove every `catch continue` in `tir_bridge.zig` contract lowering (`lines 576, 638`); emit `E_SMT_UNSUPPORTED_CONSTRUCT` explicitly on unmodeled contract clauses.
  - Extend `ModuleInterfaceSummary` with public struct fields, enum variants, error-set tags, and `pub const` scalars (preserving `interface_hash` invariance across `impl fn` edits), and parse canonical param/return types in `importContractsFromSummaries`.
- **Exit Criteria**:
  - Adversarial traps `S16_u64_slice_high_bit_unsound.jig`, `S17_u8_slice_range_ok.jig`, `S18_cross_mod_u8_contract.jig`, and `S19_unsupported_contract_no_drop.jig` pass.
  - Zero `forall` strings emitted anywhere in `src/smt/vcgen.zig`.

### M22 — Algebraic Types (`?T`, `Err!T`, `enum`/`match`) & First-Class `Arena(T)` Ghost-Heap VCGen
- **Goal**: Bring real `.jig` algebraic types, error propagation, subslices, fixed arrays, and generational `Arena(T)`/`Handle(T)` operations under live Z3 verification.
- **Dependencies**: M21.
- **Core Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`.
- **Spec**: [docs/specs/08_typed_smt_and_algebraic_vcgen.md](specs/08_typed_smt_and_algebraic_vcgen.md) §3–§4.
- **Key Deliverables**:
  - `SmtSort.optional_sort` (`E_SMT_NULL_DEREF`), `SmtSort.err_union_sort` (`try` early-return strengthening + `catch` `ite` merge), `SmtSort.enum_sort` + path-sensitive `match` arms + `mergeSymValIte`.
  - Fixed arrays `[N]T` and subslices `s[start..end]` (proving `0 <= start <= end <= s.len` and shifting `offset_smt`).
  - Wire `ArenaGhostState` and `ArenaGhostHandle` directly into `VcGenerator` (`arena_sort`, `handle_sort`, `mergeSymValIte`, loop-header Havoc, and `init`/`alloc`/`get`/`set`/`remove`/`is_alive`/`len` method lowering).
- **Exit Criteria**:
  - Adversarial traps `S20`–`S24` (null unwrap, `try` error propagation, stale `Handle` after `Arena.remove` + reuse, `match` payload verification, subslice OOB) pass against live Z3 4.8.12.

### M23 — Complete `tir.Rvalue`, `tir_lower.zig` 5-Bug Closure & Unified `MonoTir` C11 Backend
- **Goal**: Establish `MonoTirModule` as the single source of truth for native backends, fix all 5 masked `tir_lower.zig` placeholder bugs, and delete dead M3–M9 IR/verifier files.
- **Dependencies**: M22.
- **Core Files**: `src/tir.zig`, `src/tir_lower.zig`, `src/borrow_check.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/main.zig`, delete `src/jir.zig` & `src/smt/verifier.zig`.
- **Spec**: [docs/specs/09_complete_tir_and_unified_backends.md](specs/09_complete_tir_and_unified_backends.md) §1–§3.
- **Key Deliverables**:
  - Add 12 algebraic/slice/array `Rvalue` variants to `src/tir.zig` and mirror escape/linearity tracking in `src/borrow_check.zig`.
  - Fix `catch_expr`, `try_expr`, `slice_expr`, `array_lit`, and `variant_lit`/`match` payload lowering in `src/tir_lower.zig`.
  - Extend `src/mono.zig` to link multi-module `Session` import DAGs into one concrete `MonoTirModule`.
  - Migrate `src/backend/c11.zig` to emit C11 solely from `MonoTirModule`; remove `src/jir.zig` and `src/smt/verifier.zig` (keep `src/codegen.zig` strictly as the `--backend=zig` differential oracle).
- **Exit Criteria**:
  - `rg "jir\.zig|smt/verifier\.zig" src/` returns zero live references.
  - `tools/diff_backends.py --backends=zig,c11` passes 100% including new tests for `catch`, non-call `try`, subslices, array literals, and `match` payloads (`S25`–`S27`).

### M24 — Live QBE 100% Parity, Real `LLVM-18` Backend & Default `qbe` Cutover
- **Goal**: Validate QBE against a live `qbe` binary at 100% parity, implement real LLVM-18 IR emission under `-Denable-llvm=true`, and switch `auto` to prefer `qbe` when present.
- **Dependencies**: M23.
- **Core Files**: `tools/install_qbe.sh`, `src/backend/qbe.zig`, `src/backend/llvm.zig`, `build.zig`, `src/main.zig`, `tools/diff_backends.py`, `tools/bench_v1.py`.
- **Spec**: [docs/specs/09_complete_tir_and_unified_backends.md](specs/09_complete_tir_and_unified_backends.md) §4.
- **Key Deliverables**:
  - `tools/install_qbe.sh` builds standalone C99 QBE (`c9x.me/qbe`) into `~/.local/bin/qbe`.
  - Fix `src/backend/qbe.zig` call-argument ABI classes (`w`/`l`/`s`/`d`, fat-pointer slices, by-pointer aggregates > 16B), add width-specific overflow traps and `Arena(T)` runtime helpers in `jig_qbe_rt_c`.
  - Implement `src/backend/llvm.zig` against system `llvm-18-dev` using `llvm.{s,u}{add,sub,mul}.with.overflow.i*` intrinsics, `LLVMVerifyModule`, and `default<O2>` pass pipeline.
  - Switch `--backend=auto` to select `qbe` when installed on `PATH`, falling back cleanly to `c11`.
- **Exit Criteria**:
  - `python3 tools/diff_backends.py --backends=zig,c11,qbe` passes **100%**.
  - When `llvm-18-dev` is installed, `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` passes **100%** while default `zig build` remains zero-LLVM-dependency.

### M25 — Real Verified Zero-GC Container & OS Standard Library
- **Goal**: Replace scalar-only `stdlib/*.jig` helpers with genuinely usable, second-class-reference-safe, Z3-verified containers and narrow-capability OS shims.
- **Dependencies**: M22, M24.
- **Core Files**: `stdlib/byte_cursor.jig`, `stdlib/fixed_vec.jig`, `stdlib/ring_buf.jig`, `stdlib/arena_list.jig`, `stdlib/io.jig`, `stdlib/fs.jig`, `stdlib/clock.jig`, `stdlib/env.jig`, `runtime/jig_os.c`, regenerated `stdlib/*.lock.json`.
- **Spec**: [docs/specs/10_verified_containers_stdlib_and_flagship.md](specs/10_verified_containers_stdlib_and_flagship.md) §1–§2.
- **Key Deliverables**:
  - `ByteCursor` helpers returning value-type `SliceSpan { start, len }` with `ensures result.start + result.len <= buf.len;` (zero slice escape).
  - `[16]i64`-backed (and generic) `FixedVec` and `RingBuf` with Z3-verified bounds and overflow-free index math.
  - `ArenaList` using `ListNode { value: i64, next: ?Handle(ListNode), prev: ?Handle(ListNode) }` over `inout arena: Arena(ListNode)`.
  - Narrow-capability `io`, `fs`, `clock`, and `env` modules backed by audited C runtime shims in `runtime/jig_os.c`.
- **Exit Criteria**:
  - Every `stdlib/*.jig` module passes `jig verify --forbid-unsafe --lock-specs` (except explicit `extern fn` OS wrappers, which must fail under `--forbid-unsafe` and succeed without it).

### M26 — Flagship Multi-Module Verified System (`examples/resp_kv/`)
- **Goal**: Prove Jig end-to-end on a realistic, zero-GC, multi-module network-protocol + generational-storage engine.
- **Dependencies**: M24, M25.
- **Core Files**: `examples/resp_kv/protocol.jig`, `store.jig`, `router.jig`, `main.jig`, `*.lock.json`, `tools/test_resp_kv.py`.
- **Spec**: [docs/specs/10_verified_containers_stdlib_and_flagship.md](specs/10_verified_containers_stdlib_and_flagship.md) §3.
- **Key Deliverables**:
  - Zero-GC RESP2 protocol codec supporting `PING`, `SET`, `GET`, `DEL`, `INCR`.
  - Generational `Arena(KvEntry)` key-value store with stale-handle safety and opaque `interface_hash` invariance across `impl fn` refactors.
  - Verified clean under `jig verify --forbid-unsafe --lock-specs` with differential parity across `zig`, `c11`, `qbe` (and `llvm` when enabled).
- **Exit Criteria**:
  - `python3 tools/test_resp_kv.py` passes golden transcript, malformed-frame rejection, `impl fn` hash invariance, and multi-backend parity checks.

### M27 — Native `jig test`, SplitMix64 Contract Fuzzing & Counterexample Replay
- **Goal**: Turn Jig's contracts into executable unit tests, deterministic property fuzzers, and reproducible counterexample harnesses integrated with the agent daemon and LSP.
- **Dependencies**: M26.
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/interface_summary.zig`, `src/test_runner.zig`, `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`.
- **Spec**: [docs/specs/11_jig_test_and_package_workspace.md](specs/11_jig_test_and_package_workspace.md) §1–§2.
- **Key Deliverables**:
  - `test "name" caps(...) { ... }` top-level declarations stripped from `ModuleInterfaceSummary` (`interface_hash` invariant).
  - `jig test <target> [--json] [--backend=...]`, `--fuzz=N` (deterministic SplitMix64 + boundary corpus checking `requires => ensures`), and `--replay-ce <diag.json>`.
  - Daemon JSON-RPC `jig/test` endpoint and LSP test CodeLens/command support.
- **Exit Criteria**:
  - Adding/editing `test "..."` blocks keeps `interface_hash` bit-for-bit identical; `--fuzz=200` and `--replay-ce` deterministically catch planted bugs (`S28`, `S29`).

### M28 — Package Manifest (`jig.toml`), Cryptographic `jig.lock` & v2.0 Release Gate
- **Goal**: Enable multi-package reproducible builds with cryptographic interface/spec-lock verification and close the full `S16–S30` adversarial soundness suite.
- **Dependencies**: M27.
- **Core Files**: `src/pkg.zig`, `src/loader.zig`, `src/driver/session.zig`, `src/main.zig`, `tests/golden/soundness/S16..S30*.jig`, `README.md`.
- **Spec**: [docs/specs/11_jig_test_and_package_workspace.md](specs/11_jig_test_and_package_workspace.md) §3.
- **Key Deliverables**:
  - Zero-dependency TOML subset parser for `jig.toml` (`[package]`, `[dependencies]`, `[policy]`).
  - Built-in `@import("std/<mod>")` and `@import("<dep>/<mod>")` resolution in `src/loader.zig` and `src/driver/session.zig`.
  - Deterministic Merkle SHA-256 `jig.lock` pinning every dependency's `interface_hash` and `spec_lock` (`E_PKG_LOCK_MISMATCH`, tested by `S30`).
- **Exit Criteria**:
  - All gates green: `zig build`, `zig build test`, `golden_runner.py` (`S01`–`S30`), `test_agent_daemon.py`, `test_lsp.py`, `stress_daemon.py`, `diff_backends.py` (`zig,c11,qbe[,llvm]`), `test_resp_kv.py`, and `jig test`.

---

## 4. Technical Risk Register

| Risk | Severity | Milestones | Mitigation |
| :--- | :--- | :--- | :--- |
| Re-introducing SMT quantifiers for arrays/`Arena` | High | M21, M22 | Ban `forall`/`exists` in `vcgen.zig`; enforce `QF_AUFLIA` / `QF_ABV` via lazy deduplicated per-`select` range assertions and unit check. |
| Silent regression while migrating `c11.zig` off `jir.zig` | High | M23 | Keep `tools/diff_backends.py --backends=zig,c11` running after every commit; keep `src/codegen.zig` untouched as oracle. |
| QBE ABI mismatch for small ints & >16B structs | High | M24 | Emit explicit callee-matched `w`/`l`/`s`/`d` parameter classes and pass/return large structs via caller-allocated stack pointers. |
| LLVM-C version drift across distros | Medium | M24 | Keep LLVM strictly behind `-Denable-llvm=true`; pin tests to Ubuntu 24.04 `llvm-18-dev` (`LLVMVerifyModule` mandatory). |
| Second-class slice escape inside new stdlib APIs | Medium | M25, M26 | Use value-type `SliceSpan { start, len }` with proved `start + len <= buf.len` contracts rather than returning slices or storing them in structs. |
| Weakening existing locks or golden negatives | Critical | All | Never edit `tests/golden/**` or `examples/frame_decoder.lock.json`. Only regenerate `stdlib/*.lock.json` when upgrading `stdlib/*.jig` APIs in M25. |
