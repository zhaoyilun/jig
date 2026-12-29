//! TIR-level sound loop optimization pass (P1 + P3):
//! 1. Induction-variable overflow elimination: inside a counted loop `while (iv < limit)`
//!    (before `iv` is modified), `iv + 1` cannot overflow for any integer width.
//! 2. Direct static bounds-check elimination: `arr[iv]` when `0 <= iv < limit <= arr.len`,
//!    and `slice[iv]` when `limit` is `slice.len` and `slice` is loop-invariant.
//! 3. Sound TIR loop versioning (bounds-check hoisting): for straight-line inner loops
//!    indexing immutable slices with `0 <= iv < limit`, emits a pre-loop guard
//!    `limit <= slice.len` jumping to a cloned fast loop with `bounds_hoisted = true`,
//!    falling back to the original checked loop when `limit > slice.len` so exact panic
//!    semantics are preserved 100%.
//! 4. Intra-block single-use temp forwarding: folds `tmp = rv; dst = use(tmp);` into `dst = rv;`.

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

fn propagateConstsInBlocks(allocator: std.mem.Allocator, f: *tir.TirFn, pool: *const types.TypePool) !void {
    const new_blocks = try allocator.dupe(tir.BasicBlock, f.blocks);
    for (new_blocks) |*bb| {
        var const_map = std.AutoHashMap(tir.LocalId, tir.Operand).init(allocator);
        defer const_map.deinit();
        var out_stmts = std.ArrayList(tir.TirStmt).init(allocator);
        for (bb.stmts) |st| {
            switch (st) {
                .assign => |a| {
                    var new_src = a.src;
                    switch (new_src) {
                        .use => |op| new_src = .{ .use = substConstOp(&const_map, op) },
                        .unary => |u| new_src = .{ .unary = .{ .op = u.op, .operand = substConstOp(&const_map, u.operand), .ty = u.ty } },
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
    }
    f.blocks = new_blocks;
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
        try optimizeFn(allocator, f, pool);
        try propagateConstsInBlocks(allocator, f, pool);
        try foldTempsAndConstsFn(allocator, f);
    }
    mono_mod.functions = funcs;
}
