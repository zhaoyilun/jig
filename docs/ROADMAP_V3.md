# Jig v3.0 Roadmap — Horizon 9–12 (Waves 9–12, Milestones M29–M36)

This roadmap continues directly from [docs/ROADMAP_V2.md](ROADMAP_V2.md) (M21–M28) after sign-off of commit `e9e0c64`. It closes every remaining soundness and backend-width gap discovered during the v2.0 architectural audit, adds neurosymbolic repair and Model Context Protocol (MCP) tooling informed by 2024–2026 verification literature (`ExVerus`, `Laurel`, `Fulminate`/`Bennet`, `AlphaVerus`, `Mariposa`), introduces parameterized/const generics, Hylo-style second-class `project`/`yield` projections, and Austral-style `linear struct` capabilities with `defer`/`errdefer`, and elevates the native toolchain (`f32`/`f64`/`i128`, DWARF/`#line`, cross-targets/WASI, optional `LLVM-18`) and flagship `examples/resp_kv/` to a live networked TCP server backed by verified zero-copy wire framing and hashed open-addressed storage.

---

## 1. Verified Baseline Sign-Off (`e9e0c64`)

All nine v2.0 verification gates pass cleanly on `origin/master` (`e9e0c64`, 23,618 LOC across `src/`, `stdlib/`, `runtime/`, and `examples/`):

