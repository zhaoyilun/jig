const std = @import("std");
const diag = @import("diag.zig");
const tir = @import("tir.zig");
const types = @import("types.zig");

pub const max_mono_depth: usize = 64;

pub const MonoKey = struct {
    module_id: []const u8,
    decl_name: []const u8,
    type_args: []const types.TypeId, // concrete only (zero type_param IDs)
};

pub const FieldLayout = struct {
    name: []const u8,
    ty: types.TypeId,
    offset: u64,
    size: u64,
    alignment: u64,
};

pub const TypeLayout = struct {
    ty: types.TypeId,
    size: u64,
    alignment: u64,
    fields: []const FieldLayout = &.{}, // structs
    tag_offset: u64 = 0, // tagged enums / optionals / error unions
    payload_offset: u64 = 0,
};

pub const ArenaSpec = struct {
    elem_ty: types.TypeId,
    mangled_name: []const u8,
};

pub const ImportAlias = struct {
    alias: []const u8,
    target_module_id: []const u8,
};

pub const ModuleUnit = struct {
    module_id: []const u8,
    source_file: []const u8,
    tir_mod: *const tir.TirModule,
    import_aliases: []const ImportAlias = &.{},
};

pub const ExternFnSpec = struct {
    name: []const u8,
    params: []const types.TypeId,
    ret_ty: types.TypeId,
    is_varargs: bool = false,
};

pub const MonoTirModule = struct {
    entry_fn: []const u8, // mangled symbol for `main`
    functions: []const tir.TirFn, // all generic params eliminated
    layouts: []const TypeLayout,
    error_tags: []const []const u8, // index 1..N (0 = "Ok", sorted deterministically)
    string_literals: []const []const u8,
    arenas: []const ArenaSpec = &.{},
    extern_fns: []const ExternFnSpec = &.{},
};

pub const MonoError = error{
    OutOfMemory,
    DepthExceeded,
    UneliminatedGeneric,
};

pub fn alignUp(val: u64, alignment: u64) u64 {
    if (alignment <= 1) return val;
    const rem = val % alignment;
    return if (rem == 0) val else val + (alignment - rem);
}

/// Deterministic ABI-safe symbol mangling per Spec 07 §2.3:
/// `_J<len><mod_id><len><decl_name>[I<type_arg_1>...E]`
pub fn mangleSymbol(
    allocator: std.mem.Allocator,
    mod_id: []const u8,
    decl_name: []const u8,
    type_args: []const types.TypeId,
    pool: *const types.TypePool,
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const w = out.writer();
    try w.print("_J{d}{s}{d}{s}", .{ mod_id.len, mod_id, decl_name.len, decl_name });
    if (type_args.len > 0) {
        try w.writeByte('I');
        for (type_args) |ta| {
            try mangleType(w, ta, pool);
        }
        try w.writeByte('E');
    }
    return out.toOwnedSlice();
}

pub fn mangleType(writer: anytype, ty: types.TypeId, pool: *const types.TypePool) !void {
    if (ty == types.invalid) {
        try writer.writeByte('U');
        return;
    }
    const info = pool.get(ty);
    switch (info) {
        .void_type => try writer.writeByte('v'),
        .never_type => try writer.writeByte('z'),
        .bool_type => try writer.writeByte('b'),
        .untyped_int => try writer.writeByte('x'),
        .untyped_float => try writer.writeByte('d'),
        .int_type => |im| {
            if (im.is_ptr_sized) {
                try writer.writeByte(if (im.is_signed) 'p' else 'q');
            } else {
                const c: u8 = switch (im.bits) {
                    8 => if (im.is_signed) 'c' else 'h',
                    16 => if (im.is_signed) 's' else 't',
                    32 => if (im.is_signed) 'i' else 'j',
                    64 => if (im.is_signed) 'x' else 'y',
                    128 => if (im.is_signed) 'n' else 'o',
                    else => 'x',
                };
                try writer.writeByte(c);
            }
        },
        .float_type => |fm| try writer.writeByte(if (fm.bits == 32) 'f' else 'd'),
        .slice => |sl| {
            try writer.writeByte('S');
            if (sl.is_const) try writer.writeByte('K');
            try mangleType(writer, sl.elem, pool);
        },
        .array => |ar| {
            try writer.print("R{d}_", .{ar.len});
            try mangleType(writer, ar.elem, pool);
        },
        .optional => |op| {
            try writer.writeByte('O');
            try mangleType(writer, op.inner, pool);
        },
        .error_union => |eu| {
            try writer.writeByte('E');
            try mangleType(writer, eu.payload, pool);
        },
        .error_set => |es| try writer.print("D{d}{s}", .{ es.name.len, es.name }),
        .arena => |ar| {
            try writer.writeByte('A');
            try mangleType(writer, ar.elem, pool);
        },
        .handle => |hd| {
            try writer.writeByte('H');
            try mangleType(writer, hd.elem, pool);
        },
        .anyopaque_type => try writer.writeAll("O"),
        .raw_ptr => |rp| {
            try writer.writeAll(if (rp.is_const) "Pc" else "Pm");
            try mangleType(writer, rp.elem, pool);
        },
        .struct_type => |st| {
            try writer.print("N{d}{s}", .{ st.name.len, st.name });
            if (st.type_args.len > 0) {
                try writer.writeByte('I');
                for (st.type_args) |ta| {
                    try mangleType(writer, ta, pool);
                }
                try writer.writeByte('E');
            }
        },
        .enum_type => |en| try writer.print("M{d}{s}", .{ en.name.len, en.name }),
        .interface_type => |it| try writer.print("F{d}{s}", .{ it.name.len, it.name }),
        .type_param => |tp| try writer.print("T{d}{s}", .{ tp.name.len, tp.name }),
        .fn_sig => try writer.writeByte('P'),
        .invalid => try writer.writeByte('U'),
    }
}

