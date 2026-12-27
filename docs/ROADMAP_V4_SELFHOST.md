# Jig v4.0–v5.0 Master Roadmap — Waves 13–19 (`M37–M50`): Zero-LLVM Proof-Directed Systems Toolchain & Pure `--forbid-unsafe` Self-Hosting

This master roadmap continues directly from [docs/ROADMAP_V3.md](ROADMAP_V3.md) (`M29–M36`, `f9265ac`), records completion of **Waves 13–15 (`M37–M42`, `S51–S60`) at `4c6d624`**, and **realigns Waves 16–19 (`M43–M50`, `S61–S72`)** back to Jig's original founding identity: **AI-native, locally decidable, minimal-TCB, zero-LLVM, proof-directed systems programming**.

When `M50` closes, Jig satisfies all five **Endgame Completion Criteria**:
1. **Minimal-TCB Proof-Directed Dual Backends (`C11` + `QBE`, Zero LLVM)**: `src/backend/llvm.zig` is retired in `M43`; no heavy C++ `libLLVM` dependency exists anywhere. `c11.zig` emits borrow-driven C99 `restrict` pointers + Z3 proof-guided check elision (`--opt=proven`) so GCC/Clang `-O3` deliver native peak performance for free, while `qbe.zig` provides `< 15 ms` native inner-loop compilation.
2. **Quarantined Systems & C Ecosystem Interop**: Wave 15 raw pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`), `extern`/`packed struct`, `volatile`/`asm`, `jig translate-c`, `.a`/`.so`/`.h` emission, and optional `--link-zig` remain available at thin OS/C boundaries — strictly walled off from safe core modules via **Iron Law #8 (`--forbid-unsafe` Safe-Core Firewall)**.
3. **Share-Nothing FCIS Concurrency & AI-First Tooling**: Single-threaded non-blocking `Poller` (`epoll`/`kqueue`/`poll`) + subprocess isolation (`stdlib/process.jig`) drive concurrent I/O (`examples/resp_kv/` v4.0 at 64 clients / 50k requests) with zero locks, zero data races, and zero Concurrent Separation Logic. Offline `--frozen-lockfile`/`vendor`, idempotent `jig fmt`, token-minimal `jig doc --llms-txt`, and semantic LSP/MCP complete the AI-native workflow.
4. **Zero-Quantifier Formal Verification Preservation**: Every safe feature stays inside decidable `QF_AUFLIA` / `QF_ABV`. Neither `src/smt/vcgen.zig` nor `selfhost/src/smt/` contains `forall`/`exists`. All historical traps `S01`–`S60` and new traps `S61`–`S72` pass 100%.
5. **100% `--forbid-unsafe` Three-Stage Fixed-Point Self-Hosting**: Pure safe `.jig` compiler in `selfhost/` (zero raw pointers, zero `unsafe` blocks in core passes, zero `llvm.zig`, core `types`/`borrow_check`/`spec_lock` verified by Z3) builds itself in a PATH-jailed sandbox without `zig` or `zig-out/`, achieving `sha256(build/jig-stage2) == sha256(build/jig-stage3)` and retiring `src/codegen.zig`.

---

## 1. Verified Wave 15 Baseline Sign-Off (`4c6d624`) & Architectural Course Correction

### 1.1 Completed Milestones Since `f9265ac`
| Commit | Scope | Key Verified Deliverables |
| :--- | :--- | :--- |
| `f9ca6e1` / `df8b2a0` | `examples/jig_pi/` v0.1 + `--link-zig` | Pure `--forbid-unsafe --lock-specs` agent core (`327/327` VCs proved, `0` refuted, `50` proven bounds across `state` 41, `edit_core` 70, `trunc_core` 45, `jsonl_core` 24, `protocol` 147) bridged cleanly to Zig 0.13 TLS/SSE HTTP via `pi_bridge.zig` |
| `cf28c3e` | **Wave 13 (`M37–M38`)** | `Allocator` interface (`SysAlloc`, `FixedBufAlloc`, `BumpAlloc`), linear `Vec(T)`/`ByteBuf`/`DynMap(K, V)` with `QF_AUFLIA` ghost capacity, fuel-bounded `comptime`, `@cfg`, bit builtins, workspace-jailed `@embedFile`, traps `S51–S54` |
| `eda0f75` | **Wave 14 (`M39–M40`)** | `CapBit.io_proc`, streaming linear `fs`/`process`/`args`/`env` (`tools/test_cli_pipeline.py`, `0` FD/ASan/LSan/UBSan leaks), Z3-verified `--forbid-unsafe --lock-specs` pure stdlib: `fmt` (`107/107`), `str` (`64/64`), `sort` (`106/106`), `json` (`265/265`), `sha256` (`183/183`, NIST parity across `zig`/`c11`/`qbe`), traps `S55–S56` |
| `4c6d624` | **Wave 15 (`M41–M42`)** | `unsafe`-fenced raw pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`), `extern struct`/`extern union`/`align(N)`/`@offsetOf`, `packed struct(UInt)` (`QF_BV`), `volatile`/`@bitCast`/`asm volatile`, `src/c_translate.zig` (`jig translate-c`), `jig.toml` `[build]`, `--emit=exe|static-lib|shared-lib|obj|c-header`, `tools/test_c_interop.py` (zero-hand-edit `/usr/include/zlib.h` + `libz` round-trip, mixed C build, external C calling `.a`/`.so` via generated `.h`), traps `S57–S60` |

