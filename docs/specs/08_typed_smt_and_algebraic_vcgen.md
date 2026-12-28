# Spec 08 — Quantifier-Free Typed SMT, `TypedModule` Lowering, Algebraic Types & `ArenaGhostState` (M21–M22)

This specification extends [04_vcgen_and_smt_verification.md](04_vcgen_and_smt_verification.md) and [05_memory_arena_and_stdlib.md](05_memory_arena_and_stdlib.md) to close all SMT soundness and completeness gaps discovered at commit `b2bd90c`.

---

## 1. Quantifier-Free Typed Slice & Fixed-Array Bounds (`src/smt/vcgen.zig`)

### 1.1 Defect Closed (`vcgen.zig:493-499`, `tir_bridge.zig:188,394`)
In `b2bd90c`, `declareSymVal` emits:
```smt2
(forall ((__ji Int)) (=> (and (>= __ji 0) (< __ji len)) (and (>= (select arr __ji) -9223372036854775808) (<= (select arr __ji) 9223372036854775807))))
```
This is defective in three ways:
1. **Unsound** for `[]u64` / `[]usize`: Z3 wrongly proves elements are `<= i64::MAX`.
2. **Incomplete** for `[]u8` / `[]u16` / `[]u32` / `[]i8`: Z3 allows negative or out-of-width reads.
3. **Unscalable**: `forall` quantifiers push queries outside `QF_AUFLIA` and invite Z3 `unknown` timeouts.

### 1.2 Required `SmtSort` & `SymVal` Extensions
```zig
pub const SmtSort = union(enum) {
    bool_sort,
    int_sort,
    bitvec_sort: struct { bits: u16, is_signed: bool },
    slice_sort: struct {
        elem_is_bv: bool = false,
        elem_bits: u16 = 64,
        elem_is_signed: bool = true,
        elem_min: ?i128 = std.math.minInt(i64),
        elem_max: ?i128 = std.math.maxInt(i64),
        fixed_len: ?u64 = null, // non-null for [N]T arrays
    },
    struct_sort: struct { name: []const u8, fields: []const StructFieldSort },
    optional_sort: struct { inner: *const VcType },
    err_union_sort: struct { ok_ty: *const VcType, err_tags: []const []const u8 },
    enum_sort: struct { name: []const u8, variants: []const EnumVariantSort },
    arena_sort: struct { elem_ty: *const VcType },
    handle_sort: struct { elem_name: []const u8 },
};
```

Helper constructors (keep `VcType.sliceInt()` intact for existing unit tests):
- `VcType.sliceOf(elem: VcType) VcType` — populates `elem_is_bv`, `elem_bits`, `elem_is_signed`, `elem_min`, `elem_max` directly from `elem`, leaving `fixed_len = null`.
- `VcType.arrayOf(len: u64, elem: VcType) VcType` — identical to `sliceOf(elem)` with `fixed_len = len`.
- `SymVal.slice` gains `offset_smt: []const u8 = "0"`, `elem_min: ?i128 = null`, `elem_max: ?i128 = null`.

### 1.3 Quantifier-Free Encoding Rules
- **Declaration** (`declareSymVal` for `.slice_sort`):
  - **MUST NOT** emit any `forall` or `exists` quantifier.
  - Assert `(>= len 0)` and `(<= len 18446744073709551615)`.
  - If `sl.fixed_len` is non-null, additionally assert `(= len <fixed_len>)`.
- **Subslice (`s[start..end]`)**:
  - Emit bounds obligation (error code `E_SMT_BOUNDS_FAILED`):
    `(and (>= start 0) (<= start end) (<= end s.len))`
  - Result value (zero array copying, zero quantifiers):
    `.{ .arr_smt = s.arr_smt, .offset_smt = "(+ s.offset start)", .len_smt = "(- end start)", .elem_min = s.elem_min, .elem_max = s.elem_max }`.
- **Indexing (`s[idx]`)**:
  - Bounds obligation (`E_SMT_BOUNDS_FAILED`): `(and (>= idx 0) (< idx s.len))`.
  - Effective array index: `eff_idx = if (std.mem.eql(u8, s.offset_smt, "0")) idx else "(+ s.offset idx)"`.
  - Read term: `sel = "(select s.arr eff_idx)"`.
  - **Lazy per-select range assumption**: maintain `emitted_select_bounds: std.StringHashMap(void)` keyed by `"{arr}|{eff_idx}"`. On first read of a non-BitVec element:
    - If `s.elem_min` is set, append `(>= sel <min>)`.
    - If `s.elem_max` is set, append `(<= sel <max>)`.
- **Array write (`a[idx] = val`)**:
  - Emit bounds obligation `0 <= idx < a.len`.
  - Replace `a.arr_smt` with `(store a.arr eff_idx val)` (preserving `offset_smt`, `len_smt`, and element bounds).

### 1.4 Array Literal (`[e0, e1, ..., e_{k-1}]`)
Start from fresh `(declare-const lit__arr (Array Int ElemSort))`, fold `k` nested `(store ... i e_i)` updates, and return `.slice` with `offset_smt = "0"`, `len_smt = k`, and element bounds derived from `elem_ty`.

