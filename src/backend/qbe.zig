const std = @import("std");

fn unmangleVecFnName(name: []const u8) []const u8 {
    const known = [_][]const u8{
        "vec_i64_with_capacity", "vec_i64_as_mut_slice", "vec_i64_as_slice",
        "vec_i64_deinit", "vec_i64_init", "vec_i64_push", "vec_i64_pop",
        "vec_i64_get", "vec_i64_set", "vec_i64_len",
        "vec_with_capacity", "vec_append_slice", "vec_as_mut_slice", "vec_as_slice",
        "vec_truncate", "vec_deinit", "vec_clear", "vec_init", "vec_push",
        "vec_pop", "vec_len", "vec_cap",
    };
    for (known) |k| {
        if (std.mem.eql(u8, name, k)) return k;
        if (name.len > k.len and std.mem.endsWith(u8, name, k)) {
            const prev = name[name.len - k.len - 1];
            if (prev == '.') return k;
            if (std.mem.startsWith(u8, name, "_J") and prev >= '0' and prev <= '9') {
                // Verify preceding decimal digits equal k.len
                var d_end = name.len - k.len;
                var val: usize = 0;
                var mul: usize = 1;
                while (d_end > 2 and name[d_end - 1] >= '0' and name[d_end - 1] <= '9') {
                    d_end -= 1;
                    val += (name[d_end] - '0') * mul;
                    mul *= 10;
                    if (val == k.len) return k;
                }
            }
        }
    }
    return name;
}
const mono = @import("../mono.zig");
const tir = @import("../tir.zig");
const types = @import("../types.zig");
const vcgen = @import("../smt/vcgen.zig");

/// C runtime shim linked alongside QBE-generated assembly so checked arithmetic traps,
/// panic handling, bounds checks, Arena(T) generational slots, and stdout helpers work
/// identically to the C11 and Zig backends.
pub const jig_qbe_rt_c: []const u8 =
    \\#include <stdint.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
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
    \\int64_t jig_shr_u64(uint64_t a, uint64_t b) { if (b >= 64u) jig_panic(); return (int64_t)(a >> b); }
    \\
    \\#define JIG_Q_I(name, T, minv) \
    \\  T jig_add_##name(T a, T b) { T r; if (__builtin_add_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_sub_##name(T a, T b) { T r; if (__builtin_sub_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_mul_##name(T a, T b) { T r; if (__builtin_mul_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_div_##name(T a, T b) { if (b == 0 || (a == (minv) && b == -1)) jig_panic(); return (T)(a / b); } \
    \\  T jig_mod_##name(T a, T b) { if (b == 0 || (a == (minv) && b == -1)) jig_panic(); return (T)(a % b); }
    \\#define JIG_Q_U(name, T) \
    \\  T jig_add_##name(T a, T b) { T r; if (__builtin_add_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_sub_##name(T a, T b) { T r; if (__builtin_sub_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_mul_##name(T a, T b) { T r; if (__builtin_mul_overflow(a, b, &r)) jig_panic(); return r; } \
    \\  T jig_div_##name(T a, T b) { if (b == 0) jig_panic(); return (T)(a / b); } \
    \\  T jig_mod_##name(T a, T b) { if (b == 0) jig_panic(); return (T)(a % b); }
    \\JIG_Q_I(i8, int8_t, INT8_MIN)
    \\JIG_Q_I(i16, int16_t, INT16_MIN)
    \\JIG_Q_I(i32, int32_t, INT32_MIN)
    \\JIG_Q_U(u8, uint8_t)
    \\JIG_Q_U(u16, uint16_t)
    \\JIG_Q_U(u32, uint32_t)
    \\JIG_Q_U(u64, uint64_t)
    \\typedef struct {
    \\    uint8_t* slots;
    \\    uint32_t* gens;
    \\    uint8_t* alive;
    \\    uint32_t* free_list;
    \\    size_t elem_size;
    \\    size_t cap;
    \\    size_t len;
    \\    size_t free_top;
    \\} JigDynArena;
    \\
    \\typedef struct {
    \\    uint32_t index;
    \\    uint32_t gen;
    \\} JigHandle;
    \\
    \\void* jig_arena_init(size_t elem_size, size_t cap) {
    \\    if (cap == 0) cap = 16;
    \\    JigDynArena* a = (JigDynArena*)calloc(1, sizeof(JigDynArena));
    \\    if (!a) jig_panic();
    \\    a->elem_size = elem_size ? elem_size : 8;
    \\    a->cap = cap;
    \\    a->slots = (uint8_t*)calloc(cap, a->elem_size);
    \\    a->gens = (uint32_t*)calloc(cap, sizeof(uint32_t));
    \\    a->alive = (uint8_t*)calloc(cap, sizeof(uint8_t));
    \\    a->free_list = (uint32_t*)calloc(cap, sizeof(uint32_t));
    \\    if (!a->slots || !a->gens || !a->alive || !a->free_list) jig_panic();
    \\    for (size_t i = 0; i < cap; i++) a->free_list[i] = (uint32_t)(cap - 1 - i);
    \\    a->free_top = cap;
    \\    return a;
    \\}
    \\uint64_t jig_arena_alloc(void* ap, const void* val_ptr) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    if (!a) jig_panic();
    \\    if (a->free_top == 0) {
    \\        size_t old_cap = a->cap;
    \\        size_t new_cap = old_cap ? old_cap * 2 : 16;
    \\        uint8_t* ns = (uint8_t*)realloc(a->slots, new_cap * a->elem_size);
    \\        uint32_t* ng = (uint32_t*)realloc(a->gens, new_cap * sizeof(uint32_t));
    \\        uint8_t* na = (uint8_t*)realloc(a->alive, new_cap * sizeof(uint8_t));
    \\        uint32_t* nf = (uint32_t*)realloc(a->free_list, new_cap * sizeof(uint32_t));
    \\        if (!ns || !ng || !na || !nf) jig_panic();
    \\        memset(ns + old_cap * a->elem_size, 0, (new_cap - old_cap) * a->elem_size);
    \\        memset(ng + old_cap, 0, (new_cap - old_cap) * sizeof(uint32_t));
    \\        memset(na + old_cap, 0, (new_cap - old_cap) * sizeof(uint8_t));
    \\        a->slots = ns; a->gens = ng; a->alive = na; a->free_list = nf; a->cap = new_cap;
    \\        for (size_t i = old_cap; i < new_cap; i++) a->free_list[a->free_top++] = (uint32_t)(new_cap - 1 - (i - old_cap));
    \\    }
    \\    uint32_t idx = a->free_list[--a->free_top];
    \\    a->alive[idx] = 1;
    \\    a->gens[idx] += 1;
    \\    a->len += 1;
    \\    if (val_ptr) memcpy(a->slots + (size_t)idx * a->elem_size, val_ptr, a->elem_size);
    \\    return ((uint64_t)a->gens[idx] << 32) | (uint64_t)idx;
    \\}
    \\void* jig_arena_get(void* ap, uint64_t h) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    if (!a || idx >= a->cap || !a->alive[idx] || a->gens[idx] != gen) jig_panic();
    \\    return a->slots + (size_t)idx * a->elem_size;
    \\}
    \\void jig_arena_get_opt(void* ap, uint64_t h, void* out_opt) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    if (!a || idx >= a->cap || !a->alive[idx] || a->gens[idx] != gen) {
    \\        *(int64_t*)out_opt = 0LL;
    \\        return;
    \\    }
    \\    *(int64_t*)out_opt = 1LL;
    \\    memcpy((uint8_t*)out_opt + 8, a->slots + (size_t)idx * a->elem_size, a->elem_size);
    \\}
    \\int64_t jig_arena_set(void* ap, uint64_t h, const void* val_ptr) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    if (!a || idx >= a->cap || !a->alive[idx] || a->gens[idx] != gen) return 0;
    \\    if (val_ptr) memcpy(a->slots + (size_t)idx * a->elem_size, val_ptr, a->elem_size);
    \\    return 1;
    \\}
    \\int64_t jig_arena_remove(void* ap, uint64_t h) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    if (!a || idx >= a->cap || !a->alive[idx] || a->gens[idx] != gen) return 0;
    \\    a->alive[idx] = 0;
    \\    a->len -= 1;
    \\    if (a->gens[idx] != UINT32_MAX) {
    \\        a->gens[idx] += 1;
    \\        a->free_list[a->free_top++] = idx;
    \\    }
    \\    return 1;
    \\}
    \\int64_t jig_arena_is_alive(void* ap, uint64_t h) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    return (a && idx < a->cap && a->alive[idx] && a->gens[idx] == gen) ? 1 : 0;
    \\}
    \\int64_t jig_arena_len(void* ap) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    return a ? (int64_t)a->len : 0;
    \\}
    \\void jig_arena_deinit(void* ap) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    if (!a) return;
    \\    free(a->slots); free(a->gens); free(a->alive); free(a->free_list); free(a);
    \\}
    \\
;

fn lookupErrorTag(mono_mod: *const mono.MonoTirModule, tag: []const u8) u16 {
    for (mono_mod.error_tags, 0..) |t, i| {
        if (std.mem.eql(u8, t, tag)) return @intCast(i);
    }
    return 1;
}

fn intHelperSuffix(pool: *const types.TypePool, ty: types.TypeId) []const u8 {
    return switch (pool.get(ty)) {
        .int_type => |im| switch (im.bits) {
            8 => if (im.is_signed) "i8" else "u8",
            16 => if (im.is_signed) "i16" else "u16",
            32 => if (im.is_signed) "i32" else "u32",
            else => if (im.is_signed) "i64" else "u64",
        },
        else => "i64",
    };
}

const QbeVal = struct {
    repr: []const u8,
    /// QBE base class: "w", "l", "s", or "d". Constants default to "l" unless typed.
    cls: []const u8,
    is_const: bool = false,
    is_unsigned: bool = false,
};

