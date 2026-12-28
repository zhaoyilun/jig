# Route B: True Full Self-Hosting & Zig-Parity Execution Playbook

**Architectural Mandate (Locked by Project Owner)**
1. **True Full Self-Hosting (Route B)**: Permanently delete the Stage-0 `build/selfhost_main.c` shortcut in `selfhost/src/main.jig` so `jig-stage1` and `jig-stage2` compile all reachable `selfhost/src/*.jig` and `stdlib/*.jig` modules natively from `.jig` source into fresh ISO C11 and native binaries, achieving bit-for-bit fixed-point bootstrap (`stage2.c == stage3.c` and `jig-stage2 == jig-stage3`) with `0` references to `selfhost_main.c`.
2. **Zig-Parity + Zero-LLVM Dual-Backend (`c11` + `qbe`)**: Jig is a full-featured, contract-verified systems programming language (retaining Wave 17–18 `stdlib/thread.jig`, `stdlib/sync.jig`, `stdlib/aio.jig` epoll/kqueue reactor, remote `jig pkg`, offline HTML + `llms.txt` `jig doc`, and keeping `src/codegen.zig` as a reference differential oracle). Zero LLVM dependencies (`0` refs in `build.zig`, `src/`, `selfhost/`) and zero SMT quantifiers (`0` `forall`/`exists`) remain non-negotiable invariants.

---

## Execution Status (Route B De-Bridging Complete)

| Milestone | Status | Delivered Modules & Verified Evidence |
| :--- | :--- | :--- |
| **M-B1** — Transitive Multi-File Module Graph & Topological Loader | **DONE** | `selfhost/src/mod_graph.jig` (304 LOC): DFS post-order resolver for `./`, `../`, and `std/*` -> `stdlib/<name>.jig`, cycle detection, deterministic `m<idx>_<stem>` prefixing (no stem collisions across `agent/lsp/mcp/server.jig`), wired `--dump-graph` in `selfhost/src/main.jig`. |
| **M-B2** — Full Typed Multi-Module ISO C11 Backend | **DONE** | `selfhost/src/backend/c11_types.jig` (849 LOC), `selfhost/src/backend/c11_expr.jig` (1,100 LOC), `selfhost/src/backend/c11_multi.jig` (1,208 LOC): streaming 16 KB `C11Out`, slices/subslicing/optionals/error unions (`try`/`catch`), `Arena(T)`/`Handle(T)`, `inout` pointer params & call-site `&`, `@as`, `@embedFile`, `extern fn` ABI for `runtime/jig_os.c`, sound `assert` (never elided without proof), and `selfhost/src/sema.jig:521` dead-code fix. |
| **M-B3** — Delete `build/selfhost_main.c` Bridge & True 3-Stage Fixed Point | **DONE** | Permanently deleted `build/selfhost_main.c` bridge from `selfhost/src/main.jig` and `JIG_EMIT_C` from `tools/bootstrap_verify.py`. Added hard anti-bridge assertion (`0` refs in `selfhost/src/`, file absent) and enforced bit-for-bit equality for BOTH generated C11 (`881,825` bytes, 38 modules) AND native binaries (`314,904` bytes). |
| **M-B4** — Self-Hosted SMT Verification Upgrade (Honest Soundness) | **PHASE 1 DONE** | Upgraded `selfhost/src/smt/vcgen.jig` (406 LOC) with flattened `a.b` -> `a__b` symbol auto-collection, `Bool`/`Int` sort inference, and precedence-climbing `QF_NIA` SMT-LIB2 emission (`0` quantifiers). `selfhost/src/types.jig` proved obligations rose `0` -> `13/26` while preserving honest `ok: false` until full body WP/loop-invariant lowering is added. |
| **M-B5** — Full Gate Verification (Zero-Zig Jail + Golden Suite) | **DONE** | `tools/bootstrap_verify.py --backends=c11,qbe` PASS; `zig build` & `zig build test` PASS; `tools/bench_proof_elision.py` ALL PASS; `tools/golden_runner.py` `186/186` PASS (`0` failed); Iron Law checks (`0` `selfhost_main.c` refs, `0` LLVM refs, `0` `forall`/`exists`). |

---

## Verified True 3-Stage Fixed-Point Hashes (`tools/bootstrap_verify.py --backends=c11,qbe`)

Executed inside a strict ZERO-ZIG PATH jail (`zig-out/` renamed away, `zig` absent from `PATH`, `build/selfhost_main.c` absent):

- `build/jig-stage1`: `b1f3740169df10323e83430f30b044ce0ac174f3b1d4f1cd730d4eefb4f97300`
- `build/jig-stage2.c` (`881,825` bytes, 38 modules): `b12e3f85f4765eb829167284da5372702987241a79710cd52ec982398908c9b2`
- `build/jig-stage3.c` (`881,825` bytes, 38 modules): `b12e3f85f4765eb829167284da5372702987241a79710cd52ec982398908c9b2` (**BIT-FOR-BIT IDENTICAL**)
- `build/jig-stage2` (`314,904` bytes): `2d42d0a077a9ec596be73690c22ee7bd8280014b12aff7b42b3253c8bc8bca57`
- `build/jig-stage3` (`314,904` bytes): `2d42d0a077a9ec596be73690c22ee7bd8280014b12aff7b42b3253c8bc8bca57` (**BIT-FOR-BIT IDENTICAL**)

## Remaining Follow-On Polish (Post-Route-B)
1. **M-B4 Phase 2**: Extend `selfhost/src/smt/vcgen.jig` with full function-body symbolic WP, branch path-conditions, and loop invariants so `jig-stage2 verify --forbid-unsafe --lock-specs` reaches `smt_proved == smt_obligations` (`ok: true`) on `types.jig`, `borrow_check.jig`, and `spec_lock.jig`.
2. **M-B5 Full Cutover**: Expand `selfhost/src/backend/qbe.jig` and `selfhost/src/{lsp,mcp,agent}/server.jig` to full parity so `JIG_BIN=./build/jig-stage2 python3 tools/golden_runner.py` passes all `186/186` tests directly.
