const std = @import("std");
const diag = @import("diag.zig");

pub const TokenKind = enum {
    eof,
    invalid,
    ident,
    int_lit,
    string_lit,

    // Keywords
    kw_spec,
    kw_impl,
    kw_fn,
    kw_caps,
    kw_requires,
    kw_ensures,
    kw_invariant,
    kw_in,
    kw_inout,
    kw_sink,
    kw_struct,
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
    kw_as_builtin, // @as
    kw_import_builtin, // @import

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
    arrow, // ->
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

    fn peekNext(self: *const Lexer) u8 {
        if (self.idx + 1 >= self.source.len) return 0;
        return self.source[self.idx + 1];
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

        // Builtins (@as)
        if (ch == '@') {
            while (self.idx < self.source.len and isIdentCont(self.peek())) {
                _ = self.advance();
            }
            const lex = self.source[start_idx..self.idx];
            const kind: TokenKind = if (std.mem.eql(u8, lex, "@as")) .kw_as_builtin else if (std.mem.eql(u8, lex, "@import")) .kw_import_builtin else .invalid;
            return .{
                .kind = kind,
                .lexeme = lex,
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // Integer literals
        if (std.ascii.isDigit(ch)) {
            while (self.idx < self.source.len and (std.ascii.isDigit(self.peek()) or self.peek() == '_')) {
                _ = self.advance();
            }
            return .{
                .kind = .int_lit,
                .lexeme = self.source[start_idx..self.idx],
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
        }

        // String literals
        if (ch == '"') {
            while (self.idx < self.source.len and self.peek() != '"') {
                if (self.peek() == '\\' and self.idx + 1 < self.source.len) {
                    _ = self.advance();
                }
                _ = self.advance();
            }
            if (self.idx < self.source.len and self.peek() == '"') {
                _ = self.advance();
            }
            return .{
                .kind = .string_lit,
                .lexeme = self.source[start_idx..self.idx],
                .span = self.makeSpan(start_line, start_col, start_idx),
            };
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
            '.' => .dot,
            '?' => .question,
            '%' => .percent,
            '+' => if (self.matchChar('=')) .plus_eq else if (self.matchChar('%')) .plus_pct else .plus,
            '-' => if (self.matchChar('>')) .arrow else if (self.matchChar('=')) .minus_eq else if (self.matchChar('%')) .minus_pct else .minus,
            '*' => if (self.matchChar('=')) .star_eq else if (self.matchChar('%')) .star_pct else .star,
            '/' => if (self.matchChar('=')) .slash_eq else .slash,
            '=' => if (self.matchChar('=')) .eq_eq else .eq,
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

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentCont(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn keywordKind(s: []const u8) TokenKind {
    if (std.mem.eql(u8, s, "spec")) return .kw_spec;
    if (std.mem.eql(u8, s, "impl")) return .kw_impl;
    if (std.mem.eql(u8, s, "fn")) return .kw_fn;
    if (std.mem.eql(u8, s, "caps")) return .kw_caps;
    if (std.mem.eql(u8, s, "requires")) return .kw_requires;
    if (std.mem.eql(u8, s, "ensures")) return .kw_ensures;
    if (std.mem.eql(u8, s, "invariant")) return .kw_invariant;
    if (std.mem.eql(u8, s, "in")) return .kw_in;
    if (std.mem.eql(u8, s, "inout")) return .kw_inout;
    if (std.mem.eql(u8, s, "sink")) return .kw_sink;
    if (std.mem.eql(u8, s, "struct")) return .kw_struct;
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
    return .ident;
}
