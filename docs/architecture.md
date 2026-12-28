# Jig Compiler Architecture (v1.0 Target & Foundational M8 Rules)

This document defines the end-to-end **Jig v1.0** compiler architecture, intermediate representation contracts, component ownership across `src/`, and preserves the finalized Milestone 8 architectural invariants at the bottom.

---

## 1. End-to-End Compiler Pipeline (v1.0)

```mermaid
flowchart LR
    Src[".jig Source Files"] --> Lex["Lexer (lexer.zig)"]
    Lex --> Par["Parser (parser.zig)"]
    Par --> AST["AST (ast.zig)"]
    AST --> Load["Loader and DAG Cache (loader.zig / session.zig)"]
    Load --> Sum["Opaque ModuleInterfaceSummary (interface_summary.zig)"]
    Load --> Lock["SHA-256 Spec Lock (spec_lock.zig)"]
    AST --> Sema["3-Pass Sema and TypeChecker (sema.zig + types.zig)"]
    Sum --> Sema
    Sema --> TypedAST["Type-Annotated AST (ExprTypeMap)"]
    TypedAST --> Lower["TIR Lowering (tir_lower.zig)"]
    Lower --> TIR["Typed CFG IR (tir.zig)"]
    TIR --> Borrow["Borrow, Escape, and Sink Pass (borrow_check.zig)"]
    Borrow --> Bridge["SMT Bridge (smt/tir_bridge.zig)"]
    Sum --> Bridge
    Bridge --> VCG["Sound WP/VCGen (smt/vcgen.zig)"]
    VCG --> Z3["Z3 4.8.12 Solver"]
    Z3 --> Diag["Machine-First JSON Diagnostics (diag.zig)"]
    Borrow --> Mono["Monomorphizer (mono.zig)"]
    Mono --> MonoTIR["Concrete MonoTirModule"]
    MonoTIR --> ZigBE["Zig Backend (codegen.zig, legacy oracle)"]
    MonoTIR --> C11BE["C11 Backend (backend/c11.zig)"]
    MonoTIR --> QbeBE["QBE IL Backend (backend/qbe.zig)"]
    MonoTIR --> LlvmBE["LLVM-C Backend (backend/llvm.zig)"]
```

### Key Architectural Separation Points
1. **Opaque Compilation Boundary**: Importers only ever read `ModuleInterfaceSummary` (public `struct`/`enum`/`interface` headers and `spec fn` signatures, capabilities, and contracts). `impl fn` bodies never cross module boundaries during `sema`, `vcgen`, or `interface_hash` computation.
2. **Dual-Fork Verified Lowering**: Both formal verification (`smt/vcgen.zig`) and native code generation (`mono.zig` -> backends) consume the exact same validated `TirModule`, eliminating front-end drift between what is checked and what is compiled.
3. **Shared Incremental Driver**: CLI commands (`jig check`, `jig verify`, `jig build`, `jig run`), `jig serve --agent`, and `jig lsp` all execute through `src/driver/session.zig` so incremental caching and diagnostic schemas never diverge.

---

## 2. Intermediate Representation Transitions

| Stage | Representation | Key Guarantees Established | Primary Failure Codes |
| :--- | :--- | :--- | :--- |
| Parsing | `ast.Module` | Valid grammar, 12-level precedence, full declaration byte spans, no bare `anytype` | `E_SYNTAX`, `E_FORBIDDEN_ANYTYPE` |
| Module Loading | Acyclic DAG + `ModuleInterfaceSummary` | Zero circular imports (`DFS` 3-color check), immutable `interface_hash` across `impl` edits | `E_CIRCULAR_IMPORT`, `E_SPEC_LOCK_MISMATCH` |
| Type & Cap Sema | `TypePool` (`TypeId`) + `ExprTypeMap` | Homogeneous types, no implicit widening, `spec`/`impl` equivalence, `CapSet` subset, exhaustive `match`, interface conformance | `E_TYPE_MISMATCH`, `E_CAP_VIOLATION`, `E_SPEC_IMPL_MISMATCH`, `E_INTERFACE_VIOLATION`, `E_FIELD_NOT_FOUND` |
| TIR & Ownership | `tir.TirModule` (CFG `BasicBlock`s) | Valid CFG edges, transitive escape freedom, disjoint field borrowing, linear `sink` ownership, exact loop `modifies_locals` | `E_REF_ESCAPE_RETURN`, `E_REF_ESCAPE_FIELD`, `E_MUT_ALIAS`, `E_USE_AFTER_SINK` |
| Verification | `vcgen.ProofObligation[]` -> Z3 | Sound path strengthening, branch `ite` merge, loop Havoc, modular call contracts, checked overflow/div/shift/bounds, ghost `Arena(T)` | `E_SMT_POSTCONDITION_FAILED`, `E_SMT_PRECONDITION_UNPROVEN`, `E_SMT_INVARIANT_FAILED`, `E_SMT_BOUNDS_FAILED`, `E_SMT_OVERFLOW`, `E_SMT_DIV_BY_ZERO`, `E_SMT_SHIFT_OOB`, `E_SMT_TIMEOUT` |
| Monomorphization | `MonoTirModule` | Zero generics/interfaces, deterministic mangling, explicit field offsets and error-tag IDs | `E_MONO_DEPTH_EXCEEDED` |
| Codegen Backends | Zig / C11 / QBE IL / LLVM IR | Identical trap semantics, runtime ABI parity across backends | `E_CODEGEN_FAILED`, `E_BACKEND_UNSUPPORTED` |

