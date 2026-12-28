const std = @import("std");
const ast = @import("ast.zig");
const borrow_check = @import("borrow_check.zig");
const c11_backend = @import("backend/c11.zig");
const contract_instr = @import("contract_instr.zig");
const diag = @import("diag.zig");
const iface_sum = @import("interface_summary.zig");
const loader = @import("loader.zig");
const mono = @import("mono.zig");
const parser = @import("parser.zig");
const sema = @import("sema.zig");
const tir_lower = @import("tir_lower.zig");
const types = @import("types.zig");

/// Deterministic SplitMix64 PRNG (Spec 11 §2.1, T27.3).
pub const SplitMix64 = struct {
    state: u64,

    pub const default_seed: u64 = 0x9E3779B97F4A7C15;

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    pub fn nextI64(self: *SplitMix64) i64 {
        return @bitCast(self.next());
    }
};

const boundary_i128 = [_]i128{
    0,
    1,
    -1,
    std.math.minInt(i64),
    std.math.maxInt(i64),
    std.math.minInt(i64) + 1,
    std.math.maxInt(i64) - 1,
    std.math.minInt(i32),
    std.math.maxInt(i32),
    std.math.minInt(i8),
    std.math.maxInt(i8),
    std.math.maxInt(u8),
    256,
    65535,
};

pub const TestCaseResult = struct {
    name: []const u8,
    passed: bool,
    duration_ms: f64 = 0.0,
    message: []const u8 = "",
};

pub const TestRunSummary = struct {
    passed: usize,
    failed: usize,
    skipped: usize = 0,
    cases: []const TestCaseResult,

    pub fn writeJson(self: *const TestRunSummary, w: anytype) !void {
        try w.print("{{\"schema_version\":\"1.0\",\"command\":\"test\",\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"cases\":[", .{
            self.passed,
            self.failed,
            self.skipped,
        });
        for (self.cases, 0..) |c, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try diag.writeJsonString(w, c.name);
            try w.print(",\"status\":\"{s}\",\"duration_ms\":{d:.2}", .{
                if (c.passed) "pass" else "fail",
                c.duration_ms,
            });
            if (c.message.len > 0) {
                try w.writeAll(",\"message\":");
                try diag.writeJsonString(w, c.message);
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }
};

pub const ReplayResult = struct {
    reproduced: bool,
    status: []const u8,
    detail: []const u8,
};

fn collectSummariesForFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    module: *const ast.Module,
) !std.StringHashMap(iface_sum.ModuleInterfaceSummary) {
    var map = std.StringHashMap(iface_sum.ModuleInterfaceSummary).init(allocator);
    const mod_dir = std.fs.path.dirname(file_path) orelse ".";
    for (module.imports) |imp| {
        const imp_path = loader.resolveImportPath(allocator, mod_dir, imp.path) catch continue;
        const imp_src = std.fs.cwd().readFileAlloc(allocator, imp_path, 8 * 1024 * 1024) catch continue;
        var dd = diag.DiagList.init(allocator);
        var ip = try parser.Parser.init(allocator, imp_path, imp_src, &dd);
        const imod = try ip.parseModule();
        try map.put(imp.alias, try iface_sum.buildSummary(allocator, &imod));
    }
    return map;
}

fn collectExterns(
    allocator: std.mem.Allocator,
    mod: *const ast.Module,
    typed: *const sema.TypedModule,
    extern_fns: *std.ArrayList(mono.ExternFnSpec),
) !void {
    for (mod.decls) |d| {
        if (d == .extern_fn) {
            const ef = d.extern_fn;
            var ps = std.ArrayList(types.TypeId).init(allocator);
            var rt: types.TypeId = types.i64_ty;
            if (typed.fn_sigs.get(ef.name)) |sig_id| {
                const sn = typed.pool.get(sig_id);
                if (sn == .fn_sig) {
                    for (sn.fn_sig.params) |pm| try ps.append(pm.ty);
                    rt = sn.fn_sig.ret;
                }
            }
            try extern_fns.append(.{
                .name = ef.name,
                .params = try ps.toOwnedSlice(),
                .ret_ty = rt,
            });
        }
    }
}

fn collectUnitsRec(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    root_mod: *const ast.Module,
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
        try aliases.append(.{ .alias = imp.alias, .target_module_id = std.fs.path.stem(child_path) });

        var cs = try collectSummariesForFile(allocator, child_path, &cmod);
        const cmod_ptr = try allocator.create(ast.Module);
        cmod_ptr.* = cmod;
        const csem_ptr = try allocator.create(sema.Sema);
        csem_ptr.* = sema.Sema.init(allocator, cmod_ptr, &cd, .{ .imported_summaries = &cs, .shared_pool = root_typed.pool });
        csem_ptr.analyze() catch {};
        const ctyped = csem_ptr.asTypedModule();
        try collectUnitsRec(allocator, child_path, cmod_ptr, &ctyped, visited, units, extern_fns);
    }

    const lowered = try tir_lower.lowerModule(allocator, root_typed);
    const tm_ptr = try allocator.create(@import("tir.zig").TirModule);
    tm_ptr.* = lowered.tir_mod;
    try collectExterns(allocator, root_mod, root_typed, extern_fns);
    try units.append(.{
        .module_id = tm_ptr.module_id,
        .source_file = file_path,
        .tir_mod = tm_ptr,
        .import_aliases = try aliases.toOwnedSlice(),
    });
}