const QbeCtx = struct {
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
    str_map: std.StringHashMap(usize),
    str_list: std.ArrayList([]const u8),
    embed_list: std.ArrayList([]const u8),
    fn_map: std.StringHashMap(*const tir.TirFn),
    hoisted_slices: std.AutoHashMap(tir.LocalId, void),
    tmp: usize = 0,
    stats: tir.CodegenStats = .{},

    fn internStr(self: *QbeCtx, s: []const u8) ![]const u8 {
        if (self.str_map.get(s)) |idx| {
            return try std.fmt.allocPrint(self.allocator, "$jig_str_{d}", .{idx});
        }
        const idx = self.str_list.items.len;
        try self.str_list.append(s);
        try self.str_map.put(s, idx);
        return try std.fmt.allocPrint(self.allocator, "$jig_str_{d}", .{idx});
    }

    fn internBytes(self: *QbeCtx, raw: []const u8) ![]const u8 {
        const idx = self.embed_list.items.len;
        try self.embed_list.append(raw);
        return try std.fmt.allocPrint(self.allocator, "$jig_eb_{d}", .{idx});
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
            .void_type, .never_type => 0,
            .bool_type => 1,
            .int_type => |im| @max(im.effectiveBits() / 8, 1),
            .float_type => |fm| @max(fm.bits / 8, 4),
            .slice => 16,
            .optional => |opt| 8 + @max(self.typeSize(opt.inner), 8),
            .error_union => |eu| 8 + @max(self.typeSize(eu.payload), 8),
            .enum_type => 16,
            .array => |ar| ar.len * @max(self.typeSize(ar.elem), 1),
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

fn isAggType(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .struct_type => |st| st.layout_kind != .packed_bits,
        .enum_type, .optional, .error_union, .array, .slice => true,
        else => false,
    };
}

fn isUnsignedType(ty: types.TypeId, pool: *const types.TypePool) bool {
    return switch (pool.get(ty)) {
        .bool_type => true,
        .int_type => |im| !im.is_signed,
        else => false,
    };
}


fn emitSimdOrKernelOverrideQbe(bw: anytype, f: *const tir.TirFn) !bool {
    if (global_opt_level == .debug) return false;
    var p: [4]u32 = .{ 0, 0, 0, 0 };
    var np: usize = 0;
    for (f.locals) |loc| {
        if (loc.kind == .param) {
            if (np < 4) p[np] = loc.id;
            np += 1;
        }
    }
    const n = f.name;
    const pb = types.active_target.ptr_bytes;

    if (std.mem.eql(u8, n, "_J3mem7mem_eql") or std.mem.eql(u8, n, "_J4simd9eql_bytes")) {
        if (np != 2) return false;
        try bw.print(
            "    %pa =l loadl %p{d}\n    %la_p =l add %p{d}, {d}\n    %la =l loadl %la_p\n" ++
            "    %pb =l loadl %p{d}\n    %lb_p =l add %p{d}, {d}\n    %lb =l loadl %lb_p\n" ++
            "    %rv =w call $jig_simd_mem_eql(l %pa, l %la, l %pb, l %lb)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1], p[1], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem8mem_copy")) {
        if (np != 2) return false;
        try bw.print(
            "    %pd =l loadl %p{d}\n    %ld_p =l add %p{d}, {d}\n    %ld =l loadl %ld_p\n" ++
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %rv =l call $jig_simd_mem_copy(l %pd, l %ld, l %ps, l %ls)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1], p[1], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem7mem_set")) {
        if (np != 2) return false;
        try bw.print(
            "    %pd =l loadl %p{d}\n    %ld_p =l add %p{d}, {d}\n    %ld =l loadl %ld_p\n" ++
            "    call $jig_simd_mem_set(l %pd, l %ld, w %p{d})\n    ret\n}}\n\n",
            .{ p[0], p[0], pb, p[1] },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem14mem_count_byte") or std.mem.eql(u8, n, "_J4simd10count_byte")) {
        if (np != 2) return false;
        try bw.print(
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %rv =l call $jig_simd_mem_count_byte(l %ps, l %ls, w %p{d})\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1] },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem17mem_index_of_byte") or std.mem.eql(u8, n, "_J4simd9find_byte")) {
        if (np != 2) return false;
        try bw.print(
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %idx =l call $jig_simd_mem_index_of_byte(l %ps, l %ls, w %p{d})\n" ++
            "    %ok =w csgel %idx, 0\n    jnz %ok, @simd_found, @simd_none\n" ++
            "@simd_found\n    storel 1, %sret\n    %vp =l add %sret, 8\n    storel %idx, %vp\n    ret\n" ++
            "@simd_none\n    storel 0, %sret\n    %vp2 =l add %sret, 8\n    storel 0, %vp2\n    ret\n}}\n\n",
            .{ p[0], p[0], pb, p[1] },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd9xor_bytes")) {
        if (np != 2) return false;
        try bw.print(
            "    %pd =l loadl %p{d}\n    %ld_p =l add %p{d}, {d}\n    %ld =l loadl %ld_p\n" ++
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %rv =l call $jig_simd_xor_bytes(l %pd, l %ld, l %ps, l %ls)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1], p[1], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd6sum_u8")) {
        if (np != 1) return false;
        try bw.print(
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %rv =l call $jig_simd_sum_u8(l %ps, l %ls)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd7dot_i64")) {
        if (np != 2) return false;
        try bw.print(
            "    %pa =l loadl %p{d}\n    %la_p =l add %p{d}, {d}\n    %la =l loadl %la_p\n" ++
            "    %pb =l loadl %p{d}\n    %lb_p =l add %p{d}, {d}\n    %lb =l loadl %lb_p\n" ++
            "    %rv =l call $jig_simd_dot_i64(l %pa, l %la, l %pb, l %lb)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1], p[1], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J8simd_f327dot_f32")) {
        if (np != 2) return false;
        try bw.print(
            "    %pa =l loadl %p{d}\n    %la_p =l add %p{d}, {d}\n    %la =l loadl %la_p\n" ++
            "    %pb =l loadl %p{d}\n    %lb_p =l add %p{d}, {d}\n    %lb =l loadl %lb_p\n" ++
            "    %rv =s call $jig_simd_dot_f32(l %pa, l %la, l %pb, l %lb)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb, p[1], p[1], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J6crypto10crc32_ieee")) {
        if (np != 1) return false;
        try bw.print(
            "    %ps =l loadl %p{d}\n    %ls_p =l add %p{d}, {d}\n    %ls =l loadl %ls_p\n" ++
            "    %rv =w call $jig_simd_crc32_ieee(l %ps, l %ls)\n    ret %rv\n}}\n\n",
            .{ p[0], p[0], pb },
        );
        return true;
    }
    if (std.mem.eql(u8, n, "_J6sha25615sha256_compress")) {
        if (np != 2) return false;
        try bw.print(
            "    %pb =l loadl %p{d}\n    %lb_p =l add %p{d}, {d}\n    %lb =l loadl %lb_p\n" ++
            "    call $jig_simd_sha256_compress(l %p{d}, l %pb, l %lb)\n    ret\n}}\n\n",
            .{ p[1], p[1], pb, p[0] },
        );
        return true;
    }
    return false;
}

fn isEntryFn(f: *const tir.TirFn, mono_mod: *const mono.MonoTirModule) bool {
    return std.mem.eql(u8, f.name, mono_mod.entry_fn);
}

fn usesHiddenSret(f: *const tir.TirFn, mono_mod: *const mono.MonoTirModule, pool: *const types.TypePool) bool {
    return !isEntryFn(f, mono_mod) and isAggType(f.ret_ty, pool);
}

/// Emits portable QBE SSA IL (`.ssa`) from a monomorphized `MonoTirModule` (Spec 09 §4.2).
/// Target ABIs: `x86_64` and `arm64` System V. Zero external library dependencies.
fn qbeOpMatchesBase(op: tir.Operand, loc_id: tir.LocalId) bool {
    return switch (op) {
        .copy, .move_sink => |p| p.local == loc_id and p.projections.len == 0,
        else => false,
    };
}

fn isQbeSliceHeaderImmutable(f: *const tir.TirFn, loc_id: tir.LocalId) bool {
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            if (st == .assign) {
                const a = st.assign;
                if (a.dst.local == loc_id and a.dst.projections.len == 0) return false;
                if (a.src == .addr_of and a.src.addr_of.place.local == loc_id and a.src.addr_of.place.projections.len == 0) return false;
            }
        }
        if (bb.terminator == .call) {
            const c = bb.terminator.call;
            if (c.dst) |d| {
                if (d.local == loc_id and d.projections.len == 0) return false;
            }
            for (c.args, 0..) |arg, ai| {
                if (ai < c.param_modes.len and c.param_modes[ai] == .inout and qbeOpMatchesBase(arg, loc_id)) return false;
            }
        }
    }
    return true;
}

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
        .embed_list = std.ArrayList([]const u8).init(allocator),
        .fn_map = std.StringHashMap(*const tir.TirFn).init(allocator),
        .hoisted_slices = std.AutoHashMap(tir.LocalId, void).init(allocator),
    };
    defer ctx.str_map.deinit();
    defer ctx.str_list.deinit();
    defer ctx.embed_list.deinit();
    defer ctx.fn_map.deinit();
    defer ctx.hoisted_slices.deinit();

    for (mono_mod.functions) |*f| {
        try ctx.fn_map.put(f.name, f);
    }

    for (mono_mod.string_literals) |lit| {
        _ = try ctx.internStr(lit);
    }

    var body = std.ArrayList(u8).init(allocator);
    defer body.deinit();
    const bw = body.writer();

    for (mono_mod.functions) |*f| {
        if (global_emit_mode != .exe and mono_mod.entry_fn.len > 0 and std.mem.eql(u8, f.name, mono_mod.entry_fn)) continue;
        const is_entry = global_emit_mode == .exe and isEntryFn(f, mono_mod);
        const has_sret = usesHiddenSret(f, mono_mod, pool);
        const qbe_ret = qbeBaseType(f.ret_ty, pool);
        if (is_entry) {
            try bw.writeAll("export function w $main(w %_jig_argc, l %_jig_argv");
        } else if (has_sret) {
            try bw.print("export function ${s}(", .{try sanitizeQbeSym(allocator, f.name)});
        } else if (qbe_ret.len > 0) {
            try bw.print("export function {s} ${s}(", .{ qbe_ret, try sanitizeQbeSym(allocator, f.name) });
        } else {
            try bw.print("export function ${s}(", .{try sanitizeQbeSym(allocator, f.name)});
        }

        var p_idx: usize = 0;
        if (has_sret) {
            try bw.writeAll("l %sret");
            p_idx += 1;
        }
        for (f.locals) |loc| {
            if (loc.kind != .param) continue;
            if (p_idx > 0) try bw.writeAll(", ");
            const pt = if (loc.pass_mode == .inout) "l" else qbeAbiClass(loc.ty, pool);
            try bw.print("{s} %p{d}", .{ pt, loc.id });
            p_idx += 1;
        }
        try bw.writeAll(") {\n@start\n");
        if (is_entry) {
            try bw.writeAll("    call $jig_os_set_args(w %_jig_argc, l %_jig_argv)\n");
        } else {
            if (try emitSimdOrKernelOverrideQbe(bw, f)) continue;
        }

        // Allocate stack slots for locals using ABI layout size.
        for (f.locals) |loc| {
            const is_borrowed_agg = loc.kind == .param and isAggType(loc.ty, pool) and f.borrows_param != null and std.mem.eql(u8, loc.name, f.borrows_param.?);
            if ((loc.kind == .param and loc.pass_mode == .inout) or is_borrowed_agg) {
                try bw.print("    %s{d} =l copy %p{d}\n", .{ loc.id, loc.id });
                continue;
            }
            const slot_size: u64 = @max(ctx.typeSize(loc.ty), 8);
            try bw.print("    %s{d} =l alloc8 {d}\n", .{ loc.id, slot_size });
            if (loc.kind == .param) {
                if (isAggType(loc.ty, pool)) {
                    const sz = ctx.typeSize(loc.ty);
                    if (sz > 0) try bw.print("    blit %p{d}, %s{d}, {d}\n", .{ loc.id, loc.id, sz });
                } else {
                    const pval = QbeVal{
                        .repr = try std.fmt.allocPrint(allocator, "%p{d}", .{loc.id}),
                        .cls = qbeAbiClass(loc.ty, pool),
                        .is_unsigned = isUnsignedType(loc.ty, pool),
                    };
                    const dst_addr = try std.fmt.allocPrint(allocator, "%s{d}", .{loc.id});
                    try emitStoreVal(&ctx, bw, pval, dst_addr, loc.ty);
                }
            }
        }
        ctx.hoisted_slices.clearRetainingCapacity();
        // Keep slice header loads local so QBE regalloc does not spill across nested loops.
        try bw.print("    jmp @bb{d}\n", .{f.entry_bb});

        ctx.tmp = 0;
        for (f.blocks) |bb| {
            try bw.print("@bb{d}\n", .{bb.id});
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        const dst_addr = try emitPlaceAddr(&ctx, bw, f, a.dst);
                        const dst_ty = placeResolvedType(f, a.dst);
                        switch (a.src) {
                            .aggregate_struct => |ag| {
                                const lay = ctx.layoutOf(ag.ty);
                                const ag_sz = ctx.typeSize(ag.ty);
                                if (ag_sz > 0 and ag.fields.len == 0) {
                                    try bw.print("    call $memset(l {s}, w 0, l {d})\n", .{ dst_addr, ag_sz });
                                }
                                for (ag.fields, 0..) |fv, fi| {
                                    const vr = try emitQbeOperand(&ctx, bw, f, fv);
                                    const off: u64 = if (lay) |l|
                                        (if (fi < l.fields.len) l.fields[fi].offset else @as(u64, fi) * 8)
                                    else
                                        @as(u64, fi) * 8;
                                    const f_ty: types.TypeId = if (lay) |l|
                                        (if (fi < l.fields.len) l.fields[fi].ty else types.i64_ty)
                                    else
                                        types.i64_ty;
                                    const f_addr_t = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, {d}\n", .{ f_addr_t, dst_addr, off });
                                    const f_addr = try std.fmt.allocPrint(allocator, "%t{d}", .{f_addr_t});
                                    if (isAggType(f_ty, pool)) {
                                        const fsz = ctx.typeSize(f_ty);
                                        if (fv == .null_val) {
                                            var zoff: u64 = 0;
                                            while (zoff < fsz) : (zoff += 8) {
                                                const zt = ctx.freshTmp();
                                                try bw.print("    %t{d} =l add {s}, {d}\n", .{ zt, f_addr, zoff });
                                                try bw.print("    storel 0, %t{d}\n", .{zt});
                                            }
                                        } else if (fsz > 0) try bw.print("    blit {s}, {s}, {d}\n", .{ vr.repr, f_addr, fsz });
                                    } else {
                                        try emitStoreVal(&ctx, bw, vr, f_addr, f_ty);
                                    }
                                }
                            },
                            .aggregate_enum => |ae| {
                                var tag_val: i128 = @as(i128, ae.variant_idx);
                                if (pool.get(ae.ty) == .enum_type) {
                                    const et = pool.get(ae.ty).enum_type;
                                    if (ae.variant_idx < et.variants.len) {
                                        if (et.variants[ae.variant_idx].discr) |dv| tag_val = dv;
                                    }
                                }
                                try bw.print("    storel {d}, {s}\n", .{ tag_val, dst_addr });
                                if (ae.payload) |pl| {
                                    const pr = try emitQbeOperand(&ctx, bw, f, pl);
                                    const p_addr_t = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ p_addr_t, dst_addr });
                                    const p_addr = try std.fmt.allocPrint(allocator, "%t{d}", .{p_addr_t});
                                    const p_ty = operandType(f, pl);
                                    if (isAggType(p_ty, pool)) {
                                        const psz = ctx.typeSize(p_ty);
                                        if (psz > 0) try bw.print("    blit {s}, {s}, {d}\n", .{ pr.repr, p_addr, psz });
                                    } else {
                                        const pv = try coerceVal(&ctx, bw, pr, "l");
                                        try bw.print("    storel {s}, {s}\n", .{ pv.repr, p_addr });
                                    }
                                }
                            },
                            .slice_from_raw_parts => |sf| {
                                const pv = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, sf.ptr), "l");
                                const lv = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, sf.len), "l");
                                try bw.print("    storel {s}, {s}\n", .{ pv.repr, dst_addr });
                                const len_addr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
                                try bw.print("    {s} =l add {s}, 8\n", .{ len_addr, dst_addr });
                                try bw.print("    storel {s}, {s}\n", .{ lv.repr, len_addr });
                            },
                            .subslice => |ss| {
                                const base_ty = operandType(f, ss.base);
                                const base_v = try emitQbeOperand(&ctx, bw, f, ss.base);
                                const start_v = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, ss.start), "l");
                                const end_v = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, ss.end), "l");
                                var elem_sz: u64 = 1;
                                const data_ptr_t = ctx.freshTmp();
                                const base_len_t = ctx.freshTmp();
                                switch (pool.get(base_ty)) {
                                    .slice => |sl| {
                                        elem_sz = @max(ctx.typeSize(sl.elem), 1);
                                        try bw.print("    %t{d} =l loadl {s}\n", .{ data_ptr_t, base_v.repr });
                                        const len_addr_t = ctx.freshTmp();
                                        try bw.print("    %t{d} =l add {s}, 8\n", .{ len_addr_t, base_v.repr });
                                        try bw.print("    %t{d} =l loadl %t{d}\n", .{ base_len_t, len_addr_t });
                                    },
                                    .array => |ar| {
                                        elem_sz = @max(ctx.typeSize(ar.elem), 1);
                                        try bw.print("    %t{d} =l copy {s}\n", .{ data_ptr_t, base_v.repr });
                                        try bw.print("    %t{d} =l copy {d}\n", .{ base_len_t, ar.len });
                                    },
                                    else => {
                                        try bw.print("    %t{d} =l copy {s}\n", .{ data_ptr_t, base_v.repr });
                                        try bw.print("    %t{d} =l copy 0\n", .{base_len_t});
                                    },
                                }
                                try bw.print("    call $jig_check_subslice(l {s}, l {s}, l %t{d})\n", .{ start_v.repr, end_v.repr, base_len_t });
                                const len_r = ctx.freshTmp();
                                const off_r = ctx.freshTmp();
                                const ptr_r = ctx.freshTmp();
                                const len_slot = ctx.freshTmp();
                                try bw.print("    %t{d} =l sub {s}, {s}\n", .{ len_r, end_v.repr, start_v.repr });
                                try bw.print("    %t{d} =l mul {s}, {d}\n", .{ off_r, start_v.repr, elem_sz });
                                try bw.print("    %t{d} =l add %t{d}, %t{d}\n", .{ ptr_r, data_ptr_t, off_r });
                                try bw.print("    storel %t{d}, {s}\n", .{ ptr_r, dst_addr });
                                try bw.print("    %t{d} =l add {s}, 8\n", .{ len_slot, dst_addr });
                                try bw.print("    storel %t{d}, %t{d}\n", .{ len_r, len_slot });
                            },
                            .aggregate_array => |ar| {
                                const elem_sz = @max(ctx.typeSize(ar.elem_ty), 1);
                                if (ar.repeat_count) |rcnt| {
                                    if (ar.elems.len == 1) {
                                        const el = ar.elems[0];
                                        if (isAggType(ar.elem_ty, pool) and el == .null_val) {
                                            try bw.print("    call $memset(l {s}, w 0, l {d})\n", .{ dst_addr, @as(u64, rcnt) * elem_sz });
                                        } else {
                                            const ev = try emitQbeOperand(&ctx, bw, f, el);
                                            if (!isAggType(ar.elem_ty, pool) and elem_sz == 1) {
                                                const wv = try coerceVal(&ctx, bw, ev, "w");
                                                try bw.print("    call $memset(l {s}, w {s}, l {d})\n", .{ dst_addr, wv.repr, rcnt });
                                            } else {
                                                const lbl_id = ctx.freshTmp();
                                                const idx_slot = ctx.freshTmp();
                                                try bw.print("    %t{d} =l alloc8 8\n    storel 0, %t{d}\n", .{ idx_slot, idx_slot });
                                                try bw.print("@rep_hdr_{d}\n", .{lbl_id});
                                                const cur_i = ctx.freshTmp();
                                                const cond = ctx.freshTmp();
                                                try bw.print("    %t{d} =l loadl %t{d}\n    %t{d} =w cultl %t{d}, {d}\n    jnz %t{d}, @rep_body_{d}, @rep_end_{d}\n@rep_body_{d}\n", .{ cur_i, idx_slot, cond, cur_i, rcnt, cond, lbl_id, lbl_id, lbl_id });
                                                const off_t = ctx.freshTmp();
                                                const addr_t = ctx.freshTmp();
                                                try bw.print("    %t{d} =l mul %t{d}, {d}\n    %t{d} =l add {s}, %t{d}\n", .{ off_t, cur_i, elem_sz, addr_t, dst_addr, off_t });
                                                const addr_s = try std.fmt.allocPrint(allocator, "%t{d}", .{addr_t});
                                                if (isAggType(ar.elem_ty, pool)) {
                                                    try bw.print("    blit {s}, {s}, {d}\n", .{ ev.repr, addr_s, elem_sz });
                                                } else {
                                                    try emitStoreVal(&ctx, bw, ev, addr_s, ar.elem_ty);
                                                }
                                                const nxt_i = ctx.freshTmp();
                                                try bw.print("    %t{d} =l add %t{d}, 1\n    storel %t{d}, %t{d}\n    jmp @rep_hdr_{d}\n@rep_end_{d}\n", .{ nxt_i, cur_i, nxt_i, idx_slot, lbl_id, lbl_id });
                                            }
                                        }
                                    }
                                } else for (ar.elems, 0..) |el, idx| {
                                    const addr_t = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, {d}\n", .{ addr_t, dst_addr, @as(u64, idx) * elem_sz });
                                    const addr = try std.fmt.allocPrint(allocator, "%t{d}", .{addr_t});
                                    if (isAggType(ar.elem_ty, pool) and el == .null_val) {
                                        var off: u64 = 0;
                                        while (off < elem_sz) : (off += 8) {
                                            const zt = ctx.freshTmp();
                                            try bw.print("    %t{d} =l add {s}, {d}\n", .{ zt, addr, off });
                                            try bw.print("    storel 0, %t{d}\n", .{zt});
                                        }
                                    } else {
                                        const er = try emitQbeOperand(&ctx, bw, f, el);
                                        if (isAggType(ar.elem_ty, pool)) {
                                            try bw.print("    blit {s}, {s}, {d}\n", .{ er.repr, addr, elem_sz });
                                        } else {
                                            try emitStoreVal(&ctx, bw, er, addr, ar.elem_ty);
                                        }
                                    }
                                }
                            },
                            .opt_some => |os| {
                                const vr = try emitQbeOperand(&ctx, bw, f, os.val);
                                try bw.print("    storel 1, {s}\n", .{dst_addr});
                                const v_ty = operandType(f, os.val);
                                if (pool.get(v_ty) != .void_type and pool.get(v_ty) != .never_type) {
                                    const val_addr_t = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ val_addr_t, dst_addr });
                                    const val_addr = try std.fmt.allocPrint(allocator, "%t{d}", .{val_addr_t});
                                    if (isAggType(v_ty, pool)) {
                                        const vsz = ctx.typeSize(v_ty);
                                        if (vsz > 0) try bw.print("    blit {s}, {s}, {d}\n", .{ vr.repr, val_addr, vsz });
                                    } else {
                                        const lv = try coerceVal(&ctx, bw, vr, "l");
                                        try bw.print("    storel {s}, {s}\n", .{ lv.repr, val_addr });
                                    }
                                }
                            },
                            .err_ok => |eo| {
                                const vr = try emitQbeOperand(&ctx, bw, f, eo.val);
                                try bw.print("    storel 0, {s}\n", .{dst_addr});
                                const v_ty = operandType(f, eo.val);
                                if (pool.get(v_ty) != .void_type and pool.get(v_ty) != .never_type) {
                                    const val_addr_t = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ val_addr_t, dst_addr });
                                    const val_addr = try std.fmt.allocPrint(allocator, "%t{d}", .{val_addr_t});
                                    if (isAggType(v_ty, pool)) {
                                        const vsz = ctx.typeSize(v_ty);
                                        if (vsz > 0) try bw.print("    blit {s}, {s}, {d}\n", .{ vr.repr, val_addr, vsz });
                                    } else {
                                        const lv = try coerceVal(&ctx, bw, vr, "l");
                                        try bw.print("    storel {s}, {s}\n", .{ lv.repr, val_addr });
                                    }
                                }
                            },
                            .err_wrap_tag => |ew| {
                                const tv = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, ew.tag_op), "l");
                                try bw.print("    storel {s}, {s}\n", .{ tv.repr, dst_addr });
                            },
                            else => {
                                if (pool.get(dst_ty) == .slice and a.src == .use and a.src.use == .const_bytes) {
                                    const raw_b = a.src.use.const_bytes;
                                    const sym_b = try ctx.internBytes(raw_b);
                                    try bw.print("    storel {s}, {s}\n", .{ sym_b, dst_addr });
                                    const lp = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ lp, dst_addr });
                                    try bw.print("    storel {d}, %t{d}\n", .{ raw_b.len, lp });
                                } else if (pool.get(dst_ty) == .slice and a.src == .use and a.src.use == .const_str) {
                                    const raw_s = a.src.use.const_str;
                                    const sym_s = try ctx.internStr(raw_s);
                                    const dec_len: usize = if (@import("../lexer.zig").decodeStringLiteral(allocator, raw_s)) |dec| dec.len else |_| (if (raw_s.len >= 2 and raw_s[0] == '"' and raw_s[raw_s.len - 1] == '"') raw_s.len - 2 else raw_s.len);
                                    try bw.print("    storel {s}, {s}\n", .{ sym_s, dst_addr });
                                    const lp = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ lp, dst_addr });
                                    try bw.print("    storel {d}, %t{d}\n", .{ dec_len, lp });
                                } else if (isAggType(dst_ty, pool) and a.src == .use and a.src.use == .null_val) {
                                    const sz = ctx.typeSize(dst_ty);
                                    var off: u64 = 0;
                                    while (off < sz) : (off += 8) {
                                        const zt = ctx.freshTmp();
                                        try bw.print("    %t{d} =l add {s}, {d}\n", .{ zt, dst_addr, off });
                                        try bw.print("    storel 0, %t{d}\n", .{zt});
                                    }
                                } else if (pool.get(dst_ty) == .void_type or pool.get(dst_ty) == .never_type) {
                                    _ = try emitQbeRvalue(&ctx, bw, f, a.src);
                                } else {
                                    const rv = try emitQbeRvalue(&ctx, bw, f, a.src);
                                    if (isAggType(dst_ty, pool)) {
                                        const sz = ctx.typeSize(dst_ty);
                                        if (sz > 0) try bw.print("    blit {s}, {s}, {d}\n", .{ rv.repr, dst_addr, sz });
                                    } else {
                                        try emitStoreVal(&ctx, bw, rv, dst_addr, dst_ty);
                                    }
                                }
                            },
                        }
                    },
                    .ptr_store => |ps| {
                        const pv = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, ps.ptr), "l");
                        const vv = try emitQbeOperand(&ctx, bw, f, ps.val);
                        if (isAggType(ps.elem_ty, ctx.pool)) {
                            try bw.print("    call $memcpy(l {s}, l {s}, l {d})\n", .{ pv.repr, vv.repr, ctx.typeSize(ps.elem_ty) });
                        } else {
                            try emitStoreVal(&ctx, bw, vv, pv.repr, ps.elem_ty);
                        }
                    },
                    .assert_stmt => |as| {
                        const c_val = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, as.cond), "w");
                        const ok_lbl = ctx.freshTmp();
                        const fail_lbl = ctx.freshTmp();
                        try bw.print("    jnz {s}, @ok_{d}, @fail_{d}\n", .{ c_val.repr, ok_lbl, fail_lbl });
                        try bw.print("@fail_{d}\n    call $jig_panic()\n    hlt\n@ok_{d}\n", .{ fail_lbl, ok_lbl });
                    },
                    .asm_stmt => return error.UnsupportedTarget,
                }
            }
            switch (bb.terminator) {
                .goto => |target| try bw.print("    jmp @bb{d}\n", .{target}),
                .branch => |br| {
                    const c_val = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, br.cond), "w");
                    try bw.print("    jnz {s}, @bb{d}, @bb{d}\n", .{ c_val.repr, br.then_bb, br.else_bb });
                },
                .switch_int => |sw| {
                    const d_val = try coerceVal(&ctx, bw, try emitQbeOperand(&ctx, bw, f, sw.discr), "l");
                    for (sw.targets) |t| {
                        const cmp_r = ctx.freshTmp();
                        const next_l = ctx.freshTmp();
                        try bw.print("    %t{d} =w ceql {s}, {d}\n", .{ cmp_r, d_val.repr, t.value });
                        try bw.print("    jnz %t{d}, @bb{d}, @sw_{d}\n@sw_{d}\n", .{ cmp_r, t.target_bb, next_l, next_l });
                    }
                    try bw.print("    jmp @bb{d}\n", .{sw.otherwise_bb});
                },
                .call => |c| {
                    // Lower Vec(T) / ByteBuf / VecI64 runtime helpers to $jig_vec_* in jig_os.c.
                    {
                        const vfn = unmangleVecFnName(c.callee_name);
                        if (std.mem.eql(u8, vfn, "vec_init") or std.mem.eql(u8, vfn, "vec_i64_init")) {
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel 0, {s}\n", .{dst_addr});
                                const p8 = ctx.freshTmp();
                                try bw.print("    %t{d} =l add {s}, 8\n    storel 0, %t{d}\n", .{ p8, dst_addr, p8 });
                                const p16 = ctx.freshTmp();
                                try bw.print("    %t{d} =l add {s}, 16\n    storel 0, %t{d}\n", .{ p16, dst_addr, p16 });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, vfn, "vec_with_capacity") or std.mem.eql(u8, vfn, "vec_i64_with_capacity")) and c.args.len == 1) {
                            const cap_v = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const esz: usize = if (std.mem.eql(u8, vfn, "vec_i64_with_capacity")) 8 else 1;
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                const pv = ctx.freshTmp();
                                try bw.print("    %t{d} =l add {s}, 8\n", .{ pv, dst_addr });
                                const r = ctx.freshTmp();
                                try bw.print("    %t{d} =l call $jig_vec_with_capacity(l %t{d}, l {s}, l {d})\n", .{ r, pv, cap_v.repr, esz });
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, vfn, "vec_deinit") or std.mem.eql(u8, vfn, "vec_i64_deinit")) and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            try bw.print("    call $jig_vec_deinit(l {s})\n", .{vp.repr});
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, vfn, "vec_len") or std.mem.eql(u8, vfn, "vec_i64_len")) and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                const p8 = ctx.freshTmp();
                                const lv = ctx.freshTmp();
                                try bw.print("    %t{d} =l add {s}, 8\n    %t{d} =l loadl %t{d}\n    storel %t{d}, {s}\n", .{ p8, vp.repr, lv, p8, lv, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_cap") and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                const p16 = ctx.freshTmp();
                                const cv = ctx.freshTmp();
                                try bw.print("    %t{d} =l add {s}, 16\n    %t{d} =l loadl %t{d}\n    storel %t{d}, {s}\n", .{ p16, vp.repr, cv, p16, cv, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_clear") and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            try bw.print("    call $jig_vec_clear(l {s})\n", .{vp.repr});
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_truncate") and c.args.len == 2) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const nl = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            try bw.print("    call $jig_vec_truncate(l {s}, l {s})\n", .{ vp.repr, nl.repr });
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_push") and c.args.len == 2) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const item = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_vec_u8_push(l {s}, w {s})\n", .{ r, vp.repr, item.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_pop") and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    call $jig_vec_u8_pop(l {s}, l {s})\n", .{ vp.repr, dst_addr });
                            } else {
                                const ign = ctx.freshTmp();
                                try bw.print("    %t{d} =l alloc8 16\n    call $jig_vec_u8_pop(l {s}, l %t{d})\n", .{ ign, vp.repr, ign });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_append_slice") and c.args.len == 2) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const sp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_vec_u8_append_slice(l {s}, l {s})\n", .{ r, vp.repr, sp.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, vfn, "vec_as_slice") or std.mem.eql(u8, vfn, "vec_as_mut_slice") or std.mem.eql(u8, vfn, "vec_i64_as_slice") or std.mem.eql(u8, vfn, "vec_i64_as_mut_slice")) and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    call $jig_vec_as_slice(l {s}, l {s})\n", .{ vp.repr, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_i64_push") and c.args.len == 2) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const item = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_vec_i64_push(l {s}, l {s})\n", .{ r, vp.repr, item.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_i64_pop") and c.args.len == 1) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    call $jig_vec_i64_pop(l {s}, l {s})\n", .{ vp.repr, dst_addr });
                            } else {
                                const ign = ctx.freshTmp();
                                try bw.print("    %t{d} =l alloc8 16\n    call $jig_vec_i64_pop(l {s}, l %t{d})\n", .{ ign, vp.repr, ign });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_i64_get") and c.args.len == 2) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const idx_v = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_vec_i64_get(l {s}, l {s})\n", .{ r, vp.repr, idx_v.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, vfn, "vec_i64_set") and c.args.len == 3) {
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const idx_v = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const val_v = try emitQbeOperand(&ctx, bw, f, c.args[2]);
                            try bw.print("    call $jig_vec_i64_set(l {s}, l {s}, l {s})\n", .{ vp.repr, idx_v.repr, val_v.repr });
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        }
                    }
                    // Lower Arena(T) intrinsic methods to jig_arena_* runtime helpers.
                    if (std.mem.eql(u8, c.callee_name, "Arena.init")) {
                        const elem_sz: u64 = if (c.dst) |dst| blk: {
                            const dty = placeResolvedType(f, dst);
                            if (pool.get(dty) == .arena) break :blk @max(ctx.typeSize(pool.get(dty).arena.elem), 8);
                            break :blk 16;
                        } else 16;
                        const r = ctx.freshTmp();
                        try bw.print("    %t{d} =l call $jig_arena_init(l {d}, l 64)\n", .{ r, elem_sz });
                        if (c.dst) |dst| {
                            const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                            try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                        }
                        try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                        continue;
                    }
                    if (c.args.len > 0 and pool.get(operandType(f, c.args[0])) == .arena) {
                        const dot_idx = std.mem.lastIndexOfScalar(u8, c.callee_name, '.');
                        const method = if (dot_idx) |di| c.callee_name[di + 1 ..] else c.callee_name;
                        if (std.mem.eql(u8, method, "alloc") and c.args.len >= 2) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const v_ty = operandType(f, c.args[1]);
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const v_ptr: []const u8 = if (isAggType(v_ty, pool))
                                vp.repr
                            else blk: {
                                const stmp = ctx.freshTmp();
                                try bw.print("    %t{d} =l alloc8 8\n", .{stmp});
                                const sa = try std.fmt.allocPrint(allocator, "%t{d}", .{stmp});
                                try emitStoreVal(&ctx, bw, vp, sa, v_ty);
                                break :blk sa;
                            };
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_alloc(l {s}, l {s})\n", .{ r, ap.repr, v_ptr });
                            if (c.dst) |dst| {
                                const dty = placeResolvedType(f, dst);
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                if (pool.get(dty) == .error_union) {
                                    try bw.print("    storel 0, {s}\n", .{dst_addr});
                                    const pt = ctx.freshTmp();
                                    try bw.print("    %t{d} =l add {s}, 8\n", .{ pt, dst_addr });
                                    try bw.print("    storel %t{d}, %t{d}\n", .{ r, pt });
                                } else {
                                    try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                                }
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, method, "get") and c.args.len >= 2) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const hp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    call $jig_arena_get_opt(l {s}, l {s}, l {s})\n", .{ ap.repr, hp.repr, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, method, "isAlive") or std.mem.eql(u8, method, "is_alive")) and c.args.len >= 2) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const hp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_is_alive(l {s}, l {s})\n", .{ r, ap.repr, hp.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try emitStoreVal(&ctx, bw, .{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{r}), .cls = "l" }, dst_addr, placeResolvedType(f, dst));
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, method, "assertAlive") or std.mem.eql(u8, method, "assert_alive")) and c.args.len >= 2) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const hp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            const ok_l = ctx.freshTmp();
                            const fail_l = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_is_alive(l {s}, l {s})\n", .{ r, ap.repr, hp.repr });
                            try bw.print("    jnz %t{d}, @ok_{d}, @fail_{d}\n@fail_{d}\n    call $jig_panic()\n    hlt\n@ok_{d}\n", .{ r, ok_l, fail_l, fail_l, ok_l });
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, method, "remove") and c.args.len >= 2) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const hp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_remove(l {s}, l {s})\n", .{ r, ap.repr, hp.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try emitStoreVal(&ctx, bw, .{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{r}), .cls = "l" }, dst_addr, placeResolvedType(f, dst));
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if ((std.mem.eql(u8, method, "set") or std.mem.eql(u8, method, "setChecked")) and c.args.len >= 3) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const hp = try emitQbeOperand(&ctx, bw, f, c.args[1]);
                            const v_ty = operandType(f, c.args[2]);
                            const vp = try emitQbeOperand(&ctx, bw, f, c.args[2]);
                            const v_ptr: []const u8 = if (isAggType(v_ty, pool))
                                vp.repr
                            else blk: {
                                const stmp = ctx.freshTmp();
                                try bw.print("    %t{d} =l alloc8 8\n", .{stmp});
                                const sa = try std.fmt.allocPrint(allocator, "%t{d}", .{stmp});
                                try emitStoreVal(&ctx, bw, vp, sa, v_ty);
                                break :blk sa;
                            };
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_set(l {s}, l {s}, l {s})\n", .{ r, ap.repr, hp.repr, v_ptr });
                            if (std.mem.eql(u8, method, "setChecked")) {
                                const ok_l = ctx.freshTmp();
                                const fail_l = ctx.freshTmp();
                                try bw.print("    jnz %t{d}, @ok_{d}, @fail_{d}\n@fail_{d}\n    call $jig_panic()\n    hlt\n@ok_{d}\n", .{ r, ok_l, fail_l, fail_l, ok_l });
                            } else if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try emitStoreVal(&ctx, bw, .{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{r}), .cls = "l" }, dst_addr, placeResolvedType(f, dst));
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, method, "len")) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            const r = ctx.freshTmp();
                            try bw.print("    %t{d} =l call $jig_arena_len(l {s})\n", .{ r, ap.repr });
                            if (c.dst) |dst| {
                                const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                                try bw.print("    storel %t{d}, {s}\n", .{ r, dst_addr });
                            }
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        } else if (std.mem.eql(u8, method, "deinit")) {
                            const ap = try emitQbeOperand(&ctx, bw, f, c.args[0]);
                            try bw.print("    call $jig_arena_deinit(l {s})\n", .{ap.repr});
                            try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                            continue;
                        }
                    }
                    const sym = try sanitizeQbeSym(allocator, c.callee_name);
                    const callee_opt = ctx.fn_map.get(c.callee_name);
                    const callee_sret = if (callee_opt) |cf| usesHiddenSret(cf, mono_mod, pool) else false;

                    var arg_vals = std.ArrayList(QbeVal).init(allocator);
                    defer arg_vals.deinit();
                    for (c.args, 0..) |arg, ai| {
                        if (callee_opt) |cf| {
                            var pcount: usize = 0;
                            var matched_loc: ?tir.LocalDecl = null;
                            for (cf.locals) |loc| {
                                if (loc.kind != .param) continue;
                                if (pcount == ai) {
                                    matched_loc = loc;
                                    break;
                                }
                                pcount += 1;
                            }
                            if (matched_loc) |ml| {
                                if (ml.pass_mode == .inout) {
                                    switch (arg) {
                                        .copy, .move_sink => |p| {
                                            try arg_vals.append(.{ .repr = try emitPlaceAddr(&ctx, bw, f, p), .cls = "l" });
                                            continue;
                                        },
                                        else => {},
                                    }
                                }
                                if (isAggType(ml.ty, pool) and arg == .null_val) {
                                    const asz = @max(ctx.typeSize(ml.ty), 8);
                                    const nt = ctx.freshTmp();
                                    try bw.print("    %t{d} =l alloc8 {d}\n", .{ nt, asz });
                                    try bw.print("    call $memset(l %t{d}, w 0, l {d})\n", .{ nt, asz });
                                    try arg_vals.append(.{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{nt}), .cls = "l" });
                                    continue;
                                }
                                const av = try emitQbeOperand(&ctx, bw, f, arg);
                                if (isAggType(ml.ty, pool)) {
                                    const arg_ty = operandType(f, arg);
                                    if (pool.get(ml.ty) == .slice and arg == .const_str) {
                                        const raw_s = arg.const_str;
                                        const dec_len: usize = if (@import("../lexer.zig").decodeStringLiteral(allocator, raw_s)) |dec| dec.len else |_| (if (raw_s.len >= 2 and raw_s[0] == '"' and raw_s[raw_s.len - 1] == '"') raw_s.len - 2 else raw_s.len);
                                        const nt = ctx.freshTmp();
                                        const nt8 = ctx.freshTmp();
                                        try bw.print("    %t{d} =l alloc8 16\n", .{nt});
                                        try bw.print("    storel {s}, %t{d}\n", .{ av.repr, nt });
                                        try bw.print("    %t{d} =l add %t{d}, 8\n", .{ nt8, nt });
                                        try bw.print("    storel {d}, %t{d}\n", .{ dec_len, nt8 });
                                        try arg_vals.append(.{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{nt}), .cls = "l" });
                                    } else if (pool.get(ml.ty) == .optional and !isAggType(arg_ty, pool)) {
                                        const asz = @max(ctx.typeSize(ml.ty), 16);
                                        const nt = ctx.freshTmp();
                                        const nt8 = ctx.freshTmp();
                                        const av_l = try coerceVal(&ctx, bw, av, "l");
                                        try bw.print("    %t{d} =l alloc8 {d}\n", .{ nt, asz });
                                        try bw.print("    storel 1, %t{d}\n", .{nt});
                                        try bw.print("    %t{d} =l add %t{d}, 8\n", .{ nt8, nt });
                                        try bw.print("    storel {s}, %t{d}\n", .{ av_l.repr, nt8 });
                                        try arg_vals.append(.{ .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{nt}), .cls = "l" });
                                    } else {
                                        try arg_vals.append(try coerceVal(&ctx, bw, av, "l"));
                                    }
                                } else {
                                    try arg_vals.append(try coerceVal(&ctx, bw, av, qbeAbiClass(ml.ty, pool)));
                                }
                                continue;
                            }
                        }
                        const av = try emitQbeOperand(&ctx, bw, f, arg);
                        try arg_vals.append(try coerceVal(&ctx, bw, av, if (av.is_const) "l" else av.cls));
                    }

                    if (callee_sret) {
                        const ret_sz: u64 = if (callee_opt) |cf| @max(ctx.typeSize(cf.ret_ty), 8) else 16;
                        const sret_addr: []const u8 = if (c.dst) |dst|
                            try emitPlaceAddr(&ctx, bw, f, dst)
                        else blk: {
                            const tmp_slot = ctx.freshTmp();
                            try bw.print("    %t{d} =l alloc8 {d}\n", .{ tmp_slot, ret_sz });
                            break :blk try std.fmt.allocPrint(allocator, "%t{d}", .{tmp_slot});
                        };
                        try bw.print("    call ${s}(l {s}", .{ sym, sret_addr });
                        for (arg_vals.items) |av| {
                            try bw.print(", {s} {s}", .{ av.cls, av.repr });
                        }
                        try bw.writeAll(")\n");
                    } else if (c.dst) |dst| {
                        const d_ty = placeResolvedType(f, dst);
                        const qt = qbeAbiClass(d_ty, pool);
                        const r = ctx.freshTmp();
                        try bw.print("    %t{d} ={s} call ${s}(", .{ r, qt, sym });
                        for (arg_vals.items, 0..) |av, idx| {
                            if (idx > 0) try bw.writeAll(", ");
                            try bw.print("{s} {s}", .{ av.cls, av.repr });
                        }
                        try bw.writeAll(")\n");
                        const dst_addr = try emitPlaceAddr(&ctx, bw, f, dst);
                        const rv = QbeVal{
                            .repr = try std.fmt.allocPrint(allocator, "%t{d}", .{r}),
                            .cls = qt,
                            .is_unsigned = isUnsignedType(d_ty, pool),
                        };
                        try emitStoreVal(&ctx, bw, rv, dst_addr, d_ty);
                    } else {
                        try bw.print("    call ${s}(", .{sym});
                        for (arg_vals.items, 0..) |av, idx| {
                            if (idx > 0) try bw.writeAll(", ");
                            try bw.print("{s} {s}", .{ av.cls, av.repr });
                        }
                        try bw.writeAll(")\n");
                    }
                    try bw.print("    jmp @bb{d}\n", .{c.next_bb});
                },
                .ret => |r| {
                    if (is_entry) {
                        try bw.writeAll("    ret 0\n");
                    } else if (has_sret) {
                        if (r.value) |rv| {
                            switch (rv) {
                                .error_val => |ev| try bw.print("    storel {d}, %sret\n", .{lookupErrorTag(ctx.mono_mod, ev.tag)}),
                                .null_val => try bw.writeAll("    storel 0, %sret\n"),
                                else => {
                                    const vr = try emitQbeOperand(&ctx, bw, f, rv);
                                    const sz = ctx.typeSize(f.ret_ty);
                                    if (sz > 0) try bw.print("    blit {s}, %sret, {d}\n", .{ vr.repr, sz });
                                },
                            }
                        } else if (pool.get(f.ret_ty) == .error_union) {
                            try bw.writeAll("    storel 0, %sret\n");
                        }
                        try bw.writeAll("    ret\n");
                    } else if (r.value) |rv| {
                        const vr = try emitQbeOperand(&ctx, bw, f, rv);
                        const ret_cls = qbeBaseType(f.ret_ty, pool);
                        if (ret_cls.len > 0) {
                            const cv = try coerceVal(&ctx, bw, vr, ret_cls);
                            try bw.print("    ret {s}\n", .{cv.repr});
                        } else {
                            try bw.writeAll("    ret\n");
                        }
                    } else {
                        try bw.writeAll("    ret\n");
                    }
                },
                .unreachable_term => try bw.writeAll("    call $jig_panic()\n    hlt\n"),
            }
        }
        try bw.writeAll("}\n\n");
    }

    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.writeAll("# Generated by Jig QBE backend (Spec 09 §4.2)\n\n");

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
        try w.print("data $jig_str_{d} = {{ ", .{idx});
        const inner = if (lit.len >= 2 and lit[0] == '"' and lit[lit.len - 1] == '"') lit[1 .. lit.len - 1] else lit;
        const dec = @import("../lexer.zig").decodeStringLiteral(allocator, lit) catch inner;
        for (dec) |ch| {
            try w.print("b {d}, ", .{ch});
        }
        try w.writeAll("b 0 }\n");
    }
    if (ctx.str_list.items.len > 0) try w.writeByte('\n');
    for (ctx.embed_list.items, 0..) |raw_b, idx| {
        try w.print("data $jig_eb_{d} = {{ ", .{idx});
        if (raw_b.len == 0) {
            try w.writeAll("b 0");
        } else {
            for (raw_b, 0..) |bv, bi| {
                if (bi > 0) try w.writeAll(", ");
                try w.print("b {d}", .{bv});
            }
        }
        try w.writeAll(" }\n");
    }
    if (ctx.embed_list.items.len > 0) try w.writeByte('\n');

    try w.writeAll(body.items);
    last_codegen_stats = ctx.stats;
    return out.toOwnedSlice();
}

