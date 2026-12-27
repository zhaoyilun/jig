# Spec 16 — Pluggable Allocators, Linear Dynamic Containers, Bounded `comptime`, OS Stdlib & Verified Pure Libraries (M37–M40)

This specification extends [05_memory_arena_and_stdlib.md](05_memory_arena_and_stdlib.md), [12_sound_modular_vcgen_and_fast_smt.md](12_sound_modular_vcgen_and_fast_smt.md), and [14_generics_projections_and_linear_capabilities.md](14_generics_projections_and_linear_capabilities.md) to remove Jig's fixed-capacity memory ceiling, add deterministic fuel-bounded compile-time evaluation, complete linear OS/process wrappers, and deliver the Z3-verified algorithmic stdlib required by real CLI tools and the self-hosted compiler.

> **Status (`4c6d624`)**: **COMPLETED & VERIFIED** across Waves 13–14 (`cf28c3e`, `eda0f75`; `T37.1–T40.4`, traps `S51–S56`). Pure stdlib Z3 proofs under `--forbid-unsafe --lock-specs`: `fmt` (`107/107`), `str` (`64/64`), `sort` (`106/106`), `json` (`265/265`), and `sha256` (`183/183`).

---

## 1. Pluggable `Allocator`, Linear `Vec(T)` / `ByteBuf` & Resizing `DynMap(K, V)` (M37)

### 1.1 `pub interface Allocator` (`stdlib/alloc.jig`)
Remove hard coupling to libc `malloc`/`realloc`/`free` (`JIG_DEFINE_ARENA` in `src/backend/c11.zig:105-150`) by defining a minimal, explicit allocator contract compatible with both hosted and `freestanding` targets:

```jig
pub enum AllocErr {
    OutOfMemory,
    InvalidAlignment,
    Overflow,
}

pub interface Allocator {
    fn alloc_bytes(inout self: Self, in len: usize, in align_bytes: usize) -> AllocErr![]u8 @borrows(self)
        requires align_bytes >= 1;
        ensures result.len == len;;
    fn realloc_bytes(inout self: Self, sink old_len: usize, in new_len: usize, in align_bytes: usize) -> AllocErr![]u8 @borrows(self)
        requires align_bytes >= 1;;
    fn free_bytes(inout self: Self, in ptr_len: usize) -> void;
}
```

Standard implementations shipped in `stdlib/alloc.jig`:
1. **`SysAlloc`** (`caps(alloc)`): Wraps runtime `jig_alloc_bytes` / `jig_realloc_bytes` / `jig_free_bytes`. Available on hosted targets (`!@cfg(os == "freestanding")`).
2. **`FixedBufAlloc(const N: usize)`** (`caps(pure)`): Bump/free-block allocator operating entirely over an inline `[N]u8` backing array. Works in `freestanding-c11` with zero OS dependencies.
3. **`BumpAlloc`** (`caps(alloc)`): Monotonic arena allocator supporting O(1) bulk `reset` and single `deinit(sink self)` — used heavily by compiler AST/IR scratch phases.

### 1.2 Linear Growing Containers: `Vec(T)` and `ByteBuf` (`stdlib/vec.jig`)
```jig
pub linear struct Vec(T: AnyVal)
    invariant self.len <= self.cap;
{
    ptr_id: usize,   // opaque runtime buffer slot/handle (zero raw pointers in safe Jig)
    len: usize,
    cap: usize,
}

pub linear struct ByteBuf = Vec(u8); // or dedicated alias wrapper
```
Core API (each mutating operation maintains `0 <= len <= cap <= isize::MAX`):
- `pub spec fn vec_init() -> Vec(T) caps(pure) ensures result.len == 0 && result.cap == 0;;`
- `pub spec fn vec_with_capacity(in cap: usize) -> AllocErr!Vec(T) caps(alloc) ensures result.len == 0 && result.cap >= cap;;`
- `pub spec fn vec_deinit(sink v: Vec(T)) -> void caps(alloc);`
- `pub spec fn vec_len(in v: Vec(T)) -> usize caps(pure) ensures result == v.len;;`
- `pub spec fn vec_cap(in v: Vec(T)) -> usize caps(pure) ensures result == v.cap;;`
- `pub spec fn vec_push(inout v: Vec(T), in item: T) -> AllocErr!void caps(alloc) ensures v.len == old(v.len) + 1 && v.cap >= v.len;;`
- `pub spec fn vec_pop(inout v: Vec(T)) -> ?T caps(pure) ensures (old(v.len) == 0 && result == null && v.len == 0) || (old(v.len) > 0 && v.len == old(v.len) - 1);;`
- `pub spec fn vec_clear(inout v: Vec(T)) -> void caps(pure) ensures v.len == 0 && v.cap == old(v.cap);;`
- `pub spec fn vec_truncate(inout v: Vec(T), in new_len: usize) -> void caps(pure) requires new_len <= v.len; ensures v.len == new_len && v.cap == old(v.cap);;`
- `pub spec fn vec_append_slice(inout v: Vec(T), in src: []const T) -> AllocErr!void caps(alloc) ensures v.len == old(v.len) + src.len;;`
- `pub spec fn vec_as_slice(in v: Vec(T)) -> []const T @borrows(v) caps(pure) ensures result.len == v.len;;`
- `pub spec fn vec_as_mut_slice(inout v: Vec(T)) -> []T @borrows(v) caps(pure) ensures result.len == v.len;;`
- `pub project fn vec_at(inout v: Vec(T), in idx: usize) -> inout T caps(pure) requires idx < v.len;`

