# Spec 02 — Canonical Type System, Bidirectional Checking & Capabilities

This specification defines how the newly landed **`src/types.zig`** (`TypePool`, `TypeId`, `IntMeta`, `CapBit`, `CapSet`) replaces the untyped M9 `src/sema.zig` analyzer so that **`jig check` enforces 100% of static type safety, capability safety, and interface soundness** before TIR lowering or codegen ever runs.

**Target Milestone**: M10 (with M13 rules for `enum`, `match`, `catch`, and multi-param generics).

---

## 1. Existing Contract in `src/types.zig`

Do not duplicate or re-invent type structures in `sema.zig`. Consume these landed primitives directly:
- `types.TypeId` (`u32`) with deterministic built-ins `invalid=0`, `void_ty=1`, `never_ty=2`, `bool_ty=3`, `untyped_int_ty=4`, `untyped_float_ty=5`, `i8_ty..usize_ty` (`6..17`), `f32_ty=18`, `f64_ty=19`, `str_ty=20`.
- `types.TypePool`: structural deduplicating interners (`internSlice`, `internArray`, `internOptional`, `internErrorUnion`, `internArena`, `internHandle`, `internFnSig`), two-phase nominal registration (`registerStruct` -> `setStructFields`, `registerEnum`, `registerErrorSet`, `registerInterface`, `registerTypeParam`).
- `types.IntMeta.fitsLiteral(val: i128) bool`: range-checks integer literals against contextual targets.
- `types.TypePool.canImplicitlyCoerce(from, to) bool`: enforces **zero implicit integer widening or signedness conversion**.
- `types.TypePool.containsSecondClassRef(id) bool`: cycle-safe transitive escape predicate.
- `types.CapSet`: bitset lattice (`fromSlice` rejects mixing `pure` with effect caps; `isSubsetOf` and `missingFrom` drive `E_CAP_VIOLATION`).

---

## 2. Three-Pass Semantic Analysis Architecture (`src/sema.zig`)

Replace the M9 2-pass `Sema.analyze()` with a deterministic **3-pass** design emitting a side-table `ExprTypeMap` for `src/tir_lower.zig`:

```zig
pub const ExprTypeMap = std.AutoHashMap(*const ast.Expr, types.TypeId);
pub const StmtLocalMap = std.AutoHashMap(*const ast.Stmt, types.TypeId);
pub const CallTargetInfo = struct {
    module_alias: ?[]const u8 = null,
    decl_name: []const u8,
    sig_id: types.TypeId,
    type_args: []const types.TypeId = &.{},
    is_builtin: bool = false,
};
pub const CallTargetMap = std.AutoHashMap(*const ast.Expr, CallTargetInfo);

pub const TypedModule = struct {
    module: *const ast.Module,
    pool: *types.TypePool,
    expr_types: ExprTypeMap,
    local_types: StmtLocalMap,
    call_targets: CallTargetMap,
    fn_sigs: std.StringHashMap(types.TypeId),
    struct_ids: std.StringHashMap(types.TypeId),
    enum_ids: std.StringHashMap(types.TypeId),
    iface_ids: std.StringHashMap(types.TypeId),
    error_set_ids: std.StringHashMap(types.TypeId),
};
```

### Pass 1: Nominal Type & Interface Header Registration
Iterate every `TopDecl` and register shells **without** resolving field/method bodies yet (enables mutual and recursive types such as `struct Node { next: ?Handle(Node) }`):
- `struct_decl`: `pool.registerStruct(mod_id, name, generic_type_param_ids)` -> store in `struct_ids`. Also register its `generic_params` as `TypeInfo.type_param` (bound to placeholder interface IDs until Pass 2).
- `enum_decl`: register empty enum shell -> `enum_ids`.
- `error_set_decl`: `pool.registerErrorSet(name, tags)` -> `error_set_ids`.
- `interface_decl`: `pool.registerInterface(mod_id, name)` -> `iface_ids`.
- `global_var`: reject non-`unsafe` global `var` (`E_GLOBAL_MUT_VAR`), and reject `unsafe var` under `--forbid-unsafe` (`E_UNSAFE_FORBIDDEN`).
- Reject duplicate declaration names in the same module (`E_DUPLICATE_DECL`).

### Pass 2: Field, Interface Method, `spec fn`, and `impl fn` Signature Resolution
1. Resolve every `struct` field `TypeExpr` -> `TypeId` and call `pool.setStructFields(id, fields)`.
   - Detect direct infinite-size value cycles (`struct A { b: B }`, `struct B { a: A }` without `Handle`/`[]` indirection) and emit `E_RECURSIVE_VALUE_TYPE`.
   - Validate `Arena(T)` inner type: if `pool.containsSecondClassRef(T)` emit `E_REF_ESCAPE_FIELD` (spec 03).
