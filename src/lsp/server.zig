const std = @import("std");
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const sema = @import("../sema.zig");
const tir_lower = @import("../tir_lower.zig");
const borrow_check = @import("../borrow_check.zig");
const smt = @import("../smt/tir_bridge.zig");
const spec_lock = @import("../spec_lock.zig");
const iface_sum = @import("../interface_summary.zig");
const session_mod = @import("../driver/session.zig");

pub const max_frame_bytes: usize = 16 * 1024 * 1024;

pub const FrameError = error{
    EndOfStream,
    InvalidHeader,
    MissingContentLength,
    FrameTooLarge,
};

/// Reads one LSP message framed with HTTP-style `Content-Length` headers.
/// Case-insensitive header name matching, ignores unknown headers, enforces `max_frame_bytes`.
pub fn readFrame(allocator: std.mem.Allocator, reader: anytype) ![]u8 {
    var content_len: ?usize = null;
    var header_line = std.ArrayList(u8).init(allocator);
    defer header_line.deinit();

    while (true) {
        header_line.clearRetainingCapacity();
        reader.streamUntilDelimiter(header_line.writer(), '\n', 64 * 1024) catch |err| switch (err) {
            error.EndOfStream => {
                if (header_line.items.len == 0 and content_len == null) return FrameError.EndOfStream;
                return FrameError.InvalidHeader;
            },
            else => return err,
        };
        const trimmed = std.mem.trimRight(u8, header_line.items, "\r");
        if (trimmed.len == 0) break; // End of header block

        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..colon], " \t");
        const val = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            const parsed = std.fmt.parseInt(usize, val, 10) catch return FrameError.InvalidHeader;
            if (parsed > max_frame_bytes) return FrameError.FrameTooLarge;
            content_len = parsed;
        }
    }

    const len = content_len orelse return FrameError.MissingContentLength;
    const body = try allocator.alloc(u8, len);
    errdefer allocator.free(body);
    try reader.readNoEof(body);
    return body;
}

/// Writes one LSP JSON-RPC payload with `Content-Length` framing.
pub fn writeFrame(writer: anytype, payload: []const u8) !void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{payload.len});
    try writer.writeAll(payload);
}

/// Converts a `file://` URI to a local filesystem path (best-effort percent-decoding for spaces).
pub fn uriToPath(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    const raw = if (std.mem.startsWith(u8, uri, "file://")) uri["file://".len..] else uri;
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch {
                try out.append(raw[i]);
                continue;
            };
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch {
                try out.append(raw[i]);
                continue;
            };
            try out.append((hi << 4) | lo);
            i += 2;
        } else {
            try out.append(raw[i]);
        }
    }
    return out.toOwnedSlice();
}

/// Converts a filesystem path into a `file://` URI.
pub fn pathToUri(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendSlice("file://");
    for (path) |ch| {
        if (ch == ' ') {
            try out.appendSlice("%20");
        } else {
            try out.append(ch);
        }
    }
    return out.toOwnedSlice();
}

/// Path traversal guardrail: rejects paths containing `..` segments or escaping `workspace_root`.
pub fn isSafeWorkspacePath(allocator: std.mem.Allocator, workspace_root: ?[]const u8, path: []const u8) bool {
    if (path.len == 0) return false;
    // Check explicit `..` components in raw path
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    if (workspace_root) |root| {
        const norm_root = std.fs.path.resolve(allocator, &[_][]const u8{root}) catch return false;
        defer allocator.free(norm_root);
        const norm_path = std.fs.path.resolve(allocator, &[_][]const u8{path}) catch return false;
        defer allocator.free(norm_path);
        if (std.mem.eql(u8, norm_path, norm_root)) return true;
        if (!std.mem.startsWith(u8, norm_path, norm_root)) return false;
        if (norm_root.len > 0 and norm_root[norm_root.len - 1] != '/' and norm_path.len > norm_root.len and norm_path[norm_root.len] != '/') {
            return false;
        }
    }
    return true;
}

