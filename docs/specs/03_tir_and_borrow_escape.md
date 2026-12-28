# Spec 03 — Typed IR (TIR) Lowering, Escape Analysis & Borrow/Sink Checking

This specification defines `src/tir_lower.zig` and `src/borrow_check.zig`, wiring the landed **`src/tir.zig`** skeleton into the main compiler pipeline so that second-class reference safety, disjoint field borrowing, linear `sink` ownership, and exact loop modification sets are enforced over a real control-flow graph (CFG).

**Target Milestone**: M11 (retiring `src/jir.zig` as the primary front-end IR).

---

## 1. Existing Contract in `src/tir.zig`

Consume these landed, unit-tested building blocks directly:
- `tir.LocalId`, `tir.BlockId`, `tir.LocalKind`, `tir.LocalDecl`.
- `tir.Projection` (`.field`, `.index`, `.deref_inout`) and `tir.Place`.
- `tir.classifyPlaceOverlap(a, b) -> OverlapKind` (`.disjoint`, `.exact_or_prefix`, `.may_overlap_index`).
- `tir.findCallBorrowConflict(param_modes, param_types, arg_places, pool) -> ?BorrowConflict`.
- `tir.Operand`, `tir.Rvalue`, `tir.TirStmt`, `tir.Terminator`, `tir.BasicBlock`, `tir.LoopInfo`, `tir.TirFn`, `tir.TirModule`.
- `tir.computeLoopModifies(allocator, blocks, body_bbs) -> []const LocalId`.
- `tir.checkSinkLinearity(allocator, func) -> ?SinkViolation`.
- `tir.validateCfg(allocator, func) -> bool`.

---

## 2. AST-to-TIR Lowering (`src/tir_lower.zig`)

### 2.1 Builder Invariants
Each `FnLowerer` builds one `tir.TirFn`:
- Local `0` is always reserved for `return_slot` (typed `fn.ret_ty`).
- Locals `1..=param_count` hold parameters in declaration order (`pass_mode` preserved verbatim).
- Every `BasicBlock` terminates with exactly one `Terminator`; unreachable fallthrough after `return`/`break`/`continue` does not emit dead statements into the terminated block.
- At the end of `lowerFn`, `std.debug.assert(try tir.validateCfg(allocator, &tir_fn))` must hold.

### 2.2 Control-Flow Lowering Templates

#### Short-Circuit `a && b`
Lower into a diamond so `b` (and any obligations inside `b`, such as `i < buf.len && buf[i] == 0`) executes **only** when `a` is `true`!
```text
entry_bb:
    t_a = lowerExpr(a)
    branch t_a -> rhs_bb, false_bb
rhs_bb:
    t_b = lowerExpr(b)
    t_res = t_b
    goto join_bb
false_bb:
    t_res = const_bool(false)
    goto join_bb
join_bb:
    // continues with t_res
```
`a || b` is symmetric (`true_bb` sets `t_res = true`; `rhs_bb` evaluates `b`).

