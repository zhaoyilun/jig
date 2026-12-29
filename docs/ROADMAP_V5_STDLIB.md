# Jig v5.1–v6.0 Complete Standard Library Roadmap — Waves 21–29 (`M51–M68`): Full Zig-Parity `stdlib` with Contract Verification & Phased Testing

This roadmap continues directly from [docs/ROADMAP_V4_SELFHOST.md](ROADMAP_V4_SELFHOST.md) (`v5.0` Route B True Self-Hosting, commit `597e0cf`) and defines the complete plan to expand Jig's standard library from its current **27 modules / 4,357 LOC / 225 unique public APIs** to full **Zig `std` parity (~80 modules / 35K–45K LOC)** while preserving Jig's founding invariants.

## 1. Baseline Audit (`597e0cf`) & Architectural Principles

### 1.1 Current Baseline
- **Existing `stdlib/`**: 27 `.jig` modules (`4,357` lines, `225` unique public functions, `417` `requires`/`ensures`/`invariant` clauses, `17` `.lock.json` manifests).
- **Existing `runtime/jig_os.c`**: `1,531` lines, `122` `jig_*` C primitives, `0` Windows references (POSIX-only `epoll`/`kqueue`/`poll`).
- **Four Structural Gaps**:
  1. **Generics & `Allocator` gap**: Only 3/27 modules (`vec`, `fixed_vec`, `ring_buf`) use generics/`AnyVal`; only `alloc.jig` references `Allocator`; `dyn_map`, `sort`, and `sync` (`MutexI64`) hardcode `i64`/`u8`.
  2. **Zero floating-point coverage**: 0/27 modules use `f32`/`f64`.
  3. **Asymmetric / thin APIs**: `math.jig` (4 int fns), `clock.jig` (1 monotonic fn), `io.jig` (2 `i64` print fns), `json.jig` (parser/DOM only, no serializer), `net.jig` (no TCP client `connect`, no arbitrary-target `udp_send_to`, no DNS).
  4. **POSIX-only OS layer & unexposed runtime primitives**: `jig_os_atomic_*_i64`, `jig_bit_{clz,ctz,popcount,bswap}`, `jig_os_stdout_flush`, `jig_os_args_get_vec`, and `jig_os_env_get_vec` already exist in `runtime/jig_os.c` but are not yet exposed in `stdlib/`.

### 1.2 Architectural Principles (Zig-Parity + Jig Iron Laws)
1. **Explicit `Allocator` Everywhere**: All heap-allocating APIs accept an explicit `Allocator` (matching Zig `std`), backed by a leak-detecting `TestingAllocator` in all phase gates.
2. **Tiered Contract & Linearity Discipline**:
   - Pure computation modules (containers, math, formatting, parsing, crypto, compression): `caps(pure)`, 100% `spec fn` / `impl fn` separation, quantifier-free Z3 (`QF_NIA`/`QF_ABV`) verification, and `.lock.json` spec-locks.
   - OS / I/O / Concurrency / Network modules: non-droppable `linear struct` handles preventing resource leaks + fine-grained `caps(io.*)` capabilities.
3. **Zero-LLVM Dual-Backend & Self-Host Parity**: Every stdlib module must compile cleanly across `c11`, `qbe`, and `jig-stage2`, with zero LLVM dependencies and zero SMT quantifiers (`forall`/`exists`).
4. **Oracle Differential Testing**: Every phase validates outputs bit-for-bit against Zig `std` or official RFC / NIST / Wycheproof / JSONTestSuite test vectors.

---

## 2. Dependency DAG (Waves 21–29, Phases 0–8)

