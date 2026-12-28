const std = @import("std");

pub const TranslateOptions = struct {
    header_path: []const u8,
    include_dirs: []const []const u8 = &.{},
    defines: []const []const u8 = &.{},
};

const TokKind = enum {
    ident,
    int_lit,
    str_lit,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    star,
    comma,
    semi,
    eq,
    minus,
    plus,
    ellipsis,
    other,
    eof,
};

const Tok = struct {
    kind: TokKind,
    text: []const u8,
    in_target: bool,
};

const StructField = struct {
    name: []const u8,
    jig_ty: []const u8,
};

const StructDef = struct {
    name: []const u8,
    is_union: bool,
    fields: []const StructField,
};

const FnParam = struct {
    name: []const u8,
    jig_ty: []const u8,
};

const FnDef = struct {
    name: []const u8,
    params: []const FnParam,
    ret_ty: []const u8,
    is_varargs: bool,
};

const ConstDef = struct {
    name: []const u8,
    is_string: bool,
    value: []const u8,
};

fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentCont(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

fn isJigKeyword(name: []const u8) bool {
    const kws = [_][]const u8{
        "spec",      "impl",      "fn",       "let",       "var",       "const",
        "pub",       "extern",    "struct",   "union",     "enum",      "packed",
        "align",     "asm",       "volatile", "unsafe",    "import",    "return",
        "if",        "else",      "while",    "for",       "break",     "continue",
        "match",     "try",       "catch",    "defer",     "errdefer",  "with",
        "yield",     "caps",      "requires", "ensures",   "invariant", "true",
        "false",     "null",      "and",      "or",        "not",       "in",
        "inout",     "sink",      "error",    "test",      "interface", "linear",
        "project",   "old",       "result",   "type",      "anyopaque", "anytype",
        "void",      "bool",      "i8",       "i16",       "i32",       "i64",
        "u8",        "u16",       "u32",      "u64",       "usize",     "isize",
        "f32",       "f64",
    };
    for (kws) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

fn sanitizeParamName(allocator: std.mem.Allocator, raw: []const u8, idx: usize) ![]const u8 {
    if (raw.len == 0) return try std.fmt.allocPrint(allocator, "arg{d}", .{idx});
    if (isJigKeyword(raw)) return try std.fmt.allocPrint(allocator, "{s}_p", .{raw});
    return raw;
}

fn pathBasename(p: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, p, '/')) |idx| {
        return p[idx + 1 ..];
    }
    return p;
}

fn tokenizePreprocessed(allocator: std.mem.Allocator, src: []const u8, target_basename: []const u8) ![]Tok {
    var toks = std.ArrayList(Tok).init(allocator);
    var in_target = true;
    var i: usize = 0;
    var at_line_start = true;

    while (i < src.len) {
        const c = src[i];
        if (c == '\n') {
            at_line_start = true;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\r') {
            i += 1;
            continue;
        }
        if (at_line_start and c == '#') {
            const line_start = i;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            const line = src[line_start..i];
            if (std.mem.indexOfScalar(u8, line, '"')) |q1| {
                if (std.mem.indexOfScalarPos(u8, line, q1 + 1, '"')) |q2| {
                    const fname = line[q1 + 1 .. q2];
                    in_target = std.mem.eql(u8, pathBasename(fname), target_basename);
                }
            }
            at_line_start = false;
            continue;
        }
        at_line_start = false;

        // Skip comments if any remain
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < src.len) i += 2;
            continue;
        }

        if (c == '"') {
            const s = i;
            i += 1;
            while (i < src.len and src[i] != '"') {
                if (src[i] == '\\' and i + 1 < src.len) i += 2 else i += 1;
            }
            if (i < src.len) i += 1;
            try toks.append(.{ .kind = .str_lit, .text = src[s..i], .in_target = in_target });
            continue;
        }
        if (c == '\'') {
            const s = i;
            i += 1;
            while (i < src.len and src[i] != '\'') {
                if (src[i] == '\\' and i + 1 < src.len) i += 2 else i += 1;
            }
            if (i < src.len) i += 1;
            try toks.append(.{ .kind = .other, .text = src[s..i], .in_target = in_target });
            continue;
        }
        if (isIdentStart(c)) {
            const s = i;
            i += 1;
            while (i < src.len and isIdentCont(src[i])) : (i += 1) {}
            try toks.append(.{ .kind = .ident, .text = src[s..i], .in_target = in_target });
            continue;
        }
        if (c >= '0' and c <= '9') {
            const s = i;
            i += 1;
            while (i < src.len and (isIdentCont(src[i]) or src[i] == '.')) : (i += 1) {}
            try toks.append(.{ .kind = .int_lit, .text = src[s..i], .in_target = in_target });
            continue;
        }
        if (c == '.' and i + 2 < src.len and src[i + 1] == '.' and src[i + 2] == '.') {
            try toks.append(.{ .kind = .ellipsis, .text = "...", .in_target = in_target });
            i += 3;
            continue;
        }

        const kind: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            '*' => .star,
            ',' => .comma,
            ';' => .semi,
            '=' => .eq,
            '-' => .minus,
            '+' => .plus,
            else => .other,
        };
        try toks.append(.{ .kind = kind, .text = src[i .. i + 1], .in_target = in_target });
        i += 1;
    }
    try toks.append(.{ .kind = .eof, .text = "", .in_target = false });
    return toks.toOwnedSlice();
}

