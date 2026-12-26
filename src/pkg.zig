const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Dependency = struct {
    name: []const u8,
    path: []const u8,
};

pub const PackageManifest = struct {
    name: []const u8 = "",
    version: []const u8 = "0.1.0",
    entry: []const u8 = "src/main.jig",
    dependencies: []const Dependency = &.{},
    forbid_unsafe: bool = false,
    require_spec_lock: bool = false,
};

pub const ModuleHashEntry = struct {
    rel_path: []const u8,
    interface_hash: []const u8,
};

pub const PackageLockEntry = struct {
    name: []const u8,
    version: []const u8,
    interface_hash: []const u8,
    spec_lock_merkle: []const u8,
    modules: []const ModuleHashEntry,
};

pub const ManifestError = error{
    ManifestInvalid,
    PathTraversal,
    OutOfMemory,
};

const Section = enum { none, package, dependencies, policy };

fn trimQuotes(s: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, s, " \t\r");
    if (t.len < 2 or t[0] != '"' or t[t.len - 1] != '"') return error.ManifestInvalid;
    return t[1 .. t.len - 1];
}

fn isSafeRelPath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// Parses the minimal zero-dependency `jig.toml` subset specified in Spec 11 §3.1.
pub fn parseManifest(allocator: std.mem.Allocator, src: []const u8) ManifestError!PackageManifest {
    var manifest = PackageManifest{};
    var deps = std.ArrayList(Dependency).init(allocator);
    defer deps.deinit();
    errdefer {
        if (manifest.name.len > 0) allocator.free(manifest.name);
        if (!std.mem.eql(u8, manifest.version, "0.1.0")) allocator.free(manifest.version);
        if (!std.mem.eql(u8, manifest.entry, "src/main.jig")) allocator.free(manifest.entry);
        for (deps.items) |d| {
            allocator.free(d.name);
            allocator.free(d.path);
        }
    }

    var section: Section = .none;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw_line| {
        const no_comment = if (std.mem.indexOfScalar(u8, raw_line, '#')) |idx| raw_line[0..idx] else raw_line;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[' and line[line.len - 1] == ']') {
            const sec = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (std.mem.eql(u8, sec, "package")) {
                section = .package;
            } else if (std.mem.eql(u8, sec, "dependencies")) {
                section = .dependencies;
            } else if (std.mem.eql(u8, sec, "policy")) {
                section = .policy;
            } else {
                return error.ManifestInvalid;
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.ManifestInvalid;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or val.len == 0) return error.ManifestInvalid;

        switch (section) {
            .none => return error.ManifestInvalid,
            .package => {
                if (std.mem.eql(u8, key, "name")) {
                    manifest.name = try allocator.dupe(u8, try trimQuotes(val));
                } else if (std.mem.eql(u8, key, "version")) {
                    manifest.version = try allocator.dupe(u8, try trimQuotes(val));
                } else if (std.mem.eql(u8, key, "entry")) {
                    const entry = try trimQuotes(val);
                    if (!isSafeRelPath(entry)) return error.PathTraversal;
                    manifest.entry = try allocator.dupe(u8, entry);
                } else {
                    return error.ManifestInvalid;
                }
            },
            .dependencies => {
                // Expect `{ path = "..." }`
                if (val.len < 2 or val[0] != '{' or val[val.len - 1] != '}') return error.ManifestInvalid;
                const inner = std.mem.trim(u8, val[1 .. val.len - 1], " \t");
                const ieq = std.mem.indexOfScalar(u8, inner, '=') orelse return error.ManifestInvalid;
                const ikey = std.mem.trim(u8, inner[0..ieq], " \t");
                const ival = std.mem.trim(u8, inner[ieq + 1 ..], " \t");
                if (!std.mem.eql(u8, ikey, "path")) return error.ManifestInvalid;
                const dep_path = try trimQuotes(ival);
                // Reject absolute paths or excessive traversal outside parent workspace
                if (dep_path.len == 0 or std.fs.path.isAbsolute(dep_path)) return error.PathTraversal;
                var up_count: usize = 0;
                var it = std.mem.splitScalar(u8, dep_path, '/');
                while (it.next()) |seg| {
                    if (std.mem.eql(u8, seg, "..")) {
                        up_count += 1;
                        if (up_count > 1) return error.PathTraversal;
                    }
                }
                try deps.append(.{
                    .name = try allocator.dupe(u8, key),
                    .path = try allocator.dupe(u8, dep_path),
                });
            },
            .policy => {
                if (std.mem.eql(u8, key, "forbid_unsafe")) {
                    if (std.mem.eql(u8, val, "true")) {
                        manifest.forbid_unsafe = true;
                    } else if (std.mem.eql(u8, val, "false")) {
                        manifest.forbid_unsafe = false;
                    } else {
                        return error.ManifestInvalid;
                    }
                } else if (std.mem.eql(u8, key, "require_spec_lock")) {
                    if (std.mem.eql(u8, val, "true")) {
                        manifest.require_spec_lock = true;
                    } else if (std.mem.eql(u8, val, "false")) {
                        manifest.require_spec_lock = false;
                    } else {
                        return error.ManifestInvalid;
                    }
                } else {
                    return error.ManifestInvalid;
                }
            },
        }
    }

    if (manifest.name.len == 0) return error.ManifestInvalid;
    manifest.dependencies = try deps.toOwnedSlice();
    return manifest;
}

