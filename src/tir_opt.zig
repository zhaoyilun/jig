//! TIR-level sound optimization passes (Phases 1-4):
//! 1. Bounded single-block pure scalar leaf inlining (`inlineSmallLeafCalls`).
//! 2. Small-struct Scalar Replacement of Aggregates (`sroaSmallStructs`) for
//!    non-escaping 1-4 scalar-field structs, unlocking C11 `_vN` promotion and QBE mem2reg.
//! 3. Counted-loop induction-variable overflow elimination, static bounds-check
//!    elimination, and sound TIR loop versioning (`optimizeFn`).
//! 4. Pure, trap-free Loop-Invariant Code Motion (`hoistLoopInvariants`).
//! 5. Single-predecessor branch/switch constant-fact seeding, unary/binary constant
//!    folding, constant branch/switch pruning, and BFS unreachable-block elimination
//!    (`propagateBranchFactsAndPruneCFG`).
//! 6. Intra-block single-use temp forwarding (`foldTempsAndConstsFn`).

const std = @import("std");
const tir = @import("tir.zig");
const mono = @import("mono.zig");
const types = @import("types.zig");
const ast = @import("ast.zig");

fn localType(f: *const tir.TirFn, id: tir.LocalId) types.TypeId {
    for (f.locals) |l| {
        if (l.id == id) return l.ty;
    }
    return types.i64_ty;
}

fn operandBaseLocal(op: tir.Operand) ?tir.LocalId {
    return switch (op) {
        .copy, .move_sink => |p| if (p.projections.len == 0) p.local else null,
        else => null,
    };
}

fn isUnsignedIntTy(pool: *const types.TypePool, ty: types.TypeId) bool {
    return switch (pool.get(ty)) {
        .int_type => |im| !im.is_signed and im.effectiveBits() <= 64,
        else => false,
    };
}

fn isAnyIntTy(pool: *const types.TypePool, ty: types.TypeId) bool {
    return switch (pool.get(ty)) {
        .int_type => |im| im.effectiveBits() <= 64,
        else => false,
    };
}

fn isFloatTy(pool: *const types.TypePool, ty: types.TypeId) bool {
    return switch (pool.get(ty)) {
        .float_type => true,
        else => false,
    };
}

fn isScalarFieldTy(pool: *const types.TypePool, ty: types.TypeId) bool {
    return switch (pool.get(ty)) {
        .int_type => |im| im.effectiveBits() <= 64,
        .float_type, .bool_type => true,
        else => false,
    };
}

fn isLocalModifiedInBlock(bb: *const tir.BasicBlock, loc_id: tir.LocalId) bool {
    for (bb.stmts) |st| {
        switch (st) {
            .assign => |a| {
                if (a.dst.local == loc_id and a.dst.projections.len == 0) return true;
                switch (a.src) {
                    .addr_of => |ao| {
                        if (ao.place.local == loc_id and ao.place.projections.len == 0) return true;
                    },
                    else => {},
                }
            },
            .asm_stmt => return true,
            else => {},
        }
    }
    switch (bb.terminator) {
        .call => |c| {
            if (c.dst) |d| {
                if (d.local == loc_id and d.projections.len == 0) return true;
            }
            for (c.args, 0..) |arg, ai| {
                if (ai < c.param_modes.len and c.param_modes[ai] == .inout) {
                    if (operandBaseLocal(arg) == loc_id) return true;
                }
            }
        },
        else => {},
    }
    return false;
}

fn blockHasAddrOfLocal(bb: *const tir.BasicBlock, loc_id: tir.LocalId) bool {
    for (bb.stmts) |st| {
        switch (st) {
            .assign => |a| {
                switch (a.src) {
                    .addr_of => |ao| {
                        if (ao.place.local == loc_id and ao.place.projections.len == 0) return true;
                    },
                    else => {},
                }
            },
            .asm_stmt => return true,
            else => {},
        }
    }
    return false;
}

fn retargetTerminator(allocator: std.mem.Allocator, term: *tir.Terminator, old_bb: tir.BlockId, new_bb: tir.BlockId) !void {
    switch (term.*) {
        .goto => |*t| if (t.* == old_bb) {
            t.* = new_bb;
        },
        .branch => |*br| {
            if (br.then_bb == old_bb) br.then_bb = new_bb;
            if (br.else_bb == old_bb) br.else_bb = new_bb;
        },
        .switch_int => |*sw| {
            if (sw.otherwise_bb == old_bb) sw.otherwise_bb = new_bb;
            var any_match = false;
            for (sw.targets) |tg| {
                if (tg.target_bb == old_bb) {
                    any_match = true;
                    break;
                }
            }
            if (any_match) {
                const new_targets = try allocator.alloc(tir.SwitchTarget, sw.targets.len);
                for (sw.targets, 0..) |tg, ti| {
                    new_targets[ti] = .{
                        .value = tg.value,
                        .target_bb = if (tg.target_bb == old_bb) new_bb else tg.target_bb,
                    };
                }
                sw.targets = new_targets;
            }
        },
        .call => |*c| {
            if (c.next_bb == old_bb) c.next_bb = new_bb;
            if (c.unwind_err_bb) |*u| {
                if (u.* == old_bb) u.* = new_bb;
            }
        },
        else => {},
    }
}

fn clonePlaceWithHoist(
    allocator: std.mem.Allocator,
    p: tir.Place,
    iv_local: tir.LocalId,
    hoist_slices: []const tir.LocalId,
) !tir.Place {
    if (p.projections.len == 0) return p;
    var should_hoist = false;
    if (p.projections[0] == .index and p.projections[0].index.idx_local == iv_local) {
        for (hoist_slices) |sl| {
            if (sl == p.local) {
                should_hoist = true;
                break;
            }
        }
    }
    if (!should_hoist) return p;
    const new_projs = try allocator.dupe(tir.Projection, p.projections);
    new_projs[0].index.bounds_hoisted = true;
    return .{ .local = p.local, .projections = new_projs };
}

fn cloneOperandWithHoist(
    allocator: std.mem.Allocator,
    op: tir.Operand,
    iv_local: tir.LocalId,
    hoist_slices: []const tir.LocalId,
) !tir.Operand {
    return switch (op) {
        .copy => |p| .{ .copy = try clonePlaceWithHoist(allocator, p, iv_local, hoist_slices) },
        .move_sink => |p| .{ .move_sink = try clonePlaceWithHoist(allocator, p, iv_local, hoist_slices) },
        else => op,
    };
}

fn cloneRvalueWithHoist(
    allocator: std.mem.Allocator,
    rv: tir.Rvalue,
    iv_local: tir.LocalId,
    hoist_slices: []const tir.LocalId,
) !tir.Rvalue {
    return switch (rv) {
        .use => |op| .{ .use = try cloneOperandWithHoist(allocator, op, iv_local, hoist_slices) },
        .unary => |u| .{ .unary = .{
            .op = u.op,
            .operand = try cloneOperandWithHoist(allocator, u.operand, iv_local, hoist_slices),
            .ty = u.ty,
        } },
        .binary => |b| .{ .binary = .{
            .op = b.op,
            .left = try cloneOperandWithHoist(allocator, b.left, iv_local, hoist_slices),
            .right = try cloneOperandWithHoist(allocator, b.right, iv_local, hoist_slices),
            .ty = b.ty,
            .span = b.span,
            .overflow_proved_local = b.overflow_proved_local,
        } },
        .cast => |c| .{ .cast = .{
            .operand = try cloneOperandWithHoist(allocator, c.operand, iv_local, hoist_slices),
            .target_ty = c.target_ty,
        } },
        .bit_cast => |bc| .{ .bit_cast = .{
            .operand = try cloneOperandWithHoist(allocator, bc.operand, iv_local, hoist_slices),
            .src_ty = bc.src_ty,
            .target_ty = bc.target_ty,
        } },
        .bit_builtin => |bb| .{ .bit_builtin = .{
            .kind = bb.kind,
            .operand = try cloneOperandWithHoist(allocator, bb.operand, iv_local, hoist_slices),
            .op_ty = bb.op_ty,
            .ret_ty = bb.ret_ty,
        } },
        else => rv,
    };
}

fn collectIndexedBasesFromPlace(
    p: tir.Place,
    iv_local: tir.LocalId,
    f: *const tir.TirFn,
    pool: *const types.TypePool,
    body_bb: *const tir.BasicBlock,
    out_slices: *std.ArrayList(tir.LocalId),
) !void {
    if (p.projections.len == 0) return;
    if (p.projections[0] != .index) return;
    const ix = p.projections[0].index;
    if (ix.idx_local != iv_local or ix.bounds_hoisted) return;
    const base_ty = localType(f, p.local);
    if (pool.get(base_ty) != .slice) return;
    if (isLocalModifiedInBlock(body_bb, p.local)) return;
    for (out_slices.items) |existing| {
        if (existing == p.local) return;
    }
    try out_slices.append(p.local);
}

fn collectIndexedBasesFromOp(
    op: tir.Operand,
    iv_local: tir.LocalId,
    f: *const tir.TirFn,
    pool: *const types.TypePool,
    body_bb: *const tir.BasicBlock,
    out_slices: *std.ArrayList(tir.LocalId),
) !void {
    switch (op) {
        .copy, .move_sink => |p| try collectIndexedBasesFromPlace(p, iv_local, f, pool, body_bb, out_slices),
        else => {},
    }
}

fn markDirectPlaceBounds(
    allocator: std.mem.Allocator,
    p: *tir.Place,
    iv_local: tir.LocalId,
    limit_const: ?i128,
    limit_slice_len_of: ?tir.LocalId,
    f: *const tir.TirFn,
    pool: *const types.TypePool,
) !void {
    if (p.projections.len == 0 or p.projections[0] != .index) return;
    const ix = p.projections[0].index;
    if (ix.idx_local != iv_local or ix.bounds_hoisted) return;
    const base_ty = localType(f, p.local);
    const proved = switch (pool.get(base_ty)) {
        .array => |ar| if (limit_const) |c| (c >= 0 and c <= @as(i128, @intCast(ar.len))) else false,
        .slice => if (limit_slice_len_of) |sl_id| (sl_id == p.local) else false,
        else => false,
    };
    if (proved) {
        const new_projs = try allocator.dupe(tir.Projection, p.projections);
        new_projs[0].index.bounds_hoisted = true;
        p.projections = new_projs;
    }
}

fn markDirectOpBounds(
    allocator: std.mem.Allocator,
    op: *tir.Operand,
    iv_local: tir.LocalId,
    limit_const: ?i128,
    limit_slice_len_of: ?tir.LocalId,
    f: *const tir.TirFn,
    pool: *const types.TypePool,
) !void {
    switch (op.*) {
        .copy => |*p| try markDirectPlaceBounds(allocator, p, iv_local, limit_const, limit_slice_len_of, f, pool),
        .move_sink => |*p| try markDirectPlaceBounds(allocator, p, iv_local, limit_const, limit_slice_len_of, f, pool),
        else => {},
    }
}

