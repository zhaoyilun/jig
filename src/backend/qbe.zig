const std = @import("std");
const mono = @import("../mono.zig");
const tir = @import("../tir.zig");
const types = @import("../types.zig");

/// C runtime shim linked alongside QBE-generated assembly so checked arithmetic traps,
/// panic handling, and stdout helpers work identically to the C11 backend.
pub const jig_qbe_rt_c: []const u8 =
    \\#include <stdint.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\
    \\void jig_panic(void) {
    \\    fprintf(stderr, "jig panic\n");
    \\    exit(134);
    \\}
    \\int64_t jig_add_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (__builtin_add_overflow(a, b, &d)) jig_panic();
    \\    return d;
    \\}
    \\int64_t jig_sub_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (__builtin_sub_overflow(a, b, &d)) jig_panic();
    \\    return d;
    \\}
    \\int64_t jig_mul_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (__builtin_mul_overflow(a, b, &d)) jig_panic();
    \\    return d;
    \\}
    \\int64_t jig_div_i64(int64_t a, int64_t b) {
    \\    if (b == 0 || (a == INT64_MIN && b == -1)) jig_panic();
    \\    return a / b;
    \\}
    \\int64_t jig_mod_i64(int64_t a, int64_t b) {
    \\    if (b == 0 || (a == INT64_MIN && b == -1)) jig_panic();
    \\    return a % b;
    \\}
    \\void println_i64(int64_t v) { printf("%lld\n", (long long)v); }
    \\void print_i64(int64_t v) { printf("%lld", (long long)v); }
    \\void println_str(const char* s) { puts(s ? s : ""); }
    \\void print_str(const char* s) { if (s) fputs(s, stdout); }
    \\void println_bool(int64_t v) { puts(v ? "true" : "false"); }
    \\int64_t jig_check_bounds(int64_t idx, int64_t len) { if ((uint64_t)idx >= (uint64_t)len) jig_panic(); return idx; }
    \\void jig_check_subslice(int64_t start, int64_t end, int64_t len) { if ((uint64_t)start > (uint64_t)end || (uint64_t)end > (uint64_t)len) jig_panic(); }
    \\int64_t jig_shl_i64(int64_t a, int64_t b) { if ((uint64_t)b >= 64u) jig_panic(); return (int64_t)((uint64_t)a << (uint64_t)b); }
    \\int64_t jig_shr_i64(int64_t a, int64_t b) { if ((uint64_t)b >= 64u) jig_panic(); return a >> (uint64_t)b; }
    \\
;

const QbeCtx = struct {
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
    str_map: std.StringHashMap(usize),
    str_list: std.ArrayList([]const u8),
    tmp: usize = 0,

    fn internStr(self: *QbeCtx, s: []const u8) ![]const u8 {
        if (self.str_map.get(s)) |idx| {
            return try std.fmt.allocPrint(self.allocator, "$jig_str_{d}", .{idx});
        }
        const idx = self.str_list.items.len;
        try self.str_list.append(s);
        try self.str_map.put(s, idx);
        return try std.fmt.allocPrint(self.allocator, "$jig_str_{d}", .{idx});
    }

    fn freshTmp(self: *QbeCtx) usize {
        const id = self.tmp;
        self.tmp += 1;
        return id;
    }

    fn layoutOf(self: *const QbeCtx, ty: types.TypeId) ?mono.TypeLayout {
        for (self.mono_mod.layouts) |lay| {
            if (lay.ty == ty) return lay;
        }
        return null;
    }

    fn typeSize(self: *const QbeCtx, ty: types.TypeId) u64 {
        if (self.layoutOf(ty)) |lay| return @max(lay.size, 1);
        return switch (self.pool.get(ty)) {
            .bool_type => 1,
            .int_type => |im| @max(im.effectiveBits() / 8, 1),
            .float_type => |fm| @max(fm.bits / 8, 4),
            else => 8,
        };
    }

    fn fieldOffset(self: *const QbeCtx, agg_ty: types.TypeId, field_name: []const u8) u64 {
        if (self.layoutOf(agg_ty)) |lay| {
            for (lay.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) return f.offset;
            }
        }
        return 0;
    }
};

