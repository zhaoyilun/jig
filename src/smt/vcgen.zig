const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const model_parser = @import("model_parser.zig");

pub const StructFieldSort = struct {
    name: []const u8,
    ty: VcType,
};

pub const SmtSort = union(enum) {
    bool_sort,
    int_sort,
    bitvec_sort: struct { bits: u16, is_signed: bool },
    slice_sort: struct { elem_is_bv: bool = false, elem_bits: u16 = 64 },
    struct_sort: struct { name: []const u8, fields: []const StructFieldSort },
};

/// Verification type pairing an SMT sort with optional mathematical integer bounds.
pub const VcType = struct {
    sort: SmtSort,
    min_bound: ?i128 = null,
    max_bound: ?i128 = null,

    pub fn boolType() VcType {
        return .{ .sort = .bool_sort };
    }

    pub fn unboundedInt() VcType {
        return .{ .sort = .int_sort };
    }

    pub fn intBounded(min: i128, max: i128) VcType {
        return .{ .sort = .int_sort, .min_bound = min, .max_bound = max };
    }

    pub fn i8Type() VcType {
        return intBounded(std.math.minInt(i8), std.math.maxInt(i8));
    }

    pub fn u8Type() VcType {
        return intBounded(0, std.math.maxInt(u8));
    }

    pub fn i32Type() VcType {
        return intBounded(std.math.minInt(i32), std.math.maxInt(i32));
    }

    pub fn u32Type() VcType {
        return intBounded(0, std.math.maxInt(u32));
    }

    pub fn i64Type() VcType {
        return intBounded(std.math.minInt(i64), std.math.maxInt(i64));
    }

    pub fn u64Type() VcType {
        return intBounded(0, std.math.maxInt(u64));
    }

    pub fn bitVec(bits: u16, is_signed: bool) VcType {
        return .{ .sort = .{ .bitvec_sort = .{ .bits = bits, .is_signed = is_signed } } };
    }

    pub fn sliceInt() VcType {
        return .{ .sort = .{ .slice_sort = .{} } };
    }

    pub fn structType(name: []const u8, fields: []const StructFieldSort) VcType {
        return .{ .sort = .{ .struct_sort = .{ .name = name, .fields = fields } } };
    }
};

pub const StructFieldInit = struct {
    name: []const u8,
    value: *const VcExpr,
};

pub const VcExpr = union(enum) {
    int_lit: struct { value: i128, ty: VcType },
    bool_lit: bool,
    var_ref: struct { name: []const u8, ty: VcType },
    old_ref: *const VcExpr,
    result_ref: VcType,
    slice_len: *const VcExpr,
    slice_index: struct {
        slice: *const VcExpr,
        idx: *const VcExpr,
        elem_ty: VcType,
        span: diag.Span,
    },
    struct_lit: struct {
        ty: VcType,
        fields: []const StructFieldInit,
    },
    field_access: struct {
        object: *const VcExpr,
        field_name: []const u8,
        field_ty: VcType,
    },
    unary: struct {
        op: ast.UnOp,
        operand: *const VcExpr,
        ty: VcType,
    },
    binary: struct {
        op: ast.BinOp,
        left: *const VcExpr,
        right: *const VcExpr,
        ty: VcType,
        span: diag.Span,
    },
    bv_cast: struct {
        operand: *const VcExpr,
        from_ty: VcType,
        to_ty: VcType,
        span: diag.Span,
    },
    call: struct {
        callee: []const u8,
        args: []const *const VcExpr,
        ret_ty: VcType,
        span: diag.Span,
    },
};

pub const VcClause = struct {
    raw_text: []const u8,
    expr: *const VcExpr,
    span: diag.Span,
};

pub const VcParam = struct {
    name: []const u8,
    mode: ast.PassMode = .in,
    ty: VcType,
};

pub const VcContract = struct {
    name: []const u8,
    params: []const VcParam,
    ret_ty: VcType,
    requires: []const VcClause = &.{},
    ensures: []const VcClause = &.{},
};

pub const VcStmt = union(enum) {
    var_decl: struct {
        name: []const u8,
        ty: VcType,
        init: *const VcExpr,
        is_mutable: bool = false,
        span: diag.Span,
    },
    assign: struct {
        name: []const u8,
        value: *const VcExpr,
        span: diag.Span,
    },
    field_assign: struct {
        object: []const u8,
        field_name: []const u8,
        value: *const VcExpr,
        span: diag.Span,
    },
    if_stmt: struct {
        cond: *const VcExpr,
        then_body: []const VcStmt,
        else_body: []const VcStmt = &.{},
        span: diag.Span,
    },
    while_stmt: struct {
        cond: *const VcExpr,
        invariants: []const VcClause,
        body: []const VcStmt,
        span: diag.Span,
    },
    assert_stmt: VcClause,
    return_stmt: struct {
        value: ?*const VcExpr,
        span: diag.Span,
    },
    expr_stmt: *const VcExpr,
};

pub const VcFn = struct {
    contract: VcContract,
    body: []const VcStmt,
    use_bitvec: bool = false,
    entry_assumptions: []const []const u8 = &.{},
};

pub const SymField = struct {
    name: []const u8,
    val: SymVal,
};

/// Symbolic representation of a program value during VC generation.
pub const SymVal = union(enum) {
    scalar: []const u8,
    slice: struct {
        arr_smt: []const u8,
        len_smt: []const u8,
    },
    struct_val: struct {
        ty: VcType,
        fields: []const SymField,
    },
    optional: struct {
        is_some_smt: []const u8,
        val: *SymVal,
    },
    err_union: struct {
        err_tag_smt: []const u8,
        payload: *SymVal,
    },
};

pub const ObligationKind = enum {
    div_by_zero,
    arith_overflow,
    shift_oob,
    bounds_check,
    call_precondition,
    loop_invariant_base,
    loop_invariant_inductive,
    assert_check,
    postcondition,

    pub fn errorCode(self: ObligationKind) []const u8 {
        return switch (self) {
            .div_by_zero => "E_SMT_DIV_BY_ZERO",
            .arith_overflow => "E_SMT_OVERFLOW",
            .shift_oob => "E_SMT_SHIFT_OOB",
            .bounds_check => "E_SMT_BOUNDS_FAILED",
            .call_precondition => "E_SMT_PRECONDITION_UNPROVEN",
            .loop_invariant_base, .loop_invariant_inductive => "E_SMT_INVARIANT_FAILED",
            .assert_check => "E_SMT_ASSERT_FAILED",
            .postcondition => "E_SMT_POSTCONDITION_FAILED",
        };
    }
};

pub const ProofObligation = struct {
    fn_name: []const u8,
    kind: ObligationKind,
    error_code: []const u8,
    clause_text: []const u8,
    span: diag.Span,
    smt2_query: []const u8,
};

pub const RefutedItem = struct {
    error_code: []const u8,
    clause_text: []const u8,
    span: diag.Span,
    counterexample_raw: []const u8,
    counterexample_json: []const u8,
};

pub const VcRunResult = struct {
    obligations: usize = 0,
    proved: usize = 0,
    refuted: usize = 0,
    unknown: usize = 0,
    proven_bounds: usize = 0,
    first_failed_code: ?[]const u8 = null,
    first_failed_clause: ?[]const u8 = null,
    first_failed_span: diag.Span = .{},
    first_counterexample: ?[]const u8 = null,
    first_counterexample_json: ?[]const u8 = null,
    refuted_items: []const RefutedItem = &.{},
};

const EnvMap = std.StringHashMap(SymVal);
const TypeMap = std.StringHashMap(VcType);

const ReturnPath = struct {
    pc_smt: []const u8,
    val: ?SymVal,
    final_env: EnvMap,
};

const ExecOutcome = struct {
    alive: bool,
    pc_smt: []const u8,
};

fn fmtIntLit(allocator: std.mem.Allocator, v: i128) ![]const u8 {
    if (v >= 0) {
        return try std.fmt.allocPrint(allocator, "{d}", .{v});
    }
    // Avoid overflow when negating `std.math.minInt(i128)`.
    const mag: u128 = @as(u128, @intCast(-(v + 1))) + 1;
    return try std.fmt.allocPrint(allocator, "(- {d})", .{mag});
}

fn fmtBvLit(allocator: std.mem.Allocator, v: i128, bits: u16) ![]const u8 {
    if (v >= 0) {
        return try std.fmt.allocPrint(allocator, "(_ bv{d} {d})", .{ v, bits });
    }
    const mag: u128 = @as(u128, @intCast(-(v + 1))) + 1;
    return try std.fmt.allocPrint(allocator, "(bvneg (_ bv{d} {d}))", .{ mag, bits });
}

fn andPc(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (std.mem.eql(u8, a, "true")) return b;
    if (std.mem.eql(u8, b, "true")) return a;
    if (std.mem.eql(u8, a, "false") or std.mem.eql(u8, b, "false")) return "false";
    return try std.fmt.allocPrint(allocator, "(and {s} {s})", .{ a, b });
}

