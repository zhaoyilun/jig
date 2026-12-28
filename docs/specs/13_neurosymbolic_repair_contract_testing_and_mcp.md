# Spec 13 — Neurosymbolic Repair, Vacuity Gates, Fulminate/Bennet Contract Testing & Native MCP (M31–M32)

This specification extends [06_agent_daemon_and_lsp.md](06_agent_daemon_and_lsp.md), [11_jig_test_and_package_workspace.md](11_jig_test_and_package_workspace.md), and [docs/agent_protocol.json](../agent_protocol.json) with 2024–2026 verification-AI co-design primitives: `ExVerus`-style counterexample triage, Z3 unsat-core vacuity auditing, `Laurel` repair sketches, `Post2Exe` executable spec examples, `CN`/`Fulminate` runtime contract checking, `Bennet` structured/stateful fuzzing, and a native Model Context Protocol (`MCP`) server.

---

## 1. ExVerus Counterexample Reachability Triage (`src/smt/triage.zig`)

### 1.1 Problem Addressed
When deductive verification returns `E_SMT_INVARIANT_FAILED` or `E_SMT_POSTCONDITION_FAILED`, a single error string leaves coding agents unable to distinguish:
1. A **real bug** in `impl fn` (reachable from a valid `requires` input state),
2. A **non-inductive loop invariant** (unreachable Havoc pre-state; the code is fine!), or
3. A **weak callee contract** (counterexample exploits an unconstrained return/post-state of a modular call).

### 1.2 Two-Stage Reachability Triage Algorithm
On any `sat` obligation in a function containing at least one `while`/`for` loop or modular call:
1. **Extract unconstrained loop locals**: compute `modifies_locals(L) \ free_vars(invariants(L))` for every enclosing loop `L`.
2. **Run bounded Havoc-free BMC (`k = 3` unrollings)**:
   - Re-check the violated obligation against `requires ∧ struct_invariants ∧ unrolled_body(k = 3)` (no loop Havoc, bounded `:rlimit 1000000`).
   - If BMC finds **`sat`** (a valid concrete entry state reaches the failure within 3 iterations):
     - Check whether any modular callee return symbol (`callret_*` / `inout_post_*`) takes an extreme value absent from its `ensures`; if the callee has no `ensures` constraining that symbol -> `"weak_callee_contract"`, else -> `"true_bug"`.
   - Else if BMC is **`unsat`** (failure is unreachable within 3 concrete iterations from `requires`, meaning the inductive query only succeeded by starting from an impossible Havoc state) AND the obligation lies in a loop/post-loop context:
     - Verdict = `"non_inductive_invariant"`, `action_hint = "strengthen_invariant"`.
   - Otherwise (e.g. bug only manifests at iteration `> 3` or BMC hits `rlimit`) -> `"unknown"`.

### 1.3 Diagnostic JSON Extension (`docs/agent_protocol.json`)
Add optional `triage` object to `Diagnostic` (omitted when `null` on non-SMT errors):
```json
"triage": {
  "verdict": "non_inductive_invariant",
  "action_hint": "strengthen_invariant",
  "bmc_depth": 3,
  "bmc_status": "unsat",
  "unconstrained_modifies": ["acc", "i"],
  "blamed_clause_span": { "file": "...", "start_line": 12, "start_col": 5, "end_line": 12, "end_col": 28, "byte_start": 210, "byte_end": 233 }
}
```
Enum values:
- `verdict`: `"true_bug"` | `"non_inductive_invariant"` | `"weak_callee_contract"` | `"unknown"`
- `action_hint`: `"patch_impl"` | `"strengthen_invariant"` | `"inspect_callee_spec"` | `"run_fuzz"`

*(Anti-fake rule: `triage.verdict` MUST be backed by an actual Z3 BMC query against `Z3Session`, never a string heuristic on error codes.)*

---

## 2. Unsat-Core Vacuity Gate, Laurel Repair Sketches & `@example` (`Post2Exe`)

### 2.1 Named-Assertion Vacuity Gate (`E_SMT_VACUOUS_SPEC`, `W_VACUOUS_ENSURES`)
In `VcGenerator`:
1. **Contradictory precondition check (Surface B)**: at entry of every `spec fn` paired with an `impl fn` (when `requires` or `struct invariant`s exist), run a single `:rlimit 500000` satisfiability check on `entry_assumptions ∧ requires ∧ struct_invariants` with `:produce-unsat-cores true` and `:named req_i` labels.
   - If **`unsat`**, emit **`E_SMT_VACUOUS_SPEC`** with `conflict_chain` listing the exact conflicting `:named` `req_i` clause spans! (Verify **fails** — contradictory preconditions can never silently prove broken implementations.)
