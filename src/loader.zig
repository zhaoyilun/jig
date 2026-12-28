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
        const norm = try resolveImportPath(allocator, dir, imp.path);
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

pub fn resolveImportPath(allocator: std.mem.Allocator, base_dir: []const u8, raw_path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw_path, "std/")) {
        const mod_name = raw_path["std/".len..];
        const file_name = if (std.mem.endsWith(u8, mod_name, ".jig"))
            try allocator.dupe(u8, mod_name)
        else
            try std.fmt.allocPrint(allocator, "{s}.jig", .{mod_name});

        if (std.process.getEnvVarOwned(allocator, "JIG_STDLIB_DIR")) |env_dir| {
            const p = try std.fs.path.resolve(allocator, &[_][]const u8{ env_dir, file_name });
            return p;
        } else |_| {}

        if (std.fs.selfExeDirPathAlloc(allocator)) |exe_dir| {
            const candidate = try std.fs.path.resolve(allocator, &[_][]const u8{ exe_dir, "..", "..", "stdlib", file_name });
            if (std.fs.cwd().access(candidate, .{})) |_| return candidate else |_| {}
            const candidate2 = try std.fs.path.resolve(allocator, &[_][]const u8{ exe_dir, "..", "stdlib", file_name });
            if (std.fs.cwd().access(candidate2, .{})) |_| return candidate2 else |_| {}
        } else |_| {}

        return try std.fs.path.resolve(allocator, &[_][]const u8{ "stdlib", file_name });
    }

    // Check `<dep>/<mod>` against nearest ancestor `jig.toml` (Spec 11 §3.2).
    if (!std.mem.startsWith(u8, raw_path, ".") and !std.fs.path.isAbsolute(raw_path)) {
        if (std.mem.indexOfScalar(u8, raw_path, '/')) |slash| {
            const dep_name = raw_path[0..slash];
            const mod_part = raw_path[slash + 1 ..];
            const mod_file = if (std.mem.endsWith(u8, mod_part, ".jig"))
                try allocator.dupe(u8, mod_part)
            else
                try std.fmt.allocPrint(allocator, "{s}.jig", .{mod_part});
            const pkg_mod = @import("pkg.zig");
            var cur_dir = try allocator.dupe(u8, base_dir);
            var level: usize = 0;
            while (level < 4) : (level += 1) {
                const toml_path = try std.fs.path.join(allocator, &[_][]const u8{ cur_dir, "jig.toml" });
                if (std.fs.cwd().readFileAlloc(allocator, toml_path, 1024 * 1024)) |toml_src| {
                    if (pkg_mod.parseManifest(allocator, toml_src)) |manifest| {
                        for (manifest.dependencies) |dep| {
                            if (std.mem.eql(u8, dep.name, dep_name)) {
                                const dep_root = pkg_mod.resolveDepDir(allocator, cur_dir, dep) catch continue;
                                const c1 = try std.fs.path.resolve(allocator, &[_][]const u8{ dep_root, mod_file });
                                if (std.fs.cwd().access(c1, .{})) |_| return c1 else |_| {}
                                const c2 = try std.fs.path.resolve(allocator, &[_][]const u8{ dep_root, "src", mod_file });
                                if (std.fs.cwd().access(c2, .{})) |_| return c2 else |_| {}
                                return c1;
                            }
                        }
                    } else |_| {}
                    break;
                } else |_| {}
                const parent = std.fs.path.dirname(cur_dir) orelse break;
                if (std.mem.eql(u8, parent, cur_dir)) break;
                cur_dir = try allocator.dupe(u8, parent);
            }
        }
    }

    return try std.fs.path.resolve(allocator, &[_][]const u8{ base_dir, raw_path });
}