fn notPc(allocator: std.mem.Allocator, a: []const u8) ![]const u8 {
    if (std.mem.eql(u8, a, "true")) return "false";
    if (std.mem.eql(u8, a, "false")) return "true";
    return try std.fmt.allocPrint(allocator, "(not {s})", .{a});
}

fn cloneEnv(allocator: std.mem.Allocator, src: *const EnvMap) !EnvMap {
    var dst = EnvMap.init(allocator);
    var it = src.iterator();
    while (it.next()) |e| {
        try dst.put(e.key_ptr.*, e.value_ptr.*);
    }
    return dst;
}

/// Recursively merges two symbolic values under branch condition `cond_smt`.
pub fn mergeSymValIte(
    allocator: std.mem.Allocator,
    cond_smt: []const u8,
    then_v: SymVal,
    else_v: SymVal,
) anyerror!SymVal {
    return switch (then_v) {
        .scalar => |ts| switch (else_v) {
            .scalar => |es| {
                if (std.mem.eql(u8, ts, es)) return .{ .scalar = ts };
                return .{ .scalar = try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, ts, es }) };
            },
            else => then_v,
        },
        .slice => |ts| switch (else_v) {
            .slice => |es| .{
                .slice = .{
                    .arr_smt = if (std.mem.eql(u8, ts.arr_smt, es.arr_smt))
                        ts.arr_smt
                    else
                        try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, ts.arr_smt, es.arr_smt }),
                    .len_smt = if (std.mem.eql(u8, ts.len_smt, es.len_smt))
                        ts.len_smt
                    else
                        try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, ts.len_smt, es.len_smt }),
                },
            },
            else => then_v,
        },
        .struct_val => |ts| switch (else_v) {
            .struct_val => |es| blk: {
                var merged = try allocator.alloc(SymField, ts.fields.len);
                for (ts.fields, 0..) |tf, idx| {
                    var found_else = tf.val;
                    for (es.fields) |ef| {
                        if (std.mem.eql(u8, ef.name, tf.name)) {
                            found_else = ef.val;
                            break;
                        }
                    }
                    merged[idx] = .{
                        .name = tf.name,
                        .val = try mergeSymValIte(allocator, cond_smt, tf.val, found_else),
                    };
                }
                break :blk .{ .struct_val = .{ .ty = ts.ty, .fields = merged } };
            },
            else => then_v,
        },
        .optional => |to| switch (else_v) {
            .optional => |eo| blk: {
                const mv = try allocator.create(SymVal);
                mv.* = try mergeSymValIte(allocator, cond_smt, to.val.*, eo.val.*);
                break :blk .{ .optional = .{
                    .is_some_smt = if (std.mem.eql(u8, to.is_some_smt, eo.is_some_smt))
                        to.is_some_smt
                    else
                        try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, to.is_some_smt, eo.is_some_smt }),
                    .val = mv,
                } };
            },
            else => then_v,
        },
        .err_union => |te| switch (else_v) {
            .err_union => |ee| blk: {
                const mp = try allocator.create(SymVal);
                mp.* = try mergeSymValIte(allocator, cond_smt, te.payload.*, ee.payload.*);
                break :blk .{ .err_union = .{
                    .err_tag_smt = if (std.mem.eql(u8, te.err_tag_smt, ee.err_tag_smt))
                        te.err_tag_smt
                    else
                        try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, te.err_tag_smt, ee.err_tag_smt }),
                    .payload = mp,
                } };
            },
            else => then_v,
        },
    };
}

fn collectAssignedVars(
    allocator: std.mem.Allocator,
    stmts: []const VcStmt,
    out_set: *std.StringHashMap(void),
) anyerror!void {
    for (stmts) |st| {
        switch (st) {
            .assign => |a| try out_set.put(a.name, {}),
            .field_assign => |fa| try out_set.put(fa.object, {}),
            .if_stmt => |ifs| {
                try collectAssignedVars(allocator, ifs.then_body, out_set);
                try collectAssignedVars(allocator, ifs.else_body, out_set);
            },
            .while_stmt => |ws| {
                try collectAssignedVars(allocator, ws.body, out_set);
            },
            else => {},
        }
    }
}

