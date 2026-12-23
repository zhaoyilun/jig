const std = @import("std");
const ast = @import("../ast.zig");
const jir = @import("../codegen.zig");
const parser = @import("../parser.zig");
const diag = @import("../diag.zig");

/// Minimal freestanding C11 runtime header (`jig_rt.h`) per Spec 07 §3.3.
/// Mirrors `stdlib/arena.zig` generational slot/free-list logic identically.
pub const jig_rt_header: []const u8 =
    \\#ifndef JIG_RT_H
    \\#define JIG_RT_H
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <limits.h>
    \\
    \\typedef struct { const uint8_t* ptr; size_t len; } jig_slice_u8_const;
    \\typedef struct { uint8_t* ptr; size_t len; } jig_slice_u8;
    \\typedef struct { const int64_t* ptr; size_t len; } jig_slice_i64_const;
    \\typedef struct { int64_t* ptr; size_t len; } jig_slice_i64;
    \\typedef struct { const int32_t* ptr; size_t len; } jig_slice_i32_const;
    \\typedef struct { int32_t* ptr; size_t len; } jig_slice_i32;
    \\typedef struct { const uint32_t* ptr; size_t len; } jig_slice_u32_const;
    \\typedef struct { uint32_t* ptr; size_t len; } jig_slice_u32;
    \\typedef struct { const size_t* ptr; size_t len; } jig_slice_usize_const;
    \\typedef struct { size_t* ptr; size_t len; } jig_slice_usize;
    \\typedef struct { const bool* ptr; size_t len; } jig_slice_bool_const;
    \\typedef struct { bool* ptr; size_t len; } jig_slice_bool;
    \\typedef struct { uint32_t index; uint32_t gen; } jig_handle_t;
    \\typedef struct { uint16_t err; int64_t val; } jig_res_i64;
    \\typedef struct { uint16_t err; uint8_t val; } jig_res_u8;
    \\typedef struct { uint16_t err; uint32_t val; } jig_res_u32;
    \\typedef struct { uint16_t err; uint64_t val; } jig_res_u64;
    \\typedef struct { uint16_t err; int32_t val; } jig_res_i32;
    \\typedef struct { uint16_t err; size_t val; } jig_res_usize;
    \\typedef struct { uint16_t err; bool val; } jig_res_bool;
    \\typedef struct { uint16_t err; jig_handle_t val; } jig_res_handle;
    \\typedef struct { uint16_t err; uint8_t _pad; } jig_res_void;
    \\typedef struct { bool is_some; int64_t val; } jig_opt_i64;
    \\typedef struct { bool is_some; uint8_t val; } jig_opt_u8;
    \\typedef struct { bool is_some; bool val; } jig_opt_bool;
    \\
    \\static inline void jig_panic(const char* msg, const char* file, uint32_t line) {
    \\    fprintf(stderr, "jig panic at %s:%u: %s\n", file, line, msg);
    \\    exit(134);
    \\}
    \\static inline void jig_println_i64(int64_t v) { printf("%lld\n", (long long)v); }
    \\static inline void jig_print_i64(int64_t v) { printf("%lld", (long long)v); }
    \\static inline void jig_println_str(jig_slice_u8_const s) { fwrite(s.ptr, 1, s.len, stdout); fputc('\n', stdout); }
    \\static inline void jig_print_str(jig_slice_u8_const s) { fwrite(s.ptr, 1, s.len, stdout); }
    \\static inline jig_slice_u8_const jig_cstr(const char* s) { jig_slice_u8_const r = { (const uint8_t*)s, strlen(s) }; return r; }
    \\static inline void* jig_alloc_bytes(size_t n) { void* p = malloc(n ? n : 1); if (!p) jig_panic("out of memory", "jig_rt.h", 40); return p; }
    \\static inline void jig_free_bytes(void* p) { free(p); }
    \\
    \\static inline int64_t jig_add_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    int64_t d; if (__builtin_add_overflow(a, b, &d)) jig_panic("integer overflow", f, l); return d;
    \\}
    \\static inline int64_t jig_sub_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    int64_t d; if (__builtin_sub_overflow(a, b, &d)) jig_panic("integer overflow", f, l); return d;
    \\}
    \\static inline int64_t jig_mul_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    int64_t d; if (__builtin_mul_overflow(a, b, &d)) jig_panic("integer overflow", f, l); return d;
    \\}
    \\static inline int64_t jig_div_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    if (b == 0) jig_panic("division by zero", f, l);
    \\    if (a == INT64_MIN && b == -1) jig_panic("signed division overflow", f, l);
    \\    return a / b;
    \\}
    \\static inline int64_t jig_mod_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    if (b == 0) jig_panic("division by zero", f, l);
    \\    if (a == INT64_MIN && b == -1) jig_panic("signed division overflow", f, l);
    \\    return a % b;
    \\}
    \\static inline int64_t jig_shl_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    if ((uint64_t)b >= 64u) jig_panic("shift out of bounds", f, l);
    \\    return (int64_t)((uint64_t)a << (uint64_t)b);
    \\}
    \\static inline int64_t jig_shr_i64(int64_t a, int64_t b, const char* f, uint32_t l) {
    \\    if ((uint64_t)b >= 64u) jig_panic("shift out of bounds", f, l);
    \\    return a >> (uint64_t)b;
    \\}
    \\static inline size_t jig_check_idx(size_t idx, size_t len, const char* f, uint32_t l) {
    \\    if (idx >= len) jig_panic("slice index out of bounds", f, l);
    \\    return idx;
    \\}
    \\
    \\#define JIG_DEFINE_ARENA(NAME, T) \
    \\typedef struct { uint32_t gen; bool alive; T value; } NAME##_slot; \
    \\typedef struct { NAME##_slot* slots; uint32_t* free_list; size_t len; size_t cap; size_t free_len; size_t free_cap; size_t live; } NAME; \
    \\static inline NAME NAME##_init(void) { NAME a = { NULL, NULL, 0, 0, 0, 0, 0 }; return a; } \
    \\static inline void NAME##_deinit(NAME* a) { free(a->slots); free(a->free_list); a->slots = NULL; a->free_list = NULL; a->len = a->cap = a->free_len = a->free_cap = a->live = 0; } \
    \\static inline jig_res_handle NAME##_alloc(NAME* a, T v) { \
    \\    uint32_t idx; \
    \\    if (a->free_len > 0) { \
    \\        idx = a->free_list[--a->free_len]; \
    \\        a->slots[idx].value = v; \
    \\        a->slots[idx].alive = true; \
    \\    } else { \
    \\        if (a->len == a->cap) { \
    \\            size_t nc = a->cap ? a->cap * 2 : 8; \
    \\            NAME##_slot* ns = (NAME##_slot*)realloc(a->slots, nc * sizeof(NAME##_slot)); \
    \\            if (!ns) { jig_res_handle r = { 1, { 0, 0 } }; return r; } \
    \\            a->slots = ns; a->cap = nc; \
    \\        } \
    \\        idx = (uint32_t)a->len++; \
    \\        a->slots[idx].gen = 1; \
    \\        a->slots[idx].alive = true; \
    \\        a->slots[idx].value = v; \
    \\    } \
    \\    a->live++; \
    \\    jig_res_handle r = { 0, { idx, a->slots[idx].gen } }; return r; \
    \\} \
    \\static inline bool NAME##_isAlive(const NAME* a, jig_handle_t h) { \
    \\    return h.gen != 0 && h.index < a->len && a->slots[h.index].alive && a->slots[h.index].gen == h.gen; \
    \\} \
    \\static inline bool NAME##_remove(NAME* a, jig_handle_t h) { \
    \\    if (!NAME##_isAlive(a, h)) return false; \
    \\    a->slots[h.index].alive = false; \
    \\    uint32_t ng = a->slots[h.index].gen + 1; \
    \\    a->slots[h.index].gen = (ng == 0) ? 1 : ng; \
    \\    if (a->free_len == a->free_cap) { \
    \\        size_t nc = a->free_cap ? a->free_cap * 2 : 8; \
    \\        uint32_t* nf = (uint32_t*)realloc(a->free_list, nc * sizeof(uint32_t)); \
    \\        if (!nf) jig_panic("out of memory", "jig_rt.h", 95); \
    \\        a->free_list = nf; a->free_cap = nc; \
    \\    } \
    \\    a->free_list[a->free_len++] = h.index; \
    \\    a->live--; \
    \\    return true; \
    \\} \
    \\static inline bool NAME##_set(NAME* a, jig_handle_t h, T v) { \
    \\    if (!NAME##_isAlive(a, h)) return false; \
    \\    a->slots[h.index].value = v; \
    \\    return true; \
    \\} \
    \\static inline T* NAME##_get(NAME* a, jig_handle_t h) { \
    \\    if (!NAME##_isAlive(a, h)) return NULL; \
    \\    return &a->slots[h.index].value; \
    \\} \
    \\static inline size_t NAME##_len(const NAME* a) { return a->live; }
    \\
    \\#endif /* JIG_RT_H */
    \\