| Gate | Command | Result | Notes |
| :--- | :--- | :--- | :--- |
| Compiler build | `zig build` | PASS | Zero-LLVM default build (Zig `0.13.0`) |
| Unit tests | `zig build test --summary all` | PASS (`6/6` steps, `45/45` tests) | Zero memory leaks; includes `types`, `tir`, live-Z3 `vcgen`, `tir_bridge`, `stdlib/arena.zig` |
| Golden E2E | `python3 tools/golden_runner.py` | PASS (`120/120`, `0` failed) | Includes soundness traps `S01`–`S25`, `S26`–`S30`, and native `test` E2E |
| Backend parity | `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`35/35`, `0` failed) | Includes `23_S26`, `24_S27`, live QBE ABI/aggregates/`Arena(T)`, and 3 trap tests |
| Agent daemon | `python3 tools/test_agent_daemon.py` | PASS (`10/10`) | `patch_impl -> check -> verify`: `163.26 ms` |
| LSP server | `python3 tools/test_lsp.py` | PASS (`13/13`) | Clean shutdown (`rc=0`, `0` stray PIDs) |
| Flagship `resp_kv` | `python3 tools/test_resp_kv.py` | PASS (`4/4` checks) | `protocol` 51/51, `store` 19/19, `router` 10/10 Z3 proved; `c11`/`qbe`/`zig` match 7-line RESP golden |
| Stdlib Z3 verify | `jig verify --forbid-unsafe --lock-specs` | PASS (`98/98` proved, `0` refuted) | `byte_cursor` 23/23, `fixed_vec` 22/22, `ring_buf` 35/35, `arena_list` 18/18; `clock`/`fs`/`env` rejected under `--forbid-unsafe` |
| Daemon stress | `python3 tools/stress_daemon.py` | PASS (`5,000` cycles, `12.74 s`) | RSS drift `+0.04 MB`, p99 `1.83 ms`, `0` stray PIDs |

*(Note: `python3 tools/bench_v1.py` also passes with `c11`: `203.97 ms`, `zig`: `2204.37 ms` (`10.81x` speedup), `--dump-qbe`: `10.97 ms`. `src/backend/llvm.zig` remains cleanly gated behind `-Denable-llvm=true` due to absent `llvm-18-dev` in the build container.)*

### Five Deep Architectural Ceilings Remaining After `e9e0c64`

1. **Verification Soundness & Solver Scaling Ceilings**:
   - *Modular `inout` call bug* (`src/smt/vcgen.zig:849-851, 1866-1901`): `.call` fails to Havoc `inout` arguments in caller `env_mut`, passes `&callee_env` as both `env` and `old_env` (turning `ensures x == old(x) + 1` into `(= x (+ x 1))` = `false` -> vacuous downstream proofs!), and `collectModifiedInExpr` omits `inout` call targets from `while`-loop Havoc sets.
   - *BitVec escalation hides overflow obligations* (`src/smt/tir_bridge.zig:1008-1039, 1434-1437`, `src/smt/vcgen.zig:2079-2095`): A single bitwise/shift op escalates the entire function to `BitVec(N)`, where checked `+`, `-`, `*` emit wrapping `bvadd`/`bvsub`/`bvmul` with zero `.arith_overflow` obligations and signed `/`/`%` omit `INT_MIN / -1` checks.
   - *Aggregate slice/array over-approximation* (`src/smt/vcgen.zig:1706-1719, 2228-2250`): Non-scalar slice/array reads and writes (`[N]?Handle(T)`, `[N]Struct`, `[]Enum`, `[]bool`) degrade to unconstrained `freshSymVal("elem_read")` and `arr_havoc`, and `evalSymEq` returns `null` for `.slice` and `.arena_val`.
   - *Direct AST bridge limits* (`src/smt/tir_bridge.zig:661-687, 783-784`): Rejects nested lvalue assignments (`s.data[i] = v`, `a.b.c = v`, `arr[i].f = v`), loop `break`/`continue`, `old(...)` in loop invariants, string/float literals, `i128`/`u128`, and generic `T` parameters; forces manual `buf.len <= 9223372036854775800` preconditions instead of a language-wide `isize::MAX` slice bound (`src/smt/vcgen.zig:1187`).
   - *Solver scaling & model decoding* (`src/smt/vcgen.zig:2490-2520`, `src/smt/model_parser.zig:227`): Spawns a fresh OS `z3 -smt2 -in` subprocess per obligation without deterministic `:rlimit`, backward Cone-of-Influence symbol pruning, or per-VC SHA-256 caching; `model_parser.zig:227` checks `startsWith("__havoc_")` instead of `{var}__havoc_{id}` and leaves algebraic/arena fields ungrouped.

2. **Borrow/Ownership & Native Backend Width/Runtime Ceilings**:
   - *Borrowed parameter sink leak* (`src/tir.zig:365-482`): `checkSinkLinearity` does not reject returning when an `.in` or `.inout` parameter was moved/sunk (allowing `store_arena_deinit(inout arena)` to free caller memory while leaving the caller handle live).
   - *Mutable slice aliasing gap* (`src/tir.zig:94-126`): `findCallBorrowConflict` only treats `.inout`/`.sink` modes as exclusive, permitting duplicate writable `[]T` slices passed as `in` without `E_MUT_ALIAS`.
   - *Backend width, tag & `const` bugs* (`src/backend/c11.zig:909, 978-988`, `src/backend/qbe.zig:1085, 1138-1163`, `src/tir_lower.zig:308-315`): Both native backends widen checked integer arithmetic to signed `int64_t` (missing `i8..u32` narrow overflows, `u64 >= 2^63` overflows, signed `INT_MIN / -1` in narrow widths, and unsigned `/ 0` or `% 0` traps); every `error.Tag` is hardcoded to `1` (ignoring `mono_mod.error_tags`); module-level `const` identifiers fall back to `.const_str = id.name` (emitting a string pointer instead of the constant value).
   - *Fixed `Arena` capacity & `u32` generation wrap* (`src/backend/c11.zig:205-229`, `src/backend/qbe.zig:69-93`, `stdlib/arena.zig`): `JigDynArena` panics at 64 fixed slots, leaves `Arena(T).withCapacity(n)` unlowered, and does not retire slots when `gens[idx] == UINT32_MAX` (risking a theoretical physical ABA wrap contradicting the unbounded monotonic SMT `Int` axiom).

3. **Neurosymbolic Repair, Contract Testing & Agent Protocol Ceilings**:
   - *Custom daemon protocol & coarse caching* (`src/agent/server.zig:124-190, 473-483`, `src/driver/session.zig:257`, `src/diag.zig:100`): No standard Model Context Protocol (`jig serve --mcp`) server; daemon `jig/build` calls single-module `mono.monomorphize` instead of `monomorphizeModules`; proof cache keys on whole-file `"__module__"`; `Session.invalidateDownstream` is only 1-hop; `Diagnostic.context_slice.dependencies` is hardcoded to `[]`.
   - *No automated failure triage, vacuity gate, or repair sketches*: Missing ExVerus-style reachability triage (`"true_bug"` vs `"non_inductive_invariant"`), Z3 unsat-core vacuity checking (`E_SMT_VACUOUS_SPEC`), Laurel AST repair placeholders (`/* @JIG_REPAIR_HERE ... */`), and `Post2Exe` (`example(...)` / `reject_example(...)`) Surface-C spec fidelity checks.
   - *Scalar-only fuzzing & replay* (`src/test_runner.zig:460-491, 522-528`): `isFuzzableType` skips all slices, arrays, structs, enums, optionals, error unions, `Arena(T)`, and `inout` parameters (skipping 100% of `stdlib/` containers and `resp_kv`); no CN/Fulminate `--check-contracts` full-stack runtime oracle instrumentation; naive `rewriteContractText` breaks on `old(v.len)`.

4. **Generics, Second-Class Container Ergonomics & Linear Resource Ceilings**:
   - *Uninstantiable user generics & `T.method` bug* (`src/parser.zig:700-713, 1383`, `src/mono.zig:506, 1025`, `src/sema.zig:610-624, 1897-1917, 2098`): Generic structs/enums cannot be parsed in type expressions or struct literals (`FixedVec(i64, 32)`); no const generics (`const N: usize`); `T.method(...)` inside generic functions never enters `call_targets` or rewrites in `mono.zig`; `interface` lacks `Self`, full param conformance checking, and `requires`/`ensures` Liskov behavioral contracts.
   - *Second-class ergonomics & leak safety* (`src/sema.zig:1646`, `src/tir.zig:451`): Rejects purely stack-local slice view structs and parameter-tied subslice returns; no Hylo-style `project`/`yield` in-place projections; affine-only `sink` allows silently leaking unclosed `Arena(T)` or OS handles without `linear struct` (`E_UNCONSUMED_LINEAR_VALUE`) or `defer`/`errdefer`.
   - *Flat package namespaces* (`src/pkg.zig:111-134, 230-260`, `src/sema.zig:142`): Stem-based `module_id` causes cross-package collisions; `jig.toml` allows only 1-hop flat paths and does not propagate `[policy] forbid_unsafe = true` or default `manifest.entry`.

5. **Production Native Toolchain, Network Stdlib & Flagship Server Ceilings**:
   - Missing `f32`/`f64`/`i128`/`u128` native codegen, `#line`/DWARF `.loc` source-line panic diagnostics, `@embedFile`-bundled `runtime/jig_os.c` (currently coupled to `std.fs.cwd()`), standard C FFI slice ABI, cross-compilation `--target` (including `wasm32-wasi` and `freestanding-c11`), and real `LLVM-18` backend (`src/backend/llvm.zig`).
   - Missing `io.net` POSIX TCP/poll runtime, verified zero-copy `stdlib/wire.jig` (`traversal_budget`), `stdlib/utf8.jig`, and collision-probing `stdlib/hash_map.jig`. `examples/resp_kv/` currently executes an in-memory 7-frame demo using direct caller-supplied slot indices (`slot = 0`) and first-byte command matching.

