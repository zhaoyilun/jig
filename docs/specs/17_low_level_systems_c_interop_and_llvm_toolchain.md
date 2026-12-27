# Spec 17 — Low-Level Systems Primitives, C Interop, Production `LLVM-18+` Backend, Incremental `.o` Cache & Cross-Compilation (M41–M44)

This specification extends [01_language_and_grammar_v1.md](01_language_and_grammar_v1.md), [02_type_system_and_capabilities.md](02_type_system_and_capabilities.md), [07_monomorphization_and_native_backends.md](07_monomorphization_and_native_backends.md), and [15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md) to deliver Zig-parity low-level hardware/C control, automatic C header translation, real optimizing LLVM codegen, incremental per-module object compilation, and verified multi-architecture / WASI cross-compilation.

---

## 1. `unsafe`-Fenced Raw Pointers, Exact Hardware Layouts & Inline Assembly (M41)

### 1.1 Dual-Track Safety Boundary
Safe Jig code remains 100% free of raw pointers, unchecked casts, unaligned union reads, `volatile` MMIO, and inline assembly. Any use outside an explicit `unsafe { ... }` block emits **`E_UNSAFE_REQUIRED`** (`S57`). Compiling with `--forbid-unsafe` (or `[policy] forbid_unsafe = true`) rejects all `unsafe` blocks and raw-pointer operations statically with **`E_FORBIDDEN_UNSAFE`** (`S58`).

### 1.2 Raw Pointer Types (`src/types.zig`, `src/parser.zig`, `src/ast.zig`)
```ebnf
RawPtrType ::= "*" ["const"] TypeExpr              (* single-item pointer *)
             | "[*]" ["const"] TypeExpr            (* many-item pointer *)
             | "[*:0]" ["const"] TypeExpr          (* sentinel-terminated C pointer *)
             | "*" ["const"] "anyopaque"           (* type-erased C void* *)
```
Operations (permitted only inside `unsafe { ... }`):
- Address-of: `&place` (yields `*T` or `*const T`; taking the address of a temporary or non-pinned stack local returned across scope triggers warnings/errors in borrow analysis where detectable).
- Dereference: `p.*` (reads or writes the pointed-to object).
- Pointer arithmetic (on `[*]T` / `[*:0]const u8` only): `p + offset`, `p - offset`, `p[i]`.
- Casting builtins: `@ptrCast(TargetPtr, p)`, `@intFromPtr(p) -> usize`, `@ptrFromInt(TargetPtr, addr)`.
- Non-escaping safe contract: raw pointers **cannot** implicitly coerce to `[]T` or `Handle(T)` without an explicit `unsafe` slice-construction call (`@sliceFromRawParts(ptr, len)`).

### 1.3 Exact Memory Layouts: `extern struct`, `packed struct`, `extern union`, `align(N)`
```ebnf
StructDecl ::= ["pub"] ["linear" | "extern" | "packed" "(" IntType ")"] "struct" IDENT ...
UnionDecl  ::= ["pub"] "extern" "union" IDENT "{" FieldList "}"
AlignAttr  ::= "align" "(" ConstIntExpr ")"   (* power of two: 1, 2, 4, 8, 16, 32, 64, ... *)
```
1. **`extern struct`** (`S60`):
   - Fields are laid out strictly in declaration order following the target platform's C ABI (System V AMD64, AAPCS64, RISC-V LP64, Win64, Wasm32). No field reordering is allowed.
   - Exposes `@offsetOf(T, "field") -> usize`, `@sizeOf(T) -> usize`, and `@alignOf(T) -> usize`.
   - Must match `cc`'s `sizeof`, `_Alignof`, and `offsetof` byte-for-byte for every field.
