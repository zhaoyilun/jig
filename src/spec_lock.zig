const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");

pub fn hashSpecFn(allocator: std.mem.Allocator, f: *const ast.FnDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("spec fn ");
    try canon.appendSlice(f.name);
    try canon.append('(');
    for (f.params, 0..) |p, i| {
        if (i > 0) try canon.append(',');
        try canon.appendSlice(p.mode.asStr());
        try canon.append(' ');
        try canon.appendSlice(p.name);
        try canon.append(':');
        try p.type_expr.formatCanonical(&canon);
    }
    try canon.appendSlice(")->");
    try f.ret_type.formatCanonical(&canon);
    try canon.appendSlice(" caps(");
    // Sort caps deterministically
    const caps_copy = try allocator.alloc([]const u8, f.caps.len);
    @memcpy(caps_copy, f.caps);
    std.mem.sort([]const u8, caps_copy, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    for (caps_copy, 0..) |c, i| {
        if (i > 0) try canon.append(',');
        try canon.appendSlice(c);
    }
    try canon.append(')');
    for (f.contracts) |c| {
        try canon.append(';');
        try canon.appendSlice(switch (c.kind) {
            .requires => "requires ",
            .ensures => "ensures ",
            .invariant => "invariant ",
        });
        try canon.appendSlice(c.raw_text);
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon.items, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try allocator.dupe(u8, &hex);
}

pub fn writeLockManifest(allocator: std.mem.Allocator, module: *const ast.Module, out_path: []const u8) !usize {
    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.writeAll("{\n  \"version\": \"0.1.0\",\n  \"specs\": {\n");
    var count: usize = 0;
    for (module.decls) |d| {
        if (d == .spec_fn) {
            const f = d.spec_fn;
            const h = try hashSpecFn(allocator, &f);
            if (count > 0) try w.writeAll(",\n");
            try w.writeAll("    ");
            try diag.writeJsonString(w, f.name);
            try w.writeAll(": ");
            try diag.writeJsonString(w, h);
            count += 1;
        }
    }
    try w.writeAll("\n  }\n}\n");
    try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = buf.items });
    return count;
}

pub fn verifyLockManifest(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    lock_path: []const u8,
    diags: *diag.DiagList,
) !void {
    const content = std.fs.cwd().readFileAlloc(allocator, lock_path, 4 * 1024 * 1024) catch {
        try diags.add(
            "<spec_lock>",
            "E_SPEC_LOCK_MISMATCH",
            .{ .file = lock_path },
            "could not read spec-lock manifest file",
            &.{},
            "",
        );
        return;
    };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch {
        try diags.add(
            "<spec_lock>",
            "E_SPEC_LOCK_MISMATCH",
            .{ .file = lock_path },
            "invalid JSON in spec-lock manifest file",
            &.{},
            "",
        );
        return;
    };
    const root = parsed.value.object;
    const specs_val = root.get("specs") orelse {
        try diags.add("<spec_lock>", "E_SPEC_LOCK_MISMATCH", .{ .file = lock_path }, "missing `specs` map in lock manifest", &.{}, "");
        return;
    };
    const specs_obj = specs_val.object;

    var actual = std.StringHashMap(ast.FnDecl).init(allocator);
    for (module.decls) |d| {
        if (d == .spec_fn) try actual.put(d.spec_fn.name, d.spec_fn);
    }

    var it = specs_obj.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const expected_hash = entry.value_ptr.*.string;
        const spec_f = actual.get(name) orelse {
            const msg = try std.fmt.allocPrint(allocator, "locked `spec fn {s}` was removed or renamed", .{name});
            try diags.add(name, "E_SPEC_LOCK_MISMATCH", .{ .file = module.file }, msg, &.{}, "");
            continue;
        };
        const got_hash = try hashSpecFn(allocator, &spec_f);
        if (!std.mem.eql(u8, got_hash, expected_hash)) {
            const excerpt = diag.extractLine(module.source, spec_f.span.start_line);
            const msg = try std.fmt.allocPrint(
                allocator,
                "`spec fn {s}` hash mismatch under `--lock-specs` (expected {s}..., got {s}...)",
                .{ name, expected_hash[0..12], got_hash[0..12] },
            );
            try diags.add(name, "E_SPEC_LOCK_MISMATCH", spec_f.span, msg, &.{}, excerpt);
        }
    }
}
