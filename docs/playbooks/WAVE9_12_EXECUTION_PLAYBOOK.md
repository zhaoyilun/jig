# Neon & Helium Execution Playbook — Waves 9–12 (M29–M36)

This playbook extends [WAVE5_8_EXECUTION_PLAYBOOK.md](WAVE5_8_EXECUTION_PLAYBOOK.md) (`T21.1`–`T28.4`, completed and signed off at `e9e0c64`) with **32 atomic tickets (`T29.1`–`T36.4`)**, **20 new adversarial soundness & anti-fake trap tests (`S31`–`S50`)**, **4 copy-paste Gemini agent kick-off prompts**, and **strict wave-by-wave acceptance gates**.

Read [AGENTS.md](../../AGENTS.md), [docs/ROADMAP_V3.md](../ROADMAP_V3.md), and Specs `12`–`15` before executing any ticket.

---

## 1. Copy-Paste Wave Kick-Off Prompts (for Gemini Agent)

### Wave 9 Kick-Off Prompt (M29–M30: Soundness Closure, Columnar Aggregate SMT & Fast Cached Z3)
> Execute **Wave 9 (`T29.1`–`T30.4`)** from `docs/playbooks/WAVE9_12_EXECUTION_PLAYBOOK.md` following `docs/specs/12_sound_modular_vcgen_and_fast_smt.md` strictly.
>
> Baseline is `origin/master` (`e9e0c64`, `45/45` unit, `120/120` golden, `35/35` diff parity). Execute one ticket at a time in order:
> 1. Fix modular `.call` `inout` Havoc + `callee_old_env`/`callee_post_env` separation (`S31`, `S32`).
> 2. Restore `.arith_overflow` and `INT_MIN / -1` obligations in `BitVec` mode + clean-slate `assert(...) by(bv);` (`S33`).
> 3. Enforce `E_SINK_BORROWED_PARAM` and mutable-slice `E_MUT_ALIAS`; upgrade `JigDynArena` with dynamic `2x` growth, `withCapacity`, and `UINT32_MAX` slot retirement (`S37`, `S38`).
> 4. Fix width-exact `i8..u64` checked arithmetic, unsigned `/ 0` traps, real `mono_mod.error_tags` IDs, and module `const` lowering in `c11.zig`/`qbe.zig`/`tir_lower.zig` (`S39`, `S40`).
> 5. Add columnar `SymArenaVals` slices/arrays (`isize::MAX` default len), recursive `VcLvalue` (`s.data[i] = v`, `a.b.c = v`), loop `old(...)`, loop `break`/`continue`, quantifier-free `struct invariant` (locked in `spec_lock.zig`), deterministic `:rlimit`, COI pruning, persistent `Z3Session` pipe, `.jig-cache/vc/` SHA-256 cache, and `model_parser.zig` Havoc/aggregate grouping fixes (`S34`–`S36`).
>
> **Non-negotiable rules**: Zero `forall` in `src/smt/vcgen.zig`. Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S30*`, or `examples/frame_decoder.lock.json`. Never weaken a contract to bypass Z3. Never use dummy `"0"`/`"true"` SMT fallbacks. Only regenerate `stdlib/*.lock.json` when strengthening specs (`old(...)`).
>
> Stop at the end of Wave 9 and report exact outputs of all Wave 9 acceptance commands in §7.1, plus `S31`–`S40` results and `git log -n 1`.

### Wave 10 Kick-Off Prompt (M31–M32: ExVerus Triage, Vacuity Gate, Fulminate/Bennet & Native MCP)
> Execute **Wave 10 (`T31.1`–`T32.4`)** from `docs/playbooks/WAVE9_12_EXECUTION_PLAYBOOK.md` following `docs/specs/13_neurosymbolic_repair_contract_testing_and_mcp.md` strictly.
>
> Implement:
> 1. `src/smt/triage.zig`: real `k = 3` Havoc-free BMC reachability triage emitting `triage: { verdict, action_hint, bmc_depth, bmc_status, unconstrained_modifies, blamed_clause_span }` (`S41`).
> 2. Unsat-core precondition vacuity gate (`E_SMT_VACUOUS_SPEC`) + `W_VACUOUS_ENSURES`, full `context_slice.dependencies`, Laurel `jig/get_repair_sketch` AST placeholders, and spec-locked `example(...)` / `reject_example(...)` (`Post2Exe`) (`S42`).
> 3. `src/contract_instr.zig`: TIR-level `--check-contracts` full-stack runtime contract checking (enabled by default in `jig test`) (`S43`).
> 4. Bennet interval-narrowed structured (`[]T`, `[N]T`, `struct`, `enum`, `?T`, `Err!T`) & stateful `inout` sequence fuzzing + structured `--replay-ce` in `src/test_runner.zig` (`S44`) — zero skipped functions in `stdlib/{byte_cursor,fixed_vec,ring_buf,arena_list}.jig`.
> 5. Fix transitive BFS `Session.invalidateDownstream` and multi-module daemon `jig/build`; add native MCP stdio server `src/mcp/server.zig` (`jig serve --mcp`) and zero-disk-write `jig/try_candidates` (`S45`) + `tools/test_mcp.py`.
>
> **Anti-fake rules**: `triage` must run an actual Z3 BMC query (never string-match error codes). `jig serve --mcp` must invoke the real shared `Session`, `Sema`, `vc_cache`, and `Z3Session`. Keep `docs/agent_protocol.json` valid JSON and synced with live emitted diagnostics.
>
> Stop at the end of Wave 10 and report exact outputs of all Wave 10 acceptance commands in §7.2, plus `S41`–`S45` results.

### Wave 11 Kick-Off Prompt (M33–M34: Generics, Liskov Interfaces, Hylo Projections & Linear Capabilities)
> Execute **Wave 11 (`T33.1`–`T34.4`)** from `docs/playbooks/WAVE9_12_EXECUTION_PLAYBOOK.md` following `docs/specs/14_generics_projections_and_linear_capabilities.md` strictly.
>
> Implement:
> 1. Parameterized generic `struct`/`enum` with const generics `const N: usize`, type instantiations & struct literals (`FixedVec(u8, 64)`), call-site type inference, full multi-param `generic_params` in summaries/locks, and recursive `substituteTypeWithPool` in `src/mono.zig`.
> 2. `Self` + `requires`/`ensures` behavioral contracts on `interface` methods, full param conformance checking, `T.method(...)` rewriting in `mono.zig`, and Z3-verified Liskov behavioral subtyping (`E_IFACE_CONTRACT_WEAKENED`, `S46`). Upgrade `stdlib/fixed_vec.jig` and `stdlib/ring_buf.jig` to generic `FixedVec(T, N)` / `RingBuf(T, N)` (keeping `*16` aliases).
> 3. Hylo-style lexically scoped `project fn ... -> [inout] Elem { ... yield place; [epilogue] }` + `with (inout x = proj(...))` lowered to `tir.Place` + post-`yield` invariant checks (zero `'a` lifetimes!), stack-local slice view structs (blocking escape to `Arena`/globals/`inout`), and parameter-tied slice returns `@borrows(s)` (`S47`).
> 4. `linear struct` non-droppable resource tokens (`E_UNCONSUMED_LINEAR_VALUE`), lexical LIFO `defer` / error-path `errdefer` across `tir_lower.zig` and `vcgen.zig` (`S48`), package-namespaced `module_id` (`<pkg>::<rel_path>`), transitive `jig.toml` DAGs, `[policy] forbid_unsafe = true` enforcement, and zero-arg workspace commands.
>
> Stop at the end of Wave 11 and report exact outputs of all Wave 11 acceptance commands in §7.3, plus `S46`–`S48` results.

### Wave 12 Kick-Off Prompt (M35–M36: Exact Toolchain, Verified Net Stdlib & Live TCP `resp_kv` v3.0)
> Execute **Wave 12 (`T35.1`–`T36.4`)** from `docs/playbooks/WAVE9_12_EXECUTION_PLAYBOOK.md` following `docs/specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md` strictly.
>
> Implement:
> 1. Native `f32`/`f64` (QBE `s`/`d`) and `i128`/`u128` lowering + `#line` (C11) / `.file`/`.loc` DWARF (`qbe --debug`) and `(file, line)` panic diagnostics.
> 2. Bundle `runtime/jig_os.c` via `@embedFile` (zero `cwd` coupling), add standard `runtime/jig_ffi.h` slice ABI, and add `--target=native|x86_64-linux|aarch64-linux|riscv64-linux|wasm32-wasi|freestanding-c11`.
> 3. Implement real `LLVM-18` backend in `src/backend/llvm.zig` (plus optional `--fuzz-coverage` SanitizerCoverage) strictly behind `-Denable-llvm=true`. If `llvm-18-dev` is absent, keep `-Denable-llvm=true` honestly gated with zero fake/mocked LLVM output and verify default `zig build` has zero LLVM dependency.
> 4. Add Z3-verified `stdlib/wire.jig` (`traversal_budget`), `stdlib/utf8.jig`, columnar-verified FNV-1a open-addressed `stdlib/hash_map.jig` (`S49`), POSIX TCP/poll shims in `runtime/jig_os.c`, and linear `stdlib/net.jig` (`TcpListener`, `TcpStream`, `caps(io.net)`, rejected under `--forbid-unsafe`).
> 5. Upgrade `examples/resp_kv/` to the 5-module FCIS TCP server (`protocol`, `store`, `router`, `server`, `main`) with full signed RESP2, real FNV-1a collision-probing `[64]?Handle(KvEntry)` store, `--stdio-demo` (3-backend parity), and `--listen 127.0.0.1:<port> [--max-requests=N]`. Upgrade `tools/test_resp_kv.py` with live Python `socket` tests (incl. hash collisions, negative `INCR`, pipelining, malformed frames, 0 leaked PIDs/FDs) and land `S50`.
>
> Stop at the end of Wave 12 and report exact outputs of all v3.0 master acceptance commands in §7.4, plus `S31`–`S50` results and final `README.md` update.

---

## 2. Wave 9 — Soundness Closure, Columnar Aggregate SMT & Fast Cached Z3 (M29–M30)

### Milestone M29: Sound Modular `inout` VCGen, Exact BitVec/Native Arithmetic & Borrow/Arena Hardening

#### `T29.1` — Sound Modular `inout` Call Havoc & `old_env` Separation `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §1
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `stdlib/byte_cursor.jig`, `stdlib/byte_cursor.lock.json`, `stdlib/fixed_vec.jig`, `stdlib/fixed_vec.lock.json`
- **Checklist**:
  - Add `VcLvalueStep`, `VcLvalue`, and `inout_targets: []const ?VcLvalue` on `VcExpr.call`.
  - Split `callee_old_env` / `callee_post_env` in `VcGenerator.evalExpr(.call)`; Havoc every `.inout` arg (merging under branch `pc`) for both contracted and unknown callees.
  - Add `target.root` of every `inout_targets[i]` to `collectModifiedInExpr` for `while`-loop Havoc soundness.
  - Populate `inout_targets` in `tir_bridge.zig` for local, method, and cross-module `ModuleInterfaceSummary` calls.
  - Strengthen `stdlib/byte_cursor.jig` and `stdlib/fixed_vec.jig` postconditions to assert exact `old(pos)` / `old(v.len)` relationships; regenerate only those two `.lock.json` files.
- **Tests**: Add `S31_inout_call_old_vacuity.jig` and `S32_inout_call_in_loop_havoc.jig` + positive `verify-pass/inout_call_old_ok.jig`.
- **Done**: `zig build test` passes; `S31` and `S32` refute cleanly (no vacuous `unsat`!); `byte_cursor` and `fixed_vec` pass Z3 `--lock-specs`.

#### `T29.2` — BitVec-Mode Checked Overflow Obligations & Clean-Slate `assert(...) by(bv);` `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §2
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/ast.zig`, `src/parser.zig`
- **Checklist**:
  - In `VcGenerator.evalBinary` (`operand_bv != null`), emit `2N`-bit `sign_extend`/`zero_extend` `.arith_overflow` obligations for checked `.add`, `.sub`, `.mul` (keeping `+%`/`-%`/`*%` wrapping) and `INT_MIN / -1` obligations for signed `.div`/`.mod`.
  - Parse `assert(<expr>) by(bv);` (`prover_hint: enum { default, bv }`).
  - Keep functions with `by(bv)` goals in `QF_AUFLIA` and spin off an isolated `QF_BV` sub-query containing only `free_vars(expr)` declarations and pure scalar bounds/facts.
- **Tests**: Add `S33_bv_mode_checked_add_overflow.jig` + positive `verify-pass/assert_by_bv_ok.jig` mixing slices and bitmasks without escalating the whole function to `BitVec`.
- **Done**: `S33` emits `E_SMT_ARITH_OVERFLOW`; positive test verifies in `QF_AUFLIA` + isolated `QF_BV` sub-query.

#### `T29.3` — Borrow/Linearity Hardening & Dynamic `JigDynArena` with `UINT32_MAX` Retirement `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §4.1–§4.2
- **Files**: `src/tir.zig`, `src/borrow_check.zig`, `stdlib/arena.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `examples/resp_kv/store.jig`, `examples/resp_kv/store.lock.json`, `docs/agent_protocol.json`, `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`
- **Checklist**:
  - Reject returning with any `.in` or `.inout` parameter moved/sunk in `tir.checkSinkLinearity` (`E_SINK_BORROWED_PARAM`); register error code in `docs/agent_protocol.json`.
  - Update `examples/resp_kv/store.jig` `store_arena_deinit` to `sink arena: Arena(KvEntry)` and update `store.lock.json`.
  - Mark any mutable `[]T` (`!is_const`) argument exclusive in `tir.findCallBorrowConflict` (`E_MUT_ALIAS`).
  - Upgrade `JigDynArena` (`c11.zig`, `qbe.zig`) to dynamic `2x` `realloc` growth (removing 64-slot limit) and wire `Arena(T).withCapacity(n)`.
  - Retire slots permanently when `gens[idx] == UINT32_MAX` on `remove` in `stdlib/arena.zig`, `c11.zig`, and `qbe.zig`.
- **Tests**: Add `S37_sink_inout_param_rejected.jig`, `S38_mut_slice_in_alias.jig`, and a runtime test inserting 100 live elements into `Arena(i64)` (`> 64`) + unit test simulating `generation == maxInt(u32)` retirement.
- **Done**: `S37`, `S38`, and 100-element `Arena` test pass across `zig`, `c11`, and `qbe`.

#### `T29.4` — Width-Exact `i8..u64` Arithmetic, Unsigned `/ 0` Traps, Real `error.Tag` IDs & Module `const` Lowering `[HELIUM-IMPL]`
- **Spec**: `docs/specs/12` §4.3
- **Files**: `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/tir_lower.zig`, `src/mono.zig`
- **Checklist**:
  - Emit width-exact `jig_m_{add,sub,mul,div,mod}_{i,u}{8,16,32,64}` helpers trapping on narrow overflows, `u64` overflow, signed `INT_MIN / -1`, and unsigned `/ 0` or `% 0` (exit `134`).
  - Emit exact `1..K` `error.Tag` IDs from `mono_mod.error_tags` (no hardcoded `1`).
  - Resolve local and imported module-level `const` identifiers in `src/tir_lower.zig:308-315` to their true scalar/string values (no `.const_str = id.name` fallback).
- **Tests**: Add `S39_u8_overflow_trap_parity.jig` (tests `u8` `200 + 100` trap + unsigned `/ 0` trap across `zig`/`c11`/`qbe`) and `S40_error_tags_and_const_parity.jig` (distinct `catch |e|` error tags + module-level `const` arithmetic).
- **Done**: `diff_backends.py --backends=zig,c11,qbe` passes 100% including `S39` and `S40`.

### Milestone M30: Columnar Aggregate Slice SMT, Nested Lvalues, `struct invariant` & Persistent Cached Z3

#### `T30.1` — Columnar Aggregate Slices/Arrays (`SymArenaVals` Reuse) & `isize::MAX` Bound `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §3.1
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**:
  - Add `elem_ty: ?*const VcType` on `SmtSort.slice_sort` and `col_vals: ?*SymArenaVals` on `SymVal.slice`.
  - Lower `[N]?Handle(T)`, `[N]Struct`, `[]Enum`, and `[]bool` literals, reads, writes, subslices, and `mergeSymValIte` via columnar `SymArenaVals` (zero `elem_read` havoc, zero `arr_havoc`, zero `forall`).
  - Implement finite fixed-len `.slice` and `.handle_val` equality in `evalSymEq`.
  - Tighten default `slice.len <= 9223372036854775807` (`isize::MAX`) in `declareSymVal`.
- **Tests**: Add `S34_aggregate_array_handle_bug.jig` (write `h1` to `slots[0]`, overwrite with `null`, unwrap `slots[0].?` -> `E_SMT_NULL_DEREF`!) + positive `verify-pass/columnar_slots_ok.jig`.
- **Done**: `rg -n "forall" src/smt/vcgen.zig` returns `0`; `S34` refutes with exact counterexample.

#### `T30.2` — Recursive `VcLvalue`, Loop `old(...)` & Loop `break`/`continue` `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §3.2–§3.3
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/sema.zig`
- **Checklist**:
  - Add `VcStmt.lvalue_assign` and recursive `updateSymValAt` supporting `s.data[i] = v`, `a.b.c = v`, `arr[i].f = v`, `a.b[i].c[j] = v`.
  - Enable `allow_old = true` for `while (...) invariant ...;` in `sema.zig`.
  - Remove `break_stmt`/`continue_stmt` rejections in `tir_bridge.zig`; implement `LoopExitFrame` checking invariants on every `continue` and merging all `break` states with normal exit.
- **Tests**: Add `S35_loop_break_postcond_bug.jig` (early `break` violating postcondition) + positive `verify-pass/nested_lvalue_break_ok.jig`.
- **Done**: `S35` refutes; positive test verifies cleanly with zero array-copy workarounds.

#### `T30.3` — Quantifier-Free `struct invariant` Clauses & Full Layout `spec-lock` `[NEON-ARCH]`
- **Spec**: `docs/specs/12` §3.4
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/interface_summary.zig`, `src/spec_lock.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Parse `invariant <expr>;` on `struct` declarations; check purity & quantifier-freedom.
  - Assume `struct invariant` on `in`/`inout` entry and post-call states; assert `E_SMT_STRUCT_INVARIANT_FAILED` on `struct_lit`, return, and `inout` exit (and loop-header preservation).
  - Serialize into `StructSummary` (`interface_hash`) and extend `spec_lock.zig` to cover `generic_params`, public `struct`, `enum`, `error_set`, and `interface` layouts (backward-compatible with legacy `examples/frame_decoder.lock.json`).
- **Tests**: Add `S36_struct_invariant_broken_on_exit.jig` + positive `verify-pass/struct_invariant_ring_ok.jig`.
- **Done**: `S36` emits `E_SMT_STRUCT_INVARIANT_FAILED`; tampering a locked `struct` field or `invariant` triggers `E_SPEC_LOCK_MISMATCH`.

#### `T30.4` — Deterministic `:rlimit`, COI Pruning, Persistent `Z3Session`, Per-VC Cache & Model Unmangler `[HELIUM-IMPL]`
- **Spec**: `docs/specs/12` §5
- **Files**: `src/smt/z3_pipe.zig` *(new)*, `src/smt/vcgen.zig`, `src/smt/model_parser.zig`, `src/driver/session.zig`, `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`
- **Checklist**:
  - Emit `:rlimit` (default `5000000`, CLI `--rlimit=<N>`), `:smt.random_seed 0`, and narrow `QF_AUFLIA`/`QF_ABV` logic.
  - Implement backward Cone-of-Influence pruning + deterministic ordering in `emitObligation`.
  - Implement persistent `(push 1)/(pop 1)` `Z3Session` pipe with clean `wait()` shutdown and 1-retry respawn.
  - Add `.jig-cache/vc/<ab>/<sha256>.json` + `Session.vc_cache` (CLI `--no-vc-cache`), fixing `CachedVerifyResult` to store all diagnostics per function.
  - Fix `model_parser.zig:227` (`indexOf("__havoc_")` -> `loop_state`) and group `__some`/`__etag`/`__tag`/`__alive` fields.
- **Tests**: Unit tests for COI pruning dropping unrelated declarations, cache hit/miss parity, `Z3Session` zero stray PIDs, and `model_parser` `loop_state` JSON grouping.
- **Done**: Warm `jig verify stdlib/ring_buf.jig` hits cache in `< 25 ms`; `stress_daemon.py` passes with `< 5 MB` RSS drift and `0` stray PIDs.

---

## 3. Wave 10 — Neurosymbolic Repair, Contract Testing & Native MCP (M31–M32)

### Milestone M31: ExVerus Triage, Vacuity Gate, Laurel Sketches & `@example` (`Post2Exe`)

#### `T31.1` — ExVerus `k = 3` BMC Counterexample Triage `[NEON-ARCH]`
- **Spec**: `docs/specs/13` §1
- **Files**: `src/smt/triage.zig` *(new)*, `src/smt/vcgen.zig`, `src/diag.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Implement real `k = 3` unrolled Havoc-free BMC query against `Z3Session` (`:rlimit 1000000`).
  - Classify failed obligations into `"true_bug"`, `"non_inductive_invariant"`, `"weak_callee_contract"`, or `"unknown"`, populating `action_hint`, `unconstrained_modifies`, and `blamed_clause_span` on `Diagnostic.triage`.
- **Tests**: Add `S41_triage_non_inductive_vs_true_bug.jig` (two functions: one real loop bug -> `"true_bug"`, one valid loop missing `invariant acc >= 0` -> `"non_inductive_invariant"` listing `"acc"` in `unconstrained_modifies`).
- **Done**: Both verdicts verified live from actual Z3 BMC queries.

#### `T31.2` — Unsat-Core Vacuity Gate (`E_SMT_VACUOUS_SPEC` / `W_VACUOUS_ENSURES`) `[NEON-ARCH]`
- **Spec**: `docs/specs/13` §2.1
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/main.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Label preconditions `:named req_i` with `:produce-unsat-cores true`; check entry satisfiability (`requires ∧ struct_invariants`) and emit `E_SMT_VACUOUS_SPEC` with conflicting `req_i` spans in `conflict_chain` if `unsat`.
  - Emit `W_VACUOUS_ENSURES` (error under `--strict-specs`) when a non-`void` function's `ensures` mentions neither `result` nor any modified `inout` param.
- **Tests**: Add `S42_vacuous_contradictory_requires.jig` (e.g., `requires x > 10; requires x < 5;` proving `ensures result == 999` -> MUST fail with `E_SMT_VACUOUS_SPEC`!).
- **Done**: `S42` fails with `E_SMT_VACUOUS_SPEC` and non-empty `conflict_chain`.

#### `T31.3` — Full `context_slice.dependencies`, Laurel Repair Sketches & `@example` (`Post2Exe`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/13` §2.2–§2.3
- **Files**: `src/diag.zig`, `src/agent/server.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/spec_lock.zig`, `src/test_runner.zig`, `src/main.zig`
- **Checklist**:
  - Populate `Diagnostic.context_slice.dependencies` with full canonical signatures, `requires`/`ensures`, and referenced `struct`/`enum` headers.
  - Add `--repair-sketch` CLI flag and `jig/get_repair_sketch` daemon RPC emitting `/* @JIG_REPAIR_HERE: kind=..., unconstrained=[...], counterexample=... */` without mutating disk.
  - Parse and lock `example(args) == expected;` and `reject_example(args);` clauses on `spec fn`; execute them in `jig test` against both `impl fn` and compiled `ensures` predicates.
- **Tests**: Positive `example` test + negative test where an under-constrained/wrong `impl fn` fails `example(...)` in `jig test` (`RC=1`) and altering `example(...)` triggers `E_SPEC_LOCK_MISMATCH`.
- **Done**: `zig build test` and `test_agent_daemon.py` pass with non-empty `dependencies` assertions.

#### `T31.4` — CN/Fulminate `--check-contracts` Full-Stack Runtime Instrumentation `[NEON-ARCH]`
- **Spec**: `docs/specs/13` §3.1
- **Files**: `src/contract_instr.zig` *(new)*, `src/main.zig`, `src/test_runner.zig`
- **Checklist**:
  - Instrument `MonoTirModule` (when `--check-contracts` is passed, default-on in `jig test`) to check `requires`, `struct invariant`, generalized `old(<expr>)` entry snapshots, loop `invariant`, and `ensures` across every call frame.
- **Tests**: Add `S43_fulminate_catches_helper_postcond.jig` (entry `test` calls internal helper whose buggy `ensures` fails at runtime even when top-level test doesn't assert it directly).
- **Done**: `jig test` and `jig run --check-contracts` both trap with exact contract violation message (`RC != 0`).

### Milestone M32: Bennet Structured/Stateful Fuzzing, Daemon Fixes & Native MCP Server

#### `T32.1` — Bennet Interval-Narrowed Structured & Stateful Fuzzing + Structured `--replay-ce` `[NEON-ARCH]`
- **Spec**: `docs/specs/13` §3.2
- **Files**: `src/test_runner.zig`
- **Checklist**:
  - Add precondition inequality interval extractor (topologically ordering `len` before indices/subslice bounds).
  - Add SplitMix64 generators for `[]T`/`[]const T`, `[N]T`, `struct` (respecting `struct invariant`), `enum`, `?T`, and `Err!T`.
  - Add stateful `inout` sequence fuzzing (`init` + `1..16` ops with live + stale handle ring).
  - Replace naive `rewriteContractText` with real `MonoTirModule` + `contract_instr.zig` harness generation; support multi-module imports and structured `--replay-ce` models (incl. `loop_state` and slices/structs).
- **Tests**: Add `S44_structured_fuzz_catches_slice_bug.jig` (buggy slice/struct invariant missed by scalar fuzzers, caught by `--fuzz=200`).
- **Done**: `jig test --fuzz=200` runs with **0 skipped functions** on `stdlib/byte_cursor.jig`, `fixed_vec.jig`, `ring_buf.jig`, and `arena_list.jig`.

#### `T32.2` — Transitive `Session.invalidateDownstream` & Multi-Module Daemon `jig/build` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/13` §4.1
- **Files**: `src/driver/session.zig`, `src/agent/server.zig`, `tools/test_agent_daemon.py`
- **Checklist**:
  - Fix `Session.invalidateDownstream` (`session.zig:257-264`) to traverse transitive `reverse_deps` via visited-set BFS.
  - Fix `jig/build` (`agent/server.zig:473-483`) to call `mono.monomorphizeModules` across the full import DAG.
  - Remove hardcoded `"__module__"` cache key in favor of per-VC `Session.vc_cache`.
