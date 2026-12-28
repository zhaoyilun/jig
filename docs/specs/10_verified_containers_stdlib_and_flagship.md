# Spec 10 — Verified Zero-GC Container Stdlib & Flagship `examples/resp_kv/` System (M25–M26)

This specification extends [05_memory_arena_and_stdlib.md](05_memory_arena_and_stdlib.md) to replace the scalar-only `stdlib/*.jig` stubs at `b2bd90c` with genuinely usable, Z3-verified zero-GC data structures, narrow-capability OS wrappers, and a 4-module flagship verified application.

> **Lock Regeneration Authorization**: Existing `tests/golden/**` and `examples/frame_decoder.lock.json` remain strictly immutable under Iron Law #3. Regenerating `stdlib/*.lock.json` via `jig lock-specs` is explicitly authorized **only** when upgrading `stdlib/*.jig` from M14 scalar stubs to these M25 container signatures.

---

## 1. Second-Class Reference Discipline in Container APIs

Jig Pillar #3 enforces that slices (`[]T`, `[]const u8`) and `inout` borrows are **second-class**:
- Functions cannot return slices (`E_REF_ESCAPE_RETURN`).
- Structs passed `inout` or stored inside `Arena(T)` cannot contain slice fields (`E_REF_ESCAPE_FIELD`).

Therefore, zero-copy parsers and cursors **MUST** follow the **Offset-Span Discipline**:
- Pass the buffer separately as `in buf: []const u8` and the mutable cursor position as `inout pos: usize` (or `in pos: usize` returning an updated position).
- Return value-type spans instead of slices:
  ```jig
  pub struct SliceSpan {
      start: usize,
      len: usize,
  }
  ```
- Prove `ensures result.start + result.len <= buf.len;` in Z3 so callers slice locally (`buf[span.start .. span.start + span.len]`) with statically verified bounds and zero heap allocation.

---

## 2. Upgraded `stdlib/*.jig` Module Contracts (M25)

### 2.1 `stdlib/byte_cursor.jig` (`caps(pure)`)
```jig
pub error_set CursorErr {
    UnexpectedEof,
    InvalidDigit,
    Overflow,
}

pub struct SliceSpan {
    start: usize,
    len: usize,
}

pub spec fn cursor_remaining(in buf: []const u8, in pos: usize) -> usize caps(pure)
    requires pos <= buf.len;
    ensures result == buf.len - pos;
;

pub spec fn cursor_can_read(in buf: []const u8, in pos: usize, in need: usize) -> bool caps(pure)
    requires pos <= buf.len;
;

pub spec fn cursor_peek_u8(in buf: []const u8, in pos: usize) -> CursorErr!u8 caps(pure)
    requires pos <= buf.len;
    ensures pos < buf.len => is_ok(result);
    ensures pos == buf.len => is_err(result);
;

pub spec fn cursor_read_u8(in buf: []const u8, inout pos: usize) -> CursorErr!u8 caps(pure)
    requires pos <= buf.len;
    ensures is_ok(result) => pos == old(pos) + 1 && pos <= buf.len;
    ensures is_err(result) => pos == old(pos);
;

pub spec fn cursor_read_u16_be(in buf: []const u8, inout pos: usize) -> CursorErr!u16 caps(pure)
    requires pos <= buf.len;
    ensures is_ok(result) => pos == old(pos) + 2 && pos <= buf.len;
    ensures is_err(result) => pos == old(pos);
;

pub spec fn cursor_read_u32_be(in buf: []const u8, inout pos: usize) -> CursorErr!u32 caps(pure)
    requires pos <= buf.len;
    ensures is_ok(result) => pos == old(pos) + 4 && pos <= buf.len;
    ensures is_err(result) => pos == old(pos);
;

pub spec fn cursor_read_span(in buf: []const u8, inout pos: usize, in n: usize) -> CursorErr!SliceSpan caps(pure)
    requires pos <= buf.len;
    ensures is_ok(result) => result.start == old(pos) && result.len == n && result.start + result.len <= buf.len && pos == old(pos) + n;
    ensures is_err(result) => pos == old(pos);
;

pub spec fn cursor_find_crlf(in buf: []const u8, in pos: usize) -> ?usize caps(pure)
    requires pos <= buf.len;
    ensures result != null => result.? >= pos && result.? + 1 < buf.len;
;
```

### 2.2 `stdlib/fixed_vec.jig` & `stdlib/ring_buf.jig` (`caps(pure)`)
Back both containers with real fixed arrays (`[16]i64`) so element storage, bounds checks, and modular wrap-around are verified and executed end-to-end (not scalar-only counters):
- **`FixedVec16`**:
  - `pub struct FixedVec16 { data: [16]i64, len: usize }`
  - `fixed_vec_init() -> FixedVec16` (`ensures result.len == 0;`)
  - `fixed_vec_push(inout v: FixedVec16, in val: i64) -> bool` (`ensures result => v.len == old(v.len) + 1 && v.len <= 16;`)
  - `fixed_vec_pop(inout v: FixedVec16) -> ?i64` (`ensures old(v.len) == 0 => result == null;`)
  - `fixed_vec_get(in v: FixedVec16, in idx: usize) -> ?i64` (`requires v.len <= 16;`)
  - `fixed_vec_clear(inout v: FixedVec16) -> void` (`ensures v.len == 0;`)
