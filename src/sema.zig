const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const iface_sum = @import("interface_summary.zig");

pub const Options = struct {
    forbid_unsafe: bool = false,
    imported_summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary) = null,
};

pub const BuiltinSig = struct {
    name: []const u8,
    req_cap: ?[]const u8,
    req_unsafe: bool,
};

const builtins = [_]BuiltinSig{
    .{ .name = "println_i64", .req_cap = "io.stdout", .req_unsafe = false },
    .{ .name = "print_i64", .req_cap = "io.stdout", .req_unsafe = false },
    .{ .name = "println_str", .req_cap = "io.stdout", .req_unsafe = false },
    .{ .name = "print_str", .req_cap = "io.stdout", .req_unsafe = false },
    .{ .name = "alloc_bytes", .req_cap = "alloc", .req_unsafe = false },
    .{ .name = "fs_write", .req_cap = "io.fs", .req_unsafe = false },
    .{ .name = "net_send", .req_cap = "io.net", .req_unsafe = false },
    .{ .name = "raw_ptr_read", .req_cap = null, .req_unsafe = true },
    .{ .name = "raw_ptr_write", .req_cap = null, .req_unsafe = true },
    .{ .name = "arena_node_demo", .req_cap = "alloc", .req_unsafe = false },
};

fn findBuiltin(name: []const u8) ?BuiltinSig {
    for (builtins) |b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

fn hasCap(caps: []const []const u8, target: []const u8) bool {
    for (caps) |c| {
        if (std.mem.eql(u8, c, target)) return true;
    }
    return false;
}

fn isPureOnly(caps: []const []const u8) bool {
    return caps.len == 1 and std.mem.eql(u8, caps[0], "pure");
}

pub const Sema = struct {
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    diags: *diag.DiagList,
    opts: Options,
    spec_map: std.StringHashMap(ast.FnDecl),
    impl_map: std.StringHashMap(ast.FnDecl),
    struct_map: std.StringHashMap(ast.StructDecl),
    const_map: std.StringHashMap(ast.ConstDecl),
    iface_map: std.StringHashMap(ast.InterfaceDecl),
    decls_analyzed: usize = 0,
    generic_defs_checked: usize = 0,

    pub fn init(allocator: std.mem.Allocator, module: *const ast.Module, diags: *diag.DiagList, opts: Options) Sema {
        return .{
            .allocator = allocator,
            .module = module,
            .diags = diags,
            .opts = opts,
            .spec_map = std.StringHashMap(ast.FnDecl).init(allocator),
            .impl_map = std.StringHashMap(ast.FnDecl).init(allocator),
            .struct_map = std.StringHashMap(ast.StructDecl).init(allocator),
            .const_map = std.StringHashMap(ast.ConstDecl).init(allocator),
            .iface_map = std.StringHashMap(ast.InterfaceDecl).init(allocator),
        };
    }

    pub fn analyze(self: *Sema) !void {
        // Pass 1: Collect all top-level declarations (Eager indexing)
        for (self.module.decls) |d| {
            self.decls_analyzed += 1;
            switch (d) {
                .spec_fn => |f| try self.spec_map.put(f.name, f),
                .impl_fn => |f| try self.impl_map.put(f.name, f),
                .struct_decl => |s| try self.struct_map.put(s.name, s),
                .const_decl => |c| try self.const_map.put(c.name, c),
                .interface_decl => |ifc| try self.iface_map.put(ifc.name, ifc),
                .global_var => |gv| {
                    if (!gv.is_unsafe) {
                        const excerpt = diag.extractLine(self.module.source, gv.span.start_line);
                        try self.diags.add(
                            gv.name,
                            "E_GLOBAL_MUT_VAR",
                            gv.span,
                            "Safe Jig code forbids module-level mutable `var`; use `const` or explicit `unsafe var`",
                            &.{},
                            excerpt,
                        );
                    } else if (self.opts.forbid_unsafe) {
                        const excerpt = diag.extractLine(self.module.source, gv.span.start_line);
                        try self.diags.add(
                            gv.name,
                            "E_UNSAFE_FORBIDDEN",
                            gv.span,
                            "`unsafe var` is rejected under `--forbid-unsafe`",
                            &.{},
                            excerpt,
                        );
                    }
                },
            }
        }

        // Pass 2: Eagerly validate EVERY impl_fn (even if uncalled by main)
        for (self.module.decls) |d| {
            switch (d) {
                .impl_fn => |f| {
                    try self.checkSpecImplMatch(&f);
                    if (f.generic_param != null) self.generic_defs_checked += 1;
                    try self.checkFnCapsAndBody(&f);
                },
                else => {},
            }
        }
    }

    fn checkSpecImplMatch(self: *Sema, impl_f: *const ast.FnDecl) !void {
        const spec_f = self.spec_map.get(impl_f.name) orelse return;
        const excerpt = diag.extractLine(self.module.source, impl_f.span.start_line);

        if (spec_f.params.len != impl_f.params.len) {
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec parameter count mismatch", .span = spec_f.span };
            try self.diags.add(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` parameter count does not match `spec fn`", chain, excerpt);
            return;
        }
        for (spec_f.params, impl_f.params) |sp, ip| {
            if (sp.mode != ip.mode or !ast.TypeExpr.eql(sp.type_expr, ip.type_expr)) {
                const chain = try self.allocator.alloc(diag.ConflictNode, 1);
                chain[0] = .{ .decl_id = spec_f.name, .reason = "spec parameter mode/type mismatch", .span = sp.span };
                try self.diags.add(impl_f.name, "E_SPEC_IMPL_MISMATCH", ip.span, "`impl fn` parameter mode or type does not match `spec fn`", chain, excerpt);
                return;
            }
        }
        if (!ast.TypeExpr.eql(spec_f.ret_type, impl_f.ret_type)) {
            const chain = try self.allocator.alloc(diag.ConflictNode, 1);
            chain[0] = .{ .decl_id = spec_f.name, .reason = "spec return type mismatch", .span = spec_f.span };
            try self.diags.add(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, "`impl fn` return type does not match `spec fn`", chain, excerpt);
            return;
        }
        // Check capability equality / no extra caps in impl beyond spec
        for (impl_f.caps) |ic| {
            if (!hasCap(spec_f.caps, ic)) {
                const chain = try self.allocator.alloc(diag.ConflictNode, 1);
                chain[0] = .{ .decl_id = spec_f.name, .reason = "spec does not grant this capability", .span = spec_f.span };
                const msg = try std.fmt.allocPrint(self.allocator, "`impl fn` declares capability `{s}` not allowed by `spec fn`", .{ic});
                try self.diags.add(impl_f.name, "E_SPEC_IMPL_MISMATCH", impl_f.span, msg, chain, excerpt);
                return;
            }
        }
    }

    fn checkFnCapsAndBody(self: *Sema, f: *const ast.FnDecl) !void {
        var locals = std.StringHashMap(ast.Param).init(self.allocator);
        for (f.params) |p| {
            try locals.put(p.name, p);
        }
        // Also seed simple param name set
        var local_names = std.StringHashMap(void).init(self.allocator);
        for (f.params) |p| {
            try local_names.put(p.name, {});
        }
        var local_slices = std.StringHashMap(void).init(self.allocator);
        for (f.params) |p| {
            if (p.type_expr.isSlice() or p.mode == .inout) {
                try local_slices.put(p.name, {});
            }
        }
        var ctx = BodyCtx{
            .sema = self,
            .fn_decl = f,
            .local_names = &local_names,
            .param_map = &locals,
            .local_slices = &local_slices,
            .in_unsafe = false,
        };
        try ctx.checkBlock(f.body);
    }

    const BodyCtx = struct {
        sema: *Sema,
        fn_decl: *const ast.FnDecl,
        local_names: *std.StringHashMap(void),
        param_map: *std.StringHashMap(ast.Param),
        local_slices: *std.StringHashMap(void),
        in_unsafe: bool,

        fn checkBlock(self: *BodyCtx, stmts: []const *ast.Stmt) anyerror!void {
            for (stmts) |s| {
                try self.checkStmt(s);
            }
        }

        fn checkStmt(self: *BodyCtx, s: *const ast.Stmt) anyerror!void {
            switch (s.*) {
                .let_stmt => |ls| {
                    try self.checkExpr(ls.value);
                    try self.local_names.put(ls.name, {});
                    if (ls.type_expr) |te| {
                        if (te.isSlice()) try self.local_slices.put(ls.name, {});
                    }
                    if (ls.value.* == .ident and self.local_slices.contains(ls.value.ident.name)) {
                        try self.local_slices.put(ls.name, {});
                    }
                },
                .var_stmt => |vs| {
                    try self.checkExpr(vs.value);
                    try self.local_names.put(vs.name, {});
                    if (vs.type_expr) |te| {
                        if (te.isSlice()) try self.local_slices.put(vs.name, {});
                    }
                    if (vs.value.* == .ident and self.local_slices.contains(vs.value.ident.name)) {
                        try self.local_slices.put(vs.name, {});
                    }
                },
                .assign_stmt => |as| {
                    try self.checkExpr(as.target);
                    try self.checkExpr(as.value);
                    if (as.target.* == .field and as.value.* == .ident) {
                        if (self.local_slices.contains(as.value.ident.name)) {
                            const excerpt = diag.extractLine(self.sema.module.source, as.value.span().start_line);
                            try self.sema.diags.add(
                                self.fn_decl.name,
                                "E_REF_ESCAPE_FIELD",
                                as.value.span(),
                                "second-class reference/slice cannot escape into struct field; use `Arena(T)`/`Handle(T)`",
                                &.{},
                                excerpt,
                            );
                        }
                    }
                },
                .if_stmt => |ifs| {
                    try self.checkExpr(ifs.cond);
                    try self.checkBlock(ifs.then_block);
                    try self.checkBlock(ifs.else_block);
                },
                .while_stmt => |ws| {
                    try self.checkExpr(ws.cond);
                    for (ws.invariants) |inv| try self.checkExpr(inv.expr);
                    try self.checkBlock(ws.body);
                },
                .return_stmt => |rs| {
                    if (rs.value) |v| {
                        try self.checkExpr(v);
                        // Second-class reference escape check: cannot return a slice/inout param
                        if (v.* == .ident) {
                            if (self.local_slices.contains(v.ident.name)) {
                                const excerpt = diag.extractLine(self.sema.module.source, v.span().start_line);
                                try self.sema.diags.add(
                                    self.fn_decl.name,
                                    "E_REF_ESCAPE_RETURN",
                                    v.span(),
                                    "second-class reference/slice cannot escape via return value; use `Arena(T)`/`Handle(T)`",
                                    &.{},
                                    excerpt,
                                );
                            }
                        }
                    }
                },
                .break_stmt, .continue_stmt => {},
                .unsafe_block => |ub| {
                    if (self.sema.opts.forbid_unsafe) {
                        const excerpt = diag.extractLine(self.sema.module.source, ub.span.start_line);
                        try self.sema.diags.add(
                            self.fn_decl.name,
                            "E_UNSAFE_FORBIDDEN",
                            ub.span,
                            "`unsafe { ... }` block is rejected under `--forbid-unsafe`",
                            &.{},
                            excerpt,
                        );
                    }
                    const prev = self.in_unsafe;
                    self.in_unsafe = true;
                    try self.checkBlock(ub.body);
                    self.in_unsafe = prev;
                },
                .assert_stmt => |a| try self.checkExpr(a.cond),
                .expr_stmt => |es| try self.checkExpr(es.expr),
            }
        }

        fn checkExpr(self: *BodyCtx, e: *const ast.Expr) anyerror!void {
            switch (e.*) {
                .int_lit, .string_lit, .bool_lit, .result_ref, .error_val => {},
                .ident => |id| {
                    if (!self.local_names.contains(id.name) and !self.sema.const_map.contains(id.name)) {
                        const excerpt = diag.extractLine(self.sema.module.source, id.span.start_line);
                        const msg = try std.fmt.allocPrint(self.sema.allocator, "undefined identifier `{s}`", .{id.name});
                        try self.sema.diags.add(self.fn_decl.name, "E_UNKNOWN_DECL", id.span, msg, &.{}, excerpt);
                    }
                },
                .old_expr => |o| try self.checkExpr(o.inner),
                .as_expr => |a| try self.checkExpr(a.value),
                .unary => |u| try self.checkExpr(u.operand),
                .try_expr => |t| try self.checkExpr(t.operand),
                .binary => |b| {
                    try self.checkExpr(b.left);
                    try self.checkExpr(b.right);
                },
                .field => |f| try self.checkExpr(f.object),
                .index => |ix| {
                    try self.checkExpr(ix.object);
                    try self.checkExpr(ix.idx);
                },
                .struct_init => |si| {
                    for (si.fields) |fi| {
                        try self.checkExpr(fi.value);
                        if (fi.value.* == .ident and self.local_slices.contains(fi.value.ident.name)) {
                            const excerpt = diag.extractLine(self.sema.module.source, fi.value.span().start_line);
                            try self.sema.diags.add(
                                self.fn_decl.name,
                                "E_REF_ESCAPE_FIELD",
                                fi.value.span(),
                                "second-class reference/slice cannot escape into struct field; use `Arena(T)`/`Handle(T)`",
                                &.{},
                                excerpt,
                            );
                        }
                    }
                },
                .call => |c| {
                    for (c.args) |a| try self.checkExpr(a);
                    if (c.type_arg) |targ| {
                        try self.checkGenericInstantiation(c.callee, targ, c.span);
                    }
                    try self.checkInterfaceSatisfaction(c.callee, c.args, c.span);
                    try self.checkCallArgsAliasing(c.callee, c.args, c.span);
                    try self.checkCall(c.callee, c.span);
                },
            }
        }

        fn rootIdentName(e: *const ast.Expr) ?[]const u8 {
            return switch (e.*) {
                .ident => |id| id.name,
                .field => |f| rootIdentName(f.object),
                else => null,
            };
        }

        fn checkGenericInstantiation(self: *BodyCtx, callee: []const u8, type_arg: []const u8, span: diag.Span) anyerror!void {
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            const cf = callee_decl orelse return;
            const gp = cf.generic_param orelse return;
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
                    const ex = diag.extractLine(self.sema.module.source, span.start_line);
                    const msg = try std.fmt.allocPrint(
                        self.sema.allocator,
                        "generic instantiation `{s}({s})` failed: type `{s}` does not satisfy interface `{s}` (missing `{s}`)",
                        .{ callee, type_arg, type_arg, ifc.name, m_qual },
                    );
                    try self.sema.diags.add(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain, ex);
                    continue;
                };
                // Verify signature match (param count & return type)
                if (impl_m.params.len != req_m.params.len or !ast.TypeExpr.eql(impl_m.ret_type, req_m.ret_type)) {
                    const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                    chain[0] = .{
                        .decl_id = m_qual,
                        .reason = "method signature disagrees with interface requirement",
                        .span = impl_m.span,
                    };
                    const ex = diag.extractLine(self.sema.module.source, span.start_line);
                    const msg = try std.fmt.allocPrint(
                        self.sema.allocator,
                        "generic instantiation `{s}({s})` failed: `{s}` signature does not match interface `{s}.{s}`",
                        .{ callee, type_arg, m_qual, ifc.name, req_m.name },
                    );
                    try self.sema.diags.add(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain, ex);
                    continue;
                }
                // Verify capability subset: concrete method cannot add caps forbidden by interface
                for (impl_m.caps) |mc| {
                    if (std.mem.eql(u8, mc, "pure")) continue;
                    if (!hasCap(req_m.caps, mc)) {
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                        chain[0] = .{
                            .decl_id = m_qual,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "declares extra capability `{s}`", .{mc}),
                            .span = impl_m.span,
                        };
                        const ex = diag.extractLine(self.sema.module.source, span.start_line);
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "capability violation in `{s}({s})`: method `{s}` declares `{s}` not permitted by interface `{s}.{s}`",
                            .{ callee, type_arg, m_qual, mc, ifc.name, req_m.name },
                        );
                        try self.sema.diags.add(self.fn_decl.name, "E_CAP_VIOLATION", span, msg, chain, ex);
                    }
                }
            }
        }

        fn checkInterfaceSatisfaction(self: *BodyCtx, callee: []const u8, args: []const *ast.Expr, span: diag.Span) anyerror!void {
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            const cf = callee_decl orelse return;
            if (cf.params.len != args.len) return;
            for (cf.params, args) |p, a| {
                const ifc = self.sema.iface_map.get(p.type_expr.name) orelse continue;
                // Infer concrete struct name if struct_init or known param type
                var concrete_type: ?[]const u8 = null;
                if (a.* == .struct_init) {
                    concrete_type = a.struct_init.type_name;
                } else if (a.* == .ident) {
                    if (self.param_map.get(a.ident.name)) |ap| {
                        concrete_type = ap.type_expr.name;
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
                        const ex = diag.extractLine(self.sema.module.source, span.start_line);
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "type `{s}` does not satisfy interface `{s}`: missing method `{s}`",
                            .{ ctype, ifc.name, m_qual },
                        );
                        try self.sema.diags.add(self.fn_decl.name, "E_INTERFACE_VIOLATION", span, msg, chain, ex);
                    }
                }
            }
        }

        fn checkCallArgsAliasing(self: *BodyCtx, callee: []const u8, args: []const *ast.Expr, span: diag.Span) anyerror!void {
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            const cf = callee_decl orelse return;
            if (cf.params.len != args.len) return;
            for (cf.params, args, 0..) |p_i, a_i, i| {
                if (p_i.mode != .inout) continue;
                const root_i = rootIdentName(a_i) orelse continue;
                for (cf.params, args, 0..) |p_j, a_j, j| {
                    if (i == j) continue;
                    if (p_j.mode != .inout and p_j.mode != .in and !p_j.type_expr.isSlice()) continue;
                    const root_j = rootIdentName(a_j) orelse continue;
                    if (std.mem.eql(u8, root_i, root_j)) {
                        const excerpt = diag.extractLine(self.sema.module.source, span.start_line);
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "mutable aliasing violation: `{s}` passed as `inout` conflicts with another borrow in call to `{s}`",
                            .{ root_i, callee },
                        );
                        try self.sema.diags.add(self.fn_decl.name, "E_MUT_ALIAS", span, msg, &.{}, excerpt);
                        return;
                    }
                }
            }
        }

        fn checkCall(self: *BodyCtx, callee: []const u8, span: diag.Span) anyerror!void {
            const excerpt = diag.extractLine(self.sema.module.source, span.start_line);

            // 1. Check builtins
            if (findBuiltin(callee)) |bi| {
                if (bi.req_unsafe and !self.in_unsafe) {
                    const msg = try std.fmt.allocPrint(self.sema.allocator, "calling unsafe intrinsic `{s}` requires explicit `unsafe {{ ... }}` block", .{callee});
                    try self.sema.diags.add(self.fn_decl.name, "E_UNSAFE_REQUIRED", span, msg, &.{}, excerpt);
                }
                if (bi.req_cap) |rc| {
                    if (!hasCap(self.fn_decl.caps, rc)) {
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                        chain[0] = .{
                            .decl_id = callee,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "requires capability `{s}`", .{rc}),
                            .span = span,
                        };
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "capability violation: `{s}` (caps: {s}) cannot call `{s}` requiring `{s}`",
                            .{ self.fn_decl.name, if (isPureOnly(self.fn_decl.caps)) "pure" else "insufficient", callee, rc },
                        );
                        try self.sema.diags.add(self.fn_decl.name, "E_CAP_VIOLATION", span, msg, chain, excerpt);
                    }
                }
                return;
            }

            // 2. Check user-defined functions (impl or spec)
            const callee_decl: ?ast.FnDecl = self.sema.impl_map.get(callee) orelse self.sema.spec_map.get(callee);
            if (callee_decl) |cf| {
                for (cf.caps) |cc| {
                    if (std.mem.eql(u8, cc, "pure")) continue;
                    if (!hasCap(self.fn_decl.caps, cc)) {
                        const chain = try self.sema.allocator.alloc(diag.ConflictNode, 2);
                        chain[0] = .{
                            .decl_id = self.fn_decl.name,
                            .reason = "caller does not declare required capability",
                            .span = span,
                        };
                        chain[1] = .{
                            .decl_id = cf.name,
                            .reason = try std.fmt.allocPrint(self.sema.allocator, "callee declares `{s}`", .{cc}),
                            .span = cf.span,
                        };
                        const msg = try std.fmt.allocPrint(
                            self.sema.allocator,
                            "capability violation: `{s}` cannot call `{s}` without capability `{s}`",
                            .{ self.fn_decl.name, cf.name, cc },
                        );
                        try self.sema.diags.add(self.fn_decl.name, "E_CAP_VIOLATION", span, msg, chain, excerpt);
                    }
                }
                return;
            }

            // 3. Check opaque imported ModuleInterfaceSummary for qualified `alias.func()` calls
            if (std.mem.indexOfScalar(u8, callee, '.')) |dot_idx| {
                const alias = callee[0..dot_idx];
                const decl_name = callee[dot_idx + 1 ..];
                if (self.sema.opts.imported_summaries) |sums| {
                    if (sums.get(alias)) |summary| {
                        if (summary.hasSpec(decl_name)) |sp| {
                            for (sp.caps) |cc| {
                                if (std.mem.eql(u8, cc, "pure")) continue;
                                if (!hasCap(self.fn_decl.caps, cc)) {
                                    const chain = try self.sema.allocator.alloc(diag.ConflictNode, 1);
                                    chain[0] = .{
                                        .decl_id = callee,
                                        .reason = try std.fmt.allocPrint(self.sema.allocator, "imported spec declares `{s}`", .{cc}),
                                        .span = span,
                                    };
                                    const msg = try std.fmt.allocPrint(
                                        self.sema.allocator,
                                        "capability violation: `{s}` cannot call imported `{s}` without capability `{s}`",
                                        .{ self.fn_decl.name, callee, cc },
                                    );
                                    try self.sema.diags.add(self.fn_decl.name, "E_CAP_VIOLATION", span, msg, chain, excerpt);
                                }
                            }
                            return;
                        }
                    }
                }
            }

            const msg = try std.fmt.allocPrint(self.sema.allocator, "call to undefined function `{s}`", .{callee});
            try self.sema.diags.add(self.fn_decl.name, "E_UNKNOWN_DECL", span, msg, &.{}, excerpt);
        }
    };
};
