// Contract-Aware Offline Documentation Generator (Spec 18 §3.2, M47 T47.2)
// Produces deterministic offline HTML docs (<dir>/index.html, <dir>/<mod>.html) with zero external URLs
// and a compact LLM retrieval index (<dir>/llms.txt) stripping all `impl fn` bodies.

const std = @import("std");
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");
const iface_sum = @import("interface_summary.zig");

pub const DocModule = struct {
    mod_name: []const u8,
    file_path: []const u8,
    module: ast.Module,
    interface_hash: []const u8,
};

fn writeHtmlEscaped(w: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            else => try w.writeByte(c),
        }
    }
}

fn sliceSourceSpan(source: []const u8, sp: diag.Span) []const u8 {
    if (sp.byte_end > sp.byte_start and sp.byte_end <= source.len) {
        return std.mem.trim(u8, source[sp.byte_start..sp.byte_end], " \t\r\n");
    }
    return "";
}

fn extractModuleHeaderComment(source: []const u8) []const u8 {
    var end: usize = 0;
    var pos: usize = 0;
    while (pos < source.len) {
        const nl = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        if (std.mem.startsWith(u8, line, "//")) {
            end = if (nl < source.len) nl + 1 else nl;
            pos = end;
        } else if (line.len == 0 and end == 0) {
            pos = if (nl < source.len) nl + 1 else nl;
        } else {
            break;
        }
    }
    return std.mem.trim(u8, source[0..end], " \t\r\n");
}

fn moduleBaseName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".jig")) {
        return base[0 .. base.len - 4];
    }
    return base;
}