fn optimizeFn(
    allocator: std.mem.Allocator,
    f: *tir.TirFn,
    pool: *const types.TypePool,
) !void {
    if (f.blocks.len < 2) return;

    var blocks_list = std.ArrayList(tir.BasicBlock).init(allocator);
    try blocks_list.appendSlice(f.blocks);
    var locals_list = std.ArrayList(tir.LocalDecl).init(allocator);
    try locals_list.appendSlice(f.locals);

    var next_bb_id: tir.BlockId = 0;
    for (blocks_list.items) |bb| {
        if (bb.id >= next_bb_id) next_bb_id = bb.id + 1;
    }
    var next_loc_id: tir.LocalId = 0;
    for (locals_list.items) |l| {
        if (l.id >= next_loc_id) next_loc_id = l.id + 1;
    }

    var pred_counts = std.AutoHashMap(tir.BlockId, usize).init(allocator);
    defer pred_counts.deinit();
    for (blocks_list.items) |bb| {
        switch (bb.terminator) {
            .goto => |t| {
                const gop = try pred_counts.getOrPut(t);
                gop.value_ptr.* = (if (gop.found_existing) gop.value_ptr.* else 0) + 1;
            },
            .branch => |br| {
                const g1 = try pred_counts.getOrPut(br.then_bb);
                g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                const g2 = try pred_counts.getOrPut(br.else_bb);
                g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
            },
            .call => |c| {
                const g1 = try pred_counts.getOrPut(c.next_bb);
                g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                if (c.unwind_err_bb) |u| {
                    const g2 = try pred_counts.getOrPut(u);
                    g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
                }
            },
            else => {},
        }
    }

    const orig_block_count = blocks_list.items.len;
    for (0..orig_block_count) |hdr_idx| {
        const hdr_bb = blocks_list.items[hdr_idx];
        if (hdr_bb.terminator != .branch) continue;
        const br = hdr_bb.terminator.branch;
        if (br.then_bb == hdr_bb.id or br.then_bb == br.else_bb) continue;

        var body_idx_opt: ?usize = null;
        for (0..orig_block_count) |bi| {
            if (blocks_list.items[bi].id == br.then_bb) {
                body_idx_opt = bi;
                break;
            }
        }
        const body_idx = body_idx_opt orelse continue;
        if ((pred_counts.get(br.then_bb) orelse 0) != 1) continue;
        if (blocks_list.items[body_idx].terminator != .goto) continue;
        if (blocks_list.items[body_idx].terminator.goto != hdr_bb.id) continue;

        const cond_local = operandBaseLocal(br.cond) orelse continue;
        var iv_local_opt: ?tir.LocalId = null;
        var limit_op_opt: ?tir.Operand = null;
        var limit_slice_len_of: ?tir.LocalId = null;
        for (hdr_bb.stmts) |st| {
            if (st != .assign) continue;
            const a = st.assign;
            if (a.dst.local == cond_local and a.dst.projections.len == 0 and a.src == .binary) {
                const b = a.src.binary;
                if (b.op == .lt) {
                    if (operandBaseLocal(b.left)) |iv_id| {
                        iv_local_opt = iv_id;
                        limit_op_opt = b.right;
                    }
                }
            }
        }
        const iv_local = iv_local_opt orelse continue;
        const limit_op = limit_op_opt orelse continue;
        const iv_ty = localType(f, iv_local);
        if (!isAnyIntTy(pool, iv_ty)) continue;

        var limit_const: ?i128 = null;
        var limit_local_opt: ?tir.LocalId = null;
        switch (limit_op) {
            .const_int => |ci| limit_const = ci.value,
            .copy, .move_sink => |p| {
                if (p.projections.len != 0) continue;
                if (isLocalModifiedInBlock(&blocks_list.items[body_idx], p.local)) continue;
                limit_local_opt = p.local;
                for (hdr_bb.stmts) |st| {
                    if (st == .assign and st.assign.dst.local == p.local and st.assign.dst.projections.len == 0) {
                        if (st.assign.src == .slice_len) {
                            const sp = st.assign.src.slice_len;
                            if (sp.projections.len == 0 and !isLocalModifiedInBlock(&blocks_list.items[body_idx], sp.local)) {
                                limit_slice_len_of = sp.local;
                            }
                        }
                    }
                }
            },
            else => continue,
        }

        if (blockHasAddrOfLocal(&blocks_list.items[body_idx], iv_local)) continue;

        const body_stmts = try allocator.dupe(tir.TirStmt, blocks_list.items[body_idx].stmts);
        blocks_list.items[body_idx].stmts = body_stmts;

        const iv_is_nonneg = isUnsignedIntTy(pool, iv_ty);
        var iv_modified = false;
        var version_slices = std.ArrayList(tir.LocalId).init(allocator);
        defer version_slices.deinit();

        for (body_stmts) |*st| {
            if (st.* != .assign) continue;
            var a = &st.assign;

            if (!iv_modified) {
                if (a.src == .binary) {
                    const b = &a.src.binary;
                    if (b.op == .add and b.ty == iv_ty) {
                        if (operandBaseLocal(b.left) == iv_local) {
                            if (b.right == .const_int and b.right.const_int.value == 1) {
                                b.overflow_proved_local = true;
                            }
                        }
                    }
                }

                if (iv_is_nonneg) {
                    try markDirectPlaceBounds(allocator, &a.dst, iv_local, limit_const, limit_slice_len_of, f, pool);
                    switch (a.src) {
                        .use => |*op| try markDirectOpBounds(allocator, op, iv_local, limit_const, limit_slice_len_of, f, pool),
                        .unary => |*u| try markDirectOpBounds(allocator, &u.operand, iv_local, limit_const, limit_slice_len_of, f, pool),
                        .binary => |*b| {
                            try markDirectOpBounds(allocator, &b.left, iv_local, limit_const, limit_slice_len_of, f, pool);
                            try markDirectOpBounds(allocator, &b.right, iv_local, limit_const, limit_slice_len_of, f, pool);
                        },
                        .cast => |*c| try markDirectOpBounds(allocator, &c.operand, iv_local, limit_const, limit_slice_len_of, f, pool),
                        .bit_cast => |*bc| try markDirectOpBounds(allocator, &bc.operand, iv_local, limit_const, limit_slice_len_of, f, pool),
                        .bit_builtin => |*bb| try markDirectOpBounds(allocator, &bb.operand, iv_local, limit_const, limit_slice_len_of, f, pool),
                        else => {},
                    }

                    try collectIndexedBasesFromPlace(a.dst, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices);
                    switch (a.src) {
                        .use => |op| try collectIndexedBasesFromOp(op, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices),
                        .unary => |u| try collectIndexedBasesFromOp(u.operand, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices),
                        .binary => |b| {
                            try collectIndexedBasesFromOp(b.left, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices);
                            try collectIndexedBasesFromOp(b.right, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices);
                        },
                        .cast => |c| try collectIndexedBasesFromOp(c.operand, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices),
                        .bit_cast => |bc| try collectIndexedBasesFromOp(bc.operand, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices),
                        .bit_builtin => |bb| try collectIndexedBasesFromOp(bb.operand, iv_local, f, pool, &blocks_list.items[body_idx], &version_slices),
                        else => {},
                    }
                }
            }

            if (a.dst.local == iv_local and a.dst.projections.len == 0) {
                iv_modified = true;
            }
        }

        const limit_local_ty = if (limit_local_opt) |ll| localType(f, ll) else types.void_ty;
        const limit_is_u64 = (limit_local_ty == types.usize_ty or limit_local_ty == types.u64_ty);
        const can_version_limit = (limit_const != null and limit_const.? >= 0) or
            (limit_local_opt != null and isUnsignedIntTy(pool, limit_local_ty));

        if (iv_is_nonneg and can_version_limit and version_slices.items.len > 0 and hdr_bb.id != f.entry_bb) {
            const fast_hdr_id = next_bb_id;
            next_bb_id += 1;
            const fast_body_id = next_bb_id;
            next_bb_id += 1;

            const first_pre_id = next_bb_id;
            const num_pre = version_slices.items.len;
            next_bb_id += @intCast(num_pre);

            for (blocks_list.items, 0..) |*bb, bi| {
                if (bi == body_idx) continue;
                try retargetTerminator(allocator, &bb.terminator, hdr_bb.id, first_pre_id);
            }

            const lim_u64_op: tir.Operand = if (limit_const) |c|
                .{ .const_int = .{ .value = c, .ty = types.usize_ty } }
            else
                .{ .copy = .{ .local = limit_local_opt.? } };

            for (version_slices.items, 0..) |s_loc, si| {
                const pre_id: tir.BlockId = first_pre_id + @as(tir.BlockId, @intCast(si));
                const next_ok_id: tir.BlockId = if (si + 1 < num_pre) pre_id + 1 else fast_hdr_id;

                const len_loc = next_loc_id;
                next_loc_id += 1;
                try locals_list.append(.{
                    .id = len_loc,
                    .name = "_hoist_len",
                    .ty = types.usize_ty,
                    .is_mutable = false,
                    .pass_mode = .value,
                    .kind = .temp,
                    .span = br.span,
                });

                const ok_loc = next_loc_id;
                next_loc_id += 1;
                try locals_list.append(.{
                    .id = ok_loc,
                    .name = "_hoist_ok",
                    .ty = types.bool_ty,
                    .is_mutable = false,
                    .pass_mode = .value,
                    .kind = .temp,
                    .span = br.span,
                });

                const need_widen = (limit_const == null and limit_local_opt != null and !limit_is_u64);
                var pre_stmts_list = std.ArrayList(tir.TirStmt).init(allocator);
                try pre_stmts_list.append(.{ .assign = .{
                    .dst = .{ .local = len_loc },
                    .src = .{ .slice_len = .{ .local = s_loc } },
                    .span = br.span,
                } });
                var cmp_lim_op = lim_u64_op;
                if (need_widen) {
                    const wide_loc = next_loc_id;
                    next_loc_id += 1;
                    try locals_list.append(.{
                        .id = wide_loc,
                        .name = "_hoist_lim_u64",
                        .ty = types.usize_ty,
                        .is_mutable = false,
                        .pass_mode = .value,
                        .kind = .temp,
                        .span = br.span,
                    });
                    try pre_stmts_list.append(.{ .assign = .{
                        .dst = .{ .local = wide_loc },
                        .src = .{ .cast = .{
                            .operand = lim_u64_op,
                            .target_ty = types.usize_ty,
                        } },
                        .span = br.span,
                    } });
                    cmp_lim_op = .{ .copy = .{ .local = wide_loc } };
                }
                try pre_stmts_list.append(.{ .assign = .{
                    .dst = .{ .local = ok_loc },
                    .src = .{ .binary = .{
                        .op = .le,
                        .left = cmp_lim_op,
                        .right = .{ .copy = .{ .local = len_loc } },
                        .ty = types.bool_ty,
                        .span = br.span,
                    } },
                    .span = br.span,
                } });
                const pre_stmts = try pre_stmts_list.toOwnedSlice();

                try blocks_list.append(.{
                    .id = pre_id,
                    .stmts = pre_stmts,
                    .terminator = .{ .branch = .{
                        .cond = .{ .copy = .{ .local = ok_loc } },
                        .then_bb = next_ok_id,
                        .else_bb = hdr_bb.id,
                        .span = br.span,
                    } },
                });
            }

            try blocks_list.append(.{
                .id = fast_hdr_id,
                .stmts = try allocator.dupe(tir.TirStmt, hdr_bb.stmts),
                .terminator = .{ .branch = .{
                    .cond = br.cond,
                    .then_bb = fast_body_id,
                    .else_bb = br.else_bb,
                    .span = br.span,
                } },
            });

            const fast_body_stmts = try allocator.alloc(tir.TirStmt, body_stmts.len);
            var fast_iv_mod = false;
            for (body_stmts, 0..) |st, si| {
                if (st == .assign and !fast_iv_mod) {
                    const a = st.assign;
                    fast_body_stmts[si] = .{ .assign = .{
                        .dst = try clonePlaceWithHoist(allocator, a.dst, iv_local, version_slices.items),
                        .src = try cloneRvalueWithHoist(allocator, a.src, iv_local, version_slices.items),
                        .span = a.span,
                    } };
                    if (a.dst.local == iv_local and a.dst.projections.len == 0) {
                        fast_iv_mod = true;
                    }
                } else {
                    fast_body_stmts[si] = st;
                }
            }
            try blocks_list.append(.{
                .id = fast_body_id,
                .stmts = fast_body_stmts,
                .terminator = .{ .goto = fast_hdr_id },
            });
        }
    }

    f.blocks = try blocks_list.toOwnedSlice();
    f.locals = try locals_list.toOwnedSlice();
}

