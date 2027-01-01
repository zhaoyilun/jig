# Jig Self-Hosted Native x86-64 Compiler Optimization Plan (Phases P–T)

Baseline Anchor: `2bb9c54` (Phase O, Windows 11 native L3 x86-64 PE32+, 45 modules, 7-way bit-identical SHA-256 `68D73C95D8563F2AD227CB7751FEFC937CDED24302373E0807CE3B67661B8A17`, `1,069,056 B`).

Baseline Metrics (`2bb9c54`, Windows 11 5-run median):
- `fib(38)`: `55.51 ms` (`2.88x` vs Baseline L3)
- `lcg(200M)`: `189.17 ms`
- `multi_local(100M)`: `47.58 ms` (`3.21x` vs Baseline L3)
- Self-host cold (`--jobs=1`): `184.84 ms` (`1.48x` vs Baseline L3)
- Self-host cold parallel (`--jobs=4` / `--jobs=6`): `130.08 ms` (`2.10x`) / `140.62 ms`
- Self-host warm (`--incremental` / `--incremental --jobs=6`): `70.56 ms` / `108.17 ms`

---

## Phase P — Adaptive Parallelism, In-Process Threading & Fast Incremental Cache
1. **#1 Adaptive Worker Throttling & Dirty-Module Short-Circuit (`native_multi.jig`, `main.jig`)**:
   - Count dirty modules before spawning workers; run single-threaded in-process when `dirty_count <= 2` or total dirty bytes fall below threshold, eliminating `--incremental --jobs=6` overhead inversion.
2. **#2 Win32 In-Process Multithreaded Module Codegen (`native_multi.jig`)**:
   - Replace `CreateProcess` worker spawning + `CES1` disk serialization with Win32 `CreateThread` workers sharing read-only AST/export tables in-process, writing to isolated per-worker output arenas and merging deterministically by module index.
3. **#3 `mtime + size` Fast Fingerprint Index & Bundled Cache (`native_multi.jig`, `obj_cache.jig`)**:
   - Maintain a compact index `(path, mtime_ns, size, content_hash)` to skip full source reads/hashing on unchanged files, and consolidate per-module `.obj` cache entries into a single bundled cache file to cut NTFS open/close overhead.

## Phase Q — Arithmetic Lowering, Loop-Aware RegAlloc & Loop Unrolling
4. **#4 Constant Integer Division/Modulo Magic-Number Lowering (`native_x64.jig`, `x64_enc.jig`)**:
   - Lower compile-time constant integer `/` and `%` (beyond powers of two) via Granlund-Montgomery 64-bit multiply-high (`imul`/`mul` + shift/sign adjustment) instead of `idiv`.
5. **#5 Loop-Depth-Aware Linear Scan & Rematerialization (`native_x64.jig`)**:
   - Weight spill cost by `10 ^ loop_depth` so inner-loop live ranges stay in callee-saved registers; rematerialize cheap constants and frame-base addresses on spill instead of stack loads/stores.
6. **#6 Bounded Hot-Loop Unrolling (2x/4x) & IV Strength Reduction (`native_x64.jig`)**:
   - Unroll simple single-exit, constant-stride, call-free inner loops by 2x/4x and rewrite `i * stride` induction address computations into incremental pointer/register updates.

## Phase R — Mid-End TIR Completeness & `--native-tir` Full Self-Hosting
7. **#7 TIR GVN/CSE, SCCP & Local DSE (`tir_opt.jig`)**:
   - Add dominator-based Global Value Numbering (GVN), Sparse Conditional Constant Propagation (SCCP), and local Dead Store Elimination (DSE) on top of LICM and SROA.
8. **#8 `--native-tir` Full Language & PE32+ Parity (`native_tir_x64.jig`, `tir_lower.jig`)**:
   - Complete aggregate pass-by-value / hidden `sret` return, array/slice/string lowering, indirect calls, and Win64 SEH `.pdata`/`.xdata` + `JIG2` emission.
9. **#9 45-Module Self-Host Migration to `--native-tir` (`main.jig`)**:
   - Verify full 3-stage and 7-way bit-identical self-hosting under `--native-tir`, benchmark against `native_x64`, and promote `--native-tir` as the default optimizing backend.

## Phase S — Binary Size Reduction & Code Layout
10. **#10 Link-Time Safe Identical Code Folding (ICF) (`native_link.jig`)**:
    - Hash function machine code with normalized relocation slots and fold identical read-only function bodies to a single RVA while preserving symbol aliases.
11. **#11 Hot/Cold Block Splitting (`native_x64.jig`, `native_tir_x64.jig`)**:
    - Sink panic, bounds-check failure, and cold error blocks to the tail of each function (or `.text.cold`) to keep hot loops dense in I-Cache.

## Phase T — Parser Locality & Zero-PDB `JIG2` Crash Symbolization
12. **#12 Compact AST Arena Layout & `JIG2` VEH Crash Backtrace (`parser.jig`, `ast.jig`, `native_link.jig`)**:
    - Pack high-frequency AST node fields to minimize padding and pointer chasing during cold compilation.
    - Register a lightweight Win32 `AddVectoredExceptionHandler` runtime stub that binary-searches the embedded `JIG2` RVA range table (`start_rva`, `end_rva`, `str_off`) to print symbolized `func_name + 0xoffset` backtraces on crash without external PDB files.

---

## Verification Gate (Mandatory for Every Phase)
- 3-stage bit-identical self-hosting on Windows 11: `SHA256(Stage2) == SHA256(Stage3)`.
- 7-way determinism: `Stage2 == Stage3 == --jobs=1 == --jobs=4 == --jobs=6 == --incremental == --incremental --jobs=6`.
- Exact stdout parity on `bench_fib.jig` (`39088169`), `bench_lcg.jig` (`214749729958485760`), `bench_spill.jig` (`-6108491538341669692`), and `test_ph_features.jig` (8/8).
- 5-run median benchmark recorded + git commit per phase on `master` + cumulative benchmark bar chart.
