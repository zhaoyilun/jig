# Jig v4.0–v6.0 Master Roadmap — Horizon 13–16 (Waves 13–20, Milestones M37–M52: Zig-Parity Systems Toolchain & Verified Self-Hosting)

This master roadmap continues directly from [docs/ROADMAP_V3.md](ROADMAP_V3.md) (M29–M36) after sign-off of commit `f9265ac`. It specifies the complete, end-to-end engineering path from Jig v3.0 to **Zig-parity industrial systems capabilities** and a **Z3-verified, three-stage deterministic self-hosting compiler** (`sha256(jig-stage2) == sha256(jig-stage3)`), retiring the Zig prototype transpiler `src/codegen.zig`.

When `M52` closes, Jig satisfies all five **Endgame Completion Criteria**:
1. **Systems Expressiveness Parity**: Pluggable `Allocator` interface with leak-free linear dynamic containers (`Vec(T)`, `ByteBuf`, `DynMap(K, V)`), fuel-bounded pure `comptime` evaluation with `@cfg` target conditionals, and `unsafe`-fenced low-level primitives (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`, `extern struct`, `packed struct`, `extern union`, `align(N)`, `volatile`, `asm volatile`).
2. **C Ecosystem & Industrial Native Toolchain**: `jig translate-c` header translator, mixed C source builds, `.a`/`.so`/`.dylib`/`.dll` + C header emission, real `LLVM-18+` backend with borrow-driven `noalias` optimization and DWARF debug info, per-module `.o` incremental caching, and verified multi-architecture / `wasm32-wasi` / `freestanding` cross-compilation.
3. **Complete Stdlib & Zero-Race Linear Concurrency**: Streaming `std/fs`, `std/process`, `std/env`, `std/args`, verified `std/fmt`/`std/str`/`std/sort`/`std/json`/`std/sha256`, `caps(thread)` + `Sendable` linear ownership concurrency (`JoinHandle`, `Mutex(T)`, `Channel(T)`), and `epoll`/`kqueue` non-blocking I/O powering concurrent `examples/resp_kv/` v4.0.
4. **Zero-Quantifier Formal Verification Preservation**: Every safe feature remains strictly inside quantifier-free decidable SMT (`QF_AUFLIA` / `QF_ABV`). Neither `src/smt/vcgen.zig` nor `selfhost/src/smt/` contains any `forall`/`exists` quantifier. All historical traps `S01`–`S50` and new traps `S51`–`S74` pass 100%.
5. **Three-Stage Fixed-Point Self-Hosting**: Pure `.jig` compiler in `selfhost/` (core `types`, `borrow_check`, and `spec_lock` modules verified by Z3 under `--forbid-unsafe --lock-specs`) builds itself in a PATH-jailed sandbox without `zig` or `zig-out/`, achieving `sha256(build/jig-stage2) == sha256(build/jig-stage3)` and retiring `src/codegen.zig`.

---

## 1. Verified v3.0 Baseline Sign-Off (`f9265ac`)

All v3.0 verification gates pass cleanly on `origin/master` (`f9265ac`, 28,129 LOC across `src/`, `stdlib/`, and `runtime/`):

| Gate | Command | Result | Notes |
| :--- | :--- | :--- | :--- |
| Compiler build | `zig build` | PASS | Zero-LLVM default Debug build (Zig `0.13.0`) |
| Unit tests | `zig build test --summary all` | PASS (`48/48` tests) | Zero memory leaks; includes `types`, `tir`, `vcgen`, `tir_bridge`, `stdlib/arena.zig` |
| Golden E2E | `python3 tools/golden_runner.py` | PASS (`148/148`, `0` failed) | Includes soundness traps `S01`–`S50` (`S46` Liskov Z3, `S47` `with`, `S48` linear leak, `S49` `traversal_budget`, `S50` collision isolation) |
| Backend parity | `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`45/45`, `0` failed) | `c11` compiles `11.12x` faster than `zig` (`119.45 ms` vs `1328.41 ms`) |
| Stdlib Z3 verify | `jig verify --forbid-unsafe --lock-specs` | PASS (`0` refuted) | `fixed_vec` (`26/26`), `ring_buf` (`35/35`), `wire` (`46/46`), `utf8` (`22/22`), `hash_map` (`5/5`); `clock`/`fs`/`env`/`net` rejected under `--forbid-unsafe` |
| Flagship `resp_kv` | `python3 tools/test_resp_kv.py` | PASS (`7/7` checks) | Live `AF_INET` TCP/poll `PING -> +PONG`, embedded `runtime/jig_os.c`, `0` stray PIDs |
| Agent daemon | `python3 tools/test_agent_daemon.py` | PASS | `patch_impl -> check -> verify`: `22.05 ms` |
| LSP & MCP | `python3 tools/test_lsp.py && python3 tools/test_mcp.py` | PASS | Clean shutdown, `0` stray PIDs |
| Daemon stress | `python3 tools/stress_daemon.py` | PASS (`5,000` cycles) | RSS drift `+0.04 MB`, `p99=0.62 ms`, `0` stray PIDs |