- **`RingBuf16`**:
  - `pub struct RingBuf16 { data: [16]i64, head: usize, len: usize }`
  - `ring_init() -> RingBuf16` (`ensures result.head == 0 && result.len == 0;`)
  - `ring_push(inout r: RingBuf16, in val: i64) -> bool` (`requires r.head < 16 && r.len <= 16;`)
  - `ring_pop(inout r: RingBuf16) -> ?i64` (`requires r.head < 16 && r.len <= 16;`)
  - `ring_len(in r: RingBuf16) -> usize`

### 2.3 `stdlib/arena_list.jig` (`caps(alloc)` / `caps(pure)`)
Upgrade to a real generational doubly-linked list living inside `Arena(ListNode)`:
```jig
pub struct ListNode {
    value: i64,
    next: ?Handle(ListNode),
    prev: ?Handle(ListNode),
}

pub struct ArenaList {
    head: ?Handle(ListNode),
    tail: ?Handle(ListNode),
    len: usize,
}
```
Provide verified operations:
- `arena_list_new() -> ArenaList caps(pure)` (`ensures result.head == null && result.tail == null && result.len == 0;`)
- `arena_list_push_front(inout list: ArenaList, inout arena: Arena(ListNode), in value: i64) -> Handle(ListNode) caps(alloc)`
- `arena_list_get(in arena: Arena(ListNode), in h: Handle(ListNode)) -> ?i64 caps(pure)`
- `arena_list_remove(inout list: ArenaList, inout arena: Arena(ListNode), in h: Handle(ListNode)) -> bool caps(pure)`
- Verify `arena_list_get` returns `null` after `arena_list_remove` + slot-reuse `alloc` via `ArenaGhostState` (Spec 08 §4).

### 2.4 Narrow-Capability OS Shims (`runtime/jig_os.c`, `stdlib/io.jig`, `fs.jig`, `clock.jig`, `env.jig`)
Provide minimal audited C11 shims in `runtime/jig_os.c` linked by `c11`, `qbe`, and `llvm`:
- `stdlib/io.jig`: `write_line_i64`, `write_i64`, `write_stdout_str`, `write_stderr_str` (`caps(io.stdout)` / `caps(io.stderr)`).
- `stdlib/fs.jig`: `fs_read_file_byte_count`, `fs_write_file_str` (`caps(io.fs, unsafe_ffi)` wrapping `extern fn`).
- `stdlib/clock.jig`: `clock_monotonic_ns() -> u64` (`caps(clock, unsafe_ffi)`).
- `stdlib/env.jig`: `env_has(in key: []const u8) -> bool` (`caps(env, unsafe_ffi)`).

Safety policy:
- Pure modules importing `stdlib/io.jig` cannot gain `io.fs` or `clock`.
- Compiling with `--forbid-unsafe` rejects any program calling `extern fn` OS wrappers with `E_UNSAFE_FORBIDDEN`, while `stdlib/byte_cursor.jig`, `fixed_vec.jig`, `ring_buf.jig`, `arena_list.jig`, and `math.jig` stay 100% safe under `--forbid-unsafe`.

---

## 3. Flagship Multi-Module Verified System (`examples/resp_kv/`, M26)

Create a 4-module, zero-GC, `--forbid-unsafe --lock-specs`-clean RESP2 command parser and generational `Arena` key-value store:

```text
examples/resp_kv/
  protocol.jig       # Zero-copy RESP2 frame parser using SliceSpan over []const u8 (caps(pure))
  store.jig          # Generational Arena(KvEntry) KV table with fixed-key hash slots (caps(alloc))
  router.jig         # Command dispatcher: PING, SET, GET, DEL, INCR (caps(alloc))
  main.jig           # Deterministic stdin/script driver printing RESP2 replies (caps(alloc, io.stdout))
  protocol.lock.json
  store.lock.json
  router.lock.json
  main.lock.json
```

### 3.1 Key Verification & Architectural Invariants
1. **`protocol.jig`**: Parses RESP2 inline/bulk commands (`*<n>\r\n$<len>\r\n<bytes>\r\n`) using `stdlib/byte_cursor.jig`. Every slice index and `SliceSpan` access is proved in-bounds by Z3 under `caps(pure)`. Malformed frames return explicit `ProtoErr` variants (`BadPrefix`, `Truncated`, `InvalidLength`, `TooManyArgs`).
2. **`store.jig`**: Stores entries `KvEntry { key_hash: u64, key_tag: u64, value: i64, active: bool }` inside `Arena(KvEntry)` indexed by a fixed open-addressed slot table `[16]?Handle(KvEntry)`. Deleting a key removes the node from `Arena(KvEntry)`, bumping its generation so stale handles can never alias newly inserted keys.
3. **`router.jig`**: Composes `protocol` + `store` strictly through opaque `ModuleInterfaceSummary` contracts — refactoring an `impl fn` inside `store.jig` must leave `store.jig`'s `interface_hash` and `router.jig`'s verification status unchanged.
4. **`main.jig`**: Executes a deterministic transcript covering `PING`, `SET a 10`, `INCR a`, `GET a`, `DEL a`, `GET a` (returns null bulk reply `$-1\r\n`), and malformed frame rejection (`-ERR ...`).

### 3.2 Acceptance Script (`tools/test_resp_kv.py`)
1. `jig verify --forbid-unsafe --lock-specs examples/resp_kv/main.jig` exits `0`.
2. Golden transcript stdout matches identically across `--backend=zig`, `--backend=c11`, `--backend=qbe` (and `--backend=llvm` when enabled).
3. Modifying an internal `impl fn` body in `store.jig` leaves `jig interface-summary examples/resp_kv/store.jig`'s `interface_hash` bit-for-bit identical.
4. Tampering any `spec fn` postcondition triggers `E_SPEC_LOCK_MISMATCH`.