### 1.2 Architectural Course Correction (Why We Pruned the Original Wave 16–20 Draft)
After Wave 15 completed, auditing the original Zig-parity draft (`0e559e3`) against Jig's founding pillars revealed four scope deviations that are **intentionally corrected** here:

| Cut / Realigned Item | Why It Deviated from Jig's Mission | Realigned Minimal-TCB Replacement |
| :--- | :--- | :--- |
| **`LLVM-18+` C++ backend** (old `M43`, selfhost `T51.4`) | Adds tens of millions of LOC C++ dependency, slows builds, couples compiler to fragile versioned C APIs, and forces `unsafe_ffi` bindings inside `selfhost/` | **Delete `src/backend/llvm.zig`**. Ship **Proof-Directed C11** (borrow-driven `restrict` + GCC/Clang `-O3`) and **Z3 Proof-Guided Check Elision** (`--opt=proven`) across `c11.zig` and `qbe.zig` (`M43`) |
| **Shared-memory threads, `Mutex` & `@atomic*`** (old `M45`) | Largest source of non-deterministic AI bugs; threatens local single-threaded SMT soundness | **Share-nothing FCIS concurrency**: single-threaded non-blocking `Poller` (`epoll`/`kqueue`/`poll`) for I/O + OS subprocesses (`stdlib/process.jig`) for CPU parallelism (`M45`) |
| **Network Git/HTTPS fetcher & static HTML doc site** (old `M47`) | Expands supply-chain attack surface and wastes effort on web UI boilerplate instead of AI ergonomics | **Offline reproducible vendoring** (`jig pkg vendor` + `--frozen-lockfile`) and **token-minimal `jig doc --llms-txt`** stripped contract digests (`M46`) |
| **LLVM-coupled self-hosting** (old `M49–M52`) | Prevented `selfhost/` from staying pure safe `.jig` | **100% `--forbid-unsafe` pure `.jig` `selfhost/`** (`M47–M50`) targeting only `C11` and `QBE`, achieving a zero-C++, zero-Zig fixed-point bootstrap (`stage2 == stage3`) |

---

## 2. Dependency DAG (Waves 13–19, `M37–M50`)

