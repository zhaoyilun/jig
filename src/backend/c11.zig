const std = @import("std");
const mono = @import("../mono.zig");
const borrow_check = @import("../borrow_check.zig");
const vcgen = @import("../smt/vcgen.zig");
const tir = @import("../tir.zig");
const types = @import("../types.zig");

pub var global_freestanding: bool = false;
pub var global_wasm32: bool = false;
pub var global_target_triple: ?[]const u8 = null;
pub var global_cpu: ?[]const u8 = null;
pub var global_cc: ?[]const u8 = null;
pub var global_lto: bool = false;
pub var global_debug_info: bool = false;
pub const EmitMode = enum { exe, static_lib, shared_lib, obj };
pub var global_emit_mode: EmitMode = .exe;
pub var global_export_fns: []const []const u8 = &.{};
pub var global_extra_links: []const []const u8 = &.{};
pub var global_link_libs: []const []const u8 = &.{};

pub const CodegenStats = tir.CodegenStats;
pub var global_opt_level: tir.OptLevel = .safe;
pub var global_proved_sites: vcgen.ProvedSiteSet = .{};
pub var last_codegen_stats: CodegenStats = .{};

/// Minimal freestanding C11 runtime header (`jig_rt.h`) per Spec 07 §3.3.
/// Mirrors `stdlib/arena.zig` generational slot/free-list logic identically.
pub const jig_rt_header: []const u8 =
    \\#ifndef JIG_RT_H
    \\#define JIG_RT_H
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\#ifndef JIG_FREESTANDING
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#endif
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
    \\#ifdef JIG_FREESTANDING
    \\static inline void jig_panic(const char* msg, const char* file, uint32_t line) {
    \\    (void)msg; (void)file; (void)line;
    \\    for (;;) {}
    \\}
    \\static inline void jig_m_panic_at(const char* msg, const char* file, uint32_t line) {
    \\    jig_panic(msg, file, line);
    \\}
    \\#else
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
    \\#endif /* JIG_FREESTANDING */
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

/// Minimal portable C11 runtime helpers shared by MonoTirModule-lowered C11 output.
const jig_mono_rt_c: []const u8 =
    \\#if defined(__GNUC__) || defined(__clang__)
    \\#define JIG_COLD_NORETURN __attribute__((cold, noreturn, noinline))
    \\#define JIG_UNLIKELY(x) __builtin_expect(!!(x), 0)
    \\#define JIG_ASSUME(cond) do { if (!(cond)) __builtin_unreachable(); } while (0)
    \\#define JIG_ATTR_PURE __attribute__((pure))
    \\#define JIG_ATTR_CONST __attribute__((const))
    \\#else
    \\#define JIG_COLD_NORETURN _Noreturn
    \\#define JIG_UNLIKELY(x) (x)
    \\#define JIG_ASSUME(cond) ((void)(cond))
    \\#define JIG_ATTR_PURE
    \\#define JIG_ATTR_CONST
    \\#endif
    \\#ifdef JIG_FREESTANDING
    \\static JIG_COLD_NORETURN void jig_m_panic(const char* msg) {
    \\    (void)msg;
    \\    for (;;) {}
    \\}
    \\#else
    \\static JIG_COLD_NORETURN void jig_m_panic_at(const char* msg, const char* file, uint32_t line) {
    \\    jig_panic(msg, file, line);
    \\    exit(134);
    \\}
    \\static JIG_COLD_NORETURN void jig_m_panic(const char* msg) {
    \\    fprintf(stderr, "jig panic: %s\n", msg ? msg : "trap");
    \\    exit(134);
    \\}
    \\#endif
    \\static inline int64_t jig_m_add_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (JIG_UNLIKELY(__builtin_add_overflow(a, b, &d))) jig_m_panic("integer overflow");
    \\    return d;
    \\}
    \\static inline int64_t jig_m_sub_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (JIG_UNLIKELY(__builtin_sub_overflow(a, b, &d))) jig_m_panic("integer overflow");
    \\    return d;
    \\}
    \\static inline int64_t jig_m_mul_i64(int64_t a, int64_t b) {
    \\    int64_t d;
    \\    if (JIG_UNLIKELY(__builtin_mul_overflow(a, b, &d))) jig_m_panic("integer overflow");
    \\    return d;
    \\}
    \\static inline int64_t jig_m_div_i64(int64_t a, int64_t b) {
    \\    if (JIG_UNLIKELY(b == 0 || (a == INT64_MIN && b == -1))) jig_m_panic("division trap");
    \\    return a / b;
    \\}
    \\static inline int64_t jig_m_mod_i64(int64_t a, int64_t b) {
    \\    if (JIG_UNLIKELY(b == 0 || (a == INT64_MIN && b == -1))) jig_m_panic("division trap");
    \\    return a % b;
    \\}
    \\static inline int64_t jig_m_shl_i64(int64_t a, int64_t b) {
    \\    if (JIG_UNLIKELY((uint64_t)b >= 64u)) jig_m_panic("shift out of bounds");
    \\    return (int64_t)((uint64_t)a << (uint64_t)b);
    \\}
    \\static inline int64_t jig_m_shr_i64(int64_t a, int64_t b) {
    \\    if (JIG_UNLIKELY((uint64_t)b >= 64u)) jig_m_panic("shift out of bounds");
    \\    return a >> (uint64_t)b;
    \\}
    \\static inline int64_t jig_m_shr_u64(uint64_t a, uint64_t b) {
    \\    if (JIG_UNLIKELY(b >= 64u)) jig_m_panic("shift out of bounds");
    \\    return (int64_t)(a >> b);
    \\}
    \\static inline int64_t jig_m_check_bounds(int64_t idx, int64_t len) {
    \\    if (JIG_UNLIKELY((uint64_t)idx >= (uint64_t)len)) jig_m_panic("slice index out of bounds");
    \\    return idx;
    \\}
    \\static inline void jig_m_check_subslice(int64_t start, int64_t end, int64_t len) {
    \\    if (JIG_UNLIKELY((uint64_t)start > (uint64_t)end || (uint64_t)end > (uint64_t)len)) jig_m_panic("subslice out of bounds");
    \\}
    \\static inline int64_t jig_m_assume_bounds(int64_t idx, int64_t len) {
    \\    JIG_ASSUME((uint64_t)idx < (uint64_t)len);
    \\    return idx;
    \\}
    \\#if defined(__GNUC__) || defined(__clang__)
    \\typedef uint8_t  jig_v16u8 __attribute__((vector_size(16)));
    \\typedef uint32_t jig_v4u32 __attribute__((vector_size(16)));
    \\typedef int32_t  jig_v4i32 __attribute__((vector_size(16)));
    \\typedef float    jig_v4f32 __attribute__((vector_size(16)));
    \\typedef int64_t  jig_v2i64 __attribute__((vector_size(16)));
    \\typedef uint64_t jig_v2u64 __attribute__((vector_size(16)));
    \\#endif
    \\#if !defined(JIG_WASM32) && !defined(JIG_FREESTANDING)
    \\extern uint8_t  jig_simd_mem_eql(const uint8_t* a, size_t alen, const uint8_t* b, size_t blen);
    \\extern size_t   jig_simd_mem_copy(uint8_t* dst, size_t dlen, const uint8_t* src, size_t slen);
    \\extern void     jig_simd_mem_set(uint8_t* dst, size_t dlen, uint8_t val);
    \\extern int64_t  jig_simd_mem_index_of_byte(const uint8_t* s, size_t slen, uint8_t needle);
    \\extern size_t   jig_simd_mem_count_byte(const uint8_t* s, size_t slen, uint8_t needle);
    \\extern size_t   jig_simd_xor_bytes(uint8_t* dst, size_t dlen, const uint8_t* src, size_t slen);
    \\extern uint64_t jig_simd_sum_u8(const uint8_t* s, size_t slen);
    \\extern int64_t  jig_simd_dot_i64(const int64_t* a, size_t alen, const int64_t* b, size_t blen);
    \\extern float    jig_simd_dot_f32(const float* a, size_t alen, const float* b, size_t blen);
    \\extern uint32_t jig_simd_crc32_ieee(const uint8_t* data, size_t len);
    \\extern void     jig_simd_sha256_compress(uint32_t h[8], const uint8_t* block, size_t blen);
    \\#endif
    \\static inline int64_t jig_m_assume_nonzero_i64(int64_t d) {
    \\    JIG_ASSUME(d != 0);
    \\    return d;
    \\}
    \\static inline uint64_t jig_m_assume_nonzero_u64(uint64_t d) {
    \\    JIG_ASSUME(d != 0u);
    \\    return d;
    \\}
    \\#ifdef JIG_FREESTANDING
    \\static inline void println_i64(int64_t v) { (void)v; }
    \\static inline void print_i64(int64_t v) { (void)v; }
    \\static inline void println_str(const char* s) { (void)s; }
    \\static inline void print_str(const char* s) { (void)s; }
    \\static inline void jig_println_str_slice(const uint8_t* s) { (void)s; }
    \\static inline void jig_print_str_slice(const uint8_t* s) { (void)s; }
    \\#else
    \\static inline void println_i64(int64_t v) { printf("%lld\n", (long long)v); }
    \\static inline void print_i64(int64_t v) { printf("%lld", (long long)v); }
    \\static inline void println_str(const char* s) { puts(s ? s : ""); }
    \\static inline void print_str(const char* s) { if (s) fputs(s, stdout); }
    \\static inline void jig_println_str_slice(const uint8_t* s) { if (s) { const uint8_t* p = *(const uint8_t* const*)s; size_t n = *(const size_t*)(s + sizeof(void*)); if (p && n) fwrite(p, 1, n, stdout); } fputc('\n', stdout); }
    \\static inline void jig_print_str_slice(const uint8_t* s) { if (s) { const uint8_t* p = *(const uint8_t* const*)s; size_t n = *(const size_t*)(s + sizeof(void*)); if (p && n) fwrite(p, 1, n, stdout); } }
    \\#endif
    \\#define JIG_DEF_I(name, T, minv) \
    \\  static inline T jig_m_add_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_add_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_sub_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_sub_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_mul_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_mul_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_div_##name(T a, T b) { if (JIG_UNLIKELY(b == 0)) jig_m_panic("division by zero"); if (JIG_UNLIKELY(a == (minv) && b == -1)) jig_m_panic("integer overflow"); return (T)(a / b); } \
    \\  static inline T jig_m_mod_##name(T a, T b) { if (JIG_UNLIKELY(b == 0)) jig_m_panic("division by zero"); if (JIG_UNLIKELY(a == (minv) && b == -1)) jig_m_panic("integer overflow"); return (T)(a % b); }
    \\#define JIG_DEF_U(name, T) \
    \\  static inline T jig_m_add_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_add_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_sub_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_sub_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_mul_##name(T a, T b) { T r; if (JIG_UNLIKELY(__builtin_mul_overflow(a, b, &r))) jig_m_panic("integer overflow"); return r; } \
    \\  static inline T jig_m_div_##name(T a, T b) { if (JIG_UNLIKELY(b == 0)) jig_m_panic("division by zero"); return (T)(a / b); } \
    \\  static inline T jig_m_mod_##name(T a, T b) { if (JIG_UNLIKELY(b == 0)) jig_m_panic("division by zero"); return (T)(a % b); }
    \\JIG_DEF_I(i8, int8_t, INT8_MIN)
    \\JIG_DEF_I(i16, int16_t, INT16_MIN)
    \\JIG_DEF_I(i32, int32_t, INT32_MIN)
    \\JIG_DEF_U(u8, uint8_t)
    \\JIG_DEF_U(u16, uint16_t)
    \\JIG_DEF_U(u32, uint32_t)
    \\JIG_DEF_U(u64, uint64_t)
    \\static inline void println_bool(int64_t v) { puts(v ? "true" : "false"); }
    \\typedef struct {
    \\    uint8_t* slots; uint32_t* gens; uint8_t* alive; uint32_t* free_list;
    \\    size_t elem_size; size_t cap; size_t len; size_t free_top;
    \\} JigDynArena;
    \\static inline void* jig_m_arena_init(size_t elem_size, size_t cap) {
    \\    if (cap == 0) cap = 16;
    \\    JigDynArena* a = (JigDynArena*)calloc(1, sizeof(JigDynArena));
    \\    if (!a) jig_m_panic("oom");
    \\    a->elem_size = elem_size ? elem_size : 8;
    \\    a->cap = cap;
    \\    a->slots = (uint8_t*)calloc(cap, a->elem_size);
    \\    a->gens = (uint32_t*)calloc(cap, sizeof(uint32_t));
    \\    a->alive = (uint8_t*)calloc(cap, sizeof(uint8_t));
    \\    a->free_list = (uint32_t*)calloc(cap, sizeof(uint32_t));
    \\    if (!a->slots || !a->gens || !a->alive || !a->free_list) jig_m_panic("oom");
    \\    for (size_t i = 0; i < cap; i++) a->free_list[i] = (uint32_t)(cap - 1 - i);
    \\    a->free_top = cap;
    \\    return a;
    \\}
    \\static inline uint64_t jig_m_arena_alloc(void* ap, const void* val_ptr) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    if (!a) jig_m_panic("arena null");
    \\    if (a->free_top == 0) {
    \\        size_t old_cap = a->cap;
    \\        size_t new_cap = old_cap ? old_cap * 2 : 16;
    \\        uint8_t* ns = (uint8_t*)realloc(a->slots, new_cap * a->elem_size);
    \\        uint32_t* ng = (uint32_t*)realloc(a->gens, new_cap * sizeof(uint32_t));
    \\        uint8_t* na = (uint8_t*)realloc(a->alive, new_cap * sizeof(uint8_t));
    \\        uint32_t* nf = (uint32_t*)realloc(a->free_list, new_cap * sizeof(uint32_t));
    \\        if (!ns || !ng || !na || !nf) jig_m_panic("oom");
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
    \\static inline void jig_m_arena_get_opt(void* ap, uint64_t h, void* out_opt) {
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
    \\static inline int64_t jig_m_arena_set(void* ap, uint64_t h, const void* val_ptr) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    if (!a || idx >= a->cap || !a->alive[idx] || a->gens[idx] != gen) return 0;
    \\    if (val_ptr) memcpy(a->slots + (size_t)idx * a->elem_size, val_ptr, a->elem_size);
    \\    return 1;
    \\}
    \\static inline int64_t jig_m_arena_remove(void* ap, uint64_t h) {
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
    \\static inline int64_t jig_m_arena_is_alive(void* ap, uint64_t h) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    uint32_t idx = (uint32_t)(h & 0xFFFFFFFFu);
    \\    uint32_t gen = (uint32_t)(h >> 32);
    \\    return (a && idx < a->cap && a->alive[idx] && a->gens[idx] == gen) ? 1 : 0;
    \\}
    \\static inline int64_t jig_m_arena_len(void* ap) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    return a ? (int64_t)a->len : 0;
    \\}
    \\static inline void jig_m_arena_deinit(void* ap) {
    \\    JigDynArena* a = (JigDynArena*)ap;
    \\    if (!a) return;
    \\    free(a->slots); free(a->gens); free(a->alive); free(a->free_list); free(a);
    \\}
    \\extern int64_t jig_vec_with_capacity(void* out_v, size_t cap, size_t elem_size);
    \\extern void jig_vec_deinit(void* v);
    \\extern void jig_vec_clear(void* v);
    \\extern void jig_vec_truncate(void* v, size_t new_len);
    \\extern int64_t jig_vec_u8_push(void* v, uint8_t item);
    \\extern void jig_vec_u8_pop(void* v, void* out_opt);
    \\extern int64_t jig_vec_u8_append_slice(void* v, const void* src_sl);
    \\extern void jig_vec_as_slice(const void* v, void* out_sl);
    \\extern int64_t jig_vec_i64_push(void* v, int64_t item);
    \\extern void jig_vec_i64_pop(void* v, void* out_opt);
    \\extern int64_t jig_vec_i64_get(const void* v, size_t idx);
    \\extern void jig_vec_i64_set(void* v, size_t idx, int64_t val);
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

