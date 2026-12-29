const std = @import("std");
const vcgen = @import("smt/vcgen.zig");
const diag = @import("diag.zig");
const parser = @import("parser.zig");
const sema = @import("sema.zig");
const spec_lock = @import("spec_lock.zig");
const jir = @import("codegen.zig");
const codegen = @import("codegen.zig");
const smt = @import("smt/tir_bridge.zig");
const agent_server = @import("agent/server.zig");
const lsp_server = @import("lsp/server.zig");
const loader = @import("loader.zig");
const iface_sum = @import("interface_summary.zig");
const types = @import("types.zig");
const tir = @import("tir.zig");
const tir_opt = @import("tir_opt.zig");
const obj_cache = @import("driver/obj_cache.zig");
const tir_lower = @import("tir_lower.zig");
const borrow_check = @import("borrow_check.zig");
const comptime_eval = @import("comptime_eval.zig");
const mono = @import("mono.zig");
const c11_backend = @import("backend/c11.zig");
const qbe_backend = @import("backend/qbe.zig");
const test_runner = @import("test_runner.zig");
const pkg_mod = @import("pkg.zig");
const mcp_server = @import("mcp/server.zig");
const contract_instr = @import("contract_instr.zig");
const c_translate = @import("c_translate.zig");
const fmt_mod = @import("fmt.zig");
const docgen = @import("docgen.zig");