const OFFLINE_CSS =
    \\body{font-family:ui-sans-serif,system-ui,-apple-system,sans-serif;max-width:960px;margin:2rem auto;padding:0 1.25rem;color:#1b1f23;line-height:1.55;background:#fff}
    \\header{border-bottom:2px solid #e1e4e8;padding-bottom:.75rem;margin-bottom:1.5rem}
    \\h1,h2,h3{color:#0b192c;margin-top:1.5rem}
    \\pre,code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#f6f8fa;border-radius:4px}
    \\pre{padding:.75rem 1rem;overflow-x:auto;border:1px solid #e1e4e8;font-size:.9rem}
    \\code{padding:.1rem .3rem;font-size:.9em}
    \\.item{border-left:3px solid #2563eb;padding-left:1rem;margin:1.25rem 0}
    \\.doc{color:#4b5563;margin:.25rem 0 .5rem}
    \\.badge{display:inline-block;font-size:.75rem;padding:.1rem .45rem;border-radius:999px;background:#e0e7ff;color:#1e40af;margin-right:.35rem}
    \\nav a{margin-right:1rem;color:#2563eb;text-decoration:none}
    \\nav a:hover{text-decoration:underline}
;

pub fn renderModuleHtml(allocator: std.mem.Allocator, dm: DocModule) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    const src = dm.module.source;

    try w.writeAll("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<title>Jig Docs — ");
    try writeHtmlEscaped(w, dm.mod_name);
    try w.writeAll("</title>\n<style>\n");
    try w.writeAll(OFFLINE_CSS);
    try w.writeAll("\n</style>\n</head>\n<body>\n<header>\n<nav><a href=\"index.html\">Index</a><a href=\"llms.txt\">llms.txt</a></nav>\n<h1>Module <code>");
    try writeHtmlEscaped(w, dm.mod_name);
    try w.writeAll("</code></h1>\n<p><span class=\"badge\">interface_hash</span><code>");
    try writeHtmlEscaped(w, dm.interface_hash);
    try w.writeAll("</code></p>\n</header>\n");

    const hdr_doc = extractModuleHeaderComment(src);
    if (hdr_doc.len > 0) {
        try w.writeAll("<section class=\"doc\"><pre>");
        try writeHtmlEscaped(w, hdr_doc);
        try w.writeAll("</pre></section>\n");
    }

    // Structs, Enums, Errors, Interfaces
    try w.writeAll("<h2>Types &amp; Interfaces</h2>\n");
    for (dm.module.decls) |decl| {
        switch (decl) {
            .struct_decl => |sd| {
                if (!sd.is_pub) continue;
                try w.writeAll("<div class=\"item\"><h3><code>");
                if (sd.is_linear) try w.writeAll("linear ");
                if (sd.layout_kind == .extern_c or sd.layout_kind == .extern_union) try w.writeAll("extern ");
                if (sd.layout_kind == .packed_bits) try w.writeAll("packed ");
                try w.writeAll("struct ");
                try writeHtmlEscaped(w, sd.name);
                try w.writeAll("</code></h3>\n");
                if (sd.doc_comment) |dc| {
                    try w.writeAll("<p class=\"doc\">");
                    try writeHtmlEscaped(w, dc);
                    try w.writeAll("</p>\n");
                }
                const snippet = sliceSourceSpan(src, sd.decl_span);
                if (snippet.len > 0) {
                    try w.writeAll("<pre>");
                    try writeHtmlEscaped(w, snippet);
                    try w.writeAll("</pre>\n");
                }
                try w.writeAll("</div>\n");
            },
            .enum_decl => |ed| {
                if (!ed.is_pub) continue;
                try w.writeAll("<div class=\"item\"><h3><code>enum ");
                try writeHtmlEscaped(w, ed.name);
                try w.writeAll("</code></h3>\n");
                if (ed.doc_comment) |dc| {
                    try w.writeAll("<p class=\"doc\">");
                    try writeHtmlEscaped(w, dc);
                    try w.writeAll("</p>\n");
                }
                const snippet = sliceSourceSpan(src, ed.decl_span);
                if (snippet.len > 0) {
                    try w.writeAll("<pre>");
                    try writeHtmlEscaped(w, snippet);
                    try w.writeAll("</pre>\n");
                }
                try w.writeAll("</div>\n");
            },
            .error_set_decl => |esd| {
                if (!esd.is_pub) continue;
                try w.writeAll("<div class=\"item\"><h3><code>error ");
                try writeHtmlEscaped(w, esd.name);
                try w.writeAll("</code></h3>\n");
                if (esd.doc_comment) |dc| {
                    try w.writeAll("<p class=\"doc\">");
                    try writeHtmlEscaped(w, dc);
                    try w.writeAll("</p>\n");
                }
                const snippet = sliceSourceSpan(src, esd.decl_span);
                if (snippet.len > 0) {
                    try w.writeAll("<pre>");
                    try writeHtmlEscaped(w, snippet);
                    try w.writeAll("</pre>\n");
                }
                try w.writeAll("</div>\n");
            },
            .interface_decl => |id| {
                try w.writeAll("<div class=\"item\"><h3><code>interface ");
                try writeHtmlEscaped(w, id.name);
                try w.writeAll("</code></h3>\n");
                if (id.doc_comment) |dc| {
                    try w.writeAll("<p class=\"doc\">");
                    try writeHtmlEscaped(w, dc);
                    try w.writeAll("</p>\n");
                }
                const snippet = sliceSourceSpan(src, id.decl_span);
                if (snippet.len > 0) {
                    try w.writeAll("<pre>");
                    try writeHtmlEscaped(w, snippet);
                    try w.writeAll("</pre>\n");
                }
                try w.writeAll("</div>\n");
            },
            else => {},
        }
    }

    // Public Spec Functions (strictly zero impl fn bodies)
    try w.writeAll("<h2>Public Specifications (<code>spec fn</code>)</h2>\n");
    for (dm.module.decls) |decl| {
        switch (decl) {
            .spec_fn => |fn_d| {
                if (!fn_d.is_pub) continue;
                try w.writeAll("<div class=\"item\"><h3><code>");
                if (fn_d.is_project) try w.writeAll("project ");
                try w.writeAll("spec fn ");
                try writeHtmlEscaped(w, fn_d.name);
                try w.writeAll("</code></h3>\n");
                if (fn_d.doc_comment) |dc| {
                    try w.writeAll("<p class=\"doc\">");
                    try writeHtmlEscaped(w, dc);
                    try w.writeAll("</p>\n");
                }
                const snippet = sliceSourceSpan(src, fn_d.decl_span);
                if (snippet.len > 0) {
                    try w.writeAll("<pre>");
                    try writeHtmlEscaped(w, snippet);
                    try w.writeAll("</pre>\n");
                }
                try w.writeAll("</div>\n");
            },
            else => {},
        }
    }

    try w.writeAll("</body>\n</html>\n");
    return out.toOwnedSlice();
}

pub fn renderIndexHtml(allocator: std.mem.Allocator, mods: []const DocModule) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();

    try w.writeAll("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<title>Jig Documentation Index</title>\n<style>\n");
    try w.writeAll(OFFLINE_CSS);
    try w.writeAll("\n</style>\n</head>\n<body>\n<header>\n<h1>Jig Documentation Index</h1>\n<nav><a href=\"llms.txt\">llms.txt (LLM Contract Index)</a></nav>\n</header>\n<ul>\n");
    for (mods) |dm| {
        try w.writeAll("<li><a href=\"");
        try writeHtmlEscaped(w, dm.mod_name);
        try w.writeAll(".html\"><code>");
        try writeHtmlEscaped(w, dm.mod_name);
        try w.writeAll("</code></a> — <code>");
        try writeHtmlEscaped(w, dm.interface_hash[0..@min(dm.interface_hash.len, 16)]);
        try w.writeAll("</code></li>\n");
    }
    try w.writeAll("</ul>\n</body>\n</html>\n");
    return out.toOwnedSlice();
}

/// Compact canonical LLM contract index strictly stripping all `impl fn` bodies.
pub fn renderLlmsTxt(allocator: std.mem.Allocator, mods: []const DocModule) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();

    try w.writeAll("# Jig Contract Index (llms.txt)\n");
    try w.writeAll("# All impl fn bodies are stripped; contracts, layouts, and invariants are authoritative.\n\n");

    for (mods) |dm| {
        const src = dm.module.source;
        try w.print("## module {s} (interface_hash: {s})\n", .{ dm.mod_name, dm.interface_hash });
        for (dm.module.decls) |decl| {
            switch (decl) {
                .struct_decl => |sd| {
                    if (!sd.is_pub) continue;
                    const sn = sliceSourceSpan(src, sd.decl_span);
                    if (sn.len > 0) {
                        try w.writeAll(sn);
                        try w.writeAll("\n");
                    }
                },
                .enum_decl => |ed| {
                    if (!ed.is_pub) continue;
                    const sn = sliceSourceSpan(src, ed.decl_span);
                    if (sn.len > 0) {
                        try w.writeAll(sn);
                        try w.writeAll("\n");
                    }
                },
                .error_set_decl => |esd| {
                    if (!esd.is_pub) continue;
                    const sn = sliceSourceSpan(src, esd.decl_span);
                    if (sn.len > 0) {
                        try w.writeAll(sn);
                        try w.writeAll("\n");
                    }
                },
                .interface_decl => |id| {
                    const sn = sliceSourceSpan(src, id.decl_span);
                    if (sn.len > 0) {
                        try w.writeAll(sn);
                        try w.writeAll("\n");
                    }
                },
                .spec_fn => |fn_d| {
                    if (!fn_d.is_pub) continue;
                    if (fn_d.doc_comment) |dc| {
                        try w.print("/// {s}\n", .{dc});
                    }
                    const sn = sliceSourceSpan(src, fn_d.decl_span);
                    if (sn.len > 0) {
                        try w.writeAll(sn);
                        try w.writeAll("\n");
                    }
                },
                // Explicitly skip impl_fn, extern_fn, test_decl, private decls
                else => {},
            }
        }
        try w.writeAll("\n");
    }
    return out.toOwnedSlice();
}

pub fn generateDocs(allocator: std.mem.Allocator, file_paths: []const []const u8, out_dir: []const u8) !usize {
    try std.fs.cwd().makePath(out_dir);

    var mods = std.ArrayList(DocModule).init(allocator);
    for (file_paths) |fp| {
        const src = try std.fs.cwd().readFileAlloc(allocator, fp, 8 * 1024 * 1024);
        var diags = diag.DiagList.init(allocator);
        var p = try parser.Parser.init(allocator, fp, src, &diags);
        const mod = try p.parseModule();
        const summary = try iface_sum.buildSummary(allocator, &mod);
        try mods.append(.{
            .mod_name = moduleBaseName(fp),
            .file_path = fp,
            .module = mod,
            .interface_hash = summary.interface_hash,
        });
    }

    // Sort deterministically by module name
    std.mem.sort(DocModule, mods.items, {}, struct {
        fn lessThan(_: void, a: DocModule, b: DocModule) bool {
            return std.mem.order(u8, a.mod_name, b.mod_name) == .lt;
        }
    }.lessThan);

    const index_html = try renderIndexHtml(allocator, mods.items);
    const index_path = try std.fmt.allocPrint(allocator, "{s}/index.html", .{out_dir});
    try std.fs.cwd().writeFile(.{ .sub_path = index_path, .data = index_html });

    for (mods.items) |dm| {
        const mod_html = try renderModuleHtml(allocator, dm);
        const mod_path = try std.fmt.allocPrint(allocator, "{s}/{s}.html", .{ out_dir, dm.mod_name });
        try std.fs.cwd().writeFile(.{ .sub_path = mod_path, .data = mod_html });
    }

    const llms_txt = try renderLlmsTxt(allocator, mods.items);
    const llms_path = try std.fmt.allocPrint(allocator, "{s}/llms.txt", .{out_dir});
    try std.fs.cwd().writeFile(.{ .sub_path = llms_path, .data = llms_txt });

    return mods.items.len;
}

test "docgen offline html and llms.txt strip impl bodies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const sample =
        \\/// Sample math module
        \\pub struct Counter
        \\    invariant self.n >= 0;
        \\{
        \\    n: i64,
        \\}
        \\
        \\/// Increment counter safely
        \\pub spec fn inc(in x: i64) -> i64 caps(pure)
        \\    requires x < 100;
        \\    ensures result == x + 1;
        \\;
        \\
        \\pub impl fn inc(in x: i64) -> i64 caps(pure) {
        \\    let secret_impl_marker: i64 = 42;
        \\    return x + 1 + (secret_impl_marker - secret_impl_marker);
        \\}
        \\
    ;

    var diags = diag.DiagList.init(alloc);
    var p = try parser.Parser.init(alloc, "sample.jig", sample, &diags);
    const mod = try p.parseModule();
    const sum = try iface_sum.buildSummary(alloc, &mod);

    const mods = [_]DocModule{.{
        .mod_name = "sample",
        .file_path = "sample.jig",
        .module = mod,
        .interface_hash = sum.interface_hash,
    }};

    const html = try renderModuleHtml(alloc, mods[0]);
    const llms = try renderLlmsTxt(alloc, &mods);

    // Zero external URLs
    try std.testing.expect(std.mem.indexOf(u8, html, "http://") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "https://") == null);
    // Valid HTML & contract content
    try std.testing.expect(std.mem.indexOf(u8, html, "<!DOCTYPE html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "spec fn inc") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "requires x &lt; 100;") != null);
    // Impl body strictly stripped from both HTML and llms.txt
    try std.testing.expect(std.mem.indexOf(u8, html, "secret_impl_marker") == null);
    try std.testing.expect(std.mem.indexOf(u8, llms, "secret_impl_marker") == null);
    try std.testing.expect(std.mem.indexOf(u8, llms, "pub spec fn inc") != null);
}
