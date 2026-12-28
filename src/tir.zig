const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");

pub const LocalId = u32;
pub const BlockId = u32;

pub const LocalKind = enum {
    return_slot,
    param,
    user_let,
    user_var,
    temp,
};

pub const LocalDecl = struct {
    id: LocalId,
    name: []const u8,
    ty: types.TypeId,
    is_mutable: bool,
    pass_mode: ast.PassMode = .value,
    kind: LocalKind,
    span: diag.Span,
};

pub const FieldProj = struct {
    index: u32,
    name: []const u8,
    ty: types.TypeId,
};

pub const OptLevel = enum {
    debug,
    safe,
    proven,

    pub fn asStr(self: OptLevel) []const u8 {
        return switch (self) {
            .debug => "debug",
            .safe => "safe",
            .proven => "proven",
        };
    }

    pub fn fromStr(str: []const u8) ?OptLevel {
        if (std.mem.eql(u8, str, "debug")) return .debug;
        if (std.mem.eql(u8, str, "safe")) return .safe;
        if (std.mem.eql(u8, str, "proven")) return .proven;
        return null;
    }
};

pub const CodegenStats = struct {
    elided_bounds_checks: usize = 0,
    elided_overflow_checks: usize = 0,
    elided_div_checks: usize = 0,
    retained_checks: usize = 0,
    proved_restrict_params: usize = 0,
    total_units: usize = 0,
    recompiled_units: usize = 0,
    cache_hits: usize = 0,
    link_ms: f64 = 0.0,
};

pub const IndexProj = struct {
    idx_local: LocalId,
    elem_ty: types.TypeId,
    span: diag.Span = .{},
    bounds_hoisted: bool = false,
};

pub const Projection = union(enum) {
    field: FieldProj,
    index: IndexProj,
    deref_inout: types.TypeId,
};

pub const Place = struct {
    local: LocalId,
    projections: []const Projection = &.{},
};

pub const OverlapKind = enum {
    disjoint,
    exact_or_prefix,
    may_overlap_index,
};

/// Classifies whether two memory places can alias.
/// Disjoint struct fields (e.g. `ctx.rx` vs `ctx.tx`) return `.disjoint`,
/// while dynamic index projections return `.may_overlap_index`.
pub fn classifyPlaceOverlap(a: Place, b: Place) OverlapKind {
    if (a.local != b.local) return .disjoint;

    const min_len = @min(a.projections.len, b.projections.len);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        const pa = a.projections[i];
        const pb = b.projections[i];
        switch (pa) {
            .field => |fa| switch (pb) {
                .field => |fb| {
                    if (fa.index != fb.index or !std.mem.eql(u8, fa.name, fb.name)) {
                        return .disjoint;
                    }
                },
                .index, .deref_inout => return .may_overlap_index,
            },
            .deref_inout => switch (pb) {
                .deref_inout => continue,
                .field, .index => return .may_overlap_index,
            },
            .index => return .may_overlap_index,
        }
    }

    return .exact_or_prefix;
}

pub const BorrowConflict = struct {
    arg_a: usize,
    arg_b: usize,
    overlap: OverlapKind,
};

/// Checks call arguments for mutable/exclusive borrowing conflicts under
/// disjoint field projection rules.
pub fn findCallBorrowConflict(
    param_modes: []const ast.PassMode,
    param_types: []const types.TypeId,
    arg_places: []const ?Place,
    pool: *const types.TypePool,
) ?BorrowConflict {
    const n = @min(param_modes.len, @min(param_types.len, arg_places.len));
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const p_i = arg_places[i] orelse continue;
        const m_i = param_modes[i];
        const borrows_i = (m_i == .inout or m_i == .in or m_i == .sink or pool.containsSecondClassRef(param_types[i]));
        if (!borrows_i) continue;
        const mut_slice_i = switch (pool.get(param_types[i])) {
            .slice => |sl| !sl.is_const,
            else => false,
        };
        const excl_i = (m_i == .inout or m_i == .sink or mut_slice_i);

        var j: usize = i + 1;
        while (j < n) : (j += 1) {
            const p_j = arg_places[j] orelse continue;
            const m_j = param_modes[j];
            const borrows_j = (m_j == .inout or m_j == .in or m_j == .sink or pool.containsSecondClassRef(param_types[j]));
            if (!borrows_j) continue;
            const mut_slice_j = switch (pool.get(param_types[j])) {
                .slice => |sl| !sl.is_const,
                else => false,
            };
            const excl_j = (m_j == .inout or m_j == .sink or mut_slice_j);

            if (!excl_i and !excl_j) continue;

            const ov = classifyPlaceOverlap(p_i, p_j);
            if (ov != .disjoint) {
                return .{ .arg_a = i, .arg_b = j, .overlap = ov };
            }
        }
    }
    return null;
}