2. **`packed struct(BackingUInt)`** (`S59`):
   - Example:
     ```jig
     pub packed struct(u8) Flags {
         read: u1,    // bit 0
         write: u1,   // bit 1
         mode: u3,    // bits 2..4
         reserved: u3 // bits 5..7
     }
     ```
   - Supports arbitrary sub-byte integer field widths (`u1`..`u127`) exclusively inside `packed struct` definitions (sum of field widths must equal backing `u8`/`u16`/`u32`/`u64`/`u128` width).
   - **Deterministic lowering (`src/tir_lower.zig`)**: field reads lower to `(raw >> shift) & mask`; field writes assert `val <= mask` (trapping in safe arithmetic or checking overflow in Z3 `QF_BV`!) and update `(raw & ~(mask << shift)) | ((val & mask) << shift)`.
   - Verifies natively in `QF_BV` without needing new SMT sorts.
3. **`extern union`**:
   - All fields share offset `0`, total size rounded up to max field alignment. Reading a field requires `unsafe { ... }` (`E_UNSAFE_REQUIRED`).
4. **`align(N)`**:
   - Permitted on `var`, `let`, `struct` declarations, and individual `extern struct` fields. `N` must be a compile-time power of two.

### 1.4 `volatile`, `@bitCast` & Inline Assembly (`asm volatile`)
- `@volatileLoad(p: *const T) -> T` and `@volatileStore(p: *T, val: T) -> void` (lowered to C `volatile` pointers, LLVM `load volatile`/`store volatile`, and unoptimized QBE loads/stores).
- `@bitCast(TargetType, expr)`: requires identical `@sizeOf` checked statically in `Sema` (`E_TYPE_MISMATCH` otherwise).
- Inline assembly (requires `unsafe { ... }` and emits `E_UNSUPPORTED_TARGET` if emitted via pure portable C11 on incompatible compilers):
  ```ebnf
  AsmStmt ::= "asm" ["volatile"] "(" STRING_LIT [":" AsmOperands] [":" AsmOperands] [":" AsmClobbers] ")" ";"
  ```
  Lowers to GCC/Clang extended inline asm in `c11.zig`, LLVM `LLVMGetInlineAsm` in `llvm.zig` (M43), and rejects cleanly on QBE backend (which does not support inline asm) unless gated by `@cfg(backend != "qbe")`.

---

## 2. `jig translate-c`, C Mixed Compilation & Library/Header Emission (M42)

### 2.1 `jig translate-c` (`src/c_translate.zig`)
CLI command:
```bash
jig translate-c <header.h> [-I <dir> ...] [-D <KEY=VAL> ...] [-o <out.jig>]
```
Implementation method (zero mocked bindings):
- Drives `clang -E` / `-Xclang -ast-dump=json` (when `clang` is available) or `gcc`/builtin C declaration parser fallback to parse the preprocessed translation unit deterministically.
- Translates:
  - Integer/float/string `#define` object macros → `pub const NAME: T = ...;`
  - C `enum` → `pub enum Name: i32 { ... }` (or `pub const` constants for anonymous enums)
  - C `typedef` → resolved type aliases
  - C `struct` / `union` → `pub extern struct` / `pub extern union` preserving exact field order and opaque forward declarations (`*anyopaque`)
  - C function prototypes → `pub extern "c" fn name(...) -> Ret caps(unsafe_ffi);`, mapping `const char*` → `[*:0]const u8`, `void*` → `*anyopaque`, `int8_t..uint64_t` → `i8..u64`, `size_t` → `usize`, `float`/`double` → `f32`/`f64`.
- C varargs (`...`) declarations are represented explicitly with `is_varargs: bool` on `extern_fn` and lowered using target-exact ABI promotion rules in `c11.zig` and `llvm.zig`.
- Every generated file carries a header comment recording the source header path and SHA-256 so builds detect stale translations.