/// Computes natural C-compatible ABI layout for a concrete `TypeId` (Spec 07 §2.2).
pub fn computeTypeLayout(
    allocator: std.mem.Allocator,
    ty: types.TypeId,
    pool: *const types.TypePool,
    cache: *std.AutoHashMap(types.TypeId, TypeLayout),
) MonoError!TypeLayout {
    if (cache.get(ty)) |existing| return existing;
    const info = pool.get(ty);
    const layout: TypeLayout = switch (info) {
        .invalid, .void_type, .never_type => .{ .ty = ty, .size = 0, .alignment = 1 },
        .bool_type => .{ .ty = ty, .size = 1, .alignment = 1 },
        .untyped_int => .{ .ty = ty, .size = 8, .alignment = 8 },
        .untyped_float => .{ .ty = ty, .size = 8, .alignment = 8 },
        .int_type => |im| blk: {
            const b = im.effectiveBits();
            const sz: u64 = switch (b) {
                8 => 1,
                16 => 2,
                32 => 4,
                64 => 8,
                128 => 16,
                else => 8,
            };
            break :blk .{ .ty = ty, .size = sz, .alignment = sz };
        },
        .float_type => |fm| blk: {
            const sz: u64 = if (fm.bits == 32) 4 else 8;
            break :blk .{ .ty = ty, .size = sz, .alignment = sz };
        },
        .slice => .{ .ty = ty, .size = types.active_target.ptr_bytes * 2, .alignment = types.active_target.ptr_align },
        .handle => .{ .ty = ty, .size = 8, .alignment = 4 },
        .arena => .{ .ty = ty, .size = 48, .alignment = 8 },
        .raw_ptr => .{ .ty = ty, .size = types.active_target.ptr_bytes, .alignment = types.active_target.ptr_align },
        .anyopaque_type => .{ .ty = ty, .size = 0, .alignment = 1 },
        .array => |ar| blk: {
            const elem = try computeTypeLayout(allocator, ar.elem, pool, cache);
            const stride = alignUp(elem.size, elem.alignment);
            break :blk .{ .ty = ty, .size = stride * ar.len, .alignment = elem.alignment };
        },
        .optional => |op| blk: {
            const inner = try computeTypeLayout(allocator, op.inner, pool, cache);
            const max_align = @max(@as(u64, 8), inner.alignment);
            const payload_off: u64 = 8;
            const total = alignUp(payload_off + @max(inner.size, 8), max_align);
            break :blk .{
                .ty = ty,
                .size = total,
                .alignment = max_align,
                .tag_offset = 0,
                .payload_offset = payload_off,
            };
        },
        .error_union => |eu| blk: {
            const inner = try computeTypeLayout(allocator, eu.payload, pool, cache);
            const max_align = @max(@as(u64, 8), inner.alignment);
            const payload_off: u64 = 8;
            const total = alignUp(payload_off + @max(inner.size, 8), max_align);
            break :blk .{
                .ty = ty,
                .size = total,
                .alignment = max_align,
                .tag_offset = 0,
                .payload_offset = payload_off,
            };
        },
        .error_set => .{ .ty = ty, .size = 2, .alignment = 2 },
        .struct_type => |st| blk: {
            // Insert placeholder first to break any recursive cycle safely
            try cache.put(ty, .{ .ty = ty, .size = 0, .alignment = 1 });
            if (st.layout_kind == .packed_bits) {
                const backing_ty = st.packed_backing orelse types.u64_ty;
                const bl = try computeTypeLayout(allocator, backing_ty, pool, cache);
                var al = bl.alignment;
                if (st.align_val) |av| {
                    if (av > al) al = av;
                }
                break :blk .{
                    .ty = ty,
                    .size = bl.size,
                    .alignment = al,
                };
            }
            var fields = std.ArrayList(FieldLayout).init(allocator);
            if (st.layout_kind == .extern_union) {
                var max_size: u64 = 0;
                var max_align: u64 = 1;
                for (st.fields) |f| {
                    const fl = try computeTypeLayout(allocator, f.ty, pool, cache);
                    const fa = if (f.align_val) |av| @max(fl.alignment, av) else fl.alignment;
                    if (fa > max_align) max_align = fa;
                    if (fl.size > max_size) max_size = fl.size;
                    try fields.append(.{
                        .name = f.name,
                        .ty = f.ty,
                        .offset = 0,
                        .size = fl.size,
                        .alignment = fa,
                    });
                }
                if (st.align_val) |av| {
                    if (av > max_align) max_align = av;
                }
                const total = alignUp(max_size, max_align);
                break :blk .{
                    .ty = ty,
                    .size = total,
                    .alignment = max_align,
                    .fields = try fields.toOwnedSlice(),
                };
            }
            var cur_off: u64 = 0;
            var max_align: u64 = 1;
            for (st.fields) |f| {
                const fl = try computeTypeLayout(allocator, f.ty, pool, cache);
                const fa = if (f.align_val) |av| @max(fl.alignment, av) else fl.alignment;
                if (fa > max_align) max_align = fa;
                cur_off = alignUp(cur_off, fa);
                try fields.append(.{
                    .name = f.name,
                    .ty = f.ty,
                    .offset = cur_off,
                    .size = fl.size,
                    .alignment = fa,
                });
                cur_off += fl.size;
            }
            if (st.align_val) |av| {
                if (av > max_align) max_align = av;
            }
            const total = alignUp(cur_off, max_align);
            break :blk .{
                .ty = ty,
                .size = total,
                .alignment = max_align,
                .fields = try fields.toOwnedSlice(),
            };
        },
        .enum_type => |en| blk: {
            var max_payload: u64 = 0;
            var max_align: u64 = 8;
            for (en.variants) |v| {
                if (v.payload) |pt| {
                    const pl = try computeTypeLayout(allocator, pt, pool, cache);
                    if (pl.size > max_payload) max_payload = pl.size;
                    if (pl.alignment > max_align) max_align = pl.alignment;
                }
            }
            const payload_off: u64 = 8;
            const total = alignUp(payload_off + @max(max_payload, 8), max_align);
            break :blk .{
                .ty = ty,
                .size = total,
                .alignment = max_align,
                .tag_offset = 0,
                .payload_offset = payload_off,
            };
        },
        .fn_sig => .{ .ty = ty, .size = 8, .alignment = 8 },
        .interface_type, .type_param => .{ .ty = ty, .size = 0, .alignment = 1 },
    };
    try cache.put(ty, layout);
    return layout;
}

const WorkItem = struct {
    decl_name: []const u8,
    type_args: []const types.TypeId,
    mangled: []const u8,
    depth: usize,
};

fn substituteType(
    ty: types.TypeId,
    param_map: *const std.StringHashMap(types.TypeId),
) types.TypeId {
    _ = param_map;
    return ty;
}