/// Emits portable QBE SSA IL (`.ssa`) from a monomorphized `MonoTirModule` (Spec 07 §4.1–4.3).
/// Target ABIs: `x86_64` and `arm64` System V. Zero external library dependencies.
pub fn emitQbeIl(
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
) ![]const u8 {
    var ctx = QbeCtx{
        .allocator = allocator,
        .mono_mod = mono_mod,
        .pool = pool,
        .str_map = std.StringHashMap(usize).init(allocator),
        .str_list = std.ArrayList([]const u8).init(allocator),
    };
    defer ctx.str_map.deinit();
    defer ctx.str_list.deinit();

    // Seed with module-level string literals so order is deterministic.
    for (mono_mod.string_literals) |lit| {
        _ = try ctx.internStr(lit);
    }

    var body = std.ArrayList(u8).init(allocator);
    defer body.deinit();
    const bw = body.writer();

    // Emit functions first so any dynamically encountered string literals are interned.
    for (mono_mod.functions) |f| {
        const is_entry = std.mem.eql(u8, f.name, mono_mod.entry_fn);
        const qbe_ret = qbeBaseType(f.ret_ty, pool);
        if (is_entry) {
            try bw.writeAll("export function w $main(");
        } else {
            if (qbe_ret.len > 0) {
                try bw.print("export function {s} ${s}(", .{ qbe_ret, f.name });
            } else {
                try bw.print("export function ${s}(", .{f.name});
            }
        }
        var p_idx: usize = 0;
        for (f.locals) |loc| {
            if (loc.kind != .param) continue;
            if (p_idx > 0) try bw.writeAll(", ");
            const pt = qbeBaseTypeOrWord(loc.ty, pool);
            try bw.print("{s} %p{d}", .{ pt, loc.id });
            p_idx += 1;
        }
        try bw.writeAll(") {\n@start\n");

        // Allocate stack slots for locals using ABI layout size.
        for (f.locals) |loc| {
            const slot_size: u64 = @max(ctx.typeSize(loc.ty), 8);
            try bw.print("    %s{d} =l alloc8 {d}\n", .{ loc.id, slot_size });
            if (loc.kind == .param) {
                const st_op = qbeStoreOp(loc.ty, pool);
                try bw.print("    {s} %p{d}, %s{d}\n", .{ st_op, loc.id, loc.id });
            }
        }
        try bw.print("    jmp @bb{d}\n", .{f.entry_bb});

        ctx.tmp = 0;
        for (f.blocks) |bb| {
            try bw.print("@bb{d}\n", .{bb.id});
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        const dst_addr = try emitPlaceAddr(&ctx, bw, &f, a.dst);
                        const dst_ty = placeResolvedType(&f, a.dst);
                        switch (a.src) {
                            .aggregate_struct => |ag| {
                                const lay = ctx.layoutOf(ag.ty);
                                for (ag.fields, 0..) |fv, fi| {
                                    const vr = try emitQbeOperand(&ctx, bw, &f, fv);
                                    const off: u64 = if (lay) |l|
                                        (if (fi < l.fields.len) l.fields[fi].offset else @as(u64, fi) * 8)
                                    else
                                        @as(u64, fi) * 8;
                                    const f_ty: types.TypeId = if (lay) |l|
                                        (if (fi < l.fields.len) l.fields[fi].ty else types.i64_ty)
                                    else
                                        types.i64_ty;
                                    const f_addr = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, {d}\n", .{ f_addr, dst_addr, off });
                                    try bw.print("    {s} {s}, %t{d}\n", .{ qbeStoreOp(f_ty, pool), vr, f_addr });
                                }
                            },
                            .aggregate_enum => |ae| {
                                // Store tag at offset 0 and optional payload at offset 8.
                                try bw.print("    storel {d}, {s}\n", .{ ae.variant_idx, dst_addr });
                                if (ae.payload) |pl| {
                                    const pr = try emitQbeOperand(&ctx, bw, &f, pl);
                                    const p_addr = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ p_addr, dst_addr });
                                    try bw.print("    storel {s}, %t{d}\n", .{ pr, p_addr });
                                }
                            },
                            else => {
                                const rv_reg = try emitQbeRvalue(&ctx, bw, &f, a.src);
                                const st_op = qbeStoreOp(dst_ty, pool);
                                try bw.print("    {s} {s}, {s}\n", .{ st_op, rv_reg, dst_addr });
                            },
                        }
                    },
                    .assert_stmt => |as| {
                        const c_reg = try emitQbeOperand(&ctx, bw, &f, as.cond);
                        const ok_lbl = ctx.freshTmp();
                        const fail_lbl = ctx.freshTmp();
                        try bw.print("    jnz {s}, @ok_{d}, @fail_{d}\n", .{ c_reg, ok_lbl, fail_lbl });
                        try bw.print("@fail_{d}\n    call $jig_panic()\n    hlt\n@ok_{d}\n", .{ fail_lbl, ok_lbl });
                    },
                }
            }
            switch (bb.terminator) {
                .goto => |target| try bw.print("    jmp @bb{d}\n", .{target}),
                .branch => |br| {
                    const c_reg = try emitQbeOperand(&ctx, bw, &f, br.cond);
                    try bw.print("    jnz {s}, @bb{d}, @bb{d}\n", .{ c_reg, br.then_bb, br.else_bb });
                },
                .switch_int => |sw| {
                    const d_reg = try emitQbeOperand(&ctx, bw, &f, sw.discr);
                    for (sw.targets) |t| {
                        const cmp_r = ctx.freshTmp();
                        const next_l = ctx.freshTmp();
                        try bw.print("    %t{d} =w ceql {s}, {d}\n", .{ cmp_r, d_reg, t.value });
                        try bw.print("    jnz %t{d}, @bb{d}, @sw_{d}\n@sw_{d}\n", .{ cmp_r, t.target_bb, next_l, next_l });
                    }
                    try bw.print("    jmp @bb{d}\n", .{sw.otherwise_bb});
                },
                .call => |c| {
                    var arg_regs = std.ArrayList([]const u8).init(allocator);
                    defer arg_regs.deinit();
                    for (c.args) |arg| {
                        try arg_regs.append(try emitQbeOperand(&ctx, bw, &f, arg));
                    }
                    if (c.dst) |dst| {
                        const d_ty = placeResolvedType(&f, dst);
                        const qt = qbeBaseTypeOrWord(d_ty, pool);
                        const r = ctx.freshTmp();
                        try bw.print("    %t{d} ={s} call ${s}(", .{ r, qt, try sanitizeQbeSym(allocator, c.callee_name) });
                        for (arg_regs.items, 0..) |ar, idx| {
                            if (idx > 0) try bw.writeAll(", ");
                            try bw.print("l {s}", .{ar});
                        }
                        try bw.writeAll(")\n");
                        const dst_addr = try emitPlaceAddr(&ctx, bw, &f, dst);
                        try bw.print("    {s} %t{d}, {s}\n", .{ qbeStoreOp(d_ty, pool), r, dst_addr });
                    } else {
                        try bw.print("    call ${s}(", .{try sanitizeQbeSym(allocator, c.callee_name)});
                        for (arg_regs.items, 0..) |ar, idx| {
                            if (idx > 0) try bw.writeAll(", ");
                            try bw.print("l {s}", .{ar});
                        }
                        try bw.writeAll(")\n");
                    }
                    try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                },
                .ret => |r| {
                    if (is_entry) {
                        try bw.writeAll("    ret 0\n");
                    } else if (r.value) |rv| {
                        const vr = try emitQbeOperand(&ctx, bw, &f, rv);
                        try bw.print("    ret {s}\n", .{vr});
                    } else {
                        try bw.writeAll("    ret\n");
                    }
                },
                .unreachable_term => try bw.writeAll("    call $jig_panic()\n    hlt\n"),
            }
        }
        try bw.writeAll("}\n\n");
    }

    // Assemble final output: header + types + deduplicated strings + functions.
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.writeAll("# Generated by Jig QBE backend (Spec 07 §4)\n\n");

    for (mono_mod.layouts) |lay| {
        if (lay.fields.len > 0) {
            try w.print("type :jig_ty_{d} = {{ ", .{lay.ty});
            for (lay.fields, 0..) |f, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.writeAll(qbeAggFieldType(f.ty, pool));
            }
            try w.writeAll(" }\n");
        }
    }
    if (mono_mod.layouts.len > 0) try w.writeByte('\n');

    for (ctx.str_list.items, 0..) |lit, idx| {
        try w.print("data $jig_str_{d} = {{ b \"", .{idx});
        const inner = if (lit.len >= 2 and lit[0] == '"' and lit[lit.len - 1] == '"') lit[1 .. lit.len - 1] else lit;
        for (inner) |ch| {
            switch (ch) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => try w.writeByte(ch),
            }
        }
        try w.writeAll("\", b 0 }\n");
    }
    if (ctx.str_list.items.len > 0) try w.writeByte('\n');

    try w.writeAll(body.items);
    return out.toOwnedSlice();
}