---

## 2. Dependency DAG (Waves 9–12)

```mermaid
flowchart LR
    subgraph W9["Wave 9 — Soundness & Fast SMT"]
        M29["M29: Sound inout Calls,\nExact BitVec/Native Arithmetic,\nBorrow & Arena Hardening"]
        M30["M30: Columnar Aggregate SMT,\nNested Lvalues, struct invariant,\nPersistent Z3 & Per-VC Cache"]
        M29 --> M30
    end

    subgraph W10["Wave 10 — Neurosymbolic Repair & MCP"]
        M31["M31: ExVerus Triage,\nVacuity Gate, Laurel Sketches\n& @example (Post2Exe)"]
        M32["M32: Fulminate --check-contracts,\nBennet Structured/Stateful Fuzz,\nMCP Server & try_candidates"]
        M31 --> M32
    end

    subgraph W11["Wave 11 — Generics, Projections & Linearity"]
        M33["M33: Generic struct/enum,\nConst Generics & Self\nLiskov Interfaces"]
        M34["M34: Hylo project/yield,\nlinear struct, defer/errdefer,\nNamespaced Workspaces"]
        M33 --> M34
    end

    subgraph W12["Wave 12 — Exact Toolchain, Net & TCP resp_kv"]
        M35["M35: f64/i128, DWARF/#line,\nEmbedded RT, --target/WASI\n& Optional LLVM-18 + Coverage"]
        M36["M36: std/wire, utf8, HashMap,\nLinear std/net TCP/Poll &\nLive TCP resp_kv v3.0"]
        M35 --> M36
    end

    M30 --> M31
    M30 --> M33
    M32 --> M35
    M34 --> M35
    M34 --> M36
```