fn loadTransitiveSummaries(
    allocator: std.mem.Allocator,
    base_path: []const u8,
    root_mod: *const @import("ast.zig").Module,
    out_map: *std.StringHashMap(iface_sum.ModuleInterfaceSummary),
) anyerror!void {
    const Entry = struct { path: []const u8, mod: @import("ast.zig").Module };
    var queue = std.ArrayList(Entry).init(allocator);
    defer queue.deinit();
    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    try visited.put(base_path, {});
    try queue.append(.{ .path = base_path, .mod = root_mod.* });

    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const cur = queue.items[qi];
        const cur_dir = std.fs.path.dirname(cur.path) orelse ".";
        for (cur.mod.imports) |imp| {
            const imp_path = loader.resolveImportPath(allocator, cur_dir, imp.path) catch continue;
            const imp_src = std.fs.cwd().readFileAlloc(allocator, imp_path, 8 * 1024 * 1024) catch continue;
            var dummy_diags = diag.DiagList.init(allocator);
            var ip = parser.Parser.init(allocator, imp_path, imp_src, &dummy_diags) catch continue;
            const imod = ip.parseModule() catch continue;
            const isum = iface_sum.buildSummary(allocator, &imod) catch continue;
            if (!out_map.contains(imp.alias)) {
                try out_map.put(imp.alias, isum);
            }
            if (!visited.contains(imp_path)) {
                try visited.put(imp_path, {});
                try queue.append(.{ .path = imp_path, .mod = imod });
            }
        }
    }
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const args = try std.process.argsAlloc(allocator);
    if (args.len < 2) {
        try printUsage();
        std.process.exit(1);
    }

    const command = args[1];
    if (std.mem.eql(u8, command, "fmt")) {
        var check_only = false;
        var inputs = std.ArrayList([]const u8).init(allocator);
        var fi: usize = 2;
        while (fi < args.len) : (fi += 1) {
            const a = args[fi];
            if (std.mem.eql(u8, a, "--check")) {
                check_only = true;
            } else {
                try inputs.append(a);
            }
        }
        if (inputs.items.len == 0) {
            std.debug.print("usage: jig fmt [--check] <file_or_dir>...\n", .{});
            std.process.exit(1);
        }
        var files = std.ArrayList([]const u8).init(allocator);
        for (inputs.items) |inp| {
            if (std.mem.endsWith(u8, inp, ".jig")) {
                try files.append(inp);
            } else {
                var dir = std.fs.cwd().openDir(inp, .{ .iterate = true }) catch {
                    try files.append(inp);
                    continue;
                };
                defer dir.close();
                var walker = try dir.walk(allocator);
                defer walker.deinit();
                while (try walker.next()) |entry| {
                    if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".jig")) {
                        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ inp, entry.path });
                        try files.append(full);
                    }
                }
            }
        }
        var any_changed = false;
        const out_w = std.io.getStdOut().writer();
        for (files.items) |fp| {
            const raw = std.fs.cwd().readFileAlloc(allocator, fp, 8 * 1024 * 1024) catch |err| {
                std.debug.print("jig fmt: failed to read \'{s}\': {s}\n", .{ fp, @errorName(err) });
                std.process.exit(1);
            };
            const res = try fmt_mod.formatSource(allocator, raw);
            if (res.changed) {
                any_changed = true;
                if (check_only) {
                    const diff_txt = try fmt_mod.formatDiffSummary(allocator, fp, raw, res.formatted);
                    try out_w.writeAll(diff_txt);
                } else {
                    try std.fs.cwd().writeFile(.{ .sub_path = fp, .data = res.formatted });
                }
            }
        }
        if (check_only and any_changed) std.process.exit(1);
        return;
    }
    if (std.mem.eql(u8, command, "doc")) {
        var out_dir: []const u8 = "docs_out";
        var inputs = std.ArrayList([]const u8).init(allocator);
        var di: usize = 2;
        while (di < args.len) : (di += 1) {
            const a = args[di];
            if (std.mem.eql(u8, a, "-o") and di + 1 < args.len) {
                di += 1;
                out_dir = args[di];
            } else if (std.mem.startsWith(u8, a, "--out=")) {
                out_dir = a["--out=".len..];
            } else {
                try inputs.append(a);
            }
        }
        if (inputs.items.len == 0) {
            std.debug.print("usage: jig doc -o <dir> <file_or_dir>...\n", .{});
            std.process.exit(1);
        }
        var files = std.ArrayList([]const u8).init(allocator);
        for (inputs.items) |inp| {
            if (std.mem.endsWith(u8, inp, ".jig")) {
                try files.append(inp);
            } else {
                var dir = std.fs.cwd().openDir(inp, .{ .iterate = true }) catch {
                    try files.append(inp);
                    continue;
                };
                defer dir.close();
                var walker = try dir.walk(allocator);
                defer walker.deinit();
                while (try walker.next()) |entry| {
                    if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".jig")) {
                        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ inp, entry.path });
                        try files.append(full);
                    }
                }
            }
        }
        const count = try docgen.generateDocs(allocator, files.items, out_dir);
        try std.io.getStdOut().writer().print("jig doc: generated {d} module(s) + llms.txt in {s}\n", .{ count, out_dir });
        return;
    }
    if (std.mem.eql(u8, command, "translate-c")) {
        var header_path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var inc_dirs = std.ArrayList([]const u8).init(allocator);
        var defines = std.ArrayList([]const u8).init(allocator);
        var ti: usize = 2;
        while (ti < args.len) : (ti += 1) {
            const a = args[ti];
            if (std.mem.eql(u8, a, "-o") and ti + 1 < args.len) {
                ti += 1;
                out_path = args[ti];
            } else if (std.mem.eql(u8, a, "-I") and ti + 1 < args.len) {
                ti += 1;
                try inc_dirs.append(args[ti]);
            } else if (std.mem.startsWith(u8, a, "-I") and a.len > 2) {
                try inc_dirs.append(a[2..]);
            } else if (std.mem.eql(u8, a, "-D") and ti + 1 < args.len) {
                ti += 1;
                try defines.append(args[ti]);
            } else if (std.mem.startsWith(u8, a, "-D") and a.len > 2) {
                try defines.append(a[2..]);
            } else if (!std.mem.startsWith(u8, a, "-")) {
                header_path = a;
            }
        }
        const hp = header_path orelse {
            try std.io.getStdErr().writer().writeAll("usage: jig translate-c <header.h> [-I <dir>] [-D <KEY=VAL>] [-o <out.jig>]\n");
            std.process.exit(1);
        };
        const generated = c_translate.translateHeader(allocator, .{
            .header_path = hp,
            .include_dirs = inc_dirs.items,
            .defines = defines.items,
        }) catch |err| {
            try std.io.getStdErr().writer().print("jig translate-c: failed to translate '{s}': {s}\n", .{ hp, @errorName(err) });
            std.process.exit(1);
        };
        if (out_path) |op| {
            try std.fs.cwd().writeFile(.{ .sub_path = op, .data = generated });
        } else {
            try std.io.getStdOut().writeAll(generated);
        }
        return;
    }
    if (std.mem.eql(u8, command, "serve")) {
        var use_mcp = false;
        var ws_root: []const u8 = ".";
        var srv_forbid_unsafe = false;
        var si: usize = 2;
        while (si < args.len) : (si += 1) {
            const a = args[si];
            if (std.mem.eql(u8, a, "--mcp")) {
                use_mcp = true;
            } else if (std.mem.startsWith(u8, a, "--workspace=")) {
                ws_root = a["--workspace=".len..];
            } else if (std.mem.eql(u8, a, "--forbid-unsafe")) {
                srv_forbid_unsafe = true;
            }
        }
        if (use_mcp) {
            try mcp_server.run(allocator, .{ .workspace_root = ws_root, .forbid_unsafe = srv_forbid_unsafe });
        } else {
            try agent_server.runStdioServer(allocator);
        }
        return;
    }
    if (std.mem.eql(u8, command, "lsp")) {
        try lsp_server.runStdioLspServer(allocator);
        return;
    }
    if (std.mem.eql(u8, command, "bench")) {
        var json_out = false;
        var iters: usize = 200;
        var warmup: usize = 20;
        var filter: ?[]const u8 = null;
        var bench_file: ?[]const u8 = null;
        var bi: usize = 2;
        while (bi < args.len) : (bi += 1) {
            const a = args[bi];
            if (std.mem.eql(u8, a, "--json") or std.mem.eql(u8, a, "--format=json")) {
                json_out = true;
            } else if (std.mem.startsWith(u8, a, "--iters=")) {
                iters = std.fmt.parseInt(usize, a["--iters=".len..], 10) catch 200;
            } else if (std.mem.startsWith(u8, a, "--warmup=")) {
                warmup = std.fmt.parseInt(usize, a["--warmup=".len..], 10) catch 20;
            } else if (std.mem.startsWith(u8, a, "--filter=")) {
                filter = a["--filter=".len..];
            } else if (bench_file == null) {
                bench_file = a;
            }
        }
        const bf = bench_file orelse {
            std.debug.print("usage: jig bench <file.jig> [--json] [--iters=N] [--warmup=N] [--filter=<pat>]\n", .{});
            std.process.exit(1);
        };
        const summary = try test_runner.runBenchInFile(allocator, bf, iters, warmup, filter);
        const out_w = std.io.getStdOut().writer();
        if (json_out) {
            try summary.writeJson(out_w);
        } else {
            for (summary.results) |r| {
                try out_w.print("bench {s}: iters={d} min={d}ns p50={d}ns p99={d}ns max={d}ns ({d:.0} ops/s)\n", .{
                    r.name, r.iters, r.min_ns, r.p50_ns, r.p99_ns, r.max_ns, r.ops_per_sec,
                });
            }
        }
        return;
    }
    if (std.mem.eql(u8, command, "test")) {
        var json_out = false;
        var fuzz_n: ?usize = null;
        var seed: u64 = test_runner.SplitMix64.default_seed;
        var replay_ce_path: ?[]const u8 = null;
        var filter: ?[]const u8 = null;
        var check_contracts: bool = true;
        var target_file: ?[]const u8 = null;
        var ti: usize = 2;
        while (ti < args.len) : (ti += 1) {
            const a = args[ti];
            if (std.mem.eql(u8, a, "--json") or std.mem.eql(u8, a, "--format=json")) {
                json_out = true;
            } else if (std.mem.startsWith(u8, a, "--fuzz=")) {
                fuzz_n = std.fmt.parseInt(usize, a["--fuzz=".len..], 10) catch 200;
            } else if (std.mem.startsWith(u8, a, "--seed=")) {
                seed = std.fmt.parseInt(u64, a["--seed=".len..], 0) catch test_runner.SplitMix64.default_seed;
            } else if (std.mem.startsWith(u8, a, "--replay-ce=")) {
                replay_ce_path = a["--replay-ce=".len..];
            } else if (std.mem.eql(u8, a, "--replay-ce") and ti + 1 < args.len) {
                ti += 1;
                replay_ce_path = args[ti];
            } else if (std.mem.startsWith(u8, a, "--filter=")) {
                filter = a["--filter=".len..];
            } else if (std.mem.eql(u8, a, "--no-check-contracts")) {
                check_contracts = false;
            } else if (!std.mem.startsWith(u8, a, "-")) {
                target_file = a;
            }
        }
        const out_w = std.io.getStdOut().writer();
        if (replay_ce_path) |rpath| {
            const rep = try test_runner.replayCounterexample(allocator, target_file, rpath);
            if (json_out) {
                try out_w.print("{{\"schema_version\":\"1.0\",\"command\":\"test\",\"replay\":\"{s}\",\"reproduced\":{s}}}\n", .{ rep.status, if (rep.reproduced) "true" else "false" });
            } else {
                try out_w.print("{s}: {s}\n", .{ rep.status, rep.detail });
            }
            if (!rep.reproduced) std.process.exit(1);
            return;
        }
        if (fuzz_n) |fn_count| {
            const tf = target_file orelse {
                try printUsage();
                std.process.exit(1);
            };
            const summary = try test_runner.runFuzzOnFile(allocator, tf, fn_count, seed);
            if (json_out) {
                try summary.writeJson(out_w);
            } else {
                try out_w.print("fuzz ({d} iters): passed={d}, failed={d}\n", .{ fn_count, summary.passed, summary.failed });
                for (summary.cases) |c| {
                    if (c.message.len > 0) try out_w.print("  [{s}] {s}: {s}\n", .{ if (c.passed) "PASS" else "FAIL", c.name, c.message });
                }
            }
            if (summary.failed > 0) std.process.exit(1);
            return;
        }
        const tf = target_file orelse {
            try printUsage();
            std.process.exit(1);
        };
        const summary = try test_runner.runTestsInFileWithOpts(allocator, tf, filter, check_contracts);
        if (json_out) {
            try summary.writeJson(out_w);
        } else {
            try out_w.print("jig test {s}: passed={d}, failed={d}\n", .{ tf, summary.passed, summary.failed });
        }
        if (summary.failed > 0) std.process.exit(1);
        return;
    }
    if (std.mem.eql(u8, command, "pkg")) {
        const sub = if (args.len > 2) args[2] else "";
        const manifest_path = if (args.len > 3) args[3] else "jig.toml";
        const lock_path = if (args.len > 4) args[4] else "jig.lock";
        const msrc_txt = std.fs.cwd().readFileAlloc(allocator, manifest_path, 1024 * 1024) catch |err| {
            std.debug.print("E_PKG_MANIFEST_INVALID: failed to read {s}: {s}\n", .{ manifest_path, @errorName(err) });
            std.process.exit(1);
        };
        const manifest = pkg_mod.parseManifest(allocator, msrc_txt) catch |err| {
            std.debug.print("E_PKG_MANIFEST_INVALID: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        const mdir = std.fs.path.dirname(manifest_path) orelse ".";
        const lock_json = try pkg_mod.buildLockfileJson(allocator, mdir, &manifest);
        if (std.mem.eql(u8, sub, "lock")) {
            try std.fs.cwd().writeFile(.{ .sub_path = lock_path, .data = lock_json });
            try std.io.getStdOut().writer().print("locked {d} dependency package(s) -> {s}\n", .{ manifest.dependencies.len, lock_path });
            return;
        } else if (std.mem.eql(u8, sub, "verify")) {
            const existing = std.fs.cwd().readFileAlloc(allocator, lock_path, 4 * 1024 * 1024) catch {
                std.debug.print("E_PKG_LOCK_MISMATCH: missing lockfile {s}\n", .{lock_path});
                std.process.exit(1);
            };
            if (!std.mem.eql(u8, existing, lock_json)) {
                std.debug.print("E_PKG_LOCK_MISMATCH: dependency interface hash or spec_lock_merkle mismatch against {s}\n", .{lock_path});
                std.process.exit(1);
            }
            try std.io.getStdOut().writer().print("verified jig.lock OK ({d} dependency package(s))\n", .{manifest.dependencies.len});
            return;
        }
        try printUsage();
        std.process.exit(1);
    }
    var format_json = false;
    var dump_mono = false;
    var dump_qbe = false;
    var backend_name: []const u8 = "auto";
    var opt_level: tir.OptLevel = .safe;
    var cpu_target: ?[]const u8 = null;
    var cc_override: ?[]const u8 = null;
    var enable_lto: bool = false;
    var no_cc_flag: bool = false;
    var target_name: []const u8 = "native";
    var debug_info = false;
    var forbid_unsafe = false;
    var comptime_max_steps: u64 = comptime_eval.DEFAULT_MAX_STEPS;
    var max_embed_bytes: usize = comptime_eval.DEFAULT_MAX_EMBED_BYTES;
    var freestanding_flag = false;
    var check_contracts_build = false;
    var repair_sketch = false;
    var lock_specs_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var emit_str: ?[]const u8 = null;
    var smt_timeout_ms: u32 = 500;
    var input_file: ?[]const u8 = null;
    var extra_links = std.ArrayList([]const u8).init(allocator);
    var link_zig_files = std.ArrayList([]const u8).init(allocator);
    var link_libs = std.ArrayList([]const u8).init(allocator);
    var run_args = std.ArrayList([]const u8).init(allocator);

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--format=json")) {
            format_json = true;
        } else if (std.mem.eql(u8, a, "--dump-mono")) {
            dump_mono = true;
        } else if (std.mem.eql(u8, a, "--dump-qbe")) {
            dump_qbe = true;
        } else if (std.mem.startsWith(u8, a, "--backend=")) {
            backend_name = a["--backend=".len..];
        } else if (std.mem.startsWith(u8, a, "--opt=")) {
            const ostr = a["--opt=".len..];
            opt_level = tir.OptLevel.fromStr(ostr) orelse .safe;
        } else if (std.mem.startsWith(u8, a, "--cpu=")) {
            cpu_target = a["--cpu=".len..];
        } else if (std.mem.startsWith(u8, a, "--cc=")) {
            cc_override = a["--cc=".len..];
        } else if (std.mem.eql(u8, a, "--lto")) {
            enable_lto = true;
        } else if (std.mem.eql(u8, a, "--no-cc")) {
            no_cc_flag = true;
        } else if (std.mem.startsWith(u8, a, "--emit-qbe-rt=")) {
            const rt_out = a["--emit-qbe-rt=".len..];
            try std.fs.cwd().writeFile(.{ .sub_path = rt_out, .data = qbe_backend.getQbeRtCSrc() });
            return;
        } else if (std.mem.startsWith(u8, a, "--target=")) {
            target_name = a["--target=".len..];
            if (std.mem.eql(u8, target_name, "freestanding-c11") or std.mem.eql(u8, target_name, "wasm32-wasi")) {
                backend_name = "c11";
            }
        } else if (std.mem.eql(u8, a, "--debug")) {
            debug_info = true;
        } else if (std.mem.eql(u8, a, "--forbid-unsafe")) {
            forbid_unsafe = true;
        } else if (std.mem.startsWith(u8, a, "--comptime-max-steps=")) {
            const vstr = a["--comptime-max-steps=".len..];
            comptime_max_steps = std.fmt.parseInt(u64, vstr, 10) catch comptime_eval.DEFAULT_MAX_STEPS;
        } else if (std.mem.startsWith(u8, a, "--max-embed-bytes=")) {
            const vstr = a["--max-embed-bytes=".len..];
            max_embed_bytes = std.fmt.parseInt(usize, vstr, 10) catch comptime_eval.DEFAULT_MAX_EMBED_BYTES;
        } else if (std.mem.eql(u8, a, "--freestanding")) {
            freestanding_flag = true;
        } else if (std.mem.eql(u8, a, "--check-contracts")) {
            check_contracts_build = true;
        } else if (std.mem.eql(u8, a, "--repair-sketch")) {
            repair_sketch = true;
        } else if (std.mem.startsWith(u8, a, "--lock-specs=")) {
            lock_specs_path = a["--lock-specs=".len..];
        } else if (std.mem.eql(u8, a, "--lock-specs") and i + 1 < args.len) {
            i += 1;
            lock_specs_path = args[i];
        } else if (std.mem.startsWith(u8, a, "--timeout-ms=")) {
            smt_timeout_ms = std.fmt.parseInt(u32, a["--timeout-ms=".len..], 10) catch 500;
        } else if (std.mem.startsWith(u8, a, "--rlimit=")) {
            vcgen.global_rlimit = std.fmt.parseInt(u64, a["--rlimit=".len..], 10) catch 5_000_000;
        } else if (std.mem.eql(u8, a, "--no-vc-cache")) {
            vcgen.global_use_vc_cache = false;
        } else if (std.mem.eql(u8, a, "--")) {
            i += 1;
            while (i < args.len) : (i += 1) try run_args.append(args[i]);
            break;
        } else if (std.mem.startsWith(u8, a, "--link=")) {
            try extra_links.append(a["--link=".len..]);
        } else if (std.mem.eql(u8, a, "--link") and i + 1 < args.len) {
            i += 1;
            try extra_links.append(args[i]);
        } else if (std.mem.startsWith(u8, a, "--link-zig=")) {
            try link_zig_files.append(a["--link-zig=".len..]);
        } else if (std.mem.eql(u8, a, "--link-zig") and i + 1 < args.len) {
            i += 1;
            try link_zig_files.append(args[i]);
        } else if (std.mem.startsWith(u8, a, "--link-lib=")) {
            try link_libs.append(a["--link-lib=".len..]);
        } else if (std.mem.eql(u8, a, "--link-lib") and i + 1 < args.len) {
            i += 1;
            try link_libs.append(args[i]);
        } else if (std.mem.startsWith(u8, a, "--emit=")) {
            emit_str = a["--emit=".len..];
        } else if (std.mem.eql(u8, a, "--emit") and i + 1 < args.len) {
            i += 1;
            emit_str = args[i];
        } else if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (!std.mem.startsWith(u8, a, "-")) {
            input_file = a;
        }
    }

    if (input_file == null) {
        if (std.fs.cwd().readFileAlloc(allocator, "jig.toml", 1024 * 1024)) |toml_src| {
            if (@import("pkg.zig").parseManifest(allocator, toml_src)) |manifest| {
                input_file = manifest.entry;
                if (manifest.forbid_unsafe) forbid_unsafe = true;
            } else |_| {}
        } else |_| {}
    }

    if (input_file == null) {
        try printUsage();
        std.process.exit(1);
    }

    const file_path = input_file.?;
    // T34.3: Propagate [policy] forbid_unsafe = true from nearest jig.toml into CLI checks.
    if (!forbid_unsafe) {
        const start_dir = std.fs.path.dirname(file_path) orelse ".";
        const cand_toml = try std.fs.path.join(allocator, &[_][]const u8{ start_dir, "jig.toml" });
        if (std.fs.cwd().readFileAlloc(allocator, cand_toml, 1024 * 1024)) |toml_src| {
            if (@import("pkg.zig").parseManifest(allocator, toml_src)) |manifest| {
                if (manifest.forbid_unsafe) forbid_unsafe = true;
            } else |_| {}
        } else |_| {}
    }
    const timer = std.time.milliTimestamp();
    const raw_source = std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024) catch |err| {
        std.debug.print("jig: failed to read '{s}': {s}\n", .{ file_path, @errorName(err) });
        std.process.exit(1);
    };
    const source = if (check_contracts_build and (std.mem.eql(u8, command, "build") or std.mem.eql(u8, command, "run")))
        (try contract_instr.instrumentSource(allocator, file_path, raw_source)).source
    else
        raw_source;

    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &diags);
    const module = try p.parseModule();
    if (module.imports.len > 0) {
        _ = try loader.loadModuleGraph(allocator, file_path, &diags);
        if (diags.hasErrors()) {
            try emitDiags(&diags, format_json, command, 0, timer);
            std.process.exit(1);
        }
    }

    if (std.mem.eql(u8, command, "interface-summary")) {
        const sum = try iface_sum.buildSummary(allocator, &module);
        const out = std.io.getStdOut().writer();
        try sum.writeJson(out);
        try out.writeByte('\n');
        return;
    }

    // Load opaque Module Interface Summaries for direct and transitive imports (NEVER merge imported ASTs!)
    var imported_summaries = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
    const mod_dir = std.fs.path.dirname(file_path) orelse ".";
    try loadTransitiveSummaries(allocator, file_path, &module, &imported_summaries);

    const cfg_backend: []const u8 = if (std.mem.eql(u8, backend_name, "auto"))
        (if (qbe_backend.isQbeAvailable(allocator)) "qbe" else "c11")
    else
        backend_name;
    types.active_target = types.TargetSpec.fromName(target_name) orelse types.TargetSpec.host();
    const is_freestanding = freestanding_flag or types.active_target.freestanding or std.mem.eql(u8, target_name, "freestanding");
    const cfg_os: []const u8 = if (is_freestanding)
        "freestanding"
    else if (std.mem.eql(u8, target_name, "wasm32-wasi"))
        "wasi"
    else if (std.mem.indexOf(u8, target_name, "macos") != null)
        "macos"
    else if (std.mem.indexOf(u8, target_name, "windows") != null)
        "windows"
    else if (std.mem.indexOf(u8, target_name, "linux") != null)
        "linux"
    else
        switch (@import("builtin").os.tag) {
            .linux => "linux",
            .macos => "macos",
            .windows => "windows",
            .wasi => "wasi",
            else => "freestanding",
        };
    const cfg_arch: []const u8 = if (std.mem.indexOf(u8, target_name, "aarch64") != null)
        "aarch64"
    else if (std.mem.indexOf(u8, target_name, "riscv64") != null)
        "riscv64"
    else if (std.mem.indexOf(u8, target_name, "wasm32") != null)
        "wasm32"
    else if (std.mem.indexOf(u8, target_name, "x86_64") != null)
        "x86_64"
    else
        switch (@import("builtin").cpu.arch) {
            .x86_64 => "x86_64",
            .aarch64 => "aarch64",
            .riscv64 => "riscv64",
            .wasm32 => "wasm32",
            else => "x86_64",
        };
    if (!p.had_error) {
        comptime_eval.pruneCfgInModule(&module, .{
            .os = cfg_os,
            .arch = cfg_arch,
            .backend = cfg_backend,
            .freestanding = is_freestanding,
            .debug = debug_info,
        });
        try comptime_eval.resolveEmbedFiles(allocator, &module, file_path, ".", max_embed_bytes, &diags);
    }

    var sem = sema.Sema.init(allocator, &module, &diags, .{
        .forbid_unsafe = forbid_unsafe,
        .imported_summaries = &imported_summaries,
    });
    if (!p.had_error and !diags.hasErrors()) {
        try sem.analyze();
        if (!diags.hasErrors()) {
            var ct_typed = sem.asTypedModule();
            try comptime_eval.evalModule(allocator, &module, &ct_typed, &diags, comptime_max_steps);
        }
        if (!diags.hasErrors()) {
            const typed = sem.asTypedModule();
            const lowered = try tir_lower.lowerModule(allocator, &typed);
            try borrow_check.checkModule(allocator, &lowered, typed.pool, &diags);
        }
    }

    if (std.mem.eql(u8, command, "lock-specs")) {
        if (diags.hasErrors()) {
            try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
            std.process.exit(1);
        }
        const manifest = out_path orelse "specs.lock.json";
        const count = try spec_lock.writeLockManifest(allocator, &module, manifest);
        if (format_json) {
            const out = std.io.getStdOut().writer();
            try out.print("{{\"protocol_version\":\"0.1.0\",\"command\":\"lock-specs\",\"ok\":true,\"manifest\":\"{s}\",\"specs_locked\":{d}}}\n", .{ manifest, count });
        } else {
            const out = std.io.getStdOut().writer();
            try out.print("locked {d} spec(s) -> {s}\n", .{ count, manifest });
        }
        return;
    }

    if (lock_specs_path) |lp| {
        try spec_lock.verifyLockManifest(allocator, &module, lp, &diags);
    }
    try pkg_mod.checkWorkspaceLockForFile(allocator, file_path, &diags);

    if (std.mem.eql(u8, command, "check")) {
        try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
        if (diags.hasErrors()) std.process.exit(1);
        return;
    }

    if (diags.hasErrors()) {
        try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
        std.process.exit(1);
    }

    if (std.mem.eql(u8, command, "verify")) {
        const typed = sem.asTypedModule();
        const vs = try smt.verifyModule(allocator, &typed, &imported_summaries, &diags, smt_timeout_ms);
        if (repair_sketch and diags.hasErrors()) {
            const first_decl = if (diags.items.items.len > 0) diags.items.items[0].decl_id else "";
            const sketch = try mcp_server.buildRepairSketch(allocator, file_path, raw_source, first_decl);
            try std.io.getStdOut().writeAll(sketch);
            try std.io.getStdOut().writer().writeByte('\n');
            std.process.exit(1);
        }
        try emitDiagsWithStats(&diags, format_json, command, sem.decls_analyzed, timer, vs);
        if (diags.hasErrors()) std.process.exit(1);
        return;
    }

    if (std.mem.eql(u8, command, "build") or std.mem.eql(u8, command, "run")) {
        if (dump_mono) {
            const typed = sem.asTypedModule();
            const mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            try mono.dumpMono(&mono_mod, typed.pool, std.io.getStdOut().writer());
            return;
        }
        if (dump_qbe) {
            const typed = sem.asTypedModule();
            const mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            const il = try qbe_backend.emitQbeIl(allocator, &mono_mod, typed.pool);
            try std.io.getStdOut().writeAll(il);
            return;
        }
        c11_backend.global_debug_info = debug_info;
        qbe_backend.global_debug_info = debug_info;
        c11_backend.global_freestanding = types.active_target.freestanding or freestanding_flag;
        c11_backend.global_wasm32 = std.mem.eql(u8, target_name, "wasm32-wasi");
        c11_backend.global_target_triple = if (!std.mem.eql(u8, target_name, "native")) types.active_target.zig_cc_target else null;
        qbe_backend.global_target = types.active_target.qbe_target;
        qbe_backend.global_cc_target = if (!std.mem.eql(u8, target_name, "native")) types.active_target.zig_cc_target else null;
        // T42.2: Load nearest jig.toml [build] config and reject path traversal with E_PKG_MANIFEST_INVALID
        const found_manifest = pkg_mod.findNearestManifest(allocator, file_path) catch |err| {
            const msg = if (err == error.PathTraversal)
                "jig.toml [build] contains path traversal or absolute path outside workspace"
            else
                "invalid jig.toml manifest";
            try diags.add("<manifest>", "E_PKG_MANIFEST_INVALID", .{ .file = file_path }, msg, &.{}, "");
            try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
            std.process.exit(1);
        };
        const resolved_emit = emit_str orelse (if (found_manifest) |fm| fm.manifest.build.artifact else "exe");

        // T42.3: --emit=c-header generates <name>.h directly from typed AST
        if (std.mem.eql(u8, resolved_emit, "c-header")) {
            const typed = sem.asTypedModule();
            const stem = std.fs.path.stem(file_path);
            var guard_buf = std.ArrayList(u8).init(allocator);
            for (stem) |ch| {
                if ((ch >= 'a' and ch <= 'z')) {
                    try guard_buf.append(ch - 32);
                } else if ((ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9')) {
                    try guard_buf.append(ch);
                } else {
                    try guard_buf.append('_');
                }
            }
            try guard_buf.appendSlice("_H");
            const hdr = try c11_backend.emitCHeader(allocator, &module, &typed, guard_buf.items);
            const hdr_out = out_path orelse try std.fmt.allocPrint(allocator, "{s}.h", .{stem});
            try std.fs.cwd().writeFile(.{ .sub_path = hdr_out, .data = hdr });
            return;
        }

        const emit_mode: c11_backend.EmitMode = if (std.mem.eql(u8, resolved_emit, "static-lib"))
            .static_lib
        else if (std.mem.eql(u8, resolved_emit, "shared-lib"))
            .shared_lib
        else if (std.mem.eql(u8, resolved_emit, "obj"))
            .obj
        else
            .exe;

        const effective_backend: []const u8 = if ((emit_mode != .exe or !std.mem.eql(u8, target_name, "native")) and (std.mem.eql(u8, backend_name, "auto") or std.mem.eql(u8, backend_name, "zig")))
            "c11"
        else if (std.mem.eql(u8, backend_name, "auto"))
            (if (qbe_backend.isQbeAvailable(allocator)) "qbe" else "c11")
        else
            backend_name;

        const build_dir = try std.fmt.allocPrint(allocator, "/tmp/jig_cu_{d}", .{std.time.milliTimestamp()});
        try std.fs.cwd().makePath(build_dir);

        // Compile [build] c_sources and append [build] link_libs
        if (found_manifest) |fm| {
            if (fm.manifest.build.c_sources.len > 0) {
                const c_objs = pkg_mod.compileCSources(allocator, fm.dir, fm.manifest.build, build_dir, emit_mode != .exe) catch {
                    try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "failed to compile C sources listed in jig.toml [build]", &.{}, "");
                    try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                    std.process.exit(1);
                };
                for (c_objs) |obj_p| try extra_links.append(obj_p);
            }
            for (fm.manifest.build.link_libs) |lib| try link_libs.append(lib);
        }

        // Collect exported pub non-generic function names for library emit modes
        var export_fn_names = std.ArrayList([]const u8).init(allocator);
        for (module.decls) |d| {
            if (d == .impl_fn and d.impl_fn.is_pub and d.impl_fn.generic_params.len == 0 and !std.mem.eql(u8, d.impl_fn.name, "main")) {
                try export_fn_names.append(d.impl_fn.name);
            }
        }
        c11_backend.global_emit_mode = emit_mode;
        c11_backend.global_export_fns = export_fn_names.items;
        qbe_backend.global_emit_mode = emit_mode;
        if (link_zig_files.items.len > 0) {
            const zig_exe = try codegen.findZigExecutable(allocator);
            for (link_zig_files.items, 0..) |zf, zidx| {
                const lib_path = try std.fmt.allocPrint(allocator, "{s}/libjig_zig_bridge_{d}.a", .{ build_dir, zidx });
                const emit_flag = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{lib_path});
                var zc = std.process.Child.init(&[_][]const u8{ zig_exe, "build-lib", "-O", "ReleaseSafe", "-fcompiler-rt", "-lc", emit_flag, zf }, allocator);
                zc.stderr_behavior = .Pipe;
                zc.stdout_behavior = .Pipe;
                try zc.spawn();
                const zerr = try zc.stderr.?.readToEndAlloc(allocator, 256 * 1024);
                const zterm = try zc.wait();
                if (zterm != .Exited or zterm.Exited != 0) {
                    std.debug.print("zig build-lib failed for {s}:\n{s}\n", .{ zf, zerr });
                    try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "zig build-lib failed for --link-zig bridge", &.{}, "");
                    try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                    std.process.exit(1);
                }
                try extra_links.append(lib_path);
            }
            try link_libs.append("pthread");
            try link_libs.append("m");
        }
        c11_backend.global_extra_links = extra_links.items;
        c11_backend.global_link_libs = link_libs.items;
        qbe_backend.global_extra_links = extra_links.items;
        qbe_backend.global_link_libs = link_libs.items;
        c11_backend.global_opt_level = opt_level;
        c11_backend.global_cpu = cpu_target;
        c11_backend.global_cc = cc_override;
        c11_backend.global_lto = enable_lto;
        qbe_backend.global_opt_level = opt_level;
    qbe_backend.global_no_cc = no_cc_flag;
        var proved_set = vcgen.ProvedSiteSet{};
        var build_vs = smt.VerifyStats{};
        if (opt_level == .proven) {
            var verify_diags = diag.DiagList.init(allocator);
            const typed_v = sem.asTypedModule();
            build_vs = try smt.verifyModule(
                allocator,
                &typed_v,
                if (imported_summaries.count() > 0) &imported_summaries else null,
                &verify_diags,
                smt_timeout_ms,
            );
            const clean = (build_vs.refuted == 0 and build_vs.unknown == 0 and build_vs.vacuous == 0 and !verify_diags.hasErrors());
            proved_set = .{
                .sites = if (clean) build_vs.proved_sites else &.{},
                .module_verified_clean = clean,
            };
        }
        c11_backend.global_proved_sites = proved_set;
        qbe_backend.global_proved_sites = proved_set;
        var build_cg_stats = tir.CodegenStats{};
        const exe_path = out_path orelse try std.fmt.allocPrint(allocator, "/tmp/jig_bin_{d}", .{std.time.milliTimestamp()});
        const jm = try jir.lowerFromAst(allocator, &module);

        if (std.mem.eql(u8, effective_backend, "llvm")) {
            try diags.add("<codegen>", "E_BACKEND_UNSUPPORTED", .{ .file = file_path }, "LLVM backend has been retired; use `--backend=qbe` for fast native builds or `--backend=c11 --opt=proven` for proof-directed native optimization", &.{}, "pass `--backend=qbe` or `--backend=c11 --opt=proven`");
            try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
            std.process.exit(1);
        } else if (std.mem.eql(u8, effective_backend, "qbe")) {
            const typed = sem.asTypedModule();
            var mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            try tir_opt.optimizeModule(allocator, &mono_mod, typed.pool, opt_level);
            const il = qbe_backend.emitQbeIl(allocator, &mono_mod, typed.pool) catch |err| {
                if (err == error.UnsupportedTarget) {
                    try diags.add("<codegen>", "E_UNSUPPORTED_TARGET", .{ .file = file_path }, "inline assembly (`asm`) is not supported by the qbe backend; use `--backend=c11` or gate with `@cfg`", &.{}, "switch to `--backend=c11`");
                    try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                    std.process.exit(1);
                }
                return err;
            };
            const tmp_ssa = try std.fmt.allocPrint(allocator, "{s}/main.ssa", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = tmp_ssa, .data = il });
            qbe_backend.compileQbeToArtifact(allocator, tmp_ssa, exe_path, emit_mode) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "qbe backend failed to compile SSA IL (is `qbe` installed on PATH?)", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
            build_cg_stats = qbe_backend.last_codegen_stats;
        } else if (std.mem.eql(u8, effective_backend, "c11")) {
            const typed = sem.asTypedModule();
            var mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            try tir_opt.optimizeModule(allocator, &mono_mod, typed.pool, opt_level);
            if (std.posix.getenv("JIG_EMIT_C")) |emit_path| {
                const full_c = try c11_backend.emitC11FromMono(allocator, &mono_mod, typed.pool);
                try std.fs.cwd().writeFile(.{ .sub_path = emit_path, .data = full_c });
            }
            if (emit_mode == .exe and !c11_backend.global_freestanding and module.imports.len > 0) {
                var unit_infos = std.ArrayList(UnitCacheInfo).init(allocator);
                var iface_map = std.StringHashMap([]const u8).init(allocator);
                var visited_u = std.StringHashMap(void).init(allocator);
                try collectUnitCacheInfos(allocator, file_path, &module, true, &visited_u, &iface_map, &unit_infos);

                var obj_files = std.ArrayList([]const u8).init(allocator);
                var recompiled_units: usize = 0;
                var cache_hits: usize = 0;
                var agg_stats = tir.CodegenStats{};
                for (unit_infos.items, 0..) |uinfo, uidx| {
                    var dep_ifaces = std.ArrayList(obj_cache.DepInterface).init(allocator);
                    for (uinfo.dep_aliases, 0..) |dal, di| {
                        const dh = iface_map.get(uinfo.dep_paths[di]) orelse "";
                        try dep_ifaces.append(.{ .alias = dal, .interface_hash = dh });
                    }
                    // Per-unit fingerprint: root flag + owned monomorphized symbol names + unit proved sites.
                    var ufp_buf = std.ArrayList(u8).init(allocator);
                    const san_env = std.posix.getenv("JIG_SANITIZE") orelse "";
                    try ufp_buf.writer().print("root={};san={s};cpu={s};cc={s};lto={};dbg={};", .{
                        uinfo.is_root,
                        san_env,
                        c11_backend.global_cpu orelse "",
                        c11_backend.global_cc orelse "",
                        c11_backend.global_lto,
                        c11_backend.global_debug_info,
                    });
                    for (mono_mod.functions) |*mf| {
                        const belongs = if (mf.span.file.len > 0) std.mem.eql(u8, mf.span.file, uinfo.file_path) else uinfo.is_root;
                        if (belongs) {
                            try ufp_buf.writer().print("fn:{s};", .{mf.name});
                        }
                    }
                    for (proved_set.sites) |ps| {
                        if (ps.file.len == 0 or std.mem.eql(u8, ps.file, uinfo.file_path)) {
                            try ufp_buf.writer().print("ps:{s}:{d}:{d};", .{ ps.fn_name, ps.byte_start, @intFromEnum(ps.kind) });
                        }
                    }
                    const key = try obj_cache.computeUnitKey(
                        allocator,
                        types.active_target.name,
                        "c11",
                        opt_level,
                        uinfo.file_path,
                        uinfo.source_bytes,
                        dep_ifaces.items,
                        ufp_buf.items,
                    );
                    const obj_path = try obj_cache.cachedObjPath(
                        allocator,
                        ".jig-cache",
                        types.active_target.name,
                        "c11",
                        opt_level,
                        &key,
                    );
                    if (obj_cache.hasCachedObj(obj_path)) {
                        cache_hits += 1;
                        const ust = obj_cache.readUnitStats(allocator, obj_path);
                        agg_stats.elided_bounds_checks += ust.elided_bounds_checks;
                        agg_stats.elided_overflow_checks += ust.elided_overflow_checks;
                        agg_stats.elided_div_checks += ust.elided_div_checks;
                        agg_stats.retained_checks += ust.retained_checks;
                        agg_stats.proved_restrict_params += ust.proved_restrict_params;
                    } else {
                        recompiled_units += 1;
                        try obj_cache.ensureParentDir(obj_path);
                        const unit_c_code = try c11_backend.emitC11UnitFromMono(allocator, &mono_mod, typed.pool, uinfo.file_path, uinfo.is_root);
                        const tmp_uc = try std.fmt.allocPrint(allocator, "{s}/unit_{d}.c", .{ build_dir, uidx });
                        try std.fs.cwd().writeFile(.{ .sub_path = tmp_uc, .data = unit_c_code });
                        c11_backend.compileCToObj(allocator, tmp_uc, obj_path) catch {
                            try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = uinfo.file_path }, "c11 backend failed to compile module unit to .o", &.{}, "");
                            try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                            std.process.exit(1);
                        };
                        const st = c11_backend.last_codegen_stats;
                        obj_cache.writeUnitStats(allocator, obj_path, .{
                            .elided_bounds_checks = st.elided_bounds_checks,
                            .elided_overflow_checks = st.elided_overflow_checks,
                            .elided_div_checks = st.elided_div_checks,
                            .retained_checks = st.retained_checks,
                            .proved_restrict_params = st.proved_restrict_params,
                        });
                        agg_stats.elided_bounds_checks += st.elided_bounds_checks;
                        agg_stats.elided_overflow_checks += st.elided_overflow_checks;
                        agg_stats.elided_div_checks += st.elided_div_checks;
                        agg_stats.retained_checks += st.retained_checks;
                        agg_stats.proved_restrict_params += st.proved_restrict_params;
                    }
                    try obj_files.append(obj_path);
                }
                const os_c_src = @import("build_options").jig_os_c;
                if (os_c_src.len > 0 and !c11_backend.global_wasm32) {
                    const rt_san = std.posix.getenv("JIG_SANITIZE") orelse "";
                    const rt_fp = try std.fmt.allocPrint(allocator, "san={s};cpu={s};cc={s};lto={};dbg={};", .{
                        rt_san,
                        c11_backend.global_cpu orelse "",
                        c11_backend.global_cc orelse "",
                        c11_backend.global_lto,
                        c11_backend.global_debug_info,
                    });
                    const rt_key = try obj_cache.computeUnitKey(allocator, types.active_target.name, "c11", opt_level, "runtime/jig_os.c", os_c_src, &.{}, rt_fp);
                    const rt_obj = try obj_cache.cachedObjPath(allocator, ".jig-cache", types.active_target.name, "c11", opt_level, &rt_key);
                    if (!obj_cache.hasCachedObj(rt_obj)) {
                        try obj_cache.ensureParentDir(rt_obj);
                        const tmp_rt = try std.fmt.allocPrint(allocator, "{s}/jig_os.c", .{build_dir});
                        try std.fs.cwd().writeFile(.{ .sub_path = tmp_rt, .data = os_c_src });
                        try c11_backend.compileCToObj(allocator, tmp_rt, rt_obj);
                    }
                    try obj_files.append(rt_obj);
                }
                const link_t0 = std.time.milliTimestamp();
                c11_backend.linkObjsToExe(allocator, obj_files.items, exe_path) catch {
                    try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "c11 backend failed to link cached .o units", &.{}, "");
                    try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                    std.process.exit(1);
                };
                const link_elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - link_t0));
                agg_stats.total_units = unit_infos.items.len;
                agg_stats.recompiled_units = recompiled_units;
                agg_stats.cache_hits = cache_hits;
                agg_stats.link_ms = if (link_elapsed < 0) 0 else link_elapsed;
                build_cg_stats = agg_stats;
            } else {
                const c_code = try c11_backend.emitC11FromMono(allocator, &mono_mod, typed.pool);
                const tmp_c = try std.fmt.allocPrint(allocator, "{s}/main.c", .{build_dir});
                try std.fs.cwd().writeFile(.{ .sub_path = tmp_c, .data = c_code });
                c11_backend.compileCToArtifact(allocator, tmp_c, exe_path, emit_mode) catch {
                    try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "c11 backend failed to compile lowered code", &.{}, "");
                    try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                    std.process.exit(1);
                };
                build_cg_stats = c11_backend.last_codegen_stats;
                build_cg_stats.total_units = 1;
                build_cg_stats.recompiled_units = 1;
            }
        } else {
            const rt_path = try std.fmt.allocPrint(allocator, "{s}/__jig_rt.zig", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = rt_path, .data = codegen.shared_runtime_zig });
            var emitted_map = std.StringHashMap(*const codegen.JirModule).init(allocator);
            var imported_jms = std.ArrayList(codegen.ImportedJir).init(allocator);
            for (module.imports) |imp| {
                const imp_path = try loader.resolveImportPath(allocator, mod_dir, imp.path);
                const imp_jm = try emitModuleGraphZig(allocator, imp_path, build_dir, &emitted_map);
                try imported_jms.append(.{ .alias = imp.alias, .jm = imp_jm });
            }
            const zig_code = try codegen.emitZigModuleGraph(allocator, &jm, module.imports, imported_jms.items, false, true);
            const tmp_zig = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = tmp_zig, .data = zig_code });
            codegen.compileZigToExe(allocator, tmp_zig, exe_path) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "zig backend failed to compile lowered code", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
        }

        if (std.mem.eql(u8, command, "build")) {
            try emitDiagsWithAllStats(&diags, format_json, command, sem.decls_analyzed, timer, build_vs, build_cg_stats);
            return;
        }

        // run
        var run_argv = std.ArrayList([]const u8).init(allocator);
        try run_argv.append(exe_path);
        for (run_args.items) |ra| try run_argv.append(ra);
        var child = std.process.Child.init(run_argv.items, allocator);
        child.stdout_behavior = .Inherit;
        child.stderr_behavior = .Inherit;
        try child.spawn();
        const term = try child.wait();
        switch (term) {
            .Exited => |code| if (code != 0) std.process.exit(code),
            else => std.process.exit(1),
        }
        return;
    }

    try printUsage();
    std.process.exit(1);
}


