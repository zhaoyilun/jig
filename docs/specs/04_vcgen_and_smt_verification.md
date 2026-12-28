# Spec 04 — Sound WP / Symbolic VCGen & Modular SMT Verification

This specification documents the sound verification calculus implemented in **`src/smt/vcgen.zig`**, defines the **`src/smt/tir_bridge.zig`** lowering pass that feeds it from validated `TirModule` + `ModuleInterfaceSummary` contracts, specifies signed/unsigned `BitVec(N)` and algebraic type encodings, and upgrades the Z3 counterexample decoder.

**Target Milestone**: M12 (retiring legacy shortcuts in `src/smt/verifier.zig`).

---

## 1. M3–M9 Unsoundness Closure Matrix

Every known soundness defect in the legacy `src/smt/verifier.zig` is explicitly closed in `src/smt/vcgen.zig`:

| Legacy Prototype Shortcut (`src/smt/verifier.zig`) | Soundness Impact | Resolution (`src/smt/vcgen.zig`) | Regression Test |
| :--- | :--- | :--- | :--- |
| Drops `while` mutations in `symExecBlock` (no Havoc) | **False proofs**: `drain_frames` proved `ensures result >= 0` using pre-loop `count = 0`! | Step C allocates fresh `x__havoc_k` for every variable in `modifies`, assumes `invariant /\ !cond` after loop | `vcgen loop havoc proves inductive invariant and refutes pre-loop value leak` |
| Drops `.call` (`else => "0"`) | **False proofs & missing obligations**: callee `requires` never checked, return faked as `0` | Checks every callee `requires` (`E_SMT_PRECONDITION_UNPROVEN`), allocates fresh `callret_k`, assumes path-guarded callee `ensures` | `vcgen modular call verifies callee requires and assumes opaque callee ensures` |
| `symExecBlock` drops branch mutations on non-returning `if` | **Lost mutations**: state after `if (c) { x = y; }` retained old `x` | Recursive `mergeSymValIte` merges scalars, slices, and struct fields at join points | `vcgen branch mutation merges struct fields via ite` |
| Guard-clause early returns don't strengthen path condition | **False positives**: `if (i < 0 \|\| i >= buf.len) return 0; return buf[i];` failed bounds check | `!then_alive && else_alive` sets `cur_pc = else_out.pc_smt` | `vcgen guard-clause early return strengthens path condition for slice.len bounds` |
| Hardcoded `{arr}_len` identifier lookup | Unsound coupling to parameter naming convention | First-class `SymVal.slice { arr_smt, len_smt }` with `len_smt >= 0` invariant | `vcgen guard-clause early return strengthens path condition for slice.len bounds` |
| `verifyAutoArithmeticObligations` checks only `fn.ret_type` range & skips `if`/`while` | Missed intermediate `i8`/`u8` overflows inside `i64`-returning functions | Emits `arith_overflow` using each expression's own `VcType` (`min_bound`/`max_bound`) under active `pc_smt` | Adversarial Test S05 (Matrix) |
| `encodeBvExpr` unsigned-only (`bvult`, `bvlshr`) & drops negative sign on `int_lit` | Misverified signed `i8`..`i64` bitwise/wrapping code | Tracks `is_signed` per `bitvec_sort`: uses `bvneg`, `bvashr`/`bvlshr`, `bvslt`/`bvult`, `bvsdiv`/`bvudiv` | `vcgen signed vs unsigned BitVec(8) negative literal and right shift` |
| `encodeExpr` maps unknown nodes to `"0"` | Silent unsoundness on new syntax | `tir_bridge.zig` must emit `E_SMT_UNSUPPORTED_CONSTRUCT` rather than fabricating a dummy term | Adversarial Test S15 (Matrix) |

---

## 2. Existing Contract in `src/smt/vcgen.zig`

