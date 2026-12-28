# Spec 19 — 100% `--forbid-unsafe`, Zero-LLVM Self-Hosting Compiler (`selfhost/`) & Three-Stage Bootstrap (M47–M50)

This specification defines the final architectural milestone of Jig: rewriting the complete Jig compiler, quantifier-free SMT verifier, Proof-Directed `C11` & fast `QBE` dual backends, formatter, `llms.txt` contract doc generator, test runner, and LSP/Agent/MCP daemons in **100% safe `--forbid-unsafe` `.jig`** inside `selfhost/`, formally verifying its core soundness passes with Z3, proving deterministic three-stage fixed-point self-hosting (`sha256(build/jig-stage2) == sha256(build/jig-stage3)`) with **zero C++ / `libLLVM` / `zig` dependency**, and retiring the prototype Zig transpiler `src/codegen.zig`.

---

## 1. Self-Hosted Workspace & Bit-Exact Frontend Parity (M47 — Wave 18)

### 1.1 Pure Safe-Core Workspace Structure (`selfhost/jig.toml`)
`selfhost/` is a standalone multi-module Jig workspace enforcing **zero raw pointers and zero `unsafe` blocks** across every compiler analysis, verification, IR lowering, and C11/QBE codegen module (`S69`):
```text
selfhost/
├── jig.toml                     # [policy] forbid_unsafe = true (core); require_spec_lock = true
├── jig.lock
└── src/
    ├── diag.jig                 # docs/agent_protocol.json-compliant JSON & human diagnostics
    ├── lexer.jig                # zero-copy tokenizer (@borrows(source))
    ├── ast.jig                  # Arena-indexed AST nodes + Handle(...) references
    ├── parser.jig               # full v4 recursive-descent parser with exact decl byte spans
    ├── loader.jig               # DFS cycle detection (E_CIRCULAR_IMPORT) & std/<pkg> resolution
    ├── pkg.jig                  # jig.toml parser, offline vendor, --frozen-lockfile & Merkle jig.lock
    ├── interface_summary.jig    # opaque SHA-256 summary builder (stdlib/sha256.jig)
    ├── spec_lock.jig            # canonical spec-lock manifest builder & tamper detector (Z3-verified!)
    ├── types.jig                # CapSet bitset lattice & interned TypePool (Z3-verified!)
    ├── comptime_eval.jig        # fuel-bounded pure comptime evaluator & @cfg pruning
    ├── sema.jig                 # 3-pass type checker, generics, Liskov interfaces, unsafe fence
    ├── tir.jig                  # CFG Typed IR, Place algebra, linear sink dataflow
    ├── tir_lower.jig            # AST -> validated TIR lowering
    ├── borrow_check.jig         # escape, disjoint-borrow & linear checks (Z3-verified!)
    ├── contract_instr.jig       # --check-contracts runtime instrumentation pass
    ├── mono.jig                 # deterministic insertion-ordered reachability monomorphizer
    ├── c_translate.jig          # C header -> extern "c" translator (pure text/AST, zero FFI!)
    ├── smt/
    │   ├── vcgen.jig            # quantifier-free WP/VCGen + ProvedSiteSet (Arena(SymNode), 0 forall!)
    │   ├── tir_bridge.jig       # TypedModule -> VcFn bridge
    │   ├── z3_pipe.jig          # persistent (push)/(pop) z3 -smt2 -in via stdlib/process.jig
    │   ├── model_parser.jig     # counterexample unmangler & aggregate grouper
    │   └── triage.jig           # k=3 Havoc-free BMC triage & unsat-core vacuity gate
    ├── backend/
    │   ├── c11.jig              # Proof-Directed C11 backend (restrict + Z3 check elision, freestanding)
    │   ├── qbe.jig              # Fast native QBE SSA IL backend (+ Z3 check elision)
    │   └── obj_cache.jig        # per-module .o SHA-256 incremental cache & cross-linker driver
    ├── test_runner.jig          # native test, Bennet structured fuzz, --replay-ce, @example
    ├── fmt.jig                  # canonical comment-preserving idempotent formatter
    ├── docgen.jig               # token-minimal llms.txt contract index generator
    ├── session.jig              # two-tier allocator incremental workspace session
    ├── agent/server.jig         # stdio JSON-RPC 2.0 agent daemon
    ├── lsp/server.jig           # Content-Length LSP server (completion/references/rename)
    ├── mcp/server.jig           # native MCP stdio server
    └── main.jig                 # CLI entrypoint (thin shell over stdlib/{fs,process,args,env,io})
```

