const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const sema = @import("../sema.zig");
const spec_lock = @import("../spec_lock.zig");
const jir = @import("../codegen.zig");
const c11_backend = @import("../backend/c11.zig");
const tir_lower = @import("../tir_lower.zig");
const borrow_check = @import("../borrow_check.zig");
const smt = @import("../smt/tir_bridge.zig");
const iface_sum = @import("../interface_summary.zig");
const session_mod = @import("../driver/session.zig");
const mcp_server = @import("../mcp/server.zig");
const mono = @import("../mono.zig");
const loader = @import("../loader.zig");

pub fn runStdioServer(_: std.mem.Allocator) !void {
    // Two-tier allocator invariant (Spec 06 §1.1):
    // - `gpa` backs `cache_alloc` (long-lived sources, spec hashes, verify cache).
    // - `page_allocator` backs `req_arena` (reset via `.reset(.retain_capacity)` after EVERY request).
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    var sess = session_mod.Session.init(gpa.allocator(), std.heap.page_allocator);
    defer sess.deinit();

    const stdin = std.io.getStdIn().reader();
    const stdout = std.io.getStdOut().writer();

    var line_buf = std.ArrayList(u8).init(gpa.allocator());
    defer line_buf.deinit();

    while (true) {
        line_buf.clearRetainingCapacity();
        stdin.streamUntilDelimiter(line_buf.writer(), '\n', 8 * 1024 * 1024) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        const line = std.mem.trim(u8, line_buf.items, " \r\t\n");
        if (line.len == 0) continue;

        // Every RPC request executes inside an isolated, resettable req_arena!
        defer sess.resetRequestArena();
        const ralloc = sess.reqAlloc();

        const parsed = std.json.parseFromSlice(std.json.Value, ralloc, line, .{}) catch {
            try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n");
            continue;
        };
        if (parsed.value != .object) {
            try stdout.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}\n");
            continue;
        }
        const root = parsed.value.object;
        const id_val = root.get("id");
        const method_val = root.get("method") orelse continue;
        if (method_val != .string) continue;
        const method = method_val.string;
        const params_obj = if (root.get("params")) |pv| (if (pv == .object) pv.object else std.json.ObjectMap.init(ralloc)) else std.json.ObjectMap.init(ralloc);

        if (std.mem.eql(u8, method, "shutdown")) {
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"ok\":true}}\n");
            break;
        }

        const start_ns = std.time.nanoTimestamp();

        if (eqlMethod(method, "check")) {
            const file = getFileParam(params_obj) orelse "";
            const forbid_unsafe = getBool(params_obj, "forbid_unsafe") orelse false;
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            const imported = try loadImportedSummaries(&sess, file, &module);
            var sem = sema.Sema.init(ralloc, &module, &diags, .{
                .forbid_unsafe = forbid_unsafe,
                .imported_summaries = &imported,
            });
            if (!p.had_error) {
                try sem.analyze();
                if (!diags.hasErrors()) {
                    const typed = sem.asTypedModule();
                    if (tir_lower.lowerModule(ralloc, &typed)) |lowered| {
                        try borrow_check.checkModule(ralloc, &lowered, typed.pool, &diags);
                    } else |_| {}
                }
            }
            const elapsed = elapsedMs(start_ns);

            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            var jbuf = std.ArrayList(u8).init(ralloc);
            try diags.writeJson(jbuf.writer(), "check", .{
                .files_checked = 1,
                .decls_analyzed = sem.decls_analyzed,
                .elapsed_ms = elapsed,
            });
            try stdout.writeAll(std.mem.trimRight(u8, jbuf.items, "\r\n"));
            try stdout.writeAll("}\n");
        } else if (eqlMethod(method, "verify")) {
            const file = getFileParam(params_obj) orelse "";
            const timeout_ms: u32 = if (getInt(params_obj, "timeout_ms")) |t| @intCast(@max(t, 100)) else sess.default_timeout_ms;
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            const imported = try loadImportedSummaries(&sess, file, &module);
            var sem = sema.Sema.init(ralloc, &module, &diags, .{
                .imported_summaries = &imported,
            });
            if (!p.had_error) {
                try sem.analyze();
                if (!diags.hasErrors()) {
                    const typed = sem.asTypedModule();
                    if (tir_lower.lowerModule(ralloc, &typed)) |lowered| {
                        try borrow_check.checkModule(ralloc, &lowered, typed.pool, &diags);
                    } else |_| {}
                }
            }

            var vs = smt.VerifyStats{};
            if (!diags.hasErrors()) {
                // Compute module-level composite (body_hash, spec_hash) for fast incremental cache hits.
                const mod_body_hash = session_mod.hashBytes(src);
                const mod_spec_hash = try computeAllSpecsDigest(ralloc, &module);
                if (sess.getVerifyCache(file, "__module__", mod_body_hash, mod_spec_hash, true)) |cached| {
                    vs.obligations = cached.obligations;
                    vs.proved = cached.proved;
                    vs.refuted = cached.refuted;
                    vs.proven_bounds = cached.proven_bounds;
                    vs.solver_version = cached.solver_version;
                    if (!cached.ok) {
                        const code = cached.diag_code orelse "E_SMT_POSTCONDITION_FAILED";
                        const msg = cached.diag_msg orelse "verification obligation refuted by Z3";
                        const decl_id = cached.diag_decl_id orelse "<module>";
                        if (cached.counterexample_json) |ce_json| {
                            try diags.addWithCounterexample(decl_id, code, .{
                                .file = file,
                                .start_line = cached.diag_line,
                                .start_col = cached.diag_col,
                                .end_line = cached.diag_line,
                                .end_col = cached.diag_col,
                            }, msg, &.{}, "", ce_json);
                        } else {
                            try diags.add(decl_id, code, .{
                                .file = file,
                                .start_line = cached.diag_line,
                                .start_col = cached.diag_col,
                                .end_line = cached.diag_line,
                                .end_col = cached.diag_col,
                            }, msg, &.{}, "");
                        }
                    }
                } else {
                    // Cache miss: run real Z3 verification (zero mocks!).
                    const typed_v = sem.asTypedModule();
                    vs = try smt.verifyModule(ralloc, &typed_v, &imported, &diags, timeout_ms);
                    var d_code: ?[]const u8 = null;
                    var d_msg: ?[]const u8 = null;
                    var d_decl: ?[]const u8 = null;
                    var d_line: u32 = 1;
                    var d_col: u32 = 1;
                    var d_ce: ?[]const u8 = null;
                    if (diags.hasErrors() and diags.items.items.len > 0) {
                        const first = diags.items.items[0];
                        d_code = first.error_code;
                        d_msg = first.message;
                        d_decl = first.decl_id;
                        d_line = @intCast(first.span.start_line);
                        d_col = @intCast(first.span.start_col);
                        d_ce = first.counterexample;
                    }
                    try sess.putVerifyCache(file, "__module__", .{
                        .body_hash = mod_body_hash,
                        .spec_hash = mod_spec_hash,
                        .has_spec = true,
                        .ok = !diags.hasErrors(),
                        .obligations = vs.obligations,
                        .proved = vs.proved,
                        .refuted = vs.refuted,
                        .proven_bounds = vs.proven_bounds,
                        .solver_version = vs.solver_version orelse "",
                        .diag_code = d_code,
                        .diag_msg = d_msg,
                        .diag_decl_id = d_decl,
                        .diag_line = d_line,
                        .diag_col = d_col,
                        .counterexample_json = d_ce,
                    });
                }
            }
            const elapsed = elapsedMs(start_ns);

            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            var jbuf = std.ArrayList(u8).init(ralloc);
            try diags.writeJson(jbuf.writer(), "verify", .{
                .files_checked = 1,
                .decls_analyzed = sem.decls_analyzed,
                .smt_obligations = vs.obligations,
                .smt_proved = vs.proved,
                .smt_refuted = vs.refuted,
                .proven_bounds = vs.proven_bounds,
                .elapsed_ms = elapsed,
                .solver_version = vs.solver_version,
            });
            try stdout.writeAll(std.mem.trimRight(u8, jbuf.items, "\r\n"));
            try stdout.writeAll("}\n");
        } else if (eqlMethod(method, "get_spec")) {
            const file = getFileParam(params_obj) orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            var found_spec: ?ast.FnDecl = null;
            for (module.decls) |d| {
                if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
                    found_spec = d.spec_fn;
                    break;
                }
            }
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"decl_id\":");
            try diag.writeJsonString(stdout, decl_id);
            try stdout.writeAll(",\"spec_hash\":");
            if (found_spec) |sf| {
                const fh = try spec_lock.hashSpecFn(ralloc, &sf);
                try diag.writeJsonString(stdout, fh);
                try stdout.writeAll(",\"caps\":[");
                for (sf.caps, 0..) |c, i| {
                    if (i > 0) try stdout.writeByte(',');
                    try diag.writeJsonString(stdout, c);
                }
                try stdout.writeAll("]");
            } else {
                try stdout.writeAll("null,\"caps\":[]");
            }
            try stdout.writeAll("}}\n");
        } else if (eqlMethod(method, "get_context_slice")) {
            const file = getFileParam(params_obj) orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            const imported = try loadImportedSummaries(&sess, file, &module);

            var target_impl: ?ast.FnDecl = null;
            var target_spec: ?ast.FnDecl = null;
            for (module.decls) |d| {
                if (d == .impl_fn and std.mem.eql(u8, d.impl_fn.name, decl_id)) target_impl = d.impl_fn;
                if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) target_spec = d.spec_fn;
            }

            const spec_hash: ?[]const u8 = if (target_spec) |sf| try spec_lock.hashSpecFn(ralloc, &sf) else null;
            const excerpt: []const u8 = if (target_impl) |im| blk: {
                const bs = im.decl_span.byte_start;
                const be = im.decl_span.byte_end;
                if (be > bs and be <= src.len) break :blk src[bs..be];
                break :blk "";
            } else "";

            // Collect directly called local spec_fns & imported ModuleInterfaceSummary.specs (NEVER callee impl bodies!)
            var called = std.StringHashMap(void).init(ralloc);
            if (target_impl) |im| {
                collectCallsInStmts(im.body, &called);
            }

            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"target_decl_id\":");
            try diag.writeJsonString(stdout, decl_id);
            try stdout.writeAll(",\"spec_hash\":");
            if (spec_hash) |sh| try diag.writeJsonString(stdout, sh) else try stdout.writeAll("null");
            try stdout.writeAll(",\"dependencies\":[");

            var dep_count: usize = 0;
            // Local spec_fns (include target's own spec_fn first if present)
            for (module.decls) |d| {
                if (d == .spec_fn) {
                    const sf = d.spec_fn;
                    const is_self = std.mem.eql(u8, sf.name, decl_id);
                    const is_called = called.contains(sf.name);
                    if (is_self or is_called) {
                        if (dep_count > 0) try stdout.writeByte(',');
                        dep_count += 1;
                        const sig_excerpt = sliceDeclSource(src, sf.decl_span, sf.name);
                        try stdout.writeAll("{\"decl_id\":");
                        try diag.writeJsonString(stdout, sf.name);
                        try stdout.writeAll(",\"kind\":\"spec_fn\",\"caps\":[");
                        for (sf.caps, 0..) |c, ci| {
                            if (ci > 0) try stdout.writeByte(',');
                            try diag.writeJsonString(stdout, c);
                        }
                        try stdout.writeAll("],\"signature\":");
                        try diag.writeJsonString(stdout, sig_excerpt);
                        try stdout.writeByte('}');
                    }
                } else if (d == .struct_decl) {
                    const st = d.struct_decl;
                    if (dep_count > 0) try stdout.writeByte(',');
                    dep_count += 1;
                    try stdout.writeAll("{\"decl_id\":");
                    try diag.writeJsonString(stdout, st.name);
                    try stdout.writeAll(",\"kind\":\"struct\",\"caps\":[],\"signature\":");
                    try diag.writeJsonString(stdout, sliceDeclSource(src, st.decl_span, st.name));
                    try stdout.writeByte('}');
                }
            }
            // Imported opaque specs called by target
            var cit = called.keyIterator();
            while (cit.next()) |ck| {
                if (std.mem.indexOfScalar(u8, ck.*, '.')) |dot| {
                    const alias = ck.*[0..dot];
                    const sym = ck.*[dot + 1 ..];
                    if (imported.get(alias)) |isum| {
                        if (isum.hasSpec(sym)) |ss| {
                            if (dep_count > 0) try stdout.writeByte(',');
                            dep_count += 1;
                            const sig_str = try std.fmt.allocPrint(ralloc, "spec fn {s}.{s}(...) -> {s};", .{ alias, sym, ss.ret_type_canonical });
                            try stdout.writeAll("{\"decl_id\":");
                            try diag.writeJsonString(stdout, ck.*);
                            try stdout.writeAll(",\"kind\":\"spec_fn\",\"caps\":[");
                            for (ss.caps, 0..) |c, ci| {
                                if (ci > 0) try stdout.writeByte(',');
                                try diag.writeJsonString(stdout, c);
                            }
                            try stdout.writeAll("],\"signature\":");
                            try diag.writeJsonString(stdout, sig_str);
                            try stdout.writeByte('}');
                        }
                    }
                }
            }

            try stdout.writeAll("],\"source_excerpt\":");
            try diag.writeJsonString(stdout, excerpt);
            try stdout.writeAll("}}\n");
        } else if (eqlMethod(method, "patch_impl")) {
            const file = getFileParam(params_obj) orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const new_impl = getStr(params_obj, "new_impl_source") orelse getStr(params_obj, "new_body_source") orelse "";
            const expected_spec_hash = getStr(params_obj, "expected_spec_hash");
            const res = try applySinglePatch(&sess, file, decl_id, new_impl, expected_spec_hash);
            const elapsed = elapsedMs(start_ns);
            try writeRpcHeader(stdout, id_val);
            try stdout.print(
                ",\"result\":{{\"applied\":{s},\"spec_hash_verified\":{s},\"spec_hash\":",
                .{ if (res.applied) "true" else "false", if (res.spec_hash_verified) "true" else "false" },
            );
            if (res.spec_hash) |sh| try diag.writeJsonString(stdout, sh) else try stdout.writeAll("null");
            try stdout.print(",\"diagnostics\":[", .{});
            if (res.err_code) |ec| {
                try stdout.writeAll("{\"error_code\":");
                try diag.writeJsonString(stdout, ec);
                try stdout.writeAll(",\"message\":");
                try diag.writeJsonString(stdout, res.err_msg orelse "");
                try stdout.writeByte('}');
            }
            try stdout.print("],\"elapsed_ms\":{d:.2}}}}}\n", .{elapsed});
        } else if (eqlMethod(method, "patch_batch")) {
            const patches_val = params_obj.get("patches");
            var applied = false;
            var spec_ok = true;
            var err_code: ?[]const u8 = null;
            var err_msg: ?[]const u8 = null;
            var files_modified = std.ArrayList([]const u8).init(ralloc);

            if (patches_val != null and patches_val.? == .array) {
                const items = patches_val.?.array.items;
                var overlays = std.StringHashMap([]const u8).init(ralloc);
                var overlay_order = std.ArrayList([]const u8).init(ralloc);

                var batch_ok = true;
                for (items) |item| {
                    if (item != .object) {
                        batch_ok = false;
                        err_code = "E_SYNTAX";
                        err_msg = "patch item must be an object";
                        break;
                    }
                    const p_obj = item.object;
                    const p_file = getStr(p_obj, "file") orelse "";
                    const p_decl = getStr(p_obj, "decl_id") orelse "";
                    const p_src = getStr(p_obj, "new_impl_source") orelse getStr(p_obj, "new_body_source") orelse "";
                    const p_hash = getStr(p_obj, "expected_spec_hash");

                    const cur_src = overlays.get(p_file) orelse (sess.getOrLoadSource(p_file) catch {
                        batch_ok = false;
                        err_code = "E_UNKNOWN_DECL";
                        err_msg = "failed to read target file";
                        break;
                    });
                    const pres = try validateAndSplice(&sess, p_file, cur_src, p_decl, p_src, p_hash);
                    if (!pres.applied) {
                        batch_ok = false;
                        spec_ok = pres.spec_hash_verified;
                        err_code = pres.err_code;
                        err_msg = pres.err_msg;
                        break;
                    }
                    if (!overlays.contains(p_file)) try overlay_order.append(p_file);
                    try overlays.put(p_file, pres.new_source.?);
                }

                // Commit ALL staged files atomically ONLY if every single patch validated cleanly!
                if (batch_ok) {
                    for (overlay_order.items) |fp| {
                        const data = overlays.get(fp).?;
                        try atomicWriteFile(&sess, fp, data);
                        _ = try sess.updateSource(fp, data);
                        try files_modified.append(fp);
                    }
                    applied = true;
                }
            }
            const elapsed = elapsedMs(start_ns);
            try writeRpcHeader(stdout, id_val);
            try stdout.print(
                ",\"result\":{{\"applied\":{s},\"spec_hash_verified\":{s},\"files_modified\":[",
                .{ if (applied) "true" else "false", if (spec_ok) "true" else "false" },
            );
            for (files_modified.items, 0..) |fm, i| {
                if (i > 0) try stdout.writeByte(',');
                try diag.writeJsonString(stdout, fm);
            }
            try stdout.writeAll("],\"diagnostics\":[");
            if (err_code) |ec| {
                try stdout.writeAll("{\"error_code\":");
                try diag.writeJsonString(stdout, ec);
                try stdout.writeAll(",\"message\":");
                try diag.writeJsonString(stdout, err_msg orelse "");
                try stdout.writeByte('}');
            }
            try stdout.print("],\"elapsed_ms\":{d:.2}}}}}\n", .{elapsed});
        } else if (eqlMethod(method, "lock_specs")) {
            const file = getFileParam(params_obj) orelse "";
            const out_path = getStr(params_obj, "output_path") orelse getStr(params_obj, "lockfile_path") orelse "specs.lock.json";
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            const ok = !p.had_error;
            if (ok) {
                _ = try spec_lock.writeLockManifest(ralloc, &module, out_path);
            }
            try writeRpcHeader(stdout, id_val);
            try stdout.print(",\"result\":{{\"ok\":{s},\"lockfile_path\":", .{if (ok) "true" else "false"});
            try diag.writeJsonString(stdout, out_path);
            try stdout.writeAll("}}\n");
        } else if (eqlMethod(method, "build")) {
            const file = getStr(params_obj, "entry_file") orelse getFileParam(params_obj) orelse "";
            const out_exe = getStr(params_obj, "output_path") orelse getStr(params_obj, "output") orelse "/tmp/jig_agent_bin";
            const src = try sess.getOrLoadSource(file);
            var diags = diag.DiagList.init(ralloc);
            var p = try parser.Parser.init(ralloc, file, src, &diags);
            const module = try p.parseModule();
            const imported = try loadImportedSummaries(&sess, file, &module);
            var sem = sema.Sema.init(ralloc, &module, &diags, .{
                .imported_summaries = &imported,
            });
            if (!p.had_error) {
                try sem.analyze();
                if (!diags.hasErrors()) {
                    const typed = sem.asTypedModule();
                    if (tir_lower.lowerModule(ralloc, &typed)) |lowered| {
                        try borrow_check.checkModule(ralloc, &lowered, typed.pool, &diags);
                    } else |_| {}
                }
            }
            var ok = !diags.hasErrors();
            if (ok) {
                const typed = sem.asTypedModule();
                const lowered = try tir_lower.lowerModule(ralloc, &typed);
                const mono_mod = if (module.imports.len == 0)
                    try mono.monomorphize(ralloc, &lowered.tir_mod, typed.pool, &diags)
                else blk: {
                    var visited = std.StringHashMap(void).init(ralloc);
                    var units = std.ArrayList(mono.ModuleUnit).init(ralloc);
                    const extern_fns = std.ArrayList(mono.ExternFnSpec).init(ralloc);
                    const norm_root = try std.fs.path.resolve(ralloc, &.{file});
                    try visited.put(norm_root, {});
                    const root_dir = std.fs.path.dirname(norm_root) orelse ".";
                    var root_aliases = std.ArrayList(mono.ImportAlias).init(ralloc);
                    var queue = std.ArrayList([]const u8).init(ralloc);
                    for (module.imports) |imp| {
                        const cp = try loader.resolveImportPath(ralloc, root_dir, imp.path);
                        try root_aliases.append(.{ .alias = imp.alias, .target_module_id = std.fs.path.stem(cp) });
                        try queue.append(cp);
                    }
                    var qi: usize = 0;
                    while (qi < queue.items.len) : (qi += 1) {
                        const cur = queue.items[qi];
                        const cnorm = try std.fs.path.resolve(ralloc, &.{cur});
                        if (visited.contains(cnorm)) continue;
                        try visited.put(cnorm, {});
                        const csrc = sess.getOrLoadSource(cur) catch continue;
                        var cd = diag.DiagList.init(ralloc);
                        var cp_parser = try parser.Parser.init(ralloc, cur, csrc, &cd);
                        const cmod = try cp_parser.parseModule();
                        const cdir = std.fs.path.dirname(cnorm) orelse ".";
                        var caliases = std.ArrayList(mono.ImportAlias).init(ralloc);
                        for (cmod.imports) |ci| {
                            const gcp = try loader.resolveImportPath(ralloc, cdir, ci.path);
                            try caliases.append(.{ .alias = ci.alias, .target_module_id = std.fs.path.stem(gcp) });
                            try queue.append(gcp);
                        }
                        const csums = try loadImportedSummaries(&sess, cur, &cmod);
                        const cmod_ptr = try ralloc.create(ast.Module);
                        cmod_ptr.* = cmod;
                        const csem_ptr = try ralloc.create(sema.Sema);
                        csem_ptr.* = sema.Sema.init(ralloc, cmod_ptr, &cd, .{
                            .imported_summaries = &csums,
                            .shared_pool = typed.pool,
                        });
                        csem_ptr.analyze() catch {};
                        const ctyped = csem_ptr.asTypedModule();
                        const clow = try tir_lower.lowerModule(ralloc, &ctyped);
                        const ctir_ptr = try ralloc.create(@import("../tir.zig").TirModule);
                        ctir_ptr.* = clow.tir_mod;
                        try units.append(.{
                            .module_id = ctir_ptr.module_id,
                            .source_file = cur,
                            .tir_mod = ctir_ptr,
                            .import_aliases = try caliases.toOwnedSlice(),
                        });
                    }
                    const rtir_ptr = try ralloc.create(@import("../tir.zig").TirModule);
                    rtir_ptr.* = lowered.tir_mod;
                    try units.append(.{
                        .module_id = rtir_ptr.module_id,
                        .source_file = file,
                        .tir_mod = rtir_ptr,
                        .import_aliases = try root_aliases.toOwnedSlice(),
                    });
                    break :blk try mono.monomorphizeModules(ralloc, rtir_ptr.module_id, units.items, extern_fns.items, typed.pool, &diags);
                };
                const c_code = try c11_backend.emitC11FromMono(ralloc, &mono_mod, typed.pool);
                const tmp_c = try std.fmt.allocPrint(ralloc, "/tmp/jig_agent_{d}.c", .{std.time.milliTimestamp()});
                try std.fs.cwd().writeFile(.{ .sub_path = tmp_c, .data = c_code });
                defer std.fs.cwd().deleteFile(tmp_c) catch {};
                c11_backend.compileCToExe(ralloc, tmp_c, out_exe) catch {
                    ok = false;
                };
            }
            const elapsed = elapsedMs(start_ns);
            try writeRpcHeader(stdout, id_val);
            try stdout.print(",\"result\":{{\"ok\":{s},\"output\":", .{if (ok) "true" else "false"});
            try diag.writeJsonString(stdout, out_exe);
            try stdout.print(",\"elapsed_ms\":{d:.2}}}}}\n", .{elapsed});
        } else if (eqlMethod(method, "get_repair_sketch")) {
            const file = getFileParam(params_obj) orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const src = sess.getOrLoadSource(file) catch "";
            const sketch = try mcp_server.buildRepairSketch(ralloc, file, src, decl_id);
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":{\"sketch\":");
            try diag.writeJsonString(stdout, sketch);
            try stdout.writeAll("}}\n");
        } else if (eqlMethod(method, "try_candidates")) {
            const file = getFileParam(params_obj) orelse "";
            const decl_id = getStr(params_obj, "decl_id") orelse "";
            const exp_hash = getStr(params_obj, "expected_spec_hash");
            const apply_best = if (params_obj.get("apply_best")) |v| (v == .bool and v.bool) else false;
            var cands = std.ArrayList([]const u8).init(ralloc);
            if (params_obj.get("candidates")) |cv| {
                if (cv == .array) {
                    for (cv.array.items) |it| {
                        if (it == .string) try cands.append(it.string);
                    }
                }
            }
            const src = sess.getOrLoadSource(file) catch "";
            const res_json = try mcp_server.evalCandidatesInMemory(ralloc, file, src, decl_id, exp_hash, cands.items, apply_best, false);
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            try stdout.writeAll(res_json);
            try stdout.writeAll("}\n");
        } else if (std.mem.eql(u8, method, "jig/test")) {
            const file = getStr(params_obj, "file") orelse "";
            const summary = try @import("../test_runner.zig").runTestsInFile(ralloc, file, getStr(params_obj, "filter"));
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"result\":");
            var jbuf = std.ArrayList(u8).init(ralloc);
            try summary.writeJson(jbuf.writer());
            const trimmed = std.mem.trimRight(u8, jbuf.items, "\r\n");
            try stdout.writeAll(trimmed);
            try stdout.writeAll("}\n");
        } else {
            try writeRpcHeader(stdout, id_val);
            try stdout.writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n");
        }
    }
}