2. **Unconstraining postcondition audit**: if a non-`void` `spec fn` has at least one `ensures` clause, verify syntactically (and check unsat core membership when proving `ensures`) that at least one `ensures` clause depends on `result` or a modified `inout` parameter. If none do (e.g., `ensures true;` or `ensures x == x;`), emit `W_VACUOUS_ENSURES` (promoted to error `E_SMT_VACUOUS_SPEC` under `--strict-specs`).
3. **Always-false / dead `ensures` branch check**: if an `ensures` obligation passes `unsat` without using any named assumption from the function body's return expression (only `requires` or tautology), attach `"vacuity_note": "postcondition_independent_of_body"` in JSON metadata.

### 2.2 Full `Diagnostic.context_slice.dependencies` & Laurel Repair Sketches
- Fix `src/diag.zig:100, 127, 188` and `src/agent/server.zig:320`:
  - Populate `context_slice.dependencies` with full canonical signatures AND `requires`/`ensures` clauses (and referenced `struct`/`enum`/`error_set` headers including `struct invariant`s) for every local or imported symbol referenced by the failing function.
- Add `jig/get_repair_sketch` RPC (daemon & MCP) and CLI `--repair-sketch`:
  - Given a file and failing `decl_id` (or diagnostic), returns the target function source annotated with deterministic Laurel AST placeholders at the exact span where a hint is missing:
    ```jig
    while (i < n)
        invariant i <= n;
        /* @JIG_REPAIR_HERE: kind=loop_invariant, unconstrained=[acc], counterexample={acc__havoc_1=-1, i=0} */
    { ... }
    ```
  - Never modifies the file on disk.

### 2.3 Executable Spec Examples (`Post2Exe`, Surface-C Fidelity Gate)
Extend `spec fn` grammar (`src/parser.zig`, `src/ast.zig`, `src/spec_lock.zig`):
```ebnf
SpecContractClause ::= ...
                     | "example" "(" ArgList ")" "==" Expr ";"
                     | "reject_example" "(" ArgList ")" ";"
```
- **Example**:
  ```jig
  pub spec fn clamp(in x: i64) -> i64 caps(pure)
      ensures result >= 0;
      ensures result <= 100;
      example(-5) == 0;
      example(42) == 42;
      example(250) == 100;
      reject_example(101);
  ;
  ```
- **Locking**: include `example`/`reject_example` clauses in `spec_lock.zig` and `interface_summary.zig` so agents cannot alter ground-truth examples.
- **Execution (`jig test`)**: compile and run every `example(args) == expected` against BOTH (a) the `impl fn` return value (`assert(impl(args) == expected)`) AND (b) the `spec fn`'s `requires`/`ensures` predicate (`assert(ensures(args, expected))`); for `reject_example(args)`, verify either `requires(args)` is false OR calling/checking fails an invariant/postcondition against an out-of-spec value.

---

## 3. CN/Fulminate `--check-contracts` & Bennet Structured/Stateful Fuzzing

### 3.1 Full-Stack Runtime Contract Instrumentation (`src/contract_instr.zig`)
Implement a TIR-level instrumentation pass enabled via `--check-contracts` (CLI `build`/`run`, **enabled by default** in `jig test` unless `--no-check-contracts`):
- For every function with a `spec fn` (or `struct invariant` / loop `invariant`):
  1. On entry: assert every `requires` clause and every `in`/`inout` parameter's `struct invariant` (trapping with `jig_m_panic("contract violation: requires ...")`).
  2. Snapshot every expression referenced inside `old(...)` into hidden entry locals (`__jig_old_k`) right after `requires` (supporting arbitrary `old(v.len)`, `old(arena.len())`, `old(s.field)` — NOT just bare identifiers!).
  3. At every loop header: assert every loop `invariant`.
  4. On every return edge (normal or `try`/`err`): assert every `ensures` clause (binding `result`) and every `inout` / return `struct invariant`.