fn entryLessThan(_: void, a: ModuleHashEntry, b: ModuleHashEntry) bool {
    return std.mem.lessThan(u8, a.rel_path, b.rel_path);
}

/// Computes SHA-256 Merkle root over sorted `rel_path:interface_hash\n` entries (Spec 11 §3.3).
pub fn computeSpecLockMerkle(allocator: std.mem.Allocator, entries: []const ModuleHashEntry) ![64]u8 {
    const sorted = try allocator.dupe(ModuleHashEntry, entries);
    defer allocator.free(sorted);
    std.mem.sort(ModuleHashEntry, sorted, {}, entryLessThan);

    var h = Sha256.init(.{});
    for (sorted) |e| {
        h.update(e.rel_path);
        h.update(":");
        h.update(e.interface_hash);
        h.update("\n");
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Formats a deterministic `jig.lock` JSON file.
pub fn formatLockfileJson(
    allocator: std.mem.Allocator,
    root_package: []const u8,
    packages: []const PackageLockEntry,
) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();
    const w = buf.writer();

    try w.print(
        "{{\n  \"schema_version\": \"1.0\",\n  \"root_package\": \"{s}\",\n  \"packages\": [\n",
        .{root_package},
    );
    for (packages, 0..) |pkg, pi| {
        if (pi > 0) try w.writeAll(",\n");
        try w.print(
            "    {{\n      \"name\": \"{s}\",\n      \"version\": \"{s}\",\n      \"interface_hash\": \"{s}\",\n      \"spec_lock_merkle\": \"{s}\",\n      \"modules\": {{\n",
            .{ pkg.name, pkg.version, pkg.interface_hash, pkg.spec_lock_merkle },
        );
        const sorted = try allocator.dupe(ModuleHashEntry, pkg.modules);
        defer allocator.free(sorted);
        std.mem.sort(ModuleHashEntry, sorted, {}, entryLessThan);
        for (sorted, 0..) |m, mi| {
            if (mi > 0) try w.writeAll(",\n");
            try w.print("        \"{s}\": \"{s}\"", .{ m.rel_path, m.interface_hash });
        }
        try w.writeAll("\n      }\n    }");
    }
    try w.writeAll("\n  ]\n}\n");
    return buf.toOwnedSlice();
}

/// Computes canonical `jig.lock` JSON for a parsed manifest rooted at `manifest_dir`.

/// Computes a canonical package-namespaced module ID `<pkg>::<normalized_rel_path>`
/// with no file extension, eliminating cross-package stem collisions (Spec 14 §3.3).
pub fn canonicalModuleId(allocator: std.mem.Allocator, pkg_name: ?[]const u8, rel_path: []const u8) ![]const u8 {
    var trimmed = rel_path;
    if (std.mem.endsWith(u8, trimmed, ".jig")) {
        trimmed = trimmed[0 .. trimmed.len - 4];
    }
    var buf = std.ArrayList(u8).init(allocator);
    if (pkg_name) |pn| {
        if (pn.len > 0) {
            try buf.appendSlice(pn);
            try buf.appendSlice("::");
        }
    }
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const ch = trimmed[i];
        if (ch == '/' or ch == '\\') {
            if (buf.items.len > 0 and !std.mem.endsWith(u8, buf.items, "::")) {
                try buf.appendSlice("::");
            }
        } else {
            try buf.append(ch);
        }
    }
    return try buf.toOwnedSlice();
}