pub const Operand = union(enum) {
    copy: Place,
    move_sink: Place,
    const_int: struct { value: i128, ty: types.TypeId },
    const_bool: bool,
    const_str: []const u8,
    const_bytes: []const u8,
    const_float: struct { raw: []const u8, bits: u8 = 64 },
    error_val: struct { tag: []const u8, ty: types.TypeId },
    null_val: types.TypeId,
};

pub const Rvalue = union(enum) {
    use: Operand,
    unary: struct { op: ast.UnOp, operand: Operand, ty: types.TypeId },
    binary: struct { op: ast.BinOp, left: Operand, right: Operand, ty: types.TypeId, span: diag.Span = .{}, overflow_proved_local: bool = false },
    cast: struct { operand: Operand, target_ty: types.TypeId },
    slice_len: Place,
    subslice: struct { base: Operand, start: Operand, end: Operand, ty: types.TypeId },
    aggregate_struct: struct { ty: types.TypeId, fields: []const Operand },
    aggregate_array: struct { ty: types.TypeId, elem_ty: types.TypeId, elems: []const Operand, repeat_count: ?usize = null },
    aggregate_enum: struct { ty: types.TypeId, variant_idx: u32, payload: ?Operand },
    opt_some: struct { val: Operand, opt_ty: types.TypeId },
    opt_is_some: Operand,
    opt_unwrap: struct { opt: Operand, inner_ty: types.TypeId },
    err_ok: struct { val: Operand, err_union_ty: types.TypeId },
    err_is_ok: Operand,
    err_unwrap_val: struct { union_val: Operand, ok_ty: types.TypeId },
    err_unwrap_tag: Operand,
    err_wrap_tag: struct { tag_op: Operand, err_union_ty: types.TypeId },
    enum_tag: Operand,
    enum_payload: struct { val: Operand, variant_idx: u32, payload_ty: types.TypeId },
    bit_builtin: struct { kind: ast.BitBuiltinKind, operand: Operand, op_ty: types.TypeId, ret_ty: types.TypeId },
    addr_of: struct { place: Place, ptr_ty: types.TypeId },
    ptr_deref: struct { ptr: Operand, elem_ty: types.TypeId, is_volatile: bool = false },
    ptr_arith: struct { ptr: Operand, offset: Operand, is_sub: bool, elem_ty: types.TypeId, ptr_ty: types.TypeId },
    ptr_cast: struct { val: Operand, target_ty: types.TypeId },
    int_from_ptr: struct { val: Operand },
    ptr_from_int: struct { val: Operand, target_ty: types.TypeId },
    slice_from_raw_parts: struct { ptr: Operand, len: Operand, slice_ty: types.TypeId },
    slice_ptr: struct { slice: Operand, ptr_ty: types.TypeId },
    bit_cast: struct { operand: Operand, src_ty: types.TypeId, target_ty: types.TypeId },
    fn_addr: []const u8,
};

pub const TirStmt = union(enum) {
    assign: struct { dst: Place, src: Rvalue, span: diag.Span },
    assert_stmt: struct { cond: Operand, span: diag.Span },
    ptr_store: struct { ptr: Operand, val: Operand, elem_ty: types.TypeId, is_volatile: bool = false, span: diag.Span },
    asm_stmt: struct { is_volatile: bool, template: []const u8, outputs: []const u8, inputs: []const u8, clobbers: []const u8, span: diag.Span },
};