*(Honest boundary at `f9265ac`: `src/backend/llvm.zig` is a 25-line stub returning `error.LlvmIrLoweringNotImplemented` gated behind `-Denable-llvm=true` because `llvm-18-dev` was absent from the build container.)*

### Eight Strategic Ceilings Remaining After `f9265ac`

1. **Static-Capacity Memory Ceiling**: Only fixed-size `[N]T` arrays and homogeneous generational `Arena(T)` pools exist (`JIG_DEFINE_ARENA` in `src/backend/c11.zig:105-150` hardcodes libc `realloc`/`free`). There is no pluggable `Allocator` interface and no verified linear dynamic `Vec(T)`, `ByteBuf`, or resizing `DynMap(K, V)` — blocking freestanding dynamic containers and compiler data structures.
2. **Missing Bounded `comptime` & Target Conditionals**: While `const N: usize` generic parameters exist (`src/ast.zig:279-284`), there is no compile-time pure function evaluation (`comptime`), no `@cfg(os/arch/freestanding)` branch pruning, and `src/lexer.zig:60-64` defines only five builtins (`@as`, `@import`, `@sizeOf`, `@alignOf`, `@borrows`).
3. **Thin OS & Algorithmic Stdlib**: `runtime/jig_os.c` (183 lines) lacks streaming `File`/`DirIter` descriptors, `ChildProcess` pipes/wait, `argv` inspection, and `env_get` into dynamic buffers. `stdlib/` (~1,100 lines total) lacks buffered `fmt`, `str`, `sort`, `json`, and `sha256`.
4. **Hardware & Low-Level Systems Layout Ceiling**: `TypeInfo` (`src/types.zig:222-268`) lacks `unsafe`-fenced raw pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`), `extern struct` (exact C ABI layout), `packed struct` (bitfield layout), `extern union`, `align(N)`, `volatile` accesses, `@offsetOf`/`@bitCast`/`@ptrCast`/`@intFromPtr`/`@ptrFromInt`, and inline `asm volatile`.
5. **Manual C FFI & Single-TU Backend Pipeline**: `src/backend/llvm.zig` returns `error.LlvmIrLoweringNotImplemented`; there is no `jig translate-c`, no `jig.toml` C source mixed compilation, and no `.a`/`.so`/`.dylib`/`.dll` + C header output. `buildMonoFromGraph` (`src/main.zig:490-550`) merges every module into one monolithic `main.c` or `main.ssa` with no per-module `.o` cache, and `--target=wasm32-wasi` (`src/backend/c11.zig:1204`) only passes `-DJIG_WASM32=1` to the host `cc`.
6. **Single-Threaded Synchronous Execution**: Zero concurrency primitives (`caps(thread)`, `Sendable` isolation, atomics, `Mutex(T)`, `Channel(T)`), no `epoll`/`kqueue` event reactor, and IPv4-only TCP in `runtime/jig_os.c:77-182` (no IPv6, UDP, or Unix domain sockets).
7. **Developer Ecosystem Gaps**: Missing `jig fmt` (canonical idempotent formatter), `jig doc` (HTML + `llms.txt` contract index), `jig bench` (statistical micro-benchmark runner), remote Git/HTTPS content-addressed `jig pkg`, and LSP `completion`/`references`/`rename`.
8. **Host Dependency on Zig `0.13.0`**: The compiler itself is ~26.8k lines of Zig (`stage0`), not yet rewritten in `.jig`, self-verified via Z3, and bootstrapped to a deterministic fixed point.

---

## 2. Dependency DAG (Waves 13–20, `M37–M52`)

```mermaid
flowchart LR
    BASE["HEAD (f9265ac)\nv3.0 Baseline (M36)"]

    subgraph W13["Wave 13 — Dynamic Memory & Comptime"]
        M37["M37: Allocator Interface,\nLinear Vec/ByteBuf/DynMap\n& QF Ghost Capacity SMT"]
        M38["M38: Bounded comptime,\n@cfg Pruning & Bit/Embed\nBuiltins"]
        M37 --> M38
    end

    subgraph W14["Wave 14 — OS & Pure Stdlib"]
        M39["M39: CapBit.io_proc,\nStreaming fs/process,\nenv_get & args"]
        M40["M40: Z3-Verified fmt,\nstr, sort, json &\nsha256 (by bv)"]
        M39 --> M40
    end

    subgraph W15["Wave 15 — Low-Level & C Interop"]
        M41["M41: unsafe Raw Pointers,\nextern/packed struct,\nalign/volatile/asm"]
        M42["M42: jig translate-c,\nC Mixed Builds &\n.a/.so/.h Emission"]
        M41 --> M42
    end

    subgraph W16["Wave 16 — LLVM, ObjCache & Cross"]
        M43["M43: Live LLVM-18+ O3,\nnoalias, DWARF &\n4-Backend Parity"]
        M44["M44: Per-Module .o Cache\n& Multi-Arch/WASI\nCross-Compilation"]
        M43 --> M44
    end

    subgraph W17["Wave 17 — Concurrency & Async I/O"]
        M45["M45: caps(thread), Sendable,\nAtomics, Mutex(T) &\nLinear Channel(T)"]
        M46["M46: epoll/kqueue Poller,\nIPv6/UDP/Unix &\nresp_kv v4.0"]
        M45 --> M46
    end

    subgraph W18["Wave 18 — Ecosystem & IDE"]
        M47["M47: jig fmt, jig doc,\njig bench & Remote\nContent-Addressed pkg"]
        M48["M48: LSP Completion,\nReferences, Rename &\nWorkspace MCP Tools"]
        M47 --> M48
    end

    subgraph W19["Wave 19 — Selfhost Frontend & Midend"]
        M49["M49: selfhost/ Lexer,\nArena AST, Parser,\nSummary & Spec-Lock"]
        M50["M50: Z3-Verified Types,\nSema, TIR, Borrow &\nDeterministic Mono"]
        M49 --> M50
    end

    subgraph W20["Wave 20 — Selfhost Backend & Bootstrap"]
        M51["M51: Selfhost VCGen,\nZ3Pipe & c11/qbe/llvm\n+ obj_cache"]
        M52["M52: stage2==stage3\nFixed Point & Retire\nsrc/codegen.zig"]
        M51 --> M52
    end

    BASE --> M37
    M38 --> M39
    M40 --> M41
    M42 --> M43
    M44 --> M45
    M46 --> M47
    M44 --> M49
    M48 --> M51
    M50 --> M51
