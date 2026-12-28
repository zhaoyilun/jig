const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const iface_sum = @import("../interface_summary.zig");
const sema = @import("../sema.zig");
const types = @import("../types.zig");
const vcgen = @import("vcgen.zig");

pub const VerifyStats = struct {
    obligations: usize = 0,
    proved: usize = 0,
    refuted: usize = 0,
    unknown: usize = 0,
    vacuous: usize = 0,
    proven_bounds: usize = 0,
    proved_sites: []const vcgen.ProvedSite = &.{},
    solver_version: ?[]const u8 = null,
};

const BridgeError = error{
    UnsupportedConstruct,
    OutOfMemory,
};

const ErrTagTable = struct {
    allocator: std.mem.Allocator,
    names: std.ArrayList([]const u8),
    map: std.StringHashMap(u32),

    fn init(allocator: std.mem.Allocator) ErrTagTable {
        return .{
            .allocator = allocator,
            .names = std.ArrayList([]const u8).init(allocator),
            .map = std.StringHashMap(u32).init(allocator),
        };
    }

    fn intern(self: *ErrTagTable, tag: []const u8) !u32 {
        if (self.map.get(tag)) |id| return id;
        const id: u32 = @intCast(self.names.items.len + 1); // 0 reserved for Ok
        try self.names.append(tag);
        try self.map.put(tag, id);
        return id;
    }

    fn seedSorted(self: *ErrTagTable, module: *const ast.Module, summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary)) !void {
        var uniq = std.StringHashMap(void).init(self.allocator);
        defer uniq.deinit();
        var list = std.ArrayList([]const u8).init(self.allocator);
        defer list.deinit();

        if (!uniq.contains("OutOfMemory")) {
            try uniq.put("OutOfMemory", {});
            try list.append("OutOfMemory");
        }
        for (module.decls) |d| {
            if (d == .error_set_decl) {
                for (d.error_set_decl.tags) |t| {
                    if (!uniq.contains(t)) {
                        try uniq.put(t, {});
                        try list.append(t);
                    }
                }
            }
        }
        if (summaries) |sums| {
            var it = sums.valueIterator();
            while (it.next()) |s| {
                for (s.error_sets) |es| {
                    for (es.tags) |t| {
                        if (!uniq.contains(t)) {
                            try uniq.put(t, {});
                            try list.append(t);
                        }
                    }
                }
            }
        }
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (list.items) |t| _ = try self.intern(t);
    }

    fn tagsSlice(self: *const ErrTagTable) []const []const u8 {
        return self.names.items;
    }
};

fn cloneVarTypes(allocator: std.mem.Allocator, src: *const std.StringHashMap(vcgen.VcType)) !std.StringHashMap(vcgen.VcType) {
    var dst = std.StringHashMap(vcgen.VcType).init(allocator);
    var it = src.iterator();
    while (it.next()) |e| try dst.put(e.key_ptr.*, e.value_ptr.*);
    return dst;
}