fn countLocalUsesInPlace(p: tir.Place, counts: *std.AutoHashMap(tir.LocalId, usize)) !void {
    const g = try counts.getOrPut(p.local);
    g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
    for (p.projections) |proj| {
        if (proj == .index) {
            const gi = try counts.getOrPut(proj.index.idx_local);
            gi.value_ptr.* = (if (gi.found_existing) gi.value_ptr.* else 0) + 1;
        }
    }
}

fn countLocalUsesInOp(op: tir.Operand, counts: *std.AutoHashMap(tir.LocalId, usize)) !void {
    switch (op) {
        .copy, .move_sink => |p| try countLocalUsesInPlace(p, counts),
        else => {},
    }
}

fn foldTempsAndConstsFn(allocator: std.mem.Allocator, f: *tir.TirFn) !void {
    var uses = std.AutoHashMap(tir.LocalId, usize).init(allocator);
    defer uses.deinit();
    var defs = std.AutoHashMap(tir.LocalId, usize).init(allocator);
    defer defs.deinit();

    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            switch (st) {
                .assign => |a| {
                    if (a.dst.projections.len == 0) {
                        const gd = try defs.getOrPut(a.dst.local);
                        gd.value_ptr.* = (if (gd.found_existing) gd.value_ptr.* else 0) + 1;
                    } else {
                        try countLocalUsesInPlace(a.dst, &uses);
                    }
                    switch (a.src) {
                        .use => |op| try countLocalUsesInOp(op, &uses),
                        .unary => |u| try countLocalUsesInOp(u.operand, &uses),
                        .binary => |b| {
                            try countLocalUsesInOp(b.left, &uses);
                            try countLocalUsesInOp(b.right, &uses);
                        },
                        .cast => |c| try countLocalUsesInOp(c.operand, &uses),
                        .slice_len => |p| try countLocalUsesInPlace(p, &uses),
                        .subslice => |ss| {
                            try countLocalUsesInOp(ss.base, &uses);
                            try countLocalUsesInOp(ss.start, &uses);
                            try countLocalUsesInOp(ss.end, &uses);
                        },
                        .aggregate_struct => |ag| for (ag.fields) |fld| try countLocalUsesInOp(fld, &uses),
                        .aggregate_array => |ag| for (ag.elems) |el| try countLocalUsesInOp(el, &uses),
                        .aggregate_enum => |ag| if (ag.payload) |pl| try countLocalUsesInOp(pl, &uses),
                        .opt_some => |os| try countLocalUsesInOp(os.val, &uses),
                        .opt_is_some => |op| try countLocalUsesInOp(op, &uses),
                        .opt_unwrap => |ou| try countLocalUsesInOp(ou.opt, &uses),
                        .err_ok => |eo| try countLocalUsesInOp(eo.val, &uses),
                        .err_is_ok => |op| try countLocalUsesInOp(op, &uses),
                        .err_unwrap_val => |eu| try countLocalUsesInOp(eu.union_val, &uses),
                        .err_unwrap_tag => |op| try countLocalUsesInOp(op, &uses),
                        .err_wrap_tag => |ew| try countLocalUsesInOp(ew.tag_op, &uses),
                        .enum_tag => |op| try countLocalUsesInOp(op, &uses),
                        .enum_payload => |ep| try countLocalUsesInOp(ep.val, &uses),
                        .bit_builtin => |bbu| try countLocalUsesInOp(bbu.operand, &uses),
                        .addr_of => |ao| {
                            try countLocalUsesInPlace(ao.place, &uses);
                            const ga = try uses.getOrPut(ao.place.local);
                            ga.value_ptr.* += 2;
                        },
                        .ptr_deref => |pd| try countLocalUsesInOp(pd.ptr, &uses),
                        .ptr_arith => |pa| {
                            try countLocalUsesInOp(pa.ptr, &uses);
                            try countLocalUsesInOp(pa.offset, &uses);
                        },
                        .ptr_cast => |pc| try countLocalUsesInOp(pc.val, &uses),
                        .int_from_ptr => |ip| try countLocalUsesInOp(ip.val, &uses),
                        .ptr_from_int => |pi| try countLocalUsesInOp(pi.val, &uses),
                        .slice_from_raw_parts => |sf| {
                            try countLocalUsesInOp(sf.ptr, &uses);
                            try countLocalUsesInOp(sf.len, &uses);
                        },
                        .slice_ptr => |sp| try countLocalUsesInOp(sp.slice, &uses),
                        .bit_cast => |bc| try countLocalUsesInOp(bc.operand, &uses),
                        .fn_addr => {},
                    }
                },
                .assert_stmt => |as| try countLocalUsesInOp(as.cond, &uses),
                .ptr_store => |ps| {
                    try countLocalUsesInOp(ps.ptr, &uses);
                    try countLocalUsesInOp(ps.val, &uses);
                },
                .asm_stmt => return,
            }
        }
        switch (bb.terminator) {
            .branch => |br| try countLocalUsesInOp(br.cond, &uses),
            .switch_int => |sw| try countLocalUsesInOp(sw.discr, &uses),
            .call => |c| {
                if (c.dst) |d| {
                    if (d.projections.len == 0) {
                        const gd = try defs.getOrPut(d.local);
                        gd.value_ptr.* = (if (gd.found_existing) gd.value_ptr.* else 0) + 1;
                    } else {
                        try countLocalUsesInPlace(d, &uses);
                    }
                }
                for (c.args) |arg| try countLocalUsesInOp(arg, &uses);
            },
            .ret => |r| if (r.value) |v| try countLocalUsesInOp(v, &uses),
            else => {},
        }
    }

    var is_temp_map = std.AutoHashMap(tir.LocalId, bool).init(allocator);
    defer is_temp_map.deinit();
    for (f.locals) |l| {
        try is_temp_map.put(l.id, l.kind == .temp);
    }

    const new_blocks = try allocator.dupe(tir.BasicBlock, f.blocks);
    for (new_blocks) |*bb| {
        if (bb.stmts.len < 2) continue;
        var out_stmts = std.ArrayList(tir.TirStmt).init(allocator);
        var si: usize = 0;
        while (si < bb.stmts.len) : (si += 1) {
            const st = bb.stmts[si];
            if (si + 1 < bb.stmts.len and st == .assign and bb.stmts[si + 1] == .assign) {
                const a1 = st.assign;
                const a2 = bb.stmts[si + 1].assign;
                if (a1.dst.projections.len == 0 and a2.src == .use) {
                    const tmp_id = a1.dst.local;
                    const src_id = operandBaseLocal(a2.src.use);
                    if (src_id != null and src_id.? == tmp_id and
                        (is_temp_map.get(tmp_id) orelse false) and
                        (defs.get(tmp_id) orelse 0) == 1 and
                        (uses.get(tmp_id) orelse 0) == 1)
                    {
                        const can_fwd = switch (a1.src) {
                            .use, .unary, .binary, .cast, .bit_cast, .slice_len => true,
                            else => false,
                        };
                        if (can_fwd and localType(f, tmp_id) == localType(f, a2.dst.local) and a2.dst.projections.len == 0) {
                            try out_stmts.append(.{ .assign = .{
                                .dst = a2.dst,
                                .src = a1.src,
                                .span = a1.span,
                            } });
                            si += 1;
                            continue;
                        }
                    }
                }
            }
            try out_stmts.append(st);
        }
        bb.stmts = try out_stmts.toOwnedSlice();
    }
    f.blocks = new_blocks;
}

fn isAggTyForInline(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .struct_type => |st| st.layout_kind != .packed_bits,
        .enum_type, .optional, .error_union, .array, .slice => true,
        else => false,
    };
}

fn isSmallPureLeaf(callee: *const tir.TirFn, pool: *const types.TypePool) bool {
    if (callee.has_unsafe or !callee.caps.isPure()) return false;
    if (callee.blocks.len != 1) return false;
    const bb = callee.blocks[0];
    if (bb.terminator != .ret) return false;
    if (bb.stmts.len > 24) return false;
    if (isAggTyForInline(callee.ret_ty, pool)) return false;
    for (callee.locals) |loc| {
        if (loc.kind == .param) {
            if (loc.pass_mode == .inout) return false;
            if (isAggTyForInline(loc.ty, pool)) return false;
        }
    }
    for (bb.stmts) |st| {
        switch (st) {
            .asm_stmt, .ptr_store => return false,
            .assert_stmt => {},
            .assign => |a| {
                if (a.dst.projections.len > 0) return false;
                switch (a.src) {
                    .use, .unary, .binary, .cast, .bit_cast, .bit_builtin => {},
                    else => return false,
                }
                if (a.src == .binary) {
                    switch (a.src.binary.op) {
                        .div, .mod => return false,
                        else => {},
                    }
                }
            },
        }
    }
    return true;
}

fn remapLocal(map: *const std.AutoHashMap(tir.LocalId, tir.LocalId), id: tir.LocalId) tir.LocalId {
    return map.get(id) orelse id;
}

fn remapPlace(allocator: std.mem.Allocator, map: *const std.AutoHashMap(tir.LocalId, tir.LocalId), p: tir.Place) !tir.Place {
    if (p.projections.len == 0) {
        return .{ .local = remapLocal(map, p.local), .projections = &.{} };
    }
    const projs = try allocator.alloc(tir.Projection, p.projections.len);
    for (p.projections, 0..) |pr, i| {
        projs[i] = switch (pr) {
            .index => |ix| .{ .index = .{
                .idx_local = remapLocal(map, ix.idx_local),
                .elem_ty = ix.elem_ty,
                .span = ix.span,
                .bounds_hoisted = ix.bounds_hoisted,
            } },
            else => pr,
        };
    }
    return .{ .local = remapLocal(map, p.local), .projections = projs };
}

fn remapOperand(allocator: std.mem.Allocator, map: *const std.AutoHashMap(tir.LocalId, tir.LocalId), op: tir.Operand) !tir.Operand {
    return switch (op) {
        .copy => |p| .{ .copy = try remapPlace(allocator, map, p) },
        .move_sink => |p| .{ .move_sink = try remapPlace(allocator, map, p) },
        else => op,
    };
}