```

---

## 3. Milestone Cards (`M37–M52`)

### M37 — Pluggable `Allocator`, Linear `Vec(T)` / `ByteBuf` & Resizing `DynMap(K, V)`
- **Goal**: Lift the fixed-capacity ceiling with zero GC and zero lifetime annotations by introducing an explicit `Allocator` interface, linear growing containers, borrow-checked view slices, and quantifier-free ghost-capacity Z3 verification.
- **Dependencies**: `f9265ac`.
- **Core Files**: `src/types.zig`, `src/sema.zig`, `src/borrow_check.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `stdlib/alloc.jig` *(new)*, `stdlib/vec.jig` *(new)*, `stdlib/dyn_map.jig` *(new)*.
- **Spec**: [docs/specs/16_linear_allocators_comptime_and_os_stdlib.md](specs/16_linear_allocators_comptime_and_os_stdlib.md) §1.
- **Key Deliverables**:
  - `pub interface Allocator` (`alloc_bytes`, `realloc_bytes`, `free_bytes`) with `SysAlloc` (`caps(alloc)`), `FixedBufAlloc` (`caps(pure)`, freestanding-safe), and `BumpAlloc`.
  - `pub linear struct Vec(T: AnyVal)` and `pub linear struct ByteBuf` with `as_slice`/`as_mut_slice` (`@borrows(self)`) and Hylo `project fn vec_at(inout v, in idx) -> inout T`.
  - Quantifier-free `SymVal.vec` ghost model `{ arr_smt, len_smt, cap_smt, col_vals }` (`0 <= len <= cap <= isize::MAX`, zero `forall`).
  - Resizing open-addressed FNV-1a `linear struct DynMap(K, V)` growing `2x` at 75% load factor.
- **Exit Criteria**: Traps `S51` (`E_UNCONSUMED_LINEAR_VALUE`) and `S52` (`E_MUT_ALIAS` on `push` during borrowed slice) pass; `stdlib/vec.jig` and `stdlib/dyn_map.jig` pass `jig verify --forbid-unsafe --lock-specs` with 0 refuted and 3-backend parity.

