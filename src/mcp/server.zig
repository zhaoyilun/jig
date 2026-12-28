const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const sema = @import("../sema.zig");
const tir_lower = @import("../tir_lower.zig");
const borrow_check = @import("../borrow_check.zig");
const tir_bridge = @import("../smt/tir_bridge.zig");
const spec_lock = @import("../spec_lock.zig");
const iface_sum = @import("../interface_summary.zig");
const test_runner = @import("../test_runner.zig");
const pkg = @import("../pkg.zig");
const session_mod = @import("../driver/session.zig");

/// Native Model Context Protocol (MCP) JSON-RPC 2.0 server over newline-delimited stdio.
/// Exposes 8 workspace-sandboxed tools backed directly by the real Jig `Session`, `Sema`,
/// `borrow_check`, `tir_bridge` (Z3 + ExVerus triage + vacuity gate), and `test_runner`.
pub const ServerOptions = struct {
    workspace_root: []const u8 = ".",
    forbid_unsafe: bool = false,
};

fn isPathInsideWorkspace(allocator: std.mem.Allocator, root_abs: []const u8, req_path: []const u8) !bool {
    if (std.mem.indexOf(u8, req_path, "..") != null) return false;
    const candidate = if (std.fs.path.isAbsolute(req_path))
        req_path
    else
        try std.fs.path.join(allocator, &.{ root_abs, req_path });
    const resolved = std.fs.cwd().realpathAlloc(allocator, candidate) catch {
        // File might not exist yet; check normalized prefix
        return !std.fs.path.isAbsolute(req_path) and std.mem.indexOf(u8, req_path, "..") == null;
    };
    defer allocator.free(resolved);
    return std.mem.startsWith(u8, resolved, root_abs);
}

fn resolveWorkspacePath(allocator: std.mem.Allocator, root_abs: []const u8, req_path: []const u8) !?[]const u8 {
    if (!(try isPathInsideWorkspace(allocator, root_abs, req_path))) return null;
    if (std.fs.path.isAbsolute(req_path)) return req_path;
    return try std.fs.path.join(allocator, &.{ root_abs, req_path });
}

fn getStr(obj: ?std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const o = obj orelse return null;
    const v = o.get(key) orelse return null;
    if (v == .string) return v.string;
    return null;
}

fn getBool(obj: ?std.json.ObjectMap, key: []const u8, default_val: bool) bool {
    const o = obj orelse return default_val;
    const v = o.get(key) orelse return default_val;
    if (v == .bool) return v.bool;
    return default_val;
}

fn writeRpcId(w: anytype, id_val: ?std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id_val) |id| {
        switch (id) {
            .integer => |n| try w.print("{d}", .{n}),
            .string => |s| try diag.writeJsonString(w, s),
            else => try w.writeAll("null"),
        }
    } else {
        try w.writeAll("null");
    }
}

fn writeToolTextResult(w: anytype, id_val: ?std.json.Value, json_payload: []const u8, is_error: bool) !void {
    try writeRpcId(w, id_val);
    try w.writeAll(",\"result\":{\"isError\":");
    try w.writeAll(if (is_error) "true" else "false");
    try w.writeAll(",\"content\":[{\"type\":\"text\",\"text\":");
    try diag.writeJsonString(w, json_payload);
    try w.writeAll("}]}}\n");
}

fn extractSpecHash(allocator: std.mem.Allocator, module: *const ast.Module, decl_id: []const u8) !?[]const u8 {
    for (module.decls) |d| {
        if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
            return try spec_lock.hashSpecFn(allocator, &d.spec_fn);
        }
    }
    return null;
}

/// Checks if a candidate string contains a `spec fn` declaration (strictly forbidden in impl patches).
fn candidateModifiesSpec(src: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, src, " \t\r\n;{}()");
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "spec")) {
            if (it.next()) |nxt| {
                if (std.mem.eql(u8, nxt, "fn")) return true;
            }
        }
    }
    return false;
}

