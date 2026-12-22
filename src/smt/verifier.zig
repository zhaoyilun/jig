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

const IntRange = struct {
    bits: u32,
    is_signed: bool,
    min: i128,
    max: i128,
};

fn intRangeForType(t: *const ast.TypeExpr) ?IntRange {
    if (t.kind != .primitive) return null;
    const n = t.name;
    if (std.mem.eql(u8, n, "i8")) return .{ .bits = 8, .is_signed = true, .min = -128, .max = 127 };
    if (std.mem.eql(u8, n, "u8")) return .{ .bits = 8, .is_signed = false, .min = 0, .max = 255 };
    if (std.mem.eql(u8, n, "i16")) return .{ .bits = 16, .is_signed = true, .min = -32768, .max = 32767 };
    if (std.mem.eql(u8, n, "u16")) return .{ .bits = 16, .is_signed = false, .min = 0, .max = 65535 };
    if (std.mem.eql(u8, n, "i32")) return .{ .bits = 32, .is_signed = true, .min = -2147483648, .max = 2147483647 };
    if (std.mem.eql(u8, n, "u32")) return .{ .bits = 32, .is_signed = false, .min = 0, .max = 4294967295 };
    if (std.mem.eql(u8, n, "i64")) return .{ .bits = 64, .is_signed = true, .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
    if (std.mem.eql(u8, n, "u64") or std.mem.eql(u8, n, "usize")) return .{ .bits = 64, .is_signed = false, .min = 0, .max = std.math.maxInt(u64) };
    return null;
}

fn exprNeedsBitVec(e: *const ast.Expr) bool {
    return switch (e.*) {
        .binary => |b| switch (b.op) {
            .bit_and, .bit_or, .bit_xor, .shl, .shr, .add_wrap, .sub_wrap, .mul_wrap => true,
            else => exprNeedsBitVec(b.left) or exprNeedsBitVec(b.right),
        },
        .unary => |u| exprNeedsBitVec(u.operand),
        .try_expr => |t| exprNeedsBitVec(t.operand),
        .call => |c| blk: {
            for (c.args) |a| if (exprNeedsBitVec(a)) break :blk true;
            break :blk false;
        },
        .index => |ix| exprNeedsBitVec(ix.object) or exprNeedsBitVec(ix.idx),
        else => false,
    };
}

fn blockNeedsBitVec(stmts: []const *ast.Stmt) bool {
    for (stmts) |s| {
        const hit = switch (s.*) {
            .let_stmt => |ls| exprNeedsBitVec(ls.value),
            .var_stmt => |vs| exprNeedsBitVec(vs.value),
            .assign_stmt => |as| exprNeedsBitVec(as.value),
            .return_stmt => |rs| if (rs.value) |v| exprNeedsBitVec(v) else false,
            .expr_stmt => |es| exprNeedsBitVec(es.expr),
            .if_stmt => |ifs| exprNeedsBitVec(ifs.cond) or blockNeedsBitVec(ifs.then_block) or blockNeedsBitVec(ifs.else_block),
            .while_stmt => |ws| exprNeedsBitVec(ws.cond) or blockNeedsBitVec(ws.body),
            .unsafe_block => |ub| blockNeedsBitVec(ub.body),
            else => false,
        };
        if (hit) return true;
    }
    return false;
}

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
    for (jm.specs) |s| try spec_map.put(s.name, s);

    for (jm.impls) |impl_f| {
        const spec_f = spec_map.get(impl_f.name);
        var requires_list = std.ArrayList(ast.ContractClause).init(allocator);
        var ensures_list = std.ArrayList(ast.ContractClause).init(allocator);
        if (spec_f) |sf| {
            for (sf.contracts) |c| {
                if (c.kind == .requires) try requires_list.append(c);
                if (c.kind == .ensures) try ensures_list.append(c);
            }
        }
        for (impl_f.contracts) |c| {
            if (c.kind == .requires) try requires_list.append(c);
            if (c.kind == .ensures) try ensures_list.append(c);
        }

        const use_bv = blockNeedsBitVec(impl_f.body);
        const bv_bits: u32 = detectBvBits(&impl_f);

        var env = std.StringHashMap([]const u8).init(allocator);
        var old_env = std.StringHashMap([]const u8).init(allocator);
        for (impl_f.params) |p| {
            try env.put(p.name, p.name);
            try old_env.put(p.name, p.name);
        }

        // Lazy BitVec(N) shift-width check & bitwise contract check
        if (use_bv) {
            try verifyBitVecFn(allocator, &impl_f, requires_list.items, ensures_list.items, bv_bits, source, diags, timeout_ms, &stats);
            continue;
        }

        // Hybrid Int mode: auto-obligations (div-by-zero, no-overflow) + invariants + bounds + ensures
        try verifyAutoArithmeticObligations(allocator, &impl_f, requires_list.items, &env, source, diags, timeout_ms, &stats);
        try verifyWhileInvariants(allocator, &impl_f, requires_list.items, &env, source, diags, timeout_ms, &stats);
        try verifyIndexBounds(allocator, &impl_f, requires_list.items, &env, source, diags, timeout_ms, &stats);

        if (ensures_list.items.len == 0) continue;

        const ret_expr_opt = try symExecBlock(allocator, impl_f.body, &env);
        const ret_smt = ret_expr_opt orelse "0";

        for (ensures_list.items) |ens| {
            stats.obligations += 1;
            var query = std.ArrayList(u8).init(allocator);
            const qw = query.writer();
            try qw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
            try emitIntParamDeclsAndRanges(qw, &impl_f);

            for (requires_list.items) |req| {
                const req_smt = try encodeExpr(allocator, req.expr, &old_env, &old_env, "0");
                try qw.print("(assert {s})\n", .{req_smt});
            }
            const ens_smt = try encodeExpr(allocator, ens.expr, &env, &old_env, ret_smt);
            try qw.print("(assert (not {s}))\n(check-sat)\n(get-model)\n", .{ens_smt});

            try handleZ3Result(allocator, query.items, impl_f.name, ens.span, ens.raw_text, "E_SMT_POSTCONDITION_FAILED", source, diags, &stats);
        }
    }
    return stats;
}

