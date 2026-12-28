const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const sema = @import("sema.zig");

/// Pure, fuel-bounded compile-time evaluator (Spec 16 §2.1, M38 T38.1).
/// Runs post-Sema and folds `comptime` expressions and `const` initializers into
/// typed constant AST literals visible identically to `tir_lower`, `vcgen`, and all backends.
pub const DEFAULT_MAX_STEPS: u64 = 100_000;
pub const DEFAULT_MAX_EMBED_BYTES: usize = 16 * 1024 * 1024;

pub const CfgTarget = struct {
    os: []const u8,
    arch: []const u8,
    backend: []const u8,
    freestanding: bool = false,
    debug: bool = false,
};

pub fn evalCfgPred(cfg: CfgTarget, key: []const u8, val: ?[]const u8) bool {
    if (std.mem.eql(u8, key, "os")) {
        return if (val) |v| std.mem.eql(u8, cfg.os, v) else false;
    } else if (std.mem.eql(u8, key, "arch")) {
        return if (val) |v| std.mem.eql(u8, cfg.arch, v) else false;
    } else if (std.mem.eql(u8, key, "backend")) {
        return if (val) |v| std.mem.eql(u8, cfg.backend, v) else false;
    } else if (std.mem.eql(u8, key, "freestanding")) {
        return cfg.freestanding;
    } else if (std.mem.eql(u8, key, "debug")) {
        return cfg.debug;
    }
    return false;
}

fn pruneCfgExpr(expr: *ast.Expr, cfg: CfgTarget) void {
    switch (expr.*) {
        .cfg_expr => |ce| {
            expr.* = .{ .bool_lit = .{ .value = evalCfgPred(cfg, ce.key, ce.value), .span = ce.span } };
        },
        .comptime_expr => |ce| {
            if (ce.expr) |inner| pruneCfgExpr(inner, cfg);
            for (ce.stmts) |st| pruneCfgStmt(st, cfg);
        },
        .unary => |u| pruneCfgExpr(u.operand, cfg),
        .binary => |b| {
            pruneCfgExpr(b.left, cfg);
            pruneCfgExpr(b.right, cfg);
        },
        .as_expr => |ae| pruneCfgExpr(ae.value, cfg),
        .bit_builtin => |bb| pruneCfgExpr(bb.operand, cfg),
        .call => |c| {
            for (c.args) |a| pruneCfgExpr(a, cfg);
        },
        .index => |ix| {
            pruneCfgExpr(ix.object, cfg);
            pruneCfgExpr(ix.idx, cfg);
        },
        .field => |fa| pruneCfgExpr(fa.object, cfg),
        .slice_expr => |se| {
            pruneCfgExpr(se.object, cfg);
            pruneCfgExpr(se.start, cfg);
            pruneCfgExpr(se.end, cfg);
        },
        .array_lit => |al| {
            for (al.elems) |el| pruneCfgExpr(el, cfg);
        },
        .struct_init => |si| {
            for (si.fields) |fld| pruneCfgExpr(fld.value, cfg);
        },
        .try_expr => |te| pruneCfgExpr(te.operand, cfg),
        .catch_expr => |ce| {
            pruneCfgExpr(ce.operand, cfg);
            if (ce.fallback_expr) |fe| pruneCfgExpr(fe, cfg);
            for (ce.fallback_stmts) |st| pruneCfgStmt(st, cfg);
        },
        else => {},
    }
}

fn pruneCfgStmt(stmt: *ast.Stmt, cfg: CfgTarget) void {
    switch (stmt.*) {
        .if_stmt => |is| {
            if (is.cond.* == .cfg_expr) {
                const ce = is.cond.cfg_expr;
                const taken = evalCfgPred(cfg, ce.key, ce.value);
                const chosen = if (taken) is.then_block else is.else_block;
                for (chosen) |s| pruneCfgStmt(s, cfg);
                stmt.* = .{ .block_stmt = .{ .stmts = chosen, .span = is.span } };
                return;
            }
            pruneCfgExpr(is.cond, cfg);
            for (is.then_block) |s| pruneCfgStmt(s, cfg);
            for (is.else_block) |s| pruneCfgStmt(s, cfg);
        },
        .let_stmt => |ls| pruneCfgExpr(ls.value, cfg),
        .var_stmt => |vs| pruneCfgExpr(vs.value, cfg),
        .assign_stmt => |as| {
            pruneCfgExpr(as.target, cfg);
            pruneCfgExpr(as.value, cfg);
        },
        .return_stmt => |rs| {
            if (rs.value) |v| pruneCfgExpr(v, cfg);
        },
        .while_stmt => |ws| {
            pruneCfgExpr(ws.cond, cfg);
            for (ws.body) |s| pruneCfgStmt(s, cfg);
        },
        .block_stmt => |bs| {
            for (bs.stmts) |s| pruneCfgStmt(s, cfg);
        },
        .expr_stmt => |es| pruneCfgExpr(es.expr, cfg),
        .with_stmt => |ws| {
            pruneCfgExpr(ws.call, cfg);
            for (ws.body) |s| pruneCfgStmt(s, cfg);
        },
        .defer_stmt => |ds| {
            for (ds.body) |s| pruneCfgStmt(s, cfg);
        },
        .errdefer_stmt => |es| {
            for (es.body) |s| pruneCfgStmt(s, cfg);
        },
        .assert_stmt => |as| pruneCfgExpr(as.cond, cfg),
        else => {},
    }
}