fn substituteTypeWithPool(
    ty: types.TypeId,
    pool: *types.TypePool,
    param_map: *const std.StringHashMap(types.TypeId),
) error{OutOfMemory}!types.TypeId {
    const info = pool.get(ty);
    return switch (info) {
        .type_param => |tp| param_map.get(tp.name) orelse ty,
        .slice => |sl| blk: {
            const inner = try substituteTypeWithPool(sl.elem, pool, param_map);
            break :blk if (inner == sl.elem) ty else try pool.internSlice(inner, sl.is_const);
        },
        .array => |ar| blk: {
            const inner = try substituteTypeWithPool(ar.elem, pool, param_map);
            break :blk if (inner == ar.elem) ty else try pool.internArray(inner, ar.len);
        },
        .optional => |op| blk: {
            const inner = try substituteTypeWithPool(op.inner, pool, param_map);
            break :blk if (inner == op.inner) ty else try pool.internOptional(inner);
        },
        .error_union => |eu| blk: {
            const inner = try substituteTypeWithPool(eu.payload, pool, param_map);
            break :blk if (inner == eu.payload) ty else try pool.internErrorUnion(eu.err_set, inner);
        },
        .arena => |ar| blk: {
            const inner = try substituteTypeWithPool(ar.elem, pool, param_map);
            break :blk if (inner == ar.elem) ty else try pool.internArena(inner);
        },
        .handle => |hd| blk: {
            const inner = try substituteTypeWithPool(hd.elem, pool, param_map);
            break :blk if (inner == hd.elem) ty else try pool.internHandle(inner);
        },
        .raw_ptr => |rp| blk: {
            const inner = try substituteTypeWithPool(rp.elem, pool, param_map);
            break :blk if (inner == rp.elem) ty else try pool.internRawPtr(rp.kind, rp.is_const, inner);
        },
        .struct_type => |st| blk: {
            if (st.type_args.len == 0) break :blk ty;
            var changed = false;
            var new_args = try pool.allocator.alloc(types.TypeId, st.type_args.len);
            for (st.type_args, 0..) |ta, idx| {
                const sub_ta = try substituteTypeWithPool(ta, pool, param_map);
                new_args[idx] = sub_ta;
                if (sub_ta != ta) changed = true;
            }
            if (!changed) break :blk ty;
            const inst = try pool.registerStructInstance(st.module_id, st.name, new_args, st.const_args, st.is_linear);
            if (pool.get(inst).struct_type.fields.len == 0 and st.fields.len > 0) {
                var new_fields = try pool.allocator.alloc(types.FieldType, st.fields.len);
                for (st.fields, 0..) |fl, idx| {
                    new_fields[idx] = .{
                        .name = fl.name,
                        .ty = try substituteTypeWithPool(fl.ty, pool, param_map),
                    };
                }
                pool.setStructFields(inst, new_fields);
            }
            break :blk inst;
        },
        .enum_type => |en| blk: {
            if (en.type_args.len == 0) break :blk ty;
            var changed = false;
            var new_args = try pool.allocator.alloc(types.TypeId, en.type_args.len);
            for (en.type_args, 0..) |ta, idx| {
                const sub_ta = try substituteTypeWithPool(ta, pool, param_map);
                new_args[idx] = sub_ta;
                if (sub_ta != ta) changed = true;
            }
            if (!changed) break :blk ty;
            const inst = try pool.registerEnumInstance(en.module_id, en.name, new_args, en.const_args, en.backing_int, &.{});
            if (pool.get(inst).enum_type.variants.len == 0 and en.variants.len > 0) {
                var new_vars = try pool.allocator.alloc(types.VariantType, en.variants.len);
                for (en.variants, 0..) |vr, idx| {
                    new_vars[idx] = .{
                        .name = vr.name,
                        .discr = vr.discr,
                        .payload = if (vr.payload) |p| try substituteTypeWithPool(p, pool, param_map) else null,
                    };
                }
                pool.setEnumVariants(inst, en.backing_int, new_vars);
            }
            break :blk inst;
        },
        else => ty,
    };
}