```mermaid
flowchart LR
    P0["Phase 0 (Wave 21)\nLanguage/Runtime Unlock:\nGenerics, f32/f64, TestingAlloc,\natomic/bit/flush"]
    P1["Phase 1 (Wave 22)\nmem, heap, Generic\nCollections & sort"]
    P2["Phase 2 (Wave 23)\nmath (f32/f64/big),\nRandom, SIMD"]
    P3["Phase 3 (Wave 24)\nio (Reader/Writer/Buf),\nfmt, ascii, unicode, str"]
    P4["Phase 4 (Wave 25)\nCross-Platform POSIX+Win32,\nfs, path, process, time"]
    P5["Phase 5 (Wave 26)\nGeneric Atomic(T), sync,\nThread.Pool, aio"]
    P6["Phase 6 (Wave 27)\ncrypto (hash/aead/ecc/kdf)\n& compress (flate/zstd/tar)"]
    P7["Phase 7 (Wave 28)\nnet (client/DNS), tls,\nhttp, uri, json/toml/regex"]
    P8["Phase 8 (Wave 29)\ntesting, debug, log,\nmeta, target, semver,\nSelf-Host Dogfooding"]

    P0 --> P1
    P0 --> P2
    P1 --> P3
    P2 --> P3
    P3 --> P4
    P3 --> P5
    P1 --> P6
    P2 --> P6
    P4 --> P7
    P5 --> P7
    P6 --> P7
    P4 --> P8
    P7 --> P8
```

---

## 3. Phased Implementation & Verification Plan

### Phase 0 (Wave 21, `M51–M52`): Language, Runtime & Low-Hanging Fruit Unlock
- **Scope**:
  - `M51`: Unblock stdlib runtime & immediately expose already-implemented C primitives:
    - `stdlib/atomic.jig` wrapping `jig_os_atomic_{load,store,rmw,cas}_i64` with explicit memory ordering constants (`Monotonic`, `Acquire`, `Release`, `AcqRel`, `SeqCst`).
    - `stdlib/bit.jig` wrapping `jig_bit_{clz,ctz,popcount,bswap}` + pure contract-verified bit helpers (`rotl`, `rotr`, `is_pow2`, `next_pow2`, `align_up`, `align_down`).
    - `stdlib/cli.jig` + `stdlib/io.jig` additions: `stdout_flush`, `stderr_write_bytes`, `args_get_vec`, `env_get_vec`.
    - `stdlib/alloc.jig` expansion: `TestingAllocator` (allocation/free counters, live-byte tracking, leak-check assertion helper `testing_alloc_check_leaks`).
    - Phase-gated test runner `tools/test_stdlib.py --phase=N`.
  - `M52`: Compiler readiness for full stdlib:
    - Complete `JIG_BIN=./build/jig-stage2` cutover (`check` non-zero exit on errors; `defer`, `comptime`, `@bitCast` in `c11_multi.jig`).
    - Verify `f32`/`f64` IEEE-754 arithmetic, comparisons, and `@bitCast` parity across `zig`, `c11`, and `qbe`.
- **Phase 0 Gate**:
  - `python3 tools/test_stdlib.py --phase=0` PASS.
  - `jig verify` + `jig lock-specs` PASS on `stdlib/bit.jig` and `stdlib/alloc.jig`.
  - `python3 tools/golden_runner.py` (`186/186` + new Phase 0 tests) and `python3 tools/diff_backends.py --backends=zig,c11,qbe` PASS.

### Phase 1 (Wave 22, `M53–M54`): Memory, Allocators, Generic Collections & Sorting
- **Zig Parity Targets**: `std.mem`, `std.heap`, `std.ArrayList`, `std.MultiArrayList`, `std.BoundedArray`, `std.HashMap`, `std.ArrayHashMap`, `std.PriorityQueue`, `std.Treap`, `std.DoublyLinkedList`, `std.fifo`, `std.bit_set`, `std.sort`.
- **Modules**:
  - `stdlib/mem.jig`: slice `eql`/`order`/`copy`/`set`/`index_of`/`last_index_of`/`starts_with`/`ends_with`/`trim`/`split`, alignment helpers, endianness `read_int`/`write_int` (`Little`/`Big`).
  - `stdlib/heap/`: `page_alloc.jig`, `arena_alloc.jig`, `fixed_buf_alloc.jig`, `gpa.jig` (GeneralPurposeAllocator with UAF/double-free/leak checks), `pool.jig`, `stack_fallback.jig`.
  - `stdlib/collections/`: generic `ArrayList(T)`, `MultiArrayList(T)`, `BoundedArray(T, N)`, `AutoHashMap(K, V)`, `StringHashMap(V)`, `ArrayHashMap(K, V)`, `HashSet(T)`, `Deque(T)`, `PriorityQueue(T)`, `BTreeMap(K, V)`, `LinkedList(T)`, `RingBuffer(T)`, `StaticBitSet(N)` / `DynamicBitSet`.
  - `stdlib/sort.jig`: generic `pdqsort`, stable `merge_sort`, `heap_sort`, `insertion_sort`, `binary_search`, `lower_bound`, `upper_bound`.
