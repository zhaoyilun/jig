# Spec 07 — TIR Monomorphization & Independent Native Backends

This specification defines Jig's phased exit from the `zig build-exe` backend dependency by introducing reachability-based TIR monomorphization (**`src/mono.zig`**), a portable freestanding C11 backend (**`src/backend/c11.zig`**), a fast direct native SSA backend via QBE IL (**`src/backend/qbe.zig`**), and an optional optimizing LLVM-C backend (**`src/backend/llvm.zig`**).

**Target Milestones**: M18 (`MonoTir`), M19 (C11 backend + diff harness), M20 (QBE IL & LLVM-C backends).

---

## 1. Strategic Migration Path

Rather than rewriting codegen in one risky leap, Jig supports a `--backend` selector with continuous differential verification:

| Phase | Milestone | `--backend` Flag | Default? | Primary Role |
| :--- | :--- | :--- | :---: | :--- |
| Oracle | M0–M20 | `--backend=zig` | M0–M19 | Reference backend & differential test oracle |
| Portable | M19 | `--backend=c11` | No | Zero-Zig freestanding C11 output, GCC/Clang cross-targets, `#line` GDB debugging |
| Fast Native | M20 | `--backend=qbe` | **Yes (v1.0)** | Minimal (~1k LOC) direct SSA IL -> `qbe` + `as`/`ld` (`< 15 ms` native builds!) |
| Optimizing | M20 | `--backend=llvm` | Optional | `-O3`, SIMD vectorization, LTO, full DWARF debug info (`-Denable-llvm`) |

---

## 2. Phase 1: Reachability-Based TIR Monomorphizer (`src/mono.zig` — M18)

### 2.1 `MonoTirModule` Data Structures
```zig
pub const MonoKey = struct {
    module_id: []const u8,
    decl_name: []const u8,
    type_args: []const types.TypeId, // concrete only (zero type_param IDs!)
};

pub const FieldLayout = struct {
    name: []const u8,
    ty: types.TypeId,
    offset: u64,
    size: u64,
    alignment: u64,
};

pub const TypeLayout = struct {
    ty: types.TypeId,
    size: u64,
    alignment: u64,
    fields: []const FieldLayout = &.{}, // structs
    tag_offset: u64 = 0, // tagged enums / optionals / error unions
    payload_offset: u64 = 0,
};

pub const MonoTirModule = struct {
    entry_fn: []const u8, // mangled symbol for `main`
    functions: []const tir.TirFn, // all generic params eliminated
    layouts: []const TypeLayout,
    error_tags: []const []const u8, // index 1..N (0 = Ok!)
    string_literals: []const []const u8,
};
```

### 2.2 Worklist Specialization Algorithm
1. Seed worklist with `main` (plus any `pub export` C-ABI roots when supported).
2. Pop `key = (mod_id, decl_name, concrete_type_args)`:
   - Check `visited` map (deduplicates diamond instantiations `A -> {B, C} -> D(i64)`).
   - Enforce recursion depth guard: if instantiation chain depth `> 64`, emit `E_MONO_DEPTH_EXCEEDED` (prevents infinite polymorphic recursion like `fn f(T)(x: T) { f(Box(T))(b); }`).
   - Clone target `tir.TirFn` and substitute every `TypeInfo.type_param` using the map `{ param_i -> concrete_type_args[i] }`.
   - Rewrite every `Terminator.call` target name to its deterministic mangled name `_J...` and enqueue newly discovered concrete `(mod, callee, sub_type_args)`.
   - Replace every `Arena(T)` and `Handle(T)` type reference with concrete specialized layout entries.
3. Compute `TypeLayout` for every referenced concrete type:
   - Primitives: natural alignment (`i8`/`u8`/`bool` = 1, `i16`/`u16` = 2, `i32`/`u32`/`f32` = 4, `i64`/`u64`/`f64`/`usize`/`isize` = 8, `i128`/`u128` = 16).
   - Structs: C-compatible natural padding, rounded up to struct max alignment.
   - `Slice(T)`: `{ ptr: *T, len: usize }` -> size `16`, align `8` (64-bit).
   - `Handle(T)`: `{ index: u32, generation: u32 }` -> size `8`, align `4`.
   - `Optional(?T)`: `{ is_some: u8, pad..., value: T }` (tag offset `0`, payload aligned to `T.alignment`).
   - `ErrorUnion(Err!T)`: `{ err_tag: u16, pad..., value: T }` (`err_tag == 0` is `Ok`; `1..N` index `error_tags`).
   - `TaggedEnum`: `{ tag: u32, pad..., payload_union[max_size] }`.
