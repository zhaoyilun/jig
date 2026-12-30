#!/usr/bin/env python3
"""L1 + L2 Pure Jig Verification Suite (Zero-Zig + Zero-CC Double Jail).

Gate L1 (Zero-Zig):
  - Strips `zig` from PATH and hides `zig-out/` -> `zig-out.jailed/`
  - Runs `scripts/build_pure_jig.sh` from `bootstrap/jig-seed.c`
  - Verifies bit-for-bit fixed point: `build/jig-stage2 == build/jig-stage3` (~400 KB)

Gate L2-A (Zero-Zig + Zero-CC Double Jail — Pure Jig + QBE + as + ld):
  - Constructs a minimal PATH containing ONLY `qbe`, `as`, `ld`, `sh`
  - Asserts `zig`, `cc`, `gcc`, `clang` are ALL absent from PATH
  - Uses `build/jig` (pure self-hosted Jig binary) with `--backend=qbe --no-cc`
    to compile & execute a multi-function Jig program (recursion, loops, if/else,
    bitwise ops, break/continue, println_str, println_i64) with ZERO Zig & ZERO C compiler!

Gate L2-B (Zero-CC QBE + Prebuilt libjig_qbe_rt.a on Full SIMD Suite):
  - Inside the Zero-CC PATH jail, runs `jig run --backend=qbe --opt=proven --no-cc`
    on `tests/stdlib/phase10_simd.jig` linking `build/libjig_qbe_rt.a`, proving full
    AVX2/SHA-NI/CRC32/F32x4 SIMD compiles and executes with ZERO C compiler.
"""
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "build")
ZIG_OUT = os.path.join(ROOT, "zig-out")
ZIG_OUT_JAILED = os.path.join(ROOT, "zig-out.l1l2_jailed")

L2_TEST_JIG = r'''
spec fn fib(in n: i64) -> i64 caps(pure);
impl fn fib(in n: i64) -> i64 caps(pure) {
    if (n <= 1) { return n; }
    return fib(n - 1) + fib(n - 2);
}

spec fn mix_loop(in limit: i64) -> i64 caps(pure);
impl fn mix_loop(in limit: i64) -> i64 caps(pure) {
    var acc: i64 = 7;
    var i: i64 = 0;
    while (i < limit) {
        if ((i & 1) == 0) {
            acc = (acc *% 3 +% i) ^ (acc >> 2);
        } else {
            acc = acc +% (i *% 5);
        }
        if (i == 99) {
            break;
        }
        i = i + 1;
    }
    return acc;
}

impl fn main() -> i32 caps(io.stdout) {
    println_str("PURE_JIG_L2_OK");
    println_i64(fib(15));
    println_i64(mix_loop(200));
    return 0;
}
'''


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def run(cmd, env=None):
    r = subprocess.run(cmd, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"FAIL: {' '.join(cmd)} (rc={r.returncode})\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}", file=sys.stderr)
        sys.exit(1)
    return r


def make_zero_zig_env():
    orig_path = os.environ.get("PATH", "/usr/bin:/bin")
    safe = [d for d in orig_path.split(":") if d and not os.path.exists(os.path.join(d, "zig"))]
    for d in ("/usr/bin", "/bin", "/home/spark/.local/bin"):
        if d not in safe and os.path.isdir(d) and not os.path.exists(os.path.join(d, "zig")):
            safe.append(d)
    p = ":".join(safe)
    assert shutil.which("zig", path=p) is None, f"zig leaked into {p}"
    return {"PATH": p, "HOME": os.environ.get("HOME", "/tmp"), "LANG": "C", "LC_ALL": "C"}


