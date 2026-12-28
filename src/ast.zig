const std = @import("std");
const diag = @import("diag.zig");

pub const ProverHint = enum { default, bv };

pub const PassMode = enum {
    value,
    in,
    inout,
    sink,

    pub fn asStr(self: PassMode) []const u8 {
        return switch (self) {
            .value => "value",
            .in => "in",
            .inout => "inout",
            .sink => "sink",
        };
    }
};

pub const PtrKind = enum {
    single,
    many,
    sentinel_zero,
};

pub const TypeKind = enum {
    primitive,
    slice,
    optional,
    error_union,
    named,
    arena,
    handle,
    array,
    raw_ptr,
    anyopaque,
};

pub const TypeExpr = struct {
    kind: TypeKind,
    name: []const u8,
    is_const: bool = false,
    ptr_kind: PtrKind = .single,
    inner: ?*TypeExpr = null,
    error_set_name: ?[]const u8 = null,
    array_len: ?usize = null,
    array_len_param: ?[]const u8 = null,
    type_args: []const *TypeExpr = &.{},
    const_args: []const u64 = &.{},
    span: diag.Span,

    pub fn isSlice(self: *const TypeExpr) bool {
        return self.kind == .slice;
    }

    pub fn formatCanonical(self: *const TypeExpr, buf: *std.ArrayList(u8)) !void {
        switch (self.kind) {
            .primitive, .named => try buf.appendSlice(self.name),
            .slice => {
                try buf.appendSlice("[]");
                if (self.is_const) try buf.appendSlice("const ");
                if (self.inner) |inn| try inn.formatCanonical(buf);
            },
            .optional => {
                try buf.append('?');
                if (self.inner) |inn| try inn.formatCanonical(buf);
            },
            .error_union => {
                if (self.error_set_name) |esn| try buf.appendSlice(esn);
                try buf.append('!');
                if (self.inner) |inn| try inn.formatCanonical(buf);
            },
            .array => {
                try buf.append('[');
                if (self.array_len) |n| {
                    var nbuf: [32]u8 = undefined;
                    const ns = try std.fmt.bufPrint(&nbuf, "{d}", .{n});
                    try buf.appendSlice(ns);
                }
                try buf.append(']');
                if (self.inner) |inn| try inn.formatCanonical(buf);
            },
            .arena => {
                try buf.appendSlice("Arena(");
                if (self.inner) |inn| try inn.formatCanonical(buf);
                try buf.append(')');
            },
            .handle => {
                try buf.appendSlice("Handle(");
                if (self.inner) |inn| try inn.formatCanonical(buf);
                try buf.append(')');
            },
            .anyopaque => try buf.appendSlice("anyopaque"),
            .raw_ptr => {
                switch (self.ptr_kind) {
                    .single => try buf.append('*'),
                    .many => try buf.appendSlice("[*]"),
                    .sentinel_zero => try buf.appendSlice("[*:0]"),
                }
                if (self.is_const) try buf.appendSlice("const ");
                if (self.inner) |inn| try inn.formatCanonical(buf);
            },
        }
    }

    pub fn eql(a: *const TypeExpr, b: *const TypeExpr) bool {
        if (a.kind != b.kind) return false;
        if (a.is_const != b.is_const) return false;
        switch (a.kind) {
            .primitive, .named => return std.mem.eql(u8, a.name, b.name),
            .slice, .optional, .arena, .handle => {
                if (a.inner == null or b.inner == null) return a.inner == b.inner;
                return TypeExpr.eql(a.inner.?, b.inner.?);
            },
            .error_union => {
                if ((a.error_set_name == null) != (b.error_set_name == null)) return false;
                if (a.error_set_name) |ae| {
                    if (!std.mem.eql(u8, ae, b.error_set_name.?)) return false;
                }
                if (a.inner == null or b.inner == null) return a.inner == b.inner;
                return TypeExpr.eql(a.inner.?, b.inner.?);
            },
            .array => {
                if (a.array_len != b.array_len) return false;
                if (a.inner == null or b.inner == null) return a.inner == b.inner;
                return TypeExpr.eql(a.inner.?, b.inner.?);
            },
            .anyopaque => return true,
            .raw_ptr => {
                if (a.ptr_kind != b.ptr_kind) return false;
                if (a.inner == null or b.inner == null) return a.inner == b.inner;
                return TypeExpr.eql(a.inner.?, b.inner.?);
            },
        }
    }
};