;

const VarInfo = struct {
    name: []const u8,
    is_inout_ptr: bool = false,
    is_arena: bool = false,
    arena_c_type: []const u8 = "",
    arena_elem_type: []const u8 = "",
    type_name: []const u8 = "",
    is_slice: bool = false,
    is_array: bool = false,
    array_len: usize = 0,
    is_err_union: bool = false,
    is_struct: bool = false,
};

const ImportBundle = struct {
    alias: []const u8,
    mod: jir.JirModule,
    imports: []const ast.ImportDecl,
};

const C11Ctx = struct {
    allocator: std.mem.Allocator,
    source_file: []const u8,
    mod_prefix: []const u8,
    jm: *const jir.JirModule,
    imports: []const ast.ImportDecl,
    import_bundles: []const ImportBundle,
    enums: std.StringHashMap(ast.EnumDecl),
    structs: std.StringHashMap(ast.StructDecl),
    arena_types: std.StringHashMap(void),
    arena_decls: *std.ArrayList(u8),
    extra_types: *std.ArrayList(u8),
    emitted_res_types: *std.StringHashMap(void),
    generic_defs: std.StringHashMap(ast.FnDecl),
    emitted_generics: *std.StringHashMap(void),
    generic_code: *std.ArrayList(u8),
    fn_param_modes: std.StringHashMap([]const ast.Param),
    fn_err_ret: std.StringHashMap(bool),
    error_tags: *std.StringHashMap(u16),
    next_err_tag: *u16,
    tmp_counter: *usize,
    cur_fn_is_err: bool = false,
    cur_ret_c_type: []const u8 = "void",
    vars: std.ArrayList(VarInfo),
    active_type_map: std.StringHashMap([]const u8),

    fn findVar(self: *const C11Ctx, name: []const u8) ?VarInfo {
        var i: usize = self.vars.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.vars.items[i].name, name)) return self.vars.items[i];
        }
        return null;
    }

    fn internErrTag(self: *C11Ctx, tag: []const u8) !u16 {
        if (self.error_tags.get(tag)) |id| return id;
        const id = self.next_err_tag.*;
        self.next_err_tag.* += 1;
        try self.error_tags.put(tag, id);
        return id;
    }

    fn ensureArenaType(self: *C11Ctx, elem_name: []const u8) ![]const u8 {
        const c_name = try std.fmt.allocPrint(self.allocator, "JigArena_{s}", .{elem_name});
        if (!self.arena_types.contains(c_name)) {
            try self.arena_types.put(c_name, {});
            const elem_c = try self.mapPrimOrNamed(elem_name);
            try self.arena_decls.writer().print("JIG_DEFINE_ARENA({s}, {s})\n", .{ c_name, elem_c });
        }
        return c_name;
    }

    fn mapPrimOrNamed(self: *const C11Ctx, raw_name: []const u8) ![]const u8 {
        if (self.active_type_map.get(raw_name)) |mapped| {
            return try self.mapPrimOrNamed(mapped);
        }
        if (std.mem.eql(u8, raw_name, "void")) return "void";
        if (std.mem.eql(u8, raw_name, "bool")) return "bool";
        if (std.mem.eql(u8, raw_name, "i8")) return "int8_t";
        if (std.mem.eql(u8, raw_name, "i16")) return "int16_t";
        if (std.mem.eql(u8, raw_name, "i32")) return "int32_t";
        if (std.mem.eql(u8, raw_name, "i64")) return "int64_t";
        if (std.mem.eql(u8, raw_name, "i128")) return "__int128";
        if (std.mem.eql(u8, raw_name, "u8")) return "uint8_t";
        if (std.mem.eql(u8, raw_name, "u16")) return "uint16_t";
        if (std.mem.eql(u8, raw_name, "u32")) return "uint32_t";
        if (std.mem.eql(u8, raw_name, "u64")) return "uint64_t";
        if (std.mem.eql(u8, raw_name, "u128")) return "unsigned __int128";
        if (std.mem.eql(u8, raw_name, "usize")) return "size_t";
        if (std.mem.eql(u8, raw_name, "isize")) return "ptrdiff_t";
        if (std.mem.eql(u8, raw_name, "f32")) return "float";
        if (std.mem.eql(u8, raw_name, "f64")) return "double";
        if (std.mem.eql(u8, raw_name, "str")) return "jig_slice_u8_const";
        if (std.mem.indexOfScalar(u8, raw_name, '.')) |dot| {
            const alias = raw_name[0..dot];
            const sym = raw_name[dot + 1 ..];
            return try std.fmt.allocPrint(self.allocator, "{s}__{s}", .{ alias, sym });
        }
        return raw_name;
    }

    fn typeExprToC(self: *C11Ctx, te: *const ast.TypeExpr) ![]const u8 {
        return switch (te.kind) {
            .primitive, .named => try self.mapPrimOrNamed(te.name),
            .slice => blk: {
                const elem = if (te.inner) |inn| inn.name else "u8";
                if (te.is_const) {
                    if (std.mem.eql(u8, elem, "u8")) break :blk "jig_slice_u8_const";
                    if (std.mem.eql(u8, elem, "i64")) break :blk "jig_slice_i64_const";
                    if (std.mem.eql(u8, elem, "i32")) break :blk "jig_slice_i32_const";
                    if (std.mem.eql(u8, elem, "u32")) break :blk "jig_slice_u32_const";
                    if (std.mem.eql(u8, elem, "usize")) break :blk "jig_slice_usize_const";
                    if (std.mem.eql(u8, elem, "bool")) break :blk "jig_slice_bool_const";
                } else {
                    if (std.mem.eql(u8, elem, "u8")) break :blk "jig_slice_u8";
                    if (std.mem.eql(u8, elem, "i64")) break :blk "jig_slice_i64";
                    if (std.mem.eql(u8, elem, "i32")) break :blk "jig_slice_i32";
                    if (std.mem.eql(u8, elem, "u32")) break :blk "jig_slice_u32";
                    if (std.mem.eql(u8, elem, "usize")) break :blk "jig_slice_usize";
                    if (std.mem.eql(u8, elem, "bool")) break :blk "jig_slice_bool";
                }
                const ec = try self.mapPrimOrNamed(elem);
                break :blk try std.fmt.allocPrint(self.allocator, "struct {{ {s}{s}* ptr; size_t len; }}", .{ if (te.is_const) "const " else "", ec });
            },
            .optional => blk: {
                const elem = if (te.inner) |inn| inn.name else "i64";
                if (std.mem.eql(u8, elem, "i64")) break :blk "jig_opt_i64";
                if (std.mem.eql(u8, elem, "u8")) break :blk "jig_opt_u8";
                if (std.mem.eql(u8, elem, "bool")) break :blk "jig_opt_bool";
                const ec = try self.mapPrimOrNamed(elem);
                break :blk try std.fmt.allocPrint(self.allocator, "struct {{ bool is_some; {s} val; }}", .{ec});
            },
            .error_union => blk: {
                const inn = te.inner orelse break :blk "jig_res_void";
                if (inn.kind == .handle) break :blk "jig_res_handle";
                if (std.mem.eql(u8, inn.name, "void")) break :blk "jig_res_void";
                if (std.mem.eql(u8, inn.name, "i64")) break :blk "jig_res_i64";
                if (std.mem.eql(u8, inn.name, "u8")) break :blk "jig_res_u8";
                if (std.mem.eql(u8, inn.name, "u32")) break :blk "jig_res_u32";
                if (std.mem.eql(u8, inn.name, "u64")) break :blk "jig_res_u64";
                if (std.mem.eql(u8, inn.name, "i32")) break :blk "jig_res_i32";
                if (std.mem.eql(u8, inn.name, "usize")) break :blk "jig_res_usize";
                if (std.mem.eql(u8, inn.name, "bool")) break :blk "jig_res_bool";
                const ic = try self.mapPrimOrNamed(inn.name);
                const rname = try std.fmt.allocPrint(self.allocator, "jig_res_{s}", .{ic});
                if (!self.emitted_res_types.contains(rname)) {
                    try self.emitted_res_types.put(rname, {});
                    try self.extra_types.writer().print("typedef struct {{ uint16_t err; {s} val; }} {s};\n", .{ ic, rname });
                }
                break :blk rname;
            },
            .handle => "jig_handle_t",
            .arena => blk: {
                const elem = if (te.inner) |inn| inn.name else "int64_t";
                break :blk try self.ensureArenaType(elem);
            },
            .array => blk: {
                const elem = if (te.inner) |inn| try self.typeExprToC(inn) else "int64_t";
                break :blk elem;
            },
        };
    }

    fn fnSym(self: *const C11Ctx, name: []const u8) ![]const u8 {
        if (std.mem.eql(u8, name, "main") and self.mod_prefix.len == 0) return "jig_user_main";
        var out = std.ArrayList(u8).init(self.allocator);
        if (self.mod_prefix.len > 0 and std.mem.indexOfScalar(u8, name, '.') == null) {
            try out.appendSlice(self.mod_prefix);
            try out.appendSlice("__");
        }
        for (name) |ch| {
            if (ch == '.') {
                try out.appendSlice("__");
            } else {
                try out.append(ch);
            }
        }
        return out.toOwnedSlice();
    }
};

