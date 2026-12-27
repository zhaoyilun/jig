# Spec 17 — Low-Level Systems Primitives, C Interop & Proof-Directed Zero-LLVM Codegen (`C11` + `QBE`) (M41–M44)

This specification extends [01_language_and_grammar_v1.md](01_language_and_grammar_v1.md), [02_type_system_and_capabilities.md](02_type_system_and_capabilities.md), [07_monomorphization_and_native_backends.md](07_monomorphization_and_native_backends.md), and [15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md](15_exact_native_backends_net_stdlib_and_tcp_resp_kv.md).

> **Status (`4c6d624`)**:
> - **M41–M42 (§1–§2)**: **COMPLETED & VERIFIED** in Wave 15 (`4c6d624`; `T41.1–T42.4`, traps `S57–S60`, `tools/test_c_interop.py` verifying zero-hand-edit `/usr/include/zlib.h` + `libz` round-trip, mixed C build, and external C caller linking `.a`/`.so` via generated `.h`; plus `--link-zig` bridge proven in `examples/jig_pi/`).
> - **M43–M44 (§3–§4)**: **ACTIVE (Wave 16)** — realigned to **Zero-LLVM Minimal-TCB**: retires `src/backend/llvm.zig`, introduces **Borrow-Driven `restrict` Emission** + **Z3 Proof-Guided Check Elision** in `c11.zig` and `qbe.zig`, adds per-module `.o` incremental caching (`src/driver/obj_cache.zig`), and delivers lightweight zero-LLVM cross-compilation.

---

## 1. `unsafe`-Fenced Raw Pointers, Exact Hardware Layouts & Inline Assembly (M41 — Completed at `4c6d624`)

### 1.1 Dual-Track Safety Boundary
Safe Jig code remains 100% free of raw pointers, unchecked casts, unaligned union reads, `volatile` MMIO, and inline assembly. Any use outside an explicit `unsafe { ... }` block emits **`E_UNSAFE_REQUIRED`** (`S57`). Compiling with `--forbid-unsafe` (or `[policy] forbid_unsafe = true`) rejects all `unsafe` blocks and raw-pointer operations statically with **`E_FORBIDDEN_UNSAFE`** (`S58`).

### 1.2 Raw Pointer Types (`src/types.zig`, `src/parser.zig`, `src/ast.zig`)
```ebnf
RawPtrType ::= "*" ["const"] TypeExpr              (* single-item pointer *)
             | "[*]" ["const"] TypeExpr            (* many-item pointer *)
             | "[*:0]" ["const"] TypeExpr          (* sentinel-terminated C pointer *)
             | "*" ["const"] "anyopaque"           (* type-erased C void* *)
```
- `&place`, `p.*`, pointer arithmetic on `[*]T` / `[*:0]const u8`, `@ptrCast`, `@intFromPtr`, `@ptrFromInt`, and `@sliceFromRawParts(ptr, len)` are gated strictly by `unsafe { ... }`.
- Raw pointers cannot implicitly coerce to `[]T` or `Handle(T)`.

### 1.3 Exact Memory Layouts: `extern struct`, `packed struct`, `extern union`, `align(N)`
- **`extern struct`** (`S60`): Declaration-order C ABI layout matching GCC `sizeof`, `_Alignof`, and `offsetof` byte-for-byte; exposes `@offsetOf(T, "field")`.
- **`packed struct(BackingUInt)`** (`S59`): Sub-byte integer widths (`u1..u127`) summing to backing `u8..u128` width, lowered deterministically in `src/tir_lower.zig` to mask/shift operations verified in `QF_BV`.
- **`extern union`**: Overlapping offset-0 fields; field reads require `unsafe { ... }`.
- **`align(N)`**: Compile-time power-of-two alignment on `var`, `let`, `struct`, and `extern struct` fields.

### 1.4 `volatile`, `@bitCast` & Inline Assembly (`asm volatile`)
- `@volatileLoad`, `@volatileStore`, equal-size `@bitCast`, and `asm volatile` in `c11.zig` (emitting `E_UNSUPPORTED_TARGET` on QBE unless `@cfg`-gated).