### M38 — Bounded `comptime` Evaluation, `@cfg` Conditionals & Bit/Embed Builtins
- **Goal**: Deliver deterministic, guaranteed-terminating compile-time pure computation, target conditional compilation, bit-manipulation intrinsics, and workspace-jailed asset embedding.
- **Dependencies**: M37.
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/comptime_eval.zig` *(new)*, `src/tir_lower.zig`, `src/smt/vcgen.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`.
- **Spec**: [docs/specs/16_linear_allocators_comptime_and_os_stdlib.md](specs/16_linear_allocators_comptime_and_os_stdlib.md) §2.
- **Key Deliverables**:
  - Fuel-bounded `comptime { ... }` / `pub const` evaluator (`--comptime-max-steps=100000`, `E_COMPTIME_IMPURE_CALL`, `E_COMPTIME_STEP_LIMIT`).
  - Static `@cfg(os == ...)`, `@cfg(arch == ...)`, `@cfg(backend == ...)` branch pruning prior to TIR lowering.
  - `@byteSwap`, `@clz`, `@ctz`, `@popCount` lowered across `c11`, `qbe`, and `QF_BV` in `vcgen.zig`, plus `@embedFile("rel/path")` jailed inside package root (`E_EMBED_PATH_ESCAPE`).
- **Exit Criteria**: Traps `S53` (`E_COMPTIME_STEP_LIMIT` in `< 200 ms`) and `S54` (`E_EMBED_PATH_ESCAPE`) pass; `comptime` lookup table and bit-intrinsic tests match across `zig`, `c11`, and `qbe`.

### M39 — `CapBit.io_proc` & Linear Streaming OS Stdlib (`fs`, `process`, `env`, `args`)
- **Goal**: Equip Jig to write real CLI tools, build drivers, and compiler frontends that stream files, traverse directories, inspect `argv`/env, and spawn/pipe child processes (such as `z3` and `cc`) without leaking descriptors or zombie PIDs.
- **Dependencies**: M38.
- **Core Files**: `src/types.zig`, `runtime/jig_os.c`, `stdlib/fs.jig`, `stdlib/process.jig` *(new)*, `stdlib/env.jig`, `stdlib/args.jig` *(new)*.
- **Spec**: [docs/specs/16_linear_allocators_comptime_and_os_stdlib.md](specs/16_linear_allocators_comptime_and_os_stdlib.md) §3.
- **Key Deliverables**:
  - `CapBit.io_proc` (`"io.proc"`) enforced transitively by `Sema` and rejected under `--forbid-unsafe`.
  - Linear `File` and `DirIter` streaming APIs (`open`, `read`, `write_all`, `seek`, `stat`, `mkdir`, `unlink`, `read_dir`, `close`, `dir_close`).
  - Linear `ChildProcess` (`proc_spawn`, `proc_write_stdin`, `proc_close_stdin`, `proc_read_stdout`, `proc_read_stderr`, `proc_wait`, `proc_kill_and_wait`), `env_get` into `ByteBuf`, and `args_count`/`args_get`.
- **Exit Criteria**: Traps `S55` (`E_UNCONSUMED_LINEAR_VALUE` on unwaited child) and `S56` (`E_CAP_MISSING` for `io.proc`) pass; pure `.jig` CLI pipeline (JSON file → SHA-256 → child `cat`/`echo` pipe → formatted report) exits 0 with 0 leaked FDs/memory.

### M40 — Z3-Verified Pure Text, Sorting, JSON & SHA-256 Stdlib
- **Goal**: Ship the core pure algorithmic standard library required by both industrial applications and the self-hosted Jig compiler, completely proved under Z3.
- **Dependencies**: M39.
- **Core Files**: `stdlib/fmt.jig` *(new)*, `stdlib/str.jig` *(new)*, `stdlib/sort.jig` *(new)*, `stdlib/json.jig` *(new)*, `stdlib/sha256.jig` *(new)*, plus corresponding `*.lock.json`.
- **Spec**: [docs/specs/16_linear_allocators_comptime_and_os_stdlib.md](specs/16_linear_allocators_comptime_and_os_stdlib.md) §4.
- **Key Deliverables**:
  - Buffered integer/float/hex formatting & parsing (`fmt`), UTF-8-aware slice splitting/trimming/searching (`str`), length-preserving bounds-proved sorting (`sort`).
  - Zero-copy `traversal_budget` JSON tokenizer + `Arena(JsonValue)` DOM (`json`) and FIPS 180-4 `sha256` proved via `assert(...) by(bv);`.
- **Exit Criteria**: All five modules pass `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous errors; `sha256("abc")` matches `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad` across `zig`, `c11`, and `qbe`.