pub fn emitC11Module(
    allocator: std.mem.Allocator,
    jm: *const jir.JirModule,
    imports: []const ast.ImportDecl,
) ![]const u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.writeAll(jig_rt_header);

    var arena_decls = std.ArrayList(u8).init(allocator);
    var extra_types = std.ArrayList(u8).init(allocator);
    var emitted_res_types = std.StringHashMap(void).init(allocator);
    var emitted_generics = std.StringHashMap(void).init(allocator);
    var generic_code = std.ArrayList(u8).init(allocator);
    var types_out = std.ArrayList(u8).init(allocator);
    var body = std.ArrayList(u8).init(allocator);
    const bw = body.writer();
    var error_tags = std.StringHashMap(u16).init(allocator);
    var next_err_tag: u16 = 1;
    var tmp_counter: usize = 0;

    // Load transitive imports recursively in post-order (deduped for diamond graphs)
    var bundles = std.ArrayList(ImportBundle).init(allocator);
    var seen_paths = std.StringHashMap(void).init(allocator);
    const Loader = struct {
        fn visit(
            alloc: std.mem.Allocator,
            parent_file: []const u8,
            imps: []const ast.ImportDecl,
            out_bundles: *std.ArrayList(ImportBundle),
            seen: *std.StringHashMap(void),
        ) !void {
            const pdir = std.fs.path.dirname(parent_file) orelse ".";
            for (imps) |imp| {
                const imp_path = std.fs.path.resolve(alloc, &[_][]const u8{ pdir, imp.path }) catch continue;
                if (seen.contains(imp_path)) continue;
                try seen.put(imp_path, {});
                const imp_src = std.fs.cwd().readFileAlloc(alloc, imp_path, 8 * 1024 * 1024) catch continue;
                var dummy = diag.DiagList.init(alloc);
                var ip = parser.Parser.init(alloc, imp_path, imp_src, &dummy) catch continue;
                const imod = ip.parseModule() catch continue;
                try visit(alloc, imp_path, imod.imports, out_bundles, seen);
                const ijm = jir.lowerFromAst(alloc, &imod) catch continue;
                try out_bundles.append(.{ .alias = imp.alias, .mod = ijm, .imports = imod.imports });
            }
        }
    };
    try Loader.visit(allocator, jm.source_file, imports, &bundles, &seen_paths);

    // Collect error sets
    for (jm.error_sets) |es| {
        for (es.tags) |t| {
            if (!error_tags.contains(t)) {
                try error_tags.put(t, next_err_tag);
                next_err_tag += 1;
            }
        }
    }

    // Helper to build a C11Ctx for a module
    const buildCtx = struct {
        fn make(
            alloc: std.mem.Allocator,
            prefix: []const u8,
            mod: *const jir.JirModule,
            imps: []const ast.ImportDecl,
            all_bundles: []const ImportBundle,
            a_decls: *std.ArrayList(u8),
            ex_types: *std.ArrayList(u8),
            em_res: *std.StringHashMap(void),
            em_gen: *std.StringHashMap(void),
            gen_code: *std.ArrayList(u8),
            e_tags: *std.StringHashMap(u16),
            n_tag: *u16,
            tc: *usize,
        ) !C11Ctx {
            var enums = std.StringHashMap(ast.EnumDecl).init(alloc);
            for (mod.enums) |ed| try enums.put(ed.name, ed);
            var structs = std.StringHashMap(ast.StructDecl).init(alloc);
            for (mod.structs) |sd| try structs.put(sd.name, sd);
            var fn_err = std.StringHashMap(bool).init(alloc);
            var gen_defs = std.StringHashMap(ast.FnDecl).init(alloc);
            var param_modes = std.StringHashMap([]const ast.Param).init(alloc);
            for (mod.impls) |im| {
                try fn_err.put(im.name, im.ret_type.kind == .error_union);
                try param_modes.put(im.name, im.params);
                if (im.generic_param != null or im.generic_params.len > 0) {
                    try gen_defs.put(im.name, im);
                }
            }
            return .{
                .allocator = alloc,
                .source_file = mod.source_file,
                .mod_prefix = prefix,
                .jm = mod,
                .imports = imps,
                .import_bundles = all_bundles,
                .enums = enums,
                .structs = structs,
                .arena_types = std.StringHashMap(void).init(alloc),
                .arena_decls = a_decls,
                .extra_types = ex_types,
                .emitted_res_types = em_res,
                .generic_defs = gen_defs,
                .emitted_generics = em_gen,
                .generic_code = gen_code,
                .fn_param_modes = param_modes,
                .fn_err_ret = fn_err,
                .error_tags = e_tags,
                .next_err_tag = n_tag,
                .tmp_counter = tc,
                .vars = std.ArrayList(VarInfo).init(alloc),
                .active_type_map = std.StringHashMap([]const u8).init(alloc),
            };
        }
    }.make;

    // Emit imported modules' types & functions first
    for (bundles.items) |*b| {
        var ictx = try buildCtx(allocator, b.alias, &b.mod, b.imports, bundles.items, &arena_decls, &extra_types, &emitted_res_types, &emitted_generics, &generic_code, &error_tags, &next_err_tag, &tmp_counter);
        try emitModuleTypes(types_out.writer(), &ictx);
        try emitModuleConsts(bw, &ictx);
        try emitModuleDecls(bw, &ictx);
    }

    var ctx = try buildCtx(allocator, "", jm, imports, bundles.items, &arena_decls, &extra_types, &emitted_res_types, &emitted_generics, &generic_code, &error_tags, &next_err_tag, &tmp_counter);
    try emitModuleTypes(types_out.writer(), &ctx);
    try emitModuleConsts(bw, &ctx);
    try emitModuleDecls(bw, &ctx);

    // Emit C entry point `main()`
    var main_is_err = false;
    var has_main = false;
    for (jm.impls) |im| {
        if (std.mem.eql(u8, im.name, "main")) {
            has_main = true;
            main_is_err = (im.ret_type.kind == .error_union);
        }
    }
    if (has_main) {
        try bw.writeAll("\nint main(void) {\n");
        if (main_is_err) {
            try bw.writeAll("    jig_res_void r = jig_user_main();\n    if (r.err != 0) jig_panic(\"unhandled error in main\", \"main.jig\", 1);\n");
        } else {
            try bw.writeAll("    jig_user_main();\n");
        }
        try bw.writeAll("    return 0;\n}\n");
    }

    // Strict C11 declaration order: user types -> dynamic res/arena typedefs -> generic specializations -> module bodies
    try w.writeAll(types_out.items);
    try w.writeAll(extra_types.items);
    try w.writeAll(arena_decls.items);
    try w.writeAll(generic_code.items);
    try w.writeAll(body.items);
    return out.toOwnedSlice();
}