fn remapRvalue(allocator: std.mem.Allocator, map: *const std.AutoHashMap(tir.LocalId, tir.LocalId), rv: tir.Rvalue) !tir.Rvalue {
    return switch (rv) {
        .use => |op| .{ .use = try remapOperand(allocator, map, op) },
        .unary => |u| .{ .unary = .{ .op = u.op, .operand = try remapOperand(allocator, map, u.operand), .ty = u.ty } },
        .binary => |b| .{ .binary = .{
            .op = b.op,
            .left = try remapOperand(allocator, map, b.left),
            .right = try remapOperand(allocator, map, b.right),
            .ty = b.ty,
            .span = b.span,
            .overflow_proved_local = b.overflow_proved_local,
        } },
        .cast => |c| .{ .cast = .{ .operand = try remapOperand(allocator, map, c.operand), .target_ty = c.target_ty } },
        .bit_cast => |bc| .{ .bit_cast = .{ .operand = try remapOperand(allocator, map, bc.operand), .src_ty = bc.src_ty, .target_ty = bc.target_ty } },
        .bit_builtin => |bbu| blk: {
            var nb = bbu;
            nb.operand = try remapOperand(allocator, map, bbu.operand);
            break :blk .{ .bit_builtin = nb };
        },
        else => rv,
    };
}

fn inlineSmallLeafCalls(
    allocator: std.mem.Allocator,
    funcs: []tir.TirFn,
    pool: *const types.TypePool,
) !void {
    var fn_map = std.StringHashMap(*const tir.TirFn).init(allocator);
    defer fn_map.deinit();
    for (funcs) |*cf| {
        if (isSmallPureLeaf(cf, pool)) {
            try fn_map.put(cf.name, cf);
        }
    }
    if (fn_map.count() == 0) return;

    for (funcs) |*f| {
        if (f.has_unsafe) continue;
        var max_loc: tir.LocalId = 0;
        for (f.locals) |l| {
            if (l.id > max_loc) max_loc = l.id;
        }
        var locals_list = std.ArrayList(tir.LocalDecl).init(allocator);
        try locals_list.appendSlice(f.locals);
        var changed = false;

        const new_blocks = try allocator.dupe(tir.BasicBlock, f.blocks);
        for (new_blocks) |*bb| {
            if (bb.terminator != .call) continue;
            const c = bb.terminator.call;
            if (c.unwind_err_bb != null) continue;
            const callee = fn_map.get(c.callee_name) orelse continue;
            if (std.mem.eql(u8, callee.name, f.name)) continue;

            var param_ids = std.ArrayList(tir.LocalId).init(allocator);
            defer param_ids.deinit();
            for (callee.locals) |cl| {
                if (cl.kind == .param) try param_ids.append(cl.id);
            }
            if (param_ids.items.len != c.args.len) continue;

            var remap = std.AutoHashMap(tir.LocalId, tir.LocalId).init(allocator);
            defer remap.deinit();
            for (callee.locals) |cl| {
                max_loc += 1;
                try remap.put(cl.id, max_loc);
                var cloned_loc = cl;
                cloned_loc.id = max_loc;
                cloned_loc.kind = .temp;
                cloned_loc.pass_mode = .in;
                try locals_list.append(cloned_loc);
            }

            var stmts_list = std.ArrayList(tir.TirStmt).init(allocator);
            try stmts_list.appendSlice(bb.stmts);

            for (param_ids.items, 0..) |pid, ai| {
                try stmts_list.append(.{ .assign = .{
                    .dst = .{ .local = remapLocal(&remap, pid), .projections = &.{} },
                    .src = .{ .use = c.args[ai] },
                    .span = c.span,
                } });
            }

            const cbb = callee.blocks[0];
            for (cbb.stmts) |cst| {
                switch (cst) {
                    .assign => |ca| {
                        try stmts_list.append(.{ .assign = .{
                            .dst = try remapPlace(allocator, &remap, ca.dst),
                            .src = try remapRvalue(allocator, &remap, ca.src),
                            .span = ca.span,
                        } });
                    },
                    .assert_stmt => |cas| {
                        try stmts_list.append(.{ .assert_stmt = .{
                            .cond = try remapOperand(allocator, &remap, cas.cond),
                            .span = cas.span,
                        } });
                    },
                    else => {},
                }
            }

            if (c.dst) |dst| {
                if (cbb.terminator.ret.value) |rv| {
                    try stmts_list.append(.{ .assign = .{
                        .dst = dst,
                        .src = .{ .use = try remapOperand(allocator, &remap, rv) },
                        .span = c.span,
                    } });
                }
            }

            bb.stmts = try stmts_list.toOwnedSlice();
            bb.terminator = .{ .goto = c.next_bb };
            changed = true;
        }
        if (changed) {
            f.locals = try locals_list.toOwnedSlice();
            f.blocks = new_blocks;
        }
    }
}

// ── Phase 4A: Scalar Replacement of Aggregates (SROA) ──────────────────────

const SroaEntry = struct {
    field_locals: [4]tir.LocalId = .{ 0, 0, 0, 0 },
    field_tys: [4]types.TypeId = .{ 0, 0, 0, 0 },
    field_count: usize = 0,
};

fn sroaDisqualifyPlaceRead(p: tir.Place, eligible: *std.AutoHashMap(tir.LocalId, usize)) void {
    if (eligible.get(p.local)) |fc| {
        if (p.projections.len == 1 and p.projections[0] == .field and p.projections[0].field.index < fc) {
            // Single scalar field read is legal.
        } else {
            _ = eligible.remove(p.local);
        }
    }
    for (p.projections) |proj| {
        if (proj == .index) {
            _ = eligible.remove(proj.index.idx_local);
        }
    }
}

fn sroaDisqualifyOpRead(op: tir.Operand, eligible: *std.AutoHashMap(tir.LocalId, usize)) void {
    switch (op) {
        .copy, .move_sink => |p| sroaDisqualifyPlaceRead(p, eligible),
        else => {},
    }
}

fn sroaRewritePlace(p: tir.Place, sroa_map: *const std.AutoHashMap(tir.LocalId, SroaEntry)) tir.Place {
    if (sroa_map.get(p.local)) |entry| {
        if (p.projections.len == 1 and p.projections[0] == .field and p.projections[0].field.index < entry.field_count) {
            return .{ .local = entry.field_locals[p.projections[0].field.index], .projections = &.{} };
        }
    }
    return p;
}

fn sroaRewriteOp(op: tir.Operand, sroa_map: *const std.AutoHashMap(tir.LocalId, SroaEntry)) tir.Operand {
    return switch (op) {
        .copy => |p| .{ .copy = sroaRewritePlace(p, sroa_map) },
        .move_sink => |p| .{ .move_sink = sroaRewritePlace(p, sroa_map) },
        else => op,
    };
}

fn sroaRewriteOps(allocator: std.mem.Allocator, ops: []const tir.Operand, sroa_map: *const std.AutoHashMap(tir.LocalId, SroaEntry)) ![]const tir.Operand {
    var any = false;
    for (ops) |op| {
        const rop = sroaRewriteOp(op, sroa_map);
        if (!std.meta.eql(rop, op)) {
            any = true;
            break;
        }
    }
    if (!any) return ops;
    const out = try allocator.alloc(tir.Operand, ops.len);
    for (ops, 0..) |op, i| out[i] = sroaRewriteOp(op, sroa_map);
    return out;
}

fn sroaRewriteRvalue(allocator: std.mem.Allocator, rv: tir.Rvalue, sroa_map: *const std.AutoHashMap(tir.LocalId, SroaEntry)) !tir.Rvalue {
    return switch (rv) {
        .use => |op| .{ .use = sroaRewriteOp(op, sroa_map) },
        .unary => |u| .{ .unary = .{ .op = u.op, .operand = sroaRewriteOp(u.operand, sroa_map), .ty = u.ty } },
        .binary => |b| .{ .binary = .{
            .op = b.op,
            .left = sroaRewriteOp(b.left, sroa_map),
            .right = sroaRewriteOp(b.right, sroa_map),
            .ty = b.ty,
            .span = b.span,
            .overflow_proved_local = b.overflow_proved_local,
        } },
        .cast => |c| .{ .cast = .{ .operand = sroaRewriteOp(c.operand, sroa_map), .target_ty = c.target_ty } },
        .slice_len => |p| .{ .slice_len = sroaRewritePlace(p, sroa_map) },
        .subslice => |ss| .{ .subslice = .{
            .base = sroaRewriteOp(ss.base, sroa_map),
            .start = sroaRewriteOp(ss.start, sroa_map),
            .end = sroaRewriteOp(ss.end, sroa_map),
            .ty = ss.ty,
        } },
        .aggregate_struct => |ag| .{ .aggregate_struct = .{ .ty = ag.ty, .fields = try sroaRewriteOps(allocator, ag.fields, sroa_map) } },
        .aggregate_array => |ag| .{ .aggregate_array = .{ .ty = ag.ty, .elem_ty = ag.elem_ty, .elems = try sroaRewriteOps(allocator, ag.elems, sroa_map), .repeat_count = ag.repeat_count } },
        .aggregate_enum => |ag| .{ .aggregate_enum = .{ .ty = ag.ty, .variant_idx = ag.variant_idx, .payload = if (ag.payload) |pl| sroaRewriteOp(pl, sroa_map) else null } },
        .opt_some => |os| .{ .opt_some = .{ .val = sroaRewriteOp(os.val, sroa_map), .opt_ty = os.opt_ty } },
        .opt_is_some => |op| .{ .opt_is_some = sroaRewriteOp(op, sroa_map) },
        .opt_unwrap => |ou| .{ .opt_unwrap = .{ .opt = sroaRewriteOp(ou.opt, sroa_map), .inner_ty = ou.inner_ty } },
        .err_ok => |eo| .{ .err_ok = .{ .val = sroaRewriteOp(eo.val, sroa_map), .err_union_ty = eo.err_union_ty } },
        .err_is_ok => |op| .{ .err_is_ok = sroaRewriteOp(op, sroa_map) },
        .err_unwrap_val => |eu| .{ .err_unwrap_val = .{ .union_val = sroaRewriteOp(eu.union_val, sroa_map), .ok_ty = eu.ok_ty } },
        .err_unwrap_tag => |op| .{ .err_unwrap_tag = sroaRewriteOp(op, sroa_map) },
        .err_wrap_tag => |ew| .{ .err_wrap_tag = .{ .tag_op = sroaRewriteOp(ew.tag_op, sroa_map), .err_union_ty = ew.err_union_ty } },
        .enum_tag => |op| .{ .enum_tag = sroaRewriteOp(op, sroa_map) },
        .enum_payload => |ep| .{ .enum_payload = .{ .val = sroaRewriteOp(ep.val, sroa_map), .variant_idx = ep.variant_idx, .payload_ty = ep.payload_ty } },
        .bit_builtin => |bbu| .{ .bit_builtin = .{ .kind = bbu.kind, .operand = sroaRewriteOp(bbu.operand, sroa_map), .op_ty = bbu.op_ty, .ret_ty = bbu.ret_ty } },
        .addr_of => rv,
        .ptr_deref => |pd| .{ .ptr_deref = .{ .ptr = sroaRewriteOp(pd.ptr, sroa_map), .elem_ty = pd.elem_ty, .is_volatile = pd.is_volatile } },
        .ptr_arith => |pa| .{ .ptr_arith = .{ .ptr = sroaRewriteOp(pa.ptr, sroa_map), .offset = sroaRewriteOp(pa.offset, sroa_map), .is_sub = pa.is_sub, .elem_ty = pa.elem_ty, .ptr_ty = pa.ptr_ty } },
        .ptr_cast => |pc| .{ .ptr_cast = .{ .val = sroaRewriteOp(pc.val, sroa_map), .target_ty = pc.target_ty } },
        .int_from_ptr => |ip| .{ .int_from_ptr = .{ .val = sroaRewriteOp(ip.val, sroa_map) } },
        .ptr_from_int => |pi| .{ .ptr_from_int = .{ .val = sroaRewriteOp(pi.val, sroa_map), .target_ty = pi.target_ty } },
        .slice_from_raw_parts => |sf| .{ .slice_from_raw_parts = .{ .ptr = sroaRewriteOp(sf.ptr, sroa_map), .len = sroaRewriteOp(sf.len, sroa_map), .slice_ty = sf.slice_ty } },
        .slice_ptr => |sp| .{ .slice_ptr = .{ .slice = sroaRewriteOp(sp.slice, sroa_map), .ptr_ty = sp.ptr_ty } },
        .bit_cast => |bc| .{ .bit_cast = .{ .operand = sroaRewriteOp(bc.operand, sroa_map), .src_ty = bc.src_ty, .target_ty = bc.target_ty } },
        .fn_addr => rv,
    };
}