fn compileAndRunSourceC11(
    allocator: std.mem.Allocator,
    virtual_file_path: []const u8,
    source: []const u8,
    tag: []const u8,
) !struct { ok: bool, exit_code: i32, stdout: []const u8, stderr: []const u8, compile_err: []const u8 } {
    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, virtual_file_path, source, &diags);
    const mod = try p.parseModule();
    if (p.had_error or diags.hasErrors()) {
        return .{ .ok = false, .exit_code = -1, .stdout = "", .stderr = "", .compile_err = "parse error in harness" };
    }
    var sums = try collectSummariesForFile(allocator, virtual_file_path, &mod);
    var sem = sema.Sema.init(allocator, &mod, &diags, .{ .imported_summaries = &sums });
    try sem.analyze();
    if (diags.hasErrors()) {
        var msg_buf = std.ArrayList(u8).init(allocator);
        try diags.writeHuman(msg_buf.writer());
        return .{ .ok = false, .exit_code = -1, .stdout = "", .stderr = "", .compile_err = msg_buf.items };
    }
    const typed = sem.asTypedModule();
    const lowered = try tir_lower.lowerModule(allocator, &typed);
    try borrow_check.checkModule(allocator, &lowered, typed.pool, &diags);
    if (diags.hasErrors()) {
        var msg_buf = std.ArrayList(u8).init(allocator);
        try diags.writeHuman(msg_buf.writer());
        return .{ .ok = false, .exit_code = -1, .stdout = "", .stderr = "", .compile_err = msg_buf.items };
    }

    var visited = std.StringHashMap(void).init(allocator);
    var units = std.ArrayList(mono.ModuleUnit).init(allocator);
    var extern_fns = std.ArrayList(mono.ExternFnSpec).init(allocator);
    try collectUnitsRec(allocator, virtual_file_path, &mod, &typed, &visited, &units, &extern_fns);
    const mono_mod = try mono.monomorphizeModules(
        allocator,
        lowered.tir_mod.module_id,
        units.items,
        extern_fns.items,
        typed.pool,
        &diags,
    );
    const c_code = try c11_backend.emitC11FromMono(allocator, &mono_mod, typed.pool);

    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/jig_tr_{s}_{d}", .{ tag, std.time.nanoTimestamp() });
    try std.fs.cwd().makePath(tmp_dir);
    defer std.fs.cwd().deleteTree(tmp_dir) catch {};
    const c_path = try std.fmt.allocPrint(allocator, "{s}/main.c", .{tmp_dir});
    const exe_path = try std.fmt.allocPrint(allocator, "{s}/run_bin", .{tmp_dir});
    try std.fs.cwd().writeFile(.{ .sub_path = c_path, .data = c_code });
    c11_backend.compileCToExe(allocator, c_path, exe_path) catch |err| {
        return .{ .ok = false, .exit_code = -1, .stdout = "", .stderr = "", .compile_err = @errorName(err) };
    };

    var child = std.process.Child.init(&[_][]const u8{exe_path}, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();
    const out = try child.stdout.?.readToEndAlloc(allocator, 1024 * 1024);
    const err_out = try child.stderr.?.readToEndAlloc(allocator, 1024 * 1024);
    const term = try child.wait();
    const rc: i32 = switch (term) {
        .Exited => |c| @intCast(c),
        else => 134,
    };
    return .{ .ok = (rc == 0), .exit_code = rc, .stdout = out, .stderr = err_out, .compile_err = "" };
}

/// Discovers native `test "..." caps(...) { ... }` declaration names via the real parser.
pub fn discoverTestBlocks(allocator: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, "<discover>", source, &diags);
    const mod = try p.parseModule();
    var names = std.ArrayList([]const u8).init(allocator);
    for (mod.decls) |d| {
        if (d == .test_decl) {
            try names.append(try allocator.dupe(u8, d.test_decl.name));
        }
    }
    return names.toOwnedSlice();
}

/// Parses, type-checks, borrow-checks, compiles via C11, and natively executes every
/// `test "..." caps(...) { ... }` block in `file_path` (Spec 11 §1.2–1.3).
pub fn runTestsInFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    filter: ?[]const u8,
) !TestRunSummary {
    return runTestsInFileWithOpts(allocator, file_path, filter, true);
}

pub fn runTestsInFileWithOpts(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    filter: ?[]const u8,
    check_contracts: bool,
) !TestRunSummary {
    const start_ns = std.time.nanoTimestamp();
    const raw_source = try std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024);
    const source = if (check_contracts)
        (try contract_instr.instrumentSource(allocator, file_path, raw_source)).source
    else
        raw_source;

    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &diags);
    const mod = try p.parseModule();
    var sums = try collectSummariesForFile(allocator, file_path, &mod);
    var sem = sema.Sema.init(allocator, &mod, &diags, .{ .imported_summaries = &sums });
    if (!p.had_error) {
        try sem.analyze();
        if (!diags.hasErrors()) {
            const typed = sem.asTypedModule();
            const lowered = try tir_lower.lowerModule(allocator, &typed);
            try borrow_check.checkModule(allocator, &lowered, typed.pool, &diags);
        }
    }

    var cases = std.ArrayList(TestCaseResult).init(allocator);
    var passed: usize = 0;
    var failed: usize = 0;

    if (diags.hasErrors()) {
        var msg_buf = std.ArrayList(u8).init(allocator);
        try diags.writeHuman(msg_buf.writer());
        const elapsed = @as(f64, @floatFromInt(std.time.nanoTimestamp() - start_ns)) / 1_000_000.0;
        try cases.append(.{
            .name = "static_check",
            .passed = false,
            .duration_ms = elapsed,
            .message = std.mem.trim(u8, msg_buf.items, " \t\r\n"),
        });
        return .{ .passed = 0, .failed = 1, .cases = try cases.toOwnedSlice() };
    }

    var found_any_test = false;
    var tidx: usize = 0;
    for (mod.decls) |d| {
        if (d != .test_decl) continue;
        const td = d.test_decl;
        const my_idx = tidx;
        tidx += 1;
        if (filter) |flt| {
            if (std.mem.indexOf(u8, td.name, flt) == null) continue;
        }
        found_any_test = true;
        const t0 = std.time.nanoTimestamp();

        // Build an isolated in-memory module renaming any existing `main` and turning this test into `main`.
        var new_decls = std.ArrayList(ast.TopDecl).init(allocator);
        for (mod.decls) |od| {
            switch (od) {
                .test_decl => {},
                .impl_fn => |f| {
                    var fc = f;
                    if (std.mem.eql(u8, fc.name, "main")) fc.name = "__jig_orig_main";
                    try new_decls.append(.{ .impl_fn = fc });
                },
                else => try new_decls.append(od),
            }
        }
        const void_te = try allocator.create(ast.TypeExpr);
        void_te.* = .{ .kind = .primitive, .name = "void", .span = td.span };
        try new_decls.append(.{ .impl_fn = .{
            .is_spec = false,
            .is_pub = false,
            .name = "main",
            .params = &.{},
            .ret_type = void_te,
            .caps = td.caps,
            .contracts = &.{},
            .body = td.body,
            .span = td.span,
        } });

        const harness_mod = ast.Module{
            .file = file_path,
            .source = source,
            .imports = mod.imports,
            .decls = try new_decls.toOwnedSlice(),
        };
        var h_diags = diag.DiagList.init(allocator);
        var h_sem = sema.Sema.init(allocator, &harness_mod, &h_diags, .{ .imported_summaries = &sums });
        try h_sem.analyze();
        if (h_diags.hasErrors()) {
            var mb = std.ArrayList(u8).init(allocator);
            try h_diags.writeHuman(mb.writer());
            const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0;
            failed += 1;
            try cases.append(.{ .name = td.name, .passed = false, .duration_ms = el, .message = std.mem.trim(u8, mb.items, " \t\r\n") });
            continue;
        }
        const h_typed = h_sem.asTypedModule();
        const h_lowered = try tir_lower.lowerModule(allocator, &h_typed);
        try borrow_check.checkModule(allocator, &h_lowered, h_typed.pool, &h_diags);
        var visited = std.StringHashMap(void).init(allocator);
        var units = std.ArrayList(mono.ModuleUnit).init(allocator);
        var extern_fns = std.ArrayList(mono.ExternFnSpec).init(allocator);
        try collectUnitsRec(allocator, file_path, &harness_mod, &h_typed, &visited, &units, &extern_fns);
        const mono_mod = try mono.monomorphizeModules(allocator, h_lowered.tir_mod.module_id, units.items, extern_fns.items, h_typed.pool, &h_diags);
        const c_code = try c11_backend.emitC11FromMono(allocator, &mono_mod, h_typed.pool);

        const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/jig_test_{d}_{d}", .{ std.time.nanoTimestamp(), my_idx });
        try std.fs.cwd().makePath(tmp_dir);
        defer std.fs.cwd().deleteTree(tmp_dir) catch {};
        const c_path = try std.fmt.allocPrint(allocator, "{s}/main.c", .{tmp_dir});
        const exe_path = try std.fmt.allocPrint(allocator, "{s}/test_bin", .{tmp_dir});
        try std.fs.cwd().writeFile(.{ .sub_path = c_path, .data = c_code });
        c11_backend.compileCToExe(allocator, c_path, exe_path) catch |err| {
            const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0;
            failed += 1;
            try cases.append(.{ .name = td.name, .passed = false, .duration_ms = el, .message = @errorName(err) });
            continue;
        };

        var child = std.process.Child.init(&[_][]const u8{exe_path}, allocator);
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;
        try child.spawn();
        _ = try child.stdout.?.readToEndAlloc(allocator, 512 * 1024);
        const err_out = try child.stderr.?.readToEndAlloc(allocator, 512 * 1024);
        const term = try child.wait();
        const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0;
        if (term == .Exited and term.Exited == 0) {
            passed += 1;
            try cases.append(.{ .name = td.name, .passed = true, .duration_ms = el });
        } else {
            failed += 1;
            const msg = if (err_out.len > 0) std.mem.trim(u8, err_out, " \t\r\n") else "test panicked or exited non-zero";
            try cases.append(.{ .name = td.name, .passed = false, .duration_ms = el, .message = msg });
        }
    }

    if (!found_any_test and filter == null) {
        const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - start_ns)) / 1_000_000.0;
        passed += 1;
        try cases.append(.{ .name = "module_static_check", .passed = true, .duration_ms = el });
    }

    return .{
        .passed = passed,
        .failed = failed,
        .cases = try cases.toOwnedSlice(),
    };
}