### M41 — `unsafe`-Fenced Raw Pointers, Exact Hardware/C Layouts & Inline Assembly
- **Goal**: Close the low-level systems gap with Zig (kernels, drivers, allocators, binary wire registers, C structs) while keeping safe Jig code 100% free of raw pointers and aliasing bugs.
- **Dependencies**: M40.
- **Core Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/types.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/smt/vcgen.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md](specs/17_low_level_systems_c_interop_and_llvm_toolchain.md) §1.
- **Key Deliverables**:
  - `*T`, `*const T`, `[*]T`, `[*]const T`, `[*:0]const u8`, `*anyopaque`, `&place`, `p.*` strictly gated by `unsafe { ... }` (`E_UNSAFE_REQUIRED`) and forbidden by `--forbid-unsafe` (`E_FORBIDDEN_UNSAFE`).
  - `extern struct`, `extern union`, `align(N)`, `@offsetOf`, and `packed struct(UInt)` lowered deterministically to bit-mask/shift operations verifiable in `QF_BV`.
  - `@volatileLoad`, `@volatileStore`, `@bitCast`, `@ptrCast`, `@intFromPtr`, `@ptrFromInt`, and `asm volatile (...)`.
- **Exit Criteria**: Traps `S57`–`S60` pass; `extern struct` offsets match real GCC `offsetof` 100%; `packed struct(u8)` bitfield overflow semantics are verified by Z3 `by(bv)`.

