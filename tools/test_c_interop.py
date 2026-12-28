#!/usr/bin/env python3
"""Wave 15 (T42.4) End-to-End C Interop Verification Suite.

Verifies:
1. Zero-hand-edit `jig translate-c /usr/include/zlib.h` -> Jig program calling real
   `libz` (`compress` / `uncompress` round-trip) on both `c11` and `qbe` backends.
2. `jig.toml` `[build]` mixed C compilation (`c_sources`, `include_dirs`, `c_flags`)
   on both `c11` and `qbe`, plus path-traversal rejection (`E_PKG_MANIFEST_INVALID`).
3. `jig build --emit=static-lib|shared-lib|obj|c-header` -> external pure C (`gcc`)
   caller linking and running against both `.a` and `.so` via auto-generated `.h`.
4. `asm volatile` memory barrier on `c11` and `E_UNSUPPORTED_TARGET` on `qbe`.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JIG = str(ROOT / "zig-out" / "bin" / "jig")


def run(cmd, cwd=None, check=True):
    res = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and res.returncode != 0:
        print(f"FAILED CMD: {' '.join(cmd)}")
        print(f"STDOUT:\n{res.stdout}")
        print(f"STDERR:\n{res.stderr}")
        sys.exit(1)
    return res


def test_1_translate_c_zlib(tmp: Path):
    print("[1/4] Testing zero-hand-edit `jig translate-c /usr/include/zlib.h` + real libz...")
    zdir = tmp / "zlib_test"
    zdir.mkdir()
    zlib_jig = zdir / "zlib.jig"
    run([JIG, "translate-c", "/usr/include/zlib.h", "-o", str(zlib_jig)])

    gen_text = zlib_jig.read_text()
    assert "// sha256:" in gen_text, "missing SHA-256 source stamp"
    assert "pub const Z_OK: i64 = 0;" in gen_text, "missing Z_OK constant"
    assert 'pub extern "c" fn compress(' in gen_text, "missing compress prototype"
    assert 'pub extern "c" fn uncompress(' in gen_text, "missing uncompress prototype"

    # Zero manual edits to zlib.jig! Check it directly first.
    run([JIG, "check", str(zlib_jig)])

    main_jig = zdir / "main.jig"
    main_jig.write_text(
        """import zlib = "./zlib.jig";

impl fn main() -> i64 caps(io.stdout, unsafe_ffi) {
    var src: [32]u8 = [
        65, 65, 65, 65, 65, 65, 65, 65,
        66, 66, 66, 66, 66, 66, 66, 66,
        67, 67, 67, 67, 67, 67, 67, 67,
        68, 68, 68, 68, 68, 68, 68, 68
    ];
    var compressed: [128]u8 = [
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
    ];
    var restored: [32]u8 = [
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,
        0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
    ];
    var comp_len: u64 = 128;
    var rest_len: u64 = 32;
    var rc1: i32 = -1;
    var rc2: i32 = -1;
    unsafe {
        let src_s: []const u8 = src[0..32];
        let cmp_s: []u8 = compressed[0..128];
        let rst_s: []u8 = restored[0..32];
        rc1 = zlib.compress(cmp_s.ptr, &comp_len, src_s.ptr, 32);
        if (rc1 == 0) {
            let cmp_ro: []const u8 = compressed[0..128];
            rc2 = zlib.uncompress(rst_s.ptr, &rest_len, cmp_ro.ptr, comp_len);
        }
    }
    if (rc1 != 0 || rc2 != 0 || rest_len != 32 || comp_len >= 32) {
        return 1;
    }
    var i: usize = 0;
    while (i < 32) {
        if (restored[i] != src[i]) {
            return 2;
        }
        i = i + 1;
    }
    println_i64(@as(i64, rest_len));
    return 0;
}
"""
    )

    for backend in ("c11", "qbe"):
        exe = zdir / f"zlib_app_{backend}"
        run([JIG, "build", f"--backend={backend}", "--link-lib=z", str(main_jig), "-o", str(exe)])
        r = run([str(exe)])
        assert r.stdout.strip() == "32", f"expected '32' on {backend}, got {r.stdout!r}"
        print(f"    PASS: zlib compress+uncompress round-trip ({backend}) -> stdout=32")


def test_2_jig_toml_build_mixed_c(tmp: Path):
    print("[2/4] Testing `jig.toml` [build] mixed C compilation + path traversal rejection...")
    pdir = tmp / "mixed_c_proj"
    (pdir / "c").mkdir(parents=True)
    (pdir / "src").mkdir(parents=True)

    (pdir / "c" / "helper.h").write_text("#ifndef MUL_FACTOR\n#define MUL_FACTOR 1\n#endif\nlong c_mix_compute(long a, long b);\n")
    (pdir / "c" / "helper.c").write_text('#include "helper.h"\nlong c_mix_compute(long a, long b) { return (a + b) * MUL_FACTOR; }\n')
    (pdir / "jig.toml").write_text(
        """[package]
