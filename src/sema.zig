const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const iface_sum = @import("interface_summary.zig");
const types = @import("types.zig");

pub const Options = struct {
    forbid_unsafe: bool = false,
    imported_summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary) = null,
    shared_pool: ?*types.TypePool = null,
};

pub const ExprTypeMap = std.AutoHashMap(*const ast.Expr, types.TypeId);
pub const StmtLocalMap = std.AutoHashMap(*const ast.Stmt, types.TypeId);

pub const CallTargetInfo = struct {
    module_alias: ?[]const u8 = null,
    decl_name: []const u8,
    sig_id: types.TypeId,
    type_args: []const types.TypeId = &.{},
    is_builtin: bool = false,
    borrows_arg_idx: ?u32 = null,
};

pub const CallTargetMap = std.AutoHashMap(*const ast.Expr, CallTargetInfo);

pub const TypedModule = struct {
    module: *const ast.Module,
    pool: *types.TypePool,
    expr_types: ExprTypeMap,
    local_types: StmtLocalMap,
    call_targets: CallTargetMap,
    fn_sigs: std.StringHashMap(types.TypeId),
    struct_ids: std.StringHashMap(types.TypeId),
    enum_ids: std.StringHashMap(types.TypeId),
    iface_ids: std.StringHashMap(types.TypeId),
    error_set_ids: std.StringHashMap(types.TypeId),
};

pub const BuiltinSig = struct {
    name: []const u8,
    req_cap: ?types.CapBit,
    req_unsafe: bool,
    param_ty: ?types.TypeId,
    ret_ty: types.TypeId,
};

const builtins = [_]BuiltinSig{
    .{ .name = "println_i64", .req_cap = .io_stdout, .req_unsafe = false, .param_ty = types.i64_ty, .ret_ty = types.void_ty },
    .{ .name = "print_i64", .req_cap = .io_stdout, .req_unsafe = false, .param_ty = types.i64_ty, .ret_ty = types.void_ty },
    .{ .name = "println_str", .req_cap = .io_stdout, .req_unsafe = false, .param_ty = types.str_ty, .ret_ty = types.void_ty },
    .{ .name = "print_str", .req_cap = .io_stdout, .req_unsafe = false, .param_ty = types.str_ty, .ret_ty = types.void_ty },
    .{ .name = "alloc_bytes", .req_cap = .alloc, .req_unsafe = false, .param_ty = types.usize_ty, .ret_ty = types.void_ty },
    .{ .name = "fs_write", .req_cap = .io_fs, .req_unsafe = false, .param_ty = types.str_ty, .ret_ty = types.void_ty },
    .{ .name = "net_send", .req_cap = .io_net, .req_unsafe = false, .param_ty = types.str_ty, .ret_ty = types.void_ty },
    .{ .name = "raw_ptr_read", .req_cap = null, .req_unsafe = true, .param_ty = types.usize_ty, .ret_ty = types.i64_ty },
    .{ .name = "raw_ptr_write", .req_cap = null, .req_unsafe = true, .param_ty = types.usize_ty, .ret_ty = types.void_ty },
};