### 1.3 Borrow-Checker & Linearity Integration (`src/borrow_check.zig`, `src/tir.zig`)
1. **Leak prevention (`S51`)**: Because `Vec(T)` and `ByteBuf` are `linear struct` types (`isLinear(ty) == true`), exiting a block, returning normally, or propagating an error via `try` without consuming them via `vec_deinit(v)` (typically via `defer vec_deinit(v);`) emits `E_UNCONSUMED_LINEAR_VALUE`.
2. **Reallocation invalidation (`S52`)**: `vec_as_slice` / `vec_as_mut_slice` carry `@borrows(v)`. Any call taking `inout v` or `sink v` (`vec_push`, `vec_append_slice`, `vec_deinit`) while a slice or `with` projection derived from `v` remains live emits `E_MUT_ALIAS`.

### 1.4 Quantifier-Free Ghost-Capacity SMT Model (`src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`)
Zero `forall`/`exists` quantifiers are permitted:
- Add `SmtSort.vec_sort { elem_ty: *const VcType }` and `SymVal.vec { arr_smt, len_smt, cap_smt, col_vals: ?*SymArenaVals }`.
- Ground entry invariants asserted on every `Vec` symbol:
  - `(>= len 0)`, `(<= len cap)`, `(<= cap 9223372036854775807)` (`isize::MAX`).
- `vec_push(inout v, item)`: updates `arr' = (store arr len item)` (or columnar `store` for aggregate `T`), `len' = (+ len 1)`, and fresh `cap'` constrained with `(>= cap' len')` and `(<= cap' isize::MAX)`.
- `vec_pop(inout v)`: returns `ite(len == 0, null, some(select(arr, len - 1)))` and updates `len' = ite(len == 0, 0, len - 1)`.
- `vec_as_slice` / `vec_as_mut_slice`: emits a `SymVal.slice` sharing the exact `arr_smt`, `offset_smt = 0`, `len_smt = v.len_smt`, and `col_vals`.
- `mergeSymValIte` merges `arr_smt`, `len_smt`, `cap_smt`, and columnar fields pointwise.

### 1.5 Resizing Open-Addressed Hash Map (`stdlib/dyn_map.jig`)
- `pub linear struct DynMap(K, V)` backed by `Vec(MapSlot(K, V))` + `len` + `tombstones` + FNV-1a probing.
- Automatically grows `cap = cap * 2` when `(len + tombstones + 1) * 4 >= cap * 3` (75% load factor), rehashing live entries and reclaiming tombstones.
- Supports `dyn_map_init`, `dyn_map_deinit(sink m)`, `dyn_map_set`, `dyn_map_get`, `dyn_map_del`, `dyn_map_len`.
- Verified under `jig verify --forbid-unsafe --lock-specs` with zero `forall` quantifiers (capacity bounds, load-factor overflow safety, tombstone accounting).

---

## 2. Bounded `comptime` Evaluation, `@cfg` Conditionals & Bit/Embed Builtins (M38)

