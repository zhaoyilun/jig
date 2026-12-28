# AGENTS.md — Operational Guide for Neon & Helium on Jig

This file is the authoritative root instruction manual for multi-agent engineering on **Jig** (`.jig`), an AI-native, zero-GC, capability-tracked, formally verified systems programming language written in **Zig 0.13.0** and verified via **Z3 4.8.12**.

Read this file first before planning or implementing any ticket in Milestones **M10–M20**.

---

## 1. Project Mission & Non-Negotiable Architectural Pillars

Jig exists to make LLM-assisted systems programming **locally decidable, sound, and tamper-resistant**. Every change must preserve seven foundational pillars:

1. **Physical `spec fn` / `impl fn` Separation + SHA-256 `spec-lock`**:
   - Function contracts (parameter pass modes, types, `caps(...)`, `requires`, `ensures`) live in `spec fn` declarations independent of `impl fn` bodies.
   - `src/spec_lock.zig` hashes canonicalized specs via SHA-256. Neither CLI `--lock-specs` nor daemon `patch_impl` may ever weaken a locked spec.
2. **Explicit Transitive Capability Lattice (`CapSet`)**:
   - Every function declares mandatory `caps(pure | alloc | io.fs | io.net | io.stdin | io.stdout | io.stderr | clock | env | unsafe_ffi)`.
   - Safe code forbids module-level mutable `var` (`E_GLOBAL_MUT_VAR`) and bare `anytype` (`E_FORBIDDEN_ANYTYPE`). Global `--forbid-unsafe` rejects all `unsafe { ... }` blocks and `unsafe var` declarations.
3. **Second-Class References + Generational `Arena(T)` / `Handle(T)`**:
   - Slices and `inout` borrows are second-class: they cannot escape via return values, struct fields of `inout` parameters, `Arena(T)`, or globals.
   - Cyclic graphs and long-lived mutable structures use generational `Arena(T)` and `Handle(T)` instead of GC or lifetime annotations.
4. **Sound Weakest-Precondition / Symbolic VCGen Verification (Z3)**:
   - Verification uses hybrid unbounded `Int` arithmetic with automatic overflow/div-by-zero obligations and lazy signed/unsigned `BitVec(N)` encoding for bitwise/wrapping operations.
   - Loop verification cuts at loop headers and Havocs every modified local (`modifies_locals`). Call verification is strictly modular against callee `spec fn` contracts.
5. **Opaque Cross-Module Compilation (`ModuleInterfaceSummary`)**:
   - `src/interface_summary.zig` strips all `impl fn` bodies when building module summaries. Editing an `impl fn` body in a callee module must **never** change its `interface_hash`.
6. **Machine-First JSON Diagnostics & Persistent Agent/LSP Daemons**:
   - All diagnostics follow `docs/agent_protocol.json` with exact byte/line spans, `conflict_chain`, Z3 `counterexample` models, and minimal `context_slice` payloads.
7. **Backend Independence (Zero-LLVM, Minimal TCB)**:
   - Jig transitions from the Zig 0.13.0 prototype backend (`src/codegen.zig`, retired in M50) to TIR monomorphization (`src/mono.zig`) targeting **Proof-Directed Freestanding/Hosted C11** (`restrict` + Z3 check elision) and **Fast Native QBE SSA IL** (`< 15 ms` inner loop) — with zero heavy C++ `libLLVM` dependency (`src/backend/llvm.zig` stub retired in M43) and 100% differential parity across backends.

---

## 2. Current Repository Map (Operational M0–M9 vs. Landed v1.0 Skeletons)

Understand which files are **currently wired into the CLI executable** and which files are **newly landed v1.0 core skeletons** ready to be wired during M10–M12.

### 2.1 Operational M0–M9 Pipeline (Wired into `zig-out/bin/jig`)