- **Tests**: Add daemon E2E tests for 3-level `A -> B -> C` transitive invalidation and multi-module `jig/build`.
- **Done**: `python3 tools/test_agent_daemon.py` exits `0`.

#### `T32.3` — Native Model Context Protocol Stdio Server (`jig serve --mcp`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/13` §4.2
- **Files**: `src/mcp/server.zig` *(new)*, `src/main.zig`
- **Checklist**:
  - Implement MCP JSON-RPC 2.0 (`initialize`, `notifications/initialized`, `ping`, `resources/list`, `resources/read`, `tools/list`, `tools/call`) exposing all 8 tools (`jig_check`, `jig_verify`, `jig_test`, `jig_get_spec`, `jig_get_repair_sketch`, `jig_patch_impl`, `jig_try_candidates`, `jig_pkg_verify`).
  - Use two-tier GPA + scratch `ArenaAllocator` reset via `.reset(.retain_capacity)` and workspace root jail (`-32001`).
- **Done**: Clean compile and handshake verified by `tools/test_mcp.py`.

#### `T32.4` — Parallel In-Memory `jig/try_candidates` ("Treefinement") & `tools/test_mcp.py` `[NEON-ARCH]`
- **Spec**: `docs/specs/13` §4.3
- **Files**: `src/agent/server.zig`, `src/mcp/server.zig`, `tools/test_mcp.py` *(new)*
- **Checklist**:
  - Implement `jig/try_candidates` (cap `K <= 8`, zero disk writes unless `apply_best: true` on `ok == true` + matching `expected_spec_hash`, rejecting spec tampering with `E_SPEC_LOCK_MISMATCH`).
  - Write `tools/test_mcp.py` testing MCP lifecycle, all 8 tools, path traversal block, `try_candidates` ranking (1 bad + 1 non-inductive + 1 passing candidate), zero stray PIDs, and clean exit (`rc=0`).