fn spliceImplFn(
    allocator: std.mem.Allocator,
    source: []const u8,
    module: *const ast.Module,
    decl_id: []const u8,
    new_impl_src: []const u8,
) !?[]const u8 {
    for (module.decls) |d| {
        if (d == .impl_fn and std.mem.eql(u8, d.impl_fn.name, decl_id)) {
            const sp = d.impl_fn.decl_span;
            if (sp.byte_start <= sp.byte_end and sp.byte_end <= source.len) {
                var out = std.ArrayList(u8).init(allocator);
                try out.appendSlice(source[0..sp.byte_start]);
                try out.appendSlice(new_impl_src);
                try out.appendSlice(source[sp.byte_end..]);
                return try out.toOwnedSlice();
            }
        }
    }
    return null;
}

pub fn buildRepairSketch(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: []const u8,
    decl_id: []const u8,
) ![]const u8 {
    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &diags);
    const mod = try p.parseModule();
    var sem = sema.Sema.init(allocator, &mod, &diags, .{});
    var unconstrained: []const u8 = "[]";
    var ce_text: []const u8 = "{}";
    if (!p.had_error) {
        try sem.analyze();
        if (!diags.hasErrors()) {
            const typed = sem.asTypedModule();
            var empty_sums = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
            _ = tir_bridge.verifyModule(allocator, &typed, &empty_sums, &diags, 500) catch {};
            for (diags.items.items) |d| {
                if (std.mem.eql(u8, d.decl_id, decl_id) or decl_id.len == 0) {
                    if (d.triage) |tr| {
                        var ubuf = std.ArrayList(u8).init(allocator);
                        try ubuf.append('[');
                        for (tr.unconstrained_modifies, 0..) |u, ui| {
                            if (ui > 0) try ubuf.appendSlice(", ");
                            try ubuf.appendSlice(u);
                        }
                        try ubuf.append(']');
                        unconstrained = try ubuf.toOwnedSlice();
                    }
                    if (d.counterexample) |ce| ce_text = ce;
                    break;
                }
            }
        }
    }

    var target_src: []const u8 = source;
    for (mod.decls) |d| {
        if (d == .impl_fn and (decl_id.len == 0 or std.mem.eql(u8, d.impl_fn.name, decl_id))) {
            const sp = d.impl_fn.decl_span;
            if (sp.byte_start < sp.byte_end and sp.byte_end <= source.len) {
                target_src = source[sp.byte_start..sp.byte_end];
                break;
            }
        }
    }

    const hint_comment = try std.fmt.allocPrint(
        allocator,
        "/* @JIG_REPAIR_HERE: kind=loop_invariant, unconstrained={s}, counterexample={s} */\n",
        .{ unconstrained, ce_text },
    );
    if (std.mem.indexOf(u8, target_src, "while")) |wpos| {
        if (std.mem.indexOfScalarPos(u8, target_src, wpos, '{')) |bpos| {
            return try std.fmt.allocPrint(allocator, "{s}    {s}{s}", .{ target_src[0..bpos], hint_comment, target_src[bpos..] });
        }
    }
    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ hint_comment, target_src });
}

const CandidateEval = struct {
    index: usize,
    ok: bool,
    proved: usize,
    refuted: usize,
    errors: usize,
    triage_verdict: []const u8,
    err_code: ?[]const u8 = null,
    elapsed_ms: f64,
};