pub fn runStdioLspServer(_: std.mem.Allocator) !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    var sess = session_mod.Session.init(gpa.allocator(), std.heap.page_allocator);
    defer sess.deinit();

    const stdin = std.io.getStdIn().reader();
    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();

    var workspace_root: ?[]u8 = null;
    defer if (workspace_root) |r| gpa.allocator().free(r);

    var shutdown_requested = false;
    var cancelled_ids = std.AutoHashMap(i64, void).init(gpa.allocator());
    defer cancelled_ids.deinit();

    while (true) {
        // Two-tier allocator invariant: reset per-request arena after every LSP message.
        defer sess.resetRequestArena();
        const ralloc = sess.reqAlloc();

        const raw_msg = readFrame(ralloc, stdin) catch |err| switch (err) {
            FrameError.EndOfStream => break,
            else => {
                stderr.print("jig-lsp: frame error: {s}\n", .{@errorName(err)}) catch {};
                break;
            },
        };

        const parsed = std.json.parseFromSlice(std.json.Value, ralloc, raw_msg, .{}) catch {
            stderr.writeAll("jig-lsp: ignoring malformed JSON message\n") catch {};
            continue;
        };
        if (parsed.value != .object) continue;
        const root = parsed.value.object;
        const method_val = root.get("method") orelse continue;
        if (method_val != .string) continue;
        const method = method_val.string;
        const id_val = root.get("id");
        const params_obj: ?std.json.ObjectMap = if (root.get("params")) |pv| (if (pv == .object) pv.object else null) else null;

        // Check cancellation notification
        if (std.mem.eql(u8, method, "$/cancelRequest")) {
            if (params_obj) |po| {
                if (getInt(po, "id")) |cid| {
                    cancelled_ids.put(cid, {}) catch {};
                }
            }
            continue;
        }

        if (id_val) |iv| {
            if (iv == .integer and cancelled_ids.remove(iv.integer)) {
                var buf = std.ArrayList(u8).init(ralloc);
                try writeJsonRpcId(buf.writer(), iv);
                try buf.writer().writeAll(",\"error\":{\"code\":-32800,\"message\":\"Request cancelled\"}}\n");
                try writeFrame(stdout, buf.items);
                continue;
            }
        }

        if (std.mem.eql(u8, method, "initialize")) {
            if (params_obj) |po| {
                const root_str = getStr(po, "rootUri") orelse getStr(po, "rootPath");
                if (root_str) |rs| {
                    if (workspace_root) |old| gpa.allocator().free(old);
                    const p = try uriToPath(ralloc, rs);
                    workspace_root = try gpa.allocator().dupe(u8, p);
                }
            }
            var buf = std.ArrayList(u8).init(ralloc);
            const w = buf.writer();
            try writeJsonRpcId(w, id_val);
            try w.writeAll(
                \\,"result":{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"definitionProvider":true,"completionProvider":{"triggerCharacters":[".","@"]},"referencesProvider":true,"renameProvider":true,"codeActionProvider":true,"executeCommandProvider":{"commands":["jig.lockSpecs","jig.runTests"]}},"serverInfo":{"name":"jig-lsp","version":"0.1.0"}}}
            );
            try writeFrame(stdout, buf.items);
        } else if (std.mem.eql(u8, method, "initialized")) {
            // Notification, no response.
        } else if (std.mem.eql(u8, method, "shutdown")) {
            shutdown_requested = true;
            var buf = std.ArrayList(u8).init(ralloc);
            try writeJsonRpcId(buf.writer(), id_val);
            try buf.writer().writeAll(",\"result\":null}");
            try writeFrame(stdout, buf.items);
        } else if (std.mem.eql(u8, method, "exit")) {
            if (shutdown_requested) return;
            std.process.exit(1);
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            if (params_obj) |po| {
                if (getObj(po, "textDocument")) |td| {
                    const uri = getStr(td, "uri") orelse continue;
                    const text = getStr(td, "text") orelse continue;
                    const path = try uriToPath(ralloc, uri);
                    _ = try sess.updateSource(path, text);
                    try publishDiagnosticsForFile(&sess, stdout, uri, path, text, false);
                }
            }
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            if (params_obj) |po| {
                const td = getObj(po, "textDocument") orelse continue;
                const uri = getStr(td, "uri") orelse continue;
                const changes = getArr(po, "contentChanges") orelse continue;
                if (changes.items.len == 0) continue;
                const last = changes.items[changes.items.len - 1];
                if (last != .object) continue;
                const text = getStr(last.object, "text") orelse continue;
                const path = try uriToPath(ralloc, uri);
                _ = try sess.updateSource(path, text);
                try publishDiagnosticsForFile(&sess, stdout, uri, path, text, false);
            }
        } else if (std.mem.eql(u8, method, "textDocument/didSave")) {
            if (params_obj) |po| {
                const td = getObj(po, "textDocument") orelse continue;
                const uri = getStr(td, "uri") orelse continue;
                const path = try uriToPath(ralloc, uri);
                const text = if (getStr(po, "text")) |t| blk: {
                    _ = try sess.updateSource(path, t);
                    break :blk t;
                } else (sess.getOrLoadSource(path) catch "");
                try publishDiagnosticsForFile(&sess, stdout, uri, path, text, true);
            }
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            try handleHover(&sess, stdout, id_val, params_obj);
        } else if (std.mem.eql(u8, method, "textDocument/definition")) {
            try handleDefinition(&sess, stdout, id_val, params_obj);
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            try handleCompletion(&sess, stdout, id_val, params_obj);
        } else if (std.mem.eql(u8, method, "textDocument/references")) {
            try handleReferences(&sess, stdout, id_val, params_obj, workspace_root);
        } else if (std.mem.eql(u8, method, "textDocument/rename")) {
            try handleRename(&sess, stdout, id_val, params_obj, workspace_root);
        } else if (std.mem.eql(u8, method, "textDocument/codeAction")) {
            try handleCodeAction(&sess, stdout, id_val, params_obj, workspace_root);
        } else if (std.mem.eql(u8, method, "workspace/executeCommand")) {
            try handleExecuteCommand(&sess, stdout, id_val, params_obj, workspace_root);
        } else if (id_val != null) {
            var buf = std.ArrayList(u8).init(ralloc);
            try writeJsonRpcId(buf.writer(), id_val);
            try buf.writer().writeAll(",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
            try writeFrame(stdout, buf.items);
        }
    }
}