- **Tests**: Add `S45_mcp_spec_tamper_blocked.jig` (verifying `jig_patch_impl` and `jig_try_candidates` refuse to alter `spec fn`!).
- **Done**: `python3 tools/test_mcp.py` exits `0`.

---

## 4. Wave 11 — Generics, Liskov Interfaces, Hylo Projections & Linearity (M33–M34)

### Milestone M33: Parameterized Generic `struct`/`enum`, Const Generics & `Self` Liskov Interfaces

#### `T33.1` — Generic `struct`/`enum` & Const Generics `const N: usize` `[NEON-ARCH]`
- **Spec**: `docs/specs/14` §1.2
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/types.zig`, `src/sema.zig`, `src/interface_summary.zig`, `src/spec_lock.zig`, `src/mono.zig`
- **Checklist**:
  - Parse `GenericParamList` on `struct`/`enum`, type instantiations `Foo(u8, 32)`, and struct literals `Foo(u8, 32) { ... }`.
  - Add `const_args: []const u64` to `TypePool` struct/enum interning; add call-site generic inference.
  - Preserve full `generic_params` across `interface_summary.zig`, `spec_lock.zig`, and `Sema.checkSpecImplMatch`; make `mono.substituteTypeWithPool` recurse into all composite types and `const N` array lengths.
- **Tests**: Unit + pass tests for `FixedVec(u8, 32)`, `Maybe(i64)`, multi-param cross-module generics, and inferred call sites.
- **Done**: `zig build test` and `diff_backends.py --backends=zig,c11,qbe` pass.

#### `T33.2` — `Self` + Behavioral Contracts on `interface`, `T.method` Monomorphization & Liskov Subtyping `[NEON-ARCH]`
- **Spec**: `docs/specs/14` §1.3
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/mono.zig`, `src/smt/tir_bridge.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Support `Self` and `requires`/`ensures` on `interface` methods.
  - Check full param modes/types/caps conformance; record `T.method(...)` in `call_targets` and rewrite in `mono.zig`.
  - Verify Liskov contravariant `requires` and covariant `ensures` via Z3 (`E_IFACE_CONTRACT_WEAKENED`).
- **Tests**: Add `S46_interface_liskov_weakened.jig` + positive `pass/25_generic_self_iface_dispatch.jig`.
- **Done**: `S46` emits `E_IFACE_CONTRACT_WEAKENED`; `25_generic_self_iface_dispatch.jig` matches across `zig`/`c11`/`qbe`.

#### `T33.3` — Upgrade `stdlib/fixed_vec.jig` & `stdlib/ring_buf.jig` to Generic `(T, N)` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/14` §1.2
- **Files**: `stdlib/fixed_vec.jig`, `stdlib/fixed_vec.lock.json`, `stdlib/ring_buf.jig`, `stdlib/ring_buf.lock.json`
- **Checklist**: Parameterize `FixedVec(T, const N: usize)` and `RingBuf(T, const N: usize)` with `struct invariant`; keep `FixedVec16` and `RingBuf16` aliases for existing callers; regenerate locks.
- **Done**: Both pass `jig verify --forbid-unsafe --lock-specs` and existing `24_S27` keeps passing untouched.