fn intCType(suf: []const u8) []const u8 {
    if (std.mem.eql(u8, suf, "i8")) return "int8_t";
    if (std.mem.eql(u8, suf, "i16")) return "int16_t";
    if (std.mem.eql(u8, suf, "i32")) return "int32_t";
    if (std.mem.eql(u8, suf, "u8")) return "uint8_t";
    if (std.mem.eql(u8, suf, "u16")) return "uint16_t";
    if (std.mem.eql(u8, suf, "u32")) return "uint32_t";
    if (std.mem.eql(u8, suf, "u64")) return "uint64_t";
    return "int64_t";
}

const HoistedSliceInfo = struct {
    is_scalar: bool,
    is_const: bool,
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
    fn_map: std.StringHashMap(*const tir.TirFn),
    hoisted_slices: std.AutoHashMap(tir.LocalId, HoistedSliceInfo),
    promoted_scalars: std.AutoHashMap(tir.LocalId, void),
    tmp_counter: usize = 0,
    stats: CodegenStats = .{},

    fn freshTmp(self: *Ctx) usize {
        const id = self.tmp_counter;
        self.tmp_counter += 1;
        return id;
    }

    fn layoutOf(self: *const Ctx, ty: types.TypeId) ?mono.TypeLayout {
        for (self.mono_mod.layouts) |lay| {
            if (lay.ty == ty) return lay;
        }
        return null;
    }

    fn typeSize(self: *const Ctx, ty: types.TypeId) u64 {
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

    fn fieldOffset(self: *const Ctx, agg_ty: types.TypeId, field_name: []const u8) u64 {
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

fn cScalarType(ty: types.TypeId, pool: *const types.TypePool) []const u8 {
    return switch (pool.get(ty)) {
        .struct_type => |st| if (st.layout_kind == .packed_bits) cScalarType(st.packed_backing orelse types.u64_ty, pool) else "uint64_t",
        .void_type, .never_type => "void",
        .bool_type => "uint8_t",
        .int_type => |im| if (im.is_signed) switch (im.effectiveBits()) {
            8 => "int8_t",
            16 => "int16_t",
            32 => "int32_t",
            else => "int64_t",
        } else switch (im.effectiveBits()) {
            8 => "uint8_t",
            16 => "uint16_t",
            32 => "uint32_t",
            else => "uint64_t",
        },
        .float_type => |fm| if (fm.bits == 32) "float" else "double",
        .arena => "void*",
        .handle => "uint64_t",
        .anyopaque_type => "void",
        .raw_ptr => "void*",
        else => "uint64_t",
    };
}

fn sanitizeSym(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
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

fn isEntryFn(f: *const tir.TirFn, mono_mod: *const mono.MonoTirModule) bool {
    return global_emit_mode == .exe and mono_mod.entry_fn.len > 0 and std.mem.eql(u8, f.name, mono_mod.entry_fn);
}

fn findExportedTirFn(mono_mod: *const mono.MonoTirModule, exp_name: []const u8) ?*const tir.TirFn {
    for (mono_mod.functions) |*f| {
        if (std.mem.eql(u8, f.name, exp_name)) return f;
        // Mangled form `_J<modlen><mod><fnlen><fn>`
        if (f.name.len > exp_name.len and std.mem.endsWith(u8, f.name, exp_name)) {
            const prev = f.name[f.name.len - exp_name.len - 1];
            if (prev >= '0' and prev <= '9') {
                var d_end = f.name.len - exp_name.len;
                var val: usize = 0;
                var mul: usize = 1;
                while (d_end > 2 and f.name[d_end - 1] >= '0' and f.name[d_end - 1] <= '9') {
                    d_end -= 1;
                    val += (f.name[d_end] - '0') * mul;
                    mul *= 10;
                }
                if (val == exp_name.len) return f;
            }
        }
    }
    return null;
}

fn usesHiddenSret(f: *const tir.TirFn, mono_mod: *const mono.MonoTirModule, pool: *const types.TypePool) bool {
    return !isEntryFn(f, mono_mod) and isAggType(f.ret_ty, pool);
}

fn operandMatchesLocalBase(op: tir.Operand, loc_id: tir.LocalId) bool {
    return switch (op) {
        .copy, .move_sink => |p| p.local == loc_id and p.projections.len == 0,
        else => false,
    };
}

/// Returns true if `op` reads or escapes the slice header `{ptr, len}` of `loc_id`
/// directly (rather than indexing an element via `_sdN[idx]`).
fn operandEscapesSlice(op: tir.Operand, loc_id: tir.LocalId) bool {
    return switch (op) {
        .copy, .move_sink => |p| p.local == loc_id and (p.projections.len == 0 or p.projections[0] != .index),
        else => false,
    };
}

/// Returns true iff `loc_id` is never overwritten, address-taken, subsliced, copied,
/// passed to a call, or otherwise escaped via `_sN` inside `f`, so every element access
/// in `f` goes strictly through hoisted `_sdN[idx]` (preserving ISO C11 §6.7.3.1 `restrict`).
fn isSliceSafeForRestrictHoist(f: *const tir.TirFn, loc_id: tir.LocalId) bool {
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            switch (st) {
                .assign => |a| {
                    if (a.dst.local == loc_id and (a.dst.projections.len == 0 or a.dst.projections[0] != .index)) return false;
                    switch (a.src) {
                        .use => |op| if (operandEscapesSlice(op, loc_id)) return false,
                        .unary => |u| if (operandEscapesSlice(u.operand, loc_id)) return false,
                        .binary => |b| if (operandEscapesSlice(b.left, loc_id) or operandEscapesSlice(b.right, loc_id)) return false,
                        .cast => |c| if (operandEscapesSlice(c.operand, loc_id)) return false,
                        .slice_len => |pl| if (pl.local == loc_id and pl.projections.len != 0) return false,
                        .subslice => |ss| if (operandEscapesSlice(ss.base, loc_id) or operandEscapesSlice(ss.start, loc_id) or operandEscapesSlice(ss.end, loc_id)) return false,
                        .aggregate_struct => |ag| for (ag.fields) |fld| {
                            if (operandEscapesSlice(fld, loc_id)) return false;
                        },
                        .aggregate_array => |ag| for (ag.elems) |el| {
                            if (operandEscapesSlice(el, loc_id)) return false;
                        },
                        .aggregate_enum => |ag| if (ag.payload) |pl| {
                            if (operandEscapesSlice(pl, loc_id)) return false;
                        },
                        .opt_some => |os| if (operandEscapesSlice(os.val, loc_id)) return false,
                        .opt_is_some => |op| if (operandEscapesSlice(op, loc_id)) return false,
                        .opt_unwrap => |ou| if (operandEscapesSlice(ou.opt, loc_id)) return false,
                        .err_ok => |eo| if (operandEscapesSlice(eo.val, loc_id)) return false,
                        .err_is_ok => |op| if (operandEscapesSlice(op, loc_id)) return false,
                        .err_unwrap_val => |eu| if (operandEscapesSlice(eu.union_val, loc_id)) return false,
                        .err_unwrap_tag => |op| if (operandEscapesSlice(op, loc_id)) return false,
                        .err_wrap_tag => |ew| if (operandEscapesSlice(ew.tag_op, loc_id)) return false,
                        .enum_tag => |op| if (operandEscapesSlice(op, loc_id)) return false,
                        .enum_payload => |ep| if (operandEscapesSlice(ep.val, loc_id)) return false,
                        .bit_builtin => |bbu| if (operandEscapesSlice(bbu.operand, loc_id)) return false,
                        .addr_of => |ao| if (ao.place.local == loc_id) return false,
                        .ptr_deref => |pd| if (operandEscapesSlice(pd.ptr, loc_id)) return false,
                        .ptr_arith => |pa| if (operandEscapesSlice(pa.ptr, loc_id) or operandEscapesSlice(pa.offset, loc_id)) return false,
                        .ptr_cast => |pc| if (operandEscapesSlice(pc.val, loc_id)) return false,
                        .int_from_ptr => |ip| if (operandEscapesSlice(ip.val, loc_id)) return false,
                        .ptr_from_int => |pi| if (operandEscapesSlice(pi.val, loc_id)) return false,
                        .slice_from_raw_parts => |sf| if (operandEscapesSlice(sf.ptr, loc_id) or operandEscapesSlice(sf.len, loc_id)) return false,
                        .slice_ptr => |sp| if (operandEscapesSlice(sp.slice, loc_id)) return false,
                        .bit_cast => |bc| if (operandEscapesSlice(bc.operand, loc_id)) return false,
                        .fn_addr => {},
                    }
                },
                .assert_stmt => |as| if (operandEscapesSlice(as.cond, loc_id)) return false,
                .ptr_store => |ps| if (operandEscapesSlice(ps.ptr, loc_id) or operandEscapesSlice(ps.val, loc_id)) return false,
                .asm_stmt => return false,
            }
        }
        switch (bb.terminator) {
            .call => |c| {
                if (c.dst) |d| {
                    if (d.local == loc_id and (d.projections.len == 0 or d.projections[0] != .index)) return false;
                }
                for (c.args, 0..) |arg, ai| {
                    if (operandEscapesSlice(arg, loc_id)) return false;
                    if (ai < c.param_modes.len and c.param_modes[ai] == .inout) {
                        if (operandMatchesLocalBase(arg, loc_id)) return false;
                    }
                }
            },
            .branch => |br| if (operandEscapesSlice(br.cond, loc_id)) return false,
            .switch_int => |sw| if (operandEscapesSlice(sw.discr, loc_id)) return false,
            .ret => |r| if (r.value) |rv| {
                if (operandEscapesSlice(rv, loc_id)) return false;
            },
            .goto, .unreachable_term => {},
        }
    }
    return true;
}

/// Emits freestanding C11 directly from a monomorphized `MonoTirModule` (Spec 09 §3.2, T23.4).
/// Zero dependency on `src/codegen.zig`, `src/ast.zig`, or `src/parser.zig`.
pub fn emitC11FromMono(
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
) ![]const u8 {
    return emitC11UnitFromMono(allocator, mono_mod, pool, null, true);
}

/// Emits a single C11 translation unit for `unit_source_file` (or the whole module when null).
/// When `unit_source_file != null`, non-entry functions use external linkage so each module
/// compiles independently to a cached `.o` file (T44.1).

fn isScalarLocalSafeToPromote(
    f: *const tir.TirFn,
    loc: tir.LocalDecl,
    pool: *const types.TypePool,
    fn_map: *const std.StringHashMap(*const tir.TirFn),
) bool {
    if (loc.pass_mode == .inout) return false;
    if (isAggType(loc.ty, pool)) return false;
    switch (pool.get(loc.ty)) {
        .void_type, .never_type, .anyopaque_type => return false,
        else => {},
    }
    const id = loc.id;
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            switch (st) {
                .asm_stmt => return false,
                .assign => |a| {
                    if (a.dst.local == id and a.dst.projections.len > 0) return false;
                    if (a.src == .addr_of and a.src.addr_of.place.local == id) return false;
                },
                else => {},
            }
        }
        switch (bb.terminator) {
            .call => |c| {
                const callee_opt = fn_map.get(c.callee_name);
                if (callee_opt) |cf| {
                    for (c.args, 0..) |arg, ai| {
                        const mentions = switch (arg) {
                            .copy, .move_sink => |pl| pl.local == id,
                            else => false,
                        };
                        if (!mentions) continue;
                        var pi: usize = 0;
                        for (cf.locals) |cloc| {
                            if (cloc.kind != .param) continue;
                            if (pi == ai) {
                                if (cloc.pass_mode == .inout) return false;
                                break;
                            }
                            pi += 1;
                        }
                    }
                } else {
                    // Builtin or extern call: conservatively avoid promoting args/dst
                    if (c.dst) |dst| {
                        if (dst.local == id) return false;
                    }
                    for (c.args) |arg| {
                        switch (arg) {
                            .copy, .move_sink => |pl| if (pl.local == id) return false,
                            else => {},
                        }
                    }
                }
            },
            else => {},
        }
    }
    return true;
}

const PureAttr = enum { none, pure, const_fn };

fn placeIndexProvedOrSafe(f: *const tir.TirFn, p: tir.Place) bool {
    for (p.projections) |proj| {
        switch (proj) {
            .index => |ix| {
                if (ix.bounds_hoisted) continue;
                if (global_opt_level == .proven and
                    global_proved_sites.isProved(f.name, ix.span.file, @intCast(ix.span.byte_start), .bounds_check))
                {
                    continue;
                }
                return false;
            },
            else => {},
        }
    }
    return true;
}

fn operandTrapFree(f: *const tir.TirFn, op: tir.Operand) bool {
    return switch (op) {
        .copy, .move_sink => |pl| placeIndexProvedOrSafe(f, pl),
        else => true,
    };
}

/// Classifies whether `f` is provably side-effect-free and trap-free for GCC/Clang
/// `__attribute__((const))` / `__attribute__((pure))`.
fn classifyPureAttr(f: *const tir.TirFn, mono_mod: *const mono.MonoTirModule, pool: *const types.TypePool) PureAttr {
    if (global_opt_level == .debug) return .none;
    if (isEntryFn(f, mono_mod)) return .none;
    if (usesHiddenSret(f, mono_mod, pool)) return .none;
    if (f.has_unsafe or !f.caps.isPure()) return .none;
    switch (pool.get(f.ret_ty)) {
        .void_type, .never_type, .anyopaque_type => return .none,
        else => {},
    }
    var has_agg_param = false;
    for (f.locals) |loc| {
        if (loc.kind != .param) continue;
        if (loc.pass_mode == .inout) return .none;
        if (pool.get(loc.ty) == .raw_ptr) return .none;
        if (isAggType(loc.ty, pool)) has_agg_param = true;
    }
    for (f.blocks) |bb| {
        for (bb.stmts) |st| {
            switch (st) {
                .asm_stmt, .ptr_store, .assert_stmt => return .none,
                .assign => |a| {
                    if (!placeIndexProvedOrSafe(f, a.dst)) return .none;
                    switch (a.src) {
                        .use => |op| if (!operandTrapFree(f, op)) return .none,
                        .unary => |u| if (!operandTrapFree(f, u.operand)) return .none,
                        .cast => |c| if (!operandTrapFree(f, c.operand)) return .none,
                        .bit_cast => |bc| if (!operandTrapFree(f, bc.operand)) return .none,
                        .bit_builtin => |bbu| if (!operandTrapFree(f, bbu.operand)) return .none,
                        .slice_len => |pl| if (!placeIndexProvedOrSafe(f, pl)) return .none,
                        .binary => |b| {
                            if (!operandTrapFree(f, b.left) or !operandTrapFree(f, b.right)) return .none;
                            switch (b.op) {
                                .add, .sub, .mul => {
                                    const proved_ovf = b.overflow_proved_local or
                                        (global_opt_level == .proven and
                                            global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow));
                                    if (!proved_ovf) return .none;
                                },
                                .div, .mod => {
                                    if (global_opt_level != .proven) return .none;
                                    const is_u = isUnsignedType(b.ty, pool);
                                    const div_ok = global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .div_by_zero);
                                    const ov_ok = if (is_u) true else global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow);
                                    if (!div_ok or !ov_ok) return .none;
                                },
                                .shl, .shr => return .none,
                                else => {},
                            }
                        },
                        .subslice, .opt_unwrap, .err_unwrap_val, .ptr_deref => return .none,
                        else => {},
                    }
                },
            }
        }
        switch (bb.terminator) {
            .branch => |br| if (!operandTrapFree(f, br.cond)) return .none,
            .switch_int => |sw| if (!operandTrapFree(f, sw.discr)) return .none,
            .ret => |rv| if (rv.value) |op| if (!operandTrapFree(f, op)) return .none,
            .goto => {},
            else => return .none,
        }
    }
    return if (has_agg_param) .pure else .const_fn;
}

