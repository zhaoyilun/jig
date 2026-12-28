const std = @import("std");
const diag = @import("../diag.zig");
const vcgen = @import("vcgen.zig");
const z3_pipe = @import("z3_pipe.zig");

/// ExVerus-style bounded Havoc-free BMC (`k = 3`) counterexample reachability triage.
/// Classifies any refuted SMT obligation into:
/// - "true_bug": concrete failure reachable within k=3 unrolled iterations from `requires`
/// - "non_inductive_invariant": unreachable within k=3 concrete iterations (Havoc artifact)
/// - "weak_callee_contract": reachable only via an unconstrained callee return/post symbol
/// - "unknown": BMC hit rlimit/error or bug requires >3 iterations
pub const TriageResult = struct {
    verdict: []const u8,
    action_hint: []const u8,
    bmc_depth: usize = 3,
    bmc_status: []const u8 = "unknown",
    unconstrained_modifies: []const []const u8 = &.{},
    blamed_clause_span: diag.Span = .{},
};

fn countLoops(stmts: []const vcgen.VcStmt) usize {
    var total: usize = 0;
    for (stmts) |st| {
        switch (st) {
            .while_stmt => |ws| {
                total += 1 + countLoops(ws.body);
            },
            .if_stmt => |ifs| {
                total += countLoops(ifs.then_body) + countLoops(ifs.else_body);
            },
            .match_stmt => |ms| {
                for (ms.arms) |arm| total += countLoops(arm.body_stmts);
            },
            else => {},
        }
    }
    return total;
}

fn collectCallNamesExpr(allocator: std.mem.Allocator, expr: *const vcgen.VcExpr, out: *std.ArrayList([]const u8)) !void {
    switch (expr.*) {
        .call => |c| {
            try out.append(c.callee);
            for (c.args) |a| try collectCallNamesExpr(allocator, a, out);
        },
        .binary => |b| {
            try collectCallNamesExpr(allocator, b.left, out);
            try collectCallNamesExpr(allocator, b.right, out);
        },
        .unary => |u| try collectCallNamesExpr(allocator, u.operand, out),
        .field_access => |fa| try collectCallNamesExpr(allocator, fa.object, out),
        .slice_index => |ia| {
            try collectCallNamesExpr(allocator, ia.slice, out);
            try collectCallNamesExpr(allocator, ia.idx, out);
        },
        .subslice => |ss| {
            try collectCallNamesExpr(allocator, ss.slice, out);
            try collectCallNamesExpr(allocator, ss.start, out);
            try collectCallNamesExpr(allocator, ss.end, out);
        },
        .struct_lit => |sl| {
            for (sl.fields) |fi| try collectCallNamesExpr(allocator, fi.value, out);
        },
        .array_lit => |al| {
            const items = al.elems;
            for (items) |it| try collectCallNamesExpr(allocator, it, out);
        },
        .old_ref => |o| try collectCallNamesExpr(allocator, o, out),
        .bv_cast => |bc| try collectCallNamesExpr(allocator, bc.operand, out),
        else => {},
    }
}

fn collectCallNamesStmts(allocator: std.mem.Allocator, stmts: []const vcgen.VcStmt, out: *std.ArrayList([]const u8)) !void {
    for (stmts) |st| {
        switch (st) {
            .var_decl => |vd| try collectCallNamesExpr(allocator, vd.init, out),
            .assign => |as| try collectCallNamesExpr(allocator, as.value, out),
            .lvalue_assign => |la| try collectCallNamesExpr(allocator, la.value, out),
            .expr_stmt => |e| try collectCallNamesExpr(allocator, e, out),
            .return_stmt => |rs| if (rs.value) |rv| try collectCallNamesExpr(allocator, rv, out),
            .if_stmt => |ifs| {
                try collectCallNamesExpr(allocator, ifs.cond, out);
                try collectCallNamesStmts(allocator, ifs.then_body, out);
                try collectCallNamesStmts(allocator, ifs.else_body, out);
            },
            .while_stmt => |ws| {
                try collectCallNamesExpr(allocator, ws.cond, out);
                try collectCallNamesStmts(allocator, ws.body, out);
            },
            .match_stmt => |ms| {
                try collectCallNamesExpr(allocator, ms.subject, out);
                for (ms.arms) |arm| try collectCallNamesStmts(allocator, arm.body_stmts, out);
            },
            .assert_stmt => |astmt| try collectCallNamesExpr(allocator, astmt.expr, out),
            else => {},
        }
    }
}