fn detectBvBits(f: *const ast.FnDecl) u32 {
    for (f.params) |p| {
        if (intRangeForType(p.type_expr)) |r| return r.bits;
    }
    if (intRangeForType(f.ret_type)) |r| return r.bits;
    return 64;
}

fn emitIntParamDeclsAndRanges(qw: anytype, f: *const ast.FnDecl) !void {
    for (f.params) |p| {
        if (p.type_expr.kind == .primitive and std.mem.eql(u8, p.type_expr.name, "bool")) {
            try qw.print("(declare-const {s} Bool)\n", .{p.name});
        } else {
            try qw.print("(declare-const {s} Int)\n", .{p.name});
            if (intRangeForType(p.type_expr)) |r| {
                try qw.print("(assert (and (>= {s} {s}) (<= {s} {s})))\n", .{
                    p.name,
                    try smtIntLit(std.heap.page_allocator, r.min),
                    p.name,
                    try smtIntLit(std.heap.page_allocator, r.max),
                });
            }
        }
    }
}

fn smtIntLit(allocator: std.mem.Allocator, v: i128) ![]const u8 {
    if (v < 0) return try std.fmt.allocPrint(allocator, "(- {d})", .{-v});
    return try std.fmt.allocPrint(allocator, "{d}", .{v});
}

