# Jig (`.jig`) — AI-Native Zero-GC Systems Language

Jig is a minimal, explicit, zero-GC systems programming language designed for AI-assisted programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape prevention, physically separated contracts (`spec fn` / `impl fn`), lightweight Z3 SMT verification, and a machine-first JSON/JSON-RPC agent protocol.

## 1. Environment Probe Results (Milestone 0)

Probed on `2026-12-20` in the current Linux container:

| Component | Status | Version / Details |
| :--- | :--- | :--- |
| OS | Detected | Debian GNU/Linux 12 (bookworm), Kernel `6.12.117+` x86_64 |
| CPU | Detected | 2 vCPUs |
| Memory | Detected | 7.8 GiB total (`7.0 GiB` available) |
| Disk (`/working_dir`) | Detected | 20G total, 527M used, 20G available (3%) |
| `zig` | **MISSING** | Not installed; not present in Debian bookworm `apt` repositories |
| `z3` | **MISSING** | Not installed; available via `apt` (`4.8.12-3.1` in `bookworm/main`) |
| `rustc` / `cargo` | **MISSING** | Not installed |
| `git` | Found | `2.39.5` |
| `gcc` | Found | `12.2.0` (Debian 12.2.0-14+deb12u1) |
| `python3` | Found | `3.11.2` (`z3` Python bindings not installed) |

> **Status:** Milestone 0 **design & blueprint docs** are complete. Package installation and Milestone 1 compiler implementation are **paused pending user confirmation** because both essential tools (`zig` and `z3`) are missing.

## 2. Core Design Invariants

1. **Zig-like Minimal Frozen Syntax**: No implicit control flow, no exceptions, no operator overloading, no implicit numeric/type conversions, no cyclic imports, bounded pure `comptime` only, and no bare `anytype` in Safe code.
2. **Explicit `unsafe` Fence & Second-Class References**: All unsafe operations require `unsafe { ... }` and can be banned globally with `--forbid-unsafe`. Parameters use explicit ownership/borrowing modes (`in`, `inout`, `sink`). References and slices may not escape into struct fields, heap allocations, or return values except via `Arena(T)` / `Handle(T)`.
3. **Compiler-Enforced Capability System**: Every function declares its effect set (`caps(pure)`, `caps(alloc)`, `caps(alloc, io.fs)`, etc.). Callers must possess a superset of every callee's capabilities. Safe code forbids module-level mutable `var`.
4. **Physical Spec / Impl Separation**: Specifications (`spec fn`) and implementations (`impl fn`) are physically distinct declarations. Contracts support `requires`, `ensures`, `old(...)`, and `result`. `--lock-specs` enforces spec immutability so agents may only patch `impl fn` bodies.
5. **Eager Sema + JIR + Real Z3 L2 Verification**: Declaration-level eager semantic analysis lowers typed AST to Jig Intermediate Representation (JIR). Proof obligations are dispatched to a real Z3 solver (`z3 -smt2` or native bindings) with counterexample extraction. **No mocking.**
6. **Machine-First Protocol**: `--format=json` and `jig serve --agent` (JSON-RPC 2.0 over stdio) expose structured diagnostics containing `decl_id`, `error_code`, `conflict_chain`, `counterexample`, and `context_slice`, plus atomic `patch_impl` edits.

## 3. Recommended Repository Layout

```text
jig/
├── README.md                  # Project overview, probe results, invariants, roadmap
├── build.zig                  # Primary compiler build graph (once Zig is installed)
├── docs/
│   ├── grammar.ebnf           # Frozen formal grammar for Jig v0.1
│   ├── agent_protocol.json    # JSON Schema & JSON-RPC 2.0 spec for agent tooling
│   └── spec_lock_format.md    # Spec hash & lockfile specification (Milestone 1)
├── src/
│   ├── main.zig               # CLI entrypoint (check, verify, build, serve --agent)
│   ├── diag.zig               # Structured diagnostics & JSON serializer
│   ├── lexer.zig              # Zero-copy tokenizer with exact byte/line spans
│   ├── ast.zig                # Immutable AST node definitions
│   ├── parser.zig             # Recursive-descent parser matching docs/grammar.ebnf
│   ├── sema.zig               # Eager decl-level type, escape, unsafe, & caps checker
│   ├── spec_lock.zig          # SHA-256 spec hashing & --lock-specs verifier
│   ├── jir.zig                # Typed Jig IR & control-flow/SSA-lite lowering
│   ├── smt/
│   │   ├── smtlib.zig         # SMT-LIB2 encoder (requires/ensures/old)
│   │   └── z3_runner.zig      # Real Z3 subprocess runner + counterexample parser
│   ├── codegen/
│   │   └── zig_backend.zig    # Safe Zig lowering backend
│   └── agent/
│       ├── rpc.zig            # JSON-RPC 2.0 stdio server
│       └── patch_impl.zig     # Bounded AST-scoped impl patching with spec-lock check
├── tools/
│   └── golden_runner.py       # Golden test runner supporting `pass` & `expect-error`
└── tests/
    └── golden/
        ├── pass/              # Valid .jig programs verified end-to-end
        └── expect-error/      # Negative tests checking exact error_code & decl_id
```

## 4. Milestone Roadmap

- **Milestone 0 (Current — Docs Complete)**: Environment probe, repo blueprint, `docs/grammar.ebnf`, `docs/agent_protocol.json`. Build system & golden runner scaffolded once toolchain decision is confirmed.
- **Milestone 1**: Lexer, Parser, Eager Sema, `unsafe` fence, second-class reference escape checks, `caps(...)` propagation, `--lock-specs`, Zig lowering backend, and ≥15 real golden tests (`pass` + `expect-error`).
- **Milestone 2**: JIR lowering, real Z3 SMT-LIB2 verification for `requires`/`ensures`/`old(...)`, counterexample extraction, and `context_slice` generation.
- **Milestone 3**: `jig serve --agent` JSON-RPC server with `patch_impl` closed-loop repair and benchmark suite.

## 5. Anti-Cheat Discipline

- Never mock Z3 or stub SMT verification results to appear green.
- Never bypass type, second-class reference escape, `unsafe`, or capability checks.
- All golden tests and verification runs must execute against the real compiler and solver binaries.