pub fn emitC11UnitFromMono(
    allocator: std.mem.Allocator,
    mono_mod: *const mono.MonoTirModule,
    pool: *const types.TypePool,
    unit_source_file: ?[]const u8,
    is_root_unit: bool,
) ![]const u8 {
    var ctx = Ctx{
        .allocator = allocator,
        .mono_mod = mono_mod,
        .pool = pool,
        .fn_map = std.StringHashMap(*const tir.TirFn).init(allocator),
        .hoisted_slices = std.AutoHashMap(tir.LocalId, HoistedSliceInfo).init(allocator),
        .promoted_scalars = std.AutoHashMap(tir.LocalId, void).init(allocator),
    };
    defer ctx.fn_map.deinit();
    defer ctx.hoisted_slices.deinit();
    defer ctx.promoted_scalars.deinit();
    for (mono_mod.functions) |*f| {
        try ctx.fn_map.put(f.name, f);
    }

    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.writeAll("/* Generated by Jig C11 backend from MonoTirModule (Spec 09 §3.2) */\n");
    try w.writeAll(jig_rt_header);
    try w.writeAll(jig_mono_rt_c);
    try w.writeByte('\n');
    if (!global_freestanding) {
        try w.writeAll("extern int64_t jig_os_atomic_load_i64(const void*, int32_t);\nextern void jig_os_atomic_store_i64(void*, int64_t, int32_t);\nextern int64_t jig_os_atomic_cas_i64(void*, int64_t, int64_t, int32_t, int32_t);\nextern int64_t jig_os_atomic_rmw_i64(void*, int32_t, int64_t, int32_t);\n");
    }

    // Collect actually-called function names so large translate-c headers don't collide with libc
    var called_externs = std.StringHashMap(void).init(allocator);
    defer called_externs.deinit();
    for (mono_mod.functions) |*f| {
        for (f.blocks) |bb| {
            if (bb.terminator == .call) {
                try called_externs.put(bb.terminator.call.callee_name, {});
            }
        }
    }
    var emitted_externs = std.StringHashMap(void).init(allocator);
    defer emitted_externs.deinit();
    // Extern C FFI declarations
    for (mono_mod.extern_fns) |ex| {
        if (!called_externs.contains(ex.name)) continue;
        if (emitted_externs.contains(ex.name)) continue;
        try emitted_externs.put(ex.name, {});
        const ret_ct = if (isAggType(ex.ret_ty, pool)) "void" else cScalarType(ex.ret_ty, pool);
        try w.print("extern {s} {s}(", .{ ret_ct, ex.name });
        for (ex.params, 0..) |pt, ei| {
            if (ei > 0) try w.writeAll(", ");
            if (isAggType(pt, pool)) {
                try w.writeAll("const void*");
            } else {
                try w.writeAll(cScalarType(pt, pool));
            }
        }
        if (ex.is_varargs) {
            if (ex.params.len > 0) try w.writeAll(", ");
            try w.writeAll("...");
        } else if (ex.params.len == 0) {
            try w.writeAll("void");
        }
        try w.writeAll(");\n");
    }
    try w.writeByte('\n');

    // Forward declarations
    const separate_units = (unit_source_file != null);
    for (mono_mod.functions) |*f| {
        if (isEntryFn(f, mono_mod)) continue;
        try emitFnProto(w, &ctx, f, false, separate_units);
        try w.writeAll(";\n");
    }
    try w.writeByte('\n');

    // Function definitions
    for (mono_mod.functions) |*f| {
        if (global_emit_mode != .exe and mono_mod.entry_fn.len > 0 and std.mem.eql(u8, f.name, mono_mod.entry_fn)) continue;
        if (unit_source_file) |uf| {
            const belongs = if (f.span.file.len > 0) std.mem.eql(u8, f.span.file, uf) else is_root_unit;
            if (!belongs) continue;
        }
        const is_entry = isEntryFn(f, mono_mod);
        const has_sret = usesHiddenSret(f, mono_mod, pool);
        if (is_entry) {
            if (global_freestanding or global_wasm32) {
                try w.writeAll("int main(void) {\n");
            } else {
                try w.writeAll("extern void jig_os_set_args(int argc, const char* const* argv);\nint main(int _jig_argc, char** _jig_argv) {\n    jig_os_set_args(_jig_argc, (const char* const*)_jig_argv);\n");
            }
        } else {
            try emitFnProto(w, &ctx, f, true, separate_units);
            try w.writeAll(" {\n");
            if (try emitSimdOrKernelOverrideC11(w, f)) continue;
        }

        ctx.hoisted_slices.clearRetainingCapacity();
        ctx.promoted_scalars.clearRetainingCapacity();
        for (f.locals) |loc| {
            if (isScalarLocalSafeToPromote(f, loc, pool, &ctx.fn_map)) {
                try ctx.promoted_scalars.put(loc.id, {});
                const ct = cScalarType(loc.ty, pool);
                if (loc.kind == .param) {
                    try w.print("    {s} _v{d} = _p{d};\n", .{ ct, loc.id, loc.id });
                } else {
                    try w.print("    {s} _v{d} = 0;\n", .{ ct, loc.id });
                }
                continue;
            }
            const is_borrowed_agg = loc.kind == .param and isAggType(loc.ty, pool) and f.borrows_param != null and std.mem.eql(u8, loc.name, f.borrows_param.?);
            if ((loc.kind == .param and loc.pass_mode == .inout) or is_borrowed_agg) {
                if (borrow_check.isParamProvablyDisjoint(f, loc, pool)) {
                    try w.print("    uint8_t* restrict _s{d} = _p{d};\n", .{ loc.id, loc.id });
                } else {
                    try w.print("    uint8_t* _s{d} = _p{d};\n", .{ loc.id, loc.id });
                }
            } else {
                const sz: u64 = @max(ctx.typeSize(loc.ty), 8);
                try w.print("    _Alignas(8) uint8_t _s{d}[{d}] = {{0}};\n", .{ loc.id, sz });
                if (loc.kind == .param) {
                    if (isAggType(loc.ty, pool)) {
                        try w.print("    memcpy(_s{d}, _p{d}, {d});\n", .{ loc.id, loc.id, ctx.typeSize(loc.ty) });
                    } else {
                        const ct = cScalarType(loc.ty, pool);
                        try w.print("    *({s}*)_s{d} = _p{d};\n", .{ ct, loc.id, loc.id });
                    }
                }
            }
            if (loc.kind == .param) {
                switch (pool.get(loc.ty)) {
                    .slice => |sl| {
                        if (isSliceSafeForRestrictHoist(f, loc.id)) {
                            const use_restrict = borrow_check.isParamProvablyDisjoint(f, loc, pool);
                            const elem_info = pool.get(sl.elem);
                            const is_scalar = !isAggType(sl.elem, pool) and elem_info != .void_type and elem_info != .never_type;
                            const c_elem = if (is_scalar) cScalarType(sl.elem, pool) else "uint8_t";
                            const rkw: []const u8 = if (use_restrict) "restrict " else "";
                            if (sl.is_const) {
                                try w.print("    const {s}* {s}_sd{d} = *(const {s}* const*)_s{d};\n", .{ c_elem, rkw, loc.id, c_elem, loc.id });
                            } else {
                                try w.print("    {s}* {s}_sd{d} = *({s}**)_s{d};\n", .{ c_elem, rkw, loc.id, c_elem, loc.id });
                            }
                            try w.print("    const int64_t _sl{d} = (int64_t)(*(const size_t*)((const uint8_t*)_s{d} + {d}));\n", .{ loc.id, loc.id, types.active_target.ptr_bytes });
                            try w.print("    (void)_sd{d}; (void)_sl{d};\n", .{ loc.id, loc.id });
                            if (global_opt_level != .debug) {
                                try w.print("    JIG_ASSUME(_sl{d} >= 0);\n", .{loc.id});
                            }
                            try ctx.hoisted_slices.put(loc.id, .{ .is_scalar = is_scalar, .is_const = sl.is_const });
                        }
                    },
                    else => {},
                }
            }
        }
        try w.print("    goto bb{d};\n", .{f.entry_bb});

        for (f.blocks) |bb| {
            try w.print("bb{d}: ;\n", .{bb.id});
            for (bb.stmts) |st| {
                switch (st) {
                    .assign => |a| {
                        const dst_ty = placeResolvedType(f, a.dst);
                        if (a.dst.projections.len == 0 and ctx.promoted_scalars.contains(a.dst.local)) {
                            const rv = try emitRvalue(&ctx, w, f, a.src);
                            const ct = cScalarType(dst_ty, pool);
                            try w.print("    _v{d} = ({s})({s});\n", .{ a.dst.local, ct, rv });
                            continue;
                        }
                        const dst_addr = try emitPlaceAddr(&ctx, w, f, a.dst);
                        switch (a.src) {
                            .aggregate_struct => |ag| {
                                const lay = ctx.layoutOf(ag.ty);
                                if (ctx.typeSize(ag.ty) > 0) {
                                    try w.print("    memset((uint8_t*)({s}), 0, {d});\n", .{ dst_addr, ctx.typeSize(ag.ty) });
                                }
                                for (ag.fields, 0..) |fv, fi| {
                                    const vr = try emitOperand(&ctx, w, f, fv);
                                    const off: u64 = if (lay) |l| (if (fi < l.fields.len) l.fields[fi].offset else @as(u64, fi) * 8) else @as(u64, fi) * 8;
                                    const f_ty: types.TypeId = if (lay) |l| (if (fi < l.fields.len) l.fields[fi].ty else types.i64_ty) else types.i64_ty;
                                    if (isAggType(f_ty, pool) and fv == .null_val) {
                                        try w.print("    memset((uint8_t*)({s}) + {d}, 0, {d});\n", .{ dst_addr, off, ctx.typeSize(f_ty) });
                                    } else if (isAggType(f_ty, pool)) {
                                        try w.print("    memcpy((uint8_t*)({s}) + {d}, (const void*)({s}), {d});\n", .{ dst_addr, off, vr, ctx.typeSize(f_ty) });
                                    } else {
                                        try w.print("    *({s}*)((uint8_t*)({s}) + {d}) = ({s})({s});\n", .{ cScalarType(f_ty, pool), dst_addr, off, cScalarType(f_ty, pool), vr });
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
                                try w.print("    *(int64_t*)({s}) = {d}LL;\n", .{ dst_addr, tag_val });
                                if (ae.payload) |pl| {
                                    const pr = try emitOperand(&ctx, w, f, pl);
                                    const p_ty = operandType(f, pl);
                                    if (isAggType(p_ty, pool)) {
                                        try w.print("    memcpy((uint8_t*)({s}) + 8, (const void*)({s}), {d});\n", .{ dst_addr, pr, ctx.typeSize(p_ty) });
                                    } else {
                                        try w.print("    *(int64_t*)((uint8_t*)({s}) + 8) = (int64_t)({s});\n", .{ dst_addr, pr });
                                    }
                                }
                            },
                            .slice_from_raw_parts => |sf| {
                                const pv = try emitOperand(&ctx, w, f, sf.ptr);
                                const lv = try emitOperand(&ctx, w, f, sf.len);
                                try w.print("    *(uint64_t*)({s}) = (uint64_t)(uintptr_t)({s});\n", .{ dst_addr, pv });
                                try w.print("    *(uint64_t*)((uint8_t*)({s}) + 8) = (uint64_t)({s});\n", .{ dst_addr, lv });
                            },
                            .subslice => |ss| {
                                const base_ty = operandType(f, ss.base);
                                const bv = try emitOperand(&ctx, w, f, ss.base);
                                const sv = try emitOperand(&ctx, w, f, ss.start);
                                const ev = try emitOperand(&ctx, w, f, ss.end);
                                var elem_sz: u64 = 1;
                                switch (pool.get(base_ty)) {
                                    .slice => |sl| {
                                        elem_sz = @max(ctx.typeSize(sl.elem), 1);
                                        try w.print("    {{ int64_t _st = (int64_t)({s}), _en = (int64_t)({s}), _bl = (int64_t)(*(size_t*)((uint8_t*)({s}) + {d})); jig_m_check_subslice(_st, _en, _bl); uint8_t* _bp = *(uint8_t**)({s}); *(uint8_t**)({s}) = _bp + _st * {d}; *(size_t*)((uint8_t*)({s}) + {d}) = (size_t)(_en - _st); }}\n", .{ sv, ev, bv, types.active_target.ptr_bytes, bv, dst_addr, elem_sz, dst_addr, types.active_target.ptr_bytes });
                                    },
                                    .array => |ar| {
                                        elem_sz = @max(ctx.typeSize(ar.elem), 1);
                                        try w.print("    {{ int64_t _st = (int64_t)({s}), _en = (int64_t)({s}); jig_m_check_subslice(_st, _en, {d}LL); *(uint8_t**)({s}) = (uint8_t*)({s}) + _st * {d}; *(size_t*)((uint8_t*)({s}) + {d}) = (size_t)(_en - _st); }}\n", .{ sv, ev, ar.len, dst_addr, bv, elem_sz, dst_addr, types.active_target.ptr_bytes });
                                    },
                                    else => {},
                                }
                            },
                            .aggregate_array => |ar| {
                                const elem_sz = @max(ctx.typeSize(ar.elem_ty), 1);
                                if (ar.repeat_count) |rcnt| {
                                    if (ar.elems.len == 1) {
                                        const el = ar.elems[0];
                                        if (isAggType(ar.elem_ty, pool) and el == .null_val) {
                                            try w.print("    memset((uint8_t*)({s}), 0, {d});\n", .{ dst_addr, @as(u64, rcnt) * elem_sz });
                                        } else {
                                            const er = try emitOperand(&ctx, w, f, el);
                                            if (isAggType(ar.elem_ty, pool)) {
                                                try w.print("    for (size_t _ri = 0; _ri < {d}; _ri++) memcpy((uint8_t*)({s}) + _ri * {d}, (const void*)({s}), {d});\n", .{ rcnt, dst_addr, elem_sz, er, elem_sz });
                                            } else if (elem_sz == 1) {
                                                try w.print("    memset((uint8_t*)({s}), (int)(uint8_t)({s}), {d});\n", .{ dst_addr, er, rcnt });
                                            } else {
                                                const ct = cScalarType(ar.elem_ty, pool);
                                                try w.print("    for (size_t _ri = 0; _ri < {d}; _ri++) *(({s}*)((uint8_t*)({s}) + _ri * {d})) = ({s})({s});\n", .{ rcnt, ct, dst_addr, elem_sz, ct, er });
                                            }
                                        }
                                    }
                                } else for (ar.elems, 0..) |el, idx| {
                                    if (isAggType(ar.elem_ty, pool) and el == .null_val) {
                                        try w.print("    memset((uint8_t*)({s}) + {d}, 0, {d});\n", .{ dst_addr, @as(u64, idx) * elem_sz, elem_sz });
                                    } else {
                                        const er = try emitOperand(&ctx, w, f, el);
                                        if (isAggType(ar.elem_ty, pool)) {
                                            try w.print("    memcpy((uint8_t*)({s}) + {d}, (const void*)({s}), {d});\n", .{ dst_addr, @as(u64, idx) * elem_sz, er, elem_sz });
                                        } else {
                                            try w.print("    *({s}*)((uint8_t*)({s}) + {d}) = ({s})({s});\n", .{ cScalarType(ar.elem_ty, pool), dst_addr, @as(u64, idx) * elem_sz, cScalarType(ar.elem_ty, pool), er });
                                        }
                                    }
                                }
                            },
                            .opt_some => |os| {
                                const vr = try emitOperand(&ctx, w, f, os.val);
                                const v_ty = operandType(f, os.val);
                                try w.print("    *(int64_t*)({s}) = 1LL;\n", .{dst_addr});
                                if (pool.get(v_ty) != .void_type and pool.get(v_ty) != .never_type) {
                                    if (isAggType(v_ty, pool)) {
                                        try w.print("    memcpy((uint8_t*)({s}) + 8, (const void*)({s}), {d});\n", .{ dst_addr, vr, ctx.typeSize(v_ty) });
                                    } else {
                                        try w.print("    *(int64_t*)((uint8_t*)({s}) + 8) = (int64_t)({s});\n", .{ dst_addr, vr });
                                    }
                                }
                            },
                            .err_ok => |eo| {
                                const vr = try emitOperand(&ctx, w, f, eo.val);
                                const v_ty = operandType(f, eo.val);
                                try w.print("    *(int64_t*)({s}) = 0LL;\n", .{dst_addr});
                                if (pool.get(v_ty) != .void_type and pool.get(v_ty) != .never_type) {
                                    if (isAggType(v_ty, pool)) {
                                        try w.print("    memcpy((uint8_t*)({s}) + 8, (const void*)({s}), {d});\n", .{ dst_addr, vr, ctx.typeSize(v_ty) });
                                    } else {
                                        try w.print("    *(int64_t*)((uint8_t*)({s}) + 8) = (int64_t)({s});\n", .{ dst_addr, vr });
                                    }
                                }
                            },
                            .err_wrap_tag => |ew| {
                                const tv = try emitOperand(&ctx, w, f, ew.tag_op);
                                try w.print("    *(int64_t*)({s}) = (int64_t)({s});\n", .{ dst_addr, tv });
                            },
                            else => {
                                if (ctx.pool.get(dst_ty) == .slice and a.src == .use and a.src.use == .const_bytes) {
                                    const raw_b = a.src.use.const_bytes;
                                    const ebid = ctx.freshTmp();
                                    try w.print("    static const uint8_t jig_eb_{d}[{d}] = {{ ", .{ ebid, if (raw_b.len == 0) 1 else raw_b.len });
                                    if (raw_b.len == 0) {
                                        try w.writeAll("0");
                                    } else {
                                        for (raw_b, 0..) |bv, bi| {
                                            if (bi > 0) try w.writeAll(", ");
                                            try w.print("0x{x:0>2}", .{bv});
                                        }
                                    }
                                    try w.writeAll(" };\n");
                                    try w.print("    *(const uint8_t**)({s}) = jig_eb_{d}; *(size_t*)((uint8_t*)({s}) + {d}) = {d}u;\n", .{ dst_addr, ebid, dst_addr, types.active_target.ptr_bytes, raw_b.len });
                                } else if (ctx.pool.get(dst_ty) == .slice and a.src == .use and a.src.use == .const_str) {
                                    const raw_s = a.src.use.const_str;
                                    const c_str = try emitOperand(&ctx, w, f, a.src.use);
                                    const dec_len: usize = if (@import("../lexer.zig").decodeStringLiteral(ctx.allocator, raw_s)) |dec| dec.len else |_| (if (raw_s.len >= 2 and raw_s[0] == '"' and raw_s[raw_s.len - 1] == '"') raw_s.len - 2 else raw_s.len);
                                    try w.print("    *(const uint8_t**)({s}) = (const uint8_t*)({s}); *(size_t*)((uint8_t*)({s}) + {d}) = {d}u;\n", .{ dst_addr, c_str, dst_addr, types.active_target.ptr_bytes, dec_len });
                                } else if (isAggType(dst_ty, pool) and a.src == .use and a.src.use == .null_val) {
                                    try w.print("    memset((uint8_t*)({s}), 0, {d});\n", .{ dst_addr, ctx.typeSize(dst_ty) });
                                } else if (pool.get(dst_ty) == .void_type or pool.get(dst_ty) == .never_type) {
                                    _ = try emitRvalue(&ctx, w, f, a.src);
                                } else {
                                    const rv = try emitRvalue(&ctx, w, f, a.src);
                                    if (isAggType(dst_ty, pool)) {
                                        try w.print("    memcpy((uint8_t*)({s}), (const void*)({s}), {d});\n", .{ dst_addr, rv, ctx.typeSize(dst_ty) });
                                    } else {
                                        const ct = cScalarType(dst_ty, pool);
                                        try w.print("    *({s}*)({s}) = ({s})({s});\n", .{ ct, dst_addr, ct, rv });
                                    }
                                }
                            },
                        }
                    },
                    .assert_stmt => |as| {
                        const cv = try emitOperand(&ctx, w, f, as.cond);
                        try w.print("    if (!({s})) jig_m_panic(\"assert failed\");\n", .{cv});
                    },
                    .ptr_store => |ps| {
                        const pv = try emitOperand(&ctx, w, f, ps.ptr);
                        const vv = try emitOperand(&ctx, w, f, ps.val);
                        if (isAggType(ps.elem_ty, ctx.pool)) {
                            try w.print("    memcpy((void*)({s}), (const void*)({s}), {d});\n", .{ pv, vv, ctx.typeSize(ps.elem_ty) });
                        } else {
                            const ct = cScalarType(ps.elem_ty, ctx.pool);
                            if (ps.is_volatile) {
                                try w.print("    *(volatile {s}*)({s}) = ({s})({s});\n", .{ ct, pv, ct, vv });
                            } else {
                                try w.print("    *({s}*)({s}) = ({s})({s});\n", .{ ct, pv, ct, vv });
                            }
                        }
                    },
                    .asm_stmt => |as| {
                        try w.writeAll("    __asm__ ");
                        if (as.is_volatile) try w.writeAll("volatile ");
                        try w.print("(\"{s}\"", .{as.template});
                        if (as.outputs.len > 0 or as.inputs.len > 0 or as.clobbers.len > 0) {
                            try w.print(" : {s} : {s} : {s}", .{ as.outputs, as.inputs, as.clobbers });
                        }
                        try w.writeAll(");\n");
                    },
                }
            }
            switch (bb.terminator) {
                .goto => |target| try w.print("    goto bb{d};\n", .{target}),
                .branch => |br| {
                    const cv = try emitOperand(&ctx, w, f, br.cond);
                    try w.print("    if ({s}) goto bb{d}; else goto bb{d};\n", .{ cv, br.then_bb, br.else_bb });
                },
                .switch_int => |sw| {
                    const dv = try emitOperand(&ctx, w, f, sw.discr);
                    try w.print("    switch ((int64_t)({s})) {{\n", .{dv});
                    for (sw.targets) |t| {
                        try w.print("        case {d}LL: goto bb{d};\n", .{ t.value, t.target_bb });
                    }
                    try w.print("        default: goto bb{d};\n    }}\n", .{sw.otherwise_bb});
                },
                .call => |c| {
                    try emitCall(&ctx, w, f, c);
                    try w.print("    goto bb{d};\n", .{c.next_bb});
                },
                .ret => |r| {
                    if (is_entry) {
                        try w.writeAll("    return 0;\n");
                    } else if (has_sret) {
                        if (r.value) |rv| {
                            switch (rv) {
                                .error_val => |ev| try w.print("    *(int64_t*)_sret = {d}LL;\n", .{lookupErrorTag(ctx.mono_mod, ev.tag)}),
                                .null_val => try w.writeAll("    *(int64_t*)_sret = 0LL;\n"),
                                else => {
                                    const vr = try emitOperand(&ctx, w, f, rv);
                                    try w.print("    memcpy(_sret, (const void*)({s}), {d});\n", .{ vr, ctx.typeSize(f.ret_ty) });
                                },
                            }
                        } else if (pool.get(f.ret_ty) == .error_union) {
                            try w.writeAll("    *(int64_t*)_sret = 0LL;\n");
                        }
                        try w.writeAll("    return;\n");
                    } else if (r.value) |rv| {
                        const vr = try emitOperand(&ctx, w, f, rv);
                        if (pool.get(f.ret_ty) == .void_type or pool.get(f.ret_ty) == .never_type) {
                            try w.writeAll("    return;\n");
                        } else {
                            try w.print("    return ({s})({s});\n", .{ cScalarType(f.ret_ty, pool), vr });
                        }
                    } else {
                        try w.writeAll("    return;\n");
                    }
                },
                .unreachable_term => try w.writeAll("    jig_m_panic(\"unreachable\");\n"),
            }
        }
        try w.writeAll("}\n\n");
    }

    // Export clean C-linkage entry points for library/object emit modes (T42.3)
    if (global_emit_mode != .exe) {
        for (global_export_fns) |exp_name| {
            const tf = findExportedTirFn(mono_mod, exp_name) orelse continue;
            const internal_sym = try sanitizeSym(allocator, tf.name);
            const has_sret = usesHiddenSret(tf, mono_mod, pool);
            if (has_sret) continue; // scalar/pointer ABI exports
            const ret_ct = cScalarType(tf.ret_ty, pool);
            try w.print("{s} {s}(", .{ ret_ct, exp_name });
            var pi: usize = 0;
            for (tf.locals) |loc| {
                if (loc.kind != .param) continue;
                if (pi > 0) try w.writeAll(", ");
                if (loc.pass_mode == .inout) {
                    try w.print("void* _e{d}", .{loc.id});
                } else if (isAggType(loc.ty, pool)) {
                    try w.print("const void* _e{d}", .{loc.id});
                } else {
                    try w.print("{s} _e{d}", .{ cScalarType(loc.ty, pool), loc.id });
                }
                pi += 1;
            }
            if (pi == 0) try w.writeAll("void");
            try w.writeAll(") {\n    ");
            if (pool.get(tf.ret_ty) != .void_type) try w.writeAll("return ");
            try w.print("{s}(", .{internal_sym});
            pi = 0;
            for (tf.locals) |loc| {
                if (loc.kind != .param) continue;
                if (pi > 0) try w.writeAll(", ");
                if (loc.pass_mode == .inout) {
                    try w.print("(uint8_t*)_e{d}", .{loc.id});
                } else if (isAggType(loc.ty, pool)) {
                    try w.print("(const uint8_t*)_e{d}", .{loc.id});
                } else {
                    try w.print("_e{d}", .{loc.id});
                }
                pi += 1;
            }
            try w.writeAll(");\n}\n\n");
        }
    }

    last_codegen_stats = ctx.stats;
    return out.toOwnedSlice();
}


fn emitSimdOrKernelOverrideC11(w: anytype, f: *const tir.TirFn) !bool {
    if (global_opt_level == .debug or global_wasm32 or global_freestanding) return false;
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

    // --- Bulk verified SIMD / crypto slice kernels ---
    if (std.mem.eql(u8, n, "_J3mem7mem_eql") or std.mem.eql(u8, n, "_J4simd9eql_bytes")) {
        if (np != 2) return false;
        try w.print("    return jig_simd_mem_eql(*(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), *(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d})) != 0;\n}}\n\n", .{ p[0], p[0], pb, p[1], p[1], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem8mem_copy")) {
        if (np != 2) return false;
        try w.print("    return (int64_t)jig_simd_mem_copy(*(uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), *(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb, p[1], p[1], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem7mem_set")) {
        if (np != 2) return false;
        try w.print("    jig_simd_mem_set(*(uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), (uint8_t)_p{d});\n}}\n\n", .{ p[0], p[0], pb, p[1] });
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem14mem_count_byte") or std.mem.eql(u8, n, "_J4simd10count_byte")) {
        if (np != 2) return false;
        try w.print("    return (int64_t)jig_simd_mem_count_byte(*(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), (uint8_t)_p{d});\n}}\n\n", .{ p[0], p[0], pb, p[1] });
        return true;
    }
    if (std.mem.eql(u8, n, "_J3mem17mem_index_of_byte") or std.mem.eql(u8, n, "_J4simd9find_byte")) {
        if (np != 2) return false;
        try w.print("    int64_t _idx = jig_simd_mem_index_of_byte(*(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), (uint8_t)_p{d});\n", .{ p[0], p[0], pb, p[1] });
        try w.writeAll("    if (_idx >= 0) { *(int64_t*)_sret = 1LL; *(int64_t*)((uint8_t*)_sret + 8) = _idx; } else { *(int64_t*)_sret = 0LL; *(int64_t*)((uint8_t*)_sret + 8) = 0LL; }\n}\n\n");
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd9xor_bytes")) {
        if (np != 2) return false;
        try w.print("    return (int64_t)jig_simd_xor_bytes(*(uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), *(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb, p[1], p[1], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd6sum_u8")) {
        if (np != 1) return false;
        try w.print("    return (int64_t)jig_simd_sum_u8(*(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J4simd7dot_i64")) {
        if (np != 2) return false;
        try w.print("    return jig_simd_dot_i64(*(const int64_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), *(const int64_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb, p[1], p[1], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J8simd_f327dot_f32")) {
        if (np != 2) return false;
        try w.print("    return jig_simd_dot_f32(*(const float* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}), *(const float* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb, p[1], p[1], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J6crypto10crc32_ieee")) {
        if (np != 1) return false;
        try w.print("    return (int64_t)jig_simd_crc32_ieee(*(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[0], pb });
        return true;
    }
    if (std.mem.eql(u8, n, "_J6sha25615sha256_compress")) {
        if (np != 2) return false;
        try w.print("    jig_simd_sha256_compress((uint32_t*)_p{d}, *(const uint8_t* const*)_p{d}, *(const size_t*)((const uint8_t*)_p{d} + {d}));\n}}\n\n", .{ p[0], p[1], p[1], pb });
        return true;
    }

    // --- 128-bit vector_size(16) lane-wise SIMD ops (C11 portable GCC/Clang) ---
    const BinSpec = struct { sym: []const u8, vty: []const u8, op: []const u8 };
    const bin_ops = [_]BinSpec{
        .{ .sym = "_J4simd9u8x16_add", .vty = "jig_v16u8", .op = "+" },
        .{ .sym = "_J4simd9u8x16_sub", .vty = "jig_v16u8", .op = "-" },
        .{ .sym = "_J4simd9u8x16_xor", .vty = "jig_v16u8", .op = "^" },
        .{ .sym = "_J4simd9u8x16_and", .vty = "jig_v16u8", .op = "&" },
        .{ .sym = "_J4simd8u8x16_or",  .vty = "jig_v16u8", .op = "|" },
        .{ .sym = "_J4simd9u32x4_add", .vty = "jig_v4u32", .op = "+" },
        .{ .sym = "_J4simd9u32x4_sub", .vty = "jig_v4u32", .op = "-" },
        .{ .sym = "_J4simd9u32x4_mul", .vty = "jig_v4u32", .op = "*" },
        .{ .sym = "_J4simd9u32x4_xor", .vty = "jig_v4u32", .op = "^" },
        .{ .sym = "_J4simd9u32x4_and", .vty = "jig_v4u32", .op = "&" },
        .{ .sym = "_J4simd8u32x4_or",  .vty = "jig_v4u32", .op = "|" },
        .{ .sym = "_J4simd9i32x4_add", .vty = "jig_v4u32", .op = "+" },
        .{ .sym = "_J4simd9i32x4_sub", .vty = "jig_v4u32", .op = "-" },
        .{ .sym = "_J4simd9i32x4_mul", .vty = "jig_v4u32", .op = "*" },
        .{ .sym = "_J4simd9i64x2_add", .vty = "jig_v2u64", .op = "+" },
        .{ .sym = "_J4simd9i64x2_mul", .vty = "jig_v2u64", .op = "*" },
        .{ .sym = "_J8simd_f329f32x4_add", .vty = "jig_v4f32", .op = "+" },
        .{ .sym = "_J8simd_f329f32x4_sub", .vty = "jig_v4f32", .op = "-" },
        .{ .sym = "_J8simd_f329f32x4_mul", .vty = "jig_v4f32", .op = "*" },
    };
    for (bin_ops) |bo| {
        if (std.mem.eql(u8, n, bo.sym) and np == 2) {
            try w.print(
                "#if defined(__GNUC__) || defined(__clang__)\n    {s} _va, _vb, _vc;\n    memcpy(&_va, _p{d}, 16); memcpy(&_vb, _p{d}, 16);\n    _vc = _va {s} _vb;\n    memcpy(_sret, &_vc, 16);\n    return;\n#endif\n",
                .{ bo.vty, p[0], p[1], bo.op },
            );
            // Fall through to scalar body only if non-GNU/Clang; for GNU/Clang the compiler dead-strips everything below return!
            return false;
        }
    }
    if (std.mem.eql(u8, n, "_J8simd_f329f32x4_fma") and np == 3) {
        try w.print(
            "#if defined(__GNUC__) || defined(__clang__)\n    jig_v4f32 _va, _vb, _vc, _vr;\n    memcpy(&_va, _p{d}, 16); memcpy(&_vb, _p{d}, 16); memcpy(&_vc, _p{d}, 16);\n    _vr = (_va * _vb) + _vc;\n    memcpy(_sret, &_vr, 16);\n    return;\n#endif\n",
            .{ p[0], p[1], p[2] },
        );
        return false;
    }
    if (std.mem.eql(u8, n, "_J4simd13u8x16_eq_mask") and np == 2) {
        try w.print(
            "#if defined(__GNUC__) || defined(__clang__)\n    jig_v16u8 _va, _vb, _veq;\n    memcpy(&_va, _p{d}, 16); memcpy(&_vb, _p{d}, 16);\n    _veq = (_va == _vb);\n    uint16_t _m = 0;\n    for (int _k = 0; _k < 16; _k++) {{ if (_veq[_k]) _m |= (uint16_t)(1u << _k); }}\n    return (int64_t)_m;\n#endif\n",
            .{ p[0], p[1] },
        );
        return false;
    }
    return false;
}

fn emitFnProto(w: anytype, ctx: *Ctx, f: *const tir.TirFn, count_stats: bool, is_external: bool) !void {
    const sym = try sanitizeSym(ctx.allocator, f.name);
    const has_sret = usesHiddenSret(f, ctx.mono_mod, ctx.pool);
    const linkage: []const u8 = if (is_external) "" else "static ";
    const pure_attr: []const u8 = switch (classifyPureAttr(f, ctx.mono_mod, ctx.pool)) {
        .const_fn => "JIG_ATTR_CONST ",
        .pure => "JIG_ATTR_PURE ",
        .none => "",
    };
    if (has_sret) {
        if (!f.has_unsafe) {
            try w.print("{s}void {s}(uint8_t* restrict _sret", .{ linkage, sym });
        } else {
            try w.print("{s}void {s}(uint8_t* _sret", .{ linkage, sym });
        }
    } else {
        try w.print("{s}{s}{s} {s}(", .{ linkage, pure_attr, cScalarType(f.ret_ty, ctx.pool), sym });
    }
    var pi: usize = if (has_sret) 1 else 0;
    for (f.locals) |loc| {
        if (loc.kind != .param) continue;
        if (pi > 0) try w.writeAll(", ");
        const use_restrict = borrow_check.isParamProvablyDisjoint(f, loc, ctx.pool);
        if (loc.pass_mode == .inout) {
            if (use_restrict) {
                try w.print("uint8_t* restrict _p{d}", .{loc.id});
                if (count_stats) ctx.stats.proved_restrict_params += 1;
            } else {
                try w.print("uint8_t* _p{d}", .{loc.id});
            }
        } else if (isAggType(loc.ty, ctx.pool)) {
            if (use_restrict) {
                try w.print("const uint8_t* restrict _p{d}", .{loc.id});
                if (count_stats) ctx.stats.proved_restrict_params += 1;
            } else {
                try w.print("const uint8_t* _p{d}", .{loc.id});
            }
        } else {
            try w.print("{s} _p{d}", .{ cScalarType(loc.ty, ctx.pool), loc.id });
        }
        pi += 1;
    }
    if (pi == 0) try w.writeAll("void");
    try w.writeAll(")");
}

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

fn emitCall(ctx: *Ctx, w: anytype, f: *const tir.TirFn, c: anytype) !void {
    {
        const vfn = unmangleVecFnName(c.callee_name);
        if (std.mem.eql(u8, vfn, "vec_init") or std.mem.eql(u8, vfn, "vec_i64_init")) {
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    memset((void*)({s}), 0, 24);\n", .{dst_addr});
            }
            return;
        } else if ((std.mem.eql(u8, vfn, "vec_with_capacity") or std.mem.eql(u8, vfn, "vec_i64_with_capacity")) and c.args.len == 1) {
            const cap_e = try emitOperand(ctx, w, f, c.args[0]);
            const esz: usize = if (std.mem.eql(u8, vfn, "vec_i64_with_capacity")) 8 else 1;
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_vec_with_capacity((void*)((uint8_t*)({s}) + 8), (size_t)({s}), {d});\n", .{ dst_addr, dst_addr, cap_e, esz });
            }
            return;
        } else if ((std.mem.eql(u8, vfn, "vec_deinit") or std.mem.eql(u8, vfn, "vec_i64_deinit")) and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            try w.print("    jig_vec_deinit((void*)({s}));\n", .{vp});
            return;
        } else if ((std.mem.eql(u8, vfn, "vec_len") or std.mem.eql(u8, vfn, "vec_i64_len")) and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(uint64_t*)({s}) = *(const uint64_t*)((const uint8_t*)({s}) + 8);\n", .{ dst_addr, vp });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_cap") and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(uint64_t*)({s}) = *(const uint64_t*)((const uint8_t*)({s}) + 16);\n", .{ dst_addr, vp });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_clear") and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            try w.print("    jig_vec_clear((void*)({s}));\n", .{vp});
            return;
        } else if (std.mem.eql(u8, vfn, "vec_truncate") and c.args.len == 2) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const nl = try emitOperand(ctx, w, f, c.args[1]);
            try w.print("    jig_vec_truncate((void*)({s}), (size_t)({s}));\n", .{ vp, nl });
            return;
        } else if (std.mem.eql(u8, vfn, "vec_push") and c.args.len == 2) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const item = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_vec_u8_push((void*)({s}), (uint8_t)({s}));\n", .{ dst_addr, vp, item });
            } else {
                try w.print("    (void)jig_vec_u8_push((void*)({s}), (uint8_t)({s}));\n", .{ vp, item });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_pop") and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    jig_vec_u8_pop((void*)({s}), (void*)({s}));\n", .{ vp, dst_addr });
            } else {
                try w.print("    {{ uint8_t _vp_ign[16]; jig_vec_u8_pop((void*)({s}), (void*)_vp_ign); }}\n", .{vp});
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_append_slice") and c.args.len == 2) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const sp = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_vec_u8_append_slice((void*)({s}), (const void*)({s}));\n", .{ dst_addr, vp, sp });
            } else {
                try w.print("    (void)jig_vec_u8_append_slice((void*)({s}), (const void*)({s}));\n", .{ vp, sp });
            }
            return;
        } else if ((std.mem.eql(u8, vfn, "vec_as_slice") or std.mem.eql(u8, vfn, "vec_as_mut_slice") or std.mem.eql(u8, vfn, "vec_i64_as_slice") or std.mem.eql(u8, vfn, "vec_i64_as_mut_slice")) and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    jig_vec_as_slice((const void*)({s}), (void*)({s}));\n", .{ vp, dst_addr });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_i64_push") and c.args.len == 2) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const item = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_vec_i64_push((void*)({s}), (int64_t)({s}));\n", .{ dst_addr, vp, item });
            } else {
                try w.print("    (void)jig_vec_i64_push((void*)({s}), (int64_t)({s}));\n", .{ vp, item });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_i64_pop") and c.args.len == 1) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    jig_vec_i64_pop((void*)({s}), (void*)({s}));\n", .{ vp, dst_addr });
            } else {
                try w.print("    {{ uint8_t _vp_ign[16]; jig_vec_i64_pop((void*)({s}), (void*)_vp_ign); }}\n", .{vp});
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_i64_get") and c.args.len == 2) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const idx_e = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_vec_i64_get((const void*)({s}), (size_t)({s}));\n", .{ dst_addr, vp, idx_e });
            } else {
                try w.print("    (void)jig_vec_i64_get((const void*)({s}), (size_t)({s}));\n", .{ vp, idx_e });
            }
            return;
        } else if (std.mem.eql(u8, vfn, "vec_i64_set") and c.args.len == 3) {
            const vp = try emitOperand(ctx, w, f, c.args[0]);
            const idx_e = try emitOperand(ctx, w, f, c.args[1]);
            const val_e = try emitOperand(ctx, w, f, c.args[2]);
            try w.print("    jig_vec_i64_set((void*)({s}), (size_t)({s}), (int64_t)({s}));\n", .{ vp, idx_e, val_e });
            return;
        }
    }
    if (std.mem.eql(u8, c.callee_name, "Arena.init")) {
        const elem_sz: u64 = if (c.dst) |dst| blk: {
            const dty = placeResolvedType(f, dst);
            if (ctx.pool.get(dty) == .arena) break :blk @max(ctx.typeSize(ctx.pool.get(dty).arena.elem), 8);
            break :blk 16;
        } else 16;
        if (c.dst) |dst| {
            const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
            try w.print("    *(void**)({s}) = jig_m_arena_init({d}, 64);\n", .{ dst_addr, elem_sz });
        }
        return;
    }
    if (c.args.len > 0 and ctx.pool.get(operandType(f, c.args[0])) == .arena) {
        const dot_idx = std.mem.lastIndexOfScalar(u8, c.callee_name, '.');
        const method = if (dot_idx) |di| c.callee_name[di + 1 ..] else c.callee_name;
        const ap = try emitOperand(ctx, w, f, c.args[0]);
        if (std.mem.eql(u8, method, "alloc") and c.args.len >= 2) {
            const v_ty = operandType(f, c.args[1]);
            const vp = try emitOperand(ctx, w, f, c.args[1]);
            const ptr_expr: []const u8 = if (isAggType(v_ty, ctx.pool))
                vp
            else blk: {
                try w.print("    {{ {s} _atmp = ({s})({s}); ", .{ cScalarType(v_ty, ctx.pool), cScalarType(v_ty, ctx.pool), vp });
                break :blk "&_atmp";
            };
            const close_b: []const u8 = if (isAggType(v_ty, ctx.pool)) "" else " }";
            if (c.dst) |dst| {
                const dty = placeResolvedType(f, dst);
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                if (ctx.pool.get(dty) == .error_union) {
                    try w.print("    *(int64_t*)({s}) = 0LL; *(uint64_t*)((uint8_t*)({s}) + 8) = jig_m_arena_alloc((void*)({s}), (const void*)({s}));{s}\n", .{ dst_addr, dst_addr, ap, ptr_expr, close_b });
                } else {
                    try w.print("    *(uint64_t*)({s}) = jig_m_arena_alloc((void*)({s}), (const void*)({s}));{s}\n", .{ dst_addr, ap, ptr_expr, close_b });
                }
            } else {
                try w.print("    (void)jig_m_arena_alloc((void*)({s}), (const void*)({s}));{s}\n", .{ ap, ptr_expr, close_b });
            }
            return;
        } else if (std.mem.eql(u8, method, "get") and c.args.len >= 2) {
            const hp = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    jig_m_arena_get_opt((void*)({s}), (uint64_t)({s}), (void*)({s}));\n", .{ ap, hp, dst_addr });
            }
            return;
        } else if ((std.mem.eql(u8, method, "isAlive") or std.mem.eql(u8, method, "is_alive")) and c.args.len >= 2) {
            const hp = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                const ct = cScalarType(placeResolvedType(f, dst), ctx.pool);
                try w.print("    *({s}*)({s}) = ({s})jig_m_arena_is_alive((void*)({s}), (uint64_t)({s}));\n", .{ ct, dst_addr, ct, ap, hp });
            }
            return;
        } else if ((std.mem.eql(u8, method, "assertAlive") or std.mem.eql(u8, method, "assert_alive")) and c.args.len >= 2) {
            const hp = try emitOperand(ctx, w, f, c.args[1]);
            try w.print("    if (!jig_m_arena_is_alive((void*)({s}), (uint64_t)({s}))) jig_m_panic(\"stale arena handle\");\n", .{ ap, hp });
            return;
        } else if (std.mem.eql(u8, method, "remove") and c.args.len >= 2) {
            const hp = try emitOperand(ctx, w, f, c.args[1]);
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                const ct = cScalarType(placeResolvedType(f, dst), ctx.pool);
                try w.print("    *({s}*)({s}) = ({s})jig_m_arena_remove((void*)({s}), (uint64_t)({s}));\n", .{ ct, dst_addr, ct, ap, hp });
            } else {
                try w.print("    (void)jig_m_arena_remove((void*)({s}), (uint64_t)({s}));\n", .{ ap, hp });
            }
            return;
        } else if ((std.mem.eql(u8, method, "set") or std.mem.eql(u8, method, "setChecked")) and c.args.len >= 3) {
            const hp = try emitOperand(ctx, w, f, c.args[1]);
            const v_ty = operandType(f, c.args[2]);
            const vp = try emitOperand(ctx, w, f, c.args[2]);
            const is_chk = std.mem.eql(u8, method, "setChecked");
            const ptr_expr: []const u8 = if (isAggType(v_ty, ctx.pool))
                vp
            else blk: {
                try w.print("    {{ {s} _stmp = ({s})({s}); ", .{ cScalarType(v_ty, ctx.pool), cScalarType(v_ty, ctx.pool), vp });
                break :blk "&_stmp";
            };
            const close_b: []const u8 = if (isAggType(v_ty, ctx.pool)) "" else " }";
            if (is_chk) {
                try w.print("    if (!jig_m_arena_set((void*)({s}), (uint64_t)({s}), (const void*)({s}))) jig_m_panic(\"stale arena handle\");{s}\n", .{ ap, hp, ptr_expr, close_b });
            } else if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                const ct = cScalarType(placeResolvedType(f, dst), ctx.pool);
                try w.print("    *({s}*)({s}) = ({s})jig_m_arena_set((void*)({s}), (uint64_t)({s}), (const void*)({s}));{s}\n", .{ ct, dst_addr, ct, ap, hp, ptr_expr, close_b });
            } else {
                try w.print("    (void)jig_m_arena_set((void*)({s}), (uint64_t)({s}), (const void*)({s}));{s}\n", .{ ap, hp, ptr_expr, close_b });
            }
            return;
        } else if (std.mem.eql(u8, method, "len")) {
            if (c.dst) |dst| {
                const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
                try w.print("    *(int64_t*)({s}) = jig_m_arena_len((void*)({s}));\n", .{ dst_addr, ap });
            }
            return;
        } else if (std.mem.eql(u8, method, "deinit")) {
            try w.print("    jig_m_arena_deinit((void*)({s}));\n", .{ap});
            return;
        }
    }

    if ((std.mem.eql(u8, c.callee_name, "println_str") or std.mem.eql(u8, c.callee_name, "print_str")) and c.args.len == 1) {
        const arg0 = c.args[0];
        if (arg0 != .const_str and isAggType(operandType(f, arg0), ctx.pool)) {
            const av0 = try emitOperand(ctx, w, f, arg0);
            const helper = if (std.mem.eql(u8, c.callee_name, "println_str")) "jig_println_str_slice" else "jig_print_str_slice";
            try w.print("    {s}((const uint8_t*)({s}));\n", .{ helper, av0 });
            return;
        }
    }

    const sym = try sanitizeSym(ctx.allocator, c.callee_name);
    const callee_opt = ctx.fn_map.get(c.callee_name);
    const callee_sret = if (callee_opt) |cf| usesHiddenSret(cf, ctx.mono_mod, ctx.pool) else false;

    var arg_strs = std.ArrayList([]const u8).init(ctx.allocator);
    defer arg_strs.deinit();
    for (c.args, 0..) |arg, ai| {
        if (callee_opt) |cf| {
            var pi: usize = 0;
            var matched_loc: ?tir.LocalDecl = null;
            for (cf.locals) |loc| {
                if (loc.kind != .param) continue;
                if (pi == ai) {
                    matched_loc = loc;
                    break;
                }
                pi += 1;
            }
            if (matched_loc) |ml| {
                if (ml.pass_mode == .inout) {
                    switch (arg) {
                        .copy, .move_sink => |p| {
                            const pa = try emitPlaceAddr(ctx, w, f, p);
                            try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(uint8_t*)({s})", .{pa}));
                            continue;
                        },
                        else => {},
                    }
                }
                if (isAggType(ml.ty, ctx.pool) and arg == .null_val) {
                    const asz = @max(ctx.typeSize(ml.ty), 8);
                    const nt = ctx.freshTmp();
                    try w.print("    uint8_t _null_arg_{d}[{d}] = {{0}};\n", .{ nt, asz });
                    try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(const uint8_t*)_null_arg_{d}", .{nt}));
                    continue;
                }
                const av = try emitOperand(ctx, w, f, arg);
                if (isAggType(ml.ty, ctx.pool)) {
                    const arg_ty = operandType(f, arg);
                    if (ctx.pool.get(ml.ty) == .slice and arg == .const_str) {
                        const raw_s = arg.const_str;
                        const dec_len: usize = if (@import("../lexer.zig").decodeStringLiteral(ctx.allocator, raw_s)) |dec| dec.len else |_| (if (raw_s.len >= 2 and raw_s[0] == '"' and raw_s[raw_s.len - 1] == '"') raw_s.len - 2 else raw_s.len);
                        const nt = ctx.freshTmp();
                        try w.print("    _Alignas(8) uint8_t _str_arg_{d}[{d}] = {{0}}; *(const uint8_t**)_str_arg_{d} = (const uint8_t*)({s}); *(size_t*)(_str_arg_{d} + {d}) = {d}u;\n", .{
                            nt, types.active_target.ptr_bytes * 2, nt, av, nt, types.active_target.ptr_bytes, dec_len,
                        });
                        try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(const uint8_t*)_str_arg_{d}", .{nt}));
                    } else if (ctx.pool.get(ml.ty) == .slice and arg == .const_bytes) {
                        const raw_b = arg.const_bytes;
                        const nt = ctx.freshTmp();
                        try w.print("    _Alignas(8) uint8_t _bytes_arg_{d}[{d}] = {{0}}; *(const uint8_t**)_bytes_arg_{d} = (const uint8_t*)({s}); *(size_t*)(_bytes_arg_{d} + {d}) = {d}u;\n", .{
                            nt, types.active_target.ptr_bytes * 2, nt, av, nt, types.active_target.ptr_bytes, raw_b.len,
                        });
                        try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(const uint8_t*)_bytes_arg_{d}", .{nt}));
                    } else if (ctx.pool.get(ml.ty) == .optional and !isAggType(arg_ty, ctx.pool)) {
                        const asz = @max(ctx.typeSize(ml.ty), 16);
                        const nt = ctx.freshTmp();
                        try w.print("    uint8_t _opt_arg_{d}[{d}] = {{0}}; *(int64_t*)_opt_arg_{d} = 1LL; *({s}*)(_opt_arg_{d} + 8) = ({s})({s});\n", .{
                            nt, asz, nt, cScalarType(arg_ty, ctx.pool), nt, cScalarType(arg_ty, ctx.pool), av,
                        });
                        try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(const uint8_t*)_opt_arg_{d}", .{nt}));
                    } else {
                        try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "(const uint8_t*)({s})", .{av}));
                    }
                } else {
                    try arg_strs.append(try std.fmt.allocPrint(ctx.allocator, "({s})({s})", .{ cScalarType(ml.ty, ctx.pool), av }));
                }
                continue;
            }
        }
        const av = try emitOperand(ctx, w, f, arg);
        try arg_strs.append(av);
    }

    if (callee_sret) {
        const ret_sz: u64 = if (callee_opt) |cf| @max(ctx.typeSize(cf.ret_ty), 8) else 16;
        if (c.dst) |dst| {
            const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
            try w.print("    {s}({s}", .{ sym, dst_addr });
        } else {
            try w.print("    {{ _Alignas(8) uint8_t _discard[{d}] = {{0}}; {s}(_discard", .{ ret_sz, sym });
        }
        for (arg_strs.items) |as| try w.print(", {s}", .{as});
        if (c.dst != null) try w.writeAll(");\n") else try w.writeAll("); }\n");
    } else if (c.dst) |dst| {
        const d_ty = placeResolvedType(f, dst);
        const ct = cScalarType(d_ty, ctx.pool);
        if (dst.projections.len == 0 and ctx.promoted_scalars.contains(dst.local)) {
            try w.print("    _v{d} = ({s}){s}(", .{ dst.local, ct, sym });
        } else {
            const dst_addr = try emitPlaceAddr(ctx, w, f, dst);
            try w.print("    *({s}*)({s}) = ({s}){s}(", .{ ct, dst_addr, ct, sym });
        }
        for (arg_strs.items, 0..) |as, idx| {
            if (idx > 0) try w.writeAll(", ");
            try w.writeAll(as);
        }
        try w.writeAll(");\n");
    } else {
        try w.print("    {s}(", .{sym});
        for (arg_strs.items, 0..) |as, idx| {
            if (idx > 0) try w.writeAll(", ");
            try w.writeAll(as);
        }
        try w.writeAll(");\n");
    }
}

