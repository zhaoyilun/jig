# Spec 05 — First-Class `Arena(T)` / `Handle(T)` & Verified Zero-GC Standard Library

This specification replaces the Milestone 2 `arena_node_demo` stub with true compiler-integrated generational arenas backed by an SMT ghost heap model, and defines the complete module-by-module contract specification for the Jig verified zero-GC standard library (`stdlib/*.jig`).

**Target Milestones**: M14 (first-class `Arena(T)`/`Handle(T)`) and M15 (verified `stdlib/`).

---

## 1. First-Class `Arena(T)` & `Handle(T)` Integration (M14)

### 1.1 Built-In Type & Safety Rules
1. `Arena(T)` and `Handle(T)` are **first-class** types (`containsSecondClassRef` returns `false` in `src/types.zig`), allowing functions to return `Arena(Node)` and store `?Handle(Node)` recursively inside `Node`.
2. **Element Containment Rule**: Instantiating `Arena(T)` where `pool.containsSecondClassRef(T) == true` is **forbidden** (`E_REF_ESCAPE_FIELD`). Arena slots outlive individual stack frames and must own value data or handles only.
3. **Opaque Handle Safety**:
   - `Handle(T)` carries `{ index: u32, generation: u32 }`.
   - `Handle(A)` and `Handle(B)` are distinct nominal types (`Handle(A) != Handle(B)`). Safe Jig forbids casting `Handle(T)` to/from integers or another handle type.
   - `Handle(T)` supports `==` and `!=` equality checks comparing both `index` and `generation`.
4. **Linear Destruction (`sink`)**: `Arena.deinit(sink self)` consumes `self` linearly; `tir.checkSinkLinearity` rejects any subsequent `get`/`alloc`/`set`/`remove`/`deinit` on the arena (`E_USE_AFTER_SINK`).

### 1.2 Built-In Method Table (Recognized by `Sema`, `TIR`, and Backends)

| Method Signature | Pass Mode | `CapSet` | Semantics |
| :--- | :--- | :--- | :--- |
| `Arena(T).init() -> Arena(T)` | — | `caps(pure)` | Empty arena (zero heap allocation until first `alloc`) |
| `Arena(T).withCapacity(in cap: usize) -> !Arena(T)` | `in` | `caps(alloc)` | Pre-allocates `cap` slots; returns `error.OutOfMemory` on failure |
| `Arena.deinit(sink self: Arena(T)) -> void` | **`sink`** | `caps(alloc)` | Frees backing slot buffer; invalidates local binding linearly |
| `Arena.alloc(inout self: Arena(T), in val: T) -> !Handle(T)` | `inout` | `caps(alloc)` | Inserts `val` (reusing free-list slot if non-empty, preserving bumped generation) |
| `Arena.get(in self: Arena(T), in h: Handle(T)) -> ?T` | `in` | `caps(pure)` | Returns `val` iff `h.index < slots.len && alive && slot.gen == h.gen`, else `null` |
| `Arena.set(inout self: Arena(T), in h: Handle(T), in val: T) -> bool` | `inout` | `caps(pure)` | Updates live slot value iff handle is valid; returns `false` if stale |
| `Arena.remove(inout self: Arena(T), in h: Handle(T)) -> bool` | `inout` | `caps(pure)` | Marks slot dead, bumps `generation` (skipping `0`), pushes index to free list |
| `Arena.isAlive(in self: Arena(T), in h: Handle(T)) -> bool` | `in` | `caps(pure)` | Equivalent to `self.get(h) != null` |
| `Arena.len(in self: Arena(T)) -> usize` | `in` | `caps(pure)` | Count of currently alive elements (`0 <= result <= capacity`) |

### 1.3 SMT Ghost Heap Model (`src/smt/vcgen.zig`)
To allow Z3 to formally verify user code manipulating `Arena(T)` (e.g., proving that a removed handle can never resolve to a live value even after slot reuse), extend `SmtSort` and `SymVal`:

```smt2
; Ghost state for an Arena(T) variable `a`:
(declare-const a__alive (Array Int Bool))
(declare-const a__gen   (Array Int Int))
(declare-const a__vals  (Array Int <T_Sort>))
(declare-const a__next  Int)
(declare-const a__len   Int)
(assert (>= a__next 0))
(assert (>= a__len 0))
(assert (forall ((k Int)) (=> (>= k a__next) (= (select a__alive k) false))))
```
*(In `QF_AUFLIA` / `ALL`, avoid quantifiers whenever possible by modeling `alloc` / `remove` directly on a symbolic `index` with `(>= gen 1)` and tracking `alive_at(i)`.)*

**Exact Transition Axioms**:
- **`init()`**: `alive = ((as const (Array Int Bool)) false)`, `gen = ((as const (Array Int Int)) 1)`, `next = 0`, `len = 0`.
- **`alloc(val)`** (on fresh `slot_idx >= 0`):
  - `h = { index = slot_idx, generation = (select old.gen slot_idx) }`
  - `new.alive = (store old.alive slot_idx true)`
  - `new.vals  = (store old.vals slot_idx val)`
  - `new.len   = (+ old.len 1)`
  - Pre-condition on fresh reused slot: `(not (select old.alive slot_idx))`!