### 2.1 Fuel-Bounded Pure `comptime` Evaluator (`src/comptime_eval.zig`)
```ebnf
ComptimeExpr ::= "comptime" (Block | Expr)
```
Executed as a deterministic pass right after `Sema` type-checking and before `tir_lower.zig`:
- **Purity Rule**: Only `caps(pure)` functions (and pure literals/structs/arrays/enums/loops/branches) may execute inside `comptime { ... }` or `pub const` initializers. Calling any function with non-empty `CapSet` emits **`E_COMPTIME_IMPURE_CALL`**.
- **Termination Guarantee (`S53`)**: Every executed AST statement, loop back-edge, and recursive call consumes 1 step from a deterministic fuel counter (default `100_000`, CLI `--comptime-max-steps=<N>`). Exceeding fuel aborts evaluation cleanly and emits **`E_COMPTIME_STEP_LIMIT`** within `< 200 ms`.
- **Materialization**: Evaluated values fold directly into typed AST literal/array/struct constants (`const_int`, `const_float`, `const_bool`, `array_lit`, `struct_init`), so `tir_lower.zig`, `vcgen.zig`, and all backends see ordinary constant values with zero runtime cost.
- **No Turing-complete Type Reflection**: `comptime` computes *values* (e.g., CRC tables, lookup tables, constant buffer sizes), preserving Jig's strict decidability and `spec-lock` transparency.

### 2.2 Target Conditional Compilation (`@cfg`)
```ebnf
CfgExpr ::= "@cfg" "(" CfgPred ")"
CfgPred ::= ("os" | "arch" | "backend") "==" STRING_LIT
          | "freestanding"
          | "debug"
```
Supported predicates:
- `os`: `"linux"`, `"macos"`, `"windows"`, `"wasi"`, `"freestanding"`
- `arch`: `"x86_64"`, `"aarch64"`, `"riscv64"`, `"wasm32"`
- `backend`: `"qbe"`, `"c11"` (and `"zig"` while oracle exists prior to M50 retirement)
- Evaluation occurs before `tir_lower.zig` and `mono.zig`: untaken `if (@cfg(...)) { ... } else { ... }` branches are pruned completely so platform-specific `extern "c"` calls or `unsafe` shims do not break builds on other targets.

### 2.3 Bit-Manipulation Builtins
Add to `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/smt/vcgen.zig`, `src/backend/c11.zig`, and `src/backend/qbe.zig`:
- `@byteSwap(x: UInt) -> UInt` (supported for `u16`, `u32`, `u64`, `u128`)
- `@clz(x: UInt) -> usize` (count leading zeros; returns bit width when `x == 0`)
- `@ctz(x: UInt) -> usize` (count trailing zeros; returns bit width when `x == 0`)
- `@popCount(x: UInt) -> usize` (number of set bits)
Lowered to GCC/Clang `__builtin_*` in `c11.zig`, exact branchless/helper sequences in `qbe.zig`, and bit-exact `QF_BV` expressions in `vcgen.zig`.

### 2.4 Workspace-Jailed Language `@embedFile` (`S54`)
- Syntax: `@embedFile("rel/path/to/asset.bin") -> []const u8` (returns a static read-only byte slice embedded into `.rodata`).
- Path containment rule: resolves relative to the declaring `.jig` file's directory, normalizes canonical path, and **must remain strictly inside the declaring package/workspace root**. Absolute paths, symlink escapes, or `..` escaping the root emit **`E_EMBED_PATH_ESCAPE`**.
- Size cap: default 16 MiB per file (overrideable via `--max-embed-bytes`).
- Hash inclusion: embedded file SHA-256 contributes to module build cache key (M44) while keeping `spec fn` `interface_hash` unchanged unless exported in a `pub const`.

---

## 3. `CapBit.io_proc` & Linear Streaming OS Stdlib (M39)

### 3.1 Capability Extension (`src/types.zig`)
Add `io_proc = 9` (`"io.proc"`) to `CapBit`:
- Required by all `stdlib/process.jig` spawn/pipe/wait/kill operations.
- Propagated transitively by `Sema` (`E_CAP_MISSING`, `S56`).
- Rejected under `--forbid-unsafe` (`E_FORBIDDEN_UNSAFE`).

### 3.2 Streaming Filesystem (`stdlib/fs.jig`, `caps(io.fs)`)
Extend `runtime/jig_os.c` (guarded with `#ifdef __unix__`, returning clean error codes on unsupported platforms) and wrap with linear handles:
- `pub linear struct File { fd: i32 }`
- `pub linear struct DirIter { handle: u64 }`
- `pub enum FsErr { NotFound, PermissionDenied, AlreadyExists, IoError, Closed, InvalidPath }`
- Functions: `fs_open(in path, in mode) -> FsErr!File`, `fs_read(inout f, inout buf: []u8) -> FsErr!usize`, `fs_write_all(inout f, in data: []const u8) -> FsErr!void`, `fs_seek(inout f, in offset: i64, in whence: i32) -> FsErr!u64`, `fs_stat(in path) -> FsErr!FileStat`, `fs_mkdir(in path) -> FsErr!void`, `fs_unlink(in path) -> FsErr!void`, `fs_open_dir(in path) -> FsErr!DirIter`, `fs_next_dir(inout d, inout name_out: ByteBuf) -> FsErr!bool`, `fs_close(sink f) -> void`, `fs_dir_close(sink d) -> void`.
- Retain existing `fs_read_file_byte_count` and `fs_write_file_str` for v3.0 backward compatibility.