- **Phase 1 Gate**:
  - Z3 invariant proofs (`len <= cap`, load factor, index bounds) + `.lock.json` on all pure modules.
  - 100k-op SplitMix64 differential model checking on every container + `TestingAllocator` 0-byte leak check.
  - `sort` benchmark within `1.2x` of Zig `std.sort` on random/reversed/nearly-sorted/adversarial inputs.

### Phase 2 (Wave 23, `M55–M56`): Math, BigInt, Random & Portable SIMD
- **Zig Parity Targets**: `std.math`, `std.math.big`, `std.math.Complex`, `std.Random`, `std.simd`.
- **Modules**:
  - `stdlib/math/`: integer checked/saturating/wrapping arithmetic, `gcd`/`lcm`/`log2`/`powi`; full IEEE-754 `f32`/`f64` libm (`sqrt`, `cbrt`, `exp`, `exp2`, `log`, `log2`, `log10`, `pow`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, `sinh`, `cosh`, `tanh`, `floor`, `ceil`, `round`, `trunc`, `fma`, `ldexp`, `frexp`, `modf`, `is_nan`, `is_inf`, `is_finite`); `complex.jig`; `big.jig` (arbitrary-precision integers).
  - `stdlib/rand/`: `Random` interface, `Xoshiro256` (`DefaultPrng`), `SplitMix64`, `Pcg`, `ChaCha`, `Sfc64`, `int_range_less_than`, `float`, `shuffle`, `weighted_index`, OS CSPRNG hook.
  - `stdlib/simd.jig`: portable vector ops, horizontal reductions, masks (C11 vector extensions with scalar fallback; QBE scalar lowering).
- **Phase 2 Gate**:
  - 1M random + boundary (`subnormal`, `NaN`, `±Inf`, `±0`) ULP differential test against glibc / Zig `std.math` ($\le 1\text{–}2\text{ ULP}$).
  - Fixed-seed bit-identical PRNG sequence match against Zig `std.Random` + chi-square uniformity check.

### Phase 3 (Wave 24, `M57–M58`): Text, Unicode, Formatting & Streaming I/O
- **Zig Parity Targets**: `std.io`, `std.fmt`, `std.ascii`, `std.unicode`.
- **Modules**:
  - `stdlib/io/`: `Reader`/`Writer` interfaces, `BufferedReader`/`BufferedWriter`, `FixedBufferStream`, `CountingWriter`, `LimitedReader`, `BitReader`/`BitWriter`, `MultiWriter`, `copy`, `read_all_alloc`, `stdin`/`stdout`/`stderr`.
  - `stdlib/ascii.jig`, `stdlib/unicode.jig` (UTF-8, UTF-16, WTF-8 codecs & validators).
  - `stdlib/fmt/`: template formatter (`{d}`, `{x}`, `{X}`, `{b}`, `{s}`, `{any}`, width/align/fill), `buf_print`, `alloc_print`, Dragonbox/Ryu float formatting & Eisel-Lemire float parsing, `StringBuilder`.
  - `stdlib/str.jig`: expanded `replace`, `join`, `split_scalar`, `split_sequence`, `tokenize`, `parse_int`, `parse_float`.
- **Phase 3 Gate**:
  - 1M-value IEEE-754 float round-trip (`parse_float(fmt_float(x)) == x`) + David Gay hard-case suite.
  - Official Unicode UTF-8/UTF-16 conformance & malformed-sequence rejection suite.
  - Arbitrary chunk-size (`1B`/`7B`/`4KB`/`64KB`) buffered stream byte-parity tests.