*(Notice what is intentionally absent: zero `backend/llvm.zig`, zero `unsafe_ffi` C++ bindings, zero raw pointer arithmetic inside compiler passes!)*

### 1.2 Zero-GC Recursive AST Design
`selfhost/src/ast.jig` models recursive syntax trees cleanly using generational arenas:
- `pub struct AstArena { exprs: Arena(ExprNode), stmts: Arena(StmtNode), types: Arena(TypeNode), decls: Arena(DeclNode) }`
- Child links are value-typed `Handle(...)` indices inside `Vec(Handle(...))` lists.
- Lexemes are `SliceSpan { start: usize, len: usize }` offsets into immutable source bytes.
- Result: O(1) bulk cleanup, zero GC, zero `'a` lifetimes, zero raw pointers, and complete determinism across runs.

### 1.3 Frontend Shadow Parity Harness (`tools/diff_selfhost.py --phase=frontend`, `S67`)
Runs `stage0` (`zig-out/bin/jig`) vs `selfhost-frontend` across every `.jig` file in `tests/`, `stdlib/`, `examples/` (including `examples/jig_pi/core/*.jig` and `examples/resp_kv/*.jig`), and `selfhost/src/` (220+ files):
- `interface-summary` JSON and `interface_hash` SHA-256 digests: **100% byte-for-byte identical**.
- `lock-specs` JSON manifests and per-spec SHA-256 hashes: **100% byte-for-byte identical**.
- Lexer/parser error codes and byte spans on malformed syntax fixtures: **100% identical**.

---

## 2. Z3-Verified Self-Hosted Middle-End & Deterministic IR Lowering (M48 — Wave 18)

### 2.1 Verified Compiler Core (`S68`)
Jig's self-hosted compiler formally proves critical soundness invariants of its own implementation using Z3 (`--forbid-unsafe --lock-specs` with locked `.lock.json` manifests):

| Self-Hosted Module | Verified Formal Properties (`spec fn` + `struct invariant`) |
| :--- | :--- |
| `selfhost/src/types.jig` | `CapSet.isSubsetOf` reflexivity/transitivity/monotonicity (`pure` subset laws); `TypePool` fixed primitive IDs (`0..20`) never overwritten; `IntMeta.fitsLiteral` range soundness |
| `selfhost/src/borrow_check.jig` | `classifyPlaceOverlap` reflexivity & symmetry; disjoint struct field projections never falsely conflict or miss identical roots; `checkSinkLinearity` rejects unconsumed linear handles on every exit path and forbids double-sink |
| `selfhost/src/spec_lock.jig` | Canonical hash length (`64` hex chars), tamper comparison rejects any differing single byte, and `require_spec_lock` rejects missing manifests cleanly |

*CI Requirement*: All three modules verify with **0 refuted obligations** and **0 vacuous warnings** under BOTH `stage0` and `jig-stage2`.

### 2.2 Strict Determinism Rules (Required for `stage2 == stage3`)
1. **No randomized hash seeds**: `DynMap` / FNV-1a uses a fixed constant offset basis (`0xcbf29ce484222325`) with zero OS entropy.
2. **Insertion-ordered iteration**: Every emitted C11, QBE IL, symbol table, `mono`, or JSON structure iterates over an explicit `Vec(Key)` insertion list — never over hash-bucket order or pointer addresses.
3. **Zero embedded timestamps or PIDs**: Symbol names, temp artifact paths, and `.o` cache metadata derive strictly from deterministic counters and content SHA-256 hashes.
4. **Canonical formatting**: Deterministic integer/float/string escaping across runs.

### 2.3 Middle-End Shadow Parity (`tools/diff_selfhost.py --phase=middle`)
- Runs `stage0` vs `selfhost-middle` on every `tests/golden/expect-error/*` and `S01`–`S66` fixture: **100% matching error codes (`E_*`) and primary line/column spans**.
- Compares `--dump-mono` canonical monomorphized IR on all `tests/diff/` fixtures: **100% structurally identical**.

---

## 3. Self-Hosted Quantifier-Free VCGen & Dual Proof-Directed `C11`/`QBE` Backends (M49 — Wave 19)

