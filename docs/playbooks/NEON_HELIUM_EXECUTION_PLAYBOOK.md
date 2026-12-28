# Neon & Helium Execution Playbook (M10–M20: 44 Atomic Tickets)

This playbook breaks Jig v1.0 (**Milestones M10–M20**) into **44 atomic, strictly ordered tickets** designed for two-tier multi-agent execution:
- **`[NEON-ARCH]`** — High-reasoning planner/reviewer/soundness-auditor role (**Neon**). Freezes interfaces, implements soundness-critical algorithms, authors adversarial trap tests, and audits every wave transition.
- **`[HELIUM-IMPL]`** — Fast bounded executor role (**Helium**). Implements one self-contained ticket at a time against frozen specs without redesigning interfaces.

Read `AGENTS.md` before starting any ticket.

---

## 1. Ready-to-Paste Kick-Off Prompt Templates (For Launching Neon)

### Wave 1 Prompt — Horizon 1 Soundness Core (`M10–M12`)
```text
You are Neon ([NEON-ARCH]) leading Wave 1 (Milestones M10, M11, M12) of the Jig compiler.
First read AGENTS.md, docs/ROADMAP.md, docs/specs/01_language_and_grammar_v1.md,
02_type_system_and_capabilities.md, 03_tir_and_borrow_escape.md, and 04_vcgen_and_smt_verification.md.
Also inspect the already landed core skeletons: src/types.zig, src/tir.zig, and src/smt/vcgen.zig.

Execute Tickets T10.1 through T12.4 from docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md in order.
Delegate [HELIUM-IMPL] tickets cleanly with exact file/symbol scope and acceptance tests.
Personally own and audit every [NEON-ARCH] ticket. After each milestone, run all 4 gates in AGENTS.md
(`zig build`, `zig build test`, `python3 tools/golden_runner.py`, `python3 tools/test_agent_daemon.py`)
and verify zero Iron Law violations before advancing.
```