#### `try expr` Unwind Branch
```text
cur_bb:
    call dst=t_union callee(...) -> next=check_bb, unwind_err_bb=err_bb
check_bb:
    t_is_err = is_err(t_union)
    branch t_is_err -> err_bb, ok_bb
err_bb:
    t_err = extract_err(t_union)
    ret t_err
ok_bb:
    t_val = extract_payload(t_union)
    // continues with t_val
```
*(Note: For `catch |err| handler`, `err_bb` binds `err`, runs `handler`, assigns `t_val` if handler doesn't diverge, and jumps to `join_bb`.)*

#### `if (cond) { T } else { E }`
```text
entry_bb:
    t_c = lowerExpr(cond)
    branch t_c -> then_bb, else_bb
then_bb: ... (goto join_bb if not terminated)
else_bb: ... (goto join_bb if not terminated)
join_bb: ... (omitted only if both branches diverge)
```

#### `while (cond) invariant invs...; { body }`
```text
pre_bb:
    goto header_bb
header_bb:
    t_c = lowerExpr(cond)
    branch t_c -> body_entry_bb, exit_bb
body_entry_bb:
    ... (nested blocks recorded in body_bbs)
    // continue -> header_bb
    // break    -> exit_bb
    goto header_bb
exit_bb:
    ...
```
Immediately after lowering the loop, call:
```zig
const modifies = try tir.computeLoopModifies(allocator, blocks.items, loop_body_bbs.items);
try loops.append(.{
    .header_bb = header_bb,
    .body_bbs = try loop_body_bbs.toOwnedSlice(),
    .exit_bb = exit_bb,
    .modifies_locals = modifies,
});
```
Maintain a stack of active `(continue_bb, break_bb)` targets for nested `while` / desugared `for` loops.

#### `match (scrutinee) { ... }`
- Lower `scrutinee` into local `t_s`.
- For unit enums / ints / bools: emit `Terminator.switch_int` with exact integer discriminants and `otherwise_bb` pointing to wildcard arm or `unreachable_term`.
- For tagged unions: extract discriminant into `t_tag`, emit `switch_int`, and inside each arm block extract the variant payload into a fresh immutable local.

#### Compound Assignments (`+=`, `-=`, `*=`, `/=`)
Desugar `place += rhs` into:
```text
t_cur = copy(place)
t_rhs = lowerExpr(rhs)
place = binary(add, t_cur, t_rhs, place_ty)
```
This guarantees arithmetic overflow/div-by-zero checks apply identically to compound assignments and plain binary expressions.

### 2.3 Place Extraction & `move_sink` Tagging
- Whenever lowering an lvalue (`x`, `x.f`, `x.f.g`, `arr[i]`), build a `tir.Place` with exact `field.index` resolved from `TypePool.get(struct_ty).struct_type.fields`.
- At a `Terminator.call`, populate `param_modes` from the callee's `TypeInfo.fn_sig` (or imported `ModuleInterfaceSummary` signature).
- For any argument whose parameter mode is `.sink` (or `Arena.deinit(sink self)`): emit `Operand.move_sink(place)` instead of `Operand.copy(place)`.

### 2.4 Retaining Contract Clauses
Keep resolved `spec fn` / `impl fn` `requires`/`ensures` and loop `invariant` clauses mapped by `(fn_name)` and `(header_bb)` in a side table `TirContractMap` consumed by `src/smt/tir_bridge.zig` (Spec 04).

---

## 3. Deep Escape, Borrow & Linearity Pass (`src/borrow_check.zig`)

`borrow_check.checkModule(allocator, tir_mod, pool, diags)` runs **four formal safety rules** on every `TirFn` in `tir_mod`:

### Rule 1 — Transitive Return Escape (`E_REF_ESCAPE_RETURN`)
**M9 Bug Fixed**: M9 only checked `if (return_expr == .ident and local_slices.contains(name))`, allowing `struct Wrapper { buf: []i64 }` to smuggle a slice right out of a function.

**v1.0 Rule**:
- For every `TirFn`: if `pool.containsSecondClassRef(func.ret_ty)` is `true`, emit `E_REF_ESCAPE_RETURN` immediately at `func.span`!
- Why is this both sound and zero-complexity? Because Jig forbids first-class returning of any value transitively containing a borrowed slice or reference — callers pass an `inout` destination buffer or return an owned `Arena(T)`/`Handle(T)` instead.
- *(Exception: compiler-internal builtins may opt out only if explicitly marked; user-defined Safe functions have zero exceptions.)*

### Rule 2 — Transitive Field, `Arena(T)`, and Global Escape (`E_REF_ESCAPE_FIELD`)
A second-class reference **may not** be stored anywhere that outlives the current stack frame:
1. **`Arena(T)` Element Restriction**: Checked in `Sema` Pass 2 and verified here — for any `TypeInfo.arena { elem }`, if `pool.containsSecondClassRef(elem)` is `true`, emit `E_REF_ESCAPE_FIELD`.
2. **Global `unsafe var` Restriction**: No module-level variable may have `pool.containsSecondClassRef(ty)`.
3. **`inout` Parameter Destination Restriction**: On any `TirStmt.assign { dst, src }`, if `dst` has root `local` whose `pass_mode == .inout` **and** `dst.projections.len > 0` (writing into a caller-owned struct field or slice element), check `pool.containsSecondClassRef(src_ty)`. If `true`, emit `E_REF_ESCAPE_FIELD`!
4. **Local Struct Holding Temporary Slice**: Allowed **within** the current function frame (e.g., `let cursor = ByteCursor { .buf = input_slice, .pos = 0 };`), because Rule 1 guarantees `cursor` can never be returned and Rule 2.3 guarantees it can never be written into an `inout` parameter!

### Rule 3 — Disjoint Field Mutable Aliasing (`E_MUT_ALIAS`)
**M9 Limitation Fixed**: M9 checked `rootIdentName(a)` equality, falsely rejecting disjoint borrows like `swap_halves(&ctx.rx, &ctx.tx)` while missing complex projection conflicts.

**v1.0 Rule**:
- At every `Terminator.call`, build `arg_places: []const ?tir.Place` (where `.copy(p)` and `.move_sink(p)` yield `p`, and literals/rvalues yield `null`).
- Invoke `tir.findCallBorrowConflict(c.param_modes, param_types, arg_places, pool)`.
- If non-null `conflict`:
  - Emit `E_MUT_ALIAS` with a 2-node `conflict_chain` pointing to `args[conflict.arg_a]` and `args[conflict.arg_b]`.
  - Include exact reason:
    - `.exact_or_prefix` -> `"overlapping borrow of the same place or prefix"`
    - `.may_overlap_index` -> `"dynamic array/slice index borrows may alias at runtime"`
- **Local Rebinding Guard**: Track `alias_origin: AutoHashMap(LocalId, LocalId)` when a `let s2 = s1;` copies a second-class reference; replace `s2`'s root with `s1`'s root before running `findCallBorrowConflict`, preventing alias laundering via `let copy = x; foo(x, copy);`!
  - Example caught:
    ```jig
    let alias: []i64 = buf;
    mutate_both(buf, alias); // ERROR: E_MUT_ALIAS (both resolve to root `buf`!)
    ```

### Rule 4 — Linear `sink` Ownership (`E_USE_AFTER_SINK`)
Invoke `tir.checkSinkLinearity(allocator, &func)` on every `TirFn`:
- If a value is moved via a `sink` parameter (e.g. `Arena.deinit(sink self)` or custom `consume(sink buf)`), **any** subsequent read, borrow, field write, or second `sink` move along **any** reachable CFG path (including diamond merges where only one branch moved it!) emits `E_USE_AFTER_SINK` with the exact `block` and `span`.
- Full root reassignment (`x = new_val;`) clears the moved bit and restores validity.
- Moving a `sink` variable inside a `while` loop without unconditionally reassigning it in the same iteration is caught automatically by the forward worklist reaching the loop header on iteration 2!

---

## 4. `slice.len` & Safe Bounds Interaction

In TIR, `slice.len` is represented explicitly as `Rvalue.slice_len(place)` rather than a magic identifier `buf_len`.
- Because `slice.len` only reads the slice header length (immutable value `usize`), reading `buf.len` in the same call that mutates elements does **not** conflict with a second argument — *unless* `buf` itself is passed as `inout` resizing/replacing the slice header (Wait: if `push(inout buf, buf.len)` is written, evaluate `buf.len` into a temporary `t_len` *before* evaluating the `inout` borrow at the call site, matching left-to-right/value-before-borrow evaluation!).
- Lowering `buf.len` into a value temporary `t_len` ensures `tir.findCallBorrowConflict` sees `null` (pure value copy) for the `usize` argument.

---

## 5. Pass Acceptance Criteria (M11 Exit Tests)

1. **Positive**: `ctx.rx` and `ctx.tx` passed simultaneously as `inout` -> passes `jig check` and runs natively.
2. **Negative**: `ctx` passed as `inout` and `ctx.rx` passed as `in` -> `E_MUT_ALIAS` (`.exact_or_prefix`).
3. **Negative**: `arr[i]` and `arr[j]` passed simultaneously as `inout` -> `E_MUT_ALIAS` (`.may_overlap_index`).
4. **Negative**: Alias laundering `let b = a; f(inout a, inout b)` -> `E_MUT_ALIAS`.
5. **Negative**: Nested struct slice return `struct Wrap { inner: Inner }` where `Inner { s: []u8 }` -> `E_REF_ESCAPE_RETURN`.
6. **Negative**: Writing a local slice into an `inout` struct's field -> `E_REF_ESCAPE_FIELD`.
7. **Negative**: `struct Bad { s: []u8 }` instantiated as `Arena(Bad)` -> `E_REF_ESCAPE_FIELD`.
8. **Negative**: Calling `deinit(sink a)` on one branch of an `if` and calling `get(a, h)` after the merge -> `E_USE_AFTER_SINK`.
9. **Positive**: Calling `deinit(sink a)` inside a branch followed by `a = Arena(Node).init();` before the merge -> passes `jig check`.
10. **Negative**: Calling `deinit(sink a)` inside a `while` loop without re-initializing -> `E_USE_AFTER_SINK`.