---

## 3. Milestone Cards (M29–M36)

### M29 — Sound Modular `inout` VCGen, Width-Exact BitVec/Native Arithmetic & Borrow/Arena Hardening
- **Goal**: Close every P0 soundness defect in modular calls, BitVec overflow obligations, borrow/sink checks, native arithmetic widths, error tag propagation, `const` lowering, and `Arena` lifetime/generation safety.
- **Dependencies**: `e9e0c64`.
- **Core Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/tir.zig`, `src/tir_lower.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `stdlib/arena.zig`, `stdlib/byte_cursor.jig`, `stdlib/fixed_vec.jig`, `examples/resp_kv/store.jig`.
- **Spec**: [docs/specs/12_sound_modular_vcgen_and_fast_smt.md](specs/12_sound_modular_vcgen_and_fast_smt.md) §1, §2, §4.
- **Key Deliverables**:
  - Split `callee_old_env` / `callee_post_env` for `.call`, Havoc caller `inout` targets (and merge under branch `pc`), and track `inout` call targets in `collectModifiedInExpr`.
  - Restore `.arith_overflow` and signed `INT_MIN / -1` obligations in `BitVec` mode; add clean-slate `assert(<expr>) by(bv);` sub-queries.
  - Enforce `E_SINK_BORROWED_PARAM` at `Terminator.ret`; mark mutable `[]T` slices exclusive in `findCallBorrowConflict` (`E_MUT_ALIAS`).
  - Dynamic `2x` `realloc` growth + `Arena(T).withCapacity(n)` + `UINT32_MAX` slot retirement in `JigDynArena` and `stdlib/arena.zig`.
  - Width-exact `i8..u64` checked `+`, `-`, `*`, `/`, `%` helpers and unsigned `/ 0` traps, true `mono_mod.error_tags` values, and true module-level `const` lowering.
- **Exit Criteria**:
  - Adversarial traps `S31`, `S32`, `S33`, `S37`, `S38`, `S39`, `S40` pass with zero regressions on `S01`–`S30`.
  - `stdlib/byte_cursor.jig` and `stdlib/fixed_vec.jig` contracts strengthened to use `old(...)` and pass Z3 `--lock-specs`.

### M30 — Columnar Aggregate Slice SMT, Nested Lvalues, `struct invariant` & Persistent Cached Z3 Engine
- **Goal**: Bring `[N]?Handle(T)` / `[N]Struct` arrays, nested mutations, loop `break`/`continue`/`old(...)`, and Flux-style `struct invariant`s into decidable quantifier-free `QF_AUFLIA`, backed by a fast deterministic persistent Z3 engine and per-VC SHA-256 caching.
- **Dependencies**: M29.
- **Core Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/smt/z3_pipe.zig` *(new)*, `src/smt/model_parser.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/interface_summary.zig`, `src/spec_lock.zig`, `src/driver/session.zig`, `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`.
- **Spec**: [docs/specs/12_sound_modular_vcgen_and_fast_smt.md](specs/12_sound_modular_vcgen_and_fast_smt.md) §3, §5.
- **Key Deliverables**:
  - Reuse `SymArenaVals` columnar SoA representation for non-scalar slices/arrays (`[N]?Handle(T)`, `[N]Struct`, `[]Enum`, `[]bool`) and tighten default `slice.len <= isize::MAX`.
  - Recursive `VcLvalue` (`s.data[i] = v`, `a.b.c = v`, `arr[i].f = v`), `old(...)` in loop invariants, and `break`/`continue` `LoopExitState` joining.
  - Quantifier-free `pub struct S invariant <expr>; { ... }` checked on construction/mutation/return (`E_SMT_STRUCT_INVARIANT_FAILED`) and locked in `spec_lock.zig` alongside public `struct`/`enum`/`error_set`/`interface` layouts.
  - Deterministic `:rlimit` + `:smt.random_seed 0`, backward Cone-of-Influence symbol pruning, persistent `(push)/(pop)` `Z3Session` pipe, `.jig-cache/vc/<ab>/<sha256>.json` cache across CLI/daemon/LSP, and `model_parser.zig` Havoc/aggregate grouping fixes.
- **Exit Criteria**:
  - Traps `S34`, `S35`, `S36` pass; zero `forall` in `src/smt/vcgen.zig`; `jig verify` warm cache hit `< 20 ms` on `stdlib/ring_buf.jig` and cold persistent pipe faster than M28 baseline.

### M31 — ExVerus Counterexample Triage, Unsat-Core Vacuity Gate, Laurel Sketches & `@example` (`Post2Exe`)
- **Goal**: Upgrade verifier diagnostics from raw SMT failures into machine-actionable neurosymbolic guidance with built-in vacuity detection and executable spec-fidelity checks.
- **Dependencies**: M30.
- **Core Files**: `src/smt/triage.zig` *(new)*, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/diag.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/spec_lock.zig`, `src/agent/server.zig`, `docs/agent_protocol.json`.
- **Spec**: [docs/specs/13_neurosymbolic_repair_contract_testing_and_mcp.md](specs/13_neurosymbolic_repair_contract_testing_and_mcp.md) §1–§2.
- **Key Deliverables**:
  - 3-step Havoc-free BMC triage attaching `triage: { verdict, action_hint, unconstrained_modifies, blamed_clause_span }` to failed loop/call obligations.
  - Entry satisfiability vacuity check (`E_SMT_VACUOUS_SPEC`) and non-constraining `ensures` warning (`W_VACUOUS_ENSURES`, error under `--strict-specs`).
  - Full `Diagnostic.context_slice.dependencies` population, Laurel `jig/get_repair_sketch` / `--repair-sketch` AST placeholder emitter, and spec-locked `example(...) == ...;` / `reject_example(...);` (`Post2Exe`) executable clauses.