fn scanDepJigFiles(
    allocator: std.mem.Allocator,
    dep_dir: []const u8,
    sub_rel: []const u8,
    mod_entries: *std.ArrayList(ModuleHashEntry),
) !void {
    const diag_mod = @import("diag.zig");
    const parser_mod = @import("parser.zig");
    const iface_sum = @import("interface_summary.zig");
    const open_path = if (sub_rel.len == 0) dep_dir else try std.fs.path.join(allocator, &[_][]const u8{ dep_dir, sub_rel });
    var dir_h = std.fs.cwd().openDir(open_path, .{ .iterate = true }) catch return;
    defer dir_h.close();
    var dit = dir_h.iterate();
    while (try dit.next()) |ent| {
        if (ent.kind == .directory and std.mem.eql(u8, ent.name, "src") and sub_rel.len == 0) {
            try scanDepJigFiles(allocator, dep_dir, "src", mod_entries);
            continue;
        }
        if (ent.kind == .directory and sub_rel.len > 0) {
            const next_rel = try std.fs.path.join(allocator, &[_][]const u8{ sub_rel, ent.name });
            try scanDepJigFiles(allocator, dep_dir, next_rel, mod_entries);
            continue;
        }
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".jig")) continue;
        const rel = if (sub_rel.len == 0)
            try allocator.dupe(u8, ent.name)
        else
            try std.fs.path.join(allocator, &[_][]const u8{ sub_rel, ent.name });
        const fp = try std.fs.path.join(allocator, &[_][]const u8{ dep_dir, rel });
        const fsrc = try std.fs.cwd().readFileAlloc(allocator, fp, 4 * 1024 * 1024);
        var fd = diag_mod.DiagList.init(allocator);
        var fp_p = try parser_mod.Parser.init(allocator, fp, fsrc, &fd);
        const fmod = try fp_p.parseModule();
        const sum = try iface_sum.buildSummary(allocator, &fmod);
        try mod_entries.append(.{
            .rel_path = rel,
            .interface_hash = try allocator.dupe(u8, sum.interface_hash),
        });
    }
}

pub fn buildLockfileJson(
    allocator: std.mem.Allocator,
    manifest_dir: []const u8,
    manifest: *const PackageManifest,
) ![]u8 {


    var locked_pkgs = std.ArrayList(PackageLockEntry).init(allocator);
    for (manifest.dependencies) |dep| {
        const dep_dir = try std.fs.path.resolve(allocator, &[_][]const u8{ manifest_dir, dep.path });
        var mod_entries = std.ArrayList(ModuleHashEntry).init(allocator);
        try scanDepJigFiles(allocator, dep_dir, "", &mod_entries);
        if (mod_entries.items.len == 0) continue;
        var dep_version: []const u8 = "0.1.0";
        const dep_toml = try std.fs.path.join(allocator, &[_][]const u8{ dep_dir, "jig.toml" });
        if (std.fs.cwd().readFileAlloc(allocator, dep_toml, 1024 * 1024)) |dt_src| {
            if (parseManifest(allocator, dt_src)) |dm| {
                dep_version = dm.version;
            } else |_| {}
        } else |_| {}
        const entries_slice = try mod_entries.toOwnedSlice();
        const merkle = try computeSpecLockMerkle(allocator, entries_slice);
        const merkle_dup = try allocator.dupe(u8, &merkle);
        try locked_pkgs.append(.{
            .name = dep.name,
            .version = dep_version,
            .interface_hash = merkle_dup,
            .spec_lock_merkle = merkle_dup,
            .modules = entries_slice,
        });
    }
    return formatLockfileJson(allocator, manifest.name, locked_pkgs.items);
}

