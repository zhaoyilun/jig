# Spec 14 — Parameterized/Const Generics, Liskov `Self` Interfaces, Hylo Projections, Linear Capabilities & Namespaced Workspaces (M33–M34)

This specification extends [01_language_and_grammar_v1.md](01_language_and_grammar_v1.md), [02_type_system_and_capabilities.md](02_type_system_and_capabilities.md), [03_tir_and_borrow_escape.md](03_tir_and_borrow_escape.md), and [11_jig_test_and_package_workspace.md](11_jig_test_and_package_workspace.md) to deliver reusable verified generic containers, zero-lifetime Hylo-style second-class projections, non-droppable linear resource capabilities with `defer`/`errdefer`, and collision-free transitive multi-package workspaces.

---

## 1. Parameterized Generic `struct`/`enum`, Const Generics & `Self` Behavioral `interface`s (M33)

### 1.1 Defects Closed (`e9e0c64`)
- `src/parser.zig:700-713, 1383` only parses `(...)` type arguments on `"Arena"` and `"Handle"`, making `Box(i64)` or `FixedVec(u8, 32)` syntax errors in type expressions and struct literals.
- `src/mono.zig:310-335` (`substituteTypeWithPool`) does not substitute fields inside `.struct_type`, `.enum_type`, or `.error_union`.
- `src/mono.zig:506, 1025` leaves literal `"T.method"` unrewritten when monomorphizing generic functions.
- `src/sema.zig:610-624, 1897-1917, 2098` resolves `interface` methods with `type_param_env = null` (no `Self`), skips argument type/arity checks on `T.method(...)`, ignores parameter types/modes during conformance checking, and forbids `requires`/`ensures` on `interface` methods.
- `src/interface_summary.zig:19` and `src/sema.zig:789-803` drop multi-parameter `generic_params` beyond `[0]`.

### 1.2 Generic `struct`/`enum` & Const Generic `const N: usize` Syntax
```ebnf
GenericParam    ::= IDENT ":" TypeExpr                 (* type param bound *)
                  | "const" IDENT ":" "usize"          (* const generic param *)
GenericParamList ::= "(" GenericParam ("," GenericParam)* ")"

StructDecl      ::= ["pub"] "struct" IDENT [GenericParamList] [StructInvariant] "{" FieldList "}"
EnumDecl        ::= ["pub"] "enum" IDENT [GenericParamList] "{" VariantList "}"
TypeApp         ::= NamedType "(" (TypeExpr | ConstIntExpr) ("," (TypeExpr | ConstIntExpr))* ")"
StructLit       ::= (IDENT | TypeApp) "{" FieldInitList "}"
```
Example:
```jig
pub struct FixedVec(T: AnyVal, const N: usize)
    invariant self.len <= N;
{
    data: [N]T,
    len: usize,
}

pub enum Maybe(T: AnyVal) {
    None,
    Some: T,
}
```
Semantics:
- **Type Interning (`src/types.zig`)**: extend `TypeInfo.struct_type` and `TypeInfo.enum_type` with `const_args: []const u64 = &.{}` alongside `type_args: []const TypeId`. Interning is canonical over `(module_id, name, type_args, const_args)`.
- **Call-Site Type Inference (`src/sema.zig`)**: when calling a generic `fn` without explicit `(...)` type arguments, infer `T` and `const N` by structural unification against argument `TypeId`s; emit `E_TYPE_MISMATCH` if ambiguous or conflicting.
- **Cross-Module Generics (`src/interface_summary.zig`, `src/spec_lock.zig`)**: store full `generic_params: []const GenericParamSummary` (preserving both type bounds and `const N: usize` params) and include them in `interface_hash` and `spec_lock`. Update `Sema.checkSpecImplMatch` and `substituteTypeWithPool` to recursively substitute inside `[]T`, `[N]T`, `?T`, `Err!T`, `Arena(T)`, `Handle(T)`, `struct_type`, and `enum_type` (including `const N` array lengths!).
- **Stdlib Upgrade**: upgrade `stdlib/fixed_vec.jig` and `stdlib/ring_buf.jig` to generic `FixedVec(T, N)` and `RingBuf(T, N)` while exporting `FixedVec16` / `RingBuf16` aliases for backward compatibility.

