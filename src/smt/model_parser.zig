const std = @import("std");

pub const BitVecKind = struct {
    bits: u16,
    is_signed: bool,
};

pub const SExpr = union(enum) {
    atom: []const u8,
    list: []const SExpr,
};

const Tokenizer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Tokenizer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == ';') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn peek(self: *Tokenizer) ?u8 {
        self.skipWs();
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn nextAtom(self: *Tokenizer) ?[]const u8 {
        self.skipWs();
        if (self.pos >= self.src.len) return null;
        const start = self.pos;
        if (self.src[self.pos] == '"') {
            self.pos += 1;
            while (self.pos < self.src.len) {
                const c = self.src[self.pos];
                self.pos += 1;
                if (c == '\\' and self.pos < self.src.len) {
                    self.pos += 1;
                } else if (c == '"') {
                    break;
                }
            }
            return self.src[start..self.pos];
        }
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '(' or c == ')' or c == ' ' or c == '\t' or c == '\r' or c == '\n') break;
            self.pos += 1;
        }
        return self.src[start..self.pos];
    }
};

pub fn parseSExpr(allocator: std.mem.Allocator, tok: *Tokenizer) anyerror!?SExpr {
    const ch = tok.peek() orelse return null;
    if (ch == '(') {
        tok.pos += 1;
        var items = std.ArrayList(SExpr).init(allocator);
        while (tok.peek()) |c| {
            if (c == ')') {
                tok.pos += 1;
                return SExpr{ .list = try items.toOwnedSlice() };
            }
            if (try parseSExpr(allocator, tok)) |sub| {
                try items.append(sub);
            } else break;
        }
        return SExpr{ .list = try items.toOwnedSlice() };
    } else if (ch == ')') {
        tok.pos += 1;
        return null;
    } else {
        const atom = tok.nextAtom() orelse return null;
        return SExpr{ .atom = atom };
    }
}

pub fn decodeBitVecJson(allocator: std.mem.Allocator, lit: []const u8, info: ?BitVecKind) ![]const u8 {
    var unsigned_val: u128 = 0;
    var bit_width: u16 = 0;

    if (std.mem.startsWith(u8, lit, "#x")) {
        const hex = lit[2..];
        bit_width = @intCast(hex.len * 4);
        unsigned_val = std.fmt.parseInt(u128, hex, 16) catch return std.fmt.allocPrint(allocator, "\"{s}\"", .{lit});
    } else if (std.mem.startsWith(u8, lit, "#b")) {
        const bin = lit[2..];
        bit_width = @intCast(bin.len);
        unsigned_val = std.fmt.parseInt(u128, bin, 2) catch return std.fmt.allocPrint(allocator, "\"{s}\"", .{lit});
    } else {
        return std.fmt.allocPrint(allocator, "\"{s}\"", .{lit});
    }

    if (info) |bk| {
        if (bk.is_signed and bk.bits > 0 and bk.bits <= 128) {
            const w: u7 = @intCast(bk.bits);
            const sign_bit: u128 = @as(u128, 1) << (w - 1);
            if ((unsigned_val & sign_bit) != 0) {
                const mod: u128 = if (w == 128) 0 else (@as(u128, 1) << w);
                const mag: i128 = if (w == 128)
                    -@as(i128, @bitCast(unsigned_val))
                else
                    @intCast(mod - unsigned_val);
                return std.fmt.allocPrint(allocator, "-{d}", .{mag});
            }
        }
    }
    return std.fmt.allocPrint(allocator, "{d}", .{unsigned_val});
}

fn formatJsonString(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).init(allocator);
    try buf.append('"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice("\\\""),
            '\\' => try buf.appendSlice("\\\\"),
            '\n' => try buf.appendSlice("\\n"),
            '\r' => try buf.appendSlice("\\r"),
            '\t' => try buf.appendSlice("\\t"),
            else => try buf.append(c),
        }
    }
    try buf.append('"');
    return buf.toOwnedSlice();
}