pub const SwitchTarget = struct {
    value: i128,
    target_bb: BlockId,
};

pub const Terminator = union(enum) {
    goto: BlockId,
    branch: struct {
        cond: Operand,
        then_bb: BlockId,
        else_bb: BlockId,
        span: diag.Span,
    },
    switch_int: struct {
        discr: Operand,
        targets: []const SwitchTarget,
        otherwise_bb: BlockId,
        span: diag.Span,
    },
    call: struct {
        dst: ?Place,
        callee_module: ?[]const u8 = null,
        callee_name: []const u8,
        type_args: []const types.TypeId = &.{},
        param_modes: []const ast.PassMode = &.{},
        args: []const Operand,
        borrows_arg_idx: ?u32 = null,
        next_bb: BlockId,
        unwind_err_bb: ?BlockId = null,
        span: diag.Span,
    },
    ret: struct {
        value: ?Operand,
        span: diag.Span,
    },
    unreachable_term: diag.Span,
};

pub const BasicBlock = struct {
    id: BlockId,
    stmts: []const TirStmt,
    terminator: Terminator,
};

pub const LoopInfo = struct {
    header_bb: BlockId,
    body_bbs: []const BlockId,
    exit_bb: BlockId,
    modifies_locals: []const LocalId,
};

pub const TirFn = struct {
    name: []const u8,
    is_pub: bool,
    locals: []const LocalDecl,
    param_count: u32,
    ret_ty: types.TypeId,
    caps: types.CapSet,
    borrows_param: ?[]const u8 = null,
    has_unsafe: bool = false,
    entry_bb: BlockId = 0,
    blocks: []const BasicBlock,
    loops: []const LoopInfo = &.{},
    span: diag.Span,
};

pub const TirModule = struct {
    module_id: []const u8,
    source_file: []const u8,
    functions: []const TirFn,
};

/// Collects every local ID potentially written inside `body_bbs`, including
/// direct assignments, call destinations, and `inout` call arguments.
pub fn computeLoopModifies(
    allocator: std.mem.Allocator,
    blocks: []const BasicBlock,
    body_bbs: []const BlockId,
) ![]const LocalId {
    var seen = std.AutoHashMap(LocalId, void).init(allocator);
    defer seen.deinit();

    for (body_bbs) |bb_id| {
        if (bb_id >= blocks.len) continue;
        const bb = blocks[bb_id];
        for (bb.stmts) |st| {
            if (st == .assign) {
                try seen.put(st.assign.dst.local, {});
            }
        }
        if (bb.terminator == .call) {
            const c = bb.terminator.call;
            if (c.dst) |dst| {
                try seen.put(dst.local, {});
            }
            const m_len = @min(c.param_modes.len, c.args.len);
            var i: usize = 0;
            while (i < m_len) : (i += 1) {
                if (c.param_modes[i] == .inout) {
                    switch (c.args[i]) {
                        .copy => |p| try seen.put(p.local, {}),
                        .move_sink => |p| try seen.put(p.local, {}),
                        else => {},
                    }
                }
            }
        }
    }

    var out = std.ArrayList(LocalId).init(allocator);
    var it = seen.keyIterator();
    while (it.next()) |kp| {
        try out.append(kp.*);
    }
    const slice = try out.toOwnedSlice();
    std.mem.sort(LocalId, slice, {}, std.sort.asc(LocalId));
    return slice;
}

pub const SinkViolation = struct {
    local: LocalId,
    block: BlockId,
    span: diag.Span,
    is_borrowed_param: bool = false,
};

fn checkOperandUse(
    op: Operand,
    moved: []bool,
    block_id: BlockId,
    span: diag.Span,
) ?SinkViolation {
    switch (op) {
        .copy => |p| {
            if (p.local < moved.len and moved[p.local]) {
                return .{ .local = p.local, .block = block_id, .span = span };
            }
        },
        .move_sink => |p| {
            if (p.local < moved.len) {
                if (moved[p.local]) {
                    return .{ .local = p.local, .block = block_id, .span = span };
                }
                if (p.projections.len == 0) moved[p.local] = true;
            }
        },
        else => {},
    }
    return null;
}