fn emitModuleTypes(w: anytype, ctx: *C11Ctx) !void {
    // Enums
    for (ctx.jm.enums) |ed| {
        const cname = if (ctx.mod_prefix.len > 0)
            try std.fmt.allocPrint(ctx.allocator, "{s}__{s}", .{ ctx.mod_prefix, ed.name })
        else
            ed.name;
        var has_payload = false;
        for (ed.variants) |v| {
            if (v.payload_type != null) has_payload = true;
        }
        if (!has_payload) {
            try w.print("typedef enum {{\n", .{});
            for (ed.variants, 0..) |v, idx| {
                if (v.discr_expr) |de| {
                    try w.print("    {s}_{s} = ", .{ cname, v.name });
                    try emitExpr(w, de, ctx);
                    try w.writeAll(",\n");
                } else {
                    try w.print("    {s}_{s} = {d},\n", .{ cname, v.name, idx });
                }
            }
            try w.print("}} {s};\n", .{cname});
        } else {
            try w.print("typedef enum {{\n", .{});
            for (ed.variants, 0..) |v, idx| {
                try w.print("    {s}_tag_{s} = {d},\n", .{ cname, v.name, idx });
            }
            try w.print("}} {s}_tag;\ntypedef struct {{\n    {s}_tag tag;\n    union {{\n", .{ cname, cname });
            for (ed.variants) |v| {
                if (v.payload_type) |pt| {
                    const tc = try ctx.typeExprToC(pt);
                    try w.print("        {s} {s};\n", .{ tc, v.name });
                }
            }
            try w.writeAll("    } data;\n} ");
            try w.print("{s};\n", .{cname});
        }
    }

    // Structs (skip generic structs until specialized)
    for (ctx.jm.structs) |sd| {
        if (sd.generic_param != null or sd.generic_params.len > 0) continue;
        const cname = if (ctx.mod_prefix.len > 0)
            try std.fmt.allocPrint(ctx.allocator, "{s}__{s}", .{ ctx.mod_prefix, sd.name })
        else
            sd.name;
        try w.print("typedef struct {s} {s};\nstruct {s} {{\n", .{ cname, cname, cname });
        for (sd.fields) |f| {
            if (f.type_expr.kind == .array) {
                const elem_c = if (f.type_expr.inner) |inn| try ctx.typeExprToC(inn) else "int64_t";
                const n = f.type_expr.array_len orelse 0;
                try w.print("    {s} {s}[{d}];\n", .{ elem_c, f.name, n });
            } else {
                const fc = try ctx.typeExprToC(f.type_expr);
                try w.print("    {s} {s};\n", .{ fc, f.name });
            }
        }
        try w.writeAll("};\n");
    }
}

fn emitModuleConsts(w: anytype, ctx: *C11Ctx) !void {
    for (ctx.jm.consts) |c| {
        const cname = if (ctx.mod_prefix.len > 0)
            try std.fmt.allocPrint(ctx.allocator, "{s}__{s}", .{ ctx.mod_prefix, c.name })
        else
            c.name;
        const tc = if (c.type_expr) |te| try ctx.typeExprToC(te) else "int64_t";
        try w.print("static const {s} {s} = ", .{ tc, cname });
        try emitExpr(w, c.value, ctx);
        try w.writeAll(";\n");
    }
    for (ctx.jm.unsafe_globals) |gv| {
        const tc = if (gv.type_expr) |te| try ctx.typeExprToC(te) else "int64_t";
        try w.print("static {s} {s} = ", .{ tc, gv.name });
        try emitExpr(w, gv.value, ctx);
        try w.writeAll(";\n");
    }
}

fn emitModuleDecls(w: anytype, ctx: *C11Ctx) !void {
    // Extern C FFI declarations (T20.2)
    for (ctx.jm.externs) |ex| {
        const ret_c = try ctx.typeExprToC(ex.ret_type);
        try w.print("extern {s} {s}(", .{ ret_c, ex.name });
        for (ex.params, 0..) |p, pi| {
            if (pi > 0) try w.writeAll(", ");
            const pt = try ctx.typeExprToC(p.type_expr);
            try w.print("{s} {s}", .{ pt, p.name });
        }
        try w.writeAll(");\n");
    }
    // Forward declarations for non-generic impls
    for (ctx.jm.impls) |im| {
        if (im.generic_param != null or im.generic_params.len > 0) continue;
        try emitFnHeader(w, &im, ctx);
        try w.writeAll(";\n");
    }
    // Definitions
    for (ctx.jm.impls) |im| {
        if (im.generic_param != null or im.generic_params.len > 0) continue;
        try emitFnDef(w, &im, ctx);
    }
}