fn collectExternFnSpecs(
    allocator: std.mem.Allocator,
    root_mod: *const @import("ast.zig").Module,
    root_typed: *const sema.TypedModule,
    extern_fns: *std.ArrayList(mono.ExternFnSpec),
) !void {
    for (root_mod.decls) |d| {
        if (d == .extern_fn) {
            const ef = d.extern_fn;
            var params_list = std.ArrayList(@import("types.zig").TypeId).init(allocator);
            var ret_ty: @import("types.zig").TypeId = @import("types.zig").i64_ty;
            if (root_typed.fn_sigs.get(ef.name)) |sig_id| {
                const sn = root_typed.pool.get(sig_id);
                if (sn == .fn_sig) {
                    for (sn.fn_sig.params) |pm| {
                        try params_list.append(pm.ty);
                    }
                    ret_ty = sn.fn_sig.ret;
                }
            }
            try extern_fns.append(.{
                .name = ef.name,
                .params = try params_list.toOwnedSlice(),
                .ret_ty = ret_ty,
                .is_varargs = ef.is_varargs,
            });
        }
    }
}

fn collectMonoUnits(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    root_mod: *const @import("ast.zig").Module,
    root_typed: *const sema.TypedModule,
    visited: *std.StringHashMap(void),
    units: *std.ArrayList(mono.ModuleUnit),
    extern_fns: *std.ArrayList(mono.ExternFnSpec),
) anyerror!void {
    const norm = try std.fs.path.resolve(allocator, &[_][]const u8{file_path});
    if (visited.contains(norm)) return;
    try visited.put(norm, {});

    const dir = std.fs.path.dirname(norm) orelse ".";
    var aliases = std.ArrayList(mono.ImportAlias).init(allocator);
    for (root_mod.imports) |imp| {
        const child_path = try loader.resolveImportPath(allocator, dir, imp.path);
        const child_src = std.fs.cwd().readFileAlloc(allocator, child_path, 8 * 1024 * 1024) catch continue;
        var cd = diag.DiagList.init(allocator);
        var cp = try parser.Parser.init(allocator, child_path, child_src, &cd);
        const cmod = try cp.parseModule();
        const child_stem = std.fs.path.stem(child_path);
        try aliases.append(.{ .alias = imp.alias, .target_module_id = child_stem });

        var child_summaries = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
        try loadTransitiveSummaries(allocator, child_path, &cmod, &child_summaries);

        const cmod_ptr = try allocator.create(@import("ast.zig").Module);
        cmod_ptr.* = cmod;
        const csem_ptr = try allocator.create(sema.Sema);
        csem_ptr.* = sema.Sema.init(allocator, cmod_ptr, &cd, .{
            .imported_summaries = &child_summaries,
            .shared_pool = root_typed.pool,
        });
        csem_ptr.analyze() catch {};
        const ctyped = csem_ptr.asTypedModule();
        try collectMonoUnits(allocator, child_path, cmod_ptr, &ctyped, visited, units, extern_fns);
    }

    const lowered = try tir_lower.lowerModule(allocator, root_typed);
    const tir_mod_ptr = try allocator.create(@import("tir.zig").TirModule);
    tir_mod_ptr.* = lowered.tir_mod;
    try collectExternFnSpecs(allocator, root_mod, root_typed, extern_fns);
    try units.append(.{
        .module_id = tir_mod_ptr.module_id,
        .source_file = file_path,
        .tir_mod = tir_mod_ptr,
        .import_aliases = try aliases.toOwnedSlice(),
    });
}