/// Checks nearest ancestor `jig.toml` / `jig.lock` (up to 3 parent dirs) for `file_path`.
/// Emits `E_PKG_MANIFEST_INVALID` or `E_PKG_LOCK_MISMATCH` into `diags` when violated.
/// Returns immediately (no-op) for standalone `.jig` files with no `jig.toml`.
pub fn checkWorkspaceLockForFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    diags: *@import("diag.zig").DiagList,
) !void {
    const start_dir = std.fs.path.dirname(file_path) orelse ".";
    var cur_dir = try allocator.dupe(u8, start_dir);
    var level: usize = 0;
    while (level < 3) : (level += 1) {
        const toml_path = try std.fs.path.join(allocator, &[_][]const u8{ cur_dir, "jig.toml" });
        const toml_src = std.fs.cwd().readFileAlloc(allocator, toml_path, 1024 * 1024) catch {
            const parent = std.fs.path.dirname(cur_dir) orelse return;
            if (std.mem.eql(u8, parent, cur_dir)) return;
            cur_dir = try allocator.dupe(u8, parent);
            continue;
        };
        const manifest = parseManifest(allocator, toml_src) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "invalid jig.toml manifest: {s}", .{@errorName(err)});
            try diags.add("<pkg>", "E_PKG_MANIFEST_INVALID", .{ .file = toml_path }, msg, &.{}, "");
            return;
        };
        const lock_path = try std.fs.path.join(allocator, &[_][]const u8{ cur_dir, "jig.lock" });
        const existing_opt = std.fs.cwd().readFileAlloc(allocator, lock_path, 4 * 1024 * 1024) catch null;
        if (existing_opt == null and !manifest.require_spec_lock) return;
        const existing = existing_opt orelse {
            try diags.add("<pkg>", "E_PKG_LOCK_MISMATCH", .{ .file = lock_path }, "missing jig.lock required by jig.toml policy", &.{}, "");
            return;
        };
        const expected = try buildLockfileJson(allocator, cur_dir, &manifest);
        if (!std.mem.eql(u8, existing, expected)) {
            try diags.add("<pkg>", "E_PKG_LOCK_MISMATCH", .{ .file = lock_path }, "dependency interface_hash or spec_lock_merkle mismatches jig.lock", &.{}, "");
        }
        return;
    }
}

test "pkg: parses valid jig.toml" {
    const alloc = std.testing.allocator;
    const toml =
        \\[package]
        \\name = "resp_kv"
        \\version = "0.1.0"
        \\entry = "src/main.jig"
        \\
        \\[dependencies]
        \\codec = { path = "../codec" }
        \\
        \\[policy]
        \\forbid_unsafe = true
        \\require_spec_lock = true
    ;
    const m = try parseManifest(alloc, toml);
    defer {
        alloc.free(m.name);
        alloc.free(m.version);
        alloc.free(m.entry);
        for (m.dependencies) |d| {
            alloc.free(d.name);
            alloc.free(d.path);
        }
        alloc.free(m.dependencies);
    }
    try std.testing.expectEqualStrings("resp_kv", m.name);
    try std.testing.expectEqualStrings("0.1.0", m.version);
    try std.testing.expectEqualStrings("src/main.jig", m.entry);
    try std.testing.expectEqual(@as(usize, 1), m.dependencies.len);
    try std.testing.expectEqualStrings("codec", m.dependencies[0].name);
    try std.testing.expectEqualStrings("../codec", m.dependencies[0].path);
    try std.testing.expect(m.forbid_unsafe);
    try std.testing.expect(m.require_spec_lock);
}

test "pkg: rejects unknown key and path traversal" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.ManifestInvalid, parseManifest(alloc,
        \\[package]
        \\name = "bad"
        \\bogus = "1"
    ));
    try std.testing.expectError(error.PathTraversal, parseManifest(alloc,
        \\[package]
        \\name = "evil"
        \\entry = "../../etc/passwd"
    ));
}

test "pkg: spec_lock_merkle is order-independent and detects tampering" {
    const alloc = std.testing.allocator;
    const a = [_]ModuleHashEntry{
        .{ .rel_path = "store.jig", .interface_hash = "aaa" },
        .{ .rel_path = "protocol.jig", .interface_hash = "bbb" },
    };
    const b = [_]ModuleHashEntry{
        .{ .rel_path = "protocol.jig", .interface_hash = "bbb" },
        .{ .rel_path = "store.jig", .interface_hash = "aaa" },
    };
    const c = [_]ModuleHashEntry{
        .{ .rel_path = "protocol.jig", .interface_hash = "bbb" },
        .{ .rel_path = "store.jig", .interface_hash = "tampered" },
    };
    const ha = try computeSpecLockMerkle(alloc, &a);
    const hb = try computeSpecLockMerkle(alloc, &b);
    const hc = try computeSpecLockMerkle(alloc, &c);
    try std.testing.expectEqualSlices(u8, &ha, &hb);
    try std.testing.expect(!std.mem.eql(u8, &ha, &hc));
}
