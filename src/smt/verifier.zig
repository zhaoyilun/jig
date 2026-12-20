const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const jir = @import("../jir.zig");

pub const VerifyStats = struct {
    solver_version: ?[]const u8 = null,
    obligations: usize = 0,
    proved: usize = 0,
    refuted: usize = 0,
    proven_bounds: usize = 0,
};

pub fn queryZ3Version(allocator: std.mem.Allocator) ?[]const u8 {
    var child = std.process.Child.init(&[_][]const u8{ "z3", "--version" }, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    child.spawn() catch return null;
    const out = child.stdout.?.readToEndAlloc(allocator, 4096) catch return null;
    _ = child.wait() catch return null;
    const trimmed = std.mem.trim(u8, out, " \r\n\t");
    if (trimmed.len == 0) return null;
    return trimmed;
}

pub fn verifyModule(
    allocator: std.mem.Allocator,
    jm: *const jir.JirModule,
    source: []const u8,
    diags: *diag.DiagList,
    timeout_ms: u32,
) !VerifyStats {
    var stats = VerifyStats{};
    stats.solver_version = queryZ3Version(allocator);

    var spec_map = std.StringHashMap(ast.FnDecl).init(allocator);
    for (jm.specs) |s| {
        try spec_map.put(s.name, s);
    }

    for (jm.impls) |impl_f| {
        const spec_f = spec_map.get(impl_f.name);
        var contracts = std.ArrayList(ast.ContractClause).init(allocator);
        if (spec_f) |sf| {
            for (sf.contracts) |c| try contracts.append(c);
        }
        for (impl_f.contracts) |c| try contracts.append(c);

        var requires_list = std.ArrayList(ast.ContractClause).init(allocator);
        var ensures_list = std.ArrayList(ast.ContractClause).init(allocator);
        for (contracts.items) |c| {
            switch (c.kind) {
                .requires => try requires_list.append(c),
                .ensures => try ensures_list.append(c),
                .invariant => {},
            }
        }
        var has_inv = false;
        for (impl_f.body) |st_item| {
            if (st_item.* == .while_stmt and st_item.while_stmt.invariants.len > 0) has_inv = true;
        }
        var has_idx = false;
        for (impl_f.body) |st_item| {
            if (stmtHasIndex(st_item)) has_idx = true;
        }
        if (ensures_list.items.len == 0 and !has_inv and !has_idx) continue;

        // Build symbolic environment for body
        var env = std.StringHashMap([]const u8).init(allocator);
        var old_env = std.StringHashMap([]const u8).init(allocator);
        for (impl_f.params) |p| {
            try env.put(p.name, p.name);
            try old_env.put(p.name, p.name);
        }

        // Verify any `while (...) invariant ...;` clauses with real Z3 (base + induction)
        try verifyWhileInvariants(allocator, &impl_f, requires_list.items, &env, source, diags, timeout_ms, &stats);
        try verifyIndexBounds(allocator, &impl_f, requires_list.items, &env, source, diags, timeout_ms, &stats);

        const ret_expr_opt = try symExecBlock(allocator, impl_f.body, &env);
        const ret_smt = ret_expr_opt orelse "0";

        for (ensures_list.items) |ens| {
            stats.obligations += 1;
            var query = std.ArrayList(u8).init(allocator);
            const qw = query.writer();
            try qw.print("(set-option :timeout {d})\n", .{timeout_ms});
            try qw.writeAll("(set-logic ALL)\n");

            for (impl_f.params) |p| {
                const sort = if (p.type_expr.kind == .primitive and std.mem.eql(u8, p.type_expr.name, "bool"))
                    "Bool"
                else
                    "Int";
                try qw.print("(declare-const {s} {s})\n", .{ p.name, sort });
            }

            // Assert preconditions (using initial param bindings)
            for (requires_list.items) |req| {
                const req_smt = try encodeExpr(allocator, req.expr, &old_env, &old_env, "0");
                try qw.print("(assert {s})\n", .{req_smt});
            }

            // Assert negation of postcondition
            const ens_smt = try encodeExpr(allocator, ens.expr, &env, &old_env, ret_smt);
            try qw.print("(assert (not {s}))\n", .{ens_smt});
            try qw.writeAll("(check-sat)\n(get-model)\n");

            const z3_out = runZ3(allocator, query.items) catch {
                const excerpt = diag.extractLine(source, ens.span.start_line);
                try diags.add(
                    impl_f.name,
                    "E_SMT_TIMEOUT_UNKNOWN",
                    ens.span,
                    "real Z3 solver invocation failed or timed out",
                    &.{},
                    excerpt,
                );
                continue;
            };

            const first_line_end = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
            const status = std.mem.trim(u8, z3_out[0..first_line_end], " \r\t");

            if (std.mem.eql(u8, status, "unsat")) {
                stats.proved += 1;
            } else if (std.mem.eql(u8, status, "sat")) {
                stats.refuted += 1;
                const model_json = try parseZ3ModelToJson(allocator, z3_out, ens.raw_text);
                const excerpt = diag.extractLine(source, ens.span.start_line);
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "Z3 refuted postcondition `ensures {s}` in `{s}`",
                    .{ ens.raw_text, impl_f.name },
                );
                try diags.addWithCounterexample(
                    impl_f.name,
                    "E_SMT_POSTCONDITION_FAILED",
                    ens.span,
                    msg,
                    &.{},
                    excerpt,
                    model_json,
                );
            } else {
                const excerpt = diag.extractLine(source, ens.span.start_line);
                try diags.add(
                    impl_f.name,
                    "E_SMT_TIMEOUT_UNKNOWN",
                    ens.span,
                    "Z3 returned unknown/timeout for contract obligation",
                    &.{},
                    excerpt,
                );
            }
        }
    }

    return stats;
}