4. Intern all `error.Tag` names into `error_tags` starting at index `1` (`0` strictly reserved for `Ok`), matching Spec 04 Section 4.4's SMT encoding!

### 2.3 Deterministic Symbol Mangling
Format: `_J<len><mod_id><len><decl_name>[I<type_arg_1>...E]`:
- `i64` -> `x`, `u64` -> `y`, `i32` -> `i`, `u32` -> `j`, `bool` -> `b`, `void` -> `v`, `slice(T)` -> `S<T>`, `arena(T)` -> `A<T>`, `handle(T)` -> `H<T>`, struct `Foo` -> `N<len>Foo`.
- Example: `math.id(GoodVal)` -> `_J4math2idIN7GoodValE`.
- Zero dots or special characters — valid across C11, QBE, LLVM, ELF, Mach-O, and COFF linkers.

### 2.4 Post-Condition Invariant
After `mono.monomorphize(...)`, assert across every `TirFn` in `MonoTirModule` that zero `TypeInfo.type_param` or `TypeInfo.interface_type` remain in any local, parameter, return type, or call node.

---

## 3. Phase 2: Portable Freestanding C11 Backend (`src/backend/c11.zig` — M19)

### 3.1 Type Lowering Table

| Jig Concrete Type | Emitted C11 Representation |
| :--- | :--- |
| `void` | `void` |
| `bool` | `bool` (`<stdbool.h>`) |
| `i8..i64` / `u8..u64` | `int8_t..int64_t` / `uint8_t..uint64_t` |
| `i128` / `u128` | `__int128` / `unsigned __int128` |
| `usize` / `isize` | `size_t` / `ptrdiff_t` |
| `f32` / `f64` | `float` / `double` |
| `[]T` / `[]const T` | `typedef struct { T* ptr; size_t len; } jig_slice_T;` |
| `?T` | `typedef struct { bool is_some; T val; } jig_opt_T;` |
| `!T` / `Err!T` | `typedef struct { uint16_t err; T val; } jig_res_T;` |
| `Handle(T)` | `typedef struct { uint32_t index; uint32_t gen; } jig_handle_t;` |
| `Arena(T)` | `typedef struct { JigSlot_T* slots; uint32_t* free_list; size_t len, cap, free_len, free_cap; } jig_arena_T;` |
| `inout p: T` | `T* p` |

### 3.2 UB-Free Arithmetic & Runtime Trap Semantics
Never emit unchecked signed C `+`, `-`, `*`, or out-of-range shifts!
- **Checked `+`, `-`, `*` (`i64` example)**:
  ```c
  int64_t dst;
  if (__builtin_add_overflow(a, b, &dst)) {
      jig_panic("integer overflow", "file.jig", 42);
  }
  ```
- **Wrapping `+%`, `-%`, `*%` (signed or unsigned)**:
  Cast through unsigned of identical width:
  ```c
  dst = (int64_t)((uint64_t)a + (uint64_t)b);
  ```
- **Checked `/` and `%` (truncate-toward-zero matches C11 natively!)**:
  ```c
  if (b == 0) jig_panic("division by zero", "file.jig", 42);
  if (a == INT64_MIN && b == -1) jig_panic("signed division overflow", "file.jig", 42);
  dst = a / b; // or a % b
  ```
- **Checked Shifts `<<` / `>>`**:
  ```c
  if ((uint64_t)b >= 64u) jig_panic("shift out of bounds", "file.jig", 42);
  dst = a >> b; // unsigned cast for logical >> on unsigned types
  ```
- **Checked Slice Indexing**:
  ```c
  if ((size_t)idx >= s.len) jig_panic("slice index out of bounds", "file.jig", 42);
  dst = s.ptr[idx];
  ```
- **Source Debugging**: Emit `#line <start_line> "<file>"` before each `TirStmt` block so GDB/LLDB breakpoints step through `.jig` lines directly.
- **Compiler Invocation**: Run `cc -std=c11 -O2 -Wall -Wextra -Wno-unused-parameter -fwrapv -fno-strict-aliasing <out.c> -o <out_exe>` (zero Zig runtime needed!).

### 3.3 Minimal Embedded C Runtime Header (`jig_rt.h`)
Keep runtime `< 120` lines of freestanding C11:
- `jig_panic(const char* msg, const char* file, uint32_t line)` -> prints to `stderr`, exits `134`.
- `jig_println_i64`, `jig_print_i64`, `jig_println_str`, `jig_print_str`.
- `jig_alloc_bytes`, `jig_free_bytes`.
- Generic arena macros (`JIG_DEFINE_ARENA(Name, T)`) mirroring `stdlib/arena.zig` slot/generation logic identically (skipping generation `0` on `uint32_t` wraparound!).

---

