# Jig v1.0 Engineering Roadmap (Milestones M10–M20)

This roadmap charts the transition of Jig from its **M0–M9 vertical-slice proof of concept** (`46/46` golden tests) to **Jig v1.0** — a formally sound, self-contained, multi-backend zero-GC systems compiler built for AI-assisted development (`180+` golden tests, 15 adversarial soundness proofs, industrial Agent/LSP tooling, and native backends independent of Zig).

The three hardest algorithmic cores (`src/types.zig`, `src/tir.zig`, and `src/smt/vcgen.zig`) are already landed and unit-tested under `zig build test`. Milestones **M10–M20** wire these cores into the full compiler, expand the language and standard library, harden tooling, and retire the Zig backend dependency.

---

## 1. Horizon Overview & Test Growth Targets

| Horizon | Milestones | Primary Theme | Golden / E2E Target |
| :--- | :--- | :--- | :--- |
| **Horizon 1: Soundness Core & Complete v1 Grammar** | M10, M11, M12, M13 | Real type checker, TIR + borrow/escape/sink, sound WP/Z3 switchover, `enum`/`match`/`for`/`catch` | `46 -> 115+` tests (incl. `15` soundness traps) |
| **Horizon 2: First-Class Memory & Verified Stdlib** | M14, M15 | Compiler-integrated `Arena(T)`/`Handle(T)` + SMT ghost model, zero-GC verified `stdlib/` | `115 -> 145+` tests |
| **Horizon 3: Industrial Agent Daemon & LSP** | M16, M17 | Two-tier allocator `Session`, AST-span transactional `patch_batch`, `jig lsp` | `145 -> 160+` tests + 5k-iter stress gate |
| **Horizon 4: Backend Independence** | M18, M19, M20 | `MonoTir` monomorphization, freestanding C11 backend, QBE IL & LLVM-C native backends | `160 -> 185+` tests + 100% diff-backend parity |

---

## 2. Milestone Dependency DAG

```mermaid
flowchart TD
    Core["Landed Core Skeletons: types.zig + tir.zig + vcgen.zig"]

    subgraph H1["Horizon 1: Soundness Core and Language v1"]
        M10["M10: Lexer/Parser Fixes + TypeChecker Wiring"]
        M11["M11: AST-to-TIR Lowering + Borrow/Escape/Sink"]
        M12["M12: Sound VCGen Switchover + Modular SMT"]
        M13["M13: Full grammar.ebnf Completion"]
    end

    subgraph H2["Horizon 2: First-Class Memory and Stdlib"]
        M14["M14: First-Class Arena(T)/Handle(T) + Ghost Model"]
        M15["M15: Verified Zero-GC Standard Library"]
    end

    subgraph H3["Horizon 3: Industrial Tooling"]
        M16["M16: Incremental Session + Transactional Daemon v1"]
        M17["M17: jig lsp Language Server"]
    end

    subgraph H4["Horizon 4: Native Backend Independence"]
        M18["M18: TIR Monomorphizer (MonoTir)"]
        M19["M19: Freestanding C11 Backend + Diff Harness"]
        M20["M20: QBE IL and LLVM-C Native Backends"]
    end

    Core --> M10
    M10 --> M11
    M11 --> M12
    M11 --> M13
    M12 --> M14
    M13 --> M14
    M14 --> M15
    M12 --> M16
    M16 --> M17
    M11 --> M18
    M13 --> M18
    M14 --> M18
    M18 --> M19
    M19 --> M20
    M15 --> M19
```

**Parallelizable Workstreams**:
- Once **M11** (TIR + borrow checking) lands, **M12** (VCGen switchover) and **M13** (grammar completion) can advance in parallel with disciplined file separation.
- Once **M12** lands, **M16** (Session & Agent Daemon v1) can run concurrently with **M14–M15** (Arena & Stdlib).
- **M18** (Monomorphizer) can start design freeze right after **M11**, finalizing enum/match/Arena lowering once **M13–M14** merge.

---

## 3. Detailed Milestone Cards