const PatchResult = struct {
    applied: bool,
    spec_hash_verified: bool,
    spec_hash: ?[]const u8 = null,
    new_source: ?[]const u8 = null,
    err_code: ?[]const u8 = null,
    err_msg: ?[]const u8 = null,
};

fn applySinglePatch(
    sess: *session_mod.Session,
    file: []const u8,
    decl_id: []const u8,
    new_impl: []const u8,
    expected_spec_hash: ?[]const u8,
) !PatchResult {
    const old_src = sess.getOrLoadSource(file) catch {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_UNKNOWN_DECL", .err_msg = "failed to read source file" };
    };
    const res = try validateAndSplice(sess, file, old_src, decl_id, new_impl, expected_spec_hash);
    if (res.applied) {
        try atomicWriteFile(sess, file, res.new_source.?);
        _ = try sess.updateSource(file, res.new_source.?);
    }
    return res;
}

/// AST-span splice + full spec-lock invariant & anti-injection check (Spec 06 §2.2).
fn validateAndSplice(
    sess: *session_mod.Session,
    file: []const u8,
    old_src: []const u8,
    decl_id: []const u8,
    new_impl: []const u8,
    expected_spec_hash: ?[]const u8,
) !PatchResult {
    const ralloc = sess.reqAlloc();
    var diags_before = diag.DiagList.init(ralloc);
    var p_before = try parser.Parser.init(ralloc, file, old_src, &diags_before);
    const mod_before = p_before.parseModule() catch {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_SYNTAX", .err_msg = "existing file failed to parse" };
    };
    if (p_before.had_error) {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_SYNTAX", .err_msg = "existing file has syntax errors" };
    }

    // Snapshot ALL spec_fn hashes before patching.
    var before_specs = std.StringHashMap([]const u8).init(ralloc);
    var target_span: ?diag.Span = null;
    for (mod_before.decls) |d| {
        if (d == .spec_fn) {
            try before_specs.put(d.spec_fn.name, try spec_lock.hashSpecFn(ralloc, &d.spec_fn));
        } else if (d == .impl_fn and std.mem.eql(u8, d.impl_fn.name, decl_id)) {
            target_span = d.impl_fn.decl_span;
        }
    }

    const span = target_span orelse {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_UNKNOWN_DECL", .err_msg = "target impl fn not found in AST" };
    };
    if (span.byte_end <= span.byte_start or span.byte_end > old_src.len) {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_SYNTAX", .err_msg = "invalid AST decl_span for target impl fn" };
    }

    if (expected_spec_hash) |eh| {
        if (before_specs.get(decl_id)) |bh| {
            if (!std.mem.eql(u8, bh, eh)) {
                return .{ .applied = false, .spec_hash_verified = false, .spec_hash = bh, .err_code = "E_SPEC_LOCK_MISMATCH", .err_msg = "expected_spec_hash does not match current locked spec" };
            }
        }
    }

    // Splice using exact AST byte span (immune to generics, methods, braces in strings/comments!).
    const new_src = try std.fmt.allocPrint(ralloc, "{s}{s}{s}", .{
        old_src[0..span.byte_start],
        new_impl,
        old_src[span.byte_end..],
    });

    var diags_after = diag.DiagList.init(ralloc);
    var p_after = try parser.Parser.init(ralloc, file, new_src, &diags_after);
    const mod_after = p_after.parseModule() catch {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_SYNTAX", .err_msg = "patched source failed to parse" };
    };
    if (p_after.had_error) {
        return .{ .applied = false, .spec_hash_verified = true, .err_code = "E_SYNTAX", .err_msg = "patched source has syntax errors" };
    }

    // Anti-injection check: exact same declaration count (prevents sneaking extra spec_fn or unsafe var!).
    if (mod_after.decls.len != mod_before.decls.len) {
        return .{ .applied = false, .spec_hash_verified = false, .err_code = "E_SPEC_LOCK_MISMATCH", .err_msg = "patch must replace strictly the target impl fn without adding or removing declarations" };
    }

    // Verify EVERY spec_fn hash is bit-for-bit unchanged.
    var after_spec_count: usize = 0;
    for (mod_after.decls) |d| {
        if (d == .spec_fn) {
            after_spec_count += 1;
            const ah = try spec_lock.hashSpecFn(ralloc, &d.spec_fn);
            const bh = before_specs.get(d.spec_fn.name) orelse {
                return .{ .applied = false, .spec_hash_verified = false, .err_code = "E_SPEC_LOCK_MISMATCH", .err_msg = "patch introduced a new spec fn" };
            };
            if (!std.mem.eql(u8, bh, ah)) {
                return .{ .applied = false, .spec_hash_verified = false, .spec_hash = ah, .err_code = "E_SPEC_LOCK_MISMATCH", .err_msg = "patch modified a locked spec fn hash" };
            }
        }
    }
    if (after_spec_count != before_specs.count()) {
        return .{ .applied = false, .spec_hash_verified = false, .err_code = "E_SPEC_LOCK_MISMATCH", .err_msg = "patch removed a locked spec fn" };
    }

    return .{
        .applied = true,
        .spec_hash_verified = true,
        .spec_hash = before_specs.get(decl_id),
        .new_source = new_src,
    };
}

