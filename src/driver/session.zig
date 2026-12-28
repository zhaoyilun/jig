const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const spec_lock = @import("../spec_lock.zig");
const iface_sum = @import("../interface_summary.zig");

pub const CachedVerifyResult = struct {
    body_hash: [32]u8,
    spec_hash: [32]u8,
    has_spec: bool,
    ok: bool,
    obligations: usize,
    proved: usize,
    refuted: usize,
    proven_bounds: usize,
    solver_version: []const u8,
    diag_code: ?[]const u8,
    diag_msg: ?[]const u8,
    diag_decl_id: ?[]const u8,
    diag_line: u32,
    diag_col: u32,
    counterexample_json: ?[]const u8,

    pub fn deinit(self: *CachedVerifyResult, alloc: std.mem.Allocator) void {
        if (self.solver_version.len > 0) alloc.free(self.solver_version);
        if (self.diag_code) |s| alloc.free(s);
        if (self.diag_msg) |s| alloc.free(s);
        if (self.diag_decl_id) |s| alloc.free(s);
        if (self.counterexample_json) |s| alloc.free(s);
    }
};

pub const CachedModule = struct {
    path: []const u8,
    version: u64,
    source: []const u8,
    content_hash: [32]u8,
    interface_hash_hex: [64]u8,
    has_interface_hash: bool,
    spec_hashes: std.StringHashMap([]const u8),
    fn_verify_cache: std.StringHashMap(CachedVerifyResult),

    pub fn deinit(self: *CachedModule, alloc: std.mem.Allocator) void {
        alloc.free(self.path);
        alloc.free(self.source);
        var sit = self.spec_hashes.iterator();
        while (sit.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        self.spec_hashes.deinit();
        self.clearVerifyCache(alloc);
        self.fn_verify_cache.deinit();
    }

    pub fn clearVerifyCache(self: *CachedModule, alloc: std.mem.Allocator) void {
        var vit = self.fn_verify_cache.iterator();
        while (vit.next()) |e| {
            alloc.free(e.key_ptr.*);
            var vr = e.value_ptr.*;
            vr.deinit(alloc);
        }
        self.fn_verify_cache.clearRetainingCapacity();
    }
};

/// Shared incremental compiler session implementing the Spec 06 §1 two-tier allocator invariant:
/// - `cache_alloc`: long-lived GPA owning only source buffers, spec hashes, and per-function verify caches.
/// - `req_arena`: ephemeral per-request arena reset via `.reset(.retain_capacity)` after every RPC/LSP turn.
pub const Session = struct {
    cache_alloc: std.mem.Allocator,
    req_arena: std.heap.ArenaAllocator,
    files: std.StringHashMap(CachedModule),
    reverse_deps: std.StringHashMap(std.ArrayList([]const u8)),
    forbid_unsafe: bool = false,
    default_timeout_ms: u32 = 500,
    patch_seq: u64 = 0,

    pub fn init(cache_alloc: std.mem.Allocator, backing_arena_alloc: std.mem.Allocator) Session {
        return .{
            .cache_alloc = cache_alloc,
            .req_arena = std.heap.ArenaAllocator.init(backing_arena_alloc),
            .files = std.StringHashMap(CachedModule).init(cache_alloc),
            .reverse_deps = std.StringHashMap(std.ArrayList([]const u8)).init(cache_alloc),
        };
    }

    pub fn deinit(self: *Session) void {
        var fit = self.files.iterator();
        while (fit.next()) |e| {
            var cm = e.value_ptr.*;
            cm.deinit(self.cache_alloc);
        }
        self.files.deinit();

        var rit = self.reverse_deps.iterator();
        while (rit.next()) |e| {
            self.cache_alloc.free(e.key_ptr.*);
            for (e.value_ptr.items) |dep| self.cache_alloc.free(dep);
            e.value_ptr.deinit();
        }
        self.reverse_deps.deinit();
        self.req_arena.deinit();
    }

    /// Call in `defer session.resetRequestArena();` at the end of EVERY RPC / LSP turn.
    pub fn resetRequestArena(self: *Session) void {
        _ = self.req_arena.reset(.retain_capacity);
    }

    pub fn reqAlloc(self: *Session) std.mem.Allocator {
        return self.req_arena.allocator();
    }

    pub fn getCachedSource(self: *const Session, path: []const u8) ?[]const u8 {
        if (self.files.get(path)) |cm| return cm.source;
        return null;
    }

    pub fn getOrLoadSource(self: *Session, path: []const u8) ![]const u8 {
        if (self.files.get(path)) |cm| return cm.source;
        const raw = try std.fs.cwd().readFileAlloc(self.reqAlloc(), path, 8 * 1024 * 1024);
        _ = try self.updateSource(path, raw);
        return self.files.get(path).?.source;
    }

    /// Inserts or updates a cached module in `cache_alloc`.
    /// Computes SHA-256 content_hash and, if source changed, updates spec_hashes and interface_hash.
    /// Returns `true` if the module's `interface_hash` changed (requiring downstream invalidation).
    pub fn updateSource(self: *Session, path: []const u8, new_source: []const u8) !bool {
        var new_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(new_source, &new_hash, .{});

        if (self.files.getPtr(path)) |existing| {
            if (std.mem.eql(u8, &existing.content_hash, &new_hash)) {
                return false;
            }
        }

        // Parse into ephemeral req_arena to compute interface summary & spec hashes.
        const ralloc = self.reqAlloc();
        var dummy_diags = diag.DiagList.init(ralloc);
        var p = try parser.Parser.init(ralloc, path, new_source, &dummy_diags);
        const mod = p.parseModule() catch null;

        var new_iface_hex: [64]u8 = [_]u8{0} ** 64;
        var has_iface = false;
        var new_spec_hashes = std.StringHashMap([]const u8).init(self.cache_alloc);
        errdefer {
            var it = new_spec_hashes.iterator();
            while (it.next()) |e| {
                self.cache_alloc.free(e.key_ptr.*);
                self.cache_alloc.free(e.value_ptr.*);
            }
            new_spec_hashes.deinit();
        }

        if (mod) |*m| {
            if (!p.had_error) {
                const sum = iface_sum.buildSummary(ralloc, m) catch null;
                if (sum) |s| {
                    if (s.interface_hash.len == 64) {
                        @memcpy(&new_iface_hex, s.interface_hash[0..64]);
                        has_iface = true;
                    }
                }
                for (m.decls) |d| {
                    if (d == .spec_fn) {
                        const sh = spec_lock.hashSpecFn(ralloc, &d.spec_fn) catch continue;
                        const k = try self.cache_alloc.dupe(u8, d.spec_fn.name);
                        errdefer self.cache_alloc.free(k);
                        const v = try self.cache_alloc.dupe(u8, sh);
                        try new_spec_hashes.put(k, v);
                    }
                }
                // Update reverse dependency edges for @import targets (including std/ and <dep>/).
                const mod_dir = std.fs.path.dirname(path) orelse ".";
                for (m.imports) |imp| {
                    const resolved = @import("../loader.zig").resolveImportPath(ralloc, mod_dir, imp.path) catch continue;
                    try self.addReverseDep(resolved, path);
                }
            }
        }

        var iface_changed = false;
        if (self.files.getPtr(path)) |existing| {
            iface_changed = (!existing.has_interface_hash or !has_iface or
                !std.mem.eql(u8, &existing.interface_hash_hex, &new_iface_hex));

            const owned_src = try self.cache_alloc.dupe(u8, new_source);
            self.cache_alloc.free(existing.source);
            existing.source = owned_src;
            existing.version += 1;
            existing.content_hash = new_hash;
            existing.interface_hash_hex = new_iface_hex;
            existing.has_interface_hash = has_iface;

            var oit = existing.spec_hashes.iterator();
            while (oit.next()) |e| {
                self.cache_alloc.free(e.key_ptr.*);
                self.cache_alloc.free(e.value_ptr.*);
            }
            existing.spec_hashes.deinit();
            existing.spec_hashes = new_spec_hashes;

            if (iface_changed) {
                existing.clearVerifyCache(self.cache_alloc);
                self.invalidateDownstream(path);
            }
            return iface_changed;
        }

        const owned_path = try self.cache_alloc.dupe(u8, path);
        errdefer self.cache_alloc.free(owned_path);
        const owned_src = try self.cache_alloc.dupe(u8, new_source);
        errdefer self.cache_alloc.free(owned_src);

        try self.files.put(owned_path, .{
            .path = owned_path,
            .version = 1,
            .source = owned_src,
            .content_hash = new_hash,
            .interface_hash_hex = new_iface_hex,
            .has_interface_hash = has_iface,
            .spec_hashes = new_spec_hashes,
            .fn_verify_cache = std.StringHashMap(CachedVerifyResult).init(self.cache_alloc),
        });
        return true;
    }

    pub fn evict(self: *Session, path: []const u8) void {
        if (self.files.fetchRemove(path)) |kv| {
            var cm = kv.value;
            cm.deinit(self.cache_alloc);
        }
    }

    pub fn addReverseDep(self: *Session, imported_path: []const u8, importer_path: []const u8) !void {
        if (self.reverse_deps.getPtr(imported_path)) |list| {
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, importer_path)) return;
            }
            const dup_imp = try self.cache_alloc.dupe(u8, importer_path);
            try list.append(dup_imp);
            return;
        }
        const owned_key = try self.cache_alloc.dupe(u8, imported_path);
        errdefer self.cache_alloc.free(owned_key);
        var list = std.ArrayList([]const u8).init(self.cache_alloc);
        const dup_imp = try self.cache_alloc.dupe(u8, importer_path);
        try list.append(dup_imp);
        try self.reverse_deps.put(owned_key, list);
    }

    /// Transitive downstream cache eviction when `imported_path`'s `interface_hash` changes.
    pub fn invalidateDownstream(self: *Session, imported_path: []const u8) void {
        var visited = std.StringHashMap(void).init(self.cache_alloc);
        defer visited.deinit();
        var queue = std.ArrayList([]const u8).init(self.cache_alloc);
        defer queue.deinit();

        visited.put(imported_path, {}) catch return;
        queue.append(imported_path) catch return;

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            const deps = self.reverse_deps.get(cur) orelse continue;
            for (deps.items) |dep| {
                if (visited.contains(dep)) continue;
                visited.put(dep, {}) catch continue;
                if (self.files.getPtr(dep)) |cm| {
                    cm.clearVerifyCache(self.cache_alloc);
                }
                queue.append(dep) catch continue;
            }
        }
    }

    pub fn putVerifyCache(
        self: *Session,
        path: []const u8,
        decl_name: []const u8,
        result: CachedVerifyResult,
    ) !void {
        const cm = self.files.getPtr(path) orelse return;
        const k = try std.fmt.allocPrint(
            self.cache_alloc,
            "{s}:{s}:{s}",
            .{ decl_name, std.fmt.bytesToHex(result.body_hash, .lower), std.fmt.bytesToHex(result.spec_hash, .lower) },
        );
        errdefer self.cache_alloc.free(k);

        if (cm.fn_verify_cache.fetchRemove(k)) |old| {
            self.cache_alloc.free(old.key);
            var ov = old.value;
            ov.deinit(self.cache_alloc);
        } else if (cm.fn_verify_cache.count() >= 64) {
            // Hard cap per module so long-lived daemon RSS remains strictly bounded.
            cm.clearVerifyCache(self.cache_alloc);
        }
        var v = result;
        v.solver_version = if (result.solver_version.len > 0) try self.cache_alloc.dupe(u8, result.solver_version) else "";
        v.diag_code = if (result.diag_code) |ds| try self.cache_alloc.dupe(u8, ds) else null;
        v.diag_msg = if (result.diag_msg) |ds| try self.cache_alloc.dupe(u8, ds) else null;
        v.diag_decl_id = if (result.diag_decl_id) |ds| try self.cache_alloc.dupe(u8, ds) else null;
        v.counterexample_json = if (result.counterexample_json) |ds| try self.cache_alloc.dupe(u8, ds) else null;
        try cm.fn_verify_cache.put(k, v);
    }

    pub fn getVerifyCache(
        self: *const Session,
        path: []const u8,
        decl_name: []const u8,
        body_hash: [32]u8,
        spec_hash: [32]u8,
        has_spec: bool,
    ) ?CachedVerifyResult {
        const cm = self.files.get(path) orelse return null;
        var key_buf: [512]u8 = undefined;
        const key_slice = std.fmt.bufPrint(
            &key_buf,
            "{s}:{s}:{s}",
            .{ decl_name, std.fmt.bytesToHex(body_hash, .lower), std.fmt.bytesToHex(spec_hash, .lower) },
        ) catch return null;
        const vr = cm.fn_verify_cache.get(key_slice) orelse return null;
        if (vr.has_spec != has_spec) return null;
        if (!std.mem.eql(u8, &vr.body_hash, &body_hash)) return null;
        if (has_spec and !std.mem.eql(u8, &vr.spec_hash, &spec_hash)) return null;
        return vr;
    }

    pub fn nextTmpPath(self: *Session, file_path: []const u8) ![]const u8 {
        self.patch_seq += 1;
        return std.fmt.allocPrint(self.reqAlloc(), "{s}.jig.tmp.{d}.{d}", .{
            file_path,
            std.time.milliTimestamp(),
            self.patch_seq,
        });
    }
};