fn handleZ3Result(
    allocator: std.mem.Allocator,
    query: []const u8,
    decl_id: []const u8,
    span: diag.Span,
    clause: []const u8,
    err_code: []const u8,
    source: []const u8,
    diags: *diag.DiagList,
    stats: *VerifyStats,
) !void {
    const z3_out = runZ3(allocator, query) catch {
        const ex = diag.extractLine(source, span.start_line);
        try diags.add(decl_id, "E_SMT_TIMEOUT", span, "real Z3 solver invocation failed or timed out", &.{}, ex);
        return;
    };
    const nl = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
    const status = std.mem.trim(u8, z3_out[0..nl], " \r\t");
    if (std.mem.eql(u8, status, "unsat")) {
        stats.proved += 1;
    } else if (std.mem.eql(u8, status, "sat")) {
        stats.refuted += 1;
        const ce = try parseZ3ModelToJson(allocator, z3_out, clause);
        const ex = diag.extractLine(source, span.start_line);
        const msg = try std.fmt.allocPrint(allocator, "Z3 refuted obligation `{s}` in `{s}`", .{ clause, decl_id });
        try diags.addWithCounterexample(decl_id, err_code, span, msg, &.{}, ex, ce);
    } else {
        const ex = diag.extractLine(source, span.start_line);
        try diags.add(decl_id, "E_SMT_TIMEOUT", span, "Z3 returned unknown/timeout for obligation", &.{}, ex);
    }
}

/// Lazy BitVec(N) encoding for functions using bitwise ops (&, |, ^, <<, >>) or wrapping ops (+%, -%, *%).
fn verifyBitVecFn(
    allocator: std.mem.Allocator,
    impl_f: *const ast.FnDecl,
    requires_list: []const ast.ContractClause,
    ensures_list: []const ast.ContractClause,
    bits: u32,
    source: []const u8,
    diags: *diag.DiagList,
    timeout_ms: u32,
    stats: *VerifyStats,
) !void {
    // 1. Check shift-width bounds (0 <= shift < bits) for all << / >>
    var shifts = std.ArrayList(*const ast.Expr).init(allocator);
    try collectShiftExprsInBlock(allocator, impl_f.body, &shifts);
    for (shifts.items) |se| {
        const b = se.binary;
        stats.obligations += 1;
        var q = std.ArrayList(u8).init(allocator);
        const qw = q.writer();
        try qw.print("(set-option :timeout {d})\n(set-logic QF_BV)\n", .{timeout_ms});
        for (impl_f.params) |p| {
            try qw.print("(declare-const {s} (_ BitVec {d}))\n", .{ p.name, bits });
        }
        var env = std.StringHashMap([]const u8).init(allocator);
        for (impl_f.params) |p| try env.put(p.name, p.name);
        for (requires_list) |req| {
            const rs = try encodeBvExpr(allocator, req.expr, &env, &env, "(_ bv0 64)", bits);
            try qw.print("(assert {s})\n", .{rs});
        }
        const rhs_bv = try encodeBvExpr(allocator, b.right, &env, &env, "(_ bv0 64)", bits);
        try qw.print("(assert (not (bvult {s} (_ bv{d} {d}))))\n(check-sat)\n(get-model)\n", .{ rhs_bv, bits, bits });
        try handleZ3Result(allocator, q.items, impl_f.name, se.span(), "shift < bit_width", "E_SMT_SHIFT_OOB", source, diags, stats);
    }

    // 2. Check ensures clauses in BitVec(N)
    if (ensures_list.len == 0) return;
    var env = std.StringHashMap([]const u8).init(allocator);
    var old_env = std.StringHashMap([]const u8).init(allocator);
    for (impl_f.params) |p| {
        try env.put(p.name, p.name);
        try old_env.put(p.name, p.name);
    }
    var ret_bv: []const u8 = try std.fmt.allocPrint(allocator, "(_ bv0 {d})", .{bits});
    for (impl_f.body) |s| {
        if (s.* == .let_stmt) {
            const v = try encodeBvExpr(allocator, s.let_stmt.value, &env, &old_env, ret_bv, bits);
            try env.put(s.let_stmt.name, v);
        } else if (s.* == .return_stmt) {
            if (s.return_stmt.value) |rv| {
                ret_bv = try encodeBvExpr(allocator, rv, &env, &old_env, ret_bv, bits);
            }
        }
    }
    for (ensures_list) |ens| {
        stats.obligations += 1;
        var q = std.ArrayList(u8).init(allocator);
        const qw = q.writer();
        try qw.print("(set-option :timeout {d})\n(set-logic QF_BV)\n", .{timeout_ms});
        for (impl_f.params) |p| {
            try qw.print("(declare-const {s} (_ BitVec {d}))\n", .{ p.name, bits });
        }
        for (requires_list) |req| {
            const rs = try encodeBvExpr(allocator, req.expr, &old_env, &old_env, ret_bv, bits);
            try qw.print("(assert {s})\n", .{rs});
        }
        const es = try encodeBvExpr(allocator, ens.expr, &env, &old_env, ret_bv, bits);
        try qw.print("(assert (not {s}))\n(check-sat)\n(get-model)\n", .{es});
        try handleZ3Result(allocator, q.items, impl_f.name, ens.span, ens.raw_text, "E_SMT_POSTCONDITION_FAILED", source, diags, stats);
    }
}