### 1.3 `Self` + Behavioral Contracts on `interface`s & Liskov Subtyping
```jig
pub interface Counter {
    fn value(in self: Self) -> i64 caps(pure)
        ensures result >= 0;;
    fn step(inout self: Self, in delta: i64) -> void caps(pure)
        requires delta >= 0;
        ensures self.value() == old(self.value()) + delta;;
}
```
Rules:
1. **`Self` Resolution (`src/sema.zig`)**: bind `Self` in `type_param_env` when analyzing `interface` method signatures and contracts.
2. **Full Conformance Checking (`src/sema.zig:2098`)**: verify EVERY method matches name, exact param count, exact param `PassMode` (`in`/`inout`/`sink`), substituted param `TypeId`, return `TypeId`, and `caps(...)` subset (implementation may use fewer caps, never more).
3. **`T.method(...)` Call Target Recording & Monomorphization (`src/sema.zig`, `src/tir_lower.zig`, `src/mono.zig`)**:
   - Record resolved `(param_idx, method_name)` into `call_targets` inside `checkCallExpr` (enforcing full argument count & type checking!).
   - During `mono.monomorphizeModules`, rewrite every `T.method` call in a specialized clone `fn__<Concrete>` to `<ConcreteMod>_<ConcreteType>_<method>` (deterministic mangled symbol). Verify zero remaining `"T."` callees or `type_param`/`interface_type` nodes in `MonoTirModule`.
4. **Liskov Behavioral Subtyping (`E_IFACE_CONTRACT_WEAKENED`, Z3-verified)**:
   For every concrete type `C` instantiating an `interface I` at any call site or `impl C for I`:
   - **Contravariant preconditions**: prove `I.req(args) => C.req(args)` (implementation cannot demand stronger preconditions than the interface!).
   - **Covariant postconditions**: prove `(I.req(old_args) ∧ C.ens(old_args, args, res)) => I.ens(old_args, args, res)` (implementation cannot guarantee weaker postconditions!).
   - Failure emits **`E_IFACE_CONTRACT_WEAKENED`** with the Z3 counterexample showing how `C` breaks callers relying on `I`.

---

## 2. Hylo-Style Second-Class Projections (`project`/`yield`), Local View Structs & Parameter-Tied Borrows (M34)

### 2.1 Lexically Scoped `project` / `yield` Accessors (Zero `'a` Lifetimes)
Inspired by Hylo's mutable value semantics (`subscript` coroutines), solve container mutation ergonomics without introducing lifetime parameters `'a` or higher-order separation logic:
```ebnf
ProjectDecl ::= ["pub"] "project" "fn" IDENT "(" ParamList ")" "->" ["inout"] TypeExpr "caps" "(" CapList ")" ContractList Block
WithStmt    ::= "with" "(" ("in" | "inout") IDENT "=" CallExpr ")" Block
```
Example:
```jig
pub project fn vec_at(inout v: FixedVec(i64, 16), in idx: usize) -> inout i64 caps(pure)
    requires idx < v.len;
{
    var elem: i64 = v.data[idx];
    yield elem;
    v.data[idx] = elem; // post-yield epilogue automatically restores struct invariant!
}

// Call site:
with (inout slot = vec_at(v, 0)) {
    slot = slot + 10;
}
```
Lowering & Verification Rules:
1. **Exclusivity (`src/borrow_check.zig`)**: while inside the `with` block, all `inout` source arguments passed to the projection remain exclusively locked (`E_MUT_ALIAS` rejects touching `v` directly inside the `with` block!). Projections cannot be stored in structs, returned, or captured in `Arena(T)`.
2. **Inlining in `src/tir_lower.zig` & `src/smt/vcgen.zig`**:
   - Pre-`yield` statements execute under the caller's environment (checking `requires` and bounds!).
   - `yield place;` binds the caller's scoped local (`slot`) directly to the projected `tir.Place` (or temporary `var` with explicit writeback).
   - Post-`yield` epilogue statements execute unconditionally on **every exit** from the `with` block (including early `return`, `break`, `continue`, or `try` propagation!), checking any `struct invariant` on the mutated container.
   - Because lowering is pure lexically-scoped inlining, **no `'a` lifetime annotations and no Creusot prophecy variables (`^x`) ever enter `TypePool` or `Z3`**.

### 2.2 Stack-Local Slice View Structs (`src/sema.zig:1646`, `src/borrow_check.zig`)
- Lift the blanket ban rejecting slice-valued struct field initialization at `sema.zig:1646`: allow constructing a struct containing `[]T` / `[]const T` (e.g., `Cursor { buf: data, pos: 0 }`) when the struct stays purely stack-local or passed as `in` / `inout` parameter within the same scope.
- `borrow_check.zig` tracks transitive `containsSecondClassRef(ty)` origin sets and strictly **continues to reject** returning a slice-bearing struct (unless parameter-tied per §2.3), storing it into an `Arena(T)`, storing it in a global, or assigning it into a caller's `inout` struct field (`E_REF_ESCAPE_FIELD`).

### 2.3 Parameter-Tied Return Borrows (`@borrows(param)`)
Allow pure view/parser functions to return subslices tied directly to an input slice without full lifetime syntax:
```jig
pub spec fn trim_left(in buf: []const u8) -> []const u8 @borrows(buf) caps(pure)
    ensures result.len <= buf.len;;
```
- When a single slice input parameter exists, `@borrows(buf)` may be omitted or written explicitly; when multiple slice inputs exist, `@borrows(p)` is mandatory to disambiguate origin.
- **Borrow-checker rule (`src/borrow_check.zig`)**:
  - Inside the callee, returning a subslice derived from any parameter *not* in `@borrows(...)`, or from a stack-local `[N]T` array, emits **`E_REF_ESCAPE_RETURN`**.
  - At the call site `let s = trim_left(local_buf);`, `s` inherits the exact origin and exclusivity taint of `local_buf` (so returning `s` from a function owning `local_buf` is still caught as `E_REF_ESCAPE_RETURN`!).

