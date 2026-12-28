# Spec 01 — Language Syntax, Lexer, and Grammar v1.0

This specification reconciles every divergence between the current M0–M9 lexer/parser (`src/lexer.zig`, `src/parser.zig`, `src/ast.zig`) and `docs/grammar.ebnf`, fixes operator precedence, adds full declaration byte spans for transactional patching, and defines deterministic desugarings for `enum`, `match`, `for`, `catch`, named `error` sets, and multi-parameter generics.

**Target Milestones**: M10 (lexical/precedence/span fixes) and M13 (full `grammar.ebnf` completion).

---

## 1. Divergence Audit (M9 Implementation vs. `docs/grammar.ebnf`)

| Feature | `docs/grammar.ebnf` | M9 `src/lexer.zig` / `src/parser.zig` | Resolution |
| :--- | :--- | :--- | :--- |
| Bitwise precedence | Separated below arithmetic | **Bug**: `parseAdd` parses `&`, `|`, `^`, `<<`, `>>` at same level as `+`, `-` | M10: Canonical 12-level hierarchy (Section 3) |
| Hex / binary ints | `0x...`, `0b...` | Decimal digits only | M10: Add `0x`/`0b` parsing with `_` separators & overflow checks |
| Float literals | `f32`/`f64` with optional exponent | Not tokenized | M10: Add `TokenKind.float_lit` + `ast.Expr.float_lit` |
| Bitwise NOT `~` | Missing | Missing | M10: Add `TokenKind.tilde` + `ast.UnOp.bit_not` |
| String escapes | `escape_seq` | Skips `\` + next byte without validating escape | M10: Validate `\n`, `\r`, `\t`, `\\`, `\"`, `\0`, `\xHH`, `\u{...}` |
| Doc comments `///` | Preserved in grammar | Treated as regular `//` comment and discarded | M10: Emit doc text buffer attached to next `TopDecl` |
| Full decl byte spans | Required by daemon `patch_impl` | Only `name_tok.span` recorded | M10: Add `decl_span: diag.Span` (`byte_start`..`byte_end`) to `FnDecl` |
| `enum` declarations | Tagged & int-backed `enum` | Missing | M13: Section 4.1 |
| `match` expressions/stmts | Pattern matching arms | Missing | M13: Section 4.2 |
| `for` loops | `for (x in expr) invariant ...;` | Missing | M13: Section 4.3 (desugars to indexed `while`) |
| `catch` & named `error` | `catch |e|`, `Err!T` | Only bare `!T`, `try`, `error.X` | M13: Section 4.4 |
| Multi-param generics | `<T: Bound, U: Bound>` | Single `(T: Iface)` only | M13: Section 4.5 (keep `(T: Iface)` + support `(T: I1, U: I2)`) |
| Fixed-size array `[N]T` | `[expr]T` | Slice `[]T` only | M13: Add `TypeKind.array` and `[N]T` parsing |

---

## 2. Lexical Specification (`src/lexer.zig`)

### 2.1 Token Additions
Add to `TokenKind`:
```zig
float_lit,
doc_comment,
kw_enum,
kw_match,
kw_for,
kw_catch,
kw_null,
kw_comptime,
tilde,      // ~
fat_arrow,  // =>
dot_dot,    // ..
```

### 2.2 Numeric Literals
1. **Hexadecimal (`0x` / `0X`)**: Must contain at least one `[0-9a-fA-F]` digit; `_` allowed between digits only (leading/trailing `_` or consecutive `__` emits `E_SYNTAX`). Value parsed into `u128` (supporting full `u128` range without premature `i128` truncation).
2. **Binary (`0b` / `0B`)**: Must contain at least one `[01]` digit; same `_` rules.
3. **Decimal**: `[0-9][0-9_]*`. Leading zeros are allowed only for literal `0` (or `0_0`); reject invalid suffixes like `123abc` with `E_SYNTAX`.
4. **Float**: Triggered when a decimal literal is followed by `.` **and** a digit (never consume `..` range operator as a float dot!), or directly followed by `e`/`E`:
   ```text
   float_lit = dec_int , ( "." , dec_int , [ exponent ] | exponent ) ;
   exponent  = ( "e" | "E" ) , [ "+" | "-" ] , dec_int ;
   ```
   Example: `0..10` tokenizes as `int_lit("0")`, `dot_dot("..")`, `int_lit("10")`.