fn checkRvalueUse(
    rv: Rvalue,
    moved: []bool,
    block_id: BlockId,
    span: diag.Span,
) ?SinkViolation {
    switch (rv) {
        .use => |op| return checkOperandUse(op, moved, block_id, span),
        .unary => |u| return checkOperandUse(u.operand, moved, block_id, span),
        .binary => |b| {
            if (checkOperandUse(b.left, moved, block_id, span)) |v| return v;
            return checkOperandUse(b.right, moved, block_id, span);
        },
        .cast => |c| return checkOperandUse(c.operand, moved, block_id, span),
        .bit_builtin => |bb| return checkOperandUse(bb.operand, moved, block_id, span),
        .slice_len => |p| {
            if (p.local < moved.len and moved[p.local]) {
                return .{ .local = p.local, .block = block_id, .span = span };
            }
        },
        .aggregate_struct => |ag| {
            for (ag.fields) |f| {
                if (checkOperandUse(f, moved, block_id, span)) |v| return v;
            }
        },
        .aggregate_array => |ar| {
            for (ar.elems) |el| {
                if (checkOperandUse(el, moved, block_id, span)) |v| return v;
            }
        },
        .aggregate_enum => |en| {
            if (en.payload) |pl| return checkOperandUse(pl, moved, block_id, span);
        },
        .subslice => |ss| {
            if (checkOperandUse(ss.base, moved, block_id, span)) |v| return v;
            if (checkOperandUse(ss.start, moved, block_id, span)) |v| return v;
            return checkOperandUse(ss.end, moved, block_id, span);
        },
        .opt_some => |os| return checkOperandUse(os.val, moved, block_id, span),
        .opt_is_some => |oi| return checkOperandUse(oi, moved, block_id, span),
        .opt_unwrap => |ou| return checkOperandUse(ou.opt, moved, block_id, span),
        .err_ok => |eo| return checkOperandUse(eo.val, moved, block_id, span),
        .err_is_ok => |ei| return checkOperandUse(ei, moved, block_id, span),
        .err_unwrap_val => |eu| return checkOperandUse(eu.union_val, moved, block_id, span),
        .err_unwrap_tag => |et| return checkOperandUse(et, moved, block_id, span),
        .err_wrap_tag => |ew| return checkOperandUse(ew.tag_op, moved, block_id, span),
        .enum_tag => |et| return checkOperandUse(et, moved, block_id, span),
        .enum_payload => |ep| return checkOperandUse(ep.val, moved, block_id, span),
        .addr_of => |ao| {
            if (ao.place.local < moved.len and moved[ao.place.local]) {
                return .{ .local = ao.place.local, .block = block_id, .span = span };
            }
        },
        .ptr_deref => |pd| return checkOperandUse(pd.ptr, moved, block_id, span),
        .ptr_arith => |pa| {
            if (checkOperandUse(pa.ptr, moved, block_id, span)) |v| return v;
            return checkOperandUse(pa.offset, moved, block_id, span);
        },
        .ptr_cast => |pc| return checkOperandUse(pc.val, moved, block_id, span),
        .int_from_ptr => |ip| return checkOperandUse(ip.val, moved, block_id, span),
        .ptr_from_int => |pi| return checkOperandUse(pi.val, moved, block_id, span),
        .slice_from_raw_parts => |sf| {
            if (checkOperandUse(sf.ptr, moved, block_id, span)) |v| return v;
            return checkOperandUse(sf.len, moved, block_id, span);
        },
        .slice_ptr => |sp| return checkOperandUse(sp.slice, moved, block_id, span),
        .bit_cast => |bc| return checkOperandUse(bc.operand, moved, block_id, span),
        .fn_addr => {},
    }
    return null;
}