/// Checks whether a `TypeId` contains any uneliminated `type_param` or `interface_type`.
pub fn containsGenericOrInterface(ty: types.TypeId, pool: *const types.TypePool) bool {
    const info = pool.get(ty);
    return switch (info) {
        .type_param, .interface_type => true,
        .slice => |sl| containsGenericOrInterface(sl.elem, pool),
        .array => |ar| containsGenericOrInterface(ar.elem, pool),
        .optional => |op| containsGenericOrInterface(op.inner, pool),
        .error_union => |eu| containsGenericOrInterface(eu.payload, pool),
        .arena => |ar| containsGenericOrInterface(ar.elem, pool),
        .handle => |hd| containsGenericOrInterface(hd.elem, pool),
        .raw_ptr => |rp| containsGenericOrInterface(rp.elem, pool),
        .struct_type => |st| blk: {
            for (st.type_args) |ta| {
                if (containsGenericOrInterface(ta, pool)) break :blk true;
            }
            break :blk false;
        },
        .enum_type => |en| blk: {
            for (en.type_args) |ta| {
                if (containsGenericOrInterface(ta, pool)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// Post-condition verifier (Spec 07 §2.4): asserts zero `type_param` or `interface_type`
/// remain in any specialized `TirFn` local, parameter, return type, or call node.
pub fn assertZeroGenerics(mono_mod: *const MonoTirModule, pool: *const types.TypePool) MonoError!void {
    for (mono_mod.functions) |f| {
        if (containsGenericOrInterface(f.ret_ty, pool)) return MonoError.UneliminatedGeneric;
        for (f.locals) |loc| {
            if (containsGenericOrInterface(loc.ty, pool)) return MonoError.UneliminatedGeneric;
        }
        for (f.blocks) |bb| {
            if (bb.terminator == .call) {
                for (bb.terminator.call.type_args) |ta| {
                    if (containsGenericOrInterface(ta, pool)) return MonoError.UneliminatedGeneric;
                }
            }
        }
    }
}

/// Reachability-based worklist monomorphizer (Spec 07 §2).
/// Seeds from `main` (or all functions if no `main` exists, e.g. library `--dump-mono`).
pub fn monomorphize(
    allocator: std.mem.Allocator,
    tir_mod: *const tir.TirModule,
    pool: *types.TypePool,
    diags: *diag.DiagList,
) MonoError!MonoTirModule {
    var fn_map = std.StringHashMap(*const tir.TirFn).init(allocator);
    defer fn_map.deinit();
    for (tir_mod.functions) |*f| {
        try fn_map.put(f.name, f);
    }

    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    var worklist = std.ArrayList(WorkItem).init(allocator);
    defer worklist.deinit();

    var out_fns = std.ArrayList(tir.TirFn).init(allocator);
    var layout_cache = std.AutoHashMap(types.TypeId, TypeLayout).init(allocator);
    defer layout_cache.deinit();
    var str_set = std.StringHashMap(void).init(allocator);
    defer str_set.deinit();
    var str_lits = std.ArrayList([]const u8).init(allocator);
    var err_set = std.StringHashMap(u32).init(allocator);
    defer err_set.deinit();
    var err_tags = std.ArrayList([]const u8).init(allocator);
    try err_tags.append("Ok"); // index 0 strictly reserved for Ok!
    try err_set.put("Ok", 0);

    var arena_set = std.AutoHashMap(types.TypeId, void).init(allocator);
    defer arena_set.deinit();
    var arena_specs = std.ArrayList(ArenaSpec).init(allocator);

    var entry_mangled: []const u8 = "";

    if (fn_map.contains("main")) {
        const m = try mangleSymbol(allocator, tir_mod.module_id, "main", &.{}, pool);
        entry_mangled = m;
        try visited.put(m, {});
        try worklist.append(.{ .decl_name = "main", .type_args = &.{}, .mangled = m, .depth = 0 });
    } else {
        for (tir_mod.functions) |f| {
            const m = try mangleSymbol(allocator, tir_mod.module_id, f.name, &.{}, pool);
            if (entry_mangled.len == 0) entry_mangled = m;
            if (!visited.contains(m)) {
                try visited.put(m, {});
                try worklist.append(.{ .decl_name = f.name, .type_args = &.{}, .mangled = m, .depth = 0 });
            }
        }
    }

    while (worklist.items.len > 0) {
        const item = worklist.orderedRemove(0);
        if (item.depth > max_mono_depth) {
            try diags.add(item.decl_name, "E_MONO_DEPTH_EXCEEDED", .{
                .file = tir_mod.source_file,
                .start_line = 1,
                .start_col = 1,
                .end_line = 1,
                .end_col = 1,
            }, "monomorphization recursion depth exceeded limit of 64", &.{}, "");
            return MonoError.DepthExceeded;
        }
        const orig = fn_map.get(item.decl_name) orelse continue;

        // Collect type parameter substitutions (if any)
        var param_map = std.StringHashMap(types.TypeId).init(allocator);
        defer param_map.deinit();
        if (item.type_args.len > 0) {
            var ta_idx: usize = 0;
            for (orig.locals) |loc| {
                const info = pool.get(loc.ty);
                if (info == .type_param) {
                    if (!param_map.contains(info.type_param.name) and ta_idx < item.type_args.len) {
                        try param_map.put(info.type_param.name, item.type_args[ta_idx]);
                        ta_idx += 1;
                    }
                }
            }
        }

        // Specialize locals + compute layouts + discover Arena(T)
        var new_locals = std.ArrayList(tir.LocalDecl).init(allocator);
        for (orig.locals) |loc| {
            const sub_ty = try substituteTypeWithPool(loc.ty, pool, &param_map);
            var nloc = loc;
            nloc.ty = sub_ty;
            try new_locals.append(nloc);
            _ = try computeTypeLayout(allocator, sub_ty, pool, &layout_cache);
            const li = pool.get(sub_ty);
            if (li == .arena and !arena_set.contains(li.arena.elem)) {
                try arena_set.put(li.arena.elem, {});
                var abuf = std.ArrayList(u8).init(allocator);
                try abuf.writer().writeAll("JigArena_");
                try mangleType(abuf.writer(), li.arena.elem, pool);
                try arena_specs.append(.{
                    .elem_ty = li.arena.elem,
                    .mangled_name = try abuf.toOwnedSlice(),
                });
            }
        }

        const new_ret = try substituteTypeWithPool(orig.ret_ty, pool, &param_map);
        _ = try computeTypeLayout(allocator, new_ret, pool, &layout_cache);

        // Clone basic blocks, intern string literals / error tags, rewrite calls & enqueue
        var new_blocks = std.ArrayList(tir.BasicBlock).init(allocator);
        for (orig.blocks) |bb| {
            var new_stmts = std.ArrayList(tir.TirStmt).init(allocator);
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        try scanRvalue(a.src, &str_set, &str_lits, &err_set, &err_tags);
                        var na = a;
                        if (a.src == .fn_addr) {
                            const fname = a.src.fn_addr;
                            if (fn_map.contains(fname)) {
                                const cm = try mangleSymbol(allocator, tir_mod.module_id, fname, &.{}, pool);
                                if (!visited.contains(cm)) {
                                    try visited.put(cm, {});
                                    try worklist.append(.{ .decl_name = fname, .type_args = &.{}, .mangled = cm, .depth = item.depth + 1 });
                                }
                                na.src = .{ .fn_addr = cm };
                            }
                        }
                        try new_stmts.append(.{ .assign = na });
                    },
                    .assert_stmt => |as| {
                        try scanOperand(as.cond, &str_set, &str_lits, &err_set, &err_tags);
                        try new_stmts.append(st);
                    },
                    .ptr_store => |ps| {
                        try scanOperand(ps.ptr, &str_set, &str_lits, &err_set, &err_tags);
                        try scanOperand(ps.val, &str_set, &str_lits, &err_set, &err_tags);
                        try new_stmts.append(st);
                    },
                    .asm_stmt => try new_stmts.append(st),
                }
            }

            var new_term = bb.terminator;
            switch (bb.terminator) {
                .call => |c| {
                    for (c.args) |arg| {
                        try scanOperand(arg, &str_set, &str_lits, &err_set, &err_tags);
                    }
                    if (c.callee_module == null and fn_map.contains(c.callee_name)) {
                        var sub_targs = std.ArrayList(types.TypeId).init(allocator);
                        for (c.type_args) |ta| {
                            try sub_targs.append(try substituteTypeWithPool(ta, pool, &param_map));
                        }
                        const targs_slice = try sub_targs.toOwnedSlice();
                        const callee_mangled = try mangleSymbol(allocator, tir_mod.module_id, c.callee_name, targs_slice, pool);
                        if (!visited.contains(callee_mangled)) {
                            try visited.put(callee_mangled, {});
                            try worklist.append(.{
                                .decl_name = c.callee_name,
                                .type_args = targs_slice,
                                .mangled = callee_mangled,
                                .depth = item.depth + 1,
                            });
                        }
                        var nc = c;
                        nc.callee_name = callee_mangled;
                        nc.type_args = targs_slice;
                        new_term = .{ .call = nc };
                    }
                },
                .ret => |r| {
                    if (r.value) |rv| try scanOperand(rv, &str_set, &str_lits, &err_set, &err_tags);
                },
                .branch => |br| try scanOperand(br.cond, &str_set, &str_lits, &err_set, &err_tags),
                .switch_int => |sw| try scanOperand(sw.discr, &str_set, &str_lits, &err_set, &err_tags),
                else => {},
            }

            try new_blocks.append(.{
                .id = bb.id,
                .stmts = try new_stmts.toOwnedSlice(),
                .terminator = new_term,
            });
        }

        try out_fns.append(.{
            .name = item.mangled,
            .is_pub = orig.is_pub,
            .locals = try new_locals.toOwnedSlice(),
            .param_count = orig.param_count,
            .ret_ty = new_ret,
            .caps = orig.caps,
            .borrows_param = orig.borrows_param,
            .has_unsafe = orig.has_unsafe,
            .entry_bb = orig.entry_bb,
            .blocks = try new_blocks.toOwnedSlice(),
            .loops = orig.loops,
            .span = orig.span,
        });
    }

    var layouts_list = std.ArrayList(TypeLayout).init(allocator);
    var lit = layout_cache.valueIterator();
    while (lit.next()) |lv| {
        try layouts_list.append(lv.*);
    }

    const result: MonoTirModule = .{
        .entry_fn = entry_mangled,
        .functions = try out_fns.toOwnedSlice(),
        .layouts = try layouts_list.toOwnedSlice(),
        .error_tags = try err_tags.toOwnedSlice(),
        .string_literals = try str_lits.toOwnedSlice(),
        .arenas = try arena_specs.toOwnedSlice(),
    };
    try assertZeroGenerics(&result, pool);
    return result;
}

fn scanOperand(
    op: tir.Operand,
    str_set: *std.StringHashMap(void),
    str_lits: *std.ArrayList([]const u8),
    err_set: *std.StringHashMap(u32),
    err_tags: *std.ArrayList([]const u8),
) !void {
    switch (op) {
        .const_str => |s| {
            if (!str_set.contains(s)) {
                try str_set.put(s, {});
                try str_lits.append(s);
            }
        },
        .error_val => |ev| {
            if (!err_set.contains(ev.tag)) {
                const idx: u32 = @intCast(err_tags.items.len);
                try err_set.put(ev.tag, idx);
                try err_tags.append(ev.tag);
            }
        },
        else => {},
    }
}

fn scanRvalue(
    rv: tir.Rvalue,
    str_set: *std.StringHashMap(void),
    str_lits: *std.ArrayList([]const u8),
    err_set: *std.StringHashMap(u32),
    err_tags: *std.ArrayList([]const u8),
) !void {
    switch (rv) {
        .use => |op| try scanOperand(op, str_set, str_lits, err_set, err_tags),
        .unary => |u| try scanOperand(u.operand, str_set, str_lits, err_set, err_tags),
        .binary => |b| {
            try scanOperand(b.left, str_set, str_lits, err_set, err_tags);
            try scanOperand(b.right, str_set, str_lits, err_set, err_tags);
        },
        .cast => |c| try scanOperand(c.operand, str_set, str_lits, err_set, err_tags),
        .bit_builtin => |bb| try scanOperand(bb.operand, str_set, str_lits, err_set, err_tags),
        .addr_of => {},
        .ptr_deref => |pd| try scanOperand(pd.ptr, str_set, str_lits, err_set, err_tags),
        .ptr_arith => |pa| {
            try scanOperand(pa.ptr, str_set, str_lits, err_set, err_tags);
            try scanOperand(pa.offset, str_set, str_lits, err_set, err_tags);
        },
        .ptr_cast => |pc| try scanOperand(pc.val, str_set, str_lits, err_set, err_tags),
        .int_from_ptr => |ip| try scanOperand(ip.val, str_set, str_lits, err_set, err_tags),
        .ptr_from_int => |pi| try scanOperand(pi.val, str_set, str_lits, err_set, err_tags),
        .slice_from_raw_parts => |sf| {
            try scanOperand(sf.ptr, str_set, str_lits, err_set, err_tags);
            try scanOperand(sf.len, str_set, str_lits, err_set, err_tags);
        },
        .slice_ptr => |sp| try scanOperand(sp.slice, str_set, str_lits, err_set, err_tags),
        .bit_cast => |bc| try scanOperand(bc.operand, str_set, str_lits, err_set, err_tags),
        .fn_addr => {},
        .aggregate_struct => |st| {
            for (st.fields) |f| try scanOperand(f, str_set, str_lits, err_set, err_tags);
        },
        .aggregate_array => |ar| {
            for (ar.elems) |el| try scanOperand(el, str_set, str_lits, err_set, err_tags);
        },
        .aggregate_enum => |en| {
            if (en.payload) |p| try scanOperand(p, str_set, str_lits, err_set, err_tags);
        },
        .subslice => |ss| {
            try scanOperand(ss.base, str_set, str_lits, err_set, err_tags);
            try scanOperand(ss.start, str_set, str_lits, err_set, err_tags);
            try scanOperand(ss.end, str_set, str_lits, err_set, err_tags);
        },
        .opt_some => |os| try scanOperand(os.val, str_set, str_lits, err_set, err_tags),
        .opt_is_some => |oi| try scanOperand(oi, str_set, str_lits, err_set, err_tags),
        .opt_unwrap => |ou| try scanOperand(ou.opt, str_set, str_lits, err_set, err_tags),
        .err_ok => |eo| try scanOperand(eo.val, str_set, str_lits, err_set, err_tags),
        .err_is_ok => |ei| try scanOperand(ei, str_set, str_lits, err_set, err_tags),
        .err_unwrap_val => |eu| try scanOperand(eu.union_val, str_set, str_lits, err_set, err_tags),
        .err_unwrap_tag => |et| try scanOperand(et, str_set, str_lits, err_set, err_tags),
        .err_wrap_tag => |ew| try scanOperand(ew.tag_op, str_set, str_lits, err_set, err_tags),
        .enum_tag => |et| try scanOperand(et, str_set, str_lits, err_set, err_tags),
        .enum_payload => |ep| try scanOperand(ep.val, str_set, str_lits, err_set, err_tags),
        .slice_len => {},
    }
}

/// Human-readable dump for `jig build --dump-mono`.
pub fn dumpMono(mono_mod: *const MonoTirModule, pool: *const types.TypePool, writer: anytype) !void {
    try writer.print("=== MonoTirModule ===\nentry_fn: {s}\n", .{mono_mod.entry_fn});
    try writer.print("functions ({d}):\n", .{mono_mod.functions.len});
    for (mono_mod.functions) |f| {
        try writer.print("  fn {s} (params={d}, locals={d}, blocks={d})\n", .{
            f.name,
            f.param_count,
            f.locals.len,
            f.blocks.len,
        });
    }
    try writer.print("layouts ({d}):\n", .{mono_mod.layouts.len});
    for (mono_mod.layouts) |l| {
        var name_buf = std.ArrayList(u8).init(pool.allocator);
        defer name_buf.deinit();
        try mangleType(name_buf.writer(), l.ty, pool);
        try writer.print("  type#{d} ({s}): size={d}, align={d}, fields={d}\n", .{
            l.ty,
            name_buf.items,
            l.size,
            l.alignment,
            l.fields.len,
        });
    }
    try writer.print("error_tags ({d}):\n", .{mono_mod.error_tags.len});
    for (mono_mod.error_tags, 0..) |tag, idx| {
        try writer.print("  [{d}] {s}\n", .{ idx, tag });
    }
    if (mono_mod.arenas.len > 0) {
        try writer.print("arenas ({d}):\n", .{mono_mod.arenas.len});
        for (mono_mod.arenas) |a| {
            try writer.print("  {s} (elem_ty={d})\n", .{ a.mangled_name, a.elem_ty });
        }
    }
}

test "M18 T18.1: symbol mangler produces deterministic ABI-safe _J names" {
    var pool = try types.TypePool.init(std.testing.allocator);
    defer pool.deinit();
    const good_val = try pool.registerStruct("math", "GoodVal", &.{});
    const m = try mangleSymbol(std.testing.allocator, "math", "id", &.{good_val}, &pool);
    defer std.testing.allocator.free(m);
    try std.testing.expectEqualStrings("_J4math2idIN7GoodValE", m);
}

test "M18 T18.2: TypeLayout computes exact C-aligned ABI offsets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try types.TypePool.init(alloc);
    var cache = std.AutoHashMap(types.TypeId, TypeLayout).init(alloc);

    const st_ty = try pool.registerStruct("m", "Pair", &.{});
    pool.setStructFields(st_ty, &.{
        .{ .name = "a", .ty = types.u8_ty },
        .{ .name = "b", .ty = types.i64_ty },
    });
    const st_lay = try computeTypeLayout(alloc, st_ty, &pool, &cache);
    try std.testing.expectEqual(@as(u64, 16), st_lay.size);
    try std.testing.expectEqual(@as(u64, 8), st_lay.alignment);
    try std.testing.expectEqual(@as(u64, 0), st_lay.fields[0].offset);
    try std.testing.expectEqual(@as(u64, 8), st_lay.fields[1].offset);

    const node_ty = try pool.registerStruct("m", "Node", &.{});
    const handle_ty = try pool.internHandle(node_ty);
    const h_lay = try computeTypeLayout(alloc, handle_ty, &pool, &cache);
    try std.testing.expectEqual(@as(u64, 8), h_lay.size);
    try std.testing.expectEqual(@as(u64, 4), h_lay.alignment);

    const slice_ty = try pool.internSlice(types.u8_ty, true);
    const sl_lay = try computeTypeLayout(alloc, slice_ty, &pool, &cache);
    try std.testing.expectEqual(@as(u64, 16), sl_lay.size);
    try std.testing.expectEqual(@as(u64, 8), sl_lay.alignment);
}

test "M18 T18.1: diamond generic deduplication & error_tags index 0 reserved for Ok" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try types.TypePool.init(alloc);
    var diags = diag.DiagList.init(alloc);

    const sp: diag.Span = .{ .file = "diamond.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1 };
    const id_fn = tir.TirFn{
        .name = "id",
        .is_pub = true,
        .locals = &.{.{ .id = 0, .name = "x", .ty = types.i64_ty, .is_mutable = false, .kind = .param, .span = sp }},
        .param_count = 1,
        .ret_ty = types.i64_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{.{
            .id = 0,
            .stmts = &.{},
            .terminator = .{ .ret = .{ .value = .{ .error_val = .{ .tag = "Overflow", .ty = types.i64_ty } }, .span = sp } },
        }},
        .span = sp,
    };
    const left_fn = tir.TirFn{
        .name = "left",
        .is_pub = true,
        .locals = &.{},
        .param_count = 0,
        .ret_ty = types.i64_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{.{
            .id = 0,
            .stmts = &.{},
            .terminator = .{ .call = .{
                .dst = null,
                .callee_name = "id",
                .type_args = &.{types.i64_ty},
                .args = &.{},
                .next_bb = 0,
                .span = sp,
            } },
        }},
        .span = sp,
    };
    const right_fn = tir.TirFn{
        .name = "right",
        .is_pub = true,
        .locals = &.{},
        .param_count = 0,
        .ret_ty = types.i64_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{.{
            .id = 0,
            .stmts = &.{},
            .terminator = .{ .call = .{
                .dst = null,
                .callee_name = "id",
                .type_args = &.{types.i64_ty},
                .args = &.{},
                .next_bb = 0,
                .span = sp,
            } },
        }},
        .span = sp,
    };
    const main_fn = tir.TirFn{
        .name = "main",
        .is_pub = true,
        .locals = &.{},
        .param_count = 0,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{
            .{ .id = 0, .stmts = &.{}, .terminator = .{ .call = .{ .dst = null, .callee_name = "left", .args = &.{}, .next_bb = 1, .span = sp } } },
            .{ .id = 1, .stmts = &.{}, .terminator = .{ .call = .{ .dst = null, .callee_name = "right", .args = &.{}, .next_bb = 2, .span = sp } } },
            .{ .id = 2, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } },
        },
        .span = sp,
    };
    const mod = tir.TirModule{
        .module_id = "demo",
        .source_file = "diamond.jig",
        .functions = &.{ id_fn, left_fn, right_fn, main_fn },
    };
    const mono_mod = try monomorphize(alloc, &mod, &pool, &diags);
    try std.testing.expectEqual(@as(usize, 4), mono_mod.functions.len);
    try std.testing.expectEqualStrings("Ok", mono_mod.error_tags[0]);
    try std.testing.expectEqualStrings("Overflow", mono_mod.error_tags[1]);
}