---

## 2. `TypedModule`-Driven `tir_bridge.zig` & Zero Silent Contract Drops

### 2.1 Consume `sema.TypedModule` Directly
Update `tir_bridge.verifyModule` signature:
```zig
pub fn verifyModule(
    allocator: std.mem.Allocator,
    typed: *const sema.TypedModule,
    imported_summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    diags: *diag.DiagList,
    timeout_ms: u32,
) !VerifyStats
```
- Update all callers: `src/main.zig`, `src/agent/server.zig`, `src/lsp/server.zig`, and unit tests.
- Map `types.TypeId -> vcgen.VcType` via a single canonical `typeIdToVcType(pool, tid, use_bv, err_tags, struct_cache)` function.
- Delete `BridgeCtx.inferVcType` guessing fallback (`i64Type()` defaults for unknown fields, indices, or calls). Every expression must look up `typed.expr_types.get(expr)` (emitting `E_SMT_UNSUPPORTED_CONSTRUCT` if absent or unmodeled).
- For `BitVec` escalation (`use_bv`), inspect both `typed.expr_types` and AST ops so wrapping/bitwise ops select signed vs. unsigned `BitVec(N)` from the true `IntMeta`.

### 2.2 Ban Silent Contract Drops (Iron Law #1)
Remove both `catch continue` sites in `src/smt/tir_bridge.zig`:
- Local `spec_fn` collection (`line 638`): record the `E_SMT_UNSUPPORTED_CONSTRUCT` diagnostic into `diags` and skip only verification of callers referencing the failed contract — never silently drop individual clauses.
- `importContractsFromSummaries` (`line 576`): return/record `E_SMT_UNSUPPORTED_CONSTRUCT` if an imported contract clause cannot be lowered, instead of ignoring it and verifying callers against a weakened contract.

### 2.3 Lossless `ModuleInterfaceSummary` & Canonical Type Parsing
Extend `src/interface_summary.zig` (strictly excluding `impl fn` bodies so `interface_hash` invariance holds bit-for-bit):
- Add `StructSummary { name, fields: []const FieldSummary }`.
- Add `EnumSummary { name, variants: []const VariantSummary }`.
- Add `ErrorSetSummary { name, tags: []const []const u8 }`.
- Add `ConstSummary { name, type_canonical, int_val: ?i128, bool_val: ?bool }`.
- Canonicalize all new fields into `interface_hash` computation and JSON serialization (`writeJson`).
- In `importContractsFromSummaries`, replace hardcoded `vcgen.VcType.i64Type()` (`lines 554, 568, 586`) with `parseCanonicalVcType(allocator, type_str, summary_structs, summary_enums, summary_errors, use_bv)`.

---

## 3. Algebraic Types (`?T`, `Err!T`, `enum`/`match`) in `VcGenerator`

### 3.1 Optionals (`?T`)
- **Symbolic state**: `SymVal.optional { is_some_smt: []const u8, val: *SymVal }` (`is_some_smt` is `Bool`).
- **Literals & constructors**:
  - `null` -> `is_some_smt = "false"`, `val = freshSymVal("null_unused", inner)`.
  - `opt_some(v)` -> `is_some_smt = "true"`, `val = v`.
- **Comparisons**:
  - `x == null` -> `(not x.is_some)`.
  - `x != null` -> `x.is_some`.
  - `x == y` (two `?T`) -> `(or (and (not x.is_some) (not y.is_some)) (and x.is_some y.is_some (= x.val y.val)))`.
- **Unwrap (`opt_unwrap(x)` / `x.?`)**:
  - Emit proof obligation `x.is_some` with new error code `E_SMT_NULL_DEREF` (add to `ObligationKind.null_deref` and `docs/playbooks/VERIFICATION_AND_TEST_MATRIX.md`).
  - Return `x.val.*`.
- **Branch merge**: reuse existing `mergeSymValIte` (`vcgen.zig:378-391`).
- **Contract helpers**: support `x != null`, `x == null`, and `x.?` inside `requires`/`ensures`.

### 3.2 Error Unions (`Err!T`)
- **Tag assignment**: assign deterministic `Int` IDs: `0` = success (`ok`), `1..K` = sorted lexicographic order of error tag names across the active `ErrorSet`.
- **Symbolic state**: `SymVal.err_union { err_tag_smt: []const u8, payload: *SymVal }`.
- **Constructors**:
  - Ok value `v` -> `err_tag_smt = "0"`, `payload = v`.
  - `error.Tag` -> `err_tag_smt = "<id>"`, `payload = freshSymVal("err_unused", ok_ty)`.
- **`try expr`**:
  1. Evaluate `ev = evalExpr(expr)`.
  2. Record an early-return `ReturnPath` guarded by `(and pc (> ev.err_tag 0))` returning `.err_union { .err_tag_smt = ev.err_tag, .payload = fresh }`.
  3. Strengthen continuation path condition: `pc := (and pc (= ev.err_tag 0))`.
  4. Return `ev.payload.*`.
