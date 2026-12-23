const std = @import("std");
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
const tir_lower = @import("tir_lower.zig");
const borrow_check = @import("borrow_check.zig");
const mono = @import("mono.zig");
const c11_backend = @import("backend/c11.zig");
const qbe_backend = @import("backend/qbe.zig");
const llvm_backend = @import("backend/llvm.zig");
const test_runner = @import("test_runner.zig");
const pkg_mod = @import("pkg.zig");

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
    if (std.mem.eql(u8, command, "serve")) {
        try agent_server.runStdioServer(allocator);
        return;
    }
    if (std.mem.eql(u8, command, "lsp")) {
        try lsp_server.runStdioLspServer(allocator);
        return;
    }
    if (std.mem.eql(u8, command, "test")) {
        var json_out = false;
        var fuzz_n: ?usize = null;
        var seed: u64 = test_runner.SplitMix64.default_seed;
        var replay_ce_path: ?[]const u8 = null;
        var filter: ?[]const u8 = null;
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
            } else if (!std.mem.startsWith(u8, a, "-")) {
                target_file = a;
            }
        }
        const out_w = std.io.getStdOut().writer();
        if (replay_ce_path) |rpath| {
            const rep = try test_runner.replayCounterexample(allocator, rpath);
            if (json_out) {
                try out_w.print("{{\"schema_version\":\"1.0\",\"command\":\"test\",\"replay\":\"{s}\",\"reproduced\":{s}}}\n", .{ rep.status, if (rep.reproduced) "true" else "false" });
            } else {
                try out_w.print("{s}: {s}\n", .{ rep.status, rep.detail });
            }
            if (!rep.reproduced) std.process.exit(1);
            return;
        }
        if (fuzz_n) |fn_count| {
            const summary = try test_runner.runFuzzNonlinearCheck(allocator, fn_count, seed);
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
        const summary = try test_runner.runTestsInFile(allocator, tf, filter);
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
        var locked_pkgs = std.ArrayList(pkg_mod.PackageLockEntry).init(allocator);
        for (manifest.dependencies) |dep| {
            const dep_dir = try std.fs.path.resolve(allocator, &[_][]const u8{ mdir, dep.path });
            var dir_h = std.fs.cwd().openDir(dep_dir, .{ .iterate = true }) catch continue;
            defer dir_h.close();
            var mod_entries = std.ArrayList(pkg_mod.ModuleHashEntry).init(allocator);
            var dit = dir_h.iterate();
            while (try dit.next()) |ent| {
                if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".jig")) continue;
                const fp = try std.fs.path.join(allocator, &[_][]const u8{ dep_dir, ent.name });
                const fsrc = try std.fs.cwd().readFileAlloc(allocator, fp, 4 * 1024 * 1024);
                var fd = diag.DiagList.init(allocator);
                var fp_p = try parser.Parser.init(allocator, fp, fsrc, &fd);
                const fmod = try fp_p.parseModule();
                const sum = try iface_sum.buildSummary(allocator, &fmod);
                try mod_entries.append(.{
                    .rel_path = try allocator.dupe(u8, ent.name),
                    .interface_hash = try allocator.dupe(u8, sum.interface_hash),
                });
            }
            const entries_slice = try mod_entries.toOwnedSlice();
            const merkle = try pkg_mod.computeSpecLockMerkle(allocator, entries_slice);
            const merkle_dup = try allocator.dupe(u8, &merkle);
            try locked_pkgs.append(.{
                .name = dep.name,
                .version = "0.1.0",
                .interface_hash = merkle_dup,
                .spec_lock_merkle = merkle_dup,
                .modules = entries_slice,
            });
        }
        const lock_json = try pkg_mod.formatLockfileJson(allocator, manifest.name, locked_pkgs.items);
        if (std.mem.eql(u8, sub, "lock")) {
            try std.fs.cwd().writeFile(.{ .sub_path = lock_path, .data = lock_json });
            try std.io.getStdOut().writer().print("locked {d} dependency package(s) -> {s}\n", .{ locked_pkgs.items.len, lock_path });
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
            try std.io.getStdOut().writer().print("verified jig.lock OK ({d} dependency package(s))\n", .{locked_pkgs.items.len});
            return;
        }
        try printUsage();
        std.process.exit(1);
    }
    var format_json = false;
    var dump_mono = false;
    var dump_qbe = false;
    var backend_name: []const u8 = "auto";
    var forbid_unsafe = false;
    var lock_specs_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var smt_timeout_ms: u32 = 500;
    var input_file: ?[]const u8 = null;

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
        } else if (std.mem.eql(u8, a, "--forbid-unsafe")) {
            forbid_unsafe = true;
        } else if (std.mem.startsWith(u8, a, "--lock-specs=")) {
            lock_specs_path = a["--lock-specs=".len..];
        } else if (std.mem.eql(u8, a, "--lock-specs") and i + 1 < args.len) {
            i += 1;
            lock_specs_path = args[i];
        } else if (std.mem.startsWith(u8, a, "--timeout-ms=")) {
            smt_timeout_ms = std.fmt.parseInt(u32, a["--timeout-ms=".len..], 10) catch 500;
        } else if (std.mem.eql(u8, a, "-o") and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (!std.mem.startsWith(u8, a, "-")) {
            input_file = a;
        }
    }

    if (input_file == null) {
        try printUsage();
        std.process.exit(1);
    }

    const file_path = input_file.?;
    const timer = std.time.milliTimestamp();
    const source = std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024) catch |err| {
        std.debug.print("jig: failed to read '{s}': {s}\n", .{ file_path, @errorName(err) });
        std.process.exit(1);
    };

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

    // Load opaque Module Interface Summaries for imports (NEVER merge imported ASTs!)
    var imported_summaries = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
    const mod_dir = std.fs.path.dirname(file_path) orelse ".";
    for (module.imports) |imp| {
        const imp_path = try std.fs.path.resolve(allocator, &[_][]const u8{ mod_dir, imp.path });
        const imp_src = std.fs.cwd().readFileAlloc(allocator, imp_path, 8 * 1024 * 1024) catch continue;
        var dummy_diags = diag.DiagList.init(allocator);
        var ip = try parser.Parser.init(allocator, imp_path, imp_src, &dummy_diags);
        const imod = try ip.parseModule();
        const isum = try iface_sum.buildSummary(allocator, &imod);
        try imported_summaries.put(imp.alias, isum);
    }

    var sem = sema.Sema.init(allocator, &module, &diags, .{
        .forbid_unsafe = forbid_unsafe,
        .imported_summaries = &imported_summaries,
    });
    if (!p.had_error) {
        try sem.analyze();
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
        const effective_backend: []const u8 = if (std.mem.eql(u8, backend_name, "auto"))
            (if (qbe_backend.isQbeAvailable(allocator)) "qbe" else "c11")
        else
            backend_name;
        const build_dir = try std.fmt.allocPrint(allocator, "/tmp/jig_cu_{d}", .{std.time.milliTimestamp()});
        try std.fs.cwd().makePath(build_dir);
        const exe_path = out_path orelse try std.fmt.allocPrint(allocator, "/tmp/jig_bin_{d}", .{std.time.milliTimestamp()});
        const jm = try jir.lowerFromAst(allocator, &module);

        if (std.mem.eql(u8, effective_backend, "llvm")) {
            const typed = sem.asTypedModule();
            const mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            llvm_backend.compileWithLlvm(allocator, &mono_mod, typed.pool, exe_path) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "llvm backend is not enabled in this build (rebuild with -Denable-llvm)", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, effective_backend, "qbe")) {
            const typed = sem.asTypedModule();
            const mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            const il = try qbe_backend.emitQbeIl(allocator, &mono_mod, typed.pool);
            const tmp_ssa = try std.fmt.allocPrint(allocator, "{s}/main.ssa", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = tmp_ssa, .data = il });
            qbe_backend.compileQbeToExe(allocator, tmp_ssa, exe_path) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "qbe backend failed to compile SSA IL (is `qbe` installed on PATH?)", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, effective_backend, "c11")) {
            const typed = sem.asTypedModule();
            const mono_mod = try buildMonoFromGraph(allocator, file_path, &module, &typed, &diags);
            const c_code = try c11_backend.emitC11FromMono(allocator, &mono_mod, typed.pool);
            const tmp_c = try std.fmt.allocPrint(allocator, "{s}/main.c", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = tmp_c, .data = c_code });
            c11_backend.compileCToExe(allocator, tmp_c, exe_path) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "c11 backend failed to compile lowered code", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
        } else {
            var emitted_set = std.StringHashMap(void).init(allocator);
            for (module.imports) |imp| {
                const imp_path = try std.fs.path.resolve(allocator, &[_][]const u8{ mod_dir, imp.path });
                try emitModuleGraphZig(allocator, imp_path, build_dir, &emitted_set);
            }
            const zig_code = try codegen.emitZigWithOptions(allocator, &jm, module.imports, false);
            const tmp_zig = try std.fmt.allocPrint(allocator, "{s}/main.zig", .{build_dir});
            try std.fs.cwd().writeFile(.{ .sub_path = tmp_zig, .data = zig_code });
            codegen.compileZigToExe(allocator, tmp_zig, exe_path) catch {
                try diags.add("<codegen>", "E_CODEGEN_FAILED", .{ .file = file_path }, "zig backend failed to compile lowered code", &.{}, "");
                try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
                std.process.exit(1);
            };
        }

        if (std.mem.eql(u8, command, "build")) {
            try emitDiags(&diags, format_json, command, sem.decls_analyzed, timer);
            return;
        }

        // run
        var child = std.process.Child.init(&[_][]const u8{exe_path}, allocator);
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
        const child_path = try std.fs.path.resolve(allocator, &[_][]const u8{ dir, imp.path });
        const child_src = std.fs.cwd().readFileAlloc(allocator, child_path, 8 * 1024 * 1024) catch continue;
        var cd = diag.DiagList.init(allocator);
        var cp = try parser.Parser.init(allocator, child_path, child_src, &cd);
        const cmod = try cp.parseModule();
        const child_stem = std.fs.path.stem(child_path);
        try aliases.append(.{ .alias = imp.alias, .target_module_id = child_stem });

        var child_summaries = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
        const cdir = std.fs.path.dirname(child_path) orelse ".";
        for (cmod.imports) |ci| {
            const gcp = try std.fs.path.resolve(allocator, &[_][]const u8{ cdir, ci.path });
            const gcs = std.fs.cwd().readFileAlloc(allocator, gcp, 8 * 1024 * 1024) catch continue;
            var gd = diag.DiagList.init(allocator);
            var gp = try parser.Parser.init(allocator, gcp, gcs, &gd);
            const gmod = try gp.parseModule();
            try child_summaries.put(ci.alias, try iface_sum.buildSummary(allocator, &gmod));
        }

        const cmod_ptr = try allocator.create(@import("ast.zig").Module);
        cmod_ptr.* = cmod;
        const csem_ptr = try allocator.create(sema.Sema);
        csem_ptr.* = sema.Sema.init(allocator, cmod_ptr, &cd, .{
            .imported_summaries = &child_summaries,
        });
        csem_ptr.analyze() catch {};
        const ctyped = csem_ptr.asTypedModule();
        try collectMonoUnits(allocator, child_path, cmod_ptr, &ctyped, visited, units, extern_fns);
    }

    const lowered = try tir_lower.lowerModule(allocator, root_typed);
    const tir_mod_ptr = try allocator.create(@import("tir.zig").TirModule);
    tir_mod_ptr.* = lowered.tir_mod;
    for (root_mod.decls) |d| {
        if (d == .extern_fn) {
            try extern_fns.append(.{ .name = d.extern_fn.name, .params = &.{}, .ret_ty = @import("types.zig").i64_ty });
        }
    }
    try units.append(.{
        .module_id = tir_mod_ptr.module_id,
        .source_file = file_path,
        .tir_mod = tir_mod_ptr,
        .import_aliases = try aliases.toOwnedSlice(),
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
    if (root_mod.imports.len == 0) {
        return try mono.monomorphize(allocator, &lowered.tir_mod, root_typed.pool, diags);
    }
    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    var units = std.ArrayList(mono.ModuleUnit).init(allocator);
    var extern_fns = std.ArrayList(mono.ExternFnSpec).init(allocator);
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
    emitted: *std.StringHashMap(void),
) anyerror!void {
    const norm = try std.fs.path.resolve(allocator, &[_][]const u8{file_path});
    if (emitted.contains(norm)) return;
    try emitted.put(norm, {});

    const src = try std.fs.cwd().readFileAlloc(allocator, norm, 8 * 1024 * 1024);
    var d = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, norm, src, &d);
    const mod = try p.parseModule();
    const dir = std.fs.path.dirname(norm) orelse ".";
    for (mod.imports) |imp| {
        const child_path = try std.fs.path.resolve(allocator, &[_][]const u8{ dir, imp.path });
        try emitModuleGraphZig(allocator, child_path, build_dir, emitted);
    }
    const jm = try jir.lowerFromAst(allocator, &mod);
    const zig_code = try codegen.emitZigWithOptions(allocator, &jm, mod.imports, true);
    const stem = std.fs.path.stem(norm);
    const out_path = try std.fmt.allocPrint(allocator, "{s}/{s}.zig", .{ build_dir, stem });
    try std.fs.cwd().writeFile(.{ .sub_path = out_path, .data = zig_code });
}

fn emitDiags(diags: *const diag.DiagList, format_json: bool, command: []const u8, decls: usize, start_ms: i64) !void {
    try emitDiagsWithStats(diags, format_json, command, decls, start_ms, .{});
}

fn emitDiagsWithStats(diags: *const diag.DiagList, format_json: bool, command: []const u8, decls: usize, start_ms: i64, vs: smt.VerifyStats) !void {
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
    _ = @import("lsp/server.zig");
    _ = @import("mono.zig");
    _ = @import("backend/c11.zig");
    _ = @import("backend/qbe.zig");
    _ = @import("backend/llvm.zig");
    _ = @import("pkg.zig");
    _ = @import("test_runner.zig");
}