2. Resolve every `enum` backing integer (`u8..u128`, `i8..i128`) and variant payload types. Validate explicit discriminants fit `backing_int` and are unique (`E_DUPLICATE_DISCR`).
3. Resolve every `interface` method signature and `CapSet` via `CapSet.fromSlice` (reporting `E_UNKNOWN_CAP` or `E_PURE_MIXED_CAPS`).
4. Resolve every `spec fn` and `impl fn` parameter mode/type, return type, and `CapSet`:
   - Enforce `checkSpecImplMatch`:
     - Exact same `params.len`, `mode`, `TypeId` equality (`sp.ty == ip.ty`), and `ret_ty` equality.
     - Generic parameter count and constraint `interface_type` `TypeId` must match.
     - `impl_caps.isSubsetOf(spec_caps)` must hold (`E_SPEC_IMPL_MISMATCH` if `impl` claims any cap not granted by `spec`).
   - Also validate `caps` on `main()`: must return `void`, `i32`/`i64`, `!void`, or `!i32`/`!i64`.
5. Resolve `const` declarations and `unsafe var` initializer expressions against their declared types (if annotated).

### Pass 3: Bidirectional Statement & Expression Checking
Eagerly analyze **every** `impl fn` (even uncalled functions) and **every** contract expression (`requires`, `ensures`, `invariant`) using:
```zig
fn checkExpr(self: *BodyCtx, expr: *const ast.Expr, expected: ?types.TypeId) anyerror!types.TypeId
```
Every successful check records `expr_types.put(expr, resolved_ty)`. On error, record a diagnostic and return `types.invalid` to suppress cascading secondary errors on parent expressions (poison propagation rule: if a child returns `types.invalid`, parent silently returns `types.invalid` unless reporting an independent error).

---

## 3. Formal Bidirectional Typing Rules

Notation: `Γ ⊢ e ⇒ T` (synthesize type `T`), `Γ ⊢ e ⇐ T` (check against expected type `T`).

### 3.1 Literals & Local Bindings
- **Integer Literal `n`**:
  - Under `expected = T` where `T` is `int_type(meta)`: check `meta.fitsLiteral(n)`; if false, emit `E_INT_LITERAL_OVERFLOW`! Else synthesize `T`.
  - Under `expected = ?T` or `Err!T` where inner/payload is `int_type`: check against inner type.
  - Under `expected = null` (e.g., `let x = 42;`): synthesize `types.untyped_int_ty`. At `let`/`var` binding completion, default unconstrained `untyped_int_ty` to `types.i64_ty` (checking `i64` bounds).
  - Under `expected = f32`/`f64`: reject integer literal without decimal point or `@as` (`E_TYPE_MISMATCH`) — explicitness rule!
- **Float Literal `f`**: Checks against `f32`/`f64`, defaults to `f64_ty` when unconstrained.
- **String Literal `"..."`**: Always synthesizes `types.str_ty` (`[]const u8`).
- **Bool Literal `true`/`false`**: Always synthesizes `types.bool_ty`.
- **`null`**: Valid **only** under `expected = ?T` (`E_TYPE_MISMATCH` if unconstrained).
- **`let x = e;` / `var x = e;`**:
  - Records `is_mutable = false` (`let`) or `true` (`var`). Assigning to a `let` binding, `in` parameter, or `value` parameter emits `E_IMMUTABLE_ASSIGN`.
  - Mutating fields of an `inout` parameter IS allowed; mutating a `[]const T` element (`slice[i] = v`) emits `E_CONST_SLICE_WRITE`.

### 3.2 Operators (Strictly Homogeneous)
- **Logical (`&&`, `||`, `!`)**: All operands must be `bool_ty`; result is `bool_ty`.
- **Arithmetic (`+`, `-`, `*`, `/`, `%`, `+%`, `-%`, `*%`)**:
  - If one operand is `untyped_int_ty` and the other is `int_type(M)`, unify both to `M` and range-check the literal against `M`.
  - Otherwise require exact `lhs_ty == rhs_ty` and numeric type (`int_type` for `%`, `+%`, `-%`, `*%`; `int_type` or `float_type` for `+`, `-`, `*`, `/`).
  - **No implicit `i32 + i64` or `i64 + u64`!** Emit `E_TYPE_MISMATCH` suggesting `@as(target, expr)`.