The landed skeleton provides these verified primitives:
- `VcType` & `SmtSort`: `bool_sort`, `int_sort` (with optional `min_bound`/`max_bound`), `bitvec_sort { bits, is_signed }`, `slice_sort { elem_is_bv, elem_bits }`, `struct_sort { name, fields }`.
- `VcExpr`: `int_lit`, `bool_lit`, `var_ref`, `old_ref`, `result_ref`, `slice_len`, `slice_index`, `struct_lit`, `field_access`, `unary`, `binary`, `call`.
- `VcStmt`: `var_decl`, `assign`, `if_stmt`, `while_stmt`, `assert_stmt`, `return_stmt`, `expr_stmt`.
- `SymVal` & `mergeSymValIte(allocator, cond_smt, then_v, else_v)`.
- `VcGenerator`: `init`, `generateVCs() -> []const ProofObligation`.
- `ProofObligation`: carries `fn_name`, `kind`, `error_code`, `clause_text`, `span`, and point-in-time `smt2_query`.
- `verifyFnWithZ3(allocator, func, callees, timeout_ms) -> VcRunResult`.

*Note on Point-in-Time Query Construction*: `VcGenerator.emitObligation` snapshots `self.decls` and `self.assumptions` immediately when an obligation is generated, preventing post-loop or downstream assumptions from leaking backwards into earlier checks.

---

## 3. Formal Path-Conditioned Verification Calculus

Let symbolic state be `(E, O, P, A, D)`:
- `E`: current symbolic environment (`Var -> SymVal`)
- `O`: entry snapshot environment (`old(...)` evaluation)
- `P`: active Boolean path condition (`pc_smt`)
- `A`: list of point-in-time SMT assertions (type invariants, `requires`, guarded callee `ensures`, post-loop invariants)
- `D`: list of SMT `(declare-const ...)` declarations

### 3.1 Verification Condition Shape
Every obligation `G` emitted at program point with path condition `P` generates:
```smt2
(set-option :timeout <timeout_ms>)
(set-logic <ALL | QF_BV>)
<D: all declared symbols so far>
<A: all assumptions holding so far>
(assert (not (=> P G)))
(check-sat)
(get-model)
```
- `unsat` -> **proved** (no counterexample exists under `A ∧ P`).
- `sat` -> **refuted** (Z3 model witnesses `A ∧ P ∧ ¬G`).
- `unknown` / timeout / solver error -> **`E_SMT_TIMEOUT`** (never treated as proved!).

### 3.2 Branching & Early-Return Strengthening
Given `if (c) { S1 } else { S2 }`:
1. Execute `S1` under `(E, P ∧ c)` yielding `(alive1, E1, P1)`.
2. Execute `S2` under `(E, P ∧ ¬c)` yielding `(alive2, E2, P2)`.
3. Join:
   - `alive1 ∧ alive2`: `E' = { x ↦ mergeSymValIte(c, E1[x], E2[x]) }`, `P' = P`.
   - `¬alive1 ∧ alive2`: `E' = E2`, **`P' = P2`** (strengthened by `¬c` and any guard returns inside `S2`).
   - `alive1 ∧ ¬alive2`: `E' = E1`, **`P' = P1`**.
   - `¬alive1 ∧ ¬alive2`: block terminates (`alive' = false`).

### 3.3 Hoare Loop Cut with `Modifies` Havoc
Given `while (cond) invariant I_1, ..., I_m; { body }`:
1. Compute `M = modifies(body)` (all locals assigned directly, via call destination, or via `inout` call arguments inside nested blocks).
2. **Base Case**: For each `I_k`, emit obligation `P => eval(I_k, E)` (`E_SMT_INVARIANT_FAILED`).
3. **Header Havoc**: Construct `E_hdr = E[x ↦ freshSymVal(x__havoc, ty(x)) for x ∈ M]`.
4. **Inductive Step** (isolated assumption scope `save/shrink A`):
   - Let `I_hdr = ⋀ eval(I_k, E_hdr)`.
   - Evaluate `cond_hdr = eval(cond, E_hdr)` under `P ∧ I_hdr` (checking any overflow/bounds inside the loop condition itself!).
   - Execute `body` starting from `(E_hdr, P ∧ I_hdr ∧ cond_hdr)` yielding `(body_alive, E_body, P_body)`.
   - If `body_alive`, emit obligation `P_body => eval(I_k, E_body)` (`E_SMT_INVARIANT_FAILED`) for each `k`.
   - Restore `A` to `saved_assumps_len` so body assumptions cannot leak outside the loop.