- **`get(h)`**:
  - `is_some = (and (>= h.index 0) (and (select a.alive h.index) (= (select a.gen h.index) h.generation)))`
  - `payload = (select a.vals h.index)`
- **`remove(h)`**:
  - If `is_valid(h)`:
    - `new.alive = (store old.alive h.index false)`
    - `new.gen   = (store old.gen h.index (+ (select old.gen h.index) 1))` *(strictly monotonic ghost gen ensures Z3 immediately proves `h.generation != new.gen[h.index]`!)*
    - `new.len   = (- old.len 1)`
  - Else: state unchanged, returns `false`.

**Result**: After `let ok = Arena.remove(a, h); let h2 = try Arena.alloc(a, val2);`, Z3 immediately proves `Arena.get(a, h) == null` — even if `h2.index == h.index`!

### 1.4 Retiring `arena_node_demo`
Once M14 lands:
1. Rewrite `tests/golden/pass/08_arena_handle_list.jig` in pure `.jig` syntax using `Arena(Node)` and `Handle(Node)`.
2. Remove `arena_node_demo` from `src/sema.zig` (`builtins`) and `src/codegen.zig` (`jig_arena_node_demo`).
3. Replace `emitType`'s broken `.arena => "std.heap.ArenaAllocator"` / `.handle => "usize"` stubs in `src/codegen.zig` with `JigArena(T)` and `JigHandle(T)` (matching `stdlib/arena.zig`).

---

## 2. Verified Zero-GC Standard Library (`stdlib/`) — M15

Every stdlib module must:
1. Compile cleanly under `--forbid-unsafe` (except low-level OS wrappers in `stdlib/io.jig` clearly fenced by capability and optional `unsafe`).
2. Ship with a companion `.lock.json` generated by `jig lock-specs`.
3. Pass `jig verify --forbid-unsafe --lock-specs=<mod>.lock.json` with **0 refuted** and **0 unknown** obligations.

### 2.1 `stdlib/math.jig` — Pure Checked Arithmetic Utilities
```jig
/// Returns the smaller of two i64 values.
pub spec fn min_i64(in a: i64, in b: i64) -> i64 caps(pure)
    ensures result <= a && result <= b;
    ensures result == a || result == b;
;

/// Returns the larger of two i64 values.
pub spec fn max_i64(in a: i64, in b: i64) -> i64 caps(pure)
    ensures result >= a && result >= b;
    ensures result == a || result == b;
;

/// Clamps `x` into closed interval `[lo, hi]`.
pub spec fn clamp_i64(in x: i64, in lo: i64, in hi: i64) -> i64 caps(pure)
    requires lo <= hi;
    ensures result >= lo && result <= hi;
    ensures (x < lo) => (result == lo);
    ensures (x > hi) => (result == hi);
;

/// Checked absolute value; fails cleanly on `i64::MIN` instead of overflowing.
pub spec fn abs_checked_i64(in x: i64) -> !i64 caps(pure)
    ensures (x >= 0) => (result == x);
;

/// Ceiling division for non-negative numerator and strictly positive denominator.
pub spec fn div_ceil_usize(in num: usize, in den: usize) -> usize caps(pure)
    requires den > 0;
    ensures result * den >= num;
;
```
*(Note: If `=>` implication syntax is omitted from surface grammar, encode `a => b` in contracts as `!a || b`.)*

### 2.2 `stdlib/ring_buf.jig` — Capacity-Verified Ring Buffer
```jig
pub struct RingHeader {
    head: usize,
    len: usize,
    cap: usize,
}

pub spec fn RingHeader.init(in cap: usize) -> RingHeader caps(pure)
    requires cap > 0;
    ensures result.head == 0 && result.len == 0 && result.cap == cap;
;

pub spec fn RingHeader.freeSpace(in rb: RingHeader) -> usize caps(pure)
    requires rb.len <= rb.cap;
    ensures result == rb.cap - rb.len;
    ensures result <= rb.cap;
;

pub spec fn RingHeader.pushCount(in rb: RingHeader, in n: usize) -> !RingHeader caps(pure)
    requires rb.len <= rb.cap;
    ensures result.len <= rb.cap;
    ensures result.cap == rb.cap;
;

pub spec fn RingHeader.popCount(in rb: RingHeader, in n: usize) -> !RingHeader caps(pure)
    requires rb.len <= rb.cap;
    requires rb.cap > 0;
    requires rb.head < rb.cap;
    ensures result.len <= rb.cap;
    ensures result.head < rb.cap;
;
```
Companion generic wrapper `struct RingBuf(T: Copy)` pairs `RingHeader` with a caller-borrowed `[]T` slice or `Arena(T)` storage so zero implicit heap allocations occur.