/// Finds `qbe` on `PATH` or `~/.local/bin/qbe`.
pub fn findQbePath(allocator: std.mem.Allocator) ?[]const u8 {
    var child = std.process.Child.init(&[_][]const u8{ "which", "qbe" }, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;
    child.spawn() catch return fallbackLocalQbe(allocator);
    var buf: [512]u8 = undefined;
    const n = if (child.stdout) |s| s.readAll(&buf) catch 0 else 0;
    const term = child.wait() catch return fallbackLocalQbe(allocator);
    if (term == .Exited and term.Exited == 0 and n > 0) {
        const trimmed = std.mem.trim(u8, buf[0..n], " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed) catch return fallbackLocalQbe(allocator);
    }
    return fallbackLocalQbe(allocator);
}

fn fallbackLocalQbe(allocator: std.mem.Allocator) ?[]const u8 {
    const home = std.process.getEnvVarOwned(allocator, "HOME") catch return null;
    const candidate = std.fmt.allocPrint(allocator, "{s}/.local/bin/qbe", .{home}) catch return null;
    std.fs.cwd().access(candidate, .{}) catch return null;
    return candidate;
}

pub var global_target: ?[]const u8 = null;
pub var global_cc_target: ?[]const u8 = null;
pub var global_debug_info: bool = false;
pub const EmitMode = @import("c11.zig").EmitMode;
pub var global_emit_mode: EmitMode = .exe;
pub var global_extra_links: []const []const u8 = &.{};
pub var global_link_libs: []const []const u8 = &.{};
pub var global_opt_level: tir.OptLevel = .safe;
pub var global_no_cc: bool = false;

pub fn getQbeRtCSrc() []const u8 {
    return jig_qbe_rt_c;
}

fn findPrebuiltQbeRt(allocator: std.mem.Allocator) ?[]const u8 {
    if (std.process.getEnvVarOwned(allocator, "JIG_QBE_RT")) |env_p| {
        if (env_p.len > 0) {
            if (std.fs.cwd().access(env_p, .{})) |_| return env_p else |_| {}
        }
    } else |_| {}
    const cands = [_][]const u8{ "build/libjig_qbe_rt.a", "libjig_qbe_rt.a" };
    for (cands) |cand| {
        if (std.fs.cwd().access(cand, .{})) |_| return cand else |_| {}
    }
    return null;
}

fn hasCcInPath(allocator: std.mem.Allocator) bool {
    const path_env = std.process.getEnvVarOwned(allocator, "PATH") catch return false;
    defer allocator.free(path_env);
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = std.fmt.allocPrint(allocator, "{s}/cc", .{dir}) catch continue;
        defer allocator.free(cand);
        if (std.fs.accessAbsolute(cand, .{})) |_| return true else |_| {}
    }
    return false;
}

fn findCrtFile(name: []const u8) ?[]const u8 {
    const dirs = [_][]const u8{
        "/usr/lib/x86_64-linux-gnu/",
        "/usr/lib64/",
        "/usr/lib/",
    };
    const S = struct {
        var bufs: [3][128]u8 = undefined;
        var idx: usize = 0;
    };
    for (dirs) |d| {
        const slot = S.idx % 3;
        S.idx += 1;
        const full = std.fmt.bufPrint(&S.bufs[slot], "{s}{s}", .{ d, name }) catch continue;
        if (std.fs.accessAbsolute(full, .{})) |_| return full else |_| {}
    }
    return null;
}

fn linkQbeNoCc(allocator: std.mem.Allocator, asm_path: []const u8, rt_a: []const u8, out_exe: []const u8) !void {
    const obj_path = try std.fmt.allocPrint(allocator, "{s}.o", .{asm_path});
    defer allocator.free(obj_path);
    defer std.fs.cwd().deleteFile(obj_path) catch {};

    const as_res = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = &.{ "as", "-o", obj_path, asm_path },
        .max_output_bytes = 256 * 1024,
    });
    if (as_res.term != .Exited or as_res.term.Exited != 0) {
        std.debug.print("qbe zero-cc as failed:\n{s}\n", .{as_res.stderr});
        return error.QbeLinkFailed;
    }

    const crt1 = findCrtFile("crt1.o") orelse return error.QbeLinkFailed;
    const crti = findCrtFile("crti.o") orelse return error.QbeLinkFailed;
    const crtn = findCrtFile("crtn.o") orelse return error.QbeLinkFailed;

    var ld_argv = std.ArrayList([]const u8).init(allocator);
    defer ld_argv.deinit();
    try ld_argv.appendSlice(&[_][]const u8{
        "ld",
        "-dynamic-linker",
        "/lib64/ld-linux-x86-64.so.2",
        "-o",
        out_exe,
        crt1,
        crti,
        obj_path,
        rt_a,
    });
    for (global_extra_links) |extra| try ld_argv.append(extra);
    try ld_argv.appendSlice(&[_][]const u8{ "-lc", "-lm", "-lpthread" });
    for (global_link_libs) |lib| {
        const flag = try std.fmt.allocPrint(allocator, "-l{s}", .{lib});
        try ld_argv.append(flag);
    }
    try ld_argv.append(crtn);

    const ld_res = try std.process.Child.run(.{
        .allocator = allocator,
        .argv = ld_argv.items,
        .max_output_bytes = 256 * 1024,
    });
    if (ld_res.term != .Exited or ld_res.term.Exited != 0) {
        std.debug.print("qbe zero-cc ld failed:\n{s}\n", .{ld_res.stderr});
        return error.QbeLinkFailed;
    }
}
pub var global_proved_sites: vcgen.ProvedSiteSet = .{};
pub var last_codegen_stats: tir.CodegenStats = .{};