### M42 — `jig translate-c`, C Mixed Compilation & Library/Header Emission
- **Goal**: Eliminate manual FFI wrapper drudgery so Jig can directly consume existing C libraries and ship embeddable native static/shared libraries with auto-generated C headers.
- **Dependencies**: M41.
- **Core Files**: `src/c_translate.zig` *(new)*, `src/pkg.zig`, `src/main.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md](specs/17_low_level_systems_c_interop_and_llvm_toolchain.md) §2.
- **Key Deliverables**:
  - `jig translate-c <header.h> [-I...] [-D...] -o <out.jig>` emitting `extern struct`/`extern union`/enums/constants and `pub extern "c" fn ... caps(unsafe_ffi)`.
  - `jig.toml` `[build]` section (`artifact`, `c_sources`, `include_dirs`, `link_libs`, `c_flags`).
  - `--emit=exe|static-lib|shared-lib|obj|c-header` emitting `.a`, `.so`/`.dylib`/`.dll`, and `<name>.h`.
- **Exit Criteria**: Zero-hand-edit `translate-c` binding calls real system `<zlib.h>` or `<sqlite3.h>` successfully; external C caller links and calls a Jig-compiled `.so` via generated `.h`.

### M43 — Production `LLVM-18+` Backend, Borrow-Driven `noalias` & 4-Backend Parity
- **Goal**: Deliver Zig `-OReleaseFast`-class peak codegen performance by completing `src/backend/llvm.zig` with exact overflow intrinsics, borrow-checker `noalias` metadata, and DWARF debug info.
- **Dependencies**: M42.
- **Core Files**: `src/backend/llvm.zig`, `build.zig`, `src/main.zig`, `tools/diff_backends.py`, `tools/bench_vs_zig.py` *(new)*.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md](specs/17_low_level_systems_c_interop_and_llvm_toolchain.md) §3.
- **Key Deliverables**:
  - Real `MonoTirModule -> LLVMModuleRef` lowering under `-Denable-llvm=true` (`llvm.{s,u}{add,sub,mul}.with.overflow.i*`, div-zero/`INT_MIN / -1` traps, `Arena`/`Vec`, slices, structs, enums, `f32`/`f64`/`i128`/`u128`, `extern "c"`).
  - Borrow-driven `noalias` + `nonnull` attributes on exclusive `inout`/mutable slice params; `LLVMDIBuilder` DWARF debug info (`--debug`); `--opt=debug|safe|fast|small`; SanitizerCoverage hook; mandatory `LLVMVerifyModule`.
- **Exit Criteria**: Trap `S62` passes (narrow `i16` overflow traps at O2 with exact `.jig:line`); `diff_backends.py --backends=zig,c11,qbe,llvm` passes 100% (55+ fixtures); `bench_vs_zig.py` runs within `±5%` of `zig build-exe -OReleaseFast`.

### M44 — Per-Module `.o` Incremental Cache & True Multi-Arch / WASI Cross-Compilation
- **Goal**: Scale compile latency to large multi-module workspaces and replace macro-only target flags with real cross-compiled native and WebAssembly binaries.
- **Dependencies**: M43.
- **Core Files**: `src/driver/obj_cache.zig` *(new)*, `src/types.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/backend/llvm.zig`, `src/main.zig`.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md](specs/17_low_level_systems_c_interop_and_llvm_toolchain.md) §4.
- **Key Deliverables**:
  - `.jig-cache/obj/<target>/<sha256>.o` compilation units keyed on module Mono IR + target + opt + ABI version.
  - Target-parameterized pointer/`usize`/`isize` width (`32`-bit for `wasm32-wasi`, `64`-bit for 64-bit triples) in `TypePool` & `mono.zig`.
  - Cross-linker integration for `x86_64-linux-{gnu,musl}`, `aarch64-linux-{gnu,musl}`, `riscv64-linux-{gnu,musl}`, `x86_64/aarch64-macos`, `x86_64-windows-gnu`, `wasm32-wasi`, and `freestanding`.
- **Exit Criteria**: Trap `S61` passes (editing 1 leaf `impl fn` in a 10-module project recompiles exactly 1 `.o`); `readelf -h`/`file` verify true target headers and `qemu-aarch64`/`wasmtime` execute real cross-compiled binaries.

### M45 — Zero-Race Linear Ownership Concurrency (`caps(thread)`, `Sendable`, `Mutex`, `Channel`)
- **Goal**: Add safe OS multithreading and message passing without introducing data races or needing Concurrent Separation Logic inside `vcgen.zig`.
- **Dependencies**: M44.
- **Core Files**: `src/types.zig`, `src/borrow_check.zig`, `src/sema.zig`, `src/backend/{c11,qbe,llvm}.zig`, `runtime/jig_os.c`, `stdlib/thread.jig` *(new)*, `stdlib/sync.jig` *(new)*.
- **Spec**: [docs/specs/18_linear_concurrency_async_io_and_ecosystem.md](specs/18_linear_concurrency_async_io_and_ecosystem.md) §1.
- **Key Deliverables**:
  - `CapBit.thread` (`"thread"`) and `TypePool.isSendable(ty)` rejecting mutable/borrowed slices and view structs across thread boundaries (`E_THREAD_BORROW_ESCAPE`, `E_NOT_SENDABLE`).
  - `unsafe` atomics (`@atomicLoad`, `@atomicStore`, `@atomicCas`, `@atomicRmw` with memory orderings).
  - `stdlib/thread.jig` (`spawn` returning `linear struct JoinHandle(R)`, lexically scoped `scope`) and `stdlib/sync.jig` (`Mutex(T)` with Hylo `project fn lock` guard, linear bounded MPMC `Channel(T)`).
- **Exit Criteria**: Traps `S63`–`S67` pass; 4-producer/4-consumer 100,000-message `Channel(ByteBuf)` pipeline passes ThreadSanitizer (`-fsanitize=thread`) with `0` data races and `0` leaks.

### M46 — `epoll`/`kqueue` Non-Blocking Reactor, IPv6/UDP/Unix Sockets & `resp_kv` v4.0
- **Goal**: Upgrade networking from single-client blocking IPv4 TCP to high-concurrency non-blocking I/O and full protocol family coverage.
- **Dependencies**: M45.
- **Core Files**: `runtime/jig_os.c`, `stdlib/aio.jig` *(new)*, `stdlib/net.jig`, `examples/resp_kv/{server,store,main}.jig`, `tools/test_resp_kv.py`.
- **Spec**: [docs/specs/18_linear_concurrency_async_io_and_ecosystem.md](specs/18_linear_concurrency_async_io_and_ecosystem.md) §2.
- **Key Deliverables**:
  - Linux `epoll` / macOS `kqueue` (with POSIX `poll` fallback) exposed as `linear struct Poller`, plus IPv6, `UdpSocket`, and Unix Domain Sockets.
  - `examples/resp_kv/` v4.0 backed by `Poller` + `Arena(ClientConn)` + resizing `DynMap(ByteBuf, ByteBuf)` with Z3-verified `protocol`/`store`/`router`.
- **Exit Criteria**: 64 concurrent pipelined TCP clients executing 50,000 requests achieve `0` framing errors, `0` leaked FDs/PIDs, and `> 50,000 req/s` throughput.

### M47 — `jig fmt`, `jig doc` (`llms.txt` + HTML), `jig bench` & Remote Content-Addressed `jig pkg`
- **Goal**: Complete the developer experience and supply-chain-verified remote package ecosystem.
- **Dependencies**: M46.
- **Core Files**: `src/fmt.zig` *(new)*, `src/docgen.zig` *(new)*, `src/pkg.zig`, `src/main.zig`.
- **Spec**: [docs/specs/18_linear_concurrency_async_io_and_ecosystem.md](specs/18_linear_concurrency_async_io_and_ecosystem.md) §3.
- **Key Deliverables**:
  - Comment-preserving idempotent `jig fmt [--check]` (`fmt(fmt(s)) == fmt(s)`).
  - `jig doc -o docs_out/` generating offline HTML docs and LLM-ready `llms.txt` contract index from `///` comments, `spec fn`, `@example`, and `struct invariant`.
  - Statistical `jig bench` runner (`p50`/`p99`/`ops/sec`, JSON + human output).
  - Remote Git/HTTPS tarball deps in `jig.toml` cached in `~/.jig/pkg/cache/<sha256>/` enforcing `interface_hash` and `spec_lock_merkle`.