const CType = struct {
    base: []const u8, // resolved Jig base type name (e.g., "u8", "i32", "u64", "void", "anyopaque", or struct name)
    is_char: bool = false, // true when C `char` (distinguishes `char*` -> `[*:0]u8` from `unsigned char*` -> `[*]u8`)
    is_uchar: bool = false, // true when C `unsigned char` / `Byte` / `Bytef`
    is_const: bool = false,
    ptr_depth: u8 = 0,
    valid: bool = true,
};

const CParser = struct {
    allocator: std.mem.Allocator,
    toks: []const Tok,
    pos: usize = 0,
    typedefs: std.StringHashMap(CType),
    emitted_structs: std.StringHashMap(void),
    emitted_fns: std.StringHashMap(void),
    emitted_consts: std.StringHashMap(void),
    structs: std.ArrayList(StructDef),
    fns: std.ArrayList(FnDef),
    consts: std.ArrayList(ConstDef),

    fn init(allocator: std.mem.Allocator, toks: []const Tok) CParser {
        return .{
            .allocator = allocator,
            .toks = toks,
            .typedefs = std.StringHashMap(CType).init(allocator),
            .emitted_structs = std.StringHashMap(void).init(allocator),
            .emitted_fns = std.StringHashMap(void).init(allocator),
            .emitted_consts = std.StringHashMap(void).init(allocator),
            .structs = std.ArrayList(StructDef).init(allocator),
            .fns = std.ArrayList(FnDef).init(allocator),
            .consts = std.ArrayList(ConstDef).init(allocator),
        };
    }

    fn peek(self: *const CParser) Tok {
        if (self.pos >= self.toks.len) return self.toks[self.toks.len - 1];
        return self.toks[self.pos];
    }

    fn advance(self: *CParser) Tok {
        const t = self.peek();
        if (self.pos + 1 < self.toks.len) self.pos += 1;
        return t;
    }

    fn isText(self: *const CParser, s: []const u8) bool {
        return self.peek().kind == .ident and std.mem.eql(u8, self.peek().text, s);
    }

    fn skipBalanced(self: *CParser, open_k: TokKind, close_k: TokKind) void {
        if (self.peek().kind != open_k) return;
        var depth: usize = 0;
        while (self.peek().kind != .eof) {
            const k = self.advance().kind;
            if (k == open_k) {
                depth += 1;
            } else if (k == close_k) {
                if (depth > 0) depth -= 1;
                if (depth == 0) break;
            }
        }
    }

    fn skipNoise(self: *CParser) void {
        while (self.peek().kind == .ident) {
            const t = self.peek().text;
            if (std.mem.eql(u8, t, "__attribute__") or std.mem.eql(u8, t, "__attribute") or std.mem.eql(u8, t, "__asm__") or std.mem.eql(u8, t, "__asm") or std.mem.eql(u8, t, "_Alignas")) {
                _ = self.advance();
                if (self.peek().kind == .lparen) self.skipBalanced(.lparen, .rparen);
                continue;
            }
            if (std.mem.eql(u8, t, "__extension__") or std.mem.eql(u8, t, "restrict") or std.mem.eql(u8, t, "__restrict") or std.mem.eql(u8, t, "__restrict__") or std.mem.eql(u8, t, "volatile") or std.mem.eql(u8, t, "__volatile__") or std.mem.eql(u8, t, "register") or std.mem.eql(u8, t, "inline") or std.mem.eql(u8, t, "__inline") or std.mem.eql(u8, t, "__inline__")) {
                _ = self.advance();
                continue;
            }
            break;
        }
    }

    fn skipToSemiOrBrace(self: *CParser) void {
        var brace_d: usize = 0;
        while (self.peek().kind != .eof) {
            const k = self.advance().kind;
            if (k == .lbrace) {
                brace_d += 1;
            } else if (k == .rbrace) {
                if (brace_d > 0) brace_d -= 1;
                if (brace_d == 0) {
                    if (self.peek().kind == .semi) _ = self.advance();
                    return;
                }
            } else if (k == .semi and brace_d == 0) {
                return;
            }
        }
    }

    fn toJigType(self: *CParser, ct: CType) !?[]const u8 {
        if (!ct.valid) return null;
        if (ct.ptr_depth == 0) {
            if (std.mem.eql(u8, ct.base, "anyopaque")) return null;
            return ct.base;
        }
        if (ct.ptr_depth == 1) {
            if (std.mem.eql(u8, ct.base, "void") or std.mem.eql(u8, ct.base, "anyopaque")) {
                return if (ct.is_const) "*const anyopaque" else "*anyopaque";
            }
            if (ct.is_char) {
                return if (ct.is_const) "[*:0]const u8" else "[*:0]u8";
            }
            if (ct.is_uchar) {
                return if (ct.is_const) "[*]const u8" else "[*]u8";
            }
            if (ct.is_const) {
                return try std.fmt.allocPrint(self.allocator, "*const {s}", .{ct.base});
            }
            return try std.fmt.allocPrint(self.allocator, "*{s}", .{ct.base});
        }
        // Double/multi pointers -> *anyopaque for C ABI safety
        return "*anyopaque";
    }

    fn parseTypeSpec(self: *CParser, allow_inline_def: bool) anyerror!CType {
        self.skipNoise();
        var is_const = false;
        var is_unsigned = false;
        var is_signed = false;
        var long_count: u8 = 0;
        var is_short = false;
        var has_int = false;
        var has_char = false;
        var has_void = false;
        var has_float = false;
        var has_double = false;
        var has_bool = false;
        var custom_name: ?[]const u8 = null;

        while (self.peek().kind == .ident) {
            self.skipNoise();
            if (self.peek().kind != .ident) break;
            const t = self.peek().text;
            if (std.mem.eql(u8, t, "const") or std.mem.eql(u8, t, "__const")) {
                is_const = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "unsigned")) {
                is_unsigned = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "signed")) {
                is_signed = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "long")) {
                long_count += 1;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "short")) {
                is_short = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "int")) {
                has_int = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "char")) {
                has_char = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "void")) {
                has_void = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "float")) {
                has_float = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "double")) {
                has_double = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "_Bool") or std.mem.eql(u8, t, "bool")) {
                has_bool = true;
                _ = self.advance();
            } else if (std.mem.eql(u8, t, "struct") or std.mem.eql(u8, t, "union")) {
                const is_union = std.mem.eql(u8, t, "union");
                const tok_in_target = self.peek().in_target;
                _ = self.advance();
                var tag: ?[]const u8 = null;
                if (self.peek().kind == .ident) {
                    tag = self.advance().text;
                }
                if (self.peek().kind == .lbrace) {
                    if (allow_inline_def and tok_in_target and tag != null) {
                        try self.parseStructBody(tag.?, is_union);
                    } else {
                        self.skipBalanced(.lbrace, .rbrace);
                    }
                }
                if (tag) |tg| {
                    if (self.emitted_structs.contains(tg)) {
                        custom_name = tg;
                    } else {
                        custom_name = "anyopaque";
                    }
                } else {
                    custom_name = "anyopaque";
                }
                break;
            } else if (std.mem.eql(u8, t, "enum")) {
                const tok_in_target = self.peek().in_target;
                _ = self.advance();
                if (self.peek().kind == .ident) _ = self.advance();
                if (self.peek().kind == .lbrace) {
                    if (allow_inline_def and tok_in_target) {
                        try self.parseEnumBody();
                    } else {
                        self.skipBalanced(.lbrace, .rbrace);
                    }
                }
                has_int = true;
                break;
            } else {
                // Stop if we already have a primitive or custom type
                if (is_unsigned or is_signed or long_count > 0 or is_short or has_int or has_char or has_void or has_float or has_double or has_bool or custom_name != null) {
                    break;
                }
                custom_name = self.advance().text;
                break;
            }
        }

        // Handle trailing `const` before `*`, e.g., `void const *`
        while (self.peek().kind == .ident and (std.mem.eql(u8, self.peek().text, "const") or std.mem.eql(u8, self.peek().text, "__const"))) {
            is_const = true;
            _ = self.advance();
        }

        var ct = CType{ .base = "i32", .is_const = is_const };
        if (custom_name) |cn| {
            if (self.typedefs.get(cn)) |td| {
                ct = td;
                if (is_const) ct.is_const = true;
            } else if (std.mem.eql(u8, cn, "int8_t") or std.mem.eql(u8, cn, "__int8_t")) {
                ct.base = "i8";
            } else if (std.mem.eql(u8, cn, "uint8_t") or std.mem.eql(u8, cn, "__uint8_t")) {
                ct.base = "u8";
                ct.is_uchar = true;
            } else if (std.mem.eql(u8, cn, "int16_t") or std.mem.eql(u8, cn, "__int16_t")) {
                ct.base = "i16";
            } else if (std.mem.eql(u8, cn, "uint16_t") or std.mem.eql(u8, cn, "__uint16_t")) {
                ct.base = "u16";
            } else if (std.mem.eql(u8, cn, "int32_t") or std.mem.eql(u8, cn, "__int32_t")) {
                ct.base = "i32";
            } else if (std.mem.eql(u8, cn, "uint32_t") or std.mem.eql(u8, cn, "__uint32_t")) {
                ct.base = "u32";
            } else if (std.mem.eql(u8, cn, "int64_t") or std.mem.eql(u8, cn, "__int64_t") or std.mem.eql(u8, cn, "off_t") or std.mem.eql(u8, cn, "off64_t")) {
                ct.base = "i64";
            } else if (std.mem.eql(u8, cn, "uint64_t") or std.mem.eql(u8, cn, "__uint64_t")) {
                ct.base = "u64";
            } else if (std.mem.eql(u8, cn, "size_t")) {
                ct.base = "usize";
            } else if (std.mem.eql(u8, cn, "ssize_t") or std.mem.eql(u8, cn, "ptrdiff_t")) {
                ct.base = "isize";
            } else if (std.mem.eql(u8, cn, "uintptr_t")) {
                ct.base = "usize";
            } else if (std.mem.eql(u8, cn, "intptr_t")) {
                ct.base = "isize";
            } else if (std.mem.eql(u8, cn, "anyopaque")) {
                ct.base = "anyopaque";
            } else if (self.emitted_structs.contains(cn)) {
                ct.base = cn;
            } else {
                ct.base = "anyopaque";
                ct.valid = false;
            }
        } else if (has_void) {
            ct.base = "void";
        } else if (has_bool) {
            ct.base = "bool";
        } else if (has_float) {
            ct.base = "f32";
        } else if (has_double) {
            ct.base = "f64";
        } else if (has_char) {
            if (is_unsigned) {
                ct.base = "u8";
                ct.is_uchar = true;
            } else if (is_signed) {
                ct.base = "i8";
            } else {
                ct.base = "u8";
                ct.is_char = true;
            }
        } else if (is_short) {
            ct.base = if (is_unsigned) "u16" else "i16";
        } else if (long_count >= 1) {
            ct.base = if (is_unsigned) "u64" else "i64";
        } else if (has_int or is_unsigned or is_signed) {
            ct.base = if (is_unsigned) "u32" else "i32";
        } else {
            ct.valid = false;
        }

        return ct;
    }

    fn parsePointerStars(self: *CParser, ct: *CType) void {
        while (true) {
            self.skipNoise();
            if (self.peek().kind == .star) {
                _ = self.advance();
                ct.ptr_depth += 1;
                if (std.mem.eql(u8, ct.base, "anyopaque")) ct.valid = true;
                while (self.peek().kind == .ident) {
                    const t = self.peek().text;
                    if (std.mem.eql(u8, t, "const") or std.mem.eql(u8, t, "__const") or std.mem.eql(u8, t, "restrict") or std.mem.eql(u8, t, "__restrict") or std.mem.eql(u8, t, "__restrict__") or std.mem.eql(u8, t, "volatile")) {
                        _ = self.advance();
                    } else break;
                }
            } else break;
        }
    }

    fn parseEnumBody(self: *CParser) !void {
        if (self.peek().kind != .lbrace) return;
        _ = self.advance();
        var next_val: i64 = 0;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            if (self.peek().kind != .ident) {
                _ = self.advance();
                continue;
            }
            const name = self.advance().text;
            var have_val = true;
            if (self.peek().kind == .eq) {
                _ = self.advance();
                var neg = false;
                if (self.peek().kind == .minus) {
                    neg = true;
                    _ = self.advance();
                } else if (self.peek().kind == .plus) {
                    _ = self.advance();
                }
                if (self.peek().kind == .int_lit) {
                    const raw = self.advance().text;
                    if (parseCInt(raw)) |v| {
                        next_val = if (neg) -v else v;
                    } else {
                        have_val = false;
                    }
                } else {
                    have_val = false;
                }
                while (self.peek().kind != .comma and self.peek().kind != .rbrace and self.peek().kind != .eof) {
                    _ = self.advance();
                }
            }
            if (have_val and name.len > 0 and name[0] != '_' and !isJigKeyword(name) and !self.emitted_consts.contains(name)) {
                try self.emitted_consts.put(name, {});
                const val_str = try std.fmt.allocPrint(self.allocator, "{d}", .{next_val});
                try self.consts.append(.{ .name = name, .is_string = false, .value = val_str });
            }
            next_val += 1;
            if (self.peek().kind == .comma) _ = self.advance();
        }
        if (self.peek().kind == .rbrace) _ = self.advance();
    }

    fn parseStructBody(self: *CParser, name: []const u8, is_union: bool) anyerror!void {
        if (self.peek().kind != .lbrace) return;
        if (name.len == 0 or name[0] == '_' or isJigKeyword(name) or self.emitted_structs.contains(name)) {
            self.skipBalanced(.lbrace, .rbrace);
            return;
        }
        _ = self.advance(); // '{'
        var fields = std.ArrayList(StructField).init(self.allocator);
        var ok = true;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            self.skipNoise();
            if (self.peek().kind == .rbrace) break;
            var fty = try self.parseTypeSpec(false);
            self.parsePointerStars(&fty);
            if (self.peek().kind != .ident) {
                ok = false;
                self.skipToSemiOrBrace();
                continue;
            }
            const fname_raw = self.advance().text;
            // Reject bitfields, arrays, function pointers, or comma-separated multi-declarators for simplicity
            if (self.peek().kind != .semi) {
                ok = false;
                while (self.peek().kind != .semi and self.peek().kind != .rbrace and self.peek().kind != .eof) {
                    if (self.peek().kind == .lbrace) self.skipBalanced(.lbrace, .rbrace) else _ = self.advance();
                }
                if (self.peek().kind == .semi) _ = self.advance();
                continue;
            }
            _ = self.advance(); // ';'
            const jty = (try self.toJigType(fty)) orelse {
                ok = false;
                continue;
            };
            if (std.mem.eql(u8, jty, "void")) {
                ok = false;
                continue;
            }
            const fname = try sanitizeParamName(self.allocator, fname_raw, fields.items.len);
            try fields.append(.{ .name = fname, .jig_ty = jty });
        }
        if (self.peek().kind == .rbrace) _ = self.advance();
        if (ok and fields.items.len > 0) {
            try self.emitted_structs.put(name, {});
            try self.structs.append(.{
                .name = name,
                .is_union = is_union,
                .fields = try fields.toOwnedSlice(),
            });
        }
    }

    fn parseAll(self: *CParser) !void {
        while (self.peek().kind != .eof) {
            self.skipNoise();
            if (self.peek().kind == .eof) break;
            if (self.peek().kind == .semi) {
                _ = self.advance();
                continue;
            }

            // typedef ...
            if (self.isText("typedef")) {
                const td_in_target = self.peek().in_target;
                _ = self.advance();
                var base = try self.parseTypeSpec(true);
                self.parsePointerStars(&base);
                // Function pointer typedefs: typedef ret (*name)(...);
                if (self.peek().kind == .lparen) {
                    self.skipBalanced(.lparen, .rparen);
                    if (self.peek().kind == .lparen) self.skipBalanced(.lparen, .rparen);
                    self.skipToSemiOrBrace();
                    continue;
                }
                if (self.peek().kind == .ident) {
                    const alias = self.advance().text;
                    if (self.peek().kind == .semi) {
                        _ = self.advance();
                        if (base.valid) {
                            try self.typedefs.put(alias, base);
                        } else if (td_in_target and self.emitted_structs.contains(alias)) {
                            try self.typedefs.put(alias, .{ .base = alias, .valid = true });
                        }
                        continue;
                    }
                }
                self.skipToSemiOrBrace();
                continue;
            }

            // Standalone struct / union / enum
            if (self.isText("struct") or self.isText("union") or self.isText("enum")) {
                _ = try self.parseTypeSpec(true);
                if (self.peek().kind == .semi) {
                    _ = self.advance();
                    continue;
                }
                self.skipToSemiOrBrace();
                continue;
            }

            // Function prototype (with optional `extern` / `static`)
            var is_static = false;
            while (self.isText("extern") or self.isText("static")) {
                if (self.isText("static")) is_static = true;
                _ = self.advance();
                self.skipNoise();
            }

            const decl_in_target = self.peek().in_target;
            var ret = try self.parseTypeSpec(false);
            self.parsePointerStars(&ret);
            if (self.peek().kind != .ident) {
                self.skipToSemiOrBrace();
                continue;
            }
            const fn_name = self.advance().text;
            self.skipNoise();
            if (self.peek().kind != .lparen) {
                self.skipToSemiOrBrace();
                continue;
            }
            _ = self.advance(); // '('

            var params = std.ArrayList(FnParam).init(self.allocator);
            var is_varargs = false;
            var params_ok = true;

            if (self.peek().kind != .rparen) {
                while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                    self.skipNoise();
                    if (self.peek().kind == .ellipsis) {
                        is_varargs = true;
                        _ = self.advance();
                        break;
                    }
                    var pty = try self.parseTypeSpec(false);
                    self.parsePointerStars(&pty);

                    // Single `(void)` parameter list
                    if (std.mem.eql(u8, pty.base, "void") and pty.ptr_depth == 0 and self.peek().kind == .rparen and params.items.len == 0) {
                        break;
                    }

                    // Function pointer parameter -> skip this prototype
                    if (self.peek().kind == .lparen) {
                        params_ok = false;
                        self.skipBalanced(.lparen, .rparen);
                        if (self.peek().kind == .lparen) self.skipBalanced(.lparen, .rparen);
                        while (self.peek().kind != .comma and self.peek().kind != .rparen and self.peek().kind != .eof) _ = self.advance();
                        if (self.peek().kind == .comma) _ = self.advance();
                        continue;
                    }

                    var pname_raw: []const u8 = "";
                    if (self.peek().kind == .ident) {
                        pname_raw = self.advance().text;
                    }
                    // Array parameter `T x[]` -> treat as pointer
                    if (self.peek().kind == .lbracket) {
                        self.skipBalanced(.lbracket, .rbracket);
                        pty.ptr_depth += 1;
                        if (std.mem.eql(u8, pty.base, "anyopaque")) pty.valid = true;
                    }

                    if (try self.toJigType(pty)) |jty| {
                        if (std.mem.eql(u8, jty, "void")) {
                            params_ok = false;
                        } else {
                            const pname = try sanitizeParamName(self.allocator, pname_raw, params.items.len);
                            try params.append(.{ .name = pname, .jig_ty = jty });
                        }
                    } else {
                        params_ok = false;
                    }

                    if (self.peek().kind == .comma) {
                        _ = self.advance();
                    } else {
                        break;
                    }
                }
            }
            if (self.peek().kind == .rparen) _ = self.advance();
            self.skipNoise();

            // Skip inline function definitions `{ ... }`
            if (self.peek().kind == .lbrace) {
                self.skipBalanced(.lbrace, .rbrace);
                continue;
            }
            if (self.peek().kind == .semi) _ = self.advance();

            if (!decl_in_target or is_static or !params_ok) continue;
            if (fn_name.len == 0 or fn_name[0] == '_' or isJigKeyword(fn_name)) continue;
            if (self.emitted_fns.contains(fn_name)) continue;

            const ret_jty = (try self.toJigType(ret)) orelse continue;
            try self.emitted_fns.put(fn_name, {});
            try self.fns.append(.{
                .name = fn_name,
                .params = try params.toOwnedSlice(),
                .ret_ty = ret_jty,
                .is_varargs = is_varargs,
            });
        }
    }
};

