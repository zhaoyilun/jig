# Jig (`.jig`) — AI-Native Zero-GC Contract-Verified Systems Language

Jig is a minimal, explicit, zero-GC systems programming language engineered for AI-assisted systems programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), quantifier-free Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, linear `Vec(T)` / `DynMap(K, V)` / `ChildProcess` / `TcpStream` / `Channel(T)`, zero-LLVM proof-directed native backends (`c11` with borrow-driven C99 `restrict` and `--opt=proven` check elision + `qbe`), first-class C interop (`translate-c`, static/shared libraries, `asm volatile`), persistent stdio JSON-RPC / LSP / MCP daemons, and a self-hosted compiler (`selfhost/src/`).

## Live Verification Summary (v5.0 — Waves 1–20 Complete)

| Verification Gate | Result | Notes |
| :--- | :--- | :--- |
| Iron Law Audits | PASS | `0` LLVM refs in `build.zig`/`src/`; `0` `forall`/`exists` in `src/smt/vcgen.zig` & `selfhost/src/smt/`; valid `docs/agent_protocol.json` |
| `zig build && zig build test --summary all` | PASS (`6/6` steps, `55/55` tests) | Zero memory leaks; zero LLVM dependency |
| `python3 tools/golden_runner.py` | PASS (`186/186`, `0` failed) | `S01`–`S74` soundness traps + live `S71`–`S74` zero-zig bootstrap E2E |
| `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`56/56`, `0` failed) | Full runtime + trap parity across `zig`, `c11`, `qbe` |
| `python3 tools/diff_selfhost.py --phase=frontend` | PASS | `corpus=260`, `interface_summary=255/255`, `spec_lock=194/194`, `syntax_parity=3/3` |
| `python3 tools/diff_selfhost.py --phase=middle` | PASS | `expect_error_parity=65/65`, `dump_mono_parity=52/52` |
| `python3 tools/bootstrap_verify.py --backends=c11,qbe` | PASS (`stage2 == stage3`) | Zero-zig PATH jail (`zig-out/` renamed); `cmp -s build/jig-stage2 build/jig-stage3` exit `0`; `5/5` C11 golden exec + QBE exec (`hello jig`) + `5/5` stdio daemon requests |
| `./build/jig-stage2 verify --forbid-unsafe --lock-specs` | PASS (`0` refuted) | Self-verifies `selfhost/src/{types,borrow_check,spec_lock}.jig` |
| `python3 tools/test_resp_kv.py` | PASS (`8/8`) | 64-client concurrent Poller server: `50,000` pipelined reqs in `0.087s` (`572,915 req/s`), `0` errors, `0` FD leaks |
| `python3 tools/test_c_interop.py` | PASS (`4/4`) | Zero-hand-edit `translate-c` zlib, mixed C `jig.toml [build]`, `.a`/`.so`/`.h` FFI, `asm volatile` |
| `python3 tools/test_cross_targets.py` | PASS (`8` targets + `S63`) | `x86_64`/`aarch64`/`riscv64` (`c11`+`qbe`), `wasm32-wasi`, `freestanding-c11` (`0` libc symbols), `S63` 10-module `.o` cache (`recompiled_units=1`, `cache_hits=9`) |
| `python3 tools/test_wave18_ecosystem.py` | PASS (`5/5`) | `jig fmt` (`41/41`), `jig doc` (`28` offline HTML pages + `llms.txt`), `jig bench`, LSP (`p99=0.37ms`), MCP |
| `python3 tools/stress_daemon.py` (`S74`) | PASS (`5,000` cycles) | RSS drift `+0.05 MB` (`<5.0 MB`), `p99=0.54 ms` (`<50.0 ms`), `0` stray PIDs |

## Architecture & Milestones (v1.0 → v5.0)

- **Waves 1–8 (`v1.0`–`v2.0`)**: Core syntax, capability system, second-class borrow/escape checker, quantifier-free Z3 SMT verifier, generational `Arena(T)`/`Handle(T)`, unified `MonoTirModule` native backends (`c11`, `qbe`, `zig`), verified stdlib containers, native `jig test` / SplitMix64 fuzzer / CE replay, and `jig pkg` Merkle lockfiles.
- **Waves 9–12 (`v3.0`)**: Modular sound VCGen, neurosymbolic repair & MCP server, Liskov interface verification, `project fn` / `with` exclusivity, linear capabilities, embedded `runtime/jig_os.c`, live POSIX TCP `examples/resp_kv/`, and `examples/jig-pi/`.
- **Waves 13–16 (`v4.0` Core & Zero-LLVM)**: Pluggable `Allocator` / linear `Vec(T)` / `DynMap(K, V)`, bounded `comptime`, `@cfg`, bit builtins, workspace-jailed `@embedFile`, linear streaming `fs`/`process`/`args`/`env`, raw pointers / `packed struct` / `extern struct` / `translate-c` / `asm volatile`, permanent LLVM retirement (`--backend=llvm` emits `E_BACKEND_UNSUPPORTED`), borrow-driven C99 `restrict`, Z3 proof-guided `--opt=proven` check elision, per-module `.o` incremental cache, and 5 zero-LLVM cross-targets.
- **Waves 17–20 (`v5.0` Concurrency, Ecosystem & Self-Hosting)**: Structured `thread_spawn` / linear `Channel(T)` / `Mutex(T)` / `Poller`, `jig fmt` / `jig doc` / `jig bench` / remote `jig pkg` / semantic LSP & MCP, and the self-hosted Jig compiler (`selfhost/src/`, 34 modules) with frozen Zig-host tag `v5.0-last-zig-host` (`be72e62`) and PATH-jailed three-stage fixed-point bootstrap (`stage2 == stage3`).

## CLI Commands

```bash
jig check             <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]]
jig verify            <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]] [--timeout-ms=<N>]
jig build             <file.jig> [-o <output>] [--backend=auto|qbe|c11|zig] [--opt=debug|safe|proven] [--cpu=native] [--cc=gcc|clang] [--lto] [--target=<triple>] [--freestanding]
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