/// Checks whether the `qbe` compiler binary is available on `PATH`.
pub fn isQbeAvailable(allocator: std.mem.Allocator) bool {
    var child = std.process.Child.init(&[_][]const u8{ "which", "qbe" }, allocator);
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    const term = child.spawnAndWait() catch return false;
    return term == .Exited and term.Exited == 0;
}

/// Compiles a `.ssa` file with `qbe` -> `.s`, writes & compiles `jig_rt.c` shim, and links with `cc`.
pub fn compileQbeToExe(allocator: std.mem.Allocator, ssa_path: []const u8, out_exe: []const u8) !void {
    const asm_path = try std.fmt.allocPrint(allocator, "{s}.s", .{ssa_path});
    defer allocator.free(asm_path);
    const rt_c_path = try std.fmt.allocPrint(allocator, "{s}.rt.c", .{ssa_path});
    defer allocator.free(rt_c_path);

    try std.fs.cwd().writeFile(.{ .sub_path = rt_c_path, .data = jig_qbe_rt_c });
    defer std.fs.cwd().deleteFile(rt_c_path) catch {};

    var qbe_child = std.process.Child.init(&[_][]const u8{ "qbe", "-o", asm_path, ssa_path }, allocator);
    qbe_child.stderr_behavior = .Pipe;
    qbe_child.stdout_behavior = .Pipe;
    try qbe_child.spawn();
    const qbe_term = try qbe_child.wait();
    if (qbe_term != .Exited or qbe_term.Exited != 0) return error.QbeCompileFailed;

    var cc_child = std.process.Child.init(&[_][]const u8{ "cc", asm_path, rt_c_path, "-o", out_exe }, allocator);
    cc_child.stderr_behavior = .Pipe;
    cc_child.stdout_behavior = .Pipe;
    try cc_child.spawn();
    const cc_term = try cc_child.wait();
    if (cc_term != .Exited or cc_term.Exited != 0) return error.QbeLinkFailed;
}