#### `T33.4` — Hylo-Style `project`/`yield`, Local Slice View Structs & Parameter-Tied Returns `[NEON-ARCH]`
- **Spec**: `docs/specs/14` §2
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/borrow_check.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**:
  - Parse and lower `project fn ... -> [inout] Elem { ... yield place; [epilogue] }` + `with (inout x = proj(...)) { ... }` (enforcing source lock + post-`yield` invariant restore on every exit).
  - Allow stack-local slice view structs while keeping `E_REF_ESCAPE_FIELD` on escaping destinations.
  - Support `@borrows(param)` slice returns propagating caller origin taint.
- **Tests**: Add `S47_project_alias_and_escape.jig` (rejecting touching source inside `with` via `E_MUT_ALIAS` and rejecting returning local-backed slice via `E_REF_ESCAPE_RETURN`) + positive `pass/26_hylo_project_and_borrows.jig`.
- **Done**: `S47` rejects cleanly; `26_hylo_project_and_borrows.jig` passes Z3 and 3-backend parity.

### Milestone M34: `linear struct`, `defer`/`errdefer` & Transitive Namespaced Workspaces

#### `T34.1` — `linear struct` Non-Droppable Resource Tokens (`E_UNCONSUMED_LINEAR_VALUE`) `[NEON-ARCH]`
- **Spec**: `docs/specs/14` §3.1
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/types.zig`, `src/sema.zig`, `src/tir.zig`, `src/borrow_check.zig`, `docs/agent_protocol.json`
- **Checklist**: Add `is_linear: bool` on `TypeInfo.struct_type`; forbid embedding linear fields inside non-linear structs; enforce exactly-once consumption on all CFG return/unwind/overwrite paths (`E_UNCONSUMED_LINEAR_VALUE`).
- **Tests**: Positive consume + negative leak on normal exit and on `try` error exit.
- **Done**: `zig build test` and golden checks pass.

#### `T34.2` — Lexical LIFO `defer` & Error-Path `errdefer` `[NEON-ARCH]`
- **Spec**: `docs/specs/14` §3.2
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/smt/tir_bridge.zig`, `src/smt/vcgen.zig`
- **Checklist**: Parse and lower `defer` / `errdefer` in LIFO order across normal fallthrough, `break`, `continue`, `return`, and `try` early exits; trace linear consumption and VCGen postconditions through deferred blocks.
- **Tests**: Add `S48_linear_leak_without_errdefer.jig` (`E_UNCONSUMED_LINEAR_VALUE` on `try` error exit) + positive `pass/27_defer_errdefer_order.jig` printing exact LIFO execution trace across `zig`/`c11`/`qbe`.
- **Done**: `S48` fails compile-time; `27_defer_errdefer_order.jig` matches across all 3 backends.