| Path | Role | Known Prototype Debt (Closed in M10–M20) |
| :--- | :--- | :--- |
| `src/main.zig` | CLI entrypoint (`check`, `verify`, `build`, `run`, `lock-specs`, `interface-summary`, `serve`) | Only `main.zig` drives `sema` + `verifier` + `codegen`; lacks shared `Session` |
| `src/lexer.zig` | Zero-copy tokenizer | Missing `0x`/`0b` ints, float literals, `///` doc comments, string escape validation, `~` |
| `src/parser.zig` | Recursive-descent parser | Operator precedence bug in `parseAdd` (mixes bitwise ops with `+`/`-`); missing `enum`, `match`, `for`, `catch`, multi-param generics, full decl byte spans |
| `src/ast.zig` | AST definitions (`Module`, `TopDecl`, `Stmt`, `Expr`, `TypeExpr`) | Needs `enum`, `match`, `for`, `catch`, `error_set`, multi-generic params, and full `decl_byte_end` spans |
| `src/sema.zig` | Eager declaration indexing, `spec`/`impl` check, cap propagation, shallow escape/alias | **No expression type checker** (`E_TYPE_MISMATCH` never emitted); shallow `local_slices` escape tracking |
| `src/jir.zig` | Flat declaration bucket struct (`JirModule`) | Not a real CFG/SSA IR; superseded by `src/tir.zig` |
| `src/smt/verifier.zig` | Legacy M3–M9 Z3 verifier | **Unsound shortcuts**: drops `while` mutations (no Havoc), drops `.call` (maps to `"0"`), ignores branch mutations on non-returning `if`, hardcodes `{arr}_len`, unsigned-only `BitVec` |
| `src/codegen.zig` | Zig 0.13.0 emitter | Stubs `Arena(T)` -> `ArenaAllocator` and `Handle(T)` -> `usize`; hardcoded `arena_node_demo` and `/home/spark/.local/zig/zig` probe |
| `src/loader.zig` | DFS cycle detection (`E_CIRCULAR_IMPORT`) | Loads full ASTs repeatedly instead of using `Session` cache |
| `src/interface_summary.zig` | Opaque SHA-256 summary generator | Missing full parameter/return types, generic bounds, and `enum`/`const` public headers |
| `src/spec_lock.zig` | SHA-256 `spec fn` lock manifest | Covers `spec fn`; extend to cover locked `interface` and public `struct` layouts |
| `src/diag.zig` | JSON & human diagnostic formatter | `context_slice.dependencies` always empty `[]` |
| `src/agent/server.zig` | Stdio JSON-RPC 2.0 daemon | Uses single unbounded `ArenaAllocator`, naive string-search `patch_impl`, does not load imports, diverges from `docs/agent_protocol.json` |
| `stdlib/arena.zig` | Standalone Zig reference `Arena(T)` / `Handle(T)` | Not yet lowered directly from `.jig` syntax |

### 2.2 Newly Landed v1.0 Core Skeletons (Unit-Tested, Ready for Integration)