/// Forward may-be-moved worklist dataflow pass enforcing linear `sink` ownership.
/// Returns the first use-after-sink or double-sink violation encountered.
pub fn checkSinkLinearity(allocator: std.mem.Allocator, func: *const TirFn) !?SinkViolation {
    const num_bbs = func.blocks.len;
    const num_locals = func.locals.len;
    if (num_bbs == 0 or num_locals == 0) return null;
    if (func.entry_bb >= num_bbs) return null;

    var in_states = try allocator.alloc([]bool, num_bbs);
    var initialized = try allocator.alloc(bool, num_bbs);
    defer {
        for (in_states) |st| allocator.free(st);
        allocator.free(in_states);
        allocator.free(initialized);
    }
    for (0..num_bbs) |b| {
        in_states[b] = try allocator.alloc(bool, num_locals);
        @memset(in_states[b], false);
        initialized[b] = false;
    }

    var worklist = std.ArrayList(BlockId).init(allocator);
    defer worklist.deinit();

    var cur_state = try allocator.alloc(bool, num_locals);
    defer allocator.free(cur_state);

    initialized[func.entry_bb] = true;
    try worklist.append(func.entry_bb);

    while (worklist.items.len > 0) {
        const bb_id = worklist.orderedRemove(0);
        const bb = func.blocks[bb_id];
        @memcpy(cur_state, in_states[bb_id]);

        for (bb.stmts) |st| {
            switch (st) {
                .assign => |a| {
                    if (checkRvalueUse(a.src, cur_state, bb_id, a.span)) |v| return v;
                    // Check index locals inside destination projections.
                    for (a.dst.projections) |proj| {
                        if (proj == .index) {
                            const idx_l = proj.index.idx_local;
                            if (idx_l < cur_state.len and cur_state[idx_l]) {
                                return .{ .local = idx_l, .block = bb_id, .span = a.span };
                            }
                        }
                    }
                    // Whole-root reassignment restores ownership of the local.
                    if (a.dst.projections.len == 0 and a.dst.local < cur_state.len) {
                        cur_state[a.dst.local] = false;
                    } else if (a.dst.local < cur_state.len and cur_state[a.dst.local]) {
                        return .{ .local = a.dst.local, .block = bb_id, .span = a.span };
                    }
                },
                .assert_stmt => |as| {
                    if (checkOperandUse(as.cond, cur_state, bb_id, as.span)) |v| return v;
                },
                .ptr_store => |ps| {
                    if (checkOperandUse(ps.ptr, cur_state, bb_id, ps.span)) |v| return v;
                    if (checkOperandUse(ps.val, cur_state, bb_id, ps.span)) |v| return v;
                },
                .asm_stmt => {},
            }
        }

        var succs = std.ArrayList(BlockId).init(allocator);
        defer succs.deinit();

        switch (bb.terminator) {
            .goto => |target| try succs.append(target),
            .branch => |br| {
                if (checkOperandUse(br.cond, cur_state, bb_id, br.span)) |v| return v;
                try succs.append(br.then_bb);
                try succs.append(br.else_bb);
            },
            .switch_int => |sw| {
                if (checkOperandUse(sw.discr, cur_state, bb_id, sw.span)) |v| return v;
                for (sw.targets) |t| try succs.append(t.target_bb);
                try succs.append(sw.otherwise_bb);
            },
            .call => |c| {
                for (c.args) |arg| {
                    if (checkOperandUse(arg, cur_state, bb_id, c.span)) |v| return v;
                }
                if (c.dst) |dst| {
                    if (dst.projections.len == 0 and dst.local < cur_state.len) {
                        cur_state[dst.local] = false;
                    }
                }
                try succs.append(c.next_bb);
                if (c.unwind_err_bb) |ub| try succs.append(ub);
            },
            .ret => |r| {
                if (r.value) |rv| {
                    if (checkOperandUse(rv, cur_state, bb_id, r.span)) |v| return v;
                }
                for (func.locals) |ld| {
                    if (ld.kind == .param and (ld.pass_mode == .in or ld.pass_mode == .inout)) {
                        if (ld.id < cur_state.len and cur_state[ld.id]) {
                            return .{ .local = ld.id, .block = bb_id, .span = r.span, .is_borrowed_param = true };
                        }
                    }
                }
            },
            .unreachable_term => {},
        }

        for (succs.items) |succ_id| {
            if (succ_id >= num_bbs) continue;
            var changed = false;
            if (!initialized[succ_id]) {
                initialized[succ_id] = true;
                @memcpy(in_states[succ_id], cur_state);
                changed = true;
            } else {
                for (0..num_locals) |li| {
                    const merged = in_states[succ_id][li] or cur_state[li];
                    if (merged != in_states[succ_id][li]) {
                        in_states[succ_id][li] = merged;
                        changed = true;
                    }
                }
            }
            if (changed) {
                try worklist.append(succ_id);
            }
        }
    }

    return null;
}