fn publishDiagnosticsForFile(
    sess: *session_mod.Session,
    stdout: anytype,
    uri: []const u8,
    path: []const u8,
    src: []const u8,
    run_smt: bool,
) !void {
    const ralloc = sess.reqAlloc();
    var diags = diag.DiagList.init(ralloc);
    var p = try parser.Parser.init(ralloc, path, src, &diags);
    const parse_res = p.parseModule();
    if (parse_res) |module| {
        if (!p.had_error) {
            const imported = try loadImportedSummaries(sess, path, &module);
            var sem = sema.Sema.init(ralloc, &module, &diags, .{
                .imported_summaries = &imported,
            });
            sem.analyze() catch {};
            if (!diags.hasErrors()) {
                const typed = sem.asTypedModule();
                if (tir_lower.lowerModule(ralloc, &typed)) |lowered| {
                    borrow_check.checkModule(ralloc, &lowered, typed.pool, &diags) catch {};
                } else |_| {}
            }
            if (run_smt and !diags.hasErrors()) {
                const typed_v = sem.asTypedModule();
                _ = smt.verifyModule(ralloc, &typed_v, &imported, &diags, sess.default_timeout_ms) catch {};
            }
        }
    } else |_| {
        // Parse diagnostic already recorded in `diags` (if any).
        if (!diags.hasErrors()) {
            try diags.add("<module>", "E_PARSE_ERROR", .{
                .file = path,
                .start_line = 1,
                .start_col = 1,
                .end_line = 1,
                .end_col = 1,
            }, "syntax error while parsing module", &.{}, "");
        }
    }

    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
    try diag.writeJsonString(w, uri);
    try w.writeAll(",\"diagnostics\":[");
    for (diags.items.items, 0..) |d, idx| {
        if (idx > 0) try w.writeByte(',');
        const sl: usize = if (d.span.start_line > 0) d.span.start_line - 1 else 0;
        const sc: usize = if (d.span.start_col > 0) d.span.start_col - 1 else 0;
        const el: usize = if (d.span.end_line > 0) d.span.end_line - 1 else sl;
        const ec: usize = if (d.span.end_col > 0) d.span.end_col - 1 else sc + 1;
        const msg = if (d.counterexample) |ce|
            try std.fmt.allocPrint(ralloc, "[{s}] {s} | counterexample: {s}", .{ d.error_code, d.message, ce })
        else
            try std.fmt.allocPrint(ralloc, "[{s}] {s}", .{ d.error_code, d.message });
        try w.print(
            "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":1,\"code\":",
            .{ sl, sc, el, ec },
        );
        try diag.writeJsonString(w, d.error_code);
        try w.writeAll(",\"source\":\"jig\",\"message\":");
        try diag.writeJsonString(w, msg);
        try w.writeByte('}');
    }
    try w.writeAll("]}}");
    try writeFrame(stdout, buf.items);
}

fn handleHover(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const pos = getObj(po, "position") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const line: usize = @intCast(@max(getInt(pos, "line") orelse 0, 0));
    const col: usize = @intCast(@max(getInt(pos, "character") orelse 0, 0));
    const path = try uriToPath(ralloc, uri);
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const word = wordAtLineCol(src, line, col) orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };

    var diags = diag.DiagList.init(ralloc);
    var p = try parser.Parser.init(ralloc, path, src, &diags);
    const module = p.parseModule() catch {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };

    // Find matching spec or impl declaration
    var found_spec: ?ast.FnDecl = null;
    var found_impl: ?ast.FnDecl = null;
    for (module.decls) |decl| {
        switch (decl) {
            .spec_fn => |fd| if (std.mem.eql(u8, fd.name, word)) {
                found_spec = fd;
            },
            .impl_fn => |fd| if (std.mem.eql(u8, fd.name, word)) {
                found_impl = fd;
            },
            else => {},
        }
    }

    if (found_spec == null and found_impl == null) {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    }

    var md = std.ArrayList(u8).init(ralloc);
    const mw = md.writer();
    if (found_spec) |sd| {
        const hash = try spec_lock.hashSpecFn(ralloc, &sd);
        const raw_slice = sliceDecl(src, sd);
        try mw.print("```jig\n{s}\n```\n\n**spec_hash**: `{s}`\n", .{ raw_slice, hash });
    } else if (found_impl) |im| {
        const sig_end = std.mem.indexOfScalar(u8, sliceDecl(src, im), '{') orelse sliceDecl(src, im).len;
        const header = std.mem.trim(u8, sliceDecl(src, im)[0..sig_end], " \t\r\n");
        try mw.print("```jig\n{s}\n```\n", .{header});
    }

    try w.writeAll(",\"result\":{\"contents\":{\"kind\":\"markdown\",\"value\":");
    try diag.writeJsonString(w, md.items);
    try w.writeAll("}}}");
    try writeFrame(stdout, buf.items);
}

