# Jig (`.jig`) — AI-Native Zero-GC Systems Language

Jig is a minimal, explicit, zero-GC systems programming language designed for AI-assisted programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), quantifier-free Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, unified `MonoTirModule` native backends (`zig`, `c11`, `qbe`), a persistent stdio JSON-RPC 2.0 agent daemon, LSP server, native test/fuzz runner, and package manifest/lockfile tooling (`jig.toml` / `jig.lock`).

## Live Verification Summary (v2.0 Rework Complete)

| Verification Gate | Result | Notes |
| :--- | :--- | :--- |
| `zig build` (Debug) | PASS (`10.18 s`) | Zero-LLVM default build (Zig `0.13.0`) |
| `zig build test --summary all` | PASS (`6/6` steps, `45/45` tests, `706 ms`) | Zero memory leaks |
| `python3 tools/golden_runner.py` | PASS (`114/114`, `0` failed, `4.83 s`) | Includes soundness traps `S01`–`S25` |
| `python3 tools/diff_backends.py --backends=zig,c11,qbe` | PASS (`33/33`, `0` failed, `56.20 s`) | Includes live QBE ABI/aggregates & 3 trap tests |
| `python3 tools/test_agent_daemon.py` | PASS (`10/10`, `0.34 s`) | `patch_impl -> check -> verify`: `95.55 ms` |
| `python3 tools/stress_daemon.py` | PASS (`5,000` cycles, `6.24 s`) | RSS drift `+0.04 MB`, p99 `0.78 ms`, `0` stray PIDs |
| `python3 tools/test_lsp.py` | PASS (`13/13`, `0.15 s`) | Clean shutdown (`rc=0`, `0` stray PIDs) |
| `python3 tools/test_resp_kv.py` | PASS (`4/4` checks, `2.43 s`) | `protocol` 16/16, `store` 13/13, `router` 13/13, `c11`/`zig` match golden; `qbe` verified live |
| `python3 tools/bench_v1.py` | PASS (`1.78 s`) | `c11`: `98.41 ms`, `zig`: `1638.42 ms` (`16.65x` speedup), `--dump-qbe`: `7.79 ms` |
| `S28` `jig test --fuzz=200 --json` | PASS (`RC=1`, caught bug) | Nonlinear overflow at `x=-9223372036854775808 (iter=3, seed=0x9e3779b97f4a7c15)` |
| `S29` `jig test --replay-ce=... --json` | PASS (`RC=0`, `REPRODUCED`) | Z3 diagnostic counterexample model replay |
| `S30` `jig pkg lock` / `jig pkg verify` | PASS | `impl`-only edit passes (`RC=0`); tampered `spec fn` rejected (`E_PKG_LOCK_MISMATCH`, `RC=1`) |

## Wave 6–8 Milestones

- **Wave 6 (Spec 09 — Unified `MonoTirModule` Backends)**:
  - `src/backend/c11.zig` migrated to `emitC11FromMono` with zero `codegen.zig`/`ast.zig`/`parser.zig` imports.
  - `src/backend/qbe.zig` typed `QbeVal` (`w`/`l`/`s`/`d`), aggregate `blit`/hidden `%sret` returns, bounds/overflow traps, and `Arena(T)` runtime helpers achieve **33/33** live parity with `zig` and `c11`.
  - `--backend=auto` prefers `qbe` (fallback `c11`).
- **Wave 7 (Spec 10 — Verified Containers, OS Runtime & Flagship)**:
  - Upgraded `stdlib/byte_cursor.jig` (`SliceSpan`, `cursor_peek_u8`, `cursor_read_u16_be`, `cursor_find_crlf`), `stdlib/fixed_vec.jig` (`FixedVec16`), `stdlib/ring_buf.jig` (`RingBuf16`), and `stdlib/arena_list.jig` (`ArenaList`).
  - Linked `runtime/jig_os.c` into native `c11` and `qbe` backends; `--forbid-unsafe` rejects FFI in `stdlib/{fs,clock,env}.jig`.
  - Verified 4-module `examples/resp_kv/` across Z3 and `zig`/`c11`/`qbe`.
- **Wave 8 (Spec 11 — `jig test`, LSP/Agent & Package Workspace)**:
  - Added `src/test_runner.zig` (`SplitMix64` deterministic fuzzing, counterexample replay, `test` block discovery excluded from `interface_hash`), wired `jig test` CLI (`--json`, `--fuzz=N`, `--replay-ce=...`), agent daemon `"jig/test"`, and LSP `"jig.runTests"`.
  - Wired `src/pkg.zig` into `jig pkg lock` and `jig pkg verify` with Merkle-hashed `jig.lock` enforcement (`E_PKG_LOCK_MISMATCH`).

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

- **Live toolchains in build environment**: Zig `0.13.0`, QBE (`~/.local/bin/qbe`), Z3 `4.8.12`, GCC `12.2.0`, Python `3.11.2`.
- **Honest boundary (`T24.3`)**: `llvm-18-dev`, `llvm-config`, `clang`, and `llc` are not installed in this environment (only runtime `libllvm15:amd64`). The optional `-Denable-llvm=true` gate remains stubbed/honest with zero fake/mocked LLVM output, and default `zig build` has zero LLVM dependency.
- **Authorized lockfile updates (Spec 10)**: `stdlib/byte_cursor.lock.json` (7 specs), `stdlib/fixed_vec.lock.json` (8 specs), `stdlib/ring_buf.lock.json` (7 specs), and `stdlib/arena_list.lock.json` (4 specs) were regenerated for the Spec 10 container API upgrades. No existing negative tests or golden `.lock.json` manifests were weakened.