name = "mixed_c_proj"
version = "0.1.0"
entry = "src/main.jig"

[build]
artifact = "exe"
c_sources = ["c/helper.c"]
include_dirs = ["c"]
c_flags = ["-DMUL_FACTOR=7"]
"""
    )
    (pdir / "src" / "main.jig").write_text(
        """extern "c" fn c_mix_compute(a: i64, b: i64) -> i64 caps(unsafe_ffi);

impl fn main() -> i64 caps(io.stdout, unsafe_ffi) {
    let v: i64 = c_mix_compute(10, 3);
    println_i64(v);
    return 0;
}
"""
    )

    for backend in ("c11", "qbe"):
        exe = pdir / f"mixed_{backend}"
        run([JIG, "build", f"--backend={backend}", str(pdir / "src" / "main.jig"), "-o", str(exe)])
        r = run([str(exe)])
        assert r.stdout.strip() == "91", f"expected '91' on {backend}, got {r.stdout!r}"
        print(f"    PASS: jig.toml [build] mixed C ({backend}) -> stdout=91")

    # Path traversal rejection test
    bad_dir = tmp / "bad_manifest"
    bad_dir.mkdir()
    (bad_dir / "jig.toml").write_text(
        """[package]
name = "bad"
version = "0.1.0"
entry = "main.jig"

[build]
c_sources = ["../escape.c"]
"""
    )
    (bad_dir / "main.jig").write_text("impl fn main() -> i64 caps() { return 0; }\n")
    r_bad = run([JIG, "build", "--format=json", str(bad_dir / "main.jig")], check=False)
    assert r_bad.returncode != 0, "expected path traversal manifest to fail"
    j = json.loads(r_bad.stdout)
    codes = [d["error_code"] for d in j.get("diagnostics", [])]
    assert "E_PKG_MANIFEST_INVALID" in codes, f"expected E_PKG_MANIFEST_INVALID, got {codes}"
    print("    PASS: path-traversal in jig.toml [build] rejected with E_PKG_MANIFEST_INVALID")


def test_3_emit_libs_and_c_caller(tmp: Path):
    print("[3/4] Testing `--emit=c-header|static-lib|shared-lib|obj` + external pure C caller...")
    ldir = tmp / "jig_lib"
    ldir.mkdir()
    lib_jig = ldir / "mathlib.jig"
    lib_jig.write_text(
        """pub extern struct Vec2 {
    x: i64,
    y: i64,
}

pub impl fn jig_add_scaled(a: i64, b: i64, scale: i64) -> i64 caps() {
    return (a + b) * scale;
}