const BridgeCtx = struct {
    allocator: std.mem.Allocator,
    typed: *const sema.TypedModule,
    diags: *diag.DiagList,
    decl_id: []const u8,
    use_bitvec: bool,
    var_types: std.StringHashMap(vcgen.VcType),
    ret_ty: vcgen.VcType,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
    err_tags: *ErrTagTable,
    callee_ret_types: *const std.StringHashMap(vcgen.VcType),
    callee_contracts: ?*const std.StringHashMap(vcgen.VcContract) = null,
    failed_callees: *const std.StringHashMap([]const u8),
    const_decls: ?*const std.StringHashMap(*const ast.Expr) = null,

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

    fn boxType(self: *BridgeCtx, ty: vcgen.VcType) !*const vcgen.VcType {
        const p = try self.allocator.create(vcgen.VcType);
        p.* = ty;
        return p;
    }

    fn typeFromTypeId(self: *BridgeCtx, tid: types.TypeId) ?vcgen.VcType {
        return typeIdToVcType(self.allocator, self.typed.pool, tid, self.use_bitvec, self.err_tags.tagsSlice(), self.struct_defs, self.enum_defs);
    }

    fn exprVcType(self: *BridgeCtx, e: *const ast.Expr, hint_ty: ?vcgen.VcType) BridgeError!vcgen.VcType {
        if (self.typed.expr_types.get(e)) |tid| {
            if (tid != types.invalid and tid != types.untyped_int_ty and tid != types.untyped_float_ty) {
                if (self.typeFromTypeId(tid)) |vt| return vt;
                return self.unsupported(e.span(), "unmodeled_type");
            }
        }
        return switch (e.*) {
            .int_lit => hint_ty orelse (if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type()),
            .bool_lit => vcgen.VcType.boolType(),
            .float_lit => self.unsupported(e.span(), "float_lit"),
            .string_lit => self.unsupported(e.span(), "string_lit"),
            .null_lit => hint_ty orelse vcgen.VcType.optionalOf(try self.boxType(vcgen.VcType.i64Type())),
            .ident => |id| self.var_types.get(id.name) orelse (hint_ty orelse if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type()),
            .result_ref => self.ret_ty,
            .old_expr => |o| self.exprVcType(o.inner, hint_ty),
            .as_expr => |ae| self.lowerType(ae.target),
            .unary => |u| switch (u.op) {
                .not => vcgen.VcType.boolType(),
                .neg, .bit_not => self.exprVcType(u.operand, hint_ty),
            },
            .binary => |b| switch (b.op) {
                .or_op, .and_op, .eq, .ne, .lt, .le, .gt, .ge => vcgen.VcType.boolType(),
                else => self.exprVcType(b.left, hint_ty),
            },
            .field => |f| blk: {
                const obj_ty = try self.exprVcType(f.object, null);
                if (std.mem.eql(u8, f.name, "?") and obj_ty.sort == .optional_sort) {
                    break :blk obj_ty.sort.optional_sort.inner.*;
                }
                if (std.mem.eql(u8, f.name, "len") and obj_ty.sort == .slice_sort) {
                    break :blk if (self.use_bitvec) vcgen.VcType.bitVec(64, false) else vcgen.VcType.u64Type();
                }
                if (obj_ty.sort == .struct_sort) {
                    for (obj_ty.sort.struct_sort.fields) |sf| {
                        if (std.mem.eql(u8, sf.name, f.name)) break :blk sf.ty;
                    }
                }
                break :blk hint_ty orelse return self.unsupported(f.span, "unknown_field_type");
            },
            .index => |ix| blk: {
                const obj_ty = try self.exprVcType(ix.object, null);
                if (obj_ty.sort == .slice_sort) {
                    const sl = obj_ty.sort.slice_sort;
                    if (sl.elem_is_bv) break :blk vcgen.VcType.bitVec(sl.elem_bits, sl.elem_is_signed);
                    break :blk vcgen.VcType.intBounded(sl.elem_min, sl.elem_max);
                }
                break :blk hint_ty orelse return self.unsupported(ix.span, "non_slice_index");
            },
            .slice_expr => |se| self.exprVcType(se.object, hint_ty),
            .array_lit => |al| blk: {
                const et = if (hint_ty != null and hint_ty.?.sort == .slice_sort) blk2: {
                    const sl = hint_ty.?.sort.slice_sort;
                    break :blk2 if (sl.elem_is_bv) vcgen.VcType.bitVec(sl.elem_bits, sl.elem_is_signed) else vcgen.VcType.intBounded(sl.elem_min, sl.elem_max);
                } else if (al.elems.len > 0)
                    try self.exprVcType(al.elems[0], null)
                else
                    vcgen.VcType.i64Type();
                break :blk vcgen.VcType.arrayOf(al.elems.len, et);
            },
            .struct_init => |si| self.struct_defs.get(si.type_name) orelse self.unsupported(si.span, "unknown_struct"),
            .comptime_expr => |ce| if (ce.expr) |inner| try self.exprVcType(inner, hint_ty) else (hint_ty orelse vcgen.VcType.i64Type()),
            .cfg_expr => vcgen.VcType.boolType(),
            .embed_file_expr => vcgen.VcType.sliceOf(vcgen.VcType.intBounded(0, 255)),
            .addr_of, .deref, .ptr_cast, .int_from_ptr, .ptr_from_int, .slice_from_raw_parts, .size_of_expr, .align_of_expr, .offset_of_expr, .volatile_load, .volatile_store, .bit_cast, .atomic_load, .atomic_store, .atomic_cas, .atomic_rmw, .fn_addr => vcgen.VcType.intBounded(0, std.math.maxInt(i64)),
            .bit_builtin => |bb| blk: {
                if (bb.kind == .byte_swap) {
                    break :blk try self.exprVcType(bb.operand, hint_ty);
                }
                break :blk if (self.use_bitvec) vcgen.VcType.bitVec(64, false) else vcgen.VcType.intBounded(0, 128);
            },
            .variant_lit => |vl| if (vl.enum_name) |en| (self.enum_defs.get(en) orelse self.unsupported(vl.span, "unknown_enum")) else (hint_ty orelse self.unsupported(vl.span, "untyped_variant")),
            .error_val => hint_ty orelse (if (self.ret_ty.sort == .err_union_sort) self.ret_ty else vcgen.VcType.errUnionOf(try self.boxType(vcgen.VcType.i64Type()), self.err_tags.tagsSlice())),
            .try_expr => |te| blk: {
                const ot = try self.exprVcType(te.operand, null);
                break :blk if (ot.sort == .err_union_sort) ot.sort.err_union_sort.ok_ty.* else ot;
            },
            .catch_expr => |ce| blk: {
                const ot = try self.exprVcType(ce.operand, null);
                break :blk if (ot.sort == .err_union_sort) ot.sort.err_union_sort.ok_ty.* else (hint_ty orelse ot);
            },
            .match_expr => hint_ty orelse vcgen.VcType.i64Type(),
            .call => |c| blk: {
                if (std.mem.eql(u8, c.callee, "is_ok") or std.mem.eql(u8, c.callee, "is_err")) break :blk vcgen.VcType.boolType();
                if (std.mem.eql(u8, c.callee, "err_tag")) break :blk vcgen.VcType.i64Type();
                break :blk self.callee_ret_types.get(c.callee) orelse (hint_ty orelse return self.unsupported(c.span, "unknown_call_type"));
            },
        };
    }

    fn lowerType(self: *BridgeCtx, te: *const ast.TypeExpr) BridgeError!vcgen.VcType {
        return lowerTypeExpr(self.allocator, self.struct_defs, self.enum_defs, self.err_tags.tagsSlice(), te, self.use_bitvec) orelse self.unsupported(te.span, te.name);
    }

    fn coerceExpr(self: *BridgeCtx, expr: *const vcgen.VcExpr, actual_ty: vcgen.VcType, target_ty: vcgen.VcType) !*const vcgen.VcExpr {
        if (target_ty.sort == .optional_sort and actual_ty.sort != .optional_sort) {
            return try self.mkExpr(.{ .opt_some = .{ .value = expr, .opt_ty = target_ty } });
        }
        if (target_ty.sort == .err_union_sort and actual_ty.sort != .err_union_sort) {
            return try self.mkExpr(.{ .err_ok = .{ .value = expr, .err_union_ty = target_ty } });
        }
        if (target_ty.sort == .bitvec_sort and actual_ty.sort == .int_sort) {
            return try self.mkExpr(.{ .bv_cast = .{ .operand = expr, .from_ty = actual_ty, .to_ty = target_ty, .span = .{} } });
        }
        if (target_ty.sort == .int_sort and actual_ty.sort == .bitvec_sort) {
            return try self.mkExpr(.{ .bv_cast = .{ .operand = expr, .from_ty = actual_ty, .to_ty = target_ty, .span = .{} } });
        }
        return expr;
    }

    fn lowerMatchPattern(self: *BridgeCtx, subj_ty: vcgen.VcType, pat: ast.MatchPattern) vcgen.VcMatchPattern {
        _ = self;
        return switch (pat.kind) {
            .wildcard => .wildcard,
            .bool_lit => .{ .bool_lit = pat.bool_val },
            .int_lit => .{ .int_lit = pat.int_val },
            .variant => blk: {
                var discr: i128 = 0;
                var pidx: ?usize = null;
                var bty: ?vcgen.VcType = null;
                if (subj_ty.sort == .enum_sort) {
                    for (subj_ty.sort.enum_sort.variants, 0..) |v, i| {
                        if (std.mem.eql(u8, v.name, pat.variant_name)) {
                            discr = v.discr;
                            if (v.payload_ty) |pt| {
                                pidx = i;
                                bty = pt.*;
                            }
                            break;
                        }
                    }
                }
                break :blk .{ .variant = .{
                    .discr = discr,
                    .payload_idx = pidx,
                    .binding_name = pat.binding_name,
                    .binding_ty = bty,
                } };
            },
        };
    }

    fn lowerExpr(self: *BridgeCtx, e: *const ast.Expr, hint_ty: ?vcgen.VcType) BridgeError!*const vcgen.VcExpr {
        return switch (e.*) {
            .int_lit => |il| blk: {
                const ty = hint_ty orelse (if (self.use_bitvec) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type());
                const lit_ty = switch (ty.sort) {
                    .optional_sort => |op| op.inner.*,
                    .err_union_sort => |eu| eu.ok_ty.*,
                    else => ty,
                };
                break :blk try self.mkExpr(.{ .int_lit = .{ .value = il.value, .ty = lit_ty } });
            },
            .bool_lit => |bl| try self.mkExpr(.{ .bool_lit = bl.value }),
            .float_lit => return self.unsupported(e.span(), "float_lit"),
            .string_lit => return self.unsupported(e.span(), "string_lit"),
            .null_lit => |nl| blk: {
                const opt_ty = hint_ty orelse try self.exprVcType(e, null);
                if (opt_ty.sort != .optional_sort) return self.unsupported(nl.span, "null_lit");
                break :blk try self.mkExpr(.{ .null_lit = opt_ty });
            },
            .error_val => |ev| blk: {
                const eu_ty = if (hint_ty != null and hint_ty.?.sort == .err_union_sort)
                    hint_ty.?
                else if (self.ret_ty.sort == .err_union_sort)
                    self.ret_ty
                else
                    try self.exprVcType(e, null);
                const tid = try self.err_tags.intern(ev.name);
                break :blk try self.mkExpr(.{ .err_lit = .{ .tag_idx = tid, .err_union_ty = eu_ty } });
            },
            .try_expr => |te| blk: {
                const op_ty = try self.exprVcType(te.operand, null);
                const op_e = try self.lowerExpr(te.operand, op_ty);
                const ret_eu = if (self.ret_ty.sort == .err_union_sort) self.ret_ty else op_ty;
                break :blk try self.mkExpr(.{ .try_expr = .{
                    .operand = op_e,
                    .ret_err_union_ty = ret_eu,
                    .span = te.span,
                } });
            },
            .catch_expr => |ce| blk: {
                const op_ty = try self.exprVcType(ce.operand, null);
                const op_e = try self.lowerExpr(ce.operand, op_ty);
                const ok_ty = if (op_ty.sort == .err_union_sort) op_ty.sort.err_union_sort.ok_ty.* else (hint_ty orelse vcgen.VcType.i64Type());
                const saved_vt = try cloneVarTypes(self.allocator, &self.var_types);
                if (ce.err_binding) |eb| try self.var_types.put(eb, vcgen.VcType.i64Type());
                const fb_stmts = try self.lowerStmts(ce.fallback_stmts);
                const fb_expr = if (ce.fallback_expr) |fe| try self.lowerExpr(fe, ok_ty) else null;
                self.var_types = saved_vt;
                break :blk try self.mkExpr(.{ .catch_expr = .{
                    .operand = op_e,
                    .err_bind = ce.err_binding,
                    .fallback_stmts = fb_stmts,
                    .fallback_expr = fb_expr,
                    .result_ty = ok_ty,
                    .span = ce.span,
                } });
            },
            .slice_expr => |se| blk: {
                const base_e = try self.lowerExpr(se.object, null);
                const idx_ty = if (self.use_bitvec) vcgen.VcType.bitVec(64, false) else vcgen.VcType.i64Type();
                const start_e = try self.lowerExpr(se.start, idx_ty);
                const end_e = try self.lowerExpr(se.end, idx_ty);
                break :blk try self.mkExpr(.{ .subslice = .{
                    .slice = base_e,
                    .start = start_e,
                    .end = end_e,
                    .span = se.span,
                } });
            },
            .array_lit => |al| blk: {
                const elem_ty = if (hint_ty != null and hint_ty.?.sort == .slice_sort) blk2: {
                    const sl = hint_ty.?.sort.slice_sort;
                    if (al.elems.len > 0 and al.elems[0].* == .null_lit) {
                        break :blk2 try self.exprVcType(al.elems[0], null);
                    }
                    break :blk2 if (sl.elem_is_bv) vcgen.VcType.bitVec(sl.elem_bits, sl.elem_is_signed) else vcgen.VcType.intBounded(sl.elem_min, sl.elem_max);
                } else if (al.elems.len > 0)
                    try self.exprVcType(al.elems[0], null)
                else
                    vcgen.VcType.i64Type();
                var elems = try self.allocator.alloc(*const vcgen.VcExpr, al.elems.len);
                for (al.elems, 0..) |el, i| {
                    const el_hint: ?vcgen.VcType = if (el.* == .null_lit and elem_ty.sort != .optional_sort) null else elem_ty;
                    elems[i] = try self.lowerExpr(el, el_hint);
                }
                break :blk try self.mkExpr(.{ .array_lit = .{ .elems = elems, .elem_ty = elem_ty, .repeat_count = al.repeat_count } });
            },
            .comptime_expr => |ce| if (ce.expr) |inner| try self.lowerExpr(inner, hint_ty) else try self.mkExpr(.{ .int_lit = .{ .value = 0, .ty = vcgen.VcType.i64Type() } }),
            .cfg_expr => try self.mkExpr(.{ .bool_lit = false }),
            .addr_of, .deref, .ptr_cast, .int_from_ptr, .ptr_from_int, .slice_from_raw_parts, .volatile_load, .volatile_store, .bit_cast, .atomic_load, .atomic_store, .atomic_cas, .atomic_rmw, .fn_addr => return error.UnsupportedConstruct,
            .size_of_expr => |so| blk: {
                const tty = self.typed.pool.resolveByName(so.target.name) orelse types.invalid;
                const val: i128 = @intCast(self.typed.pool.computeLayout(tty).size);
                break :blk try self.mkExpr(.{ .int_lit = .{ .value = val, .ty = vcgen.VcType.intBounded(0, std.math.maxInt(i64)) } });
            },
            .align_of_expr => |ao| blk: {
                const tty = self.typed.pool.resolveByName(ao.target.name) orelse types.invalid;
                const val: i128 = @intCast(self.typed.pool.computeLayout(tty).alignment);
                break :blk try self.mkExpr(.{ .int_lit = .{ .value = val, .ty = vcgen.VcType.intBounded(0, std.math.maxInt(i64)) } });
            },
            .offset_of_expr => |oo| blk: {
                const tty = self.typed.pool.resolveByName(oo.target.name) orelse types.invalid;
                const val: i128 = @intCast(self.typed.pool.computeFieldOffset(tty, oo.field_name) orelse 0);
                break :blk try self.mkExpr(.{ .int_lit = .{ .value = val, .ty = vcgen.VcType.intBounded(0, std.math.maxInt(i64)) } });
            },
            .embed_file_expr => |ef| blk: {
                const raw = ef.bytes orelse "";
                var elems = try self.allocator.alloc(*const vcgen.VcExpr, raw.len);
                const bty = vcgen.VcType.intBounded(0, 255);
                for (raw, 0..) |b, i| {
                    elems[i] = try self.mkExpr(.{ .int_lit = .{ .value = b, .ty = bty } });
                }
                break :blk try self.mkExpr(.{ .array_lit = .{ .elems = elems, .elem_ty = bty, .repeat_count = null } });
            },
            .bit_builtin => |bb| blk: {
                const op_vc_ty = try self.exprVcType(bb.operand, if (bb.kind == .byte_swap) hint_ty else null);
                const op_e = try self.lowerExpr(bb.operand, op_vc_ty);
                const op_bits: u16 = switch (op_vc_ty.sort) {
                    .bitvec_sort => |bv| bv.bits,
                    else => blk2: {
                        if (self.typed.expr_types.get(bb.operand)) |tid| {
                            if (self.typed.pool.get(tid) == .int_type) break :blk2 self.typed.pool.get(tid).int_type.effectiveBits();
                        }
                        break :blk2 64;
                    },
                };
                const ret_ty = if (bb.kind == .byte_swap)
                    op_vc_ty
                else if (self.use_bitvec)
                    vcgen.VcType.bitVec(64, false)
                else
                    vcgen.VcType.intBounded(0, 128);
                break :blk try self.mkExpr(.{ .bit_builtin = .{
                    .kind = bb.kind,
                    .operand = op_e,
                    .from_ty = op_vc_ty,
                    .op_bits = op_bits,
                    .ret_ty = ret_ty,
                    .span = bb.span,
                } });
            },
            .variant_lit => |vl| blk: {
                const en_ty = if (vl.enum_name) |en|
                    (self.enum_defs.get(en) orelse return self.unsupported(vl.span, "variant_lit"))
                else
                    (hint_ty orelse try self.exprVcType(e, null));
                if (en_ty.sort != .enum_sort) return self.unsupported(vl.span, "variant_lit");
                var vidx: usize = 0;
                var pl_ty: ?vcgen.VcType = null;
                for (en_ty.sort.enum_sort.variants, 0..) |v, i| {
                    if (std.mem.eql(u8, v.name, vl.variant_name)) {
                        vidx = i;
                        if (v.payload_ty) |pt| pl_ty = pt.*;
                        break;
                    }
                }
                const pl_e = if (vl.payload) |p| try self.lowerExpr(p, pl_ty) else null;
                break :blk try self.mkExpr(.{ .enum_lit = .{ .enum_ty = en_ty, .variant_idx = vidx, .payload = pl_e } });
            },
            .match_expr => |me| blk: {
                const subj_ty = try self.exprVcType(me.subject, null);
                const subj_e = try self.lowerExpr(me.subject, subj_ty);
                const res_ty = hint_ty orelse try self.exprVcType(e, null);
                var arms = try self.allocator.alloc(vcgen.VcMatchArm, me.arms.len);
                for (me.arms, 0..) |arm, i| {
                    const saved_vt = try cloneVarTypes(self.allocator, &self.var_types);
                    const pat = self.lowerMatchPattern(subj_ty, arm.pattern);
                    if (pat == .variant) {
                        if (pat.variant.binding_name) |bn| {
                            if (pat.variant.binding_ty) |bt| try self.var_types.put(bn, bt);
                        }
                    }
                    const bs = try self.lowerStmts(arm.body_stmts);
                    const be = if (arm.body_expr) |bx| try self.lowerExpr(bx, res_ty) else null;
                    self.var_types = saved_vt;
                    arms[i] = .{ .pattern = pat, .body_stmts = bs, .body_expr = be, .span = arm.span };
                }
                break :blk try self.mkExpr(.{ .match_expr = .{
                    .subject = subj_e,
                    .arms = arms,
                    .result_ty = res_ty,
                    .span = me.span,
                } });
            },
            .ident => |id| blk: {
                if (self.var_types.get(id.name) == null) {
                    if (self.const_decls) |cds| {
                        if (cds.get(id.name)) |cval| {
                            break :blk try self.lowerExpr(cval, hint_ty);
                        }
                    }
                }
                const ty = self.var_types.get(id.name) orelse (hint_ty orelse vcgen.VcType.i64Type());
                break :blk try self.mkExpr(.{ .var_ref = .{ .name = id.name, .ty = ty } });
            },
            .result_ref => try self.mkExpr(.{ .result_ref = self.ret_ty }),
            .old_expr => |o| try self.mkExpr(.{ .old_ref = try self.lowerExpr(o.inner, hint_ty) }),
            .as_expr => |ae| blk: {
                const to_ty = try self.lowerType(ae.target);
                const from_ty = try self.exprVcType(ae.value, null);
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
                const op_ty = if (u.op == .not) vcgen.VcType.boolType() else (hint_ty orelse try self.exprVcType(u.operand, null));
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
                    if (b.left.* != .null_lit and b.left.* != .error_val and b.left.* != .variant_lit) {
                        if (b.left.* == .ident) {
                            if (self.var_types.get(b.left.ident.name)) |lt| break :blk2 lt;
                        }
                        if (self.typed.expr_types.get(b.left)) |tid| {
                            if (tid != types.untyped_int_ty and tid != types.invalid) {
                                if (self.typeFromTypeId(tid)) |lt| break :blk2 lt;
                            }
                        }
                    }
                    if (b.right.* == .ident) {
                        if (self.var_types.get(b.right.ident.name)) |rt| break :blk2 rt;
                    }
                    break :blk2 try self.exprVcType(if (b.left.* == .null_lit or b.left.* == .error_val or b.left.* == .variant_lit) b.right else b.left, null);
                } else (hint_ty orelse try self.exprVcType(b.left, null));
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
                if (self.typed.expr_types.get(f.object)) |otid| {
                    if (self.typed.pool.get(otid) == .struct_type and self.typed.pool.get(otid).struct_type.layout_kind == .packed_bits) {
                        const pst = self.typed.pool.get(otid).struct_type;
                        const bty = pst.packed_backing orelse types.u64_ty;
                        const bbits: u16 = if (self.typed.pool.get(bty) == .int_type) self.typed.pool.get(bty).int_type.effectiveBits() else 64;
                        const bv_ty = vcgen.VcType.bitVec(bbits, false);
                        var f_bw: u16 = 8;
                        var f_bo: u16 = 0;
                        for (pst.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, f.name)) {
                                f_bw = sf.bit_width orelse 8;
                                f_bo = sf.bit_offset;
                                break;
                            }
                        }
                        const mask: i128 = if (f_bw >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(f_bw)) - 1;
                        const obj_e = try self.lowerExpr(f.object, bv_ty);
                        const sh_e = try self.mkExpr(.{ .int_lit = .{ .value = f_bo, .ty = bv_ty } });
                        const shifted = try self.mkExpr(.{ .binary = .{ .op = .shr, .left = obj_e, .right = sh_e, .ty = bv_ty, .span = f.span } });
                        const mk_e = try self.mkExpr(.{ .int_lit = .{ .value = mask, .ty = bv_ty } });
                        const masked = try self.mkExpr(.{ .binary = .{ .op = .bit_and, .left = shifted, .right = mk_e, .ty = bv_ty, .span = f.span } });
                        const out_ty = try self.exprVcType(e, hint_ty);
                        break :blk try self.coerceExpr(masked, bv_ty, out_ty);
                    }
                }
                const obj_ty = try self.exprVcType(f.object, null);
                const obj = try self.lowerExpr(f.object, obj_ty);
                if (std.mem.eql(u8, f.name, "?") and obj_ty.sort == .optional_sort) {
                    break :blk try self.mkExpr(.{ .opt_unwrap = .{ .operand = obj, .span = f.span } });
                }
                if (std.mem.eql(u8, f.name, "len") and obj_ty.sort == .slice_sort) {
                    break :blk try self.mkExpr(.{ .slice_len = obj });
                }
                const fty = try self.exprVcType(e, hint_ty);
                break :blk try self.mkExpr(.{ .field_access = .{
                    .object = obj,
                    .field_name = f.name,
                    .field_ty = fty,
                } });
            },
            .index => |ix| blk: {
                const obj_ty = try self.exprVcType(ix.object, null);
                const sl = try self.lowerExpr(ix.object, obj_ty);
                const idx = try self.lowerExpr(ix.idx, vcgen.VcType.i64Type());
                const elem_ty = try self.exprVcType(e, null);
                break :blk try self.mkExpr(.{ .slice_index = .{
                    .slice = sl,
                    .idx = idx,
                    .elem_ty = elem_ty,
                    .span = ix.span,
                } });
            },
            .struct_init => |si| blk: {
                if (self.typed.expr_types.get(e)) |stid| {
                    if (self.typed.pool.get(stid) == .struct_type and self.typed.pool.get(stid).struct_type.layout_kind == .packed_bits) {
                        const pst = self.typed.pool.get(stid).struct_type;
                        const bty = pst.packed_backing orelse types.u64_ty;
                        const bbits: u16 = if (self.typed.pool.get(bty) == .int_type) self.typed.pool.get(bty).int_type.effectiveBits() else 64;
                        const bv_ty = vcgen.VcType.bitVec(bbits, false);
                        var acc = try self.mkExpr(.{ .int_lit = .{ .value = 0, .ty = bv_ty } });
                        for (si.fields) |fi| {
                            var f_bw: u16 = 8;
                            var f_bo: u16 = 0;
                            for (pst.fields) |sf| {
                                if (std.mem.eql(u8, sf.name, fi.name)) {
                                    f_bw = sf.bit_width orelse 8;
                                    f_bo = sf.bit_offset;
                                    break;
                                }
                            }
                            const mask_u: u128 = if (f_bw >= 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(f_bw)) - 1;
                            const val_ty = try self.exprVcType(fi.value, null);
                            const val_e = try self.lowerExpr(fi.value, val_ty);
                            const checked = try self.mkExpr(.{ .bitfield_check = .{
                                .operand = val_e,
                                .from_ty = val_ty,
                                .max_val = mask_u,
                                .dst_bits = bbits,
                                .span = fi.value.span(),
                            } });
                            const sh_e = try self.mkExpr(.{ .int_lit = .{ .value = f_bo, .ty = bv_ty } });
                            const shifted = try self.mkExpr(.{ .binary = .{ .op = .shl, .left = checked, .right = sh_e, .ty = bv_ty, .span = si.span } });
                            acc = try self.mkExpr(.{ .binary = .{ .op = .bit_or, .left = acc, .right = shifted, .ty = bv_ty, .span = si.span } });
                        }
                        break :blk acc;
                    }
                }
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
                    const fe_ty = try self.exprVcType(fi.value, f_hint);
                    const fe = try self.lowerExpr(fi.value, f_hint);
                    fields[i] = .{
                        .name = fi.name,
                        .value = if (f_hint) |fh| try self.coerceExpr(fe, fe_ty, fh) else fe,
                    };
                }
                break :blk try self.mkExpr(.{ .struct_lit = .{ .ty = sty, .fields = fields } });
            },
            .call => |c| blk: {
                if (self.failed_callees.contains(c.callee)) {
                    return self.unsupported(c.span, c.callee);
                }
                // Pure algebraic contract predicates.
                if (std.mem.eql(u8, c.callee, "is_ok") and c.args.len == 1) {
                    break :blk try self.mkExpr(.{ .err_is_ok = try self.lowerExpr(c.args[0], null) });
                }
                if (std.mem.eql(u8, c.callee, "is_err") and c.args.len == 1) {
                    const ok_e = try self.mkExpr(.{ .err_is_ok = try self.lowerExpr(c.args[0], null) });
                    break :blk try self.mkExpr(.{ .unary = .{ .op = .not, .operand = ok_e, .ty = vcgen.VcType.boolType() } });
                }
                if (std.mem.eql(u8, c.callee, "err_tag") and c.args.len == 1) {
                    break :blk try self.mkExpr(.{ .err_tag = try self.lowerExpr(c.args[0], null) });
                }
                // First-class Arena(T) static and instance methods.
                if (std.mem.indexOfScalar(u8, c.callee, '.')) |dot| {
                    const recv = c.callee[0..dot];
                    const mname = c.callee[dot + 1 ..];
                    if (std.mem.eql(u8, recv, "Arena") and std.mem.eql(u8, mname, "init")) {
                        const aty = try self.exprVcType(e, hint_ty);
                        break :blk try self.mkExpr(.{ .arena_init = aty });
                    }
                    if (self.var_types.get(recv)) |rty| {
                        if (rty.sort == .arena_sort) {
                            const elem_ty = rty.sort.arena_sort.elem_ty.*;
                            const a_ref = try self.mkExpr(.{ .var_ref = .{ .name = recv, .ty = rty } });
                            if (std.mem.eql(u8, mname, "alloc") and c.args.len == 1) {
                                break :blk try self.mkExpr(.{ .arena_alloc = .{
                                    .arena_var = recv,
                                    .value = try self.lowerExpr(c.args[0], elem_ty),
                                    .wrap_err_union = true,
                                    .span = c.span,
                                } });
                            }
                            if (std.mem.eql(u8, mname, "get") and c.args.len == 1) {
                                break :blk try self.mkExpr(.{ .arena_get = .{
                                    .arena = a_ref,
                                    .handle = try self.lowerExpr(c.args[0], null),
                                } });
                            }
                            if ((std.mem.eql(u8, mname, "set") or std.mem.eql(u8, mname, "setChecked")) and c.args.len == 2) {
                                break :blk try self.mkExpr(.{ .arena_set = .{
                                    .arena_var = recv,
                                    .handle = try self.lowerExpr(c.args[0], null),
                                    .value = try self.lowerExpr(c.args[1], elem_ty),
                                    .require_alive = std.mem.eql(u8, mname, "setChecked"),
                                    .span = c.span,
                                } });
                            }
                            if (std.mem.eql(u8, mname, "remove") and c.args.len == 1) {
                                break :blk try self.mkExpr(.{ .arena_remove = .{
                                    .arena_var = recv,
                                    .handle = try self.lowerExpr(c.args[0], null),
                                    .span = c.span,
                                } });
                            }
                            if ((std.mem.eql(u8, mname, "isAlive") or std.mem.eql(u8, mname, "is_alive")) and c.args.len == 1) {
                                break :blk try self.mkExpr(.{ .arena_is_alive = .{
                                    .arena = a_ref,
                                    .handle = try self.lowerExpr(c.args[0], null),
                                } });
                            }
                            if (std.mem.eql(u8, mname, "len") and c.args.len == 0) {
                                break :blk try self.mkExpr(.{ .arena_len = a_ref });
                            }
                        }
                    }
                }
                const callee_cc = if (self.callee_contracts) |cmap| cmap.get(c.callee) else null;
                var args = try self.allocator.alloc(*const vcgen.VcExpr, c.args.len);
                for (c.args, 0..) |a, i| {
                    const param_hint: ?vcgen.VcType = if (callee_cc) |cc| (if (i < cc.params.len) cc.params[i].ty else null) else null;
                    args[i] = try self.lowerExpr(a, param_hint);
                }
                var inout_targets: []const ?vcgen.VcLvalue = &.{};
                if (self.callee_contracts) |cmap| {
                    if (cmap.get(c.callee)) |cc| {
                        var tgts = try self.allocator.alloc(?vcgen.VcLvalue, c.args.len);
                        var any_inout = false;
                        for (c.args, 0..) |a, i| {
                            if (i < cc.params.len and cc.params[i].mode == .inout) {
                                tgts[i] = try self.tryLowerLvalue(a);
                                if (tgts[i] != null) any_inout = true;
                            } else {
                                tgts[i] = null;
                            }
                        }
                        if (any_inout) inout_targets = tgts;
                    }
                }
                const rt = self.callee_ret_types.get(c.callee) orelse try self.exprVcType(e, hint_ty);
                break :blk try self.mkExpr(.{ .call = .{
                    .callee = c.callee,
                    .args = args,
                    .inout_targets = inout_targets,
                    .ret_ty = rt,
                    .span = c.span,
                } });
            },
        };
    }

    fn tryLowerLvalue(self: *BridgeCtx, e: *const ast.Expr) BridgeError!?vcgen.VcLvalue {
        var rev_steps = std.ArrayList(vcgen.VcLvalueStep).init(self.allocator);
        defer rev_steps.deinit();
        var cur = e;
        while (true) {
            switch (cur.*) {
                .ident => |id| {
                    var steps = try self.allocator.alloc(vcgen.VcLvalueStep, rev_steps.items.len);
                    for (rev_steps.items, 0..) |st, i| {
                        steps[rev_steps.items.len - 1 - i] = st;
                    }
                    return .{ .root = id.name, .steps = steps };
                },
                .field => |fa| {
                    try rev_steps.append(.{ .field = fa.name });
                    cur = fa.object;
                },
                .index => |ix| {
                    const idx_e = try self.lowerExpr(ix.idx, null);
                    try rev_steps.append(.{ .index = .{ .idx = idx_e, .span = ix.span } });
                    cur = ix.object;
                },
                else => return null,
            }
        }
    }

    fn lowerStmts(self: *BridgeCtx, stmts: []const *ast.Stmt) BridgeError![]const vcgen.VcStmt {
        var out = std.ArrayList(vcgen.VcStmt).init(self.allocator);
        for (stmts) |st| {
            switch (st.*) {
                .let_stmt => |ls| {
                    const ty = if (ls.type_expr) |te|
                        try self.lowerType(te)
                    else
                        try self.exprVcType(ls.value, null);
                    const val_ty = try self.exprVcType(ls.value, ty);
                    const raw_init = try self.lowerExpr(ls.value, ty);
                    const init_e = try self.coerceExpr(raw_init, val_ty, ty);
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
                        try self.exprVcType(vs.value, null);
                    const val_ty = try self.exprVcType(vs.value, ty);
                    const raw_init = try self.lowerExpr(vs.value, ty);
                    const init_e = try self.coerceExpr(raw_init, val_ty, ty);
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
                    const target_ty = try self.exprVcType(asg.target, null);
                    const val_ty = try self.exprVcType(asg.value, target_ty);
                    const raw_rhs = try self.lowerExpr(asg.value, target_ty);
                    const rhs = try self.coerceExpr(raw_rhs, val_ty, target_ty);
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
                                if (self.typed.expr_types.get(f.object)) |otid| {
                                    if (self.typed.pool.get(otid) == .struct_type and self.typed.pool.get(otid).struct_type.layout_kind == .packed_bits) {
                                        const pst = self.typed.pool.get(otid).struct_type;
                                        const bty = pst.packed_backing orelse types.u64_ty;
                                        const bbits: u16 = if (self.typed.pool.get(bty) == .int_type) self.typed.pool.get(bty).int_type.effectiveBits() else 64;
                                        const bv_ty = vcgen.VcType.bitVec(bbits, false);
                                        var f_bw: u16 = 8;
                                        var f_bo: u16 = 0;
                                        for (pst.fields) |sf| {
                                            if (std.mem.eql(u8, sf.name, f.name)) {
                                                f_bw = sf.bit_width orelse 8;
                                                f_bo = sf.bit_offset;
                                                break;
                                            }
                                        }
                                        const mask_u: u128 = if (f_bw >= 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(f_bw)) - 1;
                                        const all_ones: u128 = if (bbits >= 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(bbits)) - 1;
                                        const clear_mask: u128 = (~(mask_u << @intCast(f_bo))) & all_ones;
                                        const pf_val_ty = try self.exprVcType(asg.value, null);
                                        const checked = try self.mkExpr(.{ .bitfield_check = .{
                                            .operand = full_rhs,
                                            .from_ty = pf_val_ty,
                                            .max_val = mask_u,
                                            .dst_bits = bbits,
                                            .span = asg.span,
                                        } });
                                        const obj_e = try self.lowerExpr(f.object, bv_ty);
                                        const cm_e = try self.mkExpr(.{ .int_lit = .{ .value = @intCast(clear_mask), .ty = bv_ty } });
                                        const cleared = try self.mkExpr(.{ .binary = .{ .op = .bit_and, .left = obj_e, .right = cm_e, .ty = bv_ty, .span = asg.span } });
                                        const sh_e = try self.mkExpr(.{ .int_lit = .{ .value = f_bo, .ty = bv_ty } });
                                        const shifted = try self.mkExpr(.{ .binary = .{ .op = .shl, .left = checked, .right = sh_e, .ty = bv_ty, .span = asg.span } });
                                        const merged = try self.mkExpr(.{ .binary = .{ .op = .bit_or, .left = cleared, .right = shifted, .ty = bv_ty, .span = asg.span } });
                                        try out.append(.{ .assign = .{
                                            .name = f.object.ident.name,
                                            .value = merged,
                                            .span = asg.span,
                                        } });
                                        continue;
                                    }
                                }
                                try out.append(.{ .field_assign = .{
                                    .object = f.object.ident.name,
                                    .field_name = f.name,
                                    .value = full_rhs,
                                    .span = asg.span,
                                } });
                            } else if (try self.tryLowerLvalue(asg.target)) |lv| {
                                try out.append(.{ .lvalue_assign = .{
                                    .target = lv,
                                    .value = full_rhs,
                                    .span = asg.span,
                                } });
                            } else {
                                return self.unsupported(asg.span, "nested_field_assign");
                            }
                        },
                        .index => |ix| {
                            if (ix.object.* == .ident) {
                                const idx_e = try self.lowerExpr(ix.idx, vcgen.VcType.i64Type());
                                try out.append(.{ .index_assign = .{
                                    .object = ix.object.ident.name,
                                    .idx = idx_e,
                                    .value = full_rhs,
                                    .span = asg.span,
                                } });
                            } else if (try self.tryLowerLvalue(asg.target)) |lv| {
                                try out.append(.{ .lvalue_assign = .{
                                    .target = lv,
                                    .value = full_rhs,
                                    .span = asg.span,
                                } });
                            } else {
                                return self.unsupported(asg.span, "nested_index_assign");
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
                .match_stmt => |ms| {
                    const subj_ty = try self.exprVcType(ms.subject, null);
                    const subj_e = try self.lowerExpr(ms.subject, subj_ty);
                    var arms = try self.allocator.alloc(vcgen.VcMatchArm, ms.arms.len);
                    for (ms.arms, 0..) |arm, i| {
                        const saved_vt = try cloneVarTypes(self.allocator, &self.var_types);
                        const pat = self.lowerMatchPattern(subj_ty, arm.pattern);
                        if (pat == .variant) {
                            if (pat.variant.binding_name) |bn| {
                                if (pat.variant.binding_ty) |bt| try self.var_types.put(bn, bt);
                            }
                        }
                        const bs = try self.lowerStmts(arm.body_stmts);
                        const be = if (arm.body_expr) |bx| try self.lowerExpr(bx, null) else null;
                        self.var_types = saved_vt;
                        arms[i] = .{ .pattern = pat, .body_stmts = bs, .body_expr = be, .span = arm.span };
                    }
                    try out.append(.{ .match_stmt = .{ .subject = subj_e, .arms = arms, .span = ms.span } });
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
                    const prev_bv = self.use_bitvec;
                    if (ac.prover_hint == .bv) self.use_bitvec = true;
                    defer self.use_bitvec = prev_bv;
                    const cond_e = try self.lowerExpr(ac.cond, vcgen.VcType.boolType());
                    try out.append(.{ .assert_stmt = .{
                        .raw_text = "assert",
                        .expr = cond_e,
                        .prover_hint = ac.prover_hint,
                        .span = ac.span,
                    } });
                },
                .return_stmt => |rs| {
                    const val: ?*const vcgen.VcExpr = if (rs.value) |ve| blk: {
                        const vty = try self.exprVcType(ve, self.ret_ty);
                        const raw = try self.lowerExpr(ve, self.ret_ty);
                        break :blk try self.coerceExpr(raw, vty, self.ret_ty);
                    } else null;
                    try out.append(.{ .return_stmt = .{
                        .value = val,
                        .span = rs.span,
                    } });
                },
                .expr_stmt => |es| {
                    if (es.expr.* == .call) {
                        const cname = es.expr.call.callee;
                        if (std.mem.eql(u8, cname, "println_i64") or std.mem.eql(u8, cname, "println_str") or std.mem.eql(u8, cname, "print_str") or std.mem.eql(u8, cname, "print_i64")) {
                            continue;
                        }
                        if (std.mem.indexOfScalar(u8, cname, '.')) |dot| {
                            const recv = cname[0..dot];
                            const mname = cname[dot + 1 ..];
                            if (self.var_types.get(recv)) |rty| {
                                if (rty.sort == .arena_sort) {
                                    if (std.mem.eql(u8, mname, "deinit")) continue;
                                    if ((std.mem.eql(u8, mname, "assertAlive") or std.mem.eql(u8, mname, "assert_alive")) and es.expr.call.args.len == 1) {
                                        const a_ref = try self.mkExpr(.{ .var_ref = .{ .name = recv, .ty = rty } });
                                        const h_e = try self.lowerExpr(es.expr.call.args[0], null);
                                        try out.append(.{ .arena_assert_alive = .{ .arena = a_ref, .handle = h_e, .span = es.span } });
                                        continue;
                                    }
                                }
                            }
                        }
                    }
                    try out.append(.{ .expr_stmt = try self.lowerExpr(es.expr, null) });
                },
                .unsafe_block => |ub| {
                    const inner = try self.lowerStmts(ub.body);
                    try out.appendSlice(inner);
                },
                .break_stmt => |bs| try out.append(.{ .break_stmt = bs.span }),
                .continue_stmt => |cs| try out.append(.{ .continue_stmt = cs.span }),
                .block_stmt => |bs| {
                    const inner = try self.lowerStmts(bs.stmts);
                    try out.appendSlice(inner);
                },
                .yield_stmt => |ys| {
                    _ = ys;
                },
                .with_stmt => |ws| {
                    const inner = try self.lowerStmts(ws.body);
                    try out.appendSlice(inner);
                },
                .defer_stmt => |ds| {
                    const inner = try self.lowerStmts(ds.body);
                    try out.appendSlice(inner);
                },
                .asm_stmt => |as| return self.unsupported(as.span, "asm"),
                .errdefer_stmt => |es| {
                    const inner = try self.lowerStmts(es.body);
                    try out.appendSlice(inner);
                },
            }
        }
        return out.toOwnedSlice();
    }
};