const UnitCacheInfo = struct {
    file_path: []const u8,
    source_bytes: []const u8,
    is_root: bool,
    dep_aliases: []const []const u8,
    dep_paths: []const []const u8,
};

fn collectUnitCacheInfos(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    mod: *const @import("ast.zig").Module,
    is_root: bool,
    visited: *std.StringHashMap(void),
    iface_map: *std.StringHashMap([]const u8),
    out: *std.ArrayList(UnitCacheInfo),
) anyerror!void {
    if (visited.contains(file_path)) return;
    try visited.put(file_path, {});

    const sum = try iface_sum.buildSummary(allocator, mod);
    try iface_map.put(file_path, sum.interface_hash);

    const mod_dir = std.fs.path.dirname(file_path) orelse ".";
    var dep_aliases = std.ArrayList([]const u8).init(allocator);
    var dep_paths = std.ArrayList([]const u8).init(allocator);
    for (mod.imports) |imp| {
        const imp_path = try loader.resolveImportPath(allocator, mod_dir, imp.path);
        try dep_aliases.append(imp.alias);
        try dep_paths.append(imp_path);
        if (!visited.contains(imp_path)) {
            const imp_src = try std.fs.cwd().readFileAlloc(allocator, imp_path, 16 * 1024 * 1024);
            var tmp_diags = diag.DiagList.init(allocator);
            var p = try parser.Parser.init(allocator, imp_path, imp_src, &tmp_diags);
            const imp_mod = try p.parseModule();
            try collectUnitCacheInfos(allocator, imp_path, &imp_mod, false, visited, iface_map, out);
        }
    }

    const src_bytes = try std.fs.cwd().readFileAlloc(allocator, file_path, 16 * 1024 * 1024);
    try out.append(.{
        .file_path = file_path,
        .source_bytes = src_bytes,
        .is_root = is_root,
        .dep_aliases = try dep_aliases.toOwnedSlice(),
        .dep_paths = try dep_paths.toOwnedSlice(),
    });
}