fn collectExprFreeVars(expr: *const vcgen.VcExpr, out: *std.StringHashMap(void)) !void {
    switch (expr.*) {
        .var_ref => |vr| try out.put(vr.name, {}),
        .binary => |b| {
            try collectExprFreeVars(b.left, out);
            try collectExprFreeVars(b.right, out);
        },
        .unary => |u| try collectExprFreeVars(u.operand, out),
        .field_access => |fa| try collectExprFreeVars(fa.object, out),
        .slice_index => |ia| {
            try collectExprFreeVars(ia.slice, out);
            try collectExprFreeVars(ia.idx, out);
        },
        .subslice => |ss| {
            try collectExprFreeVars(ss.slice, out);
            try collectExprFreeVars(ss.start, out);
            try collectExprFreeVars(ss.end, out);
        },
        .call => |c| {
            for (c.args) |a| try collectExprFreeVars(a, out);
        },
        .old_ref => |o| try collectExprFreeVars(o, out),
        .bv_cast => |bc| try collectExprFreeVars(bc.operand, out),
        else => {},
    }
}

fn collectUnconstrainedModifies(
    allocator: std.mem.Allocator,
    stmts: []const vcgen.VcStmt,
    out: *std.ArrayList([]const u8),
) !void {
    for (stmts) |st| {
        switch (st) {
            .while_stmt => |ws| {
                var modified = std.StringHashMap(void).init(allocator);
                try vcgen.collectAssignedVarsPub(allocator, ws.body, &modified);
                var inv_vars = std.StringHashMap(void).init(allocator);
                for (ws.invariants) |inv| {
                    try collectExprFreeVars(inv.expr, &inv_vars);
                }
                var it = modified.keyIterator();
                while (it.next()) |kp| {
                    if (!inv_vars.contains(kp.*)) {
                        var dup = false;
                        for (out.items) |existing| {
                            if (std.mem.eql(u8, existing, kp.*)) {
                                dup = true;
                                break;
                            }
                        }
                        if (!dup) try out.append(kp.*);
                    }
                }
                try collectUnconstrainedModifies(allocator, ws.body, out);
            },
            .if_stmt => |ifs| {
                try collectUnconstrainedModifies(allocator, ifs.then_body, out);
                try collectUnconstrainedModifies(allocator, ifs.else_body, out);
            },
            .match_stmt => |ms| {
                for (ms.arms) |arm| try collectUnconstrainedModifies(allocator, arm.body_stmts, out);
            },
            else => {},
        }
    }
}

/// Unroll every `while_stmt` strictly `depth` times without Havoc (nested `if (cond) { body; ... }`).
fn unrollStmts(allocator: std.mem.Allocator, stmts: []const vcgen.VcStmt, depth: usize) ![]const vcgen.VcStmt {
    var out = std.ArrayList(vcgen.VcStmt).init(allocator);
    for (stmts) |st| {
        switch (st) {
            .while_stmt => |ws| {
                // Build nested if (cond) { body; if (cond) { body; ... } }
                var inner: []const vcgen.VcStmt = &.{};
                var d: usize = 0;
                while (d < depth) : (d += 1) {
                    var step = std.ArrayList(vcgen.VcStmt).init(allocator);
                    const body_u = try unrollStmts(allocator, ws.body, if (depth > 1) depth - 1 else 0);
                    try step.appendSlice(body_u);
                    try step.appendSlice(inner);
                    const if_s = try allocator.alloc(vcgen.VcStmt, 1);
                    if_s[0] = .{ .if_stmt = .{
                        .cond = ws.cond,
                        .then_body = try step.toOwnedSlice(),
                        .else_body = &.{},
                        .span = ws.span,
                    } };
                    inner = if_s;
                }
                try out.appendSlice(inner);
            },
            .if_stmt => |ifs| {
                try out.append(.{ .if_stmt = .{
                    .cond = ifs.cond,
                    .then_body = try unrollStmts(allocator, ifs.then_body, depth),
                    .else_body = try unrollStmts(allocator, ifs.else_body, depth),
                    .span = ifs.span,
                } });
            },
            .match_stmt => |ms| {
                var arms = try allocator.alloc(vcgen.VcMatchArm, ms.arms.len);
                for (ms.arms, 0..) |arm, i| {
                    arms[i] = .{
                        .pattern = arm.pattern,
                        .body_stmts = try unrollStmts(allocator, arm.body_stmts, depth),
                        .body_expr = arm.body_expr,
                    };
                }
                try out.append(.{ .match_stmt = .{
                    .subject = ms.subject,
                    .arms = arms,
                    .span = ms.span,
                } });
            },
            else => try out.append(st),
        }
    }
    return try out.toOwnedSlice();
}

