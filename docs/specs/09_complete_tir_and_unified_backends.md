# Spec 09 — Complete `tir.Rvalue`, `tir_lower.zig` Fixes, Unified `MonoTir` Pipeline & Native Backends (M23–M24)

This specification extends [03_tir_and_borrow_escape.md](03_tir_and_borrow_escape.md) and [07_monomorphization_and_native_backends.md](07_monomorphization_and_native_backends.md) to unify all backends onto `MonoTirModule`, eliminate the 5 masked `tir_lower.zig` bugs found at `b2bd90c`, fix QBE's ABI mismatch, and implement real `LLVM-18` code generation.

---

## 1. `tir.Rvalue` Extensions & `borrow_check.zig` Rules (`src/tir.zig`, `src/borrow_check.zig`)

### 1.1 Twelve New `Rvalue` Variants in `src/tir.zig`
Add the following variants to `pub const Rvalue = union(enum)`:
```zig
subslice: struct { base: Operand, start: Operand, end: Operand, ty: types.TypeId },
aggregate_array: struct { ty: types.TypeId, elem_ty: types.TypeId, elems: []const Operand },
opt_some: struct { val: Operand, opt_ty: types.TypeId },
opt_is_some: Operand,
opt_unwrap: struct { opt: Operand, inner_ty: types.TypeId },
err_ok: struct { val: Operand, err_union_ty: types.TypeId },
err_is_ok: Operand,
err_unwrap_val: struct { union_val: Operand, ok_ty: types.TypeId },
err_unwrap_tag: Operand,
err_wrap_tag: struct { tag_op: Operand, err_union_ty: types.TypeId },
enum_tag: Operand,
enum_payload: struct { val: Operand, variant_idx: u32, payload_ty: types.TypeId },
```
Update `tir.Rvalue` operand traversal helpers (`validateCfg`, `computeLoopModifies`, `checkSinkLinearity`) exhaustively so zero fallback branches hide moved locals.

### 1.2 Mandatory `borrow_check.zig` Rules
1. **Reference escape propagation**:
   - `subslice` preserves the origin/second-class taint of `base`.
   - `aggregate_array`, `opt_some`, `err_ok`, and `aggregate_enum` propagate second-class taint from any element/payload to `dst` — returning them or assigning them into an `inout` struct field or `Arena(T)` MUST emit `E_REF_ESCAPE_RETURN` / `E_REF_ESCAPE_FIELD`.
2. **Projection / unwrap taint**:
   - `opt_unwrap`, `err_unwrap_val`, and `enum_payload` inherit the origin taint of their container operand.
3. **Move / sink linearity**:
   - Every operand consumed inside the 12 new `Rvalue` variants must register reads in `checkSinkLinearity` so reading a moved `Arena` or `sink` value inside `opt_some(a)` / `subslice` / `aggregate_array` emits `E_USE_AFTER_SINK`.

---

## 2. Line-by-Line Closure of the 5 `src/tir_lower.zig` Placeholder Bugs

| Location in `b2bd90c` | Existing Defect | Required Lowering |
| :--- | :--- | :--- |
| `catch_expr` (`lines 464-499`) | Emits `.cond = .{ .const_bool = true }`, making `err_bb` dead | Emit `is_ok = err_is_ok(v)`. Branch on `is_ok`: in `ok_bb`, assign `tmp = err_unwrap_val(v)`; in `err_bb`, bind `err_binding` (if any) to `err_unwrap_tag(v)` with error-tag `TypeId`, lower fallback expr/stmts into `tmp`; join at `join_bb`. |
| `try_expr` (`lines 510-522`) | Only handles `.call`, emits `.ret = .{ .value = null }`, drops non-call `Err!T` | Handle **any** `Err!T` operand `v`. Emit `is_ok = err_is_ok(v)`. Branch on `is_ok`: `ok_bb` extracts `err_unwrap_val(v)` as result; `err_bb` extracts `tag = err_unwrap_tag(v)` and returns `err_wrap_tag(tag, enclosing_ret_ty)`. Keep `unwind_err_bb` wired if the call terminator needs it, or unify on the explicit branch pattern. |
| `slice_expr` (`lines 405-417`) | Discards `start` and `end`, returning `base` unchanged | Lower `base`, `start`, `end` operands and emit `Rvalue.subslice { .base = base, .start = start, .end = end, .ty = ty }`. |
| `array_lit` (`lines 500-504`) | Discards elements, returning uninitialized `tmp` | Allocate `[]Operand` for every element in order and emit `Rvalue.aggregate_array { .ty = ty, .elem_ty = elem_ty, .elems = elem_ops }`. |
| `variant_lit` (`lines 505-509`) & `match_expr` (`line 431`) | Drops `payload`, omits `aggregate_enum`; `match` binds `types.i64_ty` with no load | `variant_lit` resolves `variant_idx` from the enum definition and emits `Rvalue.aggregate_enum`. `match_expr`/`match_stmt` compute `discr = Rvalue.enum_tag(subj)` for enum subjects and bind arm payloads via `Rvalue.enum_payload { .val = subj, .variant_idx = v_idx, .payload_ty = real_payload_ty }` using the true variant payload `TypeId`. |