### 3.1 SMT Engine (`selfhost/src/smt/*`)
- Built over `Arena(SymNode)` + `Vec(Obligation)` + `ByteBuf` SMT-LIB2 emitters.
- **Anti-quantifier invariant (`S71`)**: `! rg -n "forall|exists" selfhost/src/smt/` returns **0 matches**.
- Persistent `z3 -smt2 -in` subprocess managed by `stdlib/process.jig`'s `linear struct ChildProcess` (`defer proc_kill_and_wait(z3_proc)`), preserving `(push 1)/(pop 1)` incremental queries, `:rlimit`, `:smt.random_seed 0`, backward COI pruning, ExVerus `k = 3` BMC triage, unsat-core vacuity gate, `.jig-cache/vc/` cache, and `ProvedSiteSet` emission for Proof-Directed codegen.

### 3.2 Dual Minimal-TCB Backends (`selfhost/src/backend/*`)
- **`c11.jig`**: emits UB-free ISO C11 (hosted + freestanding) with **borrow-driven `restrict`** and **`--opt=proven` Z3 check elision**, embedding `runtime/jig_os.c` via `@embedFile("../../runtime/jig_os.c")`.
- **`qbe.jig`**: emits fast native QBE SSA IL (`w`/`l`/`s`/`d`, `128`-bit helpers, aggregates, DWARF `.file`/`.loc`, and `--opt=proven` check elision).
- **`obj_cache.jig`**: emits per-module `.o` files into `.jig-cache/obj/<target>-<backend>-<opt>/` and drives the cross-linker.

---

## 4. Three-Stage Fixed-Point Bootstrap, `--forbid-unsafe` Audit & Retirement of `src/codegen.zig` (M50 — Wave 19)

### 4.1 Remaining Tooling & Daemons (`selfhost/src/`)
Port `test_runner.jig`, `fmt.jig`, `docgen.jig` (`llms.txt`), `c_translate.jig`, `session.jig`, `agent/server.jig`, `lsp/server.jig`, `mcp/server.jig` (verified under `stress_daemon.py` for 5,000 cycles, RSS drift `< 5 MB`, `p99 < 10 ms`, `0` stray PIDs — `S72`), and `main.jig`.

### 4.2 PATH-Jailed Three-Stage Bootstrap Protocol (`tools/bootstrap_verify.py`, `S70`)
```text
Stage 0: zig-out/bin/jig (Zig 0.13.0 host compiler)
    │
    │  stage0 build selfhost/src/main.jig --backend=qbe -o build/jig-stage1
    ▼
Stage 1: build/jig-stage1 (pure Jig binary, zero libLLVM, built by Zig host)
    │
    │  [ANTI-CHEAT JAIL: remove `zig` from PATH, rename/hide `zig-out/`, clean env]
    │  jig-stage1 build selfhost/src/main.jig --backend=qbe -o build/jig-stage2
    ▼
Stage 2: build/jig-stage2 (pure Jig binary, built by jig-stage1)
    │
    │  [SAME ANTI-CHEAT JAIL: zero `zig`, zero `stage0`]
    │  jig-stage2 build selfhost/src/main.jig --backend=qbe -o build/jig-stage3
    ▼
Stage 3: build/jig-stage3 (pure Jig binary, built by jig-stage2)
    │
    └── ASSERT: cmp -s build/jig-stage2 build/jig-stage3  ==>  exit 0 (S70)
                sha256(build/jig-stage2) == sha256(build/jig-stage3)
```
Validates both `--backends=qbe` and `--backends=c11`.

**`--forbid-unsafe` Core Audit (`S69`)**: Every module in `selfhost/src/` outside the thin `main.jig` OS shell invocation (`fs`/`process`/`args`/`env`/`io` capabilities) must pass `jig-stage2 check --forbid-unsafe` with `0` `unsafe` blocks and `0` raw pointer types.

### 4.3 Retirement of Prototype `src/codegen.zig`
Once `jig-stage2` passes **100%** of the Endgame Master Gate ([WAVE13_19_EXECUTION_PLAYBOOK.md](../playbooks/WAVE13_19_EXECUTION_PLAYBOOK.md) §7.4):
1. Tag the final Zig host commit `v5.0-last-zig-host` in Git history for reproducible bootstrap auditing.
2. Remove the legacy Zig transpiler `src/codegen.zig` (keeping `--link-zig` optional only as a user-facing ecosystem bridge if `zig` is installed on the user's host).
3. Update `tools/diff_backends.py` default backends to `--backends=c11,qbe` (testing both `--opt=safe` and `--opt=proven`).
4. Promote `build/jig-stage2` as the default `jig` compiler artifact and update `README.md` with exact live metrics.