### 2.2 Mixed C Source Builds in `jig.toml` (`src/pkg.zig`)
Extend `jig.toml` with an optional `[build]` table:
```toml
[build]
artifact = "exe"              # "exe" | "static-lib" | "shared-lib"
c_sources = ["c/helper.c"]
include_dirs = ["c/include"]
link_libs = ["m", "sqlite3"]
c_flags = ["-O2"]
```
- Path traversal checks prohibit `c_sources` or `include_dirs` escaping the workspace root (`E_PKG_MANIFEST_INVALID`).
- Compiled C object files are cached under `.jig-cache/obj/<target>/` alongside Jig module `.o` files (M44).

### 2.3 Binary Artifact Modes & Exported C Headers
Add `--emit=<mode>` to `jig build`:
- `exe` (default): executable binary
- `static-lib`: archives all `.o` units with `ar rcs lib<name>.a ...`
- `shared-lib`: links position-independent `-fPIC -shared` into `lib<name>.so` / `.dylib` / `.dll`
- `obj`: emits relocatable `.o`
- `c-header`: emits `<name>.h` containing `#include "jig_ffi.h"`, all exported `extern struct` definitions, and C prototypes for all `pub` non-generic functions (zero manual header writing!).

---

## 3. Production `LLVM-18+` Backend, Borrow-Driven `noalias` & 4-Backend Parity (M43)

### 3.1 Real LLVM-C Lowering (`src/backend/llvm.zig`)
Built under `-Denable-llvm=true` (`build.zig` links system `libLLVM-18` / `llvm-18-dev`; default `zig build` retains zero LLVM dependency). **Strictly forbidden**: generating C strings or shelling out to `clang` inside `llvm.zig`.

Full `MonoTirModule -> LLVMModuleRef` lowering requirements:
- **Types**: `i1`, `i8..i128`, `float`, `double`, `{ ptr, i64 }` (or `{ ptr, i32 }` on `wasm32`) slices, exact `extern struct` / `packed struct` / `extern union` layouts, tagged unions (`?T`, `Err!T`, `enum`), `[N]T`, `Arena(T)`, and `Vec(T)` runtime descriptors.
- **Exact Overflow & Trap Parity (`S62`)**:
  - Checked `+`, `-`, `*` emit `llvm.{s,u}{add,sub,mul}.with.overflow.i{8,16,32,64,128}` branching directly on the overflow bit to `jig_m_panic_at(msg, file, line)` (never relying on C signed overflow UB!).
  - Checked `/` and `%` branch explicitly on `rhs == 0` and signed `(lhs == INT_MIN && rhs == -1)` before executing `sdiv`/`srem`/`udiv`/`urem`.
  - Wrapping `+%`, `-%`, `*%` emit raw `add`/`sub`/`mul`.
  - Slice indexing & subslicing check `idx < len` and `start <= end && end <= len` unconditionally.
- **Jig Advantage — Borrow-Driven `noalias` Metadata**:
  - Because `src/borrow_check.zig` statically guarantees exclusive non-aliasing access for every `inout` parameter and every mutable `[]T` parameter (unless explicitly aliased inside `unsafe`), attach `noalias` and `nonnull` LLVM parameter attributes on all non-null exclusive pointer arguments. This unlocks vectorization and LICM optimizations that C compilers cannot prove safely.
- **Optimization Profiles & Debug Info**:
  - `--opt=debug` (`default<O0>`), `--opt=safe` (`default<O2>` + all traps), `--opt=fast` (`default<O3>` + `noalias` + vectorization), `--opt=small` (`default<Oz>`).
  - `--debug`: emits full `LLVMDIBuilder` DWARF compile unit, subprograms, local variable locations, and line/column scopes so `gdb`/`lldb` step through `.jig` source directly.
  - `--fuzz-coverage`: inserts `sanitizer-coverage-trace-pc-guard` pass hooks for coverage-guided hybrid fuzzing.
- **Mandatory Verification & Direct Object Emission**:
  - Call `LLVMVerifyModule(mod, LLVMAbortProcessAction/LLVMReturnStatusAction, &err)` on every emitted module.
  - Emit native machine code directly via `LLVMTargetMachineEmitToFile(..., LLVMObjectFile, ...)` and link objects cleanly.