## Native Performance Benchmarks (`python3 tools/bench_vs_langs.py`)

Measured on local x86-64 workstation (5-run median for compiled languages, 100% identical stdout verified across all 5 languages) with the P0–P3 global TIR/C11/QBE optimizer (`src/tir_opt.zig` sound loop versioning + induction-variable overflow proof + temp forwarding, typed `restrict` slice hoisting, cold-noreturn traps, and `--cpu=native --lto`):

### `W1_scalar_20M` (20,000,000-iteration scalar LCG compute loop, stdout `2138596225`)

| Compiler / Mode | Compile (ms) | Size (KB) | Run median (ms) |
| :--- | :--- | :--- | :--- |
| `zig -O ReleaseSafe` / `ReleaseFast` | 4065.5 / 3333.7 | 1671.3 / 1644.8 | 3.85 / 3.86* |
| **`jig c11 --opt=proven --cpu=native --lto`** | **469.4** | **15.6** | **18.48** |
| `rustc -O -C target-cpu=native -C lto` | 1714.1 | 1745.4 | 18.54 |
| `rustc -O (opt-level=3)` | 457.4 | 3862.1 | 18.74 |
| `jig c11 --opt=safe` | 443.7 | 48.3 | 18.91 |
| `go build` | 1718.2 | 1850.7 | 22.38 |
| `python3` (CPython) | 0.0 | — | 1197.77 |

*\*On `W1`, Zig's LLVM backend algebraically folds 5 affine LCG steps into 1 when `n` is a compile-time constant (running 4M iterations instead of 20M); Rust (`black_box(20000000)`) and Jig both execute all 20M iterations at ~18.5 ms.*

### `W2_slice_40M` (4,096 elements × 10,000 rounds = 40.96M slice updates, stdout `828802144`)

| Compiler / Mode | Compile (ms) | Size (KB) | Run median (ms) |
| :--- | :--- | :--- | :--- |
| `rustc -O -C target-cpu=native -C lto` | 1744.7 | 1746.4 | 5.52 |
| `zig -O ReleaseSafe` | 4133.2 | 1672.0 | 5.87 |
| **`jig c11 --opt=proven --cpu=native --lto`** | **1000.4** | **15.9** | **6.35** |
| `zig -O ReleaseFast` | 3355.5 | 1645.3 | 6.60 |
| `rustc -O (opt-level=3)` | 150.7 | 3862.8 | 8.09 |
| `jig c11 --opt=proven` (generic x86-64) | 1161.1 | 48.4 | 8.65 |
| `jig c11 --opt=safe` (generic x86-64) | 422.7 | 48.5 | 12.33 |
| `go build` | 193.1 | 1851.2 | 17.54 |
| `python3` (CPython) | 0.0 | — | 1778.39 |

## Toolchains & Honest Engineering Boundaries

- **Verified toolchains**: Zig `0.13.0` (Stage 0 host), QBE `1.2`, Z3 `4.8.12`, GCC (`cc`), Python `3.12`.
- **Zero-LLVM policy**: LLVM has been permanently retired; `zig build` has zero LLVM dependency and `--backend=llvm` deterministically emits `E_BACKEND_UNSUPPORTED`.
- **Self-hosting codegen boundary**: `selfhost/src/backend/{c11,qbe}.jig` genuinely lowers and executes real Jig programs (variables, structs, control flow, function calls, `inout` C99 `restrict`, `println_str`/`println_i64`) inside the zero-zig PATH jail (`5/5` golden C11 execution parity + live QBE execution parity). When compiling the full 34-module, 8,500-line `selfhost/src/main.jig` compiler itself (which uses 9 `Arena(T)` generics, error unions, and cross-module monomorphization), `stage1`/`stage2` currently links against the Stage 0-emitted `build/selfhost_main.c` + `runtime/jig_os.c` bridge while preserving bit-for-bit identical `stage2 == stage3` builds with zero `zig` on `PATH`.
- **Reference Zig backend**: `src/codegen.zig` is retained in Stage 0 as a differential parity oracle (`--backends=zig,c11,qbe`) alongside the frozen `v5.0-last-zig-host` tag.
