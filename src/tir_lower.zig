const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const sema = @import("sema.zig");
const tir = @import("tir.zig");
const types = @import("types.zig");

pub const FnContracts = struct {
    requires: []const ast.ContractClause = &.{},
    ensures: []const ast.ContractClause = &.{},
};

pub const LoopHeaderKey = struct {
    fn_name: []const u8,
    header_bb: tir.BlockId,
};

pub const LoopHeaderKeyCtx = struct {
    pub fn hash(_: @This(), k: LoopHeaderKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.fn_name);
        h.update(std.mem.asBytes(&k.header_bb));
        return h.final();
    }
    pub fn eql(_: @This(), a: LoopHeaderKey, b: LoopHeaderKey) bool {
        return a.header_bb == b.header_bb and std.mem.eql(u8, a.fn_name, b.fn_name);
    }
};

pub const TirContractMap = struct {
    fn_contracts: std.StringHashMap(FnContracts),
    loop_invariants: std.HashMap(LoopHeaderKey, []const ast.ContractClause, LoopHeaderKeyCtx, 80),

    pub fn init(allocator: std.mem.Allocator) TirContractMap {
        return .{
            .fn_contracts = std.StringHashMap(FnContracts).init(allocator),
            .loop_invariants = std.HashMap(LoopHeaderKey, []const ast.ContractClause, LoopHeaderKeyCtx, 80).init(allocator),
        };
    }

    pub fn getFnContracts(self: *const TirContractMap, name: []const u8) FnContracts {
        return self.fn_contracts.get(name) orelse .{};
    }

    pub fn getLoopInvariants(self: *const TirContractMap, fn_name: []const u8, header_bb: tir.BlockId) []const ast.ContractClause {
        return self.loop_invariants.get(.{ .fn_name = fn_name, .header_bb = header_bb }) orelse &.{};
    }
};

pub const LoweredModule = struct {
    tir_mod: tir.TirModule,
    contracts: TirContractMap,
    /// Per-function alias origins: local_id -> origin place (if `let b = a;` or `let b = a.f;`).
    fn_alias_origins: std.StringHashMap([]const ?tir.Place),
};

const LoopCtx = struct {
    header_bb: tir.BlockId,
    exit_bb: tir.BlockId,
    body_bbs: std.ArrayList(tir.BlockId),
};

const BlockBuilder = struct {
    id: tir.BlockId,
    stmts: std.ArrayList(tir.TirStmt),
    terminator: ?tir.Terminator = null,
};