- **Exit Criteria**:
  - Traps `S41` and `S42` pass; `docs/agent_protocol.json` validates against `python3 -m json.tool` and matches live `jig verify --format=json` output.

### M32 — CN/Fulminate `--check-contracts`, Bennet Structured/Stateful Fuzzing & Native MCP Server
- **Goal**: Turn formal contracts into full-stack runtime test oracles and structured container fuzzers, fix daemon multi-module/invalidation bugs, and expose Jig directly to any MCP-compatible coding agent.
- **Dependencies**: M31.
- **Core Files**: `src/contract_instr.zig` *(new)*, `src/test_runner.zig`, `src/driver/session.zig`, `src/agent/server.zig`, `src/mcp/server.zig` *(new)*, `src/main.zig`, `tools/test_mcp.py` *(new)*.
- **Spec**: [docs/specs/13_neurosymbolic_repair_contract_testing_and_mcp.md](specs/13_neurosymbolic_repair_contract_testing_and_mcp.md) §3–§4.
- **Key Deliverables**:
  - TIR-level `--check-contracts` instrumentation pass (default-on in `jig test`) checking `requires`, `old(...)` snapshots, loop `invariant`s, `struct invariant`s, and `ensures` across every call frame.
  - Bennet interval-narrowed SplitMix64 generator supporting slices, `[N]T`, structs, enums, `?T`, `Err!T`, and stateful `inout` operation sequences (`init` + `1..16` ops), plus AST-based `old(expr)` lowering and structured `--replay-ce`.
  - Transitive BFS `Session.invalidateDownstream` and multi-module daemon `jig/build`.
  - Native `jig serve --mcp` stdio server (`initialize`, `tools/list`, `tools/call`, `resources/list`, `resources/read`) and zero-disk-write parallel `jig/try_candidates` ("Treefinement").
- **Exit Criteria**:
  - Traps `S43`, `S44`, `S45` pass; `jig test --fuzz=200` actively exercises `stdlib/byte_cursor.jig`, `fixed_vec.jig`, `ring_buf.jig`, and `arena_list.jig` (0 skipped); `python3 tools/test_mcp.py` exits `0`.

### M33 — Parameterized Generic `struct`/`enum`, Const Generics `const N: usize` & `Self` Liskov Interfaces
- **Goal**: Replace hardcoded monomorphic containers (`FixedVec16`, `RingBuf16`) with true reusable verified generics and contract-bearing `interface`s.
- **Dependencies**: M30.
- **Core Files**: `src/ast.zig`, `src/parser.zig`, `src/types.zig`, `src/sema.zig`, `src/interface_summary.zig`, `src/spec_lock.zig`, `src/tir_lower.zig`, `src/mono.zig`, `stdlib/fixed_vec.jig`, `stdlib/ring_buf.jig`.
- **Spec**: [docs/specs/14_generics_projections_and_linear_capabilities.md](specs/14_generics_projections_and_linear_capabilities.md) §1.
- **Key Deliverables**:
  - Full `struct Name(T: Bound, const N: usize)` / `enum Name(T)` declarations, type expressions, struct literals, unambiguous call-site inference, multi-param `generic_params` in summaries/locks, and recursive `substituteTypeWithPool` in `mono.zig`.
  - `Self` + `requires`/`ensures` on `interface` methods, full param mode/type/cap conformance checks, `T.method(...)` rewriting in `mono.zig`, and Liskov behavioral subtyping enforcement (`E_IFACE_CONTRACT_WEAKENED`).
  - Generic `FixedVec(T, N)` and `RingBuf(T, N)` in `stdlib/` (keeping `FixedVec16` / `RingBuf16` aliases for backward compatibility).