5. **Post-Loop Continuation**:
   - Set `E := E_hdr` (never pre-loop `E`!).
   - Append assumption `P => (I_hdr ∧ ¬cond_hdr)`.

### 3.4 Modular Inter-Procedural & Cross-Module Calls
For `call callee(e_1, ..., e_n)`:
1. Evaluate each `e_i` to `v_i` under active `P`.
2. Look up `callee` in `callees: StringHashMap(VcContract)`, populated from:
   - Local `spec fn` declarations (and `impl fn` contracts if no separate `spec fn`).
   - Imported `ModuleInterfaceSummary.specs` (never reading callee `impl fn` bodies!).
3. Bind `E_cal = { p_i ↦ v_i }`.
4. For each `req ∈ callee.requires`: emit obligation `P => eval(req, E_cal, emit_obs=false)` (`E_SMT_PRECONDITION_UNPROVEN`).
5. Allocate fresh typed symbol `ret = freshSymVal("callret", callee.ret_ty)`.
6. For each `ens ∈ callee.ensures`: append `P => eval(ens, E_cal, old=E_cal, result=ret)`.
7. For `inout` parameters: also Havoc the caller's argument `Place` to a fresh symbol `arg__out_k` and bind `old(p_i) = v_i`, `p_i = arg__out_k` when evaluating `ensures` (ensuring `ensures rb.len == old(rb.len) + n;` works on mutating struct methods!).

---

## 4. `src/smt/tir_bridge.zig` Lowering Design

`tir_bridge.zig` connects M11 (`TypedModule`, `TirModule`, `TirContractMap`) to `vcgen.zig`:

### 4.1 Function Verification Mode Selection (`Int` vs. `BitVec`)
1. Scan the function's `TirFn` blocks and contract expressions for any bitwise op (`&`, `|`, `^`, `~`, `<<`, `>>`) or explicit wrapping op (`+%`, `-%`, `*%`).
2. If none appear: `use_bitvec = false` (Hybrid `Int` mode with automatic `min_bound`/`max_bound` overflow and div-by-zero checks).
3. If any appear: `use_bitvec = true` (`QF_BV` mode). Wait: for **mixed-mode** functions (e.g., array indexing `buf[i]` alongside `x & 1`), emit logic `ALL` (which Z3 4.8.12 supports cleanly with mixed `Int`, `Array`, and `BitVec` sorts!) and use `int2bv` / `bv2int` at explicit boundary casts!

### 4.2 Explicit `@as(Target, expr)` Width Conversions
When converting between integer widths `(from_bits, from_signed) -> (to_bits, to_signed)` in `BitVec` mode:
- **Widening (`to_bits > from_bits`)**:
  - `from_signed == true` -> `((_ sign_extend (to_bits - from_bits)) val)`
  - `from_signed == false` -> `((_ zero_extend (to_bits - from_bits)) val)`
- **Narrowing (`to_bits < from_bits`)**:
  - `((_ extract (to_bits - 1) 0) val)`
  - In `Int` mode, if widening/unsigned conversion can lose sign or exceed `Target` bounds, emit an explicit bounds obligation unless marked wrapping.
- **Same width signedness reinterpret (`i32 <-> u32`)**: Same underlying `(_ BitVec 32)` bit pattern; only `is_signed` metadata changes for subsequent `<`, `>>`, `/`, `%`.