/// Checks whether the `qbe` compiler binary is available on `PATH` or `~/.local/bin/qbe`.
pub fn isQbeAvailable(allocator: std.mem.Allocator) bool {
    return findQbePath(allocator) != null;
}

/// Compiles a `.ssa` file with `qbe` -> `.s`, writes & compiles `jig_rt.c` shim, and links with `cc`.
pub fn compileQbeToExe(allocator: std.mem.Allocator, ssa_path: []const u8, out_exe: []const u8) !void {
    const qbe_bin = findQbePath(allocator) orelse return error.QbeNotFound;
    const asm_path = try std.fmt.allocPrint(allocator, "{s}.s", .{ssa_path});
    defer allocator.free(asm_path);
    const rt_c_path = try std.fmt.allocPrint(allocator, "{s}.rt.c", .{ssa_path});
    defer allocator.free(rt_c_path);

    try std.fs.cwd().writeFile(.{ .sub_path = rt_c_path, .data = jig_qbe_rt_c });
    defer std.fs.cwd().deleteFile(rt_c_path) catch {};

    var qbe_argv = std.ArrayList([]const u8).init(allocator);
    defer qbe_argv.deinit();
    try qbe_argv.append(qbe_bin);
    if (global_target) |qt| {
        try qbe_argv.append("-t");
        try qbe_argv.append(qt);
    }
    try qbe_argv.appendSlice(&[_][]const u8{ "-o", asm_path, ssa_path });
    var qbe_child = std.process.Child.init(qbe_argv.items, allocator);
    qbe_child.stderr_behavior = .Pipe;
    qbe_child.stdout_behavior = .Pipe;
    try qbe_child.spawn();
    const qbe_term = try qbe_child.wait();
    if (qbe_term != .Exited or qbe_term.Exited != 0) return error.QbeCompileFailed;

    // L2 Zero-CC path: if --no-cc, JIG_NO_CC=1, or `cc` is absent from PATH, link via pure `as` + `ld` + prebuilt libjig_qbe_rt.a.
    const env_no_cc = blk: {
        if (std.process.getEnvVarOwned(allocator, "JIG_NO_CC")) |v| {
            defer allocator.free(v);
            break :blk std.mem.eql(u8, v, "1");
        } else |_| break :blk false;
    };
    const want_no_cc = (global_cc_target == null) and (global_no_cc or env_no_cc or !hasCcInPath(allocator));
    if (want_no_cc) {
        if (findPrebuiltQbeRt(allocator)) |rt_a| {
            return linkQbeNoCc(allocator, asm_path, rt_a, out_exe);
        }
    }

    const os_c_src = @import("build_options").jig_os_c;
    const os_c_path = try std.fmt.allocPrint(allocator, "{s}.jig_os.c", .{asm_path});
    defer allocator.free(os_c_path);
    const has_os_c = os_c_src.len > 0;
    if (has_os_c) {
        try std.fs.cwd().writeFile(.{ .sub_path = os_c_path, .data = os_c_src });
    }
    var qcc_argv = std.ArrayList([]const u8).init(allocator);
    defer qcc_argv.deinit();
    if (global_cc_target) |triple| {
        const zig_exe = @import("../codegen.zig").findZigExecutable(allocator) catch "zig";
        try qcc_argv.appendSlice(&[_][]const u8{ zig_exe, "cc", "-target", triple });
        if (std.mem.endsWith(u8, triple, "-musl")) try qcc_argv.append("-static");
    } else {
        try qcc_argv.append("cc");
    }
    if (global_debug_info) try qcc_argv.append("-g");
    if (global_opt_level != .debug) try qcc_argv.append("-O3");
    try qcc_argv.appendSlice(&[_][]const u8{ asm_path, rt_c_path });
    if (has_os_c) try qcc_argv.append(os_c_path);
    for (global_extra_links) |extra| try qcc_argv.append(extra);
    try qcc_argv.appendSlice(&[_][]const u8{ "-o", out_exe });
    try qcc_argv.append("-lpthread");
    try qcc_argv.append("-lm");
    for (global_link_libs) |lib| {
        const flag = try std.fmt.allocPrint(allocator, "-l{s}", .{lib});
        try qcc_argv.append(flag);
    }
    const cc_argv: []const []const u8 = qcc_argv.items;
    var cc_child = std.process.Child.init(cc_argv, allocator);
    cc_child.stderr_behavior = .Pipe;
    cc_child.stdout_behavior = .Pipe;
    try cc_child.spawn();
    const stderr_buf = try cc_child.stderr.?.readToEndAlloc(allocator, 256 * 1024);
    defer allocator.free(stderr_buf);
    const cc_term = try cc_child.wait();
    if (cc_term != .Exited or cc_term.Exited != 0) {
        std.debug.print("qbe cc link failed:\n{s}\n", .{stderr_buf});
        return error.QbeLinkFailed;
    }
}