fn buildMonoFromGraph(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    root_mod: *const @import("ast.zig").Module,
    root_typed: *const sema.TypedModule,
    diags: *diag.DiagList,
) anyerror!mono.MonoTirModule {
    const lowered = try tir_lower.lowerModule(allocator, root_typed);
    var extern_fns = std.ArrayList(mono.ExternFnSpec).init(allocator);
    if (root_mod.imports.len == 0) {
        try collectExternFnSpecs(allocator, root_mod, root_typed, &extern_fns);
        const units = [_]mono.ModuleUnit{.{
            .module_id = lowered.tir_mod.module_id,
            .source_file = file_path,
            .tir_mod = &lowered.tir_mod,
            .import_aliases = &.{},
        }};
        return try mono.monomorphizeModules(
            allocator,
            lowered.tir_mod.module_id,
            &units,
            extern_fns.items,
            root_typed.pool,
            diags,
        );
    }
    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    var units = std.ArrayList(mono.ModuleUnit).init(allocator);
    try collectMonoUnits(allocator, file_path, root_mod, root_typed, &visited, &units, &extern_fns);
    return try mono.monomorphizeModules(
        allocator,
        lowered.tir_mod.module_id,
        units.items,
        extern_fns.items,
        root_typed.pool,
        diags,
    );
}