### M10 — Lexer/Parser Fixes & Full Expression Type Checker
- **Goal**: Fix operator precedence bugs, enrich literals/spans, and wire `src/types.zig` into `src/sema.zig` so `jig check` catches 100% of static type, field, arity, literal-range, and mutability errors.
- **Dependencies**: Landed `src/types.zig`.
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/types.zig`, `src/interface_summary.zig`.
- **Key Deliverables**:
  - 12-level recursive-descent expression precedence (`|`, `^`, `&`, `<< >>` separated cleanly from `+ -`).
  - Support for `0x`/`0b` integer literals, `f32`/`f64` floats, escape sequences, unary `~`, and full `decl_byte_end` byte spans on `TopDecl`.
  - 3-pass `Sema` wired to `TypePool`: header registration, field/signature resolution, and bidirectional expression checking with `ExprTypeMap`.
  - Strict enforcement of `CapSet` lattice (`caps(pure, io.stdout)` rejected), no implicit integer widening, explicit `@as(T, e)` conversion matrix, and struct init completeness.
  - Complete `interface_summary.zig` public signatures (parameter modes/types, return type, generic constraint names).
- **Exit Criteria**:
  - Zero `E_CODEGEN_FAILED` on invalid types/fields/arities in the negative test suite.
  - `E_TYPE_MISMATCH`, `E_INT_LITERAL_OVERFLOW`, `E_FIELD_NOT_FOUND`, `E_MISSING_STRUCT_FIELD`, `E_ARITY_MISMATCH`, `E_IMMUTABLE_ASSIGN` all covered.
  - Target count: **~62/62** golden tests passing.

### M11 — AST-to-TIR Lowering & Place-Based Borrow/Escape/Sink Checking
- **Goal**: Replace flat `src/jir.zig` validation with a real CFG Typed IR (`src/tir.zig`) and enforce deep escape, disjoint field borrowing, and linear `sink` ownership.
- **Dependencies**: M10.
- **Core Files**: `src/tir.zig`, `src/tir_lower.zig` *(new)*, `src/borrow_check.zig` *(new)*, `src/main.zig`.
- **Key Deliverables**:
  - `tir_lower.zig` lowering all statements/expressions (`&&`/`||` short-circuit diamonds, `try` error unwind branch, `while` loop blocks + `LoopInfo.modifies_locals`).
  - `validateCfg` enforced as an internal compiler invariant on every lowered `TirFn`.
  - `borrow_check.zig` enforcing:
    1. `E_REF_ESCAPE_RETURN` via transitive `pool.containsSecondClassRef(ret_ty)`.
    2. `E_REF_ESCAPE_FIELD` on `inout` field writes, `Arena(T)` instantiation with second-class `T`, and `unsafe var` globals.
    3. `E_MUT_ALIAS` via `tir.findCallBorrowConflict` (enabling disjoint `ctx.rx` / `ctx.tx` borrows while rejecting prefix and dynamic-index conflicts).
    4. `E_USE_AFTER_SINK` via `tir.checkSinkLinearity`.
- **Exit Criteria**:
  - All nested-struct slice escape traps rejected at `jig check`.
  - Disjoint field `inout` borrows pass natively and pass `jig check`.
  - Target count: **~76/76** golden tests passing.

### M12 — Sound VCGen Switchover & Modular Cross-Module SMT
- **Goal**: Replace unsound `src/smt/verifier.zig` shortcuts with `src/smt/vcgen.zig` driven by `src/smt/tir_bridge.zig`, closing every known soundness gap.
- **Dependencies**: M11.
- **Core Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig` *(new)*, `src/smt/verifier.zig` *(deprecated/shim)*, `src/main.zig`, `src/diag.zig`.
- **Key Deliverables**:
  - Bridge converting `TirFn` / AST contracts + imported `ModuleInterfaceSummary` contracts into `vcgen.VcFn` and `VcContract` map.
  - Modular call verification proving callee `requires` (`E_SMT_PRECONDITION_UNPROVEN`) and assuming callee `ensures` without reading callee bodies.
  - Full loop Havoc over `modifies_locals`, early-return guard strengthening, recursive struct/slice `ite` merging, native `slice.len` modeling (deprecating `{arr}_len` hack), and signed/unsigned `BitVec(N)` + `@as` width conversions (`sign_extend`, `zero_extend`, `extract`).
  - Upgraded counterexample decoder supporting multi-line models, `#x`/`#b` BitVecs, and Havoc symbol unmangling.
