# Neon & Helium Execution Playbook — Waves 5–8 (M21–M28)

This playbook extends [NEON_HELIUM_EXECUTION_PLAYBOOK.md](NEON_HELIUM_EXECUTION_PLAYBOOK.md) (`T10.1`–`T20.4`, completed and signed off at `b2bd90c`) with **32 atomic tickets (`T21.1`–`T28.4`)** and **15 new adversarial soundness trap tests (`S16`–`S30`)**.

Read [AGENTS.md](../../AGENTS.md), [docs/ROADMAP_V2.md](../ROADMAP_V2.md), and Specs `08`–`11` before executing any ticket.

---

## 1. Copy-Paste Wave Kick-Off Prompts

### Wave 5 Kick-Off Prompt (M21–M22: Formal Verification Closure)
> Execute Wave 5 (`T21.1`–`T22.4`) from `docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md` following `docs/specs/08_typed_smt_and_algebraic_vcgen.md`.
> Pull `origin/master` cleanly first. Neon owns all soundness-critical VCGen, `TypedModule` bridge, algebraic SMT, and `ArenaGhostState` changes; Helium handles boilerplate lowering and golden test fixtures.
> Never emit `forall` quantifiers in `src/smt/vcgen.zig`, never swallow contract lowering errors with `catch continue`, and never weaken existing `tests/golden/**` or `examples/frame_decoder.lock.json`.
> Stop and report all gate command outputs plus `S16`–`S24` results at the end of Wave 5.

### Wave 6 Kick-Off Prompt (M23–M24: Unified `MonoTir` & Native Backends)
> Execute Wave 6 (`T23.1`–`T24.4`) from `docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md` following `docs/specs/09_complete_tir_and_unified_backends.md`.
> Add all 12 `tir.Rvalue` variants, fix all 5 `tir_lower.zig` placeholder bugs, migrate `src/backend/c11.zig` to `MonoTirModule`, delete dead `src/jir.zig` and `src/smt/verifier.zig` (keep `src/codegen.zig` as `--backend=zig` oracle), install live `qbe` via `tools/install_qbe.sh`, fix QBE ABI argument classes, and implement real `LLVM-18` IR generation under `-Denable-llvm=true`.
> Gate exit requires `tools/diff_backends.py --backends=zig,c11,qbe` at 100% parity (plus `llvm` when `llvm-18-dev` is installed).

### Wave 7 Kick-Off Prompt (M25–M26: Zero-GC Stdlib & Flagship `resp_kv`)
> Execute Wave 7 (`T25.1`–`T26.4`) from `docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md` following `docs/specs/10_verified_containers_stdlib_and_flagship.md`.
> Upgrade `stdlib/*.jig` using the second-class-safe `SliceSpan` discipline and regenerate `stdlib/*.lock.json` via `jig lock-specs`. Build the 4-module verified `examples/resp_kv/` system and confirm `tools/test_resp_kv.py` passes under `--forbid-unsafe --lock-specs` across all active backends.

### Wave 8 Kick-Off Prompt (M27–M28: `jig test`, Fuzzing & `jig.toml` Workspaces)
> Execute Wave 8 (`T27.1`–`T28.4`) from `docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md` following `docs/specs/11_jig_test_and_package_workspace.md`.
> Implement `test "..." caps(...)`, `jig test --fuzz=N` (SplitMix64), `jig test --replay-ce`, `jig.toml`, `@import("std/<mod>")`, and Merkle `jig.lock`. Land `S28`–`S30`, run every gate including `stress_daemon.py`, and finalize the v2.0 README release summary.

---

## 2. Wave 5 — Formal Verification Closure (M21–M22)

### Milestone M21: Quantifier-Free Typed Slice SMT, `TypedModule` `tir_bridge`, & Lossless Summaries