### 2.3 String Literals & Escapes
- Unterminated string literal (hits `\n` or `eof` before closing `"`) emits `E_SYNTAX` with start line/col of opening `"`.
- Valid escape sequences: `\n`, `\r`, `\t`, `\\`, `\"`, `\0`, `\xHH` (exact 2 hex digits), `\u{H...}` (1–6 hex digits, valid Unicode scalar value `<= 0x10FFFF` excluding surrogates). Any other `\c` emits `E_SYNTAX` ("invalid escape sequence").
- Note: Keep `raw` slice zero-copy in AST for source printing and add `decoded: []const u8` helper invoked during lowering/codegen.

### 2.4 Doc Comments & Reserved Builtins
- Lines starting with `///` (not `////`) produce a `doc_comment` token accumulated by `Parser` and attached to `TopDecl.doc_comment: ?[]const u8`. Doc comments feed `jig lsp` hover text and `ModuleInterfaceSummary`.
- `@`-builtins table in `src/lexer.zig`:
  - `@as` -> `.kw_as_builtin`
  - `@import` -> `.kw_import_builtin`
  - `@sizeOf` -> `.kw_sizeof_builtin` (M13/M18)
  - `@alignOf` -> `.kw_alignof_builtin` (M13/M18)
  - Unknown `@foo` -> `.invalid` with `E_SYNTAX` ("unknown builtin `@foo`").

### 2.5 Exact Declaration Byte Spans (`src/ast.zig`)
To eliminate fragile brace counting in `src/agent/server.zig`, every `FnDecl`, `StructDecl`, `EnumDecl`, and `InterfaceDecl` must record **two** spans:
- `span: diag.Span` — the identifier token span (used in error underlines and jump-to-definition).
- `decl_span: diag.Span` — exact byte range from the first keyword token (`pub` / `spec` / `impl` / `struct` / `enum` / `interface`) through the closing `}` or `;` (`byte_end` exclusive).

---

## 3. Canonical 12-Level Operator Precedence (`src/parser.zig`)

This table permanently fixes the M9 `parseAdd` bug. Lower numbers bind **more loosely**; all binary levels are left-associative.

| Level | Parser Function | Operators | Notes |
| :---: | :--- | :--- | :--- |
| 1 | `parseOr` | `\|\|` | Short-circuit boolean OR (bool operands only) |
| 2 | `parseAnd` | `&&` | Short-circuit boolean AND (bool operands only) |
| 3 | `parseEq` | `==`, `!=` | Non-chaining recommended; left-assoc parsed, type-checked |
| 4 | `parseRel` | `<`, `<=`, `>`, `>=` | Numeric operands only |
| 5 | `parseBitOr` | `\|` | Integer operands only |
| 6 | `parseBitXor` | `^` | Integer operands only |
| 7 | `parseBitAnd` | `&` | Integer operands only |
| 8 | `parseShift` | `<<`, `>>` | Integer LHS, unsigned/int RHS |
| 9 | `parseAdd` | `+`, `-`, `+%`, `-%` | Arithmetic & explicit wrapping |
| 10 | `parseMul` | `*`, `/`, `%`, `*%` | Multiplicative & explicit wrapping |
| 11 | `parseUnary` | `!`, `-`, `~`, `try` | Right-associative prefix |
| 12 | `parsePostfix` | `e.f`, `e[i]`, `e[lo..hi]`, `e(args)`, `e catch \|err\| b` | Left-associative postfix chain |