fn parseCInt(raw_in: []const u8) ?i64 {
    var s = std.mem.trim(u8, raw_in, " \t\r\n");
    while (s.len >= 2 and s[0] == '(' and s[s.len - 1] == ')') {
        s = std.mem.trim(u8, s[1 .. s.len - 1], " \t\r\n");
    }
    if (s.len == 0) return null;
    var neg = false;
    if (s[0] == '-') {
        neg = true;
        s = std.mem.trim(u8, s[1..], " \t");
    } else if (s[0] == '+') {
        s = std.mem.trim(u8, s[1..], " \t");
    }
    while (s.len > 0 and (s[s.len - 1] == 'U' or s[s.len - 1] == 'u' or s[s.len - 1] == 'L' or s[s.len - 1] == 'l')) {
        s = s[0 .. s.len - 1];
    }
    if (s.len == 0) return null;
    const val = std.fmt.parseInt(i64, s, 0) catch return null;
    return if (neg) -val else val;
}

fn scanRawDefines(
    allocator: std.mem.Allocator,
    raw_header: []const u8,
    emitted: *std.StringHashMap(void),
    consts: *std.ArrayList(ConstDef),
) !void {
    var it = std.mem.splitScalar(u8, raw_header, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "#define")) continue;
        var rest = line["#define".len..];
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) continue;
        rest = std.mem.trimLeft(u8, rest, " \t");
        var end: usize = 0;
        while (end < rest.len and isIdentCont(rest[end])) : (end += 1) {}
        if (end == 0) continue;
        const name = rest[0..end];
        // Skip function-like macros `#define FOO(x)`
        if (end < rest.len and rest[end] == '(') continue;
        if (name[0] == '_' or isJigKeyword(name) or emitted.contains(name)) continue;

        var val = std.mem.trim(u8, rest[end..], " \t");
        // Strip trailing C comments
        if (std.mem.indexOf(u8, val, "/*")) |ci| val = std.mem.trim(u8, val[0..ci], " \t");
        if (std.mem.indexOf(u8, val, "//")) |ci| val = std.mem.trim(u8, val[0..ci], " \t");
        if (val.len == 0) continue;

        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            try emitted.put(name, {});
            try consts.append(.{ .name = name, .is_string = true, .value = val });
        } else if (parseCInt(val)) |iv| {
            try emitted.put(name, {});
            const vs = try std.fmt.allocPrint(allocator, "{d}", .{iv});
            try consts.append(.{ .name = name, .is_string = false, .value = vs });
        }
    }
}