#### `T21.1` — Replace `forall` Slice Bounds with Quantifier-Free Per-`select` Bounds `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §1
- **Files**: `src/smt/vcgen.zig`
- **Checklist**: Remove `forall ((__ji Int))` (`lines 493-499`); extend `SmtSort.slice_sort` with `elem_is_bv`, `elem_bits`, `elem_is_signed`, `elem_min`, `elem_max`, `fixed_len`; add `VcType.sliceOf`, `VcType.arrayOf`, `SymVal.slice.offset_smt`; implement lazy deduplicated per-`select` range assertions keyed by `"{arr}|{eff_idx}"`.
- **Tests**: Unit tests for `[]u8` (`0..255`), `[]u64` (high bit `> i64::MAX` NOT falsely bounded), `[4]i32` fixed length, and `s[a..b]` subslice offset math. Assert zero `forall` substrings in emitted SMT-LIB2.
- **Done**: `zig build test` passes.

#### `T21.2` — Enrich `ModuleInterfaceSummary` Without Weakening `interface_hash` Invariance `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §2.3
- **Files**: `src/interface_summary.zig`
- **Checklist**: Add `StructSummary`, `EnumSummary`, `ErrorSetSummary`, and `ConstSummary` (strictly excluding `impl fn` bodies); include them in canonical hash & `writeJson`.
- **Tests**: Unit test confirming `impl fn` edits preserve `interface_hash`, while public struct field or enum variant edits change `interface_hash`.
- **Done**: `zig build test` and `golden_runner.py` cross-module checks pass.

#### `T21.3` — Rebase `tir_bridge.zig` on `sema.TypedModule` & Ban Silent Contract Drops `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §2.1–§2.2
- **Files**: `src/smt/tir_bridge.zig`, `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`
- **Checklist**: Change `verifyModule` to take `*const sema.TypedModule`; implement canonical `typeIdToVcType`; delete `inferVcType` `i64` guesses; remove both `catch continue` blocks (`lines 576, 638`) so unmodeled contracts emit `E_SMT_UNSUPPORTED_CONSTRUCT`; parse canonical param/return types in `importContractsFromSummaries`.
- **Tests**: Add `S16_u64_slice_high_bit_unsound.jig`, `S17_u8_slice_range_ok.jig`, `S18_cross_mod_u8_contract.jig`, and `S19_unsupported_contract_no_drop.jig`.
- **Done**: All 4 baseline gates + `S16`–`S19` pass.

#### `T21.4` — Verify Subslices & Fixed Arrays `[N]T` in `tir_bridge.zig` `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §1.3–§1.4
- **Files**: `src/smt/tir_bridge.zig`, `src/smt/vcgen.zig`
- **Checklist**: Lower `ast.Expr.slice_expr` (`s[start..end]`) and `ast.Expr.array_lit` (`[e0, ...]`) plus `a[i] = val` mutations into `VcExpr`/`VcStmt`; emit `E_SMT_BOUNDS_FAILED` on out-of-range subslice or index.
- **Tests**: Positive subslice bounds proof + negative `S24_subslice_oob.jig`.
- **Done**: All 4 baseline gates pass.

### Milestone M22: Algebraic Types (`?T`, `Err!T`, `enum`/`match`) & First-Class `ArenaGhostState`

#### `T22.1` — Optionals (`?T`) & Error Unions (`Err!T`) in `vcgen.zig` + `tir_bridge.zig` `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §3.1–§3.2
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**: Add `optional_sort`, `err_union_sort`, `ObligationKind.null_deref` (`E_SMT_NULL_DEREF`), `null`, `opt_some`, `x == null`/`x != null`, `x.?`, `error.Tag`, `try expr` early-return strengthening, `catch |e| fallback` `mergeSymValIte`, and `is_ok`/`is_err`/`err_tag` contract predicates.
- **Tests**: Add `S20_optional_null_deref.jig`, `S21_try_err_propagation.jig`, and paired verify-pass `.jig` fixtures.
- **Done**: Live Z3 proves ok cases and outputs concrete counterexamples on bad cases.

#### `T22.2` — Tagged `enum` & Path-Sensitive `match` Verification `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §3.3
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**: Add `enum_sort` & `SymVal.enum_val`; lower `variant_lit`, `match_stmt`, and `match_expr` with exact per-arm path guards, payload bindings, early-return filtering, and `mergeSymValIte`.
- **Tests**: Add `S23_match_payload_postcond_bug.jig` + paired `verify-pass/enum_match_ok.jig`.
- **Done**: `zig build test` and `golden_runner.py` pass.