---

## 3. Two-Tier Linear Capabilities (`linear struct` + `defer`/`errdefer`) & Namespaced Workspaces (M34)

### 3.1 `linear struct` Non-Droppable Resource Tokens
Combine Jig's world-level `CapSet` lattice (WASI 0.3 style) with Austral-style non-droppable linear resource tokens:
```jig
pub linear struct TcpStream {
    fd: i32,
}
```
Rules (`src/types.zig`, `src/sema.zig`, `src/tir.zig`):
- Add `is_linear: bool = false` to `TypeInfo.struct_type`. Transitivity: any non-linear `struct`/`enum`/`[N]T` containing a `linear` field is rejected (or must itself be declared `linear`).
- Extend `tir.checkSinkLinearity` (`src/tir.zig:365-482`) from "at most once" (affine) to **"exactly once" (linear)** for all locals and `.sink` parameters whose type has `isLinear(ty) == true`:
  - At every `Terminator.ret` (normal exit AND `try`/`err` early-return edge), loop overwrite, or block scope exit: if a linear value is still live (`consumed == false`), emit **`E_UNCONSUMED_LINEAR_VALUE`**.
  - Re-reading/re-consuming after move continues to emit **`E_USE_AFTER_SINK`**.
  - Copying a `linear` value into two variables is rejected (`E_USE_AFTER_SINK` / `E_LINEAR_COPY`).
  - Only a function accepting `sink s: LinearType` (e.g., `tcp_close(sink s: TcpStream)` or `arena.deinit()`) marks the value consumed.
  - Note: Existing `Arena(T)` remains affine by default for v2.0 backward compatibility; opt-in `linear` enforcement applies to all `linear struct` types (and `Arena(T)` when marked `--strict-linear`).

### 3.2 Lexical LIFO `defer` and Error-Path `errdefer`
```ebnf
DeferStmt ::= ("defer" | "errdefer") (Block | Stmt)
```
Lowering & Verification (`src/tir_lower.zig`, `src/smt/tir_bridge.zig`, `src/smt/vcgen.zig`):
- Execute registered `defer` blocks in strict **LIFO order** on **every** exit from the enclosing block: fallthrough, `break`, `continue`, `return`, and `try` early error return.
- Execute registered `errdefer` blocks in strict **LIFO order** ONLY on error-exit paths (`return error.Tag` or `try` unwinding an error).
- `tir.checkSinkLinearity` traces consumption through `defer`/`errdefer` blocks on each corresponding exit path, so `let stream = try tcp_accept(listener); defer tcp_close(stream);` satisfies `E_UNCONSUMED_LINEAR_VALUE` cleanly on **both** normal and `try`-error exits!
- In `vcgen.zig`, splice active `defer`/`errdefer` `VcStmt`s into each exit path before checking `ensures` and `struct invariant`s.

### 3.3 Package-Namespaced `module_id` & Transitive Workspaces (`src/pkg.zig`, `src/loader.zig`, `src/mono.zig`)
Close all workspace ceilings from `src/pkg.zig:111-134, 230-260` and `src/sema.zig:142`:
1. **Namespaced `module_id`**: replace `std.fs.path.stem(file)` with canonical `<pkg_name>::<normalized_rel_path_without_ext>` (e.g., `pkg_a::types`, `pkg_b::types`, `std::byte_cursor`) and length-prefixed `_J` mangling in `src/mono.zig` — completely eliminating cross-package stem collisions!
2. **Transitive `jig.toml` DAGs**: allow relative dependency paths within the declared workspace root (lifting the single-`..` limit at `pkg.zig:127` while strictly blocking escapes outside the workspace root with `E_PKG_MANIFEST_INVALID`), recursively load dependency `jig.toml` files (detecting cyclic package dependencies via `E_CIRCULAR_IMPORT`), scan both `<dep>/*.jig` and `<dep>/src/**/*.jig`, and read actual dependency `version` from each dependency's `jig.toml`.
3. **Policy Enforcement & Zero-Arg Workspace CLI**:
   - Propagate `[policy] forbid_unsafe = true` and `require_spec_lock = true` from `jig.toml` directly into `Sema.Options` and CLI verification checks.
   - Allow `jig check`, `jig verify`, `jig build`, `jig run`, `jig test`, and `jig pkg verify` with **no `<file.jig>` argument** to auto-discover `./jig.toml` and execute against `manifest.entry` (or all package modules for `check`/`verify`/`test`).
