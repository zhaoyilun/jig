# Jig (`.jig`) — AI-Native Zero-GC Systems Language

Jig is a minimal, explicit, zero-GC systems programming language designed for AI-assisted programming. It combines Zig-like syntax, compiler-enforced capability tracking, second-class references with escape and aliasing prevention, physically separated contracts (`spec fn` / `impl fn`), real Z3 SMT verification, generational `Arena(T)` / `Handle(T)`, and a persistent stdio JSON-RPC 2.0 agent daemon.

## Current Status (Milestones 0–7 Complete)

| Milestone | Scope | Status |
| :--- | :--- | :--- |
| M0 + M1 | Scaffold, Lexer/Parser, Eager Sema, `unsafe` fence, `--forbid-unsafe`, transitive `caps(...)`, `--lock-specs`, Zig Lowering | Complete (`17/17` golden) |
| M2 | Second-class ref escape (`E_REF_ESCAPE_FIELD`, `E_REF_ESCAPE_RETURN`), mutable aliasing (`E_MUT_ALIAS`), generational `Arena(T)` / `Handle(T)` | Complete (`21/21` golden + unit test) |
| M3 | Real `z3 -smt2` SMT contract verifier (`requires`/`ensures`/`old`/`result`), `(get-model)` counterexamples, `RingBuf.pushSlice` | Complete (`25/25` golden) |
| M4 | Persistent `jig serve --agent` stdio JSON-RPC 2.0 daemon (`check`, `verify`, `get_spec`, `patch_impl`, `build`) | Complete (`34.51 ms` closed loop) |
| M5 | Multi-file `import` + `E_CIRCULAR_IMPORT`, struct methods (`Type.method`), `!T`/`try`/`error.X`, real Z3 `while` loop invariants | Complete (`30/30` golden) |
| M6 | Constrained `interface` checking (`E_INTERFACE_VIOLATION`) + real Z3 `(Array Int Int)` slice bounds (`E_SMT_BOUNDS_FAILED`, `proven_bounds`) | Complete (`33/33` golden) |
| M7 | End-to-end verified `examples/frame_decoder.jig` (`--forbid-unsafe` + `--lock-specs` + Z3 `4/4` proved + native run) | Complete |
| M8 | Hybrid `Int` auto-obligations (`E_SMT_OVERFLOW`, `E_SMT_DIV_BY_ZERO`) + lazy `BitVec(N)` (`E_SMT_SHIFT_OOB`), definition-site generics (`comptime T: type`), opaque cross-module `alias.func()` + `interface-summary` | Complete (`40/40` golden) |
| M9 | Transitive DAG cross-module codegen (`A->B->C` & diamond dedup), 3-node cycle detection, full definition-site generic signature/cap/contract verification | Complete (`46/46` golden) |

## CLI Commands

```bash
jig check      <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>]
jig verify     <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>] [--timeout-ms=<N>]
jig build      <file.jig> [-o <output>]   [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>]
jig run        <file.jig>                 [--forbid-unsafe] [--lock-specs=<manifest>]
jig lock-specs <file.jig> [-o <specs.lock.json>] [--format=json]
jig interface-summary <file.jig>
jig serve --agent
```

## Verified vs. Not Yet Implemented (Honest Boundary)

**Implemented and tested:**
- Zero-copy Lexer, recursive-descent Parser, Eager Sema, JIR, Zig 0.13.0 native lowering
- Safe global `var` ban (`E_GLOBAL_MUT_VAR`), `unsafe { ... }` fence & `--forbid-unsafe`, bare `anytype` ban (`E_FORBIDDEN_ANYTYPE`)
- Transitive capability propagation (`E_CAP_VIOLATION`) with `conflict_chain`
- Second-class reference escape (struct field & return) and mutable aliasing (`E_MUT_ALIAS`) checks
- Generational `Arena(T)` / `Handle(T)` stdlib (`stdlib/arena.zig`)
- SHA-256 `spec-lock` manifest generation & tamper rejection (`E_SPEC_LOCK_MISMATCH`)
- Real Z3 (`4.8.12`) SMT verification for `requires`/`ensures`/`old`/`result`, `while` loop invariants (base + induction), and `(Array Int Int)` slice index bounds (`proven_bounds` counter)
- Multi-file `import` cycle detection (`E_CIRCULAR_IMPORT`), struct methods (`Type.method`), explicit `!T` / `try` / `error.X`, constrained `interface` checks (`E_INTERFACE_VIOLATION`)
- Persistent stdio JSON-RPC 2.0 agent daemon with in-memory cache and atomic `patch_impl`

**Not yet implemented / remaining boundaries:**
- Cross-module symbol validation is based on direct-import `ModuleInterfaceSummary` (no automatic transitive re-export type aliases yet)
- Definition-site generic Z3 verification covers parameterized integers and explicit `requires`/`ensures` (abstract generic field axioms for `x.v` are not yet injected)
- Monomorphized generic `struct<T>` / `fn<T: Interface>` codegen (currently structural interface checking is enforced at call sites)
- Richer SMT path-sensitivity for complex nested loops, bit-vectors (overflow/shift semantics), and automatic `invariant` inference
- LSP / editor integration and `patch_impl` multi-function transaction rollback