#### `T22.3` — Wire `ArenaGhostState` & `ArenaGhostHandle` Into `VcGenerator` `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §4
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**: Add `arena_sort`, `handle_sort`, `SymVal.arena_val`, `SymVal.handle_val`, `ObligationKind.stale_handle` (`E_SMT_STALE_HANDLE`), `mergeSymValIte` across all 5 ghost arrays/counters, loop-header Havoc, and lowering for `Arena.init`, `alloc`, `get`, `set`, `remove`, `is_alive`, and `len`.
- **Tests**: Add `S22_arena_stale_handle_after_reuse.jig` + `verify-pass/arena_ghost_ok.jig`.
- **Done**: All live Z3 proofs are quantifier-free (`QF_AUFLIA`) and pass in `< 500 ms`.

#### `T22.4` — Wave 5 Soundness Audit & Error Registry Update `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/08` §4.3, `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`
- **Files**: `docs/agent_protocol.json`, `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`
- **Checklist**: Register `E_SMT_NULL_DEREF` and `E_SMT_STALE_HANDLE`; verify `git diff` touches zero prior golden negatives or `.lock.json` files.
- **Done**: All baseline gates + `S16`–`S24` green.

---

## 3. Wave 6 — Unified `MonoTir` Pipeline & Native Backends (M23–M24)

### Milestone M23: Complete `tir.Rvalue`, `tir_lower.zig` 5-Bug Closure & Unified `MonoTir` C11 Backend

#### `T23.1` — Add 12 `tir.Rvalue` Variants & Exhaustive `borrow_check.zig` Propagation `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/09` §1
- **Files**: `src/tir.zig`, `src/borrow_check.zig`
- **Checklist**: Add `subslice`, `aggregate_array`, `opt_some`, `opt_is_some`, `opt_unwrap`, `err_ok`, `err_is_ok`, `err_unwrap_val`, `err_unwrap_tag`, `err_wrap_tag`, `enum_tag`, `enum_payload`; update `validateCfg`, `computeLoopModifies`, `checkSinkLinearity`, and escape propagation for every variant.
- **Tests**: Negative escape test for returning `opt_some(slice)` (`E_REF_ESCAPE_RETURN`) and sink test for moving an `Arena` into an array/optional (`E_USE_AFTER_SINK`).
- **Done**: `zig build test` passes.

#### `T23.2` — Fix All 5 Placeholder Bugs in `src/tir_lower.zig` `[COMPLETED BY CORE ARCHITECT]`
- **Spec**: `docs/specs/09` §2
- **Files**: `src/tir_lower.zig`
- **Checklist**: Replace `catch_expr`'s hardcoded `const_bool = true`; make `try_expr` handle non-call `Err!T` and propagate `err_wrap_tag`; emit `Rvalue.subslice` for `slice_expr`, `Rvalue.aggregate_array` for `array_lit`, and `Rvalue.aggregate_enum` + `Rvalue.enum_payload` (true payload `TypeId`) for `variant_lit`/`match`. Wire implicit `opt_some`/`err_ok` wraps.
- **Tests**: Add `S25_catch_err_branch_live.jig`, `S26_try_local_err_propagate.jig`, `S27_subslice_array_match_payload.jig`.
- **Done**: `tir.validateCfg` passes on every test fixture.

#### `T23.3` — Multi-Module `MonoTirModule` Linker (`src/mono.zig`) `[NEON-ARCH]`
- **Spec**: `docs/specs/09` §3.1
- **Files**: `src/mono.zig`
- **Checklist**: Add `monomorphizeSession` traversing the transitive `Session` import DAG; deterministic `_J<mod>_<fn>` mangling; unmangled `is_extern` symbols; global sorted `error_tags` table; full ABI layout table for structs, enums, optionals, error unions, arrays, slices, and `Arena(T)`.
- **Tests**: Unit test verifying diamond multi-module generic deduplication and zero remaining `type_param`/`interface_type` nodes.
- **Done**: `zig build test` passes.