fn emitPlaceAddr(ctx: *Ctx, w: anytype, f: *const tir.TirFn, p: tir.Place) ![]const u8 {
    _ = w;
    var addr = if (ctx.promoted_scalars.contains(p.local))
        try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)&_v{d})", .{p.local})
    else
        try std.fmt.allocPrint(ctx.allocator, "_s{d}", .{p.local});
    var cur_ty = localType(f, p.local);
    for (p.projections, 0..) |proj, proj_idx| {
        switch (proj) {
            .field => |fld| {
                const off = ctx.fieldOffset(cur_ty, fld.name);
                addr = try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + {d})", .{ addr, off });
                cur_ty = fld.ty;
            },
            .index => |ix| {
                const idx_ty = localType(f, ix.idx_local);
                const idx_expr = if (ctx.promoted_scalars.contains(ix.idx_local))
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)_v{d})", .{ix.idx_local})
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)(*({s}*)_s{d}))", .{ cScalarType(idx_ty, ctx.pool), ix.idx_local });
                const elem_sz = @max(ctx.typeSize(ix.elem_ty), 1);
                const can_elide_bounds = (global_opt_level == .proven and !f.has_unsafe and
                    global_proved_sites.isProved(f.name, ix.span.file, @intCast(ix.span.byte_start), .bounds_check));
                switch (ctx.pool.get(cur_ty)) {
                    .slice => {
                        const hoisted = if (proj_idx == 0) ctx.hoisted_slices.get(p.local) else null;
                        if (hoisted) |hs| {
                            if (can_elide_bounds or ix.bounds_hoisted) {
                                if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                                const idx_assumed = if (can_elide_bounds)
                                    try std.fmt.allocPrint(ctx.allocator, "jig_m_assume_bounds({s}, _sl{d})", .{ idx_expr, p.local })
                                else
                                    idx_expr;
                                if (hs.is_scalar) {
                                    addr = try std.fmt.allocPrint(ctx.allocator, "(_sd{d} + ({s}))", .{ p.local, idx_assumed });
                                } else {
                                    addr = try std.fmt.allocPrint(ctx.allocator, "(_sd{d} + ({s}) * {d})", .{ p.local, idx_assumed, elem_sz });
                                }
                            } else {
                                ctx.stats.retained_checks += 1;
                                if (hs.is_scalar) {
                                    addr = try std.fmt.allocPrint(ctx.allocator, "(_sd{d} + jig_m_check_bounds({s}, _sl{d}))", .{ p.local, idx_expr, p.local });
                                } else {
                                    addr = try std.fmt.allocPrint(ctx.allocator, "(_sd{d} + jig_m_check_bounds({s}, _sl{d}) * {d})", .{ p.local, idx_expr, p.local, elem_sz });
                                }
                            }
                        } else if (can_elide_bounds or ix.bounds_hoisted) {
                            if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                            addr = try std.fmt.allocPrint(ctx.allocator, "(*(uint8_t**)({s}) + ({s}) * {d})", .{ addr, idx_expr, elem_sz });
                        } else {
                            ctx.stats.retained_checks += 1;
                            addr = try std.fmt.allocPrint(ctx.allocator, "(*(uint8_t**)({s}) + jig_m_check_bounds({s}, (int64_t)(*(size_t*)((uint8_t*)({s}) + {d}))) * {d})", .{ addr, idx_expr, addr, types.active_target.ptr_bytes, elem_sz });
                        }
                    },
                    .array => |ar| {
                        if (can_elide_bounds or ix.bounds_hoisted) {
                            if (can_elide_bounds) ctx.stats.elided_bounds_checks += 1;
                            const idx_assumed = if (can_elide_bounds)
                                try std.fmt.allocPrint(ctx.allocator, "jig_m_assume_bounds({s}, {d}LL)", .{ idx_expr, ar.len })
                            else
                                idx_expr;
                            addr = try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + ({s}) * {d})", .{ addr, idx_assumed, elem_sz });
                        } else {
                            ctx.stats.retained_checks += 1;
                            addr = try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + jig_m_check_bounds({s}, {d}LL) * {d})", .{ addr, idx_expr, ar.len, elem_sz });
                        }
                    },
                    else => {
                        addr = try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + {s} * {d})", .{ addr, idx_expr, elem_sz });
                    },
                }
                cur_ty = ix.elem_ty;
            },
            .deref_inout => |dt| {
                addr = try std.fmt.allocPrint(ctx.allocator, "(*(uint8_t**)({s}))", .{addr});
                cur_ty = dt;
            },
        }
    }
    return addr;
}