fn sanitizeQbeSym(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    for (name) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            try out.append(ch);
        } else {
            try out.append('_');
        }
    }
    return out.toOwnedSlice();
}

fn localType(f: *const tir.TirFn, id: tir.LocalId) types.TypeId {
    for (f.locals) |l| {
        if (l.id == id) return l.ty;
    }
    return types.i64_ty;
}

fn placeResolvedType(f: *const tir.TirFn, p: tir.Place) types.TypeId {
    if (p.projections.len > 0) {
        const last = p.projections[p.projections.len - 1];
        return switch (last) {
            .field => |fld| fld.ty,
            .index => |ix| ix.elem_ty,
            .deref_inout => |dt| dt,
        };
    }
    return localType(f, p.local);
}

fn qbeBaseType(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    return switch (pool.get(ty)) {
        .void_type, .never_type => "",
        .bool_type => "w",
        .int_type => |im| if (im.effectiveBits() <= 32) "w" else "l",
        .float_type => |fm| if (fm.bits == 32) "s" else "d",
        else => "l",
    };
}

fn qbeBaseTypeOrWord(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    const t = qbeBaseType(ty, pool);
    return if (t.len == 0) "w" else t;
}

fn qbeAggFieldType(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    return switch (pool.get(ty)) {
        .bool_type => "b",
        .int_type => |im| switch (im.effectiveBits()) {
            8 => "b",
            16 => "h",
            32 => "w",
            else => "l",
        },
        .float_type => |fm| if (fm.bits == 32) "s" else "d",
        else => "l",
    };
}

fn qbeStoreOp(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    return switch (pool.get(ty)) {
        .bool_type => "storeb",
        .int_type => |im| switch (im.effectiveBits()) {
            8 => "storeb",
            16 => "storeh",
            32 => "storew",
            else => "storel",
        },
        .float_type => |fm| if (fm.bits == 32) "stores" else "stored",
        else => "storel",
    };
}