- **Bitwise (`&`, `|`, `^`, `~`)**: Exact homogeneous `int_type` operands; result is same `int_type`.
- **Shifts (`<<`, `>>`)**: LHS must be `int_type(M)`. RHS must be an `int_type` (untyped literal checked to satisfy `0 <= n < M.effectiveBits()`; if literal `>= bits`, emit compile-time `E_SHIFT_OUT_OF_RANGE` immediately!). Result type is `LHS`'s type.
- **Equality (`==`, `!=`)**: Homogeneous `int_type`, `float_type`, `bool_ty`, `enum_type` (unit/backing), `Handle(T)` (same `T`), or `?T == null`. Result is `bool_ty`.
- **Ordering (`<`, `<=`, `>`, `>=`)**: Homogeneous `int_type` or `float_type`. Result is `bool_ty`.

### 3.3 Explicit `@as(TargetType, expr)` Conversion Matrix

| Source -> Target | Allowed? | Runtime / SMT Semantics |
| :--- | :---: | :--- |
| `int_type -> int_type` | Yes | Narrowing/widening/reinterpreting cast (checked or documented truncation in Spec 04 & 07) |
| `float_type -> float_type` | Yes | Precision widening/narrowing (`f32 <-> f64`) |
| `int_type <-> float_type` | Yes | Numeric conversion |
| `enum(Int) <-> Int` | Yes | Backing discriminant cast |
| `bool -> u1/u8/i64` | No (`E_TYPE_MISMATCH`) | Use explicit `if (b) 1 else 0` |
| `slice <-> slice` (diff elem) | No (Safe) | Forbidden in Safe code |
| `Handle(A) -> Handle(B)` | No (`E_TYPE_MISMATCH`) | Preserves handle type safety |
| `untyped_int -> int_type` | Yes | Range-checked against target `IntMeta` |

### 3.4 Struct Initializers, Field Access & Indexing
- **`StructName { .f1 = e1, .f2 = e2 }`**:
  - Verify `StructName` exists in `struct_ids` (or imported public structs).
  - Verify every field name exists (`E_FIELD_NOT_FOUND`), no field is repeated (`E_DUPLICATE_STRUCT_FIELD`), and **every** field declared on `StructName` is initialized (`E_MISSING_STRUCT_FIELD` — zero uninitialized memory!).
  - Check each `e_i` against `field_i.ty`.
- **Field Access `obj.field`**:
  - On `slice`: `.len` synthesizes `types.usize_ty`! Any other field emits `E_FIELD_NOT_FOUND`.
  - On `struct_type`: look up `field` in `fields`; emit `E_FIELD_NOT_FOUND` if absent.
  - On `invalid`: return `invalid` silently.
- **Indexing `obj[idx]`**:
  - `obj` must be `slice` or `array` (`E_NOT_INDEXABLE` otherwise).
  - `idx` must coerce to `usize_ty` or any `int_type` (note: SMT bounds check ensures `0 <= idx < obj.len`!).
  - Synthesizes `elem_ty`.
- **Slicing `obj[lo..hi]`**:
  - `obj` must be `slice` or `array`. Synthesizes `[]const elem` if `obj` is const slice, else `[]elem`.

### 3.5 Optionals (`?T`), Error Unions (`Err!T`), `try`, and `catch`
- **`try e`**:
  - Synthesize `e_ty = checkExpr(e, null)`.
  - Must be `error_union { err_set, payload }` (`E_TRY_ON_NON_ERROR` otherwise).
  - Enclosing function's `ret_ty` must be `error_union { fn_err_set, _ }` (`E_TRY_OUTSIDE_ERROR_FN` otherwise).
  - If `fn_err_set != null`, verify `e`'s `err_set` is a subset of `fn_err_set` (`E_ERROR_SET_MISMATCH`).
  - Synthesizes `payload`.
- **`e catch |err| handler`**:
  - `e` must be `error_union { err_set, payload }`.
  - `err` is bound immutably to `err_set` (or anonymous error tag type) inside `handler`.
  - `handler` must check against `payload` (or `never_ty` if it returns/breaks/continues).
- **`error.Tag`**:
  - Synthesizes the enclosing function/expected `error_set` if `Tag` belongs to it; emits `E_UNKNOWN_ERROR_TAG` if declared `error_set` omits `Tag`.

### 3.6 `match` Exhaustiveness Algorithm
1. For `bool`: exhaustive iff both `true` and `false` appear, or `_` appears.
2. For `enum_type`: track a boolean bitset `covered[0..variants.len]`. Each `.Variant` arm sets its bit (duplicate sets emit `E_UNREACHABLE_MATCH_ARM`). After all arms, if no `_` wildcard exists and any bit is `false`, emit `E_NON_EXHAUSTIVE_MATCH` listing the uncovered variant names.
3. For `int_type`: exhaustive iff a `_` wildcard arm appears (finite small enums like `bool` excepted).
4. Any arm appearing after `_` emits `E_UNREACHABLE_MATCH_ARM`.

