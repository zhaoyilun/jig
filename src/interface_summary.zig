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
    generic_params: []const ast.GenericParam = &.{},
    borrows_param: ?[]const u8 = null,
    doc_comment: ?[]const u8 = null,
};

pub const FieldSummary = struct {
    name: []const u8,
    type_canonical: []const u8,
};

pub const StructSummary = struct {
    name: []const u8,
    generic_params: []const ast.GenericParam = &.{},
    fields: []const FieldSummary = &.{},
    invariant_raw: ?[]const u8 = null,
    is_linear: bool = false,
};

pub const VariantSummary = struct {
    name: []const u8,
    payload_type_canonical: ?[]const u8 = null,
    discr: ?i128 = null,
};

pub const EnumSummary = struct {
    name: []const u8,
    generic_params: []const ast.GenericParam = &.{},
    variants: []const VariantSummary = &.{},
};

pub const ErrorSetSummary = struct {
    name: []const u8,
    tags: []const []const u8 = &.{},
};

pub const ConstSummary = struct {
    name: []const u8,
    type_canonical: []const u8 = "",
    int_val: ?i128 = null,
    bool_val: ?bool = null,
};

pub const ModuleInterfaceSummary = struct {
    module_id: []const u8,
    interface_hash: []const u8,
    specs: []const SpecSummary,
    struct_names: []const []const u8,
    interface_names: []const []const u8,
    structs: []const StructSummary = &.{},
    enums: []const EnumSummary = &.{},
    error_sets: []const ErrorSetSummary = &.{},
    consts: []const ConstSummary = &.{},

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
    var structs = std.ArrayList(StructSummary).init(allocator);
    var enums = std.ArrayList(EnumSummary).init(allocator);
    var error_sets = std.ArrayList(ErrorSetSummary).init(allocator);
    var consts = std.ArrayList(ConstSummary).init(allocator);
    var canon = std.ArrayList(u8).init(allocator);

    try canon.appendSlice("module:");
    try canon.appendSlice(mod_id);
    try canon.append('\n');

    for (module.decls) |d| {
        switch (d) {
            .spec_fn, .extern_fn => |sf| {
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
                    .generic_params = sf.generic_params,
                    .borrows_param = sf.borrows_param,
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
                var fsums = std.ArrayList(FieldSummary).init(allocator);
                try canon.appendSlice("struct:");
                try canon.appendSlice(sd.name);
                try canon.append('\n');
                for (sd.fields) |fld| {
                    var fbuf = std.ArrayList(u8).init(allocator);
                    try fld.type_expr.formatCanonical(&fbuf);
                    const ftc = try fbuf.toOwnedSlice();
                    try fsums.append(.{ .name = fld.name, .type_canonical = ftc });
                    try canon.appendSlice("  field:");
                    try canon.appendSlice(fld.name);
                    try canon.append(':');
                    try canon.appendSlice(ftc);
                    try canon.append('\n');
                }
                const inv_raw = if (sd.invariant) |inv| inv.raw_text else null;
                if (inv_raw) |ir| {
                    try canon.appendSlice("  invariant:");
                    try canon.appendSlice(ir);
                    try canon.append('\n');
                }
                try structs.append(.{ .name = sd.name, .generic_params = sd.generic_params, .fields = try fsums.toOwnedSlice(), .invariant_raw = inv_raw, .is_linear = sd.is_linear });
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
                var vsums = std.ArrayList(VariantSummary).init(allocator);
                try canon.appendSlice("enum:");
                try canon.appendSlice(ed.name);
                try canon.append('\n');
                for (ed.variants) |v| {
                    var ptc: ?[]const u8 = null;
                    if (v.payload_type) |pt| {
                        var vbuf = std.ArrayList(u8).init(allocator);
                        try pt.formatCanonical(&vbuf);
                        ptc = try vbuf.toOwnedSlice();
                    }
                    const dv: ?i128 = if (v.discr_expr) |de| (if (de.* == .int_lit) de.int_lit.value else null) else null;
                    try vsums.append(.{ .name = v.name, .payload_type_canonical = ptc, .discr = dv });
                    try canon.appendSlice("  variant:");
                    try canon.appendSlice(v.name);
                    try canon.append('\n');
                }
                try enums.append(.{ .name = ed.name, .generic_params = ed.generic_params, .variants = try vsums.toOwnedSlice() });
            },
            .error_set_decl => |esd| {
                try error_sets.append(.{ .name = esd.name, .tags = esd.tags });
                try canon.appendSlice("error:");
                try canon.appendSlice(esd.name);
                try canon.append('\n');
                for (esd.tags) |t| {
                    try canon.appendSlice("  tag:");
                    try canon.appendSlice(t);
                    try canon.append('\n');
                }
            },
            .const_decl => |cd| {
                if (cd.is_pub) {
                    var cbuf = std.ArrayList(u8).init(allocator);
                    if (cd.type_expr) |te| try te.formatCanonical(&cbuf);
                    const ctc = try cbuf.toOwnedSlice();
                    const iv: ?i128 = if (cd.value.* == .int_lit) cd.value.int_lit.value else null;
                    const bv: ?bool = if (cd.value.* == .bool_lit) cd.value.bool_lit.value else null;
                    try consts.append(.{ .name = cd.name, .type_canonical = ctc, .int_val = iv, .bool_val = bv });
                    try canon.appendSlice("const:");
                    try canon.appendSlice(cd.name);
                    try canon.append(':');
                    try canon.appendSlice(ctc);
                    try canon.append('\n');
                }
            },
            .impl_fn, .global_var, .test_decl, .bench_decl => {},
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
        .structs = try structs.toOwnedSlice(),
        .enums = try enums.toOwnedSlice(),
        .error_sets = try error_sets.toOwnedSlice(),
        .consts = try consts.toOwnedSlice(),
    };
}
