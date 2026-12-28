const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const model_parser = @import("model_parser.zig");
pub const z3_pipe = @import("z3_pipe.zig");
pub const triage = @import("triage.zig");

pub var global_rlimit: u64 = 5_000_000;
pub var global_use_vc_cache: bool = true;

fn isSmtIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '!';
}

fn collectSmtTokens(_: std.mem.Allocator, expr: []const u8, out: *std.StringHashMap(void)) !void {
    var i: usize = 0;
    while (i < expr.len) {
        if (isSmtIdentChar(expr[i]) and !std.ascii.isDigit(expr[i])) {
            const start = i;
            while (i < expr.len and isSmtIdentChar(expr[i])) : (i += 1) {}
            const tok = expr[start..i];
            try out.put(tok, {});
        } else {
            i += 1;
        }
    }
}

fn extractDeclaredName(decl: []const u8) ?[]const u8 {
    const prefix = "(declare-const ";
    if (!std.mem.startsWith(u8, decl, prefix)) return null;
    const rest = decl[prefix.len..];
    var i: usize = 0;
    while (i < rest.len and rest[i] != ' ' and rest[i] != ')') : (i += 1) {}
    if (i == 0) return null;
    return rest[0..i];
}

pub fn pruneCoi(
    allocator: std.mem.Allocator,
    decls: []const []const u8,
    assumptions: []const []const u8,
    pc_smt: []const u8,
    goal_smt: []const u8,
) !struct { decls: []const []const u8, assumptions: []const []const u8 } {
    var live_syms = std.StringHashMap(void).init(allocator);
    try collectSmtTokens(allocator, pc_smt, &live_syms);
    try collectSmtTokens(allocator, goal_smt, &live_syms);

    const a_used = try allocator.alloc(bool, assumptions.len);
    @memset(a_used, false);
    const a_syms = try allocator.alloc(std.StringHashMap(void), assumptions.len);
    for (assumptions, 0..) |a, i| {
        a_syms[i] = std.StringHashMap(void).init(allocator);
        try collectSmtTokens(allocator, a, &a_syms[i]);
    }

    // Fixed-point backward closure over assumptions sharing a live symbol
    var changed = true;
    while (changed) {
        changed = false;
        for (assumptions, 0..) |_, i| {
            if (a_used[i]) continue;
            var overlaps = false;
            var it = a_syms[i].keyIterator();
            while (it.next()) |kp| {
                if (live_syms.contains(kp.*)) {
                    overlaps = true;
                    break;
                }
            }
            if (overlaps) {
                a_used[i] = true;
                changed = true;
                var it2 = a_syms[i].keyIterator();
                while (it2.next()) |kp| {
                    try live_syms.put(kp.*, {});
                }
            }
        }
    }

    var kept_decls = std.ArrayList([]const u8).init(allocator);
    for (decls) |d| {
        if (extractDeclaredName(d)) |name| {
            if (live_syms.contains(name)) try kept_decls.append(d);
        } else {
            try kept_decls.append(d);
        }
    }
    var kept_assumps = std.ArrayList([]const u8).init(allocator);
    for (assumptions, 0..) |a, i| {
        if (a_used[i]) try kept_assumps.append(a);
    }
    return .{
        .decls = try kept_decls.toOwnedSlice(),
        .assumptions = try kept_assumps.toOwnedSlice(),
    };
}

pub const StructFieldSort = struct {
    name: []const u8,
    ty: VcType,
};

pub const EnumVariantSort = struct {
    name: []const u8,
    discr: i128,
    payload_ty: ?*const VcType = null,
};

