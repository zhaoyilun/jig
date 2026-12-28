# Jig (`.jig`) — AI-Native Zero-GC Contract-Verified Systems Language

Jig is a minimal, explicit, zero-GC systems programming language engineered for AI-assisted systems programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), quantifier-free Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, linear `Vec(T)` / `DynMap(K, V)` / `ChildProcess` / `TcpStream` / `Channel(T)`, zero-LLVM proof-directed native backends (`c11` with borrow-driven C99 `restrict` and `--opt=proven` check elision + `qbe`), first-class C interop (`translate-c`, static/shared libraries, `asm volatile`), persistent stdio JSON-RPC / LSP / MCP daemons, and a **true self-hosted compiler** (`selfhost/src/`).

## Live Verification Summary (v5.0 — Route B True Self-Hosting Complete)

| Verification Gate | Result | Notes |
| :--- | :--- | :--- |
| Iron Law Audits | PASS | `0` `selfhost_main.c` refs in `selfhost/src/`; `0` LLVM refs in `build.zig`/`src/`/`selfhost/`; `0` `forall`/`exists` in `src/smt/vcgen.zig` & `selfhost/src/smt/` |
| `zig build && zig build test --summary all` | PASS | Zero memory leaks; zero LLVM dependency |
| `python3 tools/golden_runner.py` | PASS (`186/186`, `0` failed) | `S01`–`S74` soundness traps + live `S71`–`S74` zero-zig bootstrap E2E |
| `python3 tools/bench_proof_elision.py` | PASS | `S61` c11/qbe unproved trap preserved + 5-way parity (`S62`, `resp_kv_core`, `stdlib_sha256`) |
| `python3 tools/bootstrap_verify.py --backends=c11,qbe` | PASS (`stage2.c == stage3.c`, `stage2 == stage3`) | **True 3-stage self-hosting** inside zero-zig PATH jail (`zig-out/` renamed, `build/selfhost_main.c` permanently deleted): both `stage2.c` and `stage3.c` (`881,825` bytes, 38 modules) and binaries (`314,904` bytes) are bit-for-bit identical; `5/5` C11 golden exec + QBE exec (`hello jig`) + `5/5` stdio daemon requests |
| `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`56/56`, `0` failed) | Full runtime + trap parity across `zig`, `c11`, `qbe` |
| `python3 tools/diff_selfhost.py --phase=frontend` | PASS | `corpus=260`, `interface_summary=255/255`, `spec_lock=194/194`, `syntax_parity=3/3` |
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
- **Waves 17–20 (`v5.0` Concurrency, Ecosystem & Route B True Self-Hosting)**: Structured `thread_spawn` / linear `Channel(T)` / `Mutex(T)` / `Poller`, `jig fmt` / `jig doc` / `jig bench` / remote `jig pkg` / semantic LSP & MCP, and the **true self-hosted Jig compiler** (`selfhost/src/`, 38 transitive modules including `mod_graph.jig` and typed multi-module C11 backend `c11_{types,expr,multi}.jig`) with frozen Zig-host tag `v5.0-last-zig-host` (`be72e62`) and PATH-jailed true 3-stage fixed-point bootstrap (`stage2.c == stage3.c`, `stage2 == stage3`, `0` bridge files).

## CLI Commands

```bash
jig check             <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]]
jig verify            <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs[=<manifest>]] [--timeout-ms=<N>]
jig build             <file.jig> [-o <output>] [--backend=auto|qbe|c11|zig] [--opt=debug|safe|proven] [--target=<triple>] [--freestanding] [--dump-graph]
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

## Toolchains & Honest Engineering Boundaries

- **Verified toolchains**: Zig `0.13.0` (Stage 0 host), QBE `1.2`, Z3 `4.8.12`, GCC (`cc`), Python `3.11+`.
- **Zero-LLVM policy**: LLVM has been permanently retired; `zig build` has zero LLVM dependency and `--backend=llvm` deterministically emits `E_BACKEND_UNSUPPORTED`.
- **True self-hosting status (Route B)**: The former Stage-0 `build/selfhost_main.c` bridge has been permanently deleted (`0` references in `selfhost/src/`). Inside the zero-zig PATH jail, `jig-stage1` and `jig-stage2` natively load, topologically sort, type-lower, and emit fresh ISO C11 (`881,825` bytes across 38 modules) from `selfhost/src/main.jig` and compile bit-for-bit identical `build/jig-stage2 == build/jig-stage3` binaries (`314,904` bytes).
- **Self-hosted SMT verification boundary**: `selfhost/src/smt/vcgen.jig` uses quantifier-free `QF_NIA` SMT-LIB2 (`0` `forall`/`exists`) with struct-field flattening and `Bool`/`Int` sort inference, honestly failing (`ok: false`) whenever obligations remain unproved (currently `13/26` proved on `selfhost/src/types.jig`; full function-body WP and loop invariants are tracked as M-B4 Phase 2).
- **Reference Zig backend**: `src/codegen.zig` is retained in Stage 0 as a differential parity oracle (`--backends=zig,c11,qbe`) alongside the frozen `v5.0-last-zig-host` tag.