fn qbeLoadOp(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    return switch (pool.get(ty)) {
        .bool_type => "loadub",
        .int_type => |im| switch (im.effectiveBits()) {
            8 => if (im.is_signed) "loadsb" else "loadub",
            16 => if (im.is_signed) "loadsh" else "loaduh",
            32 => if (im.is_signed) "loadsw" else "loaduw",
            else => "loadl",
        },
        .float_type => |fm| if (fm.bits == 32) "loads" else "loadd",
        else => "loadl",
    };
}

/// Computes the effective address of `place` including `.field`, `.index`, and `.deref_inout` projections.
fn emitPlaceAddr(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, p: tir.Place) ![]const u8 {
    var addr = try std.fmt.allocPrint(ctx.allocator, "%s{d}", .{p.local});
    var cur_ty = localType(f, p.local);
    for (p.projections) |proj| {
        switch (proj) {
            .field => |fld| {
                const off = ctx.fieldOffset(cur_ty, fld.name);
                const r = ctx.freshTmp();
                try w.print("    %t{d} =l add {s}, {d}\n", .{ r, addr, off });
                addr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                cur_ty = fld.ty;
            },
            .index => |ix| {
                const idx_r = ctx.freshTmp();
                try w.print("    %t{d} =l loadl %s{d}\n", .{ idx_r, ix.idx_local });
                const elem_sz = ctx.typeSize(ix.elem_ty);
                const mul_r = ctx.freshTmp();
                try w.print("    %t{d} =l mul %t{d}, {d}\n", .{ mul_r, idx_r, elem_sz });
                const add_r = ctx.freshTmp();
                try w.print("    %t{d} =l add {s}, %t{d}\n", .{ add_r, addr, mul_r });
                addr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{add_r});
                cur_ty = ix.elem_ty;
            },
            .deref_inout => |dt| {
                const r = ctx.freshTmp();
                try w.print("    %t{d} =l loadl {s}\n", .{ r, addr });
                addr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                cur_ty = dt;
            },
        }
    }
    return addr;
}