pub const Param = struct {
    mode: PassMode,
    name: []const u8,
    type_expr: *TypeExpr,
    span: diag.Span,
};

pub const ContractKind = enum {
    requires,
    ensures,
    invariant,
};

pub const ContractClause = struct {
    kind: ContractKind,
    expr: *Expr,
    raw_text: []const u8,
    span: diag.Span,
};

pub const LayoutKind = enum {
    normal,
    extern_c,
    extern_union,
    packed_bits,
};

pub const StructField = struct {
    name: []const u8,
    type_expr: *TypeExpr,
    align_val: ?u64 = null,
    span: diag.Span,
};

pub const BinOp = enum {
    or_op,
    and_op,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    add,
    sub,
    mul,
    div,
    mod,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    add_wrap,
    sub_wrap,
    mul_wrap,
};

pub const BitBuiltinKind = enum {
    byte_swap,
    clz,
    ctz,
    pop_count,
};

pub const UnOp = enum {
    neg,
    not,
    bit_not,
};

pub const FieldInit = struct {
    name: []const u8,
    value: *Expr,
};

pub const MatchPatternKind = enum {
    wildcard,
    bool_lit,
    int_lit,
    variant,
};

pub const MatchPattern = struct {
    kind: MatchPatternKind,
    bool_val: bool = false,
    int_val: i128 = 0,
    variant_name: []const u8 = "",
    binding_name: ?[]const u8 = null,
    span: diag.Span,
};

pub const MatchArm = struct {
    pattern: MatchPattern,
    body_expr: ?*Expr = null,
    body_stmts: []const *Stmt = &.{},
    span: diag.Span,
};

