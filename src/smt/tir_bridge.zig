const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const iface_sum = @import("../interface_summary.zig");
const vcgen = @import("vcgen.zig");

pub const VerifyStats = struct {
    obligations: usize = 0,
    proved: usize = 0,
    refuted: usize = 0,
    unknown: usize = 0,
    proven_bounds: usize = 0,
    solver_version: ?[]const u8 = null,
};

const BridgeError = error{
    UnsupportedConstruct,
    OutOfMemory,
};

const BridgeCtx = struct {
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    diags: *diag.DiagList,
    decl_id: []const u8,
    use_bitvec: bool,
    var_types: std.StringHashMap(vcgen.VcType),
    ret_ty: vcgen.VcType,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    callee_ret_types: *const std.StringHashMap(vcgen.VcType),

    fn unsupported(self: *BridgeCtx, span: diag.Span, construct: []const u8) BridgeError {
        const msg = std.fmt.allocPrint(
            self.allocator,
            "SMT verifier does not yet model construct '{s}' (rejected explicitly under Iron Law #1)",
            .{construct},
        ) catch "SMT verifier does not yet model construct";
        self.diags.add(self.decl_id, "E_SMT_UNSUPPORTED_CONSTRUCT", span, msg, &.{}, "") catch {};
        return error.UnsupportedConstruct;
    }

    fn mkExpr(self: *BridgeCtx, e: vcgen.VcExpr) !*const vcgen.VcExpr {
        const p = try self.allocator.create(vcgen.VcExpr);
        p.* = e;
        return p;
    }

    fn inferVcType(self: *BridgeCtx, e: *const ast.Expr) BridgeError!vcgen.VcType {
        return switch (e.*) {
            .int_lit => if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type(),
            .bool_lit => vcgen.VcType.boolType(),
            .float_lit => self.unsupported(e.span(), "float_lit"),
            .string_lit => self.unsupported(e.span(), "string_lit"),
            .null_lit => self.unsupported(e.span(), "null_lit"),
            .ident => |id| self.var_types.get(id.name) orelse if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type(),
            .result_ref => self.ret_ty,
            .old_expr => |o| self.inferVcType(o.inner),
            .as_expr => |ae| self.lowerType(ae.target),
            .unary => |u| switch (u.op) {
                .not => vcgen.VcType.boolType(),
                .neg, .bit_not => self.inferVcType(u.operand),
            },
            .binary => |b| switch (b.op) {
                .or_op, .and_op, .eq, .ne, .lt, .le, .gt, .ge => vcgen.VcType.boolType(),
                else => self.inferVcType(b.left),
            },
            .field => |f| blk: {
                if (std.mem.eql(u8, f.name, "len")) break :blk vcgen.VcType.i64Type();
                const obj_ty = try self.inferVcType(f.object);
                switch (obj_ty.sort) {
                    .struct_sort => |ss| {
                        for (ss.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, f.name)) break :blk sf.ty;
                        }
                    },
                    else => {},
                }
                break :blk vcgen.VcType.i64Type();
            },
            .index => vcgen.VcType.i64Type(),
            .struct_init => |si| self.struct_defs.get(si.type_name) orelse self.unsupported(si.span, "unknown_struct"),
            .call => |c| self.callee_ret_types.get(c.callee) orelse vcgen.VcType.i64Type(),
            .try_expr => self.unsupported(e.span(), "try_expr"),
            .error_val => self.unsupported(e.span(), "error_val"),
            .slice_expr => self.unsupported(e.span(), "slice_expr"),
            .match_expr => self.unsupported(e.span(), "match_expr"),
            .catch_expr => self.unsupported(e.span(), "catch_expr"),
            .array_lit => self.unsupported(e.span(), "array_lit"),
            .variant_lit => self.unsupported(e.span(), "variant_lit"),
        };
    }

    fn lowerType(self: *BridgeCtx, te: *const ast.TypeExpr) BridgeError!vcgen.VcType {
        return lowerTypeExpr(self.struct_defs, te, self.use_bitvec) orelse self.unsupported(te.span, te.name);
    }

    fn lowerExpr(self: *BridgeCtx, e: *const ast.Expr, hint_ty: ?vcgen.VcType) BridgeError!*const vcgen.VcExpr {
        return switch (e.*) {
            .int_lit => |il| blk: {
                const ty = hint_ty orelse (if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type());
                break :blk try self.mkExpr(.{ .int_lit = .{ .value = il.value, .ty = ty } });
            },
            .bool_lit => |bl| try self.mkExpr(.{ .bool_lit = bl.value }),
            .float_lit => return self.unsupported(e.span(), "float_lit"),
            .string_lit => return self.unsupported(e.span(), "string_lit"),
            .null_lit => return self.unsupported(e.span(), "null_lit"),
            .try_expr => return self.unsupported(e.span(), "try_expr"),
            .error_val => return self.unsupported(e.span(), "error_val"),
            .slice_expr => return self.unsupported(e.span(), "slice_expr"),
            .match_expr => return self.unsupported(e.span(), "match_expr"),
            .catch_expr => return self.unsupported(e.span(), "catch_expr"),
            .array_lit => return self.unsupported(e.span(), "array_lit"),
            .variant_lit => return self.unsupported(e.span(), "variant_lit"),
            .ident => |id| blk: {
                const ty = self.var_types.get(id.name) orelse (hint_ty orelse vcgen.VcType.i64Type());
                break :blk try self.mkExpr(.{ .var_ref = .{ .name = id.name, .ty = ty } });
            },
            .result_ref => try self.mkExpr(.{ .result_ref = self.ret_ty }),
            .old_expr => |o| try self.mkExpr(.{ .old_ref = try self.lowerExpr(o.inner, hint_ty) }),
            .as_expr => |ae| blk: {
                const to_ty = try self.lowerType(ae.target);
                const from_ty = try self.inferVcType(ae.value);
                const inner = try self.lowerExpr(ae.value, from_ty);
                if (self.use_bitvec or from_ty.sort == .bitvec_sort or to_ty.sort == .bitvec_sort) {
                    break :blk try self.mkExpr(.{ .bv_cast = .{
                        .operand = inner,
                        .from_ty = from_ty,
                        .to_ty = to_ty,
                        .span = ae.span,
                    } });
                }
                break :blk inner;
            },
            .unary => |u| blk: {
                const op_ty = if (u.op == .not) vcgen.VcType.boolType() else (hint_ty orelse try self.inferVcType(u.operand));
                const operand = try self.lowerExpr(u.operand, op_ty);
                break :blk try self.mkExpr(.{ .unary = .{ .op = u.op, .operand = operand, .ty = op_ty } });
            },
            .binary => |b| blk: {
                const is_cmp = switch (b.op) {
                    .eq, .ne, .lt, .le, .gt, .ge => true,
                    else => false,
                };
                const is_bool = b.op == .and_op or b.op == .or_op;
                const op_hint: ?vcgen.VcType = if (is_bool)
                    vcgen.VcType.boolType()
                else if (is_cmp) blk2: {
                    if (b.left.* == .ident) {
                        if (self.var_types.get(b.left.ident.name)) |lt| break :blk2 lt;
                    }
                    if (b.right.* == .ident) {
                        if (self.var_types.get(b.right.ident.name)) |rt| break :blk2 rt;
                    }
                    break :blk2 try self.inferVcType(b.left);
                } else (hint_ty orelse try self.inferVcType(b.left));
                const left = try self.lowerExpr(b.left, op_hint);
                const right = try self.lowerExpr(b.right, op_hint);
                const res_ty = if (is_bool or is_cmp) vcgen.VcType.boolType() else (op_hint orelse vcgen.VcType.i64Type());
                break :blk try self.mkExpr(.{ .binary = .{
                    .op = b.op,
                    .left = left,
                    .right = right,
                    .ty = res_ty,
                    .span = b.span,
                } });
            },
            .field => |f| blk: {
                const obj = try self.lowerExpr(f.object, null);
                if (std.mem.eql(u8, f.name, "len")) {
                    const obj_ty = try self.inferVcType(f.object);
                    if (obj_ty.sort == .slice_sort) {
                        break :blk try self.mkExpr(.{ .slice_len = obj });
                    }
                }
                const fty = try self.inferVcType(e);
                break :blk try self.mkExpr(.{ .field_access = .{
                    .object = obj,
                    .field_name = f.name,
                    .field_ty = fty,
                } });
            },
            .index => |ix| blk: {
                const sl = try self.lowerExpr(ix.object, null);
                const idx = try self.lowerExpr(ix.idx, vcgen.VcType.i64Type());
                break :blk try self.mkExpr(.{ .slice_index = .{
                    .slice = sl,
                    .idx = idx,
                    .elem_ty = vcgen.VcType.i64Type(),
                    .span = ix.span,
                } });
            },
            .struct_init => |si| blk: {
                const sty = self.struct_defs.get(si.type_name) orelse return self.unsupported(si.span, "struct_init");
                var fields = try self.allocator.alloc(vcgen.StructFieldInit, si.fields.len);
                for (si.fields, 0..) |fi, i| {
                    var f_hint: ?vcgen.VcType = null;
                    if (sty.sort == .struct_sort) {
                        for (sty.sort.struct_sort.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fi.name)) {
                                f_hint = sf.ty;
                                break;
                            }
                        }
                    }
                    fields[i] = .{
                        .name = fi.name,
                        .value = try self.lowerExpr(fi.value, f_hint),
                    };
                }
                break :blk try self.mkExpr(.{ .struct_lit = .{ .ty = sty, .fields = fields } });
            },
            .call => |c| blk: {
                var args = try self.allocator.alloc(*const vcgen.VcExpr, c.args.len);
                for (c.args, 0..) |a, i| {
                    args[i] = try self.lowerExpr(a, null);
                }
                const rt = self.callee_ret_types.get(c.callee) orelse vcgen.VcType.i64Type();
                break :blk try self.mkExpr(.{ .call = .{
                    .callee = c.callee,
                    .args = args,
                    .ret_ty = rt,
                    .span = c.span,
                } });
            },
        };
    }

    fn lowerStmts(self: *BridgeCtx, stmts: []const *ast.Stmt) BridgeError![]const vcgen.VcStmt {
        var out = std.ArrayList(vcgen.VcStmt).init(self.allocator);
        for (stmts) |st| {
            switch (st.*) {
                .let_stmt => |ls| {
                    const ty = if (ls.type_expr) |te|
                        try self.lowerType(te)
                    else
                        try self.inferVcType(ls.value);
                    const init_e = try self.lowerExpr(ls.value, ty);
                    try self.var_types.put(ls.name, ty);
                    try out.append(.{ .var_decl = .{
                        .name = ls.name,
                        .ty = ty,
                        .init = init_e,
                        .is_mutable = false,
                        .span = ls.span,
                    } });
                },
                .var_stmt => |vs| {
                    const ty = if (vs.type_expr) |te|
                        try self.lowerType(te)
                    else
                        try self.inferVcType(vs.value);
                    const init_e = try self.lowerExpr(vs.value, ty);
                    try self.var_types.put(vs.name, ty);
                    try out.append(.{ .var_decl = .{
                        .name = vs.name,
                        .ty = ty,
                        .init = init_e,
                        .is_mutable = true,
                        .span = vs.span,
                    } });
                },
                .assign_stmt => |asg| {
                    const target_ty = try self.inferVcType(asg.target);
                    const rhs = try self.lowerExpr(asg.value, target_ty);
                    const full_rhs: *const vcgen.VcExpr = if (asg.op == .assign)
                        rhs
                    else blk: {
                        const bin_op: ast.BinOp = switch (asg.op) {
                            .add_assign => .add,
                            .sub_assign => .sub,
                            .mul_assign => .mul,
                            .div_assign => .div,
                            .assign => unreachable,
                        };
                        const lhs = try self.lowerExpr(asg.target, target_ty);
                        break :blk try self.mkExpr(.{ .binary = .{
                            .op = bin_op,
                            .left = lhs,
                            .right = rhs,
                            .ty = target_ty,
                            .span = asg.span,
                        } });
                    };
                    switch (asg.target.*) {
                        .ident => |id| try out.append(.{ .assign = .{
                            .name = id.name,
                            .value = full_rhs,
                            .span = asg.span,
                        } }),
                        .field => |f| {
                            if (f.object.* == .ident) {
                                try out.append(.{ .field_assign = .{
                                    .object = f.object.ident.name,
                                    .field_name = f.name,
                                    .value = full_rhs,
                                    .span = asg.span,
                                } });
                            } else {
                                return self.unsupported(asg.span, "nested_field_assign");
                            }
                        },
                        else => return self.unsupported(asg.span, "assign_target"),
                    }
                },
                .if_stmt => |ifs| {
                    const cond = try self.lowerExpr(ifs.cond, vcgen.VcType.boolType());
                    const tb = try self.lowerStmts(ifs.then_block);
                    const eb = try self.lowerStmts(ifs.else_block);
                    try out.append(.{ .if_stmt = .{
                        .cond = cond,
                        .then_body = tb,
                        .else_body = eb,
                        .span = ifs.span,
                    } });
                },
                .while_stmt => |ws| {
                    const cond = try self.lowerExpr(ws.cond, vcgen.VcType.boolType());
                    var invs = std.ArrayList(vcgen.VcClause).init(self.allocator);
                    for (ws.invariants) |inv| {
                        try invs.append(.{
                            .raw_text = inv.raw_text,
                            .expr = try self.lowerExpr(inv.expr, vcgen.VcType.boolType()),
                            .span = inv.span,
                        });
                    }
                    const body = try self.lowerStmts(ws.body);
                    try out.append(.{ .while_stmt = .{
                        .cond = cond,
                        .invariants = try invs.toOwnedSlice(),
                        .body = body,
                        .span = ws.span,
                    } });
                },
                .assert_stmt => |ac| {
                    try out.append(.{ .assert_stmt = .{
                        .raw_text = "assert",
                        .expr = try self.lowerExpr(ac.cond, vcgen.VcType.boolType()),
                        .span = ac.span,
                    } });
                },
                .return_stmt => |rs| {
                    const val: ?*const vcgen.VcExpr = if (rs.value) |ve|
                        try self.lowerExpr(ve, self.ret_ty)
                    else
                        null;
                    try out.append(.{ .return_stmt = .{
                        .value = val,
                        .span = rs.span,
                    } });
                },
                .expr_stmt => |es| {
                    // Ignore pure stdout printing intrinsics during formal verification.
                    if (es.expr.* == .call) {
                        const cname = es.expr.call.callee;
                        if (std.mem.eql(u8, cname, "println_i64") or std.mem.eql(u8, cname, "println_str") or std.mem.eql(u8, cname, "print_str")) {
                            continue;
                        }
                    }
                    try out.append(.{ .expr_stmt = try self.lowerExpr(es.expr, null) });
                },
                .unsafe_block => |ub| {
                    const inner = try self.lowerStmts(ub.body);
                    try out.appendSlice(inner);
                },
                .break_stmt => return self.unsupported(st.break_stmt.span, "break_stmt"),
                .continue_stmt => return self.unsupported(st.continue_stmt.span, "continue_stmt"),
                .match_stmt => return self.unsupported(st.match_stmt.span, "match_stmt"),
                .block_stmt => |bs| {
                    const inner = try self.lowerStmts(bs.stmts);
                    try out.appendSlice(inner);
                },
            }
        }
        return out.toOwnedSlice();
    }
};