fn atomicWriteFile(sess: *session_mod.Session, file_path: []const u8, data: []const u8) !void {
    const tmp_path = try sess.nextTmpPath(file_path);
    try std.fs.cwd().writeFile(.{ .sub_path = tmp_path, .data = data });
    try std.posix.rename(tmp_path, file_path);
}

fn computeAllSpecsDigest(alloc: std.mem.Allocator, module: *const ast.Module) ![32]u8 {
    var buf = std.ArrayList(u8).init(alloc);
    for (module.decls) |d| {
        if (d == .spec_fn) {
            const h = try spec_lock.hashSpecFn(alloc, &d.spec_fn);
            try buf.appendSlice(d.spec_fn.name);
            try buf.append('=');
            try buf.appendSlice(h);
            try buf.append(';');
        }
    }
    return session_mod.hashBytes(buf.items);
}

fn loadImportedSummaries(
    sess: *session_mod.Session,
    file_path: []const u8,
    module: *const ast.Module,
) !std.StringHashMap(iface_sum.ModuleInterfaceSummary) {
    const ralloc = sess.reqAlloc();
    var map = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(ralloc);
    const mod_dir = std.fs.path.dirname(file_path) orelse ".";
    for (module.imports) |imp| {
        const imp_path = @import("../loader.zig").resolveImportPath(ralloc, mod_dir, imp.path) catch continue;
        const imp_src = sess.getOrLoadSource(imp_path) catch continue;
        var dummy = diag.DiagList.init(ralloc);
        var ip = parser.Parser.init(ralloc, imp_path, imp_src, &dummy) catch continue;
        const imod = ip.parseModule() catch continue;
        const isum = iface_sum.buildSummary(ralloc, &imod) catch continue;
        try map.put(imp.alias, isum);
    }
    return map;
}