pub const VcGenerator = struct {
    allocator: std.mem.Allocator,
    func: *const VcFn,
    callees: *const std.StringHashMap(VcContract),
    timeout_ms: u32,
    next_sym_id: u32 = 0,
    decls: std.ArrayList([]const u8),
    assumptions: std.ArrayList([]const u8),
    obligations: std.ArrayList(ProofObligation),
    returns: std.ArrayList(ReturnPath),
    var_types: TypeMap,

    pub fn init(
        allocator: std.mem.Allocator,
        func: *const VcFn,
        callees: *const std.StringHashMap(VcContract),
        timeout_ms: u32,
    ) VcGenerator {
        return .{
            .allocator = allocator,
            .func = func,
            .callees = callees,
            .timeout_ms = timeout_ms,
            .decls = std.ArrayList([]const u8).init(allocator),
            .assumptions = std.ArrayList([]const u8).init(allocator),
            .obligations = std.ArrayList(ProofObligation).init(allocator),
            .returns = std.ArrayList(ReturnPath).init(allocator),
            .var_types = TypeMap.init(allocator),
        };
    }

    fn declareSymVal(self: *VcGenerator, base_name: []const u8, ty: VcType) anyerror!SymVal {
        switch (ty.sort) {
            .bool_sort => {
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Bool)", .{base_name}));
                return .{ .scalar = base_name };
            },
            .int_sort => {
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{base_name}));
                if (ty.min_bound) |mn| {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ base_name, try fmtIntLit(self.allocator, mn) }));
                }
                if (ty.max_bound) |mx| {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} {s})", .{ base_name, try fmtIntLit(self.allocator, mx) }));
                }
                return .{ .scalar = base_name };
            },
            .bitvec_sort => |bv| {
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (_ BitVec {d}))", .{ base_name, bv.bits }));
                return .{ .scalar = base_name };
            },
            .slice_sort => |sl| {
                const arr_name = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                const len_name = try std.fmt.allocPrint(self.allocator, "{s}__len", .{base_name});
                if (sl.elem_is_bv) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ arr_name, sl.elem_bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{arr_name}));
                }
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{len_name}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{len_name}));
                // usize upper bound (2^64 - 1) so desugared `for (x in s)` loops and index checks stay in range.
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 18446744073709551615)", .{len_name}));
                if (!sl.elem_is_bv) {
                    try self.assumptions.append(try std.fmt.allocPrint(
                        self.allocator,
                        "(forall ((__ji Int)) (=> (and (>= __ji 0) (< __ji {s})) (and (>= (select {s} __ji) -9223372036854775808) (<= (select {s} __ji) 9223372036854775807))))",
                        .{ len_name, arr_name, arr_name },
                    ));
                }
                return .{ .slice = .{ .arr_smt = arr_name, .len_smt = len_name } };
            },
            .struct_sort => |st| {
                var fields = try self.allocator.alloc(SymField, st.fields.len);
                for (st.fields, 0..) |f, i| {
                    const fname = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ base_name, f.name });
                    fields[i] = .{
                        .name = f.name,
                        .val = try self.declareSymVal(fname, f.ty),
                    };
                }
                return .{ .struct_val = .{ .ty = ty, .fields = fields } };
            },
        }
    }

    fn freshSymVal(self: *VcGenerator, prefix: []const u8, ty: VcType) anyerror!SymVal {
        self.next_sym_id += 1;
        const name = try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ prefix, self.next_sym_id });
        return try self.declareSymVal(name, ty);
    }

    fn emitObligation(
        self: *VcGenerator,
        kind: ObligationKind,
        clause_text: []const u8,
        span: diag.Span,
        pc_smt: []const u8,
        goal_smt: []const u8,
    ) anyerror!void {
        var buf = std.ArrayList(u8).init(self.allocator);
        const w = buf.writer();
        const logic = if (self.func.use_bitvec) "ALL" else "ALL";
        try w.print("(set-option :timeout {d})\n(set-logic {s})\n", .{ self.timeout_ms, logic });
        try w.writeAll(
            \\(define-fun jig_div_trunc ((a Int) (b Int)) Int
            \\  (ite (>= a 0)
            \\    (ite (>= b 0) (div a b) (- (div a (- b))))
            \\    (ite (>= b 0) (- (div (- a) b)) (div (- a) (- b)))))
            \\(define-fun jig_rem_trunc ((a Int) (b Int)) Int
            \\  (- a (* b (jig_div_trunc a b))))
            \\
        );
        for (self.decls.items) |d| {
            try w.print("{s}\n", .{d});
        }
        for (self.assumptions.items) |a| {
            try w.print("(assert {s})\n", .{a});
        }
        if (std.mem.eql(u8, pc_smt, "true")) {
            try w.print("(assert (not {s}))\n", .{goal_smt});
        } else {
            try w.print("(assert (not (=> {s} {s})))\n", .{ pc_smt, goal_smt });
        }
        try w.writeAll("(check-sat)\n(get-model)\n");

        try self.obligations.append(.{
            .fn_name = self.func.contract.name,
            .kind = kind,
            .error_code = kind.errorCode(),
            .clause_text = clause_text,
            .span = span,
            .smt2_query = try buf.toOwnedSlice(),
        });
    }

    fn evalExpr(
        self: *VcGenerator,
        expr: *const VcExpr,
        env: *const EnvMap,
        old_env: *const EnvMap,
        result_val: ?SymVal,
        pc_smt: []const u8,
        emit_obs: bool,
    ) anyerror!SymVal {
        switch (expr.*) {
            .int_lit => |lit| {
                return switch (lit.ty.sort) {
                    .bitvec_sort => |bv| .{ .scalar = try fmtBvLit(self.allocator, lit.value, bv.bits) },
                    else => .{ .scalar = try fmtIntLit(self.allocator, lit.value) },
                };
            },
            .bool_lit => |b| return .{ .scalar = if (b) "true" else "false" },
            .var_ref => |vr| {
                if (env.get(vr.name)) |sv| return sv;
                return .{ .scalar = vr.name };
            },
            .old_ref => |inner| {
                return try self.evalExpr(inner, old_env, old_env, result_val, pc_smt, false);
            },
            .result_ref => {
                if (result_val) |rv| return rv;
                return .{ .scalar = "0" };
            },
            .slice_len => |sl_expr| {
                const sv = try self.evalExpr(sl_expr, env, old_env, result_val, pc_smt, emit_obs);
                return switch (sv) {
                    .slice => |s| .{ .scalar = s.len_smt },
                    else => .{ .scalar = "0" },
                };
            },
            .slice_index => |ix| {
                const sv = try self.evalExpr(ix.slice, env, old_env, result_val, pc_smt, emit_obs);
                const idx_v = try self.evalExpr(ix.idx, env, old_env, result_val, pc_smt, emit_obs);
                const idx_smt = idx_v.scalar;
                switch (sv) {
                    .slice => |s| {
                        if (emit_obs) {
                            const goal = try std.fmt.allocPrint(
                                self.allocator,
                                "(and (>= {s} 0) (< {s} {s}))",
                                .{ idx_smt, idx_smt, s.len_smt },
                            );
                            try self.emitObligation(.bounds_check, "0 <= idx < slice.len", ix.span, pc_smt, goal);
                        }
                        return .{ .scalar = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ s.arr_smt, idx_smt }) };
                    },
                    else => return .{ .scalar = "0" },
                }
            },
            .struct_lit => |sl| {
                var fields = try self.allocator.alloc(SymField, sl.fields.len);
                for (sl.fields, 0..) |fi, i| {
                    fields[i] = .{
                        .name = fi.name,
                        .val = try self.evalExpr(fi.value, env, old_env, result_val, pc_smt, emit_obs),
                    };
                }
                return .{ .struct_val = .{ .ty = sl.ty, .fields = fields } };
            },
            .field_access => |fa| {
                const obj = try self.evalExpr(fa.object, env, old_env, result_val, pc_smt, emit_obs);
                switch (obj) {
                    .struct_val => |sv| {
                        for (sv.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fa.field_name)) return sf.val;
                        }
                        return .{ .scalar = "0" };
                    },
                    else => return .{ .scalar = "0" },
                }
            },
            .unary => |u| {
                const op_v = (try self.evalExpr(u.operand, env, old_env, result_val, pc_smt, emit_obs)).scalar;
                return switch (u.op) {
                    .not => .{ .scalar = try std.fmt.allocPrint(self.allocator, "(not {s})", .{op_v}) },
                    .neg => switch (u.ty.sort) {
                        .bitvec_sort => .{ .scalar = try std.fmt.allocPrint(self.allocator, "(bvneg {s})", .{op_v}) },
                        else => .{ .scalar = try std.fmt.allocPrint(self.allocator, "(- {s})", .{op_v}) },
                    },
                    .bit_not => .{ .scalar = try std.fmt.allocPrint(self.allocator, "(bvnot {s})", .{op_v}) },
                };
            },
            .binary => |b| {
                const lv = (try self.evalExpr(b.left, env, old_env, result_val, pc_smt, emit_obs)).scalar;
                const rv = (try self.evalExpr(b.right, env, old_env, result_val, pc_smt, emit_obs)).scalar;
                return .{ .scalar = try self.evalBinary(b.op, lv, rv, b.ty, b.left, b.span, pc_smt, emit_obs) };
            },
            .bv_cast => |bc| {
                const op_v = (try self.evalExpr(bc.operand, env, old_env, result_val, pc_smt, emit_obs)).scalar;
                return switch (bc.from_ty.sort) {
                    .bitvec_sort => |fbv| switch (bc.to_ty.sort) {
                        .bitvec_sort => |tbv| blk: {
                            if (tbv.bits > fbv.bits) {
                                const ext_op = if (fbv.is_signed) "sign_extend" else "zero_extend";
                                break :blk .{ .scalar = try std.fmt.allocPrint(self.allocator, "((_ {s} {d}) {s})", .{ ext_op, tbv.bits - fbv.bits, op_v }) };
                            } else if (tbv.bits < fbv.bits) {
                                break :blk .{ .scalar = try std.fmt.allocPrint(self.allocator, "((_ extract {d} 0) {s})", .{ tbv.bits - 1, op_v }) };
                            } else {
                                break :blk .{ .scalar = op_v };
                            }
                        },
                        .int_sort => blk: {
                            const raw = try std.fmt.allocPrint(self.allocator, "(bv2int {s})", .{op_v});
                            if (fbv.is_signed and fbv.bits > 0 and fbv.bits <= 64) {
                                const sign_bit = @as(i128, 1) << @intCast(fbv.bits - 1);
                                const full = @as(i128, 1) << @intCast(fbv.bits);
                                break :blk .{ .scalar = try std.fmt.allocPrint(self.allocator, "(ite (>= {s} {d}) (- {s} {d}) {s})", .{ raw, sign_bit, raw, full, raw }) };
                            }
                            break :blk .{ .scalar = raw };
                        },
                        else => .{ .scalar = op_v },
                    },
                    .int_sort => switch (bc.to_ty.sort) {
                        .bitvec_sort => |tbv| .{ .scalar = try std.fmt.allocPrint(self.allocator, "((_ int2bv {d}) {s})", .{ tbv.bits, op_v }) },
                        else => .{ .scalar = op_v },
                    },
                    else => .{ .scalar = op_v },
                };
            },
            .call => |c| {
                var evaluated_args = try self.allocator.alloc(SymVal, c.args.len);
                for (c.args, 0..) |arg, i| {
                    evaluated_args[i] = try self.evalExpr(arg, env, old_env, result_val, pc_smt, emit_obs);
                }

                const callee_opt = self.callees.get(c.callee);
                if (callee_opt) |cc| {
                    var callee_env = EnvMap.init(self.allocator);
                    const n_bind = @min(cc.params.len, evaluated_args.len);
                    for (0..n_bind) |i| {
                        try callee_env.put(cc.params[i].name, evaluated_args[i]);
                    }
                    if (emit_obs) {
                        for (cc.requires) |req| {
                            const req_smt = (try self.evalExpr(req.expr, &callee_env, &callee_env, null, pc_smt, false)).scalar;
                            try self.emitObligation(.call_precondition, req.raw_text, c.span, pc_smt, req_smt);
                        }
                    }
                    const ret_sym = try self.freshSymVal("callret", cc.ret_ty);
                    for (cc.ensures) |ens| {
                        const ens_smt = (try self.evalExpr(ens.expr, &callee_env, &callee_env, ret_sym, pc_smt, false)).scalar;
                        if (std.mem.eql(u8, pc_smt, "true")) {
                            try self.assumptions.append(ens_smt);
                        } else {
                            try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(=> {s} {s})", .{ pc_smt, ens_smt }));
                        }
                    }
                    return ret_sym;
                }

                // Unknown callee: return fresh unconstrained typed symbol (never dummy 0).
                return try self.freshSymVal("callret", c.ret_ty);
            },
        }
    }

    fn evalBinary(
        self: *VcGenerator,
        op: ast.BinOp,
        lv: []const u8,
        rv: []const u8,
        ty: VcType,
        left_expr: *const VcExpr,
        span: diag.Span,
        pc_smt: []const u8,
        emit_obs: bool,
    ) anyerror![]const u8 {
        const operand_bv: ?struct { bits: u16, is_signed: bool } = switch (ty.sort) {
            .bitvec_sort => |bv| .{ .bits = bv.bits, .is_signed = bv.is_signed },
            else => switch (left_expr.*) {
                .int_lit => |il| switch (il.ty.sort) {
                    .bitvec_sort => |bv| .{ .bits = bv.bits, .is_signed = bv.is_signed },
                    else => null,
                },
                .var_ref => |vr| switch (vr.ty.sort) {
                    .bitvec_sort => |bv| .{ .bits = bv.bits, .is_signed = bv.is_signed },
                    else => null,
                },
                else => null,
            },
        };

        if (operand_bv) |bv| {
            return switch (op) {
                .or_op => try std.fmt.allocPrint(self.allocator, "(or {s} {s})", .{ lv, rv }),
                .and_op => try std.fmt.allocPrint(self.allocator, "(and {s} {s})", .{ lv, rv }),
                .eq => try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ lv, rv }),
                .ne => try std.fmt.allocPrint(self.allocator, "(not (= {s} {s}))", .{ lv, rv }),
                .lt => try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvslt" else "bvult", lv, rv }),
                .le => try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsle" else "bvule", lv, rv }),
                .gt => try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsgt" else "bvugt", lv, rv }),
                .ge => try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsge" else "bvuge", lv, rv }),
                .add, .add_wrap => try std.fmt.allocPrint(self.allocator, "(bvadd {s} {s})", .{ lv, rv }),
                .sub, .sub_wrap => try std.fmt.allocPrint(self.allocator, "(bvsub {s} {s})", .{ lv, rv }),
                .mul, .mul_wrap => try std.fmt.allocPrint(self.allocator, "(bvmul {s} {s})", .{ lv, rv }),
                .div => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(not (= {s} (_ bv0 {d})))", .{ rv, bv.bits });
                        try self.emitObligation(.div_by_zero, "divisor != 0", span, pc_smt, goal);
                    }
                    break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsdiv" else "bvudiv", lv, rv });
                },
                .mod => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(not (= {s} (_ bv0 {d})))", .{ rv, bv.bits });
                        try self.emitObligation(.div_by_zero, "divisor != 0", span, pc_smt, goal);
                    }
                    break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsrem" else "bvurem", lv, rv });
                },
                .bit_and => try std.fmt.allocPrint(self.allocator, "(bvand {s} {s})", .{ lv, rv }),
                .bit_or => try std.fmt.allocPrint(self.allocator, "(bvor {s} {s})", .{ lv, rv }),
                .bit_xor => try std.fmt.allocPrint(self.allocator, "(bvxor {s} {s})", .{ lv, rv }),
                .shl => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(bvult {s} (_ bv{d} {d}))", .{ rv, bv.bits, bv.bits });
                        try self.emitObligation(.shift_oob, "shift < bit_width", span, pc_smt, goal);
                    }
                    break :blk try std.fmt.allocPrint(self.allocator, "(bvshl {s} {s})", .{ lv, rv });
                },
                .shr => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(bvult {s} (_ bv{d} {d}))", .{ rv, bv.bits, bv.bits });
                        try self.emitObligation(.shift_oob, "shift < bit_width", span, pc_smt, goal);
                    }
                    const shift_op = if (bv.is_signed) "bvashr" else "bvlshr";
                    break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ shift_op, lv, rv });
                },
            };
        }

        // Hybrid mathematical Int mode.
        return switch (op) {
            .or_op => try std.fmt.allocPrint(self.allocator, "(or {s} {s})", .{ lv, rv }),
            .and_op => try std.fmt.allocPrint(self.allocator, "(and {s} {s})", .{ lv, rv }),
            .eq => try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ lv, rv }),
            .ne => try std.fmt.allocPrint(self.allocator, "(not (= {s} {s}))", .{ lv, rv }),
            .lt => try std.fmt.allocPrint(self.allocator, "(< {s} {s})", .{ lv, rv }),
            .le => try std.fmt.allocPrint(self.allocator, "(<= {s} {s})", .{ lv, rv }),
            .gt => try std.fmt.allocPrint(self.allocator, "(> {s} {s})", .{ lv, rv }),
            .ge => try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ lv, rv }),
            .add, .sub, .mul => blk: {
                const sym = switch (op) {
                    .add => "+",
                    .sub => "-",
                    .mul => "*",
                    else => unreachable,
                };
                const res = try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ sym, lv, rv });
                if (emit_obs and ty.min_bound != null and ty.max_bound != null) {
                    const goal = try std.fmt.allocPrint(
                        self.allocator,
                        "(and (>= {s} {s}) (<= {s} {s}))",
                        .{ res, try fmtIntLit(self.allocator, ty.min_bound.?), res, try fmtIntLit(self.allocator, ty.max_bound.?) },
                    );
                    try self.emitObligation(.arith_overflow, "no_overflow", span, pc_smt, goal);
                }
                break :blk res;
            },
            .add_wrap => try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ lv, rv }),
            .sub_wrap => try std.fmt.allocPrint(self.allocator, "(- {s} {s})", .{ lv, rv }),
            .mul_wrap => try std.fmt.allocPrint(self.allocator, "(* {s} {s})", .{ lv, rv }),
            .div, .mod => blk: {
                if (emit_obs) {
                    const div_goal = try std.fmt.allocPrint(self.allocator, "(not (= {s} 0))", .{rv});
                    try self.emitObligation(.div_by_zero, "divisor != 0", span, pc_smt, div_goal);
                    if (ty.min_bound) |mn| {
                        if (mn < 0) {
                            const ov_goal = try std.fmt.allocPrint(
                                self.allocator,
                                "(not (and (= {s} {s}) (= {s} (- 1))))",
                                .{ lv, try fmtIntLit(self.allocator, mn), rv },
                            );
                            try self.emitObligation(.arith_overflow, "no_signed_div_min_neg1", span, pc_smt, ov_goal);
                        }
                    }
                }
                const sym = if (op == .div) "jig_div_trunc" else "jig_rem_trunc";
                break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ sym, lv, rv });
            },
            .bit_and, .bit_or, .bit_xor, .shl, .shr => unreachable,
        };
    }

    fn execBlock(
        self: *VcGenerator,
        stmts: []const VcStmt,
        env: *EnvMap,
        old_env: *const EnvMap,
        pc_init: []const u8,
    ) anyerror!ExecOutcome {
        var cur_pc = pc_init;
        for (stmts) |st| {
            switch (st) {
                .var_decl => |vd| {
                    const val = try self.evalExpr(vd.init, env, old_env, null, cur_pc, true);
                    try env.put(vd.name, val);
                    try self.var_types.put(vd.name, vd.ty);
                },
                .assign => |a| {
                    const val = try self.evalExpr(a.value, env, old_env, null, cur_pc, true);
                    try env.put(a.name, val);
                },
                .field_assign => |fa| {
                    const val = try self.evalExpr(fa.value, env, old_env, null, cur_pc, true);
                    if (env.get(fa.object)) |cur_obj| {
                        switch (cur_obj) {
                            .struct_val => |sv| {
                                var new_fields = try self.allocator.alloc(SymField, sv.fields.len);
                                var updated = false;
                                for (sv.fields, 0..) |sf, idx| {
                                    if (std.mem.eql(u8, sf.name, fa.field_name)) {
                                        new_fields[idx] = .{ .name = sf.name, .val = val };
                                        updated = true;
                                    } else {
                                        new_fields[idx] = sf;
                                    }
                                }
                                if (!updated) {
                                    var ext = try self.allocator.alloc(SymField, sv.fields.len + 1);
                                    @memcpy(ext[0..sv.fields.len], sv.fields);
                                    ext[sv.fields.len] = .{ .name = fa.field_name, .val = val };
                                    new_fields = ext;
                                }
                                try env.put(fa.object, .{ .struct_val = .{ .ty = sv.ty, .fields = new_fields } });
                            },
                            else => {},
                        }
                    }
                },
                .assert_stmt => |ac| {
                    const goal = (try self.evalExpr(ac.expr, env, old_env, null, cur_pc, false)).scalar;
                    try self.emitObligation(.assert_check, ac.raw_text, ac.span, cur_pc, goal);
                },
                .expr_stmt => |es| {
                    _ = try self.evalExpr(es, env, old_env, null, cur_pc, true);
                },
                .return_stmt => |rs| {
                    const rv: ?SymVal = if (rs.value) |ve|
                        try self.evalExpr(ve, env, old_env, null, cur_pc, true)
                    else
                        null;
                    try self.returns.append(.{
                        .pc_smt = cur_pc,
                        .val = rv,
                        .final_env = try cloneEnv(self.allocator, env),
                    });
                    return .{ .alive = false, .pc_smt = cur_pc };
                },
                .if_stmt => |ifs| {
                    const cond_smt = (try self.evalExpr(ifs.cond, env, old_env, null, cur_pc, true)).scalar;
                    const pc_then = try andPc(self.allocator, cur_pc, cond_smt);
                    const pc_else = try andPc(self.allocator, cur_pc, try notPc(self.allocator, cond_smt));

                    var then_env = try cloneEnv(self.allocator, env);
                    var else_env = try cloneEnv(self.allocator, env);

                    const then_out = try self.execBlock(ifs.then_body, &then_env, old_env, pc_then);
                    const else_out = try self.execBlock(ifs.else_body, &else_env, old_env, pc_else);

                    if (then_out.alive and else_out.alive) {
                        var keys = std.ArrayList([]const u8).init(self.allocator);
                        defer keys.deinit();
                        var it = env.keyIterator();
                        while (it.next()) |kp| try keys.append(kp.*);
                        for (keys.items) |k| {
                            const tv = then_env.get(k) orelse continue;
                            const ev = else_env.get(k) orelse tv;
                            try env.put(k, try mergeSymValIte(self.allocator, cond_smt, tv, ev));
                        }
                    } else if (!then_out.alive and else_out.alive) {
                        env.* = else_env;
                        cur_pc = else_out.pc_smt;
                    } else if (then_out.alive and !else_out.alive) {
                        env.* = then_env;
                        cur_pc = then_out.pc_smt;
                    } else {
                        return .{ .alive = false, .pc_smt = cur_pc };
                    }
                },
                .while_stmt => |ws| {
                    // Step A: Collect all mutable variable names assigned anywhere in the loop body.
                    var mod_set = std.StringHashMap(void).init(self.allocator);
                    defer mod_set.deinit();
                    try collectAssignedVars(self.allocator, ws.body, &mod_set);

                    var modifies = std.ArrayList([]const u8).init(self.allocator);
                    defer modifies.deinit();
                    var mit = mod_set.keyIterator();
                    while (mit.next()) |kp| try modifies.append(kp.*);

                    // Step B: Base case — prove every invariant holds on loop entry.
                    for (ws.invariants) |inv| {
                        const inv_base = (try self.evalExpr(inv.expr, env, old_env, null, cur_pc, false)).scalar;
                        try self.emitObligation(.loop_invariant_base, inv.raw_text, inv.span, cur_pc, inv_base);
                    }

                    // Step C: Havoc all modified variables at the loop header cut point.
                    var hdr_env = try cloneEnv(self.allocator, env);
                    for (modifies.items) |m_name| {
                        const m_ty = self.var_types.get(m_name) orelse VcType.unboundedInt();
                        const prefix = try std.fmt.allocPrint(self.allocator, "{s}__havoc", .{m_name});
                        const fresh_val = try self.freshSymVal(prefix, m_ty);
                        try hdr_env.put(m_name, fresh_val);
                    }

                    var inv_conj: []const u8 = "true";
                    for (ws.invariants) |inv| {
                        const inv_hdr = (try self.evalExpr(inv.expr, &hdr_env, old_env, null, cur_pc, false)).scalar;
                        inv_conj = try andPc(self.allocator, inv_conj, inv_hdr);
                    }

                    const pc_inv = try andPc(self.allocator, cur_pc, inv_conj);
                    const cond_hdr = (try self.evalExpr(ws.cond, &hdr_env, old_env, null, pc_inv, true)).scalar;
                    const pc_body_entry = try andPc(self.allocator, pc_inv, cond_hdr);

                    // Step D: Inductive step in an isolated assumption scope.
                    const saved_assumps_len = self.assumptions.items.len;
                    var body_env = try cloneEnv(self.allocator, &hdr_env);
                    const body_out = try self.execBlock(ws.body, &body_env, old_env, pc_body_entry);
                    if (body_out.alive) {
                        for (ws.invariants) |inv| {
                            const inv_next = (try self.evalExpr(inv.expr, &body_env, old_env, null, body_out.pc_smt, false)).scalar;
                            try self.emitObligation(.loop_invariant_inductive, inv.raw_text, inv.span, body_out.pc_smt, inv_next);
                        }
                    }
                    self.assumptions.shrinkRetainingCapacity(saved_assumps_len);

                    // Step E: Post-loop continuation uses Havoc'd env + invariant /\ !cond.
                    env.* = hdr_env;
                    const post_loop_fact = try std.fmt.allocPrint(self.allocator, "(and {s} (not {s}))", .{ inv_conj, cond_hdr });
                    if (std.mem.eql(u8, cur_pc, "true")) {
                        try self.assumptions.append(post_loop_fact);
                    } else {
                        try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(=> {s} {s})", .{ cur_pc, post_loop_fact }));
                    }
                },
            }
        }
        return .{ .alive = true, .pc_smt = cur_pc };
    }

    pub fn generateVCs(self: *VcGenerator) ![]const ProofObligation {
        var env = EnvMap.init(self.allocator);
        var old_env = EnvMap.init(self.allocator);

        for (self.func.contract.params) |p| {
            const sym = try self.declareSymVal(p.name, p.ty);
            try env.put(p.name, sym);
            try old_env.put(p.name, sym);
            try self.var_types.put(p.name, p.ty);
        }

        for (self.func.entry_assumptions) |ea| {
            try self.assumptions.append(ea);
        }

        for (self.func.contract.requires) |req| {
            const req_smt = (try self.evalExpr(req.expr, &old_env, &old_env, null, "true", false)).scalar;
            try self.assumptions.append(req_smt);
        }

        const out = try self.execBlock(self.func.body, &env, &old_env, "true");
        if (out.alive) {
            try self.returns.append(.{
                .pc_smt = out.pc_smt,
                .val = null,
                .final_env = try cloneEnv(self.allocator, &env),
            });
        }

        for (self.func.contract.ensures) |ens| {
            for (self.returns.items) |rp| {
                const ens_smt = (try self.evalExpr(ens.expr, &rp.final_env, &old_env, rp.val, rp.pc_smt, false)).scalar;
                try self.emitObligation(.postcondition, ens.raw_text, ens.span, rp.pc_smt, ens_smt);
            }
        }

        return try self.obligations.toOwnedSlice();
    }
};