These three modules are **compiled and tested by `zig build test`** (imported from `src/main.zig`'s test block), and establish the exact contracts for Horizon 1–4:

| Path | Key Symbols | Purpose |
| :--- | :--- | :--- |
| `src/types.zig` | `CapBit`, `CapSet`, `TypeId`, `IntMeta`, `TypeInfo`, `TypePool`, `canImplicitlyCoerce`, `containsSecondClassRef` | Canonical interned type system, strict no-implicit-widening policy, transitive cycle-safe second-class reference check, and bitset capability lattice |
| `src/tir.zig` | `LocalDecl`, `Place`, `Projection`, `classifyPlaceOverlap`, `findCallBorrowConflict`, `BasicBlock`, `Terminator`, `LoopInfo`, `TirFn`, `computeLoopModifies`, `checkSinkLinearity`, `validateCfg` | CFG Typed IR with disjoint struct-field borrow algebra, loop modifies computation, and forward may-be-moved `sink` linearity dataflow pass |
| `src/smt/vcgen.zig` | `SmtSort`, `VcType`, `VcExpr`, `VcStmt`, `VcContract`, `VcFn`, `SymVal`, `mergeSymValIte`, `VcGenerator`, `ProofObligation`, `verifyFnWithZ3` | Sound symbolic/WP verification condition generator with early-return path strengthening, recursive `ite` branch merging, loop-header Havoc, modular call contract verification, slice `.len` modeling, and signed/unsigned `BitVec(N)` semantics (verified against live Z3 4.8.12) |

### 2.3 Planned Modules (Created During M10–M20)

| Path | Milestone | Responsibility |
| :--- | :--- | :--- |
| `src/tir_lower.zig` | M11 | Translates type-annotated AST into validated `tir.TirModule` |
| `src/borrow_check.zig` | M11 | Runs full escape, disjoint-borrow, and linear `sink` passes over `TirModule` |
| `src/smt/tir_bridge.zig` | M12 | Lowers `TirModule` + `ModuleInterfaceSummary` contracts into `vcgen.VcFn` |
| `src/driver/session.zig` | M16 | Shared two-tier allocator incremental session for CLI, daemon, and LSP |
| `src/lsp/server.zig` | M17 | `Content-Length` stdio LSP server (`hover`, `definition`, `codeAction`, `publishDiagnostics`) |
| `src/mono.zig` | M18 | Reachability-based TIR monomorphizer producing `MonoTirModule` |
| `src/backend/c11.zig` | M19 | Portable freestanding C11 backend (zero Zig dependency) |
| `src/backend/qbe.zig` | M20 | Direct native SSA backend via QBE IL |
| `src/backend/llvm.zig` | M20 | *(Stub — retired in M43 in favor of Proof-Directed C11 + QBE; zero LLVM dependency)* |

---

## 3. Neon vs. Helium Division-of-Labor Protocol

When executing tickets from `docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md`, follow this strict two-tier workflow:

### 3.1 Neon Responsibilities (`[NEON-ARCH]` — Planner, Reviewer & Soundness Auditor)
- **Freeze interfaces before delegation**: Verify exact struct signatures, error codes, and cross-file contracts before handing `[HELIUM-IMPL]` tickets to Helium.
- **Own soundness-critical algorithms**: Directly author or line-by-line review changes in `src/types.zig`, `src/sema.zig` (bidirectional type rules & generics), `src/tir_lower.zig`, `src/borrow_check.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, and `src/mono.zig`.
- **Write adversarial negative tests**: Before marking any milestone complete, add trap tests targeting the exact bugs a naive executor might miss (loop value leaks, unmerged branch mutations, signed negative shifts, intermediate width overflows, nested slice escapes, tampered spec hashes).
- **Gate every wave transition**: Reject any diff that violates the Iron Laws below, even if existing tests pass.

### 3.2 Helium Responsibilities (`[HELIUM-IMPL]` — Bounded Executor)
- **Execute one atomic ticket at a time**: Stay strictly within the files and symbols named in the ticket. Do **not** redesign `TypePool`, `TirFn`, or `VcGenerator` interfaces without escalating to Neon.
- **Mechanical & well-specified implementation**:
  - Lexer/Parser rules following `docs/specs/01_language_and_grammar_v1.md`
  - AST-to-`TypePool` and AST-to-`TIR` boilerplate cases following `docs/specs/02` and `03`
  - Standard library `.jig` modules following exact signatures in `docs/specs/05`
  - JSON-RPC / LSP framing and protocol fields following `docs/specs/06`
  - Backend emitter instruction mappings following `docs/specs/07`
  - Golden fixture creation and runner scripts following `VERIFICATION_AND_TEST_MATRIX.md`
- **Escalate immediately if blocked**: If a ticket reveals a missing spec rule, an unexpected Z3 `unknown`, or two failed verification attempts, stop and hand back to Neon with the exact compiler output and minimal reproducer.

### 3.3 Hand-Off Checklist (End of Every Ticket)
1. Summarize changed files and new symbols.
2. Quote the exact output summary of all 4 gate commands (Section 5).
3. Confirm no existing `.lock.json` or negative golden test was weakened.
4. State whether `git status` is clean of temporary/debug artifacts.

---

## 4. Eight Non-Negotiable Anti-Shortcut Rules ("Iron Laws")

1. **No Dummy SMT Fallbacks**: Never encode an unhandled AST/TIR expression or call as `"0"`, `"true"`, or `"false"` in `src/smt/`. Emit an explicit diagnostic (`E_SMT_UNSUPPORTED_CONSTRUCT`) or a sound fresh unconstrained symbol (for opaque calls with no postcondition) until proper lowering exists.
2. **Zero Backend Type-Error Delegation**: Every type mismatch, field lookup error, arity error, immutable assignment, literal overflow, and non-exhaustive match **must** be rejected during `jig check`, never left for `zig build-exe` / `cc` / `qbe` to fail with `E_CODEGEN_FAILED`.
3. **Never Weaken Specs, Locks, or Negative Tests**: Do not alter existing `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/*`, or `examples/*.lock.json` to hide a regression. Fix the compiler instead.
4. **Paired Positive + Adversarial Testing**: Every new language rule, borrow check, VCGen rule, or backend lowering rule must ship with at least one positive test and at least one adversarial negative test proving the error code fires with valid JSON schema fields.
5. **Respect Zig 0.13.0 Module Boundaries & Allocator Lifetimes**:
   - Zig 0.13.0 forbids `@import("../...")` outside a root source file's directory. Test files outside `src/` (such as `stdlib/arena.zig`) must be registered as separate `b.addTest` artifacts in `build.zig`.
   - Use `std.ArrayList(T).init(allocator)` (managed 0.13.0 API). Do not assume Zig 0.14+ unmanaged APIs.
   - Daemons (`jig serve --agent`, `jig lsp`) must separate persistent cache allocation (GPA) from per-request scratch allocation (reusable `ArenaAllocator` reset via `.reset(.retain_capacity)`).
6. **Preserve `interface_hash` Invariance**: Editing any `impl fn` body (including adding local variables, changing loops, or refactoring internals) must leave `jig interface-summary` output's `interface_hash` bit-for-bit identical.
7. **Mandatory Gate Passage Before Advancing**: Never start Ticket `N+1` while any of the four gate commands fails.
8. **`--forbid-unsafe` Safe-Core Firewall**: Wave 15 raw pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`), `unsafe { ... }` blocks, `volatile`/`asm`, and `translate-c` FFI are strictly quarantined to thin OS/C boundary shims. All pure `stdlib/` modules, flagship functional cores (`examples/resp_kv/{protocol,store,router}.jig`, `examples/jig_pi/core/*.jig`), and **100% of `selfhost/src/` compiler analysis, verification, lowering, and C11/QBE codegen modules** must pass `jig check --forbid-unsafe` with zero raw pointers and zero `unsafe` blocks.

---

## 5. Build & Verification Gate Commands

Always ensure `zig` (0.13.0) and `z3` (4.8.12) are on `PATH` (in this dev environment, Zig lives under `/home/antigravity/.local/bin`):

```bash
export PATH="/home/antigravity/.local/bin:$PATH"

# Gate 1: Compile compiler binary
zig build

# Gate 2: Run all Zig unit tests (src/main.zig + types + tir + live-Z3 vcgen + stdlib/arena.zig)
zig build test

# Gate 3: Run all golden compiler/verifier/cross-module E2E tests (46/46 baseline)
python3 tools/golden_runner.py

# Gate 4: Run persistent agent daemon E2E & latency test
python3 tools/test_agent_daemon.py
```

Additional gates added in later milestones:
- `python3 tools/diff_backends.py` (added in M19 — differential testing across `zig`, `c11`, `qbe`; `c11`, `qbe` post-M50)
- `python3 tools/stress_daemon.py` (added in M16 — 5,000-iteration RSS & p99 latency check)

---

## 6. Documentation Index & Recommended Reading Order

1. **`AGENTS.md`** *(this file)* — Mission, repo map, Neon/Helium roles, Iron Laws, gate commands.
2. **`docs/ROADMAP.md`** — Dependency DAG and detailed Milestone Cards for **M10–M20** across all 4 horizons.
3. **`docs/architecture.md`** — Full v1.0 pipeline diagram, IR transitions, and file-to-component ownership table.
4. **`docs/specs/01_language_and_grammar_v1.md`** — Lexer/Parser fixes, 12-level precedence table, `enum`/`match`/`for`/`catch`, multi-param generics.
5. **`docs/specs/02_type_system_and_capabilities.md`** — 3-pass `Sema` + `TypePool` wiring, bidirectional rules, generics, `CapSet` lattice.
6. **`docs/specs/03_tir_and_borrow_escape.md`** — AST->TIR lowering, disjoint field borrowing, nested escape rules, linear `sink` ownership.
7. **`docs/specs/04_vcgen_and_smt_verification.md`** — Sound WP/VCGen mathematics, loop Havoc, modular calls, algebraic types, BitVec & counterexample decoding.
8. **`docs/specs/05_memory_arena_and_stdlib.md`** — First-class `Arena(T)`/`Handle(T)`, SMT ghost heap model, verified zero-GC stdlib specs.
9. **`docs/specs/06_agent_daemon_and_lsp.md`** — Shared `Session`, two-tier allocators, AST-span transactional `patch_impl`/`patch_batch`, `jig lsp`.
10. **`docs/specs/07_monomorphization_and_native_backends.md`** — TIR monomorphization, freestanding C11 backend, QBE IL & legacy optional LLVM-C design (retired in M43).
11. **`docs/playbooks/NEON_HELIUM_EXECUTION_PLAYBOOK.md`** — Wave kick-off prompt templates + 44 atomic tickets (`T10.1`–`T20.4`).
12. **`docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`** — Full error-code registry, 15 adversarial soundness trap tests, differential & stress harnesses.
13. **`docs/agent_protocol.json`** & **`docs/grammar.ebnf`** — Machine-readable schema and frozen grammar reference.
14. **`docs/ROADMAP_V2.md`** — Verified `b2bd90c` baseline sign-off, 6 deep architectural gaps, and Horizon 5–8 (`M21–M28`) DAG & milestone cards.
15. **`docs/specs/08_typed_smt_and_algebraic_vcgen.md`** — Quantifier-free typed slice/array bounds, `TypedModule`-driven `tir_bridge`, algebraic SMT (`?T`, `Err!T`, `enum`/`match`), and `ArenaGhostState` wiring.
16. **`docs/specs/09_complete_tir_and_unified_backends.md`** — 12 new `tir.Rvalue` variants, fixes for 5 `tir_lower.zig` placeholder bugs, `MonoTirModule` `c11.zig` unification, and QBE ABI fixes.
17. **`docs/specs/10_verified_containers_stdlib_and_flagship.md`** — Second-class-safe `SliceSpan` stdlib containers, narrow-cap OS shims (`runtime/jig_os.c`), and 4-module flagship `examples/resp_kv/`.
18. **`docs/specs/11_jig_test_and_package_workspace.md`** — Native `test` blocks, `jig test --fuzz=N`, `--replay-ce`, `jig.toml`, `@import("std/<mod>")`, and Merkle `jig.lock`.
19. **`docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md`** — Wave 5–8 kick-off prompts, 32 atomic tickets (`T21.1`–`T28.4`), and `S16`–`S30` adversarial soundness trap registry.
20. **`docs/ROADMAP_V3.md`** — Verified `e9e0c64` baseline sign-off, 5 deep architectural ceilings, and Horizon 9–12 (`M29–M36`) DAG & milestone cards.
21. **`docs/specs/12_sound_modular_vcgen_and_fast_smt.md`** — Sound modular `inout` call Havoc/`old_env` split, BitVec overflow obligations + `assert(...) by(bv);`, columnar aggregate slice SMT, nested `VcLvalue`, `struct invariant`, borrow/arena/width-exact backend closure, persistent `Z3Session`, COI pruning, and per-VC SHA-256 caching.
22. **`docs/specs/13_neurosymbolic_repair_contract_testing_and_mcp.md`** — ExVerus BMC counterexample triage, unsat-core vacuity gate (`E_SMT_VACUOUS_SPEC`), Laurel repair sketches, `Post2Exe` `@example`, CN/Fulminate `--check-contracts`, Bennet structured/stateful fuzzing, native `jig serve --mcp`, and `jig/try_candidates`.
23. **`docs/specs/14_generics_projections_and_linear_capabilities.md`** — Parameterized/const generics (`const N: usize`), `Self` behavioral `interface`s with Liskov subtyping, Hylo `project`/`yield` projections, local view structs, `@borrows`, `linear struct` + `defer`/`errdefer`, and namespaced transitive workspaces.
24. **`docs/specs/15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md`** — Native `f32`/`f64`/`i128`/`u128`, `#line`/DWARF debug info, `@embedFile` runtime + `runtime/jig_ffi.h`, `--target`/WASI/freestanding, verified `std/wire`/`utf8`/`hash_map`/`net`, and live TCP `examples/resp_kv/` v3.0.
25. **`docs/playbooks/WAVE9_12_EXECUTION_PLAYBOOK.md`** — Wave 9–12 Gemini kick-off prompts, 32 atomic tickets (`T29.1`–`T36.4`), `S31`–`S50` adversarial/anti-fake trap registry, and quantitative wave-by-wave acceptance gates.
26. **`docs/ROADMAP_V4_SELFHOST.md`** — Verified `4c6d624` Wave 15 sign-off, Zero-LLVM Proof-Directed course correction, and Horizon 13–16 (`Waves 13–19`, `M37–M50`) master DAG & milestone cards to `--forbid-unsafe` self-hosting.
27. **`docs/specs/16_linear_allocators_comptime_and_os_stdlib.md`** — *(Completed at `eda0f75`)* Pluggable `Allocator`, linear `Vec(T)`/`ByteBuf`/`DynMap` with `QF_AUFLIA` ghost capacity, fuel-bounded `comptime`, `@cfg`, and streaming `fs`/`process`/`fmt`/`str`/`sort`/`json`/`sha256` stdlib.
28. **`docs/specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md`** — *(M41–M42 completed at `4c6d624`; M43–M44 active)* `--forbid-unsafe` firewall, `llvm.zig` retirement, Proof-Directed C11 (`restrict`) + Z3 check elision (`--opt=proven`), per-module `.o` cache, and zero-LLVM cross-compilation.
29. **`docs/specs/18_fcis_async_io_and_ai_native_tooling.md`** — Share-nothing FCIS non-blocking `Poller` (`epoll`/`kqueue`), IPv6/UDP/Unix, concurrent lock-free `resp_kv` v4.0, offline `--frozen-lockfile`/`vendor`, `jig fmt`, `jig doc --llms-txt`, and semantic LSP/MCP.
30. **`docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md`** — 100% `--forbid-unsafe`, zero-LLVM `.jig` self-hosted compiler (`selfhost/`), Z3-verified core (`types`, `borrow_check`, `spec_lock`), PATH-jailed `stage2 == stage3` bootstrap, and retirement of `src/codegen.zig`.
31. **`docs/playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md`** — Waves 13–15 completion summary, copy-paste kick-off prompts for active Waves 16–19, 32 atomic tickets (`T43.1`–`T50.4`), `S51`–`S72` trap registry, and quantitative wave-by-wave acceptance gates.