fn emitModuleGraphZig(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    build_dir: []const u8,
    emitted: *std.StringHashMap(*const codegen.JirModule),
) anyerror!*const codegen.JirModule {
    const norm = try std.fs.path.resolve(allocator, &[_][]const u8{file_path});
    if (emitted.get(norm)) |cached| return cached;

    const src = try std.fs.cwd().readFileAlloc(allocator, norm, 8 * 1024 * 1024);
    var d = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, norm, src, &d);
    const mod = try p.parseModule();
    const dir = std.fs.path.dirname(norm) orelse ".";
    var imported_jms = std.ArrayList(codegen.ImportedJir).init(allocator);
    for (mod.imports) |imp| {
        const child_path = try loader.resolveImportPath(allocator, dir, imp.path);
        const child_jm = try emitModuleGraphZig(allocator, child_path, build_dir, emitted);
        try imported_jms.append(.{ .alias = imp.alias, .jm = child_jm });
    }
    const jm_ptr = try allocator.create(codegen.JirModule);
    jm_ptr.* = try jir.lowerFromAst(allocator, &mod);
    try emitted.put(norm, jm_ptr);
    const zig_code = try codegen.emitZigModuleGraph(allocator, jm_ptr, mod.imports, imported_jms.items, true, true);
    const stem = std.fs.path.stem(norm);
    const out_path = try std.fmt.allocPrint(allocator, "{s}/{s}.zig", .{ build_dir, stem });
    try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = zig_code });
    return jm_ptr;
}