fn handleDefinition(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const pos = getObj(po, "position") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const line: usize = @intCast(@max(getInt(pos, "line") orelse 0, 0));
    const col: usize = @intCast(@max(getInt(pos, "character") orelse 0, 0));
    const path = try uriToPath(ralloc, uri);
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const word = wordAtLineCol(src, line, col) orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };

    var diags = diag.DiagList.init(ralloc);
    var p = try parser.Parser.init(ralloc, path, src, &diags);
    const module = p.parseModule() catch {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };

    // 1. Cross-module import alias jump (e.g. cursor on `math` in `import math = "./math.jig";` or `math.add`)
    for (module.imports) |imp| {
        if (std.mem.eql(u8, imp.alias, word)) {
            const dir = std.fs.path.dirname(path) orelse ".";
            const target_path = @import("../loader.zig").resolveImportPath(ralloc, dir, imp.path) catch continue;
            const target_uri = try pathToUri(ralloc, target_path);
            try w.writeAll(",\"result\":{\"uri\":");
            try diag.writeJsonString(w, target_uri);
            try w.writeAll(",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}}}}");
            try writeFrame(stdout, buf.items);
            return;
        }
    }

    // 2. Same-file `spec <-> impl` navigation
    var spec_decl: ?ast.FnDecl = null;
    var impl_decl: ?ast.FnDecl = null;
    for (module.decls) |decl| {
        switch (decl) {
            .spec_fn => |fd| if (std.mem.eql(u8, fd.name, word)) {
                spec_decl = fd;
            },
            .impl_fn => |fd| if (std.mem.eql(u8, fd.name, word)) {
                impl_decl = fd;
            },
            else => {},
        }
    }

    const cur_line_1 = line + 1;
    var target_fn: ?ast.FnDecl = null;
    if (spec_decl != null and impl_decl != null) {
        const sd = spec_decl.?;
        const im = impl_decl.?;
        if (cur_line_1 >= sd.span.start_line and cur_line_1 <= sd.span.end_line) {
            target_fn = im;
        } else {
            target_fn = sd;
        }
    } else if (spec_decl) |sd| {
        target_fn = sd;
    } else if (impl_decl) |im| {
        target_fn = im;
    }

    if (target_fn) |tf| {
        const tl: usize = if (tf.span.start_line > 0) tf.span.start_line - 1 else 0;
        const tc: usize = if (tf.span.start_col > 0) tf.span.start_col - 1 else 0;
        try w.writeAll(",\"result\":{\"uri\":");
        try diag.writeJsonString(w, uri);
        try w.print(",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}}}", .{ tl, tc, tl, tc });
        try writeFrame(stdout, buf.items);
        return;
    }

    try w.writeAll(",\"result\":null}");
    try writeFrame(stdout, buf.items);
}

fn handleCodeAction(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
    workspace_root: ?[]const u8,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const path = try uriToPath(ralloc, uri);
    if (!isSafeWorkspacePath(ralloc, workspace_root, path)) {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    }
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };

    var diags = diag.DiagList.init(ralloc);
    var p = try parser.Parser.init(ralloc, path, src, &diags);
    const module = p.parseModule() catch {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };

    var impl_names = std.StringHashMap(void).init(ralloc);
    for (module.decls) |decl| {
        if (decl == .impl_fn) {
            try impl_names.put(decl.impl_fn.name, {});
        }
    }

    try w.writeAll(",\"result\":[");
    var action_count: usize = 0;

    // 1. Offer skeleton generation for any `spec fn` without a matching `impl fn`
    for (module.decls) |decl| {
        if (decl == .spec_fn) {
            const sd = decl.spec_fn;
            if (!impl_names.contains(sd.name)) {
                if (action_count > 0) try w.writeByte(',');
                action_count += 1;
                const skel = try std.fmt.allocPrint(ralloc, "\nimpl fn {s}() -> void caps(pure) {{\n    // TODO: implement {s}\n}}\n", .{ sd.name, sd.name });
                const title = try std.fmt.allocPrint(ralloc, "Generate impl skeleton for '{s}'", .{sd.name});
                const end_line = countNewlines(src);
                try w.writeAll("{\"title\":");
                try diag.writeJsonString(w, title);
                try w.writeAll(",\"kind\":\"quickfix\",\"edit\":{\"changes\":{");
                try diag.writeJsonString(w, uri);
                try w.print(":[{{\"range\":{{\"start\":{{\"line\":{d},\"character\":0}},\"end\":{{\"line\":{d},\"character\":0}}}},\"newText\":", .{ end_line, end_line });
                try diag.writeJsonString(w, skel);
                try w.writeAll("}]}}}");
            }
        }
    }

    // 2. Always offer "Lock module specs" command action
    if (action_count > 0) try w.writeByte(',');
    try w.writeAll("{\"title\":\"Lock module specs (.lock.json)\",\"kind\":\"source\",\"command\":{\"title\":\"Lock module specs\",\"command\":\"jig.lockSpecs\",\"arguments\":[");
    try diag.writeJsonString(w, uri);
    try w.writeAll("]}}");

    try w.writeAll("]}");
    try writeFrame(stdout, buf.items);
}