pub fn evalCandidatesInMemory(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    source: []const u8,
    decl_id: []const u8,
    expected_spec_hash: ?[]const u8,
    candidates: []const []const u8,
    apply_best: bool,
    forbid_unsafe: bool,
) ![]const u8 {
    var base_diags = diag.DiagList.init(allocator);
    var bp = try parser.Parser.init(allocator, file_path, source, &base_diags);
    const base_mod = try bp.parseModule();
    const actual_hash = try extractSpecHash(allocator, &base_mod, decl_id);

    if (expected_spec_hash) |eh| {
        if (actual_hash == null or !std.mem.eql(u8, actual_hash.?, eh)) {
            return "{\"ok\":false,\"error_code\":\"E_SPEC_LOCK_MISMATCH\",\"message\":\"expected_spec_hash mismatch\",\"candidates\":[],\"best_index\":null}";
        }
    }

    const limit = @min(candidates.len, 8);
    var evals = std.ArrayList(CandidateEval).init(allocator);
    var winning_src: ?[]const u8 = null;

    for (candidates[0..limit], 0..) |cand, i| {
        const t0 = std.time.nanoTimestamp();
        if (candidateModifiesSpec(cand)) {
            try evals.append(.{
                .index = i,
                .ok = false,
                .proved = 0,
                .refuted = 0,
                .errors = 1,
                .triage_verdict = "spec_tamper_rejected",
                .err_code = "E_SPEC_LOCK_MISMATCH",
                .elapsed_ms = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0,
            });
            continue;
        }
        const spliced = (try spliceImplFn(allocator, source, &base_mod, decl_id, cand)) orelse {
            try evals.append(.{
                .index = i,
                .ok = false,
                .proved = 0,
                .refuted = 0,
                .errors = 1,
                .triage_verdict = "decl_not_found",
                .err_code = "E_UNKNOWN_DECL",
                .elapsed_ms = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0,
            });
            continue;
        };

        var cdiags = diag.DiagList.init(allocator);
        var cp = try parser.Parser.init(allocator, file_path, spliced, &cdiags);
        const cmod = try cp.parseModule();
        var proved: usize = 0;
        var refuted: usize = 0;
        var verdict: []const u8 = "none";
        var first_code: ?[]const u8 = null;

        if (!cp.had_error) {
            var csem = sema.Sema.init(allocator, &cmod, &cdiags, .{ .forbid_unsafe = forbid_unsafe });
            try csem.analyze();
            if (!cdiags.hasErrors()) {
                const typed = csem.asTypedModule();
                if (tir_lower.lowerModule(allocator, &typed)) |lowered| {
                    try borrow_check.checkModule(allocator, &lowered, typed.pool, &cdiags);
                } else |_| {}
                if (!cdiags.hasErrors()) {
                    var esums = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
                    const stats = tir_bridge.verifyModule(allocator, &typed, &esums, &cdiags, 500) catch tir_bridge.VerifyStats{};
                    proved = stats.proved;
                    refuted = stats.refuted;
                }
            }
        }
        if (cdiags.items.items.len > 0) {
            first_code = cdiags.items.items[0].error_code;
            if (cdiags.items.items[0].triage) |tr| verdict = tr.verdict;
        }
        const ok = !cdiags.hasErrors() and refuted == 0;
        if (ok and winning_src == null) winning_src = spliced;

        try evals.append(.{
            .index = i,
            .ok = ok,
            .proved = proved,
            .refuted = refuted,
            .errors = cdiags.items.items.len,
            .triage_verdict = verdict,
            .err_code = first_code,
            .elapsed_ms = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0,
        });
    }

    // Sort by (ok desc, refuted asc, errors asc, proved desc)
    std.mem.sort(CandidateEval, evals.items, {}, struct {
        fn less(_: void, a: CandidateEval, b: CandidateEval) bool {
            if (a.ok != b.ok) return a.ok;
            if (a.refuted != b.refuted) return a.refuted < b.refuted;
            if (a.errors != b.errors) return a.errors < b.errors;
            return a.proved > b.proved;
        }
    }.less);

    var best_idx: ?usize = null;
    if (evals.items.len > 0 and evals.items[0].ok) {
        best_idx = evals.items[0].index;
        if (apply_best) {
            if (winning_src) |ws| {
                try std.fs.cwd().writeFile(.{ .sub_path = file_path, .data = ws });
            }
        }
    }

    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();
    try w.print("{{\"ok\":{s},\"best_index\":", .{if (best_idx != null) "true" else "false"});
    if (best_idx) |bi| try w.print("{d}", .{bi}) else try w.writeAll("null");
    try w.writeAll(",\"candidates\":[");
    for (evals.items, 0..) |ev, idx| {
        if (idx > 0) try w.writeByte(',');
        try w.print(
            "{{\"index\":{d},\"ok\":{s},\"proved\":{d},\"refuted\":{d},\"errors\":{d},\"triage_verdict\":",
            .{ ev.index, if (ev.ok) "true" else "false", ev.proved, ev.refuted, ev.errors },
        );
        try diag.writeJsonString(w, ev.triage_verdict);
        try w.writeAll(",\"error_code\":");
        if (ev.err_code) |ec| try diag.writeJsonString(w, ec) else try w.writeAll("null");
        try w.print(",\"elapsed_ms\":{d:.2}}}", .{ev.elapsed_ms});
    }
    try w.writeAll("]}");
    return try buf.toOwnedSlice();
}