### 4.3 Division & Remainder Semantics Alignment (`@divTrunc` / `@rem`)
**Critical Cross-Backend Consistency Rule**:
- Jig runtime backends (Zig `@divTrunc`/`@rem`, C11 `/` and `%`, QBE `div`/`rem`, LLVM `sdiv`/`srem`) all use **truncate-toward-zero** division where `-7 / 3 == -2` and `-7 % 3 == -1`.
- In SMT-LIB2 `Int` theory, `(div a b)` and `(mod a b)` are **Euclidean** (`b > 0 => 0 <= mod < b`, so `(div (- 7) 3) == -3` and `(mod (- 7) 3) == 2`)!
- Therefore, in `tir_bridge.zig`:
  - When operands are provably non-negative (`a >= 0 && b > 0`), emit fast native `(div a b)` and `(mod a b)`.
  - Otherwise, emit the exact truncate-toward-zero helper:
    ```smt2
    (define-fun jig_div_trunc ((a Int) (b Int)) Int
      (ite (>= a 0)
        (div a b)
        (- (div (- a) b))))
    (define-fun jig_rem_trunc ((a Int) (b Int)) Int
      (- a (* b (jig_div_trunc a b))))
    ```
    *(Check: `b < 0` requires full sign-case handling: if `a >= 0` and `b < 0`, `(- (div a (- b)))`; if `a < 0` and `b < 0`, `(div (- a) (- b))`.)*
  - In `BitVec` mode, SMT-LIB2 `bvsdiv` and `bvsrem` already match truncate-toward-zero exactly!

### 4.4 Algebraic Type Encodings (`Optional`, `ErrorUnion`, `Enum`)
Extend `SmtSort` / `SymVal` in M12 to model:
1. **Optional `?T`**: `SymVal.optional { is_some_smt: []const u8, val: *SymVal }`
   - `null` -> `{ is_some = "false", val = dummy_typed_sym }`.
   - `val` coerced to `?T` -> `{ is_some = "true", val = val }`.
   - `mergeSymValIte` merges `is_some_smt` and `val` component-wise.
2. **ErrorUnion `Err!T` / `!T`**: `SymVal.err_union { err_tag_smt: []const u8, payload: *SymVal }`
   - `err_tag_smt == 0` means **Ok**; `err_tag_smt > 0` identifies the canonical global `u16` error tag ID (same numbering as `src/mono.zig`!).
   - Enables contract predicates like `is_err(result)` (`(> err_tag 0)`) and `is_ok(result)` (`(= err_tag 0)`)!
3. **Tagged Enum**: `SymVal.enum_val { tag_smt: []const u8, payload: ?*SymVal }`
   - `match` arms assert `(= tag_smt variant_idx)` on each branch path condition.

### 4.5 Unsupported Construct Rule (Iron Law #1)
If `tir_bridge.zig` encounters a construct not yet modeled in SMT (e.g., `f32`/`f64` IEEE-754 transcendental calls or `unsafe_ffi`), it **must** emit diagnostic `E_SMT_UNSUPPORTED_CONSTRUCT` (with the exact source span and AST/TIR node name) and mark the obligation unproven — **never** silently substitute `"0"`, `"true"`, or `"false"`.

---

## 5. Upgraded Counterexample Decoder (`parseZ3ModelToStructuredJson`)

Upgrade `parseZ3ModelToJson` in `src/smt/` to parse Z3 4.8.12 `(get-model)` outputs reliably:
1. **S-Expression Tokenizer** (replacing brittle line-by-line `lines.next()` splitting!): handles single-line and multi-line `(define-fun name () Sort value)` forms cleanly.
2. **BitVec Decoding**:
   - `#x00000020` -> `{ "hex": "0x20", "unsigned": 32, "signed": 32 }` (or signed two's complement when MSB is 1 and parameter `is_signed == true`, e.g., `#xfe` for `i8` -> `"signed": -2`).
   - `#b11111110` -> decoded identically via base-2 parsing.
3. **Array Formatting**: Pretty-print `(store ((as const (Array Int Int)) 0) 2 99)` into `{"default": 0, "entries": {"2": 99}}`.
4. **Source & Havoc Unmangling**:
   - Split symbols containing `__havoc_` into `"loop_state": { "<var_name>": <val> }` so LLM agents immediately distinguish loop-iteration state from function entry parameters.
   - Split `buf__arr` / `buf__len` into `"buf": { "len": <val>, "elements": ... }`.
   - Omit compiler-internal dummy symbols from top-level `"model"` unless referenced by the violated clause.
5. **Sample Upgraded JSON Counterexample**:
   ```json
   {
     "solver": "z3",
     "status": "sat",
     "violated_clause": "result == 0",
     "model": {
       "buffered": 8,
       "frame_size": 8
     },
     "loop_state": {
       "count": 1,
       "rem": 0
     }
   }
   ```