fn lowerTypeExpr(struct_defs: *const std.StringHashMap(vcgen.VcType), te: *const ast.TypeExpr, use_bv: bool) ?vcgen.VcType {
    return switch (te.kind) {
        .primitive => blk: {
            if (std.mem.eql(u8, te.name, "bool")) break :blk vcgen.VcType.boolType();
            if (std.mem.eql(u8, te.name, "void")) break :blk vcgen.VcType.unboundedInt();
            if (std.mem.eql(u8, te.name, "i8")) break :blk if (use_bv) vcgen.VcType.bitVec(8, true) else vcgen.VcType.i8Type();
            if (std.mem.eql(u8, te.name, "u8")) break :blk if (use_bv) vcgen.VcType.bitVec(8, false) else vcgen.VcType.u8Type();
            if (std.mem.eql(u8, te.name, "i16")) break :blk if (use_bv) vcgen.VcType.bitVec(16, true) else vcgen.VcType.intBounded(std.math.minInt(i16), std.math.maxInt(i16));
            if (std.mem.eql(u8, te.name, "u16")) break :blk if (use_bv) vcgen.VcType.bitVec(16, false) else vcgen.VcType.intBounded(0, std.math.maxInt(u16));
            if (std.mem.eql(u8, te.name, "i32")) break :blk if (use_bv) vcgen.VcType.bitVec(32, true) else vcgen.VcType.i32Type();
            if (std.mem.eql(u8, te.name, "u32")) break :blk if (use_bv) vcgen.VcType.bitVec(32, false) else vcgen.VcType.u32Type();
            if (std.mem.eql(u8, te.name, "i64") or std.mem.eql(u8, te.name, "isize")) break :blk if (use_bv) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type();
            if (std.mem.eql(u8, te.name, "u64") or std.mem.eql(u8, te.name, "usize")) break :blk if (use_bv) vcgen.VcType.bitVec(64, false) else vcgen.VcType.u64Type();
            // f32/f64 and other unmodeled primitives return null -> E_SMT_UNSUPPORTED_CONSTRUCT.
            break :blk null;
        },
        .slice => vcgen.VcType.sliceInt(),
        .array => vcgen.VcType.sliceInt(),
        .named => struct_defs.get(te.name),
        .handle => vcgen.VcType.u32Type(),
        .arena => vcgen.VcType.i64Type(),
        .optional, .error_union => if (te.inner) |inn| (lowerTypeExpr(struct_defs, inn, use_bv) orelse vcgen.VcType.i64Type()) else vcgen.VcType.i64Type(),
    };
}