fn emitOperand(ctx: *Ctx, w: anytype, f: *const tir.TirFn, op: tir.Operand) ![]const u8 {
    switch (op) {
        .const_int => |ci| return try std.fmt.allocPrint(ctx.allocator, "{d}LL", .{ci.value}),
        .const_bool => |b| return if (b) "1" else "0",
        .null_val => return "0",
        .error_val => |ev| return try std.fmt.allocPrint(ctx.allocator, "{d}", .{lookupErrorTag(ctx.mono_mod, ev.tag)}),
        .const_bytes => |raw_b| {
            const ebid = ctx.freshTmp();
            try w.print("    static const uint8_t jig_eb_{d}[{d}] = {{ ", .{ ebid, if (raw_b.len == 0) 1 else raw_b.len });
            if (raw_b.len == 0) {
                try w.writeAll("0");
            } else {
                for (raw_b, 0..) |bv, bi| {
                    if (bi > 0) try w.writeAll(", ");
                    try w.print("0x{x:0>2}", .{bv});
                }
            }
            try w.writeAll(" };\n");
            return try std.fmt.allocPrint(ctx.allocator, "jig_eb_{d}", .{ebid});
        },
        .const_float => |fl| return try std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ fl.raw, if (fl.bits == 32) "f" else "" }),
        .const_str => |s| {
            var buf = std.ArrayList(u8).init(ctx.allocator);
            const dec = @import("../lexer.zig").decodeStringLiteral(ctx.allocator, s) catch
                (if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s[1 .. s.len - 1] else s);
            try buf.append('"');
            for (dec) |ch| {
                switch (ch) {
                    '"' => try buf.appendSlice("\\\""),
                    '\\' => try buf.appendSlice("\\\\"),
                    '\n' => try buf.appendSlice("\\n"),
                    '\r' => try buf.appendSlice("\\r"),
                    '\t' => try buf.appendSlice("\\t"),
                    else => {
                        if (ch < 32 or ch == 127) {
                            try buf.writer().print("\\x{x:0>2}", .{ch});
                        } else {
                            try buf.append(ch);
                        }
                    },
                }
            }
            try buf.append('"');
            return buf.toOwnedSlice();
        },
        .copy, .move_sink => |p| {
            if (p.projections.len == 0 and ctx.promoted_scalars.contains(p.local)) {
                return try std.fmt.allocPrint(ctx.allocator, "_v{d}", .{p.local});
            }
            const addr = try emitPlaceAddr(ctx, w, f, p);
            const p_ty = placeResolvedType(f, p);
            if (isAggType(p_ty, ctx.pool)) return addr;
            return try std.fmt.allocPrint(ctx.allocator, "(*({s}*)({s}))", .{ cScalarType(p_ty, ctx.pool), addr });
        },
    }
}