In addition, when lowering `opt_some` (implicit `T -> ?T` wrapping at `let`, `assign`, `return`, or call-arg sites where expected type is `?T` and operand is `T`), emit `Rvalue.opt_some`; when wrapping `T -> Err!T` on `return`, emit `Rvalue.err_ok`.

---

## 3. Multi-Module `MonoTirModule` Linker & `c11.zig` Unification

### 3.1 Multi-Module Monomorphization (`src/mono.zig`)
- Replace single-module lowering assumptions with `monomorphizeSession(allocator, root_mod, session, pool, opts) !MonoTirModule`.
- Traverse the transitive import DAG from `Session` cache:
  - Mangle every non-`main`, non-`extern` function deterministically as `_J<mod_id>_<fn_name>[__<type_args>]`.
  - Preserve `extern fn` bare C symbol names unmangled (`is_extern: bool` flag on `MonoFn`).
  - Collect all referenced `ErrorSet` tags into one deterministic sorted global `error_tags: []const []const u8` table (`u16` tag IDs starting at `1`; `0` = ok).
  - Compute exact struct, tagged-enum, optional, error-union, array, slice `{ ptr, len }`, and `Arena(T)` slot ABI layouts (`size`, `align`, field `offset`).
  - Guarantee zero `type_param` or `interface_type` nodes remain in the output `MonoTirModule`.

### 3.2 Migrating `src/backend/c11.zig` & Retiring Dead Legacy Code
- Replace `src/backend/c11.zig`'s input from `*const jir.JirModule` to `*const mono.MonoTirModule` + `*const types.TypePool`.
- Emit clean C11 (`-std=c11 -Wall -Wextra -Werror -fwrapv -fno-strict-aliasing`) for every `TirStmt`, all 12 new `Rvalue` variants, and every `Terminator`:
  - Checked signed/unsigned `+`, `-`, `*` via `__builtin_{add,sub,mul}_overflow` -> `jig_panic()`.
  - Wrapping `+%`, `-%`, `*%` via unsigned casts.
  - Checked division/mod (`b == 0` and signed `INT_MIN / -1` -> `jig_panic()`), truncating toward zero matching Zig.
  - Checked shifts (`shift >= bit_width` -> `jig_panic()`), arithmetic right shift for signed types via explicit sign-preserving helper or guaranteed implementation check, logical right shift for unsigned types.
  - Checked slice indexing (`idx >= len` -> `jig_panic()`) and subslice (`start > end || end > len` -> `jig_panic()`).
  - Runtime `JIG_DEFINE_ARENA(T)` matching `stdlib/arena.zig` (`slots`, `gens`, `alive`, `free_list`, `len`).
- Delete dead legacy files once `c11.zig` and `tir_bridge.zig` are migrated:
  - Delete `src/jir.zig`
  - Delete `src/smt/verifier.zig`
- Keep `src/codegen.zig` on `ast.Module` strictly as the `--backend=zig` differential oracle.

---

## 4. Live QBE 100% Parity & Real `LLVM-18` Backend (M24)

