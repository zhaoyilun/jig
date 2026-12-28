# Spec 12 — Sound Modular `inout` VCGen, Exact BitVec/Native Arithmetic, Columnar Aggregate SMT & Fast Cached Z3 (M29–M30)

This specification extends [04_vcgen_and_smt_verification.md](04_vcgen_and_smt_verification.md), [08_typed_smt_and_algebraic_vcgen.md](08_typed_smt_and_algebraic_vcgen.md), and [09_complete_tir_and_unified_backends.md](09_complete_tir_and_unified_backends.md) to close all P0 soundness, backend-width, borrow/arena, and solver-scaling ceilings identified at commit `e9e0c64`.

---

## 1. Sound Modular `inout` Call Verification (`src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`)

### 1.1 Defect Closed (`src/smt/vcgen.zig:849-851, 1866-1901`)
At `e9e0c64`, `VcGenerator.evalExpr` for `.call`:
1. Binds `cc.params[i].name` to pre-call `evaluated_args[i]` in a single `callee_env`.
2. Passes `&callee_env` as **both** `env` and `old_env` when evaluating `cc.ensures` (`line 1889`).
3. Never havocs or updates `inout` arguments in caller `env_mut`.
4. `collectModifiedInExpr` (`lines 849-851`) ignores `inout` call arguments when building `while`-loop Havoc sets.

Result: calling any function with `ensures pos == old(pos) + 1` injects `(= pos (+ pos 1))` (`false`) into `self.assumptions`, rendering all subsequent obligations in the caller **vacuously `unsat`** (unsound!), and calling `mut_fn(inout x)` without `old(...)` leaves stale pre-call `x` in the caller environment.

### 1.2 Required `VcExpr.call` & `VcLvalue` Extensions
```zig
pub const VcLvalueStep = union(enum) {
    field: []const u8,
    index: struct { idx: *const VcExpr, span: diag.Span },
};

pub const VcLvalue = struct {
    root: []const u8,
    steps: []const VcLvalueStep = &.{},
};
```
Extend `VcExpr.call`:
```zig
call: struct {
    callee: []const u8,
    args: []const *const VcExpr,
    inout_targets: []const ?VcLvalue = &.{}, // parallel to args; non-null for .inout params
    ret_ty: VcType,
    span: diag.Span,
},
```

### 1.3 Mandatory `.call` Evaluation Semantics
When `self.callees.get(c.callee)` returns `cc`:
1. Build **`callee_old_env`**: bind `cc.params[i].name -> evaluated_args[i]` for `0 <= i < @min(cc.params.len, evaluated_args.len)`.
2. Check preconditions (`if (emit_obs)`): evaluate each `req` in `cc.requires` under `(env = &callee_old_env, old_env = &callee_old_env, result_val = null)` and emit `.call_precondition` (`E_SMT_PRECONDITION_FAILED`).
3. Build **`callee_post_env`**: clone `callee_old_env`. For each parameter `i` where `cc.params[i].mode == .inout`:
   - Mint `post_i = try self.freshSymVal(try std.fmt.allocPrint(self.allocator, "{s}__out", .{cc.params[i].name}), cc.params[i].ty)`.
   - Bind `callee_post_env.put(cc.params[i].name, post_i)`.
   - If `cc.params[i].ty` references a `struct` with a `struct invariant` (§3.4), assume that invariant on `post_i` guarded by `pc_ptr.*`.
4. Mint `ret_sym = try self.freshSymVal("callret", cc.ret_ty)`. If `cc.ret_ty` carries a `struct invariant`, assume it guarded by `pc_ptr.*`.
5. Assume postconditions: evaluate each `ens` in `cc.ensures` under `(env = &callee_post_env, old_env = &callee_old_env, result_val = ret_sym)` and append `ens_smt` (or `(=> pc ens_smt)` when `pc != "true"`) to `self.assumptions`.
6. Write back `inout` arguments into caller `env_mut`: for each `i` with `cc.params[i].mode == .inout` and `i < c.inout_targets.len` and `c.inout_targets[i] != null`:
   - Write `post_i` into `env_mut` along `target = c.inout_targets[i].?` using the recursive `VcLvalue` updater (§3.2).
   - If `pc_ptr.* != "true"`, merge `mergeSymValIte(pc_ptr.*, post_i, pre_i)` so inactive branch calls never clobber caller state.
