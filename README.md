# Jig (`.jig`) — AI-Native Zero-GC Contract-Verified Systems Language

Jig is a minimal, explicit, zero-GC systems programming language engineered for AI-assisted systems programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), quantifier-free Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, linear `Vec(T)` / `DynMap(K, V)` / `ChildProcess` / `TcpStream` / `Channel(T)`, zero-LLVM proof-directed native backends (`c11` with borrow-driven C99 `restrict` and `--opt=proven` check elision + `qbe`), first-class C interop (`translate-c`, static/shared libraries, `asm volatile`), persistent stdio JSON-RPC / LSP / MCP daemons, and a **true self-hosted compiler** (`selfhost/src/`).

## Live Verification Summary (v5.0 — Route B True Self-Hosting Complete)

| Verification Gate | Result | Notes |
| :--- | :--- | :--- |
| Iron Law Audits | PASS | `0` `selfhost_main.c` refs in `selfhost/src/`; `0` LLVM refs in `build.zig`/`src/`/`selfhost/`; `0` `forall`/`exists` in `src/smt/vcgen.zig` & `selfhost/src/smt/` |
| `zig build && zig build test --summary all` | PASS | Zero memory leaks; zero LLVM dependency |
| `python3 tools/golden_runner.py` | PASS (`186/186`, `0` failed) | `S01`–`S74` soundness traps + live `S71`–`S74` zero-zig bootstrap E2E |
| `python3 tools/bench_proof_elision.py` | PASS | `S61` c11/qbe unproved trap preserved + 5-way parity (`S62`, `resp_kv_core`, `stdlib_sha256`) |
| `python3 tools/bootstrap_verify.py --backends=c11,qbe` | PASS (`stage2.c == stage3.c`, `stage2 == stage3`) | **True 3-stage self-hosting** inside zero-zig PATH jail (`zig-out/` renamed, `build/selfhost_main.c` permanently deleted): both `stage2.c` and `stage3.c` (`853,666` bytes, 37 modules; legacy `c11.jig` retired) and binaries (`394,336` bytes) are bit-for-bit identical; `5/5` C11 golden exec + QBE exec (`hello jig`) + `5/5` stdio daemon requests |
| `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`56/56`, `0` failed) | Full runtime + trap parity across `zig`, `c11`, `qbe` |
| `python3 tools/diff_selfhost.py --phase=frontend` | PASS | `corpus=267`, `interface_summary=262/262`, `spec_lock=200/200`, `syntax_parity=3/3` |
| `python3 tools/diff_selfhost.py --phase=middle` | PASS | `expect_error_parity=65/65`, `dump_mono_parity=52/52` |
| `python3 tools/test_resp_kv.py` | PASS (`8/8`) | 64-client concurrent Poller server: `50,000` pipelined reqs in `0.087s` (`572,915 req/s`), `0` errors, `0` FD leaks |
| `python3 tools/test_c_interop.py` | PASS (`4/4`) | Zero-hand-edit `translate-c` zlib, mixed C `jig.toml [build]`, `.a`/`.so`/`.h` FFI, `asm volatile` |
| `python3 tools/test_cross_targets.py` | PASS (`8` targets + `S63`) | `x86_64`/`aarch64`/`riscv64` (`c11`+`qbe`), `wasm32-wasi`, `freestanding-c11` (`0` libc symbols), `S63` 10-module `.o` cache (`recompiled_units=1`, `cache_hits=9`) |
| `python3 tools/test_wave18_ecosystem.py` | PASS (`5/5`) | `jig fmt` (`41/41`), `jig doc` (`28` offline HTML pages + `llms.txt`), `jig bench`, LSP (`p99=0.37ms`), MCP |
| `python3 tools/stress_daemon.py` (`S74`) | PASS (`5,000` cycles) | RSS drift `+0.05 MB` (`<5.0 MB`), `p99=0.54 ms` (`<50.0 ms`), `0` stray PIDs |

## Architecture & Milestones (v1.0 → v5.0 Route B)

- **Waves 1–8 (`v1.0`–`v2.0`)**: Core syntax, capability system, second-class borrow/escape checker, quantifier-free Z3 SMT verifier, generational `Arena(T)`/`Handle(T)`, unified `MonoTirModule` native backends (`c11`, `qbe`, `zig`), verified stdlib containers, native `jig test` / SplitMix64 fuzzer / CE replay, and `jig pkg` Merkle lockfiles.
- **Waves 9–12 (`v3.0`)**: Modular sound VCGen, neurosymbolic repair & MCP server, Liskov interface verification, `project fn` / `with` exclusivity, linear capabilities, embedded `runtime/jig_os.c`, live POSIX TCP `examples/resp_kv/`, and `examples/jig-pi/`.
- **Waves 13–16 (`v4.0` Core & Zero-LLVM)**: Pluggable `Allocator` / linear `Vec(T)` / `DynMap(K, V)`, bounded `comptime`, `@cfg`, bit builtins, workspace-jailed `@embedFile`, linear streaming `fs`/`process`/`args`/`env`, raw pointers / `packed struct` / `extern struct` / `translate-c` / `asm volatile`, permanent LLVM retirement (`--backend=llvm` emits `E_BACKEND_UNSUPPORTED`), borrow-driven C99 `restrict`, Z3 proof-guided `--opt=proven` check elision, per-module `.o` incremental cache, and 5 zero-LLVM cross-targets.
- **Waves 17–20 (`v5.0` Concurrency, Ecosystem & Route B True Self-Hosting)**: Structured `thread_spawn` / linear `Channel(T)` / `Mutex(T)` / `Poller`, `jig fmt` / `jig doc` / `jig bench` / remote `jig pkg` / semantic LSP & MCP, and the **true self-hosted Jig compiler** (`selfhost/src/`, 37 transitive modules including `mod_graph.jig` and typed multi-module C11 backend `c11_{types,expr,multi}.jig`) with frozen Zig-host tag `v5.0-last-zig-host` (`be72e62`) and PATH-jailed true 3-stage fixed-point bootstrap (`stage2.c == stage3.c`, `stage2 == stage3`, `0` bridge files).

## CLI Commands

```bash
jig check             <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]]
jig verify            <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]] [--timeout-ms=<N>]
jig build             <file.jig> [-o <output>] [--backend=auto|qbe|c11|zig] [--opt=debug|safe|proven] [--cpu=native] [--cc=gcc|clang] [--lto] [--target=<triple>] [--freestanding] [--dump-graph]
jig run               <file.jig> [--backend=auto|qbe|c11|zig] [--forbid-unsafe] [--lock-specs[=<manifest>]]
jig test              <file.jig> [--json] [--fuzz=N] [--seed=S] [--replay-ce=<diag.json>] [--filter=<pat>]
jig bench             <file.jig> [--json]
jig fmt               [--check] <file.jig>
jig doc               <file.jig>
jig translate-c       <header.h>
jig pkg lock|verify   [jig.toml] [jig.lock]
jig lock-specs        <file.jig> [-o <specs.lock.json>] [--format=json]
jig interface-summary <file.jig>
jig serve --agent | --mcp
jig lsp
```

## Native Performance Benchmarks (`python3 tools/bench_vs_langs.py --runs 3`)

Measured on Linux x86-64 (3-run median, dynamic `argv[1]` runtime inputs, symmetric inlining across all languages, 100% identical stdout across all compiled languages) with the 4-phase zero-LLVM optimizer (`src/tir_opt.zig` bounded leaf inlining + small-struct SROA + sound loop versioning + trap-free LICM + branch-fact CFG pruning, C11 scalar promotion + `restrict` + Z3 `assume` hints + `pure`/`const` attrs, QBE native shifts + inline bounds checks, and CPUID-dispatched AVX2/SHA-NI/CRC32 SIMD kernels):

| Compiler / Mode | W1 `scalar_lcg` (`200M`) | W2 `slice_dot` (`100K×4096`) | W3 `byte_scan` (`50K×4096`) | Compile (ms) | Strip Size (KB) |
| :--- | ---: | ---: | ---: | ---: | ---: |
| **`jig c11 --opt=proven --cpu=native --lto`** | 311.70 ms | **47.16 ms** | **158.37 ms** | 123–612 | **14.2** (dyn libc) |
| **`jig c11 --opt=proven` (`-O3+Z3`)** | 310.18 ms | 151.33 ms | 169.41 ms | **90–94** | 63.0 (dyn libc) |
| **`jig c11 --opt=safe` (`-O2`)** | 311.03 ms | 139.27 ms | 163.45 ms | **84–91** | 55.0 (dyn libc) |
| **`jig qbe --opt=proven`** | 317.67 ms | 223.81 ms | 717.94 ms | 1074–1328 | 67.0–179.0 (dyn libc) |
| `zig -O ReleaseFast -mcpu=native` | 303.31 ms | 80.30 ms | **151.13 ms** | 5413–5798 | 168.0–168.3 (static std) |
| `zig -O ReleaseSafe -mcpu=native` | **296.51 ms** | 65.45 ms | 152.59 ms | 6787–6854 | 187.8–188.4 (static std) |
| `rustc -O -C target-cpu=native -C lto` | 298.69 ms | 65.71 ms | 160.38 ms | 2381–2844 | 287.0–288.6 (static std) |
| `rustc -O` (`opt-level=3`) | 301.57 ms | 171.18 ms | 154.74 ms | 136–1171 | 332.0–332.5 (static std) |

Additional Phase 3/4 verified workloads on the same host: `W4 sroa_acc4` (`40M` 4-field struct loop: `jig c11-proven --cpu=native --lto` **63.93 ms**, `jig qbe-proven` **74.34 ms**, `zig ReleaseFast` 62.45 ms, `rustc -O + LTO` 59.93 ms) and `W5 sha256_std` (`200K×64B` = 12.8 MB: `jig qbe-proven` **7.81 ms**, `jig c11-proven` **7.83 ms**, `zig ReleaseFast` 8.00 ms).

## Pure Jig Standalone Release (L1 Zero-Zig + L2 Zero-CC + L3 Zero-External-Toolchain)

Jig can be bootstrapped and run completely without Zig (L1), without a C compiler during QBE codegen & linking (L2), or with **zero external assembler/linker/libc** via its built-in pure-Jig x86-64 native backend & PE32+/ELF64 static linkers (L3):

```bash
# L1 (Zero-Zig): 3-stage bit-identical self-host bootstrap from bootstrap/jig-seed.c
make pure-jig