#### `T34.3` — Package-Namespaced `module_id`, Transitive `jig.toml` DAGs & Policy Enforcement `[HELIUM-IMPL]`
- **Spec**: `docs/specs/14` §3.3
- **Files**: `src/sema.zig`, `src/tir_lower.zig`, `src/mono.zig`, `src/pkg.zig`, `src/loader.zig`, `src/driver/session.zig`, `src/main.zig`
- **Checklist**:
  - Replace stem-only `module_id` with `<pkg>::<rel_path>` and collision-free mangling in `mono.zig`.
  - Support transitive `jig.toml` DAGs (workspace-jailed, cycle-checked), recursive `src/**/*.jig` Merkle locking, real dependency `version`, `[policy] forbid_unsafe = true` propagation, and zero-arg workspace commands (`jig check|verify|build|test`).
- **Tests**: 3-package workspace `app -> {pkg_a, pkg_b}` where both deps define `src/types.jig` (verifying zero symbol collision, `jig.lock` tamper rejection, and `[policy] forbid_unsafe` enforcement).
- **Done**: Workspace test passes on `zig`, `c11`, and `qbe`.

#### `T34.4` — Wave 11 Error Registry Sync & Regression Sweep `[HELIUM-IMPL]`
- **Spec**: `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`
- **Files**: `docs/agent_protocol.json`, `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`, `tools/golden_runner.py`
- **Checklist**: Register `E_IFACE_CONTRACT_WEAKENED`, `E_UNCONSUMED_LINEAR_VALUE`, `E_SMT_STRUCT_INVARIANT_FAILED`, `E_SMT_VACUOUS_SPEC`, `W_VACUOUS_ENSURES`, `E_SINK_BORROWED_PARAM`; wire `S31`–`S48` into `golden_runner.py`.
- **Done**: All Wave 11 gates green.

