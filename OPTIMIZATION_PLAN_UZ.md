# Jig Self-Hosted Native x86-64 Compiler Optimization Plan (Phases U–Z, P0–P3)

Baseline Anchor: `d517219` (Phase T, Windows 11 native L3 x86-64 PE32+, 45 modules, 7-way bit-identical SHA-256 `F03CA35E6438810661763F0C670F9847A85F836ADCB8B4051E5616CF09F41133`, `1,089,024 B`).

Baseline Metrics (`d517219`, Windows 11 5-run median):
- `fib(38)`: `56.09 ms` (`2.85x` vs Baseline L3)
- `lcg(200M)`: `188.76 ms`
- `multi_local(100M)`: `49.34 ms` (`3.09x` vs Baseline L3)
- Self-host cold (`--jobs=1` / `--jobs=4` / `--jobs=6`): `183.97 ms` / `137.48 ms` / `137.66 ms`
- Self-host warm (`--incremental` / `--incremental --jobs=6`): `39.75 ms` / `37.55 ms`
- `.text` size: `1,037,261 B` (`m19` native_x64.jig = `228,928 B` / `262,144 B` = 87.3% headroom warning)

---

## Phase U (P0) — Hash-Indexed Lookups, Buffer Headroom & `--timings` Profiler
1. **#1 O(1) Hash-Indexed Symbol & Var Lookups (`native_x64.jig`, `native_m2.jig`)**:
   - Add FNV-1a chained hash table to `nx_find_var` (with clean scope-pop rollback), `find_fn_idx`, and `m2_find_*` lookups to eliminate $O(N^2)$ linear scans.
2. **#2 Buffer Ceiling Expansion (`native_x64.jig`, `native_link.jig`, `native_multi.jig`)**:
   - Raise `MAX_CODE` (`262144` -> `524288`) and linker/ICF capacities to remove the 87.3% single-module overflow hazard.
3. **#3 Built-in `--timings` Stage Profiler (`native_link.jig`, `native_multi.jig`, `main.jig`)**:
   - Import `GetTickCount64` / `QueryPerformanceCounter` in Win32 runtime and emit millisecond stage timings (`graph_ms`, `scan_ms`, `compile_ms`, `link_ms`, `total_ms`) when `--timings` is passed.

## Phase V (P0) — Module Splitting to Break the 298 KB Amdahl Critical Path
4. **#4 Split `native_x64.jig` into Balanced Modules (`native_x64.jig`, `x64_enc.jig`, `native_x64_aux.jig`)**:
   - Extract standalone prescan, type/struct layout, and encoding/inline helpers into dedicated module(s) to cut the largest single module size, lower `.text` concentration, and improve `--jobs=4..6` parallel critical-path latency.

## Phase W (P1) — `stat` Fast Fingerprint, `CopyFileA` & Atomic Cache
5. **#5 Win32 Fast `stat` (`GetFileAttributesExA`) + `CopyFileA` (`native_link.jig`, `native_multi.jig`)**:
   - Maintain `.jig-cache/stat_idx.bin` `(path_hash, mtime_lo, mtime_hi, size, content_hash)` to skip reading/hashing unchanged source files and `self_exe` on warm incremental builds.
   - Use direct `CopyFileA` when whole-PE cache hits, driving warm `--incremental` well below `20 ms`.
6. **#6 Atomic Cache Writes & Single-Read `mod_graph` Integration (`native_multi.jig`)**:
   - Avoid partial cache corruption and eliminate redundant disk reads.

## Phase X (P1) — Accurate Dual-XDATA SEH & Runtime VEH Crash Symbolization
7. **#7 Accurate Frameless vs. RBP-Frame SEH `.pdata`/`.xdata` (`native_link.jig`)**:
   - Emit two `.xdata` descriptors (`xdata_rbp` with `SizeOfProlog=4` and `xdata_leaf` with `SizeOfProlog=0`) and select per function based on entry prologue (`0x55` `push rbp`).
8. **#8 Zero-PDB Runtime VEH Crash Backtrace (`native_link.jig`)**:
   - Import `AddVectoredExceptionHandler` in `emit_win32_runtime` and register a lightweight crash handler in `_pe_entry` that binary-searches the in-memory `JIG2` table on unhandled exception and prints `[JIG CRASH] exc=0x... rva=0x... <symbol>+0x<off>` to stderr.

## Phase Y (P2) — Loop-Weighted RegAlloc, Reloc-Normalized ICF & `.text` Compaction
9. **#9 Loop-Depth Weighted Local Register Allocation (`native_x64.jig`)**:
   - Prescan function bodies to rank scalar locals by loop-weighted usage (`10^depth`) so inner-loop variables get callee-saved registers ahead of cold entry locals.
10. **#10 Relocation-Normalized ICF & Dead-Code Byte Reclamation (`native_link.jig`)**:
    - Normalize `rel32` slots by canonical target symbol ID during ICF hashing, fold matching functions, and trim/reclaim dead bytes and unused target stubs.

## Phase Z (P3) — Real 3-Address-Code TIR Lowering, Real Mid-End Opts & ELF64 Parity
11. **#11 Real TIR Expression & Control-Flow Lowering (`tir.jig`, `tir_lower.jig`, `tir_opt.jig`, `native_tir_x64.jig`)**:
    - Extend TIR with real binary/compare/return/call opcodes and lower full scalar function bodies (arithmetic, branches, loops, calls) into real 3-address-code TIR CFGs so `tir_opt.jig` (ConstProp/CopyProp/CSE/LICM/DSE/GVN/SCCP) actively optimizes real code and `--native-tir` emits verified machine code.
12. **#12 Linux ELF64 Linker Parity (`native_link.jig`)**:
    - Bring `link_elf64_to_exec` to parity with PE32+ (`.rdata` dedup, safe ICF, RVA-sorted `JIG2` table).

---

## Verification Gate (Mandatory for Every Phase)
- 3-stage bit-identical self-hosting on Windows 11: `SHA256(Stage2) == SHA256(Stage3)`.
- 7-way determinism: `Stage2 == Stage3 == --jobs=1 == --jobs=4 == --jobs=6 == --incremental == --incremental --jobs=6`.
- Exact stdout parity on `bench_fib.jig` (`39088169`), `bench_lcg.jig` (`214749729958485760`), `bench_spill.jig` (`-6108491538341669692`), and `test_ph_features.jig` (8/8).
- Phase-specific functional tests (`--timings`, VEH crash symbolization, real `--native-tir` optimization stats).
- 5-run median benchmark recorded + git commit per phase on `master` + final cumulative bar chart.
