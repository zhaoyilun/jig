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