#### `T23.4` — Migrate `src/backend/c11.zig` to `MonoTirModule` & Delete `src/jir.zig` / `src/smt/verifier.zig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/09` §3.2
- **Files**: `src/backend/c11.zig`, `src/main.zig`, `src/agent/server.zig`, delete `src/jir.zig`, delete `src/smt/verifier.zig`
- **Checklist**: Emit C11 purely from `MonoTirModule` (including all 12 new `Rvalue`s, checked overflow/shift/bounds/subslice traps, and `JIG_DEFINE_ARENA`). Delete `src/jir.zig` and `src/smt/verifier.zig`. Leave `src/codegen.zig` strictly as `--backend=zig` oracle.
- **Tests**: `rg "jir\.zig|smt/verifier\.zig" src/` returns zero live imports.
- **Done**: `tools/diff_backends.py --backends=zig,c11` passes **100%** including `S25`–`S27`.

### Milestone M24: Live QBE 100% Parity, Real `LLVM-18` Backend & Default `qbe` Cutover

#### `T24.1` — Add `tools/install_qbe.sh` & Fix `qbe.zig` Call ABI Classes `[HELIUM-IMPL]`
- **Spec**: `docs/specs/09` §4.1–§4.2
- **Files**: `tools/install_qbe.sh` *(new)*, `src/backend/qbe.zig`
- **Checklist**: Reproducible script compiling standalone C99 QBE to `~/.local/bin/qbe`; fix `qbe.zig:238-250` hardcoded `l` arguments to emit exact `w`/`l`/`s`/`d` or aggregate pointer classes; add width-specific checked arithmetic helpers and `Arena(T)` runtime helpers to `jig_qbe_rt_c`.
- **Tests**: Live `qbe` compilation smoke test on `pass/15..22`.
- **Done**: Zero QBE syntax or ABI errors on any `pass/` fixture.

#### `T24.2` — Complete QBE `Rvalue` Parity & Pass Live `diff_backends.py --backends=zig,c11,qbe` `[NEON-ARCH]`
- **Spec**: `docs/specs/09` §4.2
- **Files**: `src/backend/qbe.zig`, `tools/diff_backends.py`
- **Checklist**: Emit all 12 new `Rvalue`s (`subslice`, `aggregate_array`, `opt_*`, `err_*`, `enum_*`) and runtime traps (`div_zero`, `overflow`, `slice_oob`, `subslice_oob`).
- **Done**: `python3 tools/diff_backends.py --backends=zig,c11,qbe` exits `0` (**100%** parity).

#### `T24.3` — Implement Real `LLVM-18` Codegen in `src/backend/llvm.zig` `[NEON-ARCH]`
- **Spec**: `docs/specs/09` §4.3
- **Files**: `src/backend/llvm.zig`, `build.zig`
- **Checklist**: Under `-Denable-llvm=true`, implement `MonoTirModule -> LLVMModuleRef` via LLVM-C 18 (`llvm.{s,u}{add,sub,mul}.with.overflow`, `LLVMBuildSwitch`, `div`/`mod` trap branches, `LLVMVerifyModule`, `default<O2>` pass pipeline, object emission + `cc` link). Keep default `zig build` dependency-free.
- **Done**: `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` exits `0` (where `llvm-18-dev` is installed).

#### `T24.4` — Switch `--backend=auto` to `qbe` (Fallback `c11`) & Record Benchmark `[HELIUM-IMPL]`
- **Spec**: `docs/specs/09` §4.4
- **Files**: `src/main.zig`, `tools/bench_v1.py`
- **Checklist**: Probe `qbe` on `PATH` / `~/.local/bin/qbe` in `auto` mode, falling back cleanly to `c11`; record compile latency table across `qbe`, `c11`, `llvm`, and `zig`.
- **Done**: All baseline gates + `diff_backends.py` green.

---

## 4. Wave 7 — Verified Zero-GC Stdlib & Flagship System (M25–M26)

### Milestone M25: Real Verified Zero-GC Container & OS Standard Library

#### `T25.1` — Upgrade `stdlib/byte_cursor.jig` to Offset-Span Zero-Copy Parser `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §1, §2.1
- **Files**: `stdlib/byte_cursor.jig`, `stdlib/byte_cursor.lock.json`
- **Checklist**: Implement `CursorErr`, `SliceSpan`, `cursor_remaining`, `cursor_can_read`, `cursor_peek_u8`, `cursor_read_u8`, `cursor_read_u16_be`, `cursor_read_u32_be`, `cursor_read_span`, `cursor_find_crlf`; regenerate `stdlib/byte_cursor.lock.json`.
- **Done**: `jig verify --forbid-unsafe --lock-specs stdlib/byte_cursor.jig` exits `0`.

