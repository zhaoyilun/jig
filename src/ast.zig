const std = @import("std");
const diag = @import("diag.zig");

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

pub const TypeKind = enum {
    primitive,
    slice,
    optional,
    error_union,
    named,
    arena,
    handle,
};

pub const TypeExpr = struct {
    kind: TypeKind,
    name: []const u8,
    is_const: bool = false,
    inner: ?*TypeExpr = null,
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
                try buf.append('!');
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
        }
    }

    pub fn eql(a: *const TypeExpr, b: *const TypeExpr) bool {
        if (a.kind != b.kind) return false;
        if (a.is_const != b.is_const) return false;
        switch (a.kind) {
            .primitive, .named => return std.mem.eql(u8, a.name, b.name),
            .slice, .optional, .error_union, .arena, .handle => {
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

pub const StructField = struct {
    name: []const u8,
    type_expr: *TypeExpr,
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

pub const UnOp = enum {
    neg,
    not,
    bit_not,
};

pub const FieldInit = struct {
    name: []const u8,
    value: *Expr,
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
    call: struct { callee: []const u8, type_arg: ?[]const u8 = null, args: []const *Expr, span: diag.Span },
    field: struct { object: *Expr, name: []const u8, span: diag.Span },
    index: struct { object: *Expr, idx: *Expr, span: diag.Span },
    slice_expr: struct { object: *Expr, start: *Expr, end: *Expr, span: diag.Span },
    struct_init: struct { type_name: []const u8, fields: []const FieldInit, span: diag.Span },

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
    let_stmt: struct { name: []const u8, type_expr: ?*TypeExpr, value: *Expr, span: diag.Span },
    var_stmt: struct { name: []const u8, type_expr: ?*TypeExpr, value: *Expr, span: diag.Span },
    assign_stmt: struct { target: *Expr, op: AssignOp, value: *Expr, span: diag.Span },
    if_stmt: struct { cond: *Expr, then_block: []const *Stmt, else_block: []const *Stmt, span: diag.Span },
    while_stmt: struct { cond: *Expr, invariants: []const ContractClause, body: []const *Stmt, span: diag.Span },
    return_stmt: struct { value: ?*Expr, span: diag.Span },
    break_stmt: struct { span: diag.Span },
    continue_stmt: struct { span: diag.Span },
    unsafe_block: struct { body: []const *Stmt, span: diag.Span },
    assert_stmt: struct { cond: *Expr, span: diag.Span },
    expr_stmt: struct { expr: *Expr, span: diag.Span },
};

pub const GenericParam = struct {
    name: []const u8,
    iface_name: []const u8,
};

pub const FnDecl = struct {
    is_spec: bool,
    is_pub: bool,
    name: []const u8,
    generic_param: ?GenericParam = null,
    params: []const Param,
    ret_type: *TypeExpr,
    caps: []const []const u8,
    contracts: []const ContractClause,
    body: []const *Stmt,
    span: diag.Span,
    decl_span: diag.Span = .{},
    doc_comment: ?[]const u8 = null,
};

pub const StructDecl = struct {
    is_pub: bool,
    name: []const u8,
    generic_param: ?GenericParam = null,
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

pub const TopDecl = union(enum) {
    spec_fn: FnDecl,
    impl_fn: FnDecl,
    struct_decl: StructDecl,
    const_decl: ConstDecl,
    global_var: GlobalVarDecl,
    interface_decl: InterfaceDecl,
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