- **Exit Criteria**: Trap `S68` passes (`E_PKG_LOCK_MISMATCH` on tampered cached package spec); running `jig fmt` twice on `stdlib/*.jig` and `examples/**/*.jig` leaves `git diff --exit-code` clean with identical AST/TIR semantic hashes.

### M48 — Full Semantic LSP & Workspace-Wide MCP Refactoring
- **Goal**: Bring IDE and coding-agent editing parity with `zls` / `rust-analyzer`, preserving contract-lock awareness during refactors.
- **Dependencies**: M47.
- **Core Files**: `src/lsp/server.zig`, `src/mcp/server.zig`, `src/driver/session.zig`, `tools/test_lsp.py`, `tools/test_mcp.py`.
- **Spec**: [docs/specs/18_linear_concurrency_async_io_and_ecosystem.md](specs/18_linear_concurrency_async_io_and_ecosystem.md) §4.
- **Key Deliverables**:
  - `textDocument/completion` (struct fields, `Arena`/`Vec` methods, imports, caps/contracts), `textDocument/references`, and lock-guarded `textDocument/rename`.
  - Workspace MCP tools `jig_find_references` and `jig_rename_symbol` (blocking silent edits to locked `spec fn` headers).
- **Exit Criteria**: Extended `tools/test_lsp.py` and `tools/test_mcp.py` pass with `< 15 ms` p99 completion latency and `0` stray PIDs.

### M49 — Self-Hosted Frontend Workspace (`selfhost/`) & Bit-Exact SHA-256 Parity
- **Goal**: Bootstrap Phase 1 — rewrite the entire Jig frontend in pure `.jig` using zero-GC `Arena(AstNode)`/`Handle(AstNode)` graphs and prove exact SHA-256 parity with `stage0`.
- **Dependencies**: M44.
- **Core Files**: `selfhost/jig.toml` *(new)*, `selfhost/src/{lexer,ast,parser,diag,loader,pkg,interface_summary,spec_lock}.jig` *(new)*, `tools/diff_selfhost.py` *(new)*.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §1.
- **Key Deliverables**:
  - Zero-copy lexer (`@borrows(source)`), `Arena`-indexed AST, recursive-descent parser, JSON diagnostic formatter, cycle-safe loader, `jig.toml`/Merkle lock parser, and `std/sha256`-backed `interface_summary` + `spec_lock`.
- **Exit Criteria**: Trap `S69` passes; `tools/diff_selfhost.py --phase=frontend` matches `stage0` `interface_hash` and `spec_lock` SHA-256 byte-for-byte across 200+ `.jig` files.

### M50 — Z3-Verified Self-Hosted Middle-End & Deterministic IR Lowering
- **Goal**: Bootstrap Phase 2 — rewrite `TypePool`, `comptime_eval`, `Sema`, `TIR`, `borrow_check`, `contract_instr`, and deterministic `mono` in `.jig`, and formally verify core compiler soundness passes with Z3.
- **Dependencies**: M49.
- **Core Files**: `selfhost/src/{types,comptime_eval,sema,tir,tir_lower,borrow_check,contract_instr,mono}.jig` *(new)* + core `*.lock.json`.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §2.
- **Key Deliverables**:
  - `CapSet` lattice laws, `TypePool` canonical invariants, and `classifyPlaceOverlap` / `checkSinkLinearity` specs proved via Z3 under `--forbid-unsafe --lock-specs`.
  - Insertion-ordered deterministic symbol tables and monomorphization worklists (guaranteeing bit-reproducible output across bootstrap stages).
- **Exit Criteria**: Trap `S70` passes (`selfhost/src/{types,borrow_check,spec_lock}.jig` verify with 0 refuted); `tools/diff_selfhost.py --phase=middle` achieves 100% error-code, span, and `--dump-mono` parity on `expect-error/*` and `S01`–`S68`.