---

## 5. Wave 12 — Exact Toolchain, Verified Net Stdlib & Live TCP `resp_kv` v3.0 (M35–M36)

### Milestone M35: Complete Native Toolchain (`f32`/`f64`/`i128`, DWARF/`#line`, Embedded RT, `--target`/WASI & `LLVM-18`)

#### `T35.1` — Native `f32`/`f64` & `i128`/`u128` Codegen + `#line`/DWARF Source Panic Locations `[NEON-ARCH]`
- **Spec**: `docs/specs/15` §1.1–§1.2
- **Files**: `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/mono.zig`, `src/codegen.zig`
- **Checklist**: Implement IEEE-754 `f32`/`f64` (QBE `s`/`d`) and `i128`/`u128` (`__int128` / QBE 16B helper ops) plus `--debug` `#line` / `.file`/`.loc` DWARF directives and `jig_m_panic_at(msg, file, line)`.
- **Tests**: New `pass/28_floats_and_i128.jig` verified across `zig`/`c11`/`qbe`, plus trap test asserting `.jig` line number appears in panic stderr.
- **Done**: `diff_backends.py --backends=zig,c11,qbe` passes 100%.

#### `T35.2` — `@embedFile` `runtime/jig_os.c`, `runtime/jig_ffi.h` & `--target` Cross-Compilation `[HELIUM-IMPL]`
- **Spec**: `docs/specs/15` §1.3–§1.4
- **Files**: `runtime/jig_ffi.h` *(new)*, `runtime/jig_os.c`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/mono.zig`, `src/main.zig`
- **Checklist**: Bundle `runtime/jig_os.c` with `@embedFile` (zero `cwd` coupling); adopt standard `JigConstSliceU8`/`JigSliceU8` C ABI and exact QBE `extern fn` arg widths; add `--target=native|x86_64-linux|aarch64-linux|riscv64-linux|wasm32-wasi|freestanding-c11`.
- **Tests**: Run `jig run stdlib/clock.jig` from `/tmp`; compile `--target=freestanding-c11` output with `cc -std=c11 -ffreestanding -nostdlib -c`; verify `--target=wasm32-wasi` emits valid 32-bit pointer layout C11 (and links if `wasi-sdk`/`zig cc` target succeeds).
- **Done**: Zero `cwd` failures; freestanding compiles cleanly with `-Wall -Wextra -Werror`.

#### `T35.3` — Real `LLVM-18` Backend & Optional `--fuzz-coverage` Hook `[NEON-ARCH]`
- **Spec**: `docs/specs/15` §1.5
- **Files**: `src/backend/llvm.zig`, `build.zig`, `src/main.zig`
- **Checklist**: Under `-Denable-llvm=true`, implement real LLVM-C 18 emission, `llvm.{s,u}{add,sub,mul}.with.overflow`, `LLVMVerifyModule`, `default<O2>`, object emission + `cc` link, and optional `--fuzz-coverage` SanitizerCoverage callbacks. Keep default `zig build` 100% LLVM-free with zero fake/mocked output.
- **Done**: If `llvm-18-dev` is installed, `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` exits `0`; otherwise confirm `-Denable-llvm=true` fails/gates cleanly with honest diagnostic and zero mocked code.

#### `T35.4` — Verified `stdlib/wire.jig`, `stdlib/utf8.jig` & Columnar `stdlib/hash_map.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/15` §2.1–§2.3
- **Files**: `stdlib/wire.jig` *(new)*, `stdlib/utf8.jig` *(new)*, `stdlib/hash_map.jig` *(new)*, corresponding `.lock.json`
- **Checklist**: Implement `traversal_budget` wire combinators (incl. signed `i64` decimal parsing), RFC 3629 UTF-8 validator, and FNV-1a open-addressed `[64]?Handle(MapEntry)` collision-probing `HashMap64`.
- **Tests**: Add `S49_wire_amplification_budget.jig` (verifying `WireErr.BudgetExceeded` blocks over-budget reads); verify all 3 stdlib modules with `--forbid-unsafe --lock-specs` (`0` refuted) and `jig test --fuzz=200`.
- **Done**: `S49` and all 3 stdlib modules pass Z3 + native tests.

### Milestone M36: Linear `stdlib/net.jig` & Live Networked Flagship `examples/resp_kv/` v3.0

#### `T36.1` — Audited POSIX TCP/Poll Shims & Linear `stdlib/net.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/15` §2.4
- **Files**: `runtime/jig_os.c`, `stdlib/net.jig` *(new)*, `stdlib/net.lock.json`
- **Checklist**: Implement `jig_os_tcp_{listen,accept,read,write_all,close,port}` (`#ifdef __unix__`, `poll()`, `MSG_NOSIGNAL`/`EINTR` handling); wrap in `linear struct TcpListener` / `TcpStream` under `caps(io.net)`.
- **Tests**: Confirm `jig check stdlib/net.jig` exits `0`, `--forbid-unsafe` exits `1`, and omitting `tcp_close` fails with `E_UNCONSUMED_LINEAR_VALUE`.
- **Done**: `zig build test` and cap/linearity checks pass.