### 1.5 `--forbid-unsafe` Safe-Core Firewall (Mandatory Architectural Invariant)
Wave 15 raw pointers, `unsafe` blocks, `volatile`/`asm`, and `translate-c` FFI exist **solely** as a thin quarantine boundary for OS/C interop:
1. All pure `stdlib/` modules (`byte_cursor`, `fixed_vec`, `ring_buf`, `arena_list`, `wire`, `utf8`, `hash_map`, `alloc`, `vec`, `dyn_map`, `fmt`, `str`, `sort`, `json`, `sha256`) must pass `jig verify --forbid-unsafe --lock-specs`.
2. Flagship functional cores (`examples/resp_kv/{protocol,store,router}.jig`, `examples/jig_pi/core/*.jig`) must pass `jig verify --forbid-unsafe --lock-specs` with zero `unsafe`.
3. **100% of the `selfhost/` compiler analysis, verification, IR lowering, and C11/QBE codegen modules (Waves 18–19)** must pass `jig check --forbid-unsafe` with zero raw pointers and zero `unsafe` blocks.

---

## 2. `jig translate-c`, C Mixed Compilation, `--link-zig` & Library Emission (M42 — Completed at `4c6d624`)

### 2.1 `jig translate-c` (`src/c_translate.zig`)
`jig translate-c <header.h> [-I <dir> ...] [-D <KEY=VAL> ...] [-o <out.jig>]` drives `cc -E` preprocessing, stamps the source header SHA-256, and emits `pub const`, `pub enum`, `extern struct`/`extern union`, and `pub extern "c" fn ... caps(unsafe_ffi)` (including `is_varargs: bool`).

### 2.2 Mixed C Builds (`jig.toml` `[build]`) & `--link-zig` Bridge
- `[build]` supports `artifact`, `c_sources`, `include_dirs`, `link_libs`, and `c_flags` with path-traversal validation (`E_PKG_MANIFEST_INVALID`).
- `--link-zig=<file.zig>` compiles a thin Zig 0.13 ecosystem bridge library (`zig build-lib -O ReleaseSafe -fcompiler-rt -lc`) linked cleanly with `c11`/`qbe` outputs (proven in `examples/jig_pi/`, where 327/327 VCs remain pure `--forbid-unsafe` while `pi_bridge.zig` provides TLS/SSE HTTP and JSON).

### 2.3 Binary Artifact Modes & Exported C Headers
`jig build --emit=exe|static-lib|shared-lib|obj|c-header` emits native executables, `.a` archives (`ar rcs`), `.so`/`.dylib`/`.dll` (`-fPIC -shared`), relocatable `.o`, and auto-generated `<name>.h` headers for exported `pub` non-generic functions.

---

## 3. Retire `LLVM` & Deliver Proof-Directed Codegen (`C11` + `QBE`) (M43 — Active, Wave 16)

### 3.1 Why Jig Explicitly Rejects `libLLVM`
Linking `libLLVM-18` contradicts Jig's founding minimal-TCB, AI-native design philosophy:
1. **TCB & Build Bloat**: `llvm-18-dev` adds tens of millions of lines of C++ to the dependency surface, slows compiler builds dramatically, and couples the compiler to fragile versioned C APIs — the exact trap Zig itself works to escape.
2. **Duplicated Engineering**: Jig already has **QBE** (~10k lines of C99, `< 15 ms` native inner-loop compile latency for rapid AI agent `patch_impl -> verify -> test` iteration) and **C11** (zero extra dependency). Feeding UB-free, `restrict`-annotated C11 to system `gcc -O3` or `clang -O3` reuses decades of production machine-code optimization, auto-vectorization, and LTO for free.
3. **Pure Self-Hosting**: Removing `llvm.zig` eliminates any reason for `selfhost/` to carry `unsafe_ffi` C++ bindings.

### 3.2 Complete Retirement of `src/backend/llvm.zig`
Execute in Ticket `T43.1`:
1. Delete `src/backend/llvm.zig`.
2. Remove the `-Denable-llvm` option and `exe.linkSystemLibrary("LLVM")` / `unit_tests.linkSystemLibrary("LLVM")` branches from `build.zig`.
3. Remove `@import("backend/llvm.zig")`, the `effective_backend == "llvm"` dispatch, and test reference from `src/main.zig` (if a user passes `--backend=llvm`, emit `E_BACKEND_UNSUPPORTED` with clear hint: `"use --backend=qbe (fast native) or --backend=c11 --opt=proven (proof-directed optimizing C11)"`).
4. Verify `! rg -n "enable-llvm|llvm_backend|backend/llvm" build.zig src/`.