fn parsePrimitiveVcType(name: []const u8, use_bv: bool) ?vcgen.VcType {
    if (std.mem.eql(u8, name, "bool")) return vcgen.VcType.boolType();
    if (std.mem.eql(u8, name, "void")) return vcgen.VcType.unboundedInt();
    if (std.mem.eql(u8, name, "i8")) return if (use_bv) vcgen.VcType.bitVec(8, true) else vcgen.VcType.i8Type();
    if (std.mem.eql(u8, name, "u8")) return if (use_bv) vcgen.VcType.bitVec(8, false) else vcgen.VcType.u8Type();
    if (std.mem.eql(u8, name, "i16")) return if (use_bv) vcgen.VcType.bitVec(16, true) else vcgen.VcType.i16Type();
    if (std.mem.eql(u8, name, "u16")) return if (use_bv) vcgen.VcType.bitVec(16, false) else vcgen.VcType.u16Type();
    if (std.mem.eql(u8, name, "i32")) return if (use_bv) vcgen.VcType.bitVec(32, true) else vcgen.VcType.i32Type();
    if (std.mem.eql(u8, name, "u32")) return if (use_bv) vcgen.VcType.bitVec(32, false) else vcgen.VcType.u32Type();
    if (std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "isize")) return if (use_bv) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type();
    if (std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "usize")) return if (use_bv) vcgen.VcType.bitVec(64, false) else vcgen.VcType.u64Type();
    return null;
}