```mermaid
flowchart LR
    DONE["Waves 13–15 COMPLETED (4c6d624)\nM37–M42 | S51–S60 | jig-pi v0.1"]

    subgraph W16["Wave 16 — Proof-Directed Codegen & Cache"]
        M43["M43: Retire llvm.zig,\nBorrow restrict & Z3 Check\nElision (--opt=proven)"]
        M44["M44: Per-Module .o Cache\n& Zero-LLVM Cross-Targets"]
        M43 --> M44
    end

    subgraph W17["Wave 17 — FCIS Async I/O & AI Tooling"]
        M45["M45: Share-Nothing Poller\n(epoll/kqueue), IPv6/UDP/Unix\n& resp_kv v4.0"]
        M46["M46: jig fmt, doc --llms-txt,\n--frozen-lockfile/vendor\n& Semantic LSP/MCP"]
        M45 --> M46
    end

    subgraph W18["Wave 18 — Pure Selfhost Frontend & Midend"]
        M47["M47: selfhost/ Lexer,\nArena AST, Parser,\nSummary & Spec-Lock"]
        M48["M48: Z3-Verified Types,\nSema, TIR, Borrow &\nDeterministic Mono"]
        M47 --> M48
    end

    subgraph W19["Wave 19 — Pure Selfhost Backend & Bootstrap"]
        M49["M49: Selfhost VCGen,\nZ3Pipe & Dual C11/QBE\n+ obj_cache"]
        M50["M50: --forbid-unsafe Audit,\nstage2==stage3 Jail &\nRetire src/codegen.zig"]
        M49 --> M50
    end

    DONE --> M43
    M44 --> M45
    M44 --> M47
    M46 --> M49
    M48 --> M49
```

---

## 3. Milestone Cards (`M37–M50`)

### Completed Milestones (`M37–M42`, Signed Off at `4c6d624`)
- **`M37` [COMPLETED — `cf28c3e`]**: Pluggable `Allocator`, linear `Vec(T)`/`ByteBuf`/`DynMap(K, V)`, `QF_AUFLIA` ghost-capacity SMT, traps `S51–S52`.
- **`M38` [COMPLETED — `cf28c3e`]**: Fuel-bounded pure `comptime`, `@cfg`, bit builtins, workspace-jailed `@embedFile`, traps `S53–S54`.
- **`M39` [COMPLETED — `eda0f75`]**: `CapBit.io_proc`, streaming linear `fs`/`process`/`args`/`env`, CLI pipeline E2E (`0` FD/ASan leaks), traps `S55–S56`.
- **`M40` [COMPLETED — `eda0f75`]**: Z3-verified `--forbid-unsafe --lock-specs` `fmt` (`107/107`), `str` (`64/64`), `sort` (`106/106`), `json` (`265/265`), `sha256` (`183/183`).
- **`M41` [COMPLETED — `4c6d624`]**: `unsafe`-fenced raw pointers, `extern struct`/`extern union`/`align(N)`/`@offsetOf`, `packed struct(UInt)` (`QF_BV`), `volatile`/`@bitCast`/`asm volatile`, traps `S57–S60`.
- **`M42` [COMPLETED — `4c6d624`]**: `jig translate-c`, `jig.toml` `[build]` mixed C compilation, `--link-zig` bridge (`examples/jig_pi/`), `--emit=exe|static-lib|shared-lib|obj|c-header`, `tools/test_c_interop.py`.

---

### Active Milestones (`M43–M50`, Waves 16–19)

