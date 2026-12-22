const std = @import("std");
const ast = @import("ast.zig");

/// Lightweight typed Jig Intermediate Representation (M1).
/// Lowered directly from a semantically validated `ast.Module`.
/// In Milestone 2, JIR feeds both the Z3 SMT-LIB2 encoder and the Zig backend.
pub const JirModule = struct {
    source_file: []const u8,
    consts: []const ast.ConstDecl,
    enums: []const ast.EnumDecl = &.{},
    error_sets: []const ast.ErrorSetDecl = &.{},
    structs: []const ast.StructDecl,
    unsafe_globals: []const ast.GlobalVarDecl,
    impls: []const ast.FnDecl,
    specs: []const ast.FnDecl,
    externs: []const ast.FnDecl = &.{},
};

pub fn lowerFromAst(allocator: std.mem.Allocator, module: *const ast.Module) !JirModule {
    var consts = std.ArrayList(ast.ConstDecl).init(allocator);
    var enums = std.ArrayList(ast.EnumDecl).init(allocator);
    var error_sets = std.ArrayList(ast.ErrorSetDecl).init(allocator);
    var structs = std.ArrayList(ast.StructDecl).init(allocator);
    var unsafe_globals = std.ArrayList(ast.GlobalVarDecl).init(allocator);
    var impls = std.ArrayList(ast.FnDecl).init(allocator);
    var specs = std.ArrayList(ast.FnDecl).init(allocator);
    var externs = std.ArrayList(ast.FnDecl).init(allocator);

    for (module.decls) |d| {
        switch (d) {
            .const_decl => |c| try consts.append(c),
            .struct_decl => |s| try structs.append(s),
            .global_var => |gv| {
                if (gv.is_unsafe) try unsafe_globals.append(gv);
            },
            .impl_fn => |f| try impls.append(f),
            .spec_fn => |f| try specs.append(f),
            .extern_fn => |f| try externs.append(f),
            .interface_decl => {},
            .enum_decl => |ed| try enums.append(ed),
            .error_set_decl => |esd| try error_sets.append(esd),
        }
    }

    return .{
        .source_file = module.file,
        .consts = try consts.toOwnedSlice(),
        .enums = try enums.toOwnedSlice(),
        .error_sets = try error_sets.toOwnedSlice(),
        .structs = try structs.toOwnedSlice(),
        .unsafe_globals = try unsafe_globals.toOwnedSlice(),
        .impls = try impls.toOwnedSlice(),
        .specs = try specs.toOwnedSlice(),
        .externs = try externs.toOwnedSlice(),
    };
}