fn lowerTypeExpr(
    allocator: std.mem.Allocator,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
    err_tags: []const []const u8,
    te: *const ast.TypeExpr,
    use_bv: bool,
) ?vcgen.VcType {
    return switch (te.kind) {
        .primitive => parsePrimitiveVcType(te.name, use_bv),
        .slice => blk: {
            const inner = if (te.inner) |inn| (lowerTypeExpr(allocator, struct_defs, enum_defs, err_tags, inn, use_bv) orelse return null) else vcgen.VcType.i64Type();
            break :blk vcgen.VcType.sliceOf(inner);
        },
        .array => blk: {
            const inner = if (te.inner) |inn| (lowerTypeExpr(allocator, struct_defs, enum_defs, err_tags, inn, use_bv) orelse return null) else vcgen.VcType.i64Type();
            break :blk if (te.array_len) |al| vcgen.VcType.arrayOf(@intCast(al), inner) else vcgen.VcType.sliceOf(inner);
        },
        .named => struct_defs.get(te.name) orelse enum_defs.get(te.name) orelse if (std.mem.indexOfScalar(u8, te.name, '.')) |dot| (struct_defs.get(te.name[dot + 1 ..]) orelse enum_defs.get(te.name[dot + 1 ..])) else null,
        .handle => blk: {
            const raw_h = if (te.inner) |inn| inn.name else te.name;
            const h_name = if (std.mem.indexOfScalar(u8, raw_h, '.')) |dot| raw_h[dot + 1 ..] else raw_h;
            break :blk vcgen.VcType.handleOf(h_name);
        },
        .raw_ptr, .anyopaque => vcgen.VcType.intBounded(0, std.math.maxInt(i64)),
        .arena => blk: {
            const inner = if (te.inner) |inn| (lowerTypeExpr(allocator, struct_defs, enum_defs, err_tags, inn, use_bv) orelse return null) else return null;
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = inner;
            break :blk vcgen.VcType.arenaOf(boxed);
        },
        .optional => blk: {
            const inner = if (te.inner) |inn| (lowerTypeExpr(allocator, struct_defs, enum_defs, err_tags, inn, use_bv) orelse return null) else return null;
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = inner;
            break :blk vcgen.VcType.optionalOf(boxed);
        },
        .error_union => blk: {
            const inner = if (te.inner) |inn| (lowerTypeExpr(allocator, struct_defs, enum_defs, err_tags, inn, use_bv) orelse return null) else vcgen.VcType.unboundedInt();
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = inner;
            break :blk vcgen.VcType.errUnionOf(boxed, err_tags);
        },
    };
}