fn emitFnHeader(w: anytype, im: *const ast.FnDecl, ctx: *C11Ctx) !void {
    const ret_c = try ctx.typeExprToC(im.ret_type);
    const sym = try ctx.fnSym(im.name);
    try w.print("static {s} {s}(", .{ ret_c, sym });
    for (im.params, 0..) |p, idx| {
        if (idx > 0) try w.writeAll(", ");
        const pt = try ctx.typeExprToC(p.type_expr);
        if (p.mode == .inout) {
            try w.print("{s}* {s}", .{ pt, p.name });
        } else {
            try w.print("{s} {s}", .{ pt, p.name });
        }
    }
    if (im.params.len == 0) try w.writeAll("void");
    try w.writeByte(')');
}

fn emitFnDef(w: anytype, im: *const ast.FnDecl, ctx: *C11Ctx) !void {
    const saved_vars_len = ctx.vars.items.len;
    const saved_err = ctx.cur_fn_is_err;
    const saved_ret = ctx.cur_ret_c_type;
    defer {
        ctx.vars.shrinkRetainingCapacity(saved_vars_len);
        ctx.cur_fn_is_err = saved_err;
        ctx.cur_ret_c_type = saved_ret;
    }

    ctx.cur_fn_is_err = (im.ret_type.kind == .error_union);
    ctx.cur_ret_c_type = try ctx.typeExprToC(im.ret_type);

    for (im.params) |p| {
        try ctx.vars.append(.{
            .name = p.name,
            .is_inout_ptr = (p.mode == .inout),
            .is_arena = (p.type_expr.kind == .arena),
            .arena_elem_type = if (p.type_expr.kind == .arena and p.type_expr.inner != null) p.type_expr.inner.?.name else "",
            .arena_c_type = if (p.type_expr.kind == .arena and p.type_expr.inner != null) try ctx.ensureArenaType(p.type_expr.inner.?.name) else "",
            .type_name = p.type_expr.name,
            .is_slice = (p.type_expr.kind == .slice),
            .is_struct = ctx.structs.contains(p.type_expr.name),
        });
    }

    try w.writeByte('\n');
    try emitFnHeader(w, im, ctx);
    try w.writeAll(" {\n");
    for (im.body) |st| {
        try emitStmt(w, st, ctx, 4);
    }
    if (ctx.cur_fn_is_err and std.mem.eql(u8, ctx.cur_ret_c_type, "jig_res_void")) {
        try w.writeAll("    jig_res_void _jig_ok_ret = { 0, 0 }; return _jig_ok_ret;\n");
    }
    try w.writeAll("}\n");
}

fn writeIndent(w: anytype, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try w.writeByte(' ');
}