fn emitDiags(diags: *const diag.DiagList, format_json: bool, command: []const u8, decls: usize, start_ms: i64) !void {
    try emitDiagsWithStats(diags, format_json, command, decls, start_ms, .{});
}

fn emitDiagsWithStats(diags: *const diag.DiagList, format_json: bool, command: []const u8, decls: usize, start_ms: i64, vs: smt.VerifyStats) !void {
    try emitDiagsWithAllStats(diags, format_json, command, decls, start_ms, vs, .{});
}

fn emitDiagsWithAllStats(diags: *const diag.DiagList, format_json: bool, command: []const u8, decls: usize, start_ms: i64, vs: smt.VerifyStats, cg: tir.CodegenStats) !void {
    const elapsed = @as(f64, @floatFromInt(std.time.milliTimestamp() - start_ms));
    const stats = diag.Stats{
        .files_checked = 1,
        .decls_analyzed = decls,
        .smt_obligations = vs.obligations,
        .smt_proved = vs.proved,
        .smt_refuted = vs.refuted,
        .proven_bounds = vs.proven_bounds,
        .elapsed_ms = if (elapsed < 0) 0 else elapsed,
        .solver_version = vs.solver_version,
        .elided_bounds_checks = cg.elided_bounds_checks,
        .elided_overflow_checks = cg.elided_overflow_checks,
        .elided_div_checks = cg.elided_div_checks,
        .retained_checks = cg.retained_checks,
        .proved_restrict_params = cg.proved_restrict_params,
        .total_units = cg.total_units,
        .recompiled_units = cg.recompiled_units,
        .cache_hits = cg.cache_hits,
        .link_ms = cg.link_ms,
    };
    if (format_json) {
        try diags.writeJson(std.io.getStdOut().writer(), command, stats);
    } else if (diags.hasErrors()) {
        try diags.writeHuman(std.io.getStdErr().writer());
    }
}