### 2.3 `stdlib/fixed_vec.jig` — Zero-Allocation Bounded Vector
```jig
pub struct FixedVecHeader {
    len: usize,
    cap: usize,
}

pub spec fn FixedVecHeader.push(in h: FixedVecHeader) -> !FixedVecHeader caps(pure)
    requires h.len <= h.cap;
    ensures result.len == h.len + 1;
    ensures result.len <= h.cap;
;

pub spec fn FixedVecHeader.pop(in h: FixedVecHeader) -> !FixedVecHeader caps(pure)
    requires h.len <= h.cap;
    ensures result.len + 1 == h.len;
;

pub spec fn FixedVecHeader.isValidIndex(in h: FixedVecHeader, in idx: usize) -> bool caps(pure)
    requires h.len <= h.cap;
    ensures result == (idx < h.len);
;
```

### 2.4 `stdlib/byte_cursor.jig` — Zero-Copy Binary Protocol Reader
Designed to replace manual offset math in `examples/frame_decoder.jig` and network/file parsers:
```jig
pub error CursorErr {
    UnexpectedEof,
}

pub struct ByteCursor {
    buf: []const u8,
    pos: usize,
}

pub spec fn ByteCursor.init(in buf: []const u8) -> ByteCursor caps(pure)
    ensures result.pos == 0;
    ensures result.buf.len == buf.len;
;

pub spec fn ByteCursor.remaining(in c: ByteCursor) -> usize caps(pure)
    requires c.pos <= c.buf.len;
    ensures result == c.buf.len - c.pos;
;

pub spec fn ByteCursor.readU8(inout c: ByteCursor) -> CursorErr!u8 caps(pure)
    requires c.pos <= c.buf.len;
    ensures c.pos <= c.buf.len;
;

pub spec fn ByteCursor.readU16Be(inout c: ByteCursor) -> CursorErr!u16 caps(pure)
    requires c.pos <= c.buf.len;
    ensures c.pos <= c.buf.len;
;

pub spec fn ByteCursor.readU32Be(inout c: ByteCursor) -> CursorErr!u32 caps(pure)
    requires c.pos <= c.buf.len;
    ensures c.pos <= c.buf.len;
;

pub spec fn ByteCursor.skip(inout c: ByteCursor, in n: usize) -> CursorErr!void caps(pure)
    requires c.pos <= c.buf.len;
    ensures c.pos <= c.buf.len;
;
```
*Note on Second-Class Rules*: Because `ByteCursor` contains `buf: []const u8`, `ByteCursor.init` may only be used as a **local helper** (or passed `in`/`inout`) — returning a `ByteCursor` is rejected by `E_REF_ESCAPE_RETURN`! Therefore, define `ByteCursor.init` as an inline constructor/struct literal `ByteCursor { .buf = data, .pos = 0 }` or split out a pure index-only `CursorPos { pos: usize, total: usize }` helper that *can* be returned freely across functions. *(Verify this exact distinction in M15!)*

### 2.5 `stdlib/arena_list.jig` — Verified Generational Doubly-Linked List
Built strictly on first-class `Arena(T)` and `Handle(T)` (zero raw pointers, zero GC, zero lifetime annotations):
```jig
pub struct ListNode {
    value: i64,
    prev: ?Handle(ListNode),
    next: ?Handle(ListNode),
}

pub struct ArenaList {
    arena: Arena(ListNode),
    head: ?Handle(ListNode),
    tail: ?Handle(ListNode),
    count: usize,
}

pub spec fn ArenaList.init() -> ArenaList caps(pure)
    ensures result.count == 0;
;

pub spec fn ArenaList.pushBack(inout list: ArenaList, in value: i64) -> !Handle(ListNode) caps(alloc)
    ensures list.count == old(list.count) + 1;
;

pub spec fn ArenaList.remove(inout list: ArenaList, in h: Handle(ListNode)) -> bool caps(pure)
    ensures (result == false) || (list.count + 1 == old(list.count));
;

pub spec fn ArenaList.deinit(sink list: ArenaList) -> void caps(alloc);
```

### 2.6 `stdlib/io.jig` — Capability-Gated I/O Wrappers
Every OS boundary function declares the narrowest capability bit in `types.CapBit`:
```jig
pub error IoErr {
    WriteFailed,
    ReadFailed,
    NotFound,
    PermissionDenied,
}

pub spec fn writeStdout(in data: []const u8) -> IoErr!usize caps(io.stdout);
pub spec fn writeStderr(in data: []const u8) -> IoErr!usize caps(io.stderr);
pub spec fn readStdin(inout dst: []u8) -> IoErr!usize caps(io.stdin);
pub spec fn fsReadAll(in path: []const u8, inout dst: []u8) -> IoErr!usize caps(io.fs);
pub spec fn fsWriteAll(in path: []const u8, in data: []const u8) -> IoErr!usize caps(io.fs);
pub spec fn clockNowNs() -> u64 caps(clock);
```
Because `io.stdout`, `io.stderr`, `io.stdin`, `io.fs`, and `clock` are distinct bits in `CapSet`, a CLI logger granted `caps(io.stdout)` cannot accidentally read files or call the network!