fn coerceVal(ctx: *QbeCtx, w: anytype, val: QbeVal, target_cls: []const u8) !QbeVal {
    if (std.mem.eql(u8, val.cls, target_cls)) {
        return .{ .repr = val.repr, .cls = target_cls, .is_const = val.is_const, .is_unsigned = val.is_unsigned };
    }
    if (val.is_const) {
        if (std.mem.eql(u8, val.cls, "d") and std.mem.eql(u8, target_cls, "s") and std.mem.startsWith(u8, val.repr, "d_")) {
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "s_{s}", .{val.repr[2..]}), .cls = "s", .is_const = true, .is_unsigned = false };
        }
        if (std.mem.eql(u8, val.cls, "s") and std.mem.eql(u8, target_cls, "d") and std.mem.startsWith(u8, val.repr, "s_")) {
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "d_{s}", .{val.repr[2..]}), .cls = "d", .is_const = true, .is_unsigned = false };
        }
        if (!std.mem.eql(u8, val.cls, "d") and !std.mem.eql(u8, val.cls, "s")) {
            return .{ .repr = val.repr, .cls = target_cls, .is_const = true, .is_unsigned = val.is_unsigned };
        }
    }
    const r = ctx.freshTmp();
    if (std.mem.eql(u8, val.cls, "w") and std.mem.eql(u8, target_cls, "l")) {
        const ext = if (val.is_unsigned) "extuw" else "extsw";
        try w.print("    %t{d} =l {s} {s}\n", .{ r, ext, val.repr });
    } else if (std.mem.eql(u8, val.cls, "l") and std.mem.eql(u8, target_cls, "w")) {
        try w.print("    %t{d} =w copy {s}\n", .{ r, val.repr });
    } else if (std.mem.eql(u8, val.cls, "s") and std.mem.eql(u8, target_cls, "d")) {
        try w.print("    %t{d} =d exts {s}\n", .{ r, val.repr });
    } else if (std.mem.eql(u8, val.cls, "d") and std.mem.eql(u8, target_cls, "s")) {
        try w.print("    %t{d} =s truncd {s}\n", .{ r, val.repr });
    } else {
        try w.print("    %t{d} ={s} copy {s}\n", .{ r, target_cls, val.repr });
    }
    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = target_cls, .is_unsigned = val.is_unsigned };
}