#### M43 — Retire `llvm.zig` & Deliver Proof-Directed Codegen (`restrict` + Z3 Check Elision)
- **Goal**: Remove the unused LLVM C++ stub completely and convert Jig's borrow & Z3 proofs directly into zero-overhead native code across `c11.zig` and `qbe.zig`.
- **Dependencies**: `4c6d624` (Wave 15).
- **Core Files**: delete `src/backend/llvm.zig`; update `build.zig`, `src/main.zig`, `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/tir_lower.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `tools/diff_backends.py`, `tools/bench_proof_elision.py` *(new)*.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md](specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md) §3.
- **Key Deliverables**:
  - Delete `src/backend/llvm.zig`, remove `-Denable-llvm` from `build.zig`, and emit clear `E_BACKEND_UNSUPPORTED` on `--backend=llvm`.
  - Borrow-driven C99 `restrict` emission in `c11.zig` on exclusive `inout` pointers and non-aliasing `[]T` slice buffers (never on raw pointers or `unsafe` functions).
  - `ProvedSiteSet` plumbed from `vcgen.zig` through `mono.zig` to `c11.zig` and `qbe.zig` behind `--opt=debug|safe|proven` (strict session gate: `0` refuted, `0` unknown/timeout, `0` vacuous, valid `spec-lock`, zero `unsafe` in function; unproved sites always retain runtime traps).
  - JSON build telemetry: `elided_bounds_checks`, `elided_overflow_checks`, `elided_div_checks`, `retained_checks`, `proved_restrict_params`.
- **Exit Criteria**: Traps `S61` (unverified site still traps under `--opt=proven`) and `S62` (`restrict` emission + parity across `zig`, `c11 --opt=safe|proven`, `qbe --opt=safe|proven`) pass; `! rg -n "enable-llvm|llvm_backend|backend/llvm" build.zig src/` returns `0`.

#### M44 — Per-Module `.o` Incremental Cache & Zero-LLVM Cross-Compilation
- **Goal**: Keep large workspace rebuilds sub-second via per-module object caching and produce genuine multi-architecture/WASI binaries using C11/QBE without LLVM C++ linkage.
- **Dependencies**: M43.
- **Core Files**: `src/driver/obj_cache.zig` *(new)*, `src/types.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/main.zig`, `tools/test_cross_targets.py` *(new)*.
- **Spec**: [docs/specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md](specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md) §4.
- **Key Deliverables**:
  - `.jig-cache/obj/<target>-<backend>-<opt>/<ab>/<sha256>.o` keyed on canonical unit Mono IR + target + backend + opt + debug + embedded asset hashes.
  - `TargetSpec` 32/64-bit pointer & `usize` layout parameterization (`wasm32-wasi` = 32-bit, Linux targets = 64-bit).
  - Real cross-linker invocation (`x86_64-linux`, `aarch64-linux`, `riscv64-linux`, `wasm32-wasi`, `freestanding-c11`).
- **Exit Criteria**: Trap `S63` passes (editing 1 leaf `impl fn` in a 10-module workspace yields `recompiled_units == 1`); `tools/test_cross_targets.py` validates genuine ELF/Wasm headers via `readelf -h`/`file` and `nm` (`0` libc symbols on `freestanding`).

#### M45 — Share-Nothing FCIS `Poller` Reactor, IPv6/UDP/Unix & Concurrent `resp_kv` v4.0
- **Goal**: Enable high-concurrency lock-free event-driven networking without introducing shared-memory data races, `Mutex`, or `@atomic*` hazards.
- **Dependencies**: M44.
- **Core Files**: `runtime/jig_os.c`, `stdlib/aio.jig` *(new)*, `stdlib/net.jig`, `examples/resp_kv/{store,server,main}.jig`, `tools/test_resp_kv.py`.
- **Spec**: [docs/specs/18_fcis_async_io_and_ai_native_tooling.md](specs/18_fcis_async_io_and_ai_native_tooling.md) §1.
- **Key Deliverables**:
  - Linux `epoll` / macOS `kqueue` / POSIX `poll` fallback wrapped in `linear struct Poller` (`stdlib/aio.jig`).
  - `O_NONBLOCK`, dual-stack IPv6 TCP, `UdpSocket`, and `AF_UNIX` listeners/streams in `stdlib/net.jig`.
  - Event-driven `examples/resp_kv/` v4.0 (`Poller` + `Arena(ClientConn)` + resizing `DynMap(ByteBuf, ByteBuf)` with Z3-verified `protocol`/`store`/`router`).
- **Exit Criteria**: Traps `S64` (`E_UNCONSUMED_LINEAR_VALUE` on dropped `Poller`) and `S65` (64 concurrent pipelined TCP clients, 50,000 requests, `0` errors, `0` leaked FDs/PIDs, `> 50,000 req/s`) pass.

#### M46 — AI-First Minimal Tooling (`jig fmt`, `jig doc --llms-txt`, Offline Vendoring & Semantic LSP/MCP)
- **Goal**: Ship the exact minimal developer and agent tooling that amplifies LLM coding accuracy without web/network bloat.
- **Dependencies**: M45.
- **Core Files**: `src/fmt.zig` *(new)*, `src/docgen.zig` *(new)*, `src/pkg.zig`, `src/lsp/server.zig`, `src/mcp/server.zig`, `src/driver/session.zig`, `src/main.zig`, `tools/test_lsp.py`, `tools/test_mcp.py`.
- **Spec**: [docs/specs/18_fcis_async_io_and_ai_native_tooling.md](specs/18_fcis_async_io_and_ai_native_tooling.md) §2.
- **Key Deliverables**:
  - Comment-preserving idempotent `jig fmt [--check]` (`fmt(fmt(s)) == fmt(s)`, unchanged `interface_hash`).
  - Token-minimal `jig doc [--llms-txt] [-o <file>]` stripping all `impl fn` bodies.
  - Offline reproducible `jig pkg verify --frozen-lockfile` and `jig pkg vendor [out_dir]` (zero network fetchers).
  - Semantic LSP (`completion`, `references`, lock-guarded `rename`) and MCP (`jig_find_references`, `jig_rename_symbol`).
- **Exit Criteria**: Trap `S66` (`E_PKG_LOCK_MISMATCH` under `--frozen-lockfile` on tampered vendored spec) passes; double `jig fmt` is clean; extended `test_lsp.py`/`test_mcp.py` pass with `< 15 ms` p99 completion latency.

#### M47 — Pure `--forbid-unsafe` Self-Hosted Frontend (`selfhost/`) & Bit-Exact Parity
- **Goal**: Rewrite the entire Jig frontend in zero-GC, `--forbid-unsafe` `.jig` (`Arena`/`Handle` AST + `Vec`) and prove byte-exact SHA-256 parity with `stage0`.
- **Dependencies**: M44.
- **Core Files**: `selfhost/jig.toml` *(new)*, `selfhost/src/{diag,lexer,ast,parser,loader,pkg,interface_summary,spec_lock}.jig` *(new)*, `tools/diff_selfhost.py` *(new)*.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §1.
- **Key Deliverables**:
  - Zero-copy lexer, `AstArena` with `Handle(...)` indices and `SliceSpan` offsets, full v4 parser, DFS loader, offline `pkg`, and `std/sha256`-backed `interface_summary` + `spec_lock`.
- **Exit Criteria**: Trap `S67` passes; `tools/diff_selfhost.py --phase=frontend` matches `stage0` `interface_hash` and `spec_lock` SHA-256 byte-for-byte across 220+ `.jig` files (including `examples/jig_pi/`).

#### M48 — Z3-Verified Self-Hosted Middle-End & Deterministic IR Lowering
- **Goal**: Rewrite `types`, `comptime_eval`, `sema`, `tir`, `tir_lower`, `borrow_check`, `contract_instr`, and deterministic insertion-ordered `mono` in safe `.jig`, formally proving core soundness passes with Z3.
- **Dependencies**: M47.
- **Core Files**: `selfhost/src/{types,comptime_eval,sema,tir,tir_lower,borrow_check,contract_instr,mono}.jig` *(new)* + core `*.lock.json`.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §2.
- **Key Deliverables**:
  - Z3-proved `CapSet`/`TypePool` (`types.jig`), `classifyPlaceOverlap`/`checkSinkLinearity` (`borrow_check.jig`), and tamper check (`spec_lock.jig`).
  - Strictly deterministic insertion-ordered emission (zero hash randomness, zero timestamps).
- **Exit Criteria**: Trap `S68` passes (`0` refuted on all 3 compiler core modules under `--forbid-unsafe --lock-specs`); `diff_selfhost.py --phase=middle` achieves 100% error-code, span, and `--dump-mono` parity.

#### M49 — Self-Hosted Quantifier-Free VCGen & Dual Proof-Directed `C11`/`QBE` Backends
- **Goal**: Complete the pure `.jig` verification engine (`vcgen`, `tir_bridge`, `z3_pipe`, `model_parser`, `triage`) and Proof-Directed `C11`/`QBE` backends + `.o` cache (zero `llvm.zig`).
- **Dependencies**: M46, M48.
- **Core Files**: `selfhost/src/smt/{vcgen,tir_bridge,z3_pipe,model_parser,triage}.jig` *(new)*, `selfhost/src/backend/{c11,qbe,obj_cache}.jig` *(new)*.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §3.
- **Key Deliverables**:
  - `Arena(SymNode)` quantifier-free VCGen emitting `ProvedSiteSet`, persistent `ChildProcess` Z3 session, VC cache, ExVerus BMC triage, Proof-Directed `c11.jig` (`restrict` + `--opt=proven`), `qbe.jig`, and `obj_cache.jig`.
- **Exit Criteria**: Trap `S71` passes (`! rg -n "forall|exists" selfhost/src/smt/` returns `0`); self-hosted compiler passes `verify-pass`, `verify-fail`, `stdlib` Z3 verify, and `diff_backends.py --backends=c11,qbe` (`--opt=safe` & `--opt=proven`).

#### M50 — `--forbid-unsafe` Audit, Three-Stage Fixed-Point Bootstrap & Retirement of `src/codegen.zig`
- **Goal**: Complete the Endgame — migrate CLI/daemons, prove zero `unsafe` in compiler core, pass PATH-jailed `stage1 -> stage2 == stage3` across `qbe` and `c11`, and retire `src/codegen.zig`.
- **Dependencies**: M49.
- **Core Files**: `selfhost/src/{test_runner,fmt,docgen,c_translate,session,main}.jig` *(new)*, `selfhost/src/{agent,lsp,mcp}/server.jig` *(new)*, `tools/bootstrap_verify.py` *(new)*, retire `src/codegen.zig`, update `README.md`.
- **Spec**: [docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md](specs/19_verified_self_hosting_compiler_and_bootstrap.md) §4.
- **Key Deliverables**:
  - Full CLI & daemon parity under `jig-stage2` (`stress_daemon.py` 5,000 cycles, RSS `< 5 MB`, `p99 < 10 ms`, `0` zombies).
  - PATH-jailed `tools/bootstrap_verify.py --backends=qbe,c11` proving `sha256(build/jig-stage2) == sha256(build/jig-stage3)`.
  - Tag `v5.0-last-zig-host`, delete legacy `src/codegen.zig`, promote `build/jig-stage2`, update `README.md`.
- **Exit Criteria**: Traps `S69`, `S70`, `S72` pass; Endgame Master Gate in [WAVE13_19_EXECUTION_PLAYBOOK.md](playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md) §7.4 exits `0`.

---

## 4. Minimal-TCB Risk Register & Anti-Fake Rules

All eight **Iron Laws** from [AGENTS.md](../AGENTS.md) §4 remain mandatory across Waves 16–19:

| Risk | Severity | Milestones | Mandatory Mitigation / Ban |
| :--- | :--- | :--- | :--- |
| Re-introducing `LLVM` C++ dependency or `unsafe_ffi` compiler bindings | High | M43, M49–M50 | `! rg -n "enable-llvm\|llvm_backend\|backend/llvm" build.zig src/ selfhost/` must return **0 matches**. |
| Unsound check elision under `--opt=proven` | Critical | M43, M49 | Elide **only** sites explicitly proved `unsat` in current session `ProvedSiteSet` with `0` refuted/vacuous/timeout and valid `spec_lock` (`S61`). |
| Unsafe raw pointers creeping into `stdlib/` or `selfhost/` core | Critical | All | Iron Law #8: `jig check --forbid-unsafe` must pass on all pure `stdlib/`, flagship cores, and `selfhost/src/` core (`S69`). |
| Re-introducing `forall`/`exists` in VCGen | Critical | M43, M49 | `! rg -n "forall\|exists" src/smt/vcgen.zig selfhost/src/smt/` must return **0 matches** (`S71`). |
| Fake cross-compilation (host ELF with target define) | Critical | M44 | Validate `readelf -h` / `file` / `nm` (`0` libc symbols on `freestanding`). |
| Non-deterministic HashMap order or timestamps breaking `stage2 == stage3` | High | M48–M50 | Fixed FNV-1a seed + insertion-ordered `Vec` iteration + zero timestamps (`S70`). |
| Self-hosted compiler secretly invoking `stage0` (`zig-out/bin/jig`) | Critical | M49–M50 | `bootstrap_verify.py` strips `zig` from `PATH` and hides `zig-out/` before running `jig-stage1`/`jig-stage2` (`S70`). |
| Weakening historical traps (`S01`–`S60`) or `.lock.json` | Critical | All | Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S60*`, or existing locked manifests. |