- **Exit Criteria**:
  - Trap `S46` passes; generic `FixedVec(u8, 32)` and `T.method` dispatch achieve 100% parity across `zig`, `c11`, and `qbe`.

### M34 — Hylo-Style Projections (`project`/`yield`), `linear struct`, `defer`/`errdefer` & Namespaced Workspaces
- **Goal**: Eliminate second-class container boilerplate without `'a` lifetimes, enforce leak-free linear OS/memory resource cleanup across all error paths, and enable multi-package transitive workspaces.
- **Dependencies**: M33.
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/types.zig`, `src/sema.zig`, `src/tir.zig`, `src/tir_lower.zig`, `src/borrow_check.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/pkg.zig`, `src/loader.zig`, `src/mono.zig`, `src/main.zig`.
- **Spec**: [docs/specs/14_generics_projections_and_linear_capabilities.md](specs/14_generics_projections_and_linear_capabilities.md) §2–§3.
- **Key Deliverables**:
  - Lexically scoped `project fn ... -> [inout] Elem { ... yield place; [epilogue] }` + `with (inout x = proj(...))` inlining directly to `tir.Place` + post-`yield` invariant check (zero `'a` lifetimes).
  - Stack-local slice view structs (still forbidding escape into `Arena`/globals/`inout` outer fields) and parameter-tied slice returns (`@borrows(s)`).
  - `linear struct` non-droppable tokens (`E_UNCONSUMED_LINEAR_VALUE`) plus lexical LIFO `defer` / error-path `errdefer` verified in `tir.zig` and `vcgen.zig`.
  - Package-namespaced `module_id` (`<pkg>::<rel_path>`), transitive `jig.toml` dependency DAGs, recursive `src/**/*.jig` Merkle lockfiles, enforced `[policy] forbid_unsafe = true`, and zero-arg workspace commands.
- **Exit Criteria**:
  - Traps `S47`, `S48` pass; colliding `pkg_a/types.jig` + `pkg_b/types.jig` workspace builds, verifies, and runs cleanly across `zig`, `c11`, and `qbe`.

### M35 — Complete Native Toolchain (`f32`/`f64`/`i128`, DWARF/`#line`, Embedded RT, `--target`/WASI & Live `LLVM-18`)
- **Goal**: Bring Jig's native backends to production completeness with exact floating-point and 128-bit arithmetic, source-line debugging, location-independent runtime linking, cross-compilation, and real `LLVM-18` codegen with optional fuzz coverage.
- **Dependencies**: M32, M34.
- **Core Files**: `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/backend/llvm.zig`, `runtime/jig_os.c`, `runtime/jig_ffi.h` *(new)*, `build.zig`, `src/main.zig`, `tools/diff_backends.py`.
- **Spec**: [docs/specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md) §1.
- **Key Deliverables**:
  - Full `f32`/`f64` (IEEE-754, QBE `s`/`d`) and `i128`/`u128` codegen in `c11.zig` and `qbe.zig`.
  - `#line` (C11) and `.file`/`.loc` DWARF (QBE `--debug`) plus `(file, line)` panic messages.
  - `@embedFile` bundling of `runtime/jig_os.c` (eliminating `std.fs.cwd()` coupling) and standard `JigSlice` C ABI header `runtime/jig_ffi.h`.
  - `--target=native|x86_64-linux|aarch64-linux|riscv64-linux|wasm32-wasi|freestanding-c11`.
  - Real `LLVM-18` C-API emission + `LLVMVerifyModule` + `default<O2>` + optional `--fuzz-coverage` SanitizerCoverage hook under `-Denable-llvm=true` (zero LLVM dependency in default `zig build`).
