const std = @import("std");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const sema = @import("../sema.zig");
const spec_lock = @import("../spec_lock.zig");
const jir = @import("../jir.zig");
const codegen = @import("../codegen.zig");
const smt = @import("../smt/verifier.zig");

const CachedFile = struct {
    source: []const u8,
    spec_hashes: std.StringHashMap([]const u8),
};

pub fn runStdioServer(allocator: std.mem.Allocator) !void {
    const stdin = std.io.getStdIn().reader();
    const stdout = std.io.getStdOut().writer();
    var cache = std.StringHashMap(CachedFile).init(allocator);

    var line_buf = std.ArrayList(u8).init(allocator);
    while (true) {
        line_buf.clearRetainingCapacity();
        stdin.streamUntilDelimiter(line_buf.writer(), '\n', 4 * 1024 * 1024) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        const line = std.mem.trim(u8, line_buf.items, " \r\t\n");
        if (line.len == 0) continue;

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch {
            try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n");
            continue;
        };
        const root = parsed.value.object;
        const id_val = root.get("id");
        const method_val = root.get("method") orelse continue;
        const method = method_val.string;
        const params_obj = if (root.get("params")) |pv| pv.object else std.json.ObjectMap.init(allocator);

        if (std.mem.eql(u8, method, "shutdown")) {
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"ok\":true}}\n");
            break;
        }

        const start_ms = std.time.milliTimestamp();

        if (eqlMethod(method, "check")) {
            const file = getStr(params_obj, "file") orelse "";
            const src = try getOrLoadSource(allocator, &cache, file);
            var diags = diag.DiagList.init(allocator);
            var p = try parser.Parser.init(allocator, file, src, &diags);
            const module = try p.parseModule();
            var sem = sema.Sema.init(allocator, &module, &diags, .{});
            if (!p.had_error) try sem.analyze();
            try updateSpecCache(allocator, &cache, file, src, &module);
            const elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms));

            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            var jbuf = std.ArrayList(u8).init(allocator);
            try diags.writeJson(jbuf.writer(), "check", .{
                .files_checked = 1,
                .decls_analyzed = sem.decls_analyzed,
                .elapsed_ms = if (elapsed < 0) 0 else elapsed,
            });
            try stdout.writeAll(std.mem.trimRight(u8, jbuf.items, "\r\n"));
            try stdout.writeAll("}\n");
            // note: diags.writeJson already ends with newline, trim not required in JSON
        } else if (eqlMethod(method, "verify")) {
            const file = getStr(params_obj, "file") orelse "";
            const src = try getOrLoadSource(allocator, &cache, file);
            var diags = diag.DiagList.init(allocator);
            var p = try parser.Parser.init(allocator, file, src, &diags);
            const module = try p.parseModule();
            var sem = sema.Sema.init(allocator, &module, &diags, .{});
            if (!p.had_error) try sem.analyze();
            var vs = smt.VerifyStats{};
            if (!diags.hasErrors()) {
                const jm = try jir.lowerFromAst(allocator, &module);
                vs = try smt.verifyModule(allocator, &jm, src, &diags, 500);
            }
            const elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms));

            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            var jbuf = std.ArrayList(u8).init(allocator);
            try diags.writeJson(jbuf.writer(), "verify", .{
                .files_checked = 1,
                .decls_analyzed = sem.decls_analyzed,
                .smt_obligations = vs.obligations,
                .smt_proved = vs.proved,
                .smt_refuted = vs.refuted,
                .elapsed_ms = if (elapsed < 0) 0 else elapsed,
                .solver_version = vs.solver_version,
            });
            try stdout.writeAll(std.mem.trimRight(u8, jbuf.items, "\r\n"));
            try stdout.writeAll("}\n");
        } else if (eqlMethod(method, "get_spec")) {
            const file = getStr(params_obj, "file") orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const src = try getOrLoadSource(allocator, &cache, file);
            var diags = diag.DiagList.init(allocator);
            var p = try parser.Parser.init(allocator, file, src, &diags);
            const module = try p.parseModule();
            var found_hash: ?[]const u8 = null;
            for (module.decls) |d| {
                if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
                    found_hash = try spec_lock.hashSpecFn(allocator, &d.spec_fn);
                }
            }
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"decl_id\":");
            try diag.writeJsonString(stdout, decl_id);
            try stdout.writeAll(",\"spec_hash\":");
            if (found_hash) |fh| {
                try diag.writeJsonString(stdout, fh);
            } else {
                try stdout.writeAll("null");
            }
            try stdout.writeAll("}}\n");
        } else if (eqlMethod(method, "patch_impl")) {
            const file = getStr(params_obj, "file") orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const new_impl = getStr(params_obj, "new_impl_source") orelse "";
            const old_src = try getOrLoadSource(allocator, &cache, file);

            // Snapshot original spec hash before patching
            var diags_before = diag.DiagList.init(allocator);
            var p_before = try parser.Parser.init(allocator, file, old_src, &diags_before);
            const mod_before = try p_before.parseModule();
            var before_hash: ?[]const u8 = null;
            for (mod_before.decls) |d| {
                if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
                    before_hash = try spec_lock.hashSpecFn(allocator, &d.spec_fn);
                }
            }

            const needle = try std.fmt.allocPrint(allocator, "impl fn {s}(", .{decl_id});
            const start_opt = std.mem.indexOf(u8, old_src, needle);
            var applied = false;
            var spec_ok = true;
            if (start_opt) |start_idx| {
                // Find matching closing brace for the impl fn body
                const open_brace = std.mem.indexOfScalarPos(u8, old_src, start_idx, '{');
                if (open_brace) |ob| {
                    var depth: usize = 0;
                    var end_idx: usize = ob;
                    while (end_idx < old_src.len) : (end_idx += 1) {
                        if (old_src[end_idx] == '{') depth += 1;
                        if (old_src[end_idx] == '}') {
                            depth -= 1;
                            if (depth == 0) {
                                end_idx += 1;
                                break;
                            }
                        }
                    }
                    const new_src = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{
                        old_src[0..start_idx],
                        new_impl,
                        old_src[end_idx..],
                    });
                    // Verify spec hash is strictly unchanged
                    var diags_after = diag.DiagList.init(allocator);
                    var p_after = try parser.Parser.init(allocator, file, new_src, &diags_after);
                    const mod_after = try p_after.parseModule();
                    var after_hash: ?[]const u8 = null;
                    for (mod_after.decls) |d| {
                        if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
                            after_hash = try spec_lock.hashSpecFn(allocator, &d.spec_fn);
                        }
                    }
                    if (before_hash != null and after_hash != null) {
                        spec_ok = std.mem.eql(u8, before_hash.?, after_hash.?);
                    }
                    if (spec_ok) {
                        try std.fs.cwd().writeFile(.{ .sub_path = file, .data = new_src });
                        try updateSpecCache(allocator, &cache, file, new_src, &mod_after);
                        applied = true;
                    }
                }
            }
            const elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms));
            try writeRpcHeader(stdout, id_val);
            try stdout.print(
                ",\"result\":{{\"applied\":{s},\"spec_hash_verified\":{s},\"elapsed_ms\":{d:.2}}}}}\n",
                .{ if (applied) "true" else "false", if (spec_ok) "true" else "false", if (elapsed < 0) 0 else elapsed },
            );
        } else if (eqlMethod(method, "build")) {
            const file = getStr(params_obj, "file") orelse "";
            const out_exe = getStr(params_obj, "output") orelse "/tmp/jig_agent_bin";
            const src = try getOrLoadSource(allocator, &cache, file);
            var diags = diag.DiagList.init(allocator);
            var p = try parser.Parser.init(allocator, file, src, &diags);
            const module = try p.parseModule();
            var sem = sema.Sema.init(allocator, &module, &diags, .{});
            if (!p.had_error) try sem.analyze();
            var ok = !diags.hasErrors();
            if (ok) {
                const jm = try jir.lowerFromAst(allocator, &module);
                const zig_code = try codegen.emitZig(allocator, &jm);
                const tmp_zig = try std.fmt.allocPrint(allocator, "/tmp/jig_agent_{d}.zig", .{std.time.milliTimestamp()});
                try std.fs.cwd().writeFile(.{ .sub_path = tmp_zig, .data = zig_code });
                codegen.compileZigToExe(allocator, tmp_zig, out_exe) catch {
                    ok = false;
                };
            }
            const elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms));
            try writeRpcHeader(stdout, id_val);
            try stdout.print(",\"result\":{{\"ok\":{s},\"output\":", .{if (ok) "true" else "false"});
            try diag.writeJsonString(stdout, out_exe);
            try stdout.print(",\"elapsed_ms\":{d:.2}}}}}\n", .{if (elapsed < 0) 0 else elapsed});
        } else {
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n");
        }
    }
}