/// Static @cfg(...) pruning (Spec 16 §2.2, M38 T38.2).
/// Runs BEFORE Sema, TIR lowering, and monomorphization so untaken platform branches
/// are completely eliminated and never type-checked or linked.
pub fn pruneCfgInModule(module: *const ast.Module, cfg: CfgTarget) void {
    for (module.decls) |d| {
        switch (d) {
            .const_decl => |cd| pruneCfgExpr(cd.value, cfg),
            .impl_fn => |f| {
                for (f.body) |st| pruneCfgStmt(st, cfg);
            },
            .test_decl, .bench_decl => |td| {
                for (td.body) |st| pruneCfgStmt(st, cfg);
            },
            else => {},
        }
    }
}

fn isPathContained(ws_real: []const u8, candidate_real: []const u8) bool {
    if (std.mem.eql(u8, ws_real, candidate_real)) return true;
    if (candidate_real.len > ws_real.len and std.mem.startsWith(u8, candidate_real, ws_real)) {
        if (ws_real.len == 1 and ws_real[0] == '/') return true;
        return candidate_real[ws_real.len] == '/';
    }
    return false;
}

fn resolveEmbedExpr(
    allocator: std.mem.Allocator,
    decl_id: []const u8,
    expr: *ast.Expr,
    decl_dir: []const u8,
    ws_real: []const u8,
    max_embed_bytes: usize,
    diags: *diag.DiagList,
) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .embed_file_expr => |*ef| {
            if (std.fs.path.isAbsolute(ef.path_raw)) {
                const msg = try std.fmt.allocPrint(allocator, "@embedFile path '{s}' must be relative and stay inside workspace root", .{ef.path_raw});
                try diags.add(decl_id, "E_EMBED_PATH_ESCAPE", ef.span, msg, &.{}, "");
                return;
            }
            const joined = try std.fs.path.join(allocator, &[_][]const u8{ decl_dir, ef.path_raw });
            const target_real = std.fs.cwd().realpathAlloc(allocator, joined) catch {
                // Path does not exist or cannot be canonicalized; check if it attempts traversal/escape.
                const msg = try std.fmt.allocPrint(allocator, "@embedFile path '{s}' escapes workspace root or does not exist", .{ef.path_raw});
                try diags.add(decl_id, "E_EMBED_PATH_ESCAPE", ef.span, msg, &.{}, "");
                return;
            };
            if (!isPathContained(ws_real, target_real)) {
                const msg = try std.fmt.allocPrint(allocator, "@embedFile path '{s}' resolves to '{s}' outside workspace root '{s}'", .{ ef.path_raw, target_real, ws_real });
                try diags.add(decl_id, "E_EMBED_PATH_ESCAPE", ef.span, msg, &.{}, "");
                return;
            }
            const bytes = std.fs.cwd().readFileAlloc(allocator, target_real, max_embed_bytes) catch |err| {
                const code = if (err == error.FileTooBig) "E_EMBED_PATH_ESCAPE" else "E_EMBED_PATH_ESCAPE";
                const msg = try std.fmt.allocPrint(allocator, "@embedFile failed to read '{s}' (max {d} bytes): {s}", .{ ef.path_raw, max_embed_bytes, @errorName(err) });
                try diags.add(decl_id, code, ef.span, msg, &.{}, "");
                return;
            };
            ef.bytes = bytes;
        },
        .comptime_expr => |ce| {
            if (ce.expr) |inner| try resolveEmbedExpr(allocator, decl_id, inner, decl_dir, ws_real, max_embed_bytes, diags);
            for (ce.stmts) |st| try resolveEmbedStmt(allocator, decl_id, st, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .unary => |u| try resolveEmbedExpr(allocator, decl_id, u.operand, decl_dir, ws_real, max_embed_bytes, diags),
        .binary => |b| {
            try resolveEmbedExpr(allocator, decl_id, b.left, decl_dir, ws_real, max_embed_bytes, diags);
            try resolveEmbedExpr(allocator, decl_id, b.right, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .as_expr => |ae| try resolveEmbedExpr(allocator, decl_id, ae.value, decl_dir, ws_real, max_embed_bytes, diags),
        .bit_builtin => |bb| try resolveEmbedExpr(allocator, decl_id, bb.operand, decl_dir, ws_real, max_embed_bytes, diags),
        .call => |c| {
            for (c.args) |a| try resolveEmbedExpr(allocator, decl_id, a, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .index => |ix| {
            try resolveEmbedExpr(allocator, decl_id, ix.object, decl_dir, ws_real, max_embed_bytes, diags);
            try resolveEmbedExpr(allocator, decl_id, ix.idx, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .field => |fa| try resolveEmbedExpr(allocator, decl_id, fa.object, decl_dir, ws_real, max_embed_bytes, diags),
        .slice_expr => |se| {
            try resolveEmbedExpr(allocator, decl_id, se.object, decl_dir, ws_real, max_embed_bytes, diags);
            try resolveEmbedExpr(allocator, decl_id, se.start, decl_dir, ws_real, max_embed_bytes, diags);
            try resolveEmbedExpr(allocator, decl_id, se.end, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .array_lit => |al| {
            for (al.elems) |el| try resolveEmbedExpr(allocator, decl_id, el, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .struct_init => |si| {
            for (si.fields) |fld| try resolveEmbedExpr(allocator, decl_id, fld.value, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .try_expr => |te| try resolveEmbedExpr(allocator, decl_id, te.operand, decl_dir, ws_real, max_embed_bytes, diags),
        .catch_expr => |ce| {
            try resolveEmbedExpr(allocator, decl_id, ce.operand, decl_dir, ws_real, max_embed_bytes, diags);
            if (ce.fallback_expr) |fe| try resolveEmbedExpr(allocator, decl_id, fe, decl_dir, ws_real, max_embed_bytes, diags);
            for (ce.fallback_stmts) |st| try resolveEmbedStmt(allocator, decl_id, st, decl_dir, ws_real, max_embed_bytes, diags);
        },
        else => {},
    }
}

fn resolveEmbedStmt(
    allocator: std.mem.Allocator,
    decl_id: []const u8,
    stmt: *ast.Stmt,
    decl_dir: []const u8,
    ws_real: []const u8,
    max_embed_bytes: usize,
    diags: *diag.DiagList,
) std.mem.Allocator.Error!void {
    switch (stmt.*) {
        .let_stmt => |ls| try resolveEmbedExpr(allocator, decl_id, ls.value, decl_dir, ws_real, max_embed_bytes, diags),
        .var_stmt => |vs| try resolveEmbedExpr(allocator, decl_id, vs.value, decl_dir, ws_real, max_embed_bytes, diags),
        .assign_stmt => |as| {
            try resolveEmbedExpr(allocator, decl_id, as.target, decl_dir, ws_real, max_embed_bytes, diags);
            try resolveEmbedExpr(allocator, decl_id, as.value, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .return_stmt => |rs| {
            if (rs.value) |v| try resolveEmbedExpr(allocator, decl_id, v, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .if_stmt => |is| {
            try resolveEmbedExpr(allocator, decl_id, is.cond, decl_dir, ws_real, max_embed_bytes, diags);
            for (is.then_block) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
            for (is.else_block) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .while_stmt => |ws| {
            try resolveEmbedExpr(allocator, decl_id, ws.cond, decl_dir, ws_real, max_embed_bytes, diags);
            for (ws.body) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .block_stmt => |bs| {
            for (bs.stmts) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .expr_stmt => |es| try resolveEmbedExpr(allocator, decl_id, es.expr, decl_dir, ws_real, max_embed_bytes, diags),
        .with_stmt => |ws| {
            try resolveEmbedExpr(allocator, decl_id, ws.call, decl_dir, ws_real, max_embed_bytes, diags);
            for (ws.body) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .defer_stmt => |ds| {
            for (ds.body) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .errdefer_stmt => |es| {
            for (es.body) |s| try resolveEmbedStmt(allocator, decl_id, s, decl_dir, ws_real, max_embed_bytes, diags);
        },
        .assert_stmt => |as| try resolveEmbedExpr(allocator, decl_id, as.cond, decl_dir, ws_real, max_embed_bytes, diags),
        else => {},
    }
}

/// Workspace-jailed @embedFile resolution (Spec 16 §2.4, M38 T38.4).
pub fn resolveEmbedFiles(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    file_path: []const u8,
    workspace_root: []const u8,
    max_embed_bytes: usize,
    diags: *diag.DiagList,
) std.mem.Allocator.Error!void {
    const ws_real = std.fs.cwd().realpathAlloc(allocator, workspace_root) catch workspace_root;
    const decl_dir = std.fs.path.dirname(file_path) orelse ".";
    for (module.decls) |d| {
        switch (d) {
            .const_decl => |cd| try resolveEmbedExpr(allocator, cd.name, cd.value, decl_dir, ws_real, max_embed_bytes, diags),
            .impl_fn => |f| {
                for (f.body) |st| try resolveEmbedStmt(allocator, f.name, st, decl_dir, ws_real, max_embed_bytes, diags);
            },
            .test_decl, .bench_decl => |td| {
                for (td.body) |st| try resolveEmbedStmt(allocator, td.name, st, decl_dir, ws_real, max_embed_bytes, diags);
            },
            else => {},
        }
    }
}

const CtField = struct {
    name: []const u8,
    val: CtVal,
};

pub const CtVal = union(enum) {
    int_val: i128,
    float_val: f64,
    bool_val: bool,
    str_val: []const u8,
    array_val: []CtVal,
    struct_val: struct {
        type_name: []const u8,
        fields: []CtField,
    },
    void_val,
};

const EvalError = error{
    StepLimit,
    ImpureCall,
    Unsupported,
    OutOfMemory,
};

const FlowSignal = enum {
    none,
    returned,
    broke,
    continued,
};

const EvalResult = struct {
    val: CtVal = .void_val,
    flow: FlowSignal = .none,
};

const Evaluator = struct {
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    typed: *sema.TypedModule,
    diags: *diag.DiagList,
    steps_left: u64,
    max_steps: u64,
    fn_map: std.StringHashMap(*const ast.FnDecl),
    spec_map: std.StringHashMap(*const ast.FnDecl),
    const_map: std.StringHashMap(CtVal),
    reported_error: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        module: *const ast.Module,
        typed: *sema.TypedModule,
        diags: *diag.DiagList,
        max_steps: u64,
    ) !Evaluator {
        var fn_map = std.StringHashMap(*const ast.FnDecl).init(allocator);
        var spec_map = std.StringHashMap(*const ast.FnDecl).init(allocator);
        for (module.decls) |*d| {
            switch (d.*) {
                .impl_fn => |*f| try fn_map.put(f.name, f),
                .spec_fn => |*sf| try spec_map.put(sf.name, sf),
                else => {},
            }
        }
        return .{
            .allocator = allocator,
            .module = module,
            .typed = typed,
            .diags = diags,
            .steps_left = max_steps,
            .max_steps = max_steps,
            .fn_map = fn_map,
            .spec_map = spec_map,
            .const_map = std.StringHashMap(CtVal).init(allocator),
        };
    }

    fn tick(self: *Evaluator, decl_id: []const u8, span: diag.Span) EvalError!void {
        if (self.steps_left == 0) {
            if (!self.reported_error) {
                self.reported_error = true;
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "comptime evaluation exceeded deterministic step limit ({d} steps); increase with --comptime-max-steps=<N> or fix infinite loop",
                    .{self.max_steps},
                );
                try self.diags.add(decl_id, "E_COMPTIME_STEP_LIMIT", span, msg, &.{}, "");
            }
            return error.StepLimit;
        }
        self.steps_left -= 1;
    }

    fn reportImpure(self: *Evaluator, decl_id: []const u8, callee: []const u8, span: diag.Span) EvalError!void {
        if (!self.reported_error) {
            self.reported_error = true;
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "cannot call impure function '{s}' inside `comptime` (only `caps(pure)` functions are permitted)",
                .{callee},
            );
            try self.diags.add(decl_id, "E_COMPTIME_IMPURE_CALL", span, msg, &.{}, "");
        }
        return error.ImpureCall;
    }

    fn isPureCaps(caps: []const []const u8) bool {
        for (caps) |c| {
            if (!std.mem.eql(u8, c, "pure")) return false;
        }
        return true;
    }

    fn evalBlock(
        self: *Evaluator,
        decl_id: []const u8,
        stmts: []const *ast.Stmt,
        env: *std.StringHashMap(CtVal),
    ) EvalError!EvalResult {
        for (stmts) |st| {
            const st_span: diag.Span = switch (st.*) { .let_stmt => |x| x.span, .var_stmt => |x| x.span, .assign_stmt => |x| x.span, .return_stmt => |x| x.span, .if_stmt => |x| x.span, .while_stmt => |x| x.span, .expr_stmt => |x| x.span, else => .{} };
            try self.tick(decl_id, st_span);
            const res = try self.evalStmt(decl_id, st, env);
            if (res.flow != .none) return res;
        }
        return .{};
    }

    fn evalStmt(
        self: *Evaluator,
        decl_id: []const u8,
        stmt: *const ast.Stmt,
        env: *std.StringHashMap(CtVal),
    ) EvalError!EvalResult {
        switch (stmt.*) {
            .let_stmt => |ls| {
                const v = try self.evalExpr(decl_id, ls.value, env);
                try env.put(ls.name, v);
                return .{};
            },
            .var_stmt => |vs| {
                const v = try self.evalExpr(decl_id, vs.value, env);
                try env.put(vs.name, v);
                return .{};
            },
            .assign_stmt => |as| {
                const val = try self.evalExpr(decl_id, as.value, env);
                try self.assignTarget(decl_id, as.target, val, env);
                return .{};
            },
            .return_stmt => |rs| {
                const v: CtVal = if (rs.value) |ve| try self.evalExpr(decl_id, ve, env) else .void_val;
                return .{ .val = v, .flow = .returned };
            },
            .break_stmt => return .{ .flow = .broke },
            .continue_stmt => return .{ .flow = .continued },
            .if_stmt => |is| {
                const cond = try self.evalExpr(decl_id, is.cond, env);
                const b = switch (cond) {
                    .bool_val => |bv| bv,
                    else => return error.Unsupported,
                };
                if (b) {
                    return try self.evalBlock(decl_id, is.then_block, env);
                } else {
                    return try self.evalBlock(decl_id, is.else_block, env);
                }
            },
            .while_stmt => |ws| {
                while (true) {
                    try self.tick(decl_id, ws.span);
                    const cond = try self.evalExpr(decl_id, ws.cond, env);
                    const b = switch (cond) {
                        .bool_val => |bv| bv,
                        else => return error.Unsupported,
                    };
                    if (!b) break;
                    const r = try self.evalBlock(decl_id, ws.body, env);
                    switch (r.flow) {
                        .returned => return r,
                        .broke => break,
                        .continued, .none => {},
                    }
                }
                return .{};
            },
            .block_stmt => |bs| return try self.evalBlock(decl_id, bs.stmts, env),
            .expr_stmt => |es| {
                _ = try self.evalExpr(decl_id, es.expr, env);
                return .{};
            },
            .assert_stmt => |as| {
                const cond = try self.evalExpr(decl_id, as.cond, env);
                if (cond != .bool_val or !cond.bool_val) return error.Unsupported;
                return .{};
            },
            else => return error.Unsupported,
        }
    }

    fn assignTarget(
        self: *Evaluator,
        decl_id: []const u8,
        target: *const ast.Expr,
        val: CtVal,
        env: *std.StringHashMap(CtVal),
    ) EvalError!void {
        switch (target.*) {
            .ident => |id| try env.put(id.name, val),
            .index => |ix| {
                if (ix.object.* != .ident) return error.Unsupported;
                const name = ix.object.ident.name;
                const idx_v = try self.evalExpr(decl_id, ix.idx, env);
                const idx: usize = switch (idx_v) {
                    .int_val => |iv| if (iv >= 0) @intCast(iv) else return error.Unsupported,
                    else => return error.Unsupported,
                };
                if (env.getPtr(name)) |slot| {
                    if (slot.* == .array_val and idx < slot.array_val.len) {
                        slot.array_val[idx] = val;
                        return;
                    }
                }
                return error.Unsupported;
            },
            .field => |fa| {
                if (fa.object.* != .ident) return error.Unsupported;
                const name = fa.object.ident.name;
                if (env.getPtr(name)) |slot| {
                    if (slot.* == .struct_val) {
                        for (slot.struct_val.fields) |*fld| {
                            if (std.mem.eql(u8, fld.name, fa.name)) {
                                fld.val = val;
                                return;
                            }
                        }
                    }
                }
                return error.Unsupported;
            },
            else => return error.Unsupported,
        }
    }

    fn cloneVal(self: *Evaluator, v: CtVal) std.mem.Allocator.Error!CtVal {
        return switch (v) {
            .array_val => |arr| blk: {
                const copy = try self.allocator.alloc(CtVal, arr.len);
                for (arr, 0..) |el, i| copy[i] = try self.cloneVal(el);
                break :blk .{ .array_val = copy };
            },
            .struct_val => |sv| blk: {
                const copy = try self.allocator.alloc(CtField, sv.fields.len);
                for (sv.fields, 0..) |f, i| copy[i] = .{ .name = f.name, .val = try self.cloneVal(f.val) };
                break :blk .{ .struct_val = .{ .type_name = sv.type_name, .fields = copy } };
            },
            else => v,
        };
    }

    fn evalExpr(
        self: *Evaluator,
        decl_id: []const u8,
        expr: *const ast.Expr,
        env: *std.StringHashMap(CtVal),
    ) EvalError!CtVal {
        switch (expr.*) {
            .int_lit => |il| return .{ .int_val = il.value },
            .float_lit => |fl| return .{ .float_val = fl.value },
            .bool_lit => |bl| return .{ .bool_val = bl.value },
            .string_lit => |sl| return .{ .str_val = sl.raw },
            .ident => |id| {
                if (env.get(id.name)) |v| return try self.cloneVal(v);
                if (self.const_map.get(id.name)) |v| return try self.cloneVal(v);
                return error.Unsupported;
            },
            .comptime_expr => |ce| {
                if (ce.expr) |inner| return try self.evalExpr(decl_id, inner, env);
                var sub_env = std.StringHashMap(CtVal).init(self.allocator);
                var it = env.iterator();
                while (it.next()) |e| try sub_env.put(e.key_ptr.*, try self.cloneVal(e.value_ptr.*));
                const r = try self.evalBlock(decl_id, ce.stmts, &sub_env);
                return r.val;
            },
            .bit_builtin => |bb| {
                const v = try self.evalExpr(decl_id, bb.operand, env);
                if (v != .int_val) return error.Unsupported;
                const op_ty = self.typed.expr_types.get(bb.operand) orelse types.u64_ty;
                const bits: u16 = switch (self.typed.pool.get(op_ty)) {
                    .int_type => |im| im.effectiveBits(),
                    else => 64,
                };
                const raw_u128: u128 = @bitCast(v.int_val);
                return switch (bb.kind) {
                    .byte_swap => switch (bits) {
                        16 => .{ .int_val = @as(i128, @byteSwap(@as(u16, @truncate(raw_u128)))) },
                        32 => .{ .int_val = @as(i128, @byteSwap(@as(u32, @truncate(raw_u128)))) },
                        64 => .{ .int_val = @as(i128, @byteSwap(@as(u64, @truncate(raw_u128)))) },
                        128 => .{ .int_val = @bitCast(@byteSwap(raw_u128)) },
                        else => return error.Unsupported,
                    },
                    .clz => switch (bits) {
                        8 => .{ .int_val = @as(i128, @clz(@as(u8, @truncate(raw_u128)))) },
                        16 => .{ .int_val = @as(i128, @clz(@as(u16, @truncate(raw_u128)))) },
                        32 => .{ .int_val = @as(i128, @clz(@as(u32, @truncate(raw_u128)))) },
                        64 => .{ .int_val = @as(i128, @clz(@as(u64, @truncate(raw_u128)))) },
                        128 => .{ .int_val = @as(i128, @clz(raw_u128)) },
                        else => return error.Unsupported,
                    },
                    .ctz => switch (bits) {
                        8 => .{ .int_val = @as(i128, @ctz(@as(u8, @truncate(raw_u128)))) },
                        16 => .{ .int_val = @as(i128, @ctz(@as(u16, @truncate(raw_u128)))) },
                        32 => .{ .int_val = @as(i128, @ctz(@as(u32, @truncate(raw_u128)))) },
                        64 => .{ .int_val = @as(i128, @ctz(@as(u64, @truncate(raw_u128)))) },
                        128 => .{ .int_val = @as(i128, @ctz(raw_u128)) },
                        else => return error.Unsupported,
                    },
                    .pop_count => switch (bits) {
                        8 => .{ .int_val = @as(i128, @popCount(@as(u8, @truncate(raw_u128)))) },
                        16 => .{ .int_val = @as(i128, @popCount(@as(u16, @truncate(raw_u128)))) },
                        32 => .{ .int_val = @as(i128, @popCount(@as(u32, @truncate(raw_u128)))) },
                        64 => .{ .int_val = @as(i128, @popCount(@as(u64, @truncate(raw_u128)))) },
                        128 => .{ .int_val = @as(i128, @popCount(raw_u128)) },
                        else => return error.Unsupported,
                    },
                };
            },
            .as_expr => |ae| {
                const v = try self.evalExpr(decl_id, ae.value, env);
                if (v == .int_val) {
                    const n = ae.target.name;
                    if (std.mem.eql(u8, n, "u8")) return .{ .int_val = v.int_val & 0xFF };
                    if (std.mem.eql(u8, n, "u16")) return .{ .int_val = v.int_val & 0xFFFF };
                    if (std.mem.eql(u8, n, "u32")) return .{ .int_val = v.int_val & 0xFFFFFFFF };
                    if (std.mem.eql(u8, n, "u64") or std.mem.eql(u8, n, "usize")) return .{ .int_val = @as(i128, @as(u64, @truncate(@as(u128, @bitCast(v.int_val))))) };
                }
                return v;
            },
            .unary => |u| {
                const v = try self.evalExpr(decl_id, u.operand, env);
                return switch (u.op) {
                    .neg => switch (v) {
                        .int_val => |iv| .{ .int_val = -iv },
                        .float_val => |fv| .{ .float_val = -fv },
                        else => return error.Unsupported,
                    },
                    .not => switch (v) {
                        .bool_val => |bv| .{ .bool_val = !bv },
                        else => return error.Unsupported,
                    },
                    .bit_not => switch (v) {
                        .int_val => |iv| .{ .int_val = ~iv },
                        else => return error.Unsupported,
                    },
                };
            },
            .binary => |b| {
                if (b.op == .and_op) {
                    const lv = try self.evalExpr(decl_id, b.left, env);
                    if (lv != .bool_val) return error.Unsupported;
                    if (!lv.bool_val) return .{ .bool_val = false };
                    return try self.evalExpr(decl_id, b.right, env);
                }
                if (b.op == .or_op) {
                    const lv = try self.evalExpr(decl_id, b.left, env);
                    if (lv != .bool_val) return error.Unsupported;
                    if (lv.bool_val) return .{ .bool_val = true };
                    return try self.evalExpr(decl_id, b.right, env);
                }
                const lv = try self.evalExpr(decl_id, b.left, env);
                const rv = try self.evalExpr(decl_id, b.right, env);
                if (lv == .int_val and rv == .int_val) {
                    const l = lv.int_val;
                    const r = rv.int_val;
                    return switch (b.op) {
                        .add => .{ .int_val = l + r },
                        .sub => .{ .int_val = l - r },
                        .mul => .{ .int_val = l * r },
                        .add_wrap => .{ .int_val = @as(i128, @as(u64, @truncate(@as(u128, @bitCast(l)))) +% @as(u64, @truncate(@as(u128, @bitCast(r))))) },
                        .sub_wrap => .{ .int_val = @as(i128, @as(u64, @truncate(@as(u128, @bitCast(l)))) -% @as(u64, @truncate(@as(u128, @bitCast(r))))) },
                        .mul_wrap => .{ .int_val = @as(i128, @as(u64, @truncate(@as(u128, @bitCast(l)))) *% @as(u64, @truncate(@as(u128, @bitCast(r))))) },
                        .div => if (r != 0) .{ .int_val = @divTrunc(l, r) } else return error.Unsupported,
                        .mod => if (r != 0) .{ .int_val = @rem(l, r) } else return error.Unsupported,
                        .bit_and => .{ .int_val = l & r },
                        .bit_or => .{ .int_val = l | r },
                        .bit_xor => .{ .int_val = l ^ r },
                        .shl => if (r >= 0 and r < 64) .{ .int_val = l << @intCast(r) } else return error.Unsupported,
                        .shr => if (r >= 0 and r < 64) .{ .int_val = l >> @intCast(r) } else return error.Unsupported,
                        .eq => .{ .bool_val = l == r },
                        .ne => .{ .bool_val = l != r },
                        .lt => .{ .bool_val = l < r },
                        .le => .{ .bool_val = l <= r },
                        .gt => .{ .bool_val = l > r },
                        .ge => .{ .bool_val = l >= r },
                        else => return error.Unsupported,
                    };
                }
                if (lv == .bool_val and rv == .bool_val) {
                    return switch (b.op) {
                        .eq => .{ .bool_val = lv.bool_val == rv.bool_val },
                        .ne => .{ .bool_val = lv.bool_val != rv.bool_val },
                        else => return error.Unsupported,
                    };
                }
                return error.Unsupported;
            },
            .array_lit => |al| {
                if (al.repeat_count) |rc| {
                    if (al.elems.len != 1) return error.Unsupported;
                    const init_v = try self.evalExpr(decl_id, al.elems[0], env);
                    const arr = try self.allocator.alloc(CtVal, rc);
                    for (0..rc) |i| arr[i] = try self.cloneVal(init_v);
                    return .{ .array_val = arr };
                }
                const arr = try self.allocator.alloc(CtVal, al.elems.len);
                for (al.elems, 0..) |el, i| arr[i] = try self.evalExpr(decl_id, el, env);
                return .{ .array_val = arr };
            },
            .index => |ix| {
                const obj = try self.evalExpr(decl_id, ix.object, env);
                const idx_v = try self.evalExpr(decl_id, ix.idx, env);
                const idx: usize = switch (idx_v) {
                    .int_val => |iv| if (iv >= 0) @intCast(iv) else return error.Unsupported,
                    else => return error.Unsupported,
                };
                if (obj == .array_val and idx < obj.array_val.len) {
                    return try self.cloneVal(obj.array_val[idx]);
                }
                return error.Unsupported;
            },
            .field => |fa| {
                const obj = try self.evalExpr(decl_id, fa.object, env);
                if (obj == .array_val and std.mem.eql(u8, fa.name, "len")) {
                    return .{ .int_val = @intCast(obj.array_val.len) };
                }
                if (obj == .struct_val) {
                    for (obj.struct_val.fields) |fld| {
                        if (std.mem.eql(u8, fld.name, fa.name)) return try self.cloneVal(fld.val);
                    }
                }
                return error.Unsupported;
            },
            .struct_init => |si| {
                const fields = try self.allocator.alloc(CtField, si.fields.len);
                for (si.fields, 0..) |f, i| {
                    fields[i] = .{ .name = f.name, .val = try self.evalExpr(decl_id, f.value, env) };
                }
                return .{ .struct_val = .{ .type_name = si.type_name, .fields = fields } };
            },
            .call => |ce| {
                try self.tick(decl_id, ce.span);
                const fn_decl = self.fn_map.get(ce.callee) orelse {
                    // Reject any non-pure builtin / extern / unknown callee inside comptime
                    try self.reportImpure(decl_id, ce.callee, ce.span);
                    return error.ImpureCall;
                };
                if (!isPureCaps(fn_decl.caps)) {
                    try self.reportImpure(decl_id, ce.callee, ce.span);
                    return error.ImpureCall;
                }
                if (self.spec_map.get(ce.callee)) |sp| {
                    if (!isPureCaps(sp.caps)) {
                        try self.reportImpure(decl_id, ce.callee, ce.span);
                        return error.ImpureCall;
                    }
                }
                if (ce.args.len != fn_decl.params.len) return error.Unsupported;
                var callee_env = std.StringHashMap(CtVal).init(self.allocator);
                for (fn_decl.params, 0..) |p, i| {
                    const av = try self.evalExpr(decl_id, ce.args[i], env);
                    try callee_env.put(p.name, av);
                }
                const res = try self.evalBlock(fn_decl.name, fn_decl.body, &callee_env);
                // Propagate inout parameters back to caller environment
                for (fn_decl.params, 0..) |p, i| {
                    if (p.mode == .inout and ce.args[i].* == .ident) {
                        if (callee_env.get(p.name)) |updated| {
                            try env.put(ce.args[i].ident.name, updated);
                        }
                    }
                }
                return res.val;
            },
            else => return error.Unsupported,
        }
    }

    fn valToExpr(self: *Evaluator, val: CtVal, span: diag.Span, ty: types.TypeId) std.mem.Allocator.Error!*ast.Expr {
        const e = try self.allocator.create(ast.Expr);
        switch (val) {
            .int_val => |iv| {
                const raw = try std.fmt.allocPrint(self.allocator, "{d}", .{iv});
                e.* = .{ .int_lit = .{ .raw = raw, .value = iv, .span = span } };
            },
            .float_val => |fv| {
                const raw = try std.fmt.allocPrint(self.allocator, "{d}", .{fv});
                e.* = .{ .float_lit = .{ .raw = raw, .value = fv, .span = span } };
            },
            .bool_val => |bv| {
                e.* = .{ .bool_lit = .{ .value = bv, .span = span } };
            },
            .str_val => |sv| {
                e.* = .{ .string_lit = .{ .raw = sv, .span = span } };
            },
            .array_val => |arr| {
                const elem_ty: types.TypeId = if (ty != types.invalid and self.typed.pool.get(ty) == .array)
                    self.typed.pool.get(ty).array.elem
                else
                    types.i64_ty;
                const elems = try self.allocator.alloc(*ast.Expr, arr.len);
                for (arr, 0..) |el, i| {
                    elems[i] = try self.valToExpr(el, span, elem_ty);
                }
                e.* = .{ .array_lit = .{ .elems = elems, .repeat_count = null, .span = span } };
            },
            .struct_val => |sv| {
                const flds = try self.allocator.alloc(ast.FieldInit, sv.fields.len);
                for (sv.fields, 0..) |f, i| {
                    flds[i] = .{ .name = f.name, .value = try self.valToExpr(f.val, span, types.invalid), };
                }
                e.* = .{ .struct_init = .{ .type_name = sv.type_name, .fields = flds, .span = span } };
            },
            .void_val => {
                e.* = .{ .int_lit = .{ .raw = "0", .value = 0, .span = span } };
            },
        }
        if (ty != types.invalid) {
            try self.typed.expr_types.put(e, ty);
        }
        return e;
    }

    fn foldExprInPlace(self: *Evaluator, decl_id: []const u8, expr: *ast.Expr) std.mem.Allocator.Error!void {
        switch (expr.*) {
            .comptime_expr => |ce| {
                const orig_ty = self.typed.expr_types.get(expr) orelse types.invalid;
                var env = std.StringHashMap(CtVal).init(self.allocator);
                self.steps_left = self.max_steps;
                self.reported_error = false;
                const val = self.evalExpr(decl_id, expr, &env) catch |err| switch (err) {
                    error.StepLimit, error.ImpureCall => return,
                    else => return,
                };
                const folded = try self.valToExpr(val, ce.span, orig_ty);
                expr.* = folded.*;
                if (orig_ty != types.invalid) {
                    try self.typed.expr_types.put(expr, orig_ty);
                }
            },
            .unary => |u| try self.foldExprInPlace(decl_id, u.operand),
            .binary => |b| {
                try self.foldExprInPlace(decl_id, b.left);
                try self.foldExprInPlace(decl_id, b.right);
            },
            .as_expr => |ae| try self.foldExprInPlace(decl_id, ae.value),
            .bit_builtin => |bb| try self.foldExprInPlace(decl_id, bb.operand),
            .call => |ce| {
                for (ce.args) |a| try self.foldExprInPlace(decl_id, a);
            },
            .index => |ix| {
                try self.foldExprInPlace(decl_id, ix.object);
                try self.foldExprInPlace(decl_id, ix.idx);
            },
            .field => |fa| try self.foldExprInPlace(decl_id, fa.object),
            .slice_expr => |se| {
                try self.foldExprInPlace(decl_id, se.object);
                try self.foldExprInPlace(decl_id, se.start);
                try self.foldExprInPlace(decl_id, se.end);
            },
            .array_lit => |al| {
                for (al.elems) |el| try self.foldExprInPlace(decl_id, el);
            },
            .struct_init => |si| {
                for (si.fields) |f| try self.foldExprInPlace(decl_id, f.value);
            },
            .try_expr => |te| try self.foldExprInPlace(decl_id, te.operand),
            .catch_expr => |ce| {
                try self.foldExprInPlace(decl_id, ce.operand);
                if (ce.fallback_expr) |fe| try self.foldExprInPlace(decl_id, fe);
                for (ce.fallback_stmts) |st| try self.foldStmt(decl_id, st);
            },
            else => {},
        }
    }

    fn foldStmt(self: *Evaluator, decl_id: []const u8, stmt: *ast.Stmt) std.mem.Allocator.Error!void {
        switch (stmt.*) {
            .let_stmt => |ls| try self.foldExprInPlace(decl_id, ls.value),
            .var_stmt => |vs| try self.foldExprInPlace(decl_id, vs.value),
            .assign_stmt => |as| {
                try self.foldExprInPlace(decl_id, as.target);
                try self.foldExprInPlace(decl_id, as.value);
            },
            .return_stmt => |rs| {
                if (rs.value) |v| try self.foldExprInPlace(decl_id, v);
            },
            .if_stmt => |is| {
                try self.foldExprInPlace(decl_id, is.cond);
                for (is.then_block) |s| try self.foldStmt(decl_id, s);
                for (is.else_block) |s| try self.foldStmt(decl_id, s);
            },
            .while_stmt => |ws| {
                try self.foldExprInPlace(decl_id, ws.cond);
                for (ws.body) |s| try self.foldStmt(decl_id, s);
            },
            .block_stmt => |bs| {
                for (bs.stmts) |s| try self.foldStmt(decl_id, s);
            },
            .expr_stmt => |es| try self.foldExprInPlace(decl_id, es.expr),
            .with_stmt => |ws| {
                try self.foldExprInPlace(decl_id, ws.call);
                for (ws.body) |s| try self.foldStmt(decl_id, s);
            },
            .defer_stmt => |ds| {
                for (ds.body) |s| try self.foldStmt(decl_id, s);
            },
            .errdefer_stmt => |es| {
                for (es.body) |s| try self.foldStmt(decl_id, s);
            },
            else => {},
        }
    }
};

pub fn evalModule(
    allocator: std.mem.Allocator,
    module: *const ast.Module,
    typed: *sema.TypedModule,
    diags: *diag.DiagList,
    max_steps: u64,
) !void {
    var ev = try Evaluator.init(allocator, module, typed, diags, max_steps);
    // 1. Evaluate and fold top-level `const` declarations in source order
    for (module.decls) |d| {
        if (d == .const_decl) {
            const cd = d.const_decl;
            const orig_ty = typed.expr_types.get(cd.value) orelse types.invalid;
            const is_ct = (cd.value.* == .comptime_expr or cd.value.* == .call);
            var env = std.StringHashMap(CtVal).init(allocator);
            ev.steps_left = max_steps;
            ev.reported_error = false;
            if (ev.evalExpr(cd.name, cd.value, &env)) |val| {
                try ev.const_map.put(cd.name, val);
                if (is_ct) {
                    const folded = try ev.valToExpr(val, cd.span, orig_ty);
                    cd.value.* = folded.*;
                    if (orig_ty != types.invalid) {
                        try typed.expr_types.put(cd.value, orig_ty);
                    }
                }
            } else |_| {
                // Non-comptime or error already reported in diags
            }
        }
    }
    // 2. Fold all `comptime` expressions inside `impl fn` bodies
    for (module.decls) |d| {
        if (d == .impl_fn) {
            for (d.impl_fn.body) |st| {
                try ev.foldStmt(d.impl_fn.name, st);
            }
        }
    }
}