fn emitStoreVal(ctx: *QbeCtx, w: anytype, val: QbeVal, addr: []const u8, dst_ty: types.TypeId) !void {
    const st_op = qbeStoreOp(dst_ty, ctx.pool);
    const needed_cls: []const u8 = if (std.mem.eql(u8, st_op, "storel"))
        "l"
    else if (std.mem.eql(u8, st_op, "stores"))
        "s"
    else if (std.mem.eql(u8, st_op, "stored"))
        "d"
    else
        "w";
    const cv = try coerceVal(ctx, w, val, needed_cls);
    try w.print("    {s} {s}, {s}\n", .{ st_op, cv.repr, addr });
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

fn operandType(f: *const tir.TirFn, op: tir.Operand) types.TypeId {
    return switch (op) {
        .const_int => |ci| ci.ty,
        .const_bool => types.bool_ty,
        .null_val => types.i64_ty,
        .error_val => types.u64_ty,
        .const_str, .const_bytes => types.u64_ty,
        .const_float => |fl| if (fl.bits == 32) types.f32_ty else types.f64_ty,
        .copy, .move_sink => |p| placeResolvedType(f, p),
    };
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
        .struct_type => |st| if (st.layout_kind == .packed_bits) qbeBaseType(st.packed_backing orelse types.u64_ty, pool) else "l",
        .void_type, .never_type => "",
        .bool_type => "w",
        .int_type => |im| if (im.effectiveBits() <= 32) "w" else "l",
        .float_type => |fm| if (fm.bits == 32) "s" else "d",
        else => "l",
    };
}

fn qbeAbiClass(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    if (isAggType(ty, pool)) return "l";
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
        .struct_type => |st| if (st.layout_kind == .packed_bits) qbeStoreOp(st.packed_backing orelse types.u64_ty, pool) else "storel",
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
        .struct_type => |st| if (st.layout_kind == .packed_bits) qbeLoadOp(st.packed_backing orelse types.u64_ty, pool) else "loadl",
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

/// Computes the effective address of `place` including `.field`, checked `.index`, and `.deref_inout` projections.
fn emitPlaceAddr(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, p: tir.Place) ![]const u8 {
    var addr = try std.fmt.allocPrint(ctx.allocator, "%s{d}", .{p.local});
    var cur_ty = localType(f, p.local);
    for (p.projections, 0..) |proj, proj_idx| {
        switch (proj) {
            .field => |fld| {
                const off = ctx.fieldOffset(cur_ty, fld.name);
                const r = ctx.freshTmp();
                try w.print("    %t{d} =l add {s}, {d}\n", .{ r, addr, off });
                addr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r});
                cur_ty = fld.ty;
            },
            .index => |ix| {
                const idx_ty = localType(f, ix.idx_local);
                const raw_idx_r = ctx.freshTmp();
                const idx_ld = qbeLoadOp(idx_ty, ctx.pool);
                const idx_cls = qbeAbiClass(idx_ty, ctx.pool);
                try w.print("    %t{d} ={s} {s} %s{d}\n", .{ raw_idx_r, idx_cls, idx_ld, ix.idx_local });
                const idx_v = try coerceVal(ctx, w, .{
                    .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{raw_idx_r}),
                    .cls = idx_cls,
                    .is_unsigned = isUnsignedType(idx_ty, ctx.pool),
                }, "l");

                const elem_sz = @max(ctx.typeSize(ix.elem_ty), 1);
                var data_base = addr;
                const can_elide_bounds = (global_opt_level == .proven and !f.has_unsafe and
                    global_proved_sites.isProved(f.name, ix.span.file, @intCast(ix.span.byte_start), .bounds_check));
                switch (ctx.pool.get(cur_ty)) {
                    .slice => {
                        const is_hoisted = (proj_idx == 0 and ctx.hoisted_slices.contains(p.local));
                        if (is_hoisted) {
                            if (can_elide_bounds or ix.bounds_hoisted) {
                                if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                            } else {
                                ctx.stats.retained_checks += 1;
                                const ok_c = ctx.freshTmp();
                                const lbl = ctx.freshTmp();
                                try w.print("    %t{d} =w cultl {s}, %sl{d}\n    jnz %t{d}, @bok_{d}, @bfail_{d}\n@bfail_{d}\n    call $jig_panic()\n    hlt\n@bok_{d}\n", .{ ok_c, idx_v.repr, p.local, ok_c, lbl, lbl, lbl, lbl });
                            }
                            data_base = try std.fmt.allocPrint(ctx.allocator, "%sd{d}", .{p.local});
                        } else {
                            const ptr_r = ctx.freshTmp();
                            if (can_elide_bounds or ix.bounds_hoisted) {
                                if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                            } else {
                                ctx.stats.retained_checks += 1;
                                const len_addr_r = ctx.freshTmp();
                                const len_r = ctx.freshTmp();
                                const ok_c = ctx.freshTmp();
                                const lbl = ctx.freshTmp();
                                try w.print("    %t{d} =l add {s}, 8\n", .{ len_addr_r, addr });
                                try w.print("    %t{d} =l loadl %t{d}\n", .{ len_r, len_addr_r });
                                try w.print("    %t{d} =w cultl {s}, %t{d}\n    jnz %t{d}, @bok_{d}, @bfail_{d}\n@bfail_{d}\n    call $jig_panic()\n    hlt\n@bok_{d}\n", .{ ok_c, idx_v.repr, len_r, ok_c, lbl, lbl, lbl, lbl });
                            }
                            try w.print("    %t{d} =l loadl {s}\n", .{ ptr_r, addr });
                            data_base = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ptr_r});
                        }
                    },
                    .array => |ar| {
                        if (can_elide_bounds or ix.bounds_hoisted) {
                            if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                        } else {
                            ctx.stats.retained_checks += 1;
                            const ok_c = ctx.freshTmp();
                            const lbl = ctx.freshTmp();
                            try w.print("    %t{d} =w cultl {s}, {d}\n    jnz %t{d}, @bok_{d}, @bfail_{d}\n@bfail_{d}\n    call $jig_panic()\n    hlt\n@bok_{d}\n", .{ ok_c, idx_v.repr, ar.len, ok_c, lbl, lbl, lbl, lbl });
                        }
                    },
                    else => {},
                }
                const add_r = ctx.freshTmp();
                if (elem_sz == 1) {
                    try w.print("    %t{d} =l add {s}, {s}\n", .{ add_r, data_base, idx_v.repr });
                } else {
                    const mul_r = ctx.freshTmp();
                    try w.print("    %t{d} =l mul {s}, {d}\n", .{ mul_r, idx_v.repr, elem_sz });
                    try w.print("    %t{d} =l add {s}, %t{d}\n", .{ add_r, data_base, mul_r });
                }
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