/// Validates basic structural invariants of a function CFG.
pub fn validateCfg(allocator: std.mem.Allocator, func: *const TirFn) !bool {
    _ = allocator;
    const n = func.blocks.len;
    if (n == 0) return false;
    if (func.entry_bb >= n) return false;

    for (func.blocks, 0..) |bb, idx| {
        if (bb.id != @as(BlockId, @intCast(idx))) return false;
        switch (bb.terminator) {
            .goto => |t| if (t >= n) return false,
            .branch => |br| if (br.then_bb >= n or br.else_bb >= n) return false,
            .switch_int => |sw| {
                if (sw.otherwise_bb >= n) return false;
                for (sw.targets) |t| if (t.target_bb >= n) return false;
            },
            .call => |c| {
                if (c.next_bb >= n) return false;
                if (c.unwind_err_bb) |ub| if (ub >= n) return false;
            },
            .ret, .unreachable_term => {},
        }
    }
    return true;
}

test "TIR disjoint field borrowing and index alias detection" {
    var pool = try types.TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const s = diag.Span{ .file = "test.jig" };
    _ = s;
    const ctx_ty = try pool.registerStruct("mod", "Ctx", &.{});
    const fields = [_]types.FieldType{
        .{ .name = "rx", .ty = types.i64_ty },
        .{ .name = "tx", .ty = types.i64_ty },
    };
    pool.setStructFields(ctx_ty, &fields);

    const rx_proj = [_]Projection{.{ .field = .{ .index = 0, .name = "rx", .ty = types.i64_ty } }};
    const tx_proj = [_]Projection{.{ .field = .{ .index = 1, .name = "tx", .ty = types.i64_ty } }};
    const idx_i = [_]Projection{.{ .index = .{ .idx_local = 2, .elem_ty = types.i64_ty } }};
    const idx_j = [_]Projection{.{ .index = .{ .idx_local = 3, .elem_ty = types.i64_ty } }};

    const p_root = Place{ .local = 0 };
    const p_rx = Place{ .local = 0, .projections = &rx_proj };
    const p_tx = Place{ .local = 0, .projections = &tx_proj };
    const p_ai = Place{ .local = 1, .projections = &idx_i };
    const p_aj = Place{ .local = 1, .projections = &idx_j };

    try std.testing.expectEqual(OverlapKind.disjoint, classifyPlaceOverlap(p_rx, p_tx));
    try std.testing.expectEqual(OverlapKind.exact_or_prefix, classifyPlaceOverlap(p_root, p_rx));
    try std.testing.expectEqual(OverlapKind.may_overlap_index, classifyPlaceOverlap(p_ai, p_aj));

    // Disjoint fields `ctx.rx` and `ctx.tx` both passed as `inout` are allowed.
    const modes_two_inout = [_]ast.PassMode{ .inout, .inout };
    const tys_two_i64 = [_]types.TypeId{ types.i64_ty, types.i64_ty };
    const args_disjoint = [_]?Place{ p_rx, p_tx };
    try std.testing.expect(findCallBorrowConflict(&modes_two_inout, &tys_two_i64, &args_disjoint, &pool) == null);

    // Passing `ctx` as `inout` and `ctx.rx` as `in` conflicts via `.exact_or_prefix`.
    const modes_inout_in = [_]ast.PassMode{ .inout, .in };
    const tys_root_rx = [_]types.TypeId{ ctx_ty, types.i64_ty };
    const args_prefix = [_]?Place{ p_root, p_rx };
    const c1 = findCallBorrowConflict(&modes_inout_in, &tys_root_rx, &args_prefix, &pool).?;
    try std.testing.expectEqual(OverlapKind.exact_or_prefix, c1.overlap);

    // Passing `arr[i]` and `arr[j]` both as `inout` conservatively conflicts.
    const args_idx = [_]?Place{ p_ai, p_aj };
    const c2 = findCallBorrowConflict(&modes_two_inout, &tys_two_i64, &args_idx, &pool).?;
    try std.testing.expectEqual(OverlapKind.may_overlap_index, c2.overlap);
}