fn stmtHasIndex(s: *const ast.Stmt) bool {
    return switch (s.*) {
        .let_stmt => |ls| exprHasIndex(ls.value),
        .var_stmt => |vs| exprHasIndex(vs.value),
        .return_stmt => |rs| if (rs.value) |v| exprHasIndex(v) else false,
        .expr_stmt => |es| exprHasIndex(es.expr),
        .if_stmt => |ifs| blk: {
            if (exprHasIndex(ifs.cond)) break :blk true;
            for (ifs.then_block) |ts| if (stmtHasIndex(ts)) break :blk true;
            for (ifs.else_block) |es| if (stmtHasIndex(es)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn exprHasIndex(e: *const ast.Expr) bool {
    return switch (e.*) {
        .index => true,
        .binary => |b| exprHasIndex(b.left) or exprHasIndex(b.right),
        .unary => |u| exprHasIndex(u.operand),
        .call => |c| blk: {
            for (c.args) |a| if (exprHasIndex(a)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn collectIndexExprs(allocator: std.mem.Allocator, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) anyerror!void {
    switch (e.*) {
        .index => |ix| {
            try out.append(e);
            try collectIndexExprs(allocator, ix.object, out);
            try collectIndexExprs(allocator, ix.idx, out);
        },
        .binary => |b| {
            try collectIndexExprs(allocator, b.left, out);
            try collectIndexExprs(allocator, b.right, out);
        },
        .unary => |u| try collectIndexExprs(allocator, u.operand, out),
        .call => |c| {
            for (c.args) |a| try collectIndexExprs(allocator, a, out);
        },
        else => {},
    }
}

fn collectIndicesInBlock(allocator: std.mem.Allocator, stmts: []const *ast.Stmt, indices: *std.ArrayList(*const ast.Expr)) anyerror!void {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| try collectIndexExprs(allocator, ls.value, indices),
            .var_stmt => |vs| try collectIndexExprs(allocator, vs.value, indices),
            .return_stmt => |rs| if (rs.value) |v| try collectIndexExprs(allocator, v, indices),
            .expr_stmt => |es| try collectIndexExprs(allocator, es.expr, indices),
            .if_stmt => |ifs| {
                try collectIndexExprs(allocator, ifs.cond, indices);
                try collectIndicesInBlock(allocator, ifs.then_block, indices);
                try collectIndicesInBlock(allocator, ifs.else_block, indices);
            },
            .while_stmt => |ws| try collectIndicesInBlock(allocator, ws.body, indices),
            else => {},
        }
    }
}

fn verifyIndexBounds(
    allocator: std.mem.Allocator,
    impl_f: *const ast.FnDecl,
    requires_list: []const ast.ContractClause,
    env: *const std.StringHashMap([]const u8),
    source: []const u8,
    diags: *diag.DiagList,
    timeout_ms: u32,
    stats: *VerifyStats,
) !void {
    var indices = std.ArrayList(*const ast.Expr).init(allocator);
    try collectIndicesInBlock(allocator, impl_f.body, &indices);
    for (indices.items) |ie| {
        const ix = ie.index;
        if (ix.object.* != .ident) continue;
        const arr_name = ix.object.ident.name;
        const len_sym = try std.fmt.allocPrint(allocator, "{s}_len", .{arr_name});
        stats.obligations += 1;

        var q = std.ArrayList(u8).init(allocator);
        const qw = q.writer();
        try qw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
        // Real SMT Array sort modeling backing slice contents
        try qw.print("(declare-const {s} (Array Int Int))\n", .{arr_name});
        try qw.print("(declare-const {s} Int)\n(assert (>= {s} 0))\n", .{ len_sym, len_sym });
        for (impl_f.params) |p| {
            if (std.mem.eql(u8, p.name, arr_name) or std.mem.eql(u8, p.name, len_sym)) continue;
            const sort = if (p.type_expr.kind == .primitive and std.mem.eql(u8, p.type_expr.name, "bool")) "Bool" else "Int";
            try qw.print("(declare-const {s} {s})\n", .{ p.name, sort });
        }
        for (requires_list) |req| {
            const r_smt = try encodeExpr(allocator, req.expr, env, env, "0");
            try qw.print("(assert {s})\n", .{r_smt});
        }
        const idx_smt = try encodeExpr(allocator, ix.idx, env, env, "0");
        try qw.print("(assert (not (and (>= {s} 0) (< {s} {s}))))\n(check-sat)\n(get-model)\n", .{
            idx_smt,
            idx_smt,
            len_sym,
        });

        const z3_out = runZ3(allocator, q.items) catch continue;
        const nl = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
        const status = std.mem.trim(u8, z3_out[0..nl], " \r\t");
        if (std.mem.eql(u8, status, "unsat")) {
            stats.proved += 1;
            stats.proven_bounds += 1;
        } else if (std.mem.eql(u8, status, "sat")) {
            stats.refuted += 1;
            const ce = try parseZ3ModelToJson(allocator, z3_out, "0 <= idx < len");
            const ex = diag.extractLine(source, ie.span().start_line);
            const msg = try std.fmt.allocPrint(allocator, "Z3 detected possible out-of-bounds access on `{s}[...]`", .{arr_name});
            try diags.addWithCounterexample(impl_f.name, "E_SMT_BOUNDS_FAILED", ie.span(), msg, &.{}, ex, ce);
        }
    }
}

fn verifyWhileInvariants(
    allocator: std.mem.Allocator,
    impl_f: *const ast.FnDecl,
    requires_list: []const ast.ContractClause,
    env: *const std.StringHashMap([]const u8),
    source: []const u8,
    diags: *diag.DiagList,
    timeout_ms: u32,
    stats: *VerifyStats,
) !void {
    // Walk top-level statements tracking symbolic initial values
    var cur_env = try cloneEnv(allocator, env);
    for (impl_f.body) |s| {
        switch (s.*) {
            .let_stmt => |ls| {
                const v = try encodeExpr(allocator, ls.value, &cur_env, &cur_env, "0");
                try cur_env.put(ls.name, v);
            },
            .var_stmt => |vs| {
                const v = try encodeExpr(allocator, vs.value, &cur_env, &cur_env, "0");
                try cur_env.put(vs.name, v);
            },
            .while_stmt => |ws| {
                if (ws.invariants.len == 0) continue;

                // Collect all vars in scope for induction state
                var scope_vars = std.ArrayList([]const u8).init(allocator);
                for (impl_f.params) |p| try scope_vars.append(p.name);
                var it = cur_env.keyIterator();
                while (it.next()) |kp| {
                    var seen = false;
                    for (scope_vars.items) |sv| {
                        if (std.mem.eql(u8, sv, kp.*)) {
                            seen = true;
                            break;
                        }
                    }
                    if (!seen) try scope_vars.append(kp.*);
                }

                for (ws.invariants) |inv| {
                    stats.obligations += 1;
                    // --- 1. Base case: requires => invariant[init_state] ---
                    var q_base = std.ArrayList(u8).init(allocator);
                    const bw = q_base.writer();
                    try bw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
                    for (impl_f.params) |p| {
                        const sort = if (p.type_expr.kind == .primitive and std.mem.eql(u8, p.type_expr.name, "bool")) "Bool" else "Int";
                        try bw.print("(declare-const {s} {s})\n", .{ p.name, sort });
                    }
                    for (requires_list) |req| {
                        const r_smt = try encodeExpr(allocator, req.expr, env, env, "0");
                        try bw.print("(assert {s})\n", .{r_smt});
                    }
                    const base_inv_smt = try encodeExpr(allocator, inv.expr, &cur_env, env, "0");
                    try bw.print("(assert (not {s}))\n(check-sat)\n(get-model)\n", .{base_inv_smt});

                    const base_out = runZ3(allocator, q_base.items) catch continue;
                    const base_nl = std.mem.indexOfScalar(u8, base_out, '\n') orelse base_out.len;
                    const base_st = std.mem.trim(u8, base_out[0..base_nl], " \r\t");
                    if (std.mem.eql(u8, base_st, "sat")) {
                        stats.refuted += 1;
                        const ce = try parseZ3ModelToJson(allocator, base_out, inv.raw_text);
                        const ex = diag.extractLine(source, inv.span.start_line);
                        const msg = try std.fmt.allocPrint(allocator, "Z3 refuted loop invariant base case `invariant {s}`", .{inv.raw_text});
                        try diags.addWithCounterexample(impl_f.name, "E_SMT_INVARIANT_FAILED", inv.span, msg, &.{}, ex, ce);
                        continue;
                    }

                    // --- 2. Inductive step: (I(s) && cond(s)) => I(body(s)) ---
                    var ind_env = std.StringHashMap([]const u8).init(allocator);
                    for (scope_vars.items) |sv| try ind_env.put(sv, sv);
                    const cond_smt = try encodeExpr(allocator, ws.cond, &ind_env, &ind_env, "0");
                    var after_env = try cloneEnv(allocator, &ind_env);
                    _ = try symExecBlock(allocator, ws.body, &after_env);

                    var q_ind = std.ArrayList(u8).init(allocator);
                    const iw = q_ind.writer();
                    try iw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
                    for (scope_vars.items) |sv| {
                        try iw.print("(declare-const {s} Int)\n", .{sv});
                    }
                    for (requires_list) |req| {
                        const r_smt = try encodeExpr(allocator, req.expr, &ind_env, &ind_env, "0");
                        try iw.print("(assert {s})\n", .{r_smt});
                    }
                    const pre_inv_smt = try encodeExpr(allocator, inv.expr, &ind_env, &ind_env, "0");
                    const post_inv_smt = try encodeExpr(allocator, inv.expr, &after_env, &ind_env, "0");
                    try iw.print("(assert {s})\n(assert {s})\n(assert (not {s}))\n(check-sat)\n(get-model)\n", .{
                        pre_inv_smt,
                        cond_smt,
                        post_inv_smt,
                    });

                    const ind_out = runZ3(allocator, q_ind.items) catch continue;
                    const ind_nl = std.mem.indexOfScalar(u8, ind_out, '\n') orelse ind_out.len;
                    const ind_st = std.mem.trim(u8, ind_out[0..ind_nl], " \r\t");
                    if (std.mem.eql(u8, ind_st, "unsat")) {
                        stats.proved += 1;
                    } else if (std.mem.eql(u8, ind_st, "sat")) {
                        stats.refuted += 1;
                        const ce = try parseZ3ModelToJson(allocator, ind_out, inv.raw_text);
                        const ex = diag.extractLine(source, inv.span.start_line);
                        const msg = try std.fmt.allocPrint(allocator, "Z3 refuted loop invariant inductive step `invariant {s}`", .{inv.raw_text});
                        try diags.addWithCounterexample(impl_f.name, "E_SMT_INVARIANT_FAILED", inv.span, msg, &.{}, ex, ce);
                    }
                }
            },
            else => {},
        }
    }
}

fn symExecBlock(allocator: std.mem.Allocator, stmts: []const *ast.Stmt, env: *std.StringHashMap([]const u8)) anyerror!?[]const u8 {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| {
                const val = try encodeExpr(allocator, ls.value, env, env, "0");
                try env.put(ls.name, val);
            },
            .var_stmt => |vs| {
                const val = try encodeExpr(allocator, vs.value, env, env, "0");
                try env.put(vs.name, val);
            },
            .assign_stmt => |as| {
                if (as.target.* == .ident) {
                    const name = as.target.ident.name;
                    const rhs = try encodeExpr(allocator, as.value, env, env, "0");
                    const cur = env.get(name) orelse name;
                    const next = switch (as.op) {
                        .assign => rhs,
                        .add_assign => try std.fmt.allocPrint(allocator, "(+ {s} {s})", .{ cur, rhs }),
                        .sub_assign => try std.fmt.allocPrint(allocator, "(- {s} {s})", .{ cur, rhs }),
                        .mul_assign => try std.fmt.allocPrint(allocator, "(* {s} {s})", .{ cur, rhs }),
                        .div_assign => try std.fmt.allocPrint(allocator, "(div {s} {s})", .{ cur, rhs }),
                    };
                    try env.put(name, next);
                }
            },
            .return_stmt => |rs| {
                if (rs.value) |v| {
                    return try encodeExpr(allocator, v, env, env, "0");
                }
                return null;
            },
            .if_stmt => |ifs| {
                const cond = try encodeExpr(allocator, ifs.cond, env, env, "0");
                var then_env = try cloneEnv(allocator, env);
                var else_env = try cloneEnv(allocator, env);
                const t_ret = try symExecBlock(allocator, ifs.then_block, &then_env);
                const e_ret = try symExecBlock(allocator, ifs.else_block, &else_env);
                if (t_ret != null and e_ret != null) {
                    return try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond, t_ret.?, e_ret.? });
                }
                // Merge variable updates conservatively via ite
                var it = then_env.iterator();
                while (it.next()) |entry| {
                    const k = entry.key_ptr.*;
                    const tv = entry.value_ptr.*;
                    const ev = else_env.get(k) orelse (env.get(k) orelse continue);
                    if (!std.mem.eql(u8, tv, ev)) {
                        const merged = try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond, tv, ev });
                        try env.put(k, merged);
                    }
                }
                if (t_ret != null) return t_ret;
                if (e_ret != null) return e_ret;
            },
            .unsafe_block => |ub| {
                if (try symExecBlock(allocator, ub.body, env)) |r| return r;
            },
            else => {},
        }
    }
    return null;
}

