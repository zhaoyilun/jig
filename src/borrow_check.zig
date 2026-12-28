const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const tir = @import("tir.zig");
const tir_lower = @import("tir_lower.zig");
const types = @import("types.zig");

/// Resolves a place through `let b = a;` / `let b = a.f;` alias laundering chains.
fn resolvePlaceOrigin(
    allocator: std.mem.Allocator,
    place: tir.Place,
    origins: []const ?tir.Place,
) !tir.Place {
    var cur = place;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (cur.local >= origins.len) break;
        const orig = origins[cur.local] orelse break;
        if (cur.projections.len == 0) {
            cur = orig;
        } else if (orig.projections.len == 0) {
            cur = .{ .local = orig.local, .projections = cur.projections };
        } else {
            var merged = try allocator.alloc(tir.Projection, orig.projections.len + cur.projections.len);
            @memcpy(merged[0..orig.projections.len], orig.projections);
            @memcpy(merged[orig.projections.len..], cur.projections);
            cur = .{ .local = orig.local, .projections = merged };
        }
    }
    return cur;
}

fn operandPlace(op: tir.Operand) ?tir.Place {
    return switch (op) {
        .copy => |p| p,
        .move_sink => |p| p,
        else => null,
    };
}

fn rvalueTypeIsSecondClass(rv: tir.Rvalue, func: *const tir.TirFn, pool: *const types.TypePool) bool {
    return switch (rv) {
        .use => |op| switch (op) {
            .copy => |p| placeTypeIsSecondClass(p, func, pool),
            .move_sink => |p| placeTypeIsSecondClass(p, func, pool),
            else => false,
        },
        .subslice => |ss| pool.containsSecondClassRef(ss.ty) or (if (operandPlace(ss.base)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .aggregate_struct => |ag| pool.containsSecondClassRef(ag.ty),
        .aggregate_array => |ar| blk: {
            if (pool.containsSecondClassRef(ar.ty) or pool.containsSecondClassRef(ar.elem_ty)) break :blk true;
            for (ar.elems) |el| {
                if (operandPlace(el)) |p| if (placeTypeIsSecondClass(p, func, pool)) break :blk true;
            }
            break :blk false;
        },
        .aggregate_enum => |en| pool.containsSecondClassRef(en.ty) or (if (en.payload) |pl| (if (operandPlace(pl)) |p| placeTypeIsSecondClass(p, func, pool) else false) else false),
        .opt_some => |os| pool.containsSecondClassRef(os.opt_ty) or (if (operandPlace(os.val)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .opt_unwrap => |ou| pool.containsSecondClassRef(ou.inner_ty) or (if (operandPlace(ou.opt)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .err_ok => |eo| pool.containsSecondClassRef(eo.err_union_ty) or (if (operandPlace(eo.val)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .err_unwrap_val => |eu| pool.containsSecondClassRef(eu.ok_ty) or (if (operandPlace(eu.union_val)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .enum_payload => |ep| pool.containsSecondClassRef(ep.payload_ty) or (if (operandPlace(ep.val)) |p| placeTypeIsSecondClass(p, func, pool) else false),
        .unary, .binary, .cast, .bit_builtin, .slice_len, .opt_is_some, .err_is_ok, .err_unwrap_tag, .err_wrap_tag, .enum_tag,
        .addr_of, .ptr_deref, .ptr_arith, .ptr_cast, .int_from_ptr, .ptr_from_int, .slice_ptr => false,
        .slice_from_raw_parts, .bit_cast => true,
        .fn_addr => false,
    };
}

fn placeTypeIsSecondClass(place: tir.Place, func: *const tir.TirFn, pool: *const types.TypePool) bool {
    if (place.projections.len > 0) {
        const last = place.projections[place.projections.len - 1];
        return switch (last) {
            .field => |f| pool.containsSecondClassRef(f.ty),
            .index => |ix| pool.containsSecondClassRef(ix.elem_ty),
            .deref_inout => |dt| pool.containsSecondClassRef(dt),
        };
    }
    if (place.local < func.locals.len) {
        return pool.containsSecondClassRef(func.locals[place.local].ty);
    }
    return false;
}

fn operandReadsLocal(op: tir.Operand, target: tir.LocalId) bool {
    return switch (op) {
        .copy => |p| placeReadsLocal(p, target),
        .move_sink => |p| placeReadsLocal(p, target),
        else => false,
    };
}

fn placeReadsLocal(p: tir.Place, target: tir.LocalId) bool {
    if (p.local == target) return true;
    for (p.projections) |proj| {
        if (proj == .index and proj.index.idx_local == target) return true;
    }
    return false;
}

fn rvalueReadsLocal(rv: tir.Rvalue, target: tir.LocalId) bool {
    return switch (rv) {
        .use => |op| operandReadsLocal(op, target),
        .unary => |u| operandReadsLocal(u.operand, target),
        .binary => |b| operandReadsLocal(b.left, target) or operandReadsLocal(b.right, target),
        .cast => |c| operandReadsLocal(c.operand, target),
        .bit_builtin => |bb| operandReadsLocal(bb.operand, target),
        .slice_len => |p| placeReadsLocal(p, target),
        .subslice => |ss| operandReadsLocal(ss.base, target) or operandReadsLocal(ss.start, target) or operandReadsLocal(ss.end, target),
        .aggregate_struct => |ag| blk: {
            for (ag.fields) |fl| if (operandReadsLocal(fl, target)) break :blk true;
            break :blk false;
        },
        .aggregate_array => |ar| blk: {
            for (ar.elems) |el| if (operandReadsLocal(el, target)) break :blk true;
            break :blk false;
        },
        .aggregate_enum => |en| if (en.payload) |pl| operandReadsLocal(pl, target) else false,
        .opt_some => |os| operandReadsLocal(os.val, target),
        .opt_is_some => |op| operandReadsLocal(op, target),
        .opt_unwrap => |ou| operandReadsLocal(ou.opt, target),
        .err_ok => |eo| operandReadsLocal(eo.val, target),
        .err_is_ok => |op| operandReadsLocal(op, target),
        .err_unwrap_val => |eu| operandReadsLocal(eu.union_val, target),
        .err_unwrap_tag => |op| operandReadsLocal(op, target),
        .err_wrap_tag => |ew| operandReadsLocal(ew.tag_op, target),
        .enum_tag => |op| operandReadsLocal(op, target),
        .enum_payload => |ep| operandReadsLocal(ep.val, target),
        .addr_of => |ao| placeReadsLocal(ao.place, target),
        .ptr_deref => |pd| operandReadsLocal(pd.ptr, target),
        .ptr_arith => |pa| operandReadsLocal(pa.ptr, target) or operandReadsLocal(pa.offset, target),
        .ptr_cast => |pc| operandReadsLocal(pc.val, target),
        .int_from_ptr => |ip| operandReadsLocal(ip.val, target),
        .ptr_from_int => |pi| operandReadsLocal(pi.val, target),
        .slice_from_raw_parts => |sf| operandReadsLocal(sf.ptr, target) or operandReadsLocal(sf.len, target),
        .bit_cast => |bc| operandReadsLocal(bc.operand, target),
        .fn_addr => false,
        .slice_ptr => |sp| operandReadsLocal(sp.slice, target),
    };
}

fn stmtReadsLocal(st: tir.TirStmt, target: tir.LocalId) bool {
    return switch (st) {
        .assign => |a| blk: {
            if (rvalueReadsLocal(a.src, target)) break :blk true;
            for (a.dst.projections) |proj| {
                if (proj == .index and proj.index.idx_local == target) break :blk true;
            }
            if (a.dst.projections.len > 0 and a.dst.local == target) break :blk true;
            break :blk false;
        },
        .assert_stmt => |as| operandReadsLocal(as.cond, target),
        .ptr_store => |ps| operandReadsLocal(ps.ptr, target) or operandReadsLocal(ps.val, target),
        .asm_stmt => false,
    };
}

fn termReadsLocal(term: tir.Terminator, target: tir.LocalId) bool {
    return switch (term) {
        .goto, .unreachable_term => false,
        .branch => |br| operandReadsLocal(br.cond, target),
        .switch_int => |sw| operandReadsLocal(sw.discr, target),
        .call => |c| blk: {
            for (c.args) |a| if (operandReadsLocal(a, target)) break :blk true;
            break :blk false;
        },
        .ret => |r| if (r.value) |v| operandReadsLocal(v, target) else false,
    };
}

fn isLocalLiveFrom(
    allocator: std.mem.Allocator,
    func: *const tir.TirFn,
    start_bb: tir.BlockId,
    start_stmt_idx: usize,
    target: tir.LocalId,
) !bool {
    if (start_bb >= func.blocks.len) return false;
    var visited = try allocator.alloc(bool, func.blocks.len);
    defer allocator.free(visited);
    @memset(visited, false);
    var queue = std.ArrayList(tir.BlockId).init(allocator);
    defer queue.deinit();

    // Check remaining statements in start_bb first.
    const sb = func.blocks[start_bb];
    if (start_stmt_idx < sb.stmts.len) {
        for (sb.stmts[start_stmt_idx..]) |st| {
            if (stmtReadsLocal(st, target)) return true;
            // If target is completely overwritten before being read, it's dead on this path.
            if (st == .assign and st.assign.dst.projections.len == 0 and st.assign.dst.local == target) return false;
        }
    }
    if (termReadsLocal(sb.terminator, target)) return true;
    visited[start_bb] = true;
    switch (sb.terminator) {
        .goto => |nx| try queue.append(nx),
        .branch => |br| {
            try queue.append(br.then_bb);
            try queue.append(br.else_bb);
        },
        .switch_int => |sw| {
            for (sw.targets) |t| try queue.append(t.target_bb);
            try queue.append(sw.otherwise_bb);
        },
        .call => |c| {
            try queue.append(c.next_bb);
            if (c.unwind_err_bb) |ub| try queue.append(ub);
        },
        .ret, .unreachable_term => {},
    }

    while (queue.items.len > 0) {
        const b_id = queue.orderedRemove(0);
        if (b_id >= func.blocks.len or visited[b_id]) continue;
        visited[b_id] = true;
        const bb = func.blocks[b_id];
        var killed = false;
        for (bb.stmts) |st| {
            if (stmtReadsLocal(st, target)) return true;
            if (st == .assign and st.assign.dst.projections.len == 0 and st.assign.dst.local == target) {
                killed = true;
                break;
            }
        }
        if (killed) continue;
        if (termReadsLocal(bb.terminator, target)) return true;
        switch (bb.terminator) {
            .goto => |nx| try queue.append(nx),
            .branch => |br| {
                try queue.append(br.then_bb);
                try queue.append(br.else_bb);
            },
            .switch_int => |sw| {
                for (sw.targets) |t| try queue.append(t.target_bb);
                try queue.append(sw.otherwise_bb);
            },
            .call => |c| {
                try queue.append(c.next_bb);
                if (c.unwind_err_bb) |ub| try queue.append(ub);
            },
            .ret, .unreachable_term => {},
        }
    }
    return false;
}

pub fn checkFunction(
    allocator: std.mem.Allocator,
    func: *const tir.TirFn,
    origins: []const ?tir.Place,
    pool: *const types.TypePool,
    diags: *diag.DiagList,
) !void {
    // Rule 1: Second-class references cannot escape via function return type (unless `@borrows(param)` is declared).
    if (pool.containsSecondClassRef(func.ret_ty) and func.borrows_param == null) {
        try diags.add(
            "borrow_check",
            "E_REF_ESCAPE_RETURN",
            func.span,
            "second-class reference (slice or struct containing a slice) cannot escape via return value",
            &.{},
            "return an owned value, an error code, or a Handle(T) into a caller-owned Arena(T)",
        );
    }

    // Rule 2 (param/local Arena check): Arena(T) element cannot contain second-class refs.
    for (func.locals) |loc| {
        const node = pool.get(loc.ty);
        if (node == .arena) {
            if (pool.containsSecondClassRef(node.arena.elem)) {
                try diags.add(
                    "borrow_check",
                    "E_REF_ESCAPE_FIELD",
                    loc.span,
                    "Arena(T) element type cannot contain a second-class reference (slice)",
                    &.{},
                    "store owned values or Handle(T) indices instead of slices inside Arena elements",
                );
            }
        }
    }

    // Rule 2 (field write check) & Rule 3 (call borrow conflict check).
    for (func.blocks) |bb| {
        for (bb.stmts) |st| {
            if (st == .assign) {
                const a = st.assign;
                if (a.dst.projections.len > 0 and a.dst.local < func.locals.len) {
                    const base_loc = func.locals[a.dst.local];
                    const is_inout_base = (base_loc.pass_mode == .inout);
                    if (is_inout_base and rvalueTypeIsSecondClass(a.src, func, pool)) {
                        try diags.add(
                            "borrow_check",
                            "E_REF_ESCAPE_FIELD",
                            a.span,
                            "cannot store a second-class reference into a field of an `inout` parameter",
                            &.{},
                            "copy data into caller-owned storage or pass a Handle(T) instead",
                        );
                    }
                }
            }
        }

        if (bb.terminator == .call) {
            const c = bb.terminator.call;
            if (c.args.len >= 2) {
                var arg_places = try allocator.alloc(?tir.Place, c.args.len);
                var param_modes = try allocator.alloc(ast.PassMode, c.args.len);
                var param_types = try allocator.alloc(types.TypeId, c.args.len);

                for (c.args, 0..) |arg, i| {
                    if (operandPlace(arg)) |p| {
                        arg_places[i] = try resolvePlaceOrigin(allocator, p, origins);
                    } else {
                        arg_places[i] = null;
                    }
                    param_modes[i] = if (i < c.param_modes.len) c.param_modes[i] else .value;
                    param_types[i] = if (operandPlace(arg)) |p| blk: {
                        if (p.projections.len > 0) {
                            const last = p.projections[p.projections.len - 1];
                            break :blk switch (last) {
                                .field => |f| f.ty,
                                .index => |ix| ix.elem_ty,
                                .deref_inout => |dt| dt,
                            };
                        }
                        break :blk if (p.local < func.locals.len) func.locals[p.local].ty else types.i64_ty;
                    } else types.i64_ty;
                }

                if (tir.findCallBorrowConflict(param_modes, param_types, arg_places, pool)) |conflict| {
                    const p_a = arg_places[conflict.arg_a].?;
                    const name_a = if (p_a.local < func.locals.len) func.locals[p_a.local].name else "<arg>";
                    const chain = try allocator.alloc(diag.ConflictNode, 2);
                    chain[0] = .{ .decl_id = name_a, .reason = "first_borrow", .span = c.span };
                    chain[1] = .{ .decl_id = name_a, .reason = "conflicting_borrow", .span = c.span };
                    const msg = switch (conflict.overlap) {
                        .may_overlap_index => "call passes potentially overlapping dynamic array/slice elements with an exclusive borrow",
                        else => "call passes overlapping or aliased arguments where at least one is `inout` or `sink`",
                    };
                    try diags.add(
                        "borrow_check",
                        "E_MUT_ALIAS",
                        c.span,
                        msg,
                        chain,
                        "pass disjoint struct fields (e.g. ctx.rx, ctx.tx) or separate local variables",
                    );
                }
            }
        }
    }

    // Rule 3b (T37.1 / S52): `@borrows(param)` view-slice invalidation check.
    // Track locals whose value borrows from a container local `v`; mutating or sinking `v`
    // while any derived borrowed view is still live emits `E_MUT_ALIAS`.
    if (func.locals.len > 0 and func.blocks.len > 0) {
        const num_loc = func.locals.len;
        const borrowed_from = try allocator.alloc(?tir.LocalId, num_loc);
        defer allocator.free(borrowed_from);
        @memset(borrowed_from, null);
        const borrow_start_bb = try allocator.alloc(?tir.BlockId, num_loc);
        defer allocator.free(borrow_start_bb);
        @memset(borrow_start_bb, null);

        // Pass 1: collect `@borrows` call outputs (for second-class ref results) and copy/unwrap propagation.
        var changed_b = true;
        var iter_b: usize = 0;
        while (changed_b and iter_b < 8) : (iter_b += 1) {
            changed_b = false;
            for (func.blocks) |bb| {
                for (bb.stmts) |st| {
                    if (st == .assign and st.assign.dst.projections.len == 0 and st.assign.dst.local < num_loc) {
                        const dst_l = st.assign.dst.local;
                        if (!pool.containsSecondClassRef(func.locals[dst_l].ty)) continue;
                        const src_l: ?tir.LocalId = switch (st.assign.src) {
                            .use => |op| if (operandPlace(op)) |p| p.local else null,
                            .subslice => |ss| if (operandPlace(ss.base)) |p| p.local else null,
                            .err_unwrap_val => |eu| if (operandPlace(eu.union_val)) |p| p.local else null,
                            .opt_unwrap => |ou| if (operandPlace(ou.opt)) |p| p.local else null,
                            else => null,
                        };
                        if (src_l) |sl| {
                            if (sl < num_loc) {
                                if (borrowed_from[sl]) |root_v| {
                                    if (borrowed_from[dst_l] == null) {
                                        borrowed_from[dst_l] = root_v;
                                        borrow_start_bb[dst_l] = bb.id;
                                        changed_b = true;
                                    }
                                }
                            }
                        }
                    }
                }
                if (bb.terminator == .call) {
                    const c = bb.terminator.call;
                    if (c.borrows_arg_idx) |b_idx| {
                        if (c.dst) |dp| {
                            if (dp.local < num_loc and b_idx < c.args.len and pool.containsSecondClassRef(func.locals[dp.local].ty)) {
                                if (operandPlace(c.args[b_idx])) |sp| {
                                    const orig = try resolvePlaceOrigin(allocator, sp, origins);
                                    if (orig.local < num_loc and borrowed_from[dp.local] == null) {
                                        borrowed_from[dp.local] = orig.local;
                                        borrow_start_bb[dp.local] = c.next_bb;
                                        changed_b = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Pass 2: for each active borrowed view, walk blocks reachable from its definition block
        // and reject any mutating/sinking call or assignment to its owner while the view is still live.
        for (borrowed_from, 0..) |maybe_src, view_l| {
            const src_v = maybe_src orelse continue;
            const def_bb = borrow_start_bb[view_l] orelse continue;
            if (def_bb >= func.blocks.len) continue;
            var vis_b = try allocator.alloc(bool, func.blocks.len);
            defer allocator.free(vis_b);
            @memset(vis_b, false);
            var q_b = std.ArrayList(tir.BlockId).init(allocator);
            defer q_b.deinit();
            try q_b.append(def_bb);
            var reported_view = false;

            while (q_b.items.len > 0 and !reported_view) {
                const bid = q_b.orderedRemove(0);
                if (bid >= func.blocks.len or vis_b[bid]) continue;
                vis_b[bid] = true;
                const bb = func.blocks[bid];

                for (bb.stmts, 0..) |st, si| {
                    if (st == .assign and st.assign.dst.local < num_loc) {
                        const target_v = (try resolvePlaceOrigin(allocator, st.assign.dst, origins)).local;
                        if (src_v == target_v and view_l != target_v) {
                            if (try isLocalLiveFrom(allocator, func, bb.id, si + 1, @intCast(view_l))) {
                                const vname = if (target_v < num_loc) func.locals[target_v].name else "<container>";
                                const sname = if (view_l < num_loc) func.locals[view_l].name else "<view>";
                                const msg = try std.fmt.allocPrint(allocator, "cannot mutate `{s}` while borrowed view `{s}` is still live", .{ vname, sname });
                                try diags.add("borrow_check", "E_MUT_ALIAS", st.assign.span, msg, &.{}, "finish using the borrowed slice/view before mutating the container");
                                reported_view = true;
                                break;
                            }
                        }
                    }
                }
                if (reported_view) break;

                if (bb.terminator == .call) {
                    const c = bb.terminator.call;
                    for (c.args, 0..) |arg, ai| {
                        const mode: ast.PassMode = if (ai < c.param_modes.len) c.param_modes[ai] else .value;
                        const mutates = (mode == .inout or mode == .sink or arg == .move_sink);
                        if (!mutates) continue;
                        if (operandPlace(arg)) |ap| {
                            const target_v = (try resolvePlaceOrigin(allocator, ap, origins)).local;
                            if (src_v == target_v and (c.dst == null or c.dst.?.local != view_l)) {
                                if (try isLocalLiveFrom(allocator, func, c.next_bb, 0, @intCast(view_l))) {
                                    const vname = if (target_v < num_loc) func.locals[target_v].name else "<container>";
                                    const sname = if (view_l < num_loc) func.locals[view_l].name else "<view>";
                                    const msg = try std.fmt.allocPrint(allocator, "cannot pass `{s}` as `{s}` while borrowed view `{s}` is still live", .{ vname, @tagName(mode), sname });
                                    try diags.add("borrow_check", "E_MUT_ALIAS", c.span, msg, &.{}, "finish using the borrowed slice/view before mutating or consuming the container");
                                    reported_view = true;
                                    break;
                                }
                            }
                        }
                    }
                    if (!reported_view) {
                        try q_b.append(c.next_bb);
                        if (c.unwind_err_bb) |ub| try q_b.append(ub);
                    }
                } else switch (bb.terminator) {
                    .goto => |nx| try q_b.append(nx),
                    .branch => |br| {
                        try q_b.append(br.then_bb);
                        try q_b.append(br.else_bb);
                    },
                    .switch_int => |sw| {
                        for (sw.targets) |t| try q_b.append(t.target_bb);
                        try q_b.append(sw.otherwise_bb);
                    },
                    .call, .ret, .unreachable_term => {},
                }
            }
        }
    }

    // Rule 4: Linear `sink` ownership check across CFG.
    if (try tir.checkSinkLinearity(allocator, func)) |viol| {
        const name = if (viol.local < func.locals.len) func.locals[viol.local].name else "<local>";
        const err_code: []const u8 = if (viol.is_borrowed_param) "E_SINK_BORROWED_PARAM" else "E_USE_AFTER_SINK";
        const msg = if (viol.is_borrowed_param)
            try std.fmt.allocPrint(allocator, "cannot move/sink borrowed parameter '{s}' (must be declared `sink`)", .{name})
        else
            try std.fmt.allocPrint(allocator, "use of '{s}' after ownership was moved via `sink`", .{name});
        try diags.add(
            "borrow_check",
            err_code,
            viol.span,
            msg,
            &.{},
            "re-initialize the variable before using it again, or pass it with `in`/`inout` instead of `sink`",
        );
    }

    // Rule 5 (T34.1 / T37.1 / S51): Non-droppable `linear struct` values must be consumed on every exit path (CFG dataflow).
    var has_linear = false;
    for (func.locals) |ld| {
        if (pool.isLinear(ld.ty) and ld.kind != .temp and (ld.pass_mode != .in and ld.pass_mode != .inout)) {
            has_linear = true;
            break;
        }
    }
    if (has_linear and func.blocks.len > 0) {
        const num_locals = func.locals.len;
        const num_bbs = func.blocks.len;
        // Flat 2D array: in_state[bb * num_locals + loc] = may be unconsumed at entry of bb.
        const in_state = try allocator.alloc(bool, num_bbs * num_locals);
        defer allocator.free(in_state);
        @memset(in_state, false);
        const visited_bb = try allocator.alloc(bool, num_bbs);
        defer allocator.free(visited_bb);
        @memset(visited_bb, false);

        for (func.locals) |ld| {
            if (ld.kind == .param and ld.pass_mode == .sink and pool.isLinear(ld.ty) and ld.id < num_locals) {
                in_state[func.entry_bb * num_locals + ld.id] = true;
            }
        }
        visited_bb[func.entry_bb] = true;

        const cur = try allocator.alloc(bool, num_locals);
        defer allocator.free(cur);

        var changed = true;
        var rounds: usize = 0;
        while (changed and rounds < num_bbs * 4 + 16) : (rounds += 1) {
            changed = false;
            for (func.blocks) |bb| {
                if (!visited_bb[bb.id]) continue;
                @memcpy(cur, in_state[bb.id * num_locals .. (bb.id + 1) * num_locals]);

                for (bb.stmts) |st| {
                    if (st == .assign) {
                        const a = st.assign;
                        if (a.dst.projections.len == 0 and a.dst.local < num_locals and func.locals[a.dst.local].kind != .temp and pool.isLinear(func.locals[a.dst.local].ty)) {
                            cur[a.dst.local] = true;
                        }
                        switch (a.src) {
                            .use => |op| {
                                if (op == .move_sink and op.move_sink.local < num_locals) {
                                    cur[op.move_sink.local] = false;
                                } else if (op == .copy and op.copy.projections.len > 0 and op.copy.local < num_locals and func.locals[op.copy.local].kind == .param and func.locals[op.copy.local].pass_mode == .sink) {
                                    cur[op.copy.local] = false;
                                }
                            },
                            .err_ok => |eo| {
                                switch (eo.val) {
                                    .copy, .move_sink => |p| if (p.projections.len == 0 and p.local < num_locals) {
                                        cur[p.local] = false;
                                    },
                                    else => {},
                                }
                            },
                            .aggregate_struct => |sl| {
                                for (sl.fields) |fv| {
                                    switch (fv) {
                                        .copy, .move_sink => |p| if (p.projections.len == 0 and p.local < num_locals) {
                                            cur[p.local] = false;
                                        },
                                        else => {},
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                }

                const propagate = struct {
                    fn go(target_bb: tir.BlockId, state: []const bool, in_st: []bool, vis: []bool, nloc: usize, nbbs: usize) bool {
                        if (target_bb >= nbbs) return false;
                        var ch = false;
                        if (!vis[target_bb]) {
                            vis[target_bb] = true;
                            ch = true;
                        }
                        const off = target_bb * nloc;
                        for (0..nloc) |l| {
                            if (state[l] and !in_st[off + l]) {
                                in_st[off + l] = true;
                                ch = true;
                            }
                        }
                        return ch;
                    }
                }.go;

                switch (bb.terminator) {
                    .goto => |nx| {
                        if (propagate(nx, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                    },
                    .branch => |br| {
                        if (propagate(br.then_bb, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                        if (propagate(br.else_bb, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                    },
                    .switch_int => |sw| {
                        for (sw.targets) |t| {
                            if (propagate(t.target_bb, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                        }
                        if (propagate(sw.otherwise_bb, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                    },
                    .call => |c| {
                        for (c.args, 0..) |arg, ai| {
                            const is_sink_param = (ai < c.param_modes.len and c.param_modes[ai] == .sink);
                            if (arg == .move_sink and arg.move_sink.local < num_locals) {
                                cur[arg.move_sink.local] = false;
                            } else if (is_sink_param and arg == .copy and arg.copy.local < num_locals) {
                                cur[arg.copy.local] = false;
                            } else if (arg == .copy and arg.copy.projections.len > 0 and arg.copy.local < num_locals and func.locals[arg.copy.local].kind == .param and func.locals[arg.copy.local].pass_mode == .sink) {
                                cur[arg.copy.local] = false;
                            }
                        }
                        if (c.unwind_err_bb) |ub| {
                            if (propagate(ub, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                        }
                        if (c.dst) |dp| {
                            if (dp.projections.len == 0 and dp.local < num_locals and func.locals[dp.local].kind != .temp and pool.isLinear(func.locals[dp.local].ty)) {
                                cur[dp.local] = true;
                            }
                        }
                        if (propagate(c.next_bb, cur, in_state, visited_bb, num_locals, num_bbs)) changed = true;
                    },
                    .ret, .unreachable_term => {},
                }
            }
        }

        // Check every reachable `ret` terminator for unconsumed linear locals.
        const reported = try allocator.alloc(bool, num_locals);
        defer allocator.free(reported);
        @memset(reported, false);

        for (func.blocks) |bb| {
            if (!visited_bb[bb.id]) continue;
            if (bb.terminator != .ret) continue;
            @memcpy(cur, in_state[bb.id * num_locals .. (bb.id + 1) * num_locals]);
            for (bb.stmts) |st| {
                if (st == .assign) {
                    const a = st.assign;
                    if (a.dst.projections.len == 0 and a.dst.local < num_locals and func.locals[a.dst.local].kind != .temp and pool.isLinear(func.locals[a.dst.local].ty)) {
                        cur[a.dst.local] = true;
                    }
                    switch (a.src) {
                        .use => |op| {
                            if (op == .move_sink and op.move_sink.local < num_locals) {
                                cur[op.move_sink.local] = false;
                            } else if (op == .copy and op.copy.projections.len > 0 and op.copy.local < num_locals and func.locals[op.copy.local].kind == .param and func.locals[op.copy.local].pass_mode == .sink) {
                                cur[op.copy.local] = false;
                            }
                        },
                        .err_ok => |eo| {
                            switch (eo.val) {
                                .copy, .move_sink => |p| if (p.projections.len == 0 and p.local < num_locals) {
                                    cur[p.local] = false;
                                },
                                else => {},
                            }
                        },
                        .aggregate_struct => |sl| {
                            for (sl.fields) |fv| {
                                switch (fv) {
                                    .copy, .move_sink => |p| if (p.projections.len == 0 and p.local < num_locals) {
                                        cur[p.local] = false;
                                    },
                                    else => {},
                                }
                            }
                        },
                        else => {},
                    }
                }
            }
            if (bb.terminator.ret.value) |rv| {
                switch (rv) {
                    .move_sink => |p| if (p.local < num_locals) {
                        cur[p.local] = false;
                    },
                    .copy => |p| if (p.local < num_locals) {
                        cur[p.local] = false;
                    },
                    else => {},
                }
            }
            for (func.locals) |ld| {
                if (ld.id < num_locals and cur[ld.id] and !reported[ld.id]) {
                    reported[ld.id] = true;
                    const msg = try std.fmt.allocPrint(allocator, "linear value '{s}' may exit without being consumed (add `defer`/`errdefer` cleanup or pass to a `sink` consumer)", .{ld.name});
                    try diags.add(
                        "borrow_check",
                        "E_UNCONSUMED_LINEAR_VALUE",
                        bb.terminator.ret.span,
                        msg,
                        &.{},
                        "consume the linear value on all exit paths using a `sink` call or `defer`/`errdefer`",
                    );
                }
            }
        }
    }
}

pub fn checkModule(
    allocator: std.mem.Allocator,
    lowered: *const tir_lower.LoweredModule,
    pool: *const types.TypePool,
    diags: *diag.DiagList,
) !void {
    for (lowered.tir_mod.functions) |*func| {
        const empty_origins: []const ?tir.Place = &.{};
        const origins = lowered.fn_alias_origins.get(func.name) orelse empty_origins;
        try checkFunction(allocator, func, origins, pool, diags);
    }
}

test "borrow_check allows disjoint field inout and catches alias laundering, escapes, and sink reuse" {
    const parser = @import("parser.zig");
    const sema = @import("sema.zig");

    const runCase = struct {
        fn check(src: []const u8) !?[]const u8 {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var diags = diag.DiagList.init(alloc);
            var p = try parser.Parser.init(alloc, "bc_test.jig", src, &diags);
            const mod = try p.parseModule();
            var sem = sema.Sema.init(alloc, &mod, &diags, .{});
            try sem.analyze();
            const typed = sem.asTypedModule();
            const lm = try tir_lower.lowerModule(alloc, &typed);
            try checkModule(alloc, &lm, typed.pool, &diags);
            if (diags.items.items.len > 0) {
                return try std.testing.allocator.dupe(u8, diags.items.items[0].error_code);
            }
            return null;
        }
    }.check;

    // 1. Disjoint struct fields passed as inout are ALLOWED.
    const ok_disjoint =
        \\struct Ctx { rx: i64, tx: i64 }
        \\impl fn swap_pair(inout a: i64, inout b: i64) -> void caps(pure) {
        \\    let t: i64 = a;
        \\    a = b;
        \\    b = t;
        \\}
        \\impl fn use_disjoint(inout ctx: Ctx) -> void caps(pure) {
        \\    swap_pair(ctx.rx, ctx.tx);
        \\}
    ;
    try std.testing.expect((try runCase(ok_disjoint)) == null);

    // 2. Alias laundering `let b = a; swap_pair(a, b);` -> E_MUT_ALIAS.
    const bad_alias =
        \\impl fn swap_pair(inout a: i64, inout b: i64) -> void caps(pure) {
        \\    let t: i64 = a;
        \\    a = b;
        \\    b = t;
        \\}
        \\impl fn bad_launder(inout a: i64) -> void caps(pure) {
        \\    var b: i64 = a;
        \\    swap_pair(a, b);
        \\}
    ;
    const c_alias = (try runCase(bad_alias)).?;
    defer std.testing.allocator.free(c_alias);
    try std.testing.expectEqualStrings("E_MUT_ALIAS", c_alias);

    // 3. Branch sink double-use -> E_USE_AFTER_SINK.
    const bad_sink =
        \\impl fn consume(sink x: i64) -> void caps(pure) {
        \\    let _y: i64 = x;
        \\}
        \\impl fn bad_branch(cond: bool, v: i64) -> void caps(pure) {
        \\    var x: i64 = v;
        \\    if (cond) {
        \\        consume(x);
        \\    }
        \\    consume(x);
        \\}
    ;
    const c_sink = (try runCase(bad_sink)).?;
    defer std.testing.allocator.free(c_sink);
    try std.testing.expectEqualStrings("E_USE_AFTER_SINK", c_sink);

    // 4. Nested-struct slice return escape -> E_REF_ESCAPE_RETURN.
    const bad_ret =
        \\struct Inner { s: []i64 }
        \\struct Outer { inner: Inner }
        \\impl fn leak(o: Outer) -> Outer caps(pure) {
        \\    return o;
        \\}
    ;
    const c_ret = (try runCase(bad_ret)).?;
    defer std.testing.allocator.free(c_ret);
    try std.testing.expectEqualStrings("E_REF_ESCAPE_RETURN", c_ret);

    // 5. Optional containing a slice cannot escape via return -> E_REF_ESCAPE_RETURN.
    const bad_opt_ret =
        \\impl fn leak_opt(s: []i64) -> ?[]i64 caps(pure) {
        \\    return s;
        \\}
    ;
    const c_opt_ret = (try runCase(bad_opt_ret)).?;
    defer std.testing.allocator.free(c_opt_ret);
    try std.testing.expectEqualStrings("E_REF_ESCAPE_RETURN", c_opt_ret);

    // 6. Sink consumed in `catch` fallback and used again -> E_USE_AFTER_SINK.
    const bad_catch_sink =
        \\error E { Fail }
        \\impl fn fallible() -> E!i64 caps(pure) { return error.Fail; }
        \\impl fn consume(sink x: i64) -> void caps(pure) { let _y: i64 = x; }
        \\impl fn bad_cs(v: i64) -> void caps(pure) {
        \\    var x: i64 = v;
        \\    let _r: i64 = fallible() catch {
        \\        consume(x);
        \\        0;
        \\    };
        \\    consume(x);
        \\}
    ;
    const c_cs = (try runCase(bad_catch_sink)).?;
    defer std.testing.allocator.free(c_cs);
    try std.testing.expectEqualStrings("E_USE_AFTER_SINK", c_cs);
}


fn typeContainsRawPtr(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .raw_ptr => true,
        .slice => |sl| typeContainsRawPtr(sl.elem, pool),
        .array => |ar| typeContainsRawPtr(ar.elem, pool),
        .optional => |opt| typeContainsRawPtr(opt.inner, pool),
        .struct_type => |st| blk: {
            for (st.fields) |fl| {
                if (typeContainsRawPtr(fl.ty, pool)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// Returns true iff `loc` (a function parameter) is proven non-aliasing by Jig's
/// borrow checker so the C11 backend may emit C99 `restrict` on its pointer parameter.
/// Strictly returns false for any function containing `unsafe` blocks or any raw-pointer type.
pub fn isParamProvablyDisjoint(
    func: *const tir.TirFn,
    loc: tir.LocalDecl,
    pool: *const types.TypePool,
) bool {
    if (func.has_unsafe) return false;
    if (loc.kind != .param) return false;
    if (typeContainsRawPtr(loc.ty, pool)) return false;

    // Exclusive `inout` parameters are proven non-aliasing with all other borrows by borrow_check.
    if (loc.pass_mode == .inout) return true;

    // Mutable `[]T` slice buffers are exclusive borrows proven disjoint by borrow_check.
    switch (pool.get(loc.ty)) {
        .slice => |sl| {
            if (!sl.is_const) return true;
            // A read-only `[]const T` slice is guaranteed disjoint from exclusive mutable
            // parameters when it is the sole `[]const T` slice parameter and the function
            // also takes an exclusive (`inout` or mutable `[]T`) parameter.
            var has_exclusive = false;
            var const_slice_count: usize = 0;
            for (func.locals) |other| {
                if (other.kind != .param) continue;
                if (typeContainsRawPtr(other.ty, pool)) return false;
                if (other.pass_mode == .inout) {
                    has_exclusive = true;
                } else switch (pool.get(other.ty)) {
                    .slice => |osl| {
                        if (!osl.is_const) has_exclusive = true else const_slice_count += 1;
                    },
                    else => {},
                }
            }
            return has_exclusive and const_slice_count == 1;
        },
        else => return false,
    }
}

test "T43.2 isParamProvablyDisjoint: safe inout & mut slice yes, unsafe/raw_ptr no" {
    var pool = try types.TypePool.init(std.testing.allocator);
    defer pool.deinit();
    const mut_slice_u8 = try pool.internSlice(types.u8_ty, false);
    const const_slice_u8 = try pool.internSlice(types.u8_ty, true);
    const raw_u8 = try pool.internRawPtr(.single, false, types.u8_ty);

    const sp = diag.Span{};
    const locals = [_]tir.LocalDecl{
        .{ .id = 0, .name = "_ret", .ty = types.void_ty, .is_mutable = true, .kind = .return_slot, .span = sp },
        .{ .id = 1, .name = "acc", .ty = types.i64_ty, .is_mutable = true, .pass_mode = .inout, .kind = .param, .span = sp },
        .{ .id = 2, .name = "dst", .ty = mut_slice_u8, .is_mutable = true, .pass_mode = .value, .kind = .param, .span = sp },
        .{ .id = 3, .name = "src", .ty = const_slice_u8, .is_mutable = false, .pass_mode = .value, .kind = .param, .span = sp },
    };
    const safe_fn = tir.TirFn{
        .name = "safe_copy",
        .is_pub = true,
        .locals = &locals,
        .param_count = 3,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .has_unsafe = false,
        .blocks = &.{},
        .span = sp,
    };
    try std.testing.expect(isParamProvablyDisjoint(&safe_fn, locals[1], &pool));
    try std.testing.expect(isParamProvablyDisjoint(&safe_fn, locals[2], &pool));
    try std.testing.expect(isParamProvablyDisjoint(&safe_fn, locals[3], &pool));

    var unsafe_fn = safe_fn;
    unsafe_fn.has_unsafe = true;
    try std.testing.expect(!isParamProvablyDisjoint(&unsafe_fn, locals[1], &pool));
    try std.testing.expect(!isParamProvablyDisjoint(&unsafe_fn, locals[2], &pool));

    const raw_locals = [_]tir.LocalDecl{
        .{ .id = 0, .name = "_ret", .ty = types.void_ty, .is_mutable = true, .kind = .return_slot, .span = sp },
        .{ .id = 1, .name = "p", .ty = raw_u8, .is_mutable = true, .pass_mode = .inout, .kind = .param, .span = sp },
    };
    var raw_fn = safe_fn;
    raw_fn.locals = &raw_locals;
    raw_fn.param_count = 1;
    try std.testing.expect(!isParamProvablyDisjoint(&raw_fn, raw_locals[1], &pool));
}