fn findBuiltin(name: []const u8) ?BuiltinSig {
    for (builtins) |b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

const ResolvedCap = struct {
    caps: types.CapSet,
    ok: bool,
};

const LocalBinding = struct {
    name: []const u8,
    ty: types.TypeId,
    is_mutable: bool,
    pass_mode: ast.PassMode,
    is_second_class: bool,
    span: diag.Span,
};

pub const Sema = struct {
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    diags: *diag.DiagList,
    opts: Options,
    pool: *types.TypePool,
    importing_types: std.StringHashMap(void),
    expr_types: ExprTypeMap,
    local_types: StmtLocalMap,
    call_targets: CallTargetMap,
    spec_map: std.StringHashMap(ast.FnDecl),
    impl_map: std.StringHashMap(ast.FnDecl),
    struct_map: std.StringHashMap(ast.StructDecl),
    enum_map: std.StringHashMap(ast.EnumDecl),
    error_set_map: std.StringHashMap(ast.ErrorSetDecl),
    const_map: std.StringHashMap(ast.ConstDecl),
    const_types: std.StringHashMap(types.TypeId),
    iface_map: std.StringHashMap(ast.InterfaceDecl),
    fn_sigs: std.StringHashMap(types.TypeId),
    spec_sigs: std.StringHashMap(types.TypeId),
    impl_sigs: std.StringHashMap(types.TypeId),
    struct_ids: std.StringHashMap(types.TypeId),
    enum_ids: std.StringHashMap(types.TypeId),
    iface_ids: std.StringHashMap(types.TypeId),
    error_set_ids: std.StringHashMap(types.TypeId),
    iface_method_sigs: std.StringHashMap(std.StringHashMap(types.TypeId)),
    decls_analyzed: usize = 0,
    generic_defs_checked: usize = 0,
    mod_id: []const u8,

    pub fn init(allocator: std.mem.Allocator, module: *const ast.Module, diags: *diag.DiagList, opts: Options) Sema {
        const pool_ptr: *types.TypePool = opts.shared_pool orelse blk: {
            const p = allocator.create(types.TypePool) catch @panic("TypePool alloc OOM");
            p.* = types.TypePool.init(allocator) catch @panic("TypePool init OOM");
            break :blk p;
        };
        return .{
            .allocator = allocator,
            .module = module,
            .diags = diags,
            .opts = opts,
            .pool = pool_ptr,
            .importing_types = std.StringHashMap(void).init(allocator),
            .expr_types = ExprTypeMap.init(allocator),
            .local_types = StmtLocalMap.init(allocator),
            .call_targets = CallTargetMap.init(allocator),
            .spec_map = std.StringHashMap(ast.FnDecl).init(allocator),
            .impl_map = std.StringHashMap(ast.FnDecl).init(allocator),
            .struct_map = std.StringHashMap(ast.StructDecl).init(allocator),
            .enum_map = std.StringHashMap(ast.EnumDecl).init(allocator),
            .error_set_map = std.StringHashMap(ast.ErrorSetDecl).init(allocator),
            .const_map = std.StringHashMap(ast.ConstDecl).init(allocator),
            .const_types = std.StringHashMap(types.TypeId).init(allocator),
            .iface_map = std.StringHashMap(ast.InterfaceDecl).init(allocator),
            .fn_sigs = std.StringHashMap(types.TypeId).init(allocator),
            .spec_sigs = std.StringHashMap(types.TypeId).init(allocator),
            .impl_sigs = std.StringHashMap(types.TypeId).init(allocator),
            .struct_ids = std.StringHashMap(types.TypeId).init(allocator),
            .enum_ids = std.StringHashMap(types.TypeId).init(allocator),
            .iface_ids = std.StringHashMap(types.TypeId).init(allocator),
            .error_set_ids = std.StringHashMap(types.TypeId).init(allocator),
            .iface_method_sigs = std.StringHashMap(std.StringHashMap(types.TypeId)).init(allocator),
            .mod_id = @import("pkg.zig").canonicalModuleId(allocator, null, module.file) catch std.fs.path.stem(module.file),
        };
    }

    pub fn asTypedModule(self: *Sema) TypedModule {
        return .{
            .module = self.module,
            .pool = self.pool,
            .expr_types = self.expr_types,
            .local_types = self.local_types,
            .call_targets = self.call_targets,
            .fn_sigs = self.fn_sigs,
            .struct_ids = self.struct_ids,
            .enum_ids = self.enum_ids,
            .iface_ids = self.iface_ids,
            .error_set_ids = self.error_set_ids,
        };
    }

    fn addDiag(self: *Sema, decl_id: []const u8, code: []const u8, span: diag.Span, msg: []const u8, chain: []const diag.ConflictNode) !void {
        const excerpt = diag.extractLine(self.module.source, span.start_line);
        try self.diags.add(decl_id, code, span, msg, chain, excerpt);
    }

    fn resolveCapSet(self: *Sema, decl_id: []const u8, cap_names: []const []const u8, span: diag.Span) !ResolvedCap {
        if (cap_names.len == 0) return .{ .caps = types.CapSet.pure, .ok = true };
        const cs = types.CapSet.fromSlice(cap_names) catch |err| switch (err) {
            error.UnknownCapability => {
                try self.addDiag(decl_id, "E_UNKNOWN_CAP", span, "unknown capability in `caps(...)` clause", &.{});
                return .{ .caps = types.CapSet.pure, .ok = false };
            },
            error.PureMixedWithEffects => {
                try self.addDiag(decl_id, "E_PURE_MIXED_CAPS", span, "`caps(...)` cannot mix `pure` with effect capabilities", &.{});
                return .{ .caps = types.CapSet.pure, .ok = false };
            },
        };
        if (self.opts.forbid_unsafe and cs.contains(.io_proc)) {
            try self.addDiag(decl_id, "E_UNSAFE_FORBIDDEN", span, "`caps(io.proc)` is rejected under `--forbid-unsafe`", &.{});
            return .{ .caps = cs, .ok = false };
        }
        if (self.opts.forbid_unsafe and cs.contains(.thread)) {
            try self.addDiag(decl_id, "E_UNSAFE_FORBIDDEN", span, "`caps(thread)` is rejected under `--forbid-unsafe`", &.{});
            return .{ .caps = cs, .ok = false };
        }
        return .{ .caps = cs, .ok = true };
    }

    fn resolveTypeExpr(
        self: *Sema,
        te: *const ast.TypeExpr,
        decl_id: []const u8,
        type_param_env: ?*const std.StringHashMap(types.TypeId),
    ) anyerror!types.TypeId {
        switch (te.kind) {
            .primitive => {
                return types.TypePool.lookupPrimitive(te.name) orelse {
                    const msg = try std.fmt.allocPrint(self.allocator, "unknown primitive type `{s}`", .{te.name});
                    try self.addDiag(decl_id, "E_UNKNOWN_DECL", te.span, msg, &.{});
                    return types.invalid;
                };
            },
            .named => {
                if (types.TypePool.lookupPrimitive(te.name)) |pid| return pid;
                if (type_param_env) |env| {
                    if (env.get(te.name)) |tpid| return tpid;
                }
                if (self.struct_ids.get(te.name)) |sid| {
                    if (te.type_args.len == 0 and te.const_args.len == 0) return sid;
                    var targs = try self.allocator.alloc(types.TypeId, te.type_args.len);
                    for (te.type_args, 0..) |ta, idx| {
                        targs[idx] = try self.resolveTypeExpr(ta, decl_id, type_param_env);
                    }
                    const base = self.pool.get(sid).struct_type;
                    const inst = try self.pool.registerStructInstance(base.module_id, base.name, targs, te.const_args, base.is_linear);
                    if (self.pool.get(inst).struct_type.fields.len == 0 and base.fields.len > 0) {
                        self.pool.setStructFields(inst, base.fields);
                    }
                    return inst;
                }
                if (self.enum_ids.get(te.name)) |eid| {
                    if (te.type_args.len == 0 and te.const_args.len == 0) return eid;
                    var targs = try self.allocator.alloc(types.TypeId, te.type_args.len);
                    for (te.type_args, 0..) |ta, idx| {
                        targs[idx] = try self.resolveTypeExpr(ta, decl_id, type_param_env);
                    }
                    const base = self.pool.get(eid).enum_type;
                    const inst = try self.pool.registerEnumInstance(base.module_id, base.name, targs, te.const_args, base.backing_int, base.variants);
                    return inst;
                }
                if (self.iface_ids.get(te.name)) |iid| return iid;
                if (self.error_set_ids.get(te.name)) |esid| return esid;
                // Check imported structs and enums
                if (self.opts.imported_summaries) |sums| {
                    if (std.mem.indexOfScalar(u8, te.name, '.')) |dot_idx| {
                        const alias = te.name[0..dot_idx];
                        const name = te.name[dot_idx + 1 ..];
                        if (sums.get(alias)) |summary| {
                            if (try self.internImportedStructFromSummary(summary, alias, name)) |sid| {
                                try self.struct_ids.put(te.name, sid);
                                return sid;
                            }
                            if (try self.internImportedEnumFromSummary(summary, alias, name)) |eid| {
                                try self.enum_ids.put(te.name, eid);
                                return eid;
                            }
                        }
                    }
                }
                const msg = try std.fmt.allocPrint(self.allocator, "unknown type `{s}`", .{te.name});
                try self.addDiag(decl_id, "E_UNKNOWN_DECL", te.span, msg, &.{});
                return types.invalid;
            },
            .slice => {
                const elem = if (te.inner) |inn| try self.resolveTypeExpr(inn, decl_id, type_param_env) else types.invalid;
                if (elem == types.invalid) return types.invalid;
                return try self.pool.internSlice(elem, te.is_const);
            },
            .optional => {
                const inn = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (inn == types.invalid) return types.invalid;
                return try self.pool.internOptional(inn);
            },
            .error_union => {
                const payload = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (payload == types.invalid) return types.invalid;
                return try self.pool.internErrorUnion(null, payload);
            },
            .array => {
                const elem = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (elem == types.invalid) return types.invalid;
                return try self.pool.internArray(elem, te.array_len orelse 0);
            },
            .arena => {
                const elem = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (elem == types.invalid) return types.invalid;
                return try self.pool.internArena(elem);
            },
            .handle => {
                const elem = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (elem == types.invalid) return types.invalid;
                return try self.pool.internHandle(elem);
            },
            .anyopaque => {
                if (self.opts.forbid_unsafe) {
                    try self.addDiag(decl_id, "E_UNSAFE_FORBIDDEN", te.span, "raw pointer type `anyopaque` is rejected under `--forbid-unsafe`", &.{});
                }
                return types.anyopaque_ty;
            },
            .raw_ptr => {
                if (self.opts.forbid_unsafe) {
                    try self.addDiag(decl_id, "E_UNSAFE_FORBIDDEN", te.span, "raw pointer type is rejected under `--forbid-unsafe`", &.{});
                }
                const elem = if (te.inner) |i| try self.resolveTypeExpr(i, decl_id, type_param_env) else types.invalid;
                if (elem == types.invalid) return types.invalid;
                return try self.pool.internRawPtr(te.ptr_kind, te.is_const, elem);
            },
        }
    }

    fn internImportedStructFromSummary(
        self: *Sema,
        summary: iface_sum.ModuleInterfaceSummary,
        alias_fallback: []const u8,
        name: []const u8,
    ) anyerror!?types.TypeId {
        for (summary.struct_names) |sn| {
            if (std.mem.eql(u8, sn, name)) {
                const mod_key = if (summary.module_id.len > 0) summary.module_id else alias_fallback;
                const sid = try self.pool.registerStruct(mod_key, name, &.{});
                const guard_key = try std.fmt.allocPrint(self.allocator, "s:{s}:{s}", .{ mod_key, name });
                if (self.pool.get(sid).struct_type.fields.len == 0 and !self.importing_types.contains(guard_key)) {
                    try self.importing_types.put(guard_key, {});
                    defer _ = self.importing_types.remove(guard_key);
                    for (summary.structs) |ss| {
                        if (std.mem.eql(u8, ss.name, name)) {
                            var fields = try self.allocator.alloc(types.FieldType, ss.fields.len);
                            for (ss.fields, 0..) |sf, fi| {
                                const fty = try self.resolveCanonicalTypeString(sf.type_canonical);
                                fields[fi] = .{ .name = sf.name, .ty = fty };
                            }
                            self.pool.setStructFields(sid, fields);
                            break;
                        }
                    }
                }
                return sid;
            }
        }
        return null;
    }

    fn internImportedEnumFromSummary(
        self: *Sema,
        summary: iface_sum.ModuleInterfaceSummary,
        alias_fallback: []const u8,
        name: []const u8,
    ) anyerror!?types.TypeId {
        for (summary.enums) |es| {
            if (std.mem.eql(u8, es.name, name)) {
                const mod_key = if (summary.module_id.len > 0) summary.module_id else alias_fallback;
                const eid = try self.pool.registerEnum(mod_key, name, null, &.{});
                const guard_key = try std.fmt.allocPrint(self.allocator, "e:{s}:{s}", .{ mod_key, name });
                if (self.pool.get(eid).enum_type.variants.len == 0 and es.variants.len > 0 and !self.importing_types.contains(guard_key)) {
                    try self.importing_types.put(guard_key, {});
                    defer _ = self.importing_types.remove(guard_key);
                    var vtypes = try self.allocator.alloc(types.VariantType, es.variants.len);
                    for (es.variants, 0..) |ev, vi| {
                        const pty: ?types.TypeId = if (ev.payload_type_canonical) |ptc|
                            blk: {
                                const resolved = try self.resolveCanonicalTypeString(ptc);
                                break :blk if (resolved == types.invalid) null else resolved;
                            }
                        else
                            null;
                        vtypes[vi] = .{ .name = ev.name, .payload = pty, .discr = ev.discr };
                    }
                    self.pool.setEnumVariants(eid, null, vtypes);
                }
                return eid;
            }
        }
        return null;
    }

    fn resolveCanonicalTypeString(self: *Sema, raw_in: []const u8) anyerror!types.TypeId {
        const s = std.mem.trim(u8, raw_in, " \t\r\n");
        if (s.len == 0) return types.invalid;
        if (types.TypePool.lookupPrimitive(s)) |pid| return pid;
        if (std.mem.startsWith(u8, s, "[]const ")) {
            const inner = try self.resolveCanonicalTypeString(s["[]const ".len..]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internSlice(inner, true);
        }
        if (std.mem.startsWith(u8, s, "[]")) {
            const inner = try self.resolveCanonicalTypeString(s[2..]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internSlice(inner, false);
        }
        if (std.mem.startsWith(u8, s, "[")) {
            if (std.mem.indexOfScalar(u8, s, ']')) |rb| {
                const len = std.fmt.parseInt(u64, s[1..rb], 10) catch return types.invalid;
                const inner = try self.resolveCanonicalTypeString(s[rb + 1 ..]);
                if (inner == types.invalid) return types.invalid;
                return try self.pool.internArray(inner, len);
            }
        }
        if (std.mem.startsWith(u8, s, "?")) {
            const inner = try self.resolveCanonicalTypeString(s[1..]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internOptional(inner);
        }
        if (std.mem.startsWith(u8, s, "!")) {
            const inner = try self.resolveCanonicalTypeString(s[1..]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internErrorUnion(null, inner);
        }
        if (std.mem.indexOfScalar(u8, s, '!')) |bang| {
            const err_name = std.mem.trim(u8, s[0..bang], " \t");
            const inner = try self.resolveCanonicalTypeString(s[bang + 1 ..]);
            if (inner == types.invalid) return types.invalid;
            const es_id: ?types.TypeId = self.error_set_ids.get(err_name);
            return try self.pool.internErrorUnion(es_id, inner);
        }
        if (std.mem.startsWith(u8, s, "Arena(") and std.mem.endsWith(u8, s, ")")) {
            const inner = try self.resolveCanonicalTypeString(s["Arena(".len .. s.len - 1]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internArena(inner);
        }
        if (std.mem.startsWith(u8, s, "Handle(") and std.mem.endsWith(u8, s, ")")) {
            const inner = try self.resolveCanonicalTypeString(s["Handle(".len .. s.len - 1]);
            if (inner == types.invalid) return types.invalid;
            return try self.pool.internHandle(inner);
        }
        if (self.struct_ids.get(s)) |sid| return sid;
        if (self.enum_ids.get(s)) |eid| return eid;
        if (self.iface_ids.get(s)) |iid| return iid;
        if (self.opts.imported_summaries) |sums| {
            if (std.mem.indexOfScalar(u8, s, '.')) |dot_idx| {
                const alias = s[0..dot_idx];
                const tname = s[dot_idx + 1 ..];
                if (sums.get(alias)) |summary| {
                    if (try self.internImportedStructFromSummary(summary, alias, tname)) |sid| return sid;
                    if (try self.internImportedEnumFromSummary(summary, alias, tname)) |eid| return eid;
                }
            } else {
                var it = sums.iterator();
                while (it.next()) |entry| {
                    if (try self.internImportedStructFromSummary(entry.value_ptr.*, entry.key_ptr.*, s)) |sid| return sid;
                    if (try self.internImportedEnumFromSummary(entry.value_ptr.*, entry.key_ptr.*, s)) |eid| return eid;
                }
            }
        }
        return types.invalid;
    }

    fn resolveFnSig(
        self: *Sema,
        f: *const ast.FnDecl,
        tp_env: *const std.StringHashMap(types.TypeId),
    ) !types.TypeId {
        var params = try self.allocator.alloc(types.FnParamType, f.params.len);
        for (f.params, 0..) |p, i| {
            const pt = try self.resolveTypeExpr(p.type_expr, f.name, tp_env);
            params[i] = .{ .mode = p.mode, .ty = pt };
        }
        const ret_ty = try self.resolveTypeExpr(f.ret_type, f.name, tp_env);
        const rcap = try self.resolveCapSet(f.name, f.caps, f.span);
        return try self.pool.internFnSig(params, ret_ty, rcap.caps);
    }

    fn buildTypeParamEnv(self: *Sema, decl_name: []const u8, gparams: []const ast.GenericParam) !std.StringHashMap(types.TypeId) {
        var tp_env = std.StringHashMap(types.TypeId).init(self.allocator);
        for (gparams) |gp| {
            if (gp.is_const) continue;
            const iface_id = self.iface_ids.get(gp.iface_name) orelse types.invalid;
            if (iface_id == types.invalid) {
                const msg = try std.fmt.allocPrint(self.allocator, "unknown interface constraint `{s}` for generic parameter `{s}`", .{ gp.iface_name, gp.name });
                try self.addDiag(decl_name, "E_UNKNOWN_DECL", self.declSpanOf(decl_name), msg, &.{});
            }
            const tpid = try self.pool.registerTypeParam(decl_name, gp.name, iface_id);
            try tp_env.put(gp.name, tpid);
        }
        return tp_env;
    }

    fn declSpanOf(self: *const Sema, decl_name: []const u8) diag.Span {
        if (self.impl_map.get(decl_name)) |f| return f.span;
        if (self.spec_map.get(decl_name)) |f| return f.span;
        if (self.struct_map.get(decl_name)) |s| return s.span;
        return .{ .file = self.module.file };
    }

    fn checkRecursiveValueCycle(self: *Sema, sid: types.TypeId, visiting: *std.AutoHashMap(types.TypeId, void)) !bool {
        if (visiting.contains(sid)) return true;
        try visiting.put(sid, {});
        defer _ = visiting.remove(sid);
        const info = self.pool.get(sid);
        if (info == .struct_type) {
            for (info.struct_type.fields) |fld| {
                const finfo = self.pool.get(fld.ty);
                if (finfo == .struct_type) {
                    if (try self.checkRecursiveValueCycle(fld.ty, visiting)) return true;
                }
            }
        }
        return false;
    }

    pub fn analyze(self: *Sema) !void {
        // =====================================================================
        // Pass 1: Nominal Type & Interface Header Registration + Duplicate Check
        // =====================================================================
        var seen_type_or_val = std.StringHashMap(void).init(self.allocator);
        for (self.module.decls) |d| {
            self.decls_analyzed += 1;
            switch (d) {
                .extern_fn => |f| {
                    if (self.opts.forbid_unsafe) {
                        try self.addDiag(
                            f.name,
                            "E_UNSAFE_FORBIDDEN",
                            f.span,
                            "`extern fn` C FFI declaration is rejected under `--forbid-unsafe`",
                            &.{},
                        );
                    }
                    if (!self.spec_map.contains(f.name)) {
                        try self.spec_map.put(f.name, f);
                    }
                },
                .spec_fn => |f| {
                    if (self.spec_map.contains(f.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate `spec fn` declaration `{s}`", .{f.name});
                        try self.addDiag(f.name, "E_DUPLICATE_DECL", f.span, msg, &.{});
                        continue;
                    }
                    try self.spec_map.put(f.name, f);
                },
                .impl_fn => |f| {
                    if (self.impl_map.contains(f.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate `impl fn` declaration `{s}`", .{f.name});
                        try self.addDiag(f.name, "E_DUPLICATE_DECL", f.span, msg, &.{});
                        continue;
                    }
                    try self.impl_map.put(f.name, f);
                },
                .struct_decl => |s| {
                    if (seen_type_or_val.contains(s.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate declaration `{s}`", .{s.name});
                        try self.addDiag(s.name, "E_DUPLICATE_DECL", s.span, msg, &.{});
                        continue;
                    }
                    try seen_type_or_val.put(s.name, {});
                    try self.struct_map.put(s.name, s);
                    const sid = try self.pool.registerStructInstance(self.mod_id, s.name, &.{}, &.{}, s.is_linear);
                    try self.struct_ids.put(s.name, sid);
                },
                .enum_decl => |ed| {
                    if (seen_type_or_val.contains(ed.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate declaration `{s}`", .{ed.name});
                        try self.addDiag(ed.name, "E_DUPLICATE_DECL", ed.span, msg, &.{});
                        continue;
                    }
                    try seen_type_or_val.put(ed.name, {});
                    try self.enum_map.put(ed.name, ed);
                    const eid = try self.pool.registerEnum(self.mod_id, ed.name, null, &.{});
                    try self.enum_ids.put(ed.name, eid);
                    if (ed.backing_int != null) {
                        var seen_discr = std.AutoHashMap(i128, void).init(self.allocator);
                        for (ed.variants, 0..) |v, vi| {
                            const dv: i128 = if (v.discr_expr) |de| (if (de.* == .int_lit) de.int_lit.value else @intCast(vi)) else @intCast(vi);
                            if (seen_discr.contains(dv)) {
                                const msg = try std.fmt.allocPrint(self.allocator, "duplicate enum discriminant {d} on variant `{s}`", .{ dv, v.name });
                                try self.addDiag(ed.name, "E_DUPLICATE_DISCR", v.span, msg, &.{});
                            } else {
                                try seen_discr.put(dv, {});
                            }
                        }
                    }
                },
                .error_set_decl => |esd| {
                    if (seen_type_or_val.contains(esd.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate declaration `{s}`", .{esd.name});
                        try self.addDiag(esd.name, "E_DUPLICATE_DECL", esd.span, msg, &.{});
                        continue;
                    }
                    try seen_type_or_val.put(esd.name, {});
                    try self.error_set_map.put(esd.name, esd);
                },
                .interface_decl => |ifc| {
                    if (seen_type_or_val.contains(ifc.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate declaration `{s}`", .{ifc.name});
                        try self.addDiag(ifc.name, "E_DUPLICATE_DECL", ifc.span, msg, &.{});
                        continue;
                    }
                    try seen_type_or_val.put(ifc.name, {});
                    try self.iface_map.put(ifc.name, ifc);
                    const iid = try self.pool.registerInterface(self.mod_id, ifc.name);
                    try self.iface_ids.put(ifc.name, iid);
                },
                .const_decl => |c| {
                    if (seen_type_or_val.contains(c.name)) {
                        const msg = try std.fmt.allocPrint(self.allocator, "duplicate declaration `{s}`", .{c.name});
                        try self.addDiag(c.name, "E_DUPLICATE_DECL", c.span, msg, &.{});
                        continue;
                    }
                    try seen_type_or_val.put(c.name, {});
                    try self.const_map.put(c.name, c);
                },
                .global_var => |gv| {
                    if (!gv.is_unsafe) {
                        try self.addDiag(
                            gv.name,
                            "E_GLOBAL_MUT_VAR",
                            gv.span,
                            "Safe Jig code forbids module-level mutable `var`; use `const` or explicit `unsafe var`",
                            &.{},
                        );
                    } else if (self.opts.forbid_unsafe) {
                        try self.addDiag(
                            gv.name,
                            "E_UNSAFE_FORBIDDEN",
                            gv.span,
                            "`unsafe var` is rejected under `--forbid-unsafe`",
                            &.{},
                        );
                    }
                },
                .test_decl, .bench_decl => {},
            }
        }

        // =====================================================================
        // Pass 2: Field, Interface Method, `spec fn`, `impl fn` Signature Resolution
        // =====================================================================
        for (self.module.decls) |d| {
            switch (d) {
                .struct_decl => |s| {
                    const sid = self.struct_ids.get(s.name) orelse continue;
                    if (s.align_val) |av| {
                        if (av == 0 or (av & (av - 1)) != 0) {
                            try self.addDiag(s.name, "E_TYPE_MISMATCH", s.span, "`align(N)` must be a power of two", &.{});
                        }
                    }
                    var tp_env = try self.buildTypeParamEnv(s.name, s.generic_params);
                    var packed_backing_ty: ?types.TypeId = null;
                    var packed_backing_bits: u16 = 0;
                    if (s.layout_kind == .packed_bits) {
                        if (s.packed_backing) |pb| {
                            const r = try self.resolveTypeExpr(pb, s.name, &tp_env);
                            if (r != types.invalid and self.pool.get(r) == .int_type and !self.pool.get(r).int_type.is_signed) {
                                packed_backing_ty = r;
                                packed_backing_bits = self.pool.get(r).int_type.effectiveBits();
                            } else {
                                try self.addDiag(s.name, "E_TYPE_MISMATCH", s.span, "`packed struct(T)` backing type must be an unsigned integer (`u8`, `u16`, `u32`, `u64`, or `u128`)", &.{});
                            }
                        }
                    }
                    self.pool.setStructLayout(sid, s.layout_kind, s.align_val, packed_backing_ty);
                    var fields = try self.allocator.alloc(types.FieldType, s.fields.len);
                    var cur_bit_off: u16 = 0;
                    for (s.fields, 0..) |fld, i| {
                        if (fld.align_val) |fav| {
                            if (fav == 0 or (fav & (fav - 1)) != 0) {
                                try self.addDiag(s.name, "E_TYPE_MISMATCH", fld.span, "field `align(N)` must be a power of two", &.{});
                            }
                        }
                        var fty: types.TypeId = types.invalid;
                        var f_bw: ?u16 = null;
                        const f_bo: u16 = cur_bit_off;
                        if (s.layout_kind == .packed_bits) {
                            const tname = fld.type_expr.name;
                            if ((fld.type_expr.kind == .named or fld.type_expr.kind == .primitive) and tname.len >= 2 and tname[0] == 'u') {
                                if (std.fmt.parseInt(u16, tname[1..], 10)) |bw| {
                                    if (bw >= 1 and bw <= 127) {
                                        f_bw = bw;
                                        cur_bit_off += bw;
                                        fty = if (bw <= 8) types.u8_ty else if (bw <= 16) types.u16_ty else if (bw <= 32) types.u32_ty else if (bw <= 64) types.u64_ty else types.u128_ty;
                                    }
                                } else |_| {}
                            }
                            if (f_bw == null) {
                                fty = try self.resolveTypeExpr(fld.type_expr, s.name, &tp_env);
                                if (fty != types.invalid and self.pool.get(fty) == .int_type and !self.pool.get(fty).int_type.is_signed) {
                                    const bw = self.pool.get(fty).int_type.effectiveBits();
                                    f_bw = bw;
                                    cur_bit_off += bw;
                                } else if (fty == types.bool_ty) {
                                    f_bw = 1;
                                    cur_bit_off += 1;
                                } else {
                                    try self.addDiag(s.name, "E_TYPE_MISMATCH", fld.span, "`packed struct` fields must be unsigned integers `u1..u127` or `bool`", &.{});
                                }
                            }
                        } else {
                            fty = try self.resolveTypeExpr(fld.type_expr, s.name, &tp_env);
                        }
                        fields[i] = .{ .name = fld.name, .ty = fty, .align_val = fld.align_val, .bit_width = f_bw, .bit_offset = f_bo };
                        if (!s.is_linear and self.pool.isLinear(fty)) {
                            try self.addDiag(s.name, "E_UNCONSUMED_LINEAR_VALUE", fld.span, "non-linear struct cannot contain a `linear` field; mark the enclosing struct `linear`", &.{});
                        }
                        if (self.pool.get(fty) == .arena) {
                            const elem = self.pool.get(fty).arena.elem;
                            if (self.pool.containsSecondClassRef(elem)) {
                                try self.addDiag(s.name, "E_REF_ESCAPE_FIELD", fld.span, "`Arena(T)` element type cannot contain second-class references", &.{});
                            }
                        }
                    }
                    if (s.layout_kind == .packed_bits and packed_backing_bits > 0 and cur_bit_off != packed_backing_bits) {
                        const msg = try std.fmt.allocPrint(self.allocator, "`packed struct` `{s}` field widths sum to {d} bits, expected {d} bits for backing type", .{ s.name, cur_bit_off, packed_backing_bits });
                        try self.addDiag(s.name, "E_TYPE_MISMATCH", s.span, msg, &.{});
                    }
                    self.pool.setStructFields(sid, fields);
                },
                .enum_decl => |ed| {
                    const eid = self.enum_ids.get(ed.name) orelse continue;
                    var ed_env = try self.buildTypeParamEnv(ed.name, ed.generic_params);
                    const backing: ?types.TypeId = if (ed.backing_int) |bi| blk: {
                        const r = try self.resolveTypeExpr(bi, ed.name, &ed_env);
                        break :blk if (r != types.invalid) r else null;
                    } else null;
                    var variants = try self.allocator.alloc(types.VariantType, ed.variants.len);
                    var next_d: i128 = 0;
                    for (ed.variants, 0..) |v, vi| {
                        const dv: i128 = if (v.discr_expr) |de| (if (de.* == .int_lit) de.int_lit.value else next_d) else next_d;
                        next_d = dv + 1;
                        const pty: ?types.TypeId = if (v.payload_type) |pt| blk: {
                            const r = try self.resolveTypeExpr(pt, ed.name, &ed_env);
                            break :blk if (r != types.invalid) r else null;
                        } else null;
                        variants[vi] = .{ .name = v.name, .payload = pty, .discr = dv };
                    }
                    self.pool.setEnumVariants(eid, backing, variants);
                },
                .interface_decl => |ifc| {
                    var methods_map = std.StringHashMap(types.TypeId).init(self.allocator);
                    var self_env = std.StringHashMap(types.TypeId).init(self.allocator);
                    const self_id = self.iface_ids.get(ifc.name) orelse types.invalid;
                    const self_tp = try self.pool.registerTypeParam(ifc.name, "Self", self_id);
                    try self_env.put("Self", self_tp);
                    for (ifc.methods) |m| {
                        var params = try self.allocator.alloc(types.FnParamType, m.params.len);
                        for (m.params, 0..) |p, i| {
                            const pt = try self.resolveTypeExpr(p.type_expr, ifc.name, &self_env);
                            params[i] = .{ .mode = p.mode, .ty = pt };
                        }
                        const rt = try self.resolveTypeExpr(m.ret_type, ifc.name, &self_env);
                        const rcap = try self.resolveCapSet(ifc.name, m.caps, m.span);
                        const msig = try self.pool.internFnSig(params, rt, rcap.caps);
                        try methods_map.put(m.name, msig);
                    }
                    try self.iface_method_sigs.put(ifc.name, methods_map);
                },
                else => {},
            }
        }

        // Check recursive value-type struct cycles after all struct fields are resolved.
        for (self.module.decls) |d| {
            if (d == .struct_decl) {
                const s = d.struct_decl;
                const sid = self.struct_ids.get(s.name) orelse continue;
                var visiting = std.AutoHashMap(types.TypeId, void).init(self.allocator);
                defer visiting.deinit();
                if (try self.checkRecursiveValueCycle(sid, &visiting)) {
                    const msg = try std.fmt.allocPrint(self.allocator, "recursive value struct `{s}` has infinite size; use `Handle({s})` or a slice", .{ s.name, s.name });
                    try self.addDiag(s.name, "E_RECURSIVE_VALUE_TYPE", s.span, msg, &.{});
                }
            }
        }

        // Resolve spec_fn and impl_fn signatures.
        for (self.module.decls) |d| {
            switch (d) {
                .extern_fn => |f| {
                    var tp_env = try self.buildTypeParamEnv(f.name, f.generic_params);
                    const sig_id = try self.resolveFnSig(&f, &tp_env);
                    const sig_node = self.pool.get(sig_id);
                    if (sig_node == .fn_sig and !sig_node.fn_sig.caps.contains(.unsafe_ffi)) {
                        try self.addDiag(
                            f.name,
                            "E_CAP_VIOLATION",
                            f.span,
                            "`extern fn` declaration must declare `caps(unsafe_ffi)`",
                            &.{},
                        );
                    }
                    try self.spec_sigs.put(f.name, sig_id);
                    if (!self.fn_sigs.contains(f.name)) try self.fn_sigs.put(f.name, sig_id);
                },
                .spec_fn => |f| {
                    var tp_env = try self.buildTypeParamEnv(f.name, f.generic_params);
                    const sig_id = try self.resolveFnSig(&f, &tp_env);
                    try self.spec_sigs.put(f.name, sig_id);
                    if (!self.fn_sigs.contains(f.name)) try self.fn_sigs.put(f.name, sig_id);
                },
                .impl_fn => |f| {
                    var tp_env = try self.buildTypeParamEnv(f.name, f.generic_params);
                    const sig_id = try self.resolveFnSig(&f, &tp_env);
                    try self.impl_sigs.put(f.name, sig_id);
                    try self.fn_sigs.put(f.name, sig_id);
                },
                else => {},
            }
        }

        // Resolve module-level const declarations.
        for (self.module.decls) |d| {
            if (d == .const_decl) {
                const c = d.const_decl;
                const expected: ?types.TypeId = if (c.type_expr) |te|
                    try self.resolveTypeExpr(te, c.name, null)
                else
                    null;
                const dummy_fn = ast.FnDecl{
                    .is_spec = false,
                    .is_pub = c.is_pub,
                    .name = c.name,
                    .params = &.{},
                    .ret_type = if (c.type_expr) |te| te else blk: { const te = try self.allocator.create(ast.TypeExpr); te.* = .{ .kind = .primitive, .name = "i64", .span = c.span }; break :blk te; },
                    .caps = &.{"pure"},
                    .contracts = &.{},
                    .body = &.{},
                    .span = c.span,
                };
                var locals = std.StringHashMap(LocalBinding).init(self.allocator);
                var ctx = BodyCtx{
                    .sema = self,
                    .fn_decl = &dummy_fn,
                    .fn_caps = types.CapSet.pure,
                    .fn_ret_ty = expected orelse types.i64_ty,
                    .locals = &locals,
                    .tp_env = std.StringHashMap(types.TypeId).init(self.allocator),
                    .in_unsafe = false,
                    .in_contract = false,
                    .allow_result = false,
                    .allow_old = false,
                };
                const ty = try ctx.checkExpr(c.value, expected);
                const final_ty = if (ty == types.untyped_int_ty) types.i64_ty else if (ty == types.untyped_float_ty) types.f64_ty else ty;
                try self.const_types.put(c.name, final_ty);
            }
        }

        // =====================================================================
        // Pass 3: Bidirectional Expression & Contract Checking
        // =====================================================================
        var test_idx: usize = 0;
        for (self.module.decls) |d| {
            switch (d) {
                .struct_decl => |sd| {
                    if (sd.invariant) |inv| {
                        const sid = self.struct_ids.get(sd.name) orelse continue;
                        const dummy_fn = ast.FnDecl{
                            .is_spec = true,
                            .is_pub = sd.is_pub,
                            .name = sd.name,
                            .params = &.{},
                            .ret_type = blk: { const te = try self.allocator.create(ast.TypeExpr); te.* = .{ .kind = .primitive, .name = "bool", .span = inv.span }; break :blk te; },
                            .caps = &.{"pure"},
                            .contracts = &.{},
                            .body = &.{},
                            .span = inv.span,
                        };
                        var locals = std.StringHashMap(LocalBinding).init(self.allocator);
                        try locals.put("self", .{ .name = "self", .ty = sid, .pass_mode = .in, .is_mutable = false, .is_second_class = false, .span = inv.span });
                        for (sd.generic_params) |gp| {
                            if (gp.is_const) {
                                try locals.put(gp.name, .{ .name = gp.name, .ty = types.usize_ty, .pass_mode = .in, .is_mutable = false, .is_second_class = false, .span = inv.span });
                            }
                        }
                        var ctx = BodyCtx{
                            .sema = self,
                            .fn_decl = &dummy_fn,
                            .fn_caps = types.CapSet.pure,
                            .fn_ret_ty = types.bool_ty,
                            .locals = &locals,
                            .tp_env = try self.buildTypeParamEnv(sd.name, sd.generic_params),
                            .in_unsafe = false,
                            .in_contract = true,
                            .allow_result = false,
                            .allow_old = false,
                        };
                        const ity = try ctx.checkExpr(inv.expr, types.bool_ty);
                        if (ity != types.invalid and ity != types.bool_ty) {
                            try self.addDiag(sd.name, "E_TYPE_MISMATCH", inv.span, "struct `invariant` must have type `bool`", &.{});
                        }
                    }
                },
                .spec_fn => |f| {
                    try self.checkFnContracts(&f);
                },
                .impl_fn => |f| {
                    try self.checkSpecImplMatch(&f);
                    if (f.generic_param != null) self.generic_defs_checked += 1;
                    try self.checkFnContracts(&f);
                    try self.checkFnCapsAndBody(&f);
                },
                .test_decl, .bench_decl => |td| {
                    const tname = try std.fmt.allocPrint(self.allocator, "__jig_test_{d}", .{test_idx});
                    test_idx += 1;
                    const void_te = try self.allocator.create(ast.TypeExpr);
                    void_te.* = .{ .kind = .primitive, .name = "void", .span = td.span };
                    const tf = ast.FnDecl{
                        .is_spec = false,
                        .is_pub = false,
                        .name = tname,
                        .params = &.{},
                        .ret_type = void_te,
                        .caps = td.caps,
                        .contracts = &.{},
                        .body = td.body,
                        .span = td.span,
                    };
                    var empty_env = std.StringHashMap(types.TypeId).init(self.allocator);
                    const tsig = try self.resolveFnSig(&tf, &empty_env);
                    try self.impl_sigs.put(tname, tsig);
                    try self.fn_sigs.put(tname, tsig);
                    try self.checkFnCapsAndBody(&tf);
                },
                else => {},
            }
        }
    }

    fn checkSpecImplMatch(self: *Sema, impl_f: *const ast.FnDecl) !void {
        const spec_f = self.spec_map.get(impl_f.name) orelse return;
        const spec_sig_id = self.spec_sigs.get(impl_f.name) orelse return;
        const impl_sig_id = self.impl_sigs.get(impl_f.name) orelse return;
        const ss = self.pool.get(spec_sig_id).fn_sig;
        const is = self.pool.get(impl_sig_id).fn_sig;

        if (ss.params.len != is.params.len) {
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec parameter count mismatch", .span = spec_f.span };
            try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` parameter count does not match `spec fn`", chain);
            return;
        }
        for (spec_f.params, impl_f.params, ss.params, is.params) |sp, ip, sst, ist| {
            if (sp.mode != ip.mode or !ast.TypeExpr.eql(sp.type_expr, ip.type_expr) or
                (sst.ty != ist.ty and sst.ty != types.invalid and ist.ty != types.invalid and
                self.pool.get(sst.ty) != .type_param and self.pool.get(ist.ty) != .type_param))
            {
                const chain = try self.allocator.alloc(diag.ConflictNode, 1);
                chain[0] = .{ .decl_id = spec_f.name, .reason = "spec parameter mode/type mismatch", .span = sp.span };
                try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", ip.span, "`impl fn` parameter mode or type does not match `spec fn`", chain);
                return;
            }
        }
        if (!ast.TypeExpr.eql(spec_f.ret_type, impl_f.ret_type)) {
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec return type mismatch", .span = spec_f.span };
            try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` return type does not match `spec fn`", chain);
            return;
        }
        // Generic parameter constraint check.
        if ((spec_f.generic_param == null) != (impl_f.generic_param == null)) {
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec generic parameter mismatch", .span = spec_f.span };
            try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` generic parameters do not match `spec fn`", chain);
            return;
        }
        if (spec_f.generic_param) |sg| {
            const ig = impl_f.generic_param.?;
            if (!std.mem.eql(u8, sg.iface_name, ig.iface_name)) {
                const chain = try self.allocator.alloc(diag.ConflictNode, 1);
                chain[0] = .{ .decl_id = spec_f.name, .reason = "spec generic constraint mismatch", .span = spec_f.span };
                try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` generic interface bound does not match `spec fn`", chain);
                return;
            }
        }
        // Capability subset check: impl_caps must be subset of spec_caps.
        if (!is.caps.isSubsetOf(ss.caps)) {
            const missing = is.caps.missingFrom(ss.caps);
            var mbuf = std.ArrayList(u8).init(self.allocator);
            try missing.formatCanonical(mbuf.writer());
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec does not grant this capability", .span = spec_f.span };
            const msg = try std.fmt.allocPrint(self.allocator, "`impl fn` declares capability `{s}` not allowed by `spec fn`", .{mbuf.items});
            try self.addDiag(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, msg, chain);
            return;
        }
    }


    fn checkFnContracts(self: *Sema, f: *const ast.FnDecl) !void {
        if (f.contracts.len == 0) return;
        const tp_env = try self.buildTypeParamEnv(f.name, f.generic_params);
        const sig_id = (if (f.is_spec) self.spec_sigs.get(f.name) else self.impl_sigs.get(f.name)) orelse return;
        const fsig = self.pool.get(sig_id).fn_sig;

        var locals = std.StringHashMap(LocalBinding).init(self.allocator);
        for (f.params, fsig.params) |p, pt| {
            try locals.put(p.name, .{
                .name = p.name,
                .ty = pt.ty,
                .is_mutable = (p.mode == .inout),
                .pass_mode = p.mode,
                .is_second_class = self.pool.containsSecondClassRef(pt.ty) or p.mode == .inout,
                .span = p.span,
            });
        }
        for (f.contracts) |c| {
            var ctx = BodyCtx{
                .sema = self,
                .fn_decl = f,
                .fn_caps = types.CapSet.pure, // Contracts must be pure!
                .fn_ret_ty = fsig.ret,
                .locals = &locals,
                .tp_env = tp_env,
                .in_unsafe = false,
                .in_contract = true,
                .allow_result = (c.kind == .ensures),
                .allow_old = (c.kind == .ensures),
            };
            const cty = try ctx.checkExpr(c.expr, types.bool_ty);
            if (cty != types.invalid and cty != types.bool_ty) {
                try self.addDiag(f.name, "E_TYPE_MISMATCH", c.span, "contract clause expression must have type `bool`", &.{});
            }
        }
    }

    fn checkFnCapsAndBody(self: *Sema, f: *const ast.FnDecl) !void {
        const tp_env = try self.buildTypeParamEnv(f.name, f.generic_params);
        const sig_id = self.impl_sigs.get(f.name) orelse return;
        const fsig = self.pool.get(sig_id).fn_sig;

        var locals = std.StringHashMap(LocalBinding).init(self.allocator);
        for (f.params, fsig.params) |p, pt| {
            try locals.put(p.name, .{
                .name = p.name,
                .ty = pt.ty,
                .is_mutable = (p.mode == .inout),
                .pass_mode = p.mode,
                .is_second_class = self.pool.containsSecondClassRef(pt.ty) or p.mode == .inout,
                .span = p.span,
            });
        }

        var ctx = BodyCtx{
            .sema = self,
            .fn_decl = f,
            .fn_caps = fsig.caps,
            .fn_ret_ty = fsig.ret,
            .locals = &locals,
            .tp_env = tp_env,
            .in_unsafe = false,
            .in_contract = false,
            .allow_result = false,
            .allow_old = false,
        };
        try ctx.checkBlock(f.body);
    }

    const BodyCtx = struct {
        sema: *Sema,
        fn_decl: *const ast.FnDecl,
        fn_caps: types.CapSet,
        fn_ret_ty: types.TypeId,
        locals: *std.StringHashMap(LocalBinding),
        tp_env: std.StringHashMap(types.TypeId),
        in_unsafe: bool,
        in_contract: bool,
        allow_result: bool,
        allow_old: bool,

        fn typeName(self: *BodyCtx, id: types.TypeId) ![]const u8 {
            var buf = std.ArrayList(u8).init(self.sema.allocator);
            try self.sema.pool.formatCanonical(id, buf.writer());
            return try buf.toOwnedSlice();
        }

        fn checkBlock(self: *BodyCtx, stmts: []const *ast.Stmt) anyerror!void {
            for (stmts) |s| {
                try self.checkStmt(s);
            }
        }


        fn checkMatchArms(self: *BodyCtx, subj_ty: types.TypeId, arms: []const ast.MatchArm, sp: diag.Span, expected: ?types.TypeId) anyerror!types.TypeId {
            var has_wildcard = false;
            var has_true = false;
            var has_false = false;
            var seen_variants = std.StringHashMap(void).init(self.sema.allocator);
            var seen_ints = std.AutoHashMap(i128, void).init(self.sema.allocator);
            var res_ty: types.TypeId = expected orelse types.void_ty;
            var first_arm_ty: ?types.TypeId = null;

            for (arms) |arm| {
                if (has_wildcard) {
                    try self.sema.addDiag(self.fn_decl.name, "E_UNREACHABLE_MATCH_ARM", arm.span, "match arm is unreachable after wildcard `_`", &.{});
                    continue;
                }
                switch (arm.pattern.kind) {
                    .wildcard => has_wildcard = true,
                    .bool_lit => {
                        if (arm.pattern.bool_val) {
                            if (has_true) try self.sema.addDiag(self.fn_decl.name, "E_UNREACHABLE_MATCH_ARM", arm.span, "duplicate `true` match arm", &.{});
                            has_true = true;
                        } else {
                            if (has_false) try self.sema.addDiag(self.fn_decl.name, "E_UNREACHABLE_MATCH_ARM", arm.span, "duplicate `false` match arm", &.{});
                            has_false = true;
                        }
                    },
                    .int_lit => {
                        if (seen_ints.contains(arm.pattern.int_val)) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNREACHABLE_MATCH_ARM", arm.span, "duplicate integer match arm", &.{});
                        } else {
                            try seen_ints.put(arm.pattern.int_val, {});
                        }
                    },
                    .variant => {
                        if (seen_variants.contains(arm.pattern.variant_name)) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNREACHABLE_MATCH_ARM", arm.span, "duplicate variant match arm", &.{});
                        } else {
                            try seen_variants.put(arm.pattern.variant_name, {});
                        }
                    },
                }
                var child_locals = try self.locals.clone();
                if (arm.pattern.binding_name) |bn| {
                    var bind_ty: types.TypeId = types.i64_ty;
                    if (subj_ty != types.invalid and self.sema.pool.get(subj_ty) == .enum_type and arm.pattern.kind == .variant) {
                        for (self.sema.pool.get(subj_ty).enum_type.variants) |vt| {
                            if (std.mem.eql(u8, vt.name, arm.pattern.variant_name)) {
                                if (vt.payload) |pt| bind_ty = pt;
                                break;
                            }
                        }
                    }
                    const is_sc = self.sema.pool.containsSecondClassRef(bind_ty);
                    try child_locals.put(bn, .{ .name = bn, .ty = bind_ty, .is_mutable = false, .pass_mode = .value, .is_second_class = is_sc, .span = arm.span });
                }
                var child = self.*;
                child.locals = &child_locals;
                if (arm.body_expr) |be| {
                    const bt = try child.checkExpr(be, expected);
                    if (first_arm_ty == null and bt != types.invalid) {
                        first_arm_ty = bt;
                        res_ty = bt;
                    }
                } else if (arm.body_stmts.len > 0) {
                    try child.checkBlock(arm.body_stmts);
                }
            }

            if (!has_wildcard) {
                if (subj_ty != types.invalid and subj_ty == types.bool_ty) {
                    if (!has_true or !has_false) {
                        try self.sema.addDiag(self.fn_decl.name, "E_NON_EXHAUSTIVE_MATCH", sp, "non-exhaustive match on `bool` (missing `true`/`false` or `_`)", &.{});
                    }
                } else if (subj_ty != types.invalid and self.sema.pool.get(subj_ty) == .int_type and seen_variants.count() == 0 and seen_ints.count() > 0) {
                    try self.sema.addDiag(self.fn_decl.name, "E_NON_EXHAUSTIVE_MATCH", sp, "non-exhaustive match on integer type (add `_` wildcard arm)", &.{});
                }
                if (seen_variants.count() > 0) {
                    var eit = self.sema.enum_map.iterator();
                    while (eit.next()) |ee| {
                        const ed = ee.value_ptr.*;
                        var matches_enum = true;
                        var vit = seen_variants.keyIterator();
                        while (vit.next()) |vn| {
                            var found = false;
                            for (ed.variants) |ev| {
                                if (std.mem.eql(u8, ev.name, vn.*)) {
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) {
                                matches_enum = false;
                                break;
                            }
                        }
                        if (matches_enum) {
                            for (ed.variants) |ev| {
                                if (!seen_variants.contains(ev.name)) {
                                    const msg = try std.fmt.allocPrint(self.sema.allocator, "non-exhaustive match on enum `{s}`: missing variant `.{s}`", .{ ed.name, ev.name });
                                    try self.sema.addDiag(self.fn_decl.name, "E_NON_EXHAUSTIVE_MATCH", sp, msg, &.{});
                                }
                            }
                            break;
                        }
                    }
                }
            }
            return res_ty;
        }

        fn exprMentionsIdent(e: *const ast.Expr, name: []const u8) bool {
            return switch (e.*) {
                .ident => |id| std.mem.eql(u8, id.name, name),
                .binary => |b| exprMentionsIdent(b.left, name) or exprMentionsIdent(b.right, name),
                .unary => |u| exprMentionsIdent(u.operand, name),
                .field => |f| exprMentionsIdent(f.object, name),
                .index => |ix| exprMentionsIdent(ix.object, name) or exprMentionsIdent(ix.idx, name),
                .slice_expr => |se| exprMentionsIdent(se.object, name) or exprMentionsIdent(se.start, name) or exprMentionsIdent(se.end, name),
                .call => |c| blk: {
                    for (c.args) |a| {
                        if (exprMentionsIdent(a, name)) break :blk true;
                    }
                    break :blk false;
                },
                else => false,
            };
        }

        fn stmtsMentionIdent(stmts: []const *ast.Stmt, name: []const u8) ?diag.Span {
            for (stmts) |st| {
                switch (st.*) {
                    .expr_stmt => |es| if (exprMentionsIdent(es.expr, name)) return es.span,
                    .assign_stmt => |a| if (exprMentionsIdent(a.target, name) or exprMentionsIdent(a.value, name)) return a.span,
                    .let_stmt => |ls| if (exprMentionsIdent(ls.value, name)) return ls.span,
                    .var_stmt => |vs| if (exprMentionsIdent(vs.value, name)) return vs.span,
                    .return_stmt => |rs| if (rs.value) |rv| {
                        if (exprMentionsIdent(rv, name)) return rs.span;
                    },
                    .if_stmt => |ifs| {
                        if (exprMentionsIdent(ifs.cond, name)) return ifs.span;
                        if (stmtsMentionIdent(ifs.then_block, name)) |sp| return sp;
                        if (stmtsMentionIdent(ifs.else_block, name)) |sp| return sp;
                    },
                    .while_stmt => |ws| {
                        if (exprMentionsIdent(ws.cond, name)) return ws.span;
                        if (stmtsMentionIdent(ws.body, name)) |sp| return sp;
                    },
                    .block_stmt => |bs| if (stmtsMentionIdent(bs.stmts, name)) |sp| return sp,
                    .with_stmt => |ws| {
                        if (exprMentionsIdent(ws.call, name)) return ws.span;
                        if (stmtsMentionIdent(ws.body, name)) |sp| return sp;
                    },
                    else => {},
                }
            }
            return null;
        }

        fn checkStmt(self: *BodyCtx, s: *const ast.Stmt) anyerror!void {
            switch (s.*) {
                .let_stmt => |ls| {
                    const expected: ?types.TypeId = if (ls.type_expr) |te|
                        try self.sema.resolveTypeExpr(te, self.fn_decl.name, &self.tp_env)
                    else
                        null;
                    const val_ty = try self.checkExpr(ls.value, expected);
                    var bind_ty = expected orelse val_ty;
                    if (bind_ty == types.untyped_int_ty) bind_ty = types.i64_ty;
                    if (bind_ty == types.untyped_float_ty) bind_ty = types.f64_ty;
                    if (bind_ty != types.invalid and self.sema.pool.get(bind_ty) == .arena) {
                        const elem = self.sema.pool.get(bind_ty).arena.elem;
                        if (self.sema.pool.containsSecondClassRef(elem)) {
                            try self.sema.addDiag(self.fn_decl.name, "E_REF_ESCAPE_FIELD", ls.span, "`Arena(T)` element type cannot contain second-class references", &.{});
                        }
                    }
                    if (std.mem.startsWith(u8, ls.name, "__jig_seq_") and bind_ty != types.invalid and self.sema.pool.get(bind_ty) != .slice) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ls.span, "`for` loop operand must be a slice", &.{});
                        bind_ty = types.invalid;
                    }
                    try self.sema.local_types.put(s, bind_ty);
                    try self.locals.put(ls.name, .{
                        .name = ls.name,
                        .ty = bind_ty,
                        .is_mutable = false,
                        .pass_mode = .value,
                        .is_second_class = self.sema.pool.containsSecondClassRef(bind_ty) or
                            (ls.value.* == .ident and if (self.locals.get(ls.value.ident.name)) |lb| lb.is_second_class else false),
                        .span = ls.span,
                    });
                },
                .var_stmt => |vs| {
                    const expected: ?types.TypeId = if (vs.type_expr) |te|
                        try self.sema.resolveTypeExpr(te, self.fn_decl.name, &self.tp_env)
                    else
                        null;
                    const val_ty = try self.checkExpr(vs.value, expected);
                    var bind_ty = expected orelse val_ty;
                    if (bind_ty == types.untyped_int_ty) bind_ty = types.i64_ty;
                    if (bind_ty == types.untyped_float_ty) bind_ty = types.f64_ty;
                    if (bind_ty != types.invalid and self.sema.pool.get(bind_ty) == .arena) {
                        const elem = self.sema.pool.get(bind_ty).arena.elem;
                        if (self.sema.pool.containsSecondClassRef(elem)) {
                            try self.sema.addDiag(self.fn_decl.name, "E_REF_ESCAPE_FIELD", vs.span, "`Arena(T)` element type cannot contain second-class references", &.{});
                        }
                    }
                    try self.sema.local_types.put(s, bind_ty);
                    try self.locals.put(vs.name, .{
                        .name = vs.name,
                        .ty = bind_ty,
                        .is_mutable = true,
                        .pass_mode = .value,
                        .is_second_class = self.sema.pool.containsSecondClassRef(bind_ty) or
                            (vs.value.* == .ident and if (self.locals.get(vs.value.ident.name)) |lb| lb.is_second_class else false),
                        .span = vs.span,
                    });
                },
                .assign_stmt => |as| {
                    const tgt_ty = try self.checkAssignTarget(as.target, as.span);
                    const val_ty = try self.checkExpr(as.value, if (tgt_ty == types.invalid) null else tgt_ty);
                    if (tgt_ty != types.invalid and val_ty != types.invalid and !self.sema.pool.canImplicitlyCoerce(val_ty, tgt_ty)) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "type mismatch in assignment: expected `{s}`, found `{s}`", .{ try self.typeName(tgt_ty), try self.typeName(val_ty) });
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", as.value.span(), msg, &.{});
                    }
                    // Preserve shallow field-escape check for M10 compatibility (full CFG check added in M11 borrow_check.zig).
                    if (as.target.* == .field and as.value.* == .ident) {
                        if (self.locals.get(as.value.ident.name)) |vb| {
                            if (vb.is_second_class) {
                                try self.sema.addDiag(
                                    self.fn_decl.name,
                                    "E_REF_ESCAPE_FIELD",
                                    as.value.span(),
                                    "second-class reference/slice cannot escape into struct field; use `Arena(T)`/`Handle(T)`",
                                    &.{},
                                );
                            }
                        }
                    }
                },
                .if_stmt => |ifs| {
                    const cty = try self.checkExpr(ifs.cond, types.bool_ty);
                    if (cty != types.invalid and cty != types.bool_ty) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ifs.cond.span(), "`if` condition must have type `bool`", &.{});
                    }
                    try self.checkBlock(ifs.then_block);
                    try self.checkBlock(ifs.else_block);
                },
                .while_stmt => |ws| {
                    const cty = try self.checkExpr(ws.cond, types.bool_ty);
                    if (cty != types.invalid and cty != types.bool_ty) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ws.cond.span(), "`while` condition must have type `bool`", &.{});
                    }
                    for (ws.invariants) |inv| {
                        const prev_c = self.in_contract;
                        const prev_old = self.allow_old;
                        self.in_contract = true;
                        self.allow_old = true;
                        const ity = try self.checkExpr(inv.expr, types.bool_ty);
                        self.in_contract = prev_c;
                        self.allow_old = prev_old;
                        if (ity != types.invalid and ity != types.bool_ty) {
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", inv.span, "loop `invariant` must have type `bool`", &.{});
                        }
                    }
                    try self.checkBlock(ws.body);
                },
                .return_stmt => |rs| {
                    if (rs.value) |v| {
                        const ret_info = self.sema.pool.get(self.fn_ret_ty);
                        const expected = if (v.* == .error_val and ret_info == .error_union)
                            self.fn_ret_ty
                        else
                            self.fn_ret_ty;
                        const vty = try self.checkExpr(v, expected);
                        if (vty != types.invalid and self.fn_ret_ty != types.invalid and !self.sema.pool.canImplicitlyCoerce(vty, self.fn_ret_ty)) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "return type mismatch: expected `{s}`, found `{s}`", .{ try self.typeName(self.fn_ret_ty), try self.typeName(vty) });
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", v.span(), msg, &.{});
                        }
                        if (v.* == .ident and self.fn_decl.borrows_param == null) {
                            if (self.locals.get(v.ident.name)) |lb| {
                                if (lb.is_second_class) {
                                    try self.sema.addDiag(
                                        self.fn_decl.name,
                                        "E_REF_ESCAPE_RETURN",
                                        v.span(),
                                        "second-class reference/slice cannot escape via return value; use `Arena(T)`/`Handle(T)`",
                                        &.{},
                                    );
                                }
                            }
                        }
                    } else {
                        const ret_info = self.sema.pool.get(self.fn_ret_ty);
                        const ok_void = self.fn_ret_ty == types.void_ty or
                            (ret_info == .error_union and ret_info.error_union.payload == types.void_ty);
                        if (!ok_void and self.fn_ret_ty != types.invalid) {
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", rs.span, "non-void function must return a value", &.{});
                        }
                    }
                },
                .break_stmt, .continue_stmt => {},
                .block_stmt => |bs| {
                    var child_locals = try self.locals.clone();
                    var child = self.*;
                    child.locals = &child_locals;
                    try child.checkBlock(bs.stmts);
                },
                .yield_stmt => |ys| {
                    _ = try self.checkExpr(ys.value, null);
                },
                .with_stmt => |ws| {
                    const call_ty = try self.checkExpr(ws.call, null);
                    if (ws.is_inout and ws.call.* == .call and ws.call.call.args.len > 0) {
                        if (rootIdentName(ws.call.call.args[0])) |src_name| {
                            if (stmtsMentionIdent(ws.body, src_name)) |use_span| {
                                const msg = try std.fmt.allocPrint(
                                    self.sema.allocator,
                                    "cannot access `{s}` while exclusively borrowed by `with (inout {s} = ...)`",
                                    .{ src_name, ws.binding },
                                );
                                try self.sema.addDiag(self.fn_decl.name, "E_MUT_ALIAS", use_span, msg, &.{});
                            }
                        }
                    }
                    var child_locals = try self.locals.clone();
                    try child_locals.put(ws.binding, .{ .name = ws.binding, .ty = call_ty, .is_mutable = ws.is_inout, .pass_mode = if (ws.is_inout) .inout else .in, .is_second_class = true, .span = ws.span });
                    var child = self.*;
                    child.locals = &child_locals;
                    try child.checkBlock(ws.body);
                },
                .defer_stmt => |ds| {
                    var child_locals = try self.locals.clone();
                    var child = self.*;
                    child.locals = &child_locals;
                    try child.checkBlock(ds.body);
                },
                .errdefer_stmt => |es| {
                    var child_locals = try self.locals.clone();
                    var child = self.*;
                    child.locals = &child_locals;
                    try child.checkBlock(es.body);
                },
                .asm_stmt => |as| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", as.span, "inline `asm` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", as.span, "inline `asm` requires an explicit `unsafe { ... }` block", &.{});
                    }
                },
                .match_stmt => |ms| {
                    const subj_ty = try self.checkExpr(ms.subject, null);
                    _ = try self.checkMatchArms(subj_ty, ms.arms, ms.span, null);
                },
                .unsafe_block => |ub| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(
                            self.fn_decl.name,
                            "E_UNSAFE_FORBIDDEN",
                            ub.span,
                            "`unsafe { ... }` block is rejected under `--forbid-unsafe`",
                            &.{},
                        );
                    }
                    const prev = self.in_unsafe;
                    self.in_unsafe = true;
                    try self.checkBlock(ub.body);
                    self.in_unsafe = prev;
                },
                .assert_stmt => |a| {
                    const aty = try self.checkExpr(a.cond, types.bool_ty);
                    if (aty != types.invalid and aty != types.bool_ty) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", a.span, "`assert` condition must have type `bool`", &.{});
                    }
                },
                .expr_stmt => |es| {
                    _ = try self.checkExpr(es.expr, null);
                },
            }
        }

        fn checkAssignTarget(self: *BodyCtx, target: *const ast.Expr, stmt_span: diag.Span) anyerror!types.TypeId {
            switch (target.*) {
                .ident => |id| {
                    const lb = self.locals.get(id.name) orelse {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "undefined identifier `{s}`", .{id.name});
                        try self.sema.addDiag(self.fn_decl.name, "E_UNKNOWN_DECL", id.span, msg, &.{});
                        return types.invalid;
                    };
                    if (!lb.is_mutable) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "cannot assign to immutable binding `{s}`", .{id.name});
                        try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", id.span, msg, &.{});
                    }
                    try self.sema.expr_types.put(target, lb.ty);
                    return lb.ty;
                },
                .field => |f| {
                    const obj_ty = try self.checkExpr(f.object, null);
                    // Root mutability check: assigning to a field requires root to be `var` or `inout` param.
                    if (rootIdentName(f.object)) |rname| {
                        if (self.locals.get(rname)) |lb| {
                            if (!lb.is_mutable and lb.pass_mode != .inout) {
                                const msg = try std.fmt.allocPrint(self.sema.allocator, "cannot mutate field `{s}` of immutable binding `{s}`", .{ f.name, rname });
                                try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", f.span, msg, &.{});
                            }
                        }
                    }
                    return try self.resolveFieldType(obj_ty, f.name, f.span, target);
                },
                .index => |ix| {
                    const obj_ty = try self.checkExpr(ix.object, null);
                    const idx_ty = try self.checkExpr(ix.idx, null);
                    if (idx_ty != types.invalid and idx_ty != types.untyped_int_ty and self.sema.pool.get(idx_ty) != .int_type) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ix.idx.span(), "index expression must have integer type", &.{});
                    }
                    if (obj_ty == types.invalid) return types.invalid;
                    switch (self.sema.pool.get(obj_ty)) {
                        .slice => |sl| {
                            if (sl.is_const) {
                                try self.sema.addDiag(self.fn_decl.name, "E_CONST_SLICE_WRITE", stmt_span, "cannot write to element of `[]const T` slice", &.{});
                            }
                            try self.sema.expr_types.put(target, sl.elem);
                            return sl.elem;
                        },
                        .array => |ar| {
                            try self.sema.expr_types.put(target, ar.elem);
                            return ar.elem;
                        },
                        .raw_ptr => |rp| {
                            if (!self.in_unsafe) {
                                try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ix.span, "raw pointer indexing requires an explicit `unsafe { ... }` block", &.{});
                            }
                            if (rp.kind == .single) {
                                try self.sema.addDiag(self.fn_decl.name, "E_NOT_INDEXABLE", ix.span, "cannot index single-item raw pointer `*T`; use `[*]T` or `p.*`", &.{});
                                return types.invalid;
                            }
                            if (rp.is_const) {
                                try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", stmt_span, "cannot write through const raw pointer", &.{});
                            }
                            try self.sema.expr_types.put(target, rp.elem);
                            return rp.elem;
                        },
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_NOT_INDEXABLE", ix.span, "cannot index non-slice, non-array expression", &.{});
                            return types.invalid;
                        },
                    }
                },
                .deref => |dr| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", dr.span, "raw pointer dereference `p.*` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(dr.operand, null);
                    if (pty == types.invalid) return types.invalid;
                    switch (self.sema.pool.get(pty)) {
                        .raw_ptr => |rp| {
                            if (rp.elem == types.anyopaque_ty) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", dr.span, "cannot dereference `*anyopaque` without `@ptrCast`", &.{});
                                return types.invalid;
                            }
                            if (rp.is_const) {
                                try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", stmt_span, "cannot write through `*const` raw pointer", &.{});
                            }
                            try self.sema.expr_types.put(target, rp.elem);
                            return rp.elem;
                        },
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", dr.span, "`.*` dereference requires a raw pointer operand", &.{});
                            return types.invalid;
                        },
                    }
                },
                else => {
                    try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", stmt_span, "invalid assignment target", &.{});
                    return types.invalid;
                },
            }
        }

        fn resolveFieldType(self: *BodyCtx, obj_ty: types.TypeId, field_name: []const u8, span: diag.Span, expr: *const ast.Expr) anyerror!types.TypeId {
            if (obj_ty == types.invalid) return types.invalid;
            const info = self.sema.pool.get(obj_ty);
            switch (info) {
                .slice => |sl| {
                    if (std.mem.eql(u8, field_name, "len")) {
                        try self.sema.expr_types.put(expr, types.usize_ty);
                        return types.usize_ty;
                    }
                    if (std.mem.eql(u8, field_name, "ptr")) {
                        if (!self.in_unsafe) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", span, "accessing raw slice `.ptr` requires an explicit `unsafe { ... }` block", &.{});
                        }
                        if (self.sema.opts.forbid_unsafe) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", span, "raw slice `.ptr` is rejected under `--forbid-unsafe`", &.{});
                        }
                        const pty = try self.sema.pool.internRawPtr(.many, sl.is_const, sl.elem);
                        try self.sema.expr_types.put(expr, pty);
                        return pty;
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "slice has no field `{s}` (only `.len` or unsafe `.ptr` is available)", .{field_name});
                    try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", span, msg, &.{});
                    return types.invalid;
                },
                .array => {
                    if (std.mem.eql(u8, field_name, "len")) {
                        try self.sema.expr_types.put(expr, types.usize_ty);
                        return types.usize_ty;
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "array has no field `{s}` (only `.len` is available)", .{field_name});
                    try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", span, msg, &.{});
                    return types.invalid;
                },
                .struct_type => |st| {
                    if (st.layout_kind == .extern_union) {
                        if (self.sema.opts.forbid_unsafe) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", span, "reading `extern union` field is forbidden under `--forbid-unsafe`", &.{});
                        } else if (!self.in_unsafe) {
                            try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", span, "reading a field of an `extern union` requires an `unsafe { ... }` block", &.{});
                        }
                    }
                    for (st.fields) |fld| {
                        if (std.mem.eql(u8, fld.name, field_name)) {
                            try self.sema.expr_types.put(expr, fld.ty);
                            return fld.ty;
                        }
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "struct `{s}` has no field `{s}`", .{ st.name, field_name });
                    try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", span, msg, &.{});
                    return types.invalid;
                },
                .optional => |op| {
                    if (std.mem.eql(u8, field_name, "?")) {
                        try self.sema.expr_types.put(expr, op.inner);
                        return op.inner;
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "optional has no field `{s}` (use `.?` to unwrap)", .{field_name});
                    try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", span, msg, &.{});
                    return types.invalid;
                },
                else => {
                    if (std.mem.eql(u8, field_name, "?")) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "cannot unwrap non-optional type `{s}` with `.?`", .{try self.typeName(obj_ty)});
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", span, msg, &.{});
                        return types.invalid;
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "type `{s}` has no field `{s}`", .{ try self.typeName(obj_ty), field_name });
                    try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", span, msg, &.{});
                    return types.invalid;
                },
            }
        }

        fn checkIntLitAgainst(self: *BodyCtx, val: i128, target_ty: types.TypeId, span: diag.Span) !types.TypeId {
            const inner_ty = switch (self.sema.pool.get(target_ty)) {
                .optional => |o| o.inner,
                .error_union => |eu| eu.payload,
                else => target_ty,
            };
            switch (self.sema.pool.get(inner_ty)) {
                .int_type => |im| {
                    if (!im.fitsLiteral(val)) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "integer literal `{d}` overflows type `{s}`", .{ val, try self.typeName(inner_ty) });
                        try self.sema.addDiag(self.fn_decl.name, "E_INT_LITERAL_OVERFLOW", span, msg, &.{});
                        return types.invalid;
                    }
                    return inner_ty;
                },
                .float_type => {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "integer literal `{d}` cannot implicitly coerce to `{s}`; use a float literal or `@as`", .{ val, try self.typeName(inner_ty) });
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", span, msg, &.{});
                    return types.invalid;
                },
                .untyped_int => return types.untyped_int_ty,
                else => {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "type mismatch: expected `{s}`, found integer literal", .{try self.typeName(target_ty)});
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", span, msg, &.{});
                    return types.invalid;
                },
            }
        }

        fn checkExpr(self: *BodyCtx, e: *const ast.Expr, expected: ?types.TypeId) anyerror!types.TypeId {
            const ty = try self.checkExprInner(e, expected);
            if (ty != types.invalid) {
                try self.sema.expr_types.put(e, ty);
            }
            return ty;
        }

        fn checkExprInner(self: *BodyCtx, e: *const ast.Expr, expected: ?types.TypeId) anyerror!types.TypeId {
            switch (e.*) {
                .int_lit => |lit| {
                    if (expected) |exp| {
                        if (exp == types.invalid) return types.invalid;
                        return try self.checkIntLitAgainst(lit.value, exp, lit.span);
                    }
                    return types.untyped_int_ty;
                },
                .float_lit => |flt| {
                    if (expected) |exp| {
                        if (exp == types.invalid) return types.invalid;
                        const inner = switch (self.sema.pool.get(exp)) {
                            .optional => |o| o.inner,
                            .error_union => |eu| eu.payload,
                            else => exp,
                        };
                        if (self.sema.pool.get(inner) == .float_type) return inner;
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "type mismatch: expected `{s}`, found float literal", .{try self.typeName(exp)});
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", flt.span, msg, &.{});
                        return types.invalid;
                    }
                    return types.untyped_float_ty;
                },
                .string_lit => return types.str_ty,
                .bool_lit => return types.bool_ty,
                .null_lit => |nl| {
                    if (expected) |exp| {
                        if (self.sema.pool.get(exp) == .optional) return exp;
                    }
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", nl.span, "`null` requires an explicit optional type `?T`", &.{});
                    return types.invalid;
                },
                .result_ref => |rr| {
                    if (!self.allow_result) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", rr.span, "`result` is only valid inside `ensures` clauses", &.{});
                        return types.invalid;
                    }
                    return self.fn_ret_ty;
                },
                .old_expr => |o| {
                    if (!self.allow_old) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", o.span, "`old(...)` is only valid inside `ensures` clauses", &.{});
                        return types.invalid;
                    }
                    return try self.checkExpr(o.inner, expected);
                },
                .error_val => |ev| {
                    if (expected) |exp| {
                        if (self.sema.pool.get(exp) == .error_union) return exp;
                    }
                    if (self.sema.pool.get(self.fn_ret_ty) == .error_union) return self.fn_ret_ty;
                    try self.sema.addDiag(self.fn_decl.name, "E_TRY_OUTSIDE_ERROR_FN", ev.span, "`error.*` requires an error-union return type `!T`", &.{});
                    return types.invalid;
                },
                .ident => |id| {
                    if (self.locals.get(id.name)) |lb| {
                        if (expected) |exp| {
                            if (exp != types.invalid and lb.ty != types.invalid and !self.sema.pool.canImplicitlyCoerce(lb.ty, exp)) {
                                const msg = try std.fmt.allocPrint(self.sema.allocator, "type mismatch for `{s}`: expected `{s}`, found `{s}`", .{ id.name, try self.typeName(exp), try self.typeName(lb.ty) });
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", id.span, msg, &.{});
                                return types.invalid;
                            }
                        }
                        return lb.ty;
                    }
                    if (self.sema.const_types.get(id.name)) |cty| {
                        if (expected) |exp| {
                            if (exp != types.invalid and cty != types.invalid and !self.sema.pool.canImplicitlyCoerce(cty, exp)) {
                                const msg = try std.fmt.allocPrint(self.sema.allocator, "type mismatch for constant `{s}`: expected `{s}`, found `{s}`", .{ id.name, try self.typeName(exp), try self.typeName(cty) });
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", id.span, msg, &.{});
                                return types.invalid;
                            }
                        }
                        return cty;
                    }
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "undefined identifier `{s}`", .{id.name});
                    try self.sema.addDiag(self.fn_decl.name, "E_UNKNOWN_DECL", id.span, msg, &.{});
                    return types.invalid;
                },
                .as_expr => |a| {
                    const target_ty = try self.sema.resolveTypeExpr(a.target, self.fn_decl.name, &self.tp_env);
                    if (target_ty == types.invalid) return types.invalid;
                    const src_ty = try self.checkExpr(a.value, null);
                    if (src_ty == types.invalid) return types.invalid;
                    const ti = self.sema.pool.get(target_ty);
                    const si = self.sema.pool.get(src_ty);
                    const ok = (si == .int_type and ti == .int_type) or
                        (si == .float_type and ti == .float_type) or
                        (si == .int_type and ti == .float_type) or
                        (si == .float_type and ti == .int_type) or
                        (si == .untyped_int and ti == .int_type) or
                        (si == .untyped_float and ti == .float_type) or
                        (src_ty == target_ty);
                    if (!ok) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "invalid `@as` cast from `{s}` to `{s}`", .{ try self.typeName(src_ty), try self.typeName(target_ty) });
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", a.span, msg, &.{});
                        return types.invalid;
                    }
                    if (a.value.* == .int_lit and ti == .int_type) {
                        if (!ti.int_type.fitsLiteral(a.value.int_lit.value)) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "integer literal `{d}` overflows target type `{s}`", .{ a.value.int_lit.value, try self.typeName(target_ty) });
                            try self.sema.addDiag(self.fn_decl.name, "E_INT_LITERAL_OVERFLOW", a.span, msg, &.{});
                            return types.invalid;
                        }
                    }
                    return target_ty;
                },
                .unary => |u| {
                    switch (u.op) {
                        .not => {
                            const ot = try self.checkExpr(u.operand, types.bool_ty);
                            if (ot != types.invalid and ot != types.bool_ty) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", u.span, "logical `!` requires `bool` operand", &.{});
                                return types.invalid;
                            }
                            return types.bool_ty;
                        },
                        .neg => {
                            // Propagate expected type into negative literal `-128` -> `i8`!
                            if (u.operand.* == .int_lit) {
                                const neg_val = -u.operand.int_lit.value;
                                if (expected) |exp| {
                                    if (exp != types.invalid) {
                                        return try self.checkIntLitAgainst(neg_val, exp, u.span);
                                    }
                                }
                                try self.sema.expr_types.put(u.operand, types.untyped_int_ty);
                                return types.untyped_int_ty;
                            }
                            const ot = try self.checkExpr(u.operand, expected);
                            if (ot == types.invalid) return types.invalid;
                            const oi = self.sema.pool.get(ot);
                            if (oi != .int_type and oi != .float_type and oi != .untyped_int and oi != .untyped_float) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", u.span, "unary `-` requires numeric operand", &.{});
                                return types.invalid;
                            }
                            return ot;
                        },
                        .bit_not => {
                            const ot = try self.checkExpr(u.operand, expected);
                            if (ot == types.invalid) return types.invalid;
                            const oi = self.sema.pool.get(ot);
                            if (oi != .int_type and oi != .untyped_int) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", u.span, "unary `~` requires integer operand", &.{});
                                return types.invalid;
                            }
                            return ot;
                        },
                    }
                },
                .try_expr => |t| {
                    const op_ty = try self.checkExpr(t.operand, null);
                    if (op_ty == types.invalid) return types.invalid;
                    const op_info = self.sema.pool.get(op_ty);
                    if (op_info != .error_union) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TRY_ON_NON_ERROR", t.span, "`try` requires an error-union expression `!T`", &.{});
                        return types.invalid;
                    }
                    if (self.sema.pool.get(self.fn_ret_ty) != .error_union) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TRY_OUTSIDE_ERROR_FN", t.span, "`try` is only allowed inside functions returning `!T`", &.{});
                        return types.invalid;
                    }
                    return op_info.error_union.payload;
                },
                .binary => |b| return try self.checkBinary(b, expected),
                .field => |f| {
                    var obj_ty = try self.checkExpr(f.object, null);
                    if (self.in_contract and obj_ty != types.invalid and self.sema.pool.get(obj_ty) == .error_union) {
                        obj_ty = self.sema.pool.get(obj_ty).error_union.payload;
                    }
                    return try self.resolveFieldType(obj_ty, f.name, f.span, e);
                },
                .index => |ix| {
                    const obj_ty = try self.checkExpr(ix.object, null);
                    const idx_ty = try self.checkExpr(ix.idx, null);
                    if (idx_ty != types.invalid and idx_ty != types.untyped_int_ty and self.sema.pool.get(idx_ty) != .int_type) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ix.idx.span(), "index expression must have integer type", &.{});
                    }
                    if (obj_ty == types.invalid) return types.invalid;
                    return switch (self.sema.pool.get(obj_ty)) {
                        .slice => |sl| sl.elem,
                        .array => |ar| ar.elem,
                        .raw_ptr => |rp| blk_rp: {
                            if (!self.in_unsafe) {
                                try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ix.span, "raw pointer indexing requires an explicit `unsafe { ... }` block", &.{});
                            }
                            if (rp.kind == .single) {
                                try self.sema.addDiag(self.fn_decl.name, "E_NOT_INDEXABLE", ix.span, "cannot index single-item raw pointer `*T`; use `[*]T` or `p.*`", &.{});
                                break :blk_rp types.invalid;
                            }
                            if (rp.elem == types.anyopaque_ty) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ix.span, "cannot index `*anyopaque`", &.{});
                                break :blk_rp types.invalid;
                            }
                            break :blk_rp rp.elem;
                        },
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_NOT_INDEXABLE", ix.span, "cannot index non-slice, non-array expression", &.{});
                            return types.invalid;
                        },
                    };
                },
                .match_expr => |me| {
                    const subj_ty = try self.checkExpr(me.subject, null);
                    return try self.checkMatchArms(subj_ty, me.arms, me.span, expected);
                },
                .catch_expr => |ce| {
                    const op_ty = try self.checkExpr(ce.operand, null);
                    const payload_ty: types.TypeId = if (op_ty != types.invalid and self.sema.pool.get(op_ty) == .error_union)
                        self.sema.pool.get(op_ty).error_union.payload
                    else
                        expected orelse types.invalid;
                    if (ce.fallback_expr) |fe| {
                        const ft = try self.checkExpr(fe, if (payload_ty != types.invalid) payload_ty else expected);
                        return if (payload_ty != types.invalid) payload_ty else ft;
                    } else {
                        var child_locals = try self.locals.clone();
                        if (ce.err_binding) |eb| {
                            try child_locals.put(eb, .{ .name = eb, .ty = types.i64_ty, .is_mutable = false, .pass_mode = .value, .is_second_class = false, .span = ce.span });
                        }
                        var child = self.*;
                        child.locals = &child_locals;
                        try child.checkBlock(ce.fallback_stmts);
                        return payload_ty;
                    }
                },
                .array_lit => |al| {
                    var elem_ty: types.TypeId = if (expected) |ex| (if (self.sema.pool.get(ex) == .array) self.sema.pool.get(ex).array.elem else types.invalid) else types.invalid;
                    for (al.elems) |el| {
                        const et = try self.checkExpr(el, if (elem_ty != types.invalid) elem_ty else null);
                        if (elem_ty == types.invalid and et != types.invalid) elem_ty = et;
                    }
                    if (elem_ty == types.invalid or elem_ty == types.untyped_int_ty) elem_ty = types.i64_ty;
                    return try self.sema.pool.internArray(elem_ty, al.repeat_count orelse al.elems.len);
                },
                .cfg_expr => return types.bool_ty,
                .embed_file_expr => return try self.sema.pool.internSlice(types.u8_ty, false),
                .addr_of => |ao| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ao.span, "taking raw address `&place` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", ao.span, "raw address-of `&place` is rejected under `--forbid-unsafe`", &.{});
                    }
                    const op_ty = try self.checkExpr(ao.operand, null);
                    if (op_ty == types.invalid) return types.invalid;
                    var is_const = true;
                    if (rootIdentName(ao.operand)) |rname| {
                        if (self.locals.get(rname)) |lb| {
                            if (lb.is_mutable or lb.pass_mode == .inout) is_const = false;
                        }
                    }
                    if (ao.operand.* == .index) {
                        const base_ty = self.sema.expr_types.get(ao.operand.index.object) orelse types.invalid;
                        if (base_ty != types.invalid) {
                            switch (self.sema.pool.get(base_ty)) {
                                .slice => |sl| is_const = sl.is_const,
                                .raw_ptr => |rp| is_const = rp.is_const,
                                else => {},
                            }
                        }
                    }
                    return try self.sema.pool.internRawPtr(.single, is_const, op_ty);
                },
                .deref => |dr| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", dr.span, "raw pointer dereference `p.*` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", dr.span, "raw pointer dereference `p.*` is rejected under `--forbid-unsafe`", &.{});
                    }
                    const pty = try self.checkExpr(dr.operand, null);
                    if (pty == types.invalid) return types.invalid;
                    switch (self.sema.pool.get(pty)) {
                        .raw_ptr => |rp| {
                            if (rp.elem == types.anyopaque_ty) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", dr.span, "cannot dereference `*anyopaque` without `@ptrCast`", &.{});
                                return types.invalid;
                            }
                            return rp.elem;
                        },
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", dr.span, "`.*` dereference requires a raw pointer operand", &.{});
                            return types.invalid;
                        },
                    }
                },
                .ptr_cast => |pc| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", pc.span, "`@ptrCast` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const dst_ty = try self.sema.resolveTypeExpr(pc.target, self.fn_decl.name, &self.tp_env);
                    const src_ty = try self.checkExpr(pc.value, null);
                    if (dst_ty == types.invalid or src_ty == types.invalid) return types.invalid;
                    if (self.sema.pool.get(dst_ty) != .raw_ptr or self.sema.pool.get(src_ty) != .raw_ptr) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", pc.span, "`@ptrCast` requires both target and operand to be raw pointer types", &.{});
                        return types.invalid;
                    }
                    return dst_ty;
                },
                .int_from_ptr => |ip| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ip.span, "`@intFromPtr` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const src_ty = try self.checkExpr(ip.value, null);
                    if (src_ty == types.invalid) return types.invalid;
                    if (self.sema.pool.get(src_ty) != .raw_ptr) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", ip.span, "`@intFromPtr` requires a raw pointer operand", &.{});
                        return types.invalid;
                    }
                    return types.usize_ty;
                },
                .ptr_from_int => |pi| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", pi.span, "`@ptrFromInt` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const dst_ty = try self.sema.resolveTypeExpr(pi.target, self.fn_decl.name, &self.tp_env);
                    const src_ty = try self.checkExpr(pi.value, types.usize_ty);
                    if (dst_ty == types.invalid or src_ty == types.invalid) return types.invalid;
                    if (self.sema.pool.get(dst_ty) != .raw_ptr) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", pi.span, "`@ptrFromInt` target must be a raw pointer type", &.{});
                        return types.invalid;
                    }
                    if (src_ty != types.untyped_int_ty and self.sema.pool.get(src_ty) != .int_type) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", pi.span, "`@ptrFromInt` address operand must be an integer", &.{});
                        return types.invalid;
                    }
                    return dst_ty;
                },
                .slice_from_raw_parts => |sf| {
                    if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", sf.span, "`@sliceFromRawParts` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(sf.ptr, null);
                    const lty = try self.checkExpr(sf.len, types.usize_ty);
                    if (pty == types.invalid or lty == types.invalid) return types.invalid;
                    if (lty != types.untyped_int_ty and self.sema.pool.get(lty) != .int_type) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", sf.len.span(), "`@sliceFromRawParts` length must be an integer", &.{});
                        return types.invalid;
                    }
                    switch (self.sema.pool.get(pty)) {
                        .raw_ptr => |rp| {
                            if (rp.elem == types.anyopaque_ty) {
                                try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", sf.ptr.span(), "`@sliceFromRawParts` cannot construct slice from `*anyopaque`", &.{});
                                return types.invalid;
                            }
                            return try self.sema.pool.internSlice(rp.elem, rp.is_const);
                        },
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", sf.ptr.span(), "`@sliceFromRawParts` first argument must be a raw pointer", &.{});
                            return types.invalid;
                        },
                    }
                },
                .size_of_expr => |so| {
                    _ = try self.sema.resolveTypeExpr(so.target, self.fn_decl.name, &self.tp_env);
                    return types.usize_ty;
                },
                .align_of_expr => |ao| {
                    _ = try self.sema.resolveTypeExpr(ao.target, self.fn_decl.name, &self.tp_env);
                    return types.usize_ty;
                },
                .offset_of_expr => |oo| {
                    const tty = try self.sema.resolveTypeExpr(oo.target, self.fn_decl.name, &self.tp_env);
                    if (tty != types.invalid) {
                        if (self.sema.pool.computeFieldOffset(tty, oo.field_name) == null) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "`@offsetOf`: type `{s}` has no field `{s}`", .{ try self.typeName(tty), oo.field_name });
                            try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", oo.span, msg, &.{});
                        }
                    }
                    return types.usize_ty;
                },
                .volatile_load => |vl| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", vl.span, "`@volatileLoad` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", vl.span, "`@volatileLoad` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(vl.ptr, null);
                    if (pty == types.invalid) return types.invalid;
                    if (self.sema.pool.get(pty) != .raw_ptr or self.sema.pool.get(pty).raw_ptr.elem == types.anyopaque_ty) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", vl.ptr.span(), "`@volatileLoad` requires a typed raw pointer (`*T` or `*const T`)", &.{});
                        return types.invalid;
                    }
                    return self.sema.pool.get(pty).raw_ptr.elem;
                },
                .volatile_store => |vs| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", vs.span, "`@volatileStore` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", vs.span, "`@volatileStore` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(vs.ptr, null);
                    if (pty == types.invalid) {
                        _ = try self.checkExpr(vs.value, null);
                        return types.void_ty;
                    }
                    if (self.sema.pool.get(pty) != .raw_ptr or self.sema.pool.get(pty).raw_ptr.elem == types.anyopaque_ty) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", vs.ptr.span(), "`@volatileStore` requires a mutable typed raw pointer (`*T`)", &.{});
                        _ = try self.checkExpr(vs.value, null);
                        return types.void_ty;
                    }
                    const rp = self.sema.pool.get(pty).raw_ptr;
                    if (rp.is_const) {
                        try self.sema.addDiag(self.fn_decl.name, "E_IMMUTABLE_ASSIGN", vs.ptr.span(), "`@volatileStore` cannot write through a `*const` pointer", &.{});
                    }
                    const vty = try self.checkExpr(vs.value, rp.elem);
                    if (vty != types.invalid and !self.sema.pool.canImplicitlyCoerce(vty, rp.elem)) {
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", vs.value.span(), "`@volatileStore` value type does not match pointee type", &.{});
                    }
                    return types.void_ty;
                },
                .bit_cast => |bc| {
                    const dst_ty = try self.sema.resolveTypeExpr(bc.target, self.fn_decl.name, &self.tp_env);
                    const src_ty = try self.checkExpr(bc.value, null);
                    if (dst_ty == types.invalid or src_ty == types.invalid) return types.invalid;
                    const d_sz = self.sema.pool.computeLayout(dst_ty).size;
                    const s_sz = self.sema.pool.computeLayout(src_ty).size;
                    if (d_sz == 0 or d_sz != s_sz) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "`@bitCast` size mismatch: source is {d} bytes, target is {d} bytes", .{ s_sz, d_sz });
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", bc.span, msg, &.{});
                        return types.invalid;
                    }
                    return dst_ty;
                },
                .atomic_load => |al| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", al.span, "`@atomicLoad` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", al.span, "`@atomicLoad` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(al.ptr, null);
                    _ = try self.checkExpr(al.order, null);
                    if (pty != types.invalid and self.sema.pool.get(pty) == .raw_ptr) {
                        return self.sema.pool.get(pty).raw_ptr.elem;
                    }
                    return types.i64_ty;
                },
                .atomic_store => |as_| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", as_.span, "`@atomicStore` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", as_.span, "`@atomicStore` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    _ = try self.checkExpr(as_.ptr, null);
                    _ = try self.checkExpr(as_.value, null);
                    _ = try self.checkExpr(as_.order, null);
                    return types.void_ty;
                },
                .atomic_cas => |ac| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", ac.span, "`@atomicCas` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ac.span, "`@atomicCas` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    _ = try self.checkExpr(ac.ptr, null);
                    _ = try self.checkExpr(ac.expected, null);
                    _ = try self.checkExpr(ac.desired, null);
                    _ = try self.checkExpr(ac.ok_order, null);
                    _ = try self.checkExpr(ac.fail_order, null);
                    return types.bool_ty;
                },
                .atomic_rmw => |ar| {
                    if (self.sema.opts.forbid_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_FORBIDDEN", ar.span, "`@atomicRmw` is forbidden under `--forbid-unsafe`", &.{});
                    } else if (!self.in_unsafe) {
                        try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", ar.span, "`@atomicRmw` requires an explicit `unsafe { ... }` block", &.{});
                    }
                    const pty = try self.checkExpr(ar.ptr, null);
                    _ = try self.checkExpr(ar.op, null);
                    _ = try self.checkExpr(ar.value, null);
                    _ = try self.checkExpr(ar.order, null);
                    if (pty != types.invalid and self.sema.pool.get(pty) == .raw_ptr) {
                        return self.sema.pool.get(pty).raw_ptr.elem;
                    }
                    return types.i64_ty;
                },
                .fn_addr => |fa| {
                    if (!self.sema.impl_map.contains(fa.fn_name) and !self.sema.spec_map.contains(fa.fn_name)) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "unknown function `{s}` in `@fnAddr`", .{fa.fn_name});
                        try self.sema.addDiag(self.fn_decl.name, "E_UNKNOWN_DECL", fa.span, msg, &.{});
                    }
                    return types.u64_ty;
                },
                .bit_builtin => |bb| {
                    const op_exp: ?types.TypeId = if (bb.kind == .byte_swap) expected else null;
                    var op_ty = try self.checkExpr(bb.operand, op_exp);
                    if (op_ty == types.untyped_int_ty) {
                        op_ty = if (op_exp != null and self.sema.pool.get(op_exp.?) == .int_type and !self.sema.pool.get(op_exp.?).int_type.is_signed)
                            op_exp.?
                        else
                            types.u64_ty;
                        try self.sema.expr_types.put(bb.operand, op_ty);
                    }
                    if (op_ty == types.invalid) return types.invalid;
                    switch (self.sema.pool.get(op_ty)) {
                        .int_type => |im| {
                            if (im.is_signed) {
                                try self.sema.diags.add(self.fn_decl.name, "E_TYPE_MISMATCH", bb.span, "bit-manipulation builtin requires an unsigned integer operand", &.{}, "");
                                return types.invalid;
                            }
                            const bits = im.effectiveBits();
                            if (bb.kind == .byte_swap) {
                                if (bits != 16 and bits != 32 and bits != 64 and bits != 128) {
                                    try self.sema.diags.add(self.fn_decl.name, "E_TYPE_MISMATCH", bb.span, "@byteSwap requires u16, u32, u64, or u128 operand", &.{}, "");
                                    return types.invalid;
                                }
                                return op_ty;
                            } else {
                                return types.usize_ty;
                            }
                        },
                        else => {
                            try self.sema.diags.add(self.fn_decl.name, "E_TYPE_MISMATCH", bb.span, "bit-manipulation builtin requires an unsigned integer operand", &.{}, "");
                            return types.invalid;
                        },
                    }
                },
                .comptime_expr => |ce| {
                    if (ce.expr) |inner| {
                        return try self.checkExpr(inner, expected);
                    }
                    var child_locals = try self.locals.clone();
                    defer child_locals.deinit();
                    var child = self.*;
                    child.locals = &child_locals;
                    if (expected) |ex| child.fn_ret_ty = ex;
                    var inferred: types.TypeId = expected orelse types.void_ty;
                    for (ce.stmts) |st| {
                        try child.checkStmt(st);
                        if (st.* == .return_stmt) {
                            if (st.return_stmt.value) |rv| {
                                if (self.sema.expr_types.get(rv)) |rt| inferred = rt;
                            }
                        }
                    }
                    return inferred;
                },
                .variant_lit => |vl| {
                    var enum_ty: types.TypeId = types.invalid;
                    if (vl.enum_name) |enm| {
                        enum_ty = self.sema.enum_ids.get(enm) orelse types.invalid;
                    } else if (expected) |exp| {
                        if (exp != types.invalid) {
                            switch (self.sema.pool.get(exp)) {
                                .enum_type => enum_ty = exp,
                                .optional => |op| if (self.sema.pool.get(op.inner) == .enum_type) {
                                    enum_ty = op.inner;
                                },
                                .error_union => |eu| if (self.sema.pool.get(eu.payload) == .enum_type) {
                                    enum_ty = eu.payload;
                                },
                                else => {},
                            }
                        }
                    }
                    var payload_exp: ?types.TypeId = null;
                    if (enum_ty != types.invalid and self.sema.pool.get(enum_ty) == .enum_type) {
                        for (self.sema.pool.get(enum_ty).enum_type.variants) |vt| {
                            if (std.mem.eql(u8, vt.name, vl.variant_name)) {
                                payload_exp = vt.payload;
                                break;
                            }
                        }
                    }
                    if (vl.payload) |pl| _ = try self.checkExpr(pl, payload_exp);
                    return if (enum_ty != types.invalid) enum_ty else (expected orelse types.i64_ty);
                },
                .slice_expr => |se| {
                    const obj_ty = try self.checkExpr(se.object, null);
                    _ = try self.checkExpr(se.start, null);
                    _ = try self.checkExpr(se.end, null);
                    if (obj_ty == types.invalid) return types.invalid;
                    return switch (self.sema.pool.get(obj_ty)) {
                        .slice => |sl| try self.sema.pool.internSlice(sl.elem, sl.is_const),
                        .array => |ar| try self.sema.pool.internSlice(ar.elem, false),
                        else => {
                            try self.sema.addDiag(self.fn_decl.name, "E_NOT_INDEXABLE", se.span, "cannot slice non-slice, non-array expression", &.{});
                            return types.invalid;
                        },
                    };
                },
                .struct_init => |si| {
                    const sid = self.sema.struct_ids.get(si.type_name) orelse {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "unknown struct type `{s}`", .{si.type_name});
                        try self.sema.addDiag(self.fn_decl.name, "E_UNKNOWN_DECL", si.span, msg, &.{});
                        return types.invalid;
                    };
                    const st = self.sema.pool.get(sid).struct_type;
                    var provided = std.StringHashMap(void).init(self.sema.allocator);
                    defer provided.deinit();
                    for (si.fields) |fi| {
                        if (provided.contains(fi.name)) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "duplicate field `{s}` in initializer for `{s}`", .{ fi.name, si.type_name });
                            try self.sema.addDiag(self.fn_decl.name, "E_DUPLICATE_STRUCT_FIELD", fi.value.span(), msg, &.{});
                        } else {
                            try provided.put(fi.name, {});
                        }
                        var fty_opt: ?types.TypeId = null;
                        for (st.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fi.name)) {
                                fty_opt = sf.ty;
                                break;
                            }
                        }
                        const fty = fty_opt orelse {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "struct `{s}` has no field `{s}`", .{ si.type_name, fi.name });
                            try self.sema.addDiag(self.fn_decl.name, "E_FIELD_NOT_FOUND", fi.value.span(), msg, &.{});
                            _ = try self.checkExpr(fi.value, null);
                            continue;
                        };
                        const vty = try self.checkExpr(fi.value, fty);
                        if (vty != types.invalid and fty != types.invalid and !self.sema.pool.canImplicitlyCoerce(vty, fty)) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "field `{s}` type mismatch: expected `{s}`, found `{s}`", .{ fi.name, try self.typeName(fty), try self.typeName(vty) });
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", fi.value.span(), msg, &.{});
                        }
                        if (fi.value.* == .ident) {
                            if (self.locals.get(fi.value.ident.name)) |lb| {
                                if (lb.is_second_class) {
                                    try self.sema.addDiag(
                                        self.fn_decl.name,
                                        "E_REF_ESCAPE_FIELD",
                                        fi.value.span(),
                                        "second-class reference/slice cannot escape into struct field; use `Arena(T)`/`Handle(T)`",
                                        &.{},
                                    );
                                }
                            }
                        }
                    }
                    if (st.layout_kind == .extern_union) {
                        if (si.fields.len != 1) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "`extern union` `{s}` initializer must specify exactly 1 field", .{si.type_name});
                            try self.sema.addDiag(self.fn_decl.name, "E_MISSING_STRUCT_FIELD", si.span, msg, &.{});
                        }
                    } else {
                        for (st.fields) |sf| {
                            if (!provided.contains(sf.name)) {
                                const msg = try std.fmt.allocPrint(self.sema.allocator, "missing required field `{s}` in initializer for `{s}`", .{ sf.name, si.type_name });
                                try self.sema.addDiag(self.fn_decl.name, "E_MISSING_STRUCT_FIELD", si.span, msg, &.{});
                            }
                        }
                    }
                    return sid;
                },
                .call => |c| return try self.checkCallExpr(e, c, expected),
            }
        }

        fn checkBinary(self: *BodyCtx, b: anytype, expected: ?types.TypeId) anyerror!types.TypeId {
            _ = expected;
            // Logical operators: strictly bool.
            if (b.op == .and_op or b.op == .or_op) {
                const lt = try self.checkExpr(b.left, types.bool_ty);
                const rt = try self.checkExpr(b.right, types.bool_ty);
                if (lt != types.invalid and lt != types.bool_ty) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.left.span(), "logical operator requires `bool` operand", &.{});
                }
                if (rt != types.invalid and rt != types.bool_ty) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.right.span(), "logical operator requires `bool` operand", &.{});
                }
                return types.bool_ty;
            }

            // Synthesize both sides, propagating concrete int or peer algebraic type for == / !=.
            var lt: types.TypeId = types.invalid;
            var rt: types.TypeId = types.invalid;
            if ((b.op == .eq or b.op == .ne) and (b.left.* == .null_lit or b.left.* == .error_val or b.left.* == .variant_lit)) {
                rt = try self.checkExpr(b.right, null);
                lt = try self.checkExpr(b.left, if (rt != types.invalid) rt else null);
            } else {
                lt = try self.checkExpr(b.left, null);
                const r_exp: ?types.TypeId = if (lt != types.invalid and lt != types.untyped_int_ty and lt != types.untyped_float_ty) blk: {
                    if (self.sema.pool.get(lt) == .int_type) break :blk lt;
                    if (b.op == .eq or b.op == .ne) break :blk lt;
                    break :blk null;
                } else null;
                rt = try self.checkExpr(b.right, r_exp);
                if (lt == types.untyped_int_ty and rt != types.invalid and self.sema.pool.get(rt) == .int_type) {
                    lt = try self.checkExpr(b.left, rt);
                }
            }
            if (lt == types.invalid or rt == types.invalid) return types.invalid;

            // Raw pointer arithmetic on [*]T / [*:0]T inside unsafe { ... }
            if ((b.op == .add or b.op == .sub) and self.sema.pool.get(lt) == .raw_ptr) {
                const rp = self.sema.pool.get(lt).raw_ptr;
                if (!self.in_unsafe) {
                    try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", b.span, "raw pointer arithmetic requires an explicit `unsafe { ... }` block", &.{});
                }
                if (rp.kind == .single) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.span, "pointer arithmetic is only permitted on many-item pointers `[*]T` / `[*:0]T`", &.{});
                    return types.invalid;
                }
                if (rt != types.untyped_int_ty and self.sema.pool.get(rt) != .int_type) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.right.span(), "pointer arithmetic offset must have integer type", &.{});
                    return types.invalid;
                }
                if (rt == types.untyped_int_ty) {
                    try self.sema.expr_types.put(b.right, types.usize_ty);
                }
                return lt;
            }

            // Shifts: RHS must be integer; constant shift count must satisfy 0 <= n < LHS.effectiveBits().
            if (b.op == .shl or b.op == .shr) {
                const li = self.sema.pool.get(lt);
                const ri = self.sema.pool.get(rt);
                if (li != .int_type and li != .untyped_int) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.left.span(), "shift LHS must have integer type", &.{});
                    return types.invalid;
                }
                if (ri != .int_type and ri != .untyped_int) {
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.right.span(), "shift count must have integer type", &.{});
                    return types.invalid;
                }
                const lhs_bits: i128 = if (li == .int_type) li.int_type.effectiveBits() else 64;
                if (b.right.* == .int_lit) {
                    const s_val = b.right.int_lit.value;
                    if (s_val < 0 or s_val >= lhs_bits) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "shift count `{d}` out of range for `{s}` (must be 0..{d})", .{ s_val, try self.typeName(lt), lhs_bits - 1 });
                        try self.sema.addDiag(self.fn_decl.name, "E_SHIFT_OUT_OF_RANGE", b.right.span(), msg, &.{});
                        return types.invalid;
                    }
                }
                return lt;
            }

            // Homogeneous check for all remaining binary operators.
            if (lt != rt) {
                if (lt == types.untyped_int_ty and rt == types.untyped_int_ty) {
                    // ok
                } else {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "incompatible operand types `{s}` and `{s}` (no implicit integer widening; use `@as`)", .{ try self.typeName(lt), try self.typeName(rt) });
                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", b.span, msg, &.{});
                    return types.invalid;
                }
            }

            return switch (b.op) {
                .eq, .ne, .lt, .le, .gt, .ge => types.bool_ty,
                .add, .sub, .mul, .div, .mod, .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .bit_xor => lt,
                .and_op, .or_op, .shl, .shr => unreachable,
            };
        }

        fn checkCallExpr(self: *BodyCtx, call_expr: *const ast.Expr, c: anytype, expected: ?types.TypeId) anyerror!types.TypeId {
            _ = expected;
            // 1. Check builtins and pure algebraic contract predicates
            if (std.mem.eql(u8, c.callee, "is_ok") or std.mem.eql(u8, c.callee, "is_err") or std.mem.eql(u8, c.callee, "err_tag")) {
                if (c.args.len != 1) {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "predicate `{s}` expects 1 argument, got {d}", .{ c.callee, c.args.len });
                    try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, msg, &.{});
                } else {
                    const aty = try self.checkExpr(c.args[0], null);
                    if (aty != types.invalid and self.sema.pool.get(aty) != .error_union) {
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "predicate `{s}` expects an error-union `!T` argument", .{c.callee});
                        try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), msg, &.{});
                    }
                }
                return if (std.mem.eql(u8, c.callee, "err_tag")) types.i64_ty else types.bool_ty;
            }
            if (findBuiltin(c.callee)) |bi| {
                const expected_arity: usize = if (bi.param_ty != null) 1 else 0;
                if (c.args.len != expected_arity) {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "builtin `{s}` expects {d} argument(s), got {d}", .{ c.callee, expected_arity, c.args.len });
                    try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, msg, &.{});
                }
                for (c.args) |a| {
                    _ = try self.checkExpr(a, bi.param_ty);
                }
                if (bi.req_unsafe and !self.in_unsafe) {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "calling unsafe intrinsic `{s}` requires explicit `unsafe {{ ... }}` block", .{c.callee});
                    try self.sema.addDiag(self.fn_decl.name, "E_UNSAFE_REQUIRED", c.span, msg, &.{});
                }
                if (bi.req_cap) |rc| {
                    if (!self.fn_caps.contains(rc)) {
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                        chain[0] = .{
                            .decl_id = c.callee,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "requires capability `{s}`", .{rc.asStr()}),
                            .span = c.span,
                        };
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "capability violation: `{s}` (caps: {s}) cannot call `{s}` requiring `{s}`",
                            .{ self.fn_decl.name, if (self.fn_caps.isPure()) "pure" else "insufficient", c.callee, rc.asStr() },
                        );
                        try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, msg, chain);
                    }
                }
                return bi.ret_ty;
            }

            // 2. Check built-in Arena(T) static & instance methods (Spec 05 §1.2)
            if (std.mem.indexOfScalar(u8, c.callee, '.')) |dot_idx| {
                const recv = c.callee[0..dot_idx];
                const mname = c.callee[dot_idx + 1 ..];
                if (std.mem.eql(u8, recv, "Arena") and c.type_arg != null) {
                    const elem_ty = self.sema.struct_ids.get(c.type_arg.?) orelse
                        self.sema.enum_ids.get(c.type_arg.?) orelse
                        types.TypePool.lookupPrimitive(c.type_arg.?) orelse blk: {
                        const tmp_te = ast.TypeExpr{ .kind = .named, .name = c.type_arg.?, .span = c.span };
                        break :blk self.sema.resolveTypeExpr(&tmp_te, self.fn_decl.name, &self.tp_env) catch types.invalid;
                    };
                    if (elem_ty != types.invalid and self.sema.pool.containsSecondClassRef(elem_ty)) {
                        try self.sema.addDiag(self.fn_decl.name, "E_REF_ESCAPE_FIELD", c.span, "`Arena(T)` element type cannot contain second-class references", &.{});
                    }
                    const arena_ty = if (elem_ty != types.invalid) try self.sema.pool.internArena(elem_ty) else types.invalid;
                    if (std.mem.eql(u8, mname, "init")) {
                        if (c.args.len != 0) try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena(T).init()` expects 0 arguments", &.{});
                        return arena_ty;
                    } else if (std.mem.eql(u8, mname, "withCapacity")) {
                        if (!self.fn_caps.contains(.alloc)) {
                            try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, "`Arena(T).withCapacity` requires capability `alloc`", &.{});
                        }
                        if (c.args.len != 1) try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena(T).withCapacity` expects 1 argument", &.{});
                        for (c.args) |a| _ = try self.checkExpr(a, types.usize_ty);
                        return if (arena_ty != types.invalid) try self.sema.pool.internErrorUnion(null, arena_ty) else types.invalid;
                    }
                }
                if (self.locals.get(recv)) |rb| {
                    if (rb.ty != types.invalid and self.sema.pool.get(rb.ty) == .arena) {
                        const elem_ty = self.sema.pool.get(rb.ty).arena.elem;
                        const handle_ty = try self.sema.pool.internHandle(elem_ty);
                        if (std.mem.eql(u8, mname, "deinit")) {
                            if (!self.fn_caps.contains(.alloc)) {
                                try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, "`Arena.deinit` requires capability `alloc`", &.{});
                            }
                            if (c.args.len != 0) try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.deinit()` expects 0 arguments", &.{});
                            return types.void_ty;
                        } else if (std.mem.eql(u8, mname, "alloc")) {
                            if (!self.fn_caps.contains(.alloc)) {
                                try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, "`Arena.alloc` requires capability `alloc`", &.{});
                            }
                            if (c.args.len != 1) {
                                try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.alloc` expects 1 argument", &.{});
                            } else {
                                const aty = try self.checkExpr(c.args[0], elem_ty);
                                if (aty != types.invalid and !self.sema.pool.canImplicitlyCoerce(aty, elem_ty)) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), "`Arena.alloc` value type mismatch", &.{});
                                }
                            }
                            return try self.sema.pool.internErrorUnion(null, handle_ty);
                        } else if (std.mem.eql(u8, mname, "get")) {
                            if (c.args.len != 1) {
                                try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.get` expects 1 argument", &.{});
                            } else {
                                const hty = try self.checkExpr(c.args[0], handle_ty);
                                if (hty != types.invalid and hty != handle_ty) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), "`Arena.get` handle type mismatch", &.{});
                                }
                            }
                            return try self.sema.pool.internOptional(elem_ty);
                        } else if (std.mem.eql(u8, mname, "set") or std.mem.eql(u8, mname, "setChecked")) {
                            if (c.args.len != 2) {
                                try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.set` expects 2 arguments", &.{});
                            } else {
                                const hty = try self.checkExpr(c.args[0], handle_ty);
                                if (hty != types.invalid and hty != handle_ty) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), "`Arena.set` handle type mismatch", &.{});
                                }
                                const vty = try self.checkExpr(c.args[1], elem_ty);
                                if (vty != types.invalid and !self.sema.pool.canImplicitlyCoerce(vty, elem_ty)) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[1].span(), "`Arena.set` value type mismatch", &.{});
                                }
                            }
                            return if (std.mem.eql(u8, mname, "setChecked")) types.void_ty else types.bool_ty;
                        } else if (std.mem.eql(u8, mname, "assertAlive") or std.mem.eql(u8, mname, "assert_alive")) {
                            if (c.args.len != 1) {
                                try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.assertAlive` expects 1 argument", &.{});
                            } else {
                                const hty = try self.checkExpr(c.args[0], handle_ty);
                                if (hty != types.invalid and hty != handle_ty) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), "`Arena.assertAlive` handle type mismatch", &.{});
                                }
                            }
                            return types.void_ty;
                        } else if (std.mem.eql(u8, mname, "remove") or std.mem.eql(u8, mname, "isAlive") or std.mem.eql(u8, mname, "is_alive")) {
                            if (c.args.len != 1) {
                                try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "Arena handle method expects 1 argument", &.{});
                            } else {
                                const hty = try self.checkExpr(c.args[0], handle_ty);
                                if (hty != types.invalid and hty != handle_ty) {
                                    try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", c.args[0].span(), "Arena handle type mismatch", &.{});
                                }
                            }
                            return types.bool_ty;
                        } else if (std.mem.eql(u8, mname, "len")) {
                            if (c.args.len != 0) try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, "`Arena.len()` expects 0 arguments", &.{});
                            return types.usize_ty;
                        }
                    }
                }
                if (self.tp_env.get(recv)) |tpid| {
                    const tp_info = self.sema.pool.get(tpid).type_param;
                    const ifc_info = self.sema.pool.get(tp_info.constraint_iface);
                    if (ifc_info == .interface_type) {
                        if (self.sema.iface_method_sigs.get(ifc_info.interface_type.name)) |mmap| {
                            if (mmap.get(mname)) |msig_id| {
                                const msig = self.sema.pool.get(msig_id).fn_sig;
                                if (!msig.caps.isSubsetOf(self.fn_caps)) {
                                    const msg = try std.fmt.allocPrint(self.sema.allocator, "capability violation: `{s}` cannot call interface method `{s}`", .{ self.fn_decl.name, c.callee });
                                    try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, msg, &.{});
                                }
                                for (c.args) |a| _ = try self.checkExpr(a, null);
                                return msig.ret;
                            }
                        }
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "interface `{s}` has no method `{s}` promised for generic parameter `{s}`", .{ ifc_info.interface_type.name, mname, recv });
                        try self.sema.addDiag(self.fn_decl.name, "E_INTERFACE_VIOLATION", c.span, msg, &.{});
                        for (c.args) |a| _ = try self.checkExpr(a, null);
                        return types.invalid;
                    }
                }
            }

            // 3. Check user-defined functions (impl or spec)
            const callee_decl_opt: ?ast.FnDecl = self.sema.impl_map.get(c.callee) orelse self.sema.spec_map.get(c.callee);
            if (callee_decl_opt) |cf| {
                const sig_id = self.sema.fn_sigs.get(c.callee) orelse types.invalid;
                const fsig = if (sig_id != types.invalid) self.sema.pool.get(sig_id).fn_sig else null;
                var concrete_targ: ?types.TypeId = null;
                if (c.type_args.len > 0) {
                    concrete_targ = self.sema.struct_ids.get(c.type_args[0]) orelse types.TypePool.lookupPrimitive(c.type_args[0]);
                    for (c.type_args, 0..) |targ, gp_idx| {
                        try self.checkGenericInstantiationAt(c.callee, gp_idx, targ, c.span);
                    }
                } else if (c.type_arg) |targ| {
                    concrete_targ = self.sema.struct_ids.get(targ) orelse types.TypePool.lookupPrimitive(targ);
                    try self.checkGenericInstantiationAt(c.callee, 0, targ, c.span);
                }

                // Arity check
                const arity_bad = if (cf.is_varargs) (c.args.len < cf.params.len) else (c.args.len != cf.params.len);
                if (arity_bad) {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "function `{s}` expects {d} argument(s), got {d}", .{ c.callee, cf.params.len, c.args.len });
                    try self.sema.addDiag(self.fn_decl.name, "E_ARITY_MISMATCH", c.span, msg, &.{});
                    for (c.args) |a| _ = try self.checkExpr(a, null);
                } else if (fsig) |fs| {
                    for (c.args, 0..) |a, idx| {
                        if (idx >= fs.params.len) {
                            _ = try self.checkExpr(a, null);
                            continue;
                        }
                        const pt = fs.params[idx];
                        var expected_p = pt.ty;
                        if (expected_p != types.invalid and self.sema.pool.get(expected_p) == .type_param) {
                            const tp_info = self.sema.pool.get(expected_p).type_param;
                            var mapped: ?types.TypeId = null;
                            for (cf.generic_params, 0..) |gp, gi| {
                                if (std.mem.eql(u8, gp.name, tp_info.name) and gi < c.type_args.len) {
                                    mapped = self.sema.struct_ids.get(c.type_args[gi]) orelse types.TypePool.lookupPrimitive(c.type_args[gi]);
                                    break;
                                }
                            }
                            if (mapped) |ct| expected_p = ct else if (concrete_targ) |ct| expected_p = ct else expected_p = types.invalid;
                        }
                        const aty = try self.checkExpr(a, if (expected_p == types.invalid) null else expected_p);
                        try self.checkSendableCallArg(c.callee, idx, aty, a.span());
                        if (aty != types.invalid and expected_p != types.invalid and !self.sema.pool.canImplicitlyCoerce(aty, expected_p)) {
                            const msg = try std.fmt.allocPrint(self.sema.allocator, "argument {d} type mismatch for `{s}`: expected `{s}`, found `{s}`", .{ idx + 1, c.callee, try self.typeName(expected_p), try self.typeName(aty) });
                            try self.sema.addDiag(self.fn_decl.name, "E_TYPE_MISMATCH", a.span(), msg, &.{});
                        }
                    }
                } else {
                    for (c.args) |a| _ = try self.checkExpr(a, null);
                }

                try self.checkInterfaceSatisfaction(c.callee, c.args, c.span);
                try self.checkCallArgsAliasing(c.callee, c.args, c.span);

                // Capability check
                if (fsig) |fs| {
                    if (!fs.caps.isSubsetOf(self.fn_caps)) {
                        const missing = fs.caps.missingFrom(self.fn_caps);
                        var mbuf = std.ArrayList(u8).init(self.sema.allocator);
                        try missing.formatCanonical(mbuf.writer());
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 2);
                        chain[0] = .{
                            .decl_id = self.fn_decl.name,
                            .reason = if (self.in_contract) "contract clause must be pure" else "caller does not declare required capability",
                            .span = c.span,
                        };
                        chain[1] = .{
                            .decl_id = cf.name,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "callee declares `{s}`", .{mbuf.items}),
                            .span = cf.span,
                        };
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "capability violation: `{s}` cannot call `{s}` without capability `{s}`",
                            .{ self.fn_decl.name, cf.name, mbuf.items },
                        );
                        try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, msg, chain);
                    }
                    var resolved_targs = std.ArrayList(types.TypeId).init(self.sema.allocator);
                    if (c.type_args.len > 0) {
                        for (c.type_args) |targ| {
                            const tid = self.sema.struct_ids.get(targ) orelse types.TypePool.lookupPrimitive(targ) orelse types.invalid;
                            if (tid != types.invalid) try resolved_targs.append(tid);
                        }
                    } else if (c.type_arg) |targ| {
                        const tid = self.sema.struct_ids.get(targ) orelse types.TypePool.lookupPrimitive(targ) orelse types.invalid;
                        if (tid != types.invalid) try resolved_targs.append(tid);
                    }
                    const targs_slice = try resolved_targs.toOwnedSlice();
                    var b_arg_idx: ?u32 = null;
                    const b_name = cf.borrows_param orelse (if (self.sema.spec_map.get(c.callee)) |sp_d| sp_d.borrows_param else null);
                    if (b_name) |bn| {
                        for (cf.params, 0..) |pm, pi| {
                            if (std.mem.eql(u8, pm.name, bn)) {
                                b_arg_idx = @intCast(pi);
                                break;
                            }
                        }
                    }
                    try self.sema.call_targets.put(call_expr, .{
                        .decl_name = c.callee,
                        .sig_id = sig_id,
                        .type_args = targs_slice,
                        .borrows_arg_idx = b_arg_idx,
                    });
                    if (fs.ret != types.invalid and self.sema.pool.get(fs.ret) == .type_param) {
                        const rp_info = self.sema.pool.get(fs.ret).type_param;
                        for (cf.generic_params, 0..) |gp, gi| {
                            if (std.mem.eql(u8, gp.name, rp_info.name) and gi < targs_slice.len) {
                                return targs_slice[gi];
                            }
                        }
                        if (concrete_targ) |ct| return ct;
                    }
                    return fs.ret;
                }
                return types.invalid;
            }

            // 4. Check opaque imported ModuleInterfaceSummary for qualified `alias.func()` calls
            if (std.mem.indexOfScalar(u8, c.callee, '.')) |dot_idx| {
                const alias = c.callee[0..dot_idx];
                const decl_name = c.callee[dot_idx + 1 ..];
                if (self.sema.opts.imported_summaries) |sums| {
                    if (sums.get(alias)) |summary| {
                        if (summary.hasSpec(decl_name)) |sp| {
                            const sp_caps = types.CapSet.fromSlice(sp.caps) catch types.CapSet.pure;
                            if (!sp_caps.isSubsetOf(self.fn_caps)) {
                                const missing = sp_caps.missingFrom(self.fn_caps);
                                var mbuf = std.ArrayList(u8).init(self.sema.allocator);
                                try missing.formatCanonical(mbuf.writer());
                                const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                                chain[0] = .{
                                    .decl_id = c.callee,
                                    .reason = try std.fmt.allocPrint(self.sema.allocator, "imported spec declares `{s}`", .{mbuf.items}),
                                    .span = c.span,
                                };
                                const msg = try std.fmt.allocPrint(
                                    self.sema.allocator,
                                    "capability violation: `{s}` cannot call imported `{s}` without capability `{s}`",
                                    .{ self.fn_decl.name, c.callee, mbuf.items },
                                );
                                try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", c.span, msg, chain);
                            }
                            for (c.args, 0..) |a, idx| {
                                const p_exp: ?types.TypeId = if (idx < sp.params.len) blk: {
                                    const pt = try self.sema.resolveCanonicalTypeString(sp.params[idx].type_canonical);
                                    break :blk if (pt == types.invalid) null else pt;
                                } else null;
                                const aty = try self.checkExpr(a, p_exp);
                                try self.checkSendableCallArg(decl_name, idx, aty, a.span());
                            }
                            const ret_ty = try self.sema.resolveCanonicalTypeString(sp.ret_type_canonical);
                            var imp_b_idx: ?u32 = null;
                            if (sp.borrows_param) |bn| {
                                for (sp.params, 0..) |pm, pi| {
                                    if (std.mem.eql(u8, pm.name, bn)) {
                                        imp_b_idx = @intCast(pi);
                                        break;
                                    }
                                }
                            }
                            var imp_params = try self.sema.allocator.alloc(types.FnParamType, sp.params.len);
                            for (sp.params, 0..) |pm, pi| {
                                const pt = try self.sema.resolveCanonicalTypeString(pm.type_canonical);
                                imp_params[pi] = .{ .mode = pm.mode, .ty = if (pt == types.invalid) types.i64_ty else pt };
                            }
                            const imp_sig = try self.sema.pool.internFnSig(imp_params, if (ret_ty == types.invalid) types.i64_ty else ret_ty, sp_caps);
                            try self.sema.call_targets.put(call_expr, .{
                                .module_alias = alias,
                                .decl_name = decl_name,
                                .sig_id = imp_sig,
                                .borrows_arg_idx = imp_b_idx,
                            });
                            return if (ret_ty == types.invalid) types.i64_ty else ret_ty;
                        }
                    }
                }
            }

            for (c.args) |a| _ = try self.checkExpr(a, null);
            const msg = try std.fmt.allocPrint(self.sema.allocator, "call to undefined function `{s}`", .{c.callee});
            try self.sema.addDiag(self.fn_decl.name, "E_UNKNOWN_DECL", c.span, msg, &.{});
            return types.invalid;
        }

        fn rootIdentName(e: *const ast.Expr) ?[]const u8 {
            return switch (e.*) {
                .ident => |id| id.name,
                .field => |f| rootIdentName(f.object),
                else => null,
            };
        }

        fn checkGenericInstantiationAt(self: *BodyCtx, callee: []const u8, gp_idx: usize, type_arg: []const u8, span: diag.Span) anyerror!void {
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            const cf = callee_decl orelse return;
            const gp = if (gp_idx < cf.generic_params.len) cf.generic_params[gp_idx] else (cf.generic_param orelse return);
            const ifc = self.sema.iface_map.get(gp.iface_name) orelse return;
            for (ifc.methods) |req_m| {
                const m_qual = try std.fmt.allocPrint(self.sema.allocator, "{s}.{s}", .{ type_arg, req_m.name });
                const found = self.sema.impl_map.get(m_qual) orelse self.sema.spec_map.get(m_qual);
                const impl_m = found orelse {
                    const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                    chain[0] = .{
                        .decl_id = ifc.name,
                        .reason = try std.fmt.allocPrint(self.sema.allocator, "requires method `{s}`", .{req_m.name}),
                        .span = req_m.span,
                    };
                    const msg = try std.fmt.allocPrint(
                        self.sema.allocator,
                        "generic instantiation `{s}({s})` failed: type `{s}` does not satisfy interface `{s}` (missing `{s}`)",
                        .{ callee, type_arg, type_arg, ifc.name, m_qual },
                    );
                    try self.sema.addDiag(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain);
                    continue;
                };
                var sig_ok = (impl_m.params.len == req_m.params.len);
                if (sig_ok) {
                    const ret_ok = (std.mem.eql(u8, req_m.ret_type.name, "Self") and std.mem.eql(u8, impl_m.ret_type.name, type_arg)) or
                        ast.TypeExpr.eql(impl_m.ret_type, req_m.ret_type);
                    if (!ret_ok) sig_ok = false;
                }
                if (sig_ok) {
                    for (impl_m.params, req_m.params) |ip, rp| {
                        if (ip.mode != rp.mode) {
                            sig_ok = false;
                            break;
                        }
                        const ty_ok = (std.mem.eql(u8, rp.type_expr.name, "Self") and std.mem.eql(u8, ip.type_expr.name, type_arg)) or
                            ast.TypeExpr.eql(ip.type_expr, rp.type_expr);
                        if (!ty_ok) {
                            sig_ok = false;
                            break;
                        }
                    }
                }
                if (!sig_ok) {
                    const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                    chain[0] = .{
                        .decl_id = m_qual,
                        .reason = "method signature disagrees with interface requirement",
                        .span = impl_m.span,
                    };
                    const msg = try std.fmt.allocPrint(
                        self.sema.allocator,
                        "generic instantiation `{s}({s})` failed: `{s}` signature does not match interface `{s}.{s}`",
                        .{ callee, type_arg, m_qual, ifc.name, req_m.name },
                    );
                    try self.sema.addDiag(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain);
                    continue;
                }
                const m_caps = types.CapSet.fromSlice(impl_m.caps) catch types.CapSet.pure;
                const r_caps = types.CapSet.fromSlice(req_m.caps) catch types.CapSet.pure;
                if (!m_caps.isSubsetOf(r_caps)) {
                    const missing = m_caps.missingFrom(r_caps);
                    var mbuf = std.ArrayList(u8).init(self.sema.allocator);
                    try missing.formatCanonical(mbuf.writer());
                    const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                    chain[0] = .{
                        .decl_id = m_qual,
                        .reason = try std.fmt.allocPrint(self.sema.allocator, "declares extra capability `{s}`", .{mbuf.items}),
                        .span = impl_m.span,
                    };
                    const msg = try std.fmt.allocPrint(
                        self.sema.allocator,
                        "capability violation in `{s}({s})`: method `{s}` declares `{s}` not permitted by interface `{s}.{s}`",
                        .{ callee, type_arg, m_qual, mbuf.items, ifc.name, req_m.name },
                    );
                    try self.sema.addDiag(self.fn_decl.name, "E_CAP_VIOLATION", span, msg, chain);
                }
            }
        }

        fn checkInterfaceSatisfaction(self: *BodyCtx, callee: []const u8, args: []const *ast.Expr, span: diag.Span) anyerror!void {
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            const cf = callee_decl orelse return;
            if (cf.params.len != args.len) return;
            for (cf.params, args) |p, a| {
                const ifc = self.sema.iface_map.get(p.type_expr.name) orelse continue;
                var concrete_type: ?[]const u8 = null;
                if (a.* == .struct_init) {
                    concrete_type = a.struct_init.type_name;
                } else if (a.* == .ident) {
                    if (self.locals.get(a.ident.name)) |lb| {
                        if (self.sema.pool.get(lb.ty) == .struct_type) {
                            concrete_type = self.sema.pool.get(lb.ty).struct_type.name;
                        }
                    }
                }
                const ctype = concrete_type orelse continue;
                for (ifc.methods) |req_m| {
                    const m_qual = try std.fmt.allocPrint(self.sema.allocator, "{s}.{s}", .{ ctype, req_m.name });
                    const found = self.sema.impl_map.get(m_qual) orelse self.sema.spec_map.get(m_qual);
                    if (found == null) {
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                        chain[0] = .{
                            .decl_id = ifc.name,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "requires method `{s}`", .{req_m.name}),
                            .span = req_m.span,
                        };
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "type `{s}` does not satisfy interface `{s}`: missing method `{s}`",
                            .{ ctype, ifc.name, m_qual },
                        );
                        try self.sema.addDiag(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain);
                    }
                }
            }
        }

        fn checkSendableCallArg(self: *BodyCtx, callee: []const u8, arg_idx: usize, arg_ty: types.TypeId, span: diag.Span) !void {
        if (arg_ty == types.invalid) return;
        const base = if (std.mem.lastIndexOfScalar(u8, callee, '.')) |dot| callee[dot + 1 ..] else callee;
        const requires_sendable =
            (std.mem.eql(u8, base, "thread_spawn") and arg_idx >= 1) or
            (std.mem.eql(u8, base, "chan_send") and arg_idx == 1) or
            (std.mem.eql(u8, base, "mutex_init") and arg_idx == 0);
        if (!requires_sendable) return;
        if (!self.sema.pool.isSendable(arg_ty)) {
            if (self.sema.pool.containsSecondClassRef(arg_ty)) {
                const msg = try std.fmt.allocPrint(self.sema.allocator, "cannot pass non-Sendable borrowed type `{s}` across thread boundary in `{s}`", .{ try self.typeName(arg_ty), callee });
                try self.sema.addDiag(self.fn_decl.name, "E_THREAD_BORROW_ESCAPE", span, msg, &.{});
            } else {
                const msg = try std.fmt.allocPrint(self.sema.allocator, "type `{s}` is not Sendable and cannot cross thread boundary in `{s}`", .{ try self.typeName(arg_ty), callee });
                try self.sema.addDiag(self.fn_decl.name, "E_NOT_SENDABLE", span, msg, &.{});
            }
        }
    }

    fn checkCallArgsAliasing(self: *BodyCtx, callee: []const u8, args: []const *ast.Expr, span: diag.Span) anyerror!void {
            // Owned by TIR borrow_check.zig (supports disjoint struct field borrows like ctx.rx / ctx.tx).
            _ = self;
            _ = callee;
            _ = args;
            _ = span;
        }
    };
};