pub fn translateHeader(allocator: std.mem.Allocator, opts: TranslateOptions) ![]u8 {
    // 1. Read raw header and compute SHA-256 stamp
    const raw_header = try std.fs.cwd().readFileAlloc(allocator, opts.header_path, 32 * 1024 * 1024);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw_header, &digest, .{});
    const hex_digest = std.fmt.bytesToHex(digest, .lower);

    // 2. Invoke `cc -E` with `-I` and `-D`
    var argv = std.ArrayList([]const u8).init(allocator);
    try argv.append("cc");
    try argv.append("-E");
    for (opts.include_dirs) |inc| {
        try argv.append(try std.fmt.allocPrint(allocator, "-I{s}", .{inc}));
    }
    for (opts.defines) |def| {
        try argv.append(try std.fmt.allocPrint(allocator, "-D{s}", .{def}));
    }
    try argv.append(opts.header_path);

    const res = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = argv.items,
        .max_output_bytes = 64 * 1024 * 1024,
    });
    const exit_ok = switch (res.term) {
        .Exited => |code| code == 0,
        else => false,
    };
    if (!exit_ok) {
        return error.PreprocessFailed;
    }

    // 3. Tokenize & parse preprocessed C declarations
    const toks = try tokenizePreprocessed(allocator, res.stdout, pathBasename(opts.header_path));
    var parser = CParser.init(allocator, toks);
    try scanRawDefines(allocator, raw_header, &parser.emitted_consts, &parser.consts);
    try parser.parseAll();

    // 4. Emit valid Jig FFI module
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.print("// Auto-generated by `jig translate-c` — DO NOT EDIT MANUALLY\n", .{});
    try w.print("// source: {s}\n", .{opts.header_path});
    try w.print("// sha256: {s}\n\n", .{hex_digest});

    for (parser.consts.items) |c| {
        if (c.is_string) {
            try w.print("pub const {s}: []const u8 = {s};\n", .{ c.name, c.value });
        } else {
            try w.print("pub const {s}: i64 = {s};\n", .{ c.name, c.value });
        }
    }
    if (parser.consts.items.len > 0) try w.writeByte('\n');

    for (parser.structs.items) |sd| {
        const kw = if (sd.is_union) "extern union" else "extern struct";
        try w.print("pub {s} {s} {{\n", .{ kw, sd.name });
        for (sd.fields) |f| {
            try w.print("    {s}: {s},\n", .{ f.name, f.jig_ty });
        }
        try w.writeAll("}\n\n");
    }

    for (parser.fns.items) |f| {
        try w.print("pub extern \"c\" fn {s}(", .{f.name});
        for (f.params, 0..) |p, pi| {
            if (pi > 0) try w.writeAll(", ");
            try w.print("{s}: {s}", .{ p.name, p.jig_ty });
        }
        if (f.is_varargs) {
            if (f.params.len > 0) try w.writeAll(", ");
            try w.writeAll("...");
        }
        try w.print(") -> {s} caps(unsafe_ffi);\n", .{f.ret_ty});
    }

    return out.toOwnedSlice();
}