#### `T36.2` — Upgrade `examples/resp_kv/{protocol,store,router}.jig` to Full RESP2 & Hashed Store `[HELIUM-IMPL]`
- **Spec**: `docs/specs/15` §3
- **Files**: `examples/resp_kv/protocol.jig`, `store.jig`, `router.jig`, `*.lock.json`
- **Checklist**: Support `PING`, `ECHO`, `SET`, `GET`, `DEL`, `INCR`, `DECR`, `EXISTS` + signed `i64` decimal parsing via `std/wire`; back `store.jig` by real FNV-1a open-addressed `[64]?Handle(KvEntry)` + inline `[32]u8` keys & collision probing; regenerate `.lock.json`.
- **Done**: All 3 core modules pass `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous warnings.

#### `T36.3` — Add `examples/resp_kv/server.jig` & Dual-Mode `main.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/15` §3
- **Files**: `examples/resp_kv/server.jig` *(new)*, `examples/resp_kv/main.jig`, `examples/resp_kv/jig.toml`
- **Checklist**: Implement imperative TCP shell using `linear struct TcpListener`/`TcpStream` + `defer tcp_close(...)`; support `--stdio-demo` and `--listen <ip>:<port> [--max-requests=N]`.
- **Done**: Builds cleanly on `c11` and `qbe`; `--stdio-demo` matches across `zig`, `c11`, and `qbe`.

#### `T36.4` — Live Socket `tools/test_resp_kv.py`, Full `S31`–`S50` Sweep & v3.0 Release Gate `[HELIUM-IMPL]`
- **Spec**: `docs/specs/15` §3, §7.4
- **Files**: `tools/test_resp_kv.py`, `README.md`, `tests/golden/soundness/S50_resp_kv_collision_isolation.jig` *(or inside `test_resp_kv.py`)*
- **Checklist**:
  - Run all 7 checks in `tools/test_resp_kv.py` (incl. live `AF_INET` TCP socket session with **deliberately hash-colliding keys**, negative `INCR`/`DECR`, pipelined packet, malformed frame `-ERR` recovery, and `0` stray PIDs).
  - Run full v3.0 master acceptance suite (§7.4), update `README.md` with exact live metrics, confirm clean `git status`, commit and push.
- **Done**: Every v3.0 gate exits `0`.

---

## 6. Adversarial Soundness & Anti-Fake Trap Registry (`S31`–`S50`)

None of these traps (nor prior `S01`–`S30`) may ever be weakened:

| ID | Fixture / Test | Targeted Bug / Anti-Fake Invariant | Expected Result |
| :--- | :--- | :--- | :--- |
| `S31` | `S31_inout_call_old_vacuity.jig` | Callee `ensures x == old(x) + 1`; caller asserts `false` after call | `E_SMT_ASSERT_FAILED` (NOT vacuous pass!) |
| `S32` | `S32_inout_call_in_loop_havoc.jig` | `while` loop calls `mut_x(inout x)` and asserts pre-loop `x == 0` | `E_SMT_POSTCONDITION_FAILED` |
| `S33` | `S33_bv_mode_checked_add_overflow.jig` | Function with `x & 1` also runs checked `y + 1` on unbounded `i64` | `E_SMT_ARITH_OVERFLOW` |
| `S34` | `S34_aggregate_array_handle_bug.jig` | Stores `h1` in `[4]?Handle(Node)`, clears to `null`, unwraps `.?` | `E_SMT_NULL_DEREF` |
| `S35` | `S35_loop_break_postcond_bug.jig` | Loop early `break` exits with state violating `ensures` | `E_SMT_POSTCONDITION_FAILED` |
| `S36` | `S36_struct_invariant_broken_on_exit.jig` | Mutates `inout` `RingBuf16` setting `len = 20` (`> 16`) | `E_SMT_STRUCT_INVARIANT_FAILED` |
| `S37` | `S37_sink_inout_param_rejected.jig` | Calls `arena.deinit()` on `inout arena: Arena(T)` | `E_SINK_BORROWED_PARAM` |
| `S38` | `S38_mut_slice_in_alias.jig` | Calls `swap_both(s, s)` where both params are mutable `in []i64` | `E_MUT_ALIAS` |
| `S39` | `S39_u8_overflow_trap_parity.jig` | Runtime `u8` `200 + 100` & unsigned `x / 0` across `zig`/`c11`/`qbe` | Trap parity (`134` / abort) |
| `S40` | `S40_error_tags_and_const_parity.jig` | Distinct `error.TagA` vs `error.TagB` in `catch |e|` + module `const` math | Output parity across `zig`/`c11`/`qbe` |
| `S41` | `S41_triage_non_inductive_vs_true_bug.jig` | ExVerus `k = 3` BMC distinguishes real bug vs weak loop invariant | `"true_bug"` & `"non_inductive_invariant"` |
| `S42` | `S42_vacuous_contradictory_requires.jig` | `requires x > 10; requires x < 5; ensures result == 999;` | `E_SMT_VACUOUS_SPEC` + `conflict_chain` |
| `S43` | `S43_fulminate_catches_helper_postcond.jig` | Buggy internal helper called by passing `test` under `--check-contracts` | Runtime contract trap (`RC != 0`) |
| `S44` | `S44_structured_fuzz_catches_slice_bug.jig` | Planted bug on `[]u8` / `struct` invariant caught by `--fuzz=200` | `RC=1` with concrete slice/struct input |
| `S45` | `S45_mcp_spec_tamper_blocked.jig` | MCP `jig_patch_impl` / `jig_try_candidates` attempts `spec fn` edit | `E_SPEC_LOCK_MISMATCH`, file untouched |
| `S46` | `S46_interface_liskov_weakened.jig` | Concrete type demands stronger `requires` or weaker `ensures` than `interface` | `E_IFACE_CONTRACT_WEAKENED` |
| `S47` | `S47_project_alias_and_escape.jig` | Touches container inside `with` projection & returns local-backed slice | `E_MUT_ALIAS` & `E_REF_ESCAPE_RETURN` |
| `S48` | `S48_linear_leak_without_errdefer.jig` | `linear struct` unconsumed on `try` error return without `errdefer` | `E_UNCONSUMED_LINEAR_VALUE` |
| `S49` | `S49_wire_amplification_budget.jig` | Reads exceeding `WireState.budget` in `stdlib/wire.jig` | `WireErr.BudgetExceeded` (Z3 + runtime) |
| `S50` | `S50_resp_kv_collision_isolation.jig` | Live TCP `SET`/`GET`/`DEL` on two keys hashing to identical slot mod 64 | Independent values preserved; 0 crashes |

---

## 7. Wave-by-Wave Master Acceptance Criteria & Verification Commands

Every wave requires `export PATH="/home/antigravity/.local/bin:$PATH"` and **0 failures** across all listed gates plus the standing Iron Law audit:

```bash
# Standing Iron Law Audit (mandatory at end of EVERY wave)
! rg -n "forall" src/smt/vcgen.zig
python3 -m json.tool docs/agent_protocol.json > /dev/null
git diff --exit-code tests/golden/expect-error tests/golden/verify-fail \
    tests/golden/soundness/S0* tests/golden/soundness/S1* tests/golden/soundness/S2* \
    examples/frame_decoder.lock.json