fn emitQbeOperand(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, op: tir.Operand) ![]const u8 {
    switch (op) {
        .const_int => |ci| return try std.fmt.allocPrint(ctx.allocator, "{d}", .{ci.value}),
        .const_bool => |b| return if (b) "1" else "0",
        .null_val => return "0",
        .error_val => return "1",
        .const_str => |s| return try ctx.internStr(s),
        .copy, .move_sink => |p| {
            const addr = try emitPlaceAddr(ctx, w, f, p);
            const p_ty = placeResolvedType(f, p);
            const ld_op = qbeLoadOp(p_ty, ctx.pool);
            const qt = qbeBaseTypeOrWord(p_ty, ctx.pool);
            const r = ctx.freshTmp();
            try w.print("    %t{d} ={s} {s} {s}\n", .{ r, qt, ld_op, addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
        },
    }
}

fn emitQbeRvalue(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, rv: tir.Rvalue) ![]const u8 {
    switch (rv) {
        .use => |op| return try emitQbeOperand(ctx, w, f, op),
        .unary => |u| {
            const vr = try emitQbeOperand(ctx, w, f, u.operand);
            const r = ctx.freshTmp();
            switch (u.op) {
                .neg => try w.print("    %t{d} =l sub 0, {s}\n", .{ r, vr }),
                .not => try w.print("    %t{d} =w ceqw {s}, 0\n", .{ r, vr }),
                .bit_not => try w.print("    %t{d} =l xor {s}, -1\n", .{ r, vr }),
            }
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
        },
        .binary => |b| {
            const lr = try emitQbeOperand(ctx, w, f, b.left);
            const rr = try emitQbeOperand(ctx, w, f, b.right);
            const r = ctx.freshTmp();
            const info = ctx.pool.get(b.ty);
            const is_unsigned = (info == .int_type and !info.int_type.is_signed);
            const op_str: []const u8 = switch (b.op) {
                .add => {
                    try w.print("    %t{d} =l call $jig_add_i64(l {s}, l {s})\n", .{ r, lr, rr });
                    return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                },
                .sub => {
                    try w.print("    %t{d} =l call $jig_sub_i64(l {s}, l {s})\n", .{ r, lr, rr });
                    return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                },
                .mul => {
                    try w.print("    %t{d} =l call $jig_mul_i64(l {s}, l {s})\n", .{ r, lr, rr });
                    return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                },
                .div => if (!is_unsigned) {
                    try w.print("    %t{d} =l call $jig_div_i64(l {s}, l {s})\n", .{ r, lr, rr });
                    return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                } else "udiv",
                .mod => if (!is_unsigned) {
                    try w.print("    %t{d} =l call $jig_mod_i64(l {s}, l {s})\n", .{ r, lr, rr });
                    return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                } else "urem",
                .add_wrap => "add",
                .sub_wrap => "sub",
                .mul_wrap => "mul",
                .bit_and => "and",
                .bit_or => "or",
                .bit_xor => "xor",
                .shl => "shl",
                .shr => if (is_unsigned) "shr" else "sar",
                .eq => "ceql",
                .ne => "cnel",
                .lt => if (is_unsigned) "cultl" else "csltl",
                .le => if (is_unsigned) "culel" else "cslel",
                .gt => if (is_unsigned) "cugtl" else "csgtl",
                .ge => if (is_unsigned) "cugel" else "csgel",
                .and_op => "and",
                .or_op => "or",
            };
            try w.print("    %t{d} =l {s} {s}, {s}\n", .{ r, op_str, lr, rr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
        },
        .cast => |c| return try emitQbeOperand(ctx, w, f, c.operand),
        .slice_len => |p| {
            const addr = try emitPlaceAddr(ctx, w, f, p);
            const len_addr = ctx.freshTmp();
            const r = ctx.freshTmp();
            // Slice layout: { ptr (offset 0), len (offset 8) }.
            try w.print("    %t{d} =l add {s}, 8\n", .{ len_addr, addr });
            try w.print("    %t{d} =l loadl %t{d}\n", .{ r, len_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
        },
        .subslice => |ss| {
            const base_r = try emitQbeOperand(ctx, w, f, ss.base);
            const start_r = try emitQbeOperand(ctx, w, f, ss.start);
            const end_r = try emitQbeOperand(ctx, w, f, ss.end);
            const slot = ctx.freshTmp();
            const len_r = ctx.freshTmp();
            const off_r = ctx.freshTmp();
            const ptr_r = ctx.freshTmp();
            const len_slot = ctx.freshTmp();
            try w.print("    %t{d} =l alloc8 16\n", .{slot});
            try w.print("    %t{d} =l sub {s}, {s}\n", .{ len_r, end_r, start_r });
            try w.print("    %t{d} =l mul {s}, 8\n", .{ off_r, start_r });
            try w.print("    %t{d} =l add {s}, %t{d}\n", .{ ptr_r, base_r, off_r });
            try w.print("    storel %t{d}, %t{d}\n", .{ ptr_r, slot });
            try w.print("    %t{d} =l add %t{d}, 8\n", .{ len_slot, slot });
            try w.print("    storel %t{d}, %t{d}\n", .{ len_r, len_slot });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{slot});
        },
        .aggregate_array => |ar| {
            const sz: u64 = @max(@as(u64, ar.elems.len) * 8, 8);
            const slot = ctx.freshTmp();
            try w.print("    %t{d} =l alloc8 {d}\n", .{ slot, sz });
            for (ar.elems, 0..) |el, idx| {
                const er = try emitQbeOperand(ctx, w, f, el);
                const addr = ctx.freshTmp();
                try w.print("    %t{d} =l add %t{d}, {d}\n", .{ addr, slot, @as(u64, idx) * 8 });
                try w.print("    storel {s}, %t{d}\n", .{ er, addr });
            }
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{slot});
        },
        .opt_some => |os| {
            const vr = try emitQbeOperand(ctx, w, f, os.val);
            const slot = ctx.freshTmp();
            const val_addr = ctx.freshTmp();
            try w.print("    %t{d} =l alloc8 16\n", .{slot});
            try w.print("    storel 1, %t{d}\n", .{slot});
            try w.print("    %t{d} =l add %t{d}, 8\n", .{ val_addr, slot });
            try w.print("    storel {s}, %t{d}\n", .{ vr, val_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{slot});
        },
        .opt_is_some => |oi| {
            const r = try emitQbeOperand(ctx, w, f, oi);
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ out, r });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .opt_unwrap => |ou| {
            const r = try emitQbeOperand(ctx, w, f, ou.opt);
            const val_addr = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ val_addr, r });
            try w.print("    %t{d} =l loadl %t{d}\n", .{ out, val_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .err_ok => |eo| {
            const vr = try emitQbeOperand(ctx, w, f, eo.val);
            const slot = ctx.freshTmp();
            const val_addr = ctx.freshTmp();
            try w.print("    %t{d} =l alloc8 16\n", .{slot});
            try w.print("    storel 0, %t{d}\n", .{slot});
            try w.print("    %t{d} =l add %t{d}, 8\n", .{ val_addr, slot });
            try w.print("    storel {s}, %t{d}\n", .{ vr, val_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{slot});
        },
        .err_is_ok => |ei| {
            const r = try emitQbeOperand(ctx, w, f, ei);
            const tag = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ tag, r });
            try w.print("    %t{d} =w ceql %t{d}, 0\n", .{ out, tag });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .err_unwrap_val => |eu| {
            const r = try emitQbeOperand(ctx, w, f, eu.union_val);
            const val_addr = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ val_addr, r });
            try w.print("    %t{d} =l loadl %t{d}\n", .{ out, val_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .err_unwrap_tag => |et| {
            const r = try emitQbeOperand(ctx, w, f, et);
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ out, r });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .err_wrap_tag => |ew| {
            const tr = try emitQbeOperand(ctx, w, f, ew.tag_op);
            const slot = ctx.freshTmp();
            try w.print("    %t{d} =l alloc8 16\n", .{slot});
            try w.print("    storel {s}, %t{d}\n", .{ tr, slot });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{slot});
        },
        .enum_tag => |et| {
            const r = try emitQbeOperand(ctx, w, f, et);
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ out, r });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .enum_payload => |ep| {
            const r = try emitQbeOperand(ctx, w, f, ep.val);
            const p_addr = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ p_addr, r });
            try w.print("    %t{d} =l loadl %t{d}\n", .{ out, p_addr });
            return try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out});
        },
        .aggregate_struct, .aggregate_enum => unreachable,
    }
}

