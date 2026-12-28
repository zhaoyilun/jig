const std = @import("std");
const ast = @import("ast.zig");

// Inlined legacy JirModule for --backend=zig oracle (Spec 09 §3.2)

/// Lightweight typed Jig Intermediate Representation (M1).
/// Lowered directly from a semantically validated `ast.Module`.
/// In Milestone 2, JIR feeds both the Z3 SMT-LIB2 encoder and the Zig backend.
pub const JirModule = struct {
    source_file: []const u8,
    consts: []const ast.ConstDecl,
    enums: []const ast.EnumDecl = &.{},
    error_sets: []const ast.ErrorSetDecl = &.{},
    structs: []const ast.StructDecl,
    unsafe_globals: []const ast.GlobalVarDecl,
    impls: []const ast.FnDecl,
    specs: []const ast.FnDecl,
    externs: []const ast.FnDecl = &.{},
};

pub fn lowerFromAst(allocator: std.mem.Allocator, module: *const ast.Module) !JirModule {
    var consts = std.ArrayList(ast.ConstDecl).init(allocator);
    var enums = std.ArrayList(ast.EnumDecl).init(allocator);
    var error_sets = std.ArrayList(ast.ErrorSetDecl).init(allocator);
    var structs = std.ArrayList(ast.StructDecl).init(allocator);
    var unsafe_globals = std.ArrayList(ast.GlobalVarDecl).init(allocator);
    var impls = std.ArrayList(ast.FnDecl).init(allocator);
    var specs = std.ArrayList(ast.FnDecl).init(allocator);
    var externs = std.ArrayList(ast.FnDecl).init(allocator);

    for (module.decls) |d| {
        switch (d) {
            .const_decl => |c| try consts.append(c),
            .struct_decl => |s| try structs.append(s),
            .global_var => |gv| {
                if (gv.is_unsafe) try unsafe_globals.append(gv);
            },
            .impl_fn => |f| try impls.append(f),
            .spec_fn => |f| try specs.append(f),
            .extern_fn => |f| try externs.append(f),
            .interface_decl, .test_decl, .bench_decl => {},
            .enum_decl => |ed| try enums.append(ed),
            .error_set_decl => |esd| try error_sets.append(esd),
        }
    }

    return .{
        .source_file = module.file,
        .consts = try consts.toOwnedSlice(),
        .enums = try enums.toOwnedSlice(),
        .error_sets = try error_sets.toOwnedSlice(),
        .structs = try structs.toOwnedSlice(),
        .unsafe_globals = try unsafe_globals.toOwnedSlice(),
        .impls = try impls.toOwnedSlice(),
        .specs = try specs.toOwnedSlice(),
        .externs = try externs.toOwnedSlice(),
    };
}


pub const ImportedJir = struct {
    alias: []const u8,
    jm: *const JirModule,
};

pub const shared_runtime_zig: []const u8 =
    \\// Generated shared runtime for jig Zig backend — DO NOT EDIT
    \\const std = @import("std");
    \\
    \\pub fn JigHandle(comptime T: type) type {
    \\    _ = T;
    \\    return struct { index: u32, generation: u32 };
    \\}
    \\
    \\pub fn JigArena(comptime T: type) type {
    \\    const H = JigHandle(T);
    \\    const Slot = struct { value: T = undefined, generation: u32 = 1, alive: bool = false };
    \\    return struct {
    \\        const Self = @This();
    \\        allocator: std.mem.Allocator,
    \\        slots: std.ArrayList(Slot),
    \\        free_list: std.ArrayList(u32),
    \\        live_count: usize = 0,
    \\        pub fn init() Self {
    \\            const allocator = std.heap.page_allocator;
    \\            return .{ .allocator = allocator, .slots = std.ArrayList(Slot).init(allocator), .free_list = std.ArrayList(u32).init(allocator), .live_count = 0 };
    \\        }
    \\        pub fn withCapacity(cap: usize) !Self {
    \\            const allocator = std.heap.page_allocator;
    \\            var slots = std.ArrayList(Slot).init(allocator);
    \\            try slots.ensureTotalCapacity(cap);
    \\            return .{ .allocator = allocator, .slots = slots, .free_list = std.ArrayList(u32).init(allocator), .live_count = 0 };
    \\        }
    \\        pub fn deinit(self: *Self) void {
    \\            self.slots.deinit();
    \\            self.free_list.deinit();
    \\            self.live_count = 0;
    \\        }
    \\        pub fn alloc(self: *Self, value: T) !H {
    \\            if (self.free_list.items.len > 0) {
    \\                const idx = self.free_list.pop();
    \\                self.slots.items[idx].value = value;
    \\                self.slots.items[idx].alive = true;
    \\                self.live_count += 1;
    \\                return H{ .index = idx, .generation = self.slots.items[idx].generation };
    \\            }
    \\            const idx: u32 = @intCast(self.slots.items.len);
    \\            try self.slots.append(.{ .value = value, .generation = 1, .alive = true });
    \\            self.live_count += 1;
    \\            return H{ .index = idx, .generation = 1 };
    \\        }
    \\        pub fn get(self: *const Self, h: H) ?T {
    \\            if (h.index >= self.slots.items.len) return null;
    \\            const slot = self.slots.items[h.index];
    \\            if (!slot.alive or slot.generation != h.generation) return null;
    \\            return slot.value;
    \\        }
    \\        pub fn set(self: *Self, h: H, value: T) bool {
    \\            if (h.index >= self.slots.items.len) return false;
    \\            var slot = &self.slots.items[h.index];
    \\            if (!slot.alive or slot.generation != h.generation) return false;
    \\            slot.value = value;
    \\            return true;
    \\        }
    \\        pub fn remove(self: *Self, h: H) bool {
    \\            if (h.index >= self.slots.items.len) return false;
    \\            var slot = &self.slots.items[h.index];
    \\            if (!slot.alive or slot.generation != h.generation) return false;
    \\            slot.alive = false;
    \\            slot.generation +%= 1;
    \\            if (slot.generation == 0) slot.generation = 1;
    \\            self.live_count -= 1;
    \\            self.free_list.append(h.index) catch {};
    \\            return true;
    \\        }
    \\        pub fn isAlive(self: *const Self, h: H) bool {
    \\            if (h.index >= self.slots.items.len) return false;
    \\            const slot = self.slots.items[h.index];
    \\            return slot.alive and slot.generation == h.generation;
    \\        }
    \\        pub fn len(self: *const Self) usize {
    \\            return self.live_count;
    \\        }
    \\    };
    \\}
    \\

    \\pub const JigVecAllocErr = error{ OutOfMemory, InvalidAlignment, Overflow };
    \\fn jigVecGrow(comptime T: type, v: anytype, min_cap: usize) JigVecAllocErr!void {
    \\    if (min_cap <= v.cap) return;
    \\    var new_cap: usize = if (v.cap == 0) 8 else v.cap;
    \\    while (new_cap < min_cap) {
    \\        if (new_cap > std.math.maxInt(usize) / 2) {
    \\            new_cap = min_cap;
    \\            break;
    \\        }
    \\        new_cap *= 2;
    \\    }
    \\    const alloc = std.heap.page_allocator;
    \\    const new_buf = alloc.alloc(T, new_cap) catch return error.OutOfMemory;
    \\    if (v.ptr_id != 0 and v.len > 0) {
    \\        const old_ptr: [*]T = @ptrFromInt(v.ptr_id);
    \\        @memcpy(new_buf[0..v.len], old_ptr[0..v.len]);
    \\    }
    \\    if (v.ptr_id != 0 and v.cap > 0) {
    \\        const old_ptr: [*]T = @ptrFromInt(v.ptr_id);
    \\        alloc.free(old_ptr[0..v.cap]);
    \\    }
    \\    v.ptr_id = @intFromPtr(new_buf.ptr);
    \\    v.cap = new_cap;
    \\}
    \\pub fn jig_vec_with_capacity(comptime V: type, comptime T: type, cap: usize) JigVecAllocErr!V {
    \\    var v = V{ .ptr_id = 0, .len = 0, .cap = 0 };
    \\    if (cap > 0) {
    \\        const alloc = std.heap.page_allocator;
    \\        const buf = alloc.alloc(T, cap) catch return error.OutOfMemory;
    \\        @memset(buf, 0);
    \\        v.ptr_id = @intFromPtr(buf.ptr);
    \\        v.cap = cap;
    \\    }
    \\    return v;
    \\}
    \\pub fn jig_vec_deinit(comptime T: type, v_val: anytype) void {
    \\    if (v_val.ptr_id != 0 and v_val.cap > 0) {
    \\        const p: [*]T = @ptrFromInt(v_val.ptr_id);
    \\        std.heap.page_allocator.free(p[0..v_val.cap]);
    \\    }
    \\}
    \\pub fn jig_vec_u8_push(v: anytype, item: u8) JigVecAllocErr!void {
    \\    if (v.len == v.cap) try jigVecGrow(u8, v, v.len + 1);
    \\    const p: [*]u8 = @ptrFromInt(v.ptr_id);
    \\    p[v.len] = item;
    \\    v.len += 1;
    \\}
    \\pub fn jig_vec_u8_pop(v: anytype) ?u8 {
    \\    if (v.len == 0 or v.ptr_id == 0) return null;
    \\    v.len -= 1;
    \\    const p: [*]const u8 = @ptrFromInt(v.ptr_id);
    \\    return p[v.len];
    \\}
    \\pub fn jig_vec_u8_append_slice(v: anytype, src: []const u8) JigVecAllocErr!void {
    \\    if (src.len == 0) return;
    \\    const needed = v.len + src.len;
    \\    if (needed > v.cap) try jigVecGrow(u8, v, needed);
    \\    const p: [*]u8 = @ptrFromInt(v.ptr_id);
    \\    @memcpy(p[v.len..needed], src);
    \\    v.len = needed;
    \\}
    \\pub fn jig_vec_as_slice(comptime T: type, v: anytype) []const T {
    \\    if (v.len == 0 or v.ptr_id == 0) return &[_]T{};
    \\    const p: [*]const T = @ptrFromInt(v.ptr_id);
    \\    return p[0..v.len];
    \\}
    \\pub fn jig_vec_as_mut_slice(comptime T: type, v: anytype) []T {
    \\    if (v.len == 0 or v.ptr_id == 0) return &[_]T{};
    \\    const p: [*]T = @ptrFromInt(v.ptr_id);
    \\    return p[0..v.len];
    \\}
    \\pub fn jig_vec_i64_push(v: anytype, item: i64) JigVecAllocErr!void {
    \\    if (v.len == v.cap) try jigVecGrow(i64, v, v.len + 1);
    \\    const p: [*]i64 = @ptrFromInt(v.ptr_id);
    \\    p[v.len] = item;
    \\    v.len += 1;
    \\}
    \\pub fn jig_vec_i64_pop(v: anytype) ?i64 {
    \\    if (v.len == 0 or v.ptr_id == 0) return null;
    \\    v.len -= 1;
    \\    const p: [*]const i64 = @ptrFromInt(v.ptr_id);
    \\    return p[v.len];
    \\}
    \\pub fn jig_vec_i64_get(v: anytype, idx: usize) i64 {
    \\    if (v.ptr_id == 0 or idx >= v.len) @panic("vec_i64_get out of bounds");
    \\    const p: [*]const i64 = @ptrFromInt(v.ptr_id);
    \\    return p[idx];
    \\}
    \\pub fn jig_vec_i64_set(v: anytype, idx: usize, val: i64) void {
    \\    if (v.ptr_id == 0 or idx >= v.len) @panic("vec_i64_set out of bounds");
    \\    const p: [*]i64 = @ptrFromInt(v.ptr_id);
    \\    p[idx] = val;
    \\}
