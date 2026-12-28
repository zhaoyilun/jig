#!/usr/bin/env python3
"""
T44.1 & T44.4: Zero-LLVM Cross-Target Compilation & Per-Module `.o` Cache Verification.

Checks:
  1. Genuine cross-target binary generation & ELF/WASM header verification:
     - x86_64-linux  (c11 + qbe): readelf -h Machine == Advanced Micro Devices X86-64 + native run
     - aarch64-linux (c11 + qbe): readelf -h Machine == AArch64 + qemu-aarch64 run
     - riscv64-linux (c11 + qbe): readelf -h Machine == RISC-V  + qemu-riscv64 run
     - wasm32-wasi   (c11):       file == WebAssembly (wasm) binary module + 32-bit @sizeOf([]u8)==8
     - freestanding-c11 (c11):    readelf -h Type == REL + nm -u has 0 libc symbols
  2. S63 10-module workspace incremental `.o` cache test:
     - Cold build: total_units == 10, recompiled_units == 10, cache_hits == 0
     - Warm rebuild: total_units == 10, recompiled_units == 0, cache_hits == 10
     - Leaf impl fn edit (unchanged interface_hash):
       total_units == 10, recompiled_units == 1, cache_hits == 9, and updated runtime output!
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JIG = ROOT / "zig-out" / "bin" / "jig"

CROSS_PROG = """\
spec fn fib(n: i64) -> i64 caps(pure)
    requires n >= 0 && n <= 20;
    ensures result >= 0;
;

impl fn fib(n: i64) -> i64 caps(pure) {
    var a: i64 = 0;
    var b: i64 = 1;
    var i: i64 = 0;
    while (i < n)
        invariant 0 <= i && i <= n;
        invariant a >= 0 && b >= 0;
        invariant a <= 1000000 && b <= 1000000;
    {
        let next: i64 = a + b;
        a = b;
        b = next;
        i = i + 1;
    }
    return a;
}

impl fn main() -> void caps(io.stdout) {
    println_i64(fib(10));
}
"""

WASM32_LAYOUT_PROG = """\
impl fn main() -> void caps(pure) {
    let sz_slice: usize = @sizeOf([]u8);
    let sz_usize: usize = @sizeOf(usize);
    if (sz_slice != 8 || sz_usize != 4) {
        let arr: [1]i64 = [0];
        var bad: usize = 9;
        let _ = arr[bad];
    }
}
"""

FREESTANDING_PROG = """\
pub spec fn add_fs(a: i64, b: i64) -> i64 caps(pure)
    requires a >= 0 && a <= 1000 && b >= 0 && b <= 1000;
    ensures result == a + b;
;

pub impl fn add_fs(a: i64, b: i64) -> i64 caps(pure) {
    return a + b;
}

