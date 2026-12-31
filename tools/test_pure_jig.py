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

            # Gate L3: Pure Jig Native x86-64 Machine Code Backend v2 (EMPTY PATH: ZERO Zig, ZERO CC, ZERO QBE, ZERO as, ZERO ld!)
            print("=== [Gate L3] Pure Jig Native x86-64 Backend v2 (EMPTY PATH: ZERO external tools!) ===")
            l3_src = os.path.join(td, "l3_v2_test.jig")
            l3_elf = os.path.join(td, "l3_v2_bin")
            l3_exe = os.path.join(td, "l3_v2_win64.exe")
            with open(l3_src, "w") as f:
                f.write("""struct Vec2 {
    x: i64,
    y: i64,
}

impl fn bump_vec(inout v: Vec2, in dx: i64, in dy: i64) -> void caps(pure) {
    v.x = v.x + dx;
    v.y = v.y + dy;
}

impl fn bump_scalar(inout n: i64, in delta: i64) -> void caps(pure) {
    n = n + delta;
}

impl fn sum_bytes(in s: []const u8) -> i64 caps(pure) {
    var acc: i64 = 0;
    var i: usize = 0;
    while (i < s.len) {
        acc = acc + @as(i64, s[i]);
        i = i + 1;
    }
    return acc;
}

impl fn hot_reg_loop(in n: i64) -> i64 caps(pure) {
    var a: i64 = 0;
    var b: i64 = 1;
    var c: i64 = 2;
    var i: i64 = 0;
    while (i < n) {
        a = a + b;
        b = b + c;
        c = c + 1;
        i = i + 1;
    }
    return a + b + c;
}

impl fn main() -> void caps(io.stdout) {
    println_str("PURE_JIG_L3_V2_OK");
    var p: Vec2 = Vec2 { .x = 10, .y = 20 };
    bump_vec(p, 5, -3);
    println_i64(p.x * 100 + p.y);
    var sc: i64 = 40;
    bump_scalar(sc, 2);
    println_i64(sc);
    let msg: []const u8 = "HELLO_JIG_SLICE";
    let sub: []const u8 = msg[6..9];
    println_str(sub);
    println_i64(@as(i64, sub.len));
    println_i64(sum_bytes(sub));
    println_i64(hot_reg_loop(10));
    let fa: f64 = 3.5;
    let fb: f64 = 2.25;
    let fc: f64 = (fa + fb) * 2.0 - 1.5;
    let fd: f64 = fc / 2.0;
    println_f64(fd);
    if (fd > 4.9 && fd < 5.1) {
        println_i64(@as(i64, fd * 10.0));
    } else {
        println_i64(-1);
    }
}
""")
            empty_env = {"PATH": ""}
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", l3_elf, l3_src], env=empty_env)
            elf_bytes = open(l3_elf, "rb").read()
            assert elf_bytes[:4] == b"\x7fELF", "Invalid ELF64 header"
            r_l3 = run([l3_elf], env=empty_env)
            l3_lines = r_l3.stdout.strip().splitlines()
            expected_l3 = ["PURE_JIG_L3_V2_OK", "1517", "42", "JIG", "3", "218", "298", "5.000000", "50"]
            assert l3_lines == expected_l3, f"L3 ELF MISMATCH: {l3_lines} vs {expected_l3}"
            print(f"  [PASS L3-Linux-v2] Pure Jig emitted {len(elf_bytes)} B static ELF64 (structs+slices+inout+f64+r12-r15) with ZERO external tools: {l3_lines}")

            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "--target=x86_64-windows", "-o", l3_exe, l3_src], env=empty_env)
            pe_bytes = open(l3_exe, "rb").read()
            assert pe_bytes[:2] == b"MZ" and pe_bytes[0x80:0x84] == b"PE\x00\x00" and b"kernel32.dll" in pe_bytes, "Invalid PE32+ .exe"
            print(f"  [PASS L3-Win64-v2] Pure Jig emitted {len(pe_bytes)} B native PE32+ .exe with ZERO external tools!")

            # Gate L3-Obj-FFI: Standard ELF64 relocatable .o (ET_REL) + direct ld link against libjig_qbe_rt.a (ZERO CC, ZERO as, ZERO QBE!)
            l3_ffi_src = os.path.join(td, "l3_ffi.jig")
            l3_ffi_obj = os.path.join(td, "l3_ffi.o")
            l3_ffi_bin = os.path.join(td, "l3_ffi_bin")
            with open(l3_ffi_src, "w") as f:
                f.write("""extern fn jig_os_cpu_count() -> i64 caps(unsafe_ffi);
extern fn jig_os_clock_monotonic_ns() -> u64 caps(unsafe_ffi);

impl fn main() -> void caps(io.stdout, unsafe_ffi) {
    println_str("PURE_JIG_L3_OBJ_FFI_OK");
    var cpus: i64 = 0;
    var t0: i64 = 0;
    var t1: i64 = 0;
    unsafe {
        cpus = jig_os_cpu_count();
        t0 = @as(i64, jig_os_clock_monotonic_ns());
        t1 = @as(i64, jig_os_clock_monotonic_ns());
    }
    if (cpus >= 1 && t1 >= t0 && t0 > 0) {
        println_str("FFI_RT_VERIFIED");
    } else {
        println_str("FFI_RT_FAIL");
    }
}
""")
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "--emit=obj", "-o", l3_ffi_obj, l3_ffi_src], env=empty_env)
            obj_bytes = open(l3_ffi_obj, "rb").read()
            assert obj_bytes[:4] == b"\x7fELF" and obj_bytes[16:18] == b"\x01\x00", "Invalid ELF64 ET_REL .o"
            import glob
            def find_crt(name):
                for pat in [f"/usr/lib/x86_64-linux-gnu/{name}", f"/usr/lib64/{name}", f"/usr/lib/{name}", f"/usr/lib/gcc/x86_64-linux-gnu/*/{name}"]:
                    m = sorted(glob.glob(pat))
                    if m:
                        return m[0]
                raise RuntimeError(f"missing {name}")
            crt1 = find_crt("crt1.o")
            crti = find_crt("crti.o")
            crtn = find_crt("crtn.o")
            libgcc_dir = os.path.dirname(find_crt("libgcc.a"))
            rt_a_l3 = os.path.join(BUILD, "libjig_qbe_rt.a")
            run(["ld", "-z", "noexecstack", "-dynamic-linker", "/lib64/ld-linux-x86-64.so.2", "-o", l3_ffi_bin, crt1, crti, l3_ffi_obj, rt_a_l3, f"-L{libgcc_dir}", "-lc", "-lm", "-lpthread", "-lgcc", crtn])
            r_ffi = run([l3_ffi_bin], env=empty_env)
            ffi_lines = r_ffi.stdout.strip().splitlines()
            assert ffi_lines == ["PURE_JIG_L3_OBJ_FFI_OK", "FFI_RT_VERIFIED"], f"L3 FFI MISMATCH: {ffi_lines}"
            print(f"  [PASS L3-Obj-FFI] Pure Jig emitted {len(obj_bytes)} B ELF64 ET_REL .o & linked via ld+libjig_qbe_rt.a (ZERO CC/as/QBE): {ffi_lines}")

            # Gate L3-M2: Multi-module mod_graph + const/enum/match/?T/!T/try/catch/Arena(T) + bare ld link (ZERO CC/as/QBE/Zig!)
            m2_dir = os.path.join(td, "l3_m2_proj")
            os.makedirs(m2_dir, exist_ok=True)
            with open(os.path.join(m2_dir, "diag_m.jig"), "w") as f:
                f.write("""pub const ERR_DIV_ZERO: i64 = 404;
pub const BASE_BONUS: i64 = 1000;
pub enum Severity { Error, Warning, Info }
pub impl fn severity_weight(in s: i64) -> i64 caps(pure) {
    var w: i64 = 0;
    match (s) { 0 => { w = 100; }, 1 => { w = 50; }, _ => { w = 10; }, }
    return w;
}
""")
            with open(os.path.join(m2_dir, "store_m.jig"), "w") as f:
                f.write("""import dm = "./diag_m.jig";
struct Entry { id: i64, score: i64 }
error StoreErr { ZeroDiv }
impl fn safe_ratio(in num: i64, in den: i64) -> !i64 caps(pure) {
    if (den == 0) { return error.ZeroDiv; }
    return num / den;
}
pub impl fn run_store_test(in factor: i64) -> i64 caps(alloc) {
    var arena: Arena(Entry) = Arena(Entry).init();
    let h1: Handle(Entry) = arena.alloc(Entry { .id = 1, .score = 42 }) catch 0;
    let h2: Handle(Entry) = arena.alloc(Entry { .id = 2, .score = 99 }) catch 0;
    let e1_opt: ?Entry = arena.get(h1);
    var total: i64 = 0;
    if (e1_opt != null) { let e1: Entry = e1_opt.?; total = e1.score * factor; }
    let _rm: bool = arena.remove(h2);
    let e2_opt: ?Entry = arena.get(h2);
    if (e2_opt == null) { total = total + dm.BASE_BONUS; }
    arena.deinit();
    let r_ok: i64 = safe_ratio(total, 2) catch -1;
    let r_err: i64 = safe_ratio(total, 0) catch dm.ERR_DIV_ZERO;
    return r_ok + r_err;
}
""")
            m2_main = os.path.join(m2_dir, "main_m.jig")
            m2_bin = os.path.join(m2_dir, "app")
            with open(m2_main, "w") as f:
                f.write("""import dm = "./diag_m.jig";
import sm = "./store_m.jig";
impl fn main() -> void caps(io.stdout, alloc) {
    println_str("PURE_JIG_L3_M2_MULTI_OK");
    println_i64(dm.severity_weight(@as(i64, dm.Severity.Warning)));
    println_i64(dm.ERR_DIV_ZERO);
    println_i64(sm.run_store_test(3));
}
""")
            l3_ld_env = make_zero_zig_zero_cc_env()
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", m2_bin, m2_main], env=l3_ld_env)
            r_m2 = run([m2_bin], env=empty_env)
            m2_lines = r_m2.stdout.strip().splitlines()
            assert m2_lines == ["PURE_JIG_L3_M2_MULTI_OK", "50", "404", "967"], f"L3-M2 MISMATCH: {m2_lines}"
            print(f"  [PASS L3-M2-Multi] 3-module native project linked via bare ld (ZERO CC/as/QBE/Zig): {m2_lines}")

            # Gate L3-M3b: Cross-module 48B struct sret (r10) + cross-module inout scalar + string/subslice args + 16-arg ABI
            m3b_dir = os.path.join(td, "l3_m3b_proj")
            os.makedirs(m3b_dir, exist_ok=True)
            with open(os.path.join(m3b_dir, "lib_m3b.jig"), "w") as f:
                f.write("""pub struct BigToken { kind: i64, start: i64, len: i64, line: i64, col: i64, flags: i64 }
pub impl fn make_token(in k: i64, in st: i64, in ln: i64, in l: i64, in c: i64, in fl: i64) -> BigToken caps(pure) {
    return BigToken { .kind = k, .start = st, .len = ln, .line = l, .col = c, .flags = fl };
}
pub impl fn copy_token(in t: BigToken) -> BigToken caps(pure) {
    var out: BigToken = BigToken { .kind = t.kind + 1, .start = t.start, .len = t.len, .line = t.line, .col = t.col, .flags = t.flags * 2 };
    return out;
}
pub impl fn bump_pos(inout pos: usize, in delta: usize) -> void caps(pure) { pos = pos + delta; }
pub impl fn slice_sum(in s: []const u8) -> i64 caps(pure) {
    var acc: i64 = 0; var i: usize = 0;
    while (i < s.len) { acc = acc + @as(i64, s[i]); i = i + 1; }
    return acc;
}
""")
            m3b_main = os.path.join(m3b_dir, "main_m3b.jig")
            m3b_bin = os.path.join(m3b_dir, "app_m3b")
            with open(m3b_main, "w") as f:
                f.write("""import lm = "./lib_m3b.jig";
impl fn main() -> void caps(io.stdout) {
    println_str("PURE_JIG_L3_M3B_OK");
    let t1: lm.BigToken = lm.make_token(10, 20, 30, 40, 50, 60);
    let t2: lm.BigToken = lm.copy_token(t1);
    println_i64(t1.kind + t1.start + t1.len + t1.line + t1.col + t1.flags + t2.kind + t2.flags);
    var pos: usize = 100;
    lm.bump_pos(pos, 23);
    println_i64(@as(i64, pos));
    println_i64(lm.slice_sum("ABC"));
    var buf: [8]u8 = [0; 8]; buf[1] = 10; buf[2] = 20; buf[3] = 30;
    println_i64(lm.slice_sum(buf[1..4]));
}
""")
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", m3b_bin, m3b_main], env=l3_ld_env)
            r_m3b = run([m3b_bin], env=empty_env)
            m3b_lines = r_m3b.stdout.strip().splitlines()
            assert m3b_lines == ["PURE_JIG_L3_M3B_OK", "341", "123", "198", "60"], f"L3-M3B MISMATCH: {m3b_lines}"
            print(f"  [PASS L3-M3b-ABI] Cross-module 48B sret + inout + string/subslice ABI (ZERO CC/as/QBE/Zig): {m3b_lines}")

            # Gate L3-M3c: Real byte-level nested struct + embedded arrays + chained field read/write + 112B Arena(T)
            m3c_dir = os.path.join(td, "l3_m3c_proj")
            os.makedirs(m3c_dir, exist_ok=True)
            with open(os.path.join(m3c_dir, "types_m3c.jig"), "w") as f:
                f.write("""pub struct Inner { pub x: i64, pub y: i64 }
pub struct Outer {
    pub tag: i64,
    pub inner: Inner,
    pub bytes: [16]u8,
    pub vals: [4]i64,
    pub items: [2]Inner,
    pub tail: i64,
}
pub impl fn make_outer(in seed: i64) -> Outer caps(pure) {
    var o: Outer = Outer {
        .tag = seed,
        .inner = Inner { .x = seed + 10, .y = seed + 20 },
        .bytes = [0; 16],
        .vals = [0; 4],
        .items = [0; 4],
        .tail = seed + 99,
    };
    o.bytes[3] = 65; o.bytes[15] = 90; o.vals[2] = 1234;
    o.items[0].x = 111; o.items[1].y = 222;
    return o;
}
pub impl fn mutate_outer(inout o: Outer, in delta: i64) -> i64 caps(pure) {
    o.inner.x = o.inner.x + delta;
    o.items[1].x = o.items[0].x + o.items[1].y;
    o.vals[3] = o.vals[2] + @as(i64, o.bytes[3]) + @as(i64, o.bytes[15]);
    return o.inner.x + o.items[1].x + o.vals[3] + o.tail;
}
""")
            m3c_main = os.path.join(m3c_dir, "main_m3c.jig")
            m3c_bin = os.path.join(m3c_dir, "app_m3c")
            with open(m3c_main, "w") as f:
                f.write("""import tp = "./types_m3c.jig";
impl fn main() -> void caps(io.stdout, alloc) {
    var o: tp.Outer = tp.make_outer(100);
    let sum: i64 = tp.mutate_outer(o, 50);
    var ar: Arena(tp.Outer) = Arena(tp.Outer).init();
    let h: Handle(tp.Outer) = ar.alloc(o) catch 0;
    let got_opt: ?tp.Outer = ar.get(h);
    if (got_opt == null) { println_str("ERR_NULL"); return; }
    let got: tp.Outer = got_opt.?;
    let check: i64 = got.inner.x + got.inner.y + got.vals[3] + got.items[1].x + got.items[1].y + @as(i64, got.bytes[3]) + got.tail;
    ar.deinit();
    println_str("PURE_JIG_L3_M3C_OK");
    println_i64(sum);
    println_i64(check);
    println_i64(got.tag);
}
""")
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", m3c_bin, m3c_main], env=l3_ld_env)
            r_m3c = run([m3c_bin], env=empty_env)
            m3c_lines = r_m3c.stdout.strip().splitlines()
            assert m3c_lines == ["PURE_JIG_L3_M3C_OK", "2081", "2488", "100"], f"L3-M3C MISMATCH: {m3c_lines}"
            print(f"  [PASS L3-M3c-Nested] 112B cross-module nested struct/array + chained R/W + Arena(T) (ZERO CC/as/QBE/Zig): {m3c_lines}")

            # Gate L3-M8: 42-module selfhost pure static ELF64 Stage 2 == Stage 3 bit-identical fixed point (EMPTY PATH, ZERO ld/gcc/libc!)
            s2_bin = os.path.join(td, "jig_l3_stage2")
            s3_bin = os.path.join(td, "jig_l3_stage3")
            run([os.path.join(BUILD, "jig"), "build", "--backend=native", "-o", s2_bin, "selfhost/src/main.jig"], env=empty_env)
            run([s2_bin, "build", "--backend=native", "-o", s3_bin, "selfhost/src/main.jig"], env=empty_env)
            b2 = open(s2_bin, "rb").read()
            b3 = open(s3_bin, "rb").read()
            h2 = hashlib.sha256(b2).hexdigest()
            h3 = hashlib.sha256(b3).hexdigest()
            assert b2 == b3, f"L3-M8 FIXED-POINT MISMATCH: {len(b2)}({h2[:12]}) != {len(b3)}({h3[:12]})"
            # Verify Stage 3 independently compiles & executes m3c multi-module program with EMPTY PATH
            s3_m3c = os.path.join(td, "m3c_by_s3")
            run([s3_bin, "build", "--backend=native", "-o", s3_m3c, m3c_main], env=empty_env)
            r_s3 = run([s3_m3c], env=empty_env)
            assert r_s3.stdout.strip().splitlines() == ["PURE_JIG_L3_M3C_OK", "2081", "2488", "100"]
            print(f"  [PASS L3-M8-StaticSelfhost] 42-module static ELF64 Stage2 == Stage3 BIT-IDENTICAL ({len(b3):,} B, sha256={h3[:16]}..., EMPTY PATH / ZERO ld/gcc/libc)!")

            # Gate L3-M5/M7-WinPE: Windows x86-64 COFF .obj + built-in PE32+ static linker (42 modules, EMPTY PATH!)
            w_dir = os.path.join(td, "win_coff")
            os.mkdir(w_dir)
            w_multi = os.path.join(w_dir, "m3c")
            run([s3_bin, "build", "--backend=native", "--target=windows", "--emit=obj", "-o", w_multi, m3c_main], env=empty_env)
            for mi in (0, 1):
                wb = open(f"{w_multi}_m{mi}.obj", "rb").read()
                assert wb[:2] == b"\x64\x86" and wb[2:4] == b"\x02\x00", f"bad COFF header in m{mi}"
                assert b".text" in wb[:100] and b".rdata" in wb[:100]
            w_sh = os.path.join(w_dir, "jig42.exe")
            run([s3_bin, "build", "--backend=native", "--target=windows", "-o", w_sh, "selfhost/src/main.jig"], env=empty_env)
            w42 = [f for f in os.listdir(w_dir) if f.startswith("jig42.exe_m") and f.endswith(".obj")]
            assert len(w42) == 42, f"expected 42 COFF .obj files, got {len(w42)}"
            pe_b = open(w_sh, "rb").read()
            assert pe_b[:2] == b"MZ" and pe_b[0x80:0x84] == b"PE\x00\x00", "bad PE32+ header"
            print(f"  [PASS L3-M7-WinPE32+] Stage3 built 42-module Windows PE32+ .exe ({len(pe_b):,} B) with EMPTY PATH (ZERO link.exe/lld)!")

            # Gate L3-M10-SIMD: Native L3 compilation & execution of full phase10_simd.jig (EMPTY PATH!)
            simd_l3 = os.path.join(td, "simd_l3")
            run([s3_bin, "build", "--backend=native", "-o", simd_l3, "tests/stdlib/phase10_simd.jig"], env=empty_env)
            r_simd_l3 = run([simd_l3], env=empty_env)
            assert r_simd_l3.stdout.strip().splitlines() == ["8822", "1794194", "3308346880", "1271058731", "61591"], f"L3 SIMD MISMATCH: {r_simd_l3.stdout}"
            print(f"  [PASS L3-M10-NativeSIMD] phase10_simd.jig (F32x4+CRC32+SHA256) ran natively on L3 with EMPTY PATH!")

            # Gate T1: Assert panic line diagnostic + ELF64 .symtab symbol table
            t1_src = os.path.join(td, "t1_panic.jig")
            t1_bin = os.path.join(td, "t1_panic")
            open(t1_src, "w").write("spec fn main() -> i32 caps(io);\nimpl fn main() -> i32 caps(io) {\n    assert(1 == 2);\n    return 0;\n}\n")
            run([s3_bin, "build", "--backend=native", "-o", t1_bin, t1_src], env=empty_env)
            r_t1 = subprocess.run([t1_bin], capture_output=True, text=True, env=empty_env)
            assert r_t1.returncode == 134 and "jig panic: assertion failed at line 3" in r_t1.stderr, f"T1 panic failed: rc={r_t1.returncode} err={r_t1.stderr}"
            r_nm = subprocess.run(["nm", s3_bin], capture_output=True, text=True)
            assert r_nm.returncode == 0 and "m41_native_link_link_elf64_to_exec" in r_nm.stdout, "T1 ELF64 .symtab missing"
            print(f"  [PASS T1-DebugInfo] assert panic line-number diagnostic (rc=134) + ELF64 .symtab ({len(r_nm.stdout.splitlines())} symbols)!")

            # Gate T2: jig fmt (--check/-w idempotent), jig test (native pass+fail), Z3 disk proof cache
            t2_fmt = os.path.join(td, "t2_fmt.jig")
            open(t2_fmt, "w").write("// keep comment\n\n\nspec fn f() -> i32 caps(pure);\nimpl fn f() -> i32 caps(pure) {\nlet x: i32 = 1;  \nreturn x;\n}\n")
            assert '"formatted":false' in run([s3_bin, "fmt", "--check", t2_fmt], env=empty_env).stdout
            assert '"written":true' in run([s3_bin, "fmt", "-w", t2_fmt], env=empty_env).stdout
            assert '"formatted":true' in run([s3_bin, "fmt", "--check", t2_fmt], env=empty_env).stdout
            assert "// keep comment" in open(t2_fmt).read() and "    let x: i32 = 1;" in open(t2_fmt).read()
            t2_pass = os.path.join(td, "t2_pass.jig")
            open(t2_pass, "w").write('test "ok1" { assert(2 + 2 == 4); }\ntest "ok2" { assert(6 * 7 == 42); }\n')
            r_tp = run([s3_bin, "test", t2_pass], env=empty_env)
            assert '"ok":true,"tests":2,"passed":2,"failed":0' in r_tp.stdout, f"T2 test pass failed: {r_tp.stdout}"
            t2_fail = os.path.join(td, "t2_fail.jig")
            open(t2_fail, "w").write('test "bad1" { assert(1 == 2); }\n')
            r_tf = run([s3_bin, "test", t2_fail], env=empty_env)
            assert '"ok":false,"tests":1,"passed":0,"failed":1,"exit_code":134' in r_tf.stdout, f"T2 test fail failed: {r_tf.stdout}"
            cache_dir = os.path.join(ROOT, ".jig-cache")
            if os.path.exists(cache_dir):
                shutil.rmtree(cache_dir)
            r_z1 = run([os.path.join(BUILD, "jig"), "verify", "tests/golden/pass/02_spec_impl_add.jig"])
            r_z2 = run([os.path.join(BUILD, "jig"), "verify", "tests/golden/pass/02_spec_impl_add.jig"])
            assert '"cache_hit":false' in r_z1.stdout and '"cache_hit":true' in r_z2.stdout, f"T2 Z3 cache failed: {r_z1.stdout} / {r_z2.stdout}"
            if os.path.exists(cache_dir):
                shutil.rmtree(cache_dir)
            print("  [PASS T2-Toolchain] jig fmt (--check/-w idempotent) + jig test (L3 native pass/fail) + Z3 .jig-cache/vc/ proof cache!")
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
