# Neon & Helium Execution Playbook — Waves 13–19 (`M37–M50`, Zero-LLVM Minimal-TCB Self-Hosting)

This playbook tracks the **completed Waves 13–15 (`M37–M42`, `S51–S60`) signed off at `4c6d624`** and specifies the **active Waves 16–19 (`M43–M50`)**: **32 atomic tickets (`T43.1`–`T50.4`)**, **12 new adversarial & anti-fake traps (`S61`–`S72`)**, **4 copy-paste kick-off prompts**, and **strict wave-by-wave acceptance gates** leading to a **100% `--forbid-unsafe`, zero-LLVM three-stage self-hosting compiler**.

Read [AGENTS.md](../../AGENTS.md), [docs/ROADMAP_V4_SELFHOST.md](../ROADMAP_V4_SELFHOST.md), and Specs `16`–`19` before executing any ticket.

---

## 1. Copy-Paste Wave Kick-Off Prompts (Active Waves 16–19)

### Wave 16 Kick-Off Prompt (`M43–M44`: Retire LLVM, Proof-Directed `C11`/`QBE`, `.o` Cache & Zero-LLVM Cross-Targets)
> Execute **Wave 16 (`T43.1`–`T44.4`)** from `docs/playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md` following `docs/specs/17_low_level_systems_c_interop_and_proof_directed_codegen.md` §3–§4 strictly.
>
> Baseline is `origin/master` (Wave 15 `4c6d624`, Waves 13–15 `S51–S60` complete). Run baseline gates first (`zig build && zig build test --summary all && python3 tools/golden_runner.py && python3 tools/diff_backends.py --backends=zig,c11,qbe`), then execute one ticket at a time in order:
> 1. **Retire `LLVM` completely (`T43.1`)**: Delete `src/backend/llvm.zig`, remove `-Denable-llvm` and `linkSystemLibrary("LLVM")` from `build.zig`, remove `llvm_backend` branches from `src/main.zig` (emit `E_BACKEND_UNSUPPORTED` hinting `qbe` or `c11 --opt=proven`).
> 2. **Borrow-Driven C99 `restrict` (`T43.2`)**: Emit `restrict` in `src/backend/c11.zig` on exclusive `inout` pointers and non-aliasing `[]T` slice buffers proven disjoint by `src/borrow_check.zig` (never on raw pointers or `unsafe` functions).
> 3. **Z3 Proof-Guided Check Elision (`T43.3`)**: Thread `ProvedSiteSet` from `vcgen.zig` through `mono.zig` into `c11.zig` and `qbe.zig` behind `--opt=debug|safe|proven` (elide **only** sites proved `unsat` in the current session when `0` refuted, `0` unknown/timeout, `0` vacuous, valid `spec_lock`, and zero `unsafe` in the function; unproved sites MUST still trap — `S61`, `S62`). Emit `elided_bounds_checks`, `elided_overflow_checks`, `elided_div_checks`, `retained_checks`, `proved_restrict_params` JSON stats and add `tools/bench_proof_elision.py`.
> 4. **Per-Module `.o` Cache & Zero-LLVM Cross-Targets (`T44.1`–`T44.4`)**: Implement `src/driver/obj_cache.zig` (`.jig-cache/obj/<target>-<backend>-<opt>/<ab>/<sha256>.o`, `S63` `recompiled_units == 1`), parameterize `TargetSpec` 32/64-bit layout in `types.zig`/`mono.zig`, wire real cross-linking (`x86_64-linux`, `aarch64-linux`, `riscv64-linux`, `wasm32-wasi`, `freestanding-c11`), and add `tools/test_cross_targets.py` checking real headers with `readelf -h`/`file`/`nm`.
>
> **Non-negotiable rules**: Zero `llvm` references left in `build.zig`/`src/`. Zero `forall`/`exists` in `src/smt/vcgen.zig`. Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S60*`, or existing locked `.lock.json`. Never weaken a check to fake elision speedups. Never fake cross-compilation with host-only preprocessor macros.
>
> Stop at the end of Wave 16 and report exact outputs of all Wave 16 acceptance commands in §7.1, plus `S61`–`S63` results and `git log -n 1`.

### Wave 17 Kick-Off Prompt (`M45–M46`: Share-Nothing FCIS `Poller`, `resp_kv` v4.0 & AI-First Minimal Tooling)
> Execute **Wave 17 (`T45.1`–`T46.4`)** from `docs/playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md` following `docs/specs/18_fcis_async_io_and_ai_native_tooling.md` strictly.
>
> Implement one ticket at a time:
> 1. Extend `runtime/jig_os.c` with Linux `epoll` / macOS `kqueue` / POSIX `poll` fallback, `O_NONBLOCK`, dual-stack IPv6 TCP, `UdpSocket`, and `AF_UNIX`. Wrap in `stdlib/aio.jig` (`pub linear struct Poller`, `S64`) and extend `stdlib/net.jig`. Do **NOT** add shared-memory threads, `Mutex`, or `@atomic*` to Jig core.
> 2. Upgrade `examples/resp_kv/` to single-threaded lock-free event-driven v4.0 (`Poller` + `Arena(ClientConn)` + resizing `DynMap(ByteBuf, ByteBuf)` with `protocol`/`store`/`router` remaining Z3-verified `--forbid-unsafe --lock-specs`). Pass 64-client 50,000-request pipelined TCP load test (`S65`, `0` errors, `0` leaked FDs/PIDs, `> 50,000 req/s`).
> 3. Implement comment-preserving idempotent `src/fmt.zig` (`jig fmt [--check]`), token-minimal `src/docgen.zig` (`jig doc [--llms-txt] [-o <file>]`, zero HTML bloat), and offline `jig pkg verify --frozen-lockfile` + `jig pkg vendor` (`S66`, zero network fetchers).
> 4. Upgrade `src/lsp/server.zig` (`completion`, `references`, lock-guarded `rename`) and `src/mcp/server.zig` (`jig_find_references`, `jig_rename_symbol`), verifying `< 15 ms` p99 completion latency.
>
> Stop at the end of Wave 17 and report exact outputs of all Wave 17 acceptance commands in §7.2, plus `S64`–`S66` results and `git log -n 1`.

### Wave 18 Kick-Off Prompt (`M47–M48`: Pure `--forbid-unsafe` Self-Hosted Frontend & Z3-Verified Middle-End)
> Execute **Wave 18 (`T47.1`–`T48.4`)** from `docs/playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md` following `docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md` §1–§2 strictly.
>
> Implement one ticket at a time inside `selfhost/` using **100% `--forbid-unsafe` safe `.jig`** (`Arena`/`Handle` + `Vec`, zero raw pointers, zero `unsafe` blocks, zero GC):
> 1. Create `selfhost/jig.toml`, `diag.jig`, zero-copy `lexer.jig`, `AstArena` `ast.jig`, full v4 `parser.jig`, `loader.jig`, offline `pkg.jig`, and `std/sha256`-backed `interface_summary.jig` + `spec_lock.jig`.
> 2. Build `tools/diff_selfhost.py --phase=frontend` and match `stage0` `interface_hash` and `spec_lock` SHA-256 byte-for-byte across 220+ `.jig` files incl. `examples/jig_pi/` (`S67`).
> 3. Implement `types.jig`, `comptime_eval.jig`, `sema.jig`, `tir.jig`, `tir_lower.jig`, `borrow_check.jig`, `contract_instr.jig`, and strictly insertion-ordered deterministic `mono.jig`.
> 4. Formally verify `selfhost/src/{types,borrow_check,spec_lock}.jig` with Z3 (`--forbid-unsafe --lock-specs`, `S68`) and pass `diff_selfhost.py --phase=middle` at 100% error-code, span, and `--dump-mono` parity.
>
> **Non-negotiable rules**: Zero OS entropy, zero unordered HashMap iteration, zero timestamps, zero `unsafe`, zero shelling out to `stage0`.
>
> Stop at the end of Wave 18 and report exact outputs of all Wave 18 acceptance commands in §7.3, plus `S67`–`S68` results and `git log -n 1`.

### Wave 19 Kick-Off Prompt (`M49–M50`: Self-Hosted VCGen, Proof-Directed `C11`/`QBE` & PATH-Jailed Fixed-Point Bootstrap)
> Execute **Wave 19 (`T49.1`–`T50.4`)** from `docs/playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md` following `docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md` §3–§4 strictly.
>
> Implement one ticket at a time:
> 1. Implement `selfhost/src/smt/{vcgen,tir_bridge,z3_pipe,model_parser,triage}.jig` (`Arena(SymNode)`, zero `forall`/`exists` `S71`, persistent `ChildProcess` Z3 session, VC cache, ExVerus BMC triage, `ProvedSiteSet`).
> 2. Implement pure `--forbid-unsafe` `selfhost/src/backend/{c11,qbe,obj_cache}.jig` (Proof-Directed `restrict` + `--opt=proven` check elision; zero `llvm.zig`!).
> 3. Implement `selfhost/src/{test_runner,fmt,docgen,c_translate,session,main}.jig` and `selfhost/src/{agent,lsp,mcp}/server.jig` (`S72`). Enforce `0` `unsafe` blocks across `selfhost/src/` core (`S69`).
> 4. Implement PATH-jailed `tools/bootstrap_verify.py --backends=qbe,c11` (removing `zig` from `PATH` and hiding `zig-out/`), verify `cmp -s build/jig-stage2 build/jig-stage3` (`S70`).
> 5. Tag `v5.0-last-zig-host`, retire `src/codegen.zig`, execute the entire Endgame Master Gate (§7.4) under `JIG_BIN=./build/jig-stage2`, update `README.md`, and report final metrics.
>
> **Anti-cheat rules**: Zero shelling out to `stage0`/`zig` from `jig-stage1`/`jig-stage2`. Zero `forall`/`exists` in `selfhost/src/smt/`. Zero `unsafe` in `selfhost/src/` core.
>
> Stop at the end of Wave 19 and report exact outputs of every command in §7.4, `S61`–`S72` summary, `sha256sum build/jig-stage2 build/jig-stage3`, and `git log -n 1`.

---

## 2. Completed Waves 13–15 Summary (`M37–M42`, Signed Off at `4c6d624`)

| Wave | Commit | Milestones / Tickets | Verified Result |
| :--- | :--- | :--- | :--- |
| Wave 13 | `cf28c3e` | `M37–M38` (`T37.1–T38.4`) | `Allocator`, linear `Vec(T)`/`ByteBuf`/`DynMap(K, V)` + `QF_AUFLIA` ghost capacity, bounded `comptime`, `@cfg`, bit builtins, jailed `@embedFile` (`S51–S54` PASS) |
| Wave 14 | `eda0f75` | `M39–M40` (`T39.1–T40.4`) | `CapBit.io_proc`, streaming linear `fs`/`process`/`args`/`env` (`0` FD/ASan leaks), verified pure `fmt` (`107/107`), `str` (`64/64`), `sort` (`106/106`), `json` (`265/265`), `sha256` (`183/183`) (`S55–S56` PASS) |
| Wave 15 | `4c6d624` | `M41–M42` (`T41.1–T42.4`) | `unsafe` raw pointers, `extern struct`/`union`/`align`/`@offsetOf`, `packed struct(UInt)` (`QF_BV`), `volatile`/`@bitCast`/`asm volatile`, `jig translate-c`, `[build]` C mixed compilation, `--emit=exe|static-lib|shared-lib|obj|c-header`, `tools/test_c_interop.py` (`zlib.h` zero-hand-edit + `.a`/`.so`/`.h` caller) (`S57–S60` PASS) |

*(Also landed prior to Wave 13: `f9ca6e1`/`df8b2a0` `--link-zig` bridge and `examples/jig_pi/` v0.1 with `327/327` Z3 VCs proved under `--forbid-unsafe --lock-specs`.)*

---

## 3. Wave 16 — Proof-Directed Codegen (`C11` + `QBE`), `.o` Cache & Zero-LLVM Cross-Targets (`M43–M44`)

### Milestone M43: Retire `llvm.zig` & Deliver Proof-Directed Codegen (`restrict` + Z3 Check Elision)

#### `T43.1` — Retire `src/backend/llvm.zig` & Clean Build Graph `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §3.2
- **Files**: delete `src/backend/llvm.zig`; update `build.zig`, `src/main.zig`
- **Checklist**:
  - Delete `src/backend/llvm.zig`.
  - Remove `enable-llvm` option and `linkSystemLibrary("LLVM")` branches from `build.zig`.
  - Remove `@import("backend/llvm.zig")`, `effective_backend == "llvm"` codegen dispatch, and test import from `src/main.zig`; emit `E_BACKEND_UNSUPPORTED` with hint pointing to `--backend=qbe` or `--backend=c11 --opt=proven`.