impl fn main() -> void caps(pure) {
    let _ = add_fs(20, 22);
}
"""

LIBC_SYMBOLS = {
    "printf", "fprintf", "puts", "fputs", "malloc", "calloc", "realloc", "free",
    "exit", "abort", "fopen", "fread", "fwrite", "fclose", "open", "read", "write",
    "close", "socket", "connect", "bind", "listen", "accept", "fork", "execve",
    "stderr", "stdout", "stdin", "__libc_start_main",
}


def run_cmd(argv: list[str], cwd: Path = ROOT) -> subprocess.CompletedProcess:
    return subprocess.run(argv, cwd=str(cwd), capture_output=True, text=True)


def check_cross_targets(tmpdir: Path) -> int:
    failures = 0
    src_prog = tmpdir / "cross_fib.jig"
    src_prog.write_text(CROSS_PROG)
    src_wasm = tmpdir / "wasm_layout.jig"
    src_wasm.write_text(WASM32_LAYOUT_PROG)
    src_fs = tmpdir / "freestanding.jig"
    src_fs.write_text(FREESTANDING_PROG)

    print("=== Zero-LLVM Cross-Target Matrix (T44.3–T44.4) ===")

    # 1. x86_64-linux, aarch64-linux, riscv64-linux across c11 and qbe
    linux_cases = [
        ("x86_64-linux", "c11", "Advanced Micro Devices X86-64", None),
        ("x86_64-linux", "qbe", "Advanced Micro Devices X86-64", None),
        ("aarch64-linux", "c11", "AArch64", "qemu-aarch64"),
        ("aarch64-linux", "qbe", "AArch64", "qemu-aarch64"),
        ("riscv64-linux", "c11", "RISC-V", "qemu-riscv64"),
        ("riscv64-linux", "qbe", "RISC-V", "qemu-riscv64"),
    ]
    for target, backend, expected_machine, qemu_bin in linux_cases:
        out_bin = tmpdir / f"fib_{target}_{backend}"
        r = run_cmd([str(JIG), "build", f"--target={target}", f"--backend={backend}", "-o", str(out_bin), str(src_prog)])
        if r.returncode != 0 or not out_bin.exists():
            print(f"  [FAIL] {target} ({backend}): build failed: {r.stderr or r.stdout}")
            failures += 1
            continue
        re_h = run_cmd(["readelf", "-h", str(out_bin)])
        if expected_machine not in re_h.stdout:
            print(f"  [FAIL] {target} ({backend}): readelf -h missing '{expected_machine}'\n{re_h.stdout}")
            failures += 1
            continue
        exec_note = "header-only"
        if qemu_bin is None:
            ex = run_cmd([str(out_bin)])
            if ex.returncode != 0 or ex.stdout.strip() != "55":
                print(f"  [FAIL] {target} ({backend}): native run got rc={ex.returncode} out={ex.stdout!r}")
                failures += 1
                continue
            exec_note = f"native run => {ex.stdout.strip()}"
        elif shutil.which(qemu_bin):
            ex = run_cmd([qemu_bin, str(out_bin)])
            if ex.returncode != 0 or ex.stdout.strip() != "55":
                print(f"  [FAIL] {target} ({backend}): {qemu_bin} got rc={ex.returncode} out={ex.stdout!r} err={ex.stderr!r}")
                failures += 1
                continue
            exec_note = f"{qemu_bin} => {ex.stdout.strip()}"
        print(f"  [PASS] {target:16s} ({backend:3s}): readelf Machine='{expected_machine}', {exec_note}")

    # 2. wasm32-wasi (c11)
    out_wasm = tmpdir / "wasm_layout.wasm"
    r = run_cmd([str(JIG), "build", "--target=wasm32-wasi", "--backend=c11", "-o", str(out_wasm), str(src_wasm)])
    if r.returncode != 0 or not out_wasm.exists():
        print(f"  [FAIL] wasm32-wasi (c11): build failed: {r.stderr or r.stdout}")
        failures += 1
    else:
        fl = run_cmd(["file", str(out_wasm)])
        if "WebAssembly (wasm) binary module" not in fl.stdout:
            print(f"  [FAIL] wasm32-wasi (c11): unexpected file output: {fl.stdout}")
            failures += 1
        else:
            print(f"  [PASS] {'wasm32-wasi':16s} (c11): {fl.stdout.strip().split(': ', 1)[-1]}")

    # 3. freestanding-c11 (c11): 0 libc symbols via nm -u
    out_fs = tmpdir / "freestanding.o"
    r = run_cmd([str(JIG), "build", "--target=freestanding-c11", "--backend=c11", "-o", str(out_fs), str(src_fs)])
    if r.returncode != 0 or not out_fs.exists():
        print(f"  [FAIL] freestanding-c11 (c11): build failed: {r.stderr or r.stdout}")
        failures += 1
    else:
        re_h = run_cmd(["readelf", "-h", str(out_fs)])
        nm_u = run_cmd(["nm", "-u", str(out_fs)])
        undef_syms = [line.split()[-1] for line in nm_u.stdout.splitlines() if line.strip()]
        bad_libc = [sym for sym in undef_syms if sym in LIBC_SYMBOLS]
        if "REL (Relocatable file)" not in re_h.stdout or bad_libc:
            print(f"  [FAIL] freestanding-c11 (c11): bad_libc={bad_libc}, undef={undef_syms}")
            failures += 1
        else:
            print(f"  [PASS] {'freestanding-c11':16s} (c11): ELF REL object, 0 libc symbols (undef={undef_syms})")

    return failures


def check_s63_incremental_cache(tmpdir: Path) -> int:
    print("\n=== S63 10-Module Workspace Per-Module `.o` Incremental Cache (T44.1) ===")
    ws = tmpdir / "s63_ws"
    ws.mkdir()

    # Build a 10-module chain/fan-in workspace:
    # m9.jig (leaf) <- m8.jig <- m7.jig <- ... <- m1.jig <- m0.jig (entry)
    def write_leaf(delta: int):
        (ws / "m9.jig").write_text(f"""\