- Because instrumentation operates on the whole `MonoTirModule`, **every internal helper call** along a test trace is dynamically checked (Fulminate POPL'25 semantics).

### 3.2 Bennet Interval-Narrowed Structured & Stateful Fuzzing (`src/test_runner.zig`)
Replace `isFuzzableType` scalar-only filtering (`src/test_runner.zig:522-528`) and naive `rewriteContractText` (`lines 460-491`):
1. **Bennet Precondition Interval Extractor**:
   - Inspect `requires` AST conjuncts for simple bounds (`x >= C`, `x <= C`, `x < C`, `x > C`, `i < s.len`, `start <= end`, `end <= s.len`, `slot < N`).
   - Topologically order parameter draws (`len` before `start`/`end`/`idx`) and narrow SplitMix64 draw ranges to satisfy extracted bounds, dramatically reducing rejected draws.
2. **Structured Value Generators** (deterministic SplitMix64):
   - `[]const T` / `[]T`: random length `0..16` backed by stack array `[16]T` (validly initialized elements obeying element `IntMeta`).
   - `[N]T`: elementwise recursive draw.
   - `struct`: field-by-field recursive draw (retrying up to 16 times if a `struct invariant` rejects the draw, or applying interval bounds from the `struct invariant`).
   - `enum`: random variant + recursive payload draw.
   - `?T`: 25% `null`, 75% `opt_some(draw(T))`.
   - `Err!T`: 75% `err_ok(draw(T))`, 25% `err_lit(random_tag)`.
3. **Stateful `inout` Container / `Arena(T)` Operation-Sequence Fuzzing**:
   - When a module defines an `init` constructor returning `S` (or `Arena(T)`) plus `inout` mutators taking `S` (or `Arena(T)`), generate random traces of `1..16` calls (tracking live `Handle(T)` values in a small fixed ring so both live and stale-after-remove handles are tested!) under `--check-contracts`.
4. **AST-Based Harness Compilation & Multi-Module Support**:
   - Build fuzz and `--replay-ce` harnesses through the real `MonoTirModule` + `contract_instr.zig` pipeline (eliminating `rewriteContractText` string hacks and supporting cross-module imports).
   - Upgrade `--replay-ce` to replay slice, array, struct, enum, optional, error-union, and `loop_state` Z3 models.

---

## 4. Native MCP Server (`jig serve --mcp`), Daemon Fixes & `jig/try_candidates`

### 4.1 Daemon & Session Bug Fixes (`src/agent/server.zig`, `src/driver/session.zig`)
1. **Multi-module daemon `jig/build`** (`src/agent/server.zig:473-483`): replace single-module `mono.monomorphize` with `mono.monomorphizeModules` using the full transitive `Session` import DAG.
2. **Transitive `Session.invalidateDownstream`** (`src/driver/session.zig:257-264`): replace 1-hop `reverse_deps` loop with a visited-set BFS/DFS clearing caches across arbitrary-depth `A -> B -> C` import chains.
3. **Function-level `Session` proof cache**: replace `"__module__"` whole-file keying (`src/agent/server.zig:124-190`) with Spec 12 §5.3 per-VC content-addressed caching + per-function diagnostic arrays.

### 4.2 Native Model Context Protocol Server (`src/mcp/server.zig`)
Add `jig serve --mcp [--workspace=<dir>] [--forbid-unsafe]` implementing MCP JSON-RPC 2.0 over stdio (`Content-Length`-free newline-delimited JSON-RPC per MCP stdio spec) over the shared two-tier `Session`:
- Lifecycle: `initialize` (returning protocol version + server info + capabilities), `notifications/initialized`, `ping`.
- Resources: `resources/list` (listing workspace `.jig` files, `jig.toml`, and `jig.lock`), `resources/read` (workspace-jailed, blocking path traversal with `-32001`).
- Tools (`tools/list` / `tools/call` returning structured JSON + concise text summary):
  1. `jig_check` — type, cap, borrow, escape, and lockfile check.
  2. `jig_verify` — Z3 verification with `triage`, `vacuity`, and `context_slice.dependencies`.
  3. `jig_test` — native tests, `--fuzz=N`, or `--replay-ce`.
  4. `jig_get_spec` — canonical `spec fn` + `spec_hash` + referenced type layouts.
  5. `jig_get_repair_sketch` — Laurel placeholder sketch for a failing decl.
  6. `jig_patch_impl` — transactional AST-span `impl fn` patch strictly enforcing `expected_spec_hash` and `spec-lock` (zero ability to weaken `spec fn`!).
  7. `jig_try_candidates` — §4.3 speculative candidate evaluator.
  8. `jig_pkg_verify` — `jig.toml` / `jig.lock` Merkle verification.

### 4.3 Speculative `jig/try_candidates` ("Treefinement")
Expose `jig/try_candidates` in both `jig serve --agent` and `jig serve --mcp`:
- **Input**: `{ "file": "...", "decl_id": "...", "expected_spec_hash": "...", "candidates": ["impl fn ...", ...] }` (hard cap `K <= 8` candidates per call).
- **Execution**: for each candidate in a reusable scratch `ArenaAllocator` (**never touching disk**):
  1. Splice candidate into an in-memory copy of the module (rejecting any `spec fn` modification with `error_code: "E_SPEC_LOCK_MISMATCH"`).
  2. Run `Parser -> Sema -> tir_lower -> borrow_check -> tir_bridge` (reusing `Session.vc_cache` and `Z3Session`).
  3. Record `{ "index": i, "ok": bool, "proved": N, "refuted": M, "errors": [...], "triage_verdicts": [...], "elapsed_ms": T }`.
- **Output**: candidates sorted by `(ok desc, refuted asc, errors.len asc, proved desc)` plus `"best_index": <i|null>`.
- Optional `"apply_best": true` atomically writes the winning candidate only when `ok == true` and `expected_spec_hash` matches.