test "M18 T18.3: Arena specialization discovered and zero generics asserted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try types.TypePool.init(alloc);
    var diags = diag.DiagList.init(alloc);

    const node_ty = try pool.registerStruct("g", "Node", &.{});
    const arena_ty = try pool.internArena(node_ty);
    const sp: diag.Span = .{ .file = "arena.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1 };
    const main_fn = tir.TirFn{
        .name = "main",
        .is_pub = true,
        .locals = &.{.{ .id = 0, .name = "pool", .ty = arena_ty, .is_mutable = true, .kind = .user_var, .span = sp }},
        .param_count = 0,
        .ret_ty = types.void_ty,
        .caps = types.CapSet.pure,
        .blocks = &.{.{ .id = 0, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } }},
        .span = sp,
    };
    const mod = tir.TirModule{
        .module_id = "g",
        .source_file = "arena.jig",
        .functions = &.{main_fn},
    };
    const mono_mod = try monomorphize(alloc, &mod, &pool, &diags);
    try std.testing.expectEqual(@as(usize, 1), mono_mod.arenas.len);
    try std.testing.expect(std.mem.startsWith(u8, mono_mod.arenas[0].mangled_name, "JigArena_N4Node"));
}


const MultiWorkItem = struct {
    module_id: []const u8,
    decl_name: []const u8,
    type_args: []const types.TypeId,
    mangled: []const u8,
    depth: usize,
};