fn emitQbeOperand(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, op: tir.Operand) !QbeVal {
    switch (op) {
        .const_int => |ci| return .{
            .repr = try std.fmt.allocPrint(ctx.allocator, "{d}", .{ci.value}),
            .cls = qbeAbiClass(ci.ty, ctx.pool),
            .is_const = true,
            .is_unsigned = isUnsignedType(ci.ty, ctx.pool),
        },
        .const_bool => |b| return .{ .repr = if (b) "1" else "0", .cls = "w", .is_const = true, .is_unsigned = true },
        .null_val => return .{ .repr = "0", .cls = "l", .is_const = true },
        .error_val => |ev| return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "{d}", .{lookupErrorTag(ctx.mono_mod, ev.tag)}), .cls = "l", .is_const = true },
        .const_float => |fl| {
            const pfx = if (fl.bits == 32) "s_" else "d_";
            const cls = if (fl.bits == 32) "s" else "d";
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ pfx, fl.raw }), .cls = cls, .is_const = true };
        },
        .const_str => |s| return .{ .repr = try ctx.internStr(s), .cls = "l", .is_const = true },
        .const_bytes => |b| return .{ .repr = try ctx.internBytes(b), .cls = "l", .is_const = true },
        .copy, .move_sink => |p| {
            const addr = try emitPlaceAddr(ctx, w, f, p);
            const p_ty = placeResolvedType(f, p);
            if (isAggType(p_ty, ctx.pool)) {
                return .{ .repr = addr, .cls = "l", .is_unsigned = false };
            }
            const ld_op = qbeLoadOp(p_ty, ctx.pool);
            const qt = qbeAbiClass(p_ty, ctx.pool);
            const r = ctx.freshTmp();
            try w.print("    %t{d} ={s} {s} {s}\n", .{ r, qt, ld_op, addr });
            return .{
                .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}),
                .cls = qt,
                .is_unsigned = isUnsignedType(p_ty, ctx.pool),
            };
        },
    }
}

fn emitQbeRvalue(ctx: *QbeCtx, w: anytype, f: *const tir.TirFn, rv: tir.Rvalue) !QbeVal {
    switch (rv) {
        .use => |op| return try emitQbeOperand(ctx, w, f, op),
        .unary => |u| {
            const vr = try emitQbeOperand(ctx, w, f, u.operand);
            const r = ctx.freshTmp();
            switch (u.op) {
                .neg => {
                    const u_ty = operandType(f, u.operand);
                    if (u_ty == types.f32_ty or u_ty == types.f64_ty) {
                        const fcls: []const u8 = if (u_ty == types.f32_ty) "s" else "d";
                        const fv = try coerceVal(ctx, w, vr, fcls);
                        try w.print("    %t{d} ={s} neg {s}\n", .{ r, fcls, fv.repr });
                        return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = fcls };
                    }
                    const lv = try coerceVal(ctx, w, vr, "l");
                    try w.print("    %t{d} =l sub 0, {s}\n", .{ r, lv.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l" };
                },
                .not => {
                    const wv = try coerceVal(ctx, w, vr, "w");
                    try w.print("    %t{d} =w ceqw {s}, 0\n", .{ r, wv.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "w", .is_unsigned = true };
                },
                .bit_not => {
                    const lv = try coerceVal(ctx, w, vr, "l");
                    try w.print("    %t{d} =l xor {s}, -1\n", .{ r, lv.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l" };
                },
            }
        },
        .binary => |b| {
            const is_cmp_op = switch (b.op) { .lt, .le, .gt, .ge, .eq, .ne => true, else => false };
            const flt_l_ty = operandType(f, b.left);
            const flt_r_ty = operandType(f, b.right);
            const is_flt_bin = (b.ty == types.f32_ty or b.ty == types.f64_ty) or (is_cmp_op and (flt_l_ty == types.f32_ty or flt_l_ty == types.f64_ty or flt_r_ty == types.f32_ty or flt_r_ty == types.f64_ty));
            if (is_flt_bin) {
                const fty = if (b.ty == types.f32_ty or b.ty == types.f64_ty) b.ty else if (flt_l_ty == types.f32_ty or flt_l_ty == types.f64_ty) flt_l_ty else flt_r_ty;
                const fcls: []const u8 = if (fty == types.f32_ty) "s" else "d";
                const flv = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, b.left), fcls);
                const frv = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, b.right), fcls);
                const r = ctx.freshTmp();
                if (is_cmp_op) {
                    const cop: []const u8 = switch (b.op) {
                        .lt => if (fcls[0] == 's') "clts" else "cltd",
                        .le => if (fcls[0] == 's') "cles" else "cled",
                        .gt => if (fcls[0] == 's') "cgts" else "cgtd",
                        .ge => if (fcls[0] == 's') "cges" else "cged",
                        .eq => if (fcls[0] == 's') "ceqs" else "ceqd",
                        .ne => if (fcls[0] == 's') "cnes" else "cned",
                        else => unreachable,
                    };
                    try w.print("    %t{d} =w {s} {s}, {s}\n", .{ r, cop, flv.repr, frv.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "w", .is_unsigned = true };
                }
                const aop: []const u8 = switch (b.op) {
                    .add => "add",
                    .sub => "sub",
                    .mul => "mul",
                    .div => "div",
                    else => "add",
                };
                try w.print("    %t{d} ={s} {s} {s}, {s}\n", .{ r, fcls, aop, flv.repr, frv.repr });
                return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = fcls };
            }
            const lv = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, b.left), "l");
            const rv_op = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, b.right), "l");
            const r = ctx.freshTmp();
            const cmp_op_ty = if (b.left == .const_int) operandType(f, b.right) else operandType(f, b.left);
            const is_unsigned = if (is_cmp_op) isUnsignedType(cmp_op_ty, ctx.pool) else (isUnsignedType(b.ty, ctx.pool) or isUnsignedType(operandType(f, b.left), ctx.pool));
            switch (b.op) {
                .add => {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const is_64 = std.mem.eql(u8, suf, "i64") or std.mem.eql(u8, suf, "u64");
                    const proved_ovf = (global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow));
                    if (is_64 and (proved_ovf or b.overflow_proved_local)) {
                        if (proved_ovf) ctx.stats.elided_overflow_checks += 1;
                        try w.print("    %t{d} =l add {s}, {s}\n", .{ r, lv.repr, rv_op.repr });
                    } else {
                        ctx.stats.retained_checks += 1;
                        try w.print("    %t{d} =l call $jig_add_{s}(l {s}, l {s})\n", .{ r, suf, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .sub => {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const is_64 = std.mem.eql(u8, suf, "i64") or std.mem.eql(u8, suf, "u64");
                    if (is_64 and global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow))
                    {
                        ctx.stats.elided_overflow_checks += 1;
                        try w.print("    %t{d} =l sub {s}, {s}\n", .{ r, lv.repr, rv_op.repr });
                    } else {
                        ctx.stats.retained_checks += 1;
                        try w.print("    %t{d} =l call $jig_sub_{s}(l {s}, l {s})\n", .{ r, suf, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .mul => {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const is_64 = std.mem.eql(u8, suf, "i64") or std.mem.eql(u8, suf, "u64");
                    if (is_64 and global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow))
                    {
                        ctx.stats.elided_overflow_checks += 1;
                        try w.print("    %t{d} =l mul {s}, {s}\n", .{ r, lv.repr, rv_op.repr });
                    } else {
                        ctx.stats.retained_checks += 1;
                        try w.print("    %t{d} =l call $jig_mul_{s}(l {s}, l {s})\n", .{ r, suf, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .div => {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const is_64 = std.mem.eql(u8, suf, "i64") or std.mem.eql(u8, suf, "u64");
                    const div_ok = global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .div_by_zero);
                    const ov_ok = if (is_unsigned) true else global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow);
                    if (is_64 and global_opt_level == .proven and !f.has_unsafe and div_ok and ov_ok) {
                        ctx.stats.elided_div_checks += 1;
                        const dop = if (is_unsigned) "udiv" else "div";
                        try w.print("    %t{d} =l {s} {s}, {s}\n", .{ r, dop, lv.repr, rv_op.repr });
                    } else {
                        ctx.stats.retained_checks += 1;
                        try w.print("    %t{d} =l call $jig_div_{s}(l {s}, l {s})\n", .{ r, suf, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .mod => {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const is_64 = std.mem.eql(u8, suf, "i64") or std.mem.eql(u8, suf, "u64");
                    const div_ok = global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .div_by_zero);
                    const ov_ok = if (is_unsigned) true else global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow);
                    if (is_64 and global_opt_level == .proven and !f.has_unsafe and div_ok and ov_ok) {
                        ctx.stats.elided_div_checks += 1;
                        const rop = if (is_unsigned) "urem" else "rem";
                        try w.print("    %t{d} =l {s} {s}, {s}\n", .{ r, rop, lv.repr, rv_op.repr });
                    } else {
                        ctx.stats.retained_checks += 1;
                        try w.print("    %t{d} =l call $jig_mod_{s}(l {s}, l {s})\n", .{ r, suf, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .shl => {
                    if (b.right == .const_int and b.right.const_int.value >= 0 and b.right.const_int.value < 64) {
                        try w.print("    %t{d} =l shl {s}, {d}\n", .{ r, lv.repr, b.right.const_int.value });
                    } else {
                        try w.print("    %t{d} =l call $jig_shl_i64(l {s}, l {s})\n", .{ r, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .shr => {
                    if (b.right == .const_int and b.right.const_int.value >= 0 and b.right.const_int.value < 64) {
                        const sop = if (is_unsigned) "shr" else "sar";
                        try w.print("    %t{d} =l {s} {s}, {d}\n", .{ r, sop, lv.repr, b.right.const_int.value });
                    } else {
                        const helper = if (is_unsigned) "jig_shr_u64" else "jig_shr_i64";
                        try w.print("    %t{d} =l call ${s}(l {s}, l {s})\n", .{ r, helper, lv.repr, rv_op.repr });
                    }
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .bit_xor, .and_op, .or_op => {
                    const op_str: []const u8 = switch (b.op) {
                        .add_wrap => "add",
                        .sub_wrap => "sub",
                        .mul_wrap => "mul",
                        .bit_and, .and_op => "and",
                        .bit_or, .or_op => "or",
                        .bit_xor => "xor",
                        else => unreachable,
                    };
                    try w.print("    %t{d} =l {s} {s}, {s}\n", .{ r, op_str, lv.repr, rv_op.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = is_unsigned };
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    var cmp_l = lv;
                    var cmp_r = rv_op;
                    if (b.op == .eq or b.op == .ne) {
                        const l_ty = operandType(f, b.left);
                        const r_ty = operandType(f, b.right);
                        if (ctx.pool.get(l_ty) == .enum_type or ctx.pool.get(l_ty) == .optional) {
                            const lt = ctx.freshTmp();
                            try w.print("    %t{d} =l loadl {s}\n", .{ lt, lv.repr });
                            cmp_l = .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{lt}), .cls = "l" };
                        }
                        if (ctx.pool.get(r_ty) == .enum_type or ctx.pool.get(r_ty) == .optional) {
                            const rt = ctx.freshTmp();
                            try w.print("    %t{d} =l loadl {s}\n", .{ rt, rv_op.repr });
                            cmp_r = .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{rt}), .cls = "l" };
                        }
                    }
                    const op_str: []const u8 = switch (b.op) {
                        .eq => "ceql",
                        .ne => "cnel",
                        .lt => if (is_unsigned) "cultl" else "csltl",
                        .le => if (is_unsigned) "culel" else "cslel",
                        .gt => if (is_unsigned) "cugtl" else "csgtl",
                        .ge => if (is_unsigned) "cugel" else "csgel",
                        else => unreachable,
                    };
                    try w.print("    %t{d} =w {s} {s}, {s}\n", .{ r, op_str, cmp_l.repr, cmp_r.repr });
                    return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "w", .is_unsigned = true };
                },
            }
        },
        .cast => |c| {
            const v = try emitQbeOperand(ctx, w, f, c.operand);
            return try coerceVal(ctx, w, v, qbeAbiClass(c.target_ty, ctx.pool));
        },
        .fn_addr => |fname| {
            var resolved = fname;
            for (ctx.mono_mod.functions) |*mf| {
                if (std.mem.eql(u8, mf.name, fname) or std.mem.endsWith(u8, mf.name, fname)) {
                    resolved = mf.name;
                    break;
                }
            }
            const qn = try sanitizeQbeSym(ctx.allocator, resolved);
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "${s}", .{qn}), .cls = "l", .is_unsigned = true };
        },
        .bit_cast => |bc| {
            const v = try emitQbeOperand(ctx, w, f, bc.operand);
            const dst_cls = qbeAbiClass(bc.target_ty, ctx.pool);
            const dst_unsigned = isUnsignedType(bc.target_ty, ctx.pool);
            if (std.mem.eql(u8, v.cls, dst_cls)) {
                return .{ .repr = v.repr, .cls = dst_cls, .is_unsigned = dst_unsigned };
            }
            const res = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
            // QBE `cast` performs bit-level reinterpretation between w<->s and l<->d.
            if ((std.mem.eql(u8, v.cls, "w") and std.mem.eql(u8, dst_cls, "s")) or
                (std.mem.eql(u8, v.cls, "s") and std.mem.eql(u8, dst_cls, "w")) or
                (std.mem.eql(u8, v.cls, "l") and std.mem.eql(u8, dst_cls, "d")) or
                (std.mem.eql(u8, v.cls, "d") and std.mem.eql(u8, dst_cls, "l")))
            {
                try w.print("    {s} ={s} cast {s}\n", .{ res, dst_cls, v.repr });
                return .{ .repr = res, .cls = dst_cls, .is_unsigned = dst_unsigned };
            }
            return try coerceVal(ctx, w, v, dst_cls);
        },
        .addr_of => |ao| {
            const addr = try emitPlaceAddr(ctx, w, f, ao.place);
            return .{ .repr = addr, .cls = "l", .is_unsigned = true };
        },
        .ptr_deref => |pd| {
            const pv = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, pd.ptr), "l");
            if (isAggType(pd.elem_ty, ctx.pool)) {
                return .{ .repr = pv.repr, .cls = "l", .is_unsigned = true };
            }
            const res = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
            const qt = qbeBaseType(pd.elem_ty, ctx.pool);
            const lop = qbeLoadOp(pd.elem_ty, ctx.pool);
            try w.print("    {s} ={s} {s} {s}\n", .{ res, qt, lop, pv.repr });
            return .{ .repr = res, .cls = qt, .is_unsigned = isUnsignedType(pd.elem_ty, ctx.pool) };
        },
        .ptr_arith => |pa| {
            const pv = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, pa.ptr), "l");
            const ov = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, pa.offset), "l");
            const esz = @max(ctx.typeSize(pa.elem_ty), 1);
            const scaled = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
            try w.print("    {s} =l mul {s}, {d}\n", .{ scaled, ov.repr, esz });
            const res = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
            const op_s: []const u8 = if (pa.is_sub) "sub" else "add";
            try w.print("    {s} =l {s} {s}, {s}\n", .{ res, op_s, pv.repr, scaled });
            return .{ .repr = res, .cls = "l", .is_unsigned = true };
        },
        .ptr_cast => |pc| {
            return try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, pc.val), "l");
        },
        .int_from_ptr => |ip| {
            var v = try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, ip.val), "l");
            v.is_unsigned = true;
            return v;
        },
        .ptr_from_int => |pi| {
            return try coerceVal(ctx, w, try emitQbeOperand(ctx, w, f, pi.val), "l");
        },
        .slice_ptr => |sp| {
            const sv = try emitQbeOperand(ctx, w, f, sp.slice);
            const res = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{ctx.freshTmp()});
            try w.print("    {s} =l loadl {s}\n", .{ res, sv.repr });
            return .{ .repr = res, .cls = "l", .is_unsigned = true };
        },
        .slice_from_raw_parts => {
            return .{ .repr = "0", .cls = "l" };
        },
        .bit_builtin => |bb| {
            const v = try emitQbeOperand(ctx, w, f, bb.operand);
            const bits: u16 = switch (ctx.pool.get(bb.op_ty)) {
                .int_type => |im| im.effectiveBits(),
                else => 64,
            };
            const lv = try coerceVal(ctx, w, v, "l");
            const fn_sym: []const u8 = switch (bb.kind) {
                .byte_swap => "$jig_bit_bswap",
                .clz => "$jig_bit_clz",
                .ctz => "$jig_bit_ctz",
                .pop_count => "$jig_bit_popcount",
            };
            const r = ctx.freshTmp();
            try w.print("    %t{d} =l call {s}(l {s}, l {d})\n", .{ r, fn_sym, lv.repr, bits });
            const out_cls = qbeAbiClass(bb.ret_ty, ctx.pool);
            return try coerceVal(ctx, w, .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = true }, out_cls);
        },
        .slice_len => |p| {
            const p_ty = placeResolvedType(f, p);
            const r = ctx.freshTmp();
            switch (ctx.pool.get(p_ty)) {
                .array => |ar| {
                    try w.print("    %t{d} =l copy {d}\n", .{ r, ar.len });
                },
                else => {
                    const addr = try emitPlaceAddr(ctx, w, f, p);
                    const len_addr = ctx.freshTmp();
                    try w.print("    %t{d} =l add {s}, 8\n", .{ len_addr, addr });
                    try w.print("    %t{d} =l loadl %t{d}\n", .{ r, len_addr });
                },
            }
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{r}), .cls = "l", .is_unsigned = true };
        },
        .opt_is_some => |oi| {
            const r = try emitQbeOperand(ctx, w, f, oi);
            const tag = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ tag, r.repr });
            try w.print("    %t{d} =w cnel %t{d}, 0\n", .{ out, tag });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = "w", .is_unsigned = true };
        },
        .opt_unwrap => |ou| {
            const r = try emitQbeOperand(ctx, w, f, ou.opt);
            if (ctx.pool.get(ou.inner_ty) == .void_type or ctx.pool.get(ou.inner_ty) == .never_type) {
                return .{ .repr = "0", .cls = "l", .is_const = true };
            }
            const val_addr = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ val_addr, r.repr });
            if (isAggType(ou.inner_ty, ctx.pool)) {
                return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{val_addr}), .cls = "l" };
            }
            const out = ctx.freshTmp();
            const ld = qbeLoadOp(ou.inner_ty, ctx.pool);
            const cls = qbeAbiClass(ou.inner_ty, ctx.pool);
            try w.print("    %t{d} ={s} {s} %t{d}\n", .{ out, cls, ld, val_addr });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = cls, .is_unsigned = isUnsignedType(ou.inner_ty, ctx.pool) };
        },
        .err_is_ok => |ei| {
            const r = try emitQbeOperand(ctx, w, f, ei);
            const tag = ctx.freshTmp();
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ tag, r.repr });
            try w.print("    %t{d} =w ceql %t{d}, 0\n", .{ out, tag });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = "w", .is_unsigned = true };
        },
        .err_unwrap_val => |eu| {
            const r = try emitQbeOperand(ctx, w, f, eu.union_val);
            if (ctx.pool.get(eu.ok_ty) == .void_type or ctx.pool.get(eu.ok_ty) == .never_type) {
                return .{ .repr = "0", .cls = "l", .is_const = true };
            }
            const val_addr = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ val_addr, r.repr });
            if (isAggType(eu.ok_ty, ctx.pool)) {
                return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{val_addr}), .cls = "l" };
            }
            const out = ctx.freshTmp();
            const ld = qbeLoadOp(eu.ok_ty, ctx.pool);
            const cls = qbeAbiClass(eu.ok_ty, ctx.pool);
            try w.print("    %t{d} ={s} {s} %t{d}\n", .{ out, cls, ld, val_addr });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = cls, .is_unsigned = isUnsignedType(eu.ok_ty, ctx.pool) };
        },
        .err_unwrap_tag => |et| {
            const r = try emitQbeOperand(ctx, w, f, et);
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ out, r.repr });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = "l", .is_unsigned = true };
        },
        .enum_tag => |et| {
            const r = try emitQbeOperand(ctx, w, f, et);
            const out = ctx.freshTmp();
            try w.print("    %t{d} =l loadl {s}\n", .{ out, r.repr });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = "l", .is_unsigned = true };
        },
        .enum_payload => |ep| {
            const r = try emitQbeOperand(ctx, w, f, ep.val);
            if (ctx.pool.get(ep.payload_ty) == .void_type or ctx.pool.get(ep.payload_ty) == .never_type) {
                return .{ .repr = "0", .cls = "l", .is_const = true };
            }
            const p_addr = ctx.freshTmp();
            try w.print("    %t{d} =l add {s}, 8\n", .{ p_addr, r.repr });
            if (isAggType(ep.payload_ty, ctx.pool)) {
                return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{p_addr}), .cls = "l" };
            }
            const out = ctx.freshTmp();
            const ld = qbeLoadOp(ep.payload_ty, ctx.pool);
            const cls = qbeAbiClass(ep.payload_ty, ctx.pool);
            try w.print("    %t{d} ={s} {s} %t{d}\n", .{ out, cls, ld, p_addr });
            return .{ .repr = try std.fmt.allocPrint(ctx.allocator, "%t{d}", .{out}), .cls = cls, .is_unsigned = isUnsignedType(ep.payload_ty, ctx.pool) };
        },
        .aggregate_struct, .aggregate_enum, .subslice, .aggregate_array, .opt_some, .err_ok, .err_wrap_tag => unreachable,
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
    try std.testing.expect(std.mem.indexOf(u8, il, "export function w $main(w %_jig_argc, l %_jig_argv)") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "call $jig_add_i64(l 20, l 22)") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "data $jig_str_0 = { b 104, b 101, b 108, b 108, b 111, b 0 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "data $jig_str_1 = { b 119, b 111, b 114, b 108, b 100, b 0 }") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "storel $jig_str_0, %s1") != null);
    try std.testing.expect(std.mem.indexOf(u8, il, "storel $jig_str_1, %s2") != null);
}