fn clampToIntMeta(raw: i128, im: types.IntMeta) i128 {
    var v = raw;
    if (im.minI128()) |mn| {
        if (v < mn) v = mn;
    }
    if (im.maxI128()) |mx| {
        if (v > mx) v = mx;
    }
    return v;
}

fn formatI128JigLit(allocator: std.mem.Allocator, val: i128) ![]const u8 {
    if (val == std.math.minInt(i64)) {
        return try allocator.dupe(u8, "(-9223372036854775807 - 1)");
    }
    return try std.fmt.allocPrint(allocator, "{d}", .{val});
}

fn drawFuzzVal(rng: *SplitMix64, ty: types.TypeId, pool: *const types.TypePool, iter: usize, param_idx: usize) i128 {
    const ti = pool.get(ty);
    if (ti == .bool_type) {
        return if (iter < 2) @intCast((iter + param_idx) % 2) else @intCast(rng.next() & 1);
    }
    if (ti == .int_type) {
        const im = ti.int_type;
        if (iter < boundary_i128.len) {
            const bi = (iter + param_idx * 3) % boundary_i128.len;
            return clampToIntMeta(boundary_i128[bi], im);
        }
        const mn = im.minI128() orelse 0;
        const mx = im.maxI128() orelse std.math.maxInt(i64);
        if (im.bits == 64 and im.is_signed) {
            return if ((iter & 1) == 1) @rem(rng.nextI64(), 1_000_001) else rng.nextI64();
        }
        if (im.bits == 64 and !im.is_signed) return @intCast(rng.next());
        const span_u128: u128 = @intCast(mx - mn + 1);
        const offset: u128 = @as(u128, rng.next()) % span_u128;
        return mn + @as(i128, @intCast(offset));
    }
    return 0;
}

fn rewriteContractText(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    // Rewrite `old(x)` -> `__jig_old_x` and `result` -> `__jig_res`.
    var out = std.ArrayList(u8).init(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (std.mem.startsWith(u8, raw[i..], "old(")) {
            const end_p = std.mem.indexOfScalarPos(u8, raw, i + 4, ')') orelse {
                try out.append(raw[i]);
                i += 1;
                continue;
            };
            const inner = std.mem.trim(u8, raw[i + 4 .. end_p], " \t");
            try out.appendSlice("__jig_old_");
            try out.appendSlice(inner);
            i = end_p + 1;
            continue;
        }
        if (std.mem.startsWith(u8, raw[i..], "result")) {
            const prev_ok = (i == 0) or (!std.ascii.isAlphanumeric(raw[i - 1]) and raw[i - 1] != '_');
            const end_r = i + "result".len;
            const next_ok = (end_r >= raw.len) or (!std.ascii.isAlphanumeric(raw[end_r]) and raw[end_r] != '_');
            if (prev_ok and next_ok) {
                try out.appendSlice("__jig_res");
                i = end_r;
                continue;
            }
        }
        try out.append(raw[i]);
        i += 1;
    }
    return out.toOwnedSlice();
}

