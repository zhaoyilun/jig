# Neon & Helium Execution Playbook — Waves 13–20 (M37–M52)

This playbook extends [WAVE9_12_EXECUTION_PLAYBOOK.md](WAVE9_12_EXECUTION_PLAYBOOK.md) (`T29.1`–`T36.4`, completed and signed off at `f9265ac`) with **64 atomic tickets (`T37.1`–`T52.4`)**, **24 new adversarial soundness & anti-fake trap tests (`S51`–`S74`)**, **8 copy-paste agent kick-off prompts**, and **strict wave-by-wave acceptance gates** taking Jig straight to Zig-parity systems capabilities and deterministic three-stage self-hosting.

Read [AGENTS.md](../../AGENTS.md), [docs/ROADMAP_V4_SELFHOST.md](../ROADMAP_V4_SELFHOST.md), and Specs `16`–`19` before executing any ticket.

---

## 1. Copy-Paste Wave Kick-Off Prompts (for Downstream Models)

### Wave 13 Kick-Off Prompt (M37–M38: Plug-in `Allocator`, Linear `Vec`/`ByteBuf`/`DynMap`, Bounded `comptime` & Builtins)
> Execute **Wave 13 (`T37.1`–`T38.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/16_linear_allocators_comptime_and_os_stdlib.md` §1–§2 strictly.
>
> Baseline is `origin/master` (`f9265ac`, `48/48` unit, `148/148` golden, `45/45` diff parity). Run the baseline gates first, then implement one ticket at a time in order:
> 1. Add `stdlib/alloc.jig` (`Allocator` interface, `SysAlloc`, `FixedBufAlloc`, `BumpAlloc`) and linear `stdlib/vec.jig` (`Vec(T)`, `ByteBuf`) with `@borrows(self)` slice views and Hylo `project fn vec_at` (`S51`, `S52`).
> 2. Model `SymVal.vec` `{ arr_smt, len_smt, cap_smt, col_vals }` in `QF_AUFLIA` (zero `forall`/`exists`) and add `c11`/`qbe` runtime lowering plus resizing `stdlib/dyn_map.jig`.
> 3. Implement `src/comptime_eval.zig` (pure-only, fuel-bounded `--comptime-max-steps=100000`, `S53`) and static `@cfg(os|arch|backend)` branch pruning.
> 4. Add `@byteSwap`/`@clz`/`@ctz`/`@popCount` across Sema/VCGen/backends and workspace-jailed `@embedFile` (`S54`).
>
> **Non-negotiable rules**: Zero `forall`/`exists` in `src/smt/vcgen.zig`. Zero edits to `tests/golden/expect-error/*`, `tests/golden/verify-fail/*`, `tests/golden/soundness/S01..S50*`, or existing locked `.lock.json` files. Do not advance if any gate fails.
>
> Stop at the end of Wave 13 and report exact outputs of all Wave 13 acceptance commands in §7.1, plus `S51`–`S54` results and `git log -n 1`.

### Wave 14 Kick-Off Prompt (M39–M40: `CapBit.io_proc`, Streaming OS Stdlib & Z3-Verified Pure Libraries)
> Execute **Wave 14 (`T39.1`–`T40.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/16_linear_allocators_comptime_and_os_stdlib.md` §3–§4 strictly.
>
> Implement one ticket at a time:
> 1. Add `CapBit.io_proc` (`"io.proc"`) and streaming linear `stdlib/fs.jig` (`File`, `DirIter`) backed by `runtime/jig_os.c`.
> 2. Add linear `stdlib/process.jig` (`ChildProcess`, pipes, `wait`, `kill_and_wait`, zero shell interpolation; `S55`, `S56`).
> 3. Add `env_get` in `stdlib/env.jig` and `stdlib/args.jig` (`argc`/`argv` wired in runtime entry).
> 4. Build an E2E pure `.jig` CLI pipeline tool tested with ASan/FD leak checks.
> 5. Author and Z3-verify `stdlib/fmt.jig`, `stdlib/str.jig`, `stdlib/sort.jig`, `stdlib/json.jig` (with `traversal_budget` + `Arena`), and `stdlib/sha256.jig` (`by(bv)` + NIST vectors).
>
> **Non-negotiable rules**: Zero dummy SMT fallbacks; all five M40 modules must pass `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous errors. Never weaken `S01`–`S54`.
>
> Stop at the end of Wave 14 and report exact outputs of all Wave 14 acceptance commands in §7.2, plus `S55`–`S56` results and `git log -n 1`.

### Wave 15 Kick-Off Prompt (M41–M42: `unsafe` Raw Pointers, Exact Hardware Layouts, `translate-c` & Lib Emission)
> Execute **Wave 15 (`T41.1`–`T42.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md` §1–§2 strictly.
>
> Implement one ticket at a time:
> 1. Add `unsafe`-fenced `*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`, `&place`, and `p.*` (`E_UNSAFE_REQUIRED` outside `unsafe`, `E_FORBIDDEN_UNSAFE` under `--forbid-unsafe`; `S57`, `S58`).
> 2. Add `extern struct`, `extern union`, `align(N)`, and `@offsetOf` matching exact C ABI (`S60`).
> 3. Add `packed struct(UInt)` lowered deterministically to bit masks/shifts verifiable in `QF_BV` (`S59`).
> 4. Add `@volatileLoad`, `@volatileStore`, `@bitCast`, `@ptrCast`, `@intFromPtr`, `@ptrFromInt`, and `asm volatile`.
> 5. Build `src/c_translate.zig` (`jig translate-c`), extend `jig.toml` `[build]` (`c_sources`, `include_dirs`, `link_libs`, `artifact`), and implement `--emit=static-lib|shared-lib|obj|c-header` verified against a real system C library (`zlib`/`sqlite3`) and external C caller.
>
> **Anti-fake rules**: Zero mocked `translate-c` bindings; generated FFI must compile and run untouched against a real installed C header/library. Never weaken `S01`–`S56`.
>
> Stop at the end of Wave 15 and report exact outputs of all Wave 15 acceptance commands in §7.3, plus `S57`–`S60` results and `git log -n 1`.

### Wave 16 Kick-Off Prompt (M43–M44: Real `LLVM-18+` Backend, Borrow-Driven `noalias`, `.o` Cache & Cross-Compilation)
> Execute **Wave 16 (`T43.1`–`T44.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/17_low_level_systems_c_interop_and_llvm_toolchain.md` §3–§4 strictly.
>
> Implement one ticket at a time:
> 1. Ensure `llvm-18-dev` is installed in the build environment (keep default `zig build` LLVM-free, enable with `-Denable-llvm=true`). Implement real LLVM-C lowering in `src/backend/llvm.zig` with exact `with.overflow` intrinsics, div-zero/`INT_MIN / -1` traps (`S62`), `Arena`/`Vec`/aggregates/floats/`i128`, borrow-driven `noalias` + `nonnull` attributes, `LLVMDIBuilder` DWARF debug info, `--opt=debug|safe|fast|small`, SanitizerCoverage, and mandatory `LLVMVerifyModule`.
> 2. Verify 4-backend parity (`zig,c11,qbe,llvm`) and add `tools/bench_vs_zig.py` hitting `±5%` of `zig -OReleaseFast`.
> 3. Implement `src/driver/obj_cache.zig` per-module `.o` incremental cache (`S61`), parameterize 32/64-bit pointer width in `TypePool`/`mono.zig`, and wire true cross-linking for Linux/macOS/Windows/`wasm32-wasi`/`freestanding`.
> 4. Validate real binary headers (`readelf -h`/`file`) and execute cross-compiled targets via `qemu-aarch64`/`wasmtime`.
>
> **Anti-fake rules**: `src/backend/llvm.zig` must never emit C strings or shell out to `clang`. `--target=<triple>` must emit genuine target architecture machine code verified by `readelf`/`file`/emulator.
>
> Stop at the end of Wave 16 and report exact outputs of all Wave 16 acceptance commands in §7.4, plus `S61`–`S62` results and `git log -n 1`.

### Wave 17 Kick-Off Prompt (M45–M46: Zero-Race Linear Concurrency, `epoll`/`kqueue` Reactor & `resp_kv` v4.0)
> Execute **Wave 17 (`T45.1`–`T46.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/18_linear_concurrency_async_io_and_ecosystem.md` §1–§2 strictly.
>
> Implement one ticket at a time:
> 1. Add `CapBit.thread` (`"thread"`) and `TypePool.isSendable(ty)` blocking mutable/borrowed slices and view structs across threads (`E_THREAD_BORROW_ESCAPE`, `E_NOT_SENDABLE`; `S63`).
> 2. Add `unsafe` atomics (`@atomicLoad`/`@atomicStore`/`@atomicCas`/`@atomicRmw`) and `stdlib/thread.jig` (`JoinHandle` linear enforcement `S65`, `thread.scope`).
> 3. Add `stdlib/sync.jig`: Hylo-projected `Mutex(T)` (`S66`) and linear bounded MPMC `Channel(T)` (`S64`). Run 4p/4c 100k-message pipeline under ThreadSanitizer (`-fsanitize=thread`, `S67`).
> 4. Extend `runtime/jig_os.c` with `epoll`/`kqueue`/poll reactor, non-blocking IPv6/UDP/Unix sockets, `stdlib/aio.jig` (`linear struct Poller`), and upgrade `examples/resp_kv/` to concurrent v4.0 (`Poller` + `DynMap`).
>
> **Non-negotiable rules**: Zero Concurrent Separation Logic hacks or skipped TSan checks. `protocol`/`store`/`router` in `examples/resp_kv/` must remain Z3-verified under `--forbid-unsafe --lock-specs`.
>
> Stop at the end of Wave 17 and report exact outputs of all Wave 17 acceptance commands in §7.5, plus `S63`–`S67` results and `git log -n 1`.

### Wave 18 Kick-Off Prompt (M47–M48: `jig fmt`, `jig doc`, `jig bench`, Remote `jig pkg` & Semantic LSP/MCP)
> Execute **Wave 18 (`T47.1`–`T48.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/18_linear_concurrency_async_io_and_ecosystem.md` §3–§4 strictly.
>
> Implement one ticket at a time:
> 1. Build `src/fmt.zig` (comment-preserving idempotent `jig fmt [--check]`).
> 2. Build `src/docgen.zig` (offline HTML + `llms.txt` contract index).
> 3. Add `jig bench` statistical runner (`p50`/`p99`/`ops_per_sec`, JSON + human).
> 4. Extend `src/pkg.zig` with pinned Git/HTTPS tarball deps cached in `~/.jig/pkg/cache/<sha256>/` enforcing `interface_hash` and `spec_lock_merkle` (`S68`).
> 5. Upgrade `src/lsp/server.zig` (`completion`, `references`, lock-guarded `rename`) and `src/mcp/server.zig` (`jig_find_references`, `jig_rename_symbol`), verifying `< 15 ms` p99 completion latency.
>
> Stop at the end of Wave 18 and report exact outputs of all Wave 18 acceptance commands in §7.6, plus `S68` results and `git log -n 1`.

### Wave 19 Kick-Off Prompt (M49–M50: Self-Hosted Frontend & Z3-Verified Middle-End in `selfhost/`)
> Execute **Wave 19 (`T49.1`–`T50.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md` §1–§2 strictly.
>
> Implement one ticket at a time inside `selfhost/` (pure `.jig`, zero raw pointers in safe core, zero GC):
> 1. Create `selfhost/jig.toml`, `diag.jig`, zero-copy `lexer.jig`, and `Arena`/`Handle`-indexed `ast.jig`.
> 2. Implement `parser.jig`, `loader.jig`, `pkg.jig`, `interface_summary.jig`, and `spec_lock.jig` using `stdlib/sha256.jig`.
> 3. Build `tools/diff_selfhost.py --phase=frontend` and confirm 100% byte-identical `interface_hash` and `spec_lock` SHA-256 across 200+ files (`S69`).
> 4. Implement `types.jig`, `comptime_eval.jig`, `sema.jig`, `tir.jig`, `tir_lower.jig`, `borrow_check.jig`, `contract_instr.jig`, and insertion-ordered deterministic `mono.jig`.
> 5. Prove `selfhost/src/{types,borrow_check,spec_lock}.jig` with Z3 (`--forbid-unsafe --lock-specs`, `S70`) and pass `diff_selfhost.py --phase=middle` at 100% error-code, span, and `--dump-mono` parity.
>
> **Non-negotiable rules**: Zero OS entropy or unordered HashMap iteration inside `selfhost/`. Never invoke `stage0` (`zig-out/bin/jig`) from inside `selfhost/` code.
>
> Stop at the end of Wave 19 and report exact outputs of all Wave 19 acceptance commands in §7.7, plus `S69`–`S70` results and `git log -n 1`.

### Wave 20 Kick-Off Prompt (M51–M52: Self-Hosted SMT/Backends, Three-Stage Fixed-Point Bootstrap & Retire `src/codegen.zig`)
> Execute **Wave 20 (`T51.1`–`T52.4`)** from `docs/playbooks/WAVE13_20_EXECUTION_PLAYBOOK.md` following `docs/specs/19_verified_self_hosting_compiler_and_bootstrap.md` §3–§4 strictly.
>
> Implement one ticket at a time:
> 1. Implement `selfhost/src/smt/{vcgen,tir_bridge,z3_pipe,model_parser,triage}.jig` (`Arena(SymNode)`, zero `forall`/`exists` `S73`, persistent `ChildProcess` Z3 session, VC cache, ExVerus triage).
> 2. Implement `selfhost/src/backend/{c11,qbe,obj_cache}.jig` and `selfhost/src/backend/llvm.jig` (using `jig translate-c`-generated LLVM-C bindings).
> 3. Implement `selfhost/src/{test_runner,fmt,docgen,session,main}.jig` and `selfhost/src/{agent,lsp,mcp}/server.jig` (`S74`).
> 4. Implement PATH-jailed `tools/bootstrap_verify.py` (`S71`, removing `zig` from `PATH` and hiding `zig-out/`), verify `cmp -s build/jig-stage2 build/jig-stage3` (`S72`) across `qbe`, `c11`, and (when installed) `llvm`.
> 5. Retire `src/codegen.zig` (keeping git tag `v5.0-last-zig-host`), execute the entire Endgame Master Gate (§7.8) using `JIG_BIN=./build/jig-stage2`, update `README.md`, and report final metrics.
>
> **Anti-cheat rules**: Zero shelling out to `stage0`/`zig` from `jig-stage1`/`jig-stage2`. Zero `forall`/`exists` in `selfhost/src/smt/`. Zero weakening of `S01`–`S70`.
>
> Stop at the end of Wave 20 and report exact outputs of every command in §7.8, `S51`–`S74` summary, `sha256sum build/jig-stage2 build/jig-stage3`, and `git log -n 1`.

---

## 2. Phase 1 — Dynamic Memory, Bounded `comptime`, OS Stdlib & Pure Libraries (Waves 13–14, `M37–M40`)

### Milestone M37: Pluggable `Allocator`, Linear `Vec(T)` / `ByteBuf` & Resizing `DynMap(K, V)`

#### `T37.1` — `Allocator` Interface, Linear `Vec(T)` / `ByteBuf` & Borrow Locking `[NEON-ARCH]`
- **Spec**: `docs/specs/16` §1.1–§1.3
- **Files**: `stdlib/alloc.jig` *(new)*, `stdlib/vec.jig` *(new)*, `src/borrow_check.zig`, `src/tir.zig`
- **Checklist**:
  - Define `pub interface Allocator` plus `SysAlloc`, `FixedBufAlloc(const N: usize)`, and `BumpAlloc`.
  - Define `pub linear struct Vec(T: AnyVal)` (`invariant self.len <= self.cap;`) and `ByteBuf` with `init`, `with_capacity`, `deinit(sink)`, `push`, `pop`, `clear`, `truncate`, `append_slice`, `as_slice`/`as_mut_slice` (`@borrows(self)`), and `project fn vec_at`.
  - Enforce `E_UNCONSUMED_LINEAR_VALUE` on missing `deinit` and `E_MUT_ALIAS` on mutation while a borrowed slice or projection is live.
- **Tests**: Add `S51_vec_leak_on_early_try.jig`, `S52_vec_push_invalidates_slice_borrow.jig`, and positive `verify-pass/vec_borrow_scope_ok.jig`.
- **Done**: `S51` and `S52` reject with exact diagnostics; positive test type-checks and borrow-checks cleanly.

#### `T37.2` — Quantifier-Free `SymVal.vec` Ghost-Capacity SMT Modeling `[NEON-ARCH]`
- **Spec**: `docs/specs/16` §1.4
- **Files**: `src/smt/vcgen.zig`, `src/smt/tir_bridge.zig`
- **Checklist**:
  - Add `SmtSort.vec_sort` and `SymVal.vec { arr_smt, len_smt, cap_smt, col_vals }`.
  - Emit ground invariants `0 <= len <= cap <= isize::MAX` (zero `forall`/`exists`).
  - Wire `vec_init`, `vec_with_capacity`, `vec_push`, `vec_pop`, `vec_clear`, `vec_truncate`, `vec_append_slice`, `vec_as_slice`, `vec_as_mut_slice`, and `mergeSymValIte`.
- **Tests**: Unit tests verifying `vec_push` followed by `vec_pop` preserves pushed element and refutes OOB `vec_at(v, v.len)`.
- **Done**: `! rg -n "forall|exists" src/smt/vcgen.zig` returns `0`; `zig build test` passes.

#### `T37.3` — `c11` & `qbe` Runtime Backing and Codegen for `Vec(T)` / `Allocator` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §1.1–§1.2
- **Files**: `src/backend/c11.zig`, `src/backend/qbe.zig`, `runtime/jig_os.c`, `tools/diff_backends.py`
- **Checklist**:
  - Emit dynamic `2x` growth runtime helpers (`jig_vec_*`) using `checked` size multiplication to prevent allocation overflow, honoring `FixedBufAlloc` in freestanding mode.
  - Lower `Vec(T)` / `ByteBuf` specializations and `vec_at` projections across `c11` and `qbe`.
- **Tests**: Differential fixture growing a `Vec(i64)` past 1,000 elements and slicing/mutating via `with (inout x = vec_at(...))`.
- **Done**: `diff_backends.py --backends=zig,c11,qbe` passes 100%; ASan/valgrind clean (0 leaks).

#### `T37.4` — Resizing Open-Addressed `stdlib/dyn_map.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §1.5
- **Files**: `stdlib/dyn_map.jig` *(new)*, `stdlib/dyn_map.lock.json` *(new)*
- **Checklist**:
  - Implement `linear struct DynMap(K, V)` backed by `Vec(MapSlot(K, V))` with FNV-1a probing, tombstone reuse, and `2x` resize at 75% load factor.
  - Write `spec fn` contracts covering length, load-factor overflow safety, and collision isolation.
- **Tests**: Insert/delete 500 keys across multiple resizes plus deliberate hash-collision keys.
- **Done**: `jig verify --forbid-unsafe --lock-specs stdlib/dyn_map.jig` passes with `0` refuted and `0` vacuous warnings.

### Milestone M38: Bounded `comptime` Evaluation, `@cfg` Conditionals & Bit/Embed Builtins

#### `T38.1` — Pure Fuel-Bounded `src/comptime_eval.zig` `[NEON-ARCH]`
- **Spec**: `docs/specs/16` §2.1
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/sema.zig`, `src/comptime_eval.zig` *(new)*, `src/main.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Parse `comptime <block_or_expr>` and evaluate `comptime` + `pub const` initializers post-`Sema`.
  - Reject impure callees (`E_COMPTIME_IMPURE_CALL`) and enforce deterministic fuel counter (`--comptime-max-steps=100000`, `E_COMPTIME_STEP_LIMIT`).
  - Fold results into typed constant AST nodes visible identically to `tir_lower`, `vcgen`, and all backends.
- **Tests**: Add `S53_comptime_infinite_loop_halted.jig` and positive CRC/lookup-table generation fixture.
- **Done**: `S53` exits with `E_COMPTIME_STEP_LIMIT` in `< 200 ms`; positive table matches across `zig`/`c11`/`qbe`.

#### `T38.2` — Static `@cfg(os|arch|backend)` Conditional Pruning `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §2.2
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/main.zig`
- **Checklist**:
  - Parse `@cfg(...)` predicates (`os`, `arch`, `backend`, `freestanding`, `debug`).
  - Prune dead `if (@cfg(...))` branches prior to TIR lowering and monomorphization so non-matching platform FFI stays untouched.
- **Tests**: Positive test selecting distinct constants per `--backend=c11` vs `qbe` and pruning an uncompiled stub branch.
- **Done**: Verified live across `c11` and `qbe` builds.

#### `T38.3` — `@byteSwap`, `@clz`, `@ctz`, `@popCount` Builtins `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §2.3
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/smt/vcgen.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Type-check unsigned integer operands (`u16..u128` for `@byteSwap`, `u8..u128` for `@clz`/`@ctz`/`@popCount`).
  - Lower to `QF_BV` SMT expressions, `__builtin_*` in `c11.zig`, and exact branchless/helper ops in `qbe.zig` (handling `x == 0` returning bit width).
- **Tests**: Differential test covering `0`, `1`, `0x8000_0000`, and `0x0102_0304_0506_0708`.
- **Done**: 100% parity across `zig`, `c11`, `qbe` and Z3 proofs.

#### `T38.4` — Workspace-Jailed Language `@embedFile` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §2.4
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Canonicalize path relative to declaring file and reject escapes outside workspace root or symlinks escaping root (`E_EMBED_PATH_ESCAPE`).
  - Enforce 16 MiB default cap (`--max-embed-bytes`) and emit static `.rodata` `[]const u8` slice.
- **Tests**: Add `S54_embed_file_path_traversal.jig` and positive embedded binary asset fixture.
- **Done**: `S54` emits `E_EMBED_PATH_ESCAPE`; positive asset bytes match SHA-256 at runtime.

### Milestone M39: `CapBit.io_proc` & Linear Streaming OS Stdlib

#### `T39.1` — `CapBit.io_proc` & Streaming `stdlib/fs.jig` (`File`, `DirIter`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §3.1–§3.2
- **Files**: `src/types.zig`, `src/sema.zig`, `runtime/jig_os.c`, `stdlib/fs.jig`
- **Checklist**:
  - Add `CapBit.io_proc = 9` (`"io.proc"`) and wire transitive cap propagation and `--forbid-unsafe` rejection.
  - Add `jig_os_fs_{open,read,write_all,seek,stat,mkdir,unlink,open_dir,next_dir,close,dir_close}` and linear `File` / `DirIter` wrappers (preserving v3.0 helpers).
- **Tests**: Streaming read/write/seek/stat/mkdir/readdir/unlink temp-directory round-trip test + missing `fs_close` linearity rejection.
- **Done**: `zig build test` and live runtime FS tests pass with 0 leaked FDs.

#### `T39.2` — Linear `stdlib/process.jig` (`ChildProcess`, Pipes, `wait`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §3.3
- **Files**: `runtime/jig_os.c`, `stdlib/process.jig` *(new)*
- **Checklist**:
  - Implement `posix_spawn`/`fork`+`execvp` with direct `argv` array (zero shell invocation) and separate `stdin`/`stdout`/`stderr` pipes.
  - Wrap in `linear struct ChildProcess` requiring `proc_wait(sink p)` or `proc_kill_and_wait(sink p)` on all exits.
- **Tests**: Add `S55_child_proc_unwaited_leak.jig`, `S56_pure_fn_calls_io_proc_rejected.jig`, and positive pipe round-trip spawning `cat` / `echo`.
- **Done**: `S55` (`E_UNCONSUMED_LINEAR_VALUE`) and `S56` (`E_CAP_MISSING`) pass; zero zombie PIDs.

#### `T39.3` — `stdlib/env.jig` (`env_get`) & `stdlib/args.jig` (`argc`/`argv`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §3.4
- **Files**: `runtime/jig_os.c`, `src/backend/c11.zig`, `src/backend/qbe.zig`, `stdlib/env.jig`, `stdlib/args.jig` *(new)*
- **Checklist**:
  - Capture `argc`/`argv` inside generated `main(int argc, char** argv)` via `jig_os_set_args`.
  - Expose `env_get(in key, inout out: ByteBuf)` and `args_count` / `args_get(in idx, inout out: ByteBuf)` under `caps(env)`.
- **Tests**: Run compiled binary with custom flags and env vars verifying exact decoded strings.
- **Done**: Works identically on `c11` and `qbe` (including when run from `/tmp`).

#### `T39.4` — Pure `.jig` CLI Pipeline E2E Verification `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §3
- **Files**: `examples/cli_pipeline/main.jig` *(new)*, `tools/test_cli_pipeline.py` *(new)*
- **Checklist**:
  - Build a real `.jig` tool taking file path via `args`, reading via streaming `File`, piping content through child `cat`, and printing formatted byte count/result.
  - Run under `c11` and `qbe` verifying zero FD leaks (`/proc/self/fd`) and zero memory leaks (ASan).
- **Done**: `python3 tools/test_cli_pipeline.py` exits `0`.

### Milestone M40: Z3-Verified Pure Text, Sorting, JSON & SHA-256 Stdlib

#### `T40.1` — Verified `stdlib/fmt.jig` & `stdlib/str.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §4
- **Files**: `stdlib/fmt.jig` *(new)*, `stdlib/fmt.lock.json` *(new)*, `stdlib/str.jig` *(new)*, `stdlib/str.lock.json` *(new)*
- **Checklist**: Implement buffered int/float/hex formatting & overflow-checked parsing plus zero-copy `SliceSpan` string search/trim/split helpers.
- **Tests**: Round-trip `test` blocks (`parse(fmt(x)) == x`) + `jig test --fuzz=200`.
- **Done**: Both pass `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous warnings.

#### `T40.2` — Verified `stdlib/sort.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §4
- **Files**: `stdlib/sort.jig` *(new)*, `stdlib/sort.lock.json` *(new)*
- **Checklist**: Implement `insertion_sort_i64`, `merge_sort_i64`, and overflow-safe `binary_search_i64` (`lo + (hi - lo) / 2`).
- **Tests**: Sortedness & permutation runtime tests + fuzzing (`--fuzz=200`).
- **Done**: Passes `jig verify --forbid-unsafe --lock-specs` with `0` refuted.

#### `T40.3` — Verified Zero-Copy `stdlib/json.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §4
- **Files**: `stdlib/json.jig` *(new)*, `stdlib/json.lock.json` *(new)*
- **Checklist**: Implement RFC 8259 tokenizer with `traversal_budget`, UTF-8 string unescaping, and `Arena(JsonValue)` DOM builder.
- **Tests**: Valid nested objects/arrays, escaped strings, malformed numbers, and budget-exhaustion rejection.
- **Done**: Passes `jig verify --forbid-unsafe --lock-specs` with `0` refuted and `0` vacuous warnings.

#### `T40.4` — Verified FIPS 180-4 `stdlib/sha256.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/16` §4
- **Files**: `stdlib/sha256.jig` *(new)*, `stdlib/sha256.lock.json` *(new)*
- **Checklist**: Implement `Sha256Ctx`, `init`, `update`, `final`, and `oneshot` using wrapping ops and `assert(...) by(bv);`.
- **Tests**: Exact NIST vectors (`""`, `"abc"`, multi-block message) checked across `zig`, `c11`, and `qbe`.
- **Done**: Passes `jig verify --forbid-unsafe --lock-specs` with `0` refuted; `"abc"` equals `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`.

---

## 3. Phase 2 — Low-Level Systems, C Interop, `LLVM-18+`, `.o` Cache & Cross-Compilation (Waves 15–16, `M41–M44`)

### Milestone M41: `unsafe`-Fenced Raw Pointers, Exact Hardware Layouts & Inline Assembly

#### `T41.1` — `unsafe`-Fenced Raw Pointers (`*T`, `[*]T`, `[*:0]const u8`, `*anyopaque`) `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §1.1–§1.2
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/ast.zig`, `src/types.zig`, `src/sema.zig`, `src/tir_lower.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Add pointer `TypeInfo` variants, `&place`, `p.*`, pointer arithmetic on `[*]T`, and `@sliceFromRawParts`.
  - Enforce `E_UNSAFE_REQUIRED` outside `unsafe { ... }` and `E_FORBIDDEN_UNSAFE` under `--forbid-unsafe`.
- **Tests**: Add `S57_raw_ptr_deref_outside_unsafe.jig`, `S58_raw_ptr_blocked_by_forbid_unsafe.jig`, and positive `unsafe` pointer round-trip test.
- **Done**: `S57` and `S58` reject cleanly; safe code cannot bypass `E_UNSAFE_REQUIRED`.

#### `T41.2` — `extern struct`, `extern union`, `align(N)` & `@offsetOf` `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §1.3
- **Files**: `src/ast.zig`, `src/parser.zig`, `src/types.zig`, `src/sema.zig`, `src/mono.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Implement declaration-order C ABI struct layout, `extern union` (reads require `unsafe`), power-of-two `align(N)`, and `@offsetOf(T, "field")`.
- **Tests**: Add `S60_extern_struct_c_abi_offset_parity.jig` checking mixed `u8`/`u64`/`u16`/`[3]u8` struct against real GCC `offsetof`/`sizeof`/`_Alignof`.
- **Done**: Every field offset, size, and alignment matches GCC 100%.

#### `T41.3` — `packed struct(UInt)` Bitfield Lowering & `QF_BV` Verification `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §1.3
- **Files**: `src/parser.zig`, `src/ast.zig`, `src/types.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/smt/vcgen.zig`
- **Checklist**:
  - Support sub-byte integer widths (`u1..u127`) inside `packed struct(u8..u128)` summing exactly to backing width.
  - Lower reads/writes to deterministic masks/shifts with overflow checks verifiable in `QF_BV`.
- **Tests**: Add `S59_packed_struct_bitfield_overflow_smt.jig` and positive bitfield register test across `c11`/`qbe`.
- **Done**: `S59` catches out-of-range `u3` assignment in Z3; runtime matches bit-for-bit.

#### `T41.4` — `volatile`, `@bitCast`, `@ptrCast`, `@intFromPtr`, `@ptrFromInt` & `asm volatile` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §1.4
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `src/tir_lower.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Implement `@volatileLoad`/`@volatileStore`, equal-size `@bitCast`, pointer casts (gated by `unsafe`), and `asm volatile` in `c11.zig` (clean `E_UNSUPPORTED_TARGET` on QBE unless `@cfg`-gated).
- **Tests**: Float-to-`u32` `@bitCast` (`1.0f32 == 0x3f800000`), `volatile` load/store, and `asm volatile ("" ::: "memory")` on `c11`.
- **Done**: `zig build test` and `diff_backends.py` pass.

### Milestone M42: `jig translate-c`, C Mixed Compilation & Library/Header Emission

#### `T42.1` — `src/c_translate.zig` (`jig translate-c`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §2.1
- **Files**: `src/c_translate.zig` *(new)*, `src/ast.zig`, `src/sema.zig`, `src/main.zig`
- **Checklist**:
  - Translate `#define` scalar macros, `enum`, `typedef`, `struct`/`union` (`extern`), and function prototypes (including `is_varargs: bool`) into `.jig` with source header SHA-256 stamp.
- **Tests**: Unit + CLI test translating a synthetic header covering structs, unions, enums, pointers, and varargs.
- **Done**: Generated `.jig` passes `jig check` without manual edits.

#### `T42.2` — `jig.toml` `[build]` Mixed C Compilation `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §2.2
- **Files**: `src/pkg.zig`, `src/main.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Parse `artifact`, `c_sources`, `include_dirs`, `link_libs`, `c_flags` with path-traversal validation.
  - Compile and link listed C sources and `-l` libraries cleanly.
- **Tests**: Multi-language project calling a C helper in `c/helper.c` from `.jig`.
- **Done**: Builds and runs on both `c11` and `qbe`.

#### `T42.3` — `--emit=exe|static-lib|shared-lib|obj|c-header` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §2.3
- **Files**: `src/main.zig`, `src/backend/c11.zig`, `src/backend/qbe.zig`
- **Checklist**:
  - Implement `ar rcs` for `.a`, `-fPIC -shared` for `.so`/`.dylib`/`.dll`, relocatable `.o`, and auto-generated `<name>.h` for exported `pub` non-generic functions.
- **Tests**: Build `libjigmath.a`, `libjigmath.so`, and `jigmath.h`, then compile/run an external pure C caller against both.
- **Done**: External C test exits `0`.

#### `T42.4` — Zero-Hand-Edit Real System C Library E2E (`zlib`/`sqlite3`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §2.1–§2.3
- **Files**: `tools/test_c_interop.py` *(new)*
- **Checklist**:
  - Invoke `jig translate-c` against installed `<zlib.h>` (or `<sqlite3.h>`), compile a `.jig` program calling `compress`/`uncompress` (or SQL queries) without editing a single line of the generated binding, and validate output parity.
- **Done**: `python3 tools/test_c_interop.py` exits `0`.

### Milestone M43: Production `LLVM-18+` Backend, Borrow-Driven `noalias` & 4-Backend Parity

#### `T43.1` — Real LLVM-C Scalar, Control-Flow & Exact Overflow Lowering `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §3.1
- **Files**: `src/backend/llvm.zig`, `build.zig`
- **Checklist**:
  - Install `llvm-18-dev` (keep default `zig build` LLVM-free).
  - Replace stub with real `LLVMModuleRef` lowering for scalars (`i1..i128`, `f32`, `f64`), basic blocks, `llvm.{s,u}{add,sub,mul}.with.overflow.i*`, div-zero & `INT_MIN / -1` traps, and mandatory `LLVMVerifyModule`.
- **Tests**: Add `S62_llvm_narrow_overflow_and_dwarf.jig` verifying `i16` overflow still traps under `-O2`/`default<O2>`.
- **Done**: `zig build -Denable-llvm=true` links cleanly and `S62` traps at runtime.

#### `T43.2` — Aggregates, Slices, `Arena`/`Vec`, FFI & Borrow-Driven `noalias` `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §3.1
- **Files**: `src/backend/llvm.zig`, `src/mono.zig`
- **Checklist**:
  - Lower structs (`extern`/`packed`/`union`), enums, `?T`, `Err!T`, slices, `[N]T`, `Arena(T)`, `Vec(T)`, `extern "c"` (incl. varargs), and `volatile`/`asm`.
  - Attach `noalias` + `nonnull` LLVM parameter attributes to borrow-checked exclusive `inout` & mutable `[]T` parameters.
- **Tests**: Verify emitted LLVM IR contains `noalias` on exclusive `inout` parameters and passes `LLVMVerifyModule`.
- **Done**: Zero IR verifier errors across all `tests/diff/` fixtures.

#### `T43.3` — `LLVMDIBuilder` DWARF Debug Info, `--opt` Profiles & SanitizerCoverage `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §3.1
- **Files**: `src/backend/llvm.zig`, `src/main.zig`
- **Checklist**:
  - Wire `--opt=debug|safe|fast|small` (`default<O0/O2/O3/Oz>`), `--debug` DWARF file/line debug metadata, and `--fuzz-coverage` `trace-pc-guard` hooks.
- **Tests**: Check `readelf -S` shows `.debug_info`/`.debug_line` with `--debug` and `S62` panic reports exact `.jig:line`.
- **Done**: Verified live under `zig build -Denable-llvm=true`.

#### `T43.4` — 4-Backend Differential Parity & `tools/bench_vs_zig.py` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §3.2
- **Files**: `tools/diff_backends.py`, `tools/bench_vs_zig.py` *(new)*
- **Checklist**:
  - Run 55+ fixtures across `zig,c11,qbe,llvm`.
  - Benchmark 10M FNV-1a lookups, 256×256 matmul, and 64 MB SHA-256 against `zig build-exe -OReleaseFast`.
- **Done**: 100% 4-backend parity; LLVM `--opt=fast` runs within `±5%` of Zig `-OReleaseFast`.

### Milestone M44: Per-Module `.o` Incremental Cache & True Multi-Arch / WASI Cross-Compilation

#### `T44.1` — Per-Module `.o` Incremental Compilation Cache `[NEON-ARCH]`
- **Spec**: `docs/specs/17` §4.1
- **Files**: `src/driver/obj_cache.zig` *(new)*, `src/main.zig`, `src/backend/{c11,qbe,llvm}.zig`
- **Checklist**:
  - Split `MonoTirModule` into per-module compilation units + shared runtime `.o`.
  - Key cache entries in `.jig-cache/obj/<target>/<ab>/<sha256>.o` and emit `total_units`/`recompiled_units`/`cache_hits`/`link_ms` in `--format=json`.
- **Tests**: Add `S61_incremental_obj_cache_impl_edit.jig` (10-module workspace: edit 1 leaf `impl fn` → assert `recompiled_units == 1` and identical `interface_hash`).
- **Done**: `S61` passes on `c11`, `qbe`, and `llvm`.

#### `T44.2` — Target-Parameterized 32/64-Bit `TypeLayout` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `src/types.zig`, `src/mono.zig`, `src/backend/{c11,qbe,llvm}.zig`
- **Checklist**:
  - Introduce `TargetSpec` carrying pointer width (`32` for `wasm32-wasi`, `64` for 64-bit targets), ABI alignment rules, and endianness.
- **Tests**: Unit tests asserting `@sizeOf([]u8) == 8` on `wasm32-wasi` and `16` on `x86_64-linux`.
- **Done**: `zig build test` passes.

#### `T44.3` — Multi-Arch Cross-Linker Driver `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `src/main.zig`, `src/backend/{c11,qbe,llvm}.zig`
- **Checklist**:
  - Support `x86_64-linux-{gnu,musl}`, `aarch64-linux-{gnu,musl}`, `riscv64-linux-{gnu,musl}`, `x86_64/aarch64-macos`, `x86_64-windows-gnu`, `wasm32-wasi`, and `freestanding`.
  - Invoke `zig cc -target <triple>` or installed cross toolchain (erroring cleanly if unavailable rather than silently emitting host code).
- **Done**: Every supported target produces its genuine object/executable format.

#### `T44.4` — Real Binary Header & Emulator Cross-Target Verification `[HELIUM-IMPL]`
- **Spec**: `docs/specs/17` §4.2
- **Files**: `tools/test_cross_targets.py` *(new)*
- **Checklist**:
  - Assert `readelf -h` / `file` machine types (`AArch64`, `RISC-V`, `PE32+`, `Mach-O`, `WebAssembly`), `nm` shows 0 libc symbols on `freestanding`, and execute real binaries under `qemu-aarch64` / `wasmtime` (where installed).
- **Done**: `python3 tools/test_cross_targets.py` exits `0`.

---

## 4. Phase 3 — Linear Concurrency, Async I/O & Developer Ecosystem (Waves 17–18, `M45–M48`)

### Milestone M45: Zero-Race Linear Ownership Concurrency

#### `T45.1` — `CapBit.thread` & Static `TypePool.isSendable(ty)` Check `[NEON-ARCH]`
- **Spec**: `docs/specs/18` §1.1–§1.2
- **Files**: `src/types.zig`, `src/borrow_check.zig`, `src/sema.zig`, `docs/agent_protocol.json`
- **Checklist**:
  - Add `CapBit.thread = 10` (`"thread"`) and `TypePool.isSendable(ty)` rejecting raw pointers, mutable slices, and slice-bearing view structs (`E_THREAD_BORROW_ESCAPE`, `E_NOT_SENDABLE`).
- **Tests**: Add `S63_thread_spawn_mut_slice_escape.jig` + positive `Sendable` struct/linear-buffer test.
- **Done**: `S63` rejects statically; single-threaded `vcgen.zig` remains unchanged and sound.

#### `T45.2` — Atomic Builtins & Linear `stdlib/thread.jig` (`JoinHandle`, `scope`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.3
- **Files**: `src/lexer.zig`, `src/parser.zig`, `src/sema.zig`, `runtime/jig_os.c`, `src/backend/{c11,qbe,llvm}.zig`, `stdlib/thread.jig` *(new)*
- **Checklist**:
  - Implement `unsafe` `@atomicLoad`/`@atomicStore`/`@atomicCas`/`@atomicRmw` and POSIX `pthread` runtime wrappers.
  - Expose `linear struct JoinHandle(R)` (`thread_spawn`, `thread_join`) and lexically joined `thread.scope` (read-only `[]const T` sharing).
- **Tests**: Add `S65_join_handle_unjoined_leak.jig` and parallel sum `thread.scope` fixture.
- **Done**: `S65` emits `E_UNCONSUMED_LINEAR_VALUE`; parallel sum matches across `c11`, `qbe`, and `llvm`.

#### `T45.3` — Safe Linear `stdlib/sync.jig` (Hylo `Mutex(T)` & MPMC `Channel(T)`) `[NEON-ARCH]`
- **Spec**: `docs/specs/18` §1.4
- **Files**: `stdlib/sync.jig` *(new)*, `runtime/jig_os.c`
- **Checklist**:
  - Implement `linear struct Mutex(T: Sendable)` exposing `project fn mutex_lock(inout m) -> inout T` (guaranteed unlock on every exit, zero guard escape).
  - Implement bounded MPMC `linear struct Channel(T: Sendable)` with `chan_send(inout ch, sink msg)` and `chan_recv(inout ch) -> ChanErr!T`.
- **Tests**: Add `S64_channel_use_after_send_linear.jig` (`E_USE_AFTER_SINK`) and `S66_mutex_guard_escape_blocked.jig` (`E_REF_ESCAPE_RETURN`/`E_MUT_ALIAS`).
- **Done**: `S64` and `S66` reject cleanly.

#### `T45.4` — ThreadSanitizer Parallel Channel Pipeline Gate (`S67`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §1.4
- **Files**: `tests/golden/soundness/S67_tsan_parallel_channel_pipeline.jig` *(new)*
- **Checklist**:
  - Run 4 producer threads + 4 consumer threads transferring and mutating 100,000 `ByteBuf` messages through `Channel(ByteBuf)` compiled with `-fsanitize=thread` (TSan).
- **Done**: Exits `0` with `0` data race warnings and `0` leaks.

### Milestone M46: `epoll`/`kqueue` Reactor, IPv6/UDP/Unix Sockets & `resp_kv` v4.0

#### `T46.1` — `runtime/jig_os.c` `epoll`/`kqueue`/poll & IPv6/UDP/Unix Shims `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.1
- **Files**: `runtime/jig_os.c`
- **Checklist**: Implement Linux `epoll`, macOS/BSD `kqueue`, POSIX `poll` fallback, `O_NONBLOCK`, dual-stack IPv6, UDP `sendto`/`recvfrom`, and `AF_UNIX` wrappers (omitted in `freestanding`).
- **Done**: Compiles cleanly under `cc -std=c11 -Wall -Wextra`.

#### `T46.2` — `stdlib/aio.jig` (`linear struct Poller`) & Extended `stdlib/net.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.1
- **Files**: `stdlib/aio.jig` *(new)*, `stdlib/net.jig`
- **Checklist**: Expose `Poller`, `PollInterest`, `PollEvent`, `tcp_set_nonblocking`, IPv6 TCP, `UdpSocket`, `UnixListener`, `UnixStream` under `caps(io.net)`.
- **Tests**: UDP loopback echo + `Poller` wake-up + missing `poller_close` linearity rejection.
- **Done**: Passes `jig check`, rejects `--forbid-unsafe`, and passes live runtime tests.

#### `T46.3` — Upgrade `examples/resp_kv/` to Concurrent Event-Driven v4.0 `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.2
- **Files**: `examples/resp_kv/{store,server,main}.jig`, `examples/resp_kv/store.lock.json`
- **Checklist**: Upgrade `store.jig` to resizing `DynMap(ByteBuf, ByteBuf)` (keeping Z3 verification clean) and drive concurrent non-blocking clients via `Poller` + `Arena(ClientConn)` in `server.jig`.
- **Done**: `protocol`/`store`/`router` verify with `0` refuted and `0` vacuous warnings.

#### `T46.4` — 64-Client 50k-Request Concurrent Pipelined TCP Benchmark `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §2.2
- **Files**: `tools/test_resp_kv.py`
- **Checklist**: Extend `test_resp_kv.py` with 64 concurrent async Python clients sending 50,000 pipelined requests (incl. collisions, malformed frames, abrupt disconnects), verifying FD counts and throughput.
- **Done**: `0` errors, `0` leaked FDs/PIDs, `> 50,000 req/s` on loopback.

### Milestone M47: `jig fmt`, `jig doc`, `jig bench` & Remote Content-Addressed `jig pkg`

#### `T47.1` — Comment-Preserving Idempotent `src/fmt.zig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §3.1
- **Files**: `src/fmt.zig` *(new)*, `src/main.zig`
- **Checklist**: Implement `jig fmt [--check]` preserving `///`/`//` comments and blank-line grouping.
- **Tests**: Run twice on `stdlib/*.jig` and `examples/**/*.jig`; verify second pass leaves `git diff --exit-code` clean and `interface_hash` unchanged.
- **Done**: Idempotence & semantic invariance pass 100%.

#### `T47.2` — Contract-Aware `src/docgen.zig` (HTML + `llms.txt`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §3.2
- **Files**: `src/docgen.zig` *(new)*, `src/main.zig`
- **Checklist**: Generate offline HTML docs and compact `llms.txt` contract index (stripping all `impl fn` bodies).
- **Done**: Generated docs for `stdlib/` contain zero external URLs and valid HTML structure.

#### `T47.3` — Statistical `jig bench` Runner `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §3.3
- **Files**: `src/test_runner.zig`, `src/parser.zig`, `src/ast.zig`, `src/main.zig`
- **Checklist**: Support `bench "name" caps(...) { ... }` with warmup, monotonic ns timing, and `min`/`p50`/`p99`/`max`/`ops_per_sec` JSON output.
- **Done**: `jig bench --json` runs and reports valid metrics.

#### `T47.4` — Remote Git/HTTPS Content-Addressed `src/pkg.zig` (`S68`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §3.4
- **Files**: `src/pkg.zig`, `src/loader.zig`, `src/main.zig`
- **Checklist**: Support `{ git = "...", rev = "..." }` and `{ url = "...", sha256 = "..." }` cached under `~/.jig/pkg/cache/<sha256>/`, locking `interface_hash` and `spec_lock_merkle` in `jig.lock`.
- **Tests**: Add `S68_remote_pkg_tampered_spec_merkle.jig` using local `file://` git repo/tarball, tampering one `ensures` clause inside cache and asserting `E_PKG_LOCK_MISMATCH`.
- **Done**: `S68` rejects tampering cleanly.

### Milestone M48: Full Semantic LSP & Workspace-Wide MCP Refactoring

#### `T48.1` — `textDocument/completion` in `src/lsp/server.zig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §4.1
- **Files**: `src/lsp/server.zig`, `src/driver/session.zig`
- **Checklist**: Implement `.`, `@`, and prefix completion drawing from `Session` `TypedModule` and opaque `ModuleInterfaceSummary`.
- **Done**: Completes struct fields, `Vec`/`Arena` methods, imports, caps, and builtins accurately.

#### `T48.2` — `textDocument/references` & Lock-Guarded `textDocument/rename` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §4.1
- **Files**: `src/lsp/server.zig`, `src/driver/session.zig`
- **Checklist**: Cross-module symbol references distinguishing shadowed locals/namespaces; atomic rename `WorkspaceEdit` warning/blocking when touching locked `spec fn` symbols.
- **Done**: Tested across multi-package workspace fixtures.

#### `T48.3` — Workspace MCP Tools (`jig_find_references`, `jig_rename_symbol`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §4.2
- **Files**: `src/mcp/server.zig`
- **Checklist**: Expose both tools enforcing workspace path jail (`-32001`) and `allow_relock` guard for locked specs.
- **Done**: Verified live against `src/mcp/server.zig`.

#### `T48.4` — LSP/MCP Latency & Regression Gate `[HELIUM-IMPL]`
- **Spec**: `docs/specs/18` §4
- **Files**: `tools/test_lsp.py`, `tools/test_mcp.py`
- **Checklist**: Add tests for completion, references, rename (incl. locked-spec block), and 200 completion latency samples on a 50-module workspace.
- **Done**: Both scripts pass with p99 completion latency `< 15 ms` and `0` stray PIDs.

---

## 5. Phase 4 — Z3-Verified Self-Hosting Compiler & Fixed-Point Bootstrap (Waves 19–20, `M49–M52`)

### Milestone M49: Self-Hosted Frontend Workspace (`selfhost/`) & Bit-Exact Parity

#### `T49.1` — `selfhost/jig.toml`, `diag.jig`, Zero-Copy `lexer.jig` & `Arena`-Indexed `ast.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §1.1–§1.2
- **Files**: `selfhost/jig.toml` *(new)*, `selfhost/src/{diag,lexer,ast}.jig` *(new)*
- **Checklist**: Set up standalone workspace, `docs/agent_protocol.json`-matching diagnostics, zero-copy lexer, and `AstArena` using `Arena`/`Handle`/`SliceSpan` (zero raw pointers, zero GC).
- **Done**: Compiles cleanly with `stage0` (`--backend=qbe` and `c11`).

#### `T49.2` — Full `selfhost/src/parser.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.1
- **Files**: `selfhost/src/parser.jig` *(new)*
- **Checklist**: Port full grammar (generics, const generics, `interface`, `project`/`with`, `linear`, `defer`/`errdefer`, `comptime`, `@cfg`, `extern`/`packed`, `unsafe`, `asm`, `test`/`bench`) with exact byte/line spans.
- **Done**: Parses all 200+ `.jig` files in `tests/`, `stdlib/`, `examples/`, and `selfhost/src/` with 0 spurious errors.

#### `T49.3` — `loader.jig`, `pkg.jig`, `interface_summary.jig` & `spec_lock.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.1, §1.3
- **Files**: `selfhost/src/{loader,pkg,interface_summary,spec_lock}.jig` *(new)*
- **Checklist**: Implement DFS cycle detection, `jig.toml`/Merkle `jig.lock`, and `std/sha256`-backed canonical summary & spec-lock emitters.
- **Done**: Passes `stage0` check and Z3 verification on `spec_lock.jig`.

#### `T49.4` — Frontend Shadow Parity Harness (`tools/diff_selfhost.py --phase=frontend`) `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §1.3
- **Files**: `tools/diff_selfhost.py` *(new)*, `tests/golden/soundness/S69_selfhost_summary_sha256_exact.jig` *(new)*
- **Checklist**: Compare `stage0` vs `selfhost-frontend` across 200+ files for exact `interface_hash`, `spec_lock` SHA-256, and syntax error codes/spans.
- **Done**: `S69` and `--phase=frontend` report **100%** byte-exact parity.

### Milestone M50: Z3-Verified Self-Hosted Middle-End & Deterministic IR Lowering

#### `T50.1` — Z3-Verified `selfhost/src/types.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2.1
- **Files**: `selfhost/src/types.jig` *(new)*, `selfhost/src/types.lock.json` *(new)*
- **Checklist**: Port `CapSet`, `IntMeta`, `TypePool`, and `isSendable` with formal `spec fn` + `struct invariant` proving subset transitivity, fixed primitive IDs, and borrow rejection.
- **Done**: `jig verify --forbid-unsafe --lock-specs selfhost/src/types.jig` passes with `0` refuted and `0` vacuous warnings.

#### `T50.2` — `selfhost/src/comptime_eval.jig` & `selfhost/src/sema.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2
- **Files**: `selfhost/src/{comptime_eval,sema}.jig` *(new)*
- **Checklist**: Port 3-pass type checker, generics/const-generics, Liskov interface checks, `unsafe` fence, `@cfg` pruning, and fuel-bounded `comptime` evaluator.
- **Done**: Matches `stage0` diagnostics across `tests/golden/expect-error/*`.

#### `T50.3` — `tir.jig`, `tir_lower.jig`, Z3-Verified `borrow_check.jig` & `contract_instr.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §2.1
- **Files**: `selfhost/src/{tir,tir_lower,borrow_check,contract_instr}.jig` *(new)*, `selfhost/src/borrow_check.lock.json` *(new)*
- **Checklist**: Port CFG IR, lowering, `--check-contracts`, and `borrow_check.jig` proving `classifyPlaceOverlap` reflexivity/symmetry and linear exit consumption.
- **Tests**: Add `S70_selfhost_compiler_core_z3_verified.jig`.
- **Done**: `selfhost/src/borrow_check.jig` passes `jig verify --forbid-unsafe --lock-specs` (`0` refuted).

#### `T50.4` — Deterministic `selfhost/src/mono.jig` & Middle-End Parity `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §2.2–§2.3
- **Files**: `selfhost/src/mono.jig` *(new)*, `tools/diff_selfhost.py`
- **Checklist**: Enforce strict insertion-order iteration (zero unordered HashMap emission, zero timestamps) and run `diff_selfhost.py --phase=middle`.
- **Done**: 100% error-code, span, and `--dump-mono` parity on `expect-error/*` and `S01`–`S68`.

### Milestone M51: Self-Hosted SMT Verification Engine & Native Backends

#### `T51.1` — Zero-Quantifier `selfhost/src/smt/{vcgen,tir_bridge}.jig` `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §3.1
- **Files**: `selfhost/src/smt/{vcgen,tir_bridge}.jig` *(new)*
- **Checklist**: Port `Arena(SymNode)` WP/VCGen (`inout` Havoc/`old_env`, `by(bv)`, columnar slices, `SymVal.vec`, `struct invariant`, `defer`/`errdefer`, zero `forall`/`exists`).
- **Tests**: Add `S73_selfhost_vcgen_zero_forall.jig`.
- **Done**: `! rg -n "forall|exists" selfhost/src/smt/` returns `0`.

#### `T51.2` — `z3_pipe.jig`, `model_parser.jig` & `triage.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.1
- **Files**: `selfhost/src/smt/{z3_pipe,model_parser,triage}.jig` *(new)*
- **Checklist**: Port persistent `(push 1)/(pop 1)` `z3 -smt2 -in` pipe via `stdlib/process.jig`, `.jig-cache/vc/` SHA-256 caching, COI pruning, unsat-core vacuity gate, and `k = 3` BMC triage.
- **Done**: Self-hosted verifier passes `verify-pass`, `verify-fail`, `stdlib` Z3 verify, and `S01`–`S70`.

#### `T51.3` — `selfhost/src/backend/{c11,qbe,obj_cache}.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.2
- **Files**: `selfhost/src/backend/{c11,qbe,obj_cache}.jig` *(new)*
- **Checklist**: Port hosted/freestanding C11 (embedding `runtime/jig_os.c` via `@embedFile`), QBE SSA IL, per-module `.o` incremental cache, and cross-linker driver.
- **Done**: `diff_backends.py --backends=c11,qbe` passes 100% using self-hosted backend binaries.

#### `T51.4` — `selfhost/src/backend/llvm.jig` via `translate-c` LLVM-C Bindings `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §3.2
- **Files**: `selfhost/src/backend/llvm.jig` *(new)*, `selfhost/src/backend/llvm_c.jig` *(generated by `jig translate-c`)*
- **Checklist**: Port real LLVM-18+ lowering (`with.overflow`, `noalias`, DWARF, `LLVMVerifyModule`, `LLVMTargetMachineEmitToFile`).
- **Done**: `diff_backends.py --backends=c11,qbe,llvm` passes 100% from self-hosted compiler.

### Milestone M52: Three-Stage Fixed-Point Bootstrap & Retirement of `src/codegen.zig`

#### `T52.1` — `selfhost/src/{test_runner,fmt,docgen,session,main}.jig` `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.1
- **Files**: `selfhost/src/{test_runner,fmt,docgen,session,main}.jig` *(new)*
- **Checklist**: Wire complete CLI surface (`check`, `verify`, `build`, `run`, `test`, `bench`, `fmt`, `doc`, `translate-c`, `pkg`, `lock-specs`, `interface-summary`, `serve`, `lsp`).
- **Done**: Full CLI feature parity verified against `stage0`.

#### `T52.2` — `selfhost/src/{agent,lsp,mcp}/server.jig` & Leak Stress Gate `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.1
- **Files**: `selfhost/src/{agent,lsp,mcp}/server.jig` *(new)*
- **Checklist**: Implement two-tier allocator daemons (persistent `Session` + resettable scratch arena).
- **Tests**: Add `S74_selfhost_daemon_5000_cycles_no_leak.jig` running `stress_daemon.py` for 5,000 cycles.
- **Done**: RSS drift `< 5 MB`, p99 `< 10 ms`, `0` stray PIDs.

#### `T52.3` — PATH-Jailed `tools/bootstrap_verify.py` (`stage1 -> stage2 == stage3`) `[NEON-ARCH]`
- **Spec**: `docs/specs/19` §4.2
- **Files**: `tools/bootstrap_verify.py` *(new)*, `tests/golden/soundness/S71_selfhost_zero_zig_dependency_jail.jig` *(new)*, `tests/golden/soundness/S72_selfhost_stage2_stage3_bit_identical.jig` *(new)*
- **Checklist**:
  - Compile `build/jig-stage1` with `stage0`, then construct a clean PATH excluding `zig` and hide `zig-out/`.
  - Build `jig-stage2` using `jig-stage1`, build `jig-stage3` using `jig-stage2`, assert `cmp -s build/jig-stage2 build/jig-stage3` exits `0` across `qbe`, `c11`, and (where installed) `llvm`.
- **Done**: `S71` and `S72` pass with matching SHA-256 digests.

#### `T52.4` — Retire `src/codegen.zig` & Run Endgame Master Gate `[HELIUM-IMPL]`
- **Spec**: `docs/specs/19` §4.3
- **Files**: remove `src/codegen.zig`, update `build.zig`/`tools/diff_backends.py`/`README.md`
- **Checklist**:
  - Tag frozen Zig host commit (`v5.0-last-zig-host`), remove legacy `src/codegen.zig`, execute every command in §7.8 under `JIG_BIN=./build/jig-stage2`, update `README.md` with exact live metrics, commit, and push.
- **Done**: Every Endgame Master Gate exits `0`.

---

## 6. Adversarial Soundness & Anti-Fake Trap Registry (`S51`–`S74`)

None of these traps (nor prior `S01`–`S50`) may ever be weakened:

| ID | Fixture / Test | Targeted Bug / Anti-Fake Invariant | Expected Result |
| :--- | :--- | :--- | :--- |
| `S51` | `S51_vec_leak_on_early_try.jig` | `Vec(u8)` missing `defer`/`errdefer` on `try` error return | `E_UNCONSUMED_LINEAR_VALUE` |
| `S52` | `S52_vec_push_invalidates_slice_borrow.jig` | Calls `vec_push(inout v, x)` while `v.as_slice()` is live | `E_MUT_ALIAS` |
| `S53` | `S53_comptime_infinite_loop_halted.jig` | Divergent recursion inside `comptime { ... }` | `E_COMPTIME_STEP_LIMIT` (`< 200 ms`) |
| `S54` | `S54_embed_file_path_traversal.jig` | `@embedFile("../../etc/passwd")` escaping workspace root | `E_EMBED_PATH_ESCAPE` |
| `S55` | `S55_child_proc_unwaited_leak.jig` | `proc_spawn` `ChildProcess` dropped without `wait`/`kill_and_wait` | `E_UNCONSUMED_LINEAR_VALUE` |
| `S56` | `S56_pure_fn_calls_io_proc_rejected.jig` | Calling `proc_spawn` without `caps(io.proc)` | `E_CAP_MISSING` |
| `S57` | `S57_raw_ptr_deref_outside_unsafe.jig` | Dereferencing `*i64` or calling `@ptrFromInt` outside `unsafe {}` | `E_UNSAFE_REQUIRED` |
| `S58` | `S58_raw_ptr_blocked_by_forbid_unsafe.jig` | `unsafe` pointer block compiled with `--forbid-unsafe` | `E_FORBIDDEN_UNSAFE` |
| `S59` | `S59_packed_struct_bitfield_overflow_smt.jig` | Out-of-range write to `u3` field of `packed struct(u8)` under `by(bv)` | Z3 refutes overflow |
| `S60` | `S60_extern_struct_c_abi_offset_parity.jig` | Mixed `extern struct` checked against GCC `offsetof`/`sizeof` | 100% byte-exact match |
| `S61` | `S61_incremental_obj_cache_impl_edit.jig` | Edit 1 leaf `impl fn` in 10-module workspace | `recompiled_units == 1`, same `interface_hash` |
| `S62` | `S62_llvm_narrow_overflow_and_dwarf.jig` | `LLVM` O2 `i16` multiply overflow | Traps (`RC != 0`) with exact `.jig:line` |
| `S63` | `S63_thread_spawn_mut_slice_escape.jig` | Passing mutable `[]i64` or slice view struct to `thread_spawn` | `E_THREAD_BORROW_ESCAPE` / `E_NOT_SENDABLE` |
| `S64` | `S64_channel_use_after_send_linear.jig` | Sender accesses `ByteBuf` after `chan_send(ch, buf)` | `E_USE_AFTER_SINK` |
| `S65` | `S65_join_handle_unjoined_leak.jig` | `JoinHandle` dropped without `thread_join` | `E_UNCONSUMED_LINEAR_VALUE` |
| `S66` | `S66_mutex_guard_escape_blocked.jig` | Returning or stashing guard from `with (inout g = mutex_lock(m))` | `E_REF_ESCAPE_RETURN` / `E_MUT_ALIAS` |
| `S67` | `S67_tsan_parallel_channel_pipeline.jig` | 4p/4c 100k `ByteBuf` messages under `-fsanitize=thread` | `0` data races, `0` leaks |
| `S68` | `S68_remote_pkg_tampered_spec_merkle.jig` | Tampered `ensures` inside cached remote package | `E_PKG_LOCK_MISMATCH` |
| `S69` | `S69_selfhost_summary_sha256_exact.jig` | `stage0` vs `selfhost` on generic/Liskov/linear/invariant module | Identical SHA-256 `interface_hash` & locks |
| `S70` | `S70_selfhost_compiler_core_z3_verified.jig` | Z3 verifies `selfhost/src/{types,borrow_check,spec_lock}.jig` | `0` refuted under `--forbid-unsafe --lock-specs` |
| `S71` | `S71_selfhost_zero_zig_dependency_jail.jig` | Run `jig-stage2` full CLI with no `zig` in `PATH` and no `zig-out/` | All commands exit `0` |
| `S72` | `S72_selfhost_stage2_stage3_bit_identical.jig` | `cmp -s build/jig-stage2 build/jig-stage3` | Exit `0` (identical SHA-256) |
| `S73` | `S73_selfhost_vcgen_zero_forall.jig` | `! rg -n "forall\|exists" selfhost/src/smt/` | `0` matches |
| `S74` | `S74_selfhost_daemon_5000_cycles_no_leak.jig` | `stress_daemon.py` on `jig-stage2 serve --agent` / `--mcp` | RSS drift `< 5 MB`, `p99 < 10 ms`, `0` zombies |

---

## 7. Wave-by-Wave Master Acceptance Criteria & Verification Commands

Every wave requires the standing Iron Law audit before advancing:

```bash
! rg -n "forall|exists" src/smt/vcgen.zig
python3 -m json.tool docs/agent_protocol.json > /dev/null
git diff --exit-code tests/golden/expect-error tests/golden/verify-fail \
    tests/golden/soundness/S0* tests/golden/soundness/S1* tests/golden/soundness/S2* \
    tests/golden/soundness/S3* tests/golden/soundness/S4* tests/golden/soundness/S50* \
    examples/frame_decoder.lock.json
```

### 7.1 Wave 13 Exit Gate (`M37–M38`)
- `zig build && zig build test --summary all` — `0` failures, `0` leaks.
- `python3 tools/golden_runner.py` — **100% pass**, incl. `S01`–`S54`.
- `python3 tools/diff_backends.py --backends=zig,c11,qbe` — **100% pass**, incl. `Vec`, `DynMap`, `comptime` table, `@byteSwap`/`@clz`/`@ctz`/`@popCount`, and `@embedFile`.
- `jig verify --forbid-unsafe --lock-specs` passes with `0` refuted on `stdlib/vec.jig` and `stdlib/dyn_map.jig`.

### 7.2 Wave 14 Exit Gate (`M39–M40`)
- All Wave 13 gates green; `python3 tools/golden_runner.py` incl. `S55`–`S56` (**100% pass**).
- `python3 tools/test_cli_pipeline.py` exits `0` (0 FD leaks, 0 memory leaks).
- `jig verify --forbid-unsafe --lock-specs` passes with `0` refuted & `0` vacuous on `fmt`, `str`, `sort`, `json`, `sha256`.
- `sha256("abc")` matches NIST vector across `zig`, `c11`, and `qbe`.

### 7.3 Wave 15 Exit Gate (`M41–M42`)
- All Wave 13–14 gates green; `python3 tools/golden_runner.py` incl. `S57`–`S60` (**100% pass**).
- `python3 tools/test_c_interop.py` exits `0` (zero-hand-edit `translate-c` + real C library + external C calling Jig `.so` via generated `.h`).

### 7.4 Wave 16 Exit Gate (`M43–M44`)
- All Wave 13–15 gates green; `python3 tools/golden_runner.py` incl. `S61`–`S62` (**100% pass**).
- `zig build -Denable-llvm=true && python3 tools/diff_backends.py --backends=zig,c11,qbe,llvm` — **100% pass** (55+ fixtures).
- `python3 tools/bench_vs_zig.py` confirms LLVM `--opt=fast` within `±5%` of `zig build-exe -OReleaseFast`.
- `python3 tools/test_cross_targets.py` verifies `readelf -h`/`file` headers and live `qemu-aarch64`/`wasmtime` execution.

### 7.5 Wave 17 Exit Gate (`M45–M46`)
- All Wave 13–16 gates green; `python3 tools/golden_runner.py` incl. `S63`–`S67` (**100% pass**).
- `S67` compiled with `-fsanitize=thread` reports `0` data races and `0` leaks.
- `python3 tools/test_resp_kv.py` passes 64-client 50,000-request pipelined TCP load test with `0` errors, `0` leaked FDs/PIDs, and `> 50,000 req/s`.

### 7.6 Wave 18 Exit Gate (`M47–M48`)
- All Wave 13–17 gates green; `python3 tools/golden_runner.py` incl. `S68` (**100% pass**).
- Double `jig fmt` on `stdlib/*.jig` and `examples/**/*.jig` leaves `git diff --exit-code` clean with unchanged `interface_hash`.
- `jig doc -o /tmp/jig_docs` emits valid offline HTML + `llms.txt`; `jig bench --json` passes.
- Extended `tools/test_lsp.py` and `tools/test_mcp.py` pass with `< 15 ms` p99 completion latency and `0` stray PIDs.

### 7.7 Wave 19 Exit Gate (`M49–M50`)
- All Wave 13–18 gates green; `S69` and `S70` pass.
- `python3 tools/diff_selfhost.py --phase=frontend` matches `stage0` SHA-256 byte-for-byte across 200+ files.
- `python3 tools/diff_selfhost.py --phase=middle` matches `stage0` error codes, spans, and `--dump-mono` IR 100%.
- `jig verify --forbid-unsafe --lock-specs` proves `selfhost/src/{types,borrow_check,spec_lock}.jig` with `0` refuted and `0` vacuous warnings.

### 7.8 Wave 20 / Endgame Master Release Gate (`M51–M52`)
```bash
# 1. Zero-quantifier audit across self-hosted SMT engine
! rg -n "forall|exists" selfhost/src/smt/

# 2. PATH-jailed three-stage fixed-point bootstrap (S71, S72)
python3 tools/bootstrap_verify.py --backends=qbe,c11,llvm
cmp -s build/jig-stage2 build/jig-stage3
sha256sum build/jig-stage2 build/jig-stage3

# 3. Full suite executed strictly by self-hosted jig-stage2 (no zig in PATH)
env JIG_BIN=./build/jig-stage2 python3 tools/golden_runner.py          # S01..S74 100% PASS
env JIG_BIN=./build/jig-stage2 python3 tools/diff_backends.py --backends=c11,qbe,llvm
env JIG_BIN=./build/jig-stage2 python3 tools/test_resp_kv.py           # 64-client concurrent TCP PASS
env JIG_BIN=./build/jig-stage2 python3 tools/test_c_interop.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_cross_targets.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_agent_daemon.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_lsp.py
env JIG_BIN=./build/jig-stage2 python3 tools/test_mcp.py
env JIG_BIN=./build/jig-stage2 python3 tools/stress_daemon.py          # S74: 5,000 cycles, <5MB, <10ms p99
env JIG_BIN=./build/jig-stage2 python3 tools/bench_vs_zig.py           # LLVM O3 within +-5% of Zig

# 4. Self-hosted compiler formally verifies its own core passes
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/types.jig
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/borrow_check.jig
./build/jig-stage2 verify --forbid-unsafe --lock-specs selfhost/src/spec_lock.jig
```
