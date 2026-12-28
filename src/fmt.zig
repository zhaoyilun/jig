// Canonical Lossless Formatter for Jig (Spec 18 §3.1, M47 T47.1)
// Preserves `///` doc comments, `//` line comments, and intentional blank-line grouping.
// Guarantees Idempotence Law: fmt(fmt(s)) == fmt(s) and unchanged interface_hash.

const std = @import("std");

pub const FmtResult = struct {
    formatted: []const u8,
    changed: bool,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

fn isContractKeyword(trimmed: []const u8) bool {
    const prefixes = [_][]const u8{
        "requires ",
        "requires(",
        "ensures ",
        "ensures(",
        "invariant ",
        "invariant(",
        "decreases ",
        "decreases(",
        "@example(",
        "@example ",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, trimmed, p)) return true;
    }
    return false;
}

/// Split a trimmed line into its code prefix and optional trailing `//...` comment
/// without breaking on `//` inside string or char literals.
fn splitCodeAndComment(line: []const u8) struct { code: []const u8, comment: ?[]const u8 } {
    var i: usize = 0;
    var in_str = false;
    var in_chr = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_str) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (in_chr) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
            } else if (c == '\'') {
                in_chr = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '\'') {
            in_chr = true;
            continue;
        }
        if (c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            const code = std.mem.trimRight(u8, line[0..i], " \t\r");
            const comment = std.mem.trimRight(u8, line[i..], " \t\r");
            return .{ .code = code, .comment = comment };
        }
    }
    return .{ .code = std.mem.trimRight(u8, line, " \t\r"), .comment = null };
}

/// Normalize whitespace inside a code segment outside string/char literals:
/// - collapse runs of spaces/tabs to a single space
/// - ensure a space after `,` when followed by non-space
/// - ensure a space before `{` when preceded by `)` or alphanumeric/underscore
fn normalizeCodeSegment(allocator: std.mem.Allocator, code: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    var i: usize = 0;
    var in_str = false;
    var in_chr = false;
    var prev_space = false;

    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (in_str) {
            try out.append(c);
            if (c == '\\' and i + 1 < code.len) {
                i += 1;
                try out.append(code[i]);
            } else if (c == '"') {
                in_str = false;
            }
            prev_space = false;
            continue;
        }
        if (in_chr) {
            try out.append(c);
            if (c == '\\' and i + 1 < code.len) {
                i += 1;
                try out.append(code[i]);
            } else if (c == '\'') {
                in_chr = false;
            }
            prev_space = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
            try out.append(c);
            prev_space = false;
            continue;
        }
        if (c == '\'') {
            in_chr = true;
            try out.append(c);
            prev_space = false;
            continue;
        }
        if (isSpace(c)) {
            if (!prev_space and out.items.len > 0) {
                try out.append(' ');
                prev_space = true;
            }
            continue;
        }
        if (c == '{' and out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            if (last == ')' or std.ascii.isAlphanumeric(last) or last == '_') {
                try out.append(' ');
            }
        }
        try out.append(c);
        prev_space = false;
        if (c == ',' and i + 1 < code.len and !isSpace(code[i + 1]) and code[i + 1] != ')' and code[i + 1] != ']' and code[i + 1] != '}') {
            try out.append(' ');
            prev_space = true;
        }
    }

    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice();
}