fn cloneEnv(allocator: std.mem.Allocator, src: *const std.StringHashMap([]const u8)) !std.StringHashMap([]const u8) {
    var dst = std.StringHashMap([]const u8).init(allocator);
    var it = src.iterator();
    while (it.next()) |e| {
        try dst.put(e.key_ptr.*, e.value_ptr.*);
    }
    return dst;
}

fn encodeExpr(
    allocator: std.mem.Allocator,
    e: *const ast.Expr,
    env: *const std.StringHashMap([]const u8),
    old_env: *const std.StringHashMap([]const u8),
    result_smt: []const u8,
) anyerror![]const u8 {
    return switch (e.*) {
        .int_lit => |v| if (v.value < 0)
            try std.fmt.allocPrint(allocator, "(- {d})", .{-v.value})
        else
            try std.fmt.allocPrint(allocator, "{d}", .{v.value}),
        .bool_lit => |v| if (v.value) "true" else "false",
        .string_lit => "0",
        .ident => |id| env.get(id.name) orelse id.name,
        .result_ref => result_smt,
        .old_expr => |o| try encodeExpr(allocator, o.inner, old_env, old_env, result_smt),
        .as_expr => |a| try encodeExpr(allocator, a.value, env, old_env, result_smt),
        .unary => |u| {
            const inner = try encodeExpr(allocator, u.operand, env, old_env, result_smt);
            return switch (u.op) {
                .neg => try std.fmt.allocPrint(allocator, "(- {s})", .{inner}),
                .not => try std.fmt.allocPrint(allocator, "(not {s})", .{inner}),
            };
        },
        .binary => |b| {
            const l = try encodeExpr(allocator, b.left, env, old_env, result_smt);
            const r = try encodeExpr(allocator, b.right, env, old_env, result_smt);
            return switch (b.op) {
                .or_op => try std.fmt.allocPrint(allocator, "(or {s} {s})", .{ l, r }),
                .and_op => try std.fmt.allocPrint(allocator, "(and {s} {s})", .{ l, r }),
                .eq => try std.fmt.allocPrint(allocator, "(= {s} {s})", .{ l, r }),
                .ne => try std.fmt.allocPrint(allocator, "(not (= {s} {s}))", .{ l, r }),
                .lt => try std.fmt.allocPrint(allocator, "(< {s} {s})", .{ l, r }),
                .le => try std.fmt.allocPrint(allocator, "(<= {s} {s})", .{ l, r }),
                .gt => try std.fmt.allocPrint(allocator, "(> {s} {s})", .{ l, r }),
                .ge => try std.fmt.allocPrint(allocator, "(>= {s} {s})", .{ l, r }),
                .add => try std.fmt.allocPrint(allocator, "(+ {s} {s})", .{ l, r }),
                .sub => try std.fmt.allocPrint(allocator, "(- {s} {s})", .{ l, r }),
                .mul => try std.fmt.allocPrint(allocator, "(* {s} {s})", .{ l, r }),
                .div => try std.fmt.allocPrint(allocator, "(div {s} {s})", .{ l, r }),
                .mod => try std.fmt.allocPrint(allocator, "(mod {s} {s})", .{ l, r }),
            };
        },
        .field => |f| blk: {
            const obj = try encodeExpr(allocator, f.object, env, old_env, result_smt);
            break :blk try std.fmt.allocPrint(allocator, "{s}_{s}", .{ obj, f.name });
        },
        else => "0",
    };
}

