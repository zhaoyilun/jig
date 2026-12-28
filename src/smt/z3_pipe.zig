const std = @import("std");

/// Persistent incremental Z3 subprocess communicating via `(push 1)` / `(pop 1)`.
/// Eliminates per-obligation fork/exec overhead while guaranteeing clean `wait()`
/// reaping on `deinit()` (0 stray Z3 PIDs).
pub const Z3Session = struct {
    allocator: std.mem.Allocator,
    child: ?std.process.Child = null,
    z3_version: []const u8 = "unknown",
    prelude_loaded: bool = false,
    queries_run: usize = 0,
    respawns: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Z3Session {
        return .{ .allocator = allocator };
    }

    pub fn ensureStarted(self: *Z3Session) !void {
        if (self.child != null) return;
        const argv = [_][]const u8{ "z3", "-in", "-smt2" };
        var child = std.process.Child.init(&argv, self.allocator);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Ignore;
        try child.spawn();
        self.child = child;
        self.prelude_loaded = false;
    }

    pub fn deinit(self: *Z3Session) void {
        if (self.child) |*c| {
            if (c.stdin) |stdin| {
                _ = stdin.write("(exit)\n") catch {};
                stdin.close();
                c.stdin = null;
            }
            if (c.stdout) |stdout| {
                stdout.close();
                c.stdout = null;
            }
            _ = c.wait() catch {};
            self.child = null;
        }
    }

    fn respawn(self: *Z3Session) !void {
        self.deinit();
        self.respawns += 1;
        try self.ensureStarted();
    }

    /// Reads lines from Z3 stdout until a sentinel line `"__JIG_DONE__"` is observed.
    fn readUntilSentinel(self: *Z3Session, stdout: std.fs.File, buf: *std.ArrayList(u8)) !void {
        _ = self;
        var tmp: [4096]u8 = undefined;
        const sentinel = "__JIG_DONE__";
        while (true) {
            const n = try stdout.read(&tmp);
            if (n == 0) return error.UnexpectedEof;
            try buf.appendSlice(tmp[0..n]);
            if (std.mem.indexOf(u8, buf.items, sentinel)) |pos| {
                // Trim sentinel and trailing newline
                var end = pos;
                while (end > 0 and (buf.items[end - 1] == '"' or buf.items[end - 1] == ' ' or buf.items[end - 1] == '\r' or buf.items[end - 1] == '\n')) : (end -= 1) {}
                // Also drop opening quote if Z3 echoed `"__JIG_DONE__"`
                buf.shrinkRetainingCapacity(end);
                return;
            }
            if (buf.items.len > 2 * 1024 * 1024) return error.ResponseTooLarge;
        }
    }

    /// Execute a single self-contained SMT-LIB2 query inside `(reset)` or `(push 1)...(pop 1)`.
    /// Strips trailing `(check-sat)`/`(get-model)`? No — we send the full query wrapped with
    /// `(reset)` so every obligation gets an exact isolated state with zero cross-VC pollution,
    /// while still avoiding `fork+exec` of Z3! Automatically respawns once on pipe failure.
    pub fn runQuery(self: *Z3Session, smt2_query: []const u8) ![]const u8 {
        return self.runQueryInner(smt2_query, true);
    }

    fn runQueryInner(self: *Z3Session, smt2_query: []const u8, allow_retry: bool) anyerror![]const u8 {
        try self.ensureStarted();
        const child = &self.child.?;
        const stdin = child.stdin orelse return error.BrokenPipe;
        const stdout = child.stdout orelse return error.BrokenPipe;

        const write_res: ?anyerror = blk: {
            stdin.writeAll("(reset)\n") catch |e| break :blk e;
            stdin.writeAll(smt2_query) catch |e| break :blk e;
            stdin.writeAll("\n(echo \"__JIG_DONE__\")\n") catch |e| break :blk e;
            break :blk null;
        };
        if (write_res != null) {
            if (allow_retry) {
                try self.respawn();
                return self.runQueryInner(smt2_query, false);
            }
            return write_res.?;
        }

        var out = std.ArrayList(u8).init(self.allocator);
        self.readUntilSentinel(stdout, &out) catch |e| {
            out.deinit();
            if (allow_retry) {
                try self.respawn();
                return self.runQueryInner(smt2_query, false);
            }
            return e;
        };
        self.queries_run += 1;
        return try out.toOwnedSlice();
    }
};