fn sroaSmallStructs(allocator: std.mem.Allocator, f: *tir.TirFn, pool: *const types.TypePool) !void {
    var eligible = std.AutoHashMap(tir.LocalId, usize).init(allocator);
    defer eligible.deinit();

    for (f.locals) |l| {
        if (l.kind == .param) continue;
        switch (pool.get(l.ty)) {
            .struct_type => |st| {
                if (st.layout_kind != .normal or st.is_linear) continue;
                if (st.fields.len == 0 or st.fields.len > 4) continue;
                var all_scalar = true;
                for (st.fields) |fld| {
                    if (!isScalarFieldTy(pool, fld.ty)) {
                        all_scalar = false;
                        break;
                    }
                }
                if (all_scalar) {
                    try eligible.put(l.id, st.fields.len);
                }
            },
            else => {},
        }
    }
    if (eligible.count() == 0) return;

    const SroaCopyEdge = struct { dst: tir.LocalId, src: tir.LocalId };
    var copy_edges = std.ArrayList(SroaCopyEdge).init(allocator);
    defer copy_edges.deinit();

    // Scan every statement & terminator to disqualify escaping or whole-struct locals.
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            switch (st) {
                .asm_stmt => return,
                .assert_stmt => |as| sroaDisqualifyOpRead(as.cond, &eligible),
                .ptr_store => |ps| {
                    sroaDisqualifyOpRead(ps.ptr, &eligible);
                    sroaDisqualifyOpRead(ps.val, &eligible);
                },
                .assign => |a| {
                    var is_struct_copy = false;
                    if (eligible.get(a.dst.local)) |fc| {
                        if (a.dst.projections.len == 0) {
                            if (a.src == .aggregate_struct and a.src.aggregate_struct.fields.len == fc) {
                                // Legal literal init.
                            } else if (a.src == .use) {
                                if (operandBaseLocal(a.src.use)) |src_loc| {
                                    if (eligible.contains(src_loc) and localType(f, src_loc) == localType(f, a.dst.local)) {
                                        try copy_edges.append(.{ .dst = a.dst.local, .src = src_loc });
                                        is_struct_copy = true;
                                    } else {
                                        _ = eligible.remove(a.dst.local);
                                    }
                                } else {
                                    _ = eligible.remove(a.dst.local);
                                }
                            } else {
                                _ = eligible.remove(a.dst.local);
                            }
                        } else if (a.dst.projections.len == 1 and a.dst.projections[0] == .field and a.dst.projections[0].field.index < fc) {
                            // Legal field store.
                        } else {
                            _ = eligible.remove(a.dst.local);
                        }
                    }
                    for (a.dst.projections) |proj| {
                        if (proj == .index) _ = eligible.remove(proj.index.idx_local);
                    }
                    switch (a.src) {
                        .use => |op| if (!is_struct_copy) sroaDisqualifyOpRead(op, &eligible),
                        .unary => |u| sroaDisqualifyOpRead(u.operand, &eligible),
                        .binary => |b| {
                            sroaDisqualifyOpRead(b.left, &eligible);
                            sroaDisqualifyOpRead(b.right, &eligible);
                        },
                        .cast => |c| sroaDisqualifyOpRead(c.operand, &eligible),
                        .slice_len => |p| sroaDisqualifyPlaceRead(p, &eligible),
                        .subslice => |ss| {
                            sroaDisqualifyOpRead(ss.base, &eligible);
                            sroaDisqualifyOpRead(ss.start, &eligible);
                            sroaDisqualifyOpRead(ss.end, &eligible);
                        },
                        .aggregate_struct => |ag| for (ag.fields) |fld| sroaDisqualifyOpRead(fld, &eligible),
                        .aggregate_array => |ag| for (ag.elems) |el| sroaDisqualifyOpRead(el, &eligible),
                        .aggregate_enum => |ag| if (ag.payload) |pl| sroaDisqualifyOpRead(pl, &eligible),
                        .opt_some => |os| sroaDisqualifyOpRead(os.val, &eligible),
                        .opt_is_some => |op| sroaDisqualifyOpRead(op, &eligible),
                        .opt_unwrap => |ou| sroaDisqualifyOpRead(ou.opt, &eligible),
                        .err_ok => |eo| sroaDisqualifyOpRead(eo.val, &eligible),
                        .err_is_ok => |op| sroaDisqualifyOpRead(op, &eligible),
                        .err_unwrap_val => |eu| sroaDisqualifyOpRead(eu.union_val, &eligible),
                        .err_unwrap_tag => |op| sroaDisqualifyOpRead(op, &eligible),
                        .err_wrap_tag => |ew| sroaDisqualifyOpRead(ew.tag_op, &eligible),
                        .enum_tag => |op| sroaDisqualifyOpRead(op, &eligible),
                        .enum_payload => |ep| sroaDisqualifyOpRead(ep.val, &eligible),
                        .bit_builtin => |bbu| sroaDisqualifyOpRead(bbu.operand, &eligible),
                        .addr_of => |ao| {
                            _ = eligible.remove(ao.place.local);
                            for (ao.place.projections) |proj| {
                                if (proj == .index) _ = eligible.remove(proj.index.idx_local);
                            }
                        },
                        .ptr_deref => |pd| sroaDisqualifyOpRead(pd.ptr, &eligible),
                        .ptr_arith => |pa| {
                            sroaDisqualifyOpRead(pa.ptr, &eligible);
                            sroaDisqualifyOpRead(pa.offset, &eligible);
                        },
                        .ptr_cast => |pc| sroaDisqualifyOpRead(pc.val, &eligible),
                        .int_from_ptr => |ip| sroaDisqualifyOpRead(ip.val, &eligible),
                        .ptr_from_int => |pi| sroaDisqualifyOpRead(pi.val, &eligible),
                        .slice_from_raw_parts => |sf| {
                            sroaDisqualifyOpRead(sf.ptr, &eligible);
                            sroaDisqualifyOpRead(sf.len, &eligible);
                        },
                        .slice_ptr => |sp| sroaDisqualifyOpRead(sp.slice, &eligible),
                        .bit_cast => |bc| sroaDisqualifyOpRead(bc.operand, &eligible),
                        .fn_addr => {},
                    }
                },
            }
        }
        switch (bb.terminator) {
            .branch => |br| sroaDisqualifyOpRead(br.cond, &eligible),
            .switch_int => |sw| sroaDisqualifyOpRead(sw.discr, &eligible),
            .call => |c| {
                if (c.dst) |d| {
                    // Disallow call return directly into struct or struct field.
                    _ = eligible.remove(d.local);
                    for (d.projections) |proj| {
                        if (proj == .index) _ = eligible.remove(proj.index.idx_local);
                    }
                }
                for (c.args, 0..) |arg, ai| {
                    if (ai < c.param_modes.len and c.param_modes[ai] == .inout) {
                        switch (arg) {
                            .copy, .move_sink => |p| _ = eligible.remove(p.local),
                            else => {},
                        }
                    } else {
                        sroaDisqualifyOpRead(arg, &eligible);
                    }
                }
            },
            .ret => |r| if (r.value) |v| sroaDisqualifyOpRead(v, &eligible),
            else => {},
        }
    }
    var edge_changed = true;
    while (edge_changed) {
        edge_changed = false;
        for (copy_edges.items) |edge| {
            const d_ok = eligible.contains(edge.dst);
            const s_ok = eligible.contains(edge.src);
            if (d_ok != s_ok) {
                _ = eligible.remove(edge.dst);
                _ = eligible.remove(edge.src);
                edge_changed = true;
            }
        }
    }
    if (eligible.count() == 0) return;

    var locals_list = std.ArrayList(tir.LocalDecl).init(allocator);
    try locals_list.appendSlice(f.locals);
    var next_loc_id: tir.LocalId = 0;
    for (locals_list.items) |l| {
        if (l.id >= next_loc_id) next_loc_id = l.id + 1;
    }

    var sroa_map = std.AutoHashMap(tir.LocalId, SroaEntry).init(allocator);
    defer sroa_map.deinit();

    for (f.locals) |l| {
        if (!eligible.contains(l.id)) continue;
        const st = pool.get(l.ty).struct_type;
        var entry = SroaEntry{ .field_count = st.fields.len };
        for (st.fields, 0..) |fld, fi| {
            const new_id = next_loc_id;
            next_loc_id += 1;
            entry.field_locals[fi] = new_id;
            entry.field_tys[fi] = fld.ty;
            try locals_list.append(.{
                .id = new_id,
                .name = fld.name,
                .ty = fld.ty,
                .is_mutable = true,
                .pass_mode = .value,
                .kind = .temp,
                .span = l.span,
            });
        }
        try sroa_map.put(l.id, entry);
    }

    const new_blocks = try allocator.dupe(tir.BasicBlock, f.blocks);
    for (new_blocks) |*bb| {
        var out_stmts = std.ArrayList(tir.TirStmt).init(allocator);
        for (bb.stmts) |st| {
            switch (st) {
                .assign => |a| {
                    if (a.dst.projections.len == 0) {
                        if (sroa_map.get(a.dst.local)) |entry| {
                            if (a.src == .use) {
                                if (operandBaseLocal(a.src.use)) |src_loc| {
                                    if (src_loc != a.dst.local) {
                                        if (sroa_map.get(src_loc)) |src_entry| {
                                            for (0..entry.field_count) |fi| {
                                                try out_stmts.append(.{ .assign = .{
                                                    .dst = .{ .local = entry.field_locals[fi], .projections = &.{} },
                                                    .src = .{ .use = .{ .copy = .{ .local = src_entry.field_locals[fi], .projections = &.{} } } },
                                                    .span = a.span,
                                                } });
                                            }
                                        }
                                    }
                                    continue;
                                }
                            }
                            // Whole-struct literal init: evaluate into temps first if any RHS references dst.local.
                            const ag = a.src.aggregate_struct;
                            var self_ref = false;
                            for (ag.fields) |fop| {
                                switch (fop) {
                                    .copy, .move_sink => |fp| {
                                        if (fp.local == a.dst.local) self_ref = true;
                                    },
                                    else => {},
                                }
                            }
                            if (self_ref) {
                                var tmp_ids: [4]tir.LocalId = .{ 0, 0, 0, 0 };
                                for (0..entry.field_count) |fi| {
                                    const tid = next_loc_id;
                                    next_loc_id += 1;
                                    tmp_ids[fi] = tid;
                                    try locals_list.append(.{
                                        .id = tid,
                                        .name = "_sroa_tmp",
                                        .ty = entry.field_tys[fi],
                                        .is_mutable = false,
                                        .pass_mode = .value,
                                        .kind = .temp,
                                        .span = a.span,
                                    });
                                    try out_stmts.append(.{ .assign = .{
                                        .dst = .{ .local = tid, .projections = &.{} },
                                        .src = .{ .use = sroaRewriteOp(ag.fields[fi], &sroa_map) },
                                        .span = a.span,
                                    } });
                                }
                                for (0..entry.field_count) |fi| {
                                    try out_stmts.append(.{ .assign = .{
                                        .dst = .{ .local = entry.field_locals[fi], .projections = &.{} },
                                        .src = .{ .use = .{ .copy = .{ .local = tmp_ids[fi], .projections = &.{} } } },
                                        .span = a.span,
                                    } });
                                }
                            } else {
                                for (0..entry.field_count) |fi| {
                                    try out_stmts.append(.{ .assign = .{
                                        .dst = .{ .local = entry.field_locals[fi], .projections = &.{} },
                                        .src = .{ .use = sroaRewriteOp(ag.fields[fi], &sroa_map) },
                                        .span = a.span,
                                    } });
                                }
                            }
                            continue;
                        }
                    }
                    try out_stmts.append(.{ .assign = .{
                        .dst = sroaRewritePlace(a.dst, &sroa_map),
                        .src = try sroaRewriteRvalue(allocator, a.src, &sroa_map),
                        .span = a.span,
                    } });
                },
                .assert_stmt => |as| {
                    try out_stmts.append(.{ .assert_stmt = .{
                        .cond = sroaRewriteOp(as.cond, &sroa_map),
                        .span = as.span,
                    } });
                },
                .ptr_store => |ps| {
                    try out_stmts.append(.{ .ptr_store = .{
                        .ptr = sroaRewriteOp(ps.ptr, &sroa_map),
                        .val = sroaRewriteOp(ps.val, &sroa_map),
                        .elem_ty = ps.elem_ty,
                        .is_volatile = ps.is_volatile,
                        .span = ps.span,
                    } });
                },
                .asm_stmt => try out_stmts.append(st),
            }
        }
        bb.stmts = try out_stmts.toOwnedSlice();

        switch (bb.terminator) {
            .branch => |*br| br.cond = sroaRewriteOp(br.cond, &sroa_map),
            .switch_int => |*sw| sw.discr = sroaRewriteOp(sw.discr, &sroa_map),
            .call => |*c| c.args = try sroaRewriteOps(allocator, c.args, &sroa_map),
            .ret => |*r| if (r.value) |v| {
                r.value = sroaRewriteOp(v, &sroa_map);
            },
            else => {},
        }
    }

    f.blocks = new_blocks;
    f.locals = try locals_list.toOwnedSlice();
}