fn stripMainAndTests(allocator: std.mem.Allocator, src: []const u8, mod: *const ast.Module) ![]u8 {
    // Comment/skip test blocks and rename `impl fn main(` -> `impl fn __jig_orig_main(`.
    var out = std.ArrayList(u8).init(allocator);
    var cursor: usize = 0;
    for (mod.decls) |d| {
        if (d == .test_decl) {
            const td = d.test_decl;
            if (td.decl_span.byte_start >= cursor and td.decl_span.byte_end > td.decl_span.byte_start and td.decl_span.byte_end <= src.len) {
                try out.appendSlice(src[cursor..td.decl_span.byte_start]);
                cursor = td.decl_span.byte_end;
            }
        }
    }
    try out.appendSlice(src[cursor..]);
    var replaced = std.ArrayList(u8).init(allocator);
    const body = out.items;
    var i: usize = 0;
    while (i < body.len) {
        if (std.mem.startsWith(u8, body[i..], "impl fn main(")) {
            try replaced.appendSlice("impl fn __jig_orig_main(");
            i += "impl fn main(".len;
        } else {
            try replaced.append(body[i]);
            i += 1;
        }
    }
    return replaced.toOwnedSlice();
}

fn isFuzzableType(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .bool_type, .void_type => true,
        .int_type => |im| im.effectiveBits() <= 64,
        .slice => |sl| isFuzzableType(sl.elem, pool),
        .array => |ar| ar.len <= 64 and isFuzzableType(ar.elem, pool),
        .optional => |op| isFuzzableType(op.inner, pool),
        .error_union => |eu| isFuzzableType(eu.payload, pool),
        .struct_type, .enum_type => true,
        else => false,
    };
}

fn isPureScalarFuzzType(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .bool_type => true,
        .int_type => |im| im.effectiveBits() <= 64,
        else => false,
    };
}

fn findZeroArgConstructor(mod: *const ast.Module, struct_name: []const u8) ?[]const u8 {
    for (mod.decls) |d| {
        if (d == .impl_fn) {
            const f = d.impl_fn;
            if (f.params.len == 0 and f.ret_type.kind == .named and std.mem.eql(u8, f.ret_type.name, struct_name)) {
                return f.name;
            }
        }
    }
    return null;
}

fn drawBennetInt(rng: *SplitMix64, pty: types.TypeId, pool: *const types.TypePool, iter: usize, param_idx: usize, narrow_for_arith: bool) i128 {
    if (!narrow_for_arith) return drawFuzzVal(rng, pty, pool, iter, param_idx);
    const im = pool.get(pty).int_type;
    const bits = im.effectiveBits();
    const min_v: i128 = if (im.is_signed) -1024 else 0;
    const max_v: i128 = if (bits <= 8) (if (im.is_signed) 127 else 255) else 1024;
    const small_bounds = [_]i128{ 0, 1, 2, 4, 8, 15, 16, 31, 32, 64, 127, 255, 256, -1, -2, -16 };
    if (iter < small_bounds.len) {
        const cand = small_bounds[(iter + param_idx) % small_bounds.len];
        if (cand >= min_v and cand <= max_v) return cand;
    }
    const span: u64 = @intCast(max_v - min_v + 1);
    return min_v + @as(i128, @intCast(rng.next() % span));
}

fn emitBennetArgInit(
    allocator: std.mem.Allocator,
    mod: *const ast.Module,
    hw: anytype,
    rng: *SplitMix64,
    param: ast.Param,
    pty: types.TypeId,
    pool: *const types.TypePool,
    iter: usize,
    param_idx: usize,
    narrow_for_arith: bool,
    tup_desc: *std.ArrayList(u8),
) !bool {
    var tbuf = std.ArrayList(u8).init(allocator);
    try param.type_expr.formatCanonical(&tbuf);
    if (param_idx > 0) try tup_desc.appendSlice(", ");

    switch (pool.get(pty)) {
        .bool_type => {
            const val = drawFuzzVal(rng, pty, pool, iter, param_idx);
            const bs = if (val != 0) "true" else "false";
            try hw.print("        let {s}: bool = {s};\n", .{ param.name, bs });
            try tup_desc.writer().print("{s}={s}", .{ param.name, bs });
            return true;
        },
        .int_type => {
            const val = drawBennetInt(rng, pty, pool, iter, param_idx, narrow_for_arith);
            const lit_str = try formatI128JigLit(allocator, val);
            try hw.print("        let {s}: {s} = {s};\n", .{ param.name, tbuf.items, lit_str });
            try tup_desc.writer().print("{s}={d}", .{ param.name, val });
            try hw.print("        let __jig_old_{s}: {s} = {s};\n", .{ param.name, tbuf.items, param.name });
            return true;
        },
        .slice => |sl| {
            const n = (rng.next() % 8) + 1;
            const elem_name = switch (pool.get(sl.elem)) {
                .int_type => |im| try std.fmt.allocPrint(allocator, "{s}{d}", .{ if (im.is_signed) "i" else "u", im.effectiveBits() }),
                .bool_type => "bool",
                else => return false,
            };
            try hw.print("        let __jig_arr_{s}_{d}: [{d}]{s} = [", .{ param.name, iter, n, elem_name });
            var ei: usize = 0;
            while (ei < n) : (ei += 1) {
                if (ei > 0) try hw.writeAll(", ");
                const v = if (pool.get(sl.elem) == .bool_type)
                    (if ((rng.next() & 1) == 0) "false" else "true")
                else
                    try formatI128JigLit(allocator, @as(i128, @intCast(rng.next() % 127)));
                try hw.writeAll(v);
            }
            try hw.print("];\n        let {s}: {s} = __jig_arr_{s}_{d}[0..{d}];\n", .{ param.name, tbuf.items, param.name, iter, n });
            try tup_desc.writer().print("{s}=slice(len={d})", .{ param.name, n });
            return true;
        },
        .struct_type => |st| {
            if (findZeroArgConstructor(mod, st.name)) |ctor| {
                try hw.print("        let {s}: {s} = {s}();\n", .{ param.name, st.name, ctor });
                try tup_desc.writer().print("{s}={s}()", .{ param.name, ctor });
                return true;
            }
            return false;
        },
        .enum_type => |en| {
            if (en.variants.len == 0) return false;
            const vi = rng.next() % en.variants.len;
            const vname = en.variants[vi].name;
            try hw.print("        let {s}: {s} = {s}.{s};\n", .{ param.name, en.name, en.name, vname });
            try tup_desc.writer().print("{s}={s}.{s}", .{ param.name, en.name, vname });
            return true;
        },
        else => return false,
    }
}