### 3.7 Contract Clause Typing (`requires`, `ensures`, `invariant`)
- Every `requires`, `ensures`, and `invariant` expression **must** check against `types.bool_ty` (`E_TYPE_MISMATCH` otherwise).
- `result` is legal **only** inside `ensures` clauses and has type `fn.ret_ty`.
- `old(expr)` is legal **only** inside `ensures` clauses; `expr` is checked in the entry parameter scope.
- Calls inside contracts must be `CapSet.pure` (`E_CAP_VIOLATION` if a contract calls an effectful function!).

---

## 4. Definition-Site Constrained Generics

Unlike C++ templates or Zig's bare `anytype`, Jig checks every generic function **once** at its definition site:

1. Suppose `impl fn process(T: Hashable)(in x: T) -> u64 caps(pure) { return T.hash(x); }`.
2. Inside `process`, `x` has type `TypeInfo.type_param { name: "T", constraint_iface: Hashable }`.
3. Method call `T.hash(x)` resolves exclusively against `Hashable.methods`. Calling `T.nonexistent(x)` fails immediately at the definition site with `E_INTERFACE_VIOLATION` — even if `process` is never instantiated!
4. Calling an interface method whose `CapSet` exceeds `process`'s declared `caps(...)` fails immediately at the definition site with `E_CAP_VIOLATION`.
5. At any call site `process(MyKey)(k)`:
   - Check in `O(|methods|)` that `MyKey` implements every method of `Hashable` with identical parameter modes/types (substituting `T -> MyKey`), identical return type, and `concrete_caps.isSubsetOf(iface_method_caps)`.
   - Record concrete `type_args = [MyKey]` in `CallTargetMap` for `src/mono.zig`.

---

## 5. Complete `Sema` Error Code Catalog

| Error Code | Trigger |
| :--- | :--- |
| `E_DUPLICATE_DECL` | Two top-level declarations share the same name in a module |
| `E_UNKNOWN_DECL` | Undefined identifier, function, struct, enum, or imported symbol |
| `E_TYPE_MISMATCH` | Expected type `A`, got incompatible type `B` (no implicit widening) |
| `E_INT_LITERAL_OVERFLOW` | Integer literal does not fit contextual `IntMeta` range |
| `E_SHIFT_OUT_OF_RANGE` | Constant shift count `< 0` or `>= LHS bit width` |
| `E_FIELD_NOT_FOUND` | Unknown field on struct or slice (only `.len` exists on slices) |
| `E_DUPLICATE_STRUCT_FIELD` | Same field listed twice in struct initializer |
| `E_MISSING_STRUCT_FIELD` | Struct initializer omits a required field |
| `E_RECURSIVE_VALUE_TYPE` | Struct contains itself by value without `Arena`/`Handle`/`[]` |
| `E_NOT_INDEXABLE` | Indexing a non-slice, non-array expression |
| `E_ARITY_MISMATCH` | Wrong number of arguments or generic type arguments |
| `E_IMMUTABLE_ASSIGN` | Assigning to `let`, `in`, or `value` binding |
| `E_CONST_SLICE_WRITE` | Writing to element of `[]const T` |
| `E_NON_EXHAUSTIVE_MATCH` | `match` misses enum variants, booleans, or `_` |
| `E_UNREACHABLE_MATCH_ARM` | Duplicate pattern or arm placed after `_` |
| `E_TRY_OUTSIDE_ERROR_FN` | `try` used in function not returning `!T` or `Err!T` |
| `E_TRY_ON_NON_ERROR` | `try` applied to non-error-union value |
| `E_ERROR_SET_MISMATCH` | Propagated error set not subset of caller return error set |
| `E_UNKNOWN_ERROR_TAG` | `error.Foo` not declared in expected named error set |
| `E_UNKNOWN_CAP` | Capability name not in `CapBit` lattice |
| `E_PURE_MIXED_CAPS` | `caps(pure, ...)` mixes `pure` with effect capability |
| `E_CAP_VIOLATION` | Caller or contract lacks callee's required `CapSet` |
| `E_SPEC_IMPL_MISMATCH` | `impl fn` signature, generics, or `caps` disagrees with `spec fn` |
| `E_INTERFACE_VIOLATION` | Type fails interface constraint or generic calls unpromised method |
| `E_GLOBAL_MUT_VAR` | Module-level `var` without `unsafe` |
| `E_UNSAFE_REQUIRED` | Unsafe intrinsic outside `unsafe { ... }` |
| `E_UNSAFE_FORBIDDEN` | `unsafe` block/var used with `--forbid-unsafe` |