7. For unknown/uncontracted callees, **still Havoc** every non-null `inout_targets[i]` in `env_mut` (re-assuming any `struct invariant`) and return `freshSymVal("callret", c.ret_ty)` — never preserve stale pre-call state.

### 1.4 Loop Havoc Coverage & Stdlib Strengthening
- In `collectModifiedInExpr`, for `.call`, add `target.root` of every non-null `c.inout_targets[i]` into `modifies_locals` (and recurse into `c.args` and any `index.idx` inside `inout_targets`).
- In `src/smt/tir_bridge.zig`, populate `inout_targets` for every call argument whose callee parameter has `mode == .inout` (for both local and cross-module `ModuleInterfaceSummary` callees, plus method calls `recv.m(...)` where `recv` is `inout`).
- Strengthen `stdlib/byte_cursor.jig` (`cursor_read_u8`, `cursor_read_u16_be`, `cursor_read_u32_be`, `cursor_read_span`) and `stdlib/fixed_vec.jig` (`fixed_vec_push`, `fixed_vec_pop`) to assert exact `old(pos)` / `old(v.len)` postconditions and regenerate their `.lock.json` manifests.

---

## 2. BitVec Mode Overflow Soundness & Clean-Slate `assert(...) by(bv);`

### 2.1 Defect Closed (`src/smt/tir_bridge.zig:1008-1039, 1434-1437`, `src/smt/vcgen.zig:2079-2095`)
Currently, `stmtsNeedBitVec` escalates an entire function to `BitVec(N)` if any bitwise/shift/wrapping operator appears, and `VcGenerator.evalBinary` emits raw wrapping `bvadd`/`bvsub`/`bvmul` for checked `+`, `-`, `*` and omits `INT_MIN / -1` for signed `.div`/`.mod`.

### 2.2 Exact `BitVec(N)` Checked Arithmetic Obligations
When `operand_bv != null` with bit width `N` and signedness `is_signed`:
- **Wrapping operators (`+%`, `-%`, `*%`)**: emit `bvadd`/`bvsub`/`bvmul` with **no** overflow obligation.
- **Checked `.add` / `.sub` / `.mul`**:
  - Extend both operands from `N` bits to `2*N` bits using `(_ sign_extend N)` (signed) or `(_ zero_extend N)` (unsigned).
  - Compute `wide = (bvadd|bvsub|bvmul la lb)`.
  - Emit `.arith_overflow` (`E_SMT_ARITH_OVERFLOW`):
    - Signed: `(and (bvsge wide min_2N) (bvsle wide max_2N))` where `min_2N = -2^(N-1)`, `max_2N = 2^(N-1)-1`.
    - Unsigned: `(bvule wide max_2N)` where `max_2N = 2^N - 1`.
  - Return the `N`-bit result `((_ extract (N-1) 0) wide)`.
- **Checked `.div` / `.mod`**:
  - Always emit `E_SMT_DIV_BY_ZERO`: `(not (= r (_ bv0 N)))`.
  - If `is_signed`, additionally emit `E_SMT_ARITH_OVERFLOW`: `(not (and (= l min_N) (= r (bvneg (_ bv1 N)))))`.
- **Checked shifts (`.shl`, `.shr`)**:
  - Emit `E_SMT_ARITH_OVERFLOW` (or `E_SMT_BOUNDS_FAILED` per existing shift rule) asserting `(bvult r (_ bvN N))` (and non-negative shift amount if signed).

### 2.3 Clean-Slate Scoped Tactic: `assert(<expr>) by(bv);`
Inspired by Verus `assert(...) by (bit_vector)`, avoid promoting whole functions mixing arrays/`Arena(T)` with localized bitmasks:
- Grammar (`src/parser.zig`, `src/ast.zig`):
  ```ebnf
  AssertStmt ::= "assert" "(" Expr ")" [ "by" "(" "bv" ")" ] ";"
  ```
- Lowering & VCGen (`src/smt/vcgen.zig`):
  - Add `prover_hint: enum { default, bv } = .default` to `VcStmt.assert_stmt` (and `VcClause`).
  - When `prover_hint == .bv`:
    1. Keep the surrounding function in `QF_AUFLIA` (do **not** trigger `stmtsNeedBitVec` for ops strictly inside a `by(bv)` goal!).
    2. Spawn an **isolated `QF_BV` sub-query** containing ONLY:
       - Declarations of scalar integer `free_vars(expr)` as `(_ BitVec N)`.
       - Any `int_bounds` range facts and pure scalar comparison facts from `pc`/assumptions that mention only those free variables (translated via `((_ int2bv N) ...)` only when crossing from `Int`; zero array, `Arena`, or unrelated-function assumptions).
    3. If the isolated `QF_BV` query returns `unsat`, assume `expr` in the parent `QF_AUFLIA` solver; if `sat`, emit `E_SMT_ASSERT_FAILED` with the decoded integer counterexample.