const ArrayEntry = struct { key: []const u8, val: []const u8 };

fn extractArray(
    allocator: std.mem.Allocator,
    expr: SExpr,
    bv_hint: ?BitVecKind,
    entries: *std.ArrayList(ArrayEntry),
) anyerror!?[]const u8 {
    switch (expr) {
        .list => |items| {
            // ((as const (Array K V)) default)
            if (items.len == 2 and items[0] == .list) {
                const head = items[0].list;
                if (head.len >= 2 and head[0] == .atom and std.mem.eql(u8, head[0].atom, "as") and head[1] == .atom and std.mem.eql(u8, head[1].atom, "const")) {
                    return try sexprToJson(allocator, items[1], bv_hint);
                }
            }
            // (store arr idx val)
            if (items.len == 4 and items[0] == .atom and std.mem.eql(u8, items[0].atom, "store")) {
                const def = try extractArray(allocator, items[1], bv_hint, entries);
                const k = try sexprToJson(allocator, items[2], bv_hint);
                const v = try sexprToJson(allocator, items[3], bv_hint);
                try entries.append(.{ .key = k, .val = v });
                return def;
            }
        },
        else => {},
    }
    return null;
}

pub fn sexprToJson(allocator: std.mem.Allocator, expr: SExpr, bv_hint: ?BitVecKind) anyerror![]const u8 {
    switch (expr) {
        .atom => |a| {
            if (std.mem.eql(u8, a, "true") or std.mem.eql(u8, a, "false")) return a;
            if (std.mem.startsWith(u8, a, "#x") or std.mem.startsWith(u8, a, "#b")) {
                return decodeBitVecJson(allocator, a, bv_hint);
            }
            if (std.fmt.parseInt(i128, a, 10)) |_| {
                return a;
            } else |_| {}
            return formatJsonString(allocator, a);
        },
        .list => |items| {
            if (items.len == 2 and items[0] == .atom and std.mem.eql(u8, items[0].atom, "-") and items[1] == .atom) {
                return std.fmt.allocPrint(allocator, "-{s}", .{items[1].atom});
            }
            // Array literal / store chain
            var entries = std.ArrayList(ArrayEntry).init(allocator);
            if (try extractArray(allocator, expr, bv_hint, &entries)) |def_val| {
                var buf = std.ArrayList(u8).init(allocator);
                try buf.appendSlice("{\"default\":");
                try buf.appendSlice(def_val);
                if (entries.items.len > 0) {
                    try buf.appendSlice(",\"entries\":[");
                    for (entries.items, 0..) |en, i| {
                        if (i > 0) try buf.append(',');
                        try buf.appendSlice("{\"idx\":");
                        try buf.appendSlice(en.key);
                        try buf.appendSlice(",\"val\":");
                        try buf.appendSlice(en.val);
                        try buf.append('}');
                    }
                    try buf.append(']');
                }
                try buf.append('}');
                return buf.toOwnedSlice();
            }
            // Generic fallback: render compact S-expression string
            var buf = std.ArrayList(u8).init(allocator);
            try writeSExpr(buf.writer(), expr);
            return formatJsonString(allocator, buf.items);
        },
    }
}

fn writeSExpr(w: anytype, expr: SExpr) anyerror!void {
    switch (expr) {
        .atom => |a| try w.writeAll(a),
        .list => |items| {
            try w.writeByte('(');
            for (items, 0..) |it, i| {
                if (i > 0) try w.writeByte(' ');
                try writeSExpr(w, it);
            }
            try w.writeByte(')');
        },
    }
}

pub fn unmangleName(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, raw, "__havoc_")) |idx| {
        const base = raw[0..idx];
        const suffix = raw[idx + "__havoc_".len ..];
        if (base.len == 0) {
            return std.fmt.allocPrint(allocator, "loop_state({s})", .{suffix});
        }
        return std.fmt.allocPrint(allocator, "loop_state({s}, {s})", .{ base, suffix });
    }
    return raw;
}