/// Multi-module reachability-based `MonoTirModule` linker (Spec 09 §3.1, T23.3).
/// Traverses the transitive import DAG, deduplicates generic instantiations across
/// diamond dependencies, sorts `error_tags` globally (index 0 strictly `"Ok"`),
/// preserves unmangled `extern fn` C symbols, and verifies zero generic leakage.
pub fn monomorphizeModules(
    allocator: std.mem.Allocator,
    root_mod_id: []const u8,
    units: []const ModuleUnit,
    extern_fns: []const ExternFnSpec,
    pool: *types.TypePool,
    diags: *diag.DiagList,
) MonoError!MonoTirModule {
    var unit_map = std.StringHashMap(*const ModuleUnit).init(allocator);
    defer unit_map.deinit();
    var fn_map = std.StringHashMap(*const tir.TirFn).init(allocator);
    defer fn_map.deinit();

    for (units) |*u| {
        try unit_map.put(u.module_id, u);
        for (u.tir_mod.functions) |*f| {
            const key = try std.fmt.allocPrint(allocator, "{s}::{s}", .{ u.module_id, f.name });
            try fn_map.put(key, f);
        }
    }

    var extern_set = std.StringHashMap(void).init(allocator);
    defer extern_set.deinit();
    for (extern_fns) |ex| {
        try extern_set.put(ex.name, {});
    }

    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    var worklist = std.ArrayList(MultiWorkItem).init(allocator);
    defer worklist.deinit();

    var out_fns = std.ArrayList(tir.TirFn).init(allocator);
    var layout_cache = std.AutoHashMap(types.TypeId, TypeLayout).init(allocator);
    defer layout_cache.deinit();
    var str_set = std.StringHashMap(void).init(allocator);
    defer str_set.deinit();
    var str_lits = std.ArrayList([]const u8).init(allocator);
    var err_set = std.StringHashMap(u32).init(allocator);
    defer err_set.deinit();
    var err_tags = std.ArrayList([]const u8).init(allocator);
    try err_tags.append("Ok");
    try err_set.put("Ok", 0);

    var arena_set = std.AutoHashMap(types.TypeId, void).init(allocator);
    defer arena_set.deinit();
    var arena_specs = std.ArrayList(ArenaSpec).init(allocator);

    var entry_mangled: []const u8 = "";
    const main_key = try std.fmt.allocPrint(allocator, "{s}::main", .{root_mod_id});
    if (fn_map.contains(main_key)) {
        const m = try mangleSymbol(allocator, root_mod_id, "main", &.{}, pool);
        entry_mangled = m;
        try visited.put(m, {});
        try worklist.append(.{ .module_id = root_mod_id, .decl_name = "main", .type_args = &.{}, .mangled = m, .depth = 0 });
    }
    if (unit_map.get(root_mod_id)) |ru| {
        for (ru.tir_mod.functions) |f| {
            if (!f.is_pub and entry_mangled.len > 0) continue;
            var has_tp = (pool.get(f.ret_ty) == .type_param);
            if (!has_tp) {
                for (f.locals) |loc| {
                    if (pool.get(loc.ty) == .type_param) { has_tp = true; break; }
                }
            }
            if (has_tp) continue;
            const m = try mangleSymbol(allocator, root_mod_id, f.name, &.{}, pool);
            if (!visited.contains(m)) {
                try visited.put(m, {});
                try worklist.append(.{ .module_id = root_mod_id, .decl_name = f.name, .type_args = &.{}, .mangled = m, .depth = 0 });
            }
        }
    }

    while (worklist.items.len > 0) {
        const item = worklist.orderedRemove(0);
        if (item.depth > max_mono_depth) {
            const src_file = if (unit_map.get(item.module_id)) |u| u.source_file else "";
            try diags.add(item.decl_name, "E_MONO_DEPTH_EXCEEDED", .{
                .file = src_file,
                .start_line = 1,
                .start_col = 1,
                .end_line = 1,
                .end_col = 1,
            }, "monomorphization recursion depth exceeded limit of 64", &.{}, "");
            return MonoError.DepthExceeded;
        }
        const fn_key = try std.fmt.allocPrint(allocator, "{s}::{s}", .{ item.module_id, item.decl_name });
        const orig = fn_map.get(fn_key) orelse continue;
        const cur_unit = unit_map.get(item.module_id);

        var param_map = std.StringHashMap(types.TypeId).init(allocator);
        defer param_map.deinit();
        if (item.type_args.len > 0) {
            var ta_idx: usize = 0;
            for (orig.locals) |loc| {
                const info = pool.get(loc.ty);
                if (info == .type_param) {
                    if (!param_map.contains(info.type_param.name) and ta_idx < item.type_args.len) {
                        try param_map.put(info.type_param.name, item.type_args[ta_idx]);
                        ta_idx += 1;
                    }
                }
            }
        }

        var new_locals = std.ArrayList(tir.LocalDecl).init(allocator);
        for (orig.locals) |loc| {
            const sub_ty = try substituteTypeWithPool(loc.ty, pool, &param_map);
            var nloc = loc;
            nloc.ty = sub_ty;
            try new_locals.append(nloc);
            _ = try computeTypeLayout(allocator, sub_ty, pool, &layout_cache);
            const li = pool.get(sub_ty);
            if (li == .arena and !arena_set.contains(li.arena.elem)) {
                try arena_set.put(li.arena.elem, {});
                var abuf = std.ArrayList(u8).init(allocator);
                try abuf.writer().writeAll("JigArena_");
                try mangleType(abuf.writer(), li.arena.elem, pool);
                try arena_specs.append(.{
                    .elem_ty = li.arena.elem,
                    .mangled_name = try abuf.toOwnedSlice(),
                });
            }
        }

        const new_ret = try substituteTypeWithPool(orig.ret_ty, pool, &param_map);
        _ = try computeTypeLayout(allocator, new_ret, pool, &layout_cache);

        var new_blocks = std.ArrayList(tir.BasicBlock).init(allocator);
        for (orig.blocks) |bb| {
            var new_stmts = std.ArrayList(tir.TirStmt).init(allocator);
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        try scanRvalue(a.src, &str_set, &str_lits, &err_set, &err_tags);
                        var na = a;
                        if (a.src == .fn_addr) {
                            const fname = a.src.fn_addr;
                            const lk = try std.fmt.allocPrint(allocator, "{s}::{s}", .{ item.module_id, fname });
                            if (fn_map.contains(lk)) {
                                const cm = try mangleSymbol(allocator, item.module_id, fname, &.{}, pool);
                                if (!visited.contains(cm)) {
                                    try visited.put(cm, {});
                                    try worklist.append(.{ .module_id = item.module_id, .decl_name = fname, .type_args = &.{}, .mangled = cm, .depth = item.depth + 1 });
                                }
                                na.src = .{ .fn_addr = cm };
                            }
                        }
                        try new_stmts.append(.{ .assign = na });
                    },
                    .assert_stmt => |as| {
                        try scanOperand(as.cond, &str_set, &str_lits, &err_set, &err_tags);
                        try new_stmts.append(st);
                    },
                    .ptr_store => |ps| {
                        try scanOperand(ps.ptr, &str_set, &str_lits, &err_set, &err_tags);
                        try scanOperand(ps.val, &str_set, &str_lits, &err_set, &err_tags);
                        try new_stmts.append(st);
                    },
                    .asm_stmt => try new_stmts.append(st),
                }
            }

            var new_term = bb.terminator;
            switch (bb.terminator) {
                .call => |c| {
                    for (c.args) |arg| {
                        try scanOperand(arg, &str_set, &str_lits, &err_set, &err_tags);
                    }
                    // Preserve extern fn C symbols unmangled.
                    if (c.callee_module == null and extern_set.contains(c.callee_name)) {
                        new_term = .{ .call = c };
                    } else {
                        var target_mod_id: []const u8 = item.module_id;
                        var resolved_decl_name: []const u8 = c.callee_name;
                        var resolved_alias: ?[]const u8 = c.callee_module;
                        if (resolved_alias == null) {
                            if (std.mem.indexOfScalar(u8, c.callee_name, '.')) |dot| {
                                const maybe_alias = c.callee_name[0..dot];
                                if (cur_unit) |cu| {
                                    for (cu.import_aliases) |ia| {
                                        if (std.mem.eql(u8, ia.alias, maybe_alias)) {
                                            resolved_alias = maybe_alias;
                                            resolved_decl_name = c.callee_name[dot + 1 ..];
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                        if (resolved_alias) |alias| {
                            if (cur_unit) |cu| {
                                for (cu.import_aliases) |ia| {
                                    if (std.mem.eql(u8, ia.alias, alias)) {
                                        target_mod_id = ia.target_module_id;
                                        break;
                                    }
                                }
                            }
                        }
                        const tkey = try std.fmt.allocPrint(allocator, "{s}::{s}", .{ target_mod_id, resolved_decl_name });
                        if (fn_map.contains(tkey)) {
                            var sub_targs = std.ArrayList(types.TypeId).init(allocator);
                            for (c.type_args) |ta| {
                                try sub_targs.append(try substituteTypeWithPool(ta, pool, &param_map));
                            }
                            const targs_slice = try sub_targs.toOwnedSlice();
                            const callee_mangled = try mangleSymbol(allocator, target_mod_id, resolved_decl_name, targs_slice, pool);
                            if (!visited.contains(callee_mangled)) {
                                try visited.put(callee_mangled, {});
                                try worklist.append(.{
                                    .module_id = target_mod_id,
                                    .decl_name = resolved_decl_name,
                                    .type_args = targs_slice,
                                    .mangled = callee_mangled,
                                    .depth = item.depth + 1,
                                });
                            }
                            var nc = c;
                            nc.callee_module = null;
                            nc.callee_name = callee_mangled;
                            nc.type_args = targs_slice;
                            new_term = .{ .call = nc };
                        }
                    }
                },
                .ret => |r| {
                    if (r.value) |rv| try scanOperand(rv, &str_set, &str_lits, &err_set, &err_tags);
                },
                .branch => |br| try scanOperand(br.cond, &str_set, &str_lits, &err_set, &err_tags),
                .switch_int => |sw| try scanOperand(sw.discr, &str_set, &str_lits, &err_set, &err_tags),
                else => {},
            }

            try new_blocks.append(.{
                .id = bb.id,
                .stmts = try new_stmts.toOwnedSlice(),
                .terminator = new_term,
            });
        }

        try out_fns.append(.{
            .name = item.mangled,
            .is_pub = orig.is_pub,
            .locals = try new_locals.toOwnedSlice(),
            .param_count = orig.param_count,
            .ret_ty = new_ret,
            .caps = orig.caps,
            .borrows_param = orig.borrows_param,
            .has_unsafe = orig.has_unsafe,
            .entry_bb = orig.entry_bb,
            .blocks = try new_blocks.toOwnedSlice(),
            .loops = orig.loops,
            .span = orig.span,
        });
    }

    // Sort error_tags[1..] deterministically while keeping index 0 strictly "Ok".
    if (err_tags.items.len > 2) {
        std.sort.pdq([]const u8, err_tags.items[1..], {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
    }

    var layouts_list = std.ArrayList(TypeLayout).init(allocator);
    var lit = layout_cache.valueIterator();
    while (lit.next()) |lv| {
        try layouts_list.append(lv.*);
    }

    const result: MonoTirModule = .{
        .entry_fn = entry_mangled,
        .functions = try out_fns.toOwnedSlice(),
        .layouts = try layouts_list.toOwnedSlice(),
        .error_tags = try err_tags.toOwnedSlice(),
        .string_literals = try str_lits.toOwnedSlice(),
        .arenas = try arena_specs.toOwnedSlice(),
        .extern_fns = extern_fns,
    };
    try assertZeroGenerics(&result, pool);
    return result;
}

test "T23.3: monomorphizeModules deduplicates diamond generics and sorts error_tags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pool = try types.TypePool.init(alloc);
    var diags = diag.DiagList.init(alloc);
    const sp: diag.Span = .{ .file = "diamond.jig", .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1 };

    const tp_t = try pool.registerTypeParam("id", "T", types.invalid);

    const id_fn = tir.TirFn{
        .name = "id",
        .is_pub = true,
        .locals = &.{.{ .id = 0, .name = "x", .ty = tp_t, .is_mutable = false, .kind = .param, .span = sp }},
        .param_count = 1,
        .ret_ty = tp_t,
        .caps = types.CapSet.pure,
        .blocks = &.{.{
            .id = 0,
            .stmts = &.{},
            .terminator = .{ .ret = .{ .value = .{ .copy = .{ .local = 0 } }, .span = sp } },
        }},
        .span = sp,
    };
    const mod_d = tir.TirModule{ .module_id = "d", .source_file = "d.jig", .functions = &.{id_fn} };

    const call_id_b = tir.BasicBlock{
        .id = 0,
        .stmts = &.{},
        .terminator = .{ .call = .{
            .dst = null,
            .callee_module = "d",
            .callee_name = "id",
            .type_args = &.{types.i64_ty},
            .args = &.{.{ .error_val = .{ .tag = "ZetaErr", .ty = types.i64_ty } }},
            .next_bb = 1,
            .span = sp,
        } },
    };
    const ret_bb = tir.BasicBlock{ .id = 1, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } };
    const mod_b = tir.TirModule{
        .module_id = "b",
        .source_file = "b.jig",
        .functions = &.{.{ .name = "fb", .is_pub = true, .locals = &.{}, .param_count = 0, .ret_ty = types.void_ty, .caps = types.CapSet.pure, .blocks = &.{ call_id_b, ret_bb }, .span = sp }},
    };

    const call_id_c = tir.BasicBlock{
        .id = 0,
        .stmts = &.{},
        .terminator = .{ .call = .{
            .dst = null,
            .callee_module = "d",
            .callee_name = "id",
            .type_args = &.{types.i64_ty},
            .args = &.{.{ .error_val = .{ .tag = "AlphaErr", .ty = types.i64_ty } }},
            .next_bb = 1,
            .span = sp,
        } },
    };
    const mod_c = tir.TirModule{
        .module_id = "c",
        .source_file = "c.jig",
        .functions = &.{.{ .name = "fc", .is_pub = true, .locals = &.{}, .param_count = 0, .ret_ty = types.void_ty, .caps = types.CapSet.pure, .blocks = &.{ call_id_c, ret_bb }, .span = sp }},
    };

    const main_bb0 = tir.BasicBlock{
        .id = 0,
        .stmts = &.{},
        .terminator = .{ .call = .{ .dst = null, .callee_module = "b", .callee_name = "fb", .args = &.{}, .next_bb = 1, .span = sp } },
    };
    const main_bb1 = tir.BasicBlock{
        .id = 1,
        .stmts = &.{},
        .terminator = .{ .call = .{ .dst = null, .callee_module = "c", .callee_name = "fc", .args = &.{}, .next_bb = 2, .span = sp } },
    };
    const main_bb2 = tir.BasicBlock{ .id = 2, .stmts = &.{}, .terminator = .{ .ret = .{ .value = null, .span = sp } } };
    const mod_a = tir.TirModule{
        .module_id = "a",
        .source_file = "a.jig",
        .functions = &.{.{ .name = "main", .is_pub = true, .locals = &.{}, .param_count = 0, .ret_ty = types.void_ty, .caps = types.CapSet.pure, .blocks = &.{ main_bb0, main_bb1, main_bb2 }, .span = sp }},
    };

    const units = [_]ModuleUnit{
        .{ .module_id = "a", .source_file = "a.jig", .tir_mod = &mod_a, .import_aliases = &.{ .{ .alias = "b", .target_module_id = "b" }, .{ .alias = "c", .target_module_id = "c" } } },
        .{ .module_id = "b", .source_file = "b.jig", .tir_mod = &mod_b, .import_aliases = &.{.{ .alias = "d", .target_module_id = "d" }} },
        .{ .module_id = "c", .source_file = "c.jig", .tir_mod = &mod_c, .import_aliases = &.{.{ .alias = "d", .target_module_id = "d" }} },
        .{ .module_id = "d", .source_file = "d.jig", .tir_mod = &mod_d },
    };

    const mm = try monomorphizeModules(alloc, "a", &units, &.{}, &pool, &diags);
    // Exact 4 functions: main, fb, fc, and DEDUPLICATED d::id<i64> (NOT duplicated!)
    try std.testing.expectEqual(@as(usize, 4), mm.functions.len);
    // Sorted global error_tags with index 0 == "Ok"
    try std.testing.expectEqualStrings("Ok", mm.error_tags[0]);
    try std.testing.expectEqualStrings("AlphaErr", mm.error_tags[1]);
    try std.testing.expectEqualStrings("ZetaErr", mm.error_tags[2]);
}