```

### 7.1 Wave 9 Exit Gate (`M29–M30`)
- `zig build && zig build test --summary all` — **0 failures** (incl. new unit tests for `inout` calls, `by(bv)`, `Arena` `u32::MAX` retirement, COI pruning, `Z3Session`, `vc_cache`, `model_parser`).
- `python3 tools/golden_runner.py` — **100% pass**, including `S01`–`S40`.
- `python3 tools/diff_backends.py --backends=zig,c11,qbe` — **100% pass**, including `S39`, `S40`, and 100-element dynamic `Arena`.
- `jig verify --forbid-unsafe --lock-specs=stdlib/<m>.lock.json stdlib/<m>.jig --format=json` — `0` refuted on `byte_cursor`, `fixed_vec`, `ring_buf`, `arena_list`.
- Warm cache latency: second `jig verify stdlib/ring_buf.jig --format=json` completes in `< 25 ms` (and `--no-vc-cache` matches identical obligation counts).
- `python3 tools/test_agent_daemon.py && python3 tools/stress_daemon.py` — **100% pass**, RSS drift `< 5 MB`, `0` stray PIDs.

### 7.2 Wave 10 Exit Gate (`M31–M32`)
- All Wave 9 gates remain green.
- `python3 tools/golden_runner.py` includes `S41`–`S45` (**100% pass**).
- `jig test --fuzz=200 --json stdlib/<m>.jig` reports **0 skipped** functions and `failed == 0` on `byte_cursor`, `fixed_vec`, `ring_buf`, `arena_list`.
- `python3 tools/test_agent_daemon.py` passes transitive `A -> B -> C` invalidation, multi-module `jig/build`, and non-empty `context_slice.dependencies`.
- `python3 tools/test_mcp.py` exits `0` (all 8 MCP tools, path-jail `-32001`, `try_candidates` ranking, `S45` tamper rejection, `0` stray PIDs).
- `python3 tools/test_lsp.py` exits `0` (`13/13+`).

### 7.3 Wave 11 Exit Gate (`M33–M34`)
- All Wave 9–10 gates remain green.
- `python3 tools/golden_runner.py` includes `S46`–`S48` (**100% pass**).
- `python3 tools/diff_backends.py --backends=zig,c11,qbe` includes generic `FixedVec(u8, 32)`, `25_generic_self_iface_dispatch.jig`, `26_hylo_project_and_borrows.jig`, and `27_defer_errdefer_order.jig` (**100% pass**).
- Multi-package collision workspace (`app -> {pkg_a, pkg_b}`, both with `src/types.jig`) passes zero-arg `jig check`, `jig verify`, `jig build`, `jig test`, and `jig pkg verify` (and rejects `[policy] forbid_unsafe` violation).

### 7.4 Wave 12 / Jig v3.0 Final Release Gate (`M35–M36`)
- All Wave 9–11 gates remain green (`S01`–`S50` **100% pass**).
- `python3 tools/diff_backends.py --backends=zig,c11,qbe` passes **100%** (incl. `28_floats_and_i128.jig`); if `llvm-18-dev` is installed, `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` also passes **100%**.
- Location-independence: running `jig run stdlib/clock.jig` from `/tmp` exits `0`; `--target=freestanding-c11` compiles cleanly with `cc -std=c11 -ffreestanding -nostdlib -c`.
- Stdlib Z3 gate: `byte_cursor`, `fixed_vec`, `ring_buf`, `arena_list`, `wire`, `utf8`, `hash_map` all pass `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous errors; `clock`, `fs`, `env`, `net` pass `jig check` and fail `--forbid-unsafe`.
- `python3 tools/test_resp_kv.py` passes all **7 checks** incl. live `AF_INET` TCP socket collision (`S50`), negative `INCR`, pipelining, malformed frame recovery, and `0` stray PIDs/FDs.
- `python3 tools/stress_daemon.py` (`5,000` cycles, RSS drift `< 5 MB`, p99 `< 50 ms`, `0` stray PIDs) and `python3 tools/bench_v1.py` pass; `README.md` updated with exact live metrics.