## 4. Phase 3: Direct Native SSA Backends — QBE IL & LLVM-C (M20)

### 4.1 Why QBE First (`src/backend/qbe.zig`)
- Emit plain-text QBE SSA IL (`.ssa`) -> pipe to `qbe` -> assemble/link with `cc`/`as`.
- Total backend size: `~900–1,200` lines of Zig.
- Native compile latency: **`< 15 ms`** (10–30x faster than invoking `zig build-exe` or LLVM `-O2`!).
- Supports `x86_64` and `arm64` System V ABIs cleanly.

### 4.2 1-to-1 `MonoTir` -> QBE IL & LLVM-C Mapping Table

| `MonoTir` Construct | QBE IL Instruction | LLVM-C Builder Call |
| :--- | :--- | :--- |
| `BasicBlock(id)` | `@bb<id>` | `LLVMAppendBasicBlock(fn, "bb<id>")` |
| `Terminator.goto(t)` | `jmp @bb<t>` | `LLVMBuildBr(b, bb[t])` |
| `Terminator.branch(c, t, e)` | `jnz %c, @bb<t>, @bb<e>` | `LLVMBuildCondBr(b, c, bb[t], bb[e])` |
| `Terminator.switch_int` | `switch` lowered to compare-branch chain (or jump table) | `LLVMBuildSwitch` + `LLVMAddCase` |
| `Terminator.ret(v)` | `ret %v` / `ret` | `LLVMBuildRet` / `LLVMBuildRetVoid` |
| `Terminator.call` | `%dst =<ty> call $sym(<args>)` | `LLVMBuildCall2(b, fn_ty, fn_val, args, n, "")` |
| `Terminator.unreachable_term` | `call $jig_panic(...)` + `hlt` | `LLVMBuildUnreachable(b)` |
| `Rvalue.binary(add_wrap)` | `%d =l add %l, %r` | `LLVMBuildAdd(b, l, r, "")` |
| `Rvalue.binary(div)` (signed) | `%d =l div %l, %r` | `LLVMBuildSDiv(b, l, r, "")` |
| `Rvalue.binary(div)` (unsigned) | `%d =l udiv %l, %r` | `LLVMBuildUDiv(b, l, r, "")` |
| `Rvalue.binary(shr)` (signed) | `%d =l sar %l, %r` | `LLVMBuildAShr(b, l, r, "")` |
| `Rvalue.binary(shr)` (unsigned) | `%d =l shr %l, %r` | `LLVMBuildLShr(b, l, r, "")` |
| `Rvalue.binary(add)` (checked) | Trap helper branch / `call $jig_add_ovf` | `llvm.sadd.with.overflow.i64` intrinsic + trap |
| `LocalDecl` (stack slot) | `%s =l alloc8 <size>` | `LLVMBuildAlloca(b, ty, name)` |

### 4.3 Aggregate Passing ABI
- **QBE**: Emit explicit `type :jig_struct_N = { <fields> }` definitions for structs, slices (`{ l, l }`), and error unions; QBE handles SysV register splitting (`%rdi`/`%rsi`) automatically!
- **LLVM-C**: Pass small aggregates (`<= 16` bytes) by value or via `sret` pointer matching Clang's target ABI (`TargetData` layout).
- **Zero-Cost Optimization**: Under LLVM-C (`-O3`), bounds checks already proved by Z3 in M12 can be tagged as safe (`unreachable` on trap branch) allowing LLVM to eliminate redundant runtime bounds branches — turning formal proofs directly into runtime speed!

### 4.4 C FFI Interop (`caps(unsafe_ffi)`)
Functions marked `extern fn` (planned syntax extension under M20) require `caps(unsafe_ffi)` and an `unsafe { ... }` call site (therefore rejected globally under `--forbid-unsafe`). Backends emit bare external C declarations matching the mangling-free C symbol name directly.

### 4.5 Build Feature Gating (`build.zig`)
- `qbe` backend emits text and invokes external `qbe` binary if on `PATH` (zero compile-time library dependency).
- `llvm` backend is gated behind `b.option(bool, "enable-llvm", "Link LLVM-C backend") orelse false` so standard `zig build` remains ultra-fast with zero heavy C++ dependencies.

---

## 5. Differential Backend Parity Gate (`M19–M20`)

Every backend (`zig`, `c11`, `qbe`, `llvm`) must pass `python3 tools/diff_backends.py` with **identical**:
1. Process exit code (including runtime trap exits on checked overflow / div-by-zero / slice bounds!).
2. Exact `stdout` byte stream.
3. Exact `stderr` trap category message (on negative runtime trap tests).
4. Identical behavior on `stdlib/` unit drivers and `examples/frame_decoder.jig`.