---

## 3. Component Ownership Matrix

| File | Status | Input | Output | Core Invariant |
| :--- | :--- | :--- | :--- | :--- |
| `src/lexer.zig` | Operational (M10 fixes) | UTF-8 `.jig` bytes | `Token` stream | Zero-copy slices into source; exact line/col/byte offsets |
| `src/parser.zig` | Operational (M10/M13) | `Token` stream | `ast.Module` | Recovers at top-level decl boundaries; records full `decl_byte_end` |
| `src/ast.zig` | Operational (M10/M13) | — | AST definitions | Pure syntax; zero resolved semantic pointers |
| `src/types.zig` | **Landed Skeleton** | Names / AST type forms | `TypeId`, `CapSet` | Structural interning; cycle-safe `containsSecondClassRef` |
| `src/sema.zig` | Operational (M10 rewrite) | `ast.Module` + summaries | `TypePool` + `ExprTypeMap` | 100% static typing completed before TIR/codegen |
| `src/tir.zig` | **Landed Skeleton** | — | `TirModule`, analyses | Valid CFG indices; exact place overlap classification |
| `src/tir_lower.zig` | Planned (M11) | Typed AST | `TirModule` | Explicit short-circuit, `try`, `match`, and `LoopInfo` blocks |
| `src/borrow_check.zig` | Planned (M11) | `TirModule` + `TypePool` | Diagnostics | Zero escaping refs, zero conflicting mutable borrows, zero use-after-sink |
| `src/jir.zig` | Legacy (M1–M9) | `ast.Module` | `JirModule` | Retired once `src/tir.zig` replaces CLI lowering in M11–M12 |
| `src/smt/vcgen.zig` | **Landed Skeleton** | `VcFn` + callee `VcContract`s | `ProofObligation[]` / Z3 results | Sound Havoc, path strengthening, `ite` merge, signed/unsigned BV |
| `src/smt/tir_bridge.zig` | Planned (M12) | `TirModule` + summaries | `VcFn` | Zero silent `"0"` fallbacks; explicit `E_SMT_UNSUPPORTED_CONSTRUCT` |
| `src/smt/verifier.zig` | Legacy (M3–M9) | `JirModule` | `VerifyStats` | Retired after M12 switchover & soundness suite passes |
| `src/loader.zig` | Operational (M16 cache) | Entry path | Acyclic module graph | Deterministic DFS cycle `conflict_chain` |
| `src/interface_summary.zig` | Operational (M10 expand) | `ast.Module` | `ModuleInterfaceSummary` | SHA-256 strictly excludes `impl fn` bodies and private globals |
| `src/spec_lock.zig` | Operational (M10 expand) | `ast.Module` + manifest | SHA-256 verification | Canonicalized whitespace-insensitive contract hashing |
| `src/diag.zig` | Operational (M16 expand) | Diagnostic events | JSON / human text | Conforms strictly to `docs/agent_protocol.json` |
| `src/driver/session.zig` | Planned (M16) | File path / buffer | Cached artifacts | Two-tier allocator (`GPA` cache + resettable request `Arena`) |
| `src/agent/server.zig` | Operational (M16 rewrite) | Stdio JSON-RPC 2.0 | RPC responses | Atomic AST-span `patch_impl`/`patch_batch` with rollback |
| `src/lsp/server.zig` | Planned (M17) | `Content-Length` stdio | LSP responses | Shares `Session` with daemon; debounced Z3 diagnostics |
| `src/mono.zig` | Planned (M18) | `TirModule[]` + `TypePool` | `MonoTirModule` | Reachability-driven specialization; concrete ABI layouts |
| `src/codegen.zig` | Operational (legacy oracle) | `JirModule` / `MonoTir` | `.zig` + native exe | Reference oracle in `tools/diff_backends.py` |
| `src/backend/c11.zig` | Planned (M19) | `MonoTirModule` | `.c` + native exe | Zero Zig dependency; UB-free checked overflow emission |
| `src/backend/qbe.zig` | Planned (M20) | `MonoTirModule` | `.ssa` + native exe | Default fast native backend (`< 15 ms` build target) |
| `src/backend/llvm.zig` | Planned (M20) | `MonoTirModule` | LLVM IR + native exe | Optional `-O3` + DWARF optimizing backend |