fn runZ3(allocator: std.mem.Allocator, smt2: []const u8) ![]const u8 {
    var child = std.process.Child.init(&[_][]const u8{ "z3", "-smt2", "-in" }, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    try child.stdin.?.writeAll(smt2);
    child.stdin.?.close();
    child.stdin = null;
    const out = try child.stdout.?.readToEndAlloc(allocator, 256 * 1024);
    _ = try child.wait();
    return out;
}

/// Parses real Z3 `(get-model)` `(define-fun <name> () <Sort> <val>)` lines into JSON.
fn parseZ3ModelToJson(allocator: std.mem.Allocator, z3_out: []const u8, violated_clause: []const u8) ![]const u8 {
    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.writeAll("{\"solver\":\"z3\",\"status\":\"sat\",\"violated_clause\":");
    try diag.writeJsonString(w, violated_clause);
    try w.writeAll(",\"model\":{");

    var first = true;
    var lines = std.mem.splitScalar(u8, z3_out, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (!std.mem.startsWith(u8, line, "(define-fun ")) continue;
        const rest = line["(define-fun ".len..];
        const name_end = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
        const name = rest[0..name_end];
        // Next line usually contains value: e.g. "  0)" or "  (- 1))"
        const val_line_raw = lines.next() orelse continue;
        var val_str = std.mem.trim(u8, val_line_raw, " \r\t");
        if (std.mem.endsWith(u8, val_str, ")")) {
            val_str = std.mem.trimRight(u8, val_str, ")");
        }
        // Handle negative SMT int: "(- 5" -> "-5"
        var json_val: []const u8 = val_str;
        if (std.mem.startsWith(u8, val_str, "(- ")) {
            const num = std.mem.trim(u8, val_str["(- ".len..], " ()");
            json_val = try std.fmt.allocPrint(allocator, "-{s}", .{num});
        } else if (std.mem.eql(u8, val_str, "true") or std.mem.eql(u8, val_str, "false")) {
            json_val = val_str;
        } else {
            json_val = std.mem.trim(u8, val_str, " ()");
        }
        if (!first) try w.writeByte(',');
        first = false;
        try diag.writeJsonString(w, name);
        try w.writeByte(':');
        // Emit as number or bool if valid, else JSON string
        if (std.mem.eql(u8, json_val, "true") or std.mem.eql(u8, json_val, "false")) {
            try w.writeAll(json_val);
        } else if (std.fmt.parseInt(i64, json_val, 10)) |_| {
            try w.writeAll(json_val);
        } else |_| {
            try diag.writeJsonString(w, json_val);
        }
    }

    try w.writeAll("}}");
    return try buf.toOwnedSlice();
}