// ── Phase 4B: Pure Trap-Free LICM ──────────────────────────────────────────

fn opIsLoopInvariant(
    op: tir.Operand,
    loop_defs: *const std.AutoHashMap(tir.LocalId, usize),
    hoisted: *const std.AutoHashMap(tir.LocalId, void),
) bool {
    return switch (op) {
        else => true,
        .copy, .move_sink => |p| {
            if (p.projections.len != 0) return false;
            if (hoisted.contains(p.local)) return true;
            return !loop_defs.contains(p.local);
        },
    };
}

fn rvalueIsTrapFreeInvariant(
    rv: tir.Rvalue,
    pool: *const types.TypePool,
    loop_defs: *const std.AutoHashMap(tir.LocalId, usize),
    hoisted: *const std.AutoHashMap(tir.LocalId, void),
) bool {
    return switch (rv) {
        .use => |op| opIsLoopInvariant(op, loop_defs, hoisted),
        .unary => |u| switch (u.op) {
            .not, .bit_not => opIsLoopInvariant(u.operand, loop_defs, hoisted),
            .neg => isFloatTy(pool, u.ty) and opIsLoopInvariant(u.operand, loop_defs, hoisted),
        },
        .binary => |b| blk: {
            if (!opIsLoopInvariant(b.left, loop_defs, hoisted) or !opIsLoopInvariant(b.right, loop_defs, hoisted)) break :blk false;
            break :blk switch (b.op) {
                .bit_and, .bit_or, .bit_xor, .eq, .ne, .lt, .le, .gt, .ge => true,
                .add, .sub, .mul => isFloatTy(pool, b.ty),
                else => false,
            };
        },
        .slice_len => |p| p.projections.len == 0 and (hoisted.contains(p.local) or !loop_defs.contains(p.local)),
        .bit_cast => |bc| opIsLoopInvariant(bc.operand, loop_defs, hoisted),
        .bit_builtin => |bbu| opIsLoopInvariant(bbu.operand, loop_defs, hoisted),
        else => false,
    };
}

fn collectUsesInBlock(bb: *const tir.BasicBlock, out: *std.AutoHashMap(tir.LocalId, usize)) !void {
    for (bb.stmts) |st| {
        switch (st) {
            .assign => |a| {
                if (a.dst.projections.len > 0) try countLocalUsesInPlace(a.dst, out);
                switch (a.src) {
                    .use => |op| try countLocalUsesInOp(op, out),
                    .unary => |u| try countLocalUsesInOp(u.operand, out),
                    .binary => |b| {
                        try countLocalUsesInOp(b.left, out);
                        try countLocalUsesInOp(b.right, out);
                    },
                    .cast => |c| try countLocalUsesInOp(c.operand, out),
                    .slice_len => |p| try countLocalUsesInPlace(p, out),
                    .subslice => |ss| {
                        try countLocalUsesInOp(ss.base, out);
                        try countLocalUsesInOp(ss.start, out);
                        try countLocalUsesInOp(ss.end, out);
                    },
                    .aggregate_struct => |ag| for (ag.fields) |fld| try countLocalUsesInOp(fld, out),
                    .aggregate_array => |ag| for (ag.elems) |el| try countLocalUsesInOp(el, out),
                    .aggregate_enum => |ag| if (ag.payload) |pl| try countLocalUsesInOp(pl, out),
                    .opt_some => |os| try countLocalUsesInOp(os.val, out),
                    .opt_is_some => |op| try countLocalUsesInOp(op, out),
                    .opt_unwrap => |ou| try countLocalUsesInOp(ou.opt, out),
                    .err_ok => |eo| try countLocalUsesInOp(eo.val, out),
                    .err_is_ok => |op| try countLocalUsesInOp(op, out),
                    .err_unwrap_val => |eu| try countLocalUsesInOp(eu.union_val, out),
                    .err_unwrap_tag => |op| try countLocalUsesInOp(op, out),
                    .err_wrap_tag => |ew| try countLocalUsesInOp(ew.tag_op, out),
                    .enum_tag => |op| try countLocalUsesInOp(op, out),
                    .enum_payload => |ep| try countLocalUsesInOp(ep.val, out),
                    .bit_builtin => |bbu| try countLocalUsesInOp(bbu.operand, out),
                    .addr_of => |ao| try countLocalUsesInPlace(ao.place, out),
                    .ptr_deref => |pd| try countLocalUsesInOp(pd.ptr, out),
                    .ptr_arith => |pa| {
                        try countLocalUsesInOp(pa.ptr, out);
                        try countLocalUsesInOp(pa.offset, out);
                    },
                    .ptr_cast => |pc| try countLocalUsesInOp(pc.val, out),
                    .int_from_ptr => |ip| try countLocalUsesInOp(ip.val, out),
                    .ptr_from_int => |pi| try countLocalUsesInOp(pi.val, out),
                    .slice_from_raw_parts => |sf| {
                        try countLocalUsesInOp(sf.ptr, out);
                        try countLocalUsesInOp(sf.len, out);
                    },
                    .slice_ptr => |sp| try countLocalUsesInOp(sp.slice, out),
                    .bit_cast => |bc| try countLocalUsesInOp(bc.operand, out),
                    .fn_addr => {},
                }
            },
            .assert_stmt => |as| try countLocalUsesInOp(as.cond, out),
            .ptr_store => |ps| {
                try countLocalUsesInOp(ps.ptr, out);
                try countLocalUsesInOp(ps.val, out);
            },
            .asm_stmt => {},
        }
    }
    switch (bb.terminator) {
        .branch => |br| try countLocalUsesInOp(br.cond, out),
        .switch_int => |sw| try countLocalUsesInOp(sw.discr, out),
        .call => |c| {
            if (c.dst) |d| {
                if (d.projections.len > 0) try countLocalUsesInPlace(d, out);
            }
            for (c.args) |arg| try countLocalUsesInOp(arg, out);
        },
        .ret => |r| if (r.value) |v| try countLocalUsesInOp(v, out),
        else => {},
    }
}

fn stmtUsesLocal(st: tir.TirStmt, loc_id: tir.LocalId) bool {
    switch (st) {
        .assign => |a| {
            if (a.dst.projections.len > 0) {
                if (a.dst.local == loc_id) return true;
                for (a.dst.projections) |pr| {
                    if (pr == .index and pr.index.idx_local == loc_id) return true;
                }
            }
            return rvalueUsesLocal(a.src, loc_id);
        },
        .assert_stmt => |as| return opUsesLocal(as.cond, loc_id),
        .ptr_store => |ps| return opUsesLocal(ps.ptr, loc_id) or opUsesLocal(ps.val, loc_id),
        .asm_stmt => return true,
    }
}

fn placeUsesLocal(p: tir.Place, loc_id: tir.LocalId) bool {
    if (p.local == loc_id) return true;
    for (p.projections) |pr| {
        if (pr == .index and pr.index.idx_local == loc_id) return true;
    }
    return false;
}

fn opUsesLocal(op: tir.Operand, loc_id: tir.LocalId) bool {
    return switch (op) {
        .copy, .move_sink => |p| placeUsesLocal(p, loc_id),
        else => false,
    };
}

fn rvalueUsesLocal(rv: tir.Rvalue, loc_id: tir.LocalId) bool {
    return switch (rv) {
        .use => |op| opUsesLocal(op, loc_id),
        .unary => |u| opUsesLocal(u.operand, loc_id),
        .binary => |b| opUsesLocal(b.left, loc_id) or opUsesLocal(b.right, loc_id),
        .cast => |c| opUsesLocal(c.operand, loc_id),
        .slice_len => |p| placeUsesLocal(p, loc_id),
        .subslice => |ss| opUsesLocal(ss.base, loc_id) or opUsesLocal(ss.start, loc_id) or opUsesLocal(ss.end, loc_id),
        .aggregate_struct => |ag| blk: {
            for (ag.fields) |fld| if (opUsesLocal(fld, loc_id)) break :blk true;
            break :blk false;
        },
        .aggregate_array => |ag| blk: {
            for (ag.elems) |el| if (opUsesLocal(el, loc_id)) break :blk true;
            break :blk false;
        },
        .aggregate_enum => |ag| if (ag.payload) |pl| opUsesLocal(pl, loc_id) else false,
        .opt_some => |os| opUsesLocal(os.val, loc_id),
        .opt_is_some => |op| opUsesLocal(op, loc_id),
        .opt_unwrap => |ou| opUsesLocal(ou.opt, loc_id),
        .err_ok => |eo| opUsesLocal(eo.val, loc_id),
        .err_is_ok => |op| opUsesLocal(op, loc_id),
        .err_unwrap_val => |eu| opUsesLocal(eu.union_val, loc_id),
        .err_unwrap_tag => |op| opUsesLocal(op, loc_id),
        .err_wrap_tag => |ew| opUsesLocal(ew.tag_op, loc_id),
        .enum_tag => |op| opUsesLocal(op, loc_id),
        .enum_payload => |ep| opUsesLocal(ep.val, loc_id),
        .bit_builtin => |bbu| opUsesLocal(bbu.operand, loc_id),
        .addr_of => |ao| placeUsesLocal(ao.place, loc_id),
        .ptr_deref => |pd| opUsesLocal(pd.ptr, loc_id),
        .ptr_arith => |pa| opUsesLocal(pa.ptr, loc_id) or opUsesLocal(pa.offset, loc_id),
        .ptr_cast => |pc| opUsesLocal(pc.val, loc_id),
        .int_from_ptr => |ip| opUsesLocal(ip.val, loc_id),
        .ptr_from_int => |pi| opUsesLocal(pi.val, loc_id),
        .slice_from_raw_parts => |sf| opUsesLocal(sf.ptr, loc_id) or opUsesLocal(sf.len, loc_id),
        .slice_ptr => |sp| opUsesLocal(sp.slice, loc_id),
        .bit_cast => |bc| opUsesLocal(bc.operand, loc_id),
        .fn_addr => false,
    };
}