#### `T25.2` — Upgrade `stdlib/fixed_vec.jig` & `stdlib/ring_buf.jig` to `[16]i64`-Backed Containers `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §2.2
- **Files**: `stdlib/fixed_vec.jig`, `stdlib/ring_buf.jig`, corresponding `.lock.json`
- **Checklist**: Replace scalar stubs with real `[16]i64` backing arrays, verified bounds/wrap-around, and `?i64` `pop`/`get` contracts; regenerate locks.
- **Done**: Both pass `jig verify --forbid-unsafe --lock-specs` and run identically across `zig,c11,qbe`.

#### `T25.3` — Upgrade `stdlib/arena_list.jig` to Real `Arena(ListNode)` Doubly-Linked List `[NEON-ARCH]`
- **Spec**: `docs/specs/10` §2.3
- **Files**: `stdlib/arena_list.jig`, `stdlib/arena_list.lock.json`
- **Checklist**: Implement `ListNode`, `ArenaList`, `push_front`, `get`, `remove` using `Arena(ListNode)` + `?Handle(ListNode)`; verify stale-handle invalidation via `ArenaGhostState`; regenerate lock.
- **Done**: `jig verify --forbid-unsafe --lock-specs stdlib/arena_list.jig` exits `0`.

#### `T25.4` — Add `runtime/jig_os.c` & Narrow-Cap `io`/`fs`/`clock`/`env` Wrappers `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §2.4
- **Files**: `runtime/jig_os.c` *(new)*, `stdlib/io.jig`, `stdlib/fs.jig`, `stdlib/clock.jig`, `stdlib/env.jig`, `.lock.json`, backend link lines
- **Checklist**: Implement audited C11 shims and `extern fn` wrappers enforcing exact narrow caps (`io.stdout`, `io.stderr`, `io.fs`, `clock`, `env`); verify `--forbid-unsafe` rejects `fs`/`clock`/`env` calls with `E_UNSAFE_FORBIDDEN`.
- **Done**: All 4 baseline gates + `diff_backends.py` pass.

### Milestone M26: Flagship Multi-Module Verified System (`examples/resp_kv/`)

#### `T26.1` — `examples/resp_kv/protocol.jig` (Zero-Copy RESP2 Parser) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §3
- **Files**: `examples/resp_kv/protocol.jig`, `protocol.lock.json`
- **Checklist**: Pure RESP2 frame decoder using `stdlib/byte_cursor.jig` `SliceSpan` (no heap allocation, `caps(pure)`).
- **Done**: `jig verify --forbid-unsafe --lock-specs examples/resp_kv/protocol.jig` exits `0`.

#### `T26.2` — `examples/resp_kv/store.jig` (Generational `Arena(KvEntry)` Store) `[NEON-ARCH]`
- **Spec**: `docs/specs/10` §3
- **Files**: `examples/resp_kv/store.jig`, `store.lock.json`
- **Checklist**: Open-addressed `[16]?Handle(KvEntry)` index over `Arena(KvEntry)` supporting `set`, `get`, `del`, `incr` with proved stale-handle safety.
- **Done**: `jig verify --forbid-unsafe --lock-specs examples/resp_kv/store.jig` exits `0`.

#### `T26.3` — `examples/resp_kv/router.jig` & `main.jig` (Opaque Multi-Module Wiring) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §3
- **Files**: `examples/resp_kv/router.jig`, `examples/resp_kv/main.jig`, `.lock.json`
- **Checklist**: Compose `protocol` + `store` strictly through opaque `ModuleInterfaceSummary` contracts; add deterministic RESP2 transcript driver (`PING`, `SET`, `INCR`, `GET`, `DEL`, malformed frame).
- **Done**: `jig verify --forbid-unsafe --lock-specs examples/resp_kv/main.jig` exits `0`.