fn sliceDeclSource(src: []const u8, sp: diag.Span, fallback: []const u8) []const u8 {
    if (sp.byte_end > sp.byte_start and sp.byte_end <= src.len) return src[sp.byte_start..sp.byte_end];
    return fallback;
}

fn collectCallsInExpr(e: *const ast.Expr, out: *std.StringHashMap(void)) void {
    switch (e.*) {
        .call => |c| {
            out.put(c.callee, {}) catch {};
            for (c.args) |a| collectCallsInExpr(a, out);
        },
        .binary => |b| {
            collectCallsInExpr(b.left, out);
            collectCallsInExpr(b.right, out);
        },
        .unary => |u| collectCallsInExpr(u.operand, out),
        .as_expr => |ae| collectCallsInExpr(ae.value, out),
        .try_expr => |te| collectCallsInExpr(te.operand, out),
        .catch_expr => |ce| {
            collectCallsInExpr(ce.operand, out);
            if (ce.fallback_expr) |fe| collectCallsInExpr(fe, out);
            collectCallsInStmts(ce.fallback_stmts, out);
        },
        .field => |f| collectCallsInExpr(f.object, out),
        .index => |ix| {
            collectCallsInExpr(ix.object, out);
            collectCallsInExpr(ix.idx, out);
        },
        .slice_expr => |se| {
            collectCallsInExpr(se.object, out);
            collectCallsInExpr(se.start, out);
            collectCallsInExpr(se.end, out);
        },
        .struct_init => |si| {
            for (si.fields) |fi| collectCallsInExpr(fi.value, out);
        },
        .array_lit => |al| {
            for (al.elems) |el| collectCallsInExpr(el, out);
        },
        .match_expr => |me| {
            collectCallsInExpr(me.subject, out);
            for (me.arms) |arm| {
                if (arm.body_expr) |be| collectCallsInExpr(be, out);
                collectCallsInStmts(arm.body_stmts, out);
            }
        },
        .variant_lit => |vl| {
            if (vl.payload) |p| collectCallsInExpr(p, out);
        },
        else => {},
    }
}

