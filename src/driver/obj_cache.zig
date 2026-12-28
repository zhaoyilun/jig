const std = @import("std");
const tir = @import("../tir.zig");

/// Per-module `.o` incremental object cache (Spec 17 §4.1, T44.1).
/// Cache layout: `.jig-cache/obj/<target>-<backend>-<opt>/<ab>/<sha256>.o`
pub const DepInterface = struct {
    alias: []const u8,
    interface_hash: []const u8,
};

pub const UnitStats = struct {
    elided_bounds_checks: usize = 0,
    elided_overflow_checks: usize = 0,
    elided_div_checks: usize = 0,
    retained_checks: usize = 0,
    proved_restrict_params: usize = 0,
};

/// Computes deterministic 64-char hex SHA-256 cache key for a single module unit.
/// Depends ONLY on:
///   - compiler cache schema version
///   - target, backend, opt level
///   - canonical module source file & source bytes
///   - sorted (alias, interface_hash) of direct imports (so editing a leaf `impl fn`
///     body with unchanged `interface_hash` does NOT invalidate callers!)
///   - proved_fingerprint (for `--opt=proven`)
pub fn computeUnitKey(
    allocator: std.mem.Allocator,
    target: []const u8,
    backend: []const u8,
    opt: tir.OptLevel,
    unit_file: []const u8,
    source_bytes: []const u8,
    deps: []const DepInterface,
    proved_fingerprint: []const u8,
) ![64]u8 {
    const sorted = try allocator.dupe(DepInterface, deps);
    defer allocator.free(sorted);
    std.sort.pdq(DepInterface, sorted, {}, struct {
        fn lessThan(_: void, a: DepInterface, b: DepInterface) bool {
            return std.mem.lessThan(u8, a.alias, b.alias);
        }
    }.lessThan);

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("jig-obj-cache-v1\n");
    h.update(target);
    h.update("\n");
    h.update(backend);
    h.update("\n");
    h.update(opt.asStr());
    h.update("\n");
    h.update(unit_file);
    h.update("\n");
    h.update(proved_fingerprint);
    h.update("\n--DEPS--\n");
    for (sorted) |d| {
        h.update(d.alias);
        h.update("=");
        h.update(d.interface_hash);
        h.update("\n");
    }
    h.update("--SRC--\n");
    h.update(source_bytes);

    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Computes cache object path: `<cache_root>/obj/<target>-<backend>-<opt>/<ab>/<sha256>.o`
pub fn cachedObjPath(
    allocator: std.mem.Allocator,
    cache_root: []const u8,
    target: []const u8,
    backend: []const u8,
    opt: tir.OptLevel,
    key_hex: []const u8,
) ![]u8 {
    const ab = if (key_hex.len >= 2) key_hex[0..2] else "00";
    return try std.fmt.allocPrint(
        allocator,
        "{s}/obj/{s}-{s}-{s}/{s}/{s}.o",
        .{ cache_root, target, backend, opt.asStr(), ab, key_hex },
    );
}

pub fn cachedStatsPath(allocator: std.mem.Allocator, obj_path: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator, "{s}.stats", .{obj_path});
}

pub fn hasCachedObj(obj_path: []const u8) bool {
    const st = std.fs.cwd().statFile(obj_path) catch return false;
    return st.size > 0;
}

pub fn ensureParentDir(file_path: []const u8) !void {
    if (std.fs.path.dirname(file_path)) |dir| {
        try std.fs.cwd().makePath(dir);
    }
}

pub fn writeUnitStats(allocator: std.mem.Allocator, obj_path: []const u8, st: UnitStats) void {
    const spath = cachedStatsPath(allocator, obj_path) catch return;
    defer allocator.free(spath);
    const data = std.fmt.allocPrint(
        allocator,
        "{d} {d} {d} {d} {d}\n",
        .{
            st.elided_bounds_checks,
            st.elided_overflow_checks,
            st.elided_div_checks,
            st.retained_checks,
            st.proved_restrict_params,
        },
    ) catch return;
    defer allocator.free(data);
    std.fs.cwd().writeFile(.{ .sub_path = spath, .data = data }) catch {};
}

pub fn readUnitStats(allocator: std.mem.Allocator, obj_path: []const u8) UnitStats {
    const spath = cachedStatsPath(allocator, obj_path) catch return .{};
    defer allocator.free(spath);
    const data = std.fs.cwd().readFileAlloc(allocator, spath, 4096) catch return .{};
    defer allocator.free(data);
    var it = std.mem.tokenizeAny(u8, data, " \r\n\t");
    const b = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    const o = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    const d = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    const r = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    const p = if (it.next()) |t| std.fmt.parseInt(usize, t, 10) catch 0 else 0;
    return .{
        .elided_bounds_checks = b,
        .elided_overflow_checks = o,
        .elided_div_checks = d,
        .retained_checks = r,
        .proved_restrict_params = p,
    };
}

test "T44.1 obj_cache: leaf impl edit preserves caller cache key when interface_hash unchanged" {
    const alloc = std.testing.allocator;
    const leaf_v1 = "pub spec fn f(x: i64) -> i64 caps(pure);\npub impl fn f(x: i64) -> i64 caps(pure) { return x + 1; }\n";
    const leaf_v2 = "pub spec fn f(x: i64) -> i64 caps(pure);\npub impl fn f(x: i64) -> i64 caps(pure) { return x + 2; }\n";
    const caller_src = "import leaf = \"./leaf.jig\";\nimpl fn main() -> void caps(pure) { let _ = leaf.f(1); }\n";
    const leaf_iface_hash = "deadbeef0123456789abcdef";

    const k_leaf_1 = try computeUnitKey(alloc, "x86_64-linux", "c11", .safe, "leaf.jig", leaf_v1, &.{}, "");
    const k_leaf_2 = try computeUnitKey(alloc, "x86_64-linux", "c11", .safe, "leaf.jig", leaf_v2, &.{}, "");
    try std.testing.expect(!std.mem.eql(u8, &k_leaf_1, &k_leaf_2));

    const deps = [_]DepInterface{.{ .alias = "leaf", .interface_hash = leaf_iface_hash }};
    const k_caller_1 = try computeUnitKey(alloc, "x86_64-linux", "c11", .safe, "main.jig", caller_src, &deps, "");
    const k_caller_2 = try computeUnitKey(alloc, "x86_64-linux", "c11", .safe, "main.jig", caller_src, &deps, "");
    try std.testing.expectEqualStrings(&k_caller_1, &k_caller_2);

    const p = try cachedObjPath(alloc, ".jig-cache", "x86_64-linux", "c11", .proven, &k_leaf_1);
    defer alloc.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, ".jig-cache/obj/x86_64-linux-c11-proven/"));
    try std.testing.expect(std.mem.endsWith(u8, p, ".o"));
}