fn handleExecuteCommand(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
    workspace_root: ?[]const u8,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"error\":{\"code\":-32602,\"message\":\"missing params\"}}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const cmd = getStr(po, "command") orelse "";
    if (std.mem.eql(u8, cmd, "jig.runTests")) {
        const args = getArr(po, "arguments") orelse {
            try w.writeAll(",\"error\":{\"code\":-32602,\"message\":\"missing arguments\"}}");
            try writeFrame(stdout, buf.items);
            return;
        };
        if (args.items.len == 0 or args.items[0] != .string) {
            try w.writeAll(",\"error\":{\"code\":-32602,\"message\":\"missing uri argument\"}}");
            try writeFrame(stdout, buf.items);
            return;
        }
        const fpath = try uriToPath(ralloc, args.items[0].string);
        const summary = @import("../test_runner.zig").runTestsInFile(ralloc, fpath, null) catch {
            try w.writeAll(",\"error\":{\"code\":-32000,\"message\":\"test run failed\"}}");
            try writeFrame(stdout, buf.items);
            return;
        };
        try w.print(",\"result\":{{\"passed\":{d},\"failed\":{d}}}}}", .{ summary.passed, summary.failed });
        try writeFrame(stdout, buf.items);
        return;
    }
    if (!std.mem.eql(u8, cmd, "jig.lockSpecs")) {
        try w.writeAll(",\"error\":{\"code\":-32601,\"message\":\"unknown command\"}}");
        try writeFrame(stdout, buf.items);
        return;
    }
    const args = getArr(po, "arguments") orelse {
        try w.writeAll(",\"error\":{\"code\":-32602,\"message\":\"missing arguments\"}}");
        try writeFrame(stdout, buf.items);
        return;
    };
    if (args.items.len == 0 or args.items[0] != .string) {
        try w.writeAll(",\"error\":{\"code\":-32602,\"message\":\"missing uri argument\"}}");
        try writeFrame(stdout, buf.items);
        return;
    }
    const path = try uriToPath(ralloc, args.items[0].string);
    if (!isSafeWorkspacePath(ralloc, workspace_root, path)) {
        try w.writeAll(",\"error\":{\"code\":-32001,\"message\":\"path escapes workspace root\"}}");
        try writeFrame(stdout, buf.items);
        return;
    }
    const src = try sess.getOrLoadSource(path);
    var diags = diag.DiagList.init(ralloc);
    var p = try parser.Parser.init(ralloc, path, src, &diags);
    const module = try p.parseModule();
    const lock_path = try std.fmt.allocPrint(ralloc, "{s}.lock.json", .{path});
    _ = try spec_lock.writeLockManifest(ralloc, &module, lock_path);
    try w.writeAll(",\"result\":{\"ok\":true,\"lockfile_path\":");
    try diag.writeJsonString(w, lock_path);
    try w.writeAll("}}");
    try writeFrame(stdout, buf.items);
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

fn sliceDecl(src: []const u8, fd: ast.FnDecl) []const u8 {
    if (fd.decl_span.byte_start <= fd.decl_span.byte_end and fd.decl_span.byte_end <= src.len) {
        return std.mem.trim(u8, src[fd.decl_span.byte_start..fd.decl_span.byte_end], " \t\r\n");
    }
    return fd.name;
}

fn wordAtLineCol(src: []const u8, target_line: usize, target_col: usize) ?[]const u8 {
    var line: usize = 0;
    var pos: usize = 0;
    while (pos < src.len and line < target_line) : (pos += 1) {
        if (src[pos] == '\n') line += 1;
    }
    if (line != target_line) return null;
    const line_start = pos;
    var line_end = pos;
    while (line_end < src.len and src[line_end] != '\n') : (line_end += 1) {}
    const line_slice = src[line_start..line_end];
    if (line_slice.len == 0) return null;
    const c = @min(target_col, line_slice.len - 1);
    if (!isIdentChar(line_slice[c])) return null;
    var s = c;
    while (s > 0 and isIdentChar(line_slice[s - 1])) : (s -= 1) {}
    var e = c;
    while (e < line_slice.len and isIdentChar(line_slice[e])) : (e += 1) {}
    return line_slice[s..e];
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn countNewlines(s: []const u8) usize {
    var n: usize = 0;
    for (s) |ch| {
        if (ch == '\n') n += 1;
    }
    return n;
}

fn writeJsonRpcId(w: anytype, id_val: ?std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id_val) |iv| {
        switch (iv) {
            .integer => |i| try w.print("{d}", .{i}),
            .string => |s| try diag.writeJsonString(w, s),
            else => try w.writeAll("null"),
        }
    } else {
        try w.writeAll("null");
    }
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn getObj(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn getArr(obj: std.json.ObjectMap, key: []const u8) ?std.json.Array {
    const v = obj.get(key) orelse return null;
    return if (v == .array) v.array else null;
}


const RefLoc = struct {
    file: []const u8,
    line: usize, // 0-based
    col: usize,  // 0-based
    end_col: usize,
    is_def: bool,
};

fn collectWorkspaceJigFiles(allocator: std.mem.Allocator, root_dir: ?[]const u8, fallback_file: []const u8) ![]const []const u8 {
    var out = std.ArrayList([]const u8).init(allocator);
    const base = root_dir orelse (std.fs.path.dirname(fallback_file) orelse ".");
    var dir = std.fs.cwd().openDir(base, .{ .iterate = true }) catch {
        try out.append(fallback_file);
        return out.toOwnedSlice();
    };
    defer dir.close();
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next()) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".jig")) {
            const full = try std.fs.path.join(allocator, &.{ base, entry.path });
            try out.append(full);
        }
    }
    if (out.items.len == 0) try out.append(fallback_file);
    return out.toOwnedSlice();
}