fn emitStmt(w: anytype, st: *const ast.Stmt, ctx: *C11Ctx, indent: usize) anyerror!void {
    switch (st.*) {
        .let_stmt => |ls| {
            try emitLineDirective(w, ls.span, ctx);
            try writeIndent(w, indent);
            try emitLocalDecl(w, ls.name, ls.type_expr, ls.value, ctx, false);
        },
        .var_stmt => |vs| {
            try emitLineDirective(w, vs.span, ctx);
            try writeIndent(w, indent);
            try emitLocalDecl(w, vs.name, vs.type_expr, vs.value, ctx, true);
        },
        .assign_stmt => |as| {
            try emitLineDirective(w, as.span, ctx);
            try writeIndent(w, indent);
            try emitExpr(w, as.target, ctx);
            const op_s = switch (as.op) {
                .assign => " = ",
                .add_assign => " += ",
                .sub_assign => " -= ",
                .mul_assign => " *= ",
                .div_assign => " /= ",
            };
            try w.writeAll(op_s);
            try emitExpr(w, as.value, ctx);
            try w.writeAll(";\n");
        },
        .if_stmt => |is| {
            try emitLineDirective(w, is.span, ctx);
            try writeIndent(w, indent);
            try w.writeAll("if (");
            try emitExpr(w, is.cond, ctx);
            try w.writeAll(") {\n");
            for (is.then_block) |b| try emitStmt(w, b, ctx, indent + 4);
            try writeIndent(w, indent);
            if (is.else_block.len > 0) {
                try w.writeAll("} else {\n");
                for (is.else_block) |b| try emitStmt(w, b, ctx, indent + 4);
                try writeIndent(w, indent);
            }
            try w.writeAll("}\n");
        },
        .while_stmt => |ws| {
            try emitLineDirective(w, ws.span, ctx);
            try writeIndent(w, indent);
            try w.writeAll("while (");
            try emitExpr(w, ws.cond, ctx);
            try w.writeAll(") {\n");
            for (ws.body) |b| try emitStmt(w, b, ctx, indent + 4);
            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
        .return_stmt => |rs| {
            try emitLineDirective(w, rs.span, ctx);
            try writeIndent(w, indent);
            if (rs.value) |rv| {
                if (ctx.cur_fn_is_err) {
                    if (rv.* == .error_val) {
                        const tid = try ctx.internErrTag(rv.error_val.name);
                        try w.print("return ({s}){{ .err = {d} }};\n", .{ ctx.cur_ret_c_type, tid });
                    } else {
                        try w.print("return ({s}){{ .err = 0, .val = ", .{ctx.cur_ret_c_type});
                        try emitExpr(w, rv, ctx);
                        try w.writeAll(" };\n");
                    }
                } else {
                    try w.writeAll("return ");
                    try emitExpr(w, rv, ctx);
                    try w.writeAll(";\n");
                }
            } else {
                if (ctx.cur_fn_is_err and std.mem.eql(u8, ctx.cur_ret_c_type, "jig_res_void")) {
                    try w.writeAll("return (jig_res_void){ 0, 0 };\n");
                } else {
                    try w.writeAll("return;\n");
                }
            }
        },
        .break_stmt => {
            try writeIndent(w, indent);
            try w.writeAll("break;\n");
        },
        .continue_stmt => {
            try writeIndent(w, indent);
            try w.writeAll("continue;\n");
        },
        .unsafe_block => |ub| {
            for (ub.body) |b| try emitStmt(w, b, ctx, indent);
        },
        .block_stmt => |bs| {
            try writeIndent(w, indent);
            try w.writeAll("{\n");
            for (bs.stmts) |b| try emitStmt(w, b, ctx, indent + 4);
            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
        .assert_stmt => |as| {
            try emitLineDirective(w, as.span, ctx);
            try writeIndent(w, indent);
            try w.writeAll("if (!(");
            try emitExpr(w, as.cond, ctx);
            try w.print(")) jig_panic(\"assertion failed\", \"{s}\", {d});\n", .{ as.span.file, as.span.start_line });
        },
        .expr_stmt => |es| {
            try emitLineDirective(w, es.span, ctx);
            try writeIndent(w, indent);
            try emitExpr(w, es.expr, ctx);
            try w.writeAll(";\n");
        },
        .match_stmt => |ms| {
            try writeIndent(w, indent);
            const tmp = ctx.tmp_counter.*;
            ctx.tmp_counter.* += 1;
            try w.print("/* match */ {{\n", .{});
            try writeIndent(w, indent + 4);
            try w.print("__typeof__(", .{});
            try emitExpr(w, ms.subject, ctx);
            try w.print(") _msub_{d} = ", .{tmp});
            try emitExpr(w, ms.subject, ctx);
            try w.writeAll(";\n");
            for (ms.arms, 0..) |arm, idx| {
                try writeIndent(w, indent + 4);
                try w.writeAll(if (idx == 0) "if (" else "else if (");
                try emitMatchCond(w, tmp, arm.pattern, ctx);
                try w.writeAll(") {\n");
                for (arm.body_stmts) |bs| try emitStmt(w, bs, ctx, indent + 8);
                try writeIndent(w, indent + 4);
                try w.writeAll("}\n");
            }
            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
    }
}

fn emitLocalDecl(
    w: anytype,
    name: []const u8,
    te_opt: ?*const ast.TypeExpr,
    val: *const ast.Expr,
    ctx: *C11Ctx,
    is_mut: bool,
) !void {
    _ = is_mut;
    var vi: VarInfo = .{ .name = name };
    if (te_opt) |te| {
        if (te.kind == .array) {
            const elem_c = if (te.inner) |inn| try ctx.typeExprToC(inn) else "int64_t";
            const n = te.array_len orelse 0;
            vi.is_array = true;
            vi.array_len = n;
            try ctx.vars.append(vi);
            try w.print("{s} {s}[{d}] = {{", .{ elem_c, name, n });
            if (val.* == .array_lit) {
                for (val.array_lit.elems, 0..) |el, idx| {
                    if (idx > 0) try w.writeAll(", ");
                    try emitExpr(w, el, ctx);
                }
            }
            try w.writeAll("};\n");
            return;
        }
        if (te.kind == .arena) {
            const elem_name = if (te.inner) |inn| inn.name else "int64_t";
            const ac = try ctx.ensureArenaType(elem_name);
            vi.is_arena = true;
            vi.arena_c_type = ac;
            vi.arena_elem_type = elem_name;
            try ctx.vars.append(vi);
            try w.print("{s} {s} = {s}_init();\n", .{ ac, name, ac });
            return;
        }
        const tc = try ctx.typeExprToC(te);
        vi.type_name = te.name;
        vi.is_slice = (te.kind == .slice);
        vi.is_struct = ctx.structs.contains(te.name);
        try ctx.vars.append(vi);
        try w.print("{s} {s} = ", .{ tc, name });
        // Handle `try expr` producing unwrapped value
        if (val.* == .try_expr) {
            const tmp = ctx.tmp_counter.*;
            ctx.tmp_counter.* += 1;
            try w.print("({{ __typeof__(", .{});
            try emitExpr(w, val.try_expr.operand, ctx);
            try w.print(") _tr_{d} = ", .{tmp});
            try emitExpr(w, val.try_expr.operand, ctx);
            try w.print("; if (_tr_{d}.err != 0) return ({s}){{ .err = _tr_{d}.err }}; _tr_{d}.val; }});\n", .{ tmp, ctx.cur_ret_c_type, tmp, tmp });
            return;
        }
        try emitExpr(w, val, ctx);
        try w.writeAll(";\n");
        return;
    }
    if (val.* == .ident) {
        if (ctx.findVar(val.ident.name)) |rhs_vi| {
            vi.is_slice = rhs_vi.is_slice;
            vi.is_array = rhs_vi.is_array;
            vi.array_len = rhs_vi.array_len;
        }
    }
    try ctx.vars.append(vi);
    try w.print("__typeof__(", .{});
    try emitExpr(w, val, ctx);
    try w.print(") {s} = ", .{name});
    try emitExpr(w, val, ctx);
    try w.writeAll(";\n");
}

fn emitLineDirective(w: anytype, sp: diag.Span, ctx: *const C11Ctx) !void {
    if (sp.start_line > 0) {
        const f = if (sp.file.len > 0) sp.file else ctx.source_file;
        try w.print("#line {d} \"{s}\"\n", .{ sp.start_line, f });
    }
}

fn emitMatchCond(w: anytype, tmp: usize, pat: ast.MatchPattern, ctx: *C11Ctx) !void {
    _ = ctx;
    switch (pat.kind) {
        .wildcard => try w.writeAll("1"),
        .bool_lit => try w.writeAll(if (pat.bool_val) "1" else "0"),
        .int_lit => try w.print("_msub_{d} == {d}", .{ tmp, pat.int_val }),
        .variant => try w.print("1 /* .{s} */", .{pat.variant_name}),
    }
}

fn emitExpr(w: anytype, e: *const ast.Expr, ctx: *C11Ctx) anyerror!void {
    switch (e.*) {
        .int_lit => |il| try w.writeAll(il.raw),
        .float_lit => |fl| try w.writeAll(fl.raw),
        .bool_lit => |bl| try w.writeAll(if (bl.value) "true" else "false"),
        .null_lit => try w.writeAll("NULL"),
        .string_lit => |sl| try w.print("jig_cstr({s})", .{sl.raw}),
        .result_ref => try w.writeAll("_result"),
        .old_expr => |oe| try emitExpr(w, oe.inner, ctx),
        .error_val => |ev| {
            const tid = try ctx.internErrTag(ev.name);
            try w.print("({s}){{ .err = {d} }}", .{ ctx.cur_ret_c_type, tid });
        },
        .ident => |id| {
            if (ctx.findVar(id.name)) |vi| {
                if (vi.is_inout_ptr) {
                    try w.print("(*{s})", .{id.name});
                    return;
                }
            }
            try w.writeAll(id.name);
        },
        .as_expr => |ae| {
            const tc = try ctx.typeExprToC(ae.target);
            try w.print("(({s})(", .{tc});
            try emitExpr(w, ae.value, ctx);
            try w.writeAll("))");
        },
        .unary => |u| {
            const op_s = switch (u.op) {
                .neg => "-",
                .not => "!",
                .bit_not => "~",
            };
            try w.print("({s}(", .{op_s});
            try emitExpr(w, u.operand, ctx);
            try w.writeAll("))");
        },
        .binary => |b| {
            switch (b.op) {
                .add => {
                    try w.writeAll("jig_add_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .sub => {
                    try w.writeAll("jig_sub_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .mul => {
                    try w.writeAll("jig_mul_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .div => {
                    try w.writeAll("jig_div_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .mod => {
                    try w.writeAll("jig_mod_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .shl => {
                    try w.writeAll("jig_shl_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .shr => {
                    try w.writeAll("jig_shr_i64((int64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll("), (int64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.print("), \"{s}\", {d})", .{ b.span.file, b.span.start_line });
                },
                .add_wrap => {
                    try w.writeAll("((int64_t)((uint64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll(") + (uint64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.writeAll(")))");
                },
                .sub_wrap => {
                    try w.writeAll("((int64_t)((uint64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll(") - (uint64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.writeAll(")))");
                },
                .mul_wrap => {
                    try w.writeAll("((int64_t)((uint64_t)(");
                    try emitExpr(w, b.left, ctx);
                    try w.writeAll(") * (uint64_t)(");
                    try emitExpr(w, b.right, ctx);
                    try w.writeAll(")))");
                },
                else => {
                    const op_s = switch (b.op) {
                        .or_op => "||",
                        .and_op => "&&",
                        .eq => "==",
                        .ne => "!=",
                        .lt => "<",
                        .le => "<=",
                        .gt => ">",
                        .ge => ">=",
                        .bit_and => "&",
                        .bit_or => "|",
                        .bit_xor => "^",
                        else => "+",
                    };
                    try w.writeByte('(');
                    try emitExpr(w, b.left, ctx);
                    try w.print(" {s} ", .{op_s});
                    try emitExpr(w, b.right, ctx);
                    try w.writeByte(')');
                },
            }
        },
        .field => |f| {
            if (f.object.* == .ident) {
                if (ctx.findVar(f.object.ident.name)) |vi| {
                    if (vi.is_inout_ptr) {
                        try w.print("{s}->{s}", .{ f.object.ident.name, f.name });
                        return;
                    }
                }
            }
            try emitExpr(w, f.object, ctx);
            try w.print(".{s}", .{f.name});
        },
        .index => |ix| {
            if (ix.object.* == .ident) {
                if (ctx.findVar(ix.object.ident.name)) |vi| {
                    if (vi.is_slice) {
                        try w.print("{s}.ptr[jig_check_idx((size_t)(", .{ix.object.ident.name});
                        try emitExpr(w, ix.idx, ctx);
                        try w.print("), {s}.len, \"{s}\", {d})]", .{ ix.object.ident.name, ix.span.file, ix.span.start_line });
                        return;
                    }
                    if (vi.is_array) {
                        try w.print("{s}[jig_check_idx((size_t)(", .{ix.object.ident.name});
                        try emitExpr(w, ix.idx, ctx);
                        try w.print("), {d}, \"{s}\", {d})]", .{ vi.array_len, ix.span.file, ix.span.start_line });
                        return;
                    }
                }
            }
            try emitExpr(w, ix.object, ctx);
            try w.writeByte('[');
            try emitExpr(w, ix.idx, ctx);
            try w.writeByte(']');
        },
        .slice_expr => |se| {
            const is_arr = (se.object.* == .ident and ctx.findVar(se.object.ident.name) != null and ctx.findVar(se.object.ident.name).?.is_array);
            try w.writeAll("({ size_t _ss = (size_t)(");
            try emitExpr(w, se.start, ctx);
            try w.writeAll("); size_t _se = (size_t)(");
            try emitExpr(w, se.end, ctx);
            try w.writeAll("); ");
            if (is_arr) {
                try w.writeAll("(jig_slice_i64_const){ ");
                try emitExpr(w, se.object, ctx);
                try w.writeAll(" + _ss, _se - _ss }; })");
            } else {
                try w.writeAll("(jig_slice_u8_const){ ");
                try emitExpr(w, se.object, ctx);
                try w.writeAll(".ptr + _ss, _se - _ss }; })");
            }
        },
        .struct_init => |si| {
            const cname = try ctx.mapPrimOrNamed(si.type_name);
            try w.print("({s}){{", .{cname});
            for (si.fields, 0..) |fi, idx| {
                if (idx > 0) try w.writeAll(", ");
                try w.print(".{s} = ", .{fi.name});
                try emitExpr(w, fi.value, ctx);
            }
            try w.writeByte('}');
        },
        .array_lit => |al| {
            try w.writeByte('{');
            for (al.elems, 0..) |el, idx| {
                if (idx > 0) try w.writeAll(", ");
                try emitExpr(w, el, ctx);
            }
            try w.writeByte('}');
        },
        .try_expr => |te| {
            const tmp = ctx.tmp_counter.*;
            ctx.tmp_counter.* += 1;
            try w.writeAll("({ __typeof__(");
            try emitExpr(w, te.operand, ctx);
            try w.print(") _tr_{d} = ", .{tmp});
            try emitExpr(w, te.operand, ctx);
            try w.print("; if (_tr_{d}.err != 0) return ({s}){{ .err = _tr_{d}.err }}; _tr_{d}.val; }})", .{ tmp, ctx.cur_ret_c_type, tmp, tmp });
        },
        .catch_expr => |ce| {
            const tmp = ctx.tmp_counter.*;
            ctx.tmp_counter.* += 1;
            try w.writeAll("({ __typeof__(");
            try emitExpr(w, ce.operand, ctx);
            try w.print(") _ce_{d} = ", .{tmp});
            try emitExpr(w, ce.operand, ctx);
            try w.print("; (_ce_{d}.err == 0) ? _ce_{d}.val : (", .{ tmp, tmp });
            if (ce.fallback_expr) |fe| {
                try emitExpr(w, fe, ctx);
            } else {
                try w.writeAll("0");
            }
            try w.writeAll("); })");
        },
        .variant_lit => |vl| {
            if (vl.payload) |pl| {
                // Tagged enum literal — find owning enum
                var found_en: ?ast.EnumDecl = null;
                var eit = ctx.enums.valueIterator();
                while (eit.next()) |ed| {
                    for (ed.variants) |v| {
                        if (std.mem.eql(u8, v.name, vl.variant_name)) found_en = ed.*;
                    }
                }
                if (found_en) |ed| {
                    try w.print("({s}){{ .tag = {s}_tag_{s}, .data = {{ .{s} = ", .{ ed.name, ed.name, vl.variant_name, vl.variant_name });
                    try emitExpr(w, pl, ctx);
                    try w.writeAll(" } }");
                } else {
                    try emitExpr(w, pl, ctx);
                }
            } else {
                var found_en: ?ast.EnumDecl = null;
                var eit = ctx.enums.valueIterator();
                while (eit.next()) |ed| {
                    for (ed.variants) |v| {
                        if (std.mem.eql(u8, v.name, vl.variant_name)) found_en = ed.*;
                    }
                }
                if (found_en) |ed| {
                    var has_pl = false;
                    for (ed.variants) |v| if (v.payload_type != null) { has_pl = true; };
                    if (has_pl) {
                        try w.print("({s}){{ .tag = {s}_tag_{s} }}", .{ ed.name, ed.name, vl.variant_name });
                    } else {
                        try w.print("{s}_{s}", .{ ed.name, vl.variant_name });
                    }
                } else {
                    try w.print("0 /* .{s} */", .{vl.variant_name});
                }
            }
        },
        .match_expr => |me| {
            // Simple expression match lowering
            if (me.arms.len == 0) {
                try w.writeAll("0");
                return;
            }
            const tmp = ctx.tmp_counter.*;
            ctx.tmp_counter.* += 1;
            try w.writeAll("({ __typeof__(");
            try emitExpr(w, me.subject, ctx);
            try w.print(") _mx_{d} = ", .{tmp});
            try emitExpr(w, me.subject, ctx);
            try w.writeAll("; ");
            for (me.arms, 0..) |arm, idx| {
                const is_last = (idx + 1 == me.arms.len);
                if (arm.pattern.kind == .variant) {
                    var found_en: ?ast.EnumDecl = null;
                    var has_pl = false;
                    var eit = ctx.enums.valueIterator();
                    while (eit.next()) |ed| {
                        for (ed.variants) |v| {
                            if (std.mem.eql(u8, v.name, arm.pattern.variant_name)) {
                                found_en = ed.*;
                                for (ed.variants) |vv| if (vv.payload_type != null) { has_pl = true; };
                            }
                        }
                    }
                    if (!is_last) {
                        if (found_en) |ed| {
                            if (has_pl) {
                                try w.print("(_mx_{d}.tag == {s}_tag_{s}) ? (", .{ tmp, ed.name, arm.pattern.variant_name });
                            } else {
                                try w.print("(_mx_{d} == {s}_{s}) ? (", .{ tmp, ed.name, arm.pattern.variant_name });
                            }
                        } else {
                            try w.writeAll("(1) ? (");
                        }
                        if (arm.pattern.binding_name) |bn| {
                            try w.print("({{ __typeof__(_mx_{d}.data.{s}) {s} = _mx_{d}.data.{s}; ", .{ tmp, arm.pattern.variant_name, bn, tmp, arm.pattern.variant_name });
                            if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                            try w.writeAll("; })");
                        } else {
                            if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                        }
                        try w.writeAll(") : ");
                    } else {
                        if (arm.pattern.binding_name) |bn| {
                            try w.print("({{ __typeof__(_mx_{d}.data.{s}) {s} = _mx_{d}.data.{s}; ", .{ tmp, arm.pattern.variant_name, bn, tmp, arm.pattern.variant_name });
                            if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                            try w.writeAll("; })");
                        } else {
                            if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                        }
                    }
                } else if (!is_last) {
                    if (arm.pattern.kind == .int_lit) {
                        try w.print("(_mx_{d} == {d}) ? (", .{ tmp, arm.pattern.int_val });
                    } else if (arm.pattern.kind == .bool_lit) {
                        try w.print("(_mx_{d} == {s}) ? (", .{ tmp, if (arm.pattern.bool_val) "true" else "false" });
                    } else {
                        try w.writeAll("(1) ? (");
                    }
                    if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                    try w.writeAll(") : ");
                } else {
                    if (arm.body_expr) |be| try emitExpr(w, be, ctx) else try w.writeAll("0");
                }
            }
            try w.writeAll("; })");
        },
        .call => |c| {
            // Built-in printing helpers
            if (std.mem.eql(u8, c.callee, "println_i64") or std.mem.eql(u8, c.callee, "print_i64") or
                std.mem.eql(u8, c.callee, "println_str") or std.mem.eql(u8, c.callee, "print_str"))
            {
                try w.print("jig_{s}(", .{c.callee});
                for (c.args, 0..) |a, idx| {
                    if (idx > 0) try w.writeAll(", ");
                    try emitExpr(w, a, ctx);
                }
                try w.writeByte(')');
                return;
            }
            // Method call on Arena variable (`arena.alloc(...)`, `arena.remove(...)`, etc.)
            if (std.mem.indexOfScalar(u8, c.callee, '.')) |dot| {
                const obj_name = c.callee[0..dot];
                const meth = c.callee[dot + 1 ..];
                if (ctx.findVar(obj_name)) |vi| {
                    if (vi.is_arena) {
                        try w.print("{s}_{s}(&{s}", .{ vi.arena_c_type, meth, obj_name });
                        for (c.args) |a| {
                            try w.writeAll(", ");
                            try emitExpr(w, a, ctx);
                        }
                        try w.writeByte(')');
                        return;
                    }
                }
            }
            // On-demand generic specialization when type_arg or type_args are present
            var sym = try ctx.fnSym(c.callee);
            const targs_slice: []const []const u8 = if (c.type_args.len > 0)
                c.type_args
            else if (c.type_arg) |ta|
                &[_][]const u8{ta}
            else
                &.{};

            if (targs_slice.len > 0) {
                if (ctx.generic_defs.get(c.callee)) |gdef| {
                    var mbuf = std.ArrayList(u8).init(ctx.allocator);
                    try mbuf.appendSlice(sym);
                    for (targs_slice) |ta| {
                        try mbuf.appendSlice("__");
                        try mbuf.appendSlice(ta);
                    }
                    const spec_sym = try mbuf.toOwnedSlice();
                    if (!ctx.emitted_generics.contains(spec_sym)) {
                        try ctx.emitted_generics.put(spec_sym, {});
                        const saved_tm = ctx.active_type_map;
                        defer ctx.active_type_map = saved_tm;
                        var new_tm = std.StringHashMap([]const u8).init(ctx.allocator);
                        if (gdef.generic_params.len > 0) {
                            for (gdef.generic_params, 0..) |gp, gi| {
                                if (gi < targs_slice.len) try new_tm.put(gp.name, targs_slice[gi]);
                            }
                        } else if (gdef.generic_param) |gp| {
                            if (targs_slice.len > 0) try new_tm.put(gp.name, targs_slice[0]);
                        }
                        ctx.active_type_map = new_tm;
                        var gmod = gdef;
                        gmod.name = spec_sym;
                        gmod.generic_param = null;
                        gmod.generic_params = &.{};
                        try emitFnDef(ctx.generic_code.writer(), &gmod, ctx);
                    }
                    sym = spec_sym;
                }
            }

            try w.print("{s}(", .{sym});
            const pmodes = ctx.fn_param_modes.get(c.callee);
            for (c.args, 0..) |a, idx| {
                if (idx > 0) try w.writeAll(", ");
                if (pmodes) |pm| {
                    if (idx < pm.len and pm[idx].mode == .inout) {
                        try w.writeByte('&');
                        try emitExpr(w, a, ctx);
                        continue;
                    }
                    if (idx < pm.len and pm[idx].type_expr.kind == .slice and pm[idx].type_expr.is_const) {
                        const tc = try ctx.typeExprToC(pm[idx].type_expr);
                        try w.print("({s}){{ ", .{tc});
                        try emitExpr(w, a, ctx);
                        try w.writeAll(".ptr, ");
                        try emitExpr(w, a, ctx);
                        try w.writeAll(".len }");
                        continue;
                    }
                }
                try emitExpr(w, a, ctx);
            }
            try w.writeByte(')');
        },
    }
}

/// Compiles generated C11 source to a native executable using system `cc` (zero Zig dependency).
pub fn compileCToExe(allocator: std.mem.Allocator, c_path: []const u8, out_exe: []const u8) !void {
    const argv = [_][]const u8{
        "cc",
        "-std=c11",
        "-O2",
        "-Wall",
        "-Wextra",
        "-Wno-unused-parameter",
        "-fwrapv",
        "-fno-strict-aliasing",
        c_path,
        "-o",
        out_exe,
    };
    var child = std.process.Child.init(&argv, allocator);
    child.stderr_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const stderr_buf = try child.stderr.?.readToEndAlloc(allocator, 256 * 1024);
    defer allocator.free(stderr_buf);
    const term = try child.wait();
    switch (term) {
        .Exited => |code| if (code != 0) {
            std.debug.print("cc failed (exit {d}):\n{s}\n", .{ code, stderr_buf });
            return error.CCompileFailed;
        },
        else => return error.CCompileFailed,
    }
}

test "M19 T19.1: jig_rt.h compiles cleanly under cc -std=c11 -Wall -Wextra -Werror" {
    const alloc = std.testing.allocator;
    const tmp_c = "/tmp/jig_rt_selftest.c";
    const tmp_bin = "/tmp/jig_rt_selftest_bin";
    const src = jig_rt_header ++
        \\typedef struct { int64_t val; } JigNode;
        \\JIG_DEFINE_ARENA(JigArena_Node, JigNode)
        \\int main(void) {
        \\    JigArena_Node a = JigArena_Node_init();
        \\    JigNode n = { 42 };
        \\    jig_res_handle h = JigArena_Node_alloc(&a, n);
        \\    if (h.err != 0 || !JigArena_Node_isAlive(&a, h.val)) return 1;
        \\    JigArena_Node_remove(&a, h.val);
        \\    if (JigArena_Node_isAlive(&a, h.val)) return 2;
        \\    JigArena_Node_deinit(&a);
        \\    return 0;
        \\}
        \\
    ;
    try std.fs.cwd().writeFile(.{ .sub_path = tmp_c, .data = src });
    defer std.fs.cwd().deleteFile(tmp_c) catch {};
    defer std.fs.cwd().deleteFile(tmp_bin) catch {};
    try compileCToExe(alloc, tmp_c, tmp_bin);
    var child = std.process.Child.init(&[_][]const u8{tmp_bin}, alloc);
    try child.spawn();
    const term = try child.wait();
    try std.testing.expectEqual(@as(u8, 0), term.Exited);
}