/// Count net brace/bracket delta of a code segment (ignoring literals) and leading closers.
fn analyzeNesting(code: []const u8) struct { leading_close: usize, open_count: usize, close_count: usize } {
    var leading_close: usize = 0;
    var k: usize = 0;
    while (k < code.len and (code[k] == '}' or code[k] == ']' or code[k] == ')')) : (k += 1) {
        leading_close += 1;
    }

    var open_count: usize = 0;
    var close_count: usize = 0;
    var in_str = false;
    var in_chr = false;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        const c = code[i];
        if (in_str) {
            if (c == '\\' and i + 1 < code.len) {
                i += 1;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        if (in_chr) {
            if (c == '\\' and i + 1 < code.len) {
                i += 1;
            } else if (c == '\'') {
                in_chr = false;
            }
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '\'') {
            in_chr = true;
            continue;
        }
        if (c == '{' or c == '[' or c == '(') {
            open_count += 1;
        } else if (c == '}' or c == ']' or c == ')') {
            close_count += 1;
        }
    }
    return .{ .leading_close = leading_close, .open_count = open_count, .close_count = close_count };
}

pub fn formatSource(allocator: std.mem.Allocator, source: []const u8) !FmtResult {
    var out = std.ArrayList(u8).init(allocator);
    var indent: usize = 0;
    var in_contract_cont = false;
    var prev_blank = true; // suppress leading blank lines at BOF
    var had_any_line = false;

    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        const line_no_cr = std.mem.trimRight(u8, raw_line, "\r");
        const trimmed = std.mem.trim(u8, line_no_cr, " \t");

        if (trimmed.len == 0) {
            if (!prev_blank and had_any_line) {
                try out.append('\n');
                prev_blank = true;
            }
            continue;
        }

        const split = splitCodeAndComment(trimmed);
        const norm_code = try normalizeCodeSegment(allocator, split.code);
        const nest = analyzeNesting(norm_code);

        // Compute line indentation
        var line_indent = indent;
        if (nest.leading_close > 0) {
            if (line_indent >= nest.leading_close) {
                line_indent -= nest.leading_close;
            } else {
                line_indent = 0;
            }
        }
        const starts_contract = norm_code.len > 0 and isContractKeyword(norm_code);
        if (starts_contract) {
            line_indent += 1;
        } else if (in_contract_cont and norm_code.len > 0) {
            line_indent += 2;
        }
        if (starts_contract) {
            in_contract_cont = !std.mem.endsWith(u8, norm_code, ";");
        } else if (in_contract_cont and norm_code.len > 0 and std.mem.endsWith(u8, norm_code, ";")) {
            in_contract_cont = false;
        }

        var sp: usize = 0;
        while (sp < line_indent * 4) : (sp += 1) {
            try out.append(' ');
        }

        if (norm_code.len > 0) {
            try out.appendSlice(norm_code);
            if (split.comment) |cmt| {
                try out.append(' ');
                try out.appendSlice(cmt);
            }
        } else if (split.comment) |cmt| {
            try out.appendSlice(cmt);
        }
        try out.append('\n');
        had_any_line = true;
        prev_blank = false;

        // Update running indent level for subsequent lines
        if (nest.open_count >= nest.close_count) {
            indent += (nest.open_count - nest.close_count);
        } else {
            const diff = nest.close_count - nest.open_count;
            if (indent >= diff) {
                indent -= diff;
            } else {
                indent = 0;
            }
        }
    }

    // Remove trailing extra blank line if present, keeping single trailing '\n'
    while (out.items.len >= 2 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n') {
        _ = out.pop();
    }

    const formatted = try out.toOwnedSlice();
    const changed = !std.mem.eql(u8, source, formatted);
    return .{ .formatted = formatted, .changed = changed };
}

/// Produce a concise unified-diff-like summary of the first differing lines for `--check`.
pub fn formatDiffSummary(allocator: std.mem.Allocator, file_path: []const u8, original: []const u8, formatted: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.print("--- {s}\n+++ {s} (formatted)\n", .{ file_path, file_path });

    var o_lines = std.ArrayList([]const u8).init(allocator);
    var f_lines = std.ArrayList([]const u8).init(allocator);
    var oit = std.mem.splitScalar(u8, original, '\n');
    while (oit.next()) |l| try o_lines.append(l);
    var fit = std.mem.splitScalar(u8, formatted, '\n');
    while (fit.next()) |l| try f_lines.append(l);

    const max_len = @max(o_lines.items.len, f_lines.items.len);
    var shown: usize = 0;
    var i: usize = 0;
    while (i < max_len and shown < 12) : (i += 1) {
        const ol = if (i < o_lines.items.len) o_lines.items[i] else "";
        const fl = if (i < f_lines.items.len) f_lines.items[i] else "";
        if (!std.mem.eql(u8, ol, fl)) {
            try w.print("@@ line {d} @@\n-{s}\n+{s}\n", .{ i + 1, ol, fl });
            shown += 1;
        }
    }
    return out.toOwnedSlice();
}

test "fmt idempotence and comment preservation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const sample =
        \\/// Doc comment for add
        \\pub spec fn add(in a: i64,in b: i64) -> i64 caps(pure)
        \\requires a >= 0;
        \\ensures result >= a;
        \\;
        \\
        \\
        \\pub impl fn add(in a: i64,  in b: i64) -> i64 caps(pure){
        \\// inline comment
        \\let s: []const u8 = "keep   spaces // not a comment";
        \\return a + b;   // trailing
        \\}
        \\
    ;

    const r1 = try formatSource(alloc, sample);
    try std.testing.expect(r1.changed);
    try std.testing.expect(std.mem.indexOf(u8, r1.formatted, "/// Doc comment for add") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.formatted, "    requires a >= 0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.formatted, "\"keep   spaces // not a comment\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.formatted, "return a + b; // trailing") != null);

    // Idempotence law: fmt(fmt(s)) == fmt(s)
    const r2 = try formatSource(alloc, r1.formatted);
    try std.testing.expect(!r2.changed);
    try std.testing.expectEqualStrings(r1.formatted, r2.formatted);
}