- **Exit Criteria**:
  - Invoking `zig-out/bin/jig` from `/tmp` compiles and runs `stdlib/clock.jig` cleanly; `freestanding-c11` compiles with `-ffreestanding -nostdlib -c`; `diff_backends.py --backends=zig,c11,qbe` (plus `llvm` where `llvm-18-dev` is installed) passes **100%** including float/`i128` fixtures.

### M36 — Verified `std/wire`, `std/utf8`, `std/hash_map`, Linear `std/net` & Live TCP `resp_kv` v3.0
- **Goal**: Ship production-grade zero-GC protocol, UTF-8, hash-map, and linear TCP stdlib modules, and upgrade `examples/resp_kv/` into a real networked RESP2 key-value server verified end-to-end.
- **Dependencies**: M34, M35.
- **Core Files**: `stdlib/wire.jig` *(new)*, `stdlib/utf8.jig` *(new)*, `stdlib/hash_map.jig` *(new)*, `stdlib/net.jig` *(new)*, `runtime/jig_os.c`, `examples/resp_kv/{protocol,store,router,server,main}.jig`, `tools/test_resp_kv.py`.
- **Spec**: [docs/specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md) §2–§3.
- **Key Deliverables**:
  - `stdlib/wire.jig` with Z3-proved `traversal_budget` amplification immunity; `stdlib/utf8.jig` validator; collision-probing FNV-1a open-addressed `stdlib/hash_map.jig` verified via Wave 9 columnar slice SMT.
  - Audited POSIX TCP/poll shims in `runtime/jig_os.c` wrapped by `linear struct TcpListener` / `TcpStream` in `stdlib/net.jig` (`caps(io.net)`, rejected under `--forbid-unsafe`).
  - 5-module FCIS `examples/resp_kv/` v3.0 supporting full signed RESP2 (`PING`, `ECHO`, `SET`, `GET`, `DEL`, `INCR`, `DECR`, `EXISTS`), real hashed collision-probing `[64]?Handle(KvEntry)` store, `--stdio-demo` (3-backend parity), and live `--listen 127.0.0.1:<port> [--max-requests=N]`.
- **Exit Criteria**:
  - Traps `S49` and `S50` pass; `tools/test_resp_kv.py` passes Z3 verification, `--lock-specs`, `interface_hash` invariance, `jig test --fuzz=500`, 3-backend `--stdio-demo` parity, and live Python `socket` TCP tests (including hash collisions, negative `INCR`, malformed frames, pipelining, and 0 leaked PIDs/FDs).

---

## 4. Technical Risk Register & Anti-Shortcut Rules

All seven **Iron Laws** from [AGENTS.md](../../AGENTS.md) §4 remain mandatory across Waves 9–12, plus five v3.0-specific anti-shortcut prohibitions:

| Risk | Severity | Milestones | Mandatory Mitigation / Ban |
| :--- | :--- | :--- | :--- |
| Re-introducing `forall` quantifiers for aggregate slices or `struct invariant` | Critical | M29, M30, M36 | `rg -n "forall" src/smt/vcgen.zig` must remain **0 matches**. Use columnar `SymArenaVals` arrays and ground `select` bounds only. |
| Weakening existing contracts to satisfy M29 `inout` / BitVec checks | Critical | M29, M30 | Do not delete `old(...)` or widen bounds to make Z3 pass. Fix the verifier (`S31`–`S33`), not the specs. |
| Fake/heuristic ExVerus triage or hardcoded MCP responses | High | M31, M32 | `triage.verdict` must come from an actual `k = 3` Havoc-free BMC Z3 query; `src/mcp/server.zig` must invoke the real shared `Session`, `Sema`, `vc_cache`, and `Z3Session`. |
| Mocked `LLVM-18` output or dummy TCP loopback in `resp_kv` | High | M35, M36 | Keep `llvm.zig` strictly behind `-Denable-llvm=true` with real `LLVMVerifyModule` when `llvm-18-dev` is installed; `tools/test_resp_kv.py` must connect over a real OS `AF_INET` TCP socket to the compiled `resp_kv` process. |
| Weakening any prior negative test or `.lock.json` | Critical | All | Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S30*`, or `examples/frame_decoder.lock.json`. Regenerate `stdlib/*.lock.json` / `examples/resp_kv/*.lock.json` strictly when strengthening/upgrading specs in M29/M33/M36. |