fn isSafeRuntimeFuzzClause(raw: []const u8, is_ensures: bool) bool {
    if (std.mem.indexOf(u8, raw, "forall") != null) return false;
    if (std.mem.indexOf(u8, raw, "exists") != null) return false;
    if (std.mem.indexOf(u8, raw, "==>") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_some") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_ok") != null) return false;
    if (std.mem.indexOf(u8, raw, "is_alive") != null) return false;
    if (std.mem.indexOf(u8, raw, "old(") != null) return false;
    if (!is_ensures and std.mem.indexOf(u8, raw, "result") != null) return false;
    if (std.mem.indexOf(u8, raw, ".len()") != null) return false;
    return true;
}

/// Deterministic target-driven SplitMix64 contract fuzzer (Spec 11 §2.1, T27.3).
/// Compiles and executes real harnesses for every fuzzable `spec fn` + `impl fn` pair in `file_path`.
pub fn runFuzzOnFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    iterations: usize,
    seed: u64,
) !TestRunSummary {
    const start_ns = std.time.nanoTimestamp();
    const source = try std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024);

    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &diags);
    const mod = try p.parseModule();
    var sums = try collectSummariesForFile(allocator, file_path, &mod);
    var sem = sema.Sema.init(allocator, &mod, &diags, .{ .imported_summaries = &sums });
    if (p.had_error) {
        return .{ .passed = 0, .failed = 1, .cases = &.{.{ .name = "parse", .passed = false, .message = "parse error" }} };
    }
    try sem.analyze();
    if (diags.hasErrors()) {
        return .{ .passed = 0, .failed = 1, .cases = &.{.{ .name = "sema", .passed = false, .message = "static check error" }} };
    }

    const base_src = try stripMainAndTests(allocator, source, &mod);
    var cases = std.ArrayList(TestCaseResult).init(allocator);
    var passed: usize = 0;
    var failed: usize = 0;
    var rng = SplitMix64.init(seed);

    for (mod.decls) |d| {
        if (d != .spec_fn) continue;
        const sf = d.spec_fn;
        if (sf.generic_params.len > 0 or sf.generic_param != null) continue;
        const has_impl = blk: {
            for (mod.decls) |od| {
                if (od == .impl_fn and std.mem.eql(u8, od.impl_fn.name, sf.name)) break :blk true;
            }
            break :blk false;
        };
        if (!has_impl) continue;
        const sig_id = sem.spec_sigs.get(sf.name) orelse continue;
        const fsig = sem.pool.get(sig_id).fn_sig;
        if (!isFuzzableType(fsig.ret, sem.pool) and sem.pool.get(fsig.ret) != .void_type) continue;
        var all_ok = true;
        for (fsig.params) |pm| {
            if (pm.mode == .sink) {
                all_ok = false;
                break;
            }
            if (!isFuzzableType(pm.ty, sem.pool)) {
                all_ok = false;
                break;
            }
            if (pm.mode == .inout) {
                const is_ctor_struct = switch (sem.pool.get(pm.ty)) {
                    .struct_type => |st| findZeroArgConstructor(&mod, st.name) != null,
                    else => false,
                };
                if (!is_ctor_struct) {
                    all_ok = false;
                    break;
                }
            }
        }
        if (!all_ok or fsig.params.len == 0) continue;

        // Collect requires/ensures texts from spec_fn (skipping SMT-only quantifiers/methods).
        var reqs = std.ArrayList([]const u8).init(allocator);
        var enss = std.ArrayList([]const u8).init(allocator);
        var narrow_for_arith = false;
        for (sf.contracts) |c| {
            if (c.kind == .requires) {
                if (std.mem.indexOf(u8, c.raw_text, "+") != null or std.mem.indexOf(u8, c.raw_text, "-") != null or std.mem.indexOf(u8, c.raw_text, "*") != null) {
                    narrow_for_arith = true;
                }
                if (isSafeRuntimeFuzzClause(c.raw_text, false)) try reqs.append(c.raw_text);
            }
            if (c.kind == .ensures) {
                if (sem.pool.get(fsig.ret) != .optional and sem.pool.get(fsig.ret) != .error_union and isSafeRuntimeFuzzClause(c.raw_text, true)) {
                    try enss.append(try rewriteContractText(allocator, c.raw_text));
                }
            }
        }

        const t0 = std.time.nanoTimestamp();
        var harness = std.ArrayList(u8).init(allocator);
        const hw = harness.writer();
        try hw.writeAll(base_src);
        try hw.writeAll("\nimpl fn main() -> void caps(io.stdout");
        for (sf.caps) |cap| {
            if (!std.mem.eql(u8, cap, "pure") and !std.mem.eql(u8, cap, "io.stdout")) {
                try hw.print(", {s}", .{cap});
            }
        }
        try hw.writeAll(") {\n");

        var it: usize = 0;
        var tuples = std.ArrayList([]const u8).init(allocator);
        while (it < iterations) : (it += 1) {
            var tup_desc = std.ArrayList(u8).init(allocator);
            try hw.print("    if (true) {{\n        println_i64({d});\n", .{it});
            var arg_init_ok = true;
            for (sf.params, fsig.params, 0..) |pm, pty, pi| {
                const emitted = try emitBennetArgInit(allocator, &mod, hw, &rng, pm, pty.ty, sem.pool, it, pi, narrow_for_arith, &tup_desc);
                if (!emitted) {
                    arg_init_ok = false;
                    break;
                }
            }
            if (!arg_init_ok) break;
            try tuples.append(try tup_desc.toOwnedSlice());
            // Guard with `requires`.
            if (reqs.items.len > 0) {
                try hw.writeAll("        if (");
                for (reqs.items, 0..) |rq, ri| {
                    if (ri > 0) try hw.writeAll(" && ");
                    try hw.print("({s})", .{rq});
                }
                try hw.writeAll(") {\n");
            }
            var ret_tbuf = std.ArrayList(u8).init(allocator);
            try sf.ret_type.formatCanonical(&ret_tbuf);
            if (sem.pool.get(fsig.ret) == .void_type) {
                try hw.print("            {s}(", .{sf.name});
            } else {
                try hw.print("            let __jig_res: {s} = {s}(", .{ ret_tbuf.items, sf.name });
            }
            for (sf.params, 0..) |pm, pi| {
                if (pi > 0) try hw.writeAll(", ");
                try hw.writeAll(pm.name);
            }
            try hw.writeAll(");\n");
            for (enss.items) |en| {
                try hw.print("            assert({s});\n", .{en});
            }
            if (reqs.items.len > 0) {
                try hw.writeAll("        }\n");
            }
            try hw.writeAll("    }\n");
        }
        try hw.writeAll("}\n");

        const run_res = try compileAndRunSourceC11(allocator, file_path, harness.items, "fuzz");
        const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - t0)) / 1_000_000.0;
        if (run_res.ok) {
            passed += 1;
            try cases.append(.{
                .name = sf.name,
                .passed = true,
                .duration_ms = el,
            });
        } else if (run_res.compile_err.len > 0) {
            failed += 1;
            try cases.append(.{
                .name = sf.name,
                .passed = false,
                .duration_ms = el,
                .message = try std.fmt.allocPrint(allocator, "fuzz harness compile error: {s}", .{run_res.compile_err}),
            });
        } else {
            // Find the last printed iteration index before trap/assert failure.
            var fail_iter: usize = 0;
            var lines = std.mem.splitScalar(u8, std.mem.trim(u8, run_res.stdout, " \t\r\n"), '\n');
            while (lines.next()) |ln| {
                if (std.fmt.parseInt(usize, std.mem.trim(u8, ln, " \t\r"), 10)) |idx| {
                    fail_iter = idx;
                } else |_| {}
            }
            const tdesc = if (fail_iter < tuples.items.len) tuples.items[fail_iter] else "?";
            failed += 1;
            try cases.append(.{
                .name = sf.name,
                .passed = false,
                .duration_ms = el,
                .message = try std.fmt.allocPrint(allocator, "contract/trap failure at iter={d} ({s}) seed=0x{x}: {s}", .{
                    fail_iter,
                    tdesc,
                    seed,
                    std.mem.trim(u8, run_res.stderr, " \t\r\n"),
                }),
            });
        }
    }

    if (cases.items.len == 0) {
        const el = @as(f64, @floatFromInt(std.time.nanoTimestamp() - start_ns)) / 1_000_000.0;
        passed += 1;
        try cases.append(.{
            .name = "fuzz_no_scalar_specs",
            .passed = true,
            .duration_ms = el,
            .message = "no fuzzable scalar spec fn with impl found",
        });
    }

    return .{
        .passed = passed,
        .failed = failed,
        .cases = try cases.toOwnedSlice(),
    };
}