- **Exit Criteria**:
  - **15/15** adversarial soundness tests in `tests/golden/soundness/` pass.
  - Zero `"0"` fallback encodings remain in `src/smt/`. Any unsupported construct explicitly returns `E_SMT_UNSUPPORTED_CONSTRUCT`.
  - Target count: **~98/98** golden tests passing.

### M13 — Complete `grammar.ebnf` Language Extensions
- **Goal**: Close every remaining grammar gap between `docs/grammar.ebnf` and the implementation.
- **Dependencies**: M11 (can parallelize with M12).
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/codegen.zig`.
- **Key Deliverables**:
  - Tagged & integer-backed `enum` declarations with variant constructors (`.Some(x)`, `.Empty`).
  - Exhaustive `match (expr) { ... }` statements and expressions (`E_NON_EXHAUSTIVE_MATCH`).
  - `for (item in slice) invariant ...; { ... }` deterministically desugared into indexed `while` loops for seamless VCGen support.
  - `error SetName { TagA, TagB }` named error sets, `expr catch |err| { ... }`, and `expr catch fallback`.
  - Multi-parameter constrained generics `spec fn map(T: Copy, U: Copy)(...)` and generic struct methods `impl fn Box(T: Copy).get(...)`.
- **Exit Criteria**:
  - `docs/grammar.ebnf` matches the implemented parser 1-to-1 with zero unimplemented productions.
  - Target count: **~118/118** golden tests passing.

### M14 — First-Class `Arena(T)` / `Handle(T)` & SMT Ghost Heap Model
- **Goal**: Remove the hardcoded `arena_node_demo` stub and integrate generational arenas as true compiler-supported types with formal SMT semantics.
- **Dependencies**: M12, M13.
- **Core Files**: `src/sema.zig`, `src/tir_lower.zig`, `src/smt/vcgen.zig`, `src/codegen.zig`, `stdlib/arena.zig`.
- **Key Deliverables**:
  - Built-in method signatures and `CapSet` bindings for `Arena(T).init`, `withCapacity`, `deinit(sink self)`, `alloc(inout self, val)`, `get`, `set`, `remove`, `isAlive`, `len`.
  - Enforce `!pool.containsSecondClassRef(T)` on every `Arena(T)` instantiation and `sink` linearity on `deinit`.
  - SMT ghost tuple model `(alive, gen, vals, next_idx)` in `vcgen.zig`, enabling Z3 proofs of stale-handle invalidation.
  - Remove `arena_node_demo` from `src/sema.zig` and `src/codegen.zig` once `08_arena_handle_list.jig` is migrated to pure `.jig` `Arena(Node)` code.
- **Exit Criteria**:
  - Pure `.jig` doubly-linked list and graph examples compile, run, and verify under `--forbid-unsafe`.
  - Target count: **~128/128** golden tests passing.

### M15 — Verified Zero-GC Standard Library (`stdlib/`)
- **Goal**: Deliver a foundational, capability-minimal, Z3-verified standard library written in Jig itself.
- **Dependencies**: M14.
- **Core Files**: `stdlib/math.jig`, `stdlib/ring_buf.jig`, `stdlib/fixed_vec.jig`, `stdlib/byte_cursor.jig`, `stdlib/arena_list.jig`, `stdlib/io.jig`, `examples/frame_decoder.jig`.
- **Key Deliverables**:
  - Complete `spec fn` + `impl fn` implementations for all 6 stdlib modules, each shipping with a `.lock.json` manifest.
  - Refactor `examples/frame_decoder.jig` to consume `stdlib/byte_cursor.jig` and `stdlib/ring_buf.jig` under `--forbid-unsafe --lock-specs`.
- **Exit Criteria**:
  - Every `stdlib/*.jig` module passes `jig verify --forbid-unsafe --lock-specs=...` with zero refuted or unknown obligations.
  - Target count: **~145/145** golden tests passing.

### M16 — Incremental `Session` & Transactional Agent Daemon v1.0
- **Goal**: Harden `jig serve --agent` for 24/7 autonomous AI repair loops with bounded memory and atomic AST-span patching.
- **Dependencies**: M12.
- **Core Files**: `src/driver/session.zig` *(new)*, `src/agent/server.zig`, `docs/agent_protocol.json`, `tools/stress_daemon.py` *(new)*.
- **Key Deliverables**:
  - Two-tier allocator (`GPA` persistent cache + reusable per-request `ArenaAllocator`).
  - DAG incremental invalidation keyed on `ModuleInterfaceSummary.interface_hash`.
  - AST-span transactional `jig/patch_impl` and multi-declaration `jig/patch_batch` with temp-file + `posix.rename` and full rollback on syntax or `spec_hash` mismatch.
  - Real `jig/get_context_slice` populating `dependencies`, `spec_hash`, and `source_excerpt`.
  - Full schema alignment with `docs/agent_protocol.json` v1.0.
- **Exit Criteria**:
  - `python3 tools/stress_daemon.py` runs 5,000 `patch_impl -> check -> verify` cycles with `< 5 MB` RSS drift and `p99 < 50 ms` incremental verify.
  - Target count: **~155/155** tests passing.

### M17 — `jig lsp` Language Server
- **Goal**: Reuse `src/driver/session.zig` to deliver first-class IDE feedback with live Z3 diagnostics and counterexamples.
- **Dependencies**: M16.
- **Core Files**: `src/lsp/server.zig` *(new)*, `src/main.zig`.
- **Key Deliverables**:
  - `Content-Length` framed stdio JSON-RPC server (`jig lsp`).
  - `didOpen`/`didChange`/`didSave`, debounced background `publishDiagnostics` (including human-formatted Z3 counterexamples).
  - `hover` (showing resolved `TypeId`, `CapSet`, `spec_hash`, verification badge), `definition` (jumping between `spec fn` and `impl fn` and across `@import`), and `codeAction` (stub `impl fn` from `spec fn`, lock specs).
- **Exit Criteria**:
  - Automated LSP protocol smoke test (`tools/test_lsp.py`) validates framing, hover, go-to-definition, and live diagnostic updates.
  - Target count: **~162/162** tests passing.

### M18 — Reachability-Based TIR Monomorphizer (`MonoTir`)
- **Goal**: Eliminate all generics, interfaces, and module aliases before backend emission so backends compile purely concrete, laid-out machine code.
- **Dependencies**: M11, M13, M14.
- **Core Files**: `src/mono.zig` *(new)*, `src/tir.zig`.
- **Key Deliverables**:
  - Worklist specialization from `main` (and exported roots) keyed by `(module_id, decl_name, [ConcreteTypeId...])`.
  - Deterministic ABI-safe symbol mangling (`_J...`) and concrete `size`/`align`/field-offset layout table.
  - Global error-tag `u16` interning table and dead-function elimination.
- **Exit Criteria**:
  - Zero `type_param` or `interface_type` nodes remain anywhere in `MonoTirModule`.
  - Unit tests verify diamond generic instantiation deduplication and deterministic layout offsets for structs, tagged enums, and `Arena(T)` slots.

### M19 — Portable Freestanding C11 Backend & Differential Harness
- **Goal**: Break the runtime dependency on `zig build-exe` with a readable, portable C11 backend verified differentially against the Zig backend.
- **Dependencies**: M15, M18.
- **Core Files**: `src/backend/c11.zig` *(new)*, `src/main.zig` (`--backend=zig|c11`), `tools/diff_backends.py` *(new)*.
- **Key Deliverables**:
  - Clean C11 emission for structs, slices (`jig_slice_T`), optionals, error unions, generational `Arena(T)`, checked overflow traps (`__builtin_*_overflow`), wrapping unsigned ops, `#line` directives, and minimal static runtime header.
  - Direct invocation of system `cc` (`clang`/`gcc`) with zero Zig dependency.
  - Remove hardcoded `/home/spark/.local/zig/zig` probe in `src/codegen.zig`.
- **Exit Criteria**:
  - `python3 tools/diff_backends.py` reports **100% parity** (stdout, stderr, exit code) across all `pass/`, `verify-pass/`, and `stdlib/` programs between `--backend=zig` and `--backend=c11`.
  - Target count: **~175/175** tests passing.

### M20 — Direct Native SSA Backends (QBE IL & LLVM-C) & v1.0 Cutover
- **Goal**: Deliver ultra-fast direct native compilation (QBE IL, `< 15 ms` compile) and peak optimizing compilation (LLVM-C `-O3`), retiring Zig as the default backend.
- **Dependencies**: M19.
- **Core Files**: `src/backend/qbe.zig` *(new)*, `src/backend/llvm.zig` *(new)*, `src/main.zig` (`--backend=zig|c11|qbe|llvm`), `build.zig`.
- **Key Deliverables**:
  - QBE SSA IL emitter covering all `MonoTir` terminators, aggregates, checked overflow traps, and C FFI (`caps(unsafe_ffi)`).
  - Optional LLVM-C backend (feature-gated in `build.zig` via `-Denable-llvm`) emitting optimized native code and DWARF debug info.
  - Default `--backend` switched to `qbe` (with `c11` portable fallback and `zig` retained as legacy oracle until v1.1).
- **Exit Criteria**:
  - `python3 tools/diff_backends.py` achieves **100% parity** across all active backends (`zig`, `c11`, `qbe`, and `llvm` when enabled).
  - Target count: **185+** tests passing; clean v1.0 release benchmark recorded.

---

## 4. Technical Risk Register & Mitigations

| Risk | Severity | Affected Milestones | Mitigation |
| :--- | :--- | :--- | :--- |
| **Z3 nonlinear arithmetic timeouts (`*`, `div`, `mod`)** | High | M12, M15 | Keep per-obligation `--timeout-ms` hard-enforced (`unknown` -> `E_SMT_TIMEOUT`, never pass). Support `assert` proof hints, lemma calls, and lazy `BitVec` escalation only when bitwise/wrapping ops appear. |
| **Exponential generic monomorphization bloat** | Medium | M18, M19, M20 | Specialize strictly on reachable concrete tuples from `main`, deduplicate structurally identical instantiations, and cap recursion depth (`E_MONO_DEPTH_EXCEEDED`). |
| **C11 signed overflow & strict aliasing UB** | High | M19 | Never emit unchecked signed C `+`, `-`, `*`. Use `__builtin_add_overflow`/`__builtin_sub_overflow`/`__builtin_mul_overflow` for checked math, unsigned casts for `+%`/`-%`/`*%`, and `-fwrapv -fno-strict-aliasing` safety flags as secondary guard. |
| **Daemon memory fragmentation / leaks over 5k+ calls** | Medium | M16, M17 | Strict two-tier allocator (`GPA` + `.reset(.retain_capacity)` request `Arena`). Run `tools/stress_daemon.py` in CI to catch any accidental cache allocation leaks. |
| **Cross-backend integer division & shift divergence** | High | M19, M20 | Standardize `@divTrunc` (truncate toward zero) and `@rem` (sign of dividend) across Zig, C11, QBE, LLVM, and verify identical behavior in `tools/diff_backends.py` (note: document SMT `div`/`mod` Euclidean vs. truncating difference for negative dividends in `docs/specs/04`). |
| **Helium introducing unsound shortcuts under pressure** | Critical | All | Mandatory Neon audit on every `[NEON-ARCH]` gate + immutable `tests/golden/soundness/` suite + `AGENTS.md` Iron Laws. |