;

pub fn emitZig(allocator: std.mem.Allocator, jm: *const JirModule) ![]const u8 {
    return emitZigWithOptions(allocator, jm, &.{}, false);
}

pub fn emitZigWithOptions(
    allocator: std.mem.Allocator,
    jm: *const JirModule,
    imports: []const ast.ImportDecl,
    export_pubs: bool,
) ![]const u8 {
    return emitZigModuleGraph(allocator, jm, imports, &.{}, export_pubs, false);
}

pub fn emitZigModuleGraph(
    allocator: std.mem.Allocator,
    jm: *const JirModule,
    imports: []const ast.ImportDecl,
    imported_jms: []const ImportedJir,
    export_pubs: bool,
    shared_rt: bool,
) ![]const u8 {
    var buf = std.ArrayList(u8).init(allocator);
    const w = buf.writer();

    try w.writeAll(
        \\// Generated by jig compiler (Milestone 1) — DO NOT EDIT
        \\const std = @import("std");
        \\
        \\fn jig_println_i64(x: i64) void {
        \\    const stdout = std.io.getStdOut().writer();
        \\    stdout.print("{d}\n", .{x}) catch {};
        \\}
        \\fn jig_print_i64(x: i64) void {
        \\    const stdout = std.io.getStdOut().writer();
        \\    stdout.print("{d}", .{x}) catch {};
        \\}
        \\fn jig_println_str(s: []const u8) void {
        \\    const stdout = std.io.getStdOut().writer();
        \\    stdout.print("{s}\n", .{s}) catch {};
        \\}
        \\fn jig_print_str(s: []const u8) void {
        \\    const stdout = std.io.getStdOut().writer();
        \\    stdout.print("{s}", .{s}) catch {};
        \\}
        \\fn jig_raw_ptr_read(addr: usize) u64 {
        \\    const p: *const u64 = @ptrFromInt(addr);
        \\    return p.*;
        \\}
        \\fn jig_alloc_bytes(n: usize) []u8 {
        \\    return std.heap.page_allocator.alloc(u8, n) catch @panic("oom");
        \\}
        \\
    );

    if (shared_rt) {
        try w.writeAll(
            \\const __jig_rt = @import("__jig_rt.zig");
            \\const JigHandle = __jig_rt.JigHandle;
            \\const JigArena = __jig_rt.JigArena;
            \\
            \\
        );
    } else {
        try w.writeAll(
            \\fn JigHandle(comptime T: type) type {
            \\    _ = T;
            \\    return struct { index: u32, generation: u32 };
            \\}
            \\fn JigArena(comptime T: type) type {
            \\    const H = JigHandle(T);
            \\    const Slot = struct { value: T = undefined, generation: u32 = 1, alive: bool = false };
            \\    return struct {
            \\        const Self = @This();
            \\        allocator: std.mem.Allocator,
            \\        slots: std.ArrayList(Slot),
            \\        free_list: std.ArrayList(u32),
            \\        live_count: usize = 0,
            \\        pub fn init() Self {
            \\            const allocator = std.heap.page_allocator;
            \\            return .{ .allocator = allocator, .slots = std.ArrayList(Slot).init(allocator), .free_list = std.ArrayList(u32).init(allocator), .live_count = 0 };
            \\        }
            \\        pub fn withCapacity(cap: usize) !Self {
            \\            const allocator = std.heap.page_allocator;
            \\            var slots = std.ArrayList(Slot).init(allocator);
            \\            try slots.ensureTotalCapacity(cap);
            \\            return .{ .allocator = allocator, .slots = slots, .free_list = std.ArrayList(u32).init(allocator), .live_count = 0 };
            \\        }
            \\        pub fn deinit(self: *Self) void {
            \\            self.slots.deinit();
            \\            self.free_list.deinit();
            \\            self.live_count = 0;
            \\        }
            \\        pub fn alloc(self: *Self, value: T) !H {
            \\            if (self.free_list.items.len > 0) {
            \\                const idx = self.free_list.pop();
            \\                self.slots.items[idx].value = value;
            \\                self.slots.items[idx].alive = true;
            \\                self.live_count += 1;
            \\                return H{ .index = idx, .generation = self.slots.items[idx].generation };
            \\            }
            \\            const idx: u32 = @intCast(self.slots.items.len);
            \\            try self.slots.append(.{ .value = value, .generation = 1, .alive = true });
            \\            self.live_count += 1;
            \\            return H{ .index = idx, .generation = 1 };
            \\        }
            \\        pub fn get(self: *const Self, h: H) ?T {
            \\            if (h.index >= self.slots.items.len) return null;
            \\            const slot = self.slots.items[h.index];
            \\            if (!slot.alive or slot.generation != h.generation) return null;
            \\            return slot.value;
            \\        }
            \\        pub fn set(self: *Self, h: H, value: T) bool {
            \\            if (h.index >= self.slots.items.len) return false;
            \\            var slot = &self.slots.items[h.index];
            \\            if (!slot.alive or slot.generation != h.generation) return false;
            \\            slot.value = value;
            \\            return true;
            \\        }
            \\        pub fn remove(self: *Self, h: H) bool {
            \\            if (h.index >= self.slots.items.len) return false;
            \\            var slot = &self.slots.items[h.index];
            \\            if (!slot.alive or slot.generation != h.generation) return false;
            \\            slot.alive = false;
            \\            slot.generation +%= 1;
            \\            if (slot.generation == 0) slot.generation = 1;
            \\            self.live_count -= 1;
            \\            self.free_list.append(h.index) catch {};
            \\            return true;
            \\        }
            \\        pub fn isAlive(self: *const Self, h: H) bool {
            \\            if (h.index >= self.slots.items.len) return false;
            \\            const slot = self.slots.items[h.index];
            \\            return slot.alive and slot.generation == h.generation;
            \\        }
            \\        pub fn len(self: *const Self) usize {
            \\            return self.live_count;
            \\        }
            \\    };
            \\}
            \\
            \\
        );
    }

    for (imports) |imp| {
        const stem = std.fs.path.stem(imp.path);
        try w.print("const {s} = @import(\"{s}.zig\");\n", .{ imp.alias, stem });
    }
    try w.writeByte('\n');

    // Emit structs
    for (jm.error_sets) |esd| {
        if (esd.is_pub or export_pubs) try w.writeAll("pub ");
        try w.print("const {s} = error {{\n", .{esd.name});
        for (esd.tags) |t| {
            try w.print("    {s},\n", .{t});
        }
        try w.writeAll("};\n\n");
    }

    for (jm.enums) |ed| {
        if (ed.is_pub or export_pubs) try w.writeAll("pub ");
        if (ed.backing_int) |bi| {
            try w.print("const {s} = enum(", .{ed.name});
            try emitType(w, bi);
            try w.writeAll(") {\n");
            for (ed.variants) |v| {
                try w.print("    {s}", .{v.name});
                if (v.discr_expr) |de| {
                    try w.writeAll(" = ");
                    try emitExpr(w, de, .{ .imports = imports });
                }
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        } else {
            try w.print("const {s} = union(enum) {{\n", .{ed.name});
            for (ed.variants) |v| {
                try w.print("    {s}: ", .{v.name});
                if (v.payload_type) |pt| {
                    try emitType(w, pt);
                } else {
                    try w.writeAll("void");
                }
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        }
    }

    for (jm.structs) |s| {
        if (s.generic_param) |gp| {
            if (s.is_pub or export_pubs) try w.writeAll("pub ");
            try w.print("fn {s}(comptime {s}: type) type {{\n    return struct {{\n", .{ s.name, gp.name });
            for (s.fields) |f| {
                try w.print("        {s}: ", .{f.name});
                try emitType(w, f.type_expr);
                try w.writeAll(",\n");
            }
            try w.writeAll("    };\n}\n\n");
        } else {
            if (s.is_pub or export_pubs) try w.writeAll("pub ");
            switch (s.layout_kind) {
                .normal => try w.print("const {s} = struct {{\n", .{s.name}),
                .extern_c => try w.print("const {s} = extern struct {{\n", .{s.name}),
                .extern_union => try w.print("const {s} = extern union {{\n", .{s.name}),
                .packed_bits => {
                    try w.print("const {s} = packed struct(", .{s.name});
                    if (s.packed_backing) |pb| try emitType(w, pb) else try w.writeAll("u64");
                    try w.writeAll(") {\n");
                },
            }
            for (s.fields) |f| {
                try w.print("    {s}: ", .{f.name});
                try emitType(w, f.type_expr);
                if (f.align_val) |av| try w.print(" align({d})", .{av});
                try w.writeAll(",\n");
            }
            try w.writeAll("};\n\n");
        }
    }

    // Emit consts
    for (jm.consts) |c| {
        if (c.is_pub or export_pubs) try w.writeAll("pub ");
        try w.print("const {s}", .{c.name});
        if (c.type_expr) |te| {
            try w.writeAll(": ");
            try emitType(w, te);
        }
        try w.writeAll(" = ");
        try emitExpr(w, c.value, .{ .imports = imports, .jm = jm });
        try w.writeAll(";\n");
    }

    // Emit unsafe globals
    for (jm.unsafe_globals) |gv| {
        try w.print("var {s}", .{gv.name});
        if (gv.type_expr) |te| {
            try w.writeAll(": ");
            try emitType(w, te);
        }
        try w.writeAll(" = ");
        try emitExpr(w, gv.value, .{ .imports = imports, .jm = jm });
        try w.writeAll(";\n");
    }

    try w.writeByte('\n');

    var has_main = false;
    var main_returns_void = true;
    var main_is_err = false;
    for (jm.impls) |f| {
        const is_main = std.mem.eql(u8, f.name, "main");
        if (is_main) {
            has_main = true;
            main_is_err = (f.ret_type.kind == .error_union);
            main_returns_void = (f.ret_type.kind == .primitive and std.mem.eql(u8, f.ret_type.name, "void"));
            try w.writeAll("fn jig_user_main(");
        } else {
            if (export_pubs) try w.writeAll("pub ");
            try w.writeAll("fn ");
            try emitMangled(w, f.name);
            try w.writeByte('(');
        }
        if (f.generic_params.len > 0) {
            for (f.generic_params, 0..) |gp, gi| {
                if (gi > 0) try w.writeAll(", ");
                try w.print("comptime {s}: type", .{gp.name});
            }
            if (f.params.len > 0) try w.writeAll(", ");
        } else if (f.generic_param) |gp| {
            try w.print("comptime {s}: type", .{gp.name});
            if (f.params.len > 0) try w.writeAll(", ");
        }
        for (f.params, 0..) |p, i| {
            if (i > 0) try w.writeAll(", ");
            if (p.mode == .sink and p.type_expr.kind == .arena) {
                try w.print("_sink_in_{s}: ", .{p.name});
            } else {
                try w.print("{s}: ", .{p.name});
            }
            if (p.mode == .inout) try w.writeByte('*');
            try emitType(w, p.type_expr);
        }
        try w.writeAll(") ");
        try emitType(w, f.ret_type);
        try w.writeAll(" {\n");
        for (f.params) |p| {
            if (p.mode == .sink and p.type_expr.kind == .arena) {
                try w.print("    var {s} = _sink_in_{s};\n", .{ p.name, p.name });
            }
        }
        if (f.generic_param) |gp| {
            var used = false;
            for (f.params) |p| {
                if (std.mem.eql(u8, p.type_expr.name, gp.name)) used = true;
            }
            if (!used) try w.print("    _ = {s};\n", .{gp.name});
        }
        for (f.params) |p| {
            if (!stmtsUseIdent(f.body, p.name)) {
                try w.print("    _ = {s};\n", .{p.name});
            }
        }
        for (f.body) |s| {
            try emitStmt(w, s, 1, .{ .imports = imports, .imported_jms = imported_jms, .jm = jm, .params = f.params });
        }
        try w.writeAll("}\n\n");
    }

    if (has_main) {
        if (main_is_err) {
            try w.writeAll("pub fn main() !void {\n    try jig_user_main();\n}\n");
        } else if (main_returns_void) {
            try w.writeAll("pub fn main() void {\n    jig_user_main();\n}\n");
        } else {
            try w.writeAll("pub fn main() void {\n    const code = jig_user_main();\n    if (code != 0) std.process.exit(@intCast(code));\n}\n");
        }
    }

    return try buf.toOwnedSlice();
}

fn isImportedCall(callee: []const u8, imports: []const ast.ImportDecl) bool {
    const dot = std.mem.indexOfScalar(u8, callee, '.') orelse return false;
    const alias = callee[0..dot];
    for (imports) |imp| {
        if (std.mem.eql(u8, imp.alias, alias)) return true;
    }
    return false;
}

fn emitMangled(w: anytype, name: []const u8) !void {
    for (name) |ch| {
        if (ch == '.') try w.writeByte('_') else try w.writeByte(ch);
    }
}

fn emitType(w: anytype, t: *const ast.TypeExpr) !void {
    switch (t.kind) {
        .primitive, .named => try w.writeAll(t.name),
        .slice => {
            try w.writeAll("[]");
            if (t.is_const) try w.writeAll("const ");
            if (t.inner) |inn| try emitType(w, inn);
        },
        .optional => {
            try w.writeByte('?');
            if (t.inner) |inn| try emitType(w, inn);
        },
        .error_union => {
            if (t.error_set_name) |esn| {
                try w.print("{s}!", .{esn});
            } else {
                try w.writeByte('!');
            }
            if (t.inner) |inn| try emitType(w, inn);
        },
        .array => {
            try w.print("[{d}]", .{t.array_len orelse 0});
            if (t.inner) |inn| try emitType(w, inn);
        },
        .arena => {
            try w.writeAll("JigArena(");
            if (t.inner) |inn| try emitType(w, inn);
            try w.writeByte(')');
        },
        .handle => {
            try w.writeAll("JigHandle(");
            if (t.inner) |inn| try emitType(w, inn);
            try w.writeByte(')');
        },
        .anyopaque => try w.writeAll("anyopaque"),
        .raw_ptr => {
            switch (t.ptr_kind) {
                .single => try w.writeByte('*'),
                .many => try w.writeAll("[*]"),
                .sentinel_zero => try w.writeAll("[*:0]"),
            }
            if (t.is_const) try w.writeAll("const ");
            if (t.inner) |inn| try emitType(w, inn);
        },
    }
}

fn emitIndent(w: anytype, depth: usize) !void {
    var i: usize = 0;
    while (i < depth) : (i += 1) {
        try w.writeAll("    ");
    }
}

const EmitCtx = struct {
    imports: []const ast.ImportDecl,
    imported_jms: []const ImportedJir = &.{},
    jm: ?*const JirModule = null,
    params: []const ast.Param = &.{},

    fn isInoutParam(self: EmitCtx, name: []const u8) bool {
        for (self.params) |p| {
            if (p.mode == .inout and std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }

    fn calleeParamIsInout(self: EmitCtx, callee: []const u8, idx: usize) bool {
        if (std.mem.indexOfScalar(u8, callee, '.')) |dot| {
            const alias = callee[0..dot];
            const fn_name = callee[dot + 1 ..];
            for (self.imported_jms) |ij| {
                if (std.mem.eql(u8, ij.alias, alias)) {
                    for (ij.jm.impls) |f| {
                        if (std.mem.eql(u8, f.name, fn_name)) {
                            return idx < f.params.len and f.params[idx].mode == .inout;
                        }
                    }
                    for (ij.jm.specs) |f| {
                        if (std.mem.eql(u8, f.name, fn_name)) {
                            return idx < f.params.len and f.params[idx].mode == .inout;
                        }
                    }
                    return false;
                }
            }
            return false;
        }
        const jm = self.jm orelse return false;
        for (jm.impls) |f| {
            if (std.mem.eql(u8, f.name, callee)) {
                if (idx < f.params.len) return f.params[idx].mode == .inout;
                return false;
            }
        }
        for (jm.specs) |f| {
            if (std.mem.eql(u8, f.name, callee)) {
                if (idx < f.params.len) return f.params[idx].mode == .inout;
                return false;
            }
        }
        return false;
    }
};

fn emitStmt(w: anytype, s: *const ast.Stmt, depth: usize, ctx: EmitCtx) anyerror!void {
    switch (s.*) {
        .let_stmt => |ls| {
            try emitIndent(w, depth);
            if (ls.name.len > 0 and ls.name[0] == '_' and !std.mem.startsWith(u8, ls.name, "__")) {
                try w.writeAll("_ = ");
                try emitExpr(w, ls.value, ctx);
                try w.writeAll(";\n");
                return;
            }
            try w.print("const {s}", .{ls.name});
            if (ls.type_expr) |te| {
                try w.writeAll(": ");
                try emitType(w, te);
            }
            try w.writeAll(" = ");
            try emitExpr(w, ls.value, ctx);
            try w.writeAll(";\n");
        },
        .var_stmt => |vs| {
            try emitIndent(w, depth);
            try w.print("var {s}", .{vs.name});
            if (vs.type_expr) |te| {
                try w.writeAll(": ");
                try emitType(w, te);
            }
            try w.writeAll(" = ");
            try emitExpr(w, vs.value, ctx);
            try w.writeAll(";\n");
        },
        .assign_stmt => |as| {
            try emitIndent(w, depth);
            try emitExpr(w, as.target, ctx);
            const op_str = switch (as.op) {
                .assign => " = ",
                .add_assign => " += ",
                .sub_assign => " -= ",
                .mul_assign => " *= ",
                .div_assign => " /= ",
            };
            var is_packed_field_assign = false;
            if (as.target.* == .field and ctx.jm != null) {
                for (ctx.jm.?.structs) |sd| {
                    if (sd.layout_kind == .packed_bits) {
                        for (sd.fields) |sf| {
                            if (std.mem.eql(u8, sf.name, as.target.field.name)) {
                                is_packed_field_assign = true;
                                break;
                            }
                        }
                    }
                }
            }
            try w.writeAll(op_str);
            if (is_packed_field_assign and as.op == .assign) {
                try w.writeAll("@intCast(");
                try emitExpr(w, as.value, ctx);
                try w.writeAll(")");
            } else {
                try emitExpr(w, as.value, ctx);
            }
            try w.writeAll(";\n");
        },
        .if_stmt => |ifs| {
            try emitIndent(w, depth);
            try w.writeAll("if (");
            try emitExpr(w, ifs.cond, ctx);
            try w.writeAll(") {\n");
            for (ifs.then_block) |ts| try emitStmt(w, ts, depth + 1, ctx);
            try emitIndent(w, depth);
            try w.writeByte('}');
            if (ifs.else_block.len > 0) {
                try w.writeAll(" else {\n");
                for (ifs.else_block) |es| try emitStmt(w, es, depth + 1, ctx);
                try emitIndent(w, depth);
                try w.writeByte('}');
            }
            try w.writeByte('\n');
        },
        .while_stmt => |ws| {
            try emitIndent(w, depth);
            try w.writeAll("while (");
            try emitExpr(w, ws.cond, ctx);
            try w.writeAll(") {\n");
            for (ws.body) |bs| try emitStmt(w, bs, depth + 1, ctx);
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .return_stmt => |rs| {
            try emitIndent(w, depth);
            if (rs.value) |v| {
                try w.writeAll("return ");
                try emitExpr(w, v, ctx);
                try w.writeAll(";\n");
            } else {
                try w.writeAll("return;\n");
            }
        },
        .break_stmt => {
            try emitIndent(w, depth);
            try w.writeAll("break;\n");
        },
        .continue_stmt => {
            try emitIndent(w, depth);
            try w.writeAll("continue;\n");
        },
        .unsafe_block => |ub| {
            try emitIndent(w, depth);
            try w.writeAll("// jig:unsafe\n");
            for (ub.body) |bs| try emitStmt(w, bs, depth, ctx);
        },
        .block_stmt => |bs| {
            try emitIndent(w, depth);
            try w.writeAll("{\n");
            for (bs.stmts) |sub| try emitStmt(w, sub, depth + 1, ctx);
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .yield_stmt => |ys| {
            try emitIndent(w, depth);
            try w.writeAll("_ = ");
            try emitExpr(w, ys.value, ctx);
            try w.writeAll(";\n");
        },
        .with_stmt => |ws| {
            try emitIndent(w, depth);
            try w.writeAll("{\n");
            const is_vec_at = (ws.call.* == .call and ws.call.call.args.len == 2 and blk: {
                const cn = ws.call.call.callee;
                const d = std.mem.lastIndexOfScalar(u8, cn, '.');
                const base = if (d) |di| cn[di + 1 ..] else cn;
                break :blk std.mem.eql(u8, base, "vec_at");
            });
            try emitIndent(w, depth + 1);
            if (is_vec_at) {
                try w.print("{s} {s}: i64 = __jig_rt.jig_vec_i64_get(", .{ if (ws.is_inout) "var" else "const", ws.binding });
                try emitExpr(w, ws.call.call.args[0], ctx);
                try w.writeAll(", @as(usize, @intCast(");
                try emitExpr(w, ws.call.call.args[1], ctx);
                try w.writeAll(")));\n");
            } else {
                try w.print("{s} {s} = ", .{ if (ws.is_inout) "var" else "const", ws.binding });
                try emitExpr(w, ws.call, ctx);
                try w.writeAll(";\n");
            }
            for (ws.body) |sub| try emitStmt(w, sub, depth + 1, ctx);
            if (is_vec_at and ws.is_inout) {
                try emitIndent(w, depth + 1);
                try w.writeAll("__jig_rt.jig_vec_i64_set(&");
                try emitExpr(w, ws.call.call.args[0], ctx);
                try w.writeAll(", @as(usize, @intCast(");
                try emitExpr(w, ws.call.call.args[1], ctx);
                try w.print(")), {s});\n", .{ws.binding});
            }
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .defer_stmt => |ds| {
            try emitIndent(w, depth);
            try w.writeAll("defer {\n");
            for (ds.body) |sub| try emitStmt(w, sub, depth + 1, ctx);
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .errdefer_stmt => |es| {
            try emitIndent(w, depth);
            try w.writeAll("errdefer {\n");
            for (es.body) |sub| try emitStmt(w, sub, depth + 1, ctx);
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .asm_stmt => |as| {
            try emitIndent(w, depth);
            if (as.is_volatile) {
                try w.writeAll("asm volatile (\"");
            } else {
                try w.writeAll("asm (\"");
            }
            try w.writeAll(as.template);
            try w.writeAll("\"");
            if (as.clobbers.len > 0) {
                try w.writeAll(" : : : ");
                try w.writeAll(as.clobbers);
            }
            try w.writeAll(");\n");
        },
        .match_stmt => |ms| {
            try emitIndent(w, depth);
            try w.writeAll("switch (");
            try emitExpr(w, ms.subject, ctx);
            try w.writeAll(") {\n");
            for (ms.arms) |arm| {
                try emitIndent(w, depth + 1);
                switch (arm.pattern.kind) {
                    .wildcard => try w.writeAll("else"),
                    .bool_lit => try w.writeAll(if (arm.pattern.bool_val) "true" else "false"),
                    .int_lit => try w.print("{d}", .{arm.pattern.int_val}),
                    .variant => try w.print(".{s}", .{arm.pattern.variant_name}),
                }
                try w.writeAll(" => ");
                if (arm.pattern.binding_name) |bn| {
                    try w.print("|{s}| ", .{bn});
                }
                if (arm.body_stmts.len > 0) {
                    try w.writeAll("{\n");
                    for (arm.body_stmts) |sub| try emitStmt(w, sub, depth + 2, ctx);
                    try emitIndent(w, depth + 1);
                    try w.writeAll("},\n");
                } else if (arm.body_expr) |be| {
                    try emitExpr(w, be, ctx);
                    try w.writeAll(",\n");
                } else {
                    try w.writeAll("{},\n");
                }
            }
            try emitIndent(w, depth);
            try w.writeAll("}\n");
        },
        .assert_stmt => |a| {
            try emitIndent(w, depth);
            try w.writeAll("std.debug.assert(");
            try emitExpr(w, a.cond, ctx);
            try w.writeAll(");\n");
        },
        .expr_stmt => |es| {
            try emitIndent(w, depth);
            try emitExpr(w, es.expr, ctx);
            try w.writeAll(";\n");
        },
    }
}

fn emitExpr(w: anytype, e: *const ast.Expr, ctx: EmitCtx) anyerror!void {
    switch (e.*) {
        .int_lit => |v| try w.writeAll(v.raw),
        .float_lit => |v| try w.writeAll(v.raw),
        .null_lit => try w.writeAll("null"),
        .string_lit => |v| try w.writeAll(v.raw),
        .bool_lit => |v| try w.writeAll(if (v.value) "true" else "false"),
        .ident => |id| {
            try w.writeAll(id.name);
            if (ctx.isInoutParam(id.name)) try w.writeAll(".*");
        },
        .result_ref => try w.writeAll("result"),
        .old_expr => |o| try emitExpr(w, o.inner, ctx),
        .as_expr => |a| {
            const tn = a.target.name;
            const is_int_target = std.mem.eql(u8, tn, "i8") or std.mem.eql(u8, tn, "i16") or std.mem.eql(u8, tn, "i32") or std.mem.eql(u8, tn, "i64") or std.mem.eql(u8, tn, "i128") or std.mem.eql(u8, tn, "isize") or std.mem.eql(u8, tn, "u8") or std.mem.eql(u8, tn, "u16") or std.mem.eql(u8, tn, "u32") or std.mem.eql(u8, tn, "u64") or std.mem.eql(u8, tn, "u128") or std.mem.eql(u8, tn, "usize");
            try w.writeAll("@as(");
            try emitType(w, a.target);
            if (is_int_target and a.value.* != .int_lit and a.value.* != .float_lit) {
                try w.writeAll(", @intCast(");
                try emitExpr(w, a.value, ctx);
                try w.writeAll("))");
            } else {
                try w.writeAll(", ");
                try emitExpr(w, a.value, ctx);
                try w.writeByte(')');
            }
        },
        .unary => |u| {
            try w.writeByte(switch (u.op) { .neg => '-', .not => '!', .bit_not => '~' });
            try emitExpr(w, u.operand, ctx);
        },
        .try_expr => |t| {
            try w.writeAll("try ");
            try emitExpr(w, t.operand, ctx);
        },
        .error_val => |ev| {
            try w.print("error.{s}", .{ev.name});
        },
        .binary => |b| {
            if (b.op == .div) {
                try w.writeAll("@divTrunc(");
                try emitExpr(w, b.left, ctx);
                try w.writeAll(", ");
                try emitExpr(w, b.right, ctx);
                try w.writeByte(')');
                return;
            }
            if (b.op == .mod) {
                try w.writeAll("@rem(");
                try emitExpr(w, b.left, ctx);
                try w.writeAll(", ");
                try emitExpr(w, b.right, ctx);
                try w.writeByte(')');
                return;
            }
            if (b.op == .shl or b.op == .shr) {
                try w.writeByte('(');
                try emitExpr(w, b.left, ctx);
                try w.writeAll(if (b.op == .shl) " << @intCast(" else " >> @intCast(");
                try emitExpr(w, b.right, ctx);
                try w.writeAll("))");
                return;
            }
            try w.writeByte('(');
            try emitExpr(w, b.left, ctx);
            const op_s = switch (b.op) {
                .or_op => " or ",
                .and_op => " and ",
                .eq => " == ",
                .ne => " != ",
                .lt => " < ",
                .le => " <= ",
                .gt => " > ",
                .ge => " >= ",
                .add => " + ",
                .sub => " - ",
                .mul => " * ",
                .add_wrap => " +% ",
                .sub_wrap => " -% ",
                .mul_wrap => " *% ",
                .bit_and => " & ",
                .bit_or => " | ",
                .bit_xor => " ^ ",
                .div, .mod, .shl, .shr => unreachable,
            };
            try w.writeAll(op_s);
            try emitExpr(w, b.right, ctx);
            try w.writeByte(')');
        },
        .field => |f| {
            try emitExpr(w, f.object, ctx);
            try w.print(".{s}", .{f.name});
        },
        .slice_expr => |se| {
            try emitExpr(w, se.object, ctx);
            try w.writeByte('[');
            try emitExpr(w, se.start, ctx);
            try w.writeAll("..");
            try emitExpr(w, se.end, ctx);
            try w.writeByte(']');
        },
        .match_expr => |me| {
            try w.writeAll("switch (");
            try emitExpr(w, me.subject, ctx);
            try w.writeAll(") { ");
            for (me.arms) |arm| {
                switch (arm.pattern.kind) {
                    .wildcard => try w.writeAll("else"),
                    .bool_lit => try w.writeAll(if (arm.pattern.bool_val) "true" else "false"),
                    .int_lit => try w.print("{d}", .{arm.pattern.int_val}),
                    .variant => try w.print(".{s}", .{arm.pattern.variant_name}),
                }
                try w.writeAll(" => ");
                if (arm.pattern.binding_name) |bn| {
                    try w.print("|{s}| ", .{bn});
                }
                if (arm.body_expr) |be| {
                    try emitExpr(w, be, ctx);
                } else {
                    try w.writeAll("blk: { ");
                    for (arm.body_stmts) |sub| try emitStmt(w, sub, 0, ctx);
                    try w.writeAll("}");
                }
                try w.writeAll(", ");
            }
            try w.writeByte('}');
        },
        .catch_expr => |ce| {
            try w.writeByte('(');
            try emitExpr(w, ce.operand, ctx);
            try w.writeAll(" catch ");
            if (ce.err_binding) |eb| {
                try w.print("|{s}| ", .{eb});
            }
            if (ce.fallback_expr) |fe| {
                try emitExpr(w, fe, ctx);
            } else {
                try w.writeAll("{\n");
                for (ce.fallback_stmts) |sub| try emitStmt(w, sub, 2, ctx);
                try w.writeAll("}");
            }
            try w.writeByte(')');
        },
        .array_lit => |al| {
            if (al.repeat_count) |rcnt| {
                try w.writeAll("(.{ ");
                if (al.elems.len > 0) try emitExpr(w, al.elems[0], ctx);
                try w.print(" }} ** {d})", .{rcnt});
            } else {
                try w.writeAll(".{ ");
                for (al.elems, 0..) |el, i| {
                    if (i > 0) try w.writeAll(", ");
                    try emitExpr(w, el, ctx);
                }
                try w.writeAll(" }");
            }
        },
        .comptime_expr => |ce| {
            if (ce.expr) |inner| try emitExpr(w, inner, ctx) else try w.writeAll("0");
        },
        .cfg_expr => try w.writeAll("false"),
        .addr_of => |ao| {
            try w.writeAll("(&");
            try emitExpr(w, ao.operand, ctx);
            try w.writeAll(")");
        },
        .deref => |dr| {
            try w.writeAll("(");
            try emitExpr(w, dr.operand, ctx);
            try w.writeAll(").*");
        },
        .ptr_cast => |pc| {
            try w.writeAll("@as(");
            try emitType(w, pc.target);
            try w.writeAll(", @ptrCast(@alignCast(");
            try emitExpr(w, pc.value, ctx);
            try w.writeAll(")))");
        },
        .int_from_ptr => |ip| {
            try w.writeAll("@intFromPtr(");
            try emitExpr(w, ip.value, ctx);
            try w.writeAll(")");
        },
        .ptr_from_int => |pi| {
            try w.writeAll("@as(");
            try emitType(w, pi.target);
            try w.writeAll(", @ptrFromInt(");
            try emitExpr(w, pi.value, ctx);
            try w.writeAll("))");
        },
        .slice_from_raw_parts => |sf| {
            try w.writeAll("(");
            try emitExpr(w, sf.ptr, ctx);
            try w.writeAll(")[0..(");
            try emitExpr(w, sf.len, ctx);
            try w.writeAll(")]");
        },
        .size_of_expr => |so| {
            try w.writeAll("@sizeOf(");
            try emitType(w, so.target);
            try w.writeAll(")");
        },
        .align_of_expr => |ao| {
            try w.writeAll("@alignOf(");
            try emitType(w, ao.target);
            try w.writeAll(")");
        },
        .offset_of_expr => |oo| {
            var is_union = false;
            if (ctx.jm) |jm| {
                for (jm.structs) |sd| {
                    if (sd.layout_kind == .extern_union and std.mem.eql(u8, sd.name, oo.target.name)) {
                        is_union = true;
                        break;
                    }
                }
            }
            if (is_union) {
                try w.writeAll("@as(usize, 0)");
            } else {
                try w.writeAll("@offsetOf(");
                try emitType(w, oo.target);
                try w.print(", \"{s}\")", .{oo.field_name});
            }
        },
        .volatile_load => |vl| {
            try w.writeAll("(@as(*const volatile @TypeOf((");
            try emitExpr(w, vl.ptr, ctx);
            try w.writeAll(").*), @ptrCast(");
            try emitExpr(w, vl.ptr, ctx);
            try w.writeAll("))).*");
        },
        .volatile_store => |vs| {
            try w.writeAll("(@as(*volatile @TypeOf((");
            try emitExpr(w, vs.ptr, ctx);
            try w.writeAll(").*), @ptrCast(");
            try emitExpr(w, vs.ptr, ctx);
            try w.writeAll("))).* = ");
            try emitExpr(w, vs.value, ctx);
        },
        .atomic_load, .atomic_store, .atomic_cas, .atomic_rmw, .fn_addr => try w.writeAll("0"),
        .bit_cast => |bc| {
            try w.writeAll("@as(");
            try emitType(w, bc.target);
            try w.writeAll(", @bitCast(");
            try emitExpr(w, bc.value, ctx);
            try w.writeAll("))");
        },
        .embed_file_expr => |ef| {
            const raw_b = ef.bytes orelse "";
            try w.writeAll("@as([]const u8, &[_]u8{ ");
            for (raw_b, 0..) |bv, bi| {
                if (bi > 0) try w.writeAll(", ");
                try w.print("0x{x:0>2}", .{bv});
            }
            try w.writeAll(" })");
        },
        .bit_builtin => |bb| {
            switch (bb.kind) {
                .byte_swap => {
                    try w.writeAll("@byteSwap(");
                    try emitExpr(w, bb.operand, ctx);
                    try w.writeAll(")");
                },
                .clz => {
                    try w.writeAll("@as(usize, @clz(");
                    try emitExpr(w, bb.operand, ctx);
                    try w.writeAll("))");
                },
                .ctz => {
                    try w.writeAll("@as(usize, @ctz(");
                    try emitExpr(w, bb.operand, ctx);
                    try w.writeAll("))");
                },
                .pop_count => {
                    try w.writeAll("@as(usize, @popCount(");
                    try emitExpr(w, bb.operand, ctx);
                    try w.writeAll("))");
                },
            }
        },
        .variant_lit => |vl| {
            if (vl.payload) |pl| {
                try w.print(".{{ .{s} = ", .{vl.variant_name});
                try emitExpr(w, pl, ctx);
                try w.writeAll(" }");
            } else {
                try w.print(".{s}", .{vl.variant_name});
            }
        },
        .index => |ix| {
            try emitExpr(w, ix.object, ctx);
            try w.writeAll("[@intCast(");
            try emitExpr(w, ix.idx, ctx);
            try w.writeAll(")]");
        },
        .struct_init => |si| {
            var is_packed = false;
            if (ctx.jm) |jm| {
                for (jm.structs) |sd| {
                    if (sd.layout_kind == .packed_bits and std.mem.eql(u8, sd.name, si.type_name)) {
                        is_packed = true;
                        break;
                    }
                }
            }
            try w.print("{s}{{ ", .{si.type_name});
            for (si.fields, 0..) |fi, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print(".{s} = ", .{fi.name});
                if (is_packed) {
                    try w.writeAll("@intCast(");
                    try emitExpr(w, fi.value, ctx);
                    try w.writeAll(")");
                } else {
                    try emitExpr(w, fi.value, ctx);
                }
            }
            try w.writeAll(" }");
        },
        .call => |c| {
            if (std.mem.startsWith(u8, c.callee, "Arena.") and c.type_arg != null) {
                try w.print("JigArena({s}).{s}(", .{ c.type_arg.?, c.callee["Arena.".len..] });
                for (c.args, 0..) |a, ai| {
                    if (ai > 0) try w.writeAll(", ");
                    try emitExpr(w, a, ctx);
                }
                try w.writeByte(')');
                return;
            }
            {
                const vdot = std.mem.lastIndexOfScalar(u8, c.callee, '.');
                const vfn = if (vdot) |di| c.callee[di + 1 ..] else c.callee;
                if (std.mem.eql(u8, vfn, "vec_deinit") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_deinit(u8, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_deinit") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_deinit(i64, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_push") and c.args.len == 2) {
                    try w.writeAll("__jig_rt.jig_vec_u8_push(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeAll(", ");
                    try emitExpr(w, c.args[1], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_pop") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_u8_pop(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_append_slice") and c.args.len == 2) {
                    try w.writeAll("__jig_rt.jig_vec_u8_append_slice(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeAll(", ");
                    try emitExpr(w, c.args[1], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_as_slice") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_as_slice(u8, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_as_mut_slice") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_as_mut_slice(u8, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_push") and c.args.len == 2) {
                    try w.writeAll("__jig_rt.jig_vec_i64_push(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeAll(", ");
                    try emitExpr(w, c.args[1], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_pop") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_i64_pop(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_get") and c.args.len == 2) {
                    try w.writeAll("__jig_rt.jig_vec_i64_get(");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeAll(", @as(usize, @intCast(");
                    try emitExpr(w, c.args[1], ctx);
                    try w.writeAll(")))");
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_set") and c.args.len == 3) {
                    try w.writeAll("__jig_rt.jig_vec_i64_set(");
                    const is_io_v = (c.args[0].* == .ident and ctx.isInoutParam(c.args[0].ident.name));
                    if (!is_io_v) try w.writeByte('&');
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeAll(", @as(usize, @intCast(");
                    try emitExpr(w, c.args[1], ctx);
                    try w.writeAll(")), ");
                    try emitExpr(w, c.args[2], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_as_slice") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_as_slice(i64, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                } else if (std.mem.eql(u8, vfn, "vec_i64_as_mut_slice") and c.args.len == 1) {
                    try w.writeAll("__jig_rt.jig_vec_as_mut_slice(i64, ");
                    try emitExpr(w, c.args[0], ctx);
                    try w.writeByte(')');
                    return;
                }
            }
            if (std.mem.eql(u8, c.callee, "println_i64")) {
                try w.writeAll("jig_println_i64");
            } else if (std.mem.eql(u8, c.callee, "print_i64")) {
                try w.writeAll("jig_print_i64");
            } else if (std.mem.eql(u8, c.callee, "println_str")) {
                try w.writeAll("jig_println_str");
            } else if (std.mem.eql(u8, c.callee, "print_str")) {
                try w.writeAll("jig_print_str");
            } else if (std.mem.eql(u8, c.callee, "raw_ptr_read")) {
                try w.writeAll("jig_raw_ptr_read");
            } else if (std.mem.eql(u8, c.callee, "alloc_bytes")) {
                try w.writeAll("jig_alloc_bytes");

            } else if (isImportedCall(c.callee, ctx.imports) or isArenaInstanceMethod(c.callee)) {
                try w.writeAll(c.callee);
            } else {
                try emitMangled(w, c.callee);
            }
            try w.writeByte('(');
            if (c.type_args.len > 0) {
                for (c.type_args, 0..) |targ, ti| {
                    if (ti > 0) try w.writeAll(", ");
                    try w.writeAll(targ);
                }
                if (c.args.len > 0) try w.writeAll(", ");
            } else if (c.type_arg) |targ| {
                try w.writeAll(targ);
                if (c.args.len > 0) try w.writeAll(", ");
            }
            for (c.args, 0..) |a, i| {
                if (i > 0) try w.writeAll(", ");
                if (ctx.calleeParamIsInout(c.callee, i)) {
                    if (a.* == .ident and ctx.isInoutParam(a.ident.name)) {
                        try w.writeAll(a.ident.name);
                    } else {
                        try w.writeByte('&');
                        try emitExpr(w, a, ctx);
                    }
                } else {
                    try emitExpr(w, a, ctx);
                }
            }
            try w.writeByte(')');
        },
    }
}

pub fn findZigExecutable(allocator: std.mem.Allocator) ![]const u8 {
    if (std.posix.getenv("ZIG_EXE")) |z| return try allocator.dupe(u8, z);
    // Probe PATH only (no hardcoded machine-specific path).
    return try allocator.dupe(u8, "zig");
}

pub fn compileZigToExe(allocator: std.mem.Allocator, zig_path: []const u8, out_exe: []const u8) !void {
    const zig_exe = try findZigExecutable(allocator);
    const emit_flag = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{out_exe});
    var child = std.process.Child.init(&[_][]const u8{ zig_exe, "build-exe", zig_path, emit_flag }, allocator);
    child.stderr_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    try child.spawn();
    const stderr_buf = try child.stderr.?.readToEndAlloc(allocator, 256 * 1024);
    const term = try child.wait();
    switch (term) {
        .Exited => |code| if (code != 0) {
            std.debug.print("zig build-exe failed (exit {d}):\n{s}\n", .{ code, stderr_buf });
            return error.ZigCompileFailed;
        },
        else => return error.ZigCompileFailed,
    }
}

fn exprUsesIdent(e: *const ast.Expr, name: []const u8) bool {
    return switch (e.*) {
        .ident => |id| std.mem.eql(u8, id.name, name),
        .old_expr => |oe| exprUsesIdent(oe.inner, name),
        .as_expr => |ae| exprUsesIdent(ae.value, name),
        .binary => |b| exprUsesIdent(b.left, name) or exprUsesIdent(b.right, name),
        .unary => |u| exprUsesIdent(u.operand, name),
        .call => |c| blk: {
            if (std.mem.startsWith(u8, c.callee, name) and c.callee.len > name.len and c.callee[name.len] == '.') break :blk true;
            for (c.args) |a| {
                if (exprUsesIdent(a, name)) break :blk true;
            }
            break :blk false;
        },
        .field => |f| exprUsesIdent(f.object, name),
        .index => |ix| exprUsesIdent(ix.object, name) or exprUsesIdent(ix.idx, name),
        .slice_expr => |se| exprUsesIdent(se.object, name) or exprUsesIdent(se.start, name) or exprUsesIdent(se.end, name),
        .try_expr => |te| exprUsesIdent(te.operand, name),
        .catch_expr => |ce| exprUsesIdent(ce.operand, name) or (if (ce.fallback_expr) |fe| exprUsesIdent(fe, name) else false) or stmtsUseIdent(ce.fallback_stmts, name),
        .match_expr => |me| blk: {
            if (exprUsesIdent(me.subject, name)) break :blk true;
            for (me.arms) |arm| {
                if (arm.body_expr) |be| {
                    if (exprUsesIdent(be, name)) break :blk true;
                }
                if (stmtsUseIdent(arm.body_stmts, name)) break :blk true;
            }
            break :blk false;
        },
        .struct_init => |si| blk: {
            for (si.fields) |fi| {
                if (exprUsesIdent(fi.value, name)) break :blk true;
            }
            break :blk false;
        },
        .array_lit => |al| blk: {
            for (al.elems) |el| {
                if (exprUsesIdent(el, name)) break :blk true;
            }
            break :blk false;
        },
        .comptime_expr => |ce| if (ce.expr) |inner| exprUsesIdent(inner, name) else stmtsUseIdent(ce.stmts, name),
        .bit_builtin => |bb| exprUsesIdent(bb.operand, name),
        .cfg_expr, .embed_file_expr => false,
        .addr_of => |ao| exprUsesIdent(ao.operand, name),
        .deref => |dr| exprUsesIdent(dr.operand, name),
        .ptr_cast => |pc| exprUsesIdent(pc.value, name),
        .int_from_ptr => |ip| exprUsesIdent(ip.value, name),
        .ptr_from_int => |pi| exprUsesIdent(pi.value, name),
        .slice_from_raw_parts => |sf| exprUsesIdent(sf.ptr, name) or exprUsesIdent(sf.len, name),
        .size_of_expr, .align_of_expr, .offset_of_expr => false,
        .volatile_load => |vl| exprUsesIdent(vl.ptr, name),
        .volatile_store => |vs| exprUsesIdent(vs.ptr, name) or exprUsesIdent(vs.value, name),
        .bit_cast => |bc| exprUsesIdent(bc.value, name),
        .atomic_load, .atomic_store, .atomic_cas, .atomic_rmw, .fn_addr => false,
        .variant_lit => |vl| if (vl.payload) |p| exprUsesIdent(p, name) else false,
        else => false,
    };
}

fn stmtsUseIdent(stmts: []const *ast.Stmt, name: []const u8) bool {
    for (stmts) |s| {
        const used = switch (s.*) {
            .let_stmt => |ls| exprUsesIdent(ls.value, name),
            .var_stmt => |vs| exprUsesIdent(vs.value, name),
            .assign_stmt => |a| exprUsesIdent(a.target, name) or exprUsesIdent(a.value, name),
            .return_stmt => |rs| if (rs.value) |v| exprUsesIdent(v, name) else false,
            .expr_stmt => |es| exprUsesIdent(es.expr, name),
            .assert_stmt => |as_| exprUsesIdent(as_.cond, name),
            .if_stmt => |ifs| exprUsesIdent(ifs.cond, name) or stmtsUseIdent(ifs.then_block, name) or stmtsUseIdent(ifs.else_block, name),
            .while_stmt => |ws| exprUsesIdent(ws.cond, name) or stmtsUseIdent(ws.body, name),
            .block_stmt => |bs| stmtsUseIdent(bs.stmts, name),
            .yield_stmt => |ys| exprUsesIdent(ys.value, name),
            .with_stmt => |ws| exprUsesIdent(ws.call, name) or stmtsUseIdent(ws.body, name),
            .defer_stmt => |ds| stmtsUseIdent(ds.body, name),
            .errdefer_stmt => |es| stmtsUseIdent(es.body, name),
            .match_stmt => |ms| blk: {
                if (exprUsesIdent(ms.subject, name)) break :blk true;
                for (ms.arms) |arm| {
                    if (arm.body_expr) |be| {
                        if (exprUsesIdent(be, name)) break :blk true;
                    }
                    if (stmtsUseIdent(arm.body_stmts, name)) break :blk true;
                }
                break :blk false;
            },
            .unsafe_block => |ub| stmtsUseIdent(ub.body, name),
            else => false,
        };
        if (used) return true;
    }
    return false;
}

fn isArenaInstanceMethod(callee: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, callee, '.') orelse return false;
    const m = callee[dot + 1 ..];
    return std.mem.eql(u8, m, "alloc") or
        std.mem.eql(u8, m, "get") or
        std.mem.eql(u8, m, "set") or
        std.mem.eql(u8, m, "remove") or
        std.mem.eql(u8, m, "isAlive") or
        std.mem.eql(u8, m, "len") or
        std.mem.eql(u8, m, "deinit");
}