pub const SmtSort = union(enum) {
    bool_sort,
    int_sort,
    bitvec_sort: struct { bits: u16, is_signed: bool },
    slice_sort: struct {
        elem_is_bv: bool = false,
        elem_bits: u16 = 64,
        elem_is_signed: bool = true,
        elem_min: ?i128 = std.math.minInt(i64),
        elem_max: ?i128 = std.math.maxInt(i64),
        fixed_len: ?u64 = null,
        elem_ty: ?*const VcType = null,
    },
    struct_sort: struct { name: []const u8, fields: []const StructFieldSort },
    optional_sort: struct { inner: *const VcType },
    err_union_sort: struct { ok_ty: *const VcType, err_tags: []const []const u8 = &.{} },
    enum_sort: struct { name: []const u8, variants: []const EnumVariantSort },
    arena_sort: struct { elem_ty: *const VcType },
    handle_sort: struct { elem_name: []const u8 },
    vec_sort: struct { elem_ty: *const VcType },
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

    pub fn intBounded(min: ?i128, max: ?i128) VcType {
        return .{ .sort = .int_sort, .min_bound = min, .max_bound = max };
    }

    pub fn i8Type() VcType {
        return intBounded(std.math.minInt(i8), std.math.maxInt(i8));
    }

    pub fn u8Type() VcType {
        return intBounded(0, std.math.maxInt(u8));
    }

    pub fn i16Type() VcType {
        return intBounded(std.math.minInt(i16), std.math.maxInt(i16));
    }

    pub fn u16Type() VcType {
        return intBounded(0, std.math.maxInt(u16));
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

    pub fn sliceOf(elem: VcType) VcType {
        return switch (elem.sort) {
            .bitvec_sort => |bv| .{ .sort = .{ .slice_sort = .{
                .elem_is_bv = true,
                .elem_bits = bv.bits,
                .elem_is_signed = bv.is_signed,
                .elem_min = null,
                .elem_max = null,
                .fixed_len = null,
            } } },
            .int_sort => .{ .sort = .{ .slice_sort = .{
                .elem_is_bv = false,
                .elem_bits = 64,
                .elem_is_signed = (elem.min_bound == null or elem.min_bound.? < 0),
                .elem_min = elem.min_bound,
                .elem_max = elem.max_bound,
                .fixed_len = null,
            } } },
            else => .{ .sort = .{ .slice_sort = .{
                .elem_is_bv = false,
                .elem_bits = 64,
                .elem_is_signed = true,
                .elem_min = null,
                .elem_max = null,
                .fixed_len = null,
            } } },
        };
    }

    pub fn arrayOf(len: u64, elem: VcType) VcType {
        var ty = sliceOf(elem);
        ty.sort.slice_sort.fixed_len = len;
        return ty;
    }

    pub fn structType(name: []const u8, fields: []const StructFieldSort) VcType {
        return .{ .sort = .{ .struct_sort = .{ .name = name, .fields = fields } } };
    }

    pub fn optionalOf(inner: *const VcType) VcType {
        return .{ .sort = .{ .optional_sort = .{ .inner = inner } } };
    }

    pub fn errUnionOf(ok_ty: *const VcType, err_tags: []const []const u8) VcType {
        return .{ .sort = .{ .err_union_sort = .{ .ok_ty = ok_ty, .err_tags = err_tags } } };
    }

    pub fn enumType(name: []const u8, variants: []const EnumVariantSort) VcType {
        return .{ .sort = .{ .enum_sort = .{ .name = name, .variants = variants } } };
    }

    pub fn arenaOf(elem_ty: *const VcType) VcType {
        return .{ .sort = .{ .arena_sort = .{ .elem_ty = elem_ty } } };
    }

    pub fn handleOf(elem_name: []const u8) VcType {
        return .{ .sort = .{ .handle_sort = .{ .elem_name = elem_name } } };
    }

    pub fn vecOf(elem_ty: *const VcType) VcType {
        return .{ .sort = .{ .vec_sort = .{ .elem_ty = elem_ty } } };
    }
};

pub const StructFieldInit = struct {
    name: []const u8,
    value: *const VcExpr,
};

pub const VcMatchPattern = union(enum) {
    wildcard,
    bool_lit: bool,
    int_lit: i128,
    variant: struct {
        discr: i128,
        payload_idx: ?usize = null,
        binding_name: ?[]const u8 = null,
        binding_ty: ?VcType = null,
    },
};

pub const VcMatchArm = struct {
    pattern: VcMatchPattern,
    body_stmts: []const VcStmt = &.{},
    body_expr: ?*const VcExpr = null,
    span: diag.Span = .{},
};

pub const VcLvalueStep = union(enum) {
    field: []const u8,
    index: struct { idx: *const VcExpr, span: diag.Span },
};

pub const VcLvalue = struct {
    root: []const u8,
    steps: []const VcLvalueStep = &.{},
};

pub const VcExpr = union(enum) {
    int_lit: struct { value: i128, ty: VcType },
    bool_lit: bool,
    null_lit: VcType,
    opt_some: struct { value: *const VcExpr, opt_ty: VcType },
    opt_is_some: *const VcExpr,
    opt_unwrap: struct { operand: *const VcExpr, span: diag.Span },
    err_ok: struct { value: *const VcExpr, err_union_ty: VcType },
    err_lit: struct { tag_idx: u32, err_union_ty: VcType },
    err_is_ok: *const VcExpr,
    err_tag: *const VcExpr,
    try_expr: struct { operand: *const VcExpr, ret_err_union_ty: VcType, span: diag.Span },
    catch_expr: struct {
        operand: *const VcExpr,
        err_bind: ?[]const u8 = null,
        fallback_stmts: []const VcStmt = &.{},
        fallback_expr: ?*const VcExpr = null,
        result_ty: VcType,
        span: diag.Span,
    },
    enum_lit: struct { enum_ty: VcType, variant_idx: usize, payload: ?*const VcExpr = null },
    match_expr: struct {
        subject: *const VcExpr,
        arms: []const VcMatchArm,
        result_ty: VcType,
        span: diag.Span,
    },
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
    subslice: struct {
        slice: *const VcExpr,
        start: *const VcExpr,
        end: *const VcExpr,
        span: diag.Span,
    },
    array_lit: struct {
        elems: []const *const VcExpr,
        elem_ty: VcType,
        repeat_count: ?usize = null,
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
    bit_builtin: struct {
        kind: ast.BitBuiltinKind,
        operand: *const VcExpr,
        from_ty: VcType,
        op_bits: u16,
        ret_ty: VcType,
        span: diag.Span,
    },
    bitfield_check: struct {
        operand: *const VcExpr,
        from_ty: VcType,
        max_val: u128,
        dst_bits: u16,
        span: diag.Span,
    },
    call: struct {
        callee: []const u8,
        args: []const *const VcExpr,
        inout_targets: []const ?VcLvalue = &.{},
        ret_ty: VcType,
        span: diag.Span,
    },
    arena_init: VcType,
    arena_alloc: struct {
        arena_var: []const u8,
        value: *const VcExpr,
        wrap_err_union: bool = true,
        span: diag.Span,
    },
    arena_get: struct {
        arena: *const VcExpr,
        handle: *const VcExpr,
    },
    arena_set: struct {
        arena_var: []const u8,
        handle: *const VcExpr,
        value: *const VcExpr,
        require_alive: bool = false,
        span: diag.Span,
    },
    arena_remove: struct {
        arena_var: []const u8,
        handle: *const VcExpr,
        span: diag.Span,
    },
    arena_is_alive: struct {
        arena: *const VcExpr,
        handle: *const VcExpr,
    },
    arena_len: *const VcExpr,
    vec_init: VcType,
    vec_with_capacity: struct {
        vec_ty: VcType,
        cap: *const VcExpr,
        span: diag.Span,
    },
    vec_push: struct {
        vec_var: []const u8,
        item: *const VcExpr,
        span: diag.Span,
    },
    vec_pop: struct {
        vec_var: []const u8,
        span: diag.Span,
    },
    vec_clear: struct {
        vec_var: []const u8,
        span: diag.Span,
    },
    vec_truncate: struct {
        vec_var: []const u8,
        new_len: *const VcExpr,
        span: diag.Span,
    },
    vec_append_slice: struct {
        vec_var: []const u8,
        src: *const VcExpr,
        span: diag.Span,
    },
    vec_as_slice: struct {
        vec_expr: *const VcExpr,
        span: diag.Span,
    },
    vec_at: struct {
        vec_expr: *const VcExpr,
        idx: *const VcExpr,
        span: diag.Span,
    },
};

pub const VcClause = struct {
    raw_text: []const u8,
    expr: *const VcExpr,
    prover_hint: ast.ProverHint = .default,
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
    index_assign: struct {
        object: []const u8,
        idx: *const VcExpr,
        value: *const VcExpr,
        span: diag.Span,
    },
    lvalue_assign: struct {
        target: VcLvalue,
        value: *const VcExpr,
        span: diag.Span,
    },
    break_stmt: diag.Span,
    continue_stmt: diag.Span,
    arena_assert_alive: struct {
        arena: *const VcExpr,
        handle: *const VcExpr,
        span: diag.Span,
    },
    if_stmt: struct {
        cond: *const VcExpr,
        then_body: []const VcStmt,
        else_body: []const VcStmt = &.{},
        span: diag.Span,
    },
    match_stmt: struct {
        subject: *const VcExpr,
        arms: []const VcMatchArm,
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

pub const VcStructInvariant = struct {
    name: []const u8,
    expr: *const VcExpr,
    raw_text: []const u8,
    span: diag.Span,
};

pub const VcFn = struct {
    contract: VcContract,
    body: []const VcStmt,
    use_bitvec: bool = false,
    entry_assumptions: []const []const u8 = &.{},
    struct_invariants: []const VcStructInvariant = &.{},
};

pub const SymField = struct {
    name: []const u8,
    val: SymVal,
};

pub const SymArenaField = struct {
    name: []const u8,
    vals: SymArenaVals,
};

/// Recursive Structure-of-Arrays representation for `Arena(T)` element values,
/// keeping every query strictly quantifier-free in `QF_AUFLIA` / `QF_ABV`.
pub const SymArenaVals = union(enum) {
    scalar_arr: struct {
        arr_smt: []const u8,
        min_bound: ?i128 = null,
        max_bound: ?i128 = null,
        is_bv: bool = false,
        bv_bits: u16 = 64,
    },
    struct_arr: struct {
        ty: VcType,
        fields: []const SymArenaField,
    },
    opt_arr: struct {
        is_some_arr: []const u8,
        inner: *SymArenaVals,
    },
    handle_arr: struct {
        idx_arr: []const u8,
        gen_arr: []const u8,
    },
    enum_arr: struct {
        ty: VcType,
        tag_arr: []const u8,
        payloads: []const ?*SymArenaVals,
    },
};

/// Symbolic representation of a program value during VC generation.
pub const SymVal = union(enum) {
    scalar: []const u8,
    slice: struct {
        arr_smt: []const u8,
        offset_smt: []const u8 = "0",
        len_smt: []const u8,
        elem_min: ?i128 = std.math.minInt(i64),
        elem_max: ?i128 = std.math.maxInt(i64),
        elem_is_bv: bool = false,
        col_vals: ?*SymArenaVals = null,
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
    enum_val: struct {
        ty: VcType,
        tag_smt: []const u8,
        payloads: []const ?*SymVal,
    },
    arena_val: struct {
        elem_ty: VcType,
        alive_smt: []const u8,
        gen_smt: []const u8,
        vals: SymArenaVals,
        next_smt: []const u8,
        len_smt: []const u8,
    },
    handle_val: struct {
        idx_smt: []const u8,
        gen_smt: []const u8,
    },
    vec: struct {
        elem_ty: VcType,
        arr_smt: []const u8,
        len_smt: []const u8,
        cap_smt: []const u8,
        col_vals: ?*SymArenaVals = null,
    },
};

pub const ObligationKind = enum {
    div_by_zero,
    arith_overflow,
    shift_oob,
    bounds_check,
    null_deref,
    stale_handle,
    call_precondition,
    loop_invariant_base,
    loop_invariant_inductive,
    struct_invariant,
    assert_check,
    postcondition,
    vacuous_spec,

    pub fn errorCode(self: ObligationKind) []const u8 {
        return switch (self) {
            .div_by_zero => "E_SMT_DIV_BY_ZERO",
            .arith_overflow => "E_SMT_OVERFLOW",
            .shift_oob => "E_SMT_SHIFT_OOB",
            .bounds_check => "E_SMT_BOUNDS_FAILED",
            .null_deref => "E_SMT_NULL_DEREF",
            .stale_handle => "E_SMT_STALE_HANDLE",
            .call_precondition => "E_SMT_PRECONDITION_UNPROVEN",
            .loop_invariant_base, .loop_invariant_inductive => "E_SMT_INVARIANT_FAILED",
            .struct_invariant => "E_SMT_STRUCT_INVARIANT_FAILED",
            .assert_check => "E_SMT_ASSERT_FAILED",
            .postcondition => "E_SMT_POSTCONDITION_FAILED",
            .vacuous_spec => "E_SMT_VACUOUS_SPEC",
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
    triage: ?diag.TriageInfo = null,
    conflict_chain: []const diag.ConflictNode = &.{},
};

pub const ProvedSiteKind = enum {
    bounds_check,
    arith_overflow,
    div_by_zero,
};

pub const ProvedSite = struct {
    module_id: []const u8 = "",
    fn_name: []const u8,
    file: []const u8,
    byte_start: u32,
    kind: ProvedSiteKind,
};

pub const ProvedSiteSet = struct {
    sites: []const ProvedSite = &.{},
    module_verified_clean: bool = false,

    fn fnNameMatches(mangled_or_plain: []const u8, plain_decl: []const u8) bool {
        if (std.mem.eql(u8, mangled_or_plain, plain_decl)) return true;
        if (plain_decl.len == 0) return false;
        // Exact Jig Itanium-style mangling: _J<mod_len><mod><decl_len><decl>[I<type_args>E]
        if (std.mem.startsWith(u8, mangled_or_plain, "_J")) {
            var i: usize = 2;
            var mod_len: usize = 0;
            var has_mod_digits = false;
            while (i < mangled_or_plain.len and mangled_or_plain[i] >= '0' and mangled_or_plain[i] <= '9') : (i += 1) {
                has_mod_digits = true;
                mod_len = mod_len * 10 + (mangled_or_plain[i] - '0');
            }
            if (has_mod_digits and i + mod_len <= mangled_or_plain.len) {
                i += mod_len;
                var decl_len: usize = 0;
                var has_decl_digits = false;
                while (i < mangled_or_plain.len and mangled_or_plain[i] >= '0' and mangled_or_plain[i] <= '9') : (i += 1) {
                    has_decl_digits = true;
                    decl_len = decl_len * 10 + (mangled_or_plain[i] - '0');
                }
                if (has_decl_digits and i + decl_len <= mangled_or_plain.len) {
                    const parsed_decl = mangled_or_plain[i .. i + decl_len];
                    const rem = mangled_or_plain[i + decl_len ..];
                    if (std.mem.eql(u8, parsed_decl, plain_decl) and (rem.len == 0 or rem[0] == 'I')) {
                        return true;
                    }
                }
            }
            return false;
        }
        // Fallback for qualified names separated by `.` or `::` or `__`.
        if (mangled_or_plain.len > plain_decl.len and std.mem.endsWith(u8, mangled_or_plain, plain_decl)) {
            const p = mangled_or_plain.len - plain_decl.len;
            const sep = mangled_or_plain[p - 1];
            if (sep == '.' or sep == ':' or (p >= 2 and mangled_or_plain[p - 1] == '_' and mangled_or_plain[p - 2] == '_')) {
                return true;
            }
        }
        return false;
    }

    pub fn isProved(
        self: *const ProvedSiteSet,
        fn_name: []const u8,
        file: []const u8,
        byte_start: u32,
        kind: ProvedSiteKind,
    ) bool {
        if (!self.module_verified_clean) return false;
        if (byte_start == 0 and file.len == 0) return false;
        for (self.sites) |st| {
            if (st.kind != kind) continue;
            if (st.byte_start != byte_start) continue;
            if (file.len > 0 and st.file.len > 0 and !std.mem.eql(u8, st.file, file)) continue;
            if (fnNameMatches(fn_name, st.fn_name)) {
                return true;
            }
        }
        return false;
    }
};

pub const VcRunResult = struct {
    obligations: usize = 0,
    proved: usize = 0,
    refuted: usize = 0,
    unknown: usize = 0,
    vacuous: usize = 0,
    proven_bounds: usize = 0,
    proved_sites: []const ProvedSite = &.{},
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

fn iteSmt(allocator: std.mem.Allocator, cond_smt: []const u8, t_smt: []const u8, e_smt: []const u8) ![]const u8 {
    if (std.mem.eql(u8, t_smt, e_smt)) return t_smt;
    if (std.mem.eql(u8, cond_smt, "true")) return t_smt;
    if (std.mem.eql(u8, cond_smt, "false")) return e_smt;
    return try std.fmt.allocPrint(allocator, "(ite {s} {s} {s})", .{ cond_smt, t_smt, e_smt });
}

fn andPc(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (std.mem.eql(u8, a, "true")) return b;
    if (std.mem.eql(u8, b, "true")) return a;
    if (std.mem.eql(u8, a, "false") or std.mem.eql(u8, b, "false")) return "false";
    return try std.fmt.allocPrint(allocator, "(and {s} {s})", .{ a, b });
}

fn orPc(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (std.mem.eql(u8, a, "true") or std.mem.eql(u8, b, "true")) return "true";
    if (std.mem.eql(u8, a, "false")) return b;
    if (std.mem.eql(u8, b, "false")) return a;
    return try std.fmt.allocPrint(allocator, "(or {s} {s})", .{ a, b });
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

fn mergeEnvIte(
    allocator: std.mem.Allocator,
    cond_smt: []const u8,
    then_env: *const EnvMap,
    else_env: *const EnvMap,
) !EnvMap {
    var out = EnvMap.init(allocator);
    var it = else_env.iterator();
    while (it.next()) |e| {
        if (then_env.get(e.key_ptr.*)) |tv| {
            try out.put(e.key_ptr.*, try mergeSymValIte(allocator, cond_smt, tv, e.value_ptr.*));
        } else {
            try out.put(e.key_ptr.*, e.value_ptr.*);
        }
    }
    var tit = then_env.iterator();
    while (tit.next()) |e| {
        if (!out.contains(e.key_ptr.*)) {
            try out.put(e.key_ptr.*, e.value_ptr.*);
        }
    }
    return out;
}

fn mergeArenaValsIte(
    allocator: std.mem.Allocator,
    cond_smt: []const u8,
    then_v: SymArenaVals,
    else_v: SymArenaVals,
) anyerror!SymArenaVals {
    return switch (then_v) {
        .scalar_arr => |ta| switch (else_v) {
            .scalar_arr => |ea| .{ .scalar_arr = .{
                .arr_smt = try iteSmt(allocator, cond_smt, ta.arr_smt, ea.arr_smt),
                .min_bound = ta.min_bound,
                .max_bound = ta.max_bound,
                .is_bv = ta.is_bv,
                .bv_bits = ta.bv_bits,
            } },
            else => then_v,
        },
        .struct_arr => |ts| switch (else_v) {
            .struct_arr => |es| blk: {
                var merged = try allocator.alloc(SymArenaField, ts.fields.len);
                for (ts.fields, 0..) |tf, idx| {
                    var found = tf.vals;
                    for (es.fields) |ef| {
                        if (std.mem.eql(u8, ef.name, tf.name)) {
                            found = ef.vals;
                            break;
                        }
                    }
                    merged[idx] = .{
                        .name = tf.name,
                        .vals = try mergeArenaValsIte(allocator, cond_smt, tf.vals, found),
                    };
                }
                break :blk .{ .struct_arr = .{ .ty = ts.ty, .fields = merged } };
            },
            else => then_v,
        },
        .opt_arr => |to| switch (else_v) {
            .opt_arr => |eo| blk: {
                const mi = try allocator.create(SymArenaVals);
                mi.* = try mergeArenaValsIte(allocator, cond_smt, to.inner.*, eo.inner.*);
                break :blk .{ .opt_arr = .{
                    .is_some_arr = try iteSmt(allocator, cond_smt, to.is_some_arr, eo.is_some_arr),
                    .inner = mi,
                } };
            },
            else => then_v,
        },
        .handle_arr => |th| switch (else_v) {
            .handle_arr => |eh| .{ .handle_arr = .{
                .idx_arr = try iteSmt(allocator, cond_smt, th.idx_arr, eh.idx_arr),
                .gen_arr = try iteSmt(allocator, cond_smt, th.gen_arr, eh.gen_arr),
            } },
            else => then_v,
        },
        .enum_arr => |te| switch (else_v) {
            .enum_arr => |ee| blk: {
                const n = te.payloads.len;
                var mp = try allocator.alloc(?*SymArenaVals, n);
                for (0..n) |i| {
                    if (te.payloads[i]) |tp| {
                        if (i < ee.payloads.len and ee.payloads[i] != null) {
                            const pv = try allocator.create(SymArenaVals);
                            pv.* = try mergeArenaValsIte(allocator, cond_smt, tp.*, ee.payloads[i].?.*);
                            mp[i] = pv;
                        } else {
                            mp[i] = tp;
                        }
                    } else if (i < ee.payloads.len) {
                        mp[i] = ee.payloads[i];
                    } else {
                        mp[i] = null;
                    }
                }
                break :blk .{ .enum_arr = .{
                    .ty = te.ty,
                    .tag_arr = try iteSmt(allocator, cond_smt, te.tag_arr, ee.tag_arr),
                    .payloads = mp,
                } };
            },
            else => then_v,
        },
    };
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
            .scalar => |es| .{ .scalar = try iteSmt(allocator, cond_smt, ts, es) },
            else => then_v,
        },
        .slice => |ts| switch (else_v) {
            .slice => |es| .{ .slice = .{
                .arr_smt = try iteSmt(allocator, cond_smt, ts.arr_smt, es.arr_smt),
                .offset_smt = try iteSmt(allocator, cond_smt, ts.offset_smt, es.offset_smt),
                .len_smt = try iteSmt(allocator, cond_smt, ts.len_smt, es.len_smt),
                .elem_min = ts.elem_min,
                .elem_max = ts.elem_max,
                .elem_is_bv = ts.elem_is_bv,
            } },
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
                    .is_some_smt = try iteSmt(allocator, cond_smt, to.is_some_smt, eo.is_some_smt),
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
                    .err_tag_smt = try iteSmt(allocator, cond_smt, te.err_tag_smt, ee.err_tag_smt),
                    .payload = mp,
                } };
            },
            else => then_v,
        },
        .enum_val => |te| switch (else_v) {
            .enum_val => |ee| blk: {
                const n = te.payloads.len;
                var mp = try allocator.alloc(?*SymVal, n);
                for (0..n) |i| {
                    if (te.payloads[i]) |tp| {
                        if (i < ee.payloads.len and ee.payloads[i] != null) {
                            const mv = try allocator.create(SymVal);
                            mv.* = try mergeSymValIte(allocator, cond_smt, tp.*, ee.payloads[i].?.*);
                            mp[i] = mv;
                        } else {
                            mp[i] = tp;
                        }
                    } else if (i < ee.payloads.len) {
                        mp[i] = ee.payloads[i];
                    } else {
                        mp[i] = null;
                    }
                }
                break :blk .{ .enum_val = .{
                    .ty = te.ty,
                    .tag_smt = try iteSmt(allocator, cond_smt, te.tag_smt, ee.tag_smt),
                    .payloads = mp,
                } };
            },
            else => then_v,
        },
        .arena_val => |ta| switch (else_v) {
            .arena_val => |ea| .{ .arena_val = .{
                .elem_ty = ta.elem_ty,
                .alive_smt = try iteSmt(allocator, cond_smt, ta.alive_smt, ea.alive_smt),
                .gen_smt = try iteSmt(allocator, cond_smt, ta.gen_smt, ea.gen_smt),
                .vals = try mergeArenaValsIte(allocator, cond_smt, ta.vals, ea.vals),
                .next_smt = try iteSmt(allocator, cond_smt, ta.next_smt, ea.next_smt),
                .len_smt = try iteSmt(allocator, cond_smt, ta.len_smt, ea.len_smt),
            } },
            else => then_v,
        },
        .handle_val => |th| switch (else_v) {
            .handle_val => |eh| .{ .handle_val = .{
                .idx_smt = try iteSmt(allocator, cond_smt, th.idx_smt, eh.idx_smt),
                .gen_smt = try iteSmt(allocator, cond_smt, th.gen_smt, eh.gen_smt),
            } },
            else => then_v,
        },
        .vec => |tv| switch (else_v) {
            .vec => |ev| blk: {
                var merged_col: ?*SymArenaVals = tv.col_vals;
                if (tv.col_vals != null and ev.col_vals != null) {
                    const mc = try allocator.create(SymArenaVals);
                    mc.* = try mergeArenaValsIte(allocator, cond_smt, tv.col_vals.?.*, ev.col_vals.?.*);
                    merged_col = mc;
                }
                break :blk .{ .vec = .{
                    .elem_ty = tv.elem_ty,
                    .arr_smt = try iteSmt(allocator, cond_smt, tv.arr_smt, ev.arr_smt),
                    .len_smt = try iteSmt(allocator, cond_smt, tv.len_smt, ev.len_smt),
                    .cap_smt = try iteSmt(allocator, cond_smt, tv.cap_smt, ev.cap_smt),
                    .col_vals = merged_col,
                } };
            },
            else => then_v,
        },
    };
}

fn collectBvExprVars(expr: *const VcExpr, out: *std.StringHashMap(u16)) anyerror!void {
    switch (expr.*) {
        .var_ref => |vr| {
            const bits: u16 = switch (vr.ty.sort) {
                .bitvec_sort => |bv| bv.bits,
                .int_sort => 64,
                else => 64,
            };
            try out.put(vr.name, bits);
        },
        .old_ref => |o| try collectBvExprVars(o, out),
        .unary => |u| try collectBvExprVars(u.operand, out),
        .binary => |b| {
            try collectBvExprVars(b.left, out);
            try collectBvExprVars(b.right, out);
        },
        .bv_cast => |bc| try collectBvExprVars(bc.operand, out),
        .bit_builtin => |bb| try collectBvExprVars(bb.operand, out),
        .bitfield_check => |bc| try collectBvExprVars(bc.operand, out),
        else => {},
    }
}

fn collectModifiedInExpr(
    allocator: std.mem.Allocator,
    expr: *const VcExpr,
    out_set: *std.StringHashMap(void),
) anyerror!void {
    switch (expr.*) {
        .arena_alloc => |aa| {
            try out_set.put(aa.arena_var, {});
            try collectModifiedInExpr(allocator, aa.value, out_set);
        },
        .arena_set => |as| {
            try out_set.put(as.arena_var, {});
            try collectModifiedInExpr(allocator, as.handle, out_set);
            try collectModifiedInExpr(allocator, as.value, out_set);
        },
        .arena_remove => |ar| {
            try out_set.put(ar.arena_var, {});
            try collectModifiedInExpr(allocator, ar.handle, out_set);
        },
        .arena_get => |ag| {
            try collectModifiedInExpr(allocator, ag.arena, out_set);
            try collectModifiedInExpr(allocator, ag.handle, out_set);
        },
        .arena_is_alive => |ai| {
            try collectModifiedInExpr(allocator, ai.arena, out_set);
            try collectModifiedInExpr(allocator, ai.handle, out_set);
        },
        .arena_len => |a| try collectModifiedInExpr(allocator, a, out_set),
        .vec_init => {},
        .vec_with_capacity => |vc| try collectModifiedInExpr(allocator, vc.cap, out_set),
        .vec_push => |vp| {
            try out_set.put(vp.vec_var, {});
            try collectModifiedInExpr(allocator, vp.item, out_set);
        },
        .vec_pop => |vp| try out_set.put(vp.vec_var, {}),
        .vec_clear => |vc| try out_set.put(vc.vec_var, {}),
        .vec_truncate => |vt| {
            try out_set.put(vt.vec_var, {});
            try collectModifiedInExpr(allocator, vt.new_len, out_set);
        },
        .vec_append_slice => |va| {
            try out_set.put(va.vec_var, {});
            try collectModifiedInExpr(allocator, va.src, out_set);
        },
        .vec_as_slice => |vs| try collectModifiedInExpr(allocator, vs.vec_expr, out_set),
        .vec_at => |va| {
            try collectModifiedInExpr(allocator, va.vec_expr, out_set);
            try collectModifiedInExpr(allocator, va.idx, out_set);
        },
        .opt_some => |os| try collectModifiedInExpr(allocator, os.value, out_set),
        .opt_is_some => |oi| try collectModifiedInExpr(allocator, oi, out_set),
        .opt_unwrap => |ou| try collectModifiedInExpr(allocator, ou.operand, out_set),
        .err_ok => |eo| try collectModifiedInExpr(allocator, eo.value, out_set),
        .err_is_ok => |ei| try collectModifiedInExpr(allocator, ei, out_set),
        .err_tag => |et| try collectModifiedInExpr(allocator, et, out_set),
        .try_expr => |te| try collectModifiedInExpr(allocator, te.operand, out_set),
        .catch_expr => |ce| {
            try collectModifiedInExpr(allocator, ce.operand, out_set);
            try collectAssignedVars(allocator, ce.fallback_stmts, out_set);
            if (ce.fallback_expr) |fe| try collectModifiedInExpr(allocator, fe, out_set);
        },
        .enum_lit => |el| if (el.payload) |p| try collectModifiedInExpr(allocator, p, out_set),
        .match_expr => |me| {
            try collectModifiedInExpr(allocator, me.subject, out_set);
            for (me.arms) |arm| {
                try collectAssignedVars(allocator, arm.body_stmts, out_set);
                if (arm.body_expr) |be| try collectModifiedInExpr(allocator, be, out_set);
            }
        },
        .old_ref => |o| try collectModifiedInExpr(allocator, o, out_set),
        .slice_len => |s| try collectModifiedInExpr(allocator, s, out_set),
        .slice_index => |si| {
            try collectModifiedInExpr(allocator, si.slice, out_set);
            try collectModifiedInExpr(allocator, si.idx, out_set);
        },
        .subslice => |ss| {
            try collectModifiedInExpr(allocator, ss.slice, out_set);
            try collectModifiedInExpr(allocator, ss.start, out_set);
            try collectModifiedInExpr(allocator, ss.end, out_set);
        },
        .array_lit => |al| {
            for (al.elems) |el| try collectModifiedInExpr(allocator, el, out_set);
        },
        .struct_lit => |sl| {
            for (sl.fields) |fi| try collectModifiedInExpr(allocator, fi.value, out_set);
        },
        .field_access => |fa| try collectModifiedInExpr(allocator, fa.object, out_set),
        .unary => |u| try collectModifiedInExpr(allocator, u.operand, out_set),
        .binary => |b| {
            try collectModifiedInExpr(allocator, b.left, out_set);
            try collectModifiedInExpr(allocator, b.right, out_set);
        },
        .bv_cast => |bc| try collectModifiedInExpr(allocator, bc.operand, out_set),
        .bit_builtin => |bb| try collectModifiedInExpr(allocator, bb.operand, out_set),
        .bitfield_check => |bc| try collectModifiedInExpr(allocator, bc.operand, out_set),
        .call => |c| {
            for (c.args) |a| try collectModifiedInExpr(allocator, a, out_set);
            for (c.inout_targets) |tgt_opt| {
                if (tgt_opt) |tgt| {
                    try out_set.put(tgt.root, {});
                    for (tgt.steps) |step| {
                        if (step == .index) {
                            try collectModifiedInExpr(allocator, step.index.idx, out_set);
                        }
                    }
                }
            }
        },
        .int_lit, .bool_lit, .null_lit, .err_lit, .var_ref, .result_ref, .arena_init => {},
    }
}

pub fn collectAssignedVarsPub(
    allocator: std.mem.Allocator,
    stmts: []const VcStmt,
    out_set: *std.StringHashMap(void),
) !void {
    return collectAssignedVars(allocator, stmts, out_set);
}

fn collectAssignedVars(
    allocator: std.mem.Allocator,
    stmts: []const VcStmt,
    out_set: *std.StringHashMap(void),
) anyerror!void {
    for (stmts) |st| {
        switch (st) {
            .var_decl => |vd| try collectModifiedInExpr(allocator, vd.init, out_set),
            .assign => |a| {
                try out_set.put(a.name, {});
                try collectModifiedInExpr(allocator, a.value, out_set);
            },
            .field_assign => |fa| {
                try out_set.put(fa.object, {});
                try collectModifiedInExpr(allocator, fa.value, out_set);
            },
            .index_assign => |ia| {
                try out_set.put(ia.object, {});
                try collectModifiedInExpr(allocator, ia.idx, out_set);
                try collectModifiedInExpr(allocator, ia.value, out_set);
            },
            .lvalue_assign => |la| {
                try out_set.put(la.target.root, {});
                for (la.target.steps) |step| {
                    if (step == .index) {
                        try collectModifiedInExpr(allocator, step.index.idx, out_set);
                    }
                }
                try collectModifiedInExpr(allocator, la.value, out_set);
            },
            .break_stmt, .continue_stmt => {},
            .arena_assert_alive => |aa| {
                try collectModifiedInExpr(allocator, aa.arena, out_set);
                try collectModifiedInExpr(allocator, aa.handle, out_set);
            },
            .if_stmt => |ifs| {
                try collectModifiedInExpr(allocator, ifs.cond, out_set);
                try collectAssignedVars(allocator, ifs.then_body, out_set);
                try collectAssignedVars(allocator, ifs.else_body, out_set);
            },
            .match_stmt => |ms| {
                try collectModifiedInExpr(allocator, ms.subject, out_set);
                for (ms.arms) |arm| {
                    try collectAssignedVars(allocator, arm.body_stmts, out_set);
                    if (arm.body_expr) |be| try collectModifiedInExpr(allocator, be, out_set);
                }
            },
            .while_stmt => |ws| {
                try collectModifiedInExpr(allocator, ws.cond, out_set);
                try collectAssignedVars(allocator, ws.body, out_set);
            },
            .expr_stmt => |es| try collectModifiedInExpr(allocator, es, out_set),
            .return_stmt => |rs| if (rs.value) |rv| try collectModifiedInExpr(allocator, rv, out_set),
            .assert_stmt => {},
        }
    }
}

const LoopBreakState = struct {
    env: EnvMap,
    pc_smt: []const u8,
};

const LoopExitFrame = struct {
    invariants: []const VcClause,
    breaks: std.ArrayList(LoopBreakState),
};

pub const VcGenerator = struct {
    allocator: std.mem.Allocator,
    func: *const VcFn,
    callees: *const std.StringHashMap(VcContract),
    loop_frames: std.ArrayList(LoopExitFrame) = undefined,
    loop_frames_init: bool = false,
    timeout_ms: u32,
    rlimit: u64 = 5_000_000,
    next_sym_id: u32 = 0,
    decls: std.ArrayList([]const u8),
    assumptions: std.ArrayList([]const u8),
    obligations: std.ArrayList(ProofObligation),
    returns: std.ArrayList(ReturnPath),
    var_types: TypeMap,
    emitted_select_bounds: std.StringHashMap(void),
    emitted_gen_bounds: std.StringHashMap(void),
    select_bound_keys: std.ArrayList([]const u8),
    gen_bound_keys: std.ArrayList([]const u8),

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
            .emitted_select_bounds = std.StringHashMap(void).init(allocator),
            .emitted_gen_bounds = std.StringHashMap(void).init(allocator),
            .select_bound_keys = std.ArrayList([]const u8).init(allocator),
            .gen_bound_keys = std.ArrayList([]const u8).init(allocator),
        };
    }

    fn selectWithBounds(
        self: *VcGenerator,
        arr_smt: []const u8,
        eff_idx_smt: []const u8,
        elem_is_bv: bool,
        min_bound: ?i128,
        max_bound: ?i128,
    ) ![]const u8 {
        const sel = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ arr_smt, eff_idx_smt });
        if (!elem_is_bv and (min_bound != null or max_bound != null)) {
            const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}", .{ arr_smt, eff_idx_smt });
            if (!self.emitted_select_bounds.contains(key)) {
                try self.emitted_select_bounds.put(key, {});
                try self.select_bound_keys.append(key);
                if (min_bound) |mn| {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ sel, try fmtIntLit(self.allocator, mn) }));
                }
                if (max_bound) |mx| {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} {s})", .{ sel, try fmtIntLit(self.allocator, mx) }));
                }
            }
        }
        return sel;
    }

    fn ensureGenPositive(self: *VcGenerator, gen_smt: []const u8, idx_smt: []const u8) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}|{s}", .{ gen_smt, idx_smt });
        if (!self.emitted_gen_bounds.contains(key)) {
            try self.emitted_gen_bounds.put(key, {});
            try self.gen_bound_keys.append(key);
            try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= (select {s} {s}) 1)", .{ gen_smt, idx_smt }));
        }
    }

    fn declareArenaVals(self: *VcGenerator, base_name: []const u8, elem_ty: VcType) anyerror!SymArenaVals {
        return switch (elem_ty.sort) {
            .bool_sort => blk: {
                const an = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Bool))", .{an}));
                break :blk .{ .scalar_arr = .{ .arr_smt = an } };
            },
            .int_sort => blk: {
                const an = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{an}));
                break :blk .{ .scalar_arr = .{ .arr_smt = an, .min_bound = elem_ty.min_bound, .max_bound = elem_ty.max_bound } };
            },
            .bitvec_sort => |bv| blk: {
                const an = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ an, bv.bits }));
                break :blk .{ .scalar_arr = .{ .arr_smt = an, .is_bv = true, .bv_bits = bv.bits } };
            },
            .struct_sort => |st| blk: {
                var fields = try self.allocator.alloc(SymArenaField, st.fields.len);
                for (st.fields, 0..) |f, i| {
                    const fnm = try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ base_name, f.name });
                    fields[i] = .{ .name = f.name, .vals = try self.declareArenaVals(fnm, f.ty) };
                }
                break :blk .{ .struct_arr = .{ .ty = elem_ty, .fields = fields } };
            },
            .optional_sort => |op| blk: {
                const sa = try std.fmt.allocPrint(self.allocator, "{s}__some", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Bool))", .{sa}));
                const iv = try self.allocator.create(SymArenaVals);
                iv.* = try self.declareArenaVals(try std.fmt.allocPrint(self.allocator, "{s}__val", .{base_name}), op.inner.*);
                break :blk .{ .opt_arr = .{ .is_some_arr = sa, .inner = iv } };
            },
            .handle_sort => blk: {
                const ia = try std.fmt.allocPrint(self.allocator, "{s}__hidx", .{base_name});
                const ga = try std.fmt.allocPrint(self.allocator, "{s}__hgen", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{ia}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{ga}));
                break :blk .{ .handle_arr = .{ .idx_arr = ia, .gen_arr = ga } };
            },
            .enum_sort => |en| blk: {
                const ta = try std.fmt.allocPrint(self.allocator, "{s}__tag", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{ta}));
                var pls = try self.allocator.alloc(?*SymArenaVals, en.variants.len);
                for (en.variants, 0..) |v, i| {
                    if (v.payload_ty) |pty| {
                        const pv = try self.allocator.create(SymArenaVals);
                        pv.* = try self.declareArenaVals(try std.fmt.allocPrint(self.allocator, "{s}__p{d}", .{ base_name, i }), pty.*);
                        pls[i] = pv;
                    } else {
                        pls[i] = null;
                    }
                }
                break :blk .{ .enum_arr = .{ .ty = elem_ty, .tag_arr = ta, .payloads = pls } };
            },
            else => blk: {
                const an = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{an}));
                break :blk .{ .scalar_arr = .{ .arr_smt = an } };
            },
        };
    }

    fn selectArenaVal(self: *VcGenerator, vals: SymArenaVals, idx_smt: []const u8) anyerror!SymVal {
        return switch (vals) {
            .scalar_arr => |sa| .{ .scalar = try self.selectWithBounds(sa.arr_smt, idx_smt, sa.is_bv, sa.min_bound, sa.max_bound) },
            .struct_arr => |st| blk: {
                var fields = try self.allocator.alloc(SymField, st.fields.len);
                for (st.fields, 0..) |f, i| {
                    fields[i] = .{ .name = f.name, .val = try self.selectArenaVal(f.vals, idx_smt) };
                }
                break :blk .{ .struct_val = .{ .ty = st.ty, .fields = fields } };
            },
            .opt_arr => |oa| blk: {
                const iv = try self.allocator.create(SymVal);
                iv.* = try self.selectArenaVal(oa.inner.*, idx_smt);
                break :blk .{ .optional = .{
                    .is_some_smt = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ oa.is_some_arr, idx_smt }),
                    .val = iv,
                } };
            },
            .handle_arr => |ha| blk: {
                const idx_v = try self.selectWithBounds(ha.idx_arr, idx_smt, false, 0, null);
                const gen_v = try self.selectWithBounds(ha.gen_arr, idx_smt, false, 1, null);
                break :blk .{ .handle_val = .{ .idx_smt = idx_v, .gen_smt = gen_v } };
            },
            .enum_arr => |ea| blk: {
                var pls = try self.allocator.alloc(?*SymVal, ea.payloads.len);
                for (ea.payloads, 0..) |p_opt, i| {
                    if (p_opt) |p| {
                        const pv = try self.allocator.create(SymVal);
                        pv.* = try self.selectArenaVal(p.*, idx_smt);
                        pls[i] = pv;
                    } else {
                        pls[i] = null;
                    }
                }
                break :blk .{ .enum_val = .{
                    .ty = ea.ty,
                    .tag_smt = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ ea.tag_arr, idx_smt }),
                    .payloads = pls,
                } };
            },
        };
    }

    fn storeArenaVal(self: *VcGenerator, vals: SymArenaVals, idx_smt: []const u8, elem: SymVal) anyerror!SymArenaVals {
        return switch (vals) {
            .scalar_arr => |sa| switch (elem) {
                .scalar => |es| .{ .scalar_arr = .{
                    .arr_smt = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ sa.arr_smt, idx_smt, es }),
                    .min_bound = sa.min_bound,
                    .max_bound = sa.max_bound,
                    .is_bv = sa.is_bv,
                    .bv_bits = sa.bv_bits,
                } },
                else => vals,
            },
            .struct_arr => |st| switch (elem) {
                .struct_val => |sv| blk: {
                    var fields = try self.allocator.alloc(SymArenaField, st.fields.len);
                    for (st.fields, 0..) |af, i| {
                        var updated = af.vals;
                        for (sv.fields) |ef| {
                            if (std.mem.eql(u8, ef.name, af.name)) {
                                updated = try self.storeArenaVal(af.vals, idx_smt, ef.val);
                                break;
                            }
                        }
                        fields[i] = .{ .name = af.name, .vals = updated };
                    }
                    break :blk .{ .struct_arr = .{ .ty = st.ty, .fields = fields } };
                },
                else => vals,
            },
            .opt_arr => |oa| switch (elem) {
                .optional => |ov| blk: {
                    const ni = try self.allocator.create(SymArenaVals);
                    ni.* = try self.storeArenaVal(oa.inner.*, idx_smt, ov.val.*);
                    break :blk .{ .opt_arr = .{
                        .is_some_arr = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ oa.is_some_arr, idx_smt, ov.is_some_smt }),
                        .inner = ni,
                    } };
                },
                else => vals,
            },
            .handle_arr => |ha| switch (elem) {
                .handle_val => |hv| .{ .handle_arr = .{
                    .idx_arr = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ ha.idx_arr, idx_smt, hv.idx_smt }),
                    .gen_arr = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ ha.gen_arr, idx_smt, hv.gen_smt }),
                } },
                else => vals,
            },
            .enum_arr => |ea| switch (elem) {
                .enum_val => |ev| blk: {
                    var pls = try self.allocator.alloc(?*SymArenaVals, ea.payloads.len);
                    for (ea.payloads, 0..) |p_opt, i| {
                        if (p_opt) |p| {
                            if (i < ev.payloads.len and ev.payloads[i] != null) {
                                const np = try self.allocator.create(SymArenaVals);
                                np.* = try self.storeArenaVal(p.*, idx_smt, ev.payloads[i].?.*);
                                pls[i] = np;
                            } else {
                                pls[i] = p;
                            }
                        } else {
                            pls[i] = null;
                        }
                    }
                    break :blk .{ .enum_arr = .{
                        .ty = ea.ty,
                        .tag_arr = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ ea.tag_arr, idx_smt, ev.tag_smt }),
                        .payloads = pls,
                    } };
                },
                else => vals,
            },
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
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 9223372036854775807)", .{len_name}));
                if (sl.fixed_len) |flen| {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(= {s} {d})", .{ len_name, flen }));
                }
                // Element range bounds are asserted lazily per-read (`selectWithBounds`) with zero quantifiers.
                var col_ptr: ?*SymArenaVals = null;
                if (sl.elem_ty) |et| {
                    const is_scalar = switch (et.sort) {
                        .int_sort, .bitvec_sort => true,
                        else => false,
                    };
                    if (!is_scalar) {
                        const cv = try self.allocator.create(SymArenaVals);
                        cv.* = try self.declareArenaVals(base_name, et.*);
                        col_ptr = cv;
                    }
                }
                return .{ .slice = .{
                    .arr_smt = arr_name,
                    .offset_smt = "0",
                    .len_smt = len_name,
                    .elem_min = sl.elem_min,
                    .elem_max = sl.elem_max,
                    .elem_is_bv = sl.elem_is_bv,
                    .col_vals = col_ptr,
                } };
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
            .optional_sort => |op| {
                const some_name = try std.fmt.allocPrint(self.allocator, "{s}__some", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Bool)", .{some_name}));
                const inner_val = try self.allocator.create(SymVal);
                inner_val.* = try self.declareSymVal(try std.fmt.allocPrint(self.allocator, "{s}__val", .{base_name}), op.inner.*);
                return .{ .optional = .{ .is_some_smt = some_name, .val = inner_val } };
            },
            .err_union_sort => |eu| {
                const etag_name = try std.fmt.allocPrint(self.allocator, "{s}__etag", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{etag_name}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{etag_name}));
                if (eu.err_tags.len > 0) {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} {d})", .{ etag_name, eu.err_tags.len }));
                }
                const ok_val = try self.allocator.create(SymVal);
                ok_val.* = try self.declareSymVal(try std.fmt.allocPrint(self.allocator, "{s}__ok", .{base_name}), eu.ok_ty.*);
                return .{ .err_union = .{ .err_tag_smt = etag_name, .payload = ok_val } };
            },
            .enum_sort => |en| {
                const tag_name = try std.fmt.allocPrint(self.allocator, "{s}__tag", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{tag_name}));
                if (en.variants.len == 1) {
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ tag_name, try fmtIntLit(self.allocator, en.variants[0].discr) }));
                } else if (en.variants.len > 1) {
                    var disj = std.ArrayList(u8).init(self.allocator);
                    try disj.appendSlice("(or");
                    for (en.variants) |v| {
                        try disj.writer().print(" (= {s} {s})", .{ tag_name, try fmtIntLit(self.allocator, v.discr) });
                    }
                    try disj.append(')');
                    try self.assumptions.append(try disj.toOwnedSlice());
                }
                var pls = try self.allocator.alloc(?*SymVal, en.variants.len);
                for (en.variants, 0..) |v, i| {
                    if (v.payload_ty) |pty| {
                        const pv = try self.allocator.create(SymVal);
                        pv.* = try self.declareSymVal(try std.fmt.allocPrint(self.allocator, "{s}__p{d}", .{ base_name, i }), pty.*);
                        pls[i] = pv;
                    } else {
                        pls[i] = null;
                    }
                }
                return .{ .enum_val = .{ .ty = ty, .tag_smt = tag_name, .payloads = pls } };
            },
            .arena_sort => |ar| {
                const alive = try std.fmt.allocPrint(self.allocator, "{s}__alive", .{base_name});
                const gen = try std.fmt.allocPrint(self.allocator, "{s}__gen", .{base_name});
                const next = try std.fmt.allocPrint(self.allocator, "{s}__next", .{base_name});
                const len = try std.fmt.allocPrint(self.allocator, "{s}__len", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Bool))", .{alive}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{gen}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{next}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{len}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{next}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{len}));
                const vals = try self.declareArenaVals(try std.fmt.allocPrint(self.allocator, "{s}__vals", .{base_name}), ar.elem_ty.*);
                return .{ .arena_val = .{
                    .elem_ty = ar.elem_ty.*,
                    .alive_smt = alive,
                    .gen_smt = gen,
                    .vals = vals,
                    .next_smt = next,
                    .len_smt = len,
                } };
            },
            .handle_sort => {
                const idx = try std.fmt.allocPrint(self.allocator, "{s}__idx", .{base_name});
                const gen = try std.fmt.allocPrint(self.allocator, "{s}__gen", .{base_name});
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{idx}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{gen}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{idx}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 1)", .{gen}));
                return .{ .handle_val = .{ .idx_smt = idx, .gen_smt = gen } };
            },
            .vec_sort => |vs| {
                const arr_name = try std.fmt.allocPrint(self.allocator, "{s}__arr", .{base_name});
                const len_name = try std.fmt.allocPrint(self.allocator, "{s}__len", .{base_name});
                const cap_name = try std.fmt.allocPrint(self.allocator, "{s}__cap", .{base_name});
                const is_bv = (vs.elem_ty.sort == .bitvec_sort);
                if (is_bv) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ arr_name, vs.elem_ty.sort.bitvec_sort.bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{arr_name}));
                }
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{len_name}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{cap_name}));
                // Ground capacity invariants (QF_AUFLIA, zero quantifiers): 0 <= len <= cap <= isize::MAX
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{len_name}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} {s})", .{ len_name, cap_name }));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 9223372036854775807)", .{cap_name}));
                var col_ptr: ?*SymArenaVals = null;
                const is_scalar = switch (vs.elem_ty.sort) {
                    .int_sort, .bitvec_sort => true,
                    else => false,
                };
                if (!is_scalar) {
                    const cv = try self.allocator.create(SymArenaVals);
                    cv.* = try self.declareArenaVals(base_name, vs.elem_ty.*);
                    col_ptr = cv;
                }
                return .{ .vec = .{
                    .elem_ty = vs.elem_ty.*,
                    .arr_smt = arr_name,
                    .len_smt = len_name,
                    .cap_smt = cap_name,
                    .col_vals = col_ptr,
                } };
            },
        }
    }

    fn freshSymVal(self: *VcGenerator, prefix: []const u8, ty: VcType) anyerror!SymVal {
        self.next_sym_id += 1;
        const name = try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ prefix, self.next_sym_id });
        return try self.declareSymVal(name, ty);
    }

    fn freshName(self: *VcGenerator, prefix: []const u8) ![]const u8 {
        self.next_sym_id += 1;
        return try std.fmt.allocPrint(self.allocator, "{s}_{d}", .{ prefix, self.next_sym_id });
    }

    fn arenaIsAliveExpr(self: *VcGenerator, alive_smt: []const u8, gen_smt: []const u8, h_idx: []const u8, h_gen: []const u8) ![]const u8 {
        return try std.fmt.allocPrint(self.allocator, "(and (select {s} {s}) (= (select {s} {s}) {s}))", .{ alive_smt, h_idx, gen_smt, h_idx, h_gen });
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
        const coi = try pruneCoi(self.allocator, self.decls.items, self.assumptions.items, pc_smt, goal_smt);
        const eff_rlimit = if (self.rlimit > 0) self.rlimit else global_rlimit;
        var has_bv = self.func.use_bitvec;
        var has_int = !self.func.use_bitvec;
        var has_const_arr = (std.mem.indexOf(u8, pc_smt, "(as const") != null or std.mem.indexOf(u8, goal_smt, "(as const") != null);
        for (coi.decls) |d| {
            if (std.mem.indexOf(u8, d, "(_ BitVec") != null) has_bv = true;
            if (std.mem.indexOf(u8, d, " Int") != null) has_int = true;
            if (std.mem.indexOf(u8, d, "(as const") != null) has_const_arr = true;
        }
        if (std.mem.indexOf(u8, pc_smt, "int2bv") != null or std.mem.indexOf(u8, pc_smt, "bv2int") != null or std.mem.indexOf(u8, goal_smt, "int2bv") != null or std.mem.indexOf(u8, goal_smt, "bv2int") != null) has_bv = true;
        for (coi.assumptions) |a| {
            if (std.mem.indexOf(u8, a, "(as const") != null) has_const_arr = true;
            if (std.mem.indexOf(u8, a, "int2bv") != null or std.mem.indexOf(u8, a, "bv2int") != null or std.mem.indexOf(u8, a, "(_ BitVec") != null) has_bv = true;
        }
        const logic = if (has_const_arr or (has_bv and has_int))
            "ALL"
        else if (has_bv)
            "QF_ABV"
        else
            "QF_AUFLIA";
        try w.print("(set-option :rlimit {d})\n(set-option :smt.random_seed 0)\n(set-option :timeout {d})\n(set-logic {s})\n", .{ eff_rlimit, self.timeout_ms, logic });
        if (!std.mem.eql(u8, logic, "QF_ABV")) {
            try w.writeAll(
                \\(define-fun jig_div_trunc ((a Int) (b Int)) Int
                \\  (ite (>= a 0)
                \\    (ite (>= b 0) (div a b) (- (div a (- b))))
                \\    (ite (>= b 0) (- (div (- a) b)) (div (- a) (- b)))))
                \\(define-fun jig_rem_trunc ((a Int) (b Int)) Int
                \\  (- a (* b (jig_div_trunc a b))))
                \\
            );
        }
        for (coi.decls) |d| {
            try w.print("{s}\n", .{d});
        }
        for (coi.assumptions) |a| {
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

    fn evalSymEq(self: *VcGenerator, lv: SymVal, rv: SymVal) anyerror!?[]const u8 {
        return switch (lv) {
            .optional => |lo| switch (rv) {
                .optional => |ro| blk: {
                    const inner_eq = (try self.evalSymEq(lo.val.*, ro.val.*)) orelse "true";
                    break :blk try std.fmt.allocPrint(
                        self.allocator,
                        "(or (and (not {s}) (not {s})) (and {s} {s} {s}))",
                        .{ lo.is_some_smt, ro.is_some_smt, lo.is_some_smt, ro.is_some_smt, inner_eq },
                    );
                },
                .handle_val => |lh| switch (rv) {
                .handle_val => |rh| try std.fmt.allocPrint(
                    self.allocator,
                    "(and (= {s} {s}) (= {s} {s}))",
                    .{ lh.idx_smt, rh.idx_smt, lh.gen_smt, rh.gen_smt },
                ),
                else => null,
            },
            else => null,
            },
            .err_union => |le| switch (rv) {
                .err_union => |re| blk: {
                    const ok_eq = (try self.evalSymEq(le.payload.*, re.payload.*)) orelse "true";
                    break :blk try std.fmt.allocPrint(
                        self.allocator,
                        "(and (= {s} {s}) (=> (= {s} 0) {s}))",
                        .{ le.err_tag_smt, re.err_tag_smt, le.err_tag_smt, ok_eq },
                    );
                },
                else => null,
            },
            .enum_val => |le| switch (rv) {
                .enum_val => |re| blk: {
                    var conj: []const u8 = try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ le.tag_smt, re.tag_smt });
                    if (le.ty.sort == .enum_sort) {
                        for (le.ty.sort.enum_sort.variants, 0..) |v, i| {
                            if (i < le.payloads.len and i < re.payloads.len and le.payloads[i] != null and re.payloads[i] != null) {
                                const peq = (try self.evalSymEq(le.payloads[i].?.*, re.payloads[i].?.*)) orelse "true";
                                const imp = try std.fmt.allocPrint(
                                    self.allocator,
                                    "(=> (= {s} {s}) {s})",
                                    .{ le.tag_smt, try fmtIntLit(self.allocator, v.discr), peq },
                                );
                                conj = try andPc(self.allocator, conj, imp);
                            }
                        }
                    }
                    break :blk conj;
                },
                else => null,
            },
            .handle_val => |lh| switch (rv) {
                .handle_val => |rh| try std.fmt.allocPrint(
                    self.allocator,
                    "(and (= {s} {s}) (= {s} {s}))",
                    .{ lh.idx_smt, rh.idx_smt, lh.gen_smt, rh.gen_smt },
                ),
                else => null,
            },
            .struct_val => |ls| switch (rv) {
                .struct_val => |rs| blk: {
                    var acc: []const u8 = "true";
                    for (ls.fields) |lf| {
                        for (rs.fields) |rf| {
                            if (std.mem.eql(u8, lf.name, rf.name)) {
                                const feq = (try self.evalSymEq(lf.val, rf.val)) orelse "true";
                                acc = try andPc(self.allocator, acc, feq);
                                break;
                            }
                        }
                    }
                    break :blk acc;
                },
                else => null,
            },
            .scalar => |ls| switch (rv) {
                .scalar => |rs| try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ ls, rs }),
                else => null,
            },
            else => null,
        };
    }

    fn evalMatchPatternCond(self: *VcGenerator, subj: SymVal, pat: VcMatchPattern) ![]const u8 {
        return switch (pat) {
            .wildcard => "true",
            .bool_lit => |b| try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ subj.scalar, if (b) "true" else "false" }),
            .int_lit => |iv| try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ subj.scalar, try fmtIntLit(self.allocator, iv) }),
            .variant => |v| blk: {
                const tag_smt = switch (subj) {
                    .enum_val => |ev| ev.tag_smt,
                    .scalar => |sc| sc,
                    else => "0",
                };
                break :blk try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ tag_smt, try fmtIntLit(self.allocator, v.discr) });
            },
        };
    }

    fn updateSymValAt(
        self: *VcGenerator,
        cur: SymVal,
        steps: []const VcLvalueStep,
        new_val: SymVal,
        env: *const EnvMap,
        old_env: *const EnvMap,
        pc_ptr: *[]const u8,
        emit_obs: bool,
    ) anyerror!SymVal {
        if (steps.len == 0) return new_val;
        const step = steps[0];
        const rest = steps[1..];
        switch (step) {
            .field => |fname| {
                if (cur != .struct_val) return cur;
                const sv = cur.struct_val;
                var new_fields = try self.allocator.alloc(SymField, sv.fields.len);
                var updated = false;
                for (sv.fields, 0..) |sf, idx| {
                    if (std.mem.eql(u8, sf.name, fname)) {
                        const nv = try self.updateSymValAt(sf.val, rest, new_val, env, old_env, pc_ptr, emit_obs);
                        new_fields[idx] = .{ .name = sf.name, .val = nv };
                        updated = true;
                    } else {
                        new_fields[idx] = sf;
                    }
                }
                if (!updated and rest.len == 0) {
                    var ext = try self.allocator.alloc(SymField, sv.fields.len + 1);
                    @memcpy(ext[0..sv.fields.len], sv.fields);
                    ext[sv.fields.len] = .{ .name = fname, .val = new_val };
                    new_fields = ext;
                }
                return .{ .struct_val = .{ .ty = sv.ty, .fields = new_fields } };
            },
            .index => |ix| {
                if (cur != .slice) return cur;
                const sl = cur.slice;
                const idx_v = (try self.evalExpr(ix.idx, env, null, old_env, null, pc_ptr, emit_obs)).scalar;
                if (emit_obs) {
                    const goal = try std.fmt.allocPrint(self.allocator, "(and (>= {s} 0) (< {s} {s}))", .{ idx_v, idx_v, sl.len_smt });
                    try self.emitObligation(.bounds_check, "0 <= idx < slice.len", ix.span, pc_ptr.*, goal);
                }
                const eff_idx = if (std.mem.eql(u8, sl.offset_smt, "0"))
                    idx_v
                else
                    try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ sl.offset_smt, idx_v });
                if (rest.len == 0 and new_val == .scalar) {
                    return .{ .slice = .{
                        .arr_smt = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ sl.arr_smt, eff_idx, new_val.scalar }),
                        .offset_smt = sl.offset_smt,
                        .len_smt = sl.len_smt,
                        .elem_min = sl.elem_min,
                        .elem_max = sl.elem_max,
                        .elem_is_bv = sl.elem_is_bv,
                    } };
                }
                if (sl.col_vals) |cv| {
                    const elem_val = if (rest.len == 0) new_val else try self.updateSymValAt(try self.selectArenaVal(cv.*, eff_idx), rest, new_val, env, old_env, pc_ptr, emit_obs);
                    const updated_col = try self.storeArenaVal(cv.*, eff_idx, elem_val);
                    const col_ptr = try self.allocator.create(SymArenaVals);
                    col_ptr.* = updated_col;
                    return .{ .slice = .{
                        .arr_smt = sl.arr_smt,
                        .offset_smt = sl.offset_smt,
                        .len_smt = sl.len_smt,
                        .elem_min = sl.elem_min,
                        .elem_max = sl.elem_max,
                        .elem_is_bv = sl.elem_is_bv,
                        .col_vals = col_ptr,
                    } };
                }
                const havoc_arr = try self.freshName("arr_havoc");
                if (!sl.elem_is_bv) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{havoc_arr}));
                }
                return .{ .slice = .{
                    .arr_smt = havoc_arr,
                    .offset_smt = sl.offset_smt,
                    .len_smt = sl.len_smt,
                    .elem_min = sl.elem_min,
                    .elem_max = sl.elem_max,
                    .elem_is_bv = sl.elem_is_bv,
                } };
            },
        }
    }

    fn evalExpr(
        self: *VcGenerator,
        expr: *const VcExpr,
        env: *const EnvMap,
        env_mut: ?*EnvMap,
        old_env: *const EnvMap,
        result_val: ?SymVal,
        pc_ptr: *[]const u8,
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
            .null_lit => |opt_ty| {
                const inner_ty = if (opt_ty.sort == .optional_sort) opt_ty.sort.optional_sort.inner.* else VcType.unboundedInt();
                const unused = try self.allocator.create(SymVal);
                unused.* = try self.freshSymVal("null_unused", inner_ty);
                return .{ .optional = .{ .is_some_smt = "false", .val = unused } };
            },
            .opt_some => |os| {
                const inner_v = try self.allocator.create(SymVal);
                inner_v.* = try self.evalExpr(os.value, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return .{ .optional = .{ .is_some_smt = "true", .val = inner_v } };
            },
            .opt_is_some => |oi| {
                const ov = try self.evalExpr(oi, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ov) {
                    .optional => |op| .{ .scalar = op.is_some_smt },
                    else => .{ .scalar = "false" },
                };
            },
            .opt_unwrap => |ou| {
                const ov = try self.evalExpr(ou.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ov) {
                    .optional => |op| blk: {
                        if (emit_obs) {
                            try self.emitObligation(.null_deref, "optional != null", ou.span, pc_ptr.*, op.is_some_smt);
                        }
                        break :blk op.val.*;
                    },
                    else => ov,
                };
            },
            .err_ok => |eo| {
                const pv = try self.allocator.create(SymVal);
                pv.* = try self.evalExpr(eo.value, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return .{ .err_union = .{ .err_tag_smt = "0", .payload = pv } };
            },
            .err_lit => |el| {
                const ok_ty = if (el.err_union_ty.sort == .err_union_sort) el.err_union_ty.sort.err_union_sort.ok_ty.* else VcType.unboundedInt();
                const unused = try self.allocator.create(SymVal);
                unused.* = try self.freshSymVal("err_unused", ok_ty);
                return .{ .err_union = .{
                    .err_tag_smt = try std.fmt.allocPrint(self.allocator, "{d}", .{el.tag_idx}),
                    .payload = unused,
                } };
            },
            .err_is_ok => |ei| {
                const ev = try self.evalExpr(ei, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ev) {
                    .err_union => |eu| .{ .scalar = try std.fmt.allocPrint(self.allocator, "(= {s} 0)", .{eu.err_tag_smt}) },
                    else => .{ .scalar = "true" },
                };
            },
            .err_tag => |et| {
                const ev = try self.evalExpr(et, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ev) {
                    .err_union => |eu| .{ .scalar = eu.err_tag_smt },
                    else => .{ .scalar = "0" },
                };
            },
            .try_expr => |te| {
                const ev = try self.evalExpr(te.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ev) {
                    .err_union => |eu| blk: {
                        if (emit_obs) {
                            const err_cond = try std.fmt.allocPrint(self.allocator, "(> {s} 0)", .{eu.err_tag_smt});
                            const ok_cond = try std.fmt.allocPrint(self.allocator, "(= {s} 0)", .{eu.err_tag_smt});
                            const ret_ok_ty = if (te.ret_err_union_ty.sort == .err_union_sort)
                                te.ret_err_union_ty.sort.err_union_sort.ok_ty.*
                            else
                                VcType.unboundedInt();
                            const unused = try self.allocator.create(SymVal);
                            unused.* = try self.freshSymVal("try_err_unused", ret_ok_ty);
                            try self.returns.append(.{
                                .pc_smt = try andPc(self.allocator, pc_ptr.*, err_cond),
                                .val = .{ .err_union = .{ .err_tag_smt = eu.err_tag_smt, .payload = unused } },
                                .final_env = try cloneEnv(self.allocator, env),
                            });
                            pc_ptr.* = try andPc(self.allocator, pc_ptr.*, ok_cond);
                        }
                        break :blk eu.payload.*;
                    },
                    else => ev,
                };
            },
            .catch_expr => |ce| {
                const ev = try self.evalExpr(ce.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (ev) {
                    .err_union => |eu| blk: {
                        const ok_cond = try std.fmt.allocPrint(self.allocator, "(= {s} 0)", .{eu.err_tag_smt});
                        const err_cond = try std.fmt.allocPrint(self.allocator, "(> {s} 0)", .{eu.err_tag_smt});
                        var err_env = try cloneEnv(self.allocator, env);
                        if (ce.err_bind) |eb| {
                            try err_env.put(eb, .{ .scalar = eu.err_tag_smt });
                        }
                        var err_pc = try andPc(self.allocator, pc_ptr.*, err_cond);
                        var fb_alive = true;
                        if (ce.fallback_stmts.len > 0) {
                            const fb_out = try self.execBlock(ce.fallback_stmts, &err_env, old_env, err_pc);
                            fb_alive = fb_out.alive;
                            err_pc = fb_out.pc_smt;
                        }
                        var fb_val: SymVal = undefined;
                        if (fb_alive) {
                            if (ce.fallback_expr) |fe| {
                                fb_val = try self.evalExpr(fe, &err_env, &err_env, old_env, result_val, &err_pc, emit_obs);
                            } else {
                                fb_val = try self.freshSymVal("catch_fb", ce.result_ty);
                            }
                            if (env_mut) |em| {
                                var keys = std.ArrayList([]const u8).init(self.allocator);
                                defer keys.deinit();
                                var it = em.keyIterator();
                                while (it.next()) |kp| try keys.append(kp.*);
                                for (keys.items) |k| {
                                    const tv = em.get(k) orelse continue;
                                    const fv = err_env.get(k) orelse tv;
                                    try em.put(k, try mergeSymValIte(self.allocator, ok_cond, tv, fv));
                                }
                            }
                            break :blk try mergeSymValIte(self.allocator, ok_cond, eu.payload.*, fb_val);
                        } else {
                            if (emit_obs) {
                                pc_ptr.* = try andPc(self.allocator, pc_ptr.*, ok_cond);
                            }
                            break :blk eu.payload.*;
                        }
                    },
                    else => ev,
                };
            },
            .enum_lit => |el| {
                if (el.enum_ty.sort != .enum_sort) {
                    return .{ .scalar = try std.fmt.allocPrint(self.allocator, "{d}", .{el.variant_idx}) };
                }
                const en = el.enum_ty.sort.enum_sort;
                const discr: i128 = if (el.variant_idx < en.variants.len) en.variants[el.variant_idx].discr else @intCast(el.variant_idx);
                var pls = try self.allocator.alloc(?*SymVal, en.variants.len);
                for (en.variants, 0..) |v, i| {
                    if (v.payload_ty) |pty| {
                        const pv = try self.allocator.create(SymVal);
                        if (i == el.variant_idx and el.payload != null) {
                            pv.* = try self.evalExpr(el.payload.?, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                        } else {
                            pv.* = try self.freshSymVal("enum_unused", pty.*);
                        }
                        pls[i] = pv;
                    } else {
                        pls[i] = null;
                    }
                }
                return .{ .enum_val = .{
                    .ty = el.enum_ty,
                    .tag_smt = try fmtIntLit(self.allocator, discr),
                    .payloads = pls,
                } };
            },
            .match_expr => |me| {
                const subj = try self.evalExpr(me.subject, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                var covered: []const u8 = "false";
                var alive_or: []const u8 = "false";
                var merged_val: ?SymVal = null;
                var merged_env: ?EnvMap = null;
                for (me.arms) |arm| {
                    const pat_match = try self.evalMatchPatternCond(subj, arm.pattern);
                    const arm_guard = try andPc(self.allocator, try notPc(self.allocator, covered), pat_match);
                    covered = try orPc(self.allocator, covered, pat_match);
                    var arm_pc = try andPc(self.allocator, pc_ptr.*, arm_guard);
                    var arm_env = try cloneEnv(self.allocator, env);
                    switch (arm.pattern) {
                        .variant => |vp| {
                            if (vp.binding_name) |bn| {
                                if (subj == .enum_val and vp.payload_idx != null and vp.payload_idx.? < subj.enum_val.payloads.len) {
                                    if (subj.enum_val.payloads[vp.payload_idx.?]) |pv| {
                                        try arm_env.put(bn, pv.*);
                                    }
                                }
                            }
                        },
                        else => {},
                    }
                    var arm_alive = true;
                    if (arm.body_stmts.len > 0) {
                        const ao = try self.execBlock(arm.body_stmts, &arm_env, old_env, arm_pc);
                        arm_alive = ao.alive;
                        arm_pc = ao.pc_smt;
                    }
                    if (!arm_alive) continue;
                    const aval: SymVal = if (arm.body_expr) |be|
                        try self.evalExpr(be, &arm_env, &arm_env, old_env, result_val, &arm_pc, emit_obs)
                    else
                        try self.freshSymVal("match_arm", me.result_ty);
                    alive_or = try orPc(self.allocator, alive_or, arm_guard);
                    if (merged_val) |prev_v| {
                        merged_val = try mergeSymValIte(self.allocator, arm_guard, aval, prev_v);
                    } else {
                        merged_val = aval;
                    }
                    if (merged_env) |*prev_e| {
                        var keys = std.ArrayList([]const u8).init(self.allocator);
                        defer keys.deinit();
                        var it = env.keyIterator();
                        while (it.next()) |kp| try keys.append(kp.*);
                        for (keys.items) |k| {
                            const av = arm_env.get(k) orelse continue;
                            const pv = prev_e.get(k) orelse av;
                            try prev_e.put(k, try mergeSymValIte(self.allocator, arm_guard, av, pv));
                        }
                    } else {
                        merged_env = arm_env;
                    }
                }
                if (emit_obs and !std.mem.eql(u8, alive_or, "true")) {
                    pc_ptr.* = try andPc(self.allocator, pc_ptr.*, alive_or);
                }
                if (env_mut) |em| {
                    if (merged_env) |me_final| {
                        var it = em.keyIterator();
                        var keys = std.ArrayList([]const u8).init(self.allocator);
                        defer keys.deinit();
                        while (it.next()) |kp| try keys.append(kp.*);
                        for (keys.items) |k| {
                            if (me_final.get(k)) |nv| try em.put(k, nv);
                        }
                    }
                }
                return merged_val orelse try self.freshSymVal("match_unreach", me.result_ty);
            },
            .var_ref => |vr| {
                if (env.get(vr.name)) |sv| return sv;
                return .{ .scalar = vr.name };
            },
            .old_ref => |inner| {
                var old_pc = pc_ptr.*;
                return try self.evalExpr(inner, old_env, null, old_env, result_val, &old_pc, false);
            },
            .result_ref => {
                if (result_val) |rv| return rv;
                return .{ .scalar = "0" };
            },
            .slice_len => |sl_expr| {
                const sv = try self.evalExpr(sl_expr, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                return switch (sv) {
                    .slice => |s| .{ .scalar = s.len_smt },
                    else => .{ .scalar = "0" },
                };
            },
            .slice_index => |ix| {
                const sv = try self.evalExpr(ix.slice, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const idx_v = try self.evalExpr(ix.idx, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const idx_smt = idx_v.scalar;
                const is_scalar = (ix.elem_ty.sort == .int_sort or ix.elem_ty.sort == .bool_sort or ix.elem_ty.sort == .bitvec_sort);
                switch (sv) {
                    .slice => |s| {
                        if (emit_obs) {
                            const goal = try std.fmt.allocPrint(
                                self.allocator,
                                "(and (>= {s} 0) (< {s} {s}))",
                                .{ idx_smt, idx_smt, s.len_smt },
                            );
                            try self.emitObligation(.bounds_check, "0 <= idx < slice.len", ix.span, pc_ptr.*, goal);
                        }
                        const eff_idx = if (std.mem.eql(u8, s.offset_smt, "0"))
                            idx_smt
                        else
                            try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ s.offset_smt, idx_smt });
                        if (s.col_vals) |cv| {
                            return try self.selectArenaVal(cv.*, eff_idx);
                        }
                        if (!is_scalar) {
                            return try self.freshSymVal("elem_read", ix.elem_ty);
                        }
                        const min_b = if (s.elem_min != null) s.elem_min else ix.elem_ty.min_bound;
                        const max_b = if (s.elem_max != null) s.elem_max else ix.elem_ty.max_bound;
                        const sel = try self.selectWithBounds(s.arr_smt, eff_idx, s.elem_is_bv, min_b, max_b);
                        return .{ .scalar = sel };
                    },
                    else => return if (is_scalar) .{ .scalar = "0" } else try self.freshSymVal("elem_read", ix.elem_ty),
                }
            },
            .subslice => |ss| {
                const sv = try self.evalExpr(ss.slice, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const start_v = (try self.evalExpr(ss.start, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                const end_v = (try self.evalExpr(ss.end, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                return switch (sv) {
                    .slice => |s| blk: {
                        if (emit_obs) {
                            const goal = try std.fmt.allocPrint(
                                self.allocator,
                                "(and (>= {s} 0) (<= {s} {s}) (<= {s} {s}))",
                                .{ start_v, start_v, end_v, end_v, s.len_smt },
                            );
                            try self.emitObligation(.bounds_check, "0 <= start <= end <= slice.len", ss.span, pc_ptr.*, goal);
                        }
                        const new_off = if (std.mem.eql(u8, s.offset_smt, "0"))
                            start_v
                        else
                            try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ s.offset_smt, start_v });
                        const new_len = try std.fmt.allocPrint(self.allocator, "(- {s} {s})", .{ end_v, start_v });
                        break :blk .{ .slice = .{
                            .arr_smt = s.arr_smt,
                            .offset_smt = new_off,
                            .len_smt = new_len,
                            .elem_min = s.elem_min,
                            .elem_max = s.elem_max,
                            .elem_is_bv = s.elem_is_bv,
                            .col_vals = s.col_vals,
                        } };
                    },
                    else => sv,
                };
            },
            .array_lit => |al| {
                const is_scalar_el = switch (al.elem_ty.sort) {
                    .int_sort, .bitvec_sort => true,
                    else => false,
                };
                if (!is_scalar_el) {
                    const base_name = try self.freshName("arr_col_lit");
                    var col = try self.declareArenaVals(base_name, al.elem_ty);
                    for (al.elems, 0..) |el, i| {
                        const ev_sym = try self.evalExpr(el, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                        const idx_s = try std.fmt.allocPrint(self.allocator, "{d}", .{i});
                        col = try self.storeArenaVal(col, idx_s, ev_sym);
                    }
                    const col_ptr = try self.allocator.create(SymArenaVals);
                    col_ptr.* = col;
                    return .{ .slice = .{
                        .arr_smt = base_name,
                        .offset_smt = "0",
                        .len_smt = try std.fmt.allocPrint(self.allocator, "{d}", .{al.elems.len}),
                        .elem_min = al.elem_ty.min_bound,
                        .elem_max = al.elem_ty.max_bound,
                        .elem_is_bv = false,
                        .col_vals = col_ptr,
                    } };
                }
                const total_len = al.repeat_count orelse al.elems.len;
                const sl_ty = VcType.arrayOf(total_len, al.elem_ty);
                const sl_info = sl_ty.sort.slice_sort;
                if (al.repeat_count != null and al.elems.len == 1) {
                    const ev_sym = try self.evalExpr(al.elems[0], env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                    if (ev_sym == .scalar) {
                        const const_arr = if (sl_info.elem_is_bv)
                            try std.fmt.allocPrint(self.allocator, "((as const (Array Int (_ BitVec {d}))) {s})", .{ sl_info.elem_bits, ev_sym.scalar })
                        else
                            try std.fmt.allocPrint(self.allocator, "((as const (Array Int Int)) {s})", .{ev_sym.scalar});
                        return .{ .slice = .{
                            .arr_smt = const_arr,
                            .offset_smt = "0",
                            .len_smt = try std.fmt.allocPrint(self.allocator, "{d}", .{total_len}),
                            .elem_min = sl_info.elem_min,
                            .elem_max = sl_info.elem_max,
                            .elem_is_bv = sl_info.elem_is_bv,
                        } };
                    }
                }
                const arr_name = try self.freshName("arr_lit");
                if (sl_info.elem_is_bv) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ arr_name, sl_info.elem_bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{arr_name}));
                }
                var cur_arr: []const u8 = arr_name;
                for (al.elems, 0..) |el, i| {
                    const ev_sym = try self.evalExpr(el, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                    if (ev_sym == .scalar) {
                        cur_arr = try std.fmt.allocPrint(self.allocator, "(store {s} {d} {s})", .{ cur_arr, i, ev_sym.scalar });
                    }
                }
                return .{ .slice = .{
                    .arr_smt = cur_arr,
                    .offset_smt = "0",
                    .len_smt = try std.fmt.allocPrint(self.allocator, "{d}", .{total_len}),
                    .elem_min = sl_info.elem_min,
                    .elem_max = sl_info.elem_max,
                    .elem_is_bv = sl_info.elem_is_bv,
                } };
            },
            .struct_lit => |sl| {
                var fields = try self.allocator.alloc(SymField, sl.fields.len);
                for (sl.fields, 0..) |fi, i| {
                    fields[i] = .{
                        .name = fi.name,
                        .val = try self.evalExpr(fi.value, env, env_mut, old_env, result_val, pc_ptr, emit_obs),
                    };
                }
                const sv = SymVal{ .struct_val = .{ .ty = sl.ty, .fields = fields } };
                if (emit_obs) {
                    try self.checkStructInvariant(sv, sl.ty, .{}, pc_ptr.*);
                }
                return sv;
            },
            .field_access => |fa| {
                const obj = try self.evalExpr(fa.object, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const target = if (obj == .err_union) obj.err_union.payload.* else obj;
                switch (target) {
                    .struct_val => |sv| {
                        for (sv.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, fa.field_name)) return sf.val;
                        }
                        return .{ .scalar = "0" };
                    },
                    .vec => |vv| {
                        if (std.mem.eql(u8, fa.field_name, "len")) return .{ .scalar = vv.len_smt };
                        if (std.mem.eql(u8, fa.field_name, "cap")) return .{ .scalar = vv.cap_smt };
                        return .{ .scalar = "0" };
                    },
                    else => return .{ .scalar = "0" },
                }
            },
            .unary => |u| {
                const op_v = (try self.evalExpr(u.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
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
                const lv_sym = try self.evalExpr(b.left, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const rv_sym = try self.evalExpr(b.right, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (lv_sym != .scalar or rv_sym != .scalar) {
                    if (b.op == .eq or b.op == .ne) {
                        if (try self.evalSymEq(lv_sym, rv_sym)) |eq_smt| {
                            return .{ .scalar = if (b.op == .eq) eq_smt else try notPc(self.allocator, eq_smt) };
                        }
                    }
                    return try self.freshSymVal("cmp_nonscalar", VcType.boolType());
                }
                return .{ .scalar = try self.evalBinary(b.op, lv_sym.scalar, rv_sym.scalar, b.ty, b.left, b.span, pc_ptr.*, emit_obs) };
            },
            .bitfield_check => |bc| {
                const op_raw = (try self.evalExpr(bc.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                const dst_w: u16 = if (bc.dst_bits > 0) bc.dst_bits else 64;
                switch (bc.from_ty.sort) {
                    .bitvec_sort => |fbv| {
                        const src_w: u16 = fbv.bits;
                        const max_smt = try std.fmt.allocPrint(self.allocator, "(_ bv{d} {d})", .{ bc.max_val, src_w });
                        if (emit_obs) {
                            const goal = if (fbv.is_signed)
                                try std.fmt.allocPrint(self.allocator, "(and (bvsge {s} (_ bv0 {d})) (bvsle {s} {s}))", .{ op_raw, src_w, op_raw, max_smt })
                            else
                                try std.fmt.allocPrint(self.allocator, "(bvule {s} {s})", .{ op_raw, max_smt });
                            try self.emitObligation(.arith_overflow, "packed struct bitfield overflow", bc.span, pc_ptr.*, goal);
                        }
                        const res_bv = if (src_w == dst_w)
                            op_raw
                        else if (src_w < dst_w)
                            try std.fmt.allocPrint(self.allocator, "((_ zero_extend {d}) {s})", .{ dst_w - src_w, op_raw })
                        else
                            try std.fmt.allocPrint(self.allocator, "((_ extract {d} 0) {s})", .{ dst_w - 1, op_raw });
                        return .{ .scalar = res_bv };
                    },
                    else => {
                        if (emit_obs) {
                            const goal = try std.fmt.allocPrint(self.allocator, "(and (>= {s} 0) (<= {s} {d}))", .{ op_raw, op_raw, bc.max_val });
                            try self.emitObligation(.arith_overflow, "packed struct bitfield overflow", bc.span, pc_ptr.*, goal);
                        }
                        return .{ .scalar = try std.fmt.allocPrint(self.allocator, "((_ int2bv {d}) {s})", .{ dst_w, op_raw }) };
                    },
                }
            },
            .bit_builtin => |bb| {
                const op_raw = (try self.evalExpr(bb.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                const w: u16 = if (bb.op_bits > 0) bb.op_bits else 64;
                const op_bv = switch (bb.from_ty.sort) {
                    .bitvec_sort => |fbv| if (fbv.bits == w)
                        op_raw
                    else if (fbv.bits < w)
                        try std.fmt.allocPrint(self.allocator, "((_ zero_extend {d}) {s})", .{ w - fbv.bits, op_raw })
                    else
                        try std.fmt.allocPrint(self.allocator, "((_ extract {d} 0) {s})", .{ w - 1, op_raw }),
                    .int_sort => try std.fmt.allocPrint(self.allocator, "((_ int2bv {d}) {s})", .{ w, op_raw }),
                    else => op_raw,
                };
                const x_sym = try self.freshName("bb_x");
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (_ BitVec {d}))", .{ x_sym, w }));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ x_sym, op_bv }));
                const out_bits: u16 = switch (bb.ret_ty.sort) {
                    .bitvec_sort => |rbv| rbv.bits,
                    else => if (bb.kind == .byte_swap) w else 64,
                };
                var res_bv: []const u8 = undefined;
                switch (bb.kind) {
                    .byte_swap => {
                        const nb: u16 = w / 8;
                        // Start with highest byte on the right, prepend lower bytes on the left
                        var acc = try std.fmt.allocPrint(self.allocator, "((_ extract {d} {d}) {s})", .{ w - 1, w - 8, x_sym });
                        var bi: u16 = nb - 1;
                        while (bi > 0) {
                            bi -= 1;
                            const hi: u16 = bi * 8 + 7;
                            const lo: u16 = bi * 8;
                            acc = try std.fmt.allocPrint(self.allocator, "(concat ((_ extract {d} {d}) {s}) {s})", .{ hi, lo, x_sym, acc });
                        }
                        res_bv = acc;
                    },
                    .clz => {
                        var acc = try fmtBvLit(self.allocator, w, out_bits);
                        var bit_i: u16 = 0;
                        while (bit_i < w) : (bit_i += 1) {
                            const lz: i128 = @as(i128, w - 1 - bit_i);
                            const lz_lit = try fmtBvLit(self.allocator, lz, out_bits);
                            acc = try std.fmt.allocPrint(self.allocator, "(ite (= ((_ extract {d} {d}) {s}) #b1) {s} {s})", .{ bit_i, bit_i, x_sym, lz_lit, acc });
                        }
                        res_bv = acc;
                    },
                    .ctz => {
                        var acc = try fmtBvLit(self.allocator, w, out_bits);
                        var bit_i: u16 = w;
                        while (bit_i > 0) {
                            bit_i -= 1;
                            const tz_lit = try fmtBvLit(self.allocator, bit_i, out_bits);
                            acc = try std.fmt.allocPrint(self.allocator, "(ite (= ((_ extract {d} {d}) {s}) #b1) {s} {s})", .{ bit_i, bit_i, x_sym, tz_lit, acc });
                        }
                        res_bv = acc;
                    },
                    .pop_count => {
                        var acc = try std.fmt.allocPrint(self.allocator, "((_ zero_extend {d}) ((_ extract 0 0) {s}))", .{ out_bits - 1, x_sym });
                        var bit_i: u16 = 1;
                        while (bit_i < w) : (bit_i += 1) {
                            acc = try std.fmt.allocPrint(self.allocator, "(bvadd {s} ((_ zero_extend {d}) ((_ extract {d} {d}) {s})))", .{ acc, out_bits - 1, bit_i, bit_i, x_sym });
                        }
                        res_bv = acc;
                    },
                }
                if (bb.ret_ty.sort == .int_sort) {
                    return .{ .scalar = try std.fmt.allocPrint(self.allocator, "(bv2int {s})", .{res_bv}) };
                }
                return .{ .scalar = res_bv };
            },
            .bv_cast => |bc| {
                const op_v = (try self.evalExpr(bc.operand, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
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
                    evaluated_args[i] = try self.evalExpr(arg, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                }

                const callee_opt = self.callees.get(c.callee);
                if (callee_opt) |cc| {
                    var callee_old_env = EnvMap.init(self.allocator);
                    const n_bind = @min(cc.params.len, evaluated_args.len);
                    for (0..n_bind) |i| {
                        try callee_old_env.put(cc.params[i].name, evaluated_args[i]);
                    }
                    if (emit_obs) {
                        for (cc.requires) |req| {
                            var req_pc = pc_ptr.*;
                            const req_smt = (try self.evalExpr(req.expr, &callee_old_env, null, &callee_old_env, null, &req_pc, false)).scalar;
                            try self.emitObligation(.call_precondition, req.raw_text, c.span, pc_ptr.*, req_smt);
                        }
                    }
                    var callee_post_env = try callee_old_env.clone();
                    var post_inout_vals = try self.allocator.alloc(?SymVal, cc.params.len);
                    for (cc.params, 0..) |pm, i| {
                        if (pm.mode == .inout) {
                            const out_name = try std.fmt.allocPrint(self.allocator, "{s}__out", .{pm.name});
                            const post_i = try self.freshSymVal(out_name, pm.ty);
                            try callee_post_env.put(pm.name, post_i);
                            try self.assumeStructInvariant(post_i, pm.ty, pc_ptr.*);
                            post_inout_vals[i] = post_i;
                        } else {
                            post_inout_vals[i] = null;
                        }
                    }
                    const ret_sym = try self.freshSymVal("callret", cc.ret_ty);
                    try self.assumeStructInvariant(ret_sym, cc.ret_ty, pc_ptr.*);
                    for (cc.ensures) |ens| {
                        var ens_pc = pc_ptr.*;
                        const ens_smt = (try self.evalExpr(ens.expr, &callee_post_env, null, &callee_old_env, ret_sym, &ens_pc, false)).scalar;
                        if (std.mem.eql(u8, pc_ptr.*, "true")) {
                            try self.assumptions.append(ens_smt);
                        } else {
                            try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(=> {s} {s})", .{ pc_ptr.*, ens_smt }));
                        }
                    }
                    if (env_mut) |em| {
                        for (cc.params, 0..) |pm, i| {
                            if (pm.mode != .inout) continue;
                            if (i >= c.inout_targets.len) continue;
                            const tgt = c.inout_targets[i] orelse continue;
                            const post_i = post_inout_vals[i] orelse continue;
                            if (em.get(tgt.root)) |pre_root| {
                                const updated = try self.updateSymValAt(pre_root, tgt.steps, post_i, env, old_env, pc_ptr, emit_obs);
                                const final_val = if (std.mem.eql(u8, pc_ptr.*, "true"))
                                    updated
                                else
                                    try mergeSymValIte(self.allocator, pc_ptr.*, updated, pre_root);
                                try em.put(tgt.root, final_val);
                            }
                        }
                    }
                    return ret_sym;
                }

                // Unknown callee: still Havoc every inout target and return fresh typed symbol.
                if (env_mut) |em| {
                    for (c.inout_targets, 0..) |tgt_opt, i| {
                        const tgt = tgt_opt orelse continue;
                        if (em.get(tgt.root)) |pre_root| {
                            const arg_ty = if (i < evaluated_args.len) switch (evaluated_args[i]) {
                                .struct_val => |sv| sv.ty,
                                .arena_val => |av| VcType.arenaOf(blk: {
                                    const et = try self.allocator.create(VcType);
                                    et.* = av.elem_ty;
                                    break :blk et;
                                }),
                                .handle_val => VcType.handleOf("T"),
                                .vec => |vv| VcType.vecOf(blk: {
                                    const et = try self.allocator.create(VcType);
                                    et.* = vv.elem_ty;
                                    break :blk et;
                                }),
                                else => VcType.unboundedInt(),
                            } else VcType.unboundedInt();
                            const hav_name = try std.fmt.allocPrint(self.allocator, "{s}__call_havoc", .{tgt.root});
                            const post_i = try self.freshSymVal(hav_name, arg_ty);
                            const updated = try self.updateSymValAt(pre_root, tgt.steps, post_i, env, old_env, pc_ptr, emit_obs);
                            const final_val = if (std.mem.eql(u8, pc_ptr.*, "true"))
                                updated
                            else
                                try mergeSymValIte(self.allocator, pc_ptr.*, updated, pre_root);
                            try em.put(tgt.root, final_val);
                        }
                    }
                }
                return try self.freshSymVal("callret", c.ret_ty);
            },
            .arena_init => |arena_ty| {
                const elem_ty = if (arena_ty.sort == .arena_sort) arena_ty.sort.arena_sort.elem_ty.* else VcType.unboundedInt();
                const vals = try self.declareArenaVals(try self.freshName("arena_init_vals"), elem_ty);
                return .{ .arena_val = .{
                    .elem_ty = elem_ty,
                    .alive_smt = "((as const (Array Int Bool)) false)",
                    .gen_smt = "((as const (Array Int Int)) 1)",
                    .vals = vals,
                    .next_smt = "0",
                    .len_smt = "0",
                } };
            },
            .arena_alloc => |aa| {
                const prev = (env.get(aa.arena_var) orelse return try self.freshSymVal("alloc_h", VcType.handleOf("T"))).arena_val;
                const val = try self.evalExpr(aa.value, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const slot = try self.freshName("arena_slot");
                const next_sym = try self.freshName("arena_next");
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{slot}));
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{next_sym}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{slot}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(not (select {s} {s}))", .{ prev.alive_smt, slot }));
                try self.ensureGenPositive(prev.gen_smt, slot);
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ next_sym, prev.next_smt }));

                const h_gen = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ prev.gen_smt, slot });
                const h_val = try self.allocator.create(SymVal);
                h_val.* = .{ .handle_val = .{ .idx_smt = slot, .gen_smt = h_gen } };

                const ok_arena = SymVal{ .arena_val = .{
                    .elem_ty = prev.elem_ty,
                    .alive_smt = try std.fmt.allocPrint(self.allocator, "(store {s} {s} true)", .{ prev.alive_smt, slot }),
                    .gen_smt = prev.gen_smt,
                    .vals = try self.storeArenaVal(prev.vals, slot, val),
                    .next_smt = next_sym,
                    .len_smt = try std.fmt.allocPrint(self.allocator, "(+ {s} 1)", .{prev.len_smt}),
                } };
                if (aa.wrap_err_union) {
                    const aerr = try self.freshName("arena_alloc_err");
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{aerr}));
                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{aerr}));
                    const ok_cond = try std.fmt.allocPrint(self.allocator, "(= {s} 0)", .{aerr});
                    if (env_mut) |em| {
                        try em.put(aa.arena_var, try mergeSymValIte(self.allocator, ok_cond, ok_arena, .{ .arena_val = prev }));
                    }
                    return .{ .err_union = .{ .err_tag_smt = aerr, .payload = h_val } };
                } else {
                    if (env_mut) |em| {
                        try em.put(aa.arena_var, ok_arena);
                    }
                    return h_val.*;
                }
            },
            .arena_get => |ag| {
                const a_sym = try self.evalExpr(ag.arena, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const h_sym = try self.evalExpr(ag.handle, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (a_sym != .arena_val or h_sym != .handle_val) return .{ .scalar = "0" };
                const a = a_sym.arena_val;
                const h = h_sym.handle_val;
                const alive_cond = try self.arenaIsAliveExpr(a.alive_smt, a.gen_smt, h.idx_smt, h.gen_smt);
                const elem_v = try self.allocator.create(SymVal);
                elem_v.* = try self.selectArenaVal(a.vals, h.idx_smt);
                return .{ .optional = .{ .is_some_smt = alive_cond, .val = elem_v } };
            },
            .arena_set => |as| {
                const a_sym = env.get(as.arena_var) orelse return .{ .scalar = "false" };
                if (a_sym != .arena_val) return .{ .scalar = "false" };
                const prev = a_sym.arena_val;
                const h_sym = try self.evalExpr(as.handle, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const val = try self.evalExpr(as.value, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (h_sym != .handle_val) return .{ .scalar = "false" };
                const h = h_sym.handle_val;
                const alive_cond = try self.arenaIsAliveExpr(prev.alive_smt, prev.gen_smt, h.idx_smt, h.gen_smt);
                if (as.require_alive and emit_obs) {
                    try self.emitObligation(.stale_handle, "arena.isAlive(handle)", as.span, pc_ptr.*, alive_cond);
                }
                if (env_mut) |em| {
                    const updated_vals = try self.storeArenaVal(prev.vals, h.idx_smt, val);
                    try em.put(as.arena_var, .{ .arena_val = .{
                        .elem_ty = prev.elem_ty,
                        .alive_smt = prev.alive_smt,
                        .gen_smt = prev.gen_smt,
                        .vals = try mergeArenaValsIte(self.allocator, alive_cond, updated_vals, prev.vals),
                        .next_smt = prev.next_smt,
                        .len_smt = prev.len_smt,
                    } });
                }
                return .{ .scalar = alive_cond };
            },
            .arena_remove => |ar| {
                const a_sym = env.get(ar.arena_var) orelse return .{ .scalar = "false" };
                if (a_sym != .arena_val) return .{ .scalar = "false" };
                const prev = a_sym.arena_val;
                const h_sym = try self.evalExpr(ar.handle, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (h_sym != .handle_val) return .{ .scalar = "false" };
                const h = h_sym.handle_val;
                try self.ensureGenPositive(prev.gen_smt, h.idx_smt);
                const alive_cond = try self.arenaIsAliveExpr(prev.alive_smt, prev.gen_smt, h.idx_smt, h.gen_smt);
                if (env_mut) |em| {
                    const new_alive = try iteSmt(
                        self.allocator,
                        alive_cond,
                        try std.fmt.allocPrint(self.allocator, "(store {s} {s} false)", .{ prev.alive_smt, h.idx_smt }),
                        prev.alive_smt,
                    );
                    const new_gen = try iteSmt(
                        self.allocator,
                        alive_cond,
                        try std.fmt.allocPrint(self.allocator, "(store {s} {s} (+ (select {s} {s}) 1))", .{ prev.gen_smt, h.idx_smt, prev.gen_smt, h.idx_smt }),
                        prev.gen_smt,
                    );
                    const new_len = try iteSmt(
                        self.allocator,
                        alive_cond,
                        try std.fmt.allocPrint(self.allocator, "(- {s} 1)", .{prev.len_smt}),
                        prev.len_smt,
                    );
                    try em.put(ar.arena_var, .{ .arena_val = .{
                        .elem_ty = prev.elem_ty,
                        .alive_smt = new_alive,
                        .gen_smt = new_gen,
                        .vals = prev.vals,
                        .next_smt = prev.next_smt,
                        .len_smt = new_len,
                    } });
                }
                return .{ .scalar = alive_cond };
            },
            .arena_is_alive => |ai| {
                const a_sym = try self.evalExpr(ai.arena, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const h_sym = try self.evalExpr(ai.handle, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (a_sym != .arena_val or h_sym != .handle_val) return .{ .scalar = "false" };
                return .{ .scalar = try self.arenaIsAliveExpr(a_sym.arena_val.alive_smt, a_sym.arena_val.gen_smt, h_sym.handle_val.idx_smt, h_sym.handle_val.gen_smt) };
            },
            .arena_len => |al| {
                const a_sym = try self.evalExpr(al, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (a_sym != .arena_val) return .{ .scalar = "0" };
                return .{ .scalar = a_sym.arena_val.len_smt };
            },
            .vec_init => |vec_ty| {
                const elem_ty = if (vec_ty.sort == .vec_sort) vec_ty.sort.vec_sort.elem_ty.* else VcType.unboundedInt();
                const arr_name = try self.freshName("vec_init_arr");
                if (elem_ty.sort == .bitvec_sort) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ arr_name, elem_ty.sort.bitvec_sort.bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{arr_name}));
                }
                var col_ptr: ?*SymArenaVals = null;
                const is_scalar = switch (elem_ty.sort) {
                    .int_sort, .bitvec_sort => true,
                    else => false,
                };
                if (!is_scalar) {
                    const cv = try self.allocator.create(SymArenaVals);
                    cv.* = try self.declareArenaVals(try self.freshName("vec_init_col"), elem_ty);
                    col_ptr = cv;
                }
                return .{ .vec = .{
                    .elem_ty = elem_ty,
                    .arr_smt = arr_name,
                    .len_smt = "0",
                    .cap_smt = "0",
                    .col_vals = col_ptr,
                } };
            },
            .vec_with_capacity => |vc| {
                const elem_ty = if (vc.vec_ty.sort == .vec_sort) vc.vec_ty.sort.vec_sort.elem_ty.* else VcType.unboundedInt();
                const req_cap = (try self.evalExpr(vc.cap, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                const arr_name = try self.freshName("vec_cap_arr");
                const cap_name = try self.freshName("vec_cap");
                if (elem_ty.sort == .bitvec_sort) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ arr_name, elem_ty.sort.bitvec_sort.bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{arr_name}));
                }
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{cap_name}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} 0)", .{cap_name}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ cap_name, req_cap }));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 9223372036854775807)", .{cap_name}));
                var col_ptr: ?*SymArenaVals = null;
                const is_scalar = switch (elem_ty.sort) {
                    .int_sort, .bitvec_sort => true,
                    else => false,
                };
                if (!is_scalar) {
                    const cv = try self.allocator.create(SymArenaVals);
                    cv.* = try self.declareArenaVals(try self.freshName("vec_cap_col"), elem_ty);
                    col_ptr = cv;
                }
                return .{ .vec = .{
                    .elem_ty = elem_ty,
                    .arr_smt = arr_name,
                    .len_smt = "0",
                    .cap_smt = cap_name,
                    .col_vals = col_ptr,
                } };
            },
            .vec_push => |vp| {
                const v_sym = env.get(vp.vec_var) orelse return .{ .scalar = "0" };
                if (v_sym != .vec) return .{ .scalar = "0" };
                const prev = v_sym.vec;
                const item_sym = try self.evalExpr(vp.item, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const new_len = try std.fmt.allocPrint(self.allocator, "(+ {s} 1)", .{prev.len_smt});
                const new_cap = try self.freshName("vec_push_cap");
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{new_cap}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ new_cap, new_len }));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 9223372036854775807)", .{new_cap}));
                const new_arr = if (item_sym == .scalar)
                    try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ prev.arr_smt, prev.len_smt, item_sym.scalar })
                else
                    prev.arr_smt;
                var new_col = prev.col_vals;
                if (prev.col_vals) |cv| {
                    const nc = try self.allocator.create(SymArenaVals);
                    nc.* = try self.storeArenaVal(cv.*, prev.len_smt, item_sym);
                    new_col = nc;
                }
                const next_v = SymVal{ .vec = .{
                    .elem_ty = prev.elem_ty,
                    .arr_smt = new_arr,
                    .len_smt = new_len,
                    .cap_smt = new_cap,
                    .col_vals = new_col,
                } };
                if (env_mut) |em| {
                    const merged = if (std.mem.eql(u8, pc_ptr.*, "true")) next_v else try mergeSymValIte(self.allocator, pc_ptr.*, next_v, v_sym);
                    try em.put(vp.vec_var, merged);
                }
                return .{ .scalar = "0" };
            },
            .vec_pop => |vp| {
                const v_sym = env.get(vp.vec_var) orelse return .{ .scalar = "0" };
                if (v_sym != .vec) return .{ .scalar = "0" };
                const prev = v_sym.vec;
                const is_non_empty = try std.fmt.allocPrint(self.allocator, "(> {s} 0)", .{prev.len_smt});
                const last_idx = try std.fmt.allocPrint(self.allocator, "(- {s} 1)", .{prev.len_smt});
                const new_len = try std.fmt.allocPrint(self.allocator, "(ite (= {s} 0) 0 (- {s} 1))", .{ prev.len_smt, prev.len_smt });
                const elem_ptr = try self.allocator.create(SymVal);
                if (prev.col_vals) |cv| {
                    elem_ptr.* = try self.selectArenaVal(cv.*, last_idx);
                } else {
                    elem_ptr.* = .{ .scalar = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ prev.arr_smt, last_idx }) };
                }
                const next_v = SymVal{ .vec = .{
                    .elem_ty = prev.elem_ty,
                    .arr_smt = prev.arr_smt,
                    .len_smt = new_len,
                    .cap_smt = prev.cap_smt,
                    .col_vals = prev.col_vals,
                } };
                if (env_mut) |em| {
                    const merged = if (std.mem.eql(u8, pc_ptr.*, "true")) next_v else try mergeSymValIte(self.allocator, pc_ptr.*, next_v, v_sym);
                    try em.put(vp.vec_var, merged);
                }
                return .{ .optional = .{ .is_some_smt = is_non_empty, .val = elem_ptr } };
            },
            .vec_clear => |vc| {
                const v_sym = env.get(vc.vec_var) orelse return .{ .scalar = "0" };
                if (v_sym != .vec) return .{ .scalar = "0" };
                const prev = v_sym.vec;
                const next_v = SymVal{ .vec = .{
                    .elem_ty = prev.elem_ty,
                    .arr_smt = prev.arr_smt,
                    .len_smt = "0",
                    .cap_smt = prev.cap_smt,
                    .col_vals = prev.col_vals,
                } };
                if (env_mut) |em| {
                    const merged = if (std.mem.eql(u8, pc_ptr.*, "true")) next_v else try mergeSymValIte(self.allocator, pc_ptr.*, next_v, v_sym);
                    try em.put(vc.vec_var, merged);
                }
                return .{ .scalar = "0" };
            },
            .vec_truncate => |vt| {
                const v_sym = env.get(vt.vec_var) orelse return .{ .scalar = "0" };
                if (v_sym != .vec) return .{ .scalar = "0" };
                const prev = v_sym.vec;
                const nlen = (try self.evalExpr(vt.new_len, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                if (emit_obs) {
                    const goal = try std.fmt.allocPrint(self.allocator, "(and (>= {s} 0) (<= {s} {s}))", .{ nlen, nlen, prev.len_smt });
                    try self.emitObligation(.bounds_check, "vec_truncate new_len <= v.len", vt.span, pc_ptr.*, goal);
                }
                const next_v = SymVal{ .vec = .{
                    .elem_ty = prev.elem_ty,
                    .arr_smt = prev.arr_smt,
                    .len_smt = nlen,
                    .cap_smt = prev.cap_smt,
                    .col_vals = prev.col_vals,
                } };
                if (env_mut) |em| {
                    const merged = if (std.mem.eql(u8, pc_ptr.*, "true")) next_v else try mergeSymValIte(self.allocator, pc_ptr.*, next_v, v_sym);
                    try em.put(vt.vec_var, merged);
                }
                return .{ .scalar = "0" };
            },
            .vec_append_slice => |va| {
                const v_sym = env.get(va.vec_var) orelse return .{ .scalar = "0" };
                if (v_sym != .vec) return .{ .scalar = "0" };
                const prev = v_sym.vec;
                const src_sym = try self.evalExpr(va.src, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const src_len = if (src_sym == .slice) src_sym.slice.len_smt else "0";
                const new_len = try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ prev.len_smt, src_len });
                const new_cap = try self.freshName("vec_app_cap");
                try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} Int)", .{new_cap}));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ new_cap, new_len }));
                try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(<= {s} 9223372036854775807)", .{new_cap}));
                const new_arr = try self.freshName("vec_app_arr");
                if (prev.elem_ty.sort == .bitvec_sort) {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int (_ BitVec {d})))", .{ new_arr, prev.elem_ty.sort.bitvec_sort.bits }));
                } else {
                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{new_arr}));
                }
                const next_v = SymVal{ .vec = .{
                    .elem_ty = prev.elem_ty,
                    .arr_smt = new_arr,
                    .len_smt = new_len,
                    .cap_smt = new_cap,
                    .col_vals = prev.col_vals,
                } };
                if (env_mut) |em| {
                    const merged = if (std.mem.eql(u8, pc_ptr.*, "true")) next_v else try mergeSymValIte(self.allocator, pc_ptr.*, next_v, v_sym);
                    try em.put(va.vec_var, merged);
                }
                return .{ .scalar = "0" };
            },
            .vec_as_slice => |vs| {
                const v_sym = try self.evalExpr(vs.vec_expr, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                if (v_sym != .vec) return .{ .scalar = "0" };
                const vv = v_sym.vec;
                return .{ .slice = .{
                    .arr_smt = vv.arr_smt,
                    .offset_smt = "0",
                    .len_smt = vv.len_smt,
                    .elem_min = vv.elem_ty.min_bound,
                    .elem_max = vv.elem_ty.max_bound,
                    .elem_is_bv = (vv.elem_ty.sort == .bitvec_sort),
                    .col_vals = vv.col_vals,
                } };
            },
            .vec_at => |va| {
                const v_sym = try self.evalExpr(va.vec_expr, env, env_mut, old_env, result_val, pc_ptr, emit_obs);
                const idx_smt = (try self.evalExpr(va.idx, env, env_mut, old_env, result_val, pc_ptr, emit_obs)).scalar;
                if (v_sym != .vec) return .{ .scalar = "0" };
                const vv = v_sym.vec;
                if (emit_obs) {
                    const goal = try std.fmt.allocPrint(self.allocator, "(and (>= {s} 0) (< {s} {s}))", .{ idx_smt, idx_smt, vv.len_smt });
                    try self.emitObligation(.bounds_check, "vec_at index in bounds [0, v.len)", va.span, pc_ptr.*, goal);
                }
                if (vv.col_vals) |cv| {
                    return try self.selectArenaVal(cv.*, idx_smt);
                }
                return .{ .scalar = try std.fmt.allocPrint(self.allocator, "(select {s} {s})", .{ vv.arr_smt, idx_smt }) };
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
                .add_wrap => try std.fmt.allocPrint(self.allocator, "(bvadd {s} {s})", .{ lv, rv }),
                .sub_wrap => try std.fmt.allocPrint(self.allocator, "(bvsub {s} {s})", .{ lv, rv }),
                .mul_wrap => try std.fmt.allocPrint(self.allocator, "(bvmul {s} {s})", .{ lv, rv }),
                .add, .sub, .mul => blk: {
                    const bv_op = switch (op) {
                        .add => "bvadd",
                        .sub => "bvsub",
                        .mul => "bvmul",
                        else => unreachable,
                    };
                    if (emit_obs) {
                        const ext = if (bv.is_signed) "sign_extend" else "zero_extend";
                        const wide_bits: u32 = @as(u32, bv.bits) * 2;
                        const la = try std.fmt.allocPrint(self.allocator, "((_ {s} {d}) {s})", .{ ext, bv.bits, lv });
                        const rb = try std.fmt.allocPrint(self.allocator, "((_ {s} {d}) {s})", .{ ext, bv.bits, rv });
                        const wide = try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ bv_op, la, rb });
                        const goal = if (bv.is_signed) gblk: {
                            const mag = @as(u128, 1) << @intCast(bv.bits - 1);
                            const max_v = mag - 1;
                            const min_smt = try std.fmt.allocPrint(self.allocator, "(bvneg (_ bv{d} {d}))", .{ mag, wide_bits });
                            const max_smt = try std.fmt.allocPrint(self.allocator, "(_ bv{d} {d})", .{ max_v, wide_bits });
                            break :gblk try std.fmt.allocPrint(self.allocator, "(and (bvsge {s} {s}) (bvsle {s} {s}))", .{ wide, min_smt, wide, max_smt });
                        } else gblk: {
                            const max_v = if (bv.bits >= 64)
                                @as(u128, std.math.maxInt(u64))
                            else
                                (@as(u128, 1) << @intCast(bv.bits)) - 1;
                            const max_smt = try std.fmt.allocPrint(self.allocator, "(_ bv{d} {d})", .{ max_v, wide_bits });
                            break :gblk try std.fmt.allocPrint(self.allocator, "(bvule {s} {s})", .{ wide, max_smt });
                        };
                        try self.emitObligation(.arith_overflow, "no integer overflow", span, pc_smt, goal);
                    }
                    break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ bv_op, lv, rv });
                },
                .div => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(not (= {s} (_ bv0 {d})))", .{ rv, bv.bits });
                        try self.emitObligation(.div_by_zero, "divisor != 0", span, pc_smt, goal);
                        if (bv.is_signed) {
                            const mag = @as(u128, 1) << @intCast(bv.bits - 1);
                            const ov_goal = try std.fmt.allocPrint(self.allocator, "(not (and (= {s} (bvneg (_ bv{d} {d}))) (= {s} (bvneg (_ bv1 {d})))))", .{ lv, mag, bv.bits, rv, bv.bits });
                            try self.emitObligation(.arith_overflow, "signed division INT_MIN / -1 overflow", span, pc_smt, ov_goal);
                        }
                    }
                    break :blk try std.fmt.allocPrint(self.allocator, "({s} {s} {s})", .{ if (bv.is_signed) "bvsdiv" else "bvudiv", lv, rv });
                },
                .mod => blk: {
                    if (emit_obs) {
                        const goal = try std.fmt.allocPrint(self.allocator, "(not (= {s} (_ bv0 {d})))", .{ rv, bv.bits });
                        try self.emitObligation(.div_by_zero, "divisor != 0", span, pc_smt, goal);
                        if (bv.is_signed) {
                            const mag = @as(u128, 1) << @intCast(bv.bits - 1);
                            const ov_goal = try std.fmt.allocPrint(self.allocator, "(not (and (= {s} (bvneg (_ bv{d} {d}))) (= {s} (bvneg (_ bv1 {d})))))", .{ lv, mag, bv.bits, rv, bv.bits });
                            try self.emitObligation(.arith_overflow, "signed remainder INT_MIN % -1 overflow", span, pc_smt, ov_goal);
                        }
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
                    const val = try self.evalExpr(vd.init, env, env, old_env, null, &cur_pc, true);
                    try env.put(vd.name, val);
                    try self.var_types.put(vd.name, vd.ty);
                },
                .assign => |a| {
                    const val = try self.evalExpr(a.value, env, env, old_env, null, &cur_pc, true);
                    try env.put(a.name, val);
                },
                .field_assign => |fa| {
                    const val = try self.evalExpr(fa.value, env, env, old_env, null, &cur_pc, true);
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
                .index_assign => |ia| {
                    const idx_v = (try self.evalExpr(ia.idx, env, env, old_env, null, &cur_pc, true)).scalar;
                    const val_sym = try self.evalExpr(ia.value, env, env, old_env, null, &cur_pc, true);
                    if (env.get(ia.object)) |cur_obj| {
                        if (cur_obj == .slice) {
                            const s = cur_obj.slice;
                            const goal = try std.fmt.allocPrint(self.allocator, "(and (>= {s} 0) (< {s} {s}))", .{ idx_v, idx_v, s.len_smt });
                            try self.emitObligation(.bounds_check, "0 <= idx < slice.len", ia.span, cur_pc, goal);
                            const eff_idx = if (std.mem.eql(u8, s.offset_smt, "0"))
                                idx_v
                            else
                                try std.fmt.allocPrint(self.allocator, "(+ {s} {s})", .{ s.offset_smt, idx_v });
                            if (val_sym == .scalar) {
                                try env.put(ia.object, .{ .slice = .{
                                    .arr_smt = try std.fmt.allocPrint(self.allocator, "(store {s} {s} {s})", .{ s.arr_smt, eff_idx, val_sym.scalar }),
                                    .offset_smt = s.offset_smt,
                                    .len_smt = s.len_smt,
                                    .elem_min = s.elem_min,
                                    .elem_max = s.elem_max,
                                    .elem_is_bv = s.elem_is_bv,
                                } });
                            } else if (s.col_vals) |cv| {
                                const updated_col = try self.storeArenaVal(cv.*, eff_idx, val_sym);
                                const col_ptr = try self.allocator.create(SymArenaVals);
                                col_ptr.* = updated_col;
                                try env.put(ia.object, .{ .slice = .{
                                    .arr_smt = s.arr_smt,
                                    .offset_smt = s.offset_smt,
                                    .len_smt = s.len_smt,
                                    .elem_min = s.elem_min,
                                    .elem_max = s.elem_max,
                                    .elem_is_bv = s.elem_is_bv,
                                    .col_vals = col_ptr,
                                } });
                            } else {
                                const havoc_arr = try self.freshName("arr_havoc");
                                if (!s.elem_is_bv) {
                                    try self.decls.append(try std.fmt.allocPrint(self.allocator, "(declare-const {s} (Array Int Int))", .{havoc_arr}));
                                }
                                try env.put(ia.object, .{ .slice = .{
                                    .arr_smt = havoc_arr,
                                    .offset_smt = s.offset_smt,
                                    .len_smt = s.len_smt,
                                    .elem_min = s.elem_min,
                                    .elem_max = s.elem_max,
                                    .elem_is_bv = s.elem_is_bv,
                                } });
                            }
                        }
                    }
                },
                .lvalue_assign => |la| {
                    const val = try self.evalExpr(la.value, env, env, old_env, null, &cur_pc, true);
                    if (env.get(la.target.root)) |cur_root| {
                        const updated = try self.updateSymValAt(cur_root, la.target.steps, val, env, old_env, &cur_pc, true);
                        try env.put(la.target.root, updated);
                    }
                },
                .break_stmt => {
                    if (self.loop_frames_init and self.loop_frames.items.len > 0) {
                        const frame = &self.loop_frames.items[self.loop_frames.items.len - 1];
                        const env_copy = try cloneEnv(self.allocator, env);
                        try frame.breaks.append(.{ .env = env_copy, .pc_smt = cur_pc });
                    }
                    return .{ .alive = false, .pc_smt = "false" };
                },
                .continue_stmt => {
                    if (self.loop_frames_init and self.loop_frames.items.len > 0) {
                        const frame = &self.loop_frames.items[self.loop_frames.items.len - 1];
                        for (frame.invariants) |inv| {
                            var inv_pc = cur_pc;
                            const inv_next = (try self.evalExpr(inv.expr, env, null, old_env, null, &inv_pc, false)).scalar;
                            try self.emitObligation(.loop_invariant_inductive, inv.raw_text, inv.span, cur_pc, inv_next);
                        }
                    }
                    return .{ .alive = false, .pc_smt = "false" };
                },
                .arena_assert_alive => |aa| {
                    const a_sym = try self.evalExpr(aa.arena, env, env, old_env, null, &cur_pc, true);
                    const h_sym = try self.evalExpr(aa.handle, env, env, old_env, null, &cur_pc, true);
                    if (a_sym == .arena_val and h_sym == .handle_val) {
                        const goal = try self.arenaIsAliveExpr(a_sym.arena_val.alive_smt, a_sym.arena_val.gen_smt, h_sym.handle_val.idx_smt, h_sym.handle_val.gen_smt);
                        try self.emitObligation(.stale_handle, "arena.isAlive(handle)", aa.span, cur_pc, goal);
                    }
                },
                .assert_stmt => |ac| {
                    if (ac.prover_hint == .bv) {
                        var bv_vars = std.StringHashMap(u16).init(self.allocator);
                        try collectBvExprVars(ac.expr, &bv_vars);
                        var bv_env = EnvMap.init(self.allocator);
                        var qbuf = std.ArrayList(u8).init(self.allocator);
                        const qw = qbuf.writer();
                        try qw.print("(set-option :rlimit {d})\n(set-option :smt.random_seed 0)\n(set-logic QF_BV)\n", .{self.rlimit});
                        var it = bv_vars.iterator();
                        while (it.next()) |ent| {
                            const vn = ent.key_ptr.*;
                            const bits = ent.value_ptr.*;
                            try qw.print("(declare-const {s} (_ BitVec {d}))\n", .{ vn, bits });
                            try bv_env.put(vn, .{ .scalar = vn });
                        }
                        var ac_pc: []const u8 = "true";
                        const goal = (try self.evalExpr(ac.expr, &bv_env, null, &bv_env, null, &ac_pc, false)).scalar;
                        try qw.print("(assert (not {s}))\n(check-sat)\n(get-model)\n", .{goal});
                        try self.obligations.append(.{
                            .fn_name = self.func.contract.name,
                            .kind = .assert_check,
                            .error_code = ObligationKind.assert_check.errorCode(),
                            .clause_text = ac.raw_text,
                            .span = ac.span,
                            .smt2_query = try qbuf.toOwnedSlice(),
                        });
                    } else {
                        var ac_pc = cur_pc;
                        const goal = (try self.evalExpr(ac.expr, env, null, old_env, null, &ac_pc, false)).scalar;
                        try self.emitObligation(.assert_check, ac.raw_text, ac.span, cur_pc, goal);
                    }
                },
                .expr_stmt => |es| {
                    _ = try self.evalExpr(es, env, env, old_env, null, &cur_pc, true);
                },
                .return_stmt => |rs| {
                    const rv: ?SymVal = if (rs.value) |ve|
                        try self.evalExpr(ve, env, env, old_env, null, &cur_pc, true)
                    else
                        null;
                    if (rv) |retv| {
                        try self.checkStructInvariant(retv, self.func.contract.ret_ty, rs.span, cur_pc);
                    }
                    for (self.func.contract.params) |p| {
                        if (p.mode == .inout) {
                            if (env.get(p.name)) |pv| {
                                try self.checkStructInvariant(pv, p.ty, rs.span, cur_pc);
                            }
                        }
                    }
                    try self.returns.append(.{
                        .pc_smt = cur_pc,
                        .val = rv,
                        .final_env = try cloneEnv(self.allocator, env),
                    });
                    return .{ .alive = false, .pc_smt = cur_pc };
                },
                .if_stmt => |ifs| {
                    const cond_smt = (try self.evalExpr(ifs.cond, env, env, old_env, null, &cur_pc, true)).scalar;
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
                .match_stmt => |ms| {
                    const subj = try self.evalExpr(ms.subject, env, env, old_env, null, &cur_pc, true);
                    var covered: []const u8 = "false";
                    var alive_or: []const u8 = "false";
                    var merged_env: ?EnvMap = null;
                    for (ms.arms) |arm| {
                        const pat_match = try self.evalMatchPatternCond(subj, arm.pattern);
                        const arm_guard = try andPc(self.allocator, try notPc(self.allocator, covered), pat_match);
                        covered = try orPc(self.allocator, covered, pat_match);
                        var arm_pc = try andPc(self.allocator, cur_pc, arm_guard);
                        var arm_env = try cloneEnv(self.allocator, env);
                        switch (arm.pattern) {
                            .variant => |vp| {
                                if (vp.binding_name) |bn| {
                                    if (subj == .enum_val and vp.payload_idx != null and vp.payload_idx.? < subj.enum_val.payloads.len) {
                                        if (subj.enum_val.payloads[vp.payload_idx.?]) |pv| {
                                            try arm_env.put(bn, pv.*);
                                        }
                                    }
                                }
                            },
                            else => {},
                        }
                        var arm_alive = true;
                        if (arm.body_stmts.len > 0) {
                            const ao = try self.execBlock(arm.body_stmts, &arm_env, old_env, arm_pc);
                            arm_alive = ao.alive;
                            arm_pc = ao.pc_smt;
                        } else if (arm.body_expr) |be| {
                            _ = try self.evalExpr(be, &arm_env, &arm_env, old_env, null, &arm_pc, true);
                        }
                        if (!arm_alive) continue;
                        alive_or = try orPc(self.allocator, alive_or, arm_guard);
                        if (merged_env) |*prev_e| {
                            var keys = std.ArrayList([]const u8).init(self.allocator);
                            defer keys.deinit();
                            var it = env.keyIterator();
                            while (it.next()) |kp| try keys.append(kp.*);
                            for (keys.items) |k| {
                                const av = arm_env.get(k) orelse continue;
                                const pv = prev_e.get(k) orelse av;
                                try prev_e.put(k, try mergeSymValIte(self.allocator, arm_guard, av, pv));
                            }
                        } else {
                            merged_env = arm_env;
                        }
                    }
                    if (merged_env) |me_final| {
                        var keys = std.ArrayList([]const u8).init(self.allocator);
                        defer keys.deinit();
                        var it = env.keyIterator();
                        while (it.next()) |kp| try keys.append(kp.*);
                        for (keys.items) |k| {
                            if (me_final.get(k)) |nv| try env.put(k, nv);
                        }
                        if (!std.mem.eql(u8, alive_or, "true")) {
                            cur_pc = try andPc(self.allocator, cur_pc, alive_or);
                        }
                    } else {
                        return .{ .alive = false, .pc_smt = cur_pc };
                    }
                },
                .while_stmt => |ws| {
                    var mod_set = std.StringHashMap(void).init(self.allocator);
                    defer mod_set.deinit();
                    try collectAssignedVars(self.allocator, ws.body, &mod_set);

                    var modifies = std.ArrayList([]const u8).init(self.allocator);
                    defer modifies.deinit();
                    var mit = mod_set.keyIterator();
                    while (mit.next()) |kp| try modifies.append(kp.*);

                    for (ws.invariants) |inv| {
                        var inv_pc = cur_pc;
                        const inv_base = (try self.evalExpr(inv.expr, env, null, old_env, null, &inv_pc, false)).scalar;
                        try self.emitObligation(.loop_invariant_base, inv.raw_text, inv.span, cur_pc, inv_base);
                    }

                    var hdr_env = try cloneEnv(self.allocator, env);
                    for (modifies.items) |m_name| {
                        const m_ty = self.var_types.get(m_name) orelse VcType.unboundedInt();
                        const prefix = try std.fmt.allocPrint(self.allocator, "{s}__havoc", .{m_name});
                        const fresh_val = try self.freshSymVal(prefix, m_ty);
                        if (m_ty.sort == .arena_sort) {
                            if (env.get(m_name)) |pre_a| {
                                if (pre_a == .arena_val and fresh_val == .arena_val) {
                                    try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(>= {s} {s})", .{ fresh_val.arena_val.next_smt, pre_a.arena_val.next_smt }));
                                }
                            }
                        }
                        try hdr_env.put(m_name, fresh_val);
                    }

                    var inv_conj: []const u8 = "true";
                    for (ws.invariants) |inv| {
                        var inv_pc = cur_pc;
                        const inv_hdr = (try self.evalExpr(inv.expr, &hdr_env, null, old_env, null, &inv_pc, false)).scalar;
                        inv_conj = try andPc(self.allocator, inv_conj, inv_hdr);
                    }

                    var pc_inv = try andPc(self.allocator, cur_pc, inv_conj);
                    const cond_hdr = (try self.evalExpr(ws.cond, &hdr_env, &hdr_env, old_env, null, &pc_inv, true)).scalar;
                    const pc_body_entry = try andPc(self.allocator, pc_inv, cond_hdr);

                    const saved_assumps_len = self.assumptions.items.len;
                    const saved_sel_len = self.select_bound_keys.items.len;
                    const saved_gen_len = self.gen_bound_keys.items.len;
                    if (!self.loop_frames_init) {
                        self.loop_frames = std.ArrayList(LoopExitFrame).init(self.allocator);
                        self.loop_frames_init = true;
                    }
                    try self.loop_frames.append(.{
                        .invariants = ws.invariants,
                        .breaks = std.ArrayList(LoopBreakState).init(self.allocator),
                    });
                    var body_env = try cloneEnv(self.allocator, &hdr_env);
                    const body_out = try self.execBlock(ws.body, &body_env, old_env, pc_body_entry);
                    const popped_frame = self.loop_frames.pop();
                    if (body_out.alive) {
                        for (ws.invariants) |inv| {
                            var inv_pc = body_out.pc_smt;
                            const inv_next = (try self.evalExpr(inv.expr, &body_env, null, old_env, null, &inv_pc, false)).scalar;
                            try self.emitObligation(.loop_invariant_inductive, inv.raw_text, inv.span, body_out.pc_smt, inv_next);
                        }
                    }
                    self.assumptions.shrinkRetainingCapacity(saved_assumps_len);
                    for (self.select_bound_keys.items[saved_sel_len..]) |k| _ = self.emitted_select_bounds.remove(k);
                    self.select_bound_keys.shrinkRetainingCapacity(saved_sel_len);
                    for (self.gen_bound_keys.items[saved_gen_len..]) |k| _ = self.emitted_gen_bounds.remove(k);
                    self.gen_bound_keys.shrinkRetainingCapacity(saved_gen_len);

                    var exit_env = hdr_env;
                    var exit_pc = try andPc(self.allocator, cur_pc, try std.fmt.allocPrint(self.allocator, "(and {s} (not {s}))", .{ inv_conj, cond_hdr }));
                    for (popped_frame.breaks.items) |br| {
                        var b_env = br.env;
                        exit_env = try mergeEnvIte(self.allocator, br.pc_smt, &b_env, &exit_env);
                        exit_pc = try std.fmt.allocPrint(self.allocator, "(or {s} {s})", .{ exit_pc, br.pc_smt });
                    }
                    env.* = exit_env;
                    if (popped_frame.breaks.items.len == 0) {
                        const post_loop_fact = try std.fmt.allocPrint(self.allocator, "(and {s} (not {s}))", .{ inv_conj, cond_hdr });
                        if (std.mem.eql(u8, cur_pc, "true")) {
                            try self.assumptions.append(post_loop_fact);
                        } else {
                            try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(=> {s} {s})", .{ cur_pc, post_loop_fact }));
                        }
                    } else {
                        cur_pc = exit_pc;
                    }
                },
            }
        }
        return .{ .alive = true, .pc_smt = cur_pc };
    }

    fn findStructInvariant(self: *const VcGenerator, struct_name: []const u8) ?VcStructInvariant {
        for (self.func.struct_invariants) |si| {
            if (std.mem.eql(u8, si.name, struct_name)) return si;
        }
        return null;
    }

    fn assumeStructInvariant(self: *VcGenerator, sym: SymVal, ty: VcType, pc_smt: []const u8) anyerror!void {
        if (ty.sort != .struct_sort or sym != .struct_val) return;
        const si = self.findStructInvariant(ty.sort.struct_sort.name) orelse return;
        var senv = EnvMap.init(self.allocator);
        try senv.put("self", sym);
        var dummy_pc = pc_smt;
        const inv_smt = (try self.evalExpr(si.expr, &senv, null, &senv, null, &dummy_pc, false)).scalar;
        if (std.mem.eql(u8, pc_smt, "true")) {
            try self.assumptions.append(inv_smt);
        } else {
            try self.assumptions.append(try std.fmt.allocPrint(self.allocator, "(=> {s} {s})", .{ pc_smt, inv_smt }));
        }
    }

    fn checkStructInvariant(self: *VcGenerator, sym: SymVal, ty: VcType, span: diag.Span, pc_smt: []const u8) anyerror!void {
        if (ty.sort != .struct_sort or sym != .struct_val) return;
        const si = self.findStructInvariant(ty.sort.struct_sort.name) orelse return;
        var senv = EnvMap.init(self.allocator);
        try senv.put("self", sym);
        var dummy_pc = pc_smt;
        const inv_smt = (try self.evalExpr(si.expr, &senv, null, &senv, null, &dummy_pc, false)).scalar;
        try self.emitObligation(.struct_invariant, si.raw_text, if (span.start_line > 0) span else si.span, pc_smt, inv_smt);
    }

    pub fn generateVCs(self: *VcGenerator) ![]const ProofObligation {
        var env = EnvMap.init(self.allocator);
        var old_env = EnvMap.init(self.allocator);

        for (self.func.contract.params) |p| {
            const sym = try self.declareSymVal(p.name, p.ty);
            try env.put(p.name, sym);
            try old_env.put(p.name, sym);
            try self.var_types.put(p.name, p.ty);
            try self.assumeStructInvariant(sym, p.ty, "true");
        }

        for (self.func.entry_assumptions) |ea| {
            try self.assumptions.append(ea);
        }

        var dummy_pc: []const u8 = "true";
        for (self.func.contract.requires) |req| {
            const req_smt = (try self.evalExpr(req.expr, &old_env, null, &old_env, null, &dummy_pc, false)).scalar;
            try self.assumptions.append(req_smt);
        }

        const out = try self.execBlock(self.func.body, &env, &old_env, "true");
        if (out.alive) {
            for (self.func.contract.params) |p| {
                if (p.mode == .inout) {
                    if (env.get(p.name)) |pv| {
                        try self.checkStructInvariant(pv, p.ty, .{}, out.pc_smt);
                    }
                }
            }
            try self.returns.append(.{
                .pc_smt = out.pc_smt,
                .val = null,
                .final_env = try cloneEnv(self.allocator, &env),
            });
        }

        for (self.func.contract.ensures) |ens| {
            for (self.returns.items) |rp| {
                var epc = rp.pc_smt;
                const ens_smt = (try self.evalExpr(ens.expr, &rp.final_env, null, &old_env, rp.val, &epc, false)).scalar;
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

fn exprMentionsResultOrInout(expr: *const VcExpr, inout_names: *const std.StringHashMap(void)) bool {
    return switch (expr.*) {
        .result_ref => true,
        .var_ref => |vr| inout_names.contains(vr.name),
        .binary => |b| exprMentionsResultOrInout(b.left, inout_names) or exprMentionsResultOrInout(b.right, inout_names),
        .unary => |u| exprMentionsResultOrInout(u.operand, inout_names),
        .field_access => |fa| exprMentionsResultOrInout(fa.object, inout_names),
        .index_access => |ia| exprMentionsResultOrInout(ia.slice, inout_names) or exprMentionsResultOrInout(ia.idx, inout_names),
        .subslice => |ss| exprMentionsResultOrInout(ss.slice, inout_names) or exprMentionsResultOrInout(ss.start, inout_names) or exprMentionsResultOrInout(ss.end, inout_names),
        .call => |c| blk: {
            for (c.args) |a| {
                if (exprMentionsResultOrInout(a, inout_names)) break :blk true;
            }
            break :blk false;
        },
        .old_ref => |o| exprMentionsResultOrInout(o, inout_names),
        .bv_cast => |bc| exprMentionsResultOrInout(bc.operand, inout_names),
        .bit_builtin => |bb| exprMentionsResultOrInout(bb.operand, inout_names),
        .bitfield_check => |bc| exprMentionsResultOrInout(bc.operand, inout_names),
        else => false,
    };
}

/// Checks satisfiability of `requires ∧ struct_invariants ∧ entry_assumptions` using
/// `:produce-unsat-cores true` and `:named req_i` labels (Spec 13 §2.1, T31.2).
/// Returns non-empty conflict chain if the preconditions are contradictory (vacuous spec).
fn checkPreconditionVacuity(
    allocator: std.mem.Allocator,
    func: *const VcFn,
    callees: *const std.StringHashMap(VcContract),
    z3_sess: *z3_pipe.Z3Session,
) ![]const diag.ConflictNode {
    if (func.contract.requires.len == 0) return &.{};
    var gen = VcGenerator.init(allocator, func, callees, 500);
    var old_env = EnvMap.init(allocator);
    for (func.contract.params) |p| {
        const sym = try gen.declareSymVal(p.name, p.ty);
        try old_env.put(p.name, sym);
        try gen.var_types.put(p.name, p.ty);
        try gen.assumeStructInvariant(sym, p.ty, "true");
    }
    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.writeAll("(set-option :produce-unsat-cores true)\n(set-option :rlimit 500000)\n(set-option :smt.random_seed 0)\n(set-logic ALL)\n");
    for (gen.decls.items) |dl| {
        try w.print("{s}\n", .{dl});
    }
    for (gen.assumptions.items) |ea| {
        try w.print("(assert {s})\n", .{ea});
    }
    for (func.entry_assumptions) |ea| {
        try w.print("(assert {s})\n", .{ea});
    }
    var dummy_pc: []const u8 = "true";
    for (func.contract.requires, 0..) |req, i| {
        const req_smt = (gen.evalExpr(req.expr, &old_env, null, &old_env, null, &dummy_pc, false) catch continue).scalar;
        try w.print("(assert (! {s} :named req_{d}))\n", .{ req_smt, i });
    }
    try w.writeAll("(check-sat)\n(get-unsat-core)\n");
    const q = try buf.toOwnedSlice();
    const out = z3_sess.runQuery(q) catch return &.{};
    const nl = std.mem.indexOfScalar(u8, out, '\n') orelse out.len;
    const status = std.mem.trim(u8, out[0..nl], " \r\t");
    if (!std.mem.eql(u8, status, "unsat")) return &.{};

    const core_slice = if (nl < out.len) out[nl + 1 ..] else "";
    var chain = std.ArrayList(diag.ConflictNode).init(allocator);
    for (func.contract.requires, 0..) |req, i| {
        const label = try std.fmt.allocPrint(allocator, "req_{d}", .{i});
        if (std.mem.indexOf(u8, core_slice, label) != null) {
            try chain.append(.{
                .decl_id = func.contract.name,
                .reason = req.raw_text,
                .span = req.span,
            });
        }
    }
    if (chain.items.len == 0) {
        for (func.contract.requires) |req| {
            try chain.append(.{
                .decl_id = func.contract.name,
                .reason = req.raw_text,
                .span = req.span,
            });
        }
    }
    return try chain.toOwnedSlice();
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
    var proved_sites_list = std.ArrayList(ProvedSite).init(allocator);
    var z3_sess = z3_pipe.Z3Session.init(allocator);
    defer z3_sess.deinit();
    var vc_cache = z3_pipe.VcCache.init(allocator, global_use_vc_cache);

    // T31.2: Named-assertion unsat-core vacuity gate on entry preconditions
    if (func.contract.requires.len >= 2) {
        const empty_chain: []const diag.ConflictNode = &.{};
        const vchain = checkPreconditionVacuity(allocator, func, callees, &z3_sess) catch empty_chain;
        if (vchain.len > 0) {
            res.obligations += 1;
            res.refuted += 1;
            res.vacuous += 1;
            const first_sp = vchain[0].span;
            try refuted_list.append(.{
                .error_code = "E_SMT_VACUOUS_SPEC",
                .clause_text = "contradictory preconditions (unsat core)",
                .span = first_sp,
                .counterexample_raw = "",
                .counterexample_json = "null",
                .triage = .{
                    .verdict = "true_bug",
                    .action_hint = "inspect_callee_spec",
                    .bmc_depth = 0,
                    .bmc_status = "unsat",
                    .unconstrained_modifies = &.{},
                    .blamed_clause_span = first_sp,
                },
                .conflict_chain = vchain,
            });
            res.first_failed_code = "E_SMT_VACUOUS_SPEC";
            res.first_failed_clause = "contradictory preconditions";
            res.first_failed_span = first_sp;
            res.refuted_items = try refuted_list.toOwnedSlice();
            return res;
        }
    }

    for (obligations) |ob| {
        const vc_hash = z3_pipe.VcCache.computeHash(allocator, "z3-4.8.12", global_rlimit, ob.smt2_query) catch "";
        const z3_out = if (vc_hash.len > 0) (vc_cache.get(vc_hash) orelse blk: {
            const fresh = z3_sess.runQuery(ob.smt2_query) catch (runZ3Query(allocator, ob.smt2_query) catch {
                res.unknown += 1;
                if (res.first_failed_code == null) res.first_failed_code = "E_SMT_TIMEOUT";
                continue;
            });
            vc_cache.put(vc_hash, fresh);
            break :blk fresh;
        }) else (z3_sess.runQuery(ob.smt2_query) catch {
            res.unknown += 1;
            if (res.first_failed_code == null) res.first_failed_code = "E_SMT_TIMEOUT";
            continue;
        });
        const nl = std.mem.indexOfScalar(u8, z3_out, '\n') orelse z3_out.len;
        const status = std.mem.trim(u8, z3_out[0..nl], " \r\t");
        if (std.mem.eql(u8, status, "unsat")) {
            res.proved += 1;
            if (ob.kind == .bounds_check) res.proven_bounds += 1;
            const psk: ?ProvedSiteKind = switch (ob.kind) {
                .bounds_check => .bounds_check,
                .arith_overflow => .arith_overflow,
                .div_by_zero => .div_by_zero,
                else => null,
            };
            if (psk) |k| {
                try proved_sites_list.append(.{
                    .module_id = "",
                    .fn_name = func.contract.name,
                    .file = ob.span.file,
                    .byte_start = @intCast(ob.span.byte_start),
                    .kind = k,
                });
            }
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
            const tr_opt: ?diag.TriageInfo = if (triage.triageRefutedObligation(allocator, func, callees, ob, model_slice, &z3_sess)) |tr| .{
                .verdict = tr.verdict,
                .action_hint = tr.action_hint,
                .bmc_depth = tr.bmc_depth,
                .bmc_status = tr.bmc_status,
                .unconstrained_modifies = tr.unconstrained_modifies,
                .blamed_clause_span = tr.blamed_clause_span,
            } else |_| null;
            try refuted_list.append(.{
                .error_code = ob.error_code,
                .clause_text = ob.clause_text,
                .span = ob.span,
                .counterexample_raw = z3_out,
                .counterexample_json = ce_json,
                .triage = tr_opt,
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
    res.proved_sites = try proved_sites_list.toOwnedSlice();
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
    try std.testing.expect(r_ok.proved >= 3);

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
    try std.testing.expectEqual(@as(usize, 2), r_s.proved);
    try std.testing.expectEqual(@as(usize, 0), r_s.refuted);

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

test "M21 T21.1: quantifier-free typed slice bounds (u8 exact, u64 not capped at i64::MAX, subslice offset)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "qf_slice.jig" };
    var callees = std.StringHashMap(VcContract).init(a);

    const u8_ty = VcType.u8Type();
    const u64_ty = VcType.u64Type();
    const i64_ty = VcType.i64Type();
    const s_u8 = VcType.sliceOf(u8_ty);
    const s_u64 = VcType.sliceOf(u64_ty);
    const zero = try mkExpr(a, .{ .int_lit = .{ .value = 0, .ty = i64_ty } });
    const one = try mkExpr(a, .{ .int_lit = .{ .value = 1, .ty = i64_ty } });
    const two = try mkExpr(a, .{ .int_lit = .{ .value = 2, .ty = i64_ty } });
    const v255 = try mkExpr(a, .{ .int_lit = .{ .value = 255, .ty = i64_ty } });
    const max_i64 = try mkExpr(a, .{ .int_lit = .{ .value = std.math.maxInt(i64), .ty = u64_ty } });

    // 1. []u8 subslice s[1..2][0] MUST prove 0 <= result <= 255 with zero quantifiers in SMT2.
    const ref_u8 = try mkExpr(a, .{ .var_ref = .{ .name = "s", .ty = s_u8 } });
    const sub_e = try mkExpr(a, .{ .subslice = .{ .slice = ref_u8, .start = one, .end = two, .span = sp } });
    const rd_e = try mkExpr(a, .{ .slice_index = .{ .slice = sub_e, .idx = zero, .elem_ty = u8_ty, .span = sp } });
    const res_u8 = try mkExpr(a, .{ .result_ref = u8_ty });
    const fn_u8 = VcFn{
        .contract = .{
            .name = "read_u8_sub",
            .params = &.{.{ .name = "s", .ty = s_u8 }},
            .ret_ty = u8_ty,
            .requires = &.{.{
                .raw_text = "s.len >= 2",
                .expr = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = try mkExpr(a, .{ .slice_len = ref_u8 }), .right = two, .ty = VcType.boolType(), .span = sp } }),
                .span = sp,
            }},
            .ensures = &.{.{
                .raw_text = "result >= 0 && result <= 255",
                .expr = try mkExpr(a, .{ .binary = .{
                    .op = .and_op,
                    .left = try mkExpr(a, .{ .binary = .{ .op = .ge, .left = res_u8, .right = zero, .ty = VcType.boolType(), .span = sp } }),
                    .right = try mkExpr(a, .{ .binary = .{ .op = .le, .left = res_u8, .right = v255, .ty = VcType.boolType(), .span = sp } }),
                    .ty = VcType.boolType(),
                    .span = sp,
                } }),
                .span = sp,
            }},
        },
        .body = &.{.{ .return_stmt = .{ .value = rd_e, .span = sp } }},
    };
    var gen = VcGenerator.init(a, &fn_u8, &callees, 2000);
    const obs = try gen.generateVCs();
    for (obs) |ob| {
        try std.testing.expect(std.mem.indexOf(u8, ob.smt2_query, "for" ++ "all") == null);
    }
    const r_u8 = try verifyFnWithZ3(a, &fn_u8, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 0), r_u8.refuted);
    try std.testing.expectEqual(@as(usize, 3), r_u8.proved);

    // 2. []u64 element <= i64::MAX MUST be refuted (high bit possible!).
    const ref_u64 = try mkExpr(a, .{ .var_ref = .{ .name = "s", .ty = s_u64 } });
    const rd_64 = try mkExpr(a, .{ .slice_index = .{ .slice = ref_u64, .idx = zero, .elem_ty = u64_ty, .span = sp } });
    const res_u64 = try mkExpr(a, .{ .result_ref = u64_ty });
    const fn_u64 = VcFn{
        .contract = .{
            .name = "bad_u64_cap",
            .params = &.{.{ .name = "s", .ty = s_u64 }},
            .ret_ty = u64_ty,
            .requires = &.{.{
                .raw_text = "s.len > 0",
                .expr = try mkExpr(a, .{ .binary = .{ .op = .gt, .left = try mkExpr(a, .{ .slice_len = ref_u64 }), .right = zero, .ty = VcType.boolType(), .span = sp } }),
                .span = sp,
            }},
            .ensures = &.{.{
                .raw_text = "result <= 9223372036854775807",
                .expr = try mkExpr(a, .{ .binary = .{ .op = .le, .left = res_u64, .right = max_i64, .ty = VcType.boolType(), .span = sp } }),
                .span = sp,
            }},
        },
        .body = &.{.{ .return_stmt = .{ .value = rd_64, .span = sp } }},
    };
    const r_u64 = try verifyFnWithZ3(a, &fn_u64, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), r_u64.refuted);
    try std.testing.expectEqualStrings("E_SMT_POSTCONDITION_FAILED", r_u64.first_failed_code.?);
}

test "M22 T22.1-T22.3: optional null deref, try error propagation, and columnar Arena(Vertex) stale handle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sp = diag.Span{ .file = "alg_arena.jig" };
    var callees = std.StringHashMap(VcContract).init(a);

    const i64_ty = VcType.i64Type();
    const opt_i64 = VcType.optionalOf(&i64_ty);
    const x_opt = try mkExpr(a, .{ .var_ref = .{ .name = "x", .ty = opt_i64 } });
    const zero = try mkExpr(a, .{ .int_lit = .{ .value = 0, .ty = i64_ty } });

    // Optional unguarded unwrap -> E_SMT_NULL_DEREF.
    const fn_null_bad = VcFn{
        .contract = .{ .name = "bad_unwrap", .params = &.{.{ .name = "x", .ty = opt_i64 }}, .ret_ty = i64_ty },
        .body = &.{.{ .return_stmt = .{ .value = try mkExpr(a, .{ .opt_unwrap = .{ .operand = x_opt, .span = sp } }), .span = sp } }},
    };
    const r_nb = try verifyFnWithZ3(a, &fn_null_bad, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), r_nb.refuted);
    try std.testing.expectEqualStrings("E_SMT_NULL_DEREF", r_nb.first_failed_code.?);

    // Optional guarded unwrap -> proved.
    const fn_null_ok = VcFn{
        .contract = .{
            .name = "ok_unwrap",
            .params = &.{.{ .name = "x", .ty = opt_i64 }},
            .ret_ty = i64_ty,
            .requires = &.{.{
                .raw_text = "x != null",
                .expr = try mkExpr(a, .{ .binary = .{ .op = .ne, .left = x_opt, .right = try mkExpr(a, .{ .null_lit = opt_i64 }), .ty = VcType.boolType(), .span = sp } }),
                .span = sp,
            }},
        },
        .body = &.{.{ .return_stmt = .{ .value = try mkExpr(a, .{ .opt_unwrap = .{ .operand = x_opt, .span = sp } }), .span = sp } }},
    };
    const r_no = try verifyFnWithZ3(a, &fn_null_ok, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), r_no.proved);
    try std.testing.expectEqual(@as(usize, 0), r_no.refuted);

    // Columnar Arena(Vertex): init -> try alloc -> remove -> try alloc -> assertAlive(stale) -> E_SMT_STALE_HANDLE.
    const v_fields = [_]StructFieldSort{
        .{ .name = "id", .ty = i64_ty },
        .{ .name = "weight", .ty = i64_ty },
    };
    const vertex_ty = VcType.structType("Vertex", &v_fields);
    const arena_ty = VcType.arenaOf(&vertex_ty);
    const handle_ty = VcType.handleOf("Vertex");
    const err_h_ty = VcType.errUnionOf(&handle_ty, &.{"OutOfMemory"});
    const err_v_ty = VcType.errUnionOf(&i64_ty, &.{"OutOfMemory"});
    const g_ref = try mkExpr(a, .{ .var_ref = .{ .name = "g", .ty = arena_ty } });
    const h1_ref = try mkExpr(a, .{ .var_ref = .{ .name = "h1", .ty = handle_ty } });
    const h2_ref = try mkExpr(a, .{ .var_ref = .{ .name = "h2", .ty = handle_ty } });
    const v1_lit = try mkExpr(a, .{ .struct_lit = .{ .ty = vertex_ty, .fields = &.{
        .{ .name = "id", .value = try mkExpr(a, .{ .int_lit = .{ .value = 1, .ty = i64_ty } }) },
        .{ .name = "weight", .value = try mkExpr(a, .{ .int_lit = .{ .value = 10, .ty = i64_ty } }) },
    } } });
    const v2_lit = try mkExpr(a, .{ .struct_lit = .{ .ty = vertex_ty, .fields = &.{
        .{ .name = "id", .value = try mkExpr(a, .{ .int_lit = .{ .value = 2, .ty = i64_ty } }) },
        .{ .name = "weight", .value = try mkExpr(a, .{ .int_lit = .{ .value = 20, .ty = i64_ty } }) },
    } } });

    const alloc1 = try mkExpr(a, .{ .arena_alloc = .{ .arena_var = "g", .value = v1_lit, .wrap_err_union = true, .span = sp } });
    const alloc2 = try mkExpr(a, .{ .arena_alloc = .{ .arena_var = "g", .value = v2_lit, .wrap_err_union = true, .span = sp } });
    _ = err_h_ty;
    const fn_arena_stale = VcFn{
        .contract = .{ .name = "arena_stale", .params = &.{}, .ret_ty = err_v_ty },
        .body = &.{
            .{ .var_decl = .{ .name = "g", .ty = arena_ty, .init = try mkExpr(a, .{ .arena_init = arena_ty }), .is_mutable = true, .span = sp } },
            .{ .var_decl = .{ .name = "h1", .ty = handle_ty, .init = try mkExpr(a, .{ .try_expr = .{ .operand = alloc1, .ret_err_union_ty = err_v_ty, .span = sp } }), .span = sp } },
            .{ .expr_stmt = try mkExpr(a, .{ .arena_remove = .{ .arena_var = "g", .handle = h1_ref, .span = sp } }) },
            .{ .var_decl = .{ .name = "h2", .ty = handle_ty, .init = try mkExpr(a, .{ .try_expr = .{ .operand = alloc2, .ret_err_union_ty = err_v_ty, .span = sp } }), .span = sp } },
            .{ .arena_assert_alive = .{ .arena = g_ref, .handle = h2_ref, .span = sp } },
            .{ .arena_assert_alive = .{ .arena = g_ref, .handle = h1_ref, .span = sp } },
            .{ .return_stmt = .{ .value = try mkExpr(a, .{ .err_ok = .{ .value = zero, .err_union_ty = err_v_ty } }), .span = sp } },
        },
    };
    const r_as = try verifyFnWithZ3(a, &fn_arena_stale, &callees, 2000);
    try std.testing.expectEqual(@as(usize, 1), r_as.proved); // h2 is proved alive!
    try std.testing.expectEqual(@as(usize, 1), r_as.refuted); // h1 is refuted as stale!
    try std.testing.expectEqualStrings("E_SMT_STALE_HANDLE", r_as.first_failed_code.?);
}