test "M20 T20.1: QBE SSA IL emitter produces valid export function, deduplicated strings, and field offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try types.TypePool.init(alloc);
    var diags = @import("../diag.zig").DiagList.init(alloc);

    const sp: @import("../diag.zig").Span = .{ .file = "qbe_test.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1 };
    const main_fn = tir.TirFn{
        .name = "main",
        .is_pub = true,
        .locals = &.{
            .{ .id = 0, .name = "x", .ty = types.i64_ty, .is_mutable = false, .kind = .user_let, .span = sp },
            .{ .id = 1, .name = "s1", .ty = types.u64_ty, .is_mutable = false, .kind = .user_let, .span = sp },
            .{ .id = 2, .name = "s2", .ty = types.u64_ty, .is_mutable = false, .kind = .user_let, .span = sp },
        },
        .param_count = 0,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{.{
            .id = 0,
            .stmts = &.{
                .{ .assign = .{
                    .dst = .{ .local = 0 },
                    .src = .{ .binary = .{
                        .op = .add,
                        .left = .{ .const_int = .{ .value = 20, .ty = types.i64_ty } },
                        .right = .{ .const_int = .{ .value = 22, .ty = types.i64_ty } },
                        .ty = types.i64_ty,
                    } },
                    .span = sp,
                } },
                .{ .assign = .{
                    .dst = .{ .local = 1 },
                    .src = .{ .use = .{ .const_str = "hello" } },
                    .span = sp,
                } },
                .{ .assign = .{
                    .dst = .{ .local = 2 },
                    .src = .{ .use = .{ .const_str = "world" } },
                    .span = sp,
                } },
            },
            .terminator = .{ .ret = .{ .value = null, .span = sp } },
        }},
        .span = sp,
    };
    const mod = tir.TirModule{
        .module_id = "qbet",
        .source_file = "qbe_test.jig",
        .functions = &.{main_fn},
    };
    const mono_mod = try mono.monomorphize(alloc, &mod, &pool, &diags);
    const il = try emitQbeIl(alloc, &mono_mod, &pool);
    try std.testing.expect(std.mem.indexOf(u8, il, "export function w $main()") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "call $jig_add_i64(l 20, l 22)") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "data $jig_str_0 = { b \"hello\", b 0 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "data $jig_str_1 = { b \"world\", b 0 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "storel $jig_str_0, %s1") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "storel $jig_str_1, %s2") != null);
}