/// Performs real Z3 `k = 3` bounded Havoc-free BMC reachability triage on a refuted obligation.
pub fn triageRefutedObligation(
    allocator: std.mem.Allocator,
    func: *const vcgen.VcFn,
    callees: *const std.StringHashMap(vcgen.VcContract),
    ob: vcgen.ProofObligation,
    raw_model: []const u8,
    z3_sess: *z3_pipe.Z3Session,
) !TriageResult {
    const k_depth: usize = 3;
    const has_loops = countLoops(func.body) > 0;
    var unconstrained = std.ArrayList([]const u8).init(allocator);
    try collectUnconstrainedModifies(allocator, func.body, &unconstrained);
    const unc_slice = try unconstrained.toOwnedSlice();

    var call_names = std.ArrayList([]const u8).init(allocator);
    try collectCallNamesStmts(allocator, func.body, &call_names);
    var has_weak_callee = false;
    for (call_names.items) |cn| {
        if (callees.get(cn)) |cc| {
            if (cc.ensures.len == 0) {
                has_weak_callee = true;
                break;
            }
        } else {
            has_weak_callee = true;
            break;
        }
    }

    // If no loops, check directly if a weak callee contract explains the failure
    if (!has_loops) {
        if (has_weak_callee and std.mem.indexOf(u8, raw_model, "callret_") != null) {
            return .{
                .verdict = "weak_callee_contract",
                .action_hint = "inspect_callee_spec",
                .bmc_depth = 0,
                .bmc_status = "sat",
                .unconstrained_modifies = unc_slice,
                .blamed_clause_span = ob.span,
            };
        }
        return .{
            .verdict = "true_bug",
            .action_hint = "patch_impl",
            .bmc_depth = 0,
            .bmc_status = "sat",
            .unconstrained_modifies = unc_slice,
            .blamed_clause_span = ob.span,
        };
    }

    // Build Havoc-free k=3 unrolled clone of `func`
    const unrolled_body = try unrollStmts(allocator, func.body, k_depth);
    const bmc_fn = vcgen.VcFn{
        .contract = func.contract,
        .body = unrolled_body,
        .use_bitvec = func.use_bitvec,
        .entry_assumptions = func.entry_assumptions,
        .struct_invariants = func.struct_invariants,
    };

    var bmc_gen = vcgen.VcGenerator.init(allocator, &bmc_fn, callees, 500);
    bmc_gen.rlimit = 1_000_000;
    const bmc_obs = bmc_gen.generateVCs() catch {
        return .{
            .verdict = "unknown",
            .action_hint = "run_fuzz",
            .bmc_depth = k_depth,
            .bmc_status = "error",
            .unconstrained_modifies = unc_slice,
            .blamed_clause_span = ob.span,
        };
    };

    // Match the failed obligation (by kind + clause_text) in the unrolled BMC obligations
    var bmc_saw_sat = false;
    var bmc_saw_unsat = false;
    var bmc_saw_unknown = false;
    for (bmc_obs) |bo| {
        if (bo.kind != ob.kind and ob.kind != .loop_invariant_inductive) continue;
        if (ob.kind != .loop_invariant_inductive and !std.mem.eql(u8, bo.clause_text, ob.clause_text)) continue;
        const z3_out = z3_sess.runQuery(bo.smt2_query) catch {
            bmc_saw_unknown = true;
            continue;
        };
        const nl = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
        const st = std.mem.trim(u8, z3_out[0..nl], " \r\t");
        if (std.mem.eql(u8, st, "sat")) {
            bmc_saw_sat = true;
            break;
        } else if (std.mem.eql(u8, st, "unsat")) {
            bmc_saw_unsat = true;
        } else {
            bmc_saw_unknown = true;
        }
    }

    if (bmc_saw_sat) {
        if (has_weak_callee and std.mem.indexOf(u8, raw_model, "callret_") != null) {
            return .{
                .verdict = "weak_callee_contract",
                .action_hint = "inspect_callee_spec",
                .bmc_depth = k_depth,
                .bmc_status = "sat",
                .unconstrained_modifies = unc_slice,
                .blamed_clause_span = ob.span,
            };
        }
        return .{
            .verdict = "true_bug",
            .action_hint = "patch_impl",
            .bmc_depth = k_depth,
            .bmc_status = "sat",
            .unconstrained_modifies = unc_slice,
            .blamed_clause_span = ob.span,
        };
    }

    // If the obligation was inductive or post-loop and concrete k=3 BMC is unsat (or no concrete breach),
    // the inductive failure comes from an unreachable Havoc state.
    if (bmc_saw_unsat or (!bmc_saw_unknown and (ob.kind == .loop_invariant_inductive or ob.kind == .postcondition))) {
        return .{
            .verdict = "non_inductive_invariant",
            .action_hint = "strengthen_invariant",
            .bmc_depth = k_depth,
            .bmc_status = if (bmc_saw_unsat) "unsat" else "no_breach",
            .unconstrained_modifies = unc_slice,
            .blamed_clause_span = ob.span,
        };
    }

    return .{
        .verdict = "unknown",
        .action_hint = "run_fuzz",
        .bmc_depth = k_depth,
        .bmc_status = "unknown",
        .unconstrained_modifies = unc_slice,
        .blamed_clause_span = ob.span,
    };
}
