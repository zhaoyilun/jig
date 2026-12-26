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
        .unary, .binary, .cast, .slice_len, .opt_is_some, .err_is_ok, .err_unwrap_tag, .err_wrap_tag, .enum_tag => false,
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

pub fn checkFunction(
    allocator: std.mem.Allocator,
    func: *const tir.TirFn,
    origins: []const ?tir.Place,
    pool: *const types.TypePool,
    diags: *diag.DiagList,
) !void {
    // Rule 1: Second-class references cannot escape via function return type.
    if (pool.containsSecondClassRef(func.ret_ty)) {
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

    // Rule 5 (T34.1): Non-droppable `linear struct` values must be consumed on every exit path.
    var has_linear = false;
    for (func.locals) |ld| {
        if (pool.isLinear(ld.ty) and ld.kind != .temp and (ld.pass_mode != .in and ld.pass_mode != .inout)) {
            has_linear = true;
            break;
        }
    }
    if (has_linear and func.blocks.len > 0) {
        const num_locals = func.locals.len;
        const live = try allocator.alloc(bool, num_locals);
        defer allocator.free(live);
        @memset(live, false);
        const consumed = try allocator.alloc(bool, num_locals);
        defer allocator.free(consumed);
        @memset(consumed, false);
        for (func.locals) |ld| {
            if (ld.kind == .param and ld.pass_mode == .sink and pool.isLinear(ld.ty) and ld.id < num_locals) {
                live[ld.id] = true;
            }
        }
        for (func.blocks) |bb| {
            for (bb.stmts) |st| {
                if (st == .assign) {
                    const a = st.assign;
                    if (a.dst.projections.len == 0 and a.dst.local < num_locals and func.locals[a.dst.local].kind != .temp and pool.isLinear(func.locals[a.dst.local].ty)) {
                        live[a.dst.local] = true;
                        consumed[a.dst.local] = false;
                    }
                    switch (a.src) {
                        .use => |op| {
                            if (op == .move_sink and op.move_sink.local < num_locals) {
                                consumed[op.move_sink.local] = true;
                            }
                        },
                        else => {},
                    }
                }
            }
            if (bb.terminator == .call) {
                for (bb.terminator.call.args) |arg| {
                    if (arg == .move_sink and arg.move_sink.local < num_locals) {
                        consumed[arg.move_sink.local] = true;
                    } else if (arg == .copy and arg.copy.local < num_locals and pool.isLinear(func.locals[arg.copy.local].ty)) {
                        // Passing a linear value to a sink callee counts as consuming when callee accepts it.
                        consumed[arg.copy.local] = true;
                    }
                }
            } else if (bb.terminator == .ret) {
                if (bb.terminator.ret.value) |rv| {
                    switch (rv) {
                        .move_sink => |p| if (p.local < num_locals) {
                            consumed[p.local] = true;
                        },
                        .copy => |p| if (p.local < num_locals) {
                            consumed[p.local] = true;
                        },
                        else => {},
                    }
                }
                for (func.locals) |ld| {
                    if (ld.id < num_locals and live[ld.id] and !consumed[ld.id]) {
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