fn collectCallsInStmts(stmts: []const *ast.Stmt, out: *std.StringHashMap(void)) void {
    for (stmts) |s| {
        switch (s.*) {
            .let_stmt => |ls| collectCallsInExpr(ls.value, out),
            .var_stmt => |vs| collectCallsInExpr(vs.value, out),
            .assign_stmt => |a| {
                collectCallsInExpr(a.target, out);
                collectCallsInExpr(a.value, out);
            },
            .return_stmt => |rs| {
                if (rs.value) |v| collectCallsInExpr(v, out);
            },
            .expr_stmt => |es| collectCallsInExpr(es.expr, out),
            .assert_stmt => |as_| collectCallsInExpr(as_.cond, out),
            .if_stmt => |ifs| {
                collectCallsInExpr(ifs.cond, out);
                collectCallsInStmts(ifs.then_block, out);
                collectCallsInStmts(ifs.else_block, out);
            },
            .while_stmt => |ws| {
                collectCallsInExpr(ws.cond, out);
                collectCallsInStmts(ws.body, out);
            },
            .block_stmt => |bs| collectCallsInStmts(bs.stmts, out),
            .match_stmt => |ms| {
                collectCallsInExpr(ms.subject, out);
                for (ms.arms) |arm| {
                    if (arm.body_expr) |be| collectCallsInExpr(be, out);
                    collectCallsInStmts(arm.body_stmts, out);
                }
            },
            .unsafe_block => |ub| collectCallsInStmts(ub.body, out),
            else => {},
        }
    }
}

fn elapsedMs(start_ns: i128) f64 {
    const dt = std.time.nanoTimestamp() - start_ns;
    if (dt <= 0) return 0.0;
    return @as(f64, @floatFromInt(dt)) / 1_000_000.0;
}

fn eqlMethod(got: []const u8, short: []const u8) bool {
    if (std.mem.eql(u8, got, short)) return true;
    if (std.mem.startsWith(u8, got, "jig/") and std.mem.eql(u8, got["jig/".len..], short)) return true;
    return false;
}

fn getFileParam(obj: std.json.ObjectMap) ?[]const u8 {
    if (getStr(obj, "file")) |f| return f;
    if (obj.get("files")) |fv| {
        if (fv == .array and fv.array.items.len > 0 and fv.array.items[0] == .string) {
            return fv.array.items[0].string;
        }
    }
    return null;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v == .string) return v.string;
    return null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    if (v == .bool) return v.bool;
    return null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    if (v == .integer) return v.integer;
    return null;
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