fn eqlMethod(got: []const u8, short: []const u8) bool {
    if (std.mem.eql(u8, got, short)) return true;
    if (std.mem.startsWith(u8, got, "jig/") and std.mem.eql(u8, got["jig/".len..], short)) return true;
    return false;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v == .string) return v.string;
    return null;
}

fn getOrLoadSource(allocator: std.mem.Allocator, cache: *std.StringHashMap(CachedFile), file: []const u8) ![]const u8 {
    if (cache.get(file)) |cf| return cf.source;
    const src = try std.fs.cwd().readFileAlloc(allocator, file, 8 * 1024 * 1024);
    try cache.put(file, .{ .source = src, .spec_hashes = std.StringHashMap([]const u8).init(allocator) });
    return src;
}

fn updateSpecCache(allocator: std.mem.Allocator, cache: *std.StringHashMap(CachedFile), file: []const u8, src: []const u8, module: *const @import("../ast.zig").Module) !void {
    var hashes = std.StringHashMap([]const u8).init(allocator);
    for (module.decls) |d| {
        if (d == .spec_fn) {
            try hashes.put(d.spec_fn.name, try spec_lock.hashSpecFn(allocator, &d.spec_fn));
        }
    }
    try cache.put(file, .{ .source = src, .spec_hashes = hashes });
}

fn writeRpcHeader(writer: anytype, id_val: ?std.json.Value) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id_val) |iv| {
        switch (iv) {
            .integer => |n| try writer.print("{d}", .{n}),
            .string => |s| try diag.writeJsonString(writer, s),
            else => try writer.writeAll("null"),
        }
    } else {
        try writer.writeAll("null");
    }
}