/// Parses a complete Z3 `(get-model)` S-expression output into a clean JSON object string.
/// Groups `buf__arr` / `buf__len` pairs under `buf`, decodes `#x`/`#b` BitVecs,
/// formats arrays as `{default, entries}`, and unmangles `__havoc_*` loop state vars.
pub fn parseModelToJson(
    allocator: std.mem.Allocator,
    model_text: []const u8,
    bv_hints: ?*const std.StringHashMap(BitVecKind),
) ![]const u8 {
    var tok = Tokenizer{ .src = model_text };
    const root_opt = (try parseSExpr(allocator, &tok)) orelse return "{}";
    if (root_opt != .list) return "{}";

    var entries = std.StringHashMap([]const u8).init(allocator);
    var arr_map = std.StringHashMap([]const u8).init(allocator);
    var len_map = std.StringHashMap([]const u8).init(allocator);
    const AggField = struct { field: []const u8, val: []const u8 };
    var agg_map = std.StringHashMap(std.ArrayList(AggField)).init(allocator);
    var order = std.ArrayList([]const u8).init(allocator);

    for (root_opt.list) |item| {
        if (item != .list or item.list.len < 5) continue;
        if (item.list[0] != .atom or !std.mem.eql(u8, item.list[0].atom, "define-fun")) continue;
        if (item.list[1] != .atom) continue;
        const raw_name = item.list[1].atom;
        // Skip internal helper functions defined in prelude
        if (std.mem.startsWith(u8, raw_name, "jig_")) continue;
        // Skip functions with parameters (non-empty arg list)
        if (item.list[2] == .list and item.list[2].list.len > 0) continue;

        const val_expr = item.list[4];
        const hint: ?BitVecKind = if (bv_hints) |m| m.get(raw_name) else null;
        const json_val = try sexprToJson(allocator, val_expr, hint);

        if (std.mem.endsWith(u8, raw_name, "__arr")) {
            const base = raw_name[0 .. raw_name.len - "__arr".len];
            try arr_map.put(base, json_val);
            if (!entries.contains(base) and !len_map.contains(base)) try order.append(base);
        } else if (std.mem.endsWith(u8, raw_name, "__len")) {
            const base = raw_name[0 .. raw_name.len - "__len".len];
            try len_map.put(base, json_val);
            if (!entries.contains(base) and !arr_map.contains(base)) try order.append(base);
        } else if (std.mem.endsWith(u8, raw_name, "__some") or
            std.mem.endsWith(u8, raw_name, "__etag") or
            std.mem.endsWith(u8, raw_name, "__tag") or
            std.mem.endsWith(u8, raw_name, "__alive"))
        {
            const suffixes = [_][]const u8{ "__some", "__etag", "__tag", "__alive" };
            var matched_suffix: []const u8 = "";
            for (suffixes) |sfx| {
                if (std.mem.endsWith(u8, raw_name, sfx)) {
                    matched_suffix = sfx;
                    break;
                }
            }
            const base = raw_name[0 .. raw_name.len - matched_suffix.len];
            const fname = matched_suffix[2..];
            var list_ptr = agg_map.getPtr(base);
            if (list_ptr == null) {
                try agg_map.put(base, std.ArrayList(AggField).init(allocator));
                list_ptr = agg_map.getPtr(base);
            }
            try list_ptr.?.append(.{ .field = fname, .val = json_val });
            if (!entries.contains(base) and !arr_map.contains(base) and !len_map.contains(base) and list_ptr.?.items.len == 1) {
                try order.append(base);
            }
        } else {
            const pretty = try unmangleName(allocator, raw_name);
            if (!entries.contains(pretty)) try order.append(pretty);
            try entries.put(pretty, json_val);
        }
    }

    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.writeByte('{');
    var first = true;
    for (order.items) |k| {
        if (!first) try w.writeByte(',');
        first = false;
        const k_json = try formatJsonString(allocator, k);
        try w.writeAll(k_json);
        try w.writeByte(':');
        if (entries.get(k)) |v| {
            try w.writeAll(v);
        } else {
            const av = arr_map.get(k);
            const lv = len_map.get(k);
            try w.writeByte('{');
            var f2 = true;
            if (lv) |lval| {
                try w.writeAll("\"len\":");
                try w.writeAll(lval);
                f2 = false;
            }
            if (av) |aval| {
                if (!f2) try w.writeByte(',');
                try w.writeAll("\"arr\":");
                try w.writeAll(aval);
                f2 = false;
            }
            if (agg_map.get(k)) |aglist| {
                for (aglist.items) |af| {
                    if (!f2) try w.writeByte(',');
                    try w.writeAll(try formatJsonString(allocator, af.field));
                    try w.writeByte(':');
                    try w.writeAll(af.val);
                    f2 = false;
                }
            }
            try w.writeByte('}');
        }
    }
    try w.writeByte('}');
    return buf.toOwnedSlice();
}