---

## 3. Columnar Aggregate Slices/Arrays, Nested `VcLvalue`, Loop Extensions & `struct invariant`

### 3.1 Columnar Aggregate Slices & Fixed Arrays (`src/smt/vcgen.zig`)
Reuse the proven recursive Structure-of-Arrays representation `SymArenaVals` (`src/smt/vcgen.zig:383-408`) for non-scalar slices and `[N]T` arrays — **zero `forall` quantifiers**:
- Add `elem_ty: ?*const VcType = null` to `SmtSort.slice_sort`.
- Add `col_vals: ?*SymArenaVals = null` to `SymVal.slice` (non-null whenever element sort is not plain scalar `Int`/`Bool`/`BitVec`; e.g., `struct_sort`, `optional_sort`, `err_union_sort`, `enum_sort`, `handle_sort`, and `bool` arrays mapped cleanly to `Bool` sort).
- Operations:
  - **Declaration**: allocate columnar arrays via `declareArenaVals(prefix, elem_ty)` instead of a single `(Array Int Int)`.
  - **Array literal (`[e0, ..., ek-1]`)**: initialize fresh `SymArenaVals` and fold `k` calls to `writeArenaValAt(col, i, elem_i)` (handling `null`, `?Handle(T)`, structs, and enums precisely).
  - **Subslice (`s[start..end]`)**: share `s.col_vals`, update `offset_smt = (+ s.offset start)` and `len_smt = (- end start)` (zero copying).
  - **Index read (`s[idx]`)**: assert `0 <= idx < s.len`, read exact structured `SymVal` via `readArenaValAt(col, eff_idx)`. Zero `freshSymVal("elem_read")`.
  - **Index write (`a[idx] = val`)**: assert `0 <= idx < a.len`, update exact columnar arrays via `writeArenaValAt(col, eff_idx, val)`. Zero `arr_havoc`.
  - **Branch merge (`mergeSymValIte`)**: recursively invoke `mergeArenaValsIte(cond, then_col, else_col)`.
  - **Equality (`evalSymEq`)**: handle `.slice` equality when `fixed_len` is equal and finite (`<= 16`) by elementwise ground conjunction, and `.handle_val` by `idx`/`gen` equality.
- Tighten default `slice.len` upper bound in `declareSymVal` (`vcgen.zig:1187`) from `18446744073709551615` (`u64::MAX`) to `9223372036854775807` (`isize::MAX`), matching Zig/Linux object-size limits so `pos + 1` / `pos + 2` bounds proofs succeed cleanly without boilerplate preconditions.

### 3.2 Recursive `VcLvalue` Assignments (`src/smt/tir_bridge.zig`, `src/smt/vcgen.zig`)
Replace flat `field_assign`/`index_assign` restrictions (`tir_bridge.zig:661-687`) with:
```zig
lvalue_assign: struct {
    target: VcLvalue,
    value: *const VcExpr,
    span: diag.Span,
},
```
Recursive read-modify-write helper `updateSymValAt(cur: SymVal, steps: []const VcLvalueStep, new_val: SymVal)`:
- Supports arbitrary nesting: `s.data[i] = v`, `a.b.c = v`, `arr[i].field = v`, `a.b[i].c[j] = v`.
- Emits `E_SMT_BOUNDS_FAILED` at every `.index` step along the path.
- Preserves existing `field_assign`/`index_assign` as thin wrappers (or lowers them to `lvalue_assign`) so unit tests keep working cleanly.

### 3.3 Loop `old(...)` & Loop `break` / `continue`
- In `src/sema.zig:846, 1114-1122, 1390-1393`, set `allow_old = true` for `while (...) invariant <expr>;` clauses (`old(x)` binds to function-entry `old_env`).
- In `src/smt/tir_bridge.zig:783-784` and `src/smt/vcgen.zig`: remove `E_SMT_UNSUPPORTED_CONSTRUCT` for `break_stmt` and `continue_stmt`. Maintain a stack of `LoopExitFrame { break_states: ArrayList(BranchState), continue_states: ArrayList(BranchState) }`:
  - `continue`: assert all loop invariants at the current state, record unreachable continuation (`pc = "false"`).
  - `break`: push `{ env, pc }` onto `break_states`, set `pc = "false"`.
  - Loop exit: merge all `break_states` together with the normal `!cond` exit state via `mergeSymValIte` (keeping `modifies_locals` soundness strictly intact!).