---

## 4. Memory Allocation & Lifetime Discipline

Every compiler surface enforces explicit allocator separation:
1. **One-Shot CLI (`src/main.zig`)**: Single `std.heap.ArenaAllocator` over `page_allocator`, freed cleanly at process exit.
2. **Long-Lived Daemons (`src/driver/session.zig`, `agent/server.zig`, `lsp/server.zig`)**:
   - **Cache Allocator (`std.heap.GeneralPurposeAllocator`)**: Owns only persisted source texts, `ModuleInterfaceSummary` JSON/structs, and SHA-256 `spec_hash` maps. Replaced entries are freed immediately on invalidation.
   - **Request Arena (`std.heap.ArenaAllocator`)**: Owns ASTs, `TypePool` locals, `TirModule` blocks, SMT query strings, and JSON serialization buffers for a single request. Cleared via `req_arena.reset(.retain_capacity)` in a `defer` block at the end of every RPC/LSP request.
3. **Subprocess Hygiene**: Every Z3 child process closes `stdin` cleanly before reading `stdout`, enforces a per-obligation timeout (`--timeout-ms`), and is reaped via `child.wait()` to prevent zombie processes.

---

# Jig Architecture Notes (Milestone 8 Finalized Rules)

This document records the three finalized architectural invariants governing Jig v0.2 (Milestone 8).

## 1. Hybrid Integer Overflow Semantics (`Int` + Auto-Obligations, Lazy `BitVec(N)`)

- **Default SMT Mode (Hybrid `Int`)**: Variables use unbounded mathematical `Int` so linear/non-linear integer arithmetic (e.g., `RingBuf` capacity math, division, modulo) remains fast without 64-bit bit-blasting timeouts.
- **Automatic Obligations (No Manual `requires` Needed)**: The JIR-to-SMT lowering automatically injects fixed-width bounds for typed integer parameters (`i8`..`i64`, `u8`..`u64`, `usize`) and generates automatic proof obligations for:
  - Non-zero divisor on `/` and `%` (`E_SMT_DIV_BY_ZERO`).
  - No signed/unsigned overflow on standard `+`, `-`, `*` (`E_SMT_OVERFLOW`).
- **Lazy `BitVec(N)` Mode**: A function switches lazily to exact SMT-LIB2 `(_ BitVec N)` encoding **only** when its body uses bitwise operators (`&`, `|`, `^`, `<<`, `>>`) or explicit wrapping arithmetic (`+%`, `-%`, `*%`).
  - Shifts `<<` / `>>` automatically emit valid shift-width obligations (`0 <= shift < N`, `E_SMT_SHIFT_OOB`).
  - Per-function timeouts (`--timeout-ms=<N>`) are strictly enforced; `unknown` / timeout always emits `E_SMT_TIMEOUT` rather than silently passing.

## 2. Definition-Site Parametric Generics + Backend Monomorphization

- Parameterized structs and functions declare explicit structural interface constraints (e.g., `struct Box(T: Interface)`, `spec fn id(T: Interface)(in x: T) -> T caps(pure);`, `impl fn id(T: Interface)(in x: T) -> T caps(pure) { ... }`). Bare `anytype` remains strictly forbidden in Safe code.
- **Decoupled Checking**: Sema and Z3 check each generic definition **exactly once** at its definition site against its `Interface` constraints.
- **O(1) Call-Site Validation**: Each call/instantiation `foo(ConcreteType)(args...)` checks only that `ConcreteType` satisfies the declared `Interface` (`E_INTERFACE_VIOLATION` if missing).
- **Zero-Cost Codegen**: The Zig backend lowers generic declarations to `comptime T: type` Zig definitions for monomorphized native performance.

## 3. Opaque Cross-Module Compilation (`alias.func()` + Interface Summaries)

- Imports support both `import alias = "mod.jig";` and `const alias = @import("mod.jig");`. Circular dependencies are rejected via DFS cycle detection (`E_CIRCULAR_IMPORT`).
- **No Global AST Merging**: Each `.jig` file is an independent compilation unit that emits a lightweight JSON **Module Interface Summary** containing only:
  - Public `struct` definitions, `interface` declarations, and `spec fn` signatures/contracts (`caps`, `requires`, `ensures`).
  - **`impl fn` bodies are strictly excluded.**
- The summary's `interface_hash` (SHA-256) covers only the public interface and specs. Modifying a callee module's `impl` body produces an identical `interface_hash`, preventing cache invalidation in importers.
- Imported symbols are referenced via canonical `(module_id, decl_id)` keys. Codegen emits **one `.zig` file per `.jig` module**, linked natively by `zig build-exe`.