fn findWorkspaceRefs(
    allocator: std.mem.Allocator,
    sess: *session_mod.Session,
    workspace_root: ?[]const u8,
    origin_file: []const u8,
    symbol: []const u8,
) ![]const RefLoc {
    const lexer = @import("../lexer.zig");
    const files = try collectWorkspaceJigFiles(allocator, workspace_root, origin_file);
    var locs = std.ArrayList(RefLoc).init(allocator);
    for (files) |fp| {
        const fsrc = sess.getOrLoadSource(fp) catch continue;
        var lex = lexer.Lexer.init(fp, fsrc);
        var prev_kind: lexer.TokenKind = .eof;
        while (true) {
            const tok = lex.next();
            if (tok.kind == .eof) break;
            if (tok.kind == .ident and std.mem.eql(u8, tok.lexeme, symbol)) {
                const is_def = (prev_kind == .kw_fn or prev_kind == .kw_struct or prev_kind == .kw_enum or prev_kind == .kw_interface or prev_kind == .kw_const);
                const l0: usize = if (tok.span.start_line > 0) tok.span.start_line - 1 else 0;
                const c0: usize = if (tok.span.start_col > 0) tok.span.start_col - 1 else 0;
                try locs.append(.{
                    .file = fp,
                    .line = l0,
                    .col = c0,
                    .end_col = c0 + tok.lexeme.len,
                    .is_def = is_def,
                });
            }
            prev_kind = tok.kind;
        }
    }
    return locs.toOwnedSlice();
}

fn isSymbolSpecLocked(allocator: std.mem.Allocator, file_path: []const u8, src: []const u8, symbol: []const u8) bool {
    // Check if symbol is a spec fn, pub struct, or interface in this file
    var diags = diag.DiagList.init(allocator);
    var p = parser.Parser.init(allocator, file_path, src, &diags) catch return false;
    const mod = p.parseModule() catch return false;
    var is_contract_sym = false;
    for (mod.decls) |d| {
        switch (d) {
            .spec_fn => |fd| if (std.mem.eql(u8, fd.name, symbol)) { is_contract_sym = true; },
            .struct_decl => |sd| if (sd.is_pub and std.mem.eql(u8, sd.name, symbol)) { is_contract_sym = true; },
            .interface_decl => |id| if (std.mem.eql(u8, id.name, symbol)) { is_contract_sym = true; },
            else => {},
        }
    }
    if (!is_contract_sym) return false;

    // Check adjacent <stem>.lock.json or jig.lock
    if (std.mem.endsWith(u8, file_path, ".jig")) {
        const lock_p = std.fmt.allocPrint(allocator, "{s}.lock.json", .{file_path[0 .. file_path.len - 4]}) catch return false;
        if (std.fs.cwd().access(lock_p, .{})) |_| return true else |_| {}
    }
    const dir = std.fs.path.dirname(file_path) orelse ".";
    const jlock = std.fs.path.join(allocator, &.{ dir, "jig.lock" }) catch return false;
    if (std.fs.cwd().access(jlock, .{})) |_| return true else |_| {}
    return false;
}

fn linePrefixAt(src: []const u8, target_line: usize, target_col: usize) []const u8 {
    var cur_line: usize = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < src.len and cur_line < target_line) : (i += 1) {
        if (src[i] == '\n') {
            cur_line += 1;
            line_start = i + 1;
        }
    }
    var line_end = line_start;
    while (line_end < src.len and src[line_end] != '\n') : (line_end += 1) {}
    const col_clamped = @min(target_col, line_end - line_start);
    return src[line_start .. line_start + col_clamped];
}

fn appendCompItem(w: anytype, first: *bool, label: []const u8, kind: usize, detail: []const u8) !void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try w.writeAll("{\"label\":");
    try diag.writeJsonString(w, label);
    try w.print(",\"kind\":{d},\"detail\":", .{kind});
    try diag.writeJsonString(w, detail);
    try w.writeByte('}');
}