**Precedence Regression Check Examples**:
- `a & mask == 0` parses as `a & (mask == 0)` (Wait — C/Zig precedence differs! Note carefully: in **this** table, `==` binds tighter than `&`, matching **C** and **Zig 0.13.0**! Wait: in Zig 0.13.0, `==` is actually *lower* than `&`? No, Zig 0.13.0 puts `==` *below* `+` and `&` in fact — Zig 0.13.0 famously flags ambiguous mixes like `a & b == 0` with a compile error! Because Jig is AI-native, Sema **should** emit `W_AMBIGUOUS_PRECEDENCE` or require parens when mixing bitwise `& | ^` with comparisons `== != < <= > >=` unless parenthesized!).
  - **Jig Rule**: Parser implements the clean 12-level table above (`==` at level 3, `|` at 5, `^` at 6, `&` at 7, `<< >>` at 8, `+ -` at 9, `* / %` at 10). Thus `a | b & c` unambiguously parses as `a | (b & c)`, `a + b << 1` parses as `(a + b) << 1`, and `flags & mask == 0` parses as `(flags & mask) == 0`!
- **`match` as expression or statement**: If `match` appears at statement position, semicolon is optional after `}`.

### 3.1 Ambiguity Fix for Call vs. Generic Call vs. Method Call
Current `src/parser.zig` lines 762–812 only handle `Type.method(args)` at `primary_expr` level and single-type-arg `f(T)(args)`. In v1.0:
1. Move `.field`, `[index]`, `[lo..hi]`, `(args)`, and `catch` cleanly into `parsePostfix` so expressions like `get_slice(a)[0]` and `alias.fn(T)(x)` work uniformly.
2. Recognize generic instantiation `ident(Type1, Type2)(args...)` **without** backtracking ambiguity by parsing the first `(...)` list and peeking for a trailing `(` **only** when the first list contains exclusively type-name/type-expr tokens (verified during `Sema`).
3. Recognize slice sub-ranging `buf[lo..hi]` inside `index_suffix` -> `ast.Expr.slice_expr { object, start, end, span }`.

---

## 4. Milestone 13 Language Extensions & Desugarings

### 4.1 `enum` Declarations (Tagged Unions & Integer-Backed Enums)
```ebnf
enum_decl    = "enum" , ident , [ "(" , int_type , ")" ] , "{" ,
                 { enum_variant } ,
               "}" ;
enum_variant = ident , [ ":" , type_expr ] , [ "=" , expr ] , [ "," ] ;
```
Examples:
```jig
enum Color(u8) {
    Red = 0,
    Green = 1,
    Blue = 2,
}

enum DecodeEvent {
    NeedMore,
    Frame: FrameHeader,
    BadMagic: u32,
}
```
- **AST Representation**:
  ```zig
  pub const EnumVariant = struct {
      name: []const u8,
      payload_type: ?*TypeExpr = null,
      discr_expr: ?*Expr = null,
      span: diag.Span,
  };
  pub const EnumDecl = struct {
      is_pub: bool,
      name: []const u8,
      backing_int: ?*TypeExpr = null,
      variants: []const EnumVariant,
      span: diag.Span,
      decl_span: diag.Span,
  };
  ```
- **Rules**:
  - Integer-backed enums (`enum E(u8)`) forbid payload fields (`E_SYNTAX`).
  - Tagged unions forbid explicit discriminant `= expr` (`E_SYNTAX`).
  - Variant construction uses leading-dot syntax `.Frame(hdr)` when expected type is known, or qualified `DecodeEvent.Frame(hdr)` anywhere.

### 4.2 Exhaustive `match` Statements and Expressions
```ebnf
match_expr = "match" , "(" , expr , ")" , "{" , { match_arm } , "}" ;
match_arm  = pattern , "=>" , ( expr , [ "," ] | block ) ;
pattern    = "_"
           | bool_lit
           | [ "-" ] , int_lit
           | "." , ident , [ "(" , ident , ")" ] ;
```
- **Rules**:
  - All arms in a value-producing `match` must unify to a single expected/inferred type (`E_TYPE_MISMATCH`).
  - Exhaustiveness is checked in `Sema` (Spec 02 Section 5): missing enum variants, missing `true`/`false`, or integer match without `_` wildcard emits `E_NON_EXHAUSTIVE_MATCH` listing the exact missing variants.
  - Duplicate or shadowed arms after `_` emit `E_UNREACHABLE_MATCH_ARM`.
  - Payload bindings `.Frame(hdr)` introduce immutable local `let hdr: FrameHeader` scoped strictly to that arm.

