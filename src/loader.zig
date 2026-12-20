const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");

pub const LoadedGraph = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayList(ast.Module),
    decls_count: usize = 0,
};

const VisitState = enum { visiting, visited };

pub fn loadModuleGraph(
    allocator: std.mem.Allocator,
    entry_path: []const u8,
    diags: *diag.DiagList,
) !LoadedGraph {
    var graph = LoadedGraph{
        .allocator = allocator,
        .modules = std.ArrayList(ast.Module).init(allocator),
    };
    var states = std.StringHashMap(VisitState).init(allocator);
    var stack = std.ArrayList([]const u8).init(allocator);

    const entry_norm = try std.fs.path.resolve(allocator, &[_][]const u8{entry_path});
    try loadRecursive(allocator, entry_norm, &graph, &states, &stack, diags);
    return graph;
}

fn loadRecursive(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    graph: *LoadedGraph,
    states: *std.StringHashMap(VisitState),
    stack: *std.ArrayList([]const u8),
    diags: *diag.DiagList,
) anyerror!void {
    if (states.get(file_path)) |st| {
        if (st == .visited) return;
        if (st == .visiting) {
            // Build conflict_chain showing exact import cycle
            var chain = std.ArrayList(diag.ConflictNode).init(allocator);
            var in_cycle = false;
            for (stack.items) |p| {
                if (std.mem.eql(u8, p, file_path)) in_cycle = true;
                if (in_cycle) {
                    try chain.append(.{
                        .decl_id = p,
                        .reason = "participates in circular import",
                        .span = .{ .file = p },
                    });
                }
            }
            const msg = try std.fmt.allocPrint(allocator, "circular module import detected involving `{s}`", .{file_path});
            try diags.add(
                file_path,
                "E_CIRCULAR_IMPORT",
                .{ .file = file_path },
                msg,
                try chain.toOwnedSlice(),
                "",
            );
            return;
        }
    }

    try states.put(file_path, .visiting);
    try stack.append(file_path);

    const source = std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "failed to read imported module `{s}`: {s}", .{ file_path, @errorName(err) });
        try diags.add(file_path, "E_UNKNOWN_DECL", .{ .file = file_path }, msg, &.{}, "");
        _ = stack.pop();
        try states.put(file_path, .visited);
        return;
    };

    var p = try parser.Parser.init(allocator, file_path, source, diags);
    const module = try p.parseModule();
    graph.decls_count += module.decls.len;

    const dir = std.fs.path.dirname(file_path) orelse ".";
    for (module.imports) |imp| {
        const norm = try std.fs.path.resolve(allocator, &[_][]const u8{ dir, imp.path });
        try loadRecursive(allocator, norm, graph, states, stack, diags);
    }

    try graph.modules.append(module);
    _ = stack.pop();
    try states.put(file_path, .visited);
}

fn normalizeRelPath(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    // Strip leading "./" and collapse simple segments for stable cycle keys
    var s = raw;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    return try allocator.dupe(u8, s);
}