### Wave 2 Prompt — Language Completion, First-Class Arena & Verified Stdlib (`M13–M15`)
```text
You are Neon ([NEON-ARCH]) leading Wave 2 (Milestones M13, M14, M15) of Jig.
Read AGENTS.md, docs/specs/01_language_and_grammar_v1.md, 02_type_system_and_capabilities.md,
and 05_memory_arena_and_stdlib.md. Confirm Wave 1 soundness tests (15/15) pass before starting.

Execute Tickets T13.1 through T15.4 from docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md.
Ensure `arena_node_demo` is completely retired in M14 and every `stdlib/*.jig` module ships with
a verified `.lock.json` under `--forbid-unsafe` in M15.
```

### Wave 3 Prompt — Industrial Agent Daemon & LSP (`M16–M17`)
```text
You are Neon ([NEON-ARCH]) leading Wave 3 (Milestones M16, M17) of Jig.
Read AGENTS.md, docs/specs/06_agent_daemon_and_lsp.md, and docs/agent_protocol.json.

Execute Tickets T16.1 through T17.4 from docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md.
Pay strict attention to the two-tier allocator invariant (`GPA` cache + resettable request Arena).
Gate Wave 3 on `python3 tools/stress_daemon.py` (< 5 MB RSS drift over 5,000 cycles, p99 < 50 ms)
and `python3 tools/test_lsp.py`.
```

### Wave 4 Prompt — Monomorphization & Native Backends (`M18–M20`)
```text
You are Neon ([NEON-ARCH]) leading Wave 4 (Milestones M18, M19, M20) of Jig.
Read AGENTS.md and docs/specs/07_monomorphization_and_native_backends.md.

Execute Tickets T18.1 through T20.4 from docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md.
Gate M19 and M20 on `python3 tools/diff_backends.py` achieving 100% exit-code and stdout parity
across `--backend=zig`, `--backend=c11`, and `--backend=qbe` (plus `--backend=llvm` if enabled).
```

---

## 2. Wave 1 — Horizon 1 Soundness Core (`M10–M12`)

### Milestone M10: Lexer/Parser Fixes & Expression Type Checker

#### `T10.1` — Fix Lexer Literals, Escapes, Doc Comments & `~` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/01` §2.1–2.4
- **Files**: `src/lexer.zig`, `src/ast.zig`
- **Checklist**:
  - Add `float_lit`, `doc_comment`, `tilde`, `fat_arrow`, `dot_dot`, `kw_null`, `kw_enum`, `kw_match`, `kw_for`, `kw_catch`, `kw_comptime`.
  - Parse `0x`/`0b` ints with `_` validation (`u128` safe), floats (never eating `..`), string escapes (`\n`, `\r`, `\t`, `\\`, `\"`, `\0`, `\xHH`, `\u{...}`), and `///` doc comments.
  - Emit `.invalid` with clear span on unterminated strings and invalid `@builtins`.
- **Tests**: Unit tests in `src/lexer.zig` for `0xFF_00`, `0b1010`, `0..10` (range not float), `3.14e-2`, valid/invalid escapes, `///` doc text.
- **Done**: `zig build test` + `golden_runner.py` (46/46).

#### `T10.2` — 12-Level Operator Precedence & Full Declaration Byte Spans `[HELIUM-IMPL]`
- **Spec**: `docs/specs/01` §2.5, §3
- **Files**: `src/ast.zig`, `src/parser.zig`
- **Checklist**:
  - Split `parseAdd` into `parseBitOr`, `parseBitXor`, `parseBitAnd`, `parseShift`, `parseAdd`, `parseMul`.
  - Add `decl_span: diag.Span` (`byte_start` of first keyword .. `byte_end` after `}` or `;`) to `FnDecl`, `StructDecl`, `InterfaceDecl`.
  - Add unary `~` (`ast.UnOp.bit_not`), `float_lit`, and `null_lit` AST nodes.
  - Move `.field`, `[index]`, `[lo..hi]`, and `(args)` cleanly into `parsePostfix`.
- **Tests**: Parser unit test verifying `a | b & c` -> `(a | (b & c))`, `a + b << 1` -> `((a + b) << 1)`, and exact `decl_span` slice extraction on generic/method `impl fn`.
- **Done**: `zig build test` + `golden_runner.py` (46/46).

#### `T10.3` — 3-Pass `Sema` + `TypePool` Bidirectional Expression Type Checker `[NEON-ARCH]`
- **Spec**: `docs/specs/02` §1–3, §5
- **Files**: `src/sema.zig`, `src/types.zig`, `src/interface_summary.zig`
- **Checklist**:
  - Replace M9 untyped `Sema` with Pass 1 (nominal shells + duplicate check), Pass 2 (field/sig/contract `TypeId` + `CapSet.fromSlice` + `spec`/`impl` equality), Pass 3 (bidirectional `checkExpr(e, expected)` populating `ExprTypeMap` and `CallTargetMap`).
  - Enforce zero implicit integer widening, literal range bounds (`E_INT_LITERAL_OVERFLOW`), shift literal bounds (`E_SHIFT_OUT_OF_RANGE`), struct init completeness (`E_MISSING_STRUCT_FIELD`, `E_DUPLICATE_STRUCT_FIELD`, `E_FIELD_NOT_FOUND`), immutability (`E_IMMUTABLE_ASSIGN`, `E_CONST_SLICE_WRITE`), `slice.len` typing (`usize`), and boolean contract typing.
  - Upgrade `interface_summary.zig` to record full canonical parameter modes/types and return types while strictly excluding `impl fn` bodies.
- **Tests**: Positive + negative tests for all `Sema` codes in `docs/specs/02` §5 (zero `E_CODEGEN_FAILED` fallbacks!).
- **Done**: All 4 gates pass; `~60` golden tests passing.

#### `T10.4` — M10 Adversarial Type & Interface Regression Pack `[HELIUM-IMPL]`
- **Spec**: `docs/specs/02` §4–5
- **Files**: `tests/golden/expect-error/19..30_*.jig`, `tests/golden/pass/12..14_*.jig`
- **Checklist**:
  - Add negative tests: `i32 + i64`, `i64 = u64`, `u8 = 256`, missing struct field, unknown field access, wrong call arity, assigning to `let`/`in`, `caps(pure, io.stdout)`, `let x = 1; x = true;`, `generic` calling unpromised interface method, contract calling `io.stdout` fn, `1 << 64` shift literal.
  - Add positive tests: `@as(i64, i32_val)`, `[]i64 -> []const i64` coercion, complex precedence arithmetic/bitwise expression.
- **Done**: All 4 gates pass (`~62/62` golden).

---

### Milestone M11: AST-to-TIR Lowering & Borrow/Escape/Sink Checking

#### `T11.1` — Implement `src/tir_lower.zig` CFG Builder `[NEON-ARCH]`
- **Spec**: `docs/specs/03` §1–2
- **Files**: `src/tir_lower.zig` *(new)*, `src/tir.zig`
- **Checklist**:
  - Implement `FnLowerer` (local `0` = return slot, locals `1..N` = params).
  - Lower `&&`/`||` to short-circuit diamond blocks, `try` to error-unwind branches, `if`/`else`, `while` with `LoopInfo` + `tir.computeLoopModifies`, compound assignments `+=`..`/=`, `slice.len` -> `Rvalue.slice_len`, and `.sink` args -> `Operand.move_sink`.
  - Retain `TirContractMap` mapping functions/loop headers to typed contract clauses.
  - Assert `tir.validateCfg` on every lowered `TirFn`.
- **Tests**: Unit tests in `src/tir_lower.zig` checking block structures for short-circuit `&&`, nested `while`, and `computeLoopModifies` output.
- **Done**: `zig build test` passes.

#### `T11.2` — Implement `src/borrow_check.zig` Escape, Disjoint Borrow & Sink Pass `[NEON-ARCH]`
- **Spec**: `docs/specs/03` §3–4
- **Files**: `src/borrow_check.zig` *(new)*
- **Checklist**:
  - Rule 1: `pool.containsSecondClassRef(ret_ty)` -> `E_REF_ESCAPE_RETURN`.
  - Rule 2: `Arena(T)` / global `unsafe var` / `inout` field writes with second-class values -> `E_REF_ESCAPE_FIELD`.
  - Rule 3: `alias_origin` laundering resolution + `tir.findCallBorrowConflict` -> `E_MUT_ALIAS` with 2-node `conflict_chain` (permitting disjoint `ctx.rx` / `ctx.tx`!).
  - Rule 4: `tir.checkSinkLinearity` -> `E_USE_AFTER_SINK`.
- **Tests**: Wire all 10 acceptance tests listed in `docs/specs/03` §5.
- **Done**: `zig build test` passes.

#### `T11.3` — Wire `tir_lower` + `borrow_check` into `src/main.zig` `[HELIUM-IMPL]`
- **Spec**: `docs/architecture.md` §1–2, `docs/specs/03` §3
- **Files**: `src/main.zig`, `src/sema.zig` (remove duplicated shallow `local_slices` checks once `borrow_check` owns them)
- **Checklist**:
  - Invoke `tir_lower.lowerModule` and `borrow_check.checkModule` during `check`, `verify`, `build`, and `run`.
  - Verify all existing escape/alias golden tests (`08_ref_escape_return`, `10_escape_struct_field`, `11_mut_alias`, `12_escape_local_return`) still trigger exact expected codes!
- **Done**: All 4 gates pass.

#### `T11.4` — M11 Escape, Disjoint Borrow & Linearity Golden Tests `[HELIUM-IMPL]`
- **Spec**: `docs/specs/03` §5
- **Files**: `tests/golden/pass/15_disjoint_field_inout.jig`, `tests/golden/expect-error/31..37_*.jig`
- **Checklist**:
  - Add nested-struct slice return escape, `inout` nested slice field escape, `Arena(HasSlice)` escape, alias laundering `let b = a; mutate(a, b)`, dynamic `arr[i]` vs `arr[j]` conflict, branch `sink` double-use, and loop `sink` without re-init.
- **Done**: All 4 gates pass (`~76/76` golden).

---

### Milestone M12: Sound VCGen Switchover & Modular SMT

#### `T12.1` — Implement `src/smt/tir_bridge.zig` (TIR + Summary -> `VcFn`) `[NEON-ARCH]`
- **Spec**: `docs/specs/04` §3–4
- **Files**: `src/smt/tir_bridge.zig` *(new)*, `src/smt/vcgen.zig`
- **Checklist**:
  - Extend `vcgen.zig` with `SymVal.optional`, `SymVal.err_union`, `inout` callee-side Havoc on postconditions, mixed-mode `ALL` logic + `int2bv`/`bv2int`, `@as` `sign_extend`/`zero_extend`/`extract`, and `jig_div_trunc`/`jig_rem_trunc` helpers for negative dividends.
  - Lower `TirModule` + `TirContractMap` + imported `ModuleInterfaceSummary` contracts into `VcFn` and `VcContract` map.
  - **Iron Law #1**: Emit `E_SMT_UNSUPPORTED_CONSTRUCT` on any unmodeled construct; zero `"0"` fallbacks.
- **Tests**: Unit tests in `src/smt/tir_bridge.zig` testing `@divTrunc(-7, 3) == -2`, `@as(i64, i8_neg)` sign extension, and cross-module `VcContract` import without AST body.
- **Done**: `zig build test` passes.

#### `T12.2` — Upgrade Counterexample S-Expr Decoder & Unmangler `[HELIUM-IMPL]`
- **Spec**: `docs/specs/04` §5
- **Files**: `src/smt/model_parser.zig` *(new)*, `src/smt/vcgen.zig`, `src/diag.zig`
- **Checklist**:
  - Replace brittle line-splitting `parseZ3ModelToJson` with a proper S-expression parser handling multi-line `define-fun`, `#x`/`#b` BitVecs (unsigned + signed two's complement), arrays (`default` + `entries`), `buf__arr`/`buf__len` grouping, and `__havoc_` -> `"loop_state"` unmangling.
- **Tests**: Unit tests parsing 6 real Z3 4.8.12 model snapshots (Int, negative Int, signed BV `#xfe`, unsigned BV `#x00000020`, Array store, Havoc loop state).
- **Done**: `zig build test` passes.

#### `T12.3` — Switch `src/main.zig` & `src/agent/server.zig` to `vcgen` Pipeline `[NEON-ARCH]`
- **Spec**: `docs/specs/04` §1–4
- **Files**: `src/main.zig`, `src/agent/server.zig`, `src/smt/verifier.zig` (mark deprecated shim)
- **Checklist**:
  - Route `jig verify` and daemon `verify` exclusively through `tir_bridge` -> `vcgen.verifyFnWithZ3`.
  - Update `tests/golden/verify-pass/slice_bounds_ok.jig` **only if** needed? **NO — Iron Law #3**: keep existing golden files passing unmodified (if `slice_bounds_ok.jig` passes via `if (i < buf_len)` using `buf_len` param, verify it stays green without modifying it!).
  - Emit `proven_bounds` accurately whenever a `.bounds_check` obligation returns `unsat`.
- **Done**: All 4 gates pass (`46/46` legacy tests intact!).

#### `T12.4` — Author & Pass All 15 Adversarial Soundness Trap Tests `[NEON-ARCH]`
- **Spec**: `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md` §2
- **Files**: `tests/golden/soundness/S01..S15_*.jig`, `tools/golden_runner.py`
- **Checklist**:
  - Create `tests/golden/soundness/` and teach `tools/golden_runner.py` to run it.
  - Author traps `S01` through `S15` covering loop leak, non-returning branch mutation, unverified callee `requires`, fake callee `0`, intermediate `i8` overflow, signed negative `>>`, `INT_MIN / -1`, `u8` wrapping vs checked, slice guard early return, negative literal in BV, `old()` across `inout`, `div_trunc` negative dividend, `unreachable` dead branch, `for` loop bounds, and unsupported construct rejection.
- **Done**: **15/15** soundness traps pass; Wave 1 complete (`~98/98` tests)!

---

## 3. Wave 2 — Language v1.0, First-Class Arena & Verified Stdlib (`M13–M15`)

### Milestone M13: Full `grammar.ebnf` Completion

#### `T13.1` — Parse & Type-Check `enum` + Tagged Unions + `match` Exhaustiveness `[NEON-ARCH]`
- **Spec**: `docs/specs/01` §4.1–4.2, `docs/specs/02` §3.6
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/codegen.zig`
- **Checklist**: Implement `EnumDecl`, `match_expr`/`match_stmt`, payload binding `.Variant(x)`, `E_NON_EXHAUSTIVE_MATCH`, `E_UNREACHABLE_MATCH_ARM`, and `Terminator.switch_int` lowering.
- **Tests**: Unit-backed enum, tagged union match, missing variant error, unreachable arm after `_` error.
- **Done**: All 4 gates pass.

#### `T13.2` — Implement `for (x in slice)` Deterministic Desugaring `[HELIUM-IMPL]`
- **Spec**: `docs/specs/01` §4.3
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`
- **Checklist**: Desugar `for` into indexed `while` with auto-injected `invariant __jig_i <= __jig_seq.len;` so `vcgen` automatically proves element access safety.
- **Tests**: Positive sum over slice with `for` (Z3 proves bounds automatically); negative `for` over non-slice (`E_TYPE_MISMATCH`).
- **Done**: All 4 gates pass.

#### `T13.3` — Named `error` Sets & `catch |err|` Expressions `[HELIUM-IMPL]`
- **Spec**: `docs/specs/01` §4.4, `docs/specs/02` §3.5
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/codegen.zig`
- **Checklist**: Parse `error Set { A, B }`, `Set!T`, `expr catch |err| { ... }`, `expr catch fallback`. Check `E_TRY_OUTSIDE_ERROR_FN`, `E_ERROR_SET_MISMATCH`, `E_UNKNOWN_ERROR_TAG`.
- **Tests**: Positive `catch` recovery + `Set!T` widening to `!T`; negative wrong error tag & `try` in non-error function.
- **Done**: All 4 gates pass.

#### `T13.4` — Multi-Parameter Constrained Generics & Fixed-Size Arrays `[N]T` `[NEON-ARCH]`
- **Spec**: `docs/specs/01` §4.5–4.6, `docs/specs/02` §4
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/codegen.zig`
- **Checklist**: Upgrade `generic_param` -> `generic_params: []const GenericParam`, `type_arg` -> `type_args`, support `struct Pair(A: Copy, B: Copy)` + methods, and `[N]T` fixed-size array types/literals.
- **Tests**: Positive `map(T, U)` + `[4]i64` literal; negative 2nd type param fails interface bound (`E_INTERFACE_VIOLATION`).
- **Done**: All 4 gates pass (`~118/118` tests).

---

### Milestone M14: First-Class `Arena(T)` / `Handle(T)` & Ghost Heap Model

#### `T14.1` — Register `Arena(T)` / `Handle(T)` Built-In Methods in `Sema` & `TIR` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §1.1–1.2
- **Files**: `src/sema.zig`, `src/tir_lower.zig`
- **Checklist**: Wire all 9 built-in methods (`init`, `withCapacity`, `deinit(sink)`, `alloc`, `get`, `set`, `remove`, `isAlive`, `len`) with exact pass modes and `CapSet` bits.
- **Tests**: Positive `.jig` arena CRUD + `deinit`; negative `Arena.alloc` without `caps(alloc)`, `Handle(A) == Handle(B)` mismatch, use-after-`deinit` (`E_USE_AFTER_SINK`).
- **Done**: All 4 gates pass.

#### `T14.2` — Implement SMT Ghost Heap Model for `Arena(T)` `[NEON-ARCH]`
- **Spec**: `docs/specs/05` §1.3
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**: Add `SmtSort.arena_sort` & `SymVal.arena_val { alive, gen, vals, next, len }`, and axioms for `init`, `alloc`, `get`, `set`, `remove`, `isAlive`, `len`.
- **Tests**: Live Z3 unit test proving `remove(h)` followed by `alloc(v2)` still guarantees `get(h) == null`!
- **Done**: `zig build test` passes.

#### `T14.3` — Real Zig Lowering for `Arena(T)` / `Handle(T)` & Retire `arena_node_demo` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §1.4
- **Files**: `src/codegen.zig`, `src/sema.zig`, `tests/golden/pass/08_arena_handle_list.jig`
- **Checklist**: Replace `emitType` stubs (`ArenaAllocator`/`usize`) with `JigArena(T)` / `JigHandle(T)`. Rewrite `08_arena_handle_list.jig` as pure `.jig` `Arena(Node)` code. Remove `arena_node_demo`.
- **Tests**: `08_arena_handle_list.jig` outputs exact expected result using pure `.jig` code under `--forbid-unsafe`.
- **Done**: All 4 gates pass.

#### `T14.4` — Arena Graph & Stale-Handle Golden Suite `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §1
- **Files**: `tests/golden/pass/16_arena_graph.jig`, `tests/golden/verify-pass/arena_stale_ok.jig`, `tests/golden/expect-error/38_arena_slice_elem.jig`
- **Checklist**: Cover cyclic/doubly-linked graph traversal in pure `.jig`, Z3-proved stale-handle invalidation, and rejection of `Arena(HasSlice)`.
- **Done**: All 4 gates pass (`~128/128` tests).

---

### Milestone M15: Verified Zero-GC Standard Library

#### `T15.1` — Author & Verify `stdlib/math.jig` and `stdlib/fixed_vec.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §2.1, §2.3
- **Files**: `stdlib/math.jig`, `stdlib/math.lock.json`, `stdlib/fixed_vec.jig`, `stdlib/fixed_vec.lock.json`
- **Checklist**: Implement every `spec fn` + `impl fn` verbatim from Spec 05; generate `.lock.json` manifests; prove 100% obligations with Z3.
- **Done**: `jig verify --forbid-unsafe --lock-specs=...` passes cleanly on both modules.

#### `T15.2` — Author & Verify `stdlib/ring_buf.jig` and `stdlib/byte_cursor.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §2.2, §2.4
- **Files**: `stdlib/ring_buf.jig`, `stdlib/ring_buf.lock.json`, `stdlib/byte_cursor.jig`, `stdlib/byte_cursor.lock.json`
- **Checklist**: Implement `RingHeader`, `ByteCursor` (and returnable `CursorPos` helper), prove all bounds/capacity obligations via Z3.
- **Done**: Both pass `jig verify --forbid-unsafe --lock-specs=...`.

#### `T15.3` — Author & Verify `stdlib/arena_list.jig` and `stdlib/io.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/05` §2.5–2.6
- **Files**: `stdlib/arena_list.jig`, `stdlib/arena_list.lock.json`, `stdlib/io.jig`, `stdlib/io.lock.json`
- **Checklist**: Implement doubly-linked `ArenaList` with linear `deinit(sink)` and narrow-cap `io.jig` wrappers. Audit capability isolation (`stdout` cannot invoke `fs`).
- **Done**: Both pass `jig check` + `jig verify` and E2E test harness.

#### `T15.4` — Refactor `examples/frame_decoder.jig` onto Verified Stdlib `[HELIUM-IMPL]`
- **Spec**: `docs/specs/05` §2.2, §2.4
- **Files**: `examples/frame_decoder.jig`, `examples/frame_decoder.lock.json`
- **Checklist**: Consume `stdlib/byte_cursor.jig` and `stdlib/ring_buf.jig` via `@import`; preserve `--forbid-unsafe --lock-specs` green verification and identical runtime output.
- **Done**: All 4 gates pass (`~145/145` tests); Wave 2 complete!

---

## 4. Wave 3 — Industrial Agent Daemon & LSP (`M16–M17`)

### Milestone M16: Shared Incremental `Session` & Transactional Daemon v1.0

#### `T16.1` — Implement Two-Tier Allocator `src/driver/session.zig` `[NEON-ARCH]`
- **Spec**: `docs/specs/06` §1
- **Files**: `src/driver/session.zig` *(new)*, `src/main.zig`
- **Checklist**: Implement `GPA` cache allocator + `req_arena.reset(.retain_capacity)`, reverse DAG invalidation map keyed on `interface_hash`, and per-function `(body_hash, spec_hash, callee_spec_hashes)` verify cache.
- **Tests**: Unit test verifying `GPA` reports **zero leaks** (`std.testing.allocator`) across 100 repeated update/evict/invalidate cycles.
- **Done**: `zig build test` passes.

#### `T16.2` — AST-Span Atomic `patch_impl` & Transactional `patch_batch` `[NEON-ARCH]`
- **Spec**: `docs/specs/06` §2
- **Files**: `src/agent/server.zig`, `src/driver/session.zig`
- **Checklist**: Replace string search + brace counting with `FnDecl.decl_span`. Support generics, methods, `{}` inside comments/strings, forbid injected extra declarations, stage temp files + `posix.rename`, and roll back entire `patch_batch` on any error or spec hash mismatch.
- **Tests**: E2E tests for generic patch, braces-in-string patch, tampered-spec rejection, and 2-file `patch_batch` rollback on 2nd-file failure.
- **Done**: All 4 gates pass.

#### `T16.3` — Populate `context_slice.dependencies` & Align `docs/agent_protocol.json` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/06` §3
- **Files**: `src/diag.zig`, `src/agent/server.zig`, `docs/agent_protocol.json`
- **Checklist**: Implement `jig/get_context_slice` returning real `spec_hash` and directly called local/imported `spec fn` dependencies (never callee `impl` bodies!). Align RPC parameter/response envelopes with `docs/agent_protocol.json`.
- **Tests**: Validate daemon responses against `docs/agent_protocol.json` schema in `tools/test_agent_daemon.py`.
- **Done**: All 4 gates pass.

#### `T16.4` — Build & Pass 5,000-Iteration `tools/stress_daemon.py` Gate `[HELIUM-IMPL]`
- **Spec**: `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md` §4
- **Files**: `tools/stress_daemon.py` *(new)*
- **Checklist**: Measure RSS before/after 5,000 `patch_impl -> check -> verify` iterations (assert drift `< 5 MB`), and assert incremental `check + verify` `p99 < 50 ms`.
- **Done**: `python3 tools/stress_daemon.py` exits `0`.

---

### Milestone M17: `jig lsp` Language Server

#### `T17.1` — `Content-Length` Framing & Lifecycle Dispatcher (`src/lsp/server.zig`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/06` §4.1–4.2
- **Files**: `src/lsp/server.zig` *(new)*, `src/main.zig` (`jig lsp`)
- **Checklist**: Implement HTTP-header framing (max 16 MB), `initialize`, `initialized`, `shutdown`, `exit`, `didOpen`/`didChange`/`didSave`, and URI-to-path conversion. Keep `stdout` strictly clean for JSON-RPC frames.
- **Tests**: Unit tests for fragmented and multi-message `Content-Length` streams.
- **Done**: `zig build test` passes.

#### `T17.2` — Live `publishDiagnostics` with Formatted Z3 Counterexamples `[HELIUM-IMPL]`
- **Spec**: `docs/specs/06` §4.2
- **Files**: `src/lsp/server.zig`
- **Checklist**: Emit fast `check` diagnostics immediately on `didChange` and Z3 `verify` diagnostics on `didSave` (including human-readable counterexamples + `relatedInformation` from `conflict_chain`).
- **Tests**: LSP smoke test asserting `publishDiagnostics` updates after fixing a buggy contract.
- **Done**: `python3 tools/test_lsp.py` passes.

#### `T17.3` — `hover`, `definition` (`spec <-> impl` & Cross-Module), `codeAction` `[NEON-ARCH]`
- **Spec**: `docs/specs/06` §4.2
- **Files**: `src/lsp/server.zig`, `src/driver/session.zig`
- **Checklist**: Implement AST/TIR span lookup at `(line, col)` for hover (`TypeId`, `CapSet`, `spec_hash`, doc comment, Z3 badge), go-to-definition across `@import` and `spec`/`impl`, and code actions (`Generate impl fn skeleton`, `Lock module specs`).
- **Tests**: Smoke test exercising all 3 LSP providers on a 2-module fixture.
- **Done**: `python3 tools/test_lsp.py` passes.

#### `T17.4` — LSP Security Guardrails & Cancellation Hygiene `[HELIUM-IMPL]`
- **Spec**: `docs/specs/06` §4.3
- **Files**: `src/lsp/server.zig`, `tools/test_lsp.py`
- **Checklist**: Block workspace path traversal, handle `$/cancelRequest`, and ensure zero zombie Z3 child processes on abrupt client EOF.
- **Done**: All gates + `test_lsp.py` pass; Wave 3 complete!

---

## 5. Wave 4 — Monomorphization & Native Backends (`M18–M20`)

### Milestone M18: Reachability-Based TIR Monomorphizer

#### `T18.1` — Worklist Specialization & Symbol Mangler (`src/mono.zig`) `[NEON-ARCH]`
- **Spec**: `docs/specs/07` §2
- **Files**: `src/mono.zig` *(new)*
- **Checklist**: Specialize reachable `(module_id, decl_name, [ConcreteTypeId...])` from `main`, deduplicate diamond generics, cap depth at 64 (`E_MONO_DEPTH_EXCEEDED`), and emit ABI-safe `_J...` names.
- **Tests**: Unit tests for diamond dedup, multi-param generic substitution, and depth-limit rejection.
- **Done**: `zig build test` passes.

#### `T18.2` — Concrete `TypeLayout` Calculator & Error-Tag Table `[NEON-ARCH]`
- **Spec**: `docs/specs/07` §2.2
- **Files**: `src/mono.zig`
- **Checklist**: Compute natural C-aligned `size`, `alignment`, and `offset` for primitives, structs, slices, `Handle(T)`, `?T`, `Err!T`, and tagged enums; intern global `error_tags[1..N]`.
- **Tests**: Unit tests asserting exact ABI offsets (`struct { a: u8, b: i64 }` -> size 16, `b.offset == 8`; `Handle(Node)` -> size 8, align 4).
- **Done**: `zig build test` passes.

#### `T18.3` — Arena Specialization & Zero-Generic Post-Condition Verifier `[HELIUM-IMPL]`
- **Spec**: `docs/specs/07` §2.4
- **Files**: `src/mono.zig`
- **Checklist**: Lower `Arena(T)` built-in calls to specialized concrete helpers; assert zero `type_param`/`interface_type` remain across all `MonoTirModule` functions.
- **Done**: `zig build test` passes.

#### `T18.4` — Wire `--dump-mono` CLI Inspection Flag `[HELIUM-IMPL]`
- **Spec**: `docs/specs/07` §2
- **Files**: `src/main.zig`, `src/mono.zig`
- **Checklist**: Add `jig build --dump-mono` printing mangled functions, layouts, and error-tag table for backend debugging.
- **Done**: All 4 gates pass.

---

### Milestone M19: Freestanding C11 Backend & Differential Harness

#### `T19.1` — Minimal Freestanding C11 Runtime Header & Struct Emitters `[HELIUM-IMPL]`
- **Spec**: `docs/specs/07` §3.1, §3.3
- **Files**: `src/backend/c11.zig` *(new)*
- **Checklist**: Emit `jig_rt.h` (`jig_panic`, I/O helpers, `JIG_DEFINE_ARENA` matching `stdlib/arena.zig`), forward typedefs, structs, slices, optionals, error unions, and tagged enums.
- **Done**: Compiles emitted C11 cleanly with `cc -std=c11 -Wall -Wextra -Werror`.

#### `T19.2` — UB-Free Statement/Terminator Emission & Checked Traps `[NEON-ARCH]`
- **Spec**: `docs/specs/07` §3.2
- **Files**: `src/backend/c11.zig`
- **Checklist**: Lower every `MonoTir` `TirStmt` and `Terminator` using `__builtin_*_overflow`, unsigned wrapping casts, `b == 0` / `INT_MIN / -1` traps, shift-range traps, slice bounds traps, and `#line` directives.
- **Tests**: Runtime trap parity tests (overflow, div-by-zero, OOB slice index exit identically to Zig backend!).
- **Done**: `zig build test` passes.

#### `T19.3` — Add `--backend=zig|c11` Selector & Remove `/home/spark` Probe `[HELIUM-IMPL]`
- **Spec**: `docs/specs/07` §1, `AGENTS.md` §2.1
- **Files**: `src/main.zig`, `src/codegen.zig`
- **Checklist**: Add `--backend=zig|c11` CLI & daemon option; invoke system `cc` for `c11`; delete hardcoded `/home/spark/.local/zig/zig` probe in `src/codegen.zig`.
- **Done**: `jig run --backend=c11 examples/frame_decoder.jig` runs with zero Zig invocation.

#### `T19.4` — Build & Pass `tools/diff_backends.py` (`zig` vs `c11`) `[HELIUM-IMPL]`
- **Spec**: `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md` §3
- **Files**: `tools/diff_backends.py` *(new)*
- **Checklist**: Compile and run every `pass/`, `verify-pass/`, `stdlib/` test driver, and runtime trap fixture across `zig` and `c11`; assert 100% exit-code and stdout parity.
- **Done**: `python3 tools/diff_backends.py --backends=zig,c11` exits `0` (`~175/175` total tests).

---

### Milestone M20: Direct Native SSA Backends (QBE IL & LLVM-C) & v1.0 Release

#### `T20.1` — Implement `src/backend/qbe.zig` SSA IL Emitter `[NEON-ARCH]`
- **Spec**: `docs/specs/07` §4.1–4.3
- **Files**: `src/backend/qbe.zig` *(new)*
- **Checklist**: Emit QBE types, functions, `BasicBlock`s, `Terminator`s, checked arithmetic trap calls, SysV aggregates, and data strings; invoke `qbe` + `cc` linker.
- **Tests**: Unit + E2E tests matching C11/Zig across arithmetic, loops, structs, slices, enums, and `Arena(T)`.
- **Done**: `python3 tools/diff_backends.py --backends=zig,c11,qbe` exits `0`.

#### `T20.2` — C FFI (`extern fn` + `unsafe_ffi`) Across C11 & QBE `[HELIUM-IMPL]`
- **Spec**: `docs/specs/07` §4.4
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**: Parse `extern fn`, enforce `caps(unsafe_ffi)` + `unsafe { ... }` call site (rejected under `--forbid-unsafe`), emit bare C symbol calls.
- **Tests**: Positive link against tiny test C file; negative call under `--forbid-unsafe` (`E_UNSAFE_FORBIDDEN`) and missing `unsafe_ffi` (`E_CAP_VIOLATION`).
- **Done**: All gates pass.

#### `T20.3` — Optional LLVM-C Backend (`-Denable-llvm`) `[NEON-ARCH]`
- **Spec**: `docs/specs/07` §4.2–4.5
- **Files**: `src/backend/llvm.zig` *(new)*, `build.zig`
- **Checklist**: Feature-gate LLVM-C linkage in `build.zig`; emit `LLVMModuleRef` with `llvm.*.with.overflow`, `LLVMBuildSwitch`, Z3-proved unreachable trap hints, `-O3` pass pipeline, and optional DWARF debug metadata.
- **Done**: `zig build -Denable-llvm` (where LLVM is installed) passes `diff_backends.py --backends=zig,c11,qbe,llvm`; default `zig build` stays dependency-free.

#### `T20.4` — Default Backend Cutover & v1.0 Release Benchmark `[HELIUM-IMPL]`
- **Spec**: `docs/ROADMAP.md` §3 M20
- **Files**: `src/main.zig`, `README.md`, `tools/bench_v1.py` *(new)*
- **Checklist**: Switch default `--backend` to `qbe` (fallback to `c11` if `qbe` absent; keep `--backend=zig` oracle flag); update `README.md` with honest verified status; record compile latency (`qbe` vs `c11` vs `zig`) and full `185+` test run.
- **Done**: All gates + `diff_backends.py` + `stress_daemon.py` + `test_lsp.py` exit `0`!