fn runZ3Query(allocator: std.mem.Allocator, smt2: []const u8) ![]const u8 {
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

pub fn verifyFnWithZ3(
    allocator: std.mem.Allocator,
    func: *const VcFn,
    callees: *const std.StringHashMap(VcContract),
    timeout_ms: u32,
) !VcRunResult {
    var gen = VcGenerator.init(allocator, func, callees, timeout_ms);
    const obligations = try gen.generateVCs();

    var res = VcRunResult{ .obligations = obligations.len };
    var refuted_list = std.ArrayList(RefutedItem).init(allocator);
    for (obligations) |ob| {
        const z3_out = runZ3Query(allocator, ob.smt2_query) catch {
            res.unknown += 1;
            if (res.first_failed_code == null) res.first_failed_code = "E_SMT_TIMEOUT";
            continue;
        };
        const nl = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
        const status = std.mem.trim(u8, z3_out[0..nl], " \r\t");
        if (std.mem.eql(u8, status, "unsat")) {
            res.proved += 1;
            if (ob.kind == .bounds_check) res.proven_bounds += 1;
        } else if (std.mem.eql(u8, status, "sat")) {
            res.refuted += 1;
            const model_slice = if (nl < z3_out.len) z3_out[nl + 1 ..] else "";
            var bv_hints = std.StringHashMap(model_parser.BitVecKind).init(allocator);
            for (func.contract.params) |pm| {
                switch (pm.ty.sort) {
                    .bitvec_sort => |bv| try bv_hints.put(pm.name, .{ .bits = bv.bits, .is_signed = bv.is_signed }),
                    else => {},
                }
            }
            const model_json = model_parser.parseModelToJson(allocator, model_slice, &bv_hints) catch "{}";
            var jbuf = std.ArrayList(u8).init(allocator);
            try jbuf.appendSlice("{\"solver\":\"z3\",\"status\":\"sat\",\"violated_clause\":");
            try diag.writeJsonString(jbuf.writer(), ob.clause_text);
            try jbuf.appendSlice(",\"model\":");
            try jbuf.appendSlice(model_json);
            try jbuf.append('}');
            const ce_json = try jbuf.toOwnedSlice();
            try refuted_list.append(.{
                .error_code = ob.error_code,
                .clause_text = ob.clause_text,
                .span = ob.span,
                .counterexample_raw = z3_out,
                .counterexample_json = ce_json,
            });
            if (res.first_failed_code == null) {
                res.first_failed_code = ob.error_code;
                res.first_failed_clause = ob.clause_text;
                res.first_failed_span = ob.span;
                res.first_counterexample = z3_out;
                res.first_counterexample_json = ce_json;
            }
        } else {
            res.unknown += 1;
            if (res.first_failed_code == null) res.first_failed_code = "E_SMT_TIMEOUT";
        }
    }
    res.refuted_items = try refuted_list.toOwnedSlice();
    return res;
}

fn mkExpr(allocator: std.mem.Allocator, e: VcExpr) !*const VcExpr {
    const p = try allocator.create(VcExpr);
    p.* = e;
    return p;
}

test "vcgen loop havoc proves inductive invariant and refutes pre-loop value leak" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "drain_frames.jig" };

    const i64_ty = VcType.i64Type();
    const buffered = try mkExpr(a, .{ .var_ref = .{ .name = "buffered", .ty = i64_ty } });
    const frame_size = try mkExpr(a, .{ .var_ref = .{ .name = "frame_size", .ty = i64_ty } });
    const rem = try mkExpr(a, .{ .var_ref = .{ .name = "rem", .ty = i64_ty } });
    const count = try mkExpr(a, .{ .var_ref = .{ .name = "count", .ty = i64_ty } });
    const zero = try mkExpr(a, .{ .int_lit = .{ .value = 0, .ty = i64_ty } });
    const one = try mkExpr(a, .{ .int_lit = .{ .value = 1, .ty = i64_ty } });
    const res_ref = try mkExpr(a, .{ .result_ref = i64_ty });

    const reqs = [_]VcClause{
        .{ .raw_text = "buffered >= 0", .expr = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = buffered, .right = zero, .ty = VcType.boolType(), .span = sp } }), .span = sp },
        .{ .raw_text = "frame_size > 0", .expr = try mkExpr(a, .{ .binary = .{ .op = .gt, .left = frame_size, .right = zero, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const invs = [_]VcClause{
        .{ .raw_text = "count >= 0", .expr = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = count, .right = zero, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const loop_body = [_]VcStmt{
        .{ .assign = .{ .name = "rem", .value = try mkExpr(a, .{ .binary = .{ .op = .sub_wrap, .left = rem, .right = frame_size, .ty = i64_ty, .span = sp } }), .span = sp } },
        .{ .assign = .{ .name = "count", .value = try mkExpr(a, .{ .binary = .{ .op = .add_wrap, .left = count, .right = one, .ty = i64_ty, .span = sp } }), .span = sp } },
    };
    const body = [_]VcStmt{
        .{ .var_decl = .{ .name = "rem", .ty = i64_ty, .init = buffered, .is_mutable = true, .span = sp } },
        .{ .var_decl = .{ .name = "count", .ty = i64_ty, .init = zero, .is_mutable = true, .span = sp } },
        .{ .while_stmt = .{
            .cond = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = rem, .right = frame_size, .ty = VcType.boolType(), .span = sp } }),
            .invariants = &invs,
            .body = &loop_body,
            .span = sp,
        } },
        .{ .return_stmt = .{ .value = count, .span = sp } },
    };
    const params = [_]VcParam{
        .{ .name = "buffered", .ty = i64_ty },
        .{ .name = "frame_size", .ty = i64_ty },
    };

    var callees = std.StringHashMap(VcContract).init(a);

    // Sound postcondition: `ensures result >= 0` must be proved via invariant + Havoc.
    const ens_ok = [_]VcClause{
        .{ .raw_text = "result >= 0", .expr = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = res_ref, .right = zero, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const fn_ok = VcFn{
        .contract = .{ .name = "drain_frames", .params = &params, .ret_ty = i64_ty, .requires = &reqs, .ensures = &ens_ok },
        .body = &body,
    };
    const r_ok = try verifyFnWithZ3(a, &fn_ok, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 0), r_ok.refuted);
    try std.testing.expectEqual(@as(usize, 0), r_ok.unknown);
    try std.testing.expect(r_ok.proved >= 3); // base + inductive + postcondition

    // Adversarial postcondition: `ensures result == 0` MUST be refuted (no pre-loop leak!).
    const ens_bad = [_]VcClause{
        .{ .raw_text = "result == 0", .expr = try mkExpr(a, .{ .binary = .{ .op = .eq, .left = res_ref, .right = zero, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const fn_bad = VcFn{
        .contract = .{ .name = "drain_frames_bad", .params = &params, .ret_ty = i64_ty, .requires = &reqs, .ensures = &ens_bad },
        .body = &body,
    };
    const r_bad = try verifyFnWithZ3(a, &fn_bad, &callees, 2000);
    try std.testing.expect(r_bad.refuted >= 1);
    try std.testing.expectEqualStrings("E_SMT_POSTCONDITION_FAILED", r_bad.first_failed_code.?);
}

test "vcgen guard-clause early return strengthens path condition for slice.len bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "guard_slice.jig" };

    const slice_ty = VcType.sliceInt();
    const i64_ty = VcType.i64Type();
    const buf = try mkExpr(a, .{ .var_ref = .{ .name = "buf", .ty = slice_ty } });
    const idx = try mkExpr(a, .{ .var_ref = .{ .name = "i", .ty = i64_ty } });
    const zero = try mkExpr(a, .{ .int_lit = .{ .value = 0, .ty = i64_ty } });
    const len_expr = try mkExpr(a, .{ .slice_len = buf });

    const guard_cond = try mkExpr(a, .{ .binary = .{
        .op = .or_op,
        .left = try mkExpr(a, .{ .binary = .{ .op = .lt, .left = idx, .right = zero, .ty = VcType.boolType(), .span = sp } }),
        .right = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = idx, .right = len_expr, .ty = VcType.boolType(), .span = sp } }),
        .ty = VcType.boolType(),
        .span = sp,
    } });
    const then_ret = [_]VcStmt{.{ .return_stmt = .{ .value = zero, .span = sp } }};
    const body = [_]VcStmt{
        .{ .if_stmt = .{ .cond = guard_cond, .then_body = &then_ret, .span = sp } },
        .{ .return_stmt = .{ .value = try mkExpr(a, .{ .slice_index = .{ .slice = buf, .idx = idx, .elem_ty = i64_ty, .span = sp } }), .span = sp } },
    };
    const params = [_]VcParam{
        .{ .name = "buf", .ty = slice_ty },
        .{ .name = "i", .ty = i64_ty },
    };
    const fn_guard = VcFn{
        .contract = .{ .name = "safe_get_guard", .params = &params, .ret_ty = i64_ty },
        .body = &body,
    };
    var callees = std.StringHashMap(VcContract).init(a);
    const res = try verifyFnWithZ3(a, &fn_guard, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), res.obligations);
    try std.testing.expectEqual(@as(usize, 1), res.proved);
    try std.testing.expectEqual(@as(usize, 0), res.refuted);
}

test "vcgen branch mutation merges struct fields via ite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "pair_merge.jig" };

    const i64_ty = VcType.i64Type();
    const pair_fields = [_]StructFieldSort{
        .{ .name = "a", .ty = i64_ty },
        .{ .name = "b", .ty = i64_ty },
    };
    const pair_ty = VcType.structType("Pair", &pair_fields);

    const x = try mkExpr(a, .{ .var_ref = .{ .name = "x", .ty = i64_ty } });
    const y = try mkExpr(a, .{ .var_ref = .{ .name = "y", .ty = i64_ty } });
    const p = try mkExpr(a, .{ .var_ref = .{ .name = "p", .ty = pair_ty } });
    const p_a = try mkExpr(a, .{ .field_access = .{ .object = p, .field_name = "a", .field_ty = i64_ty } });
    const p_b = try mkExpr(a, .{ .field_access = .{ .object = p, .field_name = "b", .field_ty = i64_ty } });
    const res_ref = try mkExpr(a, .{ .result_ref = i64_ty });

    const init_fields = [_]StructFieldInit{
        .{ .name = "a", .value = x },
        .{ .name = "b", .value = y },
    };
    const swap_fields = [_]StructFieldInit{
        .{ .name = "a", .value = y },
        .{ .name = "b", .value = p_b },
    };
    const then_body = [_]VcStmt{
        .{ .assign = .{ .name = "p", .value = try mkExpr(a, .{ .struct_lit = .{ .ty = pair_ty, .fields = &swap_fields } }), .span = sp } },
    };
    const body = [_]VcStmt{
        .{ .var_decl = .{ .name = "p", .ty = pair_ty, .init = try mkExpr(a, .{ .struct_lit = .{ .ty = pair_ty, .fields = &init_fields } }), .is_mutable = true, .span = sp } },
        .{ .if_stmt = .{
            .cond = try mkExpr(a, .{ .binary = .{ .op = .lt, .left = x, .right = y, .ty = VcType.boolType(), .span = sp } }),
            .then_body = &then_body,
            .span = sp,
        } },
        .{ .return_stmt = .{ .value = p_a, .span = sp } },
    };
    const params = [_]VcParam{
        .{ .name = "x", .ty = i64_ty },
        .{ .name = "y", .ty = i64_ty },
    };
    const ensures = [_]VcClause{
        .{
            .raw_text = "result >= x && result >= y",
            .expr = try mkExpr(a, .{ .binary = .{
                .op = .and_op,
                .left = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = res_ref, .right = x, .ty = VcType.boolType(), .span = sp } }),
                .right = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = res_ref, .right = y, .ty = VcType.boolType(), .span = sp } }),
                .ty = VcType.boolType(),
                .span = sp,
            } }),
            .span = sp,
        },
    };
    const fn_pair = VcFn{
        .contract = .{ .name = "max_pair", .params = &params, .ret_ty = i64_ty, .ensures = &ensures },
        .body = &body,
    };
    var callees = std.StringHashMap(VcContract).init(a);
    const res = try verifyFnWithZ3(a, &fn_pair, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), res.proved);
    try std.testing.expectEqual(@as(usize, 0), res.refuted);
}