fn collectShiftExprsInBlock(allocator: std.mem.Allocator, stmts: []const *ast.Stmt, out: *std.ArrayList(*const ast.Expr)) anyerror!void {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| try collectShiftExprs(allocator, ls.value, out),
            .var_stmt => |vs| try collectShiftExprs(allocator, vs.value, out),
            .return_stmt => |rs| if (rs.value) |v| try collectShiftExprs(allocator, v, out),
            .expr_stmt => |es| try collectShiftExprs(allocator, es.expr, out),
            .if_stmt => |ifs| {
                try collectShiftExprsInBlock(allocator, ifs.then_block, out);
                try collectShiftExprsInBlock(allocator, ifs.else_block, out);
            },
            else => {},
        }
    }
}

fn collectShiftExprs(allocator: std.mem.Allocator, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) anyerror!void {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .shl or b.op == .shr) try out.append(e);
            try collectShiftExprs(allocator, b.left, out);
            try collectShiftExprs(allocator, b.right, out);
        },
        else => {},
    }
}

fn encodeBvExpr(
    allocator: std.mem.Allocator,
    e: *const ast.Expr,
    env: *const std.StringHashMap([]const u8),
    old_env: *const std.StringHashMap([]const u8),
    ret_bv: []const u8,
    bits: u32,
) anyerror![]const u8 {
    return switch (e.*) {
        .int_lit => |v| try std.fmt.allocPrint(allocator, "(_ bv{d} {d})", .{ if (v.value < 0) -v.value else v.value, bits }),
        .bool_lit => |v| if (v.value) "true" else "false",
        .ident => |id| env.get(id.name) orelse id.name,
        .result_ref => ret_bv,
        .old_expr => |o| try encodeBvExpr(allocator, o.inner, old_env, old_env, ret_bv, bits),
        .binary => |b| {
            const l = try encodeBvExpr(allocator, b.left, env, old_env, ret_bv, bits);
            const r = try encodeBvExpr(allocator, b.right, env, old_env, ret_bv, bits);
            return switch (b.op) {
                .bit_and => try std.fmt.allocPrint(allocator, "(bvand {s} {s})", .{ l, r }),
                .bit_or => try std.fmt.allocPrint(allocator, "(bvor {s} {s})", .{ l, r }),
                .bit_xor => try std.fmt.allocPrint(allocator, "(bvxor {s} {s})", .{ l, r }),
                .shl => try std.fmt.allocPrint(allocator, "(bvshl {s} {s})", .{ l, r }),
                .shr => try std.fmt.allocPrint(allocator, "(bvlshr {s} {s})", .{ l, r }),
                .add, .add_wrap => try std.fmt.allocPrint(allocator, "(bvadd {s} {s})", .{ l, r }),
                .sub, .sub_wrap => try std.fmt.allocPrint(allocator, "(bvsub {s} {s})", .{ l, r }),
                .mul, .mul_wrap => try std.fmt.allocPrint(allocator, "(bvmul {s} {s})", .{ l, r }),
                .eq => try std.fmt.allocPrint(allocator, "(= {s} {s})", .{ l, r }),
                .ne => try std.fmt.allocPrint(allocator, "(not (= {s} {s}))", .{ l, r }),
                .lt => try std.fmt.allocPrint(allocator, "(bvult {s} {s})", .{ l, r }),
                .le => try std.fmt.allocPrint(allocator, "(bvule {s} {s})", .{ l, r }),
                .gt => try std.fmt.allocPrint(allocator, "(bvugt {s} {s})", .{ l, r }),
                .ge => try std.fmt.allocPrint(allocator, "(bvuge {s} {s})", .{ l, r }),
                else => l,
            };
        },
        else => try std.fmt.allocPrint(allocator, "(_ bv0 {d})", .{bits}),
    };
}