### Phase 4 (Wave 25, `M59–M60`): Cross-Platform OS (POSIX + Win32), FS, Path, Process & Time
- **Zig Parity Targets**: `std.os`, `std.posix`, `std.os.windows`, `std.fs`, `std.fs.path`, `std.process`, `std.time`.
- **Modules**:
  - Runtime split: `runtime/jig_os_posix.c` (Linux/macOS) + `runtime/jig_os_win32.c` (Win32 API / Winsock2 / `WSAPoll` / UTF-16 path bridge).
  - `stdlib/fs/path.jig`: `join`, `resolve`, `relative`, `dirname`, `basename`, `stem`, `extension`, `is_absolute` (POSIX + Windows).
  - `stdlib/fs.jig`: `Dir`-relative ops (`open_file`, `make_dir`, `make_path`, `delete_file`, `delete_tree`, `rename`, `copy_file`, `sym_link`, `read_link`, `real_path`), recursive `Walker`, `AtomicFile`, metadata/permissions/timestamps.
  - `stdlib/process.jig` & `stdlib/os.jig`: `ArgIterator`, mutable `EnvMap`, `Child` stdio/timeout control, `get_cwd`, `chdir`, `exit`, `signal`, `isatty`/TTY size.
  - `stdlib/time/`: `Instant`, `Timer`, wall-clock Unix timestamps, `sleep`, `Duration`, `epoch` UTC calendar decomposition & ISO-8601 formatting.
- **Phase 4 Gate**:
  - Linux + Windows dual-platform integration tests (temp dirs, symlinks, large-file seek, subprocess pipes, signals).
  - Negative linear-type compile tests (`expect-error` when dropping unclosed `File`/`Dir`/`Child`) + 0 FD leak verification.

### Phase 5 (Wave 26, `M61–M62`): Concurrency Primitives & Async Event Loop
- **Zig Parity Targets**: `std.atomic`, `std.Thread`, `std.Thread.Pool`, `std.Thread.Futex`, `std.Thread.WaitGroup`, `std.Thread.ResetEvent`.
- **Modules**:
  - `stdlib/atomic.jig`: generic `Atomic(T)` (`load`, `store`, `swap`, `cmpxchg_strong`, `cmpxchg_weak`, `fetch_*`), `spin_loop_hint`, `fence`.
  - `stdlib/sync/`: generic `Mutex(T)`, `RwLock(T)`, `Condition`, `Semaphore`, `ResetEvent`, `Futex` (`futex`/`ulock`/`WaitOnAddress`), `WaitGroup`, `Once`, bounded/unbounded generic `Channel(T)`.
  - `stdlib/thread/`: generic `Thread.spawn`, `Thread.Pool`, `get_cpu_count`, `yield`.
  - `stdlib/aio.jig`: unified `epoll`/`kqueue`/`WSAPoll` + timers + cross-thread `wake`.
- **Phase 5 Gate**:
  - 64-thread contention stress tests (1M tasks) + C11 `-fsanitize=thread` (TSan) zero data races.
  - Upgraded `tools/test_resp_kv.py` concurrency benchmark: 0 errors, 0 FD leaks, 0 RSS drift.

### Phase 6 (Wave 27, `M63–M64`): Cryptography & Compression
- **Zig Parity Targets**: `std.crypto`, `std.compress`.
- **Modules**:
  - `stdlib/crypto/`: `hash` (`Sha256`/`Sha384`/`Sha512`/`Sha3`/`Blake3`/`Md5`/`Sha1`/`Wyhash`/`SipHash`/`XxHash`/`Crc32`), `auth` (`Hmac`/`Poly1305`/`Ghash`), `aead` (`ChaCha20Poly1305`/`XChaCha20Poly1305`/`Aes128Gcm`/`Aes256Gcm`), `ecc`/`sign` (`X25519`/`Ed25519`), `kdf` (`Hkdf`/`Pbkdf2`/`Argon2`), `utils` (`timing_safe_eql`/`secure_zero`).
  - `stdlib/compress/`: `flate` (DEFLATE/zlib/gzip), `zstd` decompressor, `tar` reader/writer.