### 3.2 Performance Parity Benchmark (`tools/bench_vs_zig.py`)
Benchmarks three representative compute kernels (10M FNV-1a lookups, 256×256 matrix multiply, 64 MB SHA-256 hashing) compiled with `jig build --backend=llvm --opt=fast` vs identical Zig `0.13.0` code compiled with `zig build-exe -OReleaseFast`. Acceptance bar: Jig LLVM runtime within **±5%** of Zig `-OReleaseFast` (and no regressions in `tools/diff_backends.py --backends=zig,c11,qbe,llvm`).

---

## 4. Per-Module `.o` Incremental Cache & True Multi-Arch / WASI Cross-Compilation (M44)

### 4.1 Per-Module Object Compilation Cache (`src/driver/obj_cache.zig`)
Replace the monolithic single-file emission in `buildMonoFromGraph` (`src/main.zig:490-550`):
1. Partition `MonoTirModule` by owning `module_id` (plus one shared runtime object `jig_rt_<target>.o` and one generic-instantiation shard per monomorphized specialization owner).
2. Emit external declarations with deterministic mangled symbols for cross-module calls (`interface_summary` ABI).
3. Compute each unit's cache key:
   ```text
   key = sha256(canonical_mono_unit_ir || target_triple || opt_level || backend || debug_flag || embedded_file_hashes || compiler_version)
   ```
4. Cache hit path: `.jig-cache/obj/<target_triple>/<key[0..2]>/<key>.o` is passed directly to the linker without re-invoking `cc`/`qbe`/`LLVM`.
5. Editing an `impl fn` inside `mod_leaf.jig` (`S61`) leaves all callers' `interface_hash` and `key` values unchanged, so `recompiled_units == 1` in a 10-module build.
6. Emit structured build telemetry (`--format=json`): `total_units`, `recompiled_units`, `cache_hits`, `link_ms`.

### 4.2 Target-Aware Layouts & Cross-Linker Matrix
Parameterize `IntMeta.effectiveBits()`, `TypePool` pointer width, and `mono.zig` `TypeLayout` on `TargetSpec`:

| `--target` Triple | Ptr / `usize` Bits | Backends | Linker Strategy | Verification Tool |
| :--- | :--- | :--- | :--- | :--- |
| `x86_64-linux-gnu` / `musl` | `64` | `qbe`, `c11`, `llvm` | `zig cc -target` / `cc` | native / `readelf -h` |
| `aarch64-linux-gnu` / `musl` | `64` | `qbe -t arm64`, `c11`, `llvm` | `zig cc -target` / cross-gcc | `readelf -h` (`AArch64`) + `qemu-aarch64` |
| `riscv64-linux-gnu` / `musl` | `64` | `qbe -t rv64`, `c11`, `llvm` | `zig cc -target` / cross-gcc | `readelf -h` (`RISC-V`) + `qemu-riscv64` |
| `x86_64-macos` / `aarch64-macos` | `64` | `c11`, `llvm` | `zig cc -target` | `file` (`Mach-O 64-bit`) |
| `x86_64-windows-gnu` | `64` | `c11`, `llvm` | `zig cc -target` | `file` (`PE32+ executable`) |
| `wasm32-wasi` | `32` | `c11`, `llvm` | `zig cc -target wasm32-wasi` / `wasi-sdk` | `file` (`WebAssembly`) + `wasmtime` |
| `freestanding` (`freestanding-c11`) | `32` or `64` | `c11`, `llvm` | `-ffreestanding -nostdlib -c` | `cc -c` + `nm` (0 libc symbols) |

**Anti-Fake Guarantee**: Passing `--target=<triple>` must emit real target machine code verified by header inspection (`readelf -h` / `file`). Silently invoking host `cc` with only a `-DJIG_WASM32` preprocessor define is strictly prohibited.