test "model_parser decodes 6 real Z3 4.8.12 model snapshots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 1. Positive Int
    const m1 = "(model\n  (define-fun x () Int\n    42)\n)";
    try std.testing.expectEqualStrings("{\"x\":42}", try parseModelToJson(alloc, m1, null));

    // 2. Negative Int
    const m2 = "(model\n  (define-fun x () Int\n    (- 9223372036854775808))\n)";
    try std.testing.expectEqualStrings("{\"x\":-9223372036854775808}", try parseModelToJson(alloc, m2, null));

    // 3. Signed BitVec(8) #xfe -> -2
    var hints = std.StringHashMap(BitVecKind).init(alloc);
    try hints.put("b", .{ .bits = 8, .is_signed = true });
    const m3 = "(model\n  (define-fun b () (_ BitVec 8)\n    #xfe)\n)";
    try std.testing.expectEqualStrings("{\"b\":-2}", try parseModelToJson(alloc, m3, &hints));

    // 4. Unsigned BitVec(32) #x00000020 -> 32
    try hints.put("s", .{ .bits = 32, .is_signed = false });
    const m4 = "(model\n  (define-fun s () (_ BitVec 32)\n    #x00000020)\n)";
    try std.testing.expectEqualStrings("{\"s\":32}", try parseModelToJson(alloc, m4, &hints));

    // 5. Array store + buf__arr / buf__len grouping
    const m5 =
        \\(model
        \\  (define-fun buf__len () Int 1)
        \\  (define-fun buf__arr () (Array Int Int)
        \\    (store ((as const (Array Int Int)) 0) 0 99))
        \\)
    ;
    const j5 = try parseModelToJson(alloc, m5, null);
    try std.testing.expect(std.mem.indexOf(u8, j5, "\"buf\":{\"len\":1,\"arr\":{\"default\":0,\"entries\":[{\"idx\":0,\"val\":99}]}}") != null);

    // 6. Havoc loop state unmangling
    const m6 = "(model\n  (define-fun __havoc_i_1 () Int\n    (- 1))\n)";
    try std.testing.expectEqualStrings("{\"loop_state(i_1)\":-1}", try parseModelToJson(alloc, m6, null));
}

test "T30.4: model_parser unmangles mid-string __havoc_ and groups aggregate suffixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const u = try unmangleName(a, "i__havoc_1");
    try std.testing.expectEqualStrings("loop_state(i, 1)", u);

    const model = "(model (define-fun i__havoc_1 () Int 7) (define-fun opt__some () Bool false) (define-fun opt__tag () Int 0))";
    const json = try parseModelToJson(a, model, null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"loop_state(i, 1)\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"opt\":{\"some\":false,\"tag\":0}") != null);
}