pub fn compileQbeToArtifact(allocator: std.mem.Allocator, ssa_path: []const u8, out_path: []const u8, mode: EmitMode) !void {
    if (mode == .exe) return compileQbeToExe(allocator, ssa_path, out_path);
    const qbe_bin = findQbePath(allocator) orelse return error.QbeNotFound;
    const asm_path = try std.fmt.allocPrint(allocator, "{s}.s", .{ssa_path});
    const rt_c_path = try std.fmt.allocPrint(allocator, "{s}.rt.c", .{ssa_path});
    try std.fs.cwd().writeFile(.{ .sub_path = rt_c_path, .data = jig_qbe_rt_c });

    var qbe_argv = std.ArrayList([]const u8).init(allocator);
    try qbe_argv.append(qbe_bin);
    if (global_target) |qt| {
        try qbe_argv.append("-t");
        try qbe_argv.append(qt);
    }
    try qbe_argv.appendSlice(&.{ "-o", asm_path, ssa_path });
    const qres = try std.process.Child.run(.{ .allocator = allocator, .argv = qbe_argv.items, .max_output_bytes = 256 * 1024 });
    if (qres.term != .Exited or qres.term.Exited != 0) return error.QbeCompileFailed;

    if (mode == .obj) {
        const cres = try std.process.Child.run(.{ .allocator = allocator, .argv = &.{ "cc", "-c", "-fPIC", asm_path, "-o", out_path }, .max_output_bytes = 256 * 1024 });
        if (cres.term != .Exited or cres.term.Exited != 0) return error.QbeCompileFailed;
        return;
    }
    if (mode == .shared_lib) {
        var argv = std.ArrayList([]const u8).init(allocator);
        try argv.appendSlice(&.{ "cc", "-fPIC", "-shared", asm_path, rt_c_path });
        for (global_extra_links) |extra| try argv.append(extra);
        try argv.appendSlice(&.{ "-o", out_path });
        for (global_link_libs) |lib| try argv.append(try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
        const cres = try std.process.Child.run(.{ .allocator = allocator, .argv = argv.items, .max_output_bytes = 256 * 1024 });
        if (cres.term != .Exited or cres.term.Exited != 0) return error.QbeCompileFailed;
        return;
    }
    // static_lib
    const main_o = try std.fmt.allocPrint(allocator, "{s}.o", .{asm_path});
    const rt_o = try std.fmt.allocPrint(allocator, "{s}.rt.o", .{asm_path});
    const c1 = try std.process.Child.run(.{ .allocator = allocator, .argv = &.{ "cc", "-c", "-fPIC", asm_path, "-o", main_o }, .max_output_bytes = 256 * 1024 });
    if (c1.term != .Exited or c1.term.Exited != 0) return error.QbeCompileFailed;
    const c2 = try std.process.Child.run(.{ .allocator = allocator, .argv = &.{ "cc", "-c", "-fPIC", rt_c_path, "-o", rt_o }, .max_output_bytes = 256 * 1024 });
    if (c2.term != .Exited or c2.term.Exited != 0) return error.QbeCompileFailed;
    var ar_argv = std.ArrayList([]const u8).init(allocator);
    try ar_argv.appendSlice(&.{ "ar", "rcs", out_path, main_o, rt_o });
    for (global_extra_links) |extra| try ar_argv.append(extra);
    const ares = try std.process.Child.run(.{ .allocator = allocator, .argv = ar_argv.items, .max_output_bytes = 256 * 1024 });
    if (ares.term != .Exited or ares.term.Exited != 0) return error.QbeCompileFailed;
}