### 4.3 `for` Loops (Deterministic Desugaring to Indexed `while`)
```ebnf
for_stmt = "for" , "(" , ident , "in" , expr , ")" ,
             { loop_invariant } ,
             block ;
```
To preserve **one single loop semantics** across `tir_lower.zig` and `smt/vcgen.zig`, the parser or AST->TIR pass deterministically desugars:
```jig
for (item in slice_expr)
    invariant inv_1;
    invariant inv_2;
{
    body;
}
```
into:
```jig
{
    let __jig_seq = slice_expr;
    var __jig_i: usize = 0;
    while (__jig_i < __jig_seq.len)
        invariant __jig_i <= __jig_seq.len;
        invariant inv_1;
        invariant inv_2;
    {
        let item = __jig_seq[__jig_i];
        body;
        __jig_i += 1;
    }
}
```
Notice how the auto-injected `__jig_i <= __jig_seq.len` invariant paired with the loop guard `__jig_i < __jig_seq.len` lets Z3 **automatically prove** that `__jig_seq[__jig_i]` is in-bounds with zero manual annotations!

### 4.4 Named `error` Sets & `catch` Suffix Expressions
```ebnf
error_set_decl = [ "pub" ] , "error" , ident , "{" , ident , { "," , ident } , [ "," ] , "}" ;
catch_suffix   = "catch" , [ "|" , ident , "|" ] , ( block | unary_expr ) ;
```
Example:
```jig
error FrameErr {
    Truncated,
    BadCrc,
}

spec fn parse(in buf: []const u8) -> FrameErr!u32 caps(pure);

impl fn caller(in buf: []const u8) -> u32 caps(pure) {
    let v: u32 = parse(buf) catch |err| {
        return 0;
    };
    return v;
}
```
- `expr catch fallback` requires `expr` to have type `Err!T` or `!T`; `fallback` must coerce to `T` or diverge (`never`, e.g. `return`/`break`/`continue`).
- `try expr` is valid only inside a function whose return type is `Err!U` or `!U` with a compatible error set (`E_TRY_OUTSIDE_ERROR_FN` otherwise).

### 4.5 Multi-Parameter Constrained Generics & Generic Methods
Support both single and multiple constrained parameters with uniform syntax:
```jig
struct Pair(A: Copy, B: Copy) {
    first: A,
    second: B,
}

spec fn map(T: HasVal, U: FromVal)(in x: T) -> U caps(pure);
impl fn map(T: HasVal, U: FromVal)(in x: T) -> U caps(pure) {
    let raw: i64 = T.get(x);
    return U.from(raw);
}

impl fn Pair(A: Copy, B: Copy).first(in self: Pair(A, B)) -> A caps(pure) {
    return self.first;
}
```
- AST upgrades `FnDecl.generic_param: ?GenericParam` -> `generic_params: []const GenericParam` (keeping backward compatibility for 1-element slices).
- AST upgrades `Call.type_arg: ?[]const u8` -> `type_args: []const *TypeExpr`.
- Bare `anytype` remains strictly forbidden anywhere in `type_expr` (`E_FORBIDDEN_ANYTYPE`).

### 4.6 Fixed-Size Array Types `[N]T` & Array Literals
```ebnf
array_type = "[" , int_lit , "]" , type_expr ;
array_lit  = "[" , [ expr , { "," , expr } , [ "," ] ] , "]" ;
```
- `[N]T` is a **first-class value type** (no borrow escape unless `T` itself contains a second-class reference!).
- Fixed-size arrays coerce explicitly to slices `[]T` / `[]const T` only when borrowed at call sites or `let s: []const T = &arr;` / slice expressions `arr[0..N]`.

---

## 5. Error Recovery & Diagnostic Span Rules

1. Top-level recovery (`syncTopDecl`) must also stop on `kw_enum`, `kw_interface`, `kw_error`, and `kw_import`.
2. Inside `parseBlock`, if a statement parse fails, advance past the next `;` or matching `}` so the compiler can report multiple independent syntax errors in a single pass instead of cascading.
3. Every `E_SYNTAX` diagnostic must carry:
   - Exact `span.start_line`, `span.start_col`, `span.byte_start`, `span.byte_end`.
   - Single-line `context_slice.source_excerpt`.
   - Clear expected-vs-found message (e.g., `"expected ';' after let statement, found '}'"`).