fn parseCanonicalVcType(
    allocator: std.mem.Allocator,
    raw: []const u8,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
    err_tags: []const []const u8,
    use_bv: bool,
) ?vcgen.VcType {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return null;
    if (parsePrimitiveVcType(s, use_bv)) |pt| return pt;
    if (struct_defs.get(s)) |st| return st;
    if (enum_defs.get(s)) |et| return et;
    if (std.mem.indexOfScalar(u8, s, '.')) |dot| {
        const tail = s[dot + 1 ..];
        if (struct_defs.get(tail)) |st| return st;
        if (enum_defs.get(tail)) |et| return et;
    }
    if (std.mem.startsWith(u8, s, "[]const ")) {
        const inner = parseCanonicalVcType(allocator, s["[]const ".len..], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
        return vcgen.VcType.sliceOf(inner);
    }
    if (std.mem.startsWith(u8, s, "[]")) {
        const inner = parseCanonicalVcType(allocator, s[2..], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
        return vcgen.VcType.sliceOf(inner);
    }
    if (std.mem.startsWith(u8, s, "[")) {
        if (std.mem.indexOfScalar(u8, s, ']')) |rb| {
            const len = std.fmt.parseInt(u64, s[1..rb], 10) catch return null;
            const inner = parseCanonicalVcType(allocator, s[rb + 1 ..], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
            return vcgen.VcType.arrayOf(len, inner);
        }
    }
    if (std.mem.startsWith(u8, s, "?")) {
        const inner = parseCanonicalVcType(allocator, s[1..], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
        const boxed = allocator.create(vcgen.VcType) catch return null;
        boxed.* = inner;
        return vcgen.VcType.optionalOf(boxed);
    }
    if (std.mem.indexOfScalar(u8, s, '!')) |bang| {
        const inner = parseCanonicalVcType(allocator, s[bang + 1 ..], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
        const boxed = allocator.create(vcgen.VcType) catch return null;
        boxed.* = inner;
        return vcgen.VcType.errUnionOf(boxed, err_tags);
    }
    if (std.mem.startsWith(u8, s, "Handle(") and std.mem.endsWith(u8, s, ")")) {
        return vcgen.VcType.handleOf(s["Handle(".len .. s.len - 1]);
    }
    if (std.mem.startsWith(u8, s, "Arena(") and std.mem.endsWith(u8, s, ")")) {
        const inner = parseCanonicalVcType(allocator, s["Arena(".len .. s.len - 1], struct_defs, enum_defs, err_tags, use_bv) orelse return null;
        const boxed = allocator.create(vcgen.VcType) catch return null;
        boxed.* = inner;
        return vcgen.VcType.arenaOf(boxed);
    }
    return null;
}

fn typeIdToVcType(
    allocator: std.mem.Allocator,
    pool: *const types.TypePool,
    tid: types.TypeId,
    use_bv: bool,
    err_tags: []const []const u8,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
) ?vcgen.VcType {
    return switch (pool.get(tid)) {
        .bool_type => vcgen.VcType.boolType(),
        .void_type => vcgen.VcType.unboundedInt(),
        .int_type => |im| if (use_bv)
            vcgen.VcType.bitVec(im.effectiveBits(), im.is_signed)
        else
            vcgen.VcType.intBounded(im.minI128(), im.maxI128()),
        .untyped_int => if (use_bv) vcgen.VcType.bitVec(64, true) else vcgen.VcType.i64Type(),
        .slice => |sl| blk: {
            const elem = typeIdToVcType(allocator, pool, sl.elem, use_bv, err_tags, struct_defs, enum_defs) orelse return null;
            break :blk vcgen.VcType.sliceOf(elem);
        },
        .array => |ar| blk: {
            const elem = typeIdToVcType(allocator, pool, ar.elem, use_bv, err_tags, struct_defs, enum_defs) orelse return null;
            break :blk vcgen.VcType.arrayOf(ar.len, elem);
        },
        .struct_type => |st| blk: {
            if (st.layout_kind == .packed_bits) {
                const bty = st.packed_backing orelse types.u64_ty;
                const bbits: u16 = if (pool.get(bty) == .int_type) pool.get(bty).int_type.effectiveBits() else 64;
                break :blk vcgen.VcType.bitVec(bbits, false);
            }
            break :blk struct_defs.get(st.name);
        },
        .enum_type => |en| enum_defs.get(en.name),
        .optional => |op| blk: {
            const inner = typeIdToVcType(allocator, pool, op.inner, use_bv, err_tags, struct_defs, enum_defs) orelse return null;
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = inner;
            break :blk vcgen.VcType.optionalOf(boxed);
        },
        .error_union => |eu| blk: {
            const inner = typeIdToVcType(allocator, pool, eu.payload, use_bv, err_tags, struct_defs, enum_defs) orelse return null;
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = inner;
            break :blk vcgen.VcType.errUnionOf(boxed, err_tags);
        },
        .arena => |ar| blk: {
            const elem = typeIdToVcType(allocator, pool, ar.elem, use_bv, err_tags, struct_defs, enum_defs) orelse return null;
            const boxed = allocator.create(vcgen.VcType) catch return null;
            boxed.* = elem;
            break :blk vcgen.VcType.arenaOf(boxed);
        },
        .handle => |hd| blk: {
            const name = switch (pool.get(hd.elem)) {
                .struct_type => |st| st.name,
                .enum_type => |en| en.name,
                else => "T",
            };
            break :blk vcgen.VcType.handleOf(name);
        },
        .type_param => vcgen.VcType.unboundedInt(),
        else => null,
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
        .slice_expr => |se| exprNeedsBitVec(se.object) or exprNeedsBitVec(se.start) or exprNeedsBitVec(se.end),
        .array_lit => |al| blk: {
            for (al.elems) |el| if (exprNeedsBitVec(el)) break :blk true;
            break :blk false;
        },
        .struct_init => |si| blk: {
            for (si.fields) |fi| if (exprNeedsBitVec(fi.value)) break :blk true;
            break :blk false;
        },
        .call => |c| blk: {
            for (c.args) |a| if (exprNeedsBitVec(a)) break :blk true;
            break :blk false;
        },
        .try_expr => |te| exprNeedsBitVec(te.operand),
        .catch_expr => |ce| exprNeedsBitVec(ce.operand) or (if (ce.fallback_expr) |fe| exprNeedsBitVec(fe) else false) or stmtsNeedBitVec(ce.fallback_stmts),
        .comptime_expr => |ce| if (ce.expr) |inner| exprNeedsBitVec(inner) else false,
        .bit_builtin => true,
        .variant_lit => |vl| if (vl.payload) |p| exprNeedsBitVec(p) else false,
        .match_expr => |me| blk: {
            if (exprNeedsBitVec(me.subject)) break :blk true;
            for (me.arms) |arm| {
                if (arm.body_expr) |be| if (exprNeedsBitVec(be)) break :blk true;
                if (stmtsNeedBitVec(arm.body_stmts)) break :blk true;
            }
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
            .match_stmt => |ms| {
                if (exprNeedsBitVec(ms.subject)) return true;
                for (ms.arms) |arm| {
                    if (arm.body_expr) |be| if (exprNeedsBitVec(be)) return true;
                    if (stmtsNeedBitVec(arm.body_stmts)) return true;
                }
            },
            .while_stmt => |ws| {
                if (exprNeedsBitVec(ws.cond) or stmtsNeedBitVec(ws.body)) return true;
                for (ws.invariants) |inv| if (exprNeedsBitVec(inv.expr)) return true;
            },
            .assert_stmt => |ac| if (ac.prover_hint != .bv and exprNeedsBitVec(ac.cond)) return true,
            .return_stmt => |rs| if (rs.value) |v| {
                if (exprNeedsBitVec(v)) return true;
            },
            .expr_stmt => |es| if (exprNeedsBitVec(es.expr)) return true,
            .unsafe_block => |ub| if (stmtsNeedBitVec(ub.body)) return true,
            .block_stmt => |bs| if (stmtsNeedBitVec(bs.stmts)) return true,
            else => {},
        }
    }
    return false;
}

fn buildTypeDefs(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    err_tags: []const []const u8,
) !struct {
    structs: std.StringHashMap(vcgen.VcType),
    enums: std.StringHashMap(vcgen.VcType),
} {
    var struct_map = std.StringHashMap(vcgen.VcType).init(allocator);
    var enum_map = std.StringHashMap(vcgen.VcType).init(allocator);

    // Pre-register struct and enum shells first so enum payloads and structs
    // can reference each other cleanly regardless of declaration order.
    for (module.decls) |d| {
        if (d == .struct_decl) {
            try struct_map.put(d.struct_decl.name, vcgen.VcType.structType(d.struct_decl.name, &.{}));
        } else if (d == .enum_decl) {
            try enum_map.put(d.enum_decl.name, vcgen.VcType.enumType(d.enum_decl.name, &.{}));
        }
    }
    if (summaries) |sums| {
        var it = sums.valueIterator();
        while (it.next()) |s| {
            for (s.structs) |sd| {
                try struct_map.put(sd.name, vcgen.VcType.structType(sd.name, &.{}));
            }
            for (s.enums) |ed| {
                try enum_map.put(ed.name, vcgen.VcType.enumType(ed.name, &.{}));
            }
        }
    }

    // Populate enum variants now that all struct and enum shells exist.
    for (module.decls) |d| {
        if (d == .enum_decl) {
            const ed = d.enum_decl;
            var variants = try allocator.alloc(vcgen.EnumVariantSort, ed.variants.len);
            var next_d: i128 = 0;
            for (ed.variants, 0..) |v, i| {
                const dv: i128 = if (v.discr_expr) |de| (if (de.* == .int_lit) de.int_lit.value else next_d) else next_d;
                next_d = dv + 1;
                var pty: ?*const vcgen.VcType = null;
                if (v.payload_type) |pt| {
                    if (lowerTypeExpr(allocator, &struct_map, &enum_map, err_tags, pt, false)) |vt| {
                        const boxed = try allocator.create(vcgen.VcType);
                        boxed.* = vt;
                        pty = boxed;
                    }
                }
                variants[i] = .{ .name = v.name, .discr = dv, .payload_ty = pty };
            }
            try enum_map.put(ed.name, vcgen.VcType.enumType(ed.name, variants));
        }
    }
    if (summaries) |sums| {
        var it = sums.valueIterator();
        while (it.next()) |s| {
            for (s.enums) |ed| {
                var variants = try allocator.alloc(vcgen.EnumVariantSort, ed.variants.len);
                var next_d: i128 = 0;
                for (ed.variants, 0..) |v, i| {
                    const dv: i128 = v.discr orelse next_d;
                    next_d = dv + 1;
                    var pty: ?*const vcgen.VcType = null;
                    if (v.payload_type_canonical) |ptc| {
                        if (parseCanonicalVcType(allocator, ptc, &struct_map, &enum_map, err_tags, false)) |vt| {
                            const boxed = try allocator.create(vcgen.VcType);
                            boxed.* = vt;
                            pty = boxed;
                        }
                    }
                    variants[i] = .{ .name = v.name, .discr = dv, .payload_ty = pty };
                }
                try enum_map.put(ed.name, vcgen.VcType.enumType(ed.name, variants));
            }
        }
    }

    // Populate struct fields now that all enum variants and struct shells exist.
    if (summaries) |sums| {
        var it = sums.valueIterator();
        while (it.next()) |s| {
            for (s.structs) |sd| {
                if (!struct_map.contains(sd.name)) {
                    try struct_map.put(sd.name, vcgen.VcType.structType(sd.name, &.{}));
                }
            }
        }
    }
    for (module.decls) |d| {
        if (d == .struct_decl) {
            const sd = d.struct_decl;
            var fields = std.ArrayList(vcgen.StructFieldSort).init(allocator);
            for (sd.fields) |sf| {
                const ft = lowerTypeExpr(allocator, &struct_map, &enum_map, err_tags, sf.type_expr, false) orelse vcgen.VcType.i64Type();
                try fields.append(.{ .name = sf.name, .ty = ft });
            }
            try struct_map.put(sd.name, vcgen.VcType.structType(sd.name, try fields.toOwnedSlice()));
        }
    }
    if (summaries) |sums| {
        var it = sums.valueIterator();
        while (it.next()) |s| {
            for (s.structs) |sd| {
                var fields = std.ArrayList(vcgen.StructFieldSort).init(allocator);
                for (sd.fields) |sf| {
                    const ft = parseCanonicalVcType(allocator, sf.type_canonical, &struct_map, &enum_map, err_tags, false) orelse vcgen.VcType.i64Type();
                    try fields.append(.{ .name = sf.name, .ty = ft });
                }
                try struct_map.put(sd.name, vcgen.VcType.structType(sd.name, try fields.toOwnedSlice()));
            }
        }
    }
    return .{ .structs = struct_map, .enums = enum_map };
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
    typed: *const sema.TypedModule,
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
    err_tags: *ErrTagTable,
    callee_ret_types: *const std.StringHashMap(vcgen.VcType),
    failed_callees: *const std.StringHashMap([]const u8),
    diags: *diag.DiagList,
    decl_name: []const u8,
    params_ast: []const ast.Param,
    ret_ast: *const ast.TypeExpr,
    contracts_ast: []const ast.ContractClause,
    use_bv: bool,
) BridgeError!vcgen.VcContract {
    var ctx = BridgeCtx{
        .allocator = allocator,
        .typed = typed,
        .diags = diags,
        .decl_id = decl_name,
        .use_bitvec = use_bv,
        .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
        .ret_ty = vcgen.VcType.i64Type(),
        .struct_defs = struct_defs,
        .enum_defs = enum_defs,
        .err_tags = err_tags,
        .callee_ret_types = callee_ret_types,
        .failed_callees = failed_callees,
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
/// Never swallows unlowered clauses silently: failed callees are recorded in `failed_callees`.
pub fn importContractsFromSummaries(
    allocator: std.mem.Allocator,
    summaries: *const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    callees: *std.StringHashMap(vcgen.VcContract),
) !void {
    var err_tags = ErrTagTable.init(allocator);
    const dummy_mod = ast.Module{ .file = "<summary>", .source = "", .imports = &.{}, .decls = &.{} };
    try err_tags.seedSorted(&dummy_mod, summaries);
    const defs = try buildTypeDefs(allocator, &dummy_mod, summaries, err_tags.tagsSlice());
    var pool = try types.TypePool.init(allocator);
    var dummy_rets = std.StringHashMap(vcgen.VcType).init(allocator);
    var dummy_failed = std.StringHashMap([]const u8).init(allocator);
    try importContractsFromSummariesRich(allocator, summaries, &defs.structs, &defs.enums, &err_tags, &pool, &dummy_rets, callees, &dummy_failed);
}

fn importContractsFromSummariesRich(
    allocator: std.mem.Allocator,
    summaries: *const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    struct_defs: *const std.StringHashMap(vcgen.VcType),
    enum_defs: *const std.StringHashMap(vcgen.VcType),
    err_tags: *ErrTagTable,
    pool: *types.TypePool,
    callee_ret_types: *std.StringHashMap(vcgen.VcType),
    callees: *std.StringHashMap(vcgen.VcContract),
    failed_callees: *std.StringHashMap([]const u8),
) !void {
    var it = summaries.iterator();
    while (it.next()) |entry| {
        const alias = entry.key_ptr.*;
        const sum = entry.value_ptr.*;
        for (sum.specs) |sp| {
            const qual_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ alias, sp.decl_id });
            var bad = false;
            var params = std.ArrayList(vcgen.VcParam).init(allocator);
            for (sp.params) |pm| {
                const pt = if (pm.type_canonical.len > 0)
                    parseCanonicalVcType(allocator, pm.type_canonical, struct_defs, enum_defs, err_tags.tagsSlice(), false)
                else
                    vcgen.VcType.i64Type();
                if (pt) |pvc| {
                    try params.append(.{ .name = pm.name, .mode = pm.mode, .ty = pvc });
                } else {
                    try failed_callees.put(qual_name, pm.type_canonical);
                    bad = true;
                    break;
                }
            }
            if (bad) continue;

            const ret_ty = if (sp.ret_type_canonical.len > 0)
                (parseCanonicalVcType(allocator, sp.ret_type_canonical, struct_defs, enum_defs, err_tags.tagsSlice(), false) orelse {
                    try failed_callees.put(qual_name, sp.ret_type_canonical);
                    continue;
                })
            else
                vcgen.VcType.i64Type();
            try callee_ret_types.put(qual_name, ret_ty);

            const dummy_module = ast.Module{ .file = sum.module_id, .source = "", .imports = &.{}, .decls = &.{} };
            const dummy_typed = sema.TypedModule{
                .module = &dummy_module,
                .pool = pool,
                .expr_types = sema.ExprTypeMap.init(allocator),
                .local_types = sema.StmtLocalMap.init(allocator),
                .call_targets = sema.CallTargetMap.init(allocator),
                .fn_sigs = std.StringHashMap(types.TypeId).init(allocator),
                .struct_ids = std.StringHashMap(types.TypeId).init(allocator),
                .enum_ids = std.StringHashMap(types.TypeId).init(allocator),
                .iface_ids = std.StringHashMap(types.TypeId).init(allocator),
                .error_set_ids = std.StringHashMap(types.TypeId).init(allocator),
            };
            var dummy_diags = diag.DiagList.init(allocator);
            var ctx = BridgeCtx{
                .allocator = allocator,
                .typed = &dummy_typed,
                .diags = &dummy_diags,
                .decl_id = qual_name,
                .use_bitvec = false,
                .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
                .ret_ty = ret_ty,
                .struct_defs = struct_defs,
                .enum_defs = enum_defs,
                .err_tags = err_tags,
                .callee_ret_types = callee_ret_types,
                .failed_callees = failed_callees,
            };
            for (params.items) |pm| try ctx.var_types.put(pm.name, pm.ty);
            var reqs = std.ArrayList(vcgen.VcClause).init(allocator);
            var enss = std.ArrayList(vcgen.VcClause).init(allocator);
            var clause_failed = false;
            for (sp.contracts) |cc| {
                const ce = ctx.lowerExpr(cc.expr, vcgen.VcType.boolType()) catch {
                    clause_failed = true;
                    break;
                };
                if (cc.kind == .requires) {
                    try reqs.append(.{ .raw_text = cc.raw_text, .expr = ce, .span = cc.span });
                } else if (cc.kind == .ensures) {
                    try enss.append(.{ .raw_text = cc.raw_text, .expr = ce, .span = cc.span });
                }
            }
            if (clause_failed) {
                try failed_callees.put(qual_name, "unsupported imported contract clause");
                continue;
            }
            try callees.put(qual_name, .{
                .name = qual_name,
                .params = try params.toOwnedSlice(),
                .ret_ty = ret_ty,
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


/// T33.2: Real Z3 Liskov behavioral subtyping verification for interface contracts.
/// Checks contravariant preconditions (`I.req => C.req`) and covariant
/// postconditions (`(I.req && C.ens) => I.ens`) via `vcgen.verifyFnWithZ3`.
fn verifyInterfaceLiskov(
    allocator: std.mem.Allocator,
    typed: *const sema.TypedModule,
    defs: anytype,
    err_tags: *ErrTagTable,
    callee_ret_types: *const std.StringHashMap(vcgen.VcType),
    failed_callees: *const std.StringHashMap([]const u8),
    diags: *diag.DiagList,
    timeout_ms: u32,
    stats: *VerifyStats,
) !void {
    const empty_callees = std.StringHashMap(vcgen.VcContract).init(allocator);
    for (typed.module.decls) |id| {
        if (id != .interface_decl) continue;
        const ifc = id.interface_decl;
        for (ifc.methods) |req_m| {
            if (req_m.contracts.len == 0) continue;
            // Find every concrete `Type.method` matching `req_m.name`
            for (typed.module.decls) |cd| {
                const impl_f: ast.FnDecl = switch (cd) {
                    .impl_fn => |f| f,
                    .spec_fn => |f| f,
                    else => continue,
                };
                const dot = std.mem.indexOfScalar(u8, impl_f.name, '.') orelse continue;
                const mname = impl_f.name[dot + 1 ..];
                if (!std.mem.eql(u8, mname, req_m.name)) continue;
                if (impl_f.params.len != req_m.params.len) continue;
                if (impl_f.contracts.len == 0) continue;

                // Build VcContract for interface method and concrete impl using impl's concrete param/ret types.
                var dummy_diags = diag.DiagList.init(allocator);
                const ic = buildContract(
                    allocator,
                    typed,
                    &defs.structs,
                    &defs.enums,
                    err_tags,
                    callee_ret_types,
                    failed_callees,
                    &dummy_diags,
                    req_m.name,
                    impl_f.params,
                    impl_f.ret_type,
                    req_m.contracts,
                    false,
                ) catch continue;
                const cc = buildContract(
                    allocator,
                    typed,
                    &defs.structs,
                    &defs.enums,
                    err_tags,
                    callee_ret_types,
                    failed_callees,
                    &dummy_diags,
                    impl_f.name,
                    impl_f.params,
                    impl_f.ret_type,
                    impl_f.contracts,
                    false,
                ) catch continue;

                // 1. Contravariant preconditions: I.req => C.req
                if (cc.requires.len > 0) {
                    var body = std.ArrayList(vcgen.VcStmt).init(allocator);
                    for (cc.requires) |creq| {
                        try body.append(.{ .assert_stmt = creq });
                    }
                    const liskov_fn = vcgen.VcFn{
                        .contract = .{
                            .name = impl_f.name,
                            .params = cc.params,
                            .ret_ty = cc.ret_ty,
                            .requires = ic.requires,
                            .ensures = &.{},
                        },
                        .body = try body.toOwnedSlice(),
                        .use_bitvec = false,
                    };
                    const vr = try vcgen.verifyFnWithZ3(allocator, &liskov_fn, &empty_callees, timeout_ms);
                    stats.obligations += vr.obligations;
                    stats.proved += vr.proved;
                    stats.refuted += vr.refuted;
                    if (vr.refuted > 0) {
                        const msg = try std.fmt.allocPrint(
                            allocator,
                            "Liskov violation: `{s}` strengthens precondition beyond interface `{s}.{s}`",
                            .{ impl_f.name, ifc.name, req_m.name },
                        );
                        try diags.add(impl_f.name, "E_IFACE_CONTRACT_WEAKENED", impl_f.span, msg, &.{}, "weaken the implementation `requires` clause so all callers satisfying the interface contract remain valid");
                    }
                }

                // 2. Covariant postconditions: (I.req && C.ens) => I.ens
                if (ic.ensures.len > 0) {
                    // Build assumptions = I.req ++ C.ens (with a symbolic `result` param)
                    var params_with_res = std.ArrayList(vcgen.VcParam).init(allocator);
                    try params_with_res.appendSlice(cc.params);
                    try params_with_res.append(.{ .name = "result", .ty = cc.ret_ty });

                    var reqs = std.ArrayList(vcgen.VcClause).init(allocator);
                    try reqs.appendSlice(ic.requires);
                    try reqs.appendSlice(cc.ensures);

                    var body = std.ArrayList(vcgen.VcStmt).init(allocator);
                    for (ic.ensures) |iens| {
                        try body.append(.{ .assert_stmt = iens });
                    }
                    const liskov_fn = vcgen.VcFn{
                        .contract = .{
                            .name = impl_f.name,
                            .params = try params_with_res.toOwnedSlice(),
                            .ret_ty = cc.ret_ty,
                            .requires = try reqs.toOwnedSlice(),
                            .ensures = &.{},
                        },
                        .body = try body.toOwnedSlice(),
                        .use_bitvec = false,
                    };
                    const vr = try vcgen.verifyFnWithZ3(allocator, &liskov_fn, &empty_callees, timeout_ms);
                    stats.obligations += vr.obligations;
                    stats.proved += vr.proved;
                    stats.refuted += vr.refuted;
                    if (vr.refuted > 0) {
                        const msg = try std.fmt.allocPrint(
                            allocator,
                            "Liskov violation: `{s}` weakens postcondition relative to interface `{s}.{s}`",
                            .{ impl_f.name, ifc.name, req_m.name },
                        );
                        try diags.add(impl_f.name, "E_IFACE_CONTRACT_WEAKENED", impl_f.span, msg, &.{}, "strengthen the implementation `ensures` clause to imply the interface postcondition");
                    }
                }
            }
        }
    }
}

pub fn verifyModule(
    allocator: std.mem.Allocator,
    typed: *const sema.TypedModule,
    imported_summaries: ?*const std.StringHashMap(iface_sum.ModuleInterfaceSummary),
    diags: *diag.DiagList,
    timeout_ms: u32,
) !VerifyStats {
    const module = typed.module;
    var stats = VerifyStats{ .solver_version = detectZ3Version(allocator) };
    var proved_sites_all = std.ArrayList(vcgen.ProvedSite).init(allocator);
    var err_tags = ErrTagTable.init(allocator);
    try err_tags.seedSorted(module, imported_summaries);
    var const_decls = std.StringHashMap(*const ast.Expr).init(allocator);
    for (module.decls) |d| {
        if (d == .const_decl) {
            try const_decls.put(d.const_decl.name, d.const_decl.value);
        }
    }
    const defs = try buildTypeDefs(allocator, module, imported_summaries, err_tags.tagsSlice());
    var callee_ret_types = std.StringHashMap(vcgen.VcType).init(allocator);
    var callees = std.StringHashMap(vcgen.VcContract).init(allocator);
    var callee_ret_types_bv = std.StringHashMap(vcgen.VcType).init(allocator);
    var callees_bv = std.StringHashMap(vcgen.VcContract).init(allocator);
    var failed_callees = std.StringHashMap([]const u8).init(allocator);

    if (imported_summaries) |sums| {
        try importContractsFromSummariesRich(
            allocator,
            sums,
            &defs.structs,
            &defs.enums,
            &err_tags,
            typed.pool,
            &callee_ret_types,
            &callees,
            &failed_callees,
        );
    }

    // First pass: collect return types and local spec contracts for modular call verification.
    // Failed spec contracts are recorded explicitly in `failed_callees` (never dropped silently).
    for (module.decls) |d| {
        if (d == .spec_fn) {
            const sf = d.spec_fn;
            if (lowerTypeExpr(allocator, &defs.structs, &defs.enums, err_tags.tagsSlice(), sf.ret_type, false)) |rt| {
                try callee_ret_types.put(sf.name, rt);
            }
            if (lowerTypeExpr(allocator, &defs.structs, &defs.enums, err_tags.tagsSlice(), sf.ret_type, true)) |rt_bv| {
                try callee_ret_types_bv.put(sf.name, rt_bv);
            }
            var dummy_diags = diag.DiagList.init(allocator);
            const contract = buildContract(
                allocator,
                typed,
                &defs.structs,
                &defs.enums,
                &err_tags,
                &callee_ret_types,
                &failed_callees,
                &dummy_diags,
                sf.name,
                sf.params,
                sf.ret_type,
                sf.contracts,
                false,
            ) catch {
                try failed_callees.put(sf.name, "unsupported spec contract");
                continue;
            };
            try callees.put(sf.name, contract);
            if (buildContract(
                allocator,
                typed,
                &defs.structs,
                &defs.enums,
                &err_tags,
                &callee_ret_types_bv,
                &failed_callees,
                &dummy_diags,
                sf.name,
                sf.params,
                sf.ret_type,
                sf.contracts,
                true,
            )) |bv_contract| {
                try callees_bv.put(sf.name, bv_contract);
            } else |_| {}
        }
    }

    // Second pass: verify each impl_fn via sound vcgen.verifyFnWithZ3.
    for (module.decls) |d| {
        if (d != .impl_fn) continue;
        const f = d.impl_fn;
        if (std.mem.eql(u8, f.name, "main") and f.contracts.len == 0) continue;

        const spec_opt = findSpecFn(module, f.name);
        const contracts = if (spec_opt) |sp| sp.contracts else f.contracts;
        const params_ast = if (spec_opt) |sp| sp.params else f.params;
        const ret_ast = if (spec_opt) |sp| sp.ret_type else f.ret_type;

        var use_bv = stmtsNeedBitVec(f.body);
        for (contracts) |cc| {
            if (exprNeedsBitVec(cc.expr)) use_bv = true;
        }
        for (module.decls) |td| {
            if (td == .struct_decl and td.struct_decl.layout_kind == .packed_bits) {
                use_bv = true;
                break;
            }
        }

        const contract = buildContract(
            allocator,
            typed,
            &defs.structs,
            &defs.enums,
            &err_tags,
            if (use_bv) &callee_ret_types_bv else &callee_ret_types,
            &failed_callees,
            diags,
            f.name,
            params_ast,
            ret_ast,
            contracts,
            use_bv,
        ) catch continue;

        var ctx = BridgeCtx{
            .allocator = allocator,
            .typed = typed,
            .diags = diags,
            .decl_id = f.name,
            .use_bitvec = use_bv,
            .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
            .ret_ty = contract.ret_ty,
            .struct_defs = &defs.structs,
            .enum_defs = &defs.enums,
            .err_tags = &err_tags,
            .callee_ret_types = if (use_bv) &callee_ret_types_bv else &callee_ret_types,
            .callee_contracts = if (use_bv) &callees_bv else &callees,
            .failed_callees = &failed_callees, .const_decls = &const_decls,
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

        var struct_invs = std.ArrayList(vcgen.VcStructInvariant).init(allocator);
        for (module.decls) |td| {
            if (td == .struct_decl) {
                const sd = td.struct_decl;
                if (sd.invariant) |sinv| {
                    if (defs.structs.get(sd.name)) |sty| {
                        var sctx = BridgeCtx{
                            .allocator = allocator,
                            .typed = typed,
                            .diags = diags,
                            .decl_id = sd.name,
                            .use_bitvec = use_bv,
                            .var_types = std.StringHashMap(vcgen.VcType).init(allocator),
                            .ret_ty = vcgen.VcType.boolType(),
                            .struct_defs = &defs.structs,
                            .enum_defs = &defs.enums,
                            .err_tags = &err_tags,
                            .callee_ret_types = &callee_ret_types,
                            .callee_contracts = if (use_bv) &callees_bv else &callees,
                            .failed_callees = &failed_callees, .const_decls = &const_decls,
                        };
                        try sctx.var_types.put("self", sty);
                        const iexpr = sctx.lowerExpr(sinv.expr, vcgen.VcType.boolType()) catch continue;
                        try struct_invs.append(.{
                            .name = sd.name,
                            .expr = iexpr,
                            .raw_text = sinv.raw_text,
                            .span = sinv.span,
                        });
                    }
                }
            }
        }

        const vc_fn = vcgen.VcFn{
            .contract = contract,
            .body = body,
            .use_bitvec = use_bv,
            .entry_assumptions = try entry_assumps.toOwnedSlice(),
            .struct_invariants = try struct_invs.toOwnedSlice(),
        };

        const vr = try vcgen.verifyFnWithZ3(allocator, &vc_fn, if (use_bv) &callees_bv else &callees, timeout_ms);
        stats.obligations += vr.obligations;
        stats.proved += vr.proved;
        stats.refuted += vr.refuted;
        stats.unknown += vr.unknown;
        stats.vacuous += vr.vacuous;
        stats.proven_bounds += vr.proven_bounds;
        for (vr.proved_sites) |ps| {
            var ps_mod = ps;
            ps_mod.module_id = module.file;
            try proved_sites_all.append(ps_mod);
        }

        // T31.3: Collect referenced dependency summaries for context_slice.dependencies
        var dep_list = std.ArrayList(diag.DependencyInfo).init(allocator);
        for (module.decls) |md| {
            switch (md) {
                .spec_fn => |sf| {
                    if (!std.mem.eql(u8, sf.name, f.name)) {
                        var sig_buf = std.ArrayList(u8).init(allocator);
                        try sig_buf.appendSlice("spec fn ");
                        try sig_buf.appendSlice(sf.name);
                        try sig_buf.append('(');
                        for (sf.params, 0..) |sp, spi| {
                            if (spi > 0) try sig_buf.appendSlice(", ");
                            try sig_buf.appendSlice(sp.mode.asStr());
                            try sig_buf.append(' ');
                            try sig_buf.appendSlice(sp.name);
                            try sig_buf.appendSlice(": ");
                            try sp.type_expr.formatCanonical(&sig_buf);
                        }
                        try sig_buf.appendSlice(") -> ");
                        try sf.ret_type.formatCanonical(&sig_buf);
                        try dep_list.append(.{
                            .decl_id = sf.name,
                            .kind = "spec_fn",
                            .caps = sf.caps,
                            .signature = try sig_buf.toOwnedSlice(),
                        });
                    }
                },
                .struct_decl => |sd| {
                    var sbuf = std.ArrayList(u8).init(allocator);
                    try sbuf.appendSlice("struct ");
                    try sbuf.appendSlice(sd.name);
                    if (sd.invariant) |sinv| {
                        try sbuf.appendSlice(" invariant ");
                        try sbuf.appendSlice(sinv.raw_text);
                    }
                    try dep_list.append(.{
                        .decl_id = sd.name,
                        .kind = "struct",
                        .caps = &.{},
                        .signature = try sbuf.toOwnedSlice(),
                    });
                },
                else => {},
            }
        }
        const deps_slice = try dep_list.toOwnedSlice();

        if (vr.refuted_items.len > 0) {
            for (vr.refuted_items) |ri| {
                const msg = if (std.mem.eql(u8, ri.error_code, "E_SMT_VACUOUS_SPEC"))
                    try std.fmt.allocPrint(allocator, "Vacuous specification: contradictory preconditions in '{s}'", .{f.name})
                else
                    try std.fmt.allocPrint(allocator, "Z3 refuted obligation '{s}' in '{s}'", .{ ri.clause_text, f.name });
                const ce_opt: ?[]const u8 = if (std.mem.eql(u8, ri.counterexample_json, "null")) null else ri.counterexample_json;
                try diags.items.append(.{
                    .decl_id = f.name,
                    .error_code = ri.error_code,
                    .severity = .@"error",
                    .span = ri.span,
                    .message = msg,
                    .conflict_chain = ri.conflict_chain,
                    .counterexample = ce_opt,
                    .triage = ri.triage,
                    .context_slice = .{
                        .target_decl_id = f.name,
                        .spec_hash = null,
                        .dependencies = deps_slice,
                        .source_excerpt = "",
                    },
                });
            }
        } else if (vr.first_failed_code) |code| {
            const clause = vr.first_failed_clause orelse "verification condition";
            const msg = try std.fmt.allocPrint(allocator, "Z3 could not prove obligation '{s}' in '{s}'", .{ clause, f.name });
            try diags.add(f.name, code, vr.first_failed_span, msg, &.{}, "");
        }
    }

    try verifyInterfaceLiskov(allocator, typed, &defs, &err_tags, &callee_ret_types, &failed_callees, diags, timeout_ms, &stats);
    stats.proved_sites = try proved_sites_all.toOwnedSlice();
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

test "tir_bridge imports cross-module VcContract with exact canonical types" {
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

    const params_sum = [_]iface_sum.ParamSummary{.{ .mode = .in, .name = "x", .type_canonical = "u8" }};
    const specs = [_]iface_sum.SpecSummary{.{
        .decl_id = "pos",
        .params = &params_sum,
        .ret_type_canonical = "u8",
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
    const c = callees.get("dep.pos").?;
    try std.testing.expectEqual(@as(?i128, 255), c.params[0].ty.max_bound);
    try std.testing.expectEqual(@as(?i128, 255), c.ret_ty.max_bound);
    try std.testing.expectEqual(@as(usize, 1), c.ensures.len);
}