pub const Expr = union(enum) {
    int_lit: struct { raw: []const u8, value: i128, span: diag.Span },
    float_lit: struct { raw: []const u8, value: f64, span: diag.Span },
    string_lit: struct { raw: []const u8, span: diag.Span },
    bool_lit: struct { value: bool, span: diag.Span },
    null_lit: struct { span: diag.Span },
    ident: struct { name: []const u8, span: diag.Span },
    result_ref: struct { span: diag.Span },
    old_expr: struct { inner: *Expr, span: diag.Span },
    as_expr: struct { target: *TypeExpr, value: *Expr, span: diag.Span },
    unary: struct { op: UnOp, operand: *Expr, span: diag.Span },
    try_expr: struct { operand: *Expr, span: diag.Span },
    error_val: struct { name: []const u8, span: diag.Span },
    binary: struct { op: BinOp, left: *Expr, right: *Expr, span: diag.Span },
    call: struct { callee: []const u8, type_arg: ?[]const u8 = null, type_args: []const []const u8 = &.{}, args: []const *Expr, span: diag.Span },
    field: struct { object: *Expr, name: []const u8, span: diag.Span },
    index: struct { object: *Expr, idx: *Expr, span: diag.Span },
    slice_expr: struct { object: *Expr, start: *Expr, end: *Expr, span: diag.Span },
    struct_init: struct { type_name: []const u8, fields: []const FieldInit, span: diag.Span },
    match_expr: struct { subject: *Expr, arms: []const MatchArm, span: diag.Span },
    catch_expr: struct { operand: *Expr, err_binding: ?[]const u8 = null, fallback_expr: ?*Expr = null, fallback_stmts: []const *Stmt = &.{}, span: diag.Span },
    array_lit: struct { elems: []const *Expr, repeat_count: ?usize = null, span: diag.Span },
    variant_lit: struct { enum_name: ?[]const u8 = null, variant_name: []const u8, payload: ?*Expr = null, span: diag.Span },
    comptime_expr: struct { expr: ?*Expr = null, stmts: []const *Stmt = &.{}, span: diag.Span },
    cfg_expr: struct { key: []const u8, value: ?[]const u8 = null, span: diag.Span },
    bit_builtin: struct { kind: BitBuiltinKind, operand: *Expr, span: diag.Span },
    embed_file_expr: struct { path_raw: []const u8, bytes: ?[]const u8 = null, span: diag.Span },
    addr_of: struct { operand: *Expr, span: diag.Span },
    deref: struct { operand: *Expr, span: diag.Span },
    ptr_cast: struct { target: *TypeExpr, value: *Expr, span: diag.Span },
    int_from_ptr: struct { value: *Expr, span: diag.Span },
    ptr_from_int: struct { target: *TypeExpr, value: *Expr, span: diag.Span },
    slice_from_raw_parts: struct { ptr: *Expr, len: *Expr, span: diag.Span },
    size_of_expr: struct { target: *TypeExpr, span: diag.Span },
    align_of_expr: struct { target: *TypeExpr, span: diag.Span },
    offset_of_expr: struct { target: *TypeExpr, field_name: []const u8, span: diag.Span },
    volatile_load: struct { ptr: *Expr, span: diag.Span },
    volatile_store: struct { ptr: *Expr, value: *Expr, span: diag.Span },
    bit_cast: struct { target: *TypeExpr, value: *Expr, span: diag.Span },
    atomic_load: struct { ptr: *Expr, order: *Expr, span: diag.Span },
    atomic_store: struct { ptr: *Expr, value: *Expr, order: *Expr, span: diag.Span },
    atomic_cas: struct { ptr: *Expr, expected: *Expr, desired: *Expr, ok_order: *Expr, fail_order: *Expr, span: diag.Span },
    atomic_rmw: struct { ptr: *Expr, op: *Expr, value: *Expr, order: *Expr, span: diag.Span },
    fn_addr: struct { fn_name: []const u8, span: diag.Span },

    pub fn span(self: *const Expr) diag.Span {
        return switch (self.*) {
            .int_lit => |v| v.span,
            .float_lit => |v| v.span,
            .string_lit => |v| v.span,
            .bool_lit => |v| v.span,
            .null_lit => |v| v.span,
            .ident => |v| v.span,
            .result_ref => |v| v.span,
            .old_expr => |v| v.span,
            .as_expr => |v| v.span,
            .unary => |v| v.span,
            .try_expr => |v| v.span,
            .error_val => |v| v.span,
            .binary => |v| v.span,
            .call => |v| v.span,
            .field => |v| v.span,
            .index => |v| v.span,
            .slice_expr => |v| v.span,
            .struct_init => |v| v.span,
            .match_expr => |v| v.span,
            .catch_expr => |v| v.span,
            .array_lit => |v| v.span,
            .variant_lit => |v| v.span,
            .comptime_expr => |v| v.span,
            .cfg_expr => |v| v.span,
            .bit_builtin => |v| v.span,
            .embed_file_expr => |v| v.span,
            .addr_of => |v| v.span,
            .deref => |v| v.span,
            .ptr_cast => |v| v.span,
            .int_from_ptr => |v| v.span,
            .ptr_from_int => |v| v.span,
            .slice_from_raw_parts => |v| v.span,
            .size_of_expr => |v| v.span,
            .align_of_expr => |v| v.span,
            .offset_of_expr => |v| v.span,
            .volatile_load => |v| v.span,
            .volatile_store => |v| v.span,
            .bit_cast => |v| v.span,
            .atomic_load => |v| v.span,
            .atomic_store => |v| v.span,
            .atomic_cas => |v| v.span,
            .atomic_rmw => |v| v.span,
            .fn_addr => |v| v.span,
        };
    }
};

pub const AssignOp = enum {
    assign,
    add_assign,
    sub_assign,
    mul_assign,
    div_assign,
};