### M51 — Self-Hosted Quantifier-Free VCGen, Persistent `Z3Session` & Native Backends
- **Goal**: Bootstrap Phase 3 — complete the pure `.jig` verification engine (`vcgen`, `tir_bridge`, `z3_pipe`, `model_parser`, `triage`) and native backends (`c11`, `qbe`, `llvm`, `obj_cache`).
- **Dependencies**: M48, M50.
- **Core Files**: `selfhost/src/smt/{vcgen,tir_bridge,z3_pipe,model_parser,triage}.jig` *(new)*, `selfhost/src/backend/{c11,qbe,llvm,obj_cache}.jig` *(new)*.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §3.
- **Key Deliverables**:
  - `Arena(SymNode)` quantifier-free VCGen (`S73`), persistent `z3 -smt2 -in` pipe via `stdlib/process.jig`, `.jig-cache/vc/` cache, ExVerus BMC triage, and `c11`/`qbe`/`llvm` (via LLVM-C FFI bindings) + `.o` cache backends.
- **Exit Criteria**: `! rg -n "forall" selfhost/src/smt/` returns `0`; self-hosted compiler passes `verify-pass`, `verify-fail`, `stdlib` Z3 verify, `S01`–`S74`, and `diff_backends.py --backends=c11,qbe,llvm`.

### M52 — Three-Stage Fixed-Point Bootstrap, Daemon Cutover & Retirement of `src/codegen.zig`
- **Goal**: Complete the Endgame — migrate remaining CLI/daemon tools, pass PATH-jailed three-stage self-hosting (`sha256(stage2) == sha256(stage3)`), pass the entire test suite under `jig-stage2`, and retire `src/codegen.zig`.
- **Dependencies**: M51.
- **Core Files**: `selfhost/src/{test_runner,fmt,docgen,session,main}.jig` *(new)*, `selfhost/src/{agent,lsp,mcp}/server.jig` *(new)*, `tools/bootstrap_verify.py` *(new)*, retire `src/codegen.zig`, update `README.md`.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §4.
- **Key Deliverables**:
  - Full CLI, `jig test`, `fmt`, `doc`, `bench`, `translate-c`, `serve --agent`, `lsp`, and `serve --mcp` running natively from `jig-stage2`.
  - PATH-jailed `tools/bootstrap_verify.py` proving `stage1 -> stage2 == stage3` without `zig` or `zig-out/`.
  - Archive/remove `src/codegen.zig` prototype Zig transpiler and promote `build/jig-stage2` as default compiler binary.
- **Exit Criteria**: Traps `S71`, `S72`, `S74` pass; Endgame Master Gate in [WAVE13_20_EXECUTION_PLAYBOOK.md](playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md) §7.8 exits `0`.

---

## 4. Technical Risk Register & Anti-Fake / Anti-Shortcut Rules

All seven **Iron Laws** from [AGENTS.md](../AGENTS.md) §4 remain mandatory across Waves 13–20, plus eight v4.0–v6.0 anti-fake prohibitions:

| Risk | Severity | Milestones | Mandatory Mitigation / Ban |
| :--- | :--- | :--- | :--- |
| Re-introducing `forall` / `exists` in `Vec`, `DynMap`, or `selfhost` VCGen | Critical | M37, M51 | `! rg -n "forall\|exists" src/smt/vcgen.zig selfhost/src/smt/` must return **0 matches**. Use columnar arrays and ground capacity axioms only. |
| Raw pointer or `volatile`/`asm` leaking outside `unsafe` or bypassing `--forbid-unsafe` | Critical | M41, M45 | `E_UNSAFE_REQUIRED` outside `unsafe {}` and `E_FORBIDDEN_UNSAFE` under `--forbid-unsafe` enforced strictly in `Sema` (`S57`–`S58`). |
| Fake `llvm.zig` emitting C and shelling out to `clang` | Critical | M43, M51 | Must invoke real LLVM-C APIs + `LLVMVerifyModule` + `LLVMTargetMachineEmitToFile` directly producing `.o`. |
| Fake cross-compilation (adding `-DJIG_TARGET` macro while emitting host ELF) | Critical | M44 | Automated gate validates `readelf -h` / `file` target machine headers and executes binaries under `qemu-<arch>` / `wasmtime`. |
| Data races breaking single-threaded `vcgen.zig` soundness | Critical | M45 | Only `isSendable(ty)` values transferred by `PassMode.sink` (or read-only `[]const T` in `thread.scope`) may cross threads; verified under TSan (`S67`). |
| Non-deterministic HashMap iteration breaking `stage2 == stage3` | High | M50–M52 | All compiler collections emitting symbols, types, IR, or `.o` sections must iterate in deterministic insertion order and omit timestamps (`S72`). |
| Self-hosted compiler secretly calling `stage0` (`zig-out/bin/jig`) | Critical | M51–M52 | `tools/bootstrap_verify.py` removes `zig` from `PATH` and hides `zig-out/` before invoking `jig-stage1` and `jig-stage2` (`S71`). |
| Weakening historical negative tests (`S01`–`S50`) or `.lock.json` | Critical | All | Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S50*`, or existing locked manifests. |