### 3.3 Subprocess & Pipes (`stdlib/process.jig`, `caps(io.proc)`)
- `pub linear struct ChildProcess { pid: i32, stdin_fd: i32, stdout_fd: i32, stderr_fd: i32 }`
- `pub enum ProcErr { SpawnFailed, PipeFailed, WriteFailed, ReadFailed, WaitFailed, NonZeroExit }`
- Functions:
  - `proc_spawn(in argv: []const []const u8) -> ProcErr!ChildProcess caps(io.proc)` (direct `posix_spawn` / `fork`+`execvp`, zero shell interpolation to prevent command injection)
  - `proc_write_stdin(inout p, in data: []const u8) -> ProcErr!usize`
  - `proc_close_stdin(inout p) -> void`
  - `proc_read_stdout(inout p, inout buf: []u8) -> ProcErr!usize`
  - `proc_read_stderr(inout p, inout buf: []u8) -> ProcErr!usize`
  - `proc_wait(sink p) -> ProcErr!i32` (closes remaining pipes, loops `waitpid` on `EINTR`, returns exit status)
  - `proc_kill_and_wait(sink p) -> void` (`SIGTERM`/`SIGKILL` + `waitpid`, zero zombies)
- Omitting `proc_wait`/`proc_kill_and_wait` on any normal or `try` exit emits **`E_UNCONSUMED_LINEAR_VALUE`** (`S55`).

### 3.4 Environment & Command-Line Arguments (`stdlib/env.jig`, `stdlib/args.jig`)
- `runtime/jig_os.c` stores `argc`/`argv` captured cleanly by generated C/QBE/LLVM `main(int argc, char** argv)`.
- `stdlib/env.jig` (`caps(env)`): `env_get(in key: []const u8, inout out: ByteBuf) -> bool` (plus legacy `env_has`).
- `stdlib/args.jig` (`caps(env)`): `args_count() -> usize`, `args_get(in idx: usize, inout out: ByteBuf) -> bool`.

---

## 4. Z3-Verified Pure Algorithmic & Protocol Stdlib (M40)

All five modules declare `caps(pure)` (or `caps(alloc)` where constructing `ByteBuf`/`Arena` outputs), contain zero `unsafe` blocks, and must pass `jig verify --forbid-unsafe --lock-specs`:

| Module | Core Symbols | Key Z3-Verified Properties |
| :--- | :--- | :--- |
| `stdlib/fmt.jig` | `fmt_i64`, `fmt_u64`, `fmt_hex_u64`, `fmt_f64`, `parse_i64`, `parse_u64`, `parse_f64` | Output bounds never exceed buffer capacity; integer overflow rejected explicitly on parse; `parse(fmt(x)) == x` round-trip tests |
| `stdlib/str.jig` | `str_eq`, `str_starts_with`, `str_ends_with`, `str_find_byte`, `str_find_subslice`, `str_trim_ascii`, `str_split_next` | All returned `SliceSpan` satisfy `start + len <= input.len`; zero OOB reads |
| `stdlib/sort.jig` | `insertion_sort_i64`, `merge_sort_i64`, `binary_search_i64` | Proved loop bounds, zero integer overflow on `(lo + hi)` midpoint (`lo + (hi - lo) / 2`), returned index `< s.len` when found |
| `stdlib/json.jig` | `JsonToken`, `JsonTokKind`, `JsonState` (`traversal_budget`), `json_next_token`, `json_unescape`, `JsonValue`, `json_parse_dom` (`Arena(JsonValue)`) | Zero-copy `SliceSpan` tokens proved in bounds; amplification bounded by `traversal_budget`; strict RFC 8259 number/string/UTF-8 escape validation |
| `stdlib/sha256.jig` | `Sha256Ctx`, `sha256_init`, `sha256_update`, `sha256_final`, `sha256_oneshot` | FIPS 180-4 round functions verified with `assert(...) by(bv);` (wrapping `+%`, rotations, zero unchecked overflows); exact NIST vectors (`""`, `"abc"`, 1M `'a'`s) verified across `zig`, `c11`, `qbe` |