# L2 (Zero-Zig + Zero-CC): compile & run with Pure Jig + QBE (~552 KB) + as + ld
./build/jig build --backend=qbe --no-cc -o app app.jig
./build/jig run   --backend=qbe --no-cc app.jig

# L3 (Zero-External-Toolchain Native): direct x86-64 machine code + built-in PE32+/ELF64 linker
./jig build --backend=native -o app app.jig
./jig build --backend=native --target=x86_64-windows -o app.exe app.jig
./jig build --dump-tir --opt=proven app.jig

# Full L1 + L2 + L3 Verification Suite
make test-pure-jig
```

- **L1 (Zero-Zig)**: `bootstrap/jig-seed.c` bootstraps `build/jig-stage1`, which compiles `selfhost/src/main.jig` to bit-identical `stage2 == stage3`.
- **L2 (Zero-Zig + Zero-CC)**: `selfhost/src/backend/qbe.jig` emits structured QBE SSA directly, and `--no-cc` invokes `qbe` + `as` + `ld` directly. Total `jig + qbe` footprint is `< 1 MB`.
- **L3 (Zero-External-Toolchain Native)**: `selfhost/src/backend/native_x64.jig` + `x64_enc.jig` + `native_multi.jig` + `native_link.jig` directly emit x86-64 machine code with 5-register callee-saved allocation (`r12`–`r15`, `rbx`), branch-guarded store-to-load peephole elimination, explicit overflow guards on all linker/export tables, and built-in static PE32+ (Windows 11, pure Win32 `kernel32.dll` IAT) and static ELF64 (Linux, pure `syscall` runtime) linkers. Verified live under empty-PATH Windows 11 and Linux 3-stage bit-identical self-hosting (`stage2 == stage3`, ~960 KB PE32+ / ~976 KB ELF64).

## Toolchains & Honest Engineering Boundaries

- **Verified toolchains**: Zig `0.13.0` (Stage 0 reference host), QBE `1.2`, Z3 `4.8.12`, GCC (`cc`), Python `3.11+`, and L3 zero-external-toolchain native self-host (Linux x86-64 & Windows 11 x86-64).
- **Zero-LLVM policy**: LLVM has been permanently retired; `zig build` has zero LLVM dependency and `--backend=llvm` deterministically emits `E_BACKEND_UNSUPPORTED`.
- **Stage 0 vs. Self-Hosted Parity Boundaries**:
  - **Self-hosted compiler (`selfhost/src/`, 44+ modules)**: Complete lexer/parser, semantic/capability analyzer, quantifier-free `QF_NIA` Z3 SMT verifier (`smt/vcgen.jig`), full-body TIR lowering (`tir_lower.jig`), mid-end TIR optimizer (`tir_opt.jig`: DCE, proof-guided check elision, LICM/SROA, CFG linear borrow check), expanded `comptime_eval.jig`, method-dispatched `lsp`/`mcp` JSON-RPC servers, and 3 native backends (`c11`, `qbe`, `native` x86-64 + PE32+/ELF64 linkers).
  - **Stage 0 Zig host (`src/`)**: Retained as the differential parity oracle (`--backends=zig,c11,qbe`) and full-featured reference for advanced `translate-c` and full-workspace semantic LSP/MCP index queries.
