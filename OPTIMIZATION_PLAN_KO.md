# Jig Self-Hosted Native x86-64 Compiler Optimization Plan (Phases K–O)

Baseline Anchor: `7145cea` (Phase J, Windows 11 native L3 x86-64 PE32+, 45 modules, 3-stage & parallel bit-identical SHA-256 `D802B8653195DF36945C42135E59C70A90E6A0E83FCCF45FD4207F6C6334CA93`, `985,600 B`).

Baseline Metrics (`7145cea`):
- `fib(38)`: `139.97 ms`
- `lcg(200M)`: `188.84 ms`
- `multi_local(100M)`: `48.42 ms`
- Self-host cold (`--jobs=1`): `252.77 ms` (`260.09 ms` in parallel scaling suite)
- Self-host parallel (`--jobs=6`): `186.61 ms` (`1.39x`)
- Self-host warm (`--incremental`): `129.82 ms` (`2.11x` vs initial Baseline)

---

## Phase K — Compilation Throughput, Incremental Cache Fast-Path & Parallel Scaling
1. **#1 Incremental Cache Fast-Path (`native_multi.jig`)**:
   - Move `.jig-cache/m_<hash>.obj` lookup ahead of Arena init, `parser.parse_module`, `sema.analyze_module`, and `m2_pre` construction.
   - Skip duplicate `_m<id>.obj` disk write on cache hit by passing `.jig-cache/m_<hash>.obj` directly to the linker.
2. **#2 O(E) Hash-Indexed Whole-Program DCE + LPT Parallel Scheduling (`native_multi.jig`)**:
   - Replace $O(E \times F)$ nested linear loop in `ce.f_alive` propagation with open-addressing hash lookup.
   - Replace round-robin `ti % eff_jobs` sharding with Longest-Processing-Time (LPT) greedy bin packing sorted by module source size descending.
3. **#3 Parent Export/DCE Snapshot for Parallel Workers (`native_multi.jig`)**:
   - Parent writes a compact binary snapshot of `ce` exports + `f_alive` bitmap before spawning `--mod-worker` processes; workers load the snapshot directly instead of re-reading and re-scanning all 45 `.jig` files.

## Phase L — Hot-Loop Codegen: Immediate InstSel, Peephole & Loop Inversion
4. **#4 Immediate-Operand InstSel & Register-Direct Binary Ops (`native_x64.jig`)**:
   - Emit direct `imul reg, reg, imm32` (`69 /r id`), `add/sub/and/or/xor reg, imm32`, and `lea` fusion without `push rax / pop rcx` stack round-trips when operands are register locals or 32-bit immediates.
   - Track register-resident RHS expressions to keep LCG-style nested arithmetic purely in registers.
5. **#5 Machine-Code Peephole Pass (`native_x64.jig` / `x64_enc.jig`)**:
   - Safe local peephole transformations: redundant `mov r, rax; mov rax, r` reload elimination, `mov r, 0` -> `xor r32, r32`, `add r, 1` -> `inc`, redundant `push/pop` folding.
6. **#6 Loop Inversion & 16-Byte Loop Header Alignment (`native_x64.jig`)**:
   - Transform `while (cond)` into entry guard + bottom-tested conditional back-edge (`1` branch per iteration instead of `2`).
   - Pad hot loop headers to 16-byte boundary with multi-byte NOPs when profitable.

## Phase M — Call Overhead Elimination: Multi-Arg Inline, Recursion Unroll & Shrink-Wrapping
7. **#7 Multi-Arg (1–4) Leaf Inlining + Multi-Module Enablement + 1-Level Self-Recursion Unroll (`native_x64.jig` / `x64_enc.jig`)**:
   - Extend `scan_inl0` to support 1–4 parameter pure leaf functions and enable it in both `emit_native_x64_full` and `emit_native_x64_mod_obj`.
   - Add bounded 1-level self-recursion specialization/unroll for tiny pure recursive functions (e.g., `fib`).
8. **#8 Sibling Tail-Call Optimization & On-Demand Callee-Saved / Shrink-Wrapping (`native_x64.jig`)**:
   - Generalize self-TCO to sibling tail calls (`jmp rel32` when caller/callee frame constraints allow).
   - Emit minimal callee-saved push/pop sets and defer stack frame overhead on fast early-return paths.

## Phase N — Mid-End TIR Real Optimizations & Multi-Module Integration
9. **#9 Real LICM Preheader Hoisting & Real SROA Scalar Promotion (`tir_opt.jig`)**:
   - Physically move loop-invariant pure definitions into loop preheader blocks.
   - Decompose non-escaping small struct/slice-header locals into scalar TIR locals.
10. **#10 Multi-Module TIR Backend Support (`native_tir_x64.jig` / `tir_lower.jig` / `main.jig`)**:
    - Extend `--native-tir --opt=proven` to handle Win64 ABI, XMM float locals, `inout`/slice lowering, and multi-module symbol references (`M2Meta`), verified with runnable PE32+ binaries.

## Phase O — SIMD Vectorization, Linker Merging & Line-Level Debug Info
11. **#11 SSE2 Block Primitives & Lexer Fast-Scan (`native_x64.jig` / `lexer.jig`)**:
    - Upgrade runtime `memcpy`/`memset`/`memcmp` stubs to `rep movsb`/SSE2 16-byte block loops.
    - Accelerate lexer whitespace/identifier scanning with 8-byte/SSE2 fast paths.
12. **#12 Linker `.rdata` String Merging, Read-Only ICF & `"JIGS"` Line-Table Extension (`native_link.jig`)**:
    - Deduplicate identical `.rdata` string literals across all 45 `.obj` modules and fold identical read-only helper functions (ICF).
    - Extend `"JIGS"` debug table / CodeView RSDS metadata with function/line offset records for profiler symbolication.

---

## Verification Gate (Mandatory for Every Phase)
- 3-stage bit-identical self-hosting on Windows 11: `SHA256(Stage2) == SHA256(Stage3)`.
- Parallel build determinism: `SHA256(--jobs=1) == SHA256(--jobs=4) == SHA256(--jobs=6)`.
- Exact stdout parity on `bench_fib.jig` (`39088169`), `bench_lcg.jig` (`214749729958485760`), `bench_spill.jig` (`-6108491538341669692`), and `test_ph_features.jig`.
- 5-run median benchmark recorded + git commit per phase on `master` + final cumulative bar chart.