### 3.3 Borrow-Driven C99 `restrict` Emission (`src/backend/c11.zig`)
Jig's `src/borrow_check.zig` statically proves exclusive non-aliasing access for every `inout` parameter and every mutable `[]T` slice parameter (outside `unsafe` aliasing). Leverage that proof directly in `c11.zig`:
- Emit `T* restrict param` on every exclusive `inout` parameter pointer in generated C11 function signatures (and local slice struct `.ptr` loads passed into loop bodies when proven non-aliasing with sibling parameters via `tir.findCallBorrowConflict`).
- Emit `const T* restrict` on immutable slice parameters when no overlapping mutable parameter exists in the same function signature.
- Never emit `restrict` on raw pointer parameters (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`) or functions containing `unsafe` pointer casts.
- Under `cc -std=c11 -O3 -fno-strict-aliasing`, `restrict` unlocks the exact same auto-vectorization and LICM speedups as LLVM `noalias` — with **zero** C++ IR dependency.

### 3.4 Z3 Proof-Guided Check Elision (`--opt=debug|safe|proven`)
Turn formal Z3 proofs directly into zero-overhead machine code across **both** `c11.zig` and `qbe.zig`:

1. **Optimization Profiles (`--opt=<mode>`)**:
   - `debug`: Unoptimized (`-O0 -g`), all runtime bounds/overflow/div/shift traps active, `#line` / DWARF `.loc` enabled.
   - `safe` *(default)*: Optimized (`-O2` on C11), **all** runtime bounds/overflow/div/shift traps remain active regardless of verification status.
   - `proven`: Optimized (`-O3` on C11, fast codegen on QBE) + **Z3 Proof-Guided Check Elision** strictly for sites recorded in `ProvedSiteSet`.

2. **`ProvedSiteSet` Data Structure (`src/smt/vcgen.zig` -> `src/mono.zig` -> backends)**:
   ```zig
   pub const CheckKind = enum { bounds, subslice, arith_overflow, div_zero, shift_oob, null_deref };
   pub const ProvedSite = struct {
       module_id: []const u8,
       fn_name: []const u8,
       file: []const u8,
       byte_start: usize,
       kind: CheckKind,
   };
   ```
   - Every time `vcgen.zig` proves a specific runtime check obligation `unsat` (never `unknown`, never `timeout`, never skipped), record its exact `ProvedSite` key into `ProvedSiteSet`.
   - `tir_lower.zig` / `mono.zig` preserves `(module_id, fn_name, byte_start, kind)` on every lowered checked op (`Rvalue.index`, `Rvalue.subslice`, checked `Rvalue.binary`, `opt_unwrap`).

3. **Strict Soundness Gate for Elision (`S61`, `S62`)**:
   Check elision under `--opt=proven` is **ONLY** activated for a module when **ALL** of the following hold simultaneously:
   - `jig verify` ran in the same compilation session (never stale unchecked disk cache without matching source/spec SHA-256);
   - The module produced **`0` refuted obligations**, **`0` timeouts/unknowns**, **`0` `E_SMT_VACUOUS_SPEC`**, and **`0` `E_SMT_UNSUPPORTED_CONSTRUCT`**;
   - Every `spec_lock` manifest check passed (`0` `E_SPEC_LOCK_MISMATCH`);
   - The target function contains **zero** `unsafe` blocks and calls no unverified `extern "c"` functions mutating the checked object.
   - **Per-Site Conservatism**: Even inside an otherwise verified build, any site *not* explicitly present in `ProvedSiteSet` (for example, an unverified shell function `main.jig` or a dynamic unchecked input) **retains its full runtime trap** (`jig_check_idx`, `jig_add_i64`, etc.).
   - **Elision Lowering**:
     - `c11.zig`: replace `jig_check_idx(i, s.len, ...)` with direct `s.ptr[i]`, replace `jig_add_i64(a, b, ...)` with `(int64_t)((uint64_t)a + (uint64_t)b)` (wrap-defined, zero UB!), and emit `/* jig:elided:<kind> */` comments when `--dump-c` / debug comments are enabled.
     - `qbe.zig`: omit trap branches and call direct native `add`/`sub`/`mul`/`div`/`load` ops for proved sites.
   - **Telemetry**: Emit `elided_bounds_checks`, `elided_overflow_checks`, `elided_div_checks`, `retained_checks`, and `proved_restrict_params` in `--format=json` build stats!

4. **Required Traps**:
   - **`S61_proven_elision_keeps_unverified_trap.jig`**: Module with one verified helper (elided > 0) and one unverified/unproven dynamic entry triggering OOB or overflow → `--opt=proven` MUST still trap (`RC == 134`) on the unverified site while eliding the proved site.
   - **`S62_c11_restrict_and_proven_parity.jig`**: Function with exclusive `inout` / mutable `[]i64` slices verifies emitted C11 contains `restrict` and produces identical output/exit code across `zig`, `c11 --opt=safe`, `c11 --opt=proven`, `qbe --opt=safe`, and `qbe --opt=proven` (benchmarking `examples/resp_kv/` core + `stdlib/sha256.jig` via `tools/bench_proof_elision.py`).

---

## 4. Per-Module `.o` Incremental Cache & Lightweight Zero-LLVM Cross-Compilation (M44 — Active, Wave 16)

### 4.1 Per-Module Object Compilation Cache (`src/driver/obj_cache.zig`)
Replace monolithic single-file emission in `buildMonoFromGraph` (`src/main.zig`):
1. Partition `MonoTirModule` by owning `module_id` (plus one shared runtime object `jig_rt_<target>.o` and deterministic specialization shards per owner module).
2. Emit external prototypes using canonical mangled symbols (`interface_summary` ABI).
3. Cache key formula:
   ```text
   key = sha256(canonical_mono_unit_ir || target_triple || backend || opt_mode || debug_flag || embedded_file_hashes || compiler_version)
   ```
   Store artifacts under `.jig-cache/obj/<target>-<backend>-<opt>/<key[0..2]>/<key>.o`.
4. **Invariance Requirement (`S63`)**: Editing an `impl fn` body inside `mod_leaf.jig` of a 10-module workspace leaves callers' `interface_hash` and `key` values unchanged, so `recompiled_units == 1` (`cache_hits == 9+`).
5. Emit structured JSON telemetry: `total_units`, `recompiled_units`, `cache_hits`, `link_ms`.

### 4.2 Target-Aware `TypeLayout` & Lightweight Cross-Linker Matrix
Parameterize pointer/`usize`/`isize` width, ABI alignment, and endianness in `src/types.zig` and `src/mono.zig` via `TargetSpec`:

| `--target` Triple | Ptr / `usize` Bits | Backends | Linker Strategy | Verification Tool |
| :--- | :--- | :--- | :--- | :--- |
| `x86_64-linux-gnu` / `musl` | `64` | `qbe`, `c11` | `cc` / `zig cc -target` | native / `readelf -h` |
| `aarch64-linux-gnu` / `musl` | `64` | `qbe -t arm64`, `c11` | `zig cc -target` / cross-gcc | `readelf -h` (`AArch64`) + `qemu-aarch64` (if installed) |
| `riscv64-linux-gnu` / `musl` | `64` | `qbe -t rv64`, `c11` | `zig cc -target` / cross-gcc | `readelf -h` (`RISC-V`) + `qemu-riscv64` (if installed) |
| `wasm32-wasi` | `32` | `c11` | `zig cc -target wasm32-wasi` / `wasi-sdk` | `file` (`WebAssembly`) + `wasmtime` (if installed) |
| `freestanding-c11` | `32` or `64` | `c11` | `-ffreestanding -nostdlib -c` | `cc -c` + `nm` (`0` libc symbols) |

**Anti-Fake Guarantee**: Passing `--target=<triple>` must emit genuine target machine code validated via `readelf -h` / `file` (never silently invoking host `cc` with only a `-DJIG_WASM32` preprocessor define).