pub fn hashBytes(data: []const u8) [32]u8 {
    var h: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &h, .{});
    return h;
}

test "M16 T16.1: Session two-tier allocator zero leaks over 100 update/evict/invalidate cycles" {
    var sess = Session.init(std.testing.allocator, std.testing.allocator);
    defer sess.deinit();

    var cycle: usize = 0;
    while (cycle < 100) : (cycle += 1) {
        defer sess.resetRequestArena();
        const ralloc = sess.reqAlloc();
        const callee_src = if (cycle % 2 == 0)
            "spec fn helper(in x: i64) -> i64 caps(pure);\nimpl fn helper(in x: i64) -> i64 caps(pure) { return x + 1; }\n"
        else
            "spec fn helper(in x: i64) -> i64 caps(pure);\nimpl fn helper(in x: i64) -> i64 caps(pure) { return x + 2; }\n";
        const callee_changed = try sess.updateSource("/tmp/test_callee.jig", callee_src);
        if (cycle > 0) {
            // Impl-only edit MUST NOT change interface_hash!
            try std.testing.expect(!callee_changed);
        }

        const caller_src = try std.fmt.allocPrint(
            ralloc,
            "const c = @import(\"test_callee.jig\");\nimpl fn main() -> i64 caps(pure) {{ return c.helper({d}); }}\n",
            .{cycle},
        );
        _ = try sess.updateSource("/tmp/test_caller.jig", caller_src);

        const bh = hashBytes(caller_src);
        const sh = hashBytes("spec");
        try sess.putVerifyCache("/tmp/test_caller.jig", "main", .{
            .body_hash = bh,
            .spec_hash = sh,
            .has_spec = true,
            .ok = true,
            .obligations = 2,
            .proved = 2,
            .refuted = 0,
            .proven_bounds = 0,
            .solver_version = "4.8.12",
            .diag_code = null,
            .diag_msg = null,
            .diag_decl_id = null,
            .diag_line = 1,
            .diag_col = 1,
            .counterexample_json = null,
        });
        try std.testing.expect(sess.getVerifyCache("/tmp/test_caller.jig", "main", bh, sh, true) != null);

        if (cycle % 10 == 9) {
            sess.evict("/tmp/test_caller.jig");
        }
    }
}