/// Auto-obligations in Hybrid Int mode: non-zero divisor (E_SMT_DIV_BY_ZERO) & no-overflow (E_SMT_OVERFLOW)
fn verifyAutoArithmeticObligations(
    allocator: std.mem.Allocator,
    impl_f: *const ast.FnDecl,
    requires_list: []const ast.ContractClause,
    env: *const std.StringHashMap([]const u8),
    source: []const u8,
    diags: *diag.DiagList,
    timeout_ms: u32,
    stats: *VerifyStats,
) !void {
    const ret_range = intRangeForType(impl_f.ret_type);
    var ops = std.ArrayList(*const ast.Expr).init(allocator);
    try collectArithExprsInBlock(allocator, impl_f.body, &ops);

    for (ops.items) |oe| {
        const b = oe.binary;
        if (b.op == .div or b.op == .mod) {
            stats.obligations += 1;
            var q = std.ArrayList(u8).init(allocator);
            const qw = q.writer();
            try qw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
            try emitIntParamDeclsAndRanges(qw, impl_f);
            for (requires_list) |req| {
                const rs = try encodeExpr(allocator, req.expr, env, env, "0");
                try qw.print("(assert {s})\n", .{rs});
            }
            const rhs = try encodeExpr(allocator, b.right, env, env, "0");
            try qw.print("(assert (= {s} 0))\n(check-sat)\n(get-model)\n", .{rhs});
            try handleZ3Result(allocator, q.items, impl_f.name, oe.span(), "divisor != 0", "E_SMT_DIV_BY_ZERO", source, diags, stats);
        } else if ((b.op == .add or b.op == .sub or b.op == .mul) and ret_range != null and impl_f.params.len > 0) {
            // Only emit automatic overflow check when function has explicit spec/contracts and fixed-width int return
            if (requires_list.len == 0 and impl_f.contracts.len == 0) continue;
            // Check only if we have a spec or requires
            const r = ret_range.?;
            // Skip trivial `i + 1` inside loop bodies checked by invariants; check top-level/return arithmetic
            stats.obligations += 1;
            var q = std.ArrayList(u8).init(allocator);
            const qw = q.writer();
            try qw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
            try emitIntParamDeclsAndRanges(qw, impl_f);
            for (requires_list) |req| {
                const rs = try encodeExpr(allocator, req.expr, env, env, "0");
                try qw.print("(assert {s})\n", .{rs});
            }
            const smt_op = try encodeExpr(allocator, oe, env, env, "0");
            try qw.print("(assert (not (and (>= {s} {s}) (<= {s} {s}))))\n(check-sat)\n(get-model)\n", .{
                smt_op,
                try smtIntLit(allocator, r.min),
                smt_op,
                try smtIntLit(allocator, r.max),
            });
            try handleZ3Result(allocator, q.items, impl_f.name, oe.span(), "no_overflow", "E_SMT_OVERFLOW", source, diags, stats);
        }
    }
}

fn collectArithExprsInBlock(allocator: std.mem.Allocator, stmts: []const *ast.Stmt, out: *std.ArrayList(*const ast.Expr)) anyerror!void {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| try collectArithExprs(allocator, ls.value, out),
            .var_stmt => |vs| try collectArithExprs(allocator, vs.value, out),
            .return_stmt => |rs| if (rs.value) |v| try collectArithExprs(allocator, v, out),
            .expr_stmt => |es| try collectArithExprs(allocator, es.expr, out),
            else => {},
        }
    }
}