def make_zero_zig_zero_cc_env():
    qbe_bin = shutil.which("qbe") or os.path.expanduser("~/.local/bin/qbe")
    as_bin = shutil.which("as")
    ld_bin = shutil.which("ld")
    assert qbe_bin and os.path.exists(qbe_bin), "qbe not found"
    assert as_bin and ld_bin, "as/ld not found"

    shim = os.path.join(BUILD, "_l2_double_jail_bin")
    if os.path.exists(shim):
        shutil.rmtree(shim)
    os.makedirs(shim, exist_ok=True)
    for name, target in [("qbe", qbe_bin), ("as", as_bin), ("ld", ld_bin)]:
        os.symlink(target, os.path.join(shim, name))
    for tool in ("zig", "cc", "gcc", "clang"):
        assert shutil.which(tool, path=shim) is None, f"DOUBLE JAIL BREACH: {tool} found in {shim}"
    return {"PATH": shim, "HOME": os.environ.get("HOME", "/tmp"), "LANG": "C", "LC_ALL": "C"}


def main():
    jailed = False
    try:
        # Gate L1: Zero-Zig pure-Jig bootstrap from bootstrap/jig-seed.c
        if os.path.exists(ZIG_OUT):
            os.rename(ZIG_OUT, ZIG_OUT_JAILED)
            jailed = True

        l1_env = make_zero_zig_env()
        print("=== [Gate L1] Zero-Zig Bootstrap from bootstrap/jig-seed.c ===")
        r1 = run(["sh", "scripts/build_pure_jig.sh"], env=l1_env)
        print(r1.stdout.strip())
        h2 = sha256(os.path.join(BUILD, "jig-stage2"))
        h3 = sha256(os.path.join(BUILD, "jig-stage3"))
        assert h2 == h3, f"stage2 != stage3: {h2} vs {h3}"
        jig_size = os.path.getsize(os.path.join(BUILD, "jig"))
        qbe_size = os.path.getsize(shutil.which("qbe") or os.path.expanduser("~/.local/bin/qbe"))
        print(f"  [PASS L1] build/jig ({jig_size:,} B) + qbe ({qbe_size:,} B) = {(jig_size + qbe_size)/1024:.1f} KB total (ZERO Zig)")

        # Gate L2-A: Zero-Zig + Zero-CC Double Jail on build/jig --backend=qbe --no-cc
        print("=== [Gate L2-A] Zero-Zig + Zero-CC Double Jail (Pure Jig + QBE + as + ld) ===")
        l2_env = make_zero_zig_zero_cc_env()
        with tempfile.TemporaryDirectory() as td:
            src_p = os.path.join(td, "l2_test.jig")
            out_p = os.path.join(td, "l2_bin")
            with open(src_p, "w") as f:
                f.write(L2_TEST_JIG)
            run([os.path.join(BUILD, "jig"), "build", "--backend=qbe", "--no-cc", "-o", out_p, src_p], env=l2_env)
            r_exec = run([out_p], env=l2_env)
            lines = r_exec.stdout.strip().splitlines()
            print(f"  build+exec stdout: {lines}")
            # Verify expected mathematical results:
            # fib(15) == 610
            def i64(x):
                x &= (1 << 64) - 1
                return x - (1 << 64) if x >= (1 << 63) else x
            acc = 7
            for i in range(200):
                if (i & 1) == 0:
                    acc = i64(i64(i64(acc * 3) + i) ^ (acc >> 2))
                else:
                    acc = i64(acc + i64(i * 5))
                if i == 99:
                    break
            expected = ["PURE_JIG_L2_OK", "610", str(acc)]
            assert lines == expected, f"MISMATCH: got {lines}, expected {expected}"
            r_run = run([os.path.join(BUILD, "jig"), "run", "--backend=qbe", "--no-cc", src_p], env=l2_env)
            assert r_run.stdout.strip().splitlines() == expected
            print(f"  [PASS L2-A] Pure Jig + QBE + as + ld compiled & executed with ZERO Zig and ZERO C compiler!")

            # Gate L3: Pure Jig Native x86-64 Machine Code Backend (EMPTY PATH: ZERO Zig, ZERO CC, ZERO QBE, ZERO as, ZERO ld!)
            print("=== [Gate L3] Pure Jig Native x86-64 Backend (EMPTY PATH: ZERO external tools!) ===")
            l3_src = os.path.join(td, "l3_test.jig")
            l3_elf = os.path.join(td, "l3_bin")
            l3_exe = os.path.join(td, "l3_win64.exe")
            with open(l3_src, "w") as f:
                f.write("""impl fn fib(in n: i64) -> i64 caps(pure) {
    if (n <= 1) { return n; }
    return fib(n - 1) + fib(n - 2);
}

impl fn array_mix(in n: i64) -> i64 caps(pure) {
    var a: [8]i64 = [0; 8];
    var i: i64 = 0;
    while (i < 8) {
        a[i] = (i + 1) * (i + 1);
        i = i + 1;
    }
    var acc: i64 = 0;
    var j: i64 = 0;
    while (j < 8) {
        acc = acc + a[j];
        j = j + 1;
    }
    return acc ^ (n << 3);
}

impl fn main() -> i64 caps(io.stdout) {
    println_str("PURE_JIG_L3_NATIVE_X64_OK");
    println_i64(fib(15));
    println_i64(array_mix(7));
    println_i64(-123456789);
    return 0;
}
""")
            empty_env = {"PATH": ""}
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", l3_elf, l3_src], env=empty_env)
            elf_bytes = open(l3_elf, "rb").read()
            assert elf_bytes[:4] == b"\x7fELF", "Invalid ELF64 header"
            r_l3 = run([l3_elf], env=empty_env)
            l3_lines = r_l3.stdout.strip().splitlines()
            expected_l3 = ["PURE_JIG_L3_NATIVE_X64_OK", "610", "244", "-123456789"]
            assert l3_lines == expected_l3, f"L3 ELF MISMATCH: {l3_lines} vs {expected_l3}"
            print(f"  [PASS L3-Linux] Pure Jig emitted {len(elf_bytes)} B static ELF64 & executed with ZERO external tools: {l3_lines}")

            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "--target=x86_64-windows", "-o", l3_exe, l3_src], env=empty_env)
            pe_bytes = open(l3_exe, "rb").read()
            assert pe_bytes[:2] == b"MZ" and pe_bytes[0x80:0x84] == b"PE\x00\x00" and b"kernel32.dll" in pe_bytes, "Invalid PE32+ .exe"
            print(f"  [PASS L3-Win64] Pure Jig emitted {len(pe_bytes)} B native PE32+ .exe with ZERO external tools!")
    finally:
        if jailed and os.path.exists(ZIG_OUT_JAILED):
            os.rename(ZIG_OUT_JAILED, ZIG_OUT)

    # Gate L2-B: Zero-CC QBE + prebuilt libjig_qbe_rt.a on full SIMD suite
    print("=== [Gate L2-B] Zero-CC QBE + prebuilt libjig_qbe_rt.a on phase10_simd.jig ===")
    rt_a = os.path.join(BUILD, "libjig_qbe_rt.a")
    assert os.path.exists(rt_a), f"missing {rt_a}"
    l2_env = make_zero_zig_zero_cc_env()
    r_simd = run([os.path.join(ZIG_OUT, "bin", "jig"), "run", "--backend=qbe", "--opt=proven", "--no-cc", "tests/stdlib/phase10_simd.jig"], env=l2_env)
    simd_lines = r_simd.stdout.strip().splitlines()
    expected_simd = ["8822", "1794194", "3308346880", "1271058731", "61591"]
    assert simd_lines == expected_simd, f"SIMD MISMATCH: {simd_lines}"
    print(f"  [PASS L2-B] phase10_simd.jig (AVX2+SHA-NI+CRC32+F32x4) ran with ZERO C compiler: {simd_lines}")
    print("\nALL L1 + L2 + L3 PURE JIG GATES PASSED!")


if __name__ == "__main__":
    main()