fn handleCompletion(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const pos = getObj(po, "position") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const line: usize = @intCast(@max(getInt(pos, "line") orelse 0, 0));
    const col: usize = @intCast(@max(getInt(pos, "character") orelse 0, 0));
    const path = try uriToPath(ralloc, uri);
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };

    const prefix_line = linePrefixAt(src, line, col);
    try w.writeAll(",\"result\":[");
    var first = true;

    // 1. Check `@` builtin completion
    var at_scan = prefix_line.len;
    while (at_scan > 0 and (std.ascii.isAlphanumeric(prefix_line[at_scan - 1]) or prefix_line[at_scan - 1] == '_')) {
        at_scan -= 1;
    }
    if (at_scan > 0 and prefix_line[at_scan - 1] == '@') {
        const bpref = prefix_line[at_scan - 1 ..];
        const builtins = [_][]const u8{
            "@as", "@bitCast", "@byteSwap", "@cfg", "@clz", "@ctz", "@embedFile",
            "@example", "@fnAddr", "@intFromPtr", "@offsetOf", "@popCount", "@ptrCast",
            "@ptrFromInt", "@sizeOf", "@alignOf", "@sliceFromRawParts", "@volatileLoad",
            "@volatileStore", "@atomicLoad", "@atomicStore", "@atomicCas", "@atomicRmw",
        };
        for (builtins) |b| {
            if (std.mem.startsWith(u8, b, bpref)) {
                try appendCompItem(w, &first, b, 14, "builtin");
            }
        }
        try w.writeAll("]}");
        try writeFrame(stdout, buf.items);
        return;
    }

    // 2. Check `caps(...)` capability completion
    if (std.mem.lastIndexOf(u8, prefix_line, "caps(")) |cidx| {
        const after_caps = prefix_line[cidx + 5 ..];
        if (std.mem.indexOfScalar(u8, after_caps, ')') == null) {
            const cap_names = [_][]const u8{
                "pure", "alloc", "io.stdout", "io.fs", "io.net", "io.proc", "clock", "thread", "unsafe_ffi",
            };
            for (cap_names) |cn| {
                try appendCompItem(w, &first, cn, 12, "capability");
            }
            try w.writeAll("]}");
            try writeFrame(stdout, buf.items);
            return;
        }
    }

    var diags = diag.DiagList.init(ralloc);
    var p = parser.Parser.init(ralloc, path, src, &diags) catch {
        try w.writeAll("]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const module = p.parseModule() catch {
        try w.writeAll("]}");
        try writeFrame(stdout, buf.items);
        return;
    };

    // 3. Check `<receiver>.<member>` dot completion
    if (at_scan > 0 and prefix_line[at_scan - 1] == '.') {
        const mpref = prefix_line[at_scan..];
        const recv_end = at_scan - 1;
        var recv_start = recv_end;
        while (recv_start > 0 and (std.ascii.isAlphanumeric(prefix_line[recv_start - 1]) or prefix_line[recv_start - 1] == '_')) {
            recv_start -= 1;
        }
        const recv = prefix_line[recv_start..recv_end];

        // 3a. Imported module alias -> read strictly from ModuleInterfaceSummary!
        for (module.imports) |imp| {
            if (std.mem.eql(u8, imp.alias, recv)) {
                const dir = std.fs.path.dirname(path) orelse ".";
                const target_path = @import("../loader.zig").resolveImportPath(ralloc, dir, imp.path) catch break;
                const tsrc = sess.getOrLoadSource(target_path) catch break;
                var tdiags = diag.DiagList.init(ralloc);
                var tp = parser.Parser.init(ralloc, target_path, tsrc, &tdiags) catch break;
                const tmod = tp.parseModule() catch break;
                const summary = @import("../interface_summary.zig").buildSummary(ralloc, &tmod) catch break;
                for (summary.specs) |sf| {
                    if (std.mem.startsWith(u8, sf.decl_id, mpref)) {
                        try appendCompItem(w, &first, sf.decl_id, 3, "pub spec fn");
                    }
                }
                for (summary.structs) |sd| {
                    if (std.mem.startsWith(u8, sd.name, mpref)) {
                        try appendCompItem(w, &first, sd.name, 22, "pub struct");
                    }
                }
                for (summary.enums) |ed| {
                    if (std.mem.startsWith(u8, ed.name, mpref)) {
                        try appendCompItem(w, &first, ed.name, 13, "pub enum");
                    }
                }
                try w.writeAll("]}");
                try writeFrame(stdout, buf.items);
                return;
            }
        }

        // 3b. Struct fields or Enum variants in current module
        for (module.decls) |d| {
            switch (d) {
                .struct_decl => |sd| {
                    for (sd.fields) |fld| {
                        if (std.mem.startsWith(u8, fld.name, mpref)) {
                            try appendCompItem(w, &first, fld.name, 5, sd.name);
                        }
                    }
                },
                .enum_decl => |ed| {
                    if (std.mem.eql(u8, ed.name, recv) or recv.len == 0) {
                        for (ed.variants) |v| {
                            if (std.mem.startsWith(u8, v.name, mpref)) {
                                try appendCompItem(w, &first, v.name, 20, ed.name);
                            }
                        }
                    }
                },
                else => {},
            }
        }
        // 3c. Builtin Arena/Vec/Slice methods
        const arena_methods = [_][]const u8{ "init", "alloc", "get", "set", "remove", "deinit", "len", "ptr" };
        for (arena_methods) |am| {
            if (std.mem.startsWith(u8, am, mpref)) {
                try appendCompItem(w, &first, am, 2, "method");
            }
        }
        try w.writeAll("]}");
        try writeFrame(stdout, buf.items);
        return;
    }

    // 4. General identifier prefix completion
    const id_pref = prefix_line[at_scan..];
    for (module.imports) |imp| {
        if (std.mem.startsWith(u8, imp.alias, id_pref)) {
            try appendCompItem(w, &first, imp.alias, 9, imp.path);
        }
    }
    for (module.decls) |d| {
        switch (d) {
            .spec_fn => |fd| if (std.mem.startsWith(u8, fd.name, id_pref)) try appendCompItem(w, &first, fd.name, 3, "spec fn"),
            .impl_fn => |fd| if (std.mem.startsWith(u8, fd.name, id_pref)) try appendCompItem(w, &first, fd.name, 3, "impl fn"),
            .struct_decl => |sd| if (std.mem.startsWith(u8, sd.name, id_pref)) try appendCompItem(w, &first, sd.name, 22, "struct"),
            .enum_decl => |ed| if (std.mem.startsWith(u8, ed.name, id_pref)) try appendCompItem(w, &first, ed.name, 13, "enum"),
            .interface_decl => |id| if (std.mem.startsWith(u8, id.name, id_pref)) try appendCompItem(w, &first, id.name, 8, "interface"),
            .const_decl => |cd| if (std.mem.startsWith(u8, cd.name, id_pref)) try appendCompItem(w, &first, cd.name, 21, "const"),
            else => {},
        }
    }
    try w.writeAll("]}");
    try writeFrame(stdout, buf.items);
}