fn formatModelVal(allocator: std.mem.Allocator, val: std.json.Value, is_bool: bool) ![]const u8 {
    return switch (val) {
        .integer => |n| if (is_bool) (if (n != 0) "true" else "false") else try formatI128JigLit(allocator, n),
        .bool => |b| if (b) "true" else "false",
        .number_string => |s| try allocator.dupe(u8, s),
        .string => |s| try allocator.dupe(u8, s),
        else => if (is_bool) "false" else "0",
    };
}

/// Parses a `jig verify --format=json` diagnostic file, builds a concrete `.jig` harness
/// binding each parameter to the Z3 counterexample model, compiles via C11, and executes it
/// natively to distinguish `REPRODUCED` vs `SPURIOUS_MODEL` (Spec 11 §2.2, T27.3).
pub fn replayCounterexample(
    allocator: std.mem.Allocator,
    target_file_opt: ?[]const u8,
    diag_json_path: []const u8,
) !ReplayResult {
    const raw = try std.fs.cwd().readFileAlloc(allocator, diag_json_path, 4 * 1024 * 1024);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch {
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "invalid diagnostic JSON" };
    };
    const root_obj = switch (parsed.value) {
        .object => |o| o,
        else => return .{ .reproduced = false, .status = "NO_COUNTEREXAMPLE", .detail = "diagnostic JSON root is not an object" },
    };
    const diags_val = root_obj.get("diagnostics") orelse
        return .{ .reproduced = false, .status = "NO_COUNTEREXAMPLE", .detail = "missing diagnostics array" };
    const diags_arr = switch (diags_val) {
        .array => |a| a,
        else => return .{ .reproduced = false, .status = "NO_COUNTEREXAMPLE", .detail = "diagnostics is not an array" },
    };

    var found_decl: ?[]const u8 = null;
    var found_file: ?[]const u8 = target_file_opt;
    var found_model: ?std.json.ObjectMap = null;
    var found_code: []const u8 = "";

    for (diags_arr.items) |dv| {
        if (dv != .object) continue;
        const dobj = dv.object;
        const ce_v = dobj.get("counterexample") orelse continue;
        if (ce_v != .object) continue;
        const model_v = ce_v.object.get("model") orelse continue;
        if (model_v != .object) continue;
        if (dobj.get("decl_id")) |idv| {
            if (idv == .string) found_decl = idv.string;
        }
        if (dobj.get("error_code")) |ecv| {
            if (ecv == .string) found_code = ecv.string;
        }
        if (found_file == null) {
            if (dobj.get("span")) |sv| {
                if (sv == .object) {
                    if (sv.object.get("file")) |fv| {
                        if (fv == .string and fv.string.len > 0) found_file = fv.string;
                    }
                }
            }
        }
        found_model = model_v.object;
        break;
    }

    const model = found_model orelse
        return .{ .reproduced = false, .status = "NO_COUNTEREXAMPLE", .detail = "diagnostic JSON contains no counterexample.model" };
    const decl_id = found_decl orelse
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "missing decl_id in diagnostic" };
    const file_path = found_file orelse
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "no target .jig file specified or present in diagnostic span.file" };

    const source = std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024) catch {
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "could not read target .jig file for replay" };
    };
    var pdiags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &pdiags);
    const mod = try p.parseModule();
    var sums = try collectSummariesForFile(allocator, file_path, &mod);
    var sem = sema.Sema.init(allocator, &mod, &pdiags, .{ .imported_summaries = &sums });
    try sem.analyze();

    var spec_opt: ?ast.FnDecl = null;
    for (mod.decls) |d| {
        if (d == .spec_fn and std.mem.eql(u8, d.spec_fn.name, decl_id)) {
            spec_opt = d.spec_fn;
            break;
        }
    }
    const sf = spec_opt orelse {
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "spec fn for decl_id not found in target file" };
    };
    const sig_id = sem.spec_sigs.get(sf.name) orelse
        return .{ .reproduced = false, .status = "SPURIOUS_MODEL", .detail = "missing resolved signature for decl_id" };
    const fsig = sem.pool.get(sig_id).fn_sig;

    const base_src = try stripMainAndTests(allocator, source, &mod);
    var harness = std.ArrayList(u8).init(allocator);
    const hw = harness.writer();
    try hw.writeAll(base_src);
    try hw.writeAll("\nimpl fn main() -> void caps(");
    if (sf.caps.len == 0) {
        try hw.writeAll("pure");
    } else {
        for (sf.caps, 0..) |cap, ci| {
            if (ci > 0) try hw.writeAll(", ");
            try hw.writeAll(cap);
        }
    }
    try hw.writeAll(") {\n");

    for (sf.params, fsig.params) |pm, pty| {
        const is_bool = (sem.pool.get(pty.ty) == .bool_type);
        var tbuf = std.ArrayList(u8).init(allocator);
        try pm.type_expr.formatCanonical(&tbuf);
        const lit_str: []const u8 = if (model.get(pm.name)) |mv|
            try formatModelVal(allocator, mv, is_bool)
        else if (is_bool)
            "false"
        else
            "0";
        try hw.print("    let {s}: {s} = {s};\n", .{ pm.name, tbuf.items, lit_str });
        try hw.print("    let __jig_old_{s}: {s} = {s};\n", .{ pm.name, tbuf.items, pm.name });
    }
    var ret_tbuf = std.ArrayList(u8).init(allocator);
    try sf.ret_type.formatCanonical(&ret_tbuf);
    if (sem.pool.get(fsig.ret) == .void_type) {
        try hw.print("    {s}(", .{sf.name});
    } else {
        try hw.print("    let __jig_res: {s} = {s}(", .{ ret_tbuf.items, sf.name });
    }
    for (sf.params, 0..) |pm, pi| {
        if (pi > 0) try hw.writeAll(", ");
        try hw.writeAll(pm.name);
    }
    try hw.writeAll(");\n");
    for (sf.contracts) |c| {
        if (c.kind == .ensures) {
            const rw = try rewriteContractText(allocator, c.raw_text);
            try hw.print("    assert({s});\n", .{rw});
        }
    }
    try hw.writeAll("}\n");

    const run_res = try compileAndRunSourceC11(allocator, file_path, harness.items, "replay");
    if (run_res.compile_err.len > 0) {
        return .{
            .reproduced = false,
            .status = "SPURIOUS_MODEL",
            .detail = try std.fmt.allocPrint(allocator, "replay harness failed to compile: {s}", .{run_res.compile_err}),
        };
    }
    if (!run_res.ok) {
        return .{
            .reproduced = true,
            .status = "REPRODUCED",
            .detail = try std.fmt.allocPrint(allocator, "{s} in `{s}` reproduced natively (exit={d}): {s}", .{
                found_code,
                decl_id,
                run_res.exit_code,
                std.mem.trim(u8, run_res.stderr, " \t\r\n"),
            }),
        };
    }
    return .{
        .reproduced = false,
        .status = "SPURIOUS_MODEL",
        .detail = try std.fmt.allocPrint(allocator, "model for `{s}` passed all native assertions and traps (exit=0)", .{decl_id}),
    };
}