pub impl fn jig_vec2_dot(a: *const Vec2, b: *const Vec2) -> i64 caps() {
    var res: i64 = 0;
    unsafe {
        let va: Vec2 = a.*;
        let vb: Vec2 = b.*;
        res = va.x * vb.x + va.y * vb.y;
    }
    return res;
}
"""
    )

    hdr_path = ldir / "mathlib.h"
    lib_a = ldir / "libmathlib.a"
    lib_so = ldir / "libmathlib.so"
    lib_o = ldir / "mathlib.o"

    run([JIG, "build", "--emit=c-header", str(lib_jig), "-o", str(hdr_path)])
    run([JIG, "build", "--emit=static-lib", str(lib_jig), "-o", str(lib_a)])
    run([JIG, "build", "--emit=shared-lib", str(lib_jig), "-o", str(lib_so)])
    run([JIG, "build", "--emit=obj", str(lib_jig), "-o", str(lib_o)])

    hdr_text = hdr_path.read_text()
    assert "typedef struct Vec2" in hdr_text, f"missing Vec2 in generated header:\n{hdr_text}"
    assert "int64_t jig_add_scaled(" in hdr_text, f"missing jig_add_scaled in header:\n{hdr_text}"
    assert "int64_t jig_vec2_dot(" in hdr_text, f"missing jig_vec2_dot in header:\n{hdr_text}"

    caller_c = ldir / "caller.c"
    caller_c.write_text(
        """#include <stdio.h>
#include "mathlib.h"

int main(void) {
    int64_t s = jig_add_scaled(10, 5, 3);
    Vec2 u = { 3, 4 };
    Vec2 v = { 7, 11 };
    int64_t d = jig_vec2_dot(&u, &v);
    printf("%lld %lld\\n", (long long)s, (long long)d);
    return (s == 45 && d == 65) ? 0 : 1;
}
"""
    )

    # Link & run against static archive (.a)
    caller_static = ldir / "caller_static"
    run(["cc", "-std=c11", f"-I{ldir}", str(caller_c), str(lib_a), "-o", str(caller_static)])
    r_st = run([str(caller_static)])
    assert r_st.stdout.strip() == "45 65", f"unexpected static caller output: {r_st.stdout!r}"
    print("    PASS: external C caller linked against static lib (.a) via generated .h -> 45 65")

    # Link & run against shared library (.so)
    caller_shared = ldir / "caller_shared"
    run([
        "cc", "-std=c11", f"-I{ldir}", str(caller_c),
        f"-L{ldir}", "-lmathlib", f"-Wl,-rpath,{ldir}",
        "-o", str(caller_shared),
    ])
    r_sh = run([str(caller_shared)])
    assert r_sh.stdout.strip() == "45 65", f"unexpected shared caller output: {r_sh.stdout!r}"
    print("    PASS: external C caller linked against shared lib (.so) via generated .h -> 45 65")

    assert lib_o.exists() and lib_o.stat().st_size > 0, "expected non-empty mathlib.o"
    print("    PASS: `--emit=obj` produced valid mathlib.o")


def test_4_asm_volatile(tmp: Path):
    print("[4/4] Testing `asm volatile` on c11 and `E_UNSUPPORTED_TARGET` on qbe...")
    adir = tmp / "asm_test"
    adir.mkdir()
    asm_jig = adir / "barrier.jig"
    asm_jig.write_text(
        """impl fn main() -> i64 caps(io.stdout) {
    unsafe {
        asm volatile ("" ::: "memory");
    }
    println_i64(42);
    return 0;
}
"""
    )
    exe = adir / "barrier_c11"
    run([JIG, "build", "--backend=c11", str(asm_jig), "-o", str(exe)])
    r = run([str(exe)])
    assert r.stdout.strip() == "42", f"expected '42', got {r.stdout!r}"

    r_qbe = run([JIG, "build", "--backend=qbe", "--format=json", str(asm_jig)], check=False)
    assert r_qbe.returncode != 0, "expected qbe backend to reject inline asm"
    j = json.loads(r_qbe.stdout)
    codes = [d["error_code"] for d in j.get("diagnostics", [])]
    assert "E_UNSUPPORTED_TARGET" in codes, f"expected E_UNSUPPORTED_TARGET, got {codes}"
    print("    PASS: asm volatile runs on c11 (42) and emits E_UNSUPPORTED_TARGET on qbe")


def main():
    with tempfile.TemporaryDirectory(prefix="jig_c_interop_") as td:
        tmp = Path(td)
        test_1_translate_c_zlib(tmp)
        test_2_jig_toml_build_mixed_c(tmp)
        test_3_emit_libs_and_c_caller(tmp)
        test_4_asm_volatile(tmp)
    print("\nALL C INTEROP TESTS PASSED (4/4)!")


if __name__ == "__main__":
    main()