fn emitRvalue(ctx: *Ctx, w: anytype, f: *const tir.TirFn, rv: tir.Rvalue) ![]const u8 {
    return switch (rv) {
        .use => |op| return try emitOperand(ctx, w, f, op),
        .unary => |u| {
            const vr = try emitOperand(ctx, w, f, u.operand);
            const u_ty = operandType(f, u.operand);
            const is_flt = (u_ty == types.f32_ty or u_ty == types.f64_ty);
            return switch (u.op) {
                .neg => if (is_flt)
                    try std.fmt.allocPrint(ctx.allocator, "(-({s})({s}))", .{ cScalarType(u_ty, ctx.pool), vr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "(-(int64_t)({s}))", .{vr}),
                .not => try std.fmt.allocPrint(ctx.allocator, "(!({s}))", .{vr}),
                .bit_not => try std.fmt.allocPrint(ctx.allocator, "(~((int64_t)({s})))", .{vr}),
            };
        },
        .binary => |b| {
            const lr = try emitOperand(ctx, w, f, b.left);
            const rr = try emitOperand(ctx, w, f, b.right);
            const l_ty = operandType(f, b.left);
            const r_ty = operandType(f, b.right);
            const is_cmp = switch (b.op) { .lt, .le, .gt, .ge, .eq, .ne => true, else => false };
            const cmp_ty = if (b.left == .const_int) r_ty else l_ty;
            const is_u = if (is_cmp) isUnsignedType(cmp_ty, ctx.pool) else (isUnsignedType(b.ty, ctx.pool) or isUnsignedType(l_ty, ctx.pool));
            const is_flt_bin = (b.ty == types.f32_ty or b.ty == types.f64_ty) or (is_cmp and (l_ty == types.f32_ty or l_ty == types.f64_ty or r_ty == types.f32_ty or r_ty == types.f64_ty));
            if (is_flt_bin) {
                const fty = if (b.ty == types.f32_ty or b.ty == types.f64_ty) b.ty else if (l_ty == types.f32_ty or l_ty == types.f64_ty) l_ty else r_ty;
                const fct = cScalarType(fty, ctx.pool);
                const fop: []const u8 = switch (b.op) {
                    .add => "+",
                    .sub => "-",
                    .mul => "*",
                    .div => "/",
                    .lt => "<",
                    .le => "<=",
                    .gt => ">",
                    .ge => ">=",
                    .eq => "==",
                    .ne => "!=",
                    else => "+",
                };
                if (is_cmp) {
                    return try std.fmt.allocPrint(ctx.allocator, "((({s})({s})) {s} (({s})({s})))", .{ fct, lr, fop, fct, rr });
                }
                return try std.fmt.allocPrint(ctx.allocator, "(({s})((({s})({s})) {s} (({s})({s}))))", .{ fct, fct, lr, fop, fct, rr });
            }
            if ((b.op == .eq or b.op == .ne) and
                (ctx.pool.get(l_ty) == .enum_type or ctx.pool.get(r_ty) == .enum_type or
                ctx.pool.get(l_ty) == .optional or ctx.pool.get(r_ty) == .optional))
            {
                const cmp_op = if (b.op == .eq) "==" else "!=";
                const lhs_t = if (ctx.pool.get(l_ty) == .enum_type or ctx.pool.get(l_ty) == .optional)
                    try std.fmt.allocPrint(ctx.allocator, "(*(int64_t*)({s}))", .{lr})
                else
                    try std.fmt.allocPrint(ctx.allocator, "(int64_t)({s})", .{lr});
                const rhs_t = if (ctx.pool.get(r_ty) == .enum_type or ctx.pool.get(r_ty) == .optional)
                    try std.fmt.allocPrint(ctx.allocator, "(*(int64_t*)({s}))", .{rr})
                else
                    try std.fmt.allocPrint(ctx.allocator, "(int64_t)({s})", .{rr});
                return try std.fmt.allocPrint(ctx.allocator, "({s} {s} {s})", .{ lhs_t, cmp_op, rhs_t });
            }
            return switch (b.op) {
                .add => blk: {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const ct = intCType(suf);
                    const proved_ovf = (global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow));
                    if (proved_ovf or b.overflow_proved_local) {
                        if (proved_ovf) ctx.stats.elided_overflow_checks += 1;
                        break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) + ({s})({s})))", .{ ct, ct, lr, ct, rr });
                    }
                    ctx.stats.retained_checks += 1;
                    break :blk try std.fmt.allocPrint(ctx.allocator, "jig_m_add_{s}(({s})({s}), ({s})({s}))", .{ suf, ct, lr, ct, rr });
                },
                .sub => blk: {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const ct = intCType(suf);
                    if (global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow))
                    {
                        ctx.stats.elided_overflow_checks += 1;
                        break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) - ({s})({s})))", .{ ct, ct, lr, ct, rr });
                    }
                    ctx.stats.retained_checks += 1;
                    break :blk try std.fmt.allocPrint(ctx.allocator, "jig_m_sub_{s}(({s})({s}), ({s})({s}))", .{ suf, ct, lr, ct, rr });
                },
                .mul => blk: {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const ct = intCType(suf);
                    if (global_opt_level == .proven and !f.has_unsafe and
                        global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow))
                    {
                        ctx.stats.elided_overflow_checks += 1;
                        break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) * ({s})({s})))", .{ ct, ct, lr, ct, rr });
                    }
                    ctx.stats.retained_checks += 1;
                    break :blk try std.fmt.allocPrint(ctx.allocator, "jig_m_mul_{s}(({s})({s}), ({s})({s}))", .{ suf, ct, lr, ct, rr });
                },
                .div => blk: {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const ct = intCType(suf);
                    const div_ok = global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .div_by_zero);
                    const ov_ok = if (is_u) true else global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow);
                    if (global_opt_level == .proven and !f.has_unsafe and div_ok and ov_ok) {
                        ctx.stats.elided_div_checks += 1;
                        if (is_u) {
                            break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) / ({s})jig_m_assume_nonzero_u64((uint64_t)({s}))))", .{ ct, ct, lr, ct, rr });
                        }
                        break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) / ({s})jig_m_assume_nonzero_i64((int64_t)({s}))))", .{ ct, ct, lr, ct, rr });
                    }
                    ctx.stats.retained_checks += 1;
                    break :blk try std.fmt.allocPrint(ctx.allocator, "jig_m_div_{s}(({s})({s}), ({s})({s}))", .{ suf, ct, lr, ct, rr });
                },
                .mod => blk: {
                    const suf = intHelperSuffix(ctx.pool, b.ty);
                    const ct = intCType(suf);
                    const div_ok = global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .div_by_zero);
                    const ov_ok = if (is_u) true else global_proved_sites.isProved(f.name, b.span.file, @intCast(b.span.byte_start), .arith_overflow);
                    if (global_opt_level == .proven and !f.has_unsafe and div_ok and ov_ok) {
                        ctx.stats.elided_div_checks += 1;
                        if (is_u) {
                            break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) % ({s})jig_m_assume_nonzero_u64((uint64_t)({s}))))", .{ ct, ct, lr, ct, rr });
                        }
                        break :blk try std.fmt.allocPrint(ctx.allocator, "(({s})(({s})({s}) % ({s})jig_m_assume_nonzero_i64((int64_t)({s}))))", .{ ct, ct, lr, ct, rr });
                    }
                    ctx.stats.retained_checks += 1;
                    break :blk try std.fmt.allocPrint(ctx.allocator, "jig_m_mod_{s}(({s})({s}), ({s})({s}))", .{ suf, ct, lr, ct, rr });
                },
                .add_wrap => try std.fmt.allocPrint(ctx.allocator, "((int64_t)((uint64_t)({s}) + (uint64_t)({s})))", .{ lr, rr }),
                .sub_wrap => try std.fmt.allocPrint(ctx.allocator, "((int64_t)((uint64_t)({s}) - (uint64_t)({s})))", .{ lr, rr }),
                .mul_wrap => try std.fmt.allocPrint(ctx.allocator, "((int64_t)((uint64_t)({s}) * (uint64_t)({s})))", .{ lr, rr }),
                .bit_and => try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) & (int64_t)({s}))", .{ lr, rr }),
                .bit_or => try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) | (int64_t)({s}))", .{ lr, rr }),
                .bit_xor => try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) ^ (int64_t)({s}))", .{ lr, rr }),
                .shl => try std.fmt.allocPrint(ctx.allocator, "jig_m_shl_i64((int64_t)({s}), (int64_t)({s}))", .{ lr, rr }),
                .shr => if (is_u)
                    try std.fmt.allocPrint(ctx.allocator, "jig_m_shr_u64((uint64_t)({s}), (uint64_t)({s}))", .{ lr, rr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "jig_m_shr_i64((int64_t)({s}), (int64_t)({s}))", .{ lr, rr }),
                .eq => try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) == (int64_t)({s}))", .{ lr, rr }),
                .ne => try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) != (int64_t)({s}))", .{ lr, rr }),
                .lt => if (is_u)
                    try std.fmt.allocPrint(ctx.allocator, "((uint64_t)({s}) < (uint64_t)({s}))", .{ lr, rr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) < (int64_t)({s}))", .{ lr, rr }),
                .le => if (is_u)
                    try std.fmt.allocPrint(ctx.allocator, "((uint64_t)({s}) <= (uint64_t)({s}))", .{ lr, rr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) <= (int64_t)({s}))", .{ lr, rr }),
                .gt => if (is_u)
                    try std.fmt.allocPrint(ctx.allocator, "((uint64_t)({s}) > (uint64_t)({s}))", .{ lr, rr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) > (int64_t)({s}))", .{ lr, rr }),
                .ge => if (is_u)
                    try std.fmt.allocPrint(ctx.allocator, "((uint64_t)({s}) >= (uint64_t)({s}))", .{ lr, rr })
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)({s}) >= (int64_t)({s}))", .{ lr, rr }),
                .and_op => try std.fmt.allocPrint(ctx.allocator, "(({s}) && ({s}))", .{ lr, rr }),
                .or_op => try std.fmt.allocPrint(ctx.allocator, "(({s}) || ({s}))", .{ lr, rr }),
            };
        },
        .cast => |c| {
            const vr = try emitOperand(ctx, w, f, c.operand);
            return try std.fmt.allocPrint(ctx.allocator, "(({s})({s}))", .{ cScalarType(c.target_ty, ctx.pool), vr });
        },
        .fn_addr => |fname| {
            var resolved = fname;
            for (ctx.mono_mod.functions) |*mf| {
                if (std.mem.eql(u8, mf.name, fname) or std.mem.endsWith(u8, mf.name, fname)) {
                    resolved = mf.name;
                    break;
                }
            }
            const cn = try sanitizeSym(ctx.allocator, resolved);
            return try std.fmt.allocPrint(ctx.allocator, "((uint64_t)(uintptr_t)&{s})", .{cn});
        },
        .bit_cast => |bc| {
            const vr = try emitOperand(ctx, w, f, bc.operand);
            const id = ctx.freshTmp();
            const src_c = cScalarType(bc.src_ty, ctx.pool);
            const dst_c = cScalarType(bc.target_ty, ctx.pool);
            if (isAggType(bc.src_ty, ctx.pool) or isAggType(bc.target_ty, ctx.pool)) {
                const sz = ctx.typeSize(bc.target_ty);
                const tmp_dst = try std.fmt.allocPrint(ctx.allocator, "_bc_d_{d}", .{id});
                try w.print("    uint8_t {s}[{d}];\n", .{ tmp_dst, @max(sz, 1) });
                if (isAggType(bc.src_ty, ctx.pool)) {
                    try w.print("    memcpy({s}, (const void*)({s}), {d});\n", .{ tmp_dst, vr, sz });
                } else {
                    try w.print("    {s} _bc_s_{d} = ({s})({s});\n", .{ src_c, id, src_c, vr });
                    try w.print("    memcpy({s}, &_bc_s_{d}, {d});\n", .{ tmp_dst, id, sz });
                }
                if (isAggType(bc.target_ty, ctx.pool)) {
                    return try std.fmt.allocPrint(ctx.allocator, "((void*){s})", .{tmp_dst});
                } else {
                    try w.print("    {s} _bc_r_{d}; memcpy(&_bc_r_{d}, {s}, sizeof(_bc_r_{d}));\n", .{ dst_c, id, id, tmp_dst, id });
                    return try std.fmt.allocPrint(ctx.allocator, "_bc_r_{d}", .{id});
                }
            }
            try w.print("    {s} _bc_s_{d} = ({s})({s});\n", .{ src_c, id, src_c, vr });
            try w.print("    {s} _bc_d_{d}; memcpy(&_bc_d_{d}, &_bc_s_{d}, sizeof(_bc_d_{d}));\n", .{ dst_c, id, id, id, id });
            return try std.fmt.allocPrint(ctx.allocator, "_bc_d_{d}", .{id});
        },
        .addr_of => |ao| {
            const addr = try emitPlaceAddr(ctx, w, f, ao.place);
            return try std.fmt.allocPrint(ctx.allocator, "((void*)({s}))", .{addr});
        },
        .ptr_deref => |pd| {
            const pv = try emitOperand(ctx, w, f, pd.ptr);
            if (isAggType(pd.elem_ty, ctx.pool)) {
                return try std.fmt.allocPrint(ctx.allocator, "((void*)({s}))", .{pv});
            }
            const ct = cScalarType(pd.elem_ty, ctx.pool);
            if (pd.is_volatile) {
                return try std.fmt.allocPrint(ctx.allocator, "(*(volatile {s}*)({s}))", .{ ct, pv });
            }
            return try std.fmt.allocPrint(ctx.allocator, "(*({s}*)({s}))", .{ ct, pv });
        },
        .ptr_arith => |pa| {
            const pv = try emitOperand(ctx, w, f, pa.ptr);
            const ov = try emitOperand(ctx, w, f, pa.offset);
            const esz = @max(ctx.typeSize(pa.elem_ty), 1);
            const op_ch: []const u8 = if (pa.is_sub) "-" else "+";
            return try std.fmt.allocPrint(ctx.allocator, "((void*)((uint8_t*)({s}) {s} ((int64_t)({s}) * {d})))", .{ pv, op_ch, ov, esz });
        },
        .ptr_cast => |pc| {
            const vv = try emitOperand(ctx, w, f, pc.val);
            return try std.fmt.allocPrint(ctx.allocator, "((void*)({s}))", .{vv});
        },
        .int_from_ptr => |ip| {
            const vv = try emitOperand(ctx, w, f, ip.val);
            return try std.fmt.allocPrint(ctx.allocator, "((uint64_t)(uintptr_t)({s}))", .{vv});
        },
        .ptr_from_int => |pi| {
            const vv = try emitOperand(ctx, w, f, pi.val);
            return try std.fmt.allocPrint(ctx.allocator, "((void*)(uintptr_t)({s}))", .{vv});
        },
        .slice_from_raw_parts => return "NULL",
        .slice_ptr => |sp| {
            switch (sp.slice) {
                .copy, .move_sink => |p| {
                    if (p.projections.len == 0 and ctx.hoisted_slices.contains(p.local)) {
                        return try std.fmt.allocPrint(ctx.allocator, "((void*)_sd{d})", .{p.local});
                    }
                },
                else => {},
            }
            const sv = try emitOperand(ctx, w, f, sp.slice);
            return try std.fmt.allocPrint(ctx.allocator, "(*(void**)({s}))", .{sv});
        },
        .bit_builtin => |bb| {
            const vr = try emitOperand(ctx, w, f, bb.operand);
            const bits: u16 = switch (ctx.pool.get(bb.op_ty)) {
                .int_type => |im| im.effectiveBits(),
                else => 64,
            };
            const tmp_id = ctx.freshTmp();
            if (bits == 128) {
                try w.print("    unsigned __int128 _bb_v_{d} = (unsigned __int128)({s});\n", .{ tmp_id, vr });
                return switch (bb.kind) {
                    .byte_swap => try std.fmt.allocPrint(ctx.allocator, "(((unsigned __int128)__builtin_bswap64((uint64_t)_bb_v_{d}) << 64) | (unsigned __int128)__builtin_bswap64((uint64_t)(_bb_v_{d} >> 64)))", .{ tmp_id, tmp_id }),
                    .clz => try std.fmt.allocPrint(ctx.allocator, "((_bb_v_{d} == 0) ? 128ULL : (((uint64_t)(_bb_v_{d} >> 64) != 0) ? (uint64_t)__builtin_clzll((uint64_t)(_bb_v_{d} >> 64)) : (64ULL + (uint64_t)__builtin_clzll((uint64_t)_bb_v_{d}))))", .{ tmp_id, tmp_id, tmp_id, tmp_id }),
                    .ctz => try std.fmt.allocPrint(ctx.allocator, "((_bb_v_{d} == 0) ? 128ULL : (((uint64_t)_bb_v_{d} != 0) ? (uint64_t)__builtin_ctzll((uint64_t)_bb_v_{d}) : (64ULL + (uint64_t)__builtin_ctzll((uint64_t)(_bb_v_{d} >> 64)))))", .{ tmp_id, tmp_id, tmp_id, tmp_id }),
                    .pop_count => try std.fmt.allocPrint(ctx.allocator, "((uint64_t)__builtin_popcountll((uint64_t)_bb_v_{d}) + (uint64_t)__builtin_popcountll((uint64_t)(_bb_v_{d} >> 64)))", .{ tmp_id, tmp_id }),
                };
            }
            const mask_expr: []const u8 = switch (bits) {
                8 => "(uint64_t)(uint8_t)",
                16 => "(uint64_t)(uint16_t)",
                32 => "(uint64_t)(uint32_t)",
                else => "(uint64_t)",
            };
            try w.print("    uint64_t _bb_v_{d} = {s}({s});\n", .{ tmp_id, mask_expr, vr });
            return switch (bb.kind) {
                .byte_swap => switch (bits) {
                    16 => try std.fmt.allocPrint(ctx.allocator, "(uint16_t)__builtin_bswap16((uint16_t)_bb_v_{d})", .{tmp_id}),
                    32 => try std.fmt.allocPrint(ctx.allocator, "(uint32_t)__builtin_bswap32((uint32_t)_bb_v_{d})", .{tmp_id}),
                    else => try std.fmt.allocPrint(ctx.allocator, "(uint64_t)__builtin_bswap64(_bb_v_{d})", .{tmp_id}),
                },
                .clz => try std.fmt.allocPrint(ctx.allocator, "((_bb_v_{d} == 0ULL) ? {d}ULL : ((uint64_t)__builtin_clzll(_bb_v_{d}) - {d}ULL))", .{ tmp_id, bits, tmp_id, 64 - bits }),
                .ctz => try std.fmt.allocPrint(ctx.allocator, "((_bb_v_{d} == 0ULL) ? {d}ULL : (uint64_t)__builtin_ctzll(_bb_v_{d}))", .{ tmp_id, bits, tmp_id }),
                .pop_count => try std.fmt.allocPrint(ctx.allocator, "(uint64_t)__builtin_popcountll(_bb_v_{d})", .{tmp_id}),
            };
        },
        .slice_len => |p| {
            const p_ty = placeResolvedType(f, p);
            return switch (ctx.pool.get(p_ty)) {
                .array => |ar| try std.fmt.allocPrint(ctx.allocator, "{d}LL", .{ar.len}),
                else => if (p.projections.len == 0 and ctx.hoisted_slices.contains(p.local))
                    try std.fmt.allocPrint(ctx.allocator, "_sl{d}", .{p.local})
                else
                    try std.fmt.allocPrint(ctx.allocator, "((int64_t)(*(size_t*)((uint8_t*)({s}) + {d})))", .{ try emitPlaceAddr(ctx, w, f, p), types.active_target.ptr_bytes }),
            };
        },
        .opt_is_some => |oi| try std.fmt.allocPrint(ctx.allocator, "((*(int64_t*)({s})) != 0)", .{try emitOperand(ctx, w, f, oi)}),
        .opt_unwrap => |ou| {
            const r = try emitOperand(ctx, w, f, ou.opt);
            if (ctx.pool.get(ou.inner_ty) == .void_type or ctx.pool.get(ou.inner_ty) == .never_type) return "0";
            if (isAggType(ou.inner_ty, ctx.pool)) return try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + 8)", .{r});
            return try std.fmt.allocPrint(ctx.allocator, "(*({s}*)((uint8_t*)({s}) + 8))", .{ cScalarType(ou.inner_ty, ctx.pool), r });
        },
        .err_is_ok => |ei| try std.fmt.allocPrint(ctx.allocator, "((*(int64_t*)({s})) == 0)", .{try emitOperand(ctx, w, f, ei)}),
        .err_unwrap_val => |eu| {
            const r = try emitOperand(ctx, w, f, eu.union_val);
            if (ctx.pool.get(eu.ok_ty) == .void_type or ctx.pool.get(eu.ok_ty) == .never_type) return "0";
            if (isAggType(eu.ok_ty, ctx.pool)) return try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + 8)", .{r});
            return try std.fmt.allocPrint(ctx.allocator, "(*({s}*)((uint8_t*)({s}) + 8))", .{ cScalarType(eu.ok_ty, ctx.pool), r });
        },
        .err_unwrap_tag => |et| try std.fmt.allocPrint(ctx.allocator, "(*(int64_t*)({s}))", .{try emitOperand(ctx, w, f, et)}),
        .enum_tag => |et| try std.fmt.allocPrint(ctx.allocator, "(*(int64_t*)({s}))", .{try emitOperand(ctx, w, f, et)}),
        .enum_payload => |ep| {
            const r = try emitOperand(ctx, w, f, ep.val);
            if (ctx.pool.get(ep.payload_ty) == .void_type or ctx.pool.get(ep.payload_ty) == .never_type) return "0";
            if (isAggType(ep.payload_ty, ctx.pool)) return try std.fmt.allocPrint(ctx.allocator, "((uint8_t*)({s}) + 8)", .{r});
            return try std.fmt.allocPrint(ctx.allocator, "(*({s}*)((uint8_t*)({s}) + 8))", .{ cScalarType(ep.payload_ty, ctx.pool), r });
        },
        .aggregate_struct, .aggregate_enum, .subslice, .aggregate_array, .opt_some, .err_ok, .err_wrap_tag => unreachable,
    };
}