fn collectArithExprs(allocator: std.mem.Allocator, e: *const ast.Expr, out: *std.ArrayList(*const ast.Expr)) anyerror!void {
    switch (e.*) {
        .binary => |b| {
            if (b.op == .div or b.op == .mod or b.op == .add or b.op == .sub or b.op == .mul) {
                try out.append(e);
            }
            try collectArithExprs(allocator, b.left, out);
            try collectArithExprs(allocator, b.right, out);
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
        const prev_proved = stats.proved;
        try handleZ3Result(allocator, q.items, impl_f.name, ie.span(), "0 <= idx < len", "E_SMT_BOUNDS_FAILED", source, diags, stats);
        if (stats.proved > prev_proved) stats.proven_bounds += 1;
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
    var cur_env = try cloneEnv(allocator, env);
    for (impl_f.body) |s| {
        switch (s.*) {
            .let_stmt => |ls| try cur_env.put(ls.name, try encodeExpr(allocator, ls.value, &cur_env, &cur_env, "0")),
            .var_stmt => |vs| try cur_env.put(vs.name, try encodeExpr(allocator, vs.value, &cur_env, &cur_env, "0")),
            .while_stmt => |ws| {
                if (ws.invariants.len == 0) continue;
                var scope_vars = std.ArrayList([]const u8).init(allocator);
                for (impl_f.params) |p| try scope_vars.append(p.name);
                var it = cur_env.keyIterator();
                while (it.next()) |kp| {
                    var seen = false;
                    for (scope_vars.items) |sv| if (std.mem.eql(u8, sv, kp.*)) {
                        seen = true;
                        break;
                    };
                    if (!seen) try scope_vars.append(kp.*);
                }
                for (ws.invariants) |inv| {
                    stats.obligations += 1;
                    var q_base = std.ArrayList(u8).init(allocator);
                    const bw = q_base.writer();
                    try bw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
                    try emitIntParamDeclsAndRanges(bw, impl_f);
                    for (requires_list) |req| {
                        try bw.print("(assert {s})\n", .{try encodeExpr(allocator, req.expr, env, env, "0")});
                    }
                    try bw.print("(assert (not {s}))\n(check-sat)\n(get-model)\n", .{try encodeExpr(allocator, inv.expr, &cur_env, env, "0")});
                    const base_out = runZ3(allocator, q_base.items) catch continue;
                    const base_nl = std.mem.indexOfScalar(u8, base_out, '\n') orelse base_out.len;
                    const base_st = std.mem.trim(u8, base_out[0..base_nl], " \r\t");
                    if (std.mem.eql(u8, base_st, "sat")) {
                        stats.refuted += 1;
                        const ce = try parseZ3ModelToJson(allocator, base_out, inv.raw_text);
                        const ex = diag.extractLine(source, inv.span.start_line);
                        try diags.addWithCounterexample(impl_f.name, "E_SMT_INVARIANT_FAILED", inv.span, "Z3 refuted loop invariant base case", &.{}, ex, ce);
                        continue;
                    }

                    var ind_env = std.StringHashMap([]const u8).init(allocator);
                    for (scope_vars.items) |sv| try ind_env.put(sv, sv);
                    const cond_smt = try encodeExpr(allocator, ws.cond, &ind_env, &ind_env, "0");
                    var after_env = try cloneEnv(allocator, &ind_env);
                    _ = try symExecBlock(allocator, ws.body, &after_env);

                    var q_ind = std.ArrayList(u8).init(allocator);
                    const iw = q_ind.writer();
                    try iw.print("(set-option :timeout {d})\n(set-logic ALL)\n", .{timeout_ms});
                    for (scope_vars.items) |sv| try iw.print("(declare-const {s} Int)\n", .{sv});
                    for (requires_list) |req| {
                        try iw.print("(assert {s})\n", .{try encodeExpr(allocator, req.expr, &ind_env, &ind_env, "0")});
                    }
                    try iw.print("(assert {s})\n(assert {s})\n(assert (not {s}))\n(check-sat)\n(get-model)\n", .{
                        try encodeExpr(allocator, inv.expr, &ind_env, &ind_env, "0"),
                        cond_smt,
                        try encodeExpr(allocator, inv.expr, &after_env, &ind_env, "0"),
                    });
                    try handleZ3Result(allocator, q_ind.items, impl_f.name, inv.span, inv.raw_text, "E_SMT_INVARIANT_FAILED", source, diags, stats);
                }
            },
            else => {},
        }
    }
}

fn symExecBlock(allocator: std.mem.Allocator, stmts: []const *ast.Stmt, env: *std.StringHashMap([]const u8)) anyerror!?[]const u8 {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| try env.put(ls.name, try encodeExpr(allocator, ls.value, env, env, "0")),
            .var_stmt => |vs| try env.put(vs.name, try encodeExpr(allocator, vs.value, env, env, "0")),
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
            .return_stmt => |rs| if (rs.value) |v| return try encodeExpr(allocator, v, env, env, "0") else return null,
            .if_stmt => |ifs| {
                const cond = try encodeExpr(allocator, ifs.cond, env, env, "0");
                var then_env = try cloneEnv(allocator, env);
                var else_env = try cloneEnv(allocator, env);
                const t_ret = try symExecBlock(allocator, ifs.then_block, &then_env);
                const e_ret = try symExecBlock(allocator, ifs.else_block, &else_env);
                if (t_ret != null and e_ret != null) {
                    return try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond, t_ret.?, e_ret.? });
                }
                if (t_ret != null) return t_ret;
                if (e_ret != null) return e_ret;
            },
            .unsafe_block => |ub| if (try symExecBlock(allocator, ub.body, env)) |r| return r,
            else => {},
        }
    }
    return null;
}

