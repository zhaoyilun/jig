const std = @import("std");
const diag = @import("diag.zig");

pub const TokenKind = enum {
    eof,
    invalid,
    ident,
    int_lit,
    float_lit,
    string_lit,
    doc_comment,

    // Keywords
    kw_spec,
    kw_impl,
    kw_extern,
    kw_fn,
    kw_caps,
    kw_requires,
    kw_ensures,
    kw_invariant,
    kw_in,
    kw_inout,
    kw_sink,
    kw_struct,
    kw_enum,
    kw_match,
    kw_for,
    kw_catch,
    kw_null,
    kw_comptime,
    kw_const,
    kw_let,
    kw_var,
    kw_pub,
    kw_import,
    kw_unsafe,
    kw_if,
    kw_else,
    kw_while,
    kw_return,
    kw_break,
    kw_continue,
    kw_true,
    kw_false,
    kw_assert,
    kw_result,
    kw_old,
    kw_anytype,
    kw_error,
    kw_try,
    kw_interface,
    kw_test,
    kw_bench,
    kw_project,
    kw_yield,
    kw_with,
    kw_linear,
    kw_defer,
    kw_errdefer,
    kw_as_builtin, // @as
    kw_import_builtin, // @import
    kw_sizeof_builtin, // @sizeOf
    kw_alignof_builtin, // @alignOf
    kw_borrows_builtin, // @borrows
    kw_cfg_builtin, // @cfg
    kw_byteswap_builtin, // @byteSwap
    kw_clz_builtin, // @clz
    kw_ctz_builtin, // @ctz
    kw_popcount_builtin, // @popCount
    kw_embedfile_builtin, // @embedFile
    kw_offsetof_builtin, // @offsetOf
    kw_slice_from_raw_parts_builtin, // @sliceFromRawParts
    kw_ptr_cast_builtin, // @ptrCast
    kw_int_from_ptr_builtin, // @intFromPtr
    kw_ptr_from_int_builtin, // @ptrFromInt
    kw_volatile_load_builtin, // @volatileLoad
    kw_volatile_store_builtin, // @volatileStore
    kw_bit_cast_builtin, // @bitCast
    kw_atomic_load_builtin, // @atomicLoad
    kw_atomic_store_builtin, // @atomicStore
    kw_atomic_cas_builtin, // @atomicCas
    kw_atomic_rmw_builtin, // @atomicRmw
    kw_fn_addr_builtin, // @fnAddr
    kw_union,
    kw_packed,
    kw_align,
    kw_asm,
    kw_volatile,

    // Punctuation / Operators
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    comma,
    colon,
    semicolon,
    dot,
    dot_dot, // ..
    dot_dot_dot, // ...
    arrow, // ->
    fat_arrow, // =>
    eq,
    eq_eq,
    bang,
    bang_eq,
    lt,
    lt_eq,
    gt,
    gt_eq,
    plus,
    plus_eq,
    minus,
    minus_eq,
    star,
    star_eq,
    slash,
    slash_eq,
    percent,
    amp,
    amp_amp,
    pipe,
    pipe_pipe,
    caret,
    tilde, // ~
    lt_lt,
    gt_gt,
    plus_pct,
    minus_pct,
    star_pct,
    question,
};

pub const Token = struct {
    kind: TokenKind,
    lexeme: []const u8,
    span: diag.Span,
};