fn appendCcPrefix(allocator: std.mem.Allocator, argv_list: *std.ArrayList([]const u8)) !void {
    if (global_target_triple) |triple| {
        const zig_exe = @import("../codegen.zig").findZigExecutable(allocator) catch "zig";
        try argv_list.appendSlice(&[_][]const u8{ zig_exe, "cc", "-target", triple });
    } else {
        try argv_list.append(global_cc orelse "cc");
        if (std.posix.getenv("JIG_SANITIZE")) |san| {
            if (std.mem.eql(u8, san, "thread")) {
                try argv_list.append("-fsanitize=thread");
                try argv_list.append("-g");
            }
        }
    }
}

fn appendTuningFlags(allocator: std.mem.Allocator, argv_list: *std.ArrayList([]const u8)) !void {
    if (global_cpu) |cpu| {
        if (global_target_triple == null and !global_wasm32 and !global_freestanding and cpu.len > 0) {
            const flag = try std.fmt.allocPrint(allocator, "-march={s}", .{cpu});
            try argv_list.append(flag);
        }
    }
    if (global_lto and !global_debug_info and global_opt_level != .debug and !global_freestanding) {
        try argv_list.append("-flto");
    }
}

fn isWindowsTarget() bool {
    if (global_target_triple) |triple| {
        return std.mem.indexOf(u8, triple, "windows") != null;
    }
    return @import("builtin").os.tag == .windows;
}

