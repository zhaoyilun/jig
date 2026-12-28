const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");

fn sha256Hex(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try allocator.dupe(u8, &hex);
}

pub fn hashSpecFn(allocator: std.mem.Allocator, f: *const ast.FnDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("spec fn ");
    try canon.appendSlice(f.name);
    if (f.generic_params.len > 0) {
        try canon.append('[');
        for (f.generic_params, 0..) |gp, i| {
            if (i > 0) try canon.append(',');
            try canon.appendSlice(gp.name);
            try canon.append(':');
            try canon.appendSlice(gp.iface_name);
        }
        try canon.append(']');
    }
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
    return try sha256Hex(allocator, canon.items);
}

pub fn hashStructDecl(allocator: std.mem.Allocator, sd: *const ast.StructDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("struct ");
    try canon.appendSlice(sd.name);
    if (sd.generic_params.len > 0) {
        try canon.append('[');
        for (sd.generic_params, 0..) |gp, i| {
            if (i > 0) try canon.append(',');
            try canon.appendSlice(gp.name);
            try canon.append(':');
            try canon.appendSlice(gp.iface_name);
        }
        try canon.append(']');
    }
    if (sd.invariant) |inv| {
        try canon.appendSlice(" invariant ");
        try canon.appendSlice(inv.raw_text);
    }
    try canon.append('{');
    for (sd.fields, 0..) |fld, i| {
        if (i > 0) try canon.append(';');
        try canon.appendSlice(fld.name);
        try canon.append(':');
        try fld.type_expr.formatCanonical(&canon);
    }
    try canon.append('}');
    return try sha256Hex(allocator, canon.items);
}

pub fn hashEnumDecl(allocator: std.mem.Allocator, ed: *const ast.EnumDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("enum ");
    try canon.appendSlice(ed.name);
    try canon.append('{');
    for (ed.variants, 0..) |v, i| {
        if (i > 0) try canon.append(';');
        try canon.appendSlice(v.name);
        if (v.payload_type) |pt| {
            try canon.append('(');
            try pt.formatCanonical(&canon);
            try canon.append(')');
        }
        if (v.discr_expr) |de| {
            if (de.* == .int_lit) {
                const ds = try std.fmt.allocPrint(allocator, "={d}", .{de.int_lit.value});
                try canon.appendSlice(ds);
            }
        }
    }
    try canon.append('}');
    return try sha256Hex(allocator, canon.items);
}

pub fn hashErrorSetDecl(allocator: std.mem.Allocator, es: *const ast.ErrorSetDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("error_set ");
    try canon.appendSlice(es.name);
    try canon.append('{');
    for (es.tags, 0..) |t, i| {
        if (i > 0) try canon.append(',');
        try canon.appendSlice(t);
    }
    try canon.append('}');
    return try sha256Hex(allocator, canon.items);
}

pub fn hashInterfaceDecl(allocator: std.mem.Allocator, ifc: *const ast.InterfaceDecl) ![]const u8 {
    var canon = std.ArrayList(u8).init(allocator);
    try canon.appendSlice("interface ");
    try canon.appendSlice(ifc.name);
    try canon.append('{');
    for (ifc.methods, 0..) |m, i| {
        if (i > 0) try canon.append(';');
        try canon.appendSlice(m.name);
        try canon.append('(');
        for (m.params, 0..) |p, pi| {
            if (pi > 0) try canon.append(',');
            try canon.appendSlice(p.mode.asStr());
            try canon.append(' ');
            try canon.appendSlice(p.name);
            try canon.append(':');
            try p.type_expr.formatCanonical(&canon);
        }
        try canon.appendSlice(")->");
        try m.ret_type.formatCanonical(&canon);

    }
    try canon.append('}');
    return try sha256Hex(allocator, canon.items);
}