pub const Lexer = struct {
    file: []const u8,
    source: []const u8,
    idx: usize = 0,
    line: usize = 1,
    col: usize = 1,

    pub fn init(file: []const u8, source: []const u8) Lexer {
        return .{ .file = file, .source = source };
    }

    fn peek(self: *const Lexer) u8 {
        if (self.idx >= self.source.len) return 0;
        return self.source[self.idx];
    }

    fn peekAt(self: *const Lexer, offset: usize) u8 {
        if (self.idx + offset >= self.source.len) return 0;
        return self.source[self.idx + offset];
    }

    fn peekNext(self: *const Lexer) u8 {
        return self.peekAt(1);
    }

    fn advance(self: *Lexer) u8 {
        const ch = self.source[self.idx];
        self.idx += 1;
        if (ch == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return ch;
    }

    fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.idx < self.source.len) {
            const ch = self.peek();
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
                _ = self.advance();
                continue;
            }
            if (ch == '/' and self.peekNext() == '/') {
                // Preserve `///` doc comments (but NOT `////`).
                if (self.peekAt(2) == '/' and self.peekAt(3) != '/') {
                    break;
                }
                while (self.idx < self.source.len and self.peek() != '\n') {
                    _ = self.advance();
                }
                continue;
            }
            break;
        }
    }

    pub fn next(self: *Lexer) Token {
        self.skipWhitespaceAndComments();

        const start_idx = self.idx;
        const start_line = self.line;
        const start_col = self.col;

        if (self.idx >= self.source.len) {
            return .{
                .kind = .eof,
                .lexeme = "",
                .span = .{
                    .file = self.file,
                    .start_line = start_line,
                    .start_col = start_col,
                    .end_line = start_line,
                    .end_col = start_col,
                    .byte_start = start_idx,
                    .byte_end = start_idx,
                },
            };
        }

        // Doc comment (`/// ...` up to newline, excluding `////`).
        if (self.peek() == '/' and self.peekNext() == '/' and self.peekAt(2) == '/' and self.peekAt(3) != '/') {
            _ = self.advance();
            _ = self.advance();
            _ = self.advance();
            while (self.idx < self.source.len and self.peek() != '\n') {
                _ = self.advance();
            }
            return .{
                .kind = .doc_comment,
                .lexeme = self.source[start_idx..self.idx],
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        const ch = self.advance();

        // Identifiers & keywords
        if (isIdentStart(ch)) {
            while (self.idx < self.source.len and isIdentCont(self.peek())) {
                _ = self.advance();
            }
            const lex = self.source[start_idx..self.idx];
            return .{
                .kind = keywordKind(lex),
                .lexeme = lex,
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // Builtins (@as, @import, @sizeOf, @alignOf)
        if (ch == '@') {
            while (self.idx < self.source.len and isIdentCont(self.peek())) {
                _ = self.advance();
            }
            const lex = self.source[start_idx..self.idx];
            const kind: TokenKind = if (std.mem.eql(u8, lex, "@as"))
                .kw_as_builtin
            else if (std.mem.eql(u8, lex, "@import"))
                .kw_import_builtin
            else if (std.mem.eql(u8, lex, "@sizeOf"))
                .kw_sizeof_builtin
            else if (std.mem.eql(u8, lex, "@alignOf"))
                .kw_alignof_builtin
            else if (std.mem.eql(u8, lex, "@borrows"))
                .kw_borrows_builtin
            else if (std.mem.eql(u8, lex, "@cfg"))
                .kw_cfg_builtin
            else if (std.mem.eql(u8, lex, "@byteSwap"))
                .kw_byteswap_builtin
            else if (std.mem.eql(u8, lex, "@clz"))
                .kw_clz_builtin
            else if (std.mem.eql(u8, lex, "@ctz"))
                .kw_ctz_builtin
            else if (std.mem.eql(u8, lex, "@popCount"))
                .kw_popcount_builtin
            else if (std.mem.eql(u8, lex, "@embedFile"))
                .kw_embedfile_builtin
            else if (std.mem.eql(u8, lex, "@offsetOf"))
                .kw_offsetof_builtin
            else if (std.mem.eql(u8, lex, "@sliceFromRawParts"))
                .kw_slice_from_raw_parts_builtin
            else if (std.mem.eql(u8, lex, "@ptrCast"))
                .kw_ptr_cast_builtin
            else if (std.mem.eql(u8, lex, "@intFromPtr"))
                .kw_int_from_ptr_builtin
            else if (std.mem.eql(u8, lex, "@ptrFromInt"))
                .kw_ptr_from_int_builtin
            else if (std.mem.eql(u8, lex, "@volatileLoad"))
                .kw_volatile_load_builtin
            else if (std.mem.eql(u8, lex, "@volatileStore"))
                .kw_volatile_store_builtin
            else if (std.mem.eql(u8, lex, "@bitCast"))
                .kw_bit_cast_builtin
            else if (std.mem.eql(u8, lex, "@atomicLoad"))
                .kw_atomic_load_builtin
            else if (std.mem.eql(u8, lex, "@atomicStore"))
                .kw_atomic_store_builtin
            else if (std.mem.eql(u8, lex, "@atomicCas"))
                .kw_atomic_cas_builtin
            else if (std.mem.eql(u8, lex, "@atomicRmw"))
                .kw_atomic_rmw_builtin
            else if (std.mem.eql(u8, lex, "@fnAddr"))
                .kw_fn_addr_builtin
            else
                .invalid;
            return .{
                .kind = kind,
                .lexeme = lex,
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // Numeric literals: hex (`0x`), binary (`0b`), decimal int, float.
        if (std.ascii.isDigit(ch)) {
            return self.lexNumber(ch, start_line, start_col, start_idx);
        }

        // String literals with escape sequence validation.
        if (ch == '"') {
            return self.lexString(start_line, start_col, start_idx);
        }

        const kind: TokenKind = switch (ch) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            ',' => .comma,
            ':' => .colon,
            ';' => .semicolon,
            '.' => if (self.matchChar('.')) (if (self.matchChar('.')) .dot_dot_dot else .dot_dot) else .dot,
            '?' => .question,
            '%' => .percent,
            '~' => .tilde,
            '+' => if (self.matchChar('=')) .plus_eq else if (self.matchChar('%')) .plus_pct else .plus,
            '-' => if (self.matchChar('>')) .arrow else if (self.matchChar('=')) .minus_eq else if (self.matchChar('%')) .minus_pct else .minus,
            '*' => if (self.matchChar('=')) .star_eq else if (self.matchChar('%')) .star_pct else .star,
            '/' => if (self.matchChar('=')) .slash_eq else .slash,
            '=' => if (self.matchChar('=')) .eq_eq else if (self.matchChar('>')) .fat_arrow else .eq,
            '!' => if (self.matchChar('=')) .bang_eq else .bang,
            '<' => if (self.matchChar('=')) .lt_eq else if (self.matchChar('<')) .lt_lt else .lt,
            '>' => if (self.matchChar('=')) .gt_eq else if (self.matchChar('>')) .gt_gt else .gt,
            '&' => if (self.matchChar('&')) .amp_amp else .amp,
            '|' => if (self.matchChar('|')) .pipe_pipe else .pipe,
            '^' => .caret,
            else => .invalid,
        };

        return .{
            .kind = kind,
            .lexeme = self.source[start_idx..self.idx],
            .span = self.makeSpan(start_line, start_col, start_idx),
        };
    }

    fn lexNumber(self: *Lexer, first: u8, start_line: usize, start_col: usize, start_idx: usize) Token {
        var valid = true;
        // Hexadecimal: 0x... / 0X...
        if (first == '0' and (self.peek() == 'x' or self.peek() == 'X')) {
            _ = self.advance();
            var saw_digit = false;
            var prev_underscore = false;
            while (self.idx < self.source.len) {
                const c = self.peek();
                if (std.ascii.isHex(c)) {
                    saw_digit = true;
                    prev_underscore = false;
                    _ = self.advance();
                } else if (c == '_') {
                    if (!saw_digit or prev_underscore) valid = false;
                    prev_underscore = true;
                    _ = self.advance();
                } else {
                    break;
                }
            }
            if (!saw_digit or prev_underscore) valid = false;
            if (self.idx < self.source.len and isIdentStart(self.peek())) {
                while (self.idx < self.source.len and isIdentCont(self.peek())) {
                    _ = self.advance();
                }
                valid = false;
            }
            const lex = self.source[start_idx..self.idx];
            if (valid) {
                _ = parseIntLiteralU128(lex) catch {
                    valid = false;
                };
            }
            return .{
                .kind = if (valid) .int_lit else .invalid,
                .lexeme = lex,
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // Binary: 0b... / 0B...
        if (first == '0' and (self.peek() == 'b' or self.peek() == 'B')) {
            _ = self.advance();
            var saw_digit = false;
            var prev_underscore = false;
            while (self.idx < self.source.len) {
                const c = self.peek();
                if (c == '0' or c == '1') {
                    saw_digit = true;
                    prev_underscore = false;
                    _ = self.advance();
                } else if (c == '_') {
                    if (!saw_digit or prev_underscore) valid = false;
                    prev_underscore = true;
                    _ = self.advance();
                } else {
                    break;
                }
            }
            if (!saw_digit or prev_underscore) valid = false;
            if (self.idx < self.source.len and isIdentCont(self.peek())) {
                while (self.idx < self.source.len and isIdentCont(self.peek())) {
                    _ = self.advance();
                }
                valid = false;
            }
            const lex = self.source[start_idx..self.idx];
            if (valid) {
                _ = parseIntLiteralU128(lex) catch {
                    valid = false;
                };
            }
            return .{
                .kind = if (valid) .int_lit else .invalid,
                .lexeme = lex,
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // Decimal integer (or float if followed by `.digit` or `e`/`E`).
        var prev_underscore = false;
        while (self.idx < self.source.len) {
            const c = self.peek();
            if (std.ascii.isDigit(c)) {
                prev_underscore = false;
                _ = self.advance();
            } else if (c == '_') {
                if (prev_underscore) valid = false;
                prev_underscore = true;
                _ = self.advance();
            } else {
                break;
            }
        }
        if (prev_underscore) valid = false;

        var is_float = false;
        // Float fractional part: only when `.` is followed by a decimal digit (never consume `..`).
        if (self.peek() == '.' and std.ascii.isDigit(self.peekNext())) {
            is_float = true;
            _ = self.advance(); // .
            var frac_underscore = false;
            while (self.idx < self.source.len) {
                const c = self.peek();
                if (std.ascii.isDigit(c)) {
                    frac_underscore = false;
                    _ = self.advance();
                } else if (c == '_') {
                    if (frac_underscore) valid = false;
                    frac_underscore = true;
                    _ = self.advance();
                } else {
                    break;
                }
            }
            if (frac_underscore) valid = false;
        }

        // Optional exponent: e[+-]?digits
        if (self.peek() == 'e' or self.peek() == 'E') {
            is_float = true;
            _ = self.advance();
            if (self.peek() == '+' or self.peek() == '-') {
                _ = self.advance();
            }
            var saw_exp_digit = false;
            var exp_underscore = false;
            while (self.idx < self.source.len) {
                const c = self.peek();
                if (std.ascii.isDigit(c)) {
                    saw_exp_digit = true;
                    exp_underscore = false;
                    _ = self.advance();
                } else if (c == '_') {
                    if (!saw_exp_digit or exp_underscore) valid = false;
                    exp_underscore = true;
                    _ = self.advance();
                } else {
                    break;
                }
            }
            if (!saw_exp_digit or exp_underscore) valid = false;
        }

        // Reject invalid trailing identifier characters like `123abc`.
        if (self.idx < self.source.len and isIdentStart(self.peek())) {
            while (self.idx < self.source.len and isIdentCont(self.peek())) {
                _ = self.advance();
            }
            valid = false;
        }

        const lex = self.source[start_idx..self.idx];
        return .{
            .kind = if (!valid) .invalid else if (is_float) .float_lit else .int_lit,
            .lexeme = lex,
            .span = self.makeSpan(start_line, start_col, start_idx),
        };
    }

    fn lexString(self: *Lexer, start_line: usize, start_col: usize, start_idx: usize) Token {
        var valid = true;
        var terminated = false;
        while (self.idx < self.source.len) {
            const c = self.peek();
            if (c == '"') {
                _ = self.advance();
                terminated = true;
                break;
            }
            if (c == '\n') {
                // Unterminated string literal before newline.
                valid = false;
                break;
            }
            if (c == '\\') {
                _ = self.advance(); // consume '\'
                if (self.idx >= self.source.len) {
                    valid = false;
                    break;
                }
                const esc = self.advance();
                switch (esc) {
                    'n', 'r', 't', '\\', '"', '0' => {},
                    'x' => {
                        if (self.idx + 2 > self.source.len or
                            !std.ascii.isHex(self.source[self.idx]) or
                            !std.ascii.isHex(self.source[self.idx + 1]))
                        {
                            valid = false;
                        } else {
                            _ = self.advance();
                            _ = self.advance();
                        }
                    },
                    'u' => {
                        if (self.peek() != '{') {
                            valid = false;
                        } else {
                            _ = self.advance(); // {
                            const hstart = self.idx;
                            var hcount: usize = 0;
                            while (self.idx < self.source.len and self.peek() != '}' and self.peek() != '"' and self.peek() != '\n') {
                                if (!std.ascii.isHex(self.peek())) valid = false;
                                _ = self.advance();
                                hcount += 1;
                            }
                            if (self.peek() != '}' or hcount == 0 or hcount > 6) {
                                valid = false;
                            } else {
                                const hex_str = self.source[hstart..self.idx];
                                _ = self.advance(); // }
                                const cp = std.fmt.parseInt(u32, hex_str, 16) catch 0x110000;
                                if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) {
                                    valid = false;
                                }
                            }
                        }
                    },
                    else => {
                        valid = false;
                    },
                }
                continue;
            }
            _ = self.advance();
        }
        if (!terminated) valid = false;
        return .{
            .kind = if (valid) .string_lit else .invalid,
            .lexeme = self.source[start_idx..self.idx],
            .span = self.makeSpan(start_line, start_col, start_idx),
        };
    }

    fn matchChar(self: *Lexer, expected: u8) bool {
        if (self.idx < self.source.len and self.source[self.idx] == expected) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn makeSpan(self: *const Lexer, start_line: usize, start_col: usize, start_idx: usize) diag.Span {
        return .{
            .file = self.file,
            .start_line = start_line,
            .start_col = start_col,
            .end_line = self.line,
            .end_col = self.col,
            .byte_start = start_idx,
            .byte_end = self.idx,
        };
    }
};

/// Parses decimal, `0x` hex, or `0b` binary integer literals with `_` separators into `u128`.
pub fn parseIntLiteralU128(lex: []const u8) !u128 {
    var base: u8 = 10;
    var digits = lex;
    if (lex.len >= 2 and lex[0] == '0') {
        if (lex[1] == 'x' or lex[1] == 'X') {
            base = 16;
            digits = lex[2..];
        } else if (lex[1] == 'b' or lex[1] == 'B') {
            base = 2;
            digits = lex[2..];
        }
    }
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (digits) |ch| {
        if (ch == '_') continue;
        if (n >= buf.len) return error.Overflow;
        buf[n] = ch;
        n += 1;
    }
    if (n == 0) return error.InvalidCharacter;
    return try std.fmt.parseInt(u128, buf[0..n], base);
}

/// Decodes a validated Jig string literal (including surrounding quotes) into raw UTF-8 bytes.
pub fn decodeStringLiteral(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const inner = if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"')
        raw[1 .. raw.len - 1]
    else
        raw;
    var out = std.ArrayList(u8).init(allocator);
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] != '\\') {
            try out.append(inner[i]);
            continue;
        }
        i += 1;
        if (i >= inner.len) return error.InvalidEscape;
        switch (inner[i]) {
            'n' => try out.append('\n'),
            'r' => try out.append('\r'),
            't' => try out.append('\t'),
            '\\' => try out.append('\\'),
            '"' => try out.append('"'),
            '0' => try out.append(0),
            'x' => {
                if (i + 2 >= inner.len) return error.InvalidEscape;
                const val = try std.fmt.parseInt(u8, inner[i + 1 .. i + 3], 16);
                try out.append(val);
                i += 2;
            },
            'u' => {
                if (i + 2 >= inner.len or inner[i + 1] != '{') return error.InvalidEscape;
                const close = std.mem.indexOfScalarPos(u8, inner, i + 2, '}') orelse return error.InvalidEscape;
                const cp = try std.fmt.parseInt(u21, inner[i + 2 .. close], 16);
                var utf8_buf: [4]u8 = undefined;
                const ulen = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidEscape;
                try out.appendSlice(utf8_buf[0..ulen]);
                i = close;
            },
            else => return error.InvalidEscape,
        }
    }
    return try out.toOwnedSlice();
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentCont(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn keywordKind(s: []const u8) TokenKind {
    if (std.mem.eql(u8, s, "spec")) return .kw_spec;
    if (std.mem.eql(u8, s, "impl")) return .kw_impl;
    if (std.mem.eql(u8, s, "extern")) return .kw_extern;
    if (std.mem.eql(u8, s, "fn")) return .kw_fn;
    if (std.mem.eql(u8, s, "caps")) return .kw_caps;
    if (std.mem.eql(u8, s, "requires")) return .kw_requires;
    if (std.mem.eql(u8, s, "ensures")) return .kw_ensures;
    if (std.mem.eql(u8, s, "invariant")) return .kw_invariant;
    if (std.mem.eql(u8, s, "in")) return .kw_in;
    if (std.mem.eql(u8, s, "inout")) return .kw_inout;
    if (std.mem.eql(u8, s, "sink")) return .kw_sink;
    if (std.mem.eql(u8, s, "struct")) return .kw_struct;
    if (std.mem.eql(u8, s, "union")) return .kw_union;
    if (std.mem.eql(u8, s, "packed")) return .kw_packed;
    if (std.mem.eql(u8, s, "align")) return .kw_align;
    if (std.mem.eql(u8, s, "asm")) return .kw_asm;
    if (std.mem.eql(u8, s, "volatile")) return .kw_volatile;
    if (std.mem.eql(u8, s, "enum")) return .kw_enum;
    if (std.mem.eql(u8, s, "match")) return .kw_match;
    if (std.mem.eql(u8, s, "for")) return .kw_for;
    if (std.mem.eql(u8, s, "catch")) return .kw_catch;
    if (std.mem.eql(u8, s, "null")) return .kw_null;
    if (std.mem.eql(u8, s, "comptime")) return .kw_comptime;
    if (std.mem.eql(u8, s, "const")) return .kw_const;
    if (std.mem.eql(u8, s, "let")) return .kw_let;
    if (std.mem.eql(u8, s, "var")) return .kw_var;
    if (std.mem.eql(u8, s, "pub")) return .kw_pub;
    if (std.mem.eql(u8, s, "import")) return .kw_import;
    if (std.mem.eql(u8, s, "unsafe")) return .kw_unsafe;
    if (std.mem.eql(u8, s, "if")) return .kw_if;
    if (std.mem.eql(u8, s, "else")) return .kw_else;
    if (std.mem.eql(u8, s, "while")) return .kw_while;
    if (std.mem.eql(u8, s, "return")) return .kw_return;
    if (std.mem.eql(u8, s, "break")) return .kw_break;
    if (std.mem.eql(u8, s, "continue")) return .kw_continue;
    if (std.mem.eql(u8, s, "true")) return .kw_true;
    if (std.mem.eql(u8, s, "false")) return .kw_false;
    if (std.mem.eql(u8, s, "assert")) return .kw_assert;
    if (std.mem.eql(u8, s, "result")) return .kw_result;
    if (std.mem.eql(u8, s, "old")) return .kw_old;
    if (std.mem.eql(u8, s, "anytype")) return .kw_anytype;
    if (std.mem.eql(u8, s, "error")) return .kw_error;
    if (std.mem.eql(u8, s, "try")) return .kw_try;
    if (std.mem.eql(u8, s, "interface")) return .kw_interface;
    if (std.mem.eql(u8, s, "test")) return .kw_test;
    if (std.mem.eql(u8, s, "bench")) return .kw_bench;
    if (std.mem.eql(u8, s, "project")) return .kw_project;
    if (std.mem.eql(u8, s, "yield")) return .kw_yield;
    if (std.mem.eql(u8, s, "with")) return .kw_with;
    if (std.mem.eql(u8, s, "linear")) return .kw_linear;
    if (std.mem.eql(u8, s, "defer")) return .kw_defer;
    if (std.mem.eql(u8, s, "errdefer")) return .kw_errdefer;
    return .ident;
}

test "lexer hex, binary, range vs float, escapes, and doc comments" {
    var lex = Lexer.init("test.jig",
        \\/// doc line
        \\//// normal comment
        \\0xFF_00 0b1010 0..10 3.14e-2 ~ =>
        \\"ok\n\t\x41\u{0042}" "bad\q" "unterminated
    );

    const t_doc = lex.next();
    try std.testing.expectEqual(TokenKind.doc_comment, t_doc.kind);
    try std.testing.expectEqualStrings("/// doc line", t_doc.lexeme);

    const t_hex = lex.next();
    try std.testing.expectEqual(TokenKind.int_lit, t_hex.kind);
    try std.testing.expectEqual(@as(u128, 0xFF00), try parseIntLiteralU128(t_hex.lexeme));

    const t_bin = lex.next();
    try std.testing.expectEqual(TokenKind.int_lit, t_bin.kind);
    try std.testing.expectEqual(@as(u128, 0b1010), try parseIntLiteralU128(t_bin.lexeme));

    // `0..10` must tokenize as int_lit, dot_dot, int_lit (never float).
    try std.testing.expectEqual(TokenKind.int_lit, lex.next().kind);
    try std.testing.expectEqual(TokenKind.dot_dot, lex.next().kind);
    try std.testing.expectEqual(TokenKind.int_lit, lex.next().kind);

    const t_flt = lex.next();
    try std.testing.expectEqual(TokenKind.float_lit, t_flt.kind);
    try std.testing.expectEqualStrings("3.14e-2", t_flt.lexeme);

    try std.testing.expectEqual(TokenKind.tilde, lex.next().kind);
    try std.testing.expectEqual(TokenKind.fat_arrow, lex.next().kind);

    const t_ok_str = lex.next();
    try std.testing.expectEqual(TokenKind.string_lit, t_ok_str.kind);
    const decoded = try decodeStringLiteral(std.testing.allocator, t_ok_str.lexeme);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("ok\n\tAB", decoded);

    try std.testing.expectEqual(TokenKind.invalid, lex.next().kind); // bad escape \q
    try std.testing.expectEqual(TokenKind.invalid, lex.next().kind); // unterminated
}