### 4.1 Standalone QBE Installer (`tools/install_qbe.sh`)
Provide a reproducible shell script installing standalone C99 QBE (`git://c9x.me/qbe.git` pinned tag/commit or source tarball) built with `make` into `~/.local/bin/qbe`.

### 4.2 Fixing `src/backend/qbe.zig`
1. **Call-argument ABI classes (`lines 238-250`)**:
   - Defect: `b2bd90c` emits `l {ar}` unconditionally for every call argument.
   - Fix: map each argument's `TypeId` via `qbeAbiClass(ty, pool)`:
     - `bool`, `i8`/`u8`/`i16`/`u16`/`i32`/`u32` -> `w` (with explicit `extsb`/`extub`/`extsh`/`extuh` when narrowing or promoting).
     - `i64`/`u64`/`isize`/`usize`/`Handle(T)` -> `l`.
     - `f32` -> `s`, `f64` -> `d`.
     - Slices (`[]T`), optionals (`?T`), error unions (`Err!T`), structs, enums, arrays, `Arena(T)` -> QBE aggregate type `:agg_<id>` or caller-stack pointer (`l`), matching the callee parameter signature exactly.
2. **Checked arithmetic & traps in `jig_qbe_rt_c`**:
   - Add width-specific helpers (`jig_add_i8..i64`, `jig_add_u8..u64`, `sub`, `mul`, `div`, `mod`, `shl`, `shr`, `jig_check_bounds`, `jig_check_subslice`).
   - Add real `Arena(T)` runtime shim helpers (`jig_arena_init`, `jig_arena_alloc`, `jig_arena_get`, `jig_arena_set`, `jig_arena_remove`, `jig_arena_is_alive`, `jig_arena_len`, `jig_arena_deinit`) with exact `usize`/`u32` generational slot parity against `stdlib/arena.zig`.
3. **Full `Rvalue` coverage**:
   - Emit all 12 new `Rvalue` variants (`subslice`, `aggregate_array`, `opt_*`, `err_*`, `enum_*`).
4. **Live parity gate**:
   - `python3 tools/diff_backends.py --backends=zig,c11,qbe` must exit `0` across every `pass/`, `verify-pass/`, `examples/`, and runtime trap fixture.

### 4.3 Real `LLVM-18` Backend (`src/backend/llvm.zig`)
Built only when `-Denable-llvm=true` (`build.zig` links `libLLVM` from `llvm-18-dev`; default `zig build` stays completely free of LLVM dependencies):
- Use `@cImport` for `<llvm-c/Core.h>`, `<llvm-c/Target.h>`, `<llvm-c/TargetMachine.h>`, `<llvm-c/Analysis.h>`, and `<llvm-c/Transforms/PassBuilder.h>`.
- Emit `LLVMModuleRef` directly from `MonoTirModule`:
  - Map `TypeId` -> `LLVMTypeRef` (`i1`, `i8..i64`, `float`, `double`, `{ ptr, i64 }` slices, structs, tagged unions, arrays).
  - Map each `BasicBlock` -> `LLVMBasicBlockRef`, each `LocalDecl` -> entry-block `LLVMBuildAlloca`.
  - Emit checked arithmetic via `llvm.{s,u}{add,sub,mul}.with.overflow.i{8,16,32,64}` branching to `jig_panic()` on overflow bit `1`.
  - Emit `switch_int` via `LLVMBuildSwitch`, `div`/`mod` with explicit `b == 0` / `INT_MIN / -1` trap branches, and `extern fn` declarations with C calling convention.
  - Run `LLVMVerifyModule(mod, LLVMReturnStatusAction, &err)` before optimization (abort with error if malformed IR!).
  - Run `LLVMRunPasses(mod, "default<O2>", target_machine, pass_opts)` and emit object file via `LLVMTargetMachineEmitToFile`, then link runtime shim with `cc`.
- Verify: `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` exits `0`.

### 4.4 Default Backend Cutover
In `src/main.zig`, `--backend=auto` checks whether `qbe` is discoverable on `PATH` (or `~/.local/bin/qbe`): if present, selects `qbe`; otherwise falls back to `c11`. Explicit `--backend=zig|c11|qbe|llvm` remains selectable.
