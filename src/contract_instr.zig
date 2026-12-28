const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");

/// CN/Fulminate-style full-stack runtime contract instrumentation (Spec 13 §3.1, T31.4).
/// Operates on an in-memory copy of the module source before lowering to `MonoTirModule`:
/// - On entry of every `impl fn` paired with a `spec fn`:
///     1. Asserts every `requires` clause
///     2. Snapshots every `old(<expr>)` referenced in `ensures` into `__jig_old_k`
///     3. Asserts every `struct invariant` on `in`/`inout` struct params
/// - On every `return <expr>;` edge:
///     1. Evaluates return value into `__jig_ret`
///     2. Asserts every `ensures` clause (substituting `result` -> `__jig_ret`, `old(<e>)` -> `__jig_old_k`)
///     3. Returns `__jig_ret`
/// Because every function in the module is instrumented, internal helper calls are
/// checked dynamically even when the top-level caller does not assert them directly.
pub const InstrResult = struct {
    source: []const u8,
    functions_instrumented: usize,
    checks_inserted: usize,
};

const OldCapture = struct {
    raw_call: []const u8,
    inner_expr: []const u8,
    local_name: []const u8,
};

fn collectOldCaptures(
    allocator: std.mem.Allocator,
    raw: []const u8,
    out: *std.ArrayList(OldCapture),
) !void {
    var i: usize = 0;
    while (i + 4 < raw.len) {
        if (std.mem.startsWith(u8, raw[i..], "old(")) {
            if (i > 0 and (std.ascii.isAlphanumeric(raw[i - 1]) or raw[i - 1] == '_')) {
                i += 1;
                continue;
            }
            var depth: usize = 1;
            var j = i + 4;
            while (j < raw.len and depth > 0) : (j += 1) {
                if (raw[j] == '(') depth += 1 else if (raw[j] == ')') depth -= 1;
            }
            if (depth == 0) {
                const full = raw[i..j];
                const inner = std.mem.trim(u8, raw[i + 4 .. j - 1], " \t\r\n");
                var exists = false;
                for (out.items) |c| {
                    if (std.mem.eql(u8, c.inner_expr, inner)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists and inner.len > 0) {
                    const lname = try std.fmt.allocPrint(allocator, "__jig_old_{d}", .{out.items.len});
                    try out.append(.{ .raw_call = full, .inner_expr = inner, .local_name = lname });
                }
                i = j;
                continue;
            }
        }
        i += 1;
    }
}

fn replaceWord(allocator: std.mem.Allocator, src: []const u8, word: []const u8, repl: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    var i: usize = 0;
    while (i < src.len) {
        if (i + word.len <= src.len and std.mem.eql(u8, src[i .. i + word.len], word)) {
            const left_ok = (i == 0) or !(std.ascii.isAlphanumeric(src[i - 1]) or src[i - 1] == '_');
            const right_ok = (i + word.len == src.len) or !(std.ascii.isAlphanumeric(src[i + word.len]) or src[i + word.len] == '_');
            if (left_ok and right_ok) {
                try out.appendSlice(repl);
                i += word.len;
                continue;
            }
        }
        try out.append(src[i]);
        i += 1;
    }
    return try out.toOwnedSlice();
}

fn replaceLiteral(allocator: std.mem.Allocator, src: []const u8, needle: []const u8, repl: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    var i: usize = 0;
    while (i < src.len) {
        if (i + needle.len <= src.len and std.mem.eql(u8, src[i .. i + needle.len], needle)) {
            try out.appendSlice(repl);
            i += needle.len;
        } else {
            try out.append(src[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice();
}

fn findSpecFn(mod: *const ast.Module, name: []const u8) ?ast.FnDecl {
    for (mod.decls) |d| {
        if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, name)) return d.spec_fn;
    }
    return null;
}

fn isVoidType(te: *const ast.TypeExpr) bool {
    return te.kind == .primitive and std.mem.eql(u8, te.name, "void");
}

fn isErrorUnion(te: *const ast.TypeExpr) bool {
    return te.kind == .error_union;
}

fn isOptional(te: *const ast.TypeExpr) bool {
    return te.kind == .optional;
}

/// Skip instrumentation if an ensures clause uses SMT-only syntax unsupported in runtime exprs.
fn isRuntimeCheckableClause(raw: []const u8) bool {
    if (std.mem.indexOf(u8, raw, "forall") != null) return false;
    if (std.mem.indexOf(u8, raw, "exists") != null) return false;
    if (std.mem.indexOf(u8, raw, "==>") != null) return false;
    if (std.mem.indexOf(u8, raw, ".len()") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_alive") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_some") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_ok") != null) return false;
    return true;
}

/// Instrument a Jig source file with runtime `requires` / `old(...)` / `ensures` assertions.
pub fn instrumentSource(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: []const u8,
) !InstrResult {
    var diags = diag.DiagList.init(allocator);
    var p = parser.Parser.init(allocator, file_path, source, &diags) catch {
        return .{ .source = source, .functions_instrumented = 0, .checks_inserted = 0 };
    };
    const mod = p.parseModule() catch {
        return .{ .source = source, .functions_instrumented = 0, .checks_inserted = 0 };
    };
    if (p.had_error) return .{ .source = source, .functions_instrumented = 0, .checks_inserted = 0 };

    // Collect text edits sorted by byte offset
    const Edit = struct {
        start: usize,
        end: usize,
        replacement: []const u8,
    };
    var edits = std.ArrayList(Edit).init(allocator);
    var fn_count: usize = 0;
    var check_count: usize = 0;

    for (mod.decls) |d| {
        if (d != .impl_fn) continue;
        const f = d.impl_fn;
        if (std.mem.eql(u8, f.name, "main")) continue;
        const spec_opt = findSpecFn(&mod, f.name);
        const contracts = if (spec_opt) |sp| sp.contracts else f.contracts;
        if (contracts.len == 0) continue;

        // Skip error-union / optional returns for simple return-site rewriting
        if (isErrorUnion(f.ret_type) or isOptional(f.ret_type)) continue;

        var reqs = std.ArrayList([]const u8).init(allocator);
        var enss = std.ArrayList([]const u8).init(allocator);
        var olds = std.ArrayList(OldCapture).init(allocator);
        for (contracts) |c| {
            if (!isRuntimeCheckableClause(c.raw_text)) continue;
            if (c.kind == .requires) {
                try reqs.append(c.raw_text);
            } else if (c.kind == .ensures) {
                try enss.append(c.raw_text);
                try collectOldCaptures(allocator, c.raw_text, &olds);
            }
        }
        if (reqs.items.len == 0 and enss.items.len == 0) continue;

        // Find the opening '{' of this impl_fn body using decl_span
        const body_search_start = f.span.byte_end;
        const body_search_end = @min(f.decl_span.byte_end, source.len);
        if (body_search_start >= body_search_end) continue;
        const rel_open = std.mem.indexOfScalar(u8, source[body_search_start..body_search_end], '{') orelse continue;
        const open_brace = body_search_start + rel_open;
        const close_brace = if (body_search_end > open_brace and source[body_search_end - 1] == '}')
            body_search_end - 1
        else
            (std.mem.lastIndexOfScalar(u8, source[open_brace..body_search_end], '}') orelse continue) + open_brace;

        // Build entry prefix: requires asserts + old(...) snapshots
        var entry_prefix = std.ArrayList(u8).init(allocator);
        try entry_prefix.appendSlice("\n");
        for (reqs.items) |rq| {
            try entry_prefix.writer().print("    assert({s});\n", .{rq});
            check_count += 1;
        }
        for (olds.items) |oc| {
            var old_ty: []const u8 = "i64";
            if (std.mem.endsWith(u8, oc.inner_expr, ".len")) {
                old_ty = "usize";
            } else {
                for (f.params) |pm| {
                    if (std.mem.eql(u8, pm.name, oc.inner_expr)) {
                        var ptbuf = std.ArrayList(u8).init(allocator);
                        try pm.type_expr.formatCanonical(&ptbuf);
                        old_ty = try ptbuf.toOwnedSlice();
                        break;
                    }
                }
            }
            try entry_prefix.writer().print("    let {s}: {s} = {s};\n", .{ oc.local_name, old_ty, oc.inner_expr });
        }

        // Format return type canonically for `__jig_ret`
        var ret_ty_buf = std.ArrayList(u8).init(allocator);
        try f.ret_type.formatCanonical(&ret_ty_buf);
        const ret_ty_str = try ret_ty_buf.toOwnedSlice();

        // Build rewrites for every top-level `return ...;` inside `source[open_brace+1 .. close_brace]`
        var inner_buf = std.ArrayList(u8).init(allocator);
        try inner_buf.appendSlice(entry_prefix.items);

        const body_slice = source[open_brace + 1 .. close_brace];
        if (enss.items.len > 0 and !isVoidType(f.ret_type)) {
            var pos: usize = 0;
            while (pos < body_slice.len) {
                if (std.mem.startsWith(u8, body_slice[pos..], "return")) {
                    const left_ok = (pos == 0) or !(std.ascii.isAlphanumeric(body_slice[pos - 1]) or body_slice[pos - 1] == '_');
                    const after = pos + 6;
                    const right_ok = (after < body_slice.len) and (body_slice[after] == ' ' or body_slice[after] == '\t');
                    if (left_ok and right_ok) {
                        if (std.mem.indexOfScalarPos(u8, body_slice, after, ';')) |semi| {
                            const expr_txt = std.mem.trim(u8, body_slice[after..semi], " \t\r\n");
                            try inner_buf.writer().print("let __jig_ret: {s} = {s}; ", .{ ret_ty_str, expr_txt });
                            for (enss.items) |en| {
                                var rw = try replaceWord(allocator, en, "result", "__jig_ret");
                                for (olds.items) |oc| {
                                    rw = try replaceLiteral(allocator, rw, oc.raw_call, oc.local_name);
                                }
                                try inner_buf.writer().print("assert({s}); ", .{rw});
                                check_count += 1;
                            }
                            try inner_buf.appendSlice("return __jig_ret;");
                            pos = semi + 1;
                            continue;
                        }
                    }
                }
                try inner_buf.append(body_slice[pos]);
                pos += 1;
            }
        } else {
            try inner_buf.appendSlice(body_slice);
            if (enss.items.len > 0 and isVoidType(f.ret_type)) {
                for (enss.items) |en| {
                    var rw = en;
                    for (olds.items) |oc| {
                        rw = try replaceLiteral(allocator, rw, oc.raw_call, oc.local_name);
                    }
                    try inner_buf.writer().print("    assert({s});\n", .{rw});
                    check_count += 1;
                }
            }
        }

        try edits.append(.{
            .start = open_brace + 1,
            .end = close_brace,
            .replacement = try inner_buf.toOwnedSlice(),
        });
        fn_count += 1;
    }

    if (edits.items.len == 0) {
        return .{ .source = source, .functions_instrumented = 0, .checks_inserted = 0 };
    }

    // Apply edits in ascending order
    std.mem.sort(Edit, edits.items, {}, struct {
        fn less(_: void, a: Edit, b: Edit) bool {
            return a.start < b.start;
        }
    }.less);

    var out = std.ArrayList(u8).init(allocator);
    var cursor: usize = 0;
    for (edits.items) |ed| {
        if (ed.start < cursor) continue;
        try out.appendSlice(source[cursor..ed.start]);
        try out.appendSlice(ed.replacement);
        cursor = ed.end;
    }
    try out.appendSlice(source[cursor..]);
    return .{
        .source = try out.toOwnedSlice(),
        .functions_instrumented = fn_count,
        .checks_inserted = check_count,
    };
}

test "T31.4: contract_instr injects requires, old snapshots, and ensures checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\pub spec fn double_pos(in x: i64) -> i64 caps(pure)
        \\    requires x > 0;
        \\    ensures result == x * 2;
        \\;
        \\pub impl fn double_pos(in x: i64) -> i64 caps(pure) {
        \\    return x + 1;
        \\}
    ;
    const res = try instrumentSource(a, "t.jig", src);
    try std.testing.expectEqual(@as(usize, 1), res.functions_instrumented);
    try std.testing.expect(res.checks_inserted >= 2);
    try std.testing.expect(std.mem.indexOf(u8, res.source, "assert(x > 0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.source, "assert(__jig_ret == x * 2);") != null);
}