fn cOptFlag() []const u8 {
    return if (global_debug_info or global_opt_level == .debug) "-O0" else if (global_opt_level == .proven) "-O3" else "-O2";
}

/// Compiles a single C11 unit to a relocatable `.o` object file (T44.1).
pub fn compileCToObj(allocator: std.mem.Allocator, c_path: []const u8, out_obj: []const u8) !void {
    var argv_list = std.ArrayList([]const u8).init(allocator);
    defer argv_list.deinit();
    try appendCcPrefix(allocator, &argv_list);
    try argv_list.appendSlice(&[_][]const u8{
        "-std=c11", cOptFlag(), "-c",
        "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
        "-fwrapv", "-fno-strict-aliasing",
    });
    try appendTuningFlags(allocator, &argv_list);
    if (global_debug_info or global_opt_level == .debug) try argv_list.append("-g");
    if (global_wasm32) try argv_list.append("-DJIG_WASM32=1");
    try argv_list.appendSlice(&[_][]const u8{ c_path, "-o", out_obj });
    try runSubprocess(allocator, argv_list.items);
}

/// Links a list of `.o` object files into an executable (T44.1, T44.3).
pub fn linkObjsToExe(allocator: std.mem.Allocator, obj_paths: []const []const u8, out_exe: []const u8) !void {
    var argv_list = std.ArrayList([]const u8).init(allocator);
    defer argv_list.deinit();
    try appendCcPrefix(allocator, &argv_list);
    if (global_target_triple) |triple| {
        if (std.mem.endsWith(u8, triple, "-musl")) try argv_list.append("-static");
    }
    if (global_lto and !global_debug_info and global_opt_level != .debug and !global_freestanding) {
        try argv_list.append("-flto");
    }
    for (obj_paths) |op| try argv_list.append(op);
    for (global_extra_links) |extra| try argv_list.append(extra);
    try argv_list.appendSlice(&[_][]const u8{ "-o", out_exe });
    if (!global_wasm32 and !global_freestanding) {
        if (isWindowsTarget()) {
            try argv_list.append("-lws2_32");
            try argv_list.append("-lbcrypt");
            try argv_list.append("-lm");
        } else {
            try argv_list.append("-lpthread");
            try argv_list.append("-lm");
        }
    }
    for (global_link_libs) |lib| {
        const flag = try std.fmt.allocPrint(allocator, "-l{s}", .{lib});
        try argv_list.append(flag);
    }
    try runSubprocess(allocator, argv_list.items);
}

/// Compiles generated C11 source to a native or cross-target executable (or freestanding `.o`).
pub fn compileCToExe(allocator: std.mem.Allocator, c_path: []const u8, out_exe: []const u8) !void {
    if (global_freestanding) {
        const fs_argv = [_][]const u8{
            "cc", "-std=c11", "-DJIG_FREESTANDING=1", "-ffreestanding", "-nostdlib", "-fno-builtin", "-c",
            cOptFlag(), "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
            "-fwrapv", "-fno-strict-aliasing", c_path, "-o", out_exe,
        };
        var fs_child = std.process.Child.init(&fs_argv, allocator);
        fs_child.stderr_behavior = .Pipe;
        fs_child.stdout_behavior = .Pipe;
        try fs_child.spawn();
        _ = try fs_child.stderr.?.readToEndAlloc(allocator, 256 * 1024);
        _ = try fs_child.stdout.?.readToEndAlloc(allocator, 256 * 1024);
        const fs_term = try fs_child.wait();
        if (fs_term != .Exited or fs_term.Exited != 0) return error.C11CompileFailed;
        return;
    }
    const os_c_src = @import("build_options").jig_os_c;
    const os_c_path = try std.fmt.allocPrint(allocator, "{s}.jig_os.c", .{c_path});
    defer allocator.free(os_c_path);
    const has_os_c = os_c_src.len > 0 and !global_wasm32;
    if (has_os_c) {
        try std.fs.cwd().writeFile(.{ .sub_path = os_c_path, .data = os_c_src });
    }
    var argv_list = std.ArrayList([]const u8).init(allocator);
    defer argv_list.deinit();
    try appendCcPrefix(allocator, &argv_list);
    try argv_list.appendSlice(&[_][]const u8{
        "-std=c11", cOptFlag(),
        "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
        "-fwrapv", "-fno-strict-aliasing",
    });
    try appendTuningFlags(allocator, &argv_list);
    if (global_debug_info or global_opt_level == .debug) try argv_list.append("-g");
    if (global_wasm32) try argv_list.append("-DJIG_WASM32=1");
    if (global_target_triple) |triple| {
        if (std.mem.endsWith(u8, triple, "-musl")) try argv_list.append("-static");
    }
    try argv_list.append(c_path);
    if (has_os_c) try argv_list.append(os_c_path);
    for (global_extra_links) |extra| try argv_list.append(extra);
    try argv_list.appendSlice(&[_][]const u8{ "-o", out_exe });
    if (!global_wasm32 and !global_freestanding) {
        if (isWindowsTarget()) {
            try argv_list.append("-lws2_32");
            try argv_list.append("-lbcrypt");
            try argv_list.append("-lm");
        } else {
            try argv_list.append("-lpthread");
            try argv_list.append("-lm");
        }
    }
    for (global_link_libs) |lib| {
        const flag = try std.fmt.allocPrint(allocator, "-l{s}", .{lib});
        try argv_list.append(flag);
    }
    var child = std.process.Child.init(argv_list.items, allocator);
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

fn runSubprocess(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    var child = std.process.Child.init(argv, allocator);
    child.stderr_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const stderr_buf = try child.stderr.?.readToEndAlloc(allocator, 256 * 1024);
    defer allocator.free(stderr_buf);
    _ = try child.stdout.?.readToEndAlloc(allocator, 256 * 1024);
    const term = try child.wait();
    if (term != .Exited or term.Exited != 0) {
        std.debug.print("command failed (exit {d}):\n{s}\n", .{ if (term == .Exited) term.Exited else 1, stderr_buf });
        return error.C11CompileFailed;
    }
}

pub fn compileCToArtifact(allocator: std.mem.Allocator, c_path: []const u8, out_path: []const u8, mode: EmitMode) !void {
    if (mode == .exe) return compileCToExe(allocator, c_path, out_path);

    const os_c_src = @import("build_options").jig_os_c;
    const os_c_path = try std.fmt.allocPrint(allocator, "{s}.jig_os.c", .{c_path});
    const has_os_c = os_c_src.len > 0;
    if (has_os_c) {
        try std.fs.cwd().writeFile(.{ .sub_path = os_c_path, .data = os_c_src });
    }

    if (mode == .obj) {
        var argv = std.ArrayList([]const u8).init(allocator);
        try argv.appendSlice(&.{
            "cc", "-std=c11", if (global_debug_info or global_opt_level == .debug) "-O0" else if (global_opt_level == .proven) "-O3" else "-O2",
            "-fPIC", "-c", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
            "-fwrapv", "-fno-strict-aliasing", c_path, "-o", out_path,
        });
        return runSubprocess(allocator, argv.items);
    }

    if (mode == .shared_lib) {
        var argv = std.ArrayList([]const u8).init(allocator);
        try argv.appendSlice(&.{
            "cc", "-std=c11", if (global_debug_info or global_opt_level == .debug) "-O0" else if (global_opt_level == .proven) "-O3" else "-O2",
            "-fPIC", "-shared", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
            "-fwrapv", "-fno-strict-aliasing", c_path,
        });
        if (has_os_c) try argv.append(os_c_path);
        for (global_extra_links) |extra| try argv.append(extra);
        try argv.appendSlice(&.{ "-o", out_path });
        for (global_link_libs) |lib| {
            try argv.append(try std.fmt.allocPrint(allocator, "-l{s}", .{lib}));
        }
        return runSubprocess(allocator, argv.items);
    }

    // static_lib: cc -c -fPIC -> ar rcs
    const main_o = try std.fmt.allocPrint(allocator, "{s}.o", .{c_path});
    try runSubprocess(allocator, &.{
        "cc", "-std=c11", if (global_debug_info or global_opt_level == .debug) "-O0" else if (global_opt_level == .proven) "-O3" else "-O2",
        "-fPIC", "-c", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-unused-function",
        "-fwrapv", "-fno-strict-aliasing", c_path, "-o", main_o,
    });
    var ar_argv = std.ArrayList([]const u8).init(allocator);
    try ar_argv.appendSlice(&.{ "ar", "rcs", out_path, main_o });
    if (has_os_c) {
        const os_o = try std.fmt.allocPrint(allocator, "{s}.jig_os.o", .{c_path});
        try runSubprocess(allocator, &.{ "cc", "-std=c11", "-O2", "-fPIC", "-c", os_c_path, "-o", os_o });
        try ar_argv.append(os_o);
    }
    for (global_extra_links) |extra| try ar_argv.append(extra);
    return runSubprocess(allocator, ar_argv.items);
}

fn cHeaderType(allocator: std.mem.Allocator, ty: types.TypeId, pool: *const types.TypePool) ![]const u8 {
    return switch (pool.get(ty)) {
        .void_type, .never_type => "void",
        .bool_type => "bool",
        .int_type => |im| switch (im.bits) {
            8 => if (im.is_signed) "int8_t" else "uint8_t",
            16 => if (im.is_signed) "int16_t" else "uint16_t",
            32 => if (im.is_signed) "int32_t" else "uint32_t",
            else => if (im.is_signed) "int64_t" else "uint64_t",
        },
        .float_type => |fm| if (fm.bits == 32) "float" else "double",
        .anyopaque_type => "void",
        .raw_ptr => |rp| blk: {
            const inn = try cHeaderType(allocator, rp.elem, pool);
            if (rp.is_const) {
                break :blk try std.fmt.allocPrint(allocator, "const {s}*", .{inn});
            }
            break :blk try std.fmt.allocPrint(allocator, "{s}*", .{inn});
        },
        .struct_type => |st| st.name,
        else => "void*",
    };
}

pub fn emitCHeader(
    allocator: std.mem.Allocator,
    ast_mod: *const @import("../ast.zig").Module,
    typed: *const @import("../sema.zig").TypedModule,
    guard_name: []const u8,
) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    const w = out.writer();
    try w.print("/* Auto-generated by `jig build --emit=c-header` */\n", .{});
    try w.print("#ifndef {s}\n#define {s}\n\n", .{ guard_name, guard_name });
    try w.writeAll("#include <stdint.h>\n#include <stddef.h>\n#include <stdbool.h>\n\n");
    try w.writeAll("#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n");

    // Exported extern struct / extern union definitions
    for (ast_mod.decls) |d| {
        if (d == .struct_decl) {
            const sd = d.struct_decl;
            if (!sd.is_pub or (sd.layout_kind != .extern_c and sd.layout_kind != .extern_union)) continue;
            const kw = if (sd.layout_kind == .extern_union) "union" else "struct";
            try w.print("typedef {s} {s} {{\n", .{ kw, sd.name });
            if (typed.struct_ids.get(sd.name)) |tid| {
                if (typed.pool.get(tid) == .struct_type) {
                    const st = typed.pool.get(tid).struct_type;
                    for (st.fields) |f| {
                        const ct = try cHeaderType(allocator, f.ty, typed.pool);
                        try w.print("    {s} {s};\n", .{ ct, f.name });
                    }
                }
            }
            try w.print("}} {s};\n\n", .{sd.name});
        }
    }

    // Exported pub non-generic functions (omitting main)
    var seen_fns = std.StringHashMap(void).init(allocator);
    defer seen_fns.deinit();
    for (ast_mod.decls) |d| {
        if (d == .impl_fn) {
            const f = d.impl_fn;
            if (!f.is_pub or f.generic_params.len > 0 or std.mem.eql(u8, f.name, "main")) continue;
            if (seen_fns.contains(f.name)) continue;
            try seen_fns.put(f.name, {});
            if (typed.fn_sigs.get(f.name)) |sig_id| {
                const sn = typed.pool.get(sig_id);
                if (sn == .fn_sig) {
                    const ret_ct = try cHeaderType(allocator, sn.fn_sig.ret, typed.pool);
                    try w.print("{s} {s}(", .{ ret_ct, f.name });
                    for (sn.fn_sig.params, 0..) |pm, pi| {
                        if (pi > 0) try w.writeAll(", ");
                        const pt_ct = try cHeaderType(allocator, pm.ty, typed.pool);
                        const pname = if (pi < f.params.len) f.params[pi].name else "arg";
                        if (pm.mode == .inout) {
                            try w.print("{s}* {s}", .{ pt_ct, pname });
                        } else if (isAggType(pm.ty, typed.pool)) {
                            try w.print("const {s}* {s}", .{ pt_ct, pname });
                        } else {
                            try w.print("{s} {s}", .{ pt_ct, pname });
                        }
                    }
                    if (sn.fn_sig.params.len == 0) try w.writeAll("void");
                    try w.writeAll(");\n");
                }
            }
        }
    }

    try w.writeAll("\n#ifdef __cplusplus\n}\n#endif\n\n");
    try w.print("#endif /* {s} */\n", .{guard_name});
    return out.toOwnedSlice();
}