test "TIR computeLoopModifies collects assignments, call destinations, and inout args" {
    const sp = diag.Span{ .file = "loop.jig" };
    const stmts_b1 = [_]TirStmt{
        .{ .assign = .{
            .dst = .{ .local = 2 },
            .src = .{ .use = .{ .const_int = .{ .value = 1, .ty = types.i64_ty } } },
            .span = sp,
        } },
    };
    const call_modes = [_]ast.PassMode{ .inout, .in };
    const call_args = [_]Operand{
        .{ .copy = .{ .local = 4 } },
        .{ .copy = .{ .local = 5 } },
    };
    const blocks = [_]BasicBlock{
        .{ .id = 0, .stmts = &.{}, .terminator = .{ .branch = .{ .cond = .{ .const_bool = true }, .then_bb = 1, .else_bb = 2, .span = sp } } },
        .{ .id = 1, .stmts = &stmts_b1, .terminator = .{ .goto = 3 } },
        .{
            .id = 2,
            .stmts = &.{},
            .terminator = .{ .call = .{
                .dst = .{ .local = 3 },
                .callee_name = "bump",
                .param_modes = &call_modes,
                .args = &call_args,
                .next_bb = 3,
                .span = sp,
            } },
        },
        .{ .id = 3, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
    };
    const body_bbs = [_]BlockId{ 1, 2 };
    const modifies = try computeLoopModifies(std.testing.allocator, &blocks, &body_bbs);
    defer std.testing.allocator.free(modifies);

    try std.testing.expectEqualSlices(LocalId, &[_]LocalId{ 2, 3, 4 }, modifies);
}

test "TIR checkSinkLinearity catches diamond use-after-sink and permits reinitialization" {
    const sp = diag.Span{ .file = "sink.jig" };
    const locals = [_]LocalDecl{
        .{ .id = 0, .name = "arena", .ty = types.i64_ty, .is_mutable = true, .kind = .user_var, .span = sp },
        .{ .id = 1, .name = "cond", .ty = types.bool_ty, .is_mutable = false, .kind = .param, .span = sp },
    };
    const call_sink_args = [_]Operand{.{ .move_sink = .{ .local = 0 } }};
    const call_read_args = [_]Operand{.{ .copy = .{ .local = 0 } }};
    const blocks_bad = [_]BasicBlock{
        .{ .id = 0, .stmts = &.{}, .terminator = .{ .branch = .{ .cond = .{ .copy = .{ .local = 1 } }, .then_bb = 1, .else_bb = 2, .span = sp } } },
        .{ .id = 1, .stmts = &.{}, .terminator = .{ .call = .{ .dst = null, .callee_name = "deinit", .args = &call_sink_args, .next_bb = 3, .span = sp } } },
        .{ .id = 2, .stmts = &.{}, .terminator = .{ .goto = 3 } },
        .{ .id = 3, .stmts = &.{}, .terminator = .{ .call = .{ .dst = null, .callee_name = "read", .args = &call_read_args, .next_bb = 4, .span = sp } } },
        .{ .id = 4, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
    };
    const fn_bad = TirFn{
        .name = "bad_sink",
        .is_pub = false,
        .locals = &locals,
        .param_count = 2,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &blocks_bad,
        .span = sp,
    };
    const viol = (try checkSinkLinearity(std.testing.allocator, &fn_bad)).?;
    try std.testing.expectEqual(@as(LocalId, 0), viol.local);
    try std.testing.expectEqual(@as(BlockId, 3), viol.block);

    // Re-initializing local 0 in bb1 clears the moved flag before merge bb3.
    const reinit_stmt = [_]TirStmt{
        .{ .assign = .{
            .dst = .{ .local = 0 },
            .src = .{ .use = .{ .const_int = .{ .value = 0, .ty = types.i64_ty } } },
            .span = sp,
        } },
    };
    const blocks_ok = [_]BasicBlock{
        .{ .id = 0, .stmts = &.{}, .terminator = .{ .branch = .{ .cond = .{ .copy = .{ .local = 1 } }, .then_bb = 1, .else_bb = 2, .span = sp } } },
        .{ .id = 1, .stmts = &reinit_stmt, .terminator = .{ .goto = 3 } },
        .{ .id = 2, .stmts = &.{}, .terminator = .{ .goto = 3 } },
        .{ .id = 3, .stmts = &.{}, .terminator = .{ .call = .{ .dst = null, .callee_name = "read", .args = &call_read_args, .next_bb = 4, .span = sp } } },
        .{ .id = 4, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
    };
    const fn_ok = TirFn{
        .name = "ok_sink",
        .is_pub = false,
        .locals = &locals,
        .param_count = 2,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &blocks_ok,
        .span = sp,
    };
    try std.testing.expect((try checkSinkLinearity(std.testing.allocator, &fn_ok)) == null);
}

test "TIR validateCfg rejects out-of-bounds targets and mismatched IDs" {
    const sp = diag.Span{ .file = "cfg.jig" };
    const bad_blocks = [_]BasicBlock{
        .{ .id = 0, .stmts = &.{}, .terminator = .{ .goto = 99 } },
    };
    const fn_bad = TirFn{
        .name = "bad_cfg",
        .is_pub = false,
        .locals = &.{},
        .param_count = 0,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &bad_blocks,
        .span = sp,
    };
    try std.testing.expect(!(try validateCfg(std.testing.allocator, &fn_bad)));

    const good_blocks = [_]BasicBlock{
        .{ .id = 0, .stmts = &.{}, .terminator = .{ .goto = 1 } },
        .{ .id = 1, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
    };
    const fn_good = TirFn{
        .name = "good_cfg",
        .is_pub = false,
        .locals = &.{},
        .param_count = 0,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &good_blocks,
        .span = sp,
    };
    try std.testing.expect(try validateCfg(std.testing.allocator, &fn_good));
}

test "M23 T23.1: checkSinkLinearity catches moved operands in opt_some, aggregate_array, and subslice" {
    const sp = diag.Span{ .file = "rvalue_sink.jig" };
    const locals = [_]LocalDecl{
        .{ .id = 0, .name = "x", .ty = types.i64_ty, .is_mutable = true, .kind = .user_var, .span = sp },
        .{ .id = 1, .name = "dst", .ty = types.i64_ty, .is_mutable = true, .kind = .user_var, .span = sp },
    };
    const cases = [_]Rvalue{
        .{ .opt_some = .{ .val = .{ .copy = .{ .local = 0 } }, .opt_ty = types.i64_ty } },
        .{ .aggregate_array = .{ .ty = types.i64_ty, .elem_ty = types.i64_ty, .elems = &.{.{ .copy = .{ .local = 0 } }} } },
        .{ .subslice = .{ .base = .{ .copy = .{ .local = 0 } }, .start = .{ .const_int = .{ .value = 0, .ty = types.i64_ty } }, .end = .{ .const_int = .{ .value = 1, .ty = types.i64_ty } }, .ty = types.i64_ty } },
    };
    for (cases) |rv| {
        const blocks = [_]BasicBlock{
            .{ .id = 0, .stmts = &.{
                .{ .assign = .{ .dst = .{ .local = 1 }, .src = .{ .use = .{ .move_sink = .{ .local = 0 } } }, .span = sp } },
                .{ .assign = .{ .dst = .{ .local = 1 }, .src = rv, .span = sp } },
            }, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
        };
        const f = TirFn{
            .name = "sink_rv",
            .is_pub = false,
            .locals = &locals,
            .param_count = 0,
            .ret_ty = types.void_ty,
            .caps = types.CapSet.pure,
            .blocks = &blocks,
            .span = sp,
        };
        const viol = (try checkSinkLinearity(std.testing.allocator, &f)).?;
        try std.testing.expectEqual(@as(LocalId, 0), viol.local);
    }
}