pub const FnLowerer = struct {
    allocator: std.mem.Allocator,
    typed: *const sema.TypedModule,
    contracts: *TirContractMap,
    fn_decl: *const ast.FnDecl,
    locals: std.ArrayList(tir.LocalDecl),
    alias_origins: std.ArrayList(?tir.Place),
    scopes: std.ArrayList(std.StringHashMap(tir.LocalId)),
    blocks: std.ArrayList(BlockBuilder),
    loops: std.ArrayList(tir.LoopInfo),
    loop_stack: std.ArrayList(LoopCtx),
    defer_stack: std.ArrayList([]const *ast.Stmt),
    errdefer_stack: std.ArrayList([]const *ast.Stmt),
    cur_bb: tir.BlockId = 0,
    ret_ty: types.TypeId,
    fn_caps: types.CapSet,
    is_err_ret: bool,
    has_unsafe: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        typed: *const sema.TypedModule,
        contracts: *TirContractMap,
        fn_decl: *const ast.FnDecl,
    ) !FnLowerer {
        const sig_id = typed.fn_sigs.get(fn_decl.name) orelse types.void_ty;
        const sig_node = typed.pool.get(sig_id);
        const ret_ty = if (sig_node == .fn_sig) sig_node.fn_sig.ret else types.void_ty;
        const fn_caps = if (sig_node == .fn_sig) sig_node.fn_sig.caps else types.CapSet.pure;
        const is_err_ret = typed.pool.get(ret_ty) == .error_union;

        var self = FnLowerer{
            .allocator = allocator,
            .typed = typed,
            .contracts = contracts,
            .fn_decl = fn_decl,
            .locals = std.ArrayList(tir.LocalDecl).init(allocator),
            .alias_origins = std.ArrayList(?tir.Place).init(allocator),
            .scopes = std.ArrayList(std.StringHashMap(tir.LocalId)).init(allocator),
            .blocks = std.ArrayList(BlockBuilder).init(allocator),
            .loops = std.ArrayList(tir.LoopInfo).init(allocator),
            .loop_stack = std.ArrayList(LoopCtx).init(allocator),
            .defer_stack = std.ArrayList([]const *ast.Stmt).init(allocator),
            .errdefer_stack = std.ArrayList([]const *ast.Stmt).init(allocator),
            .ret_ty = ret_ty,
            .fn_caps = fn_caps,
            .is_err_ret = is_err_ret,
        };

        // Local 0 is always the return slot.
        _ = try self.addLocal("__ret", ret_ty, true, .value, .return_slot, fn_decl.span);
        // Entry basic block 0.
        self.cur_bb = try self.newBlock();
        // Root scope.
        try self.pushScope();

        // Locals 1..N are parameters.
        const sig_params: []const types.FnParamType = if (sig_node == .fn_sig) sig_node.fn_sig.params else &.{};
        for (fn_decl.params, 0..) |p, idx| {
            const pty = if (idx < sig_params.len) sig_params[idx].ty else self.resolveTypeExpr(p.type_expr);
            const lid = try self.addLocal(p.name, pty, p.mode == .inout, p.mode, .param, p.span);
            try self.bindLocal(p.name, lid);
        }

        return self;
    }

    fn pushScope(self: *FnLowerer) !void {
        try self.scopes.append(std.StringHashMap(tir.LocalId).init(self.allocator));
    }

    fn popScope(self: *FnLowerer) void {
        if (self.scopes.items.len > 0) {
            _ = self.scopes.pop();
        }
    }

    fn bindLocal(self: *FnLowerer, name: []const u8, lid: tir.LocalId) !void {
        if (self.scopes.items.len > 0) {
            try self.scopes.items[self.scopes.items.len - 1].put(name, lid);
        }
    }

    fn lookupLocal(self: *const FnLowerer, name: []const u8) ?tir.LocalId {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |lid| return lid;
        }
        return null;
    }

    fn addLocal(
        self: *FnLowerer,
        name: []const u8,
        ty: types.TypeId,
        is_mutable: bool,
        pass_mode: ast.PassMode,
        kind: tir.LocalKind,
        span: diag.Span,
    ) !tir.LocalId {
        const id: tir.LocalId = @intCast(self.locals.items.len);
        try self.locals.append(.{
            .id = id,
            .name = name,
            .ty = ty,
            .is_mutable = is_mutable,
            .pass_mode = pass_mode,
            .kind = kind,
            .span = span,
        });
        try self.alias_origins.append(null);
        return id;
    }

    fn newTemp(self: *FnLowerer, ty: types.TypeId, span: diag.Span) !tir.LocalId {
        const name = try std.fmt.allocPrint(self.allocator, "_t{d}", .{self.locals.items.len});
        return self.addLocal(name, ty, true, .value, .temp, span);
    }

    fn newBlock(self: *FnLowerer) !tir.BlockId {
        const id: tir.BlockId = @intCast(self.blocks.items.len);
        try self.blocks.append(.{
            .id = id,
            .stmts = std.ArrayList(tir.TirStmt).init(self.allocator),
            .terminator = null,
        });
        if (self.loop_stack.items.len > 0) {
            try self.loop_stack.items[self.loop_stack.items.len - 1].body_bbs.append(id);
        }
        return id;
    }

    fn curBlock(self: *FnLowerer) *BlockBuilder {
        return &self.blocks.items[self.cur_bb];
    }

    fn curTerminated(self: *const FnLowerer) bool {
        return self.blocks.items[self.cur_bb].terminator != null;
    }

    fn emitStmt(self: *FnLowerer, st: tir.TirStmt) !void {
        if (self.curTerminated()) return;
        try self.curBlock().stmts.append(st);
    }

    fn setTerminator(self: *FnLowerer, term: tir.Terminator) void {
        if (self.curTerminated()) return;
        self.curBlock().terminator = term;
    }

    fn exprType(self: *const FnLowerer, expr: *const ast.Expr) types.TypeId {
        return self.typed.expr_types.get(expr) orelse types.i64_ty;
    }

    fn resolveTypeExpr(self: *const FnLowerer, te: *const ast.TypeExpr) types.TypeId {
        return switch (te.kind) {
            .primitive => types.TypePool.lookupPrimitive(te.name) orelse types.i64_ty,
            .named => {
                if (self.typed.struct_ids.get(te.name)) |id| return id;
                if (self.typed.enum_ids.get(te.name)) |id| return id;
                return types.i64_ty;
            },
            else => types.i64_ty,
        };
    }

    fn lookupFieldIndexAndType(self: *const FnLowerer, ty: types.TypeId, field_name: []const u8) struct { idx: u32, ty: types.TypeId } {
        const node = self.typed.pool.get(ty);
        if (node == .struct_type) {
            for (node.struct_type.fields, 0..) |f, i| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    return .{ .idx = @intCast(i), .ty = f.ty };
                }
            }
        }
        return .{ .idx = 0, .ty = types.i64_ty };
    }

    fn lowerPlace(self: *FnLowerer, expr: *const ast.Expr) anyerror!?tir.Place {
        switch (expr.*) {
            .ident => |id| {
                const lid = self.lookupLocal(id.name) orelse return null;
                return tir.Place{ .local = lid, .projections = &.{} };
            },
            .field => |f| {
                const base = (try self.lowerPlace(f.object)) orelse return null;
                const obj_ty = self.exprType(f.object);
                if (self.typed.pool.get(obj_ty) == .slice and (std.mem.eql(u8, f.name, "len") or std.mem.eql(u8, f.name, "ptr"))) {
                    return null;
                }
                if (self.typed.pool.get(obj_ty) == .optional and std.mem.eql(u8, f.name, "?")) {
                    return null;
                }
                const info = self.lookupFieldIndexAndType(obj_ty, f.name);
                var projs = try self.allocator.alloc(tir.Projection, base.projections.len + 1);
                @memcpy(projs[0..base.projections.len], base.projections);
                projs[base.projections.len] = .{ .field = .{
                    .index = info.idx,
                    .name = f.name,
                    .ty = info.ty,
                } };
                return tir.Place{ .local = base.local, .projections = projs };
            },
            .index => |ix| {
                if (self.typed.pool.get(self.exprType(ix.object)) == .raw_ptr) return null;
                const base = (try self.lowerPlace(ix.object)) orelse return null;
                const idx_op = try self.lowerExprToOperand(ix.idx);
                const idx_local = try self.ensureLocal(idx_op, self.exprType(ix.idx), ix.span);
                const elem_ty = self.exprType(expr);
                var projs = try self.allocator.alloc(tir.Projection, base.projections.len + 1);
                @memcpy(projs[0..base.projections.len], base.projections);
                projs[base.projections.len] = .{ .index = .{
                    .idx_local = idx_local,
                    .elem_ty = elem_ty,
                    .span = ix.span,
                } };
                return tir.Place{ .local = base.local, .projections = projs };
            },
            else => return null,
        }
    }

    fn ensureLocal(self: *FnLowerer, op: tir.Operand, ty: types.TypeId, span: diag.Span) !tir.LocalId {
        switch (op) {
            .copy => |p| if (p.projections.len == 0) return p.local,
            .move_sink => |p| if (p.projections.len == 0) return p.local,
            else => {},
        }
        const tmp = try self.newTemp(ty, span);
        try self.emitStmt(.{ .assign = .{
            .dst = .{ .local = tmp },
            .src = .{ .use = op },
            .span = span,
        } });
        return tmp;
    }

    fn lowerExprToOperand(self: *FnLowerer, expr: *const ast.Expr) anyerror!tir.Operand {
        const ty = self.exprType(expr);
        switch (expr.*) {
            .int_lit => |il| return .{ .const_int = .{ .value = il.value, .ty = ty } },
            .bool_lit => |bl| return .{ .const_bool = bl.value },
            .string_lit => |sl| return .{ .const_str = sl.raw },
            .null_lit => return .{ .null_val = ty },
            .error_val => |ev| return .{ .error_val = .{ .tag = ev.name, .ty = ty } },
            .ident => |id| {
                if (self.lookupLocal(id.name)) |lid| {
                    return .{ .copy = .{ .local = lid } };
                }
                for (self.typed.module.decls) |td| {
                    if (td == .const_decl and std.mem.eql(u8, td.const_decl.name, id.name)) {
                        return self.lowerExprToOperand(td.const_decl.value);
                    }
                }
                return .{ .const_str = id.name };
            },
            .result_ref => return .{ .copy = .{ .local = 0 } },
            .old_expr => |oe| return self.lowerExprToOperand(oe.inner),
            .float_lit => |fl| {
                const fty = self.exprType(expr);
                const bits: u8 = switch (self.typed.pool.get(fty)) {
                    .float_type => |fm| @intCast(fm.bits),
                    else => 64,
                };
                return .{ .const_float = .{ .raw = fl.raw, .bits = bits } };
            },
            .field => |f| {
                const obj_ty = self.exprType(f.object);
                if (obj_ty != types.invalid and self.typed.pool.get(obj_ty) == .struct_type and self.typed.pool.get(obj_ty).struct_type.layout_kind == .packed_bits) {
                    const st = self.typed.pool.get(obj_ty).struct_type;
                    const backing_ty = st.packed_backing orelse types.u64_ty;
                    var f_bw: u16 = 8;
                    var f_bo: u16 = 0;
                    for (st.fields) |sf| {
                        if (std.mem.eql(u8, sf.name, f.name)) {
                            f_bw = sf.bit_width orelse 8;
                            f_bo = sf.bit_offset;
                            break;
                        }
                    }
                    const mask: i128 = if (f_bw >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(f_bw)) - 1;
                    const raw_op = try self.lowerExprToOperand(f.object);
                    const raw_u = try self.newTemp(backing_ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = raw_u },
                        .src = .{ .cast = .{ .operand = raw_op, .target_ty = backing_ty } },
                        .span = f.span,
                    } });
                    const shifted = try self.newTemp(backing_ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = shifted },
                        .src = .{ .binary = .{ .op = .shr, .left = .{ .copy = .{ .local = raw_u } }, .right = .{ .const_int = .{ .value = f_bo, .ty = backing_ty } }, .ty = backing_ty } },
                        .span = f.span,
                    } });
                    const masked = try self.newTemp(backing_ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = masked },
                        .src = .{ .binary = .{ .op = .bit_and, .left = .{ .copy = .{ .local = shifted } }, .right = .{ .const_int = .{ .value = mask, .ty = backing_ty } }, .ty = backing_ty } },
                        .span = f.span,
                    } });
                    const res = try self.newTemp(ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = res },
                        .src = .{ .cast = .{ .operand = .{ .copy = .{ .local = masked } }, .target_ty = ty } },
                        .span = f.span,
                    } });
                    return .{ .copy = .{ .local = res } };
                }
                if (std.mem.eql(u8, f.name, "ptr") and self.typed.pool.get(obj_ty) == .slice) {
                    const sl_op = try self.lowerExprToOperand(f.object);
                    const tmp = try self.newTemp(ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .slice_ptr = .{ .slice = sl_op, .ptr_ty = ty } },
                        .span = f.span,
                    } });
                    return .{ .copy = .{ .local = tmp } };
                }
                if (std.mem.eql(u8, f.name, "?") and self.typed.pool.get(obj_ty) == .optional) {
                    const opt_op = try self.lowerExprToOperand(f.object);
                    const tmp = try self.newTemp(ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .opt_unwrap = .{ .opt = opt_op, .inner_ty = ty } },
                        .span = f.span,
                    } });
                    return .{ .copy = .{ .local = tmp } };
                }
                if (self.typed.pool.get(obj_ty) == .slice and std.mem.eql(u8, f.name, "len")) {
                    const base_place = (try self.lowerPlace(f.object)) orelse blk: {
                        const obj_op = try self.lowerExprToOperand(f.object);
                        const tmp_obj = try self.ensureLocal(obj_op, obj_ty, f.span);
                        break :blk tir.Place{ .local = tmp_obj };
                    };
                    const tmp = try self.newTemp(types.usize_ty, f.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .slice_len = base_place },
                        .span = f.span,
                    } });
                    return .{ .copy = .{ .local = tmp } };
                }
                if (try self.lowerPlace(expr)) |p| {
                    return .{ .copy = p };
                }
                const obj_op = try self.lowerExprToOperand(f.object);
                const obj_l = try self.ensureLocal(obj_op, obj_ty, f.span);
                const info = self.lookupFieldIndexAndType(obj_ty, f.name);
                const projs = try self.allocator.alloc(tir.Projection, 1);
                projs[0] = .{ .field = .{ .index = info.idx, .name = f.name, .ty = info.ty } };
                return .{ .copy = .{ .local = obj_l, .projections = projs } };
            },
            .index => |ix| {
                const obj_ty = self.exprType(ix.object);
                if (self.typed.pool.get(obj_ty) == .raw_ptr) {
                    const base_op = try self.lowerExprToOperand(ix.object);
                    const idx_op = try self.lowerExprToOperand(ix.idx);
                    const ep_tmp = try self.newTemp(obj_ty, ix.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = ep_tmp },
                        .src = .{ .ptr_arith = .{ .ptr = base_op, .offset = idx_op, .is_sub = false, .elem_ty = ty, .ptr_ty = obj_ty } },
                        .span = ix.span,
                    } });
                    const val_tmp = try self.newTemp(ty, ix.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = val_tmp },
                        .src = .{ .ptr_deref = .{ .ptr = .{ .copy = .{ .local = ep_tmp } }, .elem_ty = ty } },
                        .span = ix.span,
                    } });
                    return .{ .copy = .{ .local = val_tmp } };
                }
                if (try self.lowerPlace(expr)) |p| {
                    return .{ .copy = p };
                }
                const obj_op = try self.lowerExprToOperand(ix.object);
                const obj_l = try self.ensureLocal(obj_op, obj_ty, ix.span);
                const idx_op = try self.lowerExprToOperand(ix.idx);
                const idx_l = try self.ensureLocal(idx_op, self.exprType(ix.idx), ix.span);
                const projs = try self.allocator.alloc(tir.Projection, 1);
                projs[0] = .{ .index = .{ .idx_local = idx_l, .elem_ty = ty, .span = ix.span } };
                return .{ .copy = .{ .local = obj_l, .projections = projs } };
            },
            .unary => |u| {
                const op = try self.lowerExprToOperand(u.operand);
                const tmp = try self.newTemp(ty, u.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .unary = .{ .op = u.op, .operand = op, .ty = ty } },
                    .span = u.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .binary => |b| {
                if (b.op == .and_op) {
                    return self.lowerShortCircuit(b.left, b.right, true, b.span);
                }
                if (b.op == .or_op) {
                    return self.lowerShortCircuit(b.left, b.right, false, b.span);
                }
                const l = try self.lowerExprToOperand(b.left);
                const r = try self.lowerExprToOperand(b.right);
                const tmp = try self.newTemp(ty, b.span);
                if ((b.op == .add or b.op == .sub) and self.typed.pool.get(ty) == .raw_ptr) {
                    const rp = self.typed.pool.get(ty).raw_ptr;
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .ptr_arith = .{ .ptr = l, .offset = r, .is_sub = (b.op == .sub), .elem_ty = rp.elem, .ptr_ty = ty } },
                        .span = b.span,
                    } });
                } else {
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .binary = .{ .op = b.op, .left = l, .right = r, .ty = ty, .span = b.span } },
                        .span = b.span,
                    } });
                }
                return .{ .copy = .{ .local = tmp } };
            },
            .as_expr => |ae| {
                const val = try self.lowerExprToOperand(ae.value);
                const tmp = try self.newTemp(ty, ae.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .cast = .{ .operand = val, .target_ty = ty } },
                    .span = ae.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .struct_init => |si| {
                if (ty != types.invalid and self.typed.pool.get(ty) == .struct_type and self.typed.pool.get(ty).struct_type.layout_kind == .packed_bits) {
                    const st = self.typed.pool.get(ty).struct_type;
                    const backing_ty = st.packed_backing orelse types.u64_ty;
                    var acc = try self.newTemp(backing_ty, si.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = acc },
                        .src = .{ .use = .{ .const_int = .{ .value = 0, .ty = backing_ty } } },
                        .span = si.span,
                    } });
                    for (si.fields) |fi| {
                        var f_bw: u16 = 8;
                        var f_bo: u16 = 0;
                        for (st.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fi.name)) {
                                f_bw = sf.bit_width orelse 8;
                                f_bo = sf.bit_offset;
                                break;
                            }
                        }
                        const mask: i128 = if (f_bw >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(f_bw)) - 1;
                        const val_op = try self.lowerExprToOperand(fi.value);
                        const vw = try self.newTemp(backing_ty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = vw },
                            .src = .{ .cast = .{ .operand = val_op, .target_ty = backing_ty } },
                            .span = si.span,
                        } });
                        const ok_t = try self.newTemp(types.bool_ty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = ok_t },
                            .src = .{ .binary = .{ .op = .le, .left = .{ .copy = .{ .local = vw } }, .right = .{ .const_int = .{ .value = mask, .ty = backing_ty } }, .ty = types.bool_ty } },
                            .span = si.span,
                        } });
                        try self.emitStmt(.{ .assert_stmt = .{ .cond = .{ .copy = .{ .local = ok_t } }, .span = si.span } });
                        const masked = try self.newTemp(backing_ty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = masked },
                            .src = .{ .binary = .{ .op = .bit_and, .left = .{ .copy = .{ .local = vw } }, .right = .{ .const_int = .{ .value = mask, .ty = backing_ty } }, .ty = backing_ty } },
                            .span = si.span,
                        } });
                        const shifted = try self.newTemp(backing_ty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = shifted },
                            .src = .{ .binary = .{ .op = .shl, .left = .{ .copy = .{ .local = masked } }, .right = .{ .const_int = .{ .value = f_bo, .ty = backing_ty } }, .ty = backing_ty } },
                            .span = si.span,
                        } });
                        const next_acc = try self.newTemp(backing_ty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = next_acc },
                            .src = .{ .binary = .{ .op = .bit_or, .left = .{ .copy = .{ .local = acc } }, .right = .{ .copy = .{ .local = shifted } }, .ty = backing_ty } },
                            .span = si.span,
                        } });
                        acc = next_acc;
                    }
                    const out_tmp = try self.newTemp(ty, si.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = out_tmp },
                        .src = .{ .cast = .{ .operand = .{ .copy = .{ .local = acc } }, .target_ty = ty } },
                        .span = si.span,
                    } });
                    return .{ .copy = .{ .local = out_tmp } };
                }
                const is_union = (ty != types.invalid and self.typed.pool.get(ty) == .struct_type and self.typed.pool.get(ty).struct_type.layout_kind == .extern_union);
                if (is_union) {
                    const tmp = try self.newTemp(ty, si.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = tmp },
                        .src = .{ .aggregate_struct = .{ .ty = ty, .fields = &.{} } },
                        .span = si.span,
                    } });
                    for (si.fields) |fi| {
                        const raw = try self.lowerExprToOperand(fi.value);
                        const finfo = self.lookupFieldIndexAndType(ty, fi.name);
                        const projs = try self.allocator.alloc(tir.Projection, 1);
                        projs[0] = .{ .field = .{ .index = finfo.idx, .name = fi.name, .ty = finfo.ty } };
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = tmp, .projections = projs },
                            .src = .{ .use = raw },
                            .span = si.span,
                        } });
                    }
                    return .{ .copy = .{ .local = tmp } };
                }
                const decl_len: usize = if (ty != types.invalid and self.typed.pool.get(ty) == .struct_type)
                    self.typed.pool.get(ty).struct_type.fields.len
                else
                    si.fields.len;
                var field_ops = try self.allocator.alloc(tir.Operand, decl_len);
                for (0..decl_len) |di| field_ops[di] = .{ .const_int = .{ .value = 0, .ty = types.i64_ty } };
                for (si.fields, 0..) |fi, i| {
                    const raw = try self.lowerExprToOperand(fi.value);
                    const finfo = self.lookupFieldIndexAndType(ty, fi.name);
                    const decl_fty = finfo.ty;
                    const slot_idx: usize = if (finfo.idx < decl_len) finfo.idx else i;
                    const vty = self.exprType(fi.value);
                    if (self.typed.pool.get(decl_fty) == .optional and vty != types.invalid and
                        self.typed.pool.get(vty) != .optional and fi.value.* != .null_lit)
                    {
                        const wtmp = try self.newTemp(decl_fty, si.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = wtmp },
                            .src = .{ .opt_some = .{ .val = raw, .opt_ty = decl_fty } },
                            .span = si.span,
                        } });
                        field_ops[slot_idx] = .{ .copy = .{ .local = wtmp } };
                    } else {
                        field_ops[slot_idx] = raw;
                    }
                }
                const tmp = try self.newTemp(ty, si.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .aggregate_struct = .{ .ty = ty, .fields = field_ops } },
                    .span = si.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .slice_expr => |se| {
                const base = try self.lowerExprToOperand(se.object);
                const start_op = try self.lowerExprToOperand(se.start);
                const end_op = try self.lowerExprToOperand(se.end);
                const tmp = try self.newTemp(ty, se.span);
                if (try self.lowerPlace(se.object)) |bp| {
                    self.alias_origins.items[tmp] = bp;
                }
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .subslice = .{ .base = base, .start = start_op, .end = end_op, .ty = ty } },
                    .span = se.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .match_expr => |me| {
                const subj_ty = self.exprType(me.subject);
                const subj_op = try self.lowerExprToOperand(me.subject);
                const is_enum = (subj_ty != types.invalid and self.typed.pool.get(subj_ty) == .enum_type);
                const discr: tir.Operand = if (is_enum) blk: {
                    const dt = try self.newTemp(types.i64_ty, me.span);
                    try self.emitStmt(.{ .assign = .{ .dst = .{ .local = dt }, .src = .{ .enum_tag = subj_op }, .span = me.span } });
                    break :blk .{ .copy = .{ .local = dt } };
                } else subj_op;

                const tmp = try self.newTemp(ty, me.span);
                if (me.arms.len == 0) return .{ .copy = .{ .local = tmp } };
                const switch_bb = self.cur_bb;
                const join_bb = try self.newBlock();
                var targets = std.ArrayList(tir.SwitchTarget).init(self.allocator);
                var otherwise_bb: tir.BlockId = join_bb;
                for (me.arms, 0..) |arm, i| {
                    const arm_bb = try self.newBlock();
                    self.cur_bb = arm_bb;
                    try self.pushScope();
                    var variant_discr: i128 = @intCast(i);
                    var variant_idx: u32 = @intCast(i);
                    var payload_ty: types.TypeId = types.i64_ty;
                    if (is_enum and arm.pattern.kind == .variant) {
                        const en = self.typed.pool.get(subj_ty).enum_type;
                        var next_d: i128 = 0;
                        for (en.variants, 0..) |v, vi| {
                            const dv = v.discr orelse next_d;
                            next_d = dv + 1;
                            if (std.mem.eql(u8, v.name, arm.pattern.variant_name)) {
                                variant_discr = dv;
                                variant_idx = @intCast(vi);
                                if (v.payload) |pt| payload_ty = pt;
                                break;
                            }
                        }
                    }
                    if (arm.pattern.binding_name) |bn| {
                        const bid = try self.addLocal(bn, payload_ty, false, .value, .user_let, arm.span);
                        if (is_enum and arm.pattern.kind == .variant) {
                            try self.emitStmt(.{ .assign = .{
                                .dst = .{ .local = bid },
                                .src = .{ .enum_payload = .{ .val = subj_op, .variant_idx = variant_idx, .payload_ty = payload_ty } },
                                .span = arm.span,
                            } });
                        }
                        try self.bindLocal(bn, bid);
                    }
                    if (arm.body_expr) |be| {
                        const v = try self.lowerExprToOperand(be);
                        try self.emitStmt(.{ .assign = .{ .dst = .{ .local = tmp }, .src = .{ .use = v }, .span = arm.span } });
                    }
                    if (arm.body_stmts.len > 0) try self.lowerBlock(arm.body_stmts);
                    self.popScope();
                    if (!self.curTerminated()) {
                        self.setTerminator(.{ .goto = join_bb });
                    }
                    if (arm.pattern.kind == .wildcard or i + 1 == me.arms.len) {
                        otherwise_bb = arm_bb;
                    } else {
                        const val: i128 = switch (arm.pattern.kind) {
                            .int_lit => arm.pattern.int_val,
                            .bool_lit => if (arm.pattern.bool_val) 1 else 0,
                            .variant => variant_discr,
                            .wildcard => unreachable,
                        };
                        try targets.append(.{ .value = val, .target_bb = arm_bb });
                    }
                }
                self.cur_bb = switch_bb;
                self.setTerminator(.{ .switch_int = .{
                    .discr = discr,
                    .targets = try targets.toOwnedSlice(),
                    .otherwise_bb = otherwise_bb,
                    .span = me.span,
                } });
                self.cur_bb = join_bb;
                return .{ .copy = .{ .local = tmp } };
            },
            .catch_expr => |ce| {
                const tmp = try self.newTemp(ty, ce.span);
                const v = try self.lowerExprToOperand(ce.operand);
                const ok_flag = try self.newTemp(types.bool_ty, ce.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = ok_flag },
                    .src = .{ .err_is_ok = v },
                    .span = ce.span,
                } });
                const branch_bb = self.cur_bb;
                const ok_bb = try self.newBlock();
                const err_bb = try self.newBlock();
                const join_bb = try self.newBlock();

                self.cur_bb = ok_bb;
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .err_unwrap_val = .{ .union_val = v, .ok_ty = ty } },
                    .span = ce.span,
                } });
                if (!self.curTerminated()) self.setTerminator(.{ .goto = join_bb });

                self.cur_bb = err_bb;
                try self.pushScope();
                if (ce.err_binding) |eb| {
                    const eid = try self.addLocal(eb, types.u16_ty, false, .value, .user_let, ce.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = eid },
                        .src = .{ .err_unwrap_tag = v },
                        .span = ce.span,
                    } });
                    try self.bindLocal(eb, eid);
                }
                if (ce.fallback_expr) |fe| {
                    const fv = try self.lowerExprToOperand(fe);
                    try self.emitStmt(.{ .assign = .{ .dst = .{ .local = tmp }, .src = .{ .use = fv }, .span = ce.span } });
                }
                if (ce.fallback_stmts.len > 0) try self.lowerBlock(ce.fallback_stmts);
                self.popScope();
                if (!self.curTerminated()) self.setTerminator(.{ .goto = join_bb });

                self.cur_bb = branch_bb;
                self.setTerminator(.{ .branch = .{
                    .cond = .{ .copy = .{ .local = ok_flag } },
                    .then_bb = ok_bb,
                    .else_bb = err_bb,
                    .span = ce.span,
                } });
                self.cur_bb = join_bb;
                return .{ .copy = .{ .local = tmp } };
            },
            .array_lit => |al| {
                var elem_ops = try self.allocator.alloc(tir.Operand, al.elems.len);
                var elem_ty: types.TypeId = if (ty != types.invalid and self.typed.pool.get(ty) == .array)
                    self.typed.pool.get(ty).array.elem
                else
                    types.i64_ty;
                for (al.elems, 0..) |el, i| {
                    if (i == 0 and (ty == types.invalid or self.typed.pool.get(ty) != .array)) {
                        elem_ty = self.exprType(el);
                    }
                    elem_ops[i] = try self.lowerExprToOperand(el);
                }
                const tmp = try self.newTemp(ty, al.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .aggregate_array = .{ .ty = ty, .elem_ty = elem_ty, .elems = elem_ops, .repeat_count = al.repeat_count } },
                    .span = al.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .cfg_expr => return .{ .const_bool = false },
            .embed_file_expr => |ef| return .{ .const_bytes = ef.bytes orelse "" },
            .addr_of => |ao| {
                const place = if (try self.lowerPlace(ao.operand)) |p| p else blk_ap: {
                    const op_ty = self.exprType(ao.operand);
                    const op_val = try self.lowerExprToOperand(ao.operand);
                    const op_l = try self.ensureLocal(op_val, op_ty, ao.span);
                    break :blk_ap tir.Place{ .local = op_l };
                };
                const tmp = try self.newTemp(ty, ao.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .addr_of = .{ .place = place, .ptr_ty = ty } },
                    .span = ao.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .deref => |dr| {
                const ptr_op = try self.lowerExprToOperand(dr.operand);
                const tmp = try self.newTemp(ty, dr.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .ptr_deref = .{ .ptr = ptr_op, .elem_ty = ty } },
                    .span = dr.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .ptr_cast => |pc| {
                const val_op = try self.lowerExprToOperand(pc.value);
                const tmp = try self.newTemp(ty, pc.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .ptr_cast = .{ .val = val_op, .target_ty = ty } },
                    .span = pc.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .int_from_ptr => |ip| {
                const val_op = try self.lowerExprToOperand(ip.value);
                const tmp = try self.newTemp(types.usize_ty, ip.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .int_from_ptr = .{ .val = val_op } },
                    .span = ip.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .ptr_from_int => |pi| {
                const val_op = try self.lowerExprToOperand(pi.value);
                const tmp = try self.newTemp(ty, pi.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .ptr_from_int = .{ .val = val_op, .target_ty = ty } },
                    .span = pi.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .slice_from_raw_parts => |sf| {
                const ptr_op = try self.lowerExprToOperand(sf.ptr);
                const len_op = try self.lowerExprToOperand(sf.len);
                const tmp = try self.newTemp(ty, sf.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .slice_from_raw_parts = .{ .ptr = ptr_op, .len = len_op, .slice_ty = ty } },
                    .span = sf.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .size_of_expr => |so| {
                const tty = self.resolveTypeExpr(so.target);
                const lay = self.typed.pool.computeLayout(tty);
                return .{ .const_int = .{ .value = @intCast(lay.size), .ty = types.usize_ty } };
            },
            .align_of_expr => |ao| {
                const tty = self.resolveTypeExpr(ao.target);
                const lay = self.typed.pool.computeLayout(tty);
                return .{ .const_int = .{ .value = @intCast(lay.alignment), .ty = types.usize_ty } };
            },
            .offset_of_expr => |oo| {
                const tty = self.resolveTypeExpr(oo.target);
                const off = self.typed.pool.computeFieldOffset(tty, oo.field_name) orelse 0;
                return .{ .const_int = .{ .value = @intCast(off), .ty = types.usize_ty } };
            },
            .volatile_load => |vl| {
                const ptr_op = try self.lowerExprToOperand(vl.ptr);
                const tmp = try self.newTemp(ty, vl.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .ptr_deref = .{ .ptr = ptr_op, .elem_ty = ty, .is_volatile = true } },
                    .span = vl.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .volatile_store => |vs| {
                const ptr_op = try self.lowerExprToOperand(vs.ptr);
                const val_op = try self.lowerExprToOperand(vs.value);
                const pty = self.exprType(vs.ptr);
                const elem_ty = if (pty != types.invalid and self.typed.pool.get(pty) == .raw_ptr) self.typed.pool.get(pty).raw_ptr.elem else self.exprType(vs.value);
                try self.emitStmt(.{ .ptr_store = .{ .ptr = ptr_op, .val = val_op, .elem_ty = elem_ty, .is_volatile = true, .span = vs.span } });
                return .{ .const_int = .{ .value = 0, .ty = types.void_ty } };
            },
            .bit_cast => |bc| {
                const val_op = try self.lowerExprToOperand(bc.value);
                const src_ty = self.exprType(bc.value);
                const tmp = try self.newTemp(ty, bc.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .bit_cast = .{ .operand = val_op, .src_ty = src_ty, .target_ty = ty } },
                    .span = bc.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .atomic_load => |al| {
                const p_op = try self.lowerExprToOperand(al.ptr);
                const o_op = try self.lowerExprToOperand(al.order);
                const args = try self.allocator.dupe(tir.Operand, &.{ p_op, o_op });
                const modes = try self.allocator.dupe(ast.PassMode, &.{ .in, .in });
                const tmp = try self.newTemp(ty, al.span);
                const next_bb = try self.newBlock();
                self.setTerminator(.{ .call = .{ .dst = .{ .local = tmp }, .callee_name = "jig_os_atomic_load_i64", .args = args, .param_modes = modes, .next_bb = next_bb, .span = al.span } });
                self.cur_bb = next_bb;
                return .{ .copy = .{ .local = tmp } };
            },
            .atomic_store => |as_| {
                const p_op = try self.lowerExprToOperand(as_.ptr);
                const v_op = try self.lowerExprToOperand(as_.value);
                const o_op = try self.lowerExprToOperand(as_.order);
                const args = try self.allocator.dupe(tir.Operand, &.{ p_op, v_op, o_op });
                const modes = try self.allocator.dupe(ast.PassMode, &.{ .in, .in, .in });
                const next_bb = try self.newBlock();
                self.setTerminator(.{ .call = .{ .dst = null, .callee_name = "jig_os_atomic_store_i64", .args = args, .param_modes = modes, .next_bb = next_bb, .span = as_.span } });
                self.cur_bb = next_bb;
                return .{ .const_int = .{ .value = 0, .ty = types.void_ty } };
            },
            .atomic_cas => |ac| {
                const p_op = try self.lowerExprToOperand(ac.ptr);
                const e_op = try self.lowerExprToOperand(ac.expected);
                const d_op = try self.lowerExprToOperand(ac.desired);
                const ok_op = try self.lowerExprToOperand(ac.ok_order);
                const fl_op = try self.lowerExprToOperand(ac.fail_order);
                const args = try self.allocator.dupe(tir.Operand, &.{ p_op, e_op, d_op, ok_op, fl_op });
                const modes = try self.allocator.dupe(ast.PassMode, &.{ .in, .in, .in, .in, .in });
                const tmp_i = try self.newTemp(types.i64_ty, ac.span);
                const next_bb = try self.newBlock();
                self.setTerminator(.{ .call = .{ .dst = .{ .local = tmp_i }, .callee_name = "jig_os_atomic_cas_i64", .args = args, .param_modes = modes, .next_bb = next_bb, .span = ac.span } });
                self.cur_bb = next_bb;
                const tmp_b = try self.newTemp(types.bool_ty, ac.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp_b },
                    .src = .{ .binary = .{ .op = .ne, .left = .{ .copy = .{ .local = tmp_i } }, .right = .{ .const_int = .{ .value = 0, .ty = types.i64_ty } }, .ty = types.bool_ty, .span = ac.span } },
                    .span = ac.span,
                } });
                return .{ .copy = .{ .local = tmp_b } };
            },
            .atomic_rmw => |ar| {
                const p_op = try self.lowerExprToOperand(ar.ptr);
                const op_op = try self.lowerExprToOperand(ar.op);
                const v_op = try self.lowerExprToOperand(ar.value);
                const o_op = try self.lowerExprToOperand(ar.order);
                const args = try self.allocator.dupe(tir.Operand, &.{ p_op, op_op, v_op, o_op });
                const modes = try self.allocator.dupe(ast.PassMode, &.{ .in, .in, .in, .in });
                const tmp = try self.newTemp(ty, ar.span);
                const next_bb = try self.newBlock();
                self.setTerminator(.{ .call = .{ .dst = .{ .local = tmp }, .callee_name = "jig_os_atomic_rmw_i64", .args = args, .param_modes = modes, .next_bb = next_bb, .span = ar.span } });
                self.cur_bb = next_bb;
                return .{ .copy = .{ .local = tmp } };
            },
            .fn_addr => |fa| {
                const tmp = try self.newTemp(types.u64_ty, fa.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .fn_addr = fa.fn_name },
                    .span = fa.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .bit_builtin => |bb| {
                const op = try self.lowerExprToOperand(bb.operand);
                const op_ty = self.exprType(bb.operand);
                const tmp = try self.newTemp(ty, bb.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .bit_builtin = .{ .kind = bb.kind, .operand = op, .op_ty = op_ty, .ret_ty = ty } },
                    .span = bb.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .comptime_expr => |ce| {
                if (ce.expr) |inner| return try self.lowerExprToOperand(inner);
                return .{ .const_int = .{ .value = 0, .ty = types.i64_ty } };
            },
            .variant_lit => |vl| {
                const pl_op: ?tir.Operand = if (vl.payload) |pl| try self.lowerExprToOperand(pl) else null;
                var v_idx: u32 = 0;
                if (ty != types.invalid and self.typed.pool.get(ty) == .enum_type) {
                    for (self.typed.pool.get(ty).enum_type.variants, 0..) |v, i| {
                        if (std.mem.eql(u8, v.name, vl.variant_name)) {
                            v_idx = @intCast(i);
                            break;
                        }
                    }
                }
                const tmp = try self.newTemp(ty, vl.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .aggregate_enum = .{ .ty = ty, .variant_idx = v_idx, .payload = pl_op } },
                    .span = vl.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .try_expr => |te| {
                const eu_ty = self.exprType(te.operand);
                const eu_op = try self.lowerExprToOperand(te.operand);
                const ok_flag = try self.newTemp(types.bool_ty, te.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = ok_flag },
                    .src = .{ .err_is_ok = eu_op },
                    .span = te.span,
                } });
                const branch_bb = self.cur_bb;
                const ok_bb = try self.newBlock();
                const err_bb = try self.newBlock();

                self.cur_bb = err_bb;
                const tag_tmp = try self.newTemp(types.u16_ty, te.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tag_tmp },
                    .src = .{ .err_unwrap_tag = eu_op },
                    .span = te.span,
                } });
                const ret_eu_tmp = try self.newTemp(self.ret_ty, te.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = ret_eu_tmp },
                    .src = .{ .err_wrap_tag = .{ .tag_op = .{ .copy = .{ .local = tag_tmp } }, .err_union_ty = self.ret_ty } },
                    .span = te.span,
                } });
                if (self.errdefer_stack.items.len > 0) {
                    var ei = self.errdefer_stack.items.len;
                    while (ei > 0) {
                        ei -= 1;
                        try self.lowerBlock(self.errdefer_stack.items[ei]);
                    }
                }
                if (self.defer_stack.items.len > 0) {
                    var di = self.defer_stack.items.len;
                    while (di > 0) {
                        di -= 1;
                        try self.lowerBlock(self.defer_stack.items[di]);
                    }
                }
                self.setTerminator(.{ .ret = .{ .value = .{ .copy = .{ .local = ret_eu_tmp } }, .span = te.span } });

                self.cur_bb = branch_bb;
                self.setTerminator(.{ .branch = .{
                    .cond = .{ .copy = .{ .local = ok_flag } },
                    .then_bb = ok_bb,
                    .else_bb = err_bb,
                    .span = te.span,
                } });

                self.cur_bb = ok_bb;
                const ok_ty: types.TypeId = if (eu_ty != types.invalid and self.typed.pool.get(eu_ty) == .error_union)
                    self.typed.pool.get(eu_ty).error_union.payload
                else
                    ty;
                const tmp = try self.newTemp(ok_ty, te.span);
                try self.emitStmt(.{ .assign = .{
                    .dst = .{ .local = tmp },
                    .src = .{ .err_unwrap_val = .{ .union_val = eu_op, .ok_ty = ok_ty } },
                    .span = te.span,
                } });
                return .{ .copy = .{ .local = tmp } };
            },
            .call => {
                const tmp = try self.newTemp(ty, expr.span());
                try self.lowerCallInto(expr, .{ .local = tmp }, null);
                return .{ .copy = .{ .local = tmp } };
            },
        }
    }

    fn lowerShortCircuit(
        self: *FnLowerer,
        left: *const ast.Expr,
        right: *const ast.Expr,
        is_and: bool,
        span: diag.Span,
    ) anyerror!tir.Operand {
        const res_tmp = try self.newTemp(types.bool_ty, span);
        const l_op = try self.lowerExprToOperand(left);

        const rhs_bb = try self.newBlock();
        const short_bb = try self.newBlock();
        const merge_bb = try self.newBlock();

        if (is_and) {
            self.setTerminator(.{ .branch = .{
                .cond = l_op,
                .then_bb = rhs_bb,
                .else_bb = short_bb,
                .span = span,
            } });
        } else {
            self.setTerminator(.{ .branch = .{
                .cond = l_op,
                .then_bb = short_bb,
                .else_bb = rhs_bb,
                .span = span,
            } });
        }

        // Short-circuit branch.
        self.cur_bb = short_bb;
        try self.emitStmt(.{ .assign = .{
            .dst = .{ .local = res_tmp },
            .src = .{ .use = .{ .const_bool = !is_and } },
            .span = span,
        } });
        self.setTerminator(.{ .goto = merge_bb });

        // RHS branch.
        self.cur_bb = rhs_bb;
        const r_op = try self.lowerExprToOperand(right);
        try self.emitStmt(.{ .assign = .{
            .dst = .{ .local = res_tmp },
            .src = .{ .use = r_op },
            .span = span,
        } });
        self.setTerminator(.{ .goto = merge_bb });

        self.cur_bb = merge_bb;
        return .{ .copy = .{ .local = res_tmp } };
    }

    fn lowerCallInto(
        self: *FnLowerer,
        expr: *const ast.Expr,
        dst: ?tir.Place,
        unwind_err_bb: ?tir.BlockId,
    ) anyerror!void {
        const c = expr.call;
        const call_info = self.typed.call_targets.get(expr);
        var callee_mod: ?[]const u8 = null;
        var callee_name: []const u8 = c.callee;
        var type_args: []const types.TypeId = &.{};
        var param_modes: []const ast.PassMode = &.{};

        if (call_info) |ci| {
            callee_mod = ci.module_alias;
            callee_name = ci.decl_name;
            type_args = ci.type_args;
            const sig_node = self.typed.pool.get(ci.sig_id);
            if (sig_node == .fn_sig) {
                var modes = try self.allocator.alloc(ast.PassMode, sig_node.fn_sig.params.len);
                for (sig_node.fn_sig.params, 0..) |sp, i| modes[i] = sp.mode;
                param_modes = modes;
            }
        }

        // Detect Arena instance method calls (`a.deinit()`, `a.len()`, `a.alloc(...)`, etc.).
        // `deinit` consumes the receiver via `Operand.move_sink`, while other methods copy/use it,
        // so `a.deinit(); a.len();` and double `a.deinit()` both trigger `E_USE_AFTER_SINK`.
        var arena_recv_op: ?tir.Operand = null;
        var is_arena_deinit = false;
        if (std.mem.indexOfScalar(u8, c.callee, '.')) |dot| {
            const recv_name = c.callee[0..dot];
            const mname = c.callee[dot + 1 ..];
            if (self.lookupLocal(recv_name)) |recv_id| {
                const rty = self.locals.items[recv_id].ty;
                if (rty != types.invalid and self.typed.pool.get(rty) == .arena) {
                    if (std.mem.eql(u8, mname, "deinit")) {
                        arena_recv_op = .{ .move_sink = .{ .local = recv_id } };
                        is_arena_deinit = true;
                    } else {
                        arena_recv_op = .{ .copy = .{ .local = recv_id } };
                    }
                }
            }
        }

        const extra: usize = if (arena_recv_op != null) 1 else 0;
        var args = try self.allocator.alloc(tir.Operand, c.args.len + extra);
        if (arena_recv_op) |rop| {
            args[0] = rop;
            var modes = try self.allocator.alloc(ast.PassMode, c.args.len + 1);
            modes[0] = if (is_arena_deinit) .sink else .inout;
            for (0..c.args.len) |i| modes[i + 1] = if (i < param_modes.len) param_modes[i] else .value;
            param_modes = modes;
        }
        for (c.args, 0..) |arg_e, i| {
            const mode_idx = i + extra;
            const mode: ast.PassMode = if (mode_idx < param_modes.len) param_modes[mode_idx] else .value;
            if (mode == .sink) {
                if (try self.lowerPlace(arg_e)) |p| {
                    args[mode_idx] = .{ .move_sink = p };
                    continue;
                }
            }
            var arg_op = try self.lowerExprToOperand(arg_e);
            if (arg_op == .const_str and (callee_mod != null or (!std.mem.eql(u8, callee_name, "println_str") and !std.mem.eql(u8, callee_name, "print_str")))) {
                const arg_ty = self.exprType(arg_e);
                if (arg_ty != types.invalid and self.typed.pool.get(arg_ty) == .slice) {
                    const stmp = try self.newTemp(arg_ty, arg_e.span());
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = stmp },
                        .src = .{ .use = arg_op },
                        .span = arg_e.span(),
                    } });
                    arg_op = .{ .copy = .{ .local = stmp } };
                }
            }
            args[mode_idx] = arg_op;
        }

        const next_bb = try self.newBlock();
        self.setTerminator(.{ .call = .{
            .dst = dst,
            .callee_module = callee_mod,
            .callee_name = callee_name,
            .type_args = type_args,
            .param_modes = param_modes,
            .args = args,
            .borrows_arg_idx = if (call_info) |ci| ci.borrows_arg_idx else null,
            .next_bb = next_bb,
            .unwind_err_bb = unwind_err_bb,
            .span = c.span,
        } });
        self.cur_bb = next_bb;
    }

    fn lowerBlock(self: *FnLowerer, stmts: []const *ast.Stmt) anyerror!void {
        try self.pushScope();
        defer self.popScope();
        for (stmts) |st| {
            if (self.curTerminated()) break;
            try self.lowerStmt(st);
        }
    }

    fn lowerStmt(self: *FnLowerer, stmt: *const ast.Stmt) anyerror!void {
        switch (stmt.*) {
            .let_stmt => |ls| {
                const ty = self.typed.local_types.get(stmt) orelse self.exprType(ls.value);
                const lid = try self.addLocal(ls.name, ty, false, .value, .user_let, ls.span);
                // Track alias origin before binding.
                if (try self.lowerPlace(ls.value)) |origin_place| {
                    self.alias_origins.items[lid] = origin_place;
                }
                if (ls.value.* == .call) {
                    try self.lowerCallInto(ls.value, .{ .local = lid }, null);
                } else {
                    const val = try self.lowerExprToOperand(ls.value);
                    const val_ty = self.exprType(ls.value);
                    const rv: tir.Rvalue = if (ty != types.invalid and val_ty != types.invalid and
                        self.typed.pool.get(ty) == .optional and self.typed.pool.get(val_ty) != .optional and ls.value.* != .null_lit)
                        .{ .opt_some = .{ .val = val, .opt_ty = ty } }
                    else
                        .{ .use = val };
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = lid },
                        .src = rv,
                        .span = ls.span,
                    } });
                }
                try self.bindLocal(ls.name, lid);
            },
            .var_stmt => |vs| {
                const ty = self.typed.local_types.get(stmt) orelse self.exprType(vs.value);
                const lid = try self.addLocal(vs.name, ty, true, .value, .user_var, vs.span);
                if (try self.lowerPlace(vs.value)) |origin_place| {
                    self.alias_origins.items[lid] = origin_place;
                }
                if (vs.value.* == .call) {
                    try self.lowerCallInto(vs.value, .{ .local = lid }, null);
                } else {
                    const val = try self.lowerExprToOperand(vs.value);
                    const val_ty = self.exprType(vs.value);
                    const rv: tir.Rvalue = if (ty != types.invalid and val_ty != types.invalid and
                        self.typed.pool.get(ty) == .optional and self.typed.pool.get(val_ty) != .optional and vs.value.* != .null_lit)
                        .{ .opt_some = .{ .val = val, .opt_ty = ty } }
                    else
                        .{ .use = val };
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = lid },
                        .src = rv,
                        .span = vs.span,
                    } });
                }
                try self.bindLocal(vs.name, lid);
            },
            .assign_stmt => |as| {
                if (as.target.* == .deref) {
                    const ptr_op = try self.lowerExprToOperand(as.target.deref.operand);
                    const rhs_op = try self.lowerExprToOperand(as.value);
                    const dst_ty = self.exprType(as.target);
                    try self.emitStmt(.{ .ptr_store = .{ .ptr = ptr_op, .val = rhs_op, .elem_ty = dst_ty, .span = as.span } });
                    return;
                }
                if (as.target.* == .index and self.typed.pool.get(self.exprType(as.target.index.object)) == .raw_ptr) {
                    const ix = as.target.index;
                    const base_ty = self.exprType(ix.object);
                    const dst_ty = self.exprType(as.target);
                    const base_op = try self.lowerExprToOperand(ix.object);
                    const idx_op = try self.lowerExprToOperand(ix.idx);
                    const rhs_op = try self.lowerExprToOperand(as.value);
                    const ep_tmp = try self.newTemp(base_ty, ix.span);
                    try self.emitStmt(.{ .assign = .{
                        .dst = .{ .local = ep_tmp },
                        .src = .{ .ptr_arith = .{ .ptr = base_op, .offset = idx_op, .is_sub = false, .elem_ty = dst_ty, .ptr_ty = base_ty } },
                        .span = ix.span,
                    } });
                    try self.emitStmt(.{ .ptr_store = .{ .ptr = .{ .copy = .{ .local = ep_tmp } }, .val = rhs_op, .elem_ty = dst_ty, .span = as.span } });
                    return;
                }
                if (as.target.* == .field) {
                    const f = as.target.field;
                    const obj_ty = self.exprType(f.object);
                    if (obj_ty != types.invalid and self.typed.pool.get(obj_ty) == .struct_type and self.typed.pool.get(obj_ty).struct_type.layout_kind == .packed_bits) {
                        const st = self.typed.pool.get(obj_ty).struct_type;
                        const backing_ty = st.packed_backing orelse types.u64_ty;
                        const backing_bits = self.typed.pool.get(backing_ty).int_type.effectiveBits();
                        var f_bw: u16 = 8;
                        var f_bo: u16 = 0;
                        for (st.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, f.name)) {
                                f_bw = sf.bit_width orelse 8;
                                f_bo = sf.bit_offset;
                                break;
                            }
                        }
                        const mask_u: u128 = if (f_bw >= 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(f_bw)) - 1;
                        const all_ones: u128 = if (backing_bits >= 64) std.math.maxInt(u64) else (@as(u128, 1) << @intCast(backing_bits)) - 1;
                        const clear_mask_u: u128 = (~(mask_u << @intCast(f_bo))) & all_ones;
                        const rhs_op = try self.lowerExprToOperand(as.value);
                        const obj_op = try self.lowerExprToOperand(f.object);
                        const obj_place = (try self.lowerPlace(f.object)) orelse return;
                        const vw = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = vw },
                            .src = .{ .cast = .{ .operand = rhs_op, .target_ty = backing_ty } },
                            .span = as.span,
                        } });
                        const ok_t = try self.newTemp(types.bool_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = ok_t },
                            .src = .{ .binary = .{ .op = .le, .left = .{ .copy = .{ .local = vw } }, .right = .{ .const_int = .{ .value = @intCast(mask_u), .ty = backing_ty } }, .ty = types.bool_ty } },
                            .span = as.span,
                        } });
                        try self.emitStmt(.{ .assert_stmt = .{ .cond = .{ .copy = .{ .local = ok_t } }, .span = as.span } });
                        const raw_u = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = raw_u },
                            .src = .{ .cast = .{ .operand = obj_op, .target_ty = backing_ty } },
                            .span = as.span,
                        } });
                        const cleared = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = cleared },
                            .src = .{ .binary = .{ .op = .bit_and, .left = .{ .copy = .{ .local = raw_u } }, .right = .{ .const_int = .{ .value = @intCast(clear_mask_u), .ty = backing_ty } }, .ty = backing_ty } },
                            .span = as.span,
                        } });
                        const masked = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = masked },
                            .src = .{ .binary = .{ .op = .bit_and, .left = .{ .copy = .{ .local = vw } }, .right = .{ .const_int = .{ .value = @intCast(mask_u), .ty = backing_ty } }, .ty = backing_ty } },
                            .span = as.span,
                        } });
                        const shifted = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = shifted },
                            .src = .{ .binary = .{ .op = .shl, .left = .{ .copy = .{ .local = masked } }, .right = .{ .const_int = .{ .value = f_bo, .ty = backing_ty } }, .ty = backing_ty } },
                            .span = as.span,
                        } });
                        const merged = try self.newTemp(backing_ty, as.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = merged },
                            .src = .{ .binary = .{ .op = .bit_or, .left = .{ .copy = .{ .local = cleared } }, .right = .{ .copy = .{ .local = shifted } }, .ty = backing_ty } },
                            .span = as.span,
                        } });
                        try self.emitStmt(.{ .assign = .{
                            .dst = obj_place,
                            .src = .{ .cast = .{ .operand = .{ .copy = .{ .local = merged } }, .target_ty = obj_ty } },
                            .span = as.span,
                        } });
                        return;
                    }
                }
                const dst = (try self.lowerPlace(as.target)) orelse return;
                const rhs_op = try self.lowerExprToOperand(as.value);
                const dst_ty = self.exprType(as.target);
                const rhs_ty = self.exprType(as.value);
                const rval: tir.Rvalue = switch (as.op) {
                    .assign => if (dst_ty != types.invalid and rhs_ty != types.invalid and
                        self.typed.pool.get(dst_ty) == .optional and self.typed.pool.get(rhs_ty) != .optional and as.value.* != .null_lit)
                        .{ .opt_some = .{ .val = rhs_op, .opt_ty = dst_ty } }
                    else
                        .{ .use = rhs_op },
                    .add_assign => .{ .binary = .{ .op = .add, .left = .{ .copy = dst }, .right = rhs_op, .ty = dst_ty, .span = as.span } },
                    .sub_assign => .{ .binary = .{ .op = .sub, .left = .{ .copy = dst }, .right = rhs_op, .ty = dst_ty, .span = as.span } },
                    .mul_assign => .{ .binary = .{ .op = .mul, .left = .{ .copy = dst }, .right = rhs_op, .ty = dst_ty, .span = as.span } },
                    .div_assign => .{ .binary = .{ .op = .div, .left = .{ .copy = dst }, .right = rhs_op, .ty = dst_ty, .span = as.span } },
                };
                try self.emitStmt(.{ .assign = .{
                    .dst = dst,
                    .src = rval,
                    .span = as.span,
                } });
            },
            .if_stmt => |ifs| {
                const cond_op = try self.lowerExprToOperand(ifs.cond);
                const then_bb = try self.newBlock();
                const else_bb = if (ifs.else_block.len > 0) try self.newBlock() else 0;
                const merge_bb = try self.newBlock();

                self.setTerminator(.{ .branch = .{
                    .cond = cond_op,
                    .then_bb = then_bb,
                    .else_bb = if (ifs.else_block.len > 0) else_bb else merge_bb,
                    .span = ifs.span,
                } });

                self.cur_bb = then_bb;
                try self.lowerBlock(ifs.then_block);
                if (!self.curTerminated()) {
                    self.setTerminator(.{ .goto = merge_bb });
                }

                if (ifs.else_block.len > 0) {
                    self.cur_bb = else_bb;
                    try self.lowerBlock(ifs.else_block);
                    if (!self.curTerminated()) {
                        self.setTerminator(.{ .goto = merge_bb });
                    }
                }

                self.cur_bb = merge_bb;
            },
            .while_stmt => |ws| {
                const header_bb = try self.newBlock();
                const body_bb = try self.newBlock();
                const exit_bb = try self.newBlock();

                // Jump into loop header.
                self.setTerminator(.{ .goto = header_bb });

                // Store loop header invariants.
                if (ws.invariants.len > 0) {
                    try self.contracts.loop_invariants.put(.{
                        .fn_name = self.fn_decl.name,
                        .header_bb = header_bb,
                    }, ws.invariants);
                }

                // Lower header condition.
                self.cur_bb = header_bb;
                const cond_op = try self.lowerExprToOperand(ws.cond);
                self.setTerminator(.{ .branch = .{
                    .cond = cond_op,
                    .then_bb = body_bb,
                    .else_bb = exit_bb,
                    .span = ws.span,
                } });

                // Push loop context to capture all blocks created inside body.
                var ctx = LoopCtx{
                    .header_bb = header_bb,
                    .exit_bb = exit_bb,
                    .body_bbs = std.ArrayList(tir.BlockId).init(self.allocator),
                };
                try ctx.body_bbs.append(body_bb);
                try self.loop_stack.append(ctx);

                self.cur_bb = body_bb;
                try self.lowerBlock(ws.body);
                if (!self.curTerminated()) {
                    self.setTerminator(.{ .goto = header_bb });
                }

                var finished = self.loop_stack.pop();
                // Also propagate body_bbs to enclosing loop if nested.
                if (self.loop_stack.items.len > 0) {
                    try self.loop_stack.items[self.loop_stack.items.len - 1].body_bbs.appendSlice(finished.body_bbs.items);
                }

                // Build temporary block slice for computeLoopModifies.
                var tmp_blocks = try self.allocator.alloc(tir.BasicBlock, self.blocks.items.len);
                for (self.blocks.items, 0..) |bb, idx| {
                    tmp_blocks[idx] = .{
                        .id = bb.id,
                        .stmts = bb.stmts.items,
                        .terminator = bb.terminator orelse .{ .goto = bb.id },
                    };
                }
                const body_slice = try finished.body_bbs.toOwnedSlice();
                const modifies = try tir.computeLoopModifies(self.allocator, tmp_blocks, body_slice);
                try self.loops.append(.{
                    .header_bb = header_bb,
                    .body_bbs = body_slice,
                    .exit_bb = exit_bb,
                    .modifies_locals = modifies,
                });

                self.cur_bb = exit_bb;
            },
            .return_stmt => |rs| {
                const val: ?tir.Operand = if (rs.value) |ve| blk: {
                    const raw_op = try self.lowerExprToOperand(ve);
                    const vty = self.exprType(ve);
                    if (self.is_err_ret and vty != types.invalid and self.typed.pool.get(vty) != .error_union and ve.* != .error_val) {
                        const wrapped = try self.newTemp(self.ret_ty, rs.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = wrapped },
                            .src = .{ .err_ok = .{ .val = raw_op, .err_union_ty = self.ret_ty } },
                            .span = rs.span,
                        } });
                        break :blk .{ .copy = .{ .local = wrapped } };
                    }
                    if (self.ret_ty != types.invalid and vty != types.invalid and
                        self.typed.pool.get(self.ret_ty) == .optional and self.typed.pool.get(vty) != .optional and ve.* != .null_lit)
                    {
                        const wrapped = try self.newTemp(self.ret_ty, rs.span);
                        try self.emitStmt(.{ .assign = .{
                            .dst = .{ .local = wrapped },
                            .src = .{ .opt_some = .{ .val = raw_op, .opt_ty = self.ret_ty } },
                            .span = rs.span,
                        } });
                        break :blk .{ .copy = .{ .local = wrapped } };
                    }
                    break :blk raw_op;
                } else null;
                const is_err_val_ret = (rs.value != null and rs.value.?.* == .error_val);
                if (is_err_val_ret and self.errdefer_stack.items.len > 0) {
                    var ei = self.errdefer_stack.items.len;
                    while (ei > 0) {
                        ei -= 1;
                        try self.lowerBlock(self.errdefer_stack.items[ei]);
                    }
                }
                if (self.defer_stack.items.len > 0) {
                    var di = self.defer_stack.items.len;
                    while (di > 0) {
                        di -= 1;
                        try self.lowerBlock(self.defer_stack.items[di]);
                    }
                }
                self.setTerminator(.{ .ret = .{ .value = val, .span = rs.span } });
            },
            .break_stmt => {
                if (self.loop_stack.items.len > 0) {
                    const exit_bb = self.loop_stack.items[self.loop_stack.items.len - 1].exit_bb;
                    self.setTerminator(.{ .goto = exit_bb });
                }
            },
            .continue_stmt => {
                if (self.loop_stack.items.len > 0) {
                    const header_bb = self.loop_stack.items[self.loop_stack.items.len - 1].header_bb;
                    self.setTerminator(.{ .goto = header_bb });
                }
            },
            .unsafe_block => |ub| {
                self.has_unsafe = true;
                try self.lowerBlock(ub.body);
            },
            .block_stmt => |bs| {
                try self.lowerBlock(bs.stmts);
            },
            .yield_stmt => |ys| {
                _ = try self.lowerExprToOperand(ys.value);
            },
            .with_stmt => |ws| {
                const call_ty = self.exprType(ws.call);
                const bind_ty = if (call_ty != types.invalid) call_ty else types.i64_ty;
                const bid = try self.addLocal(ws.binding, bind_ty, ws.is_inout, .value, .user_var, ws.span);

                // Detect `vec_at(v, idx)` (or `<mod>.vec_at(v, idx)`) projection
                var vec_at_v_op: ?tir.Operand = null;
                var vec_at_idx_op: ?tir.Operand = null;
                if (ws.call.* == .call) {
                    const ce = ws.call.call;
                    const dot_i = std.mem.lastIndexOfScalar(u8, ce.callee, '.');
                    const base_name = if (dot_i) |di| ce.callee[di + 1 ..] else ce.callee;
                    if (std.mem.eql(u8, base_name, "vec_at") and ce.args.len == 2) {
                        vec_at_v_op = try self.lowerExprToOperand(ce.args[0]);
                        vec_at_idx_op = try self.lowerExprToOperand(ce.args[1]);
                        const next_bb = try self.newBlock();
                        const args = try self.allocator.alloc(tir.Operand, 2);
                        args[0] = vec_at_v_op.?;
                        args[1] = vec_at_idx_op.?;
                        const modes = try self.allocator.alloc(ast.PassMode, 2);
                        modes[0] = .in;
                        modes[1] = .in;
                        self.setTerminator(.{ .call = .{
                            .callee_name = "vec_i64_get",
                            .args = args,
                            .param_modes = modes,
                            .dst = .{ .local = bid },
                            .next_bb = next_bb,
                            .span = ws.span,
                        } });
                        self.cur_bb = next_bb;
                    } else {
                        const val_op = try self.lowerExprToOperand(ws.call);
                        try self.emitStmt(.{ .assign = .{ .dst = .{ .local = bid }, .src = .{ .use = val_op }, .span = ws.span } });
                    }
                } else {
                    const val_op = try self.lowerExprToOperand(ws.call);
                    try self.emitStmt(.{ .assign = .{ .dst = .{ .local = bid }, .src = .{ .use = val_op }, .span = ws.span } });
                }

                try self.bindLocal(ws.binding, bid);
                try self.lowerBlock(ws.body);

                if (ws.is_inout and vec_at_v_op != null and vec_at_idx_op != null) {
                    const wb_bb = try self.newBlock();
                    const wb_args = try self.allocator.alloc(tir.Operand, 3);
                    wb_args[0] = vec_at_v_op.?;
                    wb_args[1] = vec_at_idx_op.?;
                    wb_args[2] = .{ .copy = .{ .local = bid } };
                    const wb_modes = try self.allocator.alloc(ast.PassMode, 3);
                    wb_modes[0] = .inout;
                    wb_modes[1] = .in;
                    wb_modes[2] = .in;
                    self.setTerminator(.{ .call = .{
                        .callee_name = "vec_i64_set",
                        .args = wb_args,
                        .param_modes = wb_modes,
                        .dst = null,
                        .next_bb = wb_bb,
                        .span = ws.span,
                    } });
                    self.cur_bb = wb_bb;
                }
            },
            .defer_stmt => |ds| {
                try self.defer_stack.append(ds.body);
            },
            .errdefer_stmt => |es| {
                try self.errdefer_stack.append(es.body);
            },
            .asm_stmt => |as| {
                try self.emitStmt(.{ .asm_stmt = .{
                    .is_volatile = as.is_volatile,
                    .template = as.template,
                    .outputs = as.outputs,
                    .inputs = as.inputs,
                    .clobbers = as.clobbers,
                    .span = as.span,
                } });
            },
            .match_stmt => |ms| {
                const subj_ty = self.exprType(ms.subject);
                const subj_op = try self.lowerExprToOperand(ms.subject);
                const is_enum = (subj_ty != types.invalid and self.typed.pool.get(subj_ty) == .enum_type);
                const discr: tir.Operand = if (is_enum) blk: {
                    const dt = try self.newTemp(types.i64_ty, ms.span);
                    try self.emitStmt(.{ .assign = .{ .dst = .{ .local = dt }, .src = .{ .enum_tag = subj_op }, .span = ms.span } });
                    break :blk .{ .copy = .{ .local = dt } };
                } else subj_op;

                if (ms.arms.len == 0) return;
                const switch_bb = self.cur_bb;
                const join_bb = try self.newBlock();
                var targets = std.ArrayList(tir.SwitchTarget).init(self.allocator);
                var otherwise_bb: tir.BlockId = join_bb;
                for (ms.arms, 0..) |arm, i| {
                    const arm_bb = try self.newBlock();
                    self.cur_bb = arm_bb;
                    try self.pushScope();
                    var variant_discr: i128 = @intCast(i);
                    var variant_idx: u32 = @intCast(i);
                    var payload_ty: types.TypeId = types.i64_ty;
                    if (is_enum and arm.pattern.kind == .variant) {
                        const en = self.typed.pool.get(subj_ty).enum_type;
                        var next_d: i128 = 0;
                        for (en.variants, 0..) |v, vi| {
                            const dv = v.discr orelse next_d;
                            next_d = dv + 1;
                            if (std.mem.eql(u8, v.name, arm.pattern.variant_name)) {
                                variant_discr = dv;
                                variant_idx = @intCast(vi);
                                if (v.payload) |pt| payload_ty = pt;
                                break;
                            }
                        }
                    }
                    if (arm.pattern.binding_name) |bn| {
                        const bid = try self.addLocal(bn, payload_ty, false, .value, .user_let, arm.span);
                        if (is_enum and arm.pattern.kind == .variant) {
                            try self.emitStmt(.{ .assign = .{
                                .dst = .{ .local = bid },
                                .src = .{ .enum_payload = .{ .val = subj_op, .variant_idx = variant_idx, .payload_ty = payload_ty } },
                                .span = arm.span,
                            } });
                        }
                        try self.bindLocal(bn, bid);
                    }
                    if (arm.body_expr) |be| _ = try self.lowerExprToOperand(be);
                    if (arm.body_stmts.len > 0) try self.lowerBlock(arm.body_stmts);
                    self.popScope();
                    if (!self.curTerminated()) {
                        self.setTerminator(.{ .goto = join_bb });
                    }
                    if (arm.pattern.kind == .wildcard or i + 1 == ms.arms.len) {
                        otherwise_bb = arm_bb;
                    } else {
                        const val: i128 = switch (arm.pattern.kind) {
                            .int_lit => arm.pattern.int_val,
                            .bool_lit => if (arm.pattern.bool_val) 1 else 0,
                            .variant => variant_discr,
                            .wildcard => unreachable,
                        };
                        try targets.append(.{ .value = val, .target_bb = arm_bb });
                    }
                }
                self.cur_bb = switch_bb;
                self.setTerminator(.{ .switch_int = .{
                    .discr = discr,
                    .targets = try targets.toOwnedSlice(),
                    .otherwise_bb = otherwise_bb,
                    .span = ms.span,
                } });
                self.cur_bb = join_bb;
            },
            .assert_stmt => |as| {
                const cond = try self.lowerExprToOperand(as.cond);
                try self.emitStmt(.{ .assert_stmt = .{ .cond = cond, .span = as.span } });
            },
            .expr_stmt => |es| {
                if (es.expr.* == .call) {
                    try self.lowerCallInto(es.expr, null, null);
                } else {
                    _ = try self.lowerExprToOperand(es.expr);
                }
            },
        }
    }

    pub fn finish(self: *FnLowerer) !tir.TirFn {
        if (!self.curTerminated()) {
            if (self.defer_stack.items.len > 0) {
                var di = self.defer_stack.items.len;
                while (di > 0) {
                    di -= 1;
                    try self.lowerBlock(self.defer_stack.items[di]);
                }
            }
            self.setTerminator(.{ .ret = .{ .value = null, .span = self.fn_decl.span } });
        }

        // Partition contracts into requires and ensures.
        var reqs = std.ArrayList(ast.ContractClause).init(self.allocator);
        var enss = std.ArrayList(ast.ContractClause).init(self.allocator);
        for (self.fn_decl.contracts) |c| {
            switch (c.kind) {
                .requires => try reqs.append(c),
                .ensures => try enss.append(c),
                .invariant => {},
            }
        }
        try self.contracts.fn_contracts.put(self.fn_decl.name, .{
            .requires = try reqs.toOwnedSlice(),
            .ensures = try enss.toOwnedSlice(),
        });

        var final_blocks = try self.allocator.alloc(tir.BasicBlock, self.blocks.items.len);
        for (self.blocks.items, 0..) |*bb, idx| {
            final_blocks[idx] = .{
                .id = bb.id,
                .stmts = try bb.stmts.toOwnedSlice(),
                .terminator = bb.terminator orelse .{ .ret = .{ .value = null, .span = self.fn_decl.span } },
            };
        }

        const tir_fn = tir.TirFn{
            .name = self.fn_decl.name,
            .is_pub = self.fn_decl.is_pub,
            .locals = try self.locals.toOwnedSlice(),
            .param_count = @intCast(self.fn_decl.params.len),
            .ret_ty = self.ret_ty,
            .caps = self.fn_caps,
            .borrows_param = self.fn_decl.borrows_param,
            .has_unsafe = self.has_unsafe,
            .entry_bb = 0,
            .blocks = final_blocks,
            .loops = try self.loops.toOwnedSlice(),
            .span = self.fn_decl.span,
        };

        std.debug.assert(try tir.validateCfg(self.allocator, &tir_fn));
        return tir_fn;
    }
};