- **Tests**: Verify `jig build --backend=llvm <file.jig>` exits `1` with `E_BACKEND_UNSUPPORTED`; `! rg -n "enable-llvm|llvm_backend|backend/llvm" build.zig src/` returns `0`.
- **Done**: `zig build && zig build test --summary all` pass with zero LLVM linkage.

#### `T43.2` — Borrow-Driven C99 `restrict` Emission in `src/backend/c11.zig` `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §3.3
- **Files**: `src/backend/c11.zig`, `src/mono.zig`
- **Checklist**:
  - Emit `T* restrict` on exclusive `inout` parameter pointers and `const T* restrict` on non-overlapping immutable slice pointers proven alias-free by `src/borrow_check.zig`.
  - Suppress `restrict` on any raw pointer parameter (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`) or any function containing `unsafe` pointer casts.
  - Record `proved_restrict_params` count in build telemetry.
- **Tests**: Inspect emitted C11 from exclusive `inout`/slice vector-update function verifying `restrict` is present, and confirm `restrict` is absent on `unsafe` raw-pointer functions.
- **Done**: `cc -std=c11 -O3 -Wall -Wextra -Werror` compiles cleanly with zero strict-aliasing warnings.

#### `T43.3` — `ProvedSiteSet` & Z3 Proof-Guided Check Elision (`--opt=debug|safe|proven`) `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §3.4
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`, `src/tir_lower.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `src/main.zig`
- **Checklist**:
  - Record exact `ProvedSite { module_id, fn_name, file, byte_start, kind }` whenever `vcgen.zig` proves a `bounds`, `subslice`, `arith_overflow`, `div_zero`, `shift_oob`, or `null_deref` obligation `unsat` (never `unknown`/`timeout`).
  - Implement `--opt=debug|safe|proven` (`safe` default). Under `--opt=proven`, activate elision **only** when the current session verifies the module with `0` refuted, `0` unknown/timeout, `0` vacuous, valid `spec_lock`, and zero `unsafe` in the function.
  - Emit `/* jig:elided:<kind> */` comments in C11 debug dump and JSON stats (`elided_bounds_checks`, `elided_overflow_checks`, `elided_div_checks`, `retained_checks`).
- **Tests**: Add `S61_proven_elision_keeps_unverified_trap.jig` (verified helper elided > 0, unverified dynamic entry still traps `RC == 134`).
- **Done**: `S61` traps cleanly on the unproved site while eliding proved sites.

#### `T43.4` — Parity Verification & `tools/bench_proof_elision.py` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §3.4
- **Files**: `tests/golden/soundness/S62_c11_restrict_and_proven_parity.jig` *(new)*, `tools/bench_proof_elision.py` *(new)*, `tools/diff_backends.py`
- **Checklist**:
  - Verify identical stdout/exit codes across `zig`, `c11 --opt=safe`, `c11 --opt=proven`, `qbe --opt=safe`, and `qbe --opt=proven` on all golden diff fixtures.
  - Benchmark `examples/resp_kv/` core + `stdlib/sha256.jig` comparing `--opt=safe` vs `--opt=proven` (`elided_* > 0`, measurable runtime/branch reduction).
- **Done**: `S62`, `diff_backends.py`, and `bench_proof_elision.py` exit `0`.

### Milestone M44: Per-Module `.o` Incremental Cache & Zero-LLVM Cross-Compilation

#### `T44.1` — Per-Module `.o` Incremental Cache (`src/driver/obj_cache.zig`) `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §4.1
- **Files**: `src/driver/obj_cache.zig` *(new)*, `src/main.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Partition `MonoTirModule` by owning `module_id` plus shared `jig_rt_<target>.o`.
  - Cache objects under `.jig-cache/obj/<target>-<backend>-<opt>/<ab>/<sha256>.o` keyed on canonical unit Mono IR + target + backend + opt + debug + embedded asset hashes.
  - Emit JSON build stats: `total_units`, `recompiled_units`, `cache_hits`, `link_ms`.
- **Tests**: Add `S63_incremental_obj_cache_impl_edit.jig` (10-module workspace: edit 1 leaf `impl fn` → `recompiled_units == 1` and identical `interface_hash`).
- **Done**: `S63` passes on both `c11` and `qbe`.

#### `T44.2` — Target-Parameterized 32/64-Bit `TypeLayout` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `src/types.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**: Add `TargetSpec` parameterizing pointer/`usize`/`isize` width (`32` for `wasm32-wasi`, `64` for 64-bit targets), ABI alignment, and endianness.
- **Tests**: Unit tests asserting `@sizeOf([]u8) == 8` on `wasm32-wasi` and `16` on `x86_64-linux`.
- **Done**: `zig build test` passes.

#### `T44.3` — Lightweight Zero-LLVM Cross-Linker Driver `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `src/main.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**: Wire `x86_64-linux-{gnu,musl}`, `aarch64-linux-{gnu,musl}`, `riscv64-linux-{gnu,musl}`, `wasm32-wasi`, and `freestanding-c11` via `cc` / `zig cc -target` / cross-gcc / `qbe -t <arch>` (erroring cleanly if the target linker is absent rather than silently emitting host code).
- **Done**: Every configured target emits its genuine target format.

#### `T44.4` — Real Binary Header & Emulator Verification (`tools/test_cross_targets.py`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `tools/test_cross_targets.py` *(new)*
- **Checklist**: Assert `readelf -h`/`file` machine types (`AArch64`, `RISC-V`, `WebAssembly`), `nm` shows `0` libc symbols on `freestanding-c11`, and execute under `qemu-aarch64`/`wasmtime` where installed.
- **Done**: `python3 tools/test_cross_targets.py` exits `0`.

---

## 4. Wave 17 — Share-Nothing FCIS Non-Blocking I/O & AI-First Minimal Tooling (`M45–M46`)

### Milestone M45: Single-Threaded Non-Blocking `Poller` Reactor & Concurrent `resp_kv` v4.0

#### `T45.1` — `runtime/jig_os.c` `epoll`/`kqueue`/`poll` & IPv6/UDP/Unix Shims `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.2
- **Files**: `runtime/jig_os.c`
- **Checklist**: Implement Linux `epoll`, macOS/BSD `kqueue`, POSIX `poll` fallback, `O_NONBLOCK`, dual-stack IPv6 TCP, UDP `sendto`/`recvfrom`, and `AF_UNIX` wrappers (omitted cleanly in `freestanding-c11`).
- **Done**: Compiles cleanly under `cc -std=c11 -Wall -Wextra -Werror`.

#### `T45.2` — `stdlib/aio.jig` (`linear struct Poller`) & Extended `stdlib/net.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.2
- **Files**: `stdlib/aio.jig` *(new)*, `stdlib/net.jig`, `tests/golden/soundness/S64_poller_unclosed_leak.jig` *(new)*
- **Checklist**: Expose `Poller`, `PollInterest`, `PollEvent`, `tcp_set_nonblocking`, IPv6 TCP, `UdpSocket`, `UnixListener`, `UnixStream` under `caps(io.net)` (zero shared-memory threads or `Mutex`).
- **Tests**: Add `S64` (dropping `Poller` without `poller_close` triggers `E_UNCONSUMED_LINEAR_VALUE`) + UDP & `AF_UNIX` loopback echo test.
- **Done**: `S64` rejects cleanly; `aio.jig`/`net.jig` pass `jig check` and fail `--forbid-unsafe`.

#### `T45.3` — Upgrade `examples/resp_kv/` to Event-Driven Lock-Free v4.0 `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.3
- **Files**: `examples/resp_kv/{store,server,main}.jig`, `examples/resp_kv/store.lock.json`
- **Checklist**: Back `store.jig` by resizing `DynMap(ByteBuf, ByteBuf)` (keeping `protocol`/`store`/`router` 100% `--forbid-unsafe --lock-specs` Z3-verified) and drive non-blocking clients via `Poller` + `Arena(ClientConn)`.
- **Done**: Core modules verify with `0` refuted and `0` vacuous warnings.

#### `T45.4` — 64-Client 50k-Request Concurrent Pipelined TCP Gate (`S65`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.3
- **Files**: `tools/test_resp_kv.py`, `tests/golden/soundness/S65_resp_kv_64_client_concurrent.jig` *(or harness marker)*
- **Checklist**: Spawn 64 concurrent async Python clients sending 50,000 pipelined requests (incl. collisions, malformed frames, abrupt disconnects), verifying FD counts and throughput.
- **Done**: `0` errors, `0` leaked FDs/PIDs, zero locks, `> 50,000 req/s` on loopback.

### Milestone M46: AI-First Minimal Tooling (`fmt`, `doc --llms-txt`, Offline Vendoring, LSP/MCP)

#### `T46.1` — Comment-Preserving Idempotent `src/fmt.zig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.2
- **Files**: `src/fmt.zig` *(new)*, `src/main.zig`
- **Checklist**: Implement `jig fmt [--check]` preserving `///`/`//` comments and blank-line grouping.
- **Tests**: Run twice across `stdlib/*.jig` and `examples/**/*.jig`; verify second pass leaves `git diff --exit-code` clean and `interface_hash` unchanged.
- **Done**: Idempotence and semantic invariance pass 100%.

#### `T46.2` — Token-Minimal `src/docgen.zig` (`jig doc --llms-txt`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.3
- **Files**: `src/docgen.zig` *(new)*, `src/main.zig`
- **Checklist**: Emit deterministic `llms.txt` contract index stripping all `impl fn` bodies (preserving `///` docs, layouts, invariants, `spec fn`, `@example`, `extern "c"`).
- **Done**: Output for `stdlib/` contains zero `impl fn` bodies and valid canonical signatures.

#### `T46.3` — Offline `--frozen-lockfile` & `jig pkg vendor` (`S66`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.4
- **Files**: `src/pkg.zig`, `src/loader.zig`, `src/main.zig`, `tests/golden/soundness/S66_frozen_lockfile_tamper.jig` *(new)*
- **Checklist**: Add `jig pkg verify --frozen-lockfile` and `jig pkg vendor [out_dir]` (offline only, zero network fetchers).
- **Tests**: `S66` tampers one `ensures` clause inside a vendored dependency and asserts `E_PKG_LOCK_MISMATCH`.
- **Done**: `S66` rejects tampering cleanly.

#### `T46.4` — Semantic LSP & Workspace-Wide MCP Refactoring `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.5
- **Files**: `src/lsp/server.zig`, `src/mcp/server.zig`, `src/driver/session.zig`, `tools/test_lsp.py`, `tools/test_mcp.py`
- **Checklist**: Add `textDocument/completion`, `textDocument/references`, lock-guarded `textDocument/rename`, and MCP `jig_find_references` / `jig_rename_symbol` (path-jailed `-32001`).
- **Done**: Extended `test_lsp.py`/`test_mcp.py` pass with `< 15 ms` p99 completion latency and `0` stray PIDs.

---

## 5. Waves 18–19 — Pure `--forbid-unsafe`, Zero-LLVM Self-Hosting (`M47–M50`)

### Milestone M47: Self-Hosted Frontend Workspace (`selfhost/`) & Bit-Exact Parity (Wave 18)

#### `T47.1` — `selfhost/jig.toml`, `diag.jig`, Zero-Copy `lexer.jig` & `Arena`-Indexed `ast.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §1.1–§1.2
- **Files**: `selfhost/jig.toml` *(new)*, `selfhost/src/{diag,lexer,ast}.jig` *(new)*
- **Checklist**: Create standalone workspace (`[policy] forbid_unsafe = true`), JSON diagnostics matching `docs/agent_protocol.json`, zero-copy lexer, and `AstArena` using `Arena`/`Handle`/`SliceSpan` (zero raw pointers, zero GC).
- **Done**: Compiles cleanly with `stage0` (`qbe` and `c11`).

#### `T47.2` — Full `selfhost/src/parser.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.1
- **Files**: `selfhost/src/parser.jig` *(new)*
- **Checklist**: Port full grammar (generics, const generics, `interface`, `project`/`with`, `linear`, `defer`/`errdefer`, `comptime`, `@cfg`, `extern`/`packed`, `unsafe`, `asm`, `test`) with exact byte/line spans.
- **Done**: Parses all 220+ `.jig` files in `tests/`, `stdlib/`, `examples/`, and `selfhost/src/`.

#### `T47.3` — `loader.jig`, `pkg.jig`, `interface_summary.jig` & `spec_lock.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.1, §1.3
- **Files**: `selfhost/src/{loader,pkg,interface_summary,spec_lock}.jig` *(new)*
- **Checklist**: Implement DFS cycle detection, offline `jig.toml`/`--frozen-lockfile`/Merkle `jig.lock`, and `stdlib/sha256`-backed summary & spec-lock emitters.
- **Done**: Passes `stage0` check `--forbid-unsafe` and Z3 verification on `spec_lock.jig`.

#### `T47.4` — Frontend Shadow Parity Harness (`tools/diff_selfhost.py --phase=frontend`, `S67`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.3
- **Files**: `tools/diff_selfhost.py` *(new)*, `tests/golden/soundness/S67_selfhost_summary_sha256_exact.jig` *(new)*
- **Checklist**: Compare `stage0` vs `selfhost-frontend` across 220+ files (incl. `examples/jig_pi/` and `examples/resp_kv/`) for byte-exact `interface_hash`, `spec_lock` SHA-256, and syntax error codes/spans.
- **Done**: `S67` and `--phase=frontend` report **100%** exact parity.

### Milestone M48: Z3-Verified Self-Hosted Middle-End & Deterministic IR Lowering (Wave 18)

#### `T48.1` — Z3-Verified `selfhost/src/types.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2.1
- **Files**: `selfhost/src/types.jig` *(new)*, `selfhost/src/types.lock.json` *(new)*
- **Checklist**: Port `CapSet`, `IntMeta`, `TargetSpec`, and `TypePool` with formal `spec fn` + `struct invariant` proving subset transitivity and fixed primitive IDs.
- **Done**: `jig verify --forbid-unsafe --lock-specs selfhost/src/types.jig` passes with `0` refuted and `0` vacuous warnings.

#### `T48.2` — `selfhost/src/comptime_eval.jig` & `selfhost/src/sema.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2
- **Files**: `selfhost/src/{comptime_eval,sema}.jig` *(new)*
- **Checklist**: Port 3-pass type checker, generics/const generics, Liskov interfaces, `unsafe` fence, `@cfg` pruning, and fuel-bounded `comptime`.
- **Done**: Matches `stage0` diagnostics across `tests/golden/expect-error/*`.

#### `T48.3` — `tir.jig`, `tir_lower.jig`, Z3-Verified `borrow_check.jig` & `contract_instr.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2.1
- **Files**: `selfhost/src/{tir,tir_lower,borrow_check,contract_instr}.jig` *(new)*, `selfhost/src/borrow_check.lock.json` *(new)*, `tests/golden/soundness/S68_selfhost_compiler_core_z3_verified.jig` *(new)*
- **Checklist**: Port CFG IR, lowering, `--check-contracts`, and `borrow_check.jig` proving `classifyPlaceOverlap` reflexivity/symmetry and linear exit consumption.
- **Done**: `S68` passes (`0` refuted on `types`, `borrow_check`, `spec_lock` under `--forbid-unsafe --lock-specs`).

#### `T48.4` — Deterministic `selfhost/src/mono.jig` & Middle-End Parity `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §2.2–§2.3
- **Files**: `selfhost/src/mono.jig` *(new)*, `tools/diff_selfhost.py`
- **Checklist**: Enforce strict insertion-order `Vec` iteration (zero unordered HashMap emission, zero timestamps) and pass `diff_selfhost.py --phase=middle`.
- **Done**: 100% error-code, span, and `--dump-mono` parity on `expect-error/*` and `S01`–`S66`.

### Milestone M49: Self-Hosted VCGen & Dual Proof-Directed `C11`/`QBE` Backends (Wave 19)

#### `T49.1` — Zero-Quantifier `selfhost/src/smt/{vcgen,tir_bridge}.jig` (`S71`) `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §3.1
- **Files**: `selfhost/src/smt/{vcgen,tir_bridge}.jig` *(new)*, `tests/golden/soundness/S71_selfhost_vcgen_zero_forall.jig` *(new)*
- **Checklist**: Port `Arena(SymNode)` WP/VCGen (`inout` Havoc/`old_env`, `by(bv)`, columnar slices, `SymVal.vec`, `struct invariant`, `defer`/`errdefer`, `ProvedSiteSet`, zero `forall`/`exists`).
- **Done**: `! rg -n "forall|exists" selfhost/src/smt/` returns `0`.

#### `T49.2` — `z3_pipe.jig`, `model_parser.jig` & `triage.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.1
- **Files**: `selfhost/src/smt/{z3_pipe,model_parser,triage}.jig` *(new)*
- **Checklist**: Port persistent `(push 1)/(pop 1)` `z3 -smt2 -in` pipe via `stdlib/process.jig`, `.jig-cache/vc/`, COI pruning, unsat-core vacuity gate, and `k = 3` BMC triage.
- **Done**: Self-hosted verifier passes `verify-pass`, `verify-fail`, `stdlib` Z3 verify, and `S01`–`S68`.

#### `T49.3` — Pure `--forbid-unsafe` `selfhost/src/backend/{c11,qbe}.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.2
- **Files**: `selfhost/src/backend/{c11,qbe}.jig` *(new)*
- **Checklist**: Port hosted/freestanding C11 (with borrow-driven `restrict`, `--opt=proven` check elision, and `@embedFile("../../runtime/jig_os.c")`) and fast QBE SSA IL (+ `--opt=proven`). Zero `llvm.zig`!
- **Done**: Self-hosted compiler matches `stage0` on `diff_backends.py --backends=c11,qbe` across `--opt=safe` and `--opt=proven`.

#### `T49.4` — `selfhost/src/backend/obj_cache.jig` & Cross-Linker `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.2
- **Files**: `selfhost/src/backend/obj_cache.jig` *(new)*
- **Checklist**: Port `.jig-cache/obj/<target>-<backend>-<opt>/` incremental object caching and zero-LLVM cross-linker driver.
- **Done**: `S63` (`recompiled_units == 1`) and `test_cross_targets.py` pass under self-hosted compiler.

### Milestone M50: `--forbid-unsafe` Audit, Three-Stage Fixed-Point Bootstrap & Retirement of `src/codegen.zig` (Wave 19)

#### `T50.1` — `selfhost/src/{test_runner,fmt,docgen,c_translate,session,main}.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.1
- **Files**: `selfhost/src/{test_runner,fmt,docgen,c_translate,session,main}.jig` *(new)*
- **Checklist**: Complete full CLI (`check`, `verify`, `build`, `run`, `test`, `fmt`, `doc`, `translate-c`, `pkg`, `lock-specs`, `interface-summary`, `serve`, `lsp`).
- **Done**: Full CLI parity verified against `stage0`.

#### `T50.2` — `selfhost/src/{agent,lsp,mcp}/server.jig` & Leak Stress Gate (`S72`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.1
- **Files**: `selfhost/src/{agent,lsp,mcp}/server.jig` *(new)*, `tests/golden/soundness/S72_selfhost_daemon_5000_cycles_no_leak.jig` *(new)*
- **Checklist**: Port two-tier allocator daemons (persistent `Session` + resettable scratch arena) and run `stress_daemon.py` for 5,000 cycles.
- **Done**: RSS drift `< 5 MB`, `p99 < 10 ms`, `0` stray PIDs.

#### `T50.3` — `--forbid-unsafe` Core Audit (`S69`) & PATH-Jailed `tools/bootstrap_verify.py` (`S70`) `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §4.2
- **Files**: `tools/bootstrap_verify.py` *(new)*, `tests/golden/soundness/S69_selfhost_forbid_unsafe_core.jig` *(new)*, `tests/golden/soundness/S70_selfhost_stage2_stage3_bit_identical.jig` *(new)*
- **Checklist**:
  - Assert `jig check --forbid-unsafe` passes on every module in `selfhost/src/` core (`S69`).
  - Build `build/jig-stage1` with `stage0`, strip `zig` from `PATH` and hide `zig-out/`, build `jig-stage2` using `jig-stage1`, build `jig-stage3` using `jig-stage2`, and assert `cmp -s build/jig-stage2 build/jig-stage3` exits `0` across both `qbe` and `c11` (`S70`).
- **Done**: `S69` and `S70` pass with matching SHA-256 digests and zero Zig dependency.

#### `T50.4` — Retire `src/codegen.zig` & Execute Endgame Master Gate `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.3
- **Files**: remove `src/codegen.zig`, update `build.zig`/`tools/diff_backends.py`/`README.md`
- **Checklist**:
  - Tag frozen Zig host commit (`v5.0-last-zig-host`), remove legacy `src/codegen.zig`, set `diff_backends.py` default to `c11,qbe`, run every command in §7.4 under `JIG_BIN=./build/jig-stage2`, update `README.md`, commit, and push.
- **Done**: Every Endgame Master Gate exits `0`.

---

## 6. Adversarial Soundness & Anti-Fake Trap Registry (`S51`–`S72`)

| ID | Status | Fixture / Test | Targeted Bug / Anti-Fake Invariant | Expected Result |
| :--- | :--- | :--- | :--- | :--- |
| `S51` | Done (`cf28c3e`) | `S51_vec_leak_on_early_try.jig` | `Vec(u8)` missing `defer`/`errdefer` on `try` error return | `E_UNCONSUMED_LINEAR_VALUE` |
| `S52` | Done (`cf28c3e`) | `S52_vec_push_invalidates_slice_borrow.jig` | `vec_push` while `v.as_slice()` is live | `E_MUT_ALIAS` |
| `S53` | Done (`cf28c3e`) | `S53_comptime_infinite_loop_halted.jig` | Divergent recursion inside `comptime` | `E_COMPTIME_STEP_LIMIT` |
| `S54` | Done (`cf28c3e`) | `S54_embed_file_path_traversal.jig` | `@embedFile("../../etc/passwd")` | `E_EMBED_PATH_ESCAPE` |
| `S55` | Done (`eda0f75`) | `S55_child_proc_unwaited_leak.jig` | Dropped `ChildProcess` without `wait` | `E_UNCONSUMED_LINEAR_VALUE` |
| `S56` | Done (`eda0f75`) | `S56_pure_fn_calls_io_proc_rejected.jig` | Calling `proc_spawn` without `caps(io.proc)` | `E_CAP_MISSING` |
| `S57` | Done (`4c6d624`) | `S57_raw_ptr_deref_outside_unsafe.jig` | `*i64` deref / `@ptrFromInt` outside `unsafe {}` | `E_UNSAFE_REQUIRED` |
| `S58` | Done (`4c6d624`) | `S58_raw_ptr_blocked_by_forbid_unsafe.jig` | `unsafe` pointer block under `--forbid-unsafe` | `E_FORBIDDEN_UNSAFE` |
| `S59` | Done (`4c6d624`) | `S59_packed_struct_bitfield_overflow_smt.jig` | Out-of-range write to `u3` in `packed struct(u8)` | Z3 refutes overflow |
| `S60` | Done (`4c6d624`) | `S60_extern_struct_c_abi_offset_parity.jig` | Mixed `extern struct` vs GCC `offsetof`/`sizeof` | 100% byte-exact match |
| `S61` | Wave 16 | `S61_proven_elision_keeps_unverified_trap.jig` | Unproved site in `--opt=proven` build | Proved elided; unproved traps (`RC == 134`) |
| `S62` | Wave 16 | `S62_c11_restrict_and_proven_parity.jig` | Borrow-driven `restrict` + `safe`/`proven` parity | `restrict` emitted; identical outputs |
| `S63` | Wave 16 | `S63_incremental_obj_cache_impl_edit.jig` | Edit 1 leaf `impl fn` in 10-module workspace | `recompiled_units == 1`, same `interface_hash` |
| `S64` | Wave 17 | `S64_poller_unclosed_leak.jig` | `linear struct Poller` dropped without `poller_close` | `E_UNCONSUMED_LINEAR_VALUE` |
| `S65` | Wave 17 | `S65_resp_kv_64_client_concurrent.jig` | 64 concurrent pipelined TCP clients, 50k requests | `0` errors, `0` FD leaks, `> 50k req/s` |
| `S66` | Wave 17 | `S66_frozen_lockfile_tamper.jig` | Tampered `ensures` inside vendored dependency | `E_PKG_LOCK_MISMATCH` |
| `S67` | Wave 18 | `S67_selfhost_summary_sha256_exact.jig` | `stage0` vs `selfhost` on 220+ files (incl. `jig_pi`) | Identical SHA-256 `interface_hash` & locks |
| `S68` | Wave 18 | `S68_selfhost_compiler_core_z3_verified.jig` | Z3 verifies `selfhost/src/{types,borrow_check,spec_lock}.jig` | `0` refuted under `--forbid-unsafe --lock-specs` |
| `S69` | Wave 19 | `S69_selfhost_forbid_unsafe_core.jig` | `jig check --forbid-unsafe` on `selfhost/src/` core | `0` `unsafe` blocks, `0` raw pointers |
| `S70` | Wave 19 | `S70_selfhost_stage2_stage3_bit_identical.jig` | PATH-jailed `stage1 -> stage2 == stage3` (no `zig`) | Exit `0`, identical SHA-256 |
| `S71` | Wave 19 | `S71_selfhost_vcgen_zero_forall.jig` | `! rg -n "forall\|exists" selfhost/src/smt/` | `0` matches |
| `S72` | Wave 19 | `S72_selfhost_daemon_5000_cycles_no_leak.jig` | `stress_daemon.py` on `jig-stage2 serve --agent` / `--mcp` | RSS `< 5 MB`, `p99 < 10 ms`, `0` zombies |

---

## 7. Wave-by-Wave Acceptance Criteria & Verification Commands

Every wave requires the standing Iron Law audit before advancing:

```bash
! rg -n "forall|exists" src/smt/vcgen.zig
python3 -m json.tool docs/agent_protocol.json > /dev/null
git diff --exit-code tests/golden/expect-error tests/golden/verify-fail \
    tests/golden/soundness/S0* tests/golden/soundness/S1* tests/golden/soundness/S2* \
    tests/golden/soundness/S3* tests/golden/soundness/S4* tests/golden/soundness/S5* \
    tests/golden/soundness/S60* examples/frame_decoder.lock.json
```

### 7.1 Wave 16 Exit Gate (`M43–M44`)
- `! rg -n "enable-llvm|llvm_backend|backend/llvm" build.zig src/` returns `0`.
- `zig build && zig build test --summary all` — `0` failures, `0` leaks.
- `python3 tools/golden_runner.py` — **100% pass**, incl. `S01`–`S63`.
- `python3 tools/diff_backends.py --backends=zig,c11,qbe` passes **100%** (plus `c11 --opt=proven` and `qbe --opt=proven`).
- `python3 tools/bench_proof_elision.py` confirms `elided_* > 0` and `proved_restrict_params > 0`.
- `python3 tools/test_cross_targets.py` validates genuine `readelf -h`/`file`/`nm` headers (`0` libc symbols on `freestanding-c11`).

### 7.2 Wave 17 Exit Gate (`M45–M46`)
- All Wave 16 gates green; `python3 tools/golden_runner.py` incl. `S64`–`S66` (**100% pass**).
- `python3 tools/test_resp_kv.py` passes 64-client 50,000-request concurrent pipelined TCP benchmark (`0` errors, `0` leaked FDs/PIDs, `> 50,000 req/s`).
- Double `jig fmt` on `stdlib/*.jig` and `examples/**/*.jig` leaves `git diff --exit-code` clean with unchanged `interface_hash`.
- `jig doc --llms-txt -o /tmp/jig_llms.txt stdlib/` emits valid body-stripped contract digest.
- Extended `tools/test_lsp.py` and `tools/test_mcp.py` pass with `< 15 ms` p99 completion latency and `0` stray PIDs.

### 7.3 Wave 18 Exit Gate (`M47–M48`)
- All Wave 16–17 gates green; `S67` and `S68` pass.
- `python3 tools/diff_selfhost.py --phase=frontend` matches `stage0` SHA-256 byte-for-byte across 220+ files (incl. `examples/jig_pi/`).
- `python3 tools/diff_selfhost.py --phase=middle` matches `stage0` error codes, spans, and `--dump-mono` IR 100%.
- `jig verify --forbid-unsafe --lock-specs` proves `selfhost/src/{types,borrow_check,spec_lock}.jig` with `0` refuted and `0` vacuous warnings.

### 7.4 Wave 19 / Endgame Master Release Gate (`M49–M50`)
```bash
# 1. Zero-LLVM, zero-quantifier, and --forbid-unsafe core audits (S69, S71)
! rg -n "enable-llvm|llvm_backend|backend/llvm" build.zig src/ selfhost/
! rg -n "forall|exists" selfhost/src/smt/
./zig-out/bin/jig check --forbid-unsafe selfhost/src/types.jig selfhost/src/borrow_check.jig selfhost/src/spec_lock.jig selfhost/src/backend/c11.jig selfhost/src/backend/qbe.jig

# 2. PATH-jailed three-stage fixed-point bootstrap (S70, no zig & no zig-out/)
python3 tools/bootstrap_verify.py --backends=qbe,c11
cmp -s build/jig-stage2 build/jig-stage3
sha256sum build/jig-stage2 build/jig-stage3

# 3. Full suite executed strictly by self-hosted jig-stage2 (no zig in PATH)
env JIG_BIN=./build/jig-stage2 python3 tools/golden_runner.py          # S01..S72 100% PASS
env JIG_BIN=./build/jig-stage2 python3 tools/diff_backends.py --backends=c11,qbe
env JIG_BIN=./build/jig-stage2 python3 tools/test_resp_kv.py           # 64-client concurrent TCP PASS
env JIG_BIN=./build/jig-stage2 python3 tools/test_c_interop.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_cross_targets.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_agent_daemon.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_lsp.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_mcp.py
env JIG_BIN=./build/jig-stage2 python3 tools/stress_daemon.py          # S72: 5,000 cycles, <5MB, <10ms p99
env JIG_BIN=./build/jig-stage2 python3 tools/bench_proof_elision.py

# 4. Self-hosted compiler formally verifies its own core passes
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/types.jig
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/borrow_check.jig
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/spec_lock.jig
```