// =========================================================================
// M14 T14.2: Standalone SMT Ghost Heap Helpers (backward compatible API)
// =========================================================================

pub const ArenaGhostState = struct {
    alive: []const u8,
    gen: []const u8,
    vals: []const u8,
    next: []const u8,
    len: []const u8,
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
    const r3 = try emitArenaAlloc(a, "a", 3, "Int", s2, r1.handle.idx, "99", w);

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

test "T30.4: pruneCoi drops unrelated declarations and assumptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const decls = [_][]const u8{
        "(declare-const x Int)",
        "(declare-const y Int)",
        "(declare-const unrelated Int)",
    };
    const assumps = [_][]const u8{
        "(= y (+ x 1))",
        "(> unrelated 999)",
    };
    const pruned = try pruneCoi(a, &decls, &assumps, "true", "(> y 0)");
    try std.testing.expectEqual(@as(usize, 2), pruned.decls.len);
    try std.testing.expectEqual(@as(usize, 1), pruned.assumptions.len);
    try std.testing.expectEqualStrings("(= y (+ x 1))", pruned.assumptions[0]);
}

test "vcgen SymVal.vec push then pop preserves pushed element and length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const sp = diag.Span{ .file = "vec_test.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1, .byte_start = 0, .byte_end = 1 };

    const elem_ty = try alloc.create(VcType);
    elem_ty.* = VcType.intBounded(std.math.minInt(i64), std.math.maxInt(i64));
    const vec_ty = VcType.vecOf(elem_ty);

    const e_x = try alloc.create(VcExpr);
    e_x.* = .{ .var_ref = .{ .name = "x", .ty = elem_ty.* } };
    const e_push = try alloc.create(VcExpr);
    e_push.* = .{ .vec_push = .{ .vec_var = "v", .item = e_x, .span = sp } };
    const e_pop = try alloc.create(VcExpr);
    e_pop.* = .{ .vec_pop = .{ .vec_var = "v", .span = sp } };
    const e_r = try alloc.create(VcExpr);
    e_r.* = .{ .var_ref = .{ .name = "r", .ty = VcType.optionalOf(elem_ty) } };
    const e_is_some = try alloc.create(VcExpr);
    e_is_some.* = .{ .opt_is_some = e_r };
    const e_unwrap = try alloc.create(VcExpr);
    e_unwrap.* = .{ .opt_unwrap = .{ .operand = e_r, .span = sp } };

    // Postcondition: result == x && v.len == old(v.len)
    const e_res = try alloc.create(VcExpr);
    e_res.* = .{ .result_ref = elem_ty.* };
    const e_post_eq = try alloc.create(VcExpr);
    e_post_eq.* = .{ .binary = .{ .op = .eq, .left = e_res, .right = e_x, .ty = VcType.boolType(), .span = sp } };

    const e_v = try alloc.create(VcExpr);
    e_v.* = .{ .var_ref = .{ .name = "v", .ty = vec_ty } };
    const e_v_len = try alloc.create(VcExpr);
    e_v_len.* = .{ .field_access = .{ .object = e_v, .field_name = "len", .field_ty = VcType.u64Type() } };
    const e_old_v_len = try alloc.create(VcExpr);
    e_old_v_len.* = .{ .old_ref = e_v_len };
    const e_len_eq = try alloc.create(VcExpr);
    e_len_eq.* = .{ .binary = .{ .op = .eq, .left = e_v_len, .right = e_old_v_len, .ty = VcType.boolType(), .span = sp } };

    const params = [_]VcParam{
        .{ .name = "v", .mode = .inout, .ty = vec_ty },
        .{ .name = "x", .mode = .in, .ty = elem_ty.* },
    };
    const body = [_]VcStmt{
        .{ .expr_stmt = e_push },
        .{ .var_decl = .{ .name = "r", .ty = VcType.optionalOf(elem_ty), .init = e_pop, .span = sp } },
        .{ .assert_stmt = .{ .expr = e_is_some, .raw_text = "is_some(r)", .span = sp } },
        .{ .return_stmt = .{ .value = e_unwrap, .span = sp } },
    };
    const ensures = [_]VcClause{
        .{ .expr = e_post_eq, .raw_text = "result == x", .span = sp },
        .{ .expr = e_len_eq, .raw_text = "v.len == old(v.len)", .span = sp },
    };
    const func = VcFn{
        .contract = .{
            .name = "vec_push_pop_roundtrip",
            .params = &params,
            .ret_ty = elem_ty.*,
            .ensures = &ensures,
        },
        .body = &body,
    };
    var contracts = std.StringHashMap(VcContract).init(alloc);
    const res = try verifyFnWithZ3(alloc, &func, &contracts, 5000);
    try std.testing.expectEqual(@as(usize, 0), res.refuted);
    try std.testing.expect(res.proved >= 3);
}

