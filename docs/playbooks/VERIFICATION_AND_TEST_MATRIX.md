# Verification, Soundness & Test Matrix (Jig v1.0)

This playbook defines the canonical error-code registry, the **15 adversarial soundness trap tests** (`tests/golden/soundness/`), the differential multi-backend harness (`tools/diff_backends.py`), and the 5,000-iteration daemon stress harness (`tools/stress_daemon.py`).

---

## 1. Canonical v1.0 Error Code Registry

Every error code below must emit a valid JSON diagnostic conforming to `docs/agent_protocol.json` (required keys: `decl_id`, `error_code`, `severity`, `span`, `message`, `conflict_chain`, `counterexample`, `context_slice`).

### 1.1 Syntax, Module & Lock Errors
| Code | Phase | Trigger |
| :--- | :--- | :--- |
| `E_SYNTAX` | Lexer / Parser | Invalid token, bad escape, unterminated string, malformed grammar |
| `E_FORBIDDEN_ANYTYPE` | Parser / Sema | Bare `anytype` used in Safe Jig code |
| `E_CIRCULAR_IMPORT` | Loader | Direct or transitive cycle in `@import` / `import` graph (populates `conflict_chain`) |
| `E_SPEC_LOCK_MISMATCH` | SpecLock / Daemon | SHA-256 hash of `spec fn`, `interface`, or locked `struct` differs from `.lock.json` |
| `E_DUPLICATE_DECL` | Sema Pass 1 | Two top-level declarations share the same identifier in a module |

### 1.2 Type, Safety, Capability & Interface Errors
| Code | Phase | Trigger |
| :--- | :--- | :--- |
| `E_UNKNOWN_DECL` | Sema | Undefined identifier, function, struct, enum, or imported symbol |
| `E_TYPE_MISMATCH` | Sema | Incompatible types (no implicit integer widening or signedness conversion) |
| `E_INT_LITERAL_OVERFLOW` | Sema | Integer literal outside contextual `IntMeta` min/max range |
| `E_SHIFT_OUT_OF_RANGE` | Sema | Constant shift count `< 0` or `>= LHS bit width` |
| `E_FIELD_NOT_FOUND` | Sema | Accessing non-existent struct field or non-`.len` field on slice |
| `E_DUPLICATE_STRUCT_FIELD` | Sema | Repeated field in struct initializer |
| `E_MISSING_STRUCT_FIELD` | Sema | Struct initializer omits required field |
| `E_RECURSIVE_VALUE_TYPE` | Sema | Infinite-size value struct cycle without `Handle`/`[]` indirection |
| `E_NOT_INDEXABLE` | Sema | Indexing non-slice, non-array expression |
| `E_ARITY_MISMATCH` | Sema | Argument or generic type argument count mismatch |
| `E_IMMUTABLE_ASSIGN` | Sema | Writing to `let`, `in`, or `value` binding |
| `E_CONST_SLICE_WRITE` | Sema | Writing element of `[]const T` |
| `E_NON_EXHAUSTIVE_MATCH` | Sema | `match` misses variants, booleans, or `_` wildcard |
| `E_UNREACHABLE_MATCH_ARM` | Sema | Duplicate pattern or arm placed after `_` |
| `E_TRY_OUTSIDE_ERROR_FN` | Sema | `try` used in function returning non-error-union type |
| `E_TRY_ON_NON_ERROR` | Sema | `try` applied to non-error-union expression |
| `E_ERROR_SET_MISMATCH` | Sema | Propagated error set not subset of caller return error set |
| `E_UNKNOWN_ERROR_TAG` | Sema | `error.Tag` missing from declared named error set |
| `E_DUPLICATE_DISCR` | Sema | Two `enum(Int)` variants share same numeric discriminant |
| `E_UNKNOWN_CAP` | Sema | Capability name not in `types.CapBit` |
| `E_PURE_MIXED_CAPS` | Sema | Explicit `caps(pure, ...)` mixes `pure` with effect cap |
| `E_CAP_VIOLATION` | Sema | Caller or contract lacks callee's required `CapSet` |
| `E_SPEC_IMPL_MISMATCH` | Sema | `impl fn` modes, types, generics, or `caps` disagree with `spec fn` |
| `E_INTERFACE_VIOLATION` | Sema | Type fails interface bound or generic body calls unpromised method |
| `E_GLOBAL_MUT_VAR` | Sema | Module-level `var` declared without `unsafe` |
| `E_UNSAFE_REQUIRED` | Sema | Calling unsafe intrinsic or `extern fn` outside `unsafe { ... }` |
| `E_UNSAFE_FORBIDDEN` | Sema | `unsafe` block, `unsafe var`, or `extern fn` used under `--forbid-unsafe` |

