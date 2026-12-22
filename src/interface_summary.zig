const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const spec_lock = @import("spec_lock.zig");

pub const ParamSummary = struct {
    mode: ast.PassMode,
    name: []const u8,
    type_canonical: []const u8,
};

pub const SpecSummary = struct {
    decl_id: []const u8,
    params: []const ParamSummary = &.{},
    ret_type_canonical: []const u8 = "",
    caps: []const []const u8,
    spec_hash: []const u8,
    contracts: []const ast.ContractClause = &.{},
    generic_param: ?ast.GenericParam = null,
    doc_comment: ?[]const u8 = null,
};

pub const ModuleInterfaceSummary = struct {
    module_id: []const u8,
    interface_hash: []const u8,
    specs: []const SpecSummary,
    struct_names: []const []const u8,
    interface_names: []const []const u8,

    pub fn hasSpec(self: *const ModuleInterfaceSummary, decl_id: []const u8) ?SpecSummary {
        for (self.specs) |s| {
            if (std.mem.eql(u8, s.decl_id, decl_id)) return s;
        }
        return null;
    }

    pub fn writeJson(self: *const ModuleInterfaceSummary, writer: anytype) !void {
        try writer.writeAll("{\"module_id\":");
        try diag.writeJsonString(writer, self.module_id);
        try writer.writeAll(",\"interface_hash\":");
        try diag.writeJsonString(writer, self.interface_hash);
        try writer.writeAll(",\"struct_names\":[");
        for (self.struct_names, 0..) |sn, i| {
            if (i > 0) try writer.writeByte(',');
            try diag.writeJsonString(writer, sn);
        }
        try writer.writeAll("],\"interface_names\":[");
        for (self.interface_names, 0..) |inm, i| {
            if (i > 0) try writer.writeByte(',');
            try diag.writeJsonString(writer, inm);
        }
        try writer.writeAll("],\"specs\":[");
        for (self.specs, 0..) |sp, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"decl_id\":");
            try diag.writeJsonString(writer, sp.decl_id);
            try writer.writeAll(",\"params\":[");
            for (sp.params, 0..) |pm, pi| {
                if (pi > 0) try writer.writeByte(',');
                try writer.writeAll("{\"mode\":");
                try diag.writeJsonString(writer, pm.mode.asStr());
                try writer.writeAll(",\"name\":");
                try diag.writeJsonString(writer, pm.name);
                try writer.writeAll(",\"type\":");
                try diag.writeJsonString(writer, pm.type_canonical);
                try writer.writeByte('}');
            }
            try writer.writeAll("],\"ret_type\":");
            try diag.writeJsonString(writer, sp.ret_type_canonical);
            try writer.writeAll(",\"caps\":[");
            for (sp.caps, 0..) |c, ci| {
                if (ci > 0) try writer.writeByte(',');
                try diag.writeJsonString(writer, c);
            }
            try writer.writeAll("],\"spec_hash\":");
            try diag.writeJsonString(writer, sp.spec_hash);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
};

/// Build an opaque Module Interface Summary strictly EXCLUDING `impl fn` bodies.
/// Modifying any `impl fn` body in a module leaves `interface_hash` identical.
pub fn buildSummary(allocator: std.mem.Allocator, module: *const ast.Module) !ModuleInterfaceSummary {
    const mod_id = std.fs.path.stem(module.file);

    var specs = std.ArrayList(SpecSummary).init(allocator);
    var struct_names = std.ArrayList([]const u8).init(allocator);
    var interface_names = std.ArrayList([]const u8).init(allocator);
    var canon = std.ArrayList(u8).init(allocator);

    try canon.appendSlice("module:");
    try canon.appendSlice(mod_id);
    try canon.append('\n');

    for (module.decls) |d| {
        switch (d) {
            .spec_fn => |sf| {
                const h = try spec_lock.hashSpecFn(allocator, &sf);
                var param_sums = std.ArrayList(ParamSummary).init(allocator);
                for (sf.params) |pm| {
                    var pbuf = std.ArrayList(u8).init(allocator);
                    try pm.type_expr.formatCanonical(&pbuf);
                    try param_sums.append(.{
                        .mode = pm.mode,
                        .name = pm.name,
                        .type_canonical = try pbuf.toOwnedSlice(),
                    });
                }
                var rbuf = std.ArrayList(u8).init(allocator);
                try sf.ret_type.formatCanonical(&rbuf);
                try specs.append(.{
                    .decl_id = sf.name,
                    .params = try param_sums.toOwnedSlice(),
                    .ret_type_canonical = try rbuf.toOwnedSlice(),
                    .caps = sf.caps,
                    .spec_hash = h,
                    .contracts = sf.contracts,
                    .generic_param = sf.generic_param,
                    .doc_comment = sf.doc_comment,
                });
                try canon.appendSlice("spec:");
                try canon.appendSlice(sf.name);
                try canon.append(':');
                try canon.appendSlice(h);
                try canon.append('\n');
            },
            .struct_decl => |sd| {
                try struct_names.append(sd.name);
                try canon.appendSlice("struct:");
                try canon.appendSlice(sd.name);
                try canon.append('\n');
                for (sd.fields) |fld| {
                    try canon.appendSlice("  field:");
                    try canon.appendSlice(fld.name);
                    try canon.append(':');
                    try fld.type_expr.formatCanonical(&canon);
                    try canon.append('\n');
                }
            },
            .interface_decl => |ifc| {
                try interface_names.append(ifc.name);
                try canon.appendSlice("interface:");
                try canon.appendSlice(ifc.name);
                try canon.append('\n');
                for (ifc.methods) |m| {
                    try canon.appendSlice("  method:");
                    try canon.appendSlice(m.name);
                    try canon.append('\n');
                }
            },
            // Strictly EXCLUDE impl_fn bodies and private globals from interface summary!
            .enum_decl => |ed| {
                try canon.appendSlice("enum:");
                try canon.appendSlice(ed.name);
                try canon.append('\n');
                for (ed.variants) |v| {
                    try canon.appendSlice("  variant:");
                    try canon.appendSlice(v.name);
                    try canon.append('\n');
                }
            },
            .error_set_decl => |esd| {
                try canon.appendSlice("error:");
                try canon.appendSlice(esd.name);
                try canon.append('\n');
                for (esd.tags) |t| {
                    try canon.appendSlice("  tag:");
                    try canon.appendSlice(t);
                    try canon.append('\n');
                }
            },
            .impl_fn, .extern_fn, .const_decl, .global_var => {},
        }
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canon.items, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    return .{
        .module_id = try allocator.dupe(u8, mod_id),
        .interface_hash = try allocator.dupe(u8, &hex),
        .specs = try specs.toOwnedSlice(),
        .struct_names = try struct_names.toOwnedSlice(),
        .interface_names = try interface_names.toOwnedSlice(),
    };
}