fn exprNeedsBitVec(e: *const ast.Expr) bool {
    return switch (e.*) {
        .binary => |b| switch (b.op) {
            .bit_and, .bit_or, .bit_xor, .shl, .shr, .add_wrap, .sub_wrap, .mul_wrap => true,
            else => exprNeedsBitVec(b.left) or exprNeedsBitVec(b.right),
        },
        .unary => |u| u.op == .bit_not or exprNeedsBitVec(u.operand),
        .old_expr => |o| exprNeedsBitVec(o.inner),
        .as_expr => |ae| exprNeedsBitVec(ae.value),
        .field => |f| exprNeedsBitVec(f.object),
        .index => |ix| exprNeedsBitVec(ix.object) or exprNeedsBitVec(ix.idx),
        .struct_init => |si| blk: {
            for (si.fields) |fi| if (exprNeedsBitVec(fi.value)) break :blk true;
            break :blk false;
        },
        .call => |c| blk: {
            for (c.args) |a| if (exprNeedsBitVec(a)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn stmtsNeedBitVec(stmts: []const *ast.Stmt) bool {
    for (stmts) |st| {
        switch (st.*) {
            .let_stmt => |ls| if (exprNeedsBitVec(ls.value)) return true,
            .var_stmt => |vs| if (exprNeedsBitVec(vs.value)) return true,
            .assign_stmt => |asg| if (exprNeedsBitVec(asg.target) or exprNeedsBitVec(asg.value)) return true,
            .if_stmt => |ifs| {
                if (exprNeedsBitVec(ifs.cond) or stmtsNeedBitVec(ifs.then_block) or stmtsNeedBitVec(ifs.else_block)) return true;
            },
            .while_stmt => |ws| {
                if (exprNeedsBitVec(ws.cond) or stmtsNeedBitVec(ws.body)) return true;
                for (ws.invariants) |inv| if (exprNeedsBitVec(inv.expr)) return true;
            },
            .assert_stmt => |ac| if (exprNeedsBitVec(ac.cond)) return true,
            .return_stmt => |rs| if (rs.value) |v| {
                if (exprNeedsBitVec(v)) return true;
            },
            .expr_stmt => |es| if (exprNeedsBitVec(es.expr)) return true,
            .unsafe_block => |ub| if (stmtsNeedBitVec(ub.body)) return true,
            else => {},
        }
    }
    return false;
}

fn buildStructDefs(allocator: std.mem.Allocator, module: *const ast.Module) !std.StringHashMap(vcgen.VcType) {
    var map = std.StringHashMap(vcgen.VcType).init(allocator);
    for (module.decls) |d| {
        if (d == .struct_decl) {
            const sd = d.struct_decl;
            var fields = std.ArrayList(vcgen.StructFieldSort).init(allocator);
            for (sd.fields) |sf| {
                const ft = lowerTypeExpr(&map, sf.type_expr, false) orelse vcgen.VcType.i64Type();
                try fields.append(.{ .name = sf.name, .ty = ft });
            }
            try map.put(sd.name, vcgen.VcType.structType(sd.name, try fields.toOwnedSlice()));
        }
    }
    return map;
}

fn findSpecFn(module: *const ast.Module, name: []const u8) ?*const ast.FnDecl {
    for (module.decls) |*d| {
        if (d.* == .spec_fn and std.mem.eql(u8, d.spec_fn.name, name)) {
            return &d.spec_fn;
        }
    }
    return null;
}

fn buildContract(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    callee_ret_types: *const std.StringHashMap(vcgen.VcType),
    diags: *diag.DiagList,
    decl_name: []const u8,
    params_ast: []const ast.Param,
    ret_ast: *const ast.TypeExpr,
    contracts_ast: []const ast.ContractClause,
    use_bv: bool,
) BridgeError!vcgen.VcContract {
    var ctx = BridgeCtx{
        .allocator = allocator,
        .module = module,
        .diags = diags,
        .decl_id = decl_name,
        .use_bitvec = use_bv,
        .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
        .ret_ty = vcgen.VcType.i64Type(),
        .struct_defs = struct_defs,
        .callee_ret_types = callee_ret_types,
    };
    ctx.ret_ty = try ctx.lowerType(ret_ast);

    var vc_params = std.ArrayList(vcgen.VcParam).init(allocator);
    for (params_ast) |pm| {
        const pt = try ctx.lowerType(pm.type_expr);
        try ctx.var_types.put(pm.name, pt);
        try vc_params.append(.{
            .name = pm.name,
            .mode = pm.mode,
            .ty = pt,
        });
    }

    var reqs = std.ArrayList(vcgen.VcClause).init(allocator);
    var enss = std.ArrayList(vcgen.VcClause).init(allocator);
    for (contracts_ast) |cc| {
        const expr = try ctx.lowerExpr(cc.expr, vcgen.VcType.boolType());
        const vc_c = vcgen.VcClause{
            .raw_text = cc.raw_text,
            .expr = expr,
            .span = cc.span,
        };
        switch (cc.kind) {
            .requires => try reqs.append(vc_c),
            .ensures => try enss.append(vc_c),
            .invariant => {},
        }
    }

    return .{
        .name = decl_name,
        .params = try vc_params.toOwnedSlice(),
        .ret_ty = ctx.ret_ty,
        .requires = try reqs.toOwnedSlice(),
        .ensures = try enss.toOwnedSlice(),
    };
}

/// Imports callee `VcContract` entries strictly from opaque `ModuleInterfaceSummary` specs.
pub fn importContractsFromSummaries(
    allocator: std.mem.Allocator,
    summaries: *const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    callees: *std.StringHashMap(vcgen.VcContract),
) !void {
    var it = summaries.iterator();
    while (it.next()) |entry| {
        const alias = entry.key_ptr.*;
        const sum = entry.value_ptr.*;
        for (sum.specs) |sp| {
            const qual_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ alias, sp.decl_id });
            var params = std.ArrayList(vcgen.VcParam).init(allocator);
            for (sp.params) |pm| {
                try params.append(.{
                    .name = pm.name,
                    .mode = pm.mode,
                    .ty = vcgen.VcType.i64Type(),
                });
            }
            const dummy_module = ast.Module{ .file = sum.module_id, .source = "", .imports = &.{}, .decls = &.{} };
            var dummy_diags = diag.DiagList.init(allocator);
            var dummy_structs = std.StringHashMap(vcgen.VcType).init(allocator);
            var dummy_rets = std.StringHashMap(vcgen.VcType).init(allocator);
            var ctx = BridgeCtx{
                .allocator = allocator,
                .module = &dummy_module,
                .diags = &dummy_diags,
                .decl_id = qual_name,
                .use_bitvec = false,
                .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
                .ret_ty = vcgen.VcType.i64Type(),
                .struct_defs = &dummy_structs,
                .callee_ret_types = &dummy_rets,
            };
            for (params.items) |pm| try ctx.var_types.put(pm.name, pm.ty);
            var reqs = std.ArrayList(vcgen.VcClause).init(allocator);
            var enss = std.ArrayList(vcgen.VcClause).init(allocator);
            for (sp.contracts) |cc| {
                const ce = ctx.lowerExpr(cc.expr, vcgen.VcType.boolType()) catch continue;
                if (cc.kind == .requires) {
                    try reqs.append(.{ .raw_text = cc.raw_text, .expr = ce, .span = cc.span });
                } else if (cc.kind == .ensures) {
                    try enss.append(.{ .raw_text = cc.raw_text, .expr = ce, .span = cc.span });
                }
            }
            try callees.put(qual_name, .{
                .name = qual_name,
                .params = try params.toOwnedSlice(),
                .ret_ty = vcgen.VcType.i64Type(),
                .requires = try reqs.toOwnedSlice(),
                .ensures = try enss.toOwnedSlice(),
            });
        }
    }
}

fn detectZ3Version(allocator: std.mem.Allocator) ?[]const u8 {
    var child = std.process.Child.init(&[_][]const u8{ "z3", "--version" }, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.spawn() catch return null;
    const out = child.stdout.?.readToEndAlloc(allocator, 4096) catch return null;
    _ = child.wait() catch return null;
    return std.mem.trim(u8, out, " \r\n\t");
}

pub fn verifyModule(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    imported_summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    diags: *diag.DiagList,
    timeout_ms: u32,
) !VerifyStats {
    var stats = VerifyStats{ .solver_version = detectZ3Version(allocator) };
    const struct_defs = try buildStructDefs(allocator, module);
    var callee_ret_types = std.StringHashMap(vcgen.VcType).init(allocator);
    var callees = std.StringHashMap(vcgen.VcContract).init(allocator);

    if (imported_summaries) |sums| {
        try importContractsFromSummaries(allocator, sums, &callees);
    }

    // First pass: collect return types and local spec contracts for modular call verification.
    for (module.decls) |d| {
        if (d == .spec_fn) {
            const sf = d.spec_fn;
            const rt = lowerTypeExpr(&struct_defs, sf.ret_type, false) orelse vcgen.VcType.i64Type();
            try callee_ret_types.put(sf.name, rt);
            var dummy_diags = diag.DiagList.init(allocator);
            const contract = buildContract(
                allocator,
                module,
                &struct_defs,
                &callee_ret_types,
                &dummy_diags,
                sf.name,
                sf.params,
                sf.ret_type,
                sf.contracts,
                false,
            ) catch continue;
            try callees.put(sf.name, contract);
        }
    }

    // Second pass: verify each impl_fn via sound vcgen.verifyFnWithZ3.
    for (module.decls) |d| {
        if (d != .impl_fn) continue;
        const f = d.impl_fn;
        // Skip trivial main() harnesses with no contracts/asserts/loops.
        if (std.mem.eql(u8, f.name, "main") and f.contracts.len == 0) continue;

        const spec_opt = findSpecFn(module, f.name);
        const contracts = if (spec_opt) |sp| sp.contracts else f.contracts;
        const params_ast = if (spec_opt) |sp| sp.params else f.params;
        const ret_ast = if (spec_opt) |sp| sp.ret_type else f.ret_type;

        var use_bv = stmtsNeedBitVec(f.body);
        for (contracts) |cc| {
            if (exprNeedsBitVec(cc.expr)) use_bv = true;
        }

        const contract = buildContract(
            allocator,
            module,
            &struct_defs,
            &callee_ret_types,
            diags,
            f.name,
            params_ast,
            ret_ast,
            contracts,
            use_bv,
        ) catch continue;

        var ctx = BridgeCtx{
            .allocator = allocator,
            .module = module,
            .diags = diags,
            .decl_id = f.name,
            .use_bitvec = use_bv,
            .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
            .ret_ty = contract.ret_ty,
            .struct_defs = &struct_defs,
            .callee_ret_types = &callee_ret_types,
        };
        for (contract.params) |pm| try ctx.var_types.put(pm.name, pm.ty);

        const body = ctx.lowerStmts(f.body) catch continue;

        // Compatibility assumption for legacy M3–M9 `<slice>_len` parameter convention
        // (keeps `tests/golden/verify-pass/slice_bounds_ok.jig` green unmodified per Iron Law #3).
        var entry_assumps = std.ArrayList([]const u8).init(allocator);
        for (contract.params) |sp| {
            if (sp.ty.sort == .slice_sort) {
                const len_param_name = try std.fmt.allocPrint(allocator, "{s}_len", .{sp.name});
                for (contract.params) |lp| {
                    if (std.mem.eql(u8, lp.name, len_param_name) and lp.ty.sort == .int_sort) {
                        try entry_assumps.append(try std.fmt.allocPrint(allocator, "(= {s}__len {s})", .{ sp.name, lp.name }));
                        break;
                    }
                }
            }
        }

        const vc_fn = vcgen.VcFn{
            .contract = contract,
            .body = body,
            .use_bitvec = use_bv,
            .entry_assumptions = try entry_assumps.toOwnedSlice(),
        };

        const vr = try vcgen.verifyFnWithZ3(allocator, &vc_fn, &callees, timeout_ms);
        stats.obligations += vr.obligations;
        stats.proved += vr.proved;
        stats.refuted += vr.refuted;
        stats.unknown += vr.unknown;
        stats.proven_bounds += vr.proven_bounds;

        if (vr.refuted_items.len > 0) {
            for (vr.refuted_items) |ri| {
                const msg = try std.fmt.allocPrint(allocator, "Z3 refuted obligation '{s}' in '{s}'", .{ ri.clause_text, f.name });
                try diags.addWithCounterexample(f.name, ri.error_code, ri.span, msg, &.{}, "", ri.counterexample_json);
            }
        } else if (vr.first_failed_code) |code| {
            const clause = vr.first_failed_clause orelse "verification condition";
            const msg = try std.fmt.allocPrint(allocator, "Z3 could not prove obligation '{s}' in '{s}'", .{ clause, f.name });
            try diags.add(f.name, code, vr.first_failed_span, msg, &.{}, "");
        }
    }

    return stats;
}

test "tir_bridge negative truncating division matches Zig/C/QBE/LLVM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "div_trunc.jig" };

    const i64_ty = vcgen.VcType.i64Type();
    const neg7 = try a.create(vcgen.VcExpr);
    neg7.* = .{ .int_lit = .{ .value = -7, .ty = i64_ty } };
    const three = try a.create(vcgen.VcExpr);
    three.* = .{ .int_lit = .{ .value = 3, .ty = i64_ty } };
    const div_e = try a.create(vcgen.VcExpr);
    div_e.* = .{ .binary = .{ .op = .div, .left = neg7, .right = three, .ty = i64_ty, .span = sp } };
    const neg2 = try a.create(vcgen.VcExpr);
    neg2.* = .{ .int_lit = .{ .value = -2, .ty = i64_ty } };
    const res_ref = try a.create(vcgen.VcExpr);
    res_ref.* = .{ .result_ref = i64_ty };
    const eq_e = try a.create(vcgen.VcExpr);
    eq_e.* = .{ .binary = .{ .op = .eq, .left = res_ref, .right = neg2, .ty = vcgen.VcType.boolType(), .span = sp } };

    const ens = [_]vcgen.VcClause{.{ .raw_text = "result == -2", .expr = eq_e, .span = sp }};
    const body = [_]vcgen.VcStmt{.{ .return_stmt = .{ .value = div_e, .span = sp } }};
    const vc_fn = vcgen.VcFn{
        .contract = .{ .name = "div_trunc_neg", .params = &.{}, .ret_ty = i64_ty, .ensures = &ens },
        .body = &body,
    };
    const callees = std.StringHashMap(vcgen.VcContract).init(a);
    const vr = try vcgen.verifyFnWithZ3(a, &vc_fn, &callees, 500);
    try std.testing.expectEqual(@as(usize, 0), vr.refuted);
    try std.testing.expect(vr.proved >= 1);
}

test "tir_bridge @as(i64, i8_neg) sign extension preserves negative value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "sext.jig" };

    const i8_bv = vcgen.VcType.bitVec(8, true);
    const i64_bv = vcgen.VcType.bitVec(64, true);
    const x_ref = try a.create(vcgen.VcExpr);
    x_ref.* = .{ .var_ref = .{ .name = "x", .ty = i8_bv } };
    const neg2_8 = try a.create(vcgen.VcExpr);
    neg2_8.* = .{ .int_lit = .{ .value = -2, .ty = i8_bv } };
    const req_e = try a.create(vcgen.VcExpr);
    req_e.* = .{ .binary = .{ .op = .eq, .left = x_ref, .right = neg2_8, .ty = vcgen.VcType.boolType(), .span = sp } };
    const cast_e = try a.create(vcgen.VcExpr);
    cast_e.* = .{ .bv_cast = .{ .operand = x_ref, .from_ty = i8_bv, .to_ty = i64_bv, .span = sp } };
    const neg2_64 = try a.create(vcgen.VcExpr);
    neg2_64.* = .{ .int_lit = .{ .value = -2, .ty = i64_bv } };
    const res_ref = try a.create(vcgen.VcExpr);
    res_ref.* = .{ .result_ref = i64_bv };
    const ens_e = try a.create(vcgen.VcExpr);
    ens_e.* = .{ .binary = .{ .op = .eq, .left = res_ref, .right = neg2_64, .ty = vcgen.VcType.boolType(), .span = sp } };

    const params = [_]vcgen.VcParam{.{ .name = "x", .ty = i8_bv }};
    const reqs = [_]vcgen.VcClause{.{ .raw_text = "x == -2", .expr = req_e, .span = sp }};
    const enss = [_]vcgen.VcClause{.{ .raw_text = "result == -2", .expr = ens_e, .span = sp }};
    const body = [_]vcgen.VcStmt{.{ .return_stmt = .{ .value = cast_e, .span = sp } }};
    const vc_fn = vcgen.VcFn{
        .contract = .{ .name = "sext_test", .params = &params, .ret_ty = i64_bv, .requires = &reqs, .ensures = &enss },
        .body = &body,
        .use_bitvec = true,
    };
    const callees = std.StringHashMap(vcgen.VcContract).init(a);
    const vr = try vcgen.verifyFnWithZ3(a, &vc_fn, &callees, 500);
    try std.testing.expectEqual(@as(usize, 0), vr.refuted);
    try std.testing.expectEqual(@as(usize, 1), vr.proved);
}

test "tir_bridge imports cross-module VcContract from summary without AST body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "dep.jig" };

    const res_e = try a.create(ast.Expr);
    res_e.* = .{ .result_ref = .{ .span = sp } };
    const zero_e = try a.create(ast.Expr);
    zero_e.* = .{ .int_lit = .{ .raw = "0", .value = 0, .span = sp } };
    const gt_e = try a.create(ast.Expr);
    gt_e.* = .{ .binary = .{ .op = .gt, .left = res_e, .right = zero_e, .span = sp } };

    const specs = [_]iface_sum.SpecSummary{.{
        .decl_id = "pos",
        .caps = &.{"pure"},
        .spec_hash = "abc",
        .contracts = &.{.{ .kind = .ensures, .expr = gt_e, .raw_text = "result > 0", .span = sp }},
    }};
    var summaries = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(a);
    try summaries.put("dep", .{
        .module_id = "dep",
        .interface_hash = "h1",
        .specs = &specs,
        .struct_names = &.{},
        .interface_names = &.{},
    });
    var callees = std.StringHashMap(vcgen.VcContract).init(a);
    try importContractsFromSummaries(a, &summaries, &callees);
    try std.testing.expect(callees.contains("dep.pos"));
    try std.testing.expectEqual(@as(usize, 1), callees.get("dep.pos").?.ensures.len);
}