pub const BenchResult = struct {
    name: []const u8,
    iters: usize,
    warmup: usize,
    min_ns: u64,
    p50_ns: u64,
    p99_ns: u64,
    max_ns: u64,
    ops_per_sec: f64,
};

pub const BenchRunSummary = struct {
    file: []const u8,
    results: []const BenchResult,

    pub fn writeJson(self: *const BenchRunSummary, w: anytype) !void {
        try w.writeAll("{\"command\":\"bench\",\"file\":");
        try std.json.encodeJsonString(self.file, .{}, w);
        try w.writeAll(",\"benchmarks\":[");
        for (self.results, 0..) |r, idx| {
            if (idx > 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try std.json.encodeJsonString(r.name, .{}, w);
            try w.print(",\"iters\":{d},\"warmup\":{d},\"min_ns\":{d},\"p50_ns\":{d},\"p99_ns\":{d},\"max_ns\":{d},\"ops_per_sec\":{d:.2}}}", .{
                r.iters,
                r.warmup,
                r.min_ns,
                r.p50_ns,
                r.p99_ns,
                r.max_ns,
                r.ops_per_sec,
            });
        }
        try w.writeAll("]}\n");
    }
};

pub fn runBenchInFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    iters: usize,
    warmup: usize,
    filter: ?[]const u8,
) !BenchRunSummary {
    const source = try std.fs.cwd().readFileAlloc(allocator, file_path, 8 * 1024 * 1024);
    var diags = diag.DiagList.init(allocator);
    var p = try parser.Parser.init(allocator, file_path, source, &diags);
    const mod = try p.parseModule();

    var results = std.ArrayList(BenchResult).init(allocator);
    const actual_iters = if (iters == 0) 100 else iters;
    const actual_warmup = warmup;

    var bench_idx: usize = 0;
    for (mod.decls) |d| {
        if (d != .bench_decl) continue;
        const bd = d.bench_decl;
        if (filter) |flt| {
            if (std.mem.indexOf(u8, bd.name, flt) == null) {
                bench_idx += 1;
                continue;
            }
        }

        // Build standalone harness preserving all non-test/non-bench/non-main decls
        var harness = std.ArrayList(u8).init(allocator);
        const hw = harness.writer();
        for (mod.imports) |imp| {
            try hw.print("import {s} = \"{s}\";\n", .{ imp.alias, imp.path });
        }
        for (mod.decls) |od| {
            switch (od) {
                .test_decl, .bench_decl => {},
                .impl_fn => |fn_d| {
                    if (std.mem.eql(u8, fn_d.name, "main")) continue;
                    if (fn_d.decl_span.byte_end > fn_d.decl_span.byte_start and fn_d.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[fn_d.decl_span.byte_start..fn_d.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .spec_fn => |fn_d| {
                    if (std.mem.eql(u8, fn_d.name, "main")) continue;
                    if (fn_d.decl_span.byte_end > fn_d.decl_span.byte_start and fn_d.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[fn_d.decl_span.byte_start..fn_d.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .extern_fn => |fn_d| {
                    if (fn_d.decl_span.byte_end > fn_d.decl_span.byte_start and fn_d.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[fn_d.decl_span.byte_start..fn_d.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .struct_decl => |sd| {
                    if (sd.decl_span.byte_end > sd.decl_span.byte_start and sd.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[sd.decl_span.byte_start..sd.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .enum_decl => |ed| {
                    if (ed.decl_span.byte_end > ed.decl_span.byte_start and ed.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[ed.decl_span.byte_start..ed.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .error_set_decl => |esd| {
                    if (esd.decl_span.byte_end > esd.decl_span.byte_start and esd.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[esd.decl_span.byte_start..esd.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .interface_decl => |id| {
                    if (id.decl_span.byte_end > id.decl_span.byte_start and id.decl_span.byte_end <= source.len) {
                        try hw.writeAll(source[id.decl_span.byte_start..id.decl_span.byte_end]);
                        try hw.writeAll("\n");
                    }
                },
                .const_decl => |cd| {
                    // Find line containing const
                    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..cd.span.byte_start], '\n')) |nl| nl + 1 else 0;
                    const semi = std.mem.indexOfScalarPos(u8, source, cd.span.byte_start, ';') orelse source.len;
                    const end = @min(semi + 1, source.len);
                    try hw.writeAll(source[line_start..end]);
                    try hw.writeAll("\n");
                },
                .global_var => {},
            }
        }

        // Extract bench block body `{ ... }`
        const bstart = std.mem.indexOfScalarPos(u8, source, bd.decl_span.byte_start, '{') orelse bd.decl_span.byte_start;
        const body_src = source[bstart..@min(bd.decl_span.byte_end, source.len)];

        // Build caps list for __bench_body and main
        var caps_buf = std.ArrayList(u8).init(allocator);
        for (bd.caps, 0..) |c, ci| {
            if (ci > 0) try caps_buf.appendSlice(", ");
            try caps_buf.appendSlice(c);
        }
        if (caps_buf.items.len == 0) try caps_buf.appendSlice("pure");

        var main_caps = std.ArrayList(u8).init(allocator);
        try main_caps.appendSlice("io.stdout, unsafe_ffi");
        for (bd.caps) |c| {
            if (!std.mem.eql(u8, c, "pure") and !std.mem.eql(u8, c, "io.stdout") and !std.mem.eql(u8, c, "unsafe_ffi")) {
                try main_caps.appendSlice(", ");
                try main_caps.appendSlice(c);
            }
        }

        try hw.writeAll("extern fn jig_os_clock_monotonic_ns() -> u64 caps(unsafe_ffi);\n");
        try hw.print("impl fn __jig_bench_body() -> void caps({s}) {s}\n", .{ caps_buf.items, body_src });
        try hw.print(
            \\impl fn main() -> void caps({s}) {{
            \\    var w: usize = 0;
            \\    while (w < {d}) {{
            \\        __jig_bench_body();
            \\        w += 1;
            \\    }}
            \\    var i: usize = 0;
            \\    while (i < {d}) {{
            \\        let t0: u64 = jig_os_clock_monotonic_ns();
            \\        __jig_bench_body();
            \\        let t1: u64 = jig_os_clock_monotonic_ns();
            \\        println_i64(@as(i64, t1 - t0));
            \\        i += 1;
            \\    }}
            \\}}
            \\
        , .{ main_caps.items, actual_warmup, actual_iters });

        const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/jig_bench_{d}_{d}", .{ std.time.milliTimestamp(), bench_idx });
        try std.fs.cwd().makePath(tmp_dir);
        defer std.fs.cwd().deleteTree(tmp_dir) catch {};

        const harness_path = try std.fmt.allocPrint(allocator, "{s}/bench.jig", .{tmp_dir});
        const bin_path = try std.fmt.allocPrint(allocator, "{s}/bench_bin", .{tmp_dir});
        try std.fs.cwd().writeFile(.{ .sub_path = harness_path, .data = harness.items });

        const self_exe = try std.fs.selfExePathAlloc(allocator);
        const build_res = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &.{ self_exe, "build", "--backend=c11", "--opt=safe", harness_path, "-o", bin_path },
            .max_output_bytes = 2 * 1024 * 1024,
        });
        if (build_res.term != .Exited or build_res.term.Exited != 0) {
            std.debug.print("jig bench build failed for '{s}': {s}\n{s}\n", .{ bd.name, build_res.stdout, build_res.stderr });
            return error.BenchBuildFailed;
        }

        const run_res = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &.{bin_path},
            .max_output_bytes = 8 * 1024 * 1024,
        });
        if (run_res.term != .Exited or run_res.term.Exited != 0) {
            std.debug.print("jig bench run failed for '{s}': {s}\n", .{ bd.name, run_res.stderr });
            return error.BenchRunFailed;
        }

        var samples = std.ArrayList(u64).init(allocator);
        var lit = std.mem.splitScalar(u8, run_res.stdout, '\n');
        while (lit.next()) |line| {
            const tr = std.mem.trim(u8, line, " \t\r");
            if (tr.len == 0) continue;
            const ns = std.fmt.parseInt(u64, tr, 10) catch continue;
            try samples.append(ns);
        }
        if (samples.items.len == 0) try samples.append(1);
        std.mem.sort(u64, samples.items, {}, std.sort.asc(u64));

        const n = samples.items.len;
        const min_ns = samples.items[0];
        const max_ns = samples.items[n - 1];
        const p50_ns = samples.items[n / 2];
        const p99_idx = @min(n - 1, (n * 99) / 100);
        const p99_ns = samples.items[p99_idx];
        var sum_ns: u128 = 0;
        for (samples.items) |v| sum_ns += v;
        const mean_ns: f64 = @max(1.0, @as(f64, @floatFromInt(sum_ns)) / @as(f64, @floatFromInt(n)));
        const ops_per_sec: f64 = 1_000_000_000.0 / mean_ns;

        try results.append(.{
            .name = bd.name,
            .iters = n,
            .warmup = actual_warmup,
            .min_ns = min_ns,
            .p50_ns = p50_ns,
            .p99_ns = p99_ns,
            .max_ns = max_ns,
            .ops_per_sec = ops_per_sec,
        });
        bench_idx += 1;
    }

    return .{
        .file = file_path,
        .results = try results.toOwnedSlice(),
    };
}

test "T27.3: SplitMix64 is deterministic" {
    var r1 = SplitMix64.init(SplitMix64.default_seed);
    var r2 = SplitMix64.init(SplitMix64.default_seed);
    try std.testing.expectEqual(r1.next(), r2.next());
    try std.testing.expectEqual(r1.next(), r2.next());
}

test "T27.1: discoverTestBlocks uses real parser" {
    const src =
        \\pub spec fn add(x: i64) -> i64 caps(pure);
        \\test "adds correctly" caps(pure) {
        \\    assert(true);
        \\}
        \\test "handles zero" caps(pure) {
        \\    assert(true);
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try discoverTestBlocks(arena.allocator(), src);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("adds correctly", names[0]);
    try std.testing.expectEqualStrings("handles zero", names[1]);
}