fn hoistLoopInvariants(allocator: std.mem.Allocator, f: *tir.TirFn, pool: *const types.TypePool) !void {
    if (f.blocks.len < 3) return;
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            if (st == .asm_stmt) return;
        }
    }

    const new_blocks = try allocator.dupe(tir.BasicBlock, f.blocks);

    // Count predecessors and locate unique goto preheaders.
    var pred_counts = std.AutoHashMap(tir.BlockId, usize).init(allocator);
    defer pred_counts.deinit();
    for (new_blocks) |bb| {
        switch (bb.terminator) {
            .goto => |t| {
                const g = try pred_counts.getOrPut(t);
                g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
            },
            .branch => |br| {
                const g1 = try pred_counts.getOrPut(br.then_bb);
                g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                const g2 = try pred_counts.getOrPut(br.else_bb);
                g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
            },
            .switch_int => |sw| {
                const g0 = try pred_counts.getOrPut(sw.otherwise_bb);
                g0.value_ptr.* = (if (g0.found_existing) g0.value_ptr.* else 0) + 1;
                for (sw.targets) |tg| {
                    const g = try pred_counts.getOrPut(tg.target_bb);
                    g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
                }
            },
            .call => |c| {
                const g1 = try pred_counts.getOrPut(c.next_bb);
                g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                if (c.unwind_err_bb) |u| {
                    const g2 = try pred_counts.getOrPut(u);
                    g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
                }
            },
            else => {},
        }
    }

    for (new_blocks, 0..) |hdr_bb, hdr_idx| {
        if (hdr_bb.id == f.entry_bb) continue;
        if (hdr_bb.terminator != .branch) continue;
        if ((pred_counts.get(hdr_bb.id) orelse 0) != 2) continue;
        const br = hdr_bb.terminator.branch;
        if (br.then_bb == hdr_bb.id or br.then_bb == br.else_bb) continue;
        if ((pred_counts.get(br.then_bb) orelse 0) != 1) continue;

        var body_idx_opt: ?usize = null;
        for (new_blocks, 0..) |cand, bi| {
            if (cand.id == br.then_bb) {
                body_idx_opt = bi;
                break;
            }
        }
        const body_idx = body_idx_opt orelse continue;
        if (new_blocks[body_idx].terminator != .goto) continue;
        if (new_blocks[body_idx].terminator.goto != hdr_bb.id) continue;

        // Find unique preheader with `.goto(hdr_bb.id)`.
        var pre_idx_opt: ?usize = null;
        for (new_blocks, 0..) |cand, pi| {
            if (pi == body_idx or pi == hdr_idx) continue;
            if (cand.terminator == .goto and cand.terminator.goto == hdr_bb.id) {
                pre_idx_opt = pi;
                break;
            }
        }
        const pre_idx = pre_idx_opt orelse continue;

        // Collect all locals defined or address-taken in hdr_bb + body_bb.
        var loop_defs = std.AutoHashMap(tir.LocalId, usize).init(allocator);
        defer loop_defs.deinit();
        var loop_addr = std.AutoHashMap(tir.LocalId, void).init(allocator);
        defer loop_addr.deinit();

        const loop_pair = [_]usize{ hdr_idx, body_idx };
        for (loop_pair) |li| {
            for (new_blocks[li].stmts) |st| {
                if (st == .assign) {
                    const g = try loop_defs.getOrPut(st.assign.dst.local);
                    g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
                    if (st.assign.src == .addr_of) {
                        try loop_addr.put(st.assign.src.addr_of.place.local, {});
                        const ga = try loop_defs.getOrPut(st.assign.src.addr_of.place.local);
                        ga.value_ptr.* = (if (ga.found_existing) ga.value_ptr.* else 0) + 2;
                    }
                }
            }
        }

        // Collect uses outside body_bb so we never clobber live-out values on 0-trip loops.
        var outside_uses = std.AutoHashMap(tir.LocalId, usize).init(allocator);
        defer outside_uses.deinit();
        for (new_blocks, 0..) |*bb, bi| {
            if (bi == body_idx) continue;
            try collectUsesInBlock(bb, &outside_uses);
        }

        var hoisted_locals = std.AutoHashMap(tir.LocalId, void).init(allocator);
        defer hoisted_locals.deinit();
        var hoisted_stmts = std.ArrayList(tir.TirStmt).init(allocator);
        var kept_body_stmts = std.ArrayList(tir.TirStmt).init(allocator);

        for (new_blocks[body_idx].stmts, 0..) |st, si| {
            var did_hoist = false;
            if (st == .assign) {
                const a = st.assign;
                if (a.dst.projections.len == 0 and
                    (loop_defs.get(a.dst.local) orelse 0) == 1 and
                    !loop_addr.contains(a.dst.local) and
                    (outside_uses.get(a.dst.local) orelse 0) == 0 and
                    rvalueIsTrapFreeInvariant(a.src, pool, &loop_defs, &hoisted_locals))
                {
                    var used_before = false;
                    for (0..si) |prev_i| {
                        if (stmtUsesLocal(new_blocks[body_idx].stmts[prev_i], a.dst.local)) {
                            used_before = true;
                            break;
                        }
                    }
                    if (!used_before) {
                        try hoisted_stmts.append(st);
                        try hoisted_locals.put(a.dst.local, {});
                        did_hoist = true;
                    }
                }
            }
            if (!did_hoist) {
                try kept_body_stmts.append(st);
            }
        }

        if (hoisted_stmts.items.len > 0) {
            var new_pre = std.ArrayList(tir.TirStmt).init(allocator);
            try new_pre.appendSlice(new_blocks[pre_idx].stmts);
            try new_pre.appendSlice(hoisted_stmts.items);
            new_blocks[pre_idx].stmts = try new_pre.toOwnedSlice();
            new_blocks[body_idx].stmts = try kept_body_stmts.toOwnedSlice();
        }
    }

    f.blocks = new_blocks;
}

// ── Phase 4C: Branch-Fact Const Propagation & CFG Pruning ──────────────────

fn substConstOp(const_map: *const std.AutoHashMap(tir.LocalId, tir.Operand), op: tir.Operand) tir.Operand {
    return switch (op) {
        .copy, .move_sink => |p| if (p.projections.len == 0) (const_map.get(p.local) orelse op) else op,
        else => op,
    };
}

fn tryFoldIntBinary(op: ast.BinOp, lv: i128, rv: i128, ty: types.TypeId, pool: *const types.TypePool) ?tir.Operand {
    const info = pool.get(ty);
    const is_u = switch (info) {
        .int_type => |im| !im.is_signed,
        else => false,
    };
    const bits: u16 = switch (info) {
        .int_type => |im| im.effectiveBits(),
        else => 64,
    };
    switch (op) {
        .add => {
            const sum = lv + rv;
            if (is_u) {
                const max_u: i128 = if (bits >= 64) std.math.maxInt(u64) else (@as(i128, 1) << @intCast(bits)) - 1;
                if (sum >= 0 and sum <= max_u) return .{ .const_int = .{ .value = sum, .ty = ty } };
            } else {
                const min_s: i128 = if (bits >= 64) std.math.minInt(i64) else -(@as(i128, 1) << @intCast(bits - 1));
                const max_s: i128 = if (bits >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(bits - 1)) - 1;
                if (sum >= min_s and sum <= max_s) return .{ .const_int = .{ .value = sum, .ty = ty } };
            }
            return null;
        },
        .sub => {
            const diff = lv - rv;
            if (is_u) {
                const max_u: i128 = if (bits >= 64) std.math.maxInt(u64) else (@as(i128, 1) << @intCast(bits)) - 1;
                if (diff >= 0 and diff <= max_u) return .{ .const_int = .{ .value = diff, .ty = ty } };
            } else {
                const min_s: i128 = if (bits >= 64) std.math.minInt(i64) else -(@as(i128, 1) << @intCast(bits - 1));
                const max_s: i128 = if (bits >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(bits - 1)) - 1;
                if (diff >= min_s and diff <= max_s) return .{ .const_int = .{ .value = diff, .ty = ty } };
            }
            return null;
        },
        .mul => {
            if (lv >= -1000000 and lv <= 1000000 and rv >= -1000000 and rv <= 1000000) {
                const prod = lv * rv;
                if (is_u) {
                    const max_u: i128 = if (bits >= 64) std.math.maxInt(u64) else (@as(i128, 1) << @intCast(bits)) - 1;
                    if (prod >= 0 and prod <= max_u) return .{ .const_int = .{ .value = prod, .ty = ty } };
                } else {
                    const min_s: i128 = if (bits >= 64) std.math.minInt(i64) else -(@as(i128, 1) << @intCast(bits - 1));
                    const max_s: i128 = if (bits >= 64) std.math.maxInt(i64) else (@as(i128, 1) << @intCast(bits - 1)) - 1;
                    if (prod >= min_s and prod <= max_s) return .{ .const_int = .{ .value = prod, .ty = ty } };
                }
            }
            return null;
        },
        .bit_and => return .{ .const_int = .{ .value = lv & rv, .ty = ty } },
        .bit_or => return .{ .const_int = .{ .value = lv | rv, .ty = ty } },
        .bit_xor => return .{ .const_int = .{ .value = lv ^ rv, .ty = ty } },
        .eq => return .{ .const_bool = (lv == rv) },
        .ne => return .{ .const_bool = (lv != rv) },
        .lt => return .{ .const_bool = (lv < rv) },
        .le => return .{ .const_bool = (lv <= rv) },
        .gt => return .{ .const_bool = (lv > rv) },
        .ge => return .{ .const_bool = (lv >= rv) },
        else => return null,
    }
}

fn tryFoldBoolBinary(op: ast.BinOp, lv: bool, rv: bool) ?tir.Operand {
    return switch (op) {
        .eq => .{ .const_bool = (lv == rv) },
        .ne => .{ .const_bool = (lv != rv) },
        else => null,
    };
}