pub const Stmt = union(enum) {
    let_stmt: struct { name: []const u8, type_expr: ?*TypeExpr, value: *Expr, align_val: ?u64 = null, span: diag.Span },
    var_stmt: struct { name: []const u8, type_expr: ?*TypeExpr, value: *Expr, align_val: ?u64 = null, span: diag.Span },
    assign_stmt: struct { target: *Expr, op: AssignOp, value: *Expr, span: diag.Span },
    if_stmt: struct { cond: *Expr, then_block: []const *Stmt, else_block: []const *Stmt, span: diag.Span },
    while_stmt: struct { cond: *Expr, invariants: []const ContractClause, body: []const *Stmt, span: diag.Span },
    return_stmt: struct { value: ?*Expr, span: diag.Span },
    break_stmt: struct { span: diag.Span },
    continue_stmt: struct { span: diag.Span },
    unsafe_block: struct { body: []const *Stmt, span: diag.Span },
    assert_stmt: struct { cond: *Expr, prover_hint: ProverHint = .default, span: diag.Span },
    expr_stmt: struct { expr: *Expr, span: diag.Span },
    match_stmt: struct { subject: *Expr, arms: []const MatchArm, span: diag.Span },
    block_stmt: struct { stmts: []const *Stmt, span: diag.Span },
    yield_stmt: struct { value: *Expr, span: diag.Span },
    with_stmt: struct { is_inout: bool, binding: []const u8, call: *Expr, body: []const *Stmt, span: diag.Span },
    defer_stmt: struct { body: []const *Stmt, span: diag.Span },
    errdefer_stmt: struct { body: []const *Stmt, span: diag.Span },
    asm_stmt: struct {
        is_volatile: bool,
        template: []const u8,
        outputs: []const u8,
        inputs: []const u8,
        clobbers: []const u8,
        span: diag.Span,
    },
};

pub const GenericParam = struct {
    name: []const u8,
    iface_name: []const u8,
    is_const: bool = false,
    const_type: []const u8 = "",
};

pub const FnDecl = struct {
    is_spec: bool,
    is_pub: bool,
    is_project: bool = false,
    is_varargs: bool = false,
    yields_inout: bool = false,
    borrows_param: ?[]const u8 = null,
    name: []const u8,
    generic_param: ?GenericParam = null,
    generic_params: []const GenericParam = &.{},
    params: []const Param,
    ret_type: *TypeExpr,
    caps: []const []const u8,
    contracts: []const ContractClause,
    body: []const *Stmt,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const StructInvariant = struct {
    expr: *Expr,
    raw_text: []const u8,
    span: diag.Span,
};

pub const StructDecl = struct {
    is_pub: bool,
    is_linear: bool = false,
    layout_kind: LayoutKind = .normal,
    align_val: ?u64 = null,
    packed_backing: ?*TypeExpr = null,
    name: []const u8,
    generic_param: ?GenericParam = null,
    generic_params: []const GenericParam = &.{},
    invariant: ?StructInvariant = null,
    fields: []const StructField,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const ConstDecl = struct {
    is_pub: bool,
    name: []const u8,
    type_expr: ?*TypeExpr,
    value: *Expr,
    span: diag.Span,
};

pub const GlobalVarDecl = struct {
    is_unsafe: bool,
    is_pub: bool,
    name: []const u8,
    type_expr: ?*TypeExpr,
    value: *Expr,
    span: diag.Span,
};

pub const EnumVariant = struct {
    name: []const u8,
    payload_type: ?*TypeExpr = null,
    discr_expr: ?*Expr = null,
    span: diag.Span,
};

pub const EnumDecl = struct {
    is_pub: bool,
    name: []const u8,
    generic_params: []const GenericParam = &.{},
    backing_int: ?*TypeExpr = null,
    variants: []const EnumVariant,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const ErrorSetDecl = struct {
    is_pub: bool,
    name: []const u8,
    tags: []const []const u8,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const TestDecl = struct {
    name: []const u8,
    caps: []const []const u8,
    body: []const *Stmt,
    span: diag.Span,
    decl_span: diag.Span = .{},
};

pub const TopDecl = union(enum) {
    spec_fn: FnDecl,
    impl_fn: FnDecl,
    extern_fn: FnDecl,
    struct_decl: StructDecl,
    const_decl: ConstDecl,
    global_var: GlobalVarDecl,
    interface_decl: InterfaceDecl,
    enum_decl: EnumDecl,
    error_set_decl: ErrorSetDecl,
    test_decl: TestDecl,
    bench_decl: TestDecl,
};

pub const ImportDecl = struct {
    alias: []const u8,
    path: []const u8,
    span: diag.Span,
};

pub const InterfaceMethod = struct {
    name: []const u8,
    params: []const Param,
    ret_type: *TypeExpr,
    caps: []const []const u8,
    contracts: []const ContractClause = &.{},
    span: diag.Span,
};

pub const InterfaceDecl = struct {
    name: []const u8,
    methods: []const InterfaceMethod,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const Module = struct {
    file: []const u8,
    source: []const u8,
    imports: []const ImportDecl = &.{},
    decls: []const TopDecl,
};