fn printUsage() !void {
    const err_w = std.io.getStdErr().writer();
    try err_w.writeAll(
        \\Usage:
        \\  jig check <file.jig> [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>]
        \\  jig build <file.jig> [-o <output>] [--format=json] [--forbid-unsafe] [--lock-specs=<manifest>]
        \\  jig run <file.jig> [--forbid-unsafe] [--lock-specs=<manifest>]
        \\  jig lock-specs <file.jig> [-o <specs.lock.json>] [--format=json]
  \\  jig serve --agent
  \\  jig lsp
        \\
    );
}

test "lexer tokenizes spec fn" {
    var lex = @import("lexer.zig").Lexer.init("test.jig", "spec fn add(x: i64) -> i64 caps(pure);");
    try std.testing.expectEqual(@import("lexer.zig").TokenKind.kw_spec, lex.next().kind);
    try std.testing.expectEqual(@import("lexer.zig").TokenKind.kw_fn, lex.next().kind);
    try std.testing.expectEqualStrings("add", lex.next().lexeme);
}

test "v1 core skeletons" {
    _ = @import("types.zig");
    _ = @import("tir.zig");
    _ = @import("lexer.zig");
    _ = @import("parser.zig");
    _ = @import("tir_lower.zig");
    _ = @import("borrow_check.zig");
    _ = @import("smt/vcgen.zig");
    _ = @import("smt/model_parser.zig");
    _ = @import("smt/tir_bridge.zig");
    _ = @import("driver/session.zig");
    _ = @import("driver/obj_cache.zig");
    _ = @import("lsp/server.zig");
    _ = @import("mono.zig");
    _ = @import("backend/c11.zig");
    _ = @import("backend/qbe.zig");
    _ = @import("pkg.zig");
    _ = @import("test_runner.zig");
    _ = @import("fmt.zig");
    _ = @import("docgen.zig");
}