pub fn lowerModule(allocator: std.mem.Allocator, typed: *const sema.TypedModule) !LoweredModule {
    var contracts = TirContractMap.init(allocator);
    var fn_alias_origins = std.StringHashMap([]const ?tir.Place).init(allocator);
    var fns = std.ArrayList(tir.TirFn).init(allocator);

    var test_idx: usize = 0;
    for (typed.module.decls) |decl| {
        if (decl == .impl_fn) {
            const fn_d = &decl.impl_fn;
            var lowerer = try FnLowerer.init(allocator, typed, &contracts, fn_d);
            try lowerer.lowerBlock(fn_d.body);
            const tf = try lowerer.finish();
            try fn_alias_origins.put(tf.name, try lowerer.alias_origins.toOwnedSlice());
            try fns.append(tf);
        } else if (decl == .test_decl or decl == .bench_decl) {
            const td = if (decl == .test_decl) decl.test_decl else decl.bench_decl;
            const tname = try std.fmt.allocPrint(allocator, "__jig_test_{d}", .{test_idx});
            test_idx += 1;
            const void_te = try allocator.create(ast.TypeExpr);
            void_te.* = .{ .kind = .primitive, .name = "void", .span = td.span };
            const tf_decl = ast.FnDecl{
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
            var lowerer = try FnLowerer.init(allocator, typed, &contracts, &tf_decl);
            try lowerer.lowerBlock(tf_decl.body);
            const tf = try lowerer.finish();
            try fn_alias_origins.put(tf.name, try lowerer.alias_origins.toOwnedSlice());
            try fns.append(tf);
        }
    }

    const stem = std.fs.path.stem(typed.module.file);
    return .{
        .tir_mod = .{
            .module_id = stem,
            .source_file = typed.module.file,
            .functions = try fns.toOwnedSlice(),
        },
        .contracts = contracts,
        .fn_alias_origins = fn_alias_origins,
    };
}

test "tir_lower short-circuit &&, nested while, and computeLoopModifies" {
    const parser = @import("parser.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const src =
        \\impl fn short_and(a: bool, b: bool) -> bool caps(pure) {
        \\    let r: bool = a && b;
        \\    return r;
        \\}
        \\impl fn nested(n: i64) -> i64 caps(pure) {
        \\    var i: i64 = 0;
        \\    var sum: i64 = 0;
        \\    while (i < n) {
        \\        var j: i64 = 0;
        \\        while (j < i) {
        \\            sum = sum + j;
        \\            j = j + 1;
        \\        }
        \\        i = i + 1;
        \\    }
        \\    return sum;
        \\}
    ;
    var diags = diag.DiagList.init(alloc);
    var p = try parser.Parser.init(alloc, "test_tir_lower.jig", src, &diags);
    const mod = try p.parseModule();
    var sem = sema.Sema.init(alloc, &mod, &diags, .{});
    try sem.analyze();
    try std.testing.expect(!diags.hasErrors());

    const typed = sem.asTypedModule();
    const lm = try lowerModule(alloc, &typed);
    try std.testing.expectEqual(@as(usize, 2), lm.tir_mod.functions.len);

    // short_and must have >= 4 blocks (entry, rhs, short, merge).
    const f_and = lm.tir_mod.functions[0];
    try std.testing.expect(f_and.blocks.len >= 4);
    try std.testing.expect(try tir.validateCfg(alloc, &f_and));

    // nested must have 2 loops, and outer loop modifies must include i (local 2) and sum (local 3).
    const f_nested = lm.tir_mod.functions[1];
    try std.testing.expectEqual(@as(usize, 2), f_nested.loops.len);
    const outer_loop = f_nested.loops[1];
    var found_i = false;
    var found_sum = false;
    for (outer_loop.modifies_locals) |lid| {
        if (lid == 2) found_i = true;
        if (lid == 3) found_sum = true;
    }
    try std.testing.expect(found_i);
    try std.testing.expect(found_sum);
    try std.testing.expect(try tir.validateCfg(alloc, &f_nested));
}