### 3.4 Quantifier-Free `struct invariant` Clauses & Full Layout `spec-lock`
Syntax (inspired by Flux/Verus `type_invariant`):
```jig
pub struct RingBuf16
    invariant self.head < 16 && self.len <= 16;
{
    data: [16]i64,
    head: usize,
    len: usize,
}
```
Semantics:
- `invariant` expression must be pure, quantifier-free, boolean, referencing only `self.<field>` (and pure `const`s).
- **Assumed**: on entry for every `in` / `inout` parameter of type `S` (or `[]S` element lazily upon `select`), and after any `inout` or return value of type `S`.
- **Checked (`E_SMT_STRUCT_INVARIANT_FAILED`)**:
  - At `struct_lit` construction of `S`.
  - At function return for any returned value or modified `inout` parameter of type `S` (and at loop-header preservation if a local `var` of type `S` is modified in the loop).
- **Interface & Lock Integrity**:
  - Serialize `invariant_raw` into `StructSummary` in `src/interface_summary.zig` (included in `interface_hash`).
  - Extend `src/spec_lock.zig` to hash: `generic_params` on `spec_fn`, plus public `struct` (fields + `invariant`), `enum` (variants + discriminants), `error_set` (tags), and `interface` definitions. Maintain backward compatibility reading v0.1.0 `.lock.json` files when verifying legacy `examples/frame_decoder.lock.json` unless `--strict-lock` is passed.

---

## 4. Borrow, Linearity & Native Backend Width/Tag/Const/Arena Closure

### 4.1 Borrow & Linearity Fixes (`src/tir.zig`, `examples/resp_kv/store.jig`)
1. **`E_SINK_BORROWED_PARAM`**: In `tir.checkSinkLinearity` (`src/tir.zig:365-482`), at every `Terminator.ret`, verify that for every parameter `p` with `mode == .in` or `mode == .inout`, `cur_state[p.id] == false` (not moved/sunk). If `true`, emit `E_SINK_BORROWED_PARAM`.
   - Update `examples/resp_kv/store.jig` `store_arena_deinit` to take `sink arena: Arena(KvEntry)`.
2. **Mutable slice aliasing (`E_MUT_ALIAS`)**: In `tir.findCallBorrowConflict` (`src/tir.zig:94-126`), treat any argument whose `TypeInfo` is `.slice` with `is_const == false` (mutable `[]T`) as exclusive (`excl = true`) regardless of whether `PassMode` is `.in` or `.inout`.