fn handleReferences(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
    workspace_root: ?[]const u8,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const pos = getObj(po, "position") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const line: usize = @intCast(@max(getInt(pos, "line") orelse 0, 0));
    const col: usize = @intCast(@max(getInt(pos, "character") orelse 0, 0));
    const path = try uriToPath(ralloc, uri);
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const word = wordAtLineCol(src, line, col) orelse {
        try w.writeAll(",\"result\":[]}");
        try writeFrame(stdout, buf.items);
        return;
    };

    const locs = try findWorkspaceRefs(ralloc, sess, workspace_root, path, word);
    try w.writeAll(",\"result\":[");
    for (locs, 0..) |loc, i| {
        if (i > 0) try w.writeByte(',');
        const luri = try pathToUri(ralloc, loc.file);
        try w.writeAll("{\"uri\":");
        try diag.writeJsonString(w, luri);
        try w.print(",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}", .{
            loc.line, loc.col, loc.line, loc.end_col,
        });
    }
    try w.writeAll("]}");
    try writeFrame(stdout, buf.items);
}

fn handleRename(
    sess: *session_mod.Session,
    stdout: anytype,
    id_val: ?std.json.Value,
    params_obj: ?std.json.ObjectMap,
    workspace_root: ?[]const u8,
) !void {
    const ralloc = sess.reqAlloc();
    var buf = std.ArrayList(u8).init(ralloc);
    const w = buf.writer();
    try writeJsonRpcId(w, id_val);

    const po = params_obj orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const td = getObj(po, "textDocument") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const pos = getObj(po, "position") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const uri = getStr(td, "uri") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const new_name = getStr(po, "newName") orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const line: usize = @intCast(@max(getInt(pos, "line") orelse 0, 0));
    const col: usize = @intCast(@max(getInt(pos, "character") orelse 0, 0));
    const path = try uriToPath(ralloc, uri);
    const src = sess.getOrLoadSource(path) catch {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };
    const word = wordAtLineCol(src, line, col) orelse {
        try w.writeAll(",\"result\":null}");
        try writeFrame(stdout, buf.items);
        return;
    };

    // Contract-Lock Guard: block rename of locked spec fn / pub struct / interface
    if (isSymbolSpecLocked(ralloc, path, src, word)) {
        const msg = try std.fmt.allocPrint(ralloc, "E_SPEC_LOCK_MISMATCH: symbol '{s}' is covered by a spec lock manifest and must be explicitly re-locked", .{word});
        try w.writeAll(",\"error\":{\"code\":-32002,\"message\":");
        try diag.writeJsonString(w, msg);
        try w.writeAll("}}");
        try writeFrame(stdout, buf.items);
        return;
    }

    const locs = try findWorkspaceRefs(ralloc, sess, workspace_root, path, word);
    // Group edits by file URI
    var by_file = std.StringHashMap(std.ArrayList(RefLoc)).init(ralloc);
    var file_order = std.ArrayList([]const u8).init(ralloc);
    for (locs) |loc| {
        const gop = try by_file.getOrPut(loc.file);
        if (!gop.found_existing) {
            gop.value_ptr.* = std.ArrayList(RefLoc).init(ralloc);
            try file_order.append(loc.file);
        }
        try gop.value_ptr.append(loc);
    }

    try w.writeAll(",\"result\":{\"changes\":{");
    for (file_order.items, 0..) |fp, fi| {
        if (fi > 0) try w.writeByte(',');
        const furi = try pathToUri(ralloc, fp);
        try diag.writeJsonString(w, furi);
        try w.writeAll(":[");
        const list = by_file.get(fp).?;
        for (list.items, 0..) |loc, li| {
            if (li > 0) try w.writeByte(',');
            try w.print("{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":", .{
                loc.line, loc.col, loc.line, loc.end_col,
            });
            try diag.writeJsonString(w, new_name);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.writeAll("}}}");
    try writeFrame(stdout, buf.items);
}

test "M17 T17.1: Content-Length framing handles case-insensitive headers, extra headers, and multi-message stream" {
    const msg1 = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}";
    const msg2 = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\"}";
    const stream_data = try std.fmt.allocPrint(
        std.testing.allocator,
        "content-length: {d}\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{s}CONTENT-LENGTH: {d}\r\n\r\n{s}",
        .{ msg1.len, msg1, msg2.len, msg2 },
    );
    defer std.testing.allocator.free(stream_data);

    var fbs = std.io.fixedBufferStream(stream_data);
    const r = fbs.reader();
    const b1 = try readFrame(std.testing.allocator, r);
    defer std.testing.allocator.free(b1);
    try std.testing.expectEqualStrings(msg1, b1);

    const b2 = try readFrame(std.testing.allocator, r);
    defer std.testing.allocator.free(b2);
    try std.testing.expectEqualStrings(msg2, b2);

    try std.testing.expectError(FrameError.EndOfStream, readFrame(std.testing.allocator, r));
}

test "M17 T17.1: Content-Length framing rejects oversized frame" {
    const bad = "Content-Length: 99999999\r\n\r\n";
    var fbs = std.io.fixedBufferStream(bad);
    try std.testing.expectError(FrameError.FrameTooLarge, readFrame(std.testing.allocator, fbs.reader()));
}

test "M17 T17.4: isSafeWorkspacePath blocks traversal outside workspace root" {
    try std.testing.expect(isSafeWorkspacePath(std.testing.allocator, "/tmp/ws", "/tmp/ws/src/main.jig"));
    try std.testing.expect(!isSafeWorkspacePath(std.testing.allocator, "/tmp/ws", "/tmp/ws/../etc/passwd"));
    try std.testing.expect(!isSafeWorkspacePath(std.testing.allocator, "/tmp/ws", "/etc/passwd"));
}