/// Single-VC SHA-256 disk cache stored under `.jig-cache/vc/<ab>/<sha256>.json`.
pub const VcCache = struct {
    allocator: std.mem.Allocator,
    root_dir: []const u8 = ".jig-cache/vc",
    enabled: bool = true,
    hits: usize = 0,
    misses: usize = 0,

    pub fn init(allocator: std.mem.Allocator, enabled: bool) VcCache {
        return .{ .allocator = allocator, .enabled = enabled };
    }

    pub fn computeHash(
        allocator: std.mem.Allocator,
        z3_version: []const u8,
        rlimit: u64,
        smt2_query: []const u8,
    ) ![]const u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(z3_version);
        h.update("|");
        const rl_str = try std.fmt.allocPrint(allocator, "{d}", .{rlimit});
        h.update(rl_str);
        h.update("|");
        h.update(smt2_query);
        var digest: [32]u8 = undefined;
        h.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        return try allocator.dupe(u8, &hex);
    }

    fn cachePath(self: *const VcCache, hash_hex: []const u8) ![]const u8 {
        const sub = hash_hex[0..2];
        return try std.fmt.allocPrint(self.allocator, "{s}/{s}/{s}.txt", .{ self.root_dir, sub, hash_hex });
    }

    pub fn get(self: *VcCache, hash_hex: []const u8) ?[]const u8 {
        if (!self.enabled) return null;
        const path = self.cachePath(hash_hex) catch return null;
        const data = std.fs.cwd().readFileAlloc(self.allocator, path, 2 * 1024 * 1024) catch {
            self.misses += 1;
            return null;
        };
        self.hits += 1;
        return data;
    }

    pub fn put(self: *VcCache, hash_hex: []const u8, z3_out: []const u8) void {
        if (!self.enabled) return;
        const sub_dir = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.root_dir, hash_hex[0..2] }) catch return;
        std.fs.cwd().makePath(sub_dir) catch return;
        const path = self.cachePath(hash_hex) catch return;
        // Write atomically via temp file + rename
        const tmp_path = std.fmt.allocPrint(self.allocator, "{s}.tmp", .{path}) catch return;
        std.fs.cwd().writeFile(.{ .sub_path = tmp_path, .data = z3_out }) catch return;
        std.fs.cwd().rename(tmp_path, path) catch {
            std.fs.cwd().deleteFile(tmp_path) catch {};
        };
    }
};

test "T30.4: Z3Session runs multiple queries cleanly and VcCache hits on repeat" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var sess = Z3Session.init(a);
    defer sess.deinit();

    const q1 = "(set-logic QF_LIA)\n(declare-const x Int)\n(assert (> x 0))\n(assert (< x 0))\n(check-sat)";
    const r1 = try sess.runQuery(q1);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.trim(u8, r1, " \r\n\t"), "unsat"));

    const q2 = "(set-logic QF_LIA)\n(declare-const y Int)\n(assert (= y 42))\n(check-sat)";
    const r2 = try sess.runQuery(q2);
    try std.testing.expect(std.mem.startsWith(u8, std.mem.trim(u8, r2, " \r\n\t"), "sat"));
    try std.testing.expectEqual(@as(usize, 2), sess.queries_run);

    var cache = VcCache{ .allocator = a, .root_dir = "/tmp/jig_vc_cache_unit_test", .enabled = true };
    const h = try VcCache.computeHash(a, "test-z3", 5000000, q1);
    cache.put(h, r1);
    const cached = cache.get(h) orelse return error.TestExpectedCacheHit;
    try std.testing.expectEqualStrings(r1, cached);
    try std.testing.expectEqual(@as(usize, 1), cache.hits);
}
