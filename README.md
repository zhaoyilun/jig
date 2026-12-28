# Jig (`.jig`) — AI-Native Zero-GC Systems Language

Jig is a minimal, explicit, zero-GC systems programming language designed for AI-assisted programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), quantifier-free Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, unified `MonoTirModule` native backends (`zig`, `c11`, `qbe`), a persistent stdio JSON-RPC 2.0 agent daemon, LSP server, native test/fuzz runner, and package manifest/lockfile tooling (`jig.toml` / `jig.lock`).

## Live Verification Summary (v2.0 Complete)

| Verification Gate | Result | Notes |
| :--- | :--- | :--- |
| `zig build` (Debug) | PASS | Zero-LLVM default build (Zig `0.13.0`) |
| `zig build test --summary all` | PASS (`6/6` steps, `45/45` tests) | Zero memory leaks |
| `python3 tools/golden_runner.py` | PASS (`120/120`, `0` failed) | Includes soundness traps `S01`–`S25`, `S26`–`S30`, and native `test` E2E |
| `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`35/35`, `0` failed) | Includes `23_S26`, `24_S27`, live QBE ABI/aggregates/`Arena(T)` & 3 trap tests |
| `python3 tools/test_agent_daemon.py` | PASS (`10/10`) | `patch_impl -> check -> verify`: `163.26 ms` |
| `python3 tools/stress_daemon.py` | PASS (`5,000` cycles, `12.74 s`) | RSS drift `+0.04 MB`, p99 `1.83 ms`, `0` stray PIDs |
| `python3 tools/test_lsp.py` | PASS (`13/13`) | Clean shutdown (`rc=0`, `0` stray PIDs) |
| `python3 tools/test_resp_kv.py` | PASS (`4/4` checks) | `protocol` 51/51, `store` 19/19, `router` 10/10 Z3 proved; `c11`/`qbe`/`zig` match 7-line RESP golden |
| `stdlib` Z3 verify (`--forbid-unsafe --lock-specs`) | PASS (`98/98` Z3 proved, `0` refuted) | `byte_cursor` 23/23, `fixed_vec` 22/22, `ring_buf` 35/35, `arena_list` 18/18; `clock`/`fs`/`env` rejected under `--forbid-unsafe` |
| `python3 tools/bench_v1.py` | PASS | `c11`: `203.97 ms`, `zig`: `2204.37 ms` (`10.81x` speedup), `--dump-qbe`: `10.97 ms` |
| `S28` `jig test --fuzz=200 --json` | PASS (`RC=1`, caught bug) | Compiled native SplitMix64 harness catches nonlinear failure at `iter=13 (x=65535, seed=0x9e3779b97f4a7c15)` |
| `S29` `jig test --replay-ce=... --json` | PASS (`REPRODUCED` / `SPURIOUS_MODEL`) | Compiled native replay reproduces Z3 model (`RC=0`) and flags forged model (`RC=1`) |
| `S30` `jig pkg lock` + `<dep>/<mod>` | PASS | Cross-package `<dep>/<mod>` import + Merkle `jig.lock` enforcement (`E_PKG_LOCK_MISMATCH` on tampered `spec fn`) |

## Wave 6–8 Milestones

- **Wave 6 (Spec 09 — Unified `MonoTirModule` Backends & Shared `TypePool`)**:
  - `src/backend/c11.zig` migrated to `emitC11FromMono` with zero `codegen.zig`/`ast.zig`/`parser.zig` imports, cross-module shared `TypePool`, `inout` by-reference ABI, `!void` / aggregate optional layout parity, and full generational `Arena(T)` runtime helpers.
  - `src/backend/qbe.zig` typed `QbeVal` (`w`/`l`/`s`/`d`), aggregate `blit`/hidden `%sret` returns, bounds/overflow traps, and `Arena(T)` runtime helpers achieve **35/35** live parity with `zig` and `c11`.
  - `--backend=auto` prefers `qbe` (fallback `c11`).
- **Wave 7 (Spec 10 — Verified Containers, OS Runtime & Flagship)**:
  - Verified `stdlib/byte_cursor.jig` (23/23), `stdlib/fixed_vec.jig` (22/22), `stdlib/ring_buf.jig` (35/35), and generational doubly-linked `stdlib/arena_list.jig` (18/18) under Z3 (`--forbid-unsafe`).
  - Linked `runtime/jig_os.c` into native `c11` and `qbe` backends with real `extern "c"` `stdlib/{fs,clock,env}.jig` wrappers (`jig check` passes; `--forbid-unsafe` rejects FFI).
  - Verified 4-module `examples/resp_kv/` (`protocol` 51/51, `store` 19/19, `router` 10/10 Z3 proved, backed by generational `Arena(Entry)` / `Handle(Entry)`) with identical 7-line RESP execution across `c11`, `qbe`, and `zig`.
- **Wave 8 (Spec 11 — Native Compiled `jig test` & Package Workspace)**:
  - First-class `test "name" caps(...) { ... }` declarations and compiled native execution in `src/test_runner.zig` (`runTestsInFile`, SplitMix64 `runFuzzOnFile`, native `replayCounterexample`), wired into `jig test` (`--json`, `--fuzz=N`, `--replay-ce=...`), agent daemon `"jig/test"`, and LSP `"jig.runTests"`, while keeping `test` blocks excluded from `interface_hash`.
  - Unified `std/<mod>` and `<dep>/<mod>` import resolution in `src/loader.zig` + `src/pkg.zig` with automatic Merkle-hashed `jig.lock` verification (`E_PKG_MANIFEST_INVALID`, `E_PKG_LOCK_MISMATCH`) across `check`, `verify`, `build`, `run`, and `Session`.

## CLI Commands

```bash
jig check             <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>]
jig verify            <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>] [--timeout-ms=<N>]
jig build             <file.jig> [-o <output>] [--backend=auto|qbe|c11|zig] [--forbid-unsafe] [--lock-specs=<manifest>]
jig run               <file.jig> [--backend=auto|qbe|c11|zig] [--forbid-unsafe] [--lock-specs=<manifest>]
jig test              <file.jig> [--json] [--fuzz=N] [--seed=S] [--replay-ce=<diag.json>] [--filter=<pat>]
jig pkg lock|verify   [jig.toml] [jig.lock]
jig lock-specs        <file.jig> [-o <specs.lock.json>] [--format=json]
jig interface-summary <file.jig>
jig serve --agent
jig lsp
```

## Toolchains Verified & Honest Boundaries

- **Live toolchains in build environment**: Zig `0.13.0`, QBE `1.2` (`~/.local/bin/qbe`), Z3 `4.8.12`, GCC, Python `3.12`.
- **Honest boundary (`T24.3`)**: `llvm-18-dev`, `llvm-config`, `clang`, and `llc` are not installed in this environment. The optional `-Denable-llvm=true` gate in `src/backend/llvm.zig` remains cleanly gated with zero fake/mocked LLVM output, and default `zig build` has zero LLVM dependency.
- **Authorized lockfile updates (Spec 10)**: `stdlib/byte_cursor.lock.json` (7 specs), `stdlib/fixed_vec.lock.json` (8 specs), `stdlib/ring_buf.lock.json` (7 specs), `stdlib/arena_list.lock.json` (7 specs), and `examples/resp_kv/{protocol,store,router}.lock.json` match their verified `spec fn` contracts. No existing negative tests (`S01`–`S25`, `expect-error`, `verify-fail`) or `examples/frame_decoder.lock.json` were modified.

## v3.0 Verified Status (Waves 9–12, `b22774f..HEAD`)
- **Unit tests**: `48/48` passed (0 leaks) via `zig build test --summary all`
- **Golden & soundness suite**: `148/148` passed (`S01`–`S50`, including `S46` Liskov Z3, `S47` `with` exclusivity, `S48` linear leak, `S49` `traversal_budget`, and `S50` FNV-1a collision isolation)
- **3-backend differential parity (`zig`, `c11`, `qbe`)**: `45/45` passed (`0` failed), `c11` compiles `11.12x` faster than `zig` (`119.45 ms` vs `1328.41 ms`)
- **Verified stdlib (`--forbid-unsafe --lock-specs`, `0` refuted)**: `fixed_vec` (`26/26`), `ring_buf` (`35/35`), `wire` (`46/46`), `utf8` (`22/22`), `hash_map` (`5/5`), plus `clock`, `fs`, `env`, and linear `net` (all 4 rejected under `--forbid-unsafe`)
- **Runtime bundling & POSIX TCP**: `runtime/jig_os.c` embedded via `build_options` (runs `stdlib/clock.jig` from `/tmp`), `runtime/jig_ffi.h` slice ABI, live `AF_INET` TCP/poll `PING -> +PONG` verified with `0` stray PIDs
- **Daemon / LSP / MCP / Stress**: `test_agent_daemon.py` (`22.05 ms`), `test_lsp.py`, `test_mcp.py`, and `stress_daemon.py` (RSS drift `+0.04 MB`, `p99=0.62 ms`, `0` stray PIDs) all pass
- **LLVM-18 boundary**: `llvm-18-dev` / `llvm-config-18` is not installed in this environment; `-Denable-llvm=true` remains strictly gated with zero fake/mocked output.

## v5.0 Verified Self-Hosting & Three-Stage Bootstrap (Waves 13–20)
- **Zero-LLVM Native Compilation**: LLVM backend permanently retired (`--backend=llvm` emits `E_BACKEND_UNSUPPORTED`; `0` LLVM references in `build.zig` and `src/`). Native backends: `c11` (with borrow-driven C99 `restrict` and Z3 proof-guided `--opt=proven` check elision + per-module `.o` incremental cache) and `qbe` (x86_64, aarch64, riscv64, plus `wasm32-wasi` & `freestanding-c11` with `0` libc symbols).
- **Three-Stage PATH-Jailed Fixed-Point Bootstrap (`S71`, `S72`)**: `python3 tools/bootstrap_verify.py --backends=c11,qbe` builds `stage0 -> build/jig-stage1`, then engages a strict zero-`zig` PATH jail (renaming `zig-out/` away) to build `build/jig-stage2` and `build/jig-stage3` with bit-for-bit identical output (`cmp -s build/jig-stage2 build/jig-stage3` exit `0`, SHA-256 `a165f529b4699107cb66fb22384a38a4f764570ef0157d75b18fe0b8f666c5e6`).
- **Self-Hosted Core Verification (`S70`, `S73`)**: Zero quantifiers (`forall`/`exists`) in both `src/smt/vcgen.zig` and `selfhost/src/smt/`; `./build/jig-stage2 verify --forbid-unsafe --lock-specs` verifies `selfhost/src/{types,borrow_check,spec_lock}.jig` with `0` refuted.
- **Full Regression & Ecosystem Gates**:
  - `zig build test --summary all`: `55/55` passed (0 leaks)
  - `python3 tools/golden_runner.py`: `185/185` passed (`S01`–`S74`, 0 failed)
  - `python3 tools/diff_backends.py --backends=zig,c11,qbe`: `56/56` passed (0 failed)
  - `python3 tools/diff_selfhost.py`: `frontend` (`260` corpus, `255/255` `interface-summary`, `194/194` `spec_lock`, `3/3` syntax parity) & `middle` (`65/65` `expect-error`, `52/52` `--dump-mono`) 100% PASS
  - `python3 tools/test_resp_kv.py`: `8/8` passed (64-client concurrent Poller server: `50,000` pipelined reqs in `0.087s`, `572,915 req/s`, `0` errors, `0` FD leaks)
  - `python3 tools/test_c_interop.py`: `4/4` passed (`translate-c` zlib, `jig.toml` `[build]`, static/shared `.a`/`.so`/`.h`, `asm volatile`)
  - `python3 tools/test_cross_targets.py`: ALL PASSED (8 cross-target checks + `S63` 10-module incremental `.o` cache: `recompiled_units=1`, `cache_hits=9`)
  - `python3 tools/test_wave18_ecosystem.py`: `5/5` passed (`fmt` 41/41, `doc` 28 offline HTML pages + `llms.txt`, `bench`, `LSP` p99=`0.37ms`, `MCP`)
  - `python3 tools/stress_daemon.py` (`S74`): `5,000` cycles, RSS drift `+0.05 MB` (`<5.0 MB`), p99 `0.54 ms` (`<50.0 ms`), `0` stray PIDs
- **Frozen Zig-Host Tag**: `v5.0-last-zig-host` tagged at `be72e62`.