fn propagateBranchFactsAndPruneCFG(allocator: std.mem.Allocator, f: *tir.TirFn, pool: *const types.TypePool) !void {
    var iter: usize = 0;
    while (iter < 2) : (iter += 1) {
        const blocks = try allocator.dupe(tir.BasicBlock, f.blocks);

        // Build predecessor map (count + last pred index).
        var pred_count = std.AutoHashMap(tir.BlockId, usize).init(allocator);
        defer pred_count.deinit();
        var single_pred_idx = std.AutoHashMap(tir.BlockId, usize).init(allocator);
        defer single_pred_idx.deinit();

        for (blocks, 0..) |bb, bi| {
            switch (bb.terminator) {
                .goto => |t| {
                    const g = try pred_count.getOrPut(t);
                    g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
                    try single_pred_idx.put(t, bi);
                },
                .branch => |br| {
                    const g1 = try pred_count.getOrPut(br.then_bb);
                    g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                    try single_pred_idx.put(br.then_bb, bi);
                    const g2 = try pred_count.getOrPut(br.else_bb);
                    g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
                    try single_pred_idx.put(br.else_bb, bi);
                },
                .switch_int => |sw| {
                    const g0 = try pred_count.getOrPut(sw.otherwise_bb);
                    g0.value_ptr.* = (if (g0.found_existing) g0.value_ptr.* else 0) + 1;
                    try single_pred_idx.put(sw.otherwise_bb, bi);
                    for (sw.targets) |tg| {
                        const g = try pred_count.getOrPut(tg.target_bb);
                        g.value_ptr.* = (if (g.found_existing) g.value_ptr.* else 0) + 1;
                        try single_pred_idx.put(tg.target_bb, bi);
                    }
                },
                .call => |c| {
                    const g1 = try pred_count.getOrPut(c.next_bb);
                    g1.value_ptr.* = (if (g1.found_existing) g1.value_ptr.* else 0) + 1;
                    try single_pred_idx.put(c.next_bb, bi);
                    if (c.unwind_err_bb) |u| {
                        const g2 = try pred_count.getOrPut(u);
                        g2.value_ptr.* = (if (g2.found_existing) g2.value_ptr.* else 0) + 1;
                        try single_pred_idx.put(u, bi);
                    }
                },
                else => {},
            }
        }

        var cfg_changed = false;

        for (blocks) |*bb| {
            var const_map = std.AutoHashMap(tir.LocalId, tir.Operand).init(allocator);
            defer const_map.deinit();

            // Seed known branch/switch facts for single-predecessor blocks.
            if (bb.id != f.entry_bb and (pred_count.get(bb.id) orelse 0) == 1) {
                if (single_pred_idx.get(bb.id)) |pi| {
                    const pred_bb = blocks[pi];
                    switch (pred_bb.terminator) {
                        .branch => |br| {
                            if (operandBaseLocal(br.cond)) |c_loc| {
                                if (localType(f, c_loc) == types.bool_ty) {
                                    if (br.then_bb == bb.id and br.else_bb != bb.id) {
                                        try const_map.put(c_loc, .{ .const_bool = true });
                                    } else if (br.else_bb == bb.id and br.then_bb != bb.id) {
                                        try const_map.put(c_loc, .{ .const_bool = false });
                                    }
                                }
                            }
                        },
                        .switch_int => |sw| {
                            if (sw.otherwise_bb != bb.id) {
                                if (operandBaseLocal(sw.discr)) |d_loc| {
                                    var match_count: usize = 0;
                                    var match_val: i128 = 0;
                                    for (sw.targets) |tg| {
                                        if (tg.target_bb == bb.id) {
                                            match_count += 1;
                                            match_val = tg.value;
                                        }
                                    }
                                    if (match_count == 1) {
                                        try const_map.put(d_loc, .{ .const_int = .{ .value = match_val, .ty = localType(f, d_loc) } });
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                }
            }

            var out_stmts = std.ArrayList(tir.TirStmt).init(allocator);
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        var new_src = a.src;
                        switch (new_src) {
                            .use => |op| new_src = .{ .use = substConstOp(&const_map, op) },
                            .unary => |u| {
                                const nop = substConstOp(&const_map, u.operand);
                                if (u.op == .not and nop == .const_bool) {
                                    new_src = .{ .use = .{ .const_bool = !nop.const_bool } };
                                } else {
                                    new_src = .{ .unary = .{ .op = u.op, .operand = nop, .ty = u.ty } };
                                }
                            },
                            .binary => |b| {
                                const nl = substConstOp(&const_map, b.left);
                                const nr = substConstOp(&const_map, b.right);
                                if (nl == .const_int and nr == .const_int) {
                                    if (tryFoldIntBinary(b.op, nl.const_int.value, nr.const_int.value, b.ty, pool)) |folded| {
                                        new_src = .{ .use = folded };
                                    } else {
                                        new_src = .{ .binary = .{
                                            .op = b.op,
                                            .left = nl,
                                            .right = nr,
                                            .ty = b.ty,
                                            .span = b.span,
                                            .overflow_proved_local = b.overflow_proved_local,
                                        } };
                                    }
                                } else if (nl == .const_bool and nr == .const_bool) {
                                    if (tryFoldBoolBinary(b.op, nl.const_bool, nr.const_bool)) |folded| {
                                        new_src = .{ .use = folded };
                                    } else {
                                        new_src = .{ .binary = .{
                                            .op = b.op,
                                            .left = nl,
                                            .right = nr,
                                            .ty = b.ty,
                                            .span = b.span,
                                            .overflow_proved_local = b.overflow_proved_local,
                                        } };
                                    }
                                } else {
                                    new_src = .{ .binary = .{
                                        .op = b.op,
                                        .left = nl,
                                        .right = nr,
                                        .ty = b.ty,
                                        .span = b.span,
                                        .overflow_proved_local = b.overflow_proved_local,
                                    } };
                                }
                            },
                            .cast => |c| new_src = .{ .cast = .{ .operand = substConstOp(&const_map, c.operand), .target_ty = c.target_ty } },
                            .addr_of => |ao| {
                                _ = const_map.remove(ao.place.local);
                            },
                            else => {},
                        }
                        if (a.dst.projections.len == 0) {
                            if (new_src == .use and (new_src.use == .const_int or new_src.use == .const_bool)) {
                                const dst_ty = localType(f, a.dst.local);
                                if (new_src.use == .const_bool and dst_ty == types.bool_ty) {
                                    try const_map.put(a.dst.local, new_src.use);
                                } else if (new_src.use == .const_int) {
                                    try const_map.put(a.dst.local, .{ .const_int = .{ .value = new_src.use.const_int.value, .ty = dst_ty } });
                                } else {
                                    _ = const_map.remove(a.dst.local);
                                }
                            } else {
                                _ = const_map.remove(a.dst.local);
                            }
                        } else {
                            _ = const_map.remove(a.dst.local);
                        }
                        try out_stmts.append(.{ .assign = .{ .dst = a.dst, .src = new_src, .span = a.span } });
                    },
                    .assert_stmt => |as| {
                        const nc = substConstOp(&const_map, as.cond);
                        if (nc == .const_bool and nc.const_bool) continue;
                        try out_stmts.append(.{ .assert_stmt = .{ .cond = nc, .span = as.span } });
                    },
                    else => try out_stmts.append(st),
                }
            }
            bb.stmts = try out_stmts.toOwnedSlice();

            // Prune constant branch / switch terminators.
            switch (bb.terminator) {
                .branch => |*br| {
                    const nc = substConstOp(&const_map, br.cond);
                    if (nc == .const_bool) {
                        bb.terminator = .{ .goto = if (nc.const_bool) br.then_bb else br.else_bb };
                        cfg_changed = true;
                    } else {
                        br.cond = nc;
                    }
                },
                .switch_int => |*sw| {
                    const nd = substConstOp(&const_map, sw.discr);
                    if (nd == .const_int) {
                        var target_bb = sw.otherwise_bb;
                        for (sw.targets) |tg| {
                            if (tg.value == nd.const_int.value) {
                                target_bb = tg.target_bb;
                                break;
                            }
                        }
                        bb.terminator = .{ .goto = target_bb };
                        cfg_changed = true;
                    } else {
                        sw.discr = nd;
                    }
                },
                .ret => |*r| {
                    if (r.value) |v| {
                        r.value = substConstOp(&const_map, v);
                    }
                },
                else => {},
            }
        }

        // BFS reachability from f.entry_bb to eliminate dead blocks.
        if (cfg_changed) {
            var id_to_idx = std.AutoHashMap(tir.BlockId, usize).init(allocator);
            defer id_to_idx.deinit();
            for (blocks, 0..) |bb, bi| try id_to_idx.put(bb.id, bi);

            var visited = std.AutoHashMap(tir.BlockId, void).init(allocator);
            defer visited.deinit();
            var queue = std.ArrayList(tir.BlockId).init(allocator);
            defer queue.deinit();

            try visited.put(f.entry_bb, {});
            try queue.append(f.entry_bb);
            var q_head: usize = 0;
            while (q_head < queue.items.len) : (q_head += 1) {
                const bid = queue.items[q_head];
                const bi = id_to_idx.get(bid) orelse continue;
                switch (blocks[bi].terminator) {
                    .goto => |t| {
                        if (!visited.contains(t)) {
                            try visited.put(t, {});
                            try queue.append(t);
                        }
                    },
                    .branch => |br| {
                        if (!visited.contains(br.then_bb)) {
                            try visited.put(br.then_bb, {});
                            try queue.append(br.then_bb);
                        }
                        if (!visited.contains(br.else_bb)) {
                            try visited.put(br.else_bb, {});
                            try queue.append(br.else_bb);
                        }
                    },
                    .switch_int => |sw| {
                        if (!visited.contains(sw.otherwise_bb)) {
                            try visited.put(sw.otherwise_bb, {});
                            try queue.append(sw.otherwise_bb);
                        }
                        for (sw.targets) |tg| {
                            if (!visited.contains(tg.target_bb)) {
                                try visited.put(tg.target_bb, {});
                                try queue.append(tg.target_bb);
                            }
                        }
                    },
                    .call => |c| {
                        if (!visited.contains(c.next_bb)) {
                            try visited.put(c.next_bb, {});
                            try queue.append(c.next_bb);
                        }
                        if (c.unwind_err_bb) |u| {
                            if (!visited.contains(u)) {
                                try visited.put(u, {});
                                try queue.append(u);
                            }
                        }
                    },
                    else => {},
                }
            }

            var live_blocks = std.ArrayList(tir.BasicBlock).init(allocator);
            for (blocks) |bb| {
                if (visited.contains(bb.id)) try live_blocks.append(bb);
            }
            f.blocks = try live_blocks.toOwnedSlice();
        } else {
            f.blocks = blocks;
            break;
        }
    }
}

pub fn optimizeModule(
    allocator: std.mem.Allocator,
    mono_mod: *mono.MonoTirModule,
    pool: *const types.TypePool,
    opt_level: tir.OptLevel,
) !void {
    if (opt_level == .debug) return;
    const funcs = try allocator.dupe(tir.TirFn, mono_mod.functions);
    try inlineSmallLeafCalls(allocator, funcs, pool);
    for (funcs) |*f| {
        if (f.has_unsafe) continue;
        try sroaSmallStructs(allocator, f, pool);
        try optimizeFn(allocator, f, pool);
        try hoistLoopInvariants(allocator, f, pool);
        try propagateBranchFactsAndPruneCFG(allocator, f, pool);
        try foldTempsAndConstsFn(allocator, f);
    }
    mono_mod.functions = funcs;
}