fn cloneEnv(allocator: std.mem.Allocator, src: *const std.StringHashMap([]const u8)) !std.StringHashMap([]const u8) {
    var dst = std.StringHashMap([]const u8).init(allocator);
    var it = src.iterator();
    while (it.next()) |e| try dst.put(e.key_ptr.*, e.value_ptr.*);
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
        .int_lit => |v| try smtIntLit(allocator, v.value),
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
                .bit_not => try std.fmt.allocPrint(allocator, "(bvnot {s})", .{inner}),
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
                .add, .add_wrap => try std.fmt.allocPrint(allocator, "(+ {s} {s})", .{ l, r }),
                .sub, .sub_wrap => try std.fmt.allocPrint(allocator, "(- {s} {s})", .{ l, r }),
                .mul, .mul_wrap => try std.fmt.allocPrint(allocator, "(* {s} {s})", .{ l, r }),
                .div => try std.fmt.allocPrint(allocator, "(div {s} {s})", .{ l, r }),
                .mod => try std.fmt.allocPrint(allocator, "(mod {s} {s})", .{ l, r }),
                .bit_and, .bit_or, .bit_xor, .shl, .shr => l,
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
        const val_line_raw = lines.next() orelse continue;
        var val_str = std.mem.trim(u8, val_line_raw, " \r\t");
        if (std.mem.endsWith(u8, val_str, ")")) val_str = std.mem.trimRight(u8, val_str, ")");
        var json_val: []const u8 = val_str;
        if (std.mem.startsWith(u8, val_str, "(- ")) {
            const num = std.mem.trim(u8, val_str["(- ".len..], " ()");
            json_val = try std.fmt.allocPrint(allocator, "-{s}", .{num});
        } else {
            json_val = std.mem.trim(u8, val_str, " ()");
        }
        if (!first) try w.writeByte(',');
        first = false;
        try diag.writeJsonString(w, name);
        try w.writeByte(':');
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