- **`expr catch |e| fallback`**:
  1. Evaluate `ev = evalExpr(expr)`.
  2. Verify `fallback` under path condition `(and pc (> ev.err_tag 0))` with local `e` bound to `ev.err_tag`.
  3. Verify ok continuation under `(and pc (= ev.err_tag 0))` producing `ev.payload.*`.
  4. Merge modified locals and result expression via `mergeSymValIte` on condition `(= ev.err_tag 0)`.
- **Contract helpers**: recognize `is_ok(x)` (`(= x.err_tag 0)`), `is_err(x)` (`(> x.err_tag 0)`), and `err_tag(x)`.

### 3.3 Tagged `enum` & `match`
- **Symbolic state**: `SymVal.enum_val { ty: VcType, tag_smt: []const u8, payloads: []const SymVal }` (one symbolic slot per variant with payload, indexed deterministically by variant index `0..V-1`; scalar-only enums use `payloads = &.{}`, and `tag_smt` is bounded `0 <= tag < V`).
- **Constructor (`Enum.Variant` / `Enum.Variant(payload)`)**: sets `tag_smt = "<variant_idx>"` and populates slot `variant_idx` (fresh unconstrained values for inactive slots).
- **`match` statement & expression**:
  - Track `covered_cond = "false"`.
  - For each arm `i` matching variant `k` (or int/bool literal `v`):
    - Arm condition: `arm_cond = (and (not covered_cond) (= subj.tag k))` (or `(not covered_cond)` for wildcard `_`).
    - Update `covered_cond = (or covered_cond arm_cond)`.
    - Execute arm body under `(and pc arm_cond)` with any payload binding mapped to `subj.payloads[k]`.
    - Merge arm env (and arm result expression for `match_expr`) into running state via `mergeSymValIte(arm_cond, arm_val, prev_val)`.
  - Early `return` inside an arm records a `ReturnPath` guarded by `arm_cond` and excludes that arm's continuation from the post-`match` path condition.

---

## 4. First-Class `Arena(T)` / `Handle(T)` Ghost-Heap Integration

Wire the existing standalone helpers (`ArenaGhostState`, `ArenaGhostHandle`, `vcgen.zig:1470-1582`) directly into `VcGenerator`:

### 4.1 `SymVal` & Merge/Havoc Rules
- Add `SymVal.arena_val { elem_ty: VcType, base_name: []const u8, step: usize, state: ArenaGhostState }` and `SymVal.handle_val { elem_name: []const u8, handle: ArenaGhostHandle }`.
- `mergeSymValIte` on `.arena_val` merges all 5 fields (`alive`, `gen`, `vals`, `next`, `len`) using SMT `(ite cond a b)` expressions (valid in `QF_AUFLIA` because arrays are first-class terms in Z3!).
- `mergeSymValIte` on `.handle_val` merges `idx` and `gen` using `(ite cond ...)`.
- **Loop-header Havoc**: when an `arena_val` appears in `modifies_locals` of a `while` loop, declare fresh `alive__havoc`, `gen__havoc`, `vals__havoc`, `next__havoc`, `len__havoc`, asserting:
  - `(>= next__havoc next_pre)` (monotonic slot allocation)
  - `(>= len__havoc 0)`
  - Preserving loop invariants asserted over `arena.len()` / `arena.is_alive(h)`.

### 4.2 Method Call Lowering in `tir_bridge.zig` & `vcgen.zig`
| Jig Call | VCGen Semantics |
| :--- | :--- |
| `Arena(T).init(cap)` | `emitArenaInit` -> `alive=const(false)`, `gen=const(1)`, `next=0`, `len=0` |
| `a.alloc(val)` | Calls `emitArenaAlloc` with fresh free slot `slot_expr = a.next` (or fresh `s` with `not alive[s]`, `s >= 0`); updates `a` in env; returns `handle_val { idx, gen = prev.gen[idx] }` |
| `a.get(h)` | Returns `SymVal.optional { is_some_smt = is_alive(a, h), val = select(a.vals, h.idx) }` |
| `a.set(h, val)` | Emits obligation `is_alive(a, h)` (error code `E_SMT_STALE_HANDLE`); updates `vals = store(a.vals, h.idx, val)` |
| `a.remove(h)` | Calls `emitArenaRemove` (increments `gen[h.idx]` by `+1` and decrements `len` iff `is_alive(a, h)`); updates `a` in env |
| `a.is_alive(h)` | Returns `bool`: `(and (select a.alive h.idx) (= (select a.gen h.idx) h.gen))` |
| `a.len()` | Returns `Int`: `a.len` |

### 4.3 New Diagnostic Codes Introduced by Spec 08
- `E_SMT_NULL_DEREF` — unproven `?T` unwrap (`is_some` may be `false`).
- `E_SMT_STALE_HANDLE` — unproven `Arena.set` / unchecked handle access (`is_alive` may be `false`).

Both codes must carry Z3 `counterexample` JSON and valid `span` fields matching `docs/agent_protocol.json`.