#### `T26.4` — `tools/test_resp_kv.py` End-to-End Parity & Hash-Invariance Suite `[HELIUM-IMPL]`
- **Spec**: `docs/specs/10` §3.2
- **Files**: `tools/test_resp_kv.py` *(new)*
- **Checklist**: Verify golden transcript across `zig`, `c11`, `qbe` (and `llvm` when enabled), verify `impl fn` refactor keeps `store.jig` `interface_hash` identical, and verify tampered spec triggers `E_SPEC_LOCK_MISMATCH`.
- **Done**: `python3 tools/test_resp_kv.py` exits `0`.

---

## 5. Wave 8 — Agent Testing & Package Workspaces (M27–M28)

### Milestone M27: Native `jig test`, SplitMix64 Contract Fuzzing & Counterexample Replay

#### `T27.1` — Lex, Parse, Type-Check & TIR-Lower `test "name" caps(...) { ... }` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/11` §1.1–§1.2
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/interface_summary.zig`, `src/spec_lock.zig`
- **Checklist**: Parse `test_decl`; enforce `caps(...)`, borrow, and escape checks; ignore `test_decl` completely in `interface_summary.zig` and `spec_lock.zig`.
- **Tests**: Verify adding/editing a `test` block keeps `interface_hash` bit-for-bit identical.
- **Done**: `zig build test` passes.

#### `T27.2` — Build `src/test_runner.zig` & CLI `jig test` Subcommand `[HELIUM-IMPL]`
- **Spec**: `docs/specs/11` §1.3
- **Files**: `src/test_runner.zig` *(new)*, `src/main.zig`
- **Checklist**: Compile/execute each `test` block in isolation across selected backend; emit structured JSON (`--json`) and human summaries.
- **Done**: `jig test` runs test suites cleanly and catches panicking assertions as failures (exit `1`).

#### `T27.3` — SplitMix64 Contract Fuzzer (`--fuzz=N`) & Counterexample Replay (`--replay-ce`) `[NEON-ARCH]`
- **Spec**: `docs/specs/11` §2
- **Files**: `src/test_runner.zig`, `src/main.zig`
- **Checklist**: Boundary corpus + deterministic SplitMix64 input draws respecting `requires` and asserting `ensures` (with `old(...)`); JSON `counterexample` harness replayer reporting `REPRODUCED` vs `SPURIOUS_MODEL`.
- **Tests**: Add `S28_fuzz_catches_nonlinear_bug.jig` and `S29_replay_ce_matches_native.jig`.
- **Done**: Both traps deterministically reproduce bugs.

#### `T27.4` — Expose `jig/test` in Agent Daemon & `"jig.runTests"` in LSP `[HELIUM-IMPL]`
- **Spec**: `docs/specs/11` §1.3
- **Files**: `src/agent/server.zig`, `src/lsp/server.zig`, `tools/test_agent_daemon.py`, `tools/test_lsp.py`
- **Checklist**: Wire `jig/test` using scratch `ArenaAllocator` (zero RSS leak) and add LSP `executeCommand` handler.
- **Done**: `test_agent_daemon.py` and `test_lsp.py` exit `0`.

### Milestone M28: Package Manifest (`jig.toml`), Cryptographic `jig.lock` & v2.0 Release Gate

#### `T28.1` — Zero-Dependency `jig.toml` Parser (`src/pkg.zig`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/11` §3.1
- **Files**: `src/pkg.zig` *(new)*
- **Checklist**: Parse `[package]`, `[dependencies]`, `[policy]`; reject unknown keys and path escapes with `E_PKG_MANIFEST_INVALID`.
- **Done**: Positive + traversal-rejection unit tests pass.

#### `T28.2` — `@import("std/<mod>")` & `@import("<dep>/<mod>")` Resolution `[HELIUM-IMPL]`
- **Spec**: `docs/specs/11` §3.2
- **Files**: `src/loader.zig`, `src/driver/session.zig`
- **Checklist**: Resolve `std/` relative to `exeDir` / `JIG_STDLIB_DIR` and `<dep>/` via `jig.toml`; preserve `E_CIRCULAR_IMPORT` cycle detection across package edges.
- **Done**: `examples/resp_kv/` builds cleanly using `@import("std/byte_cursor")`.