test "vcgen SymVal.vec refutes OOB vec_at(v, v.len)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const sp = diag.Span{ .file = "vec_oob.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1, .byte_start = 0, .byte_end = 1 };

    const elem_ty = try alloc.create(VcType);
    elem_ty.* = VcType.intBounded(std.math.minInt(i64), std.math.maxInt(i64));
    const vec_ty = VcType.vecOf(elem_ty);

    const e_v = try alloc.create(VcExpr);
    e_v.* = .{ .var_ref = .{ .name = "v", .ty = vec_ty } };
    const e_v_len = try alloc.create(VcExpr);
    e_v_len.* = .{ .field_access = .{ .object = e_v, .field_name = "len", .field_ty = VcType.u64Type() } };
    const e_at = try alloc.create(VcExpr);
    e_at.* = .{ .vec_at = .{ .vec_expr = e_v, .idx = e_v_len, .span = sp } };

    const params = [_]VcParam{
        .{ .name = "v", .mode = .in, .ty = vec_ty },
    };
    const body = [_]VcStmt{
        .{ .return_stmt = .{ .value = e_at, .span = sp } },
    };
    const func = VcFn{
        .contract = .{
            .name = "vec_at_oob",
            .params = &params,
            .ret_ty = elem_ty.*,
        },
        .body = &body,
    };
    var contracts = std.StringHashMap(VcContract).init(alloc);
    const res = try verifyFnWithZ3(alloc, &func, &contracts, 5000);
    try std.testing.expect(res.refuted >= 1);
    try std.testing.expectEqualStrings("E_SMT_BOUNDS_FAILED", res.refuted_items[0].error_code);
}