- **Phase 6 Gate**:
  - 100% pass on NIST CAVP, RFC 8439/8032/7748/5869, and Google Wycheproof vectors (including forged-tag/invalid-sig rejection).
  - Bidirectional interop with system `zlib`/`gzip`/`zstd`/`tar` + 100k malformed-stream fuzz runs.

### Phase 7 (Wave 28, `M65–M66`): Networking, TLS 1.3, HTTP & Data Formats
- **Zig Parity Targets**: `std.net`, `std.Uri`, `std.crypto.tls`, `std.http`, `std.json`, `std.base64`.
- **Modules**:
  - `stdlib/net/`: `Ip4Address`/`Ip6Address`/`Address`, `tcp_connect_address`/`tcp_connect_host`, `Server`, arbitrary-target `UdpSocket`, cross-platform DNS `get_address_list`, socket options (`TCP_NODELAY`, timeouts).
  - `stdlib/uri.jig`: RFC 3986 parser, encoder/decoder, formatter.
  - `stdlib/crypto/tls/`: TLS 1.3 Client (X25519 + ChaCha20-Poly1305/AES-GCM + X.509 chain & system CA verification).
  - `stdlib/http/`: `http.Client` (HTTP/1.1 + HTTPS, chunked, redirects, pooling) and `http.Server`.
  - `stdlib/encoding/`: `json` serializer (`JsonWriter`/`stringify` + floats), `base64`, `hex`, `csv`, `toml` (dogfooded by `jig pkg`), `regex` (linear-time NFA/DFA with `traversal_budget`).
- **Phase 7 Gate**:
  - Loopback OpenSSL/Python/Go interop tests for TLS 1.3 + HTTP/1.1 client/server.
  - Full **JSONTestSuite** (`y_`/`n_`) and `toml-test` compliance suites.

### Phase 8 (Wave 29, `M67–M68`): Testing, Debug, Logging, Meta & Self-Host Dogfooding
- **Zig Parity Targets**: `std.testing`, `std.debug`, `std.log`, `std.meta`, `std.Target`, `std.SemanticVersion`.
- **Modules**:
  - `stdlib/testing.jig` (assertions + `TestingAllocator` + `tmp_dir`), `stdlib/debug.jig` (panic/assert/stack trace/hexdump), `stdlib/log.jig` (leveled/scoped compile-time filtered logging), `stdlib/meta.jig`, `stdlib/target.jig`, `stdlib/semver.jig`.
  - Self-host & tooling dogfooding: migrate `selfhost/src/` helpers and `jig pkg` (`jig.toml`/`semver`) to import `stdlib/`.
- **Phase 8 Gate**:
  - Full `stdlib/` (~80 modules): `jig verify` + `jig lock-specs` + `jig test --fuzz=5000` + `diff_backends.py --backends=zig,c11,qbe` + `bootstrap_verify.py` (`stage2 == stage3` bit-identical fixed point) + `jig doc` offline HTML/`llms.txt` generation.

---

## 4. Unified 6-Layer Test Gate Matrix (`tools/test_stdlib.py`)

| Gate | Tooling | Pass Criterion |
| :--- | :--- | :--- |
| 1. Formal Contract & Spec-Lock | `jig verify` + `jig lock-specs` | 100% Z3 `ok: true` on pure modules, 0 quantifiers, matching `.lock.json` |
| 2. Unit + Leak Check | `jig test` + `TestingAllocator` | 0 failures, 0 leaked bytes, 0 leaked linear handles |
| 3. Fuzz & Property Check | `jig test --fuzz` | No crashes, no OOB/overflow traps on malformed/random inputs |
| 4. Oracle Differential | Zig `std` / RFC / Wycheproof / JSONTestSuite | Bit-identical or bounded-ULP parity |
| 5. Multi-Backend & OS | `c11` + `qbe` + `stage2`; Linux + Windows | Identical runtime/trap semantics; C11 ASan/UBSan/TSan clean |
| 6. Compiler Regression | `golden_runner.py` + `bootstrap_verify.py` | 186+ golden PASS, `stage2 == stage3` fixed point preserved |