pub fn writeLockManifest(allocator: std.mem.Allocator, module: *const ast.Module, out_path: []const u8) !usize {
    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.writeAll("{\n  \"version\": \"0.2.0\",\n  \"specs\": {\n");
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
    try w.writeAll("\n  },\n  \"layouts\": {\n");
    var lcount: usize = 0;
    for (module.decls) |d| {
        const entry_opt: ?struct { key: []const u8, hash: []const u8 } = switch (d) {
            .struct_decl => |sd| if (sd.is_pub) .{
                .key = try std.fmt.allocPrint(allocator, "struct:{s}", .{sd.name}),
                .hash = try hashStructDecl(allocator, &sd),
            } else null,
            .enum_decl => |ed| if (ed.is_pub) .{
                .key = try std.fmt.allocPrint(allocator, "enum:{s}", .{ed.name}),
                .hash = try hashEnumDecl(allocator, &ed),
            } else null,
            .error_set_decl => |es| if (es.is_pub) .{
                .key = try std.fmt.allocPrint(allocator, "error_set:{s}", .{es.name}),
                .hash = try hashErrorSetDecl(allocator, &es),
            } else null,
            .interface_decl => |ifc| .{
                .key = try std.fmt.allocPrint(allocator, "interface:{s}", .{ifc.name}),
                .hash = try hashInterfaceDecl(allocator, &ifc),
            },
            else => null,
        };
        if (entry_opt) |en| {
            if (lcount > 0) try w.writeAll(",\n");
            try w.writeAll("    ");
            try diag.writeJsonString(w, en.key);
            try w.writeAll(": ");
            try diag.writeJsonString(w, en.hash);
            lcount += 1;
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
    var actual_layouts = std.StringHashMap(struct { hash: []const u8, span: diag.Span }).init(allocator);
    for (module.decls) |d| {
        switch (d) {
            .spec_fn => |sf| try actual.put(sf.name, sf),
            .struct_decl => |sd| if (sd.is_pub) {
                try actual_layouts.put(
                    try std.fmt.allocPrint(allocator, "struct:{s}", .{sd.name}),
                    .{ .hash = try hashStructDecl(allocator, &sd), .span = sd.span },
                );
            },
            .enum_decl => |ed| if (ed.is_pub) {
                try actual_layouts.put(
                    try std.fmt.allocPrint(allocator, "enum:{s}", .{ed.name}),
                    .{ .hash = try hashEnumDecl(allocator, &ed), .span = ed.span },
                );
            },
            .error_set_decl => |es| if (es.is_pub) {
                try actual_layouts.put(
                    try std.fmt.allocPrint(allocator, "error_set:{s}", .{es.name}),
                    .{ .hash = try hashErrorSetDecl(allocator, &es), .span = es.span },
                );
            },
            .interface_decl => |ifc| {
                try actual_layouts.put(
                    try std.fmt.allocPrint(allocator, "interface:{s}", .{ifc.name}),
                    .{ .hash = try hashInterfaceDecl(allocator, &ifc), .span = ifc.span },
                );
            },
            else => {},
        }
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

    // Verify public type layouts when present (backward compatible with v0.1.0 lock files).
    if (root.get("layouts")) |layouts_val| {
        if (layouts_val == .object) {
            var lit = layouts_val.object.iterator();
            while (lit.next()) |entry| {
                const key = entry.key_ptr.*;
                const expected_hash = entry.value_ptr.*.string;
                const got_entry = actual_layouts.get(key) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "locked layout `{s}` was removed or made private", .{key});
                    try diags.add(key, "E_SPEC_LOCK_MISMATCH", .{ .file = module.file }, msg, &.{}, "");
                    continue;
                };
                if (!std.mem.eql(u8, got_entry.hash, expected_hash)) {
                    const excerpt = diag.extractLine(module.source, got_entry.span.start_line);
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "locked layout `{s}` hash mismatch under `--lock-specs` (expected {s}..., got {s}...)",
                        .{ key, expected_hash[0..@min(12, expected_hash.len)], got_entry.hash[0..12] },
                    );
                    try diags.add(key, "E_SPEC_LOCK_MISMATCH", got_entry.span, msg, &.{}, excerpt);
                }
            }
        }
    }
}