#### `T28.3` — Merkle SHA-256 `jig.lock` & `E_PKG_LOCK_MISMATCH` Enforcement `[NEON-ARCH]`
- **Spec**: `docs/specs/11` §3.3
- **Files**: `src/pkg.zig`, `src/main.zig`, `docs/agent_protocol.json`
- **Checklist**: Implement `jig pkg lock` / `--workspace`; verify sorted Merkle hash of dependency `interface_hash`es on `check`/`verify`/`build`; keep `impl fn` edits valid.
- **Tests**: Add `S30_pkg_lock_tamper_mismatch.jig` (tampered dep `spec fn` -> `E_PKG_LOCK_MISMATCH`; edited dep `impl fn` -> pass).
- **Done**: All package tests pass.

#### `T28.4` — Full v2.0 Release Gate & Documentation Refresh `[HELIUM-IMPL]`
- **Spec**: `docs/ROADMAP_V2.md` §3 M28
- **Files**: `README.md`, `tools/golden_runner.py`
- **Checklist**: Run every gate: `zig build`, `zig build test`, `golden_runner.py` (`S01`–`S30`), `test_agent_daemon.py`, `test_lsp.py`, `stress_daemon.py`, `diff_backends.py` (`zig,c11,qbe[,llvm]`), `test_resp_kv.py`, and `jig test`. Update `README.md` with honest verified metrics.
- **Done**: Zero failures, clean `git status`.

---

## 6. Adversarial Soundness Trap Registry (`S16`–`S30`)

Every trap must be committed under `tests/golden/soundness/` (or tested via dedicated runner for `S28`–`S30`) and **never weakened**:

| ID | Fixture | Bug / Invariant Targeted | Expected Result |
| :--- | :--- | :--- | :--- |
| `S16` | `S16_u64_slice_high_bit_unsound.jig` | Asserts `s[0] <= 9223372036854775807` on `[]u64` | `E_SMT_POSTCONDITION_FAILED` |
| `S17` | `S17_u8_slice_range_ok.jig` | Asserts `s[0] >= 0 && s[0] <= 255` on `[]u8` | Pass (proved, zero `forall`) |
| `S18` | `S18_cross_mod_u8_contract.jig` | Cross-module `spec fn` taking `u8` preserving `0..255` | Pass (lossless summary) |
| `S19` | `S19_unsupported_contract_no_drop.jig` | Contract using unmodeled construct (`float_lit`) | `E_SMT_UNSUPPORTED_CONSTRUCT` |
| `S20` | `S20_optional_null_deref.jig` | Unwrapping `?i64` via `.?` without `!= null` guard | `E_SMT_NULL_DEREF` |
| `S21` | `S21_try_err_propagation.jig` | Function with `try` violating `ensures is_ok(result)` | `E_SMT_POSTCONDITION_FAILED` |
| `S22` | `S22_arena_stale_handle_after_reuse.jig` | `a.set(old_h, 1)` after `remove(old_h)` + slot-reuse `alloc` | `E_SMT_STALE_HANDLE` |
| `S23` | `S23_match_payload_postcond_bug.jig` | Tagged `enum` `match` returning wrong payload invariant | `E_SMT_POSTCONDITION_FAILED` |
| `S24` | `S24_subslice_oob.jig` | `s[start..end]` without proving `start <= end <= s.len` | `E_SMT_BOUNDS_FAILED` |
| `S25` | `S25_catch_err_branch_live.jig` | Runtime `err catch fallback` executes `fallback` on error | Pass (`zig,c11,qbe[,llvm]` parity) |
| `S26` | `S26_try_local_err_propagate.jig` | Runtime `try local_err_var` returns error tag to caller | Pass (`zig,c11,qbe[,llvm]` parity) |
| `S27` | `S27_subslice_array_match_payload.jig` | Runtime `[4]i64` literal + subslice + tagged `match` payload | Pass (`zig,c11,qbe[,llvm]` parity) |
| `S28` | `S28_fuzz_catches_nonlinear_bug.jig` | `jig test --fuzz=200` on planted nonlinear postcondition bug | Fail (counterexample found) |
| `S29` | `S29_replay_ce_matches_native.jig` | `jig test --replay-ce` replays Z3 model on native binary | `REPRODUCED` |
| `S30` | `S30_pkg_lock_tamper_mismatch.jig` | Modified dependency `spec fn` vs `jig.lock` Merkle root | `E_PKG_LOCK_MISMATCH` |