### 1.3 Ownership, Borrow & Escape Errors
| Code | Phase | Trigger |
| :--- | :--- | :--- |
| `E_REF_ESCAPE_RETURN` | BorrowCheck | Function returns a value transitively containing a second-class ref |
| `E_REF_ESCAPE_FIELD` | BorrowCheck | Second-class ref stored in `inout` field, `Arena(T)`, or global `unsafe var` |
| `E_MUT_ALIAS` | BorrowCheck | Overlapping or index-aliasing call arguments with at least one `inout`/`sink` |
| `E_USE_AFTER_SINK` | BorrowCheck | Read, borrow, field write, or second `sink` move after linear move |

### 1.4 Formal Verification (Z3) Errors
| Code | Phase | Trigger |
| :--- | :--- | :--- |
| `E_SMT_POSTCONDITION_FAILED` | VCGen/Z3 | Z3 refuted `ensures` clause (model witness attached) |
| `E_SMT_PRECONDITION_UNPROVEN` | VCGen/Z3 | Z3 could not prove callee `requires` at call site |
| `E_SMT_INVARIANT_FAILED` | VCGen/Z3 | Z3 refuted loop invariant base case or inductive step |
| `E_SMT_BOUNDS_FAILED` | VCGen/Z3 | Z3 could not prove `0 <= idx < slice.len` |
| `E_SMT_OVERFLOW` | VCGen/Z3 | Z3 witnessed fixed-width integer overflow (including `INT_MIN / -1`) |
| `E_SMT_DIV_BY_ZERO` | VCGen/Z3 | Z3 witnessed divisor `== 0` |
| `E_SMT_SHIFT_OOB` | VCGen/Z3 | Z3 witnessed shift count `>= bit_width` |
| `E_SMT_ASSERT_FAILED` | VCGen/Z3 | Z3 refuted explicit `assert(cond);` |
| `E_SMT_NULL_DEREF` | VCGen/Z3 | Z3 could not prove optional `?T` is non-null before `.?` unwrap |
| `E_SMT_STALE_HANDLE` | VCGen/Z3 | Z3 could not prove `Arena(T)` `Handle(T)` generation is alive |
| `E_SMT_TIMEOUT` | VCGen/Z3 | Z3 returned `unknown`, timed out, or failed to spawn |
| `E_SMT_UNSUPPORTED_CONSTRUCT` | TIR Bridge | Unmodeled SMT construct rejected explicitly (Iron Law #1) |

### 1.5 Monomorphization & Backend Errors
| Code | Phase | Trigger |
| :--- | :--- | :--- |
| `E_MONO_DEPTH_EXCEEDED` | Mono | Polymorphic recursion exceeded depth limit (64) |
| `E_BACKEND_UNSUPPORTED` | Backend | Selected backend does not support target feature/OS |
| `E_CODEGEN_FAILED` | Backend | Downstream C/QBE/LLVM/Zig compilation unexpectedly failed |
| `E_PKG_MANIFEST_INVALID` | Pkg | Invalid `jig.toml` manifest key, value, or path traversal escape |
| `E_PKG_LOCK_MISMATCH` | Pkg | Dependency `interface_hash` or Merkle root mismatches `jig.lock` |

---

## 2. Adversarial Soundness Trap Suite (`tests/golden/soundness/`)

Every test below targets a concrete shortcut that fools naive verifiers. **M12 exits ONLY when 15/15 behave exactly as specified.**

| ID | File Name | Expected Result | Trap / Bug Exposed |
| :--- | :--- | :--- | :--- |
| **S01** | `S01_loop_value_leak.jig` | `verify-fail`: `E_SMT_POSTCONDITION_FAILED` | `var c: i64 = 0; while (r >= 8) invariant c >= 0; { r -= 8; c += 1; } return c;` with **`ensures result == 0;`** — catches missing loop Havoc! |
| **S02** | `S02_branch_mut_lost.jig` | `verify-fail`: `E_SMT_POSTCONDITION_FAILED` | `var x: i64 = 1; if (flag) { x = 99; } return x;` with **`ensures result == 1;`** — catches unmerged non-returning branch mutations! |
| **S03** | `S03_branch_struct_merge_ok.jig` | `verify-pass` (0 refuted) | Mutates `Pair { a, b }` in `if (x < y)` branch and returns `p.a`; proves `ensures result >= x && result >= y;` via recursive `ite`. |
| **S04** | `S04_call_requires_unproven.jig` | `verify-fail`: `E_SMT_PRECONDITION_UNPROVEN` | Caller (`0 <= x <= 200`) calls `double_bounded(x)` (`requires 0 <= v && v <= 100;`) — catches ignored callee preconditions! |
| **S05** | `S05_call_fake_zero_trap.jig` | `verify-fail`: `E_SMT_POSTCONDITION_FAILED` | Calls opaque `helper()` returning `i64` with `ensures result > 0;` — caller claims **`ensures result == 0;`** — catches `"call => 0"` shortcut! |
| **S06** | `S06_intermed_i8_overflow.jig` | `verify-fail`: `E_SMT_OVERFLOW` | Function returns `i64`, has **no `requires`**, computes `let t: i8 = a + b; return @as(i64, t);` — catches checking only `ret_type` range! |
| **S07** | `S07_signed_div_min_neg1.jig` | `verify-fail`: `E_SMT_OVERFLOW` | `fn d(a: i64, b: i64) -> i64 requires b != 0; { return a / b; }` — Z3 must find `{ a: -9223372036854775808, b: -1 }`! |
| **S08** | `S08_signed_neg_shr_ok.jig` | `verify-pass` (0 refuted) | `i8` arithmetic shift `let x: i8 = -4; return x >> 1;` with `ensures result == -2;` — catches unsigned-only `bvlshr` & dropped `-` sign! |
| **S09** | `S09_unsigned_shr_ok.jig` | `verify-pass` (0 refuted) | `u8` logical shift `let x: u8 = 252; return x >> 1;` with `ensures result == 126;` — ensures `bvlshr` stays distinct from `bvashr`! |
| **S10** | `S10_slice_guard_return_ok.jig` | `verify-pass` (`proven_bounds >= 1`) | `if (i < 0 \|\| i >= buf.len) { return 0; } return buf[i];` with zero `requires` — tests early-return path strengthening & `.len` modeling! |
| **S11** | `S11_loop_body_div_zero.jig` | `verify-fail`: `E_SMT_DIV_BY_ZERO` | Division `x / d` placed **inside** a `while` body with `d == 0` possible on iteration 2 — catches skipping loop body arithmetic obligations! |
| **S12** | `S12_neg_div_trunc_ok.jig` | `verify-pass` (0 refuted) | Computes `-7 / 3` and asserts `ensures result == -2;` — catches Euclidean vs. truncate-toward-zero SMT divergence! |
| **S13** | `S13_old_after_inout_mut.jig` | `verify-fail`: `E_SMT_POSTCONDITION_FAILED` | Mutating `inout s: Counter` (`s.n = s.n + 1;`) claiming **`ensures s.n == old(s.n);`** — verifies `old_env` stays pinned to entry snapshot! |
| **S14** | `S14_loop_invariant_false_base.jig` | `verify-fail`: `E_SMT_INVARIANT_FAILED` | Loop starts with `var i: i64 = -1; while (i < n) invariant i >= 0;` — catches missing base-case invariant check! |
| **S15** | `S15_unsupported_construct_explicit.jig` | `verify-fail`: `E_SMT_UNSUPPORTED_CONSTRUCT` | Calls an unmodeled feature (e.g., `f64` math before float SMT theory exists) — enforces Iron Law #1 (never pass silently)! |

### Key Directive Format for `tools/golden_runner.py`
Extend `tools/golden_runner.py` to scan `tests/golden/soundness/*.jig` supporting:
- `//@ expect-verify: pass` (must exit `0`, `ok: true`, `smt_refuted == 0`, `smt_proved >= 1`)
- `//@ expect-verify: fail` + `//@ expect-error: E_SMT_...` (must exit non-zero, matching code, valid `counterexample` dict for refuted obligations — `E_SMT_UNSUPPORTED_CONSTRUCT` exempt from `counterexample`)

> Extended Wave 5–8 soundness traps (`S16`–`S25`, covering typed slice bounds, cross-module contracts, algebraic `?T`/`Err!T`/`enum`/`match`, `Arena(T)` generational handles, and subslices) are tracked in `docs/playbooks/WAVE5_8_EXECUTION_PLAYBOOK.md`.

---

## 3. Differential Multi-Backend Harness (`tools/diff_backends.py` — M19/M20)

Validates 100% behavioral equivalence across `--backend=zig`, `--backend=c11`, `--backend=qbe`, and (when built with `-Denable-llvm`) `--backend=llvm`:

### Test Corpus
1. Every program in `tests/golden/pass/*.jig`.
2. Every program in `tests/golden/verify-pass/*.jig`.
3. Every `stdlib/*.jig` driver test.
4. **Runtime Trap Corpus (`tests/runtime_traps/`)**:
   - Checked `i64` addition overflow -> must abort non-zero on every backend (never silently wrap!).
   - Division by zero -> must abort non-zero on every backend.
   - `INT_MIN / -1` -> must abort non-zero on every backend.
   - Slice out-of-bounds read -> must abort non-zero on every backend.
   - Shift count `>= 64` -> must abort non-zero on every backend.
   - Wrapping `+%`, `-%`, `*%` -> must wrap identically to two's complement mod $2^{64}$ on every backend.
   - Negative truncation division `-7 / 3 == -2` and `-7 % 3 == -1` -> exact stdout match on every backend.

### Runner CLI & Pass Criteria
```bash
python3 tools/diff_backends.py --backends=zig,c11,qbe
```
- Builds each test into a temporary directory per backend.
- Asserts `(exit_code == 0)` matches across all backends (for trap tests, asserts `exit_code != 0` on all backends).
- Asserts `stdout` bytes are **bit-for-bit identical** across all backends.
- Prints per-backend total compile latency (ms) and parity summary (`N/N identical`).

---

## 4. Daemon & LSP Stress Benchmark (`tools/stress_daemon.py` — M16)

Proves `src/driver/session.zig`'s two-tier allocator stays leak-free and fast under sustained autonomous LLM repair traffic:

### Workload
1. Spawn `jig serve --agent` once.
2. Pre-load a 20-module diamond project graph (`mod_0.jig` .. `mod_19.jig`).
3. Measure baseline resident set size (`RSS_start`) from `/proc/<pid>/status` (`VmRSS`) after warm-up iteration 50.
4. Loop `5,000` iterations alternating:
   - `jig/patch_impl` (buggy body) -> `jig/check` -> `jig/verify` (assert `E_SMT_POSTCONDITION_FAILED` + counterexample).
   - `jig/patch_impl` (fixed body) -> `jig/check` -> `jig/verify` (assert `ok: true`, `smt_refuted == 0`).
   - Every 100th iteration, call `jig/get_context_slice` and validate JSON schema + non-empty `dependencies`.
5. Measure `RSS_end` and latency percentiles (`p50`, `p95`, `p99`).

### Mandatory Pass Thresholds
- **Zero crashes / zero hung Z3 child processes** (`pgrep -P <daemon_pid>` empty after shutdown).
- **Memory stability**: `(RSS_end - RSS_start) < 5.0 MB` over 5,000 cycles.
- **Latency**: incremental `check + verify` `p50 < 20 ms`, `p99 < 50 ms` on single-function edit.

## Wave 11 (M33–M34) Soundness & Parity Matrix (`S46`–`S48`)
- **`S46_interface_liskov_weakened.jig`**: Z3 Liskov behavioral subtyping check rejects strengthened precondition / weakened postcondition with `E_IFACE_CONTRACT_WEAKENED`.
- **`S47_project_alias_and_escape.jig`**: Rejects touching projected container inside `with (inout slot = ...)` with `E_MUT_ALIAS`.
- **`S48_linear_leak_without_errdefer.jig`**: Rejects unconsumed `linear struct` values on exit paths with `E_UNCONSUMED_LINEAR_VALUE`.
- **Parity Fixtures**: `25_generic_self_iface_dispatch.jig`, `26_hylo_project_and_borrows.jig`, and `27_defer_errdefer_order.jig` verified across `zig`, `c11`, and `qbe`.
- **Stdlib Generics & Workspaces**: `FixedVec(T, const N: usize)` and `RingBuf(T, const N: usize)` added with `*16` backward-compatible aliases (`--forbid-unsafe --lock-specs`, `0` refuted); `<pkg>::<rel_path>` namespaced `module_id`, recursive `src/**/*.jig` locking, real dep versions, zero-arg workspace CLI, and `[policy] forbid_unsafe = true` verified on `app -> {pkg_a, pkg_b}`.