### 4.2 Dynamic `JigDynArena` & `UINT32_MAX` Slot Retirement (`stdlib/arena.zig`, `c11.zig`, `qbe.zig`)
- Replace the fixed `cap = 64` panic (`"arena full"`) with dynamic `2x` growth via `realloc` (initial capacity `16` or caller's `n` from `Arena(T).withCapacity(n)`).
- Wire `Arena(T).withCapacity(n)` lowering in `src/backend/c11.zig` and `src/backend/qbe.zig` (matching `sema.zig:1815`).
- **Soundness Fix for `u32` Generation Counter**: In `remove(handle)` across `stdlib/arena.zig`, `c11.zig`, and `qbe.zig`:
  ```c
  if (a->gens[idx] == UINT32_MAX) {
      a->alive[idx] = 0; // permanently retire slot: prevents ABA wrap matching SMT Int gen
      a->len--;
      return 1;
  }
  a->gens[idx]++;
  ```
  Never push a retired slot back onto `free_list`. Physical runtime now rigorously upholds the SMT axiom `h_old.gen < a.gen[h_old.idx]`.

### 4.3 Width-Exact Checked Arithmetic, Real Error Tags & Module `const` Lowering
- **`src/backend/c11.zig` & `src/backend/qbe.zig`**:
  - Replace single-width `int64_t` helpers (`c11.zig:978-988`, `qbe.zig:1138-1163`) with width-exact helpers for every integer width `8, 16, 32, 64` (signed and unsigned):
    - `jig_m_{add,sub,mul}_{i,u}{8,16,32,64}` using `__builtin_{add,sub,mul}_overflow` -> `jig_m_panic("integer overflow")` (exit `134`).
    - `jig_m_{div,mod}_{i,u}{8,16,32,64}` trapping on `b == 0` AND signed `INT_MIN / -1` / `INT_MIN % -1` -> `jig_m_panic(...)` (exit `134`).
  - Handle unsigned `/` and `%` explicitly with `b == 0` checks (eliminating hardware `SIGFPE` / C UB).
- **Real `error.Tag` IDs**:
  - Replace hardcoded `"1"` (`c11.zig:637, 909`, `qbe.zig:756, 1085`) with the exact `1..K` `u16` tag looked up from `mono_mod.error_tags` (matching `src/codegen.zig` and `src/smt/vcgen.zig` lexicographic ordering).
- **Module-level `const` Lowering (`src/tir_lower.zig:308-315`)**:
  - Look up non-local identifiers in `typed.module.decls` (and imported module `ConstSummary` entries) before falling back to `.const_str`: emit exact `.const_int`, `.const_bool`, or `.const_str` (only for true string constants).

---

## 5. Deterministic Fast Z3 Engine (`src/smt/z3_pipe.zig`, `src/smt/vcgen.zig`, `src/smt/model_parser.zig`)

### 5.1 Deterministic Solver Options & Cone-of-Influence (COI) Pruning
- Replace wall-clock-only `:timeout` with deterministic Z3 resource limit:
  ```smt2
  (set-logic QF_AUFLIA) ; or QF_ABV / ALL strictly when BV or int2bv/bv2int used
  (set-option :rlimit 5000000)
  (set-option :smt.random_seed 0)
  (set-option :produce-models true)
  ```
  Support `--rlimit=<N>` CLI override (keeping `--timeout-ms=<N>` as a wall-clock safety kill guard).
- **Backward Cone-of-Influence (COI) Pruning** in `emitObligation`:
  - Tokenize SMT symbols referenced by `pc` and `goal`.
  - Compute the transitive closure over `self.assumptions` (only retain assumptions sharing at least one non-keyword symbol with the active frontier, up to fixpoint) and retain only `self.decls` defining symbols in the closure.
  - Sort retained declarations and assumptions deterministically by symbol name / insertion order for bit-for-bit reproducible SMT-LIB2 hashes across unrelated code edits.

### 5.2 Persistent Incremental `Z3Session` (`src/smt/z3_pipe.zig`)
- Spawn a single `z3 -smt2 -in` subprocess per `verifyModule` (or per daemon worker) communicating over buffered stdin/stdout pipes.
- Wrap each obligation in `(push 1) ... (check-sat) [(get-model)] (pop 1)`.
- Detect EOF, solver crash, or wall-clock watchdog kill and respawn cleanly (up to 1 retry) without leaking zombie PIDs (`wait()` in `deinit`).

### 5.3 Content-Addressed Per-VC Proof Cache (`Session.vc_cache` + Disk)
- Compute `vc_hash = SHA256(z3_version_str || "|" || logic || "|" || rlimit || "|" || canonical_smt2)`.
- Lookup in-memory `Session.vc_cache` first, then `.jig-cache/vc/<hex[0..2]>/<hex>.json` (disabled via `--no-vc-cache`, customizable via `JIG_CACHE_DIR`).
- Store `{ "status": "unsat"|"sat"|"unknown", "model_smt2": "...", "unsat_core": [...] }` — **only** cache `unsat` and deterministic `sat` (never cache `unknown`/crash).
- Fix `CachedVerifyResult` in `src/driver/session.zig:18-24` to store **all** diagnostics for each function (not just `[0]`), and wire `Session.vc_cache` into CLI `jig verify`, `src/agent/server.zig` (replacing `"__module__"` whole-file keying!), and `src/lsp/server.zig`.

### 5.4 Counterexample Decoder Fix (`src/smt/model_parser.zig:227-308`)
- Fix Havoc detection from `startsWith(raw, "__havoc_")` to `std.mem.indexOf(u8, raw, "__havoc_")`, splitting `<base>__havoc_<id>` into structured `"loop_state": { "<base>": <val> }` entries (preserving `model` for entry parameters).
- Group compound SMT variables into structured JSON objects:
  - `__some` + `__val` -> `null` or `<val>`
  - `__etag` + `__ok` -> `{ "ok": <val> }` or `{ "err_tag": <id> }`
  - `__tag` + `__p0..k` -> `{ "variant_tag": <tag>, "payload": <val> }`
  - `__alive` + `__gen` + `__idx` -> grouped arena/handle view.