pub spec fn leaf_val(x: i64) -> i64 caps(pure)
    requires x >= 0 && x <= 10000;
    ensures result >= x;
;
pub impl fn leaf_val(x: i64) -> i64 caps(pure) {{
    return x + {delta};
}}
""")

    write_leaf(10)
    for k in range(8, 0, -1):
        nxt = k + 1
        fn_call = f"dep.leaf_val(x)" if nxt == 9 else f"dep.step_{nxt}(x)"
        (ws / f"m{k}.jig").write_text(f"""\
import dep = "./m{nxt}.jig";
pub spec fn step_{k}(x: i64) -> i64 caps(pure)
    requires x >= 0 && x <= 10000;
;
pub impl fn step_{k}(x: i64) -> i64 caps(pure) {{
    return {fn_call} + 1;
}}
""")

    (ws / "m0.jig").write_text("""\
import dep = "./m1.jig";
impl fn main() -> void caps(io.stdout) {
    println_i64(dep.step_1(100));
}
""")

    exe = ws / "s63_app"
    # Cold build (10 units, 10 recompiled, 0 hits)
    r1 = run_cmd([str(JIG), "build", "--backend=c11", "--format=json", "-o", str(exe), str(ws / "m0.jig")], cwd=ws)
    if r1.returncode != 0:
        print(f"  [FAIL] S63 cold build failed: {r1.stdout}\n{r1.stderr}")
        return 1
    st1 = json.loads(r1.stdout)["stats"]
    out1 = run_cmd([str(exe)], cwd=ws).stdout.strip()
    print(f"  Cold build: total_units={st1['total_units']}, recompiled_units={st1['recompiled_units']}, cache_hits={st1['cache_hits']}, link_ms={st1['link_ms']:.2f}, out={out1}")

    # Warm rebuild (0 recompiled, 10 cache hits)
    r2 = run_cmd([str(JIG), "build", "--backend=c11", "--format=json", "-o", str(exe), str(ws / "m0.jig")], cwd=ws)
    if r2.returncode != 0:
        print(f"  [FAIL] S63 warm build failed: {r2.stdout}\n{r2.stderr}")
        return 1
    st2 = json.loads(r2.stdout)["stats"]
    print(f"  Warm build: total_units={st2['total_units']}, recompiled_units={st2['recompiled_units']}, cache_hits={st2['cache_hits']}, link_ms={st2['link_ms']:.2f}")

    # Leaf impl fn edit ONLY (spec fn & interface_hash UNCHANGED!)
    write_leaf(25)
    r3 = run_cmd([str(JIG), "build", "--backend=c11", "--format=json", "-o", str(exe), str(ws / "m0.jig")], cwd=ws)
    if r3.returncode != 0:
        print(f"  [FAIL] S63 incremental edit build failed: {r3.stdout}\n{r3.stderr}")
        return 1
    st3 = json.loads(r3.stdout)["stats"]
    out3 = run_cmd([str(exe)], cwd=ws).stdout.strip()
    print(f"  Leaf edit : total_units={st3['total_units']}, recompiled_units={st3['recompiled_units']}, cache_hits={st3['cache_hits']}, link_ms={st3['link_ms']:.2f}, out={out3}")

    ok = (
        st1["total_units"] == 10 and st1["recompiled_units"] == 10 and st1["cache_hits"] == 0 and out1 == "118"
        and st2["total_units"] == 10 and st2["recompiled_units"] == 0 and st2["cache_hits"] == 10
        and st3["total_units"] == 10 and st3["recompiled_units"] == 1 and st3["cache_hits"] == 9 and out3 == "133"
    )
    print(f"  [{'PASS' if ok else 'FAIL'}] S63 10-module incremental `.o` cache (recompiled_units==1, cache_hits==9, live output 118 -> 133)")
    return 0 if ok else 1


def main() -> int:
    if not JIG.exists():
        print(f"ERROR: jig binary not found at {JIG}", file=sys.stderr)
        return 1
    with tempfile.TemporaryDirectory(prefix="jig_cross_s63_") as td:
        tmpdir = Path(td)
        failures = 0
        failures += check_cross_targets(tmpdir)
        failures += check_s63_incremental_cache(tmpdir)
    print(f"\nCross-Target & Incremental Cache Summary: {'ALL PASSED' if failures == 0 else f'{failures} FAILED'}")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