test "vcgen modular call verifies callee requires and assumes opaque callee ensures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "modular_call.jig" };

    const i64_ty = VcType.i64Type();
    const v = try mkExpr(a, .{ .var_ref = .{ .name = "v", .ty = i64_ty } });
    const x = try mkExpr(a, .{ .var_ref = .{ .name = "x", .ty = i64_ty } });
    const zero = try mkExpr(a, .{ .int_lit = .{ .value = 0, .ty = i64_ty } });
    const two = try mkExpr(a, .{ .int_lit = .{ .value = 2, .ty = i64_ty } });
    const fifty = try mkExpr(a, .{ .int_lit = .{ .value = 50, .ty = i64_ty } });
    const hundred = try mkExpr(a, .{ .int_lit = .{ .value = 100, .ty = i64_ty } });
    const two_hundred = try mkExpr(a, .{ .int_lit = .{ .value = 200, .ty = i64_ty } });
    const res_ref = try mkExpr(a, .{ .result_ref = i64_ty });

    const callee_params = [_]VcParam{.{ .name = "v", .ty = i64_ty }};
    const callee_reqs = [_]VcClause{
        .{
            .raw_text = "0 <= v && v <= 100",
            .expr = try mkExpr(a, .{ .binary = .{
                .op = .and_op,
                .left = try mkExpr(a, .{ .binary = .{ .op = .le, .left = zero, .right = v, .ty = VcType.boolType(), .span = sp } }),
                .right = try mkExpr(a, .{ .binary = .{ .op = .le, .left = v, .right = hundred, .ty = VcType.boolType(), .span = sp } }),
                .ty = VcType.boolType(),
                .span = sp,
            } }),
            .span = sp,
        },
    };
    const callee_ens = [_]VcClause{
        .{
            .raw_text = "result == v * 2",
            .expr = try mkExpr(a, .{ .binary = .{
                .op = .eq,
                .left = res_ref,
                .right = try mkExpr(a, .{ .binary = .{ .op = .mul, .left = v, .right = two, .ty = i64_ty, .span = sp } }),
                .ty = VcType.boolType(),
                .span = sp,
            } }),
            .span = sp,
        },
    };
    var callees = std.StringHashMap(VcContract).init(a);
    try callees.put("double_bounded", .{
        .name = "double_bounded",
        .params = &callee_params,
        .ret_ty = i64_ty,
        .requires = &callee_reqs,
        .ensures = &callee_ens,
    });

    const call_args = [_]*const VcExpr{x};
    const caller_body = [_]VcStmt{
        .{ .return_stmt = .{ .value = try mkExpr(a, .{ .call = .{ .callee = "double_bounded", .args = &call_args, .ret_ty = i64_ty, .span = sp } }), .span = sp } },
    };
    const caller_params = [_]VcParam{.{ .name = "x", .ty = i64_ty }};
    const caller_ens = [_]VcClause{
        .{ .raw_text = "result <= 100", .expr = try mkExpr(a, .{ .binary = .{ .op = .le, .left = res_ref, .right = hundred, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };

    const req_ok = [_]VcClause{
        .{
            .raw_text = "0 <= x && x <= 50",
            .expr = try mkExpr(a, .{ .binary = .{
                .op = .and_op,
                .left = try mkExpr(a, .{ .binary = .{ .op = .le, .left = zero, .right = x, .ty = VcType.boolType(), .span = sp } }),
                .right = try mkExpr(a, .{ .binary = .{ .op = .le, .left = x, .right = fifty, .ty = VcType.boolType(), .span = sp } }),
                .ty = VcType.boolType(),
                .span = sp,
            } }),
            .span = sp,
        },
    };
    const fn_ok = VcFn{
        .contract = .{ .name = "caller_ok", .params = &caller_params, .ret_ty = i64_ty, .requires = &req_ok, .ensures = &caller_ens },
        .body = &caller_body,
    };
    const r_ok = try verifyFnWithZ3(a, &fn_ok, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 0), r_ok.refuted);
    try std.testing.expect(r_ok.proved >= 2);

    const req_bad = [_]VcClause{
        .{
            .raw_text = "0 <= x && x <= 200",
            .expr = try mkExpr(a, .{ .binary = .{
                .op = .and_op,
                .left = try mkExpr(a, .{ .binary = .{ .op = .le, .left = zero, .right = x, .ty = VcType.boolType(), .span = sp } }),
                .right = try mkExpr(a, .{ .binary = .{ .op = .le, .left = x, .right = two_hundred, .ty = VcType.boolType(), .span = sp } }),
                .ty = VcType.boolType(),
                .span = sp,
            } }),
            .span = sp,
        },
    };
    const fn_bad = VcFn{
        .contract = .{ .name = "caller_bad", .params = &caller_params, .ret_ty = i64_ty, .requires = &req_bad, .ensures = &caller_ens },
        .body = &caller_body,
    };
    const r_bad = try verifyFnWithZ3(a, &fn_bad, &callees, 2000);
    try std.testing.expect(r_bad.refuted >= 1);
    try std.testing.expectEqualStrings("E_SMT_PRECONDITION_UNPROVEN", r_bad.first_failed_code.?);
}

test "vcgen signed vs unsigned BitVec(8) negative literal and right shift" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "bv_shift.jig" };
    var callees = std.StringHashMap(VcContract).init(a);

    // Signed i8: -4 >> 1 == -2 (arithmetic right shift `bvashr` + `bvneg`).
    const i8_bv = VcType.bitVec(8, true);
    const neg4 = try mkExpr(a, .{ .int_lit = .{ .value = -4, .ty = i8_bv } });
    const neg2 = try mkExpr(a, .{ .int_lit = .{ .value = -2, .ty = i8_bv } });
    const one_s = try mkExpr(a, .{ .int_lit = .{ .value = 1, .ty = i8_bv } });
    const res_s = try mkExpr(a, .{ .result_ref = i8_bv });
    const body_s = [_]VcStmt{
        .{ .return_stmt = .{ .value = try mkExpr(a, .{ .binary = .{ .op = .shr, .left = neg4, .right = one_s, .ty = i8_bv, .span = sp } }), .span = sp } },
    };
    const ens_s = [_]VcClause{
        .{ .raw_text = "result == -2", .expr = try mkExpr(a, .{ .binary = .{ .op = .eq, .left = res_s, .right = neg2, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const fn_s = VcFn{
        .contract = .{ .name = "signed_shr", .params = &.{}, .ret_ty = i8_bv, .ensures = &ens_s },
        .body = &body_s,
        .use_bitvec = true,
    };
    const r_s = try verifyFnWithZ3(a, &fn_s, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 2), r_s.proved); // shift_oob + postcondition
    try std.testing.expectEqual(@as(usize, 0), r_s.refuted);

    // Unsigned u8: 252 >> 1 == 126 (logical right shift `bvlshr`).
    const u8_bv = VcType.bitVec(8, false);
    const v252 = try mkExpr(a, .{ .int_lit = .{ .value = 252, .ty = u8_bv } });
    const v126 = try mkExpr(a, .{ .int_lit = .{ .value = 126, .ty = u8_bv } });
    const one_u = try mkExpr(a, .{ .int_lit = .{ .value = 1, .ty = u8_bv } });
    const res_u = try mkExpr(a, .{ .result_ref = u8_bv });
    const body_u = [_]VcStmt{
        .{ .return_stmt = .{ .value = try mkExpr(a, .{ .binary = .{ .op = .shr, .left = v252, .right = one_u, .ty = u8_bv, .span = sp } }), .span = sp } },
    };
    const ens_u = [_]VcClause{
        .{ .raw_text = "result == 126", .expr = try mkExpr(a, .{ .binary = .{ .op = .eq, .left = res_u, .right = v126, .ty = VcType.boolType(), .span = sp } }), .span = sp },
    };
    const fn_u = VcFn{
        .contract = .{ .name = "unsigned_shr", .params = &.{}, .ret_ty = u8_bv, .ensures = &ens_u },
        .body = &body_u,
        .use_bitvec = true,
    };
    const r_u = try verifyFnWithZ3(a, &fn_u, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 2), r_u.proved);
    try std.testing.expectEqual(@as(usize, 0), r_u.refuted);
}

// =========================================================================
// M14 T14.2: SMT Ghost Heap Model for Arena(T) / Handle(T) (Spec 05 §1.3)
// =========================================================================

pub const ArenaGhostState = struct {
    alive: []const u8, // SMT Array Int -> Bool
    gen: []const u8,   // SMT Array Int -> Int (strictly monotonic >= 1)
    vals: []const u8,  // SMT Array Int -> elem_sort
    next: []const u8,  // SMT Int (next free slot index)
    len: []const u8,   // SMT Int (live element count)
};

pub const ArenaGhostHandle = struct {
    idx: []const u8,
    gen: []const u8,
};

pub fn emitArenaInit(allocator: std.mem.Allocator, name: []const u8, elem_sort: []const u8, w: anytype) !ArenaGhostState {
    const alive = try std.fmt.allocPrint(allocator, "{s}__alive_0", .{name});
    const gen = try std.fmt.allocPrint(allocator, "{s}__gen_0", .{name});
    const vals = try std.fmt.allocPrint(allocator, "{s}__vals_0", .{name});
    const next = try std.fmt.allocPrint(allocator, "{s}__next_0", .{name});
    const len = try std.fmt.allocPrint(allocator, "{s}__len_0", .{name});
    try w.print("(declare-const {s} (Array Int Bool))\n", .{alive});
    try w.print("(declare-const {s} (Array Int Int))\n", .{gen});
    try w.print("(declare-const {s} (Array Int {s}))\n", .{ vals, elem_sort });
    try w.print("(declare-const {s} Int)\n", .{next});
    try w.print("(declare-const {s} Int)\n", .{len});
    try w.print("(assert (= {s} ((as const (Array Int Bool)) false)))\n", .{alive});
    try w.print("(assert (= {s} ((as const (Array Int Int)) 1)))\n", .{gen});
    try w.print("(assert (= {s} 0))\n", .{next});
    try w.print("(assert (= {s} 0))\n", .{len});
    return .{ .alive = alive, .gen = gen, .vals = vals, .next = next, .len = len };
}

pub fn emitArenaIsAlive(w: anytype, st: ArenaGhostState, h: ArenaGhostHandle) !void {
    try w.print("(and (select {s} {s}) (= (select {s} {s}) {s}))", .{ st.alive, h.idx, st.gen, h.idx, h.gen });
}

pub fn emitArenaAlloc(
    allocator: std.mem.Allocator,
    base_name: []const u8,
    step: usize,
    elem_sort: []const u8,
    prev: ArenaGhostState,
    slot_expr: []const u8,
    val_expr: []const u8,
    w: anytype,
) !struct { state: ArenaGhostState, handle: ArenaGhostHandle } {
    const alive = try std.fmt.allocPrint(allocator, "{s}__alive_{d}", .{ base_name, step });
    const gen = try std.fmt.allocPrint(allocator, "{s}__gen_{d}", .{ base_name, step });
    const vals = try std.fmt.allocPrint(allocator, "{s}__vals_{d}", .{ base_name, step });
    const next = try std.fmt.allocPrint(allocator, "{s}__next_{d}", .{ base_name, step });
    const len = try std.fmt.allocPrint(allocator, "{s}__len_{d}", .{ base_name, step });
    const h_idx = try std.fmt.allocPrint(allocator, "{s}__hidx_{d}", .{ base_name, step });
    const h_gen = try std.fmt.allocPrint(allocator, "{s}__hgen_{d}", .{ base_name, step });

    try w.print("(declare-const {s} Int)\n", .{h_idx});
    try w.print("(declare-const {s} Int)\n", .{h_gen});
    try w.print("(assert (= {s} {s}))\n", .{ h_idx, slot_expr });
    // Slot must not currently be alive when allocated/reused.
    try w.print("(assert (not (select {s} {s})))\n", .{ prev.alive, h_idx });
    try w.print("(assert (>= (select {s} {s}) 1))\n", .{ prev.gen, h_idx });
    try w.print("(assert (= {s} (select {s} {s})))\n", .{ h_gen, prev.gen, h_idx });

    try w.print("(declare-const {s} (Array Int Bool))\n", .{alive});
    try w.print("(declare-const {s} (Array Int Int))\n", .{gen});
    try w.print("(declare-const {s} (Array Int {s}))\n", .{ vals, elem_sort });
    try w.print("(declare-const {s} Int)\n", .{next});
    try w.print("(declare-const {s} Int)\n", .{len});
    try w.print("(assert (= {s} (store {s} {s} true)))\n", .{ alive, prev.alive, h_idx });
    try w.print("(assert (= {s} {s}))\n", .{ gen, prev.gen });
    try w.print("(assert (= {s} (store {s} {s} {s})))\n", .{ vals, prev.vals, h_idx, val_expr });
    try w.print("(assert (>= {s} {s}))\n", .{ next, prev.next });
    try w.print("(assert (= {s} (+ {s} 1)))\n", .{ len, prev.len });

    return .{
        .state = .{ .alive = alive, .gen = gen, .vals = vals, .next = next, .len = len },
        .handle = .{ .idx = h_idx, .gen = h_gen },
    };
}

pub fn emitArenaRemove(
    allocator: std.mem.Allocator,
    base_name: []const u8,
    step: usize,
    elem_sort: []const u8,
    prev: ArenaGhostState,
    h: ArenaGhostHandle,
    w: anytype,
) !ArenaGhostState {
    const alive = try std.fmt.allocPrint(allocator, "{s}__alive_{d}", .{ base_name, step });
    const gen = try std.fmt.allocPrint(allocator, "{s}__gen_{d}", .{ base_name, step });
    const vals = try std.fmt.allocPrint(allocator, "{s}__vals_{d}", .{ base_name, step });
    const next = try std.fmt.allocPrint(allocator, "{s}__next_{d}", .{ base_name, step });
    const len = try std.fmt.allocPrint(allocator, "{s}__len_{d}", .{ base_name, step });

    try w.print("(declare-const {s} (Array Int Bool))\n", .{alive});
    try w.print("(declare-const {s} (Array Int Int))\n", .{gen});
    try w.print("(declare-const {s} (Array Int {s}))\n", .{ vals, elem_sort });
    try w.print("(declare-const {s} Int)\n", .{next});
    try w.print("(declare-const {s} Int)\n", .{len});
    try w.print("(assert (= {s} (ite (and (select {s} {s}) (= (select {s} {s}) {s})) (store {s} {s} false) {s})))\n", .{
        alive, prev.alive, h.idx, prev.gen, h.idx, h.gen, prev.alive, h.idx, prev.alive,
    });
    // Strictly increment generation on live remove so reused slot invalidates stale handles!
    try w.print("(assert (= {s} (ite (and (select {s} {s}) (= (select {s} {s}) {s})) (store {s} {s} (+ (select {s} {s}) 1)) {s})))\n", .{
        gen, prev.alive, h.idx, prev.gen, h.idx, h.gen, prev.gen, h.idx, prev.gen, h.idx, prev.gen,
    });
    try w.print("(assert (= {s} {s}))\n", .{ vals, prev.vals });
    try w.print("(assert (= {s} {s}))\n", .{ next, prev.next });
    try w.print("(assert (= {s} (ite (and (select {s} {s}) (= (select {s} {s}) {s})) (- {s} 1) {s})))\n", .{
        len, prev.alive, h.idx, prev.gen, h.idx, h.gen, prev.len, prev.len,
    });

    return .{ .alive = alive, .gen = gen, .vals = vals, .next = next, .len = len };
}

test "M14 T14.2: live Z3 proves stale handle invalidation after remove and slot-reuse alloc" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var smt = std.ArrayList(u8).init(a);
    const w = smt.writer();
    try w.writeAll("(set-logic ALL)\n");
    const s0 = try emitArenaInit(a, "a", "Int", w);
    const r1 = try emitArenaAlloc(a, "a", 1, "Int", s0, "0", "10", w);
    const s2 = try emitArenaRemove(a, "a", 2, "Int", r1.state, r1.handle, w);
    // Explicitly reuse the EXACT same slot index `0` for the new allocation `v2 = 99`!
    const r3 = try emitArenaAlloc(a, "a", 3, "Int", s2, r1.handle.idx, "99", w);

    // Negation of safety property: can stale handle r1.handle ever be alive after reuse,
    // OR can r3.handle fail to be alive, OR can r3's value differ from 99, OR can len != 1?
    try w.writeAll("(assert (or ");
    try emitArenaIsAlive(w, r3.state, r1.handle);
    try w.writeAll(" (not ");
    try emitArenaIsAlive(w, r3.state, r3.handle);
    try w.print(") (not (= (select {s} {s}) 99)) (not (= {s} 1))))\n", .{ r3.state.vals, r3.handle.idx, r3.state.len });
    try w.writeAll("(check-sat)\n");

    const out = try runZ3Query(a, smt.items);
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    try std.testing.expectEqualStrings("unsat", trimmed);
}