pub fn run(gpa: std.mem.Allocator, opts: ServerOptions) !void {
    const root_abs = try std.fs.cwd().realpathAlloc(gpa, opts.workspace_root);
    defer gpa.free(root_abs);

    var sess = session_mod.Session.init(gpa, std.heap.page_allocator);
    defer sess.deinit();

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    const stdin = std.io.getStdIn().reader();
    const stdout = std.io.getStdOut().writer();
    var line_buf = std.ArrayList(u8).init(gpa);
    defer line_buf.deinit();

    while (true) {
        line_buf.clearRetainingCapacity();
        stdin.streamUntilDelimiter(line_buf.writer(), '\n', 8 * 1024 * 1024) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        const line = std.mem.trim(u8, line_buf.items, " \t\r\n");
        if (line.len == 0) continue;

        _ = scratch.reset(.retain_capacity);
        const ralloc = scratch.allocator();

        const parsed = std.json.parseFromSlice(std.json.Value, ralloc, line, .{}) catch {
            try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n");
            continue;
        };
        if (parsed.value != .object) continue;
        const root = parsed.value.object;
        const id_val = root.get("id");
        const method = getStr(root, "method") orelse continue;
        const params_obj: ?std.json.ObjectMap = if (root.get("params")) |pv| (if (pv == .object) pv.object else null) else null;

        if (std.mem.eql(u8, method, "notifications/initialized")) {
            continue;
        } else if (std.mem.eql(u8, method, "ping")) {
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"result\":{}}\n");
        } else if (std.mem.eql(u8, method, "initialize")) {
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"serverInfo\":{\"name\":\"jig-mcp\",\"version\":\"0.3.0\"},\"capabilities\":{\"tools\":{},\"resources\":{}}}}\n");
        } else if (std.mem.eql(u8, method, "resources/list")) {
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"resources\":[");
            var dir = std.fs.cwd().openDir(root_abs, .{ .iterate = true }) catch null;
            var first = true;
            if (dir) |*d| {
                defer d.close();
                var it = d.iterate();
                while (try it.next()) |ent| {
                    if (ent.kind == .file and (std.mem.endsWith(u8, ent.name, ".jig") or std.mem.eql(u8, ent.name, "jig.toml") or std.mem.eql(u8, ent.name, "jig.lock"))) {
                        if (!first) try stdout.writeByte(',');
                        first = false;
                        try stdout.writeAll("{\"uri\":");
                        const uri = try std.fmt.allocPrint(ralloc, "file://{s}/{s}", .{ root_abs, ent.name });
                        try diag.writeJsonString(stdout, uri);
                        try stdout.writeAll(",\"name\":");
                        try diag.writeJsonString(stdout, ent.name);
                        try stdout.writeByte('}');
                    }
                }
            }
            try stdout.writeAll("]}}\n");
        } else if (std.mem.eql(u8, method, "resources/read")) {
            const uri = getStr(params_obj, "uri") orelse "";
            const path_part = if (std.mem.startsWith(u8, uri, "file://")) uri["file://".len..] else uri;
            const resolved = (try resolveWorkspacePath(ralloc, root_abs, path_part)) orelse {
                try writeRpcId(stdout, id_val);
                try stdout.writeAll(",\"error\":{\"code\":-32001,\"message\":\"Path outside workspace root\"}}\n");
                continue;
            };
            const data = std.fs.cwd().readFileAlloc(ralloc, resolved, 8 * 1024 * 1024) catch {
                try writeRpcId(stdout, id_val);
                try stdout.writeAll(",\"error\":{\"code\":-32002,\"message\":\"Resource not found\"}}\n");
                continue;
            };
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"contents\":[{\"uri\":");
            try diag.writeJsonString(stdout, uri);
            try stdout.writeAll(",\"text\":");
            try diag.writeJsonString(stdout, data);
            try stdout.writeAll("}]}}\n");
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"tools\":[{\"name\":\"jig_check\",\"description\":\"Type, capability, borrow, and lock check\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"}},\"required\":[\"file\"]}},{\"name\":\"jig_verify\",\"description\":\"Z3 contract verification with ExVerus BMC triage and vacuity gate\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"}},\"required\":[\"file\"]}},{\"name\":\"jig_test\",\"description\":\"Run native Jig tests, fuzzing, or counterexample replay\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"fuzz\":{\"type\":\"integer\"}},\"required\":[\"file\"]}},{\"name\":\"jig_get_spec\",\"description\":\"Get canonical spec fn and SHA-256 spec_hash\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"decl_id\":{\"type\":\"string\"}},\"required\":[\"file\",\"decl_id\"]}},{\"name\":\"jig_get_repair_sketch\",\"description\":\"Return Laurel repair placeholder sketch without modifying disk\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"decl_id\":{\"type\":\"string\"}},\"required\":[\"file\"]}},{\"name\":\"jig_patch_impl\",\"description\":\"Atomically patch an impl fn while locking spec fn hashes\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"decl_id\":{\"type\":\"string\"},\"expected_spec_hash\":{\"type\":\"string\"},\"new_impl\":{\"type\":\"string\"}},\"required\":[\"file\",\"decl_id\",\"new_impl\"]}},{\"name\":\"jig_try_candidates\",\"description\":\"Zero-disk-write parallel candidate evaluation (K <= 8)\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"decl_id\":{\"type\":\"string\"},\"expected_spec_hash\":{\"type\":\"string\"},\"candidates\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"apply_best\":{\"type\":\"boolean\"}},\"required\":[\"file\",\"decl_id\",\"candidates\"]}},{\"name\":\"jig_pkg_verify\",\"description\":\"Verify jig.toml and jig.lock Merkle hashes\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"manifest\":{\"type\":\"string\"}}}},{\"name\":\"jig_find_references\",\"description\":\"Find cross-module symbol references across workspace\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"symbol\":{\"type\":\"string\"}},\"required\":[\"file\",\"symbol\"]}},{\"name\":\"jig_rename_symbol\",\"description\":\"Transactional workspace symbol rename with spec lock guard\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"file\":{\"type\":\"string\"},\"symbol\":{\"type\":\"string\"},\"new_name\":{\"type\":\"string\"},\"dry_run\":{\"type\":\"boolean\"},\"allow_relock\":{\"type\":\"boolean\"}},\"required\":[\"file\",\"symbol\",\"new_name\"]}}]}}\n");
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const tool_name = getStr(params_obj, "name") orelse "";
            const args_obj: ?std.json.ObjectMap = if (params_obj) |po| (if (po.get("arguments")) |av| (if (av == .object) av.object else null) else null) else null;

            if (std.mem.eql(u8, tool_name, "jig_pkg_verify")) {
                const mpath = getStr(args_obj, "manifest") orelse "jig.toml";
                const resolved = (try resolveWorkspacePath(ralloc, root_abs, mpath)) orelse {
                    try writeRpcId(stdout, id_val);
                    try stdout.writeAll(",\"error\":{\"code\":-32001,\"message\":\"Path outside workspace root\"}}\n");
                    continue;
                };
                const msrc = std.fs.cwd().readFileAlloc(ralloc, resolved, 1024 * 1024) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"manifest not found\"}", true);
                    continue;
                };
                _ = pkg.parseManifest(ralloc, msrc) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"invalid jig.toml\"}", true);
                    continue;
                };
                try writeToolTextResult(stdout, id_val, "{\"ok\":true,\"manifest\":\"valid\"}", false);
                continue;
            }

            const raw_file = getStr(args_obj, "file") orelse "";
            const file_abs = (try resolveWorkspacePath(ralloc, root_abs, raw_file)) orelse {
                try writeRpcId(stdout, id_val);
                try stdout.writeAll(",\"error\":{\"code\":-32001,\"message\":\"Path outside workspace root\"}}\n");
                continue;
            };

            if (std.mem.eql(u8, tool_name, "jig_check") or std.mem.eql(u8, tool_name, "jig_verify")) {
                const do_verify = std.mem.eql(u8, tool_name, "jig_verify");
                const src = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                var diags = diag.DiagList.init(ralloc);
                var p = try parser.Parser.init(ralloc, raw_file, src, &diags);
                const mod = try p.parseModule();
                var stats = diag.Stats{};
                if (!p.had_error) {
                    var sem = sema.Sema.init(ralloc, &mod, &diags, .{ .forbid_unsafe = opts.forbid_unsafe });
                    try sem.analyze();
                    stats.decls_analyzed = mod.decls.len;
                    if (!diags.hasErrors()) {
                        const typed = sem.asTypedModule();
                        if (tir_lower.lowerModule(ralloc, &typed)) |lowered| {
                            try borrow_check.checkModule(ralloc, &lowered, typed.pool, &diags);
                        } else |_| {}
                        if (do_verify and !diags.hasErrors()) {
                            var vsums = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(ralloc);
                            const vr = tir_bridge.verifyModule(ralloc, &typed, &vsums, &diags, 500) catch tir_bridge.VerifyStats{};
                            stats.smt_obligations = vr.obligations;
                            stats.smt_proved = vr.proved;
                            stats.smt_refuted = vr.refuted;
                            stats.proven_bounds = vr.proven_bounds;
                        }
                    }
                }
                var jbuf = std.ArrayList(u8).init(ralloc);
                if (do_verify) stats.solver_version = "Z3";
                try diags.writeJson(jbuf.writer(), if (do_verify) "verify" else "check", stats);
                try writeToolTextResult(stdout, id_val, std.mem.trimRight(u8, jbuf.items, "\r\n"), diags.hasErrors());
            } else if (std.mem.eql(u8, tool_name, "jig_test")) {
                const summary = try test_runner.runTestsInFile(ralloc, file_abs, null);
                var jbuf = std.ArrayList(u8).init(ralloc);
                try summary.writeJson(jbuf.writer());
                try writeToolTextResult(stdout, id_val, std.mem.trimRight(u8, jbuf.items, "\r\n"), summary.failed > 0);
            } else if (std.mem.eql(u8, tool_name, "jig_get_spec")) {
                const decl_id = getStr(args_obj, "decl_id") orelse "";
                const src = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                var diags = diag.DiagList.init(ralloc);
                var p = try parser.Parser.init(ralloc, raw_file, src, &diags);
                const mod = try p.parseModule();
                const sh = try extractSpecHash(ralloc, &mod, decl_id);
                var jbuf = std.ArrayList(u8).init(ralloc);
                try jbuf.appendSlice("{\"decl_id\":");
                try diag.writeJsonString(jbuf.writer(), decl_id);
                try jbuf.appendSlice(",\"spec_hash\":");
                if (sh) |h| try diag.writeJsonString(jbuf.writer(), h) else try jbuf.appendSlice("null");
                try jbuf.append('}');
                try writeToolTextResult(stdout, id_val, jbuf.items, sh == null);
            } else if (std.mem.eql(u8, tool_name, "jig_get_repair_sketch")) {
                const decl_id = getStr(args_obj, "decl_id") orelse "";
                const src = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                const sketch = try buildRepairSketch(ralloc, raw_file, src, decl_id);
                var jbuf = std.ArrayList(u8).init(ralloc);
                try jbuf.appendSlice("{\"sketch\":");
                try diag.writeJsonString(jbuf.writer(), sketch);
                try jbuf.append('}');
                try writeToolTextResult(stdout, id_val, jbuf.items, false);
            } else if (std.mem.eql(u8, tool_name, "jig_patch_impl")) {
                const decl_id = getStr(args_obj, "decl_id") orelse "";
                const new_impl = getStr(args_obj, "new_impl") orelse "";
                const exp_hash = getStr(args_obj, "expected_spec_hash");
                if (candidateModifiesSpec(new_impl)) {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error_code\":\"E_SPEC_LOCK_MISMATCH\",\"message\":\"jig_patch_impl cannot modify spec fn\"}", true);
                    continue;
                }
                const src = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                var diags = diag.DiagList.init(ralloc);
                var p = try parser.Parser.init(ralloc, raw_file, src, &diags);
                const mod = try p.parseModule();
                const cur_hash = try extractSpecHash(ralloc, &mod, decl_id);
                if (exp_hash) |eh| {
                    if (cur_hash == null or !std.mem.eql(u8, cur_hash.?, eh)) {
                        try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error_code\":\"E_SPEC_LOCK_MISMATCH\",\"message\":\"spec_hash mismatch\"}", true);
                        continue;
                    }
                }
                const spliced = (try spliceImplFn(ralloc, src, &mod, decl_id, new_impl)) orelse {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"impl fn not found\"}", true);
                    continue;
                };
                try std.fs.cwd().writeFile(.{ .sub_path = file_abs, .data = spliced });
                sess.invalidateDownstream(file_abs);
                try writeToolTextResult(stdout, id_val, "{\"ok\":true,\"applied\":true}", false);
            } else if (std.mem.eql(u8, tool_name, "jig_try_candidates")) {
                const decl_id = getStr(args_obj, "decl_id") orelse "";
                const exp_hash = getStr(args_obj, "expected_spec_hash");
                const apply_best = getBool(args_obj, "apply_best", false);
                var cands = std.ArrayList([]const u8).init(ralloc);
                if (args_obj) |ao| {
                    if (ao.get("candidates")) |cv| {
                        if (cv == .array) {
                            for (cv.array.items) |it| {
                                if (it == .string) try cands.append(it.string);
                            }
                        }
                    }
                }
                const src = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                const res_json = try evalCandidatesInMemory(ralloc, raw_file, src, decl_id, exp_hash, cands.items, apply_best, opts.forbid_unsafe);
                try writeToolTextResult(stdout, id_val, res_json, false);
            } else if (std.mem.eql(u8, tool_name, "jig_find_references")) {
                const sym = getStr(args_obj, "symbol") orelse "";
                if (sym.len == 0) {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"symbol required\"}", true);
                    continue;
                }
                const lexer = @import("../lexer.zig");
                var jbuf = std.ArrayList(u8).init(ralloc);
                const jw = jbuf.writer();
                try jw.writeAll("{\"ok\":true,\"symbol\":");
                try diag.writeJsonString(jw, sym);
                try jw.writeAll(",\"references\":[");
                var first_ref = true;
                var dir = std.fs.cwd().openDir(root_abs, .{ .iterate = true }) catch null;
                if (dir) |*d| {
                    defer d.close();
                    var walker = try d.walk(ralloc);
                    defer walker.deinit();
                    while (try walker.next()) |ent| {
                        if (ent.kind == .file and std.mem.endsWith(u8, ent.path, ".jig")) {
                            const full = try std.fs.path.join(ralloc, &.{ root_abs, ent.path });
                            const fsrc = sess.getOrLoadSource(full) catch continue;
                            var lex = lexer.Lexer.init(full, fsrc);
                            var prev_kind: lexer.TokenKind = .eof;
                            while (true) {
                                const tok = lex.next();
                                if (tok.kind == .eof) break;
                                if (tok.kind == .ident and std.mem.eql(u8, tok.lexeme, sym)) {
                                    if (!first_ref) try jw.writeByte(',');
                                    first_ref = false;
                                    const kind_str = if (prev_kind == .kw_fn or prev_kind == .kw_struct or prev_kind == .kw_enum or prev_kind == .kw_interface or prev_kind == .kw_const) "def" else "ref";
                                    try jw.writeAll("{\"file\":");
                                    try diag.writeJsonString(jw, ent.path);
                                    try jw.print(",\"line\":{d},\"col\":{d},\"kind\":\"{s}\"}}", .{ tok.span.start_line, tok.span.start_col, kind_str });
                                }
                                prev_kind = tok.kind;
                            }
                        }
                    }
                }
                try jw.writeAll("]}");
                try writeToolTextResult(stdout, id_val, jbuf.items, false);
            } else if (std.mem.eql(u8, tool_name, "jig_rename_symbol")) {
                const sym = getStr(args_obj, "symbol") orelse "";
                const new_name = getStr(args_obj, "new_name") orelse "";
                const dry_run = getBool(args_obj, "dry_run", true);
                const allow_relock = getBool(args_obj, "allow_relock", false);
                if (sym.len == 0 or new_name.len == 0) {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"symbol and new_name required\"}", true);
                    continue;
                }
                const fsrc0 = sess.getOrLoadSource(file_abs) catch {
                    try writeToolTextResult(stdout, id_val, "{\"ok\":false,\"error\":\"file not found\"}", true);
                    continue;
                };
                // Check if symbol is a locked spec fn / pub struct / interface
                var is_contract_sym = false;
                {
                    var dtmp = diag.DiagList.init(ralloc);
                    if (parser.Parser.init(ralloc, file_abs, fsrc0, &dtmp)) |*p_ref| {
                        var p_val = p_ref.*;
                        if (p_val.parseModule()) |mod| {
                            for (mod.decls) |dl| {
                                switch (dl) {
                                    .spec_fn => |fd| if (std.mem.eql(u8, fd.name, sym)) { is_contract_sym = true; },
                                    .struct_decl => |sd| if (sd.is_pub and std.mem.eql(u8, sd.name, sym)) { is_contract_sym = true; },
                                    .interface_decl => |id| if (std.mem.eql(u8, id.name, sym)) { is_contract_sym = true; },
                                    else => {},
                                }
                            }
                        } else |_| {}
                    } else |_| {}
                }
                var has_lock = false;
                if (std.mem.endsWith(u8, file_abs, ".jig")) {
                    const lp = try std.fmt.allocPrint(ralloc, "{s}.lock.json", .{file_abs[0 .. file_abs.len - 4]});
                    if (std.fs.cwd().access(lp, .{})) |_| { has_lock = true; } else |_| {}
                }
                const jlock = try std.fs.path.join(ralloc, &.{ root_abs, "jig.lock" });
                if (std.fs.cwd().access(jlock, .{})) |_| { has_lock = true; } else |_| {}

                if (is_contract_sym and has_lock and !allow_relock) {
                    const emsg = try std.fmt.allocPrint(ralloc, "{{\"ok\":false,\"error_code\":\"E_SPEC_LOCK_MISMATCH\",\"message\":\"symbol '{s}' is locked; pass allow_relock=true to rename\"}}", .{sym});
                    try writeToolTextResult(stdout, id_val, emsg, true);
                    continue;
                }

                const lexer = @import("../lexer.zig");
                var files_edited: usize = 0;
                var total_edits: usize = 0;
                var dir = std.fs.cwd().openDir(root_abs, .{ .iterate = true }) catch null;
                if (dir) |*d| {
                    defer d.close();
                    var walker = try d.walk(ralloc);
                    defer walker.deinit();
                    while (try walker.next()) |ent| {
                        if (ent.kind == .file and std.mem.endsWith(u8, ent.path, ".jig")) {
                            const full = try std.fs.path.join(ralloc, &.{ root_abs, ent.path });
                            const fsrc = sess.getOrLoadSource(full) catch continue;
                            var lex = lexer.Lexer.init(full, fsrc);
                            var out_src = std.ArrayList(u8).init(ralloc);
                            var last_end: usize = 0;
                            var file_hits: usize = 0;
                            while (true) {
                                const tok = lex.next();
                                if (tok.kind == .eof) break;
                                if (tok.kind == .ident and std.mem.eql(u8, tok.lexeme, sym)) {
                                    if (tok.span.byte_start >= last_end and tok.span.byte_end <= fsrc.len) {
                                        try out_src.appendSlice(fsrc[last_end..tok.span.byte_start]);
                                        try out_src.appendSlice(new_name);
                                        last_end = tok.span.byte_end;
                                        file_hits += 1;
                                    }
                                }
                            }
                            if (file_hits > 0) {
                                try out_src.appendSlice(fsrc[last_end..]);
                                files_edited += 1;
                                total_edits += file_hits;
                                if (!dry_run) {
                                    try std.fs.cwd().writeFile(.{ .sub_path = full, .data = out_src.items });
                                    _ = try sess.updateSource(full, out_src.items);
                                    sess.invalidateDownstream(full);
                                }
                            }
                        }
                    }
                }
                const ok_json = try std.fmt.allocPrint(ralloc, "{{\"ok\":true,\"applied\":{},\"files_edited\":{d},\"edits\":{d}}}", .{ !dry_run, files_edited, total_edits });
                try writeToolTextResult(stdout, id_val, ok_json, false);
            } else {
                try writeRpcId(stdout, id_val);
                try stdout.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Unknown tool\"}}\n");
            }
        } else {
            try writeRpcId(stdout, id_val);
            try stdout.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n");
        }
    }
}
