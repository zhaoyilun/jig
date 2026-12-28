const std = @import("std");
const ast = @import("ast.zig");

/// Individual effect capability bit in the Jig capability lattice.
/// Pure functions have an empty `CapSet` (`bits == 0`).
pub const CapBit = enum(u5) {
    alloc = 0,
    io_fs = 1,
    io_net = 2,
    io_stdin = 3,
    io_stdout = 4,
    io_stderr = 5,
    clock = 6,
    env = 7,
    unsafe_ffi = 8,
    io_proc = 9,
    thread = 10,

    pub fn mask(self: CapBit) u32 {
        return @as(u32, 1) << @intFromEnum(self);
    }

    pub fn asStr(self: CapBit) []const u8 {
        return switch (self) {
            .alloc => "alloc",
            .io_fs => "io.fs",
            .io_net => "io.net",
            .io_stdin => "io.stdin",
            .io_stdout => "io.stdout",
            .io_stderr => "io.stderr",
            .clock => "clock",
            .env => "env",
            .unsafe_ffi => "unsafe_ffi",
            .io_proc => "io.proc",
            .thread => "thread",
        };
    }
};

pub const CapError = error{
    UnknownCapability,
    PureMixedWithEffects,
};

/// Compact bitset representing a function's declared or inferred capability set.
pub const CapSet = struct {
    bits: u32 = 0,

    pub const pure: CapSet = .{ .bits = 0 };

    pub fn fromName(name: []const u8) CapError!?CapBit {
        if (std.mem.eql(u8, name, "pure")) return null;
        if (std.mem.eql(u8, name, "alloc")) return .alloc;
        if (std.mem.eql(u8, name, "io.fs")) return .io_fs;
        if (std.mem.eql(u8, name, "io.net")) return .io_net;
        if (std.mem.eql(u8, name, "io.stdin")) return .io_stdin;
        if (std.mem.eql(u8, name, "io.stdout")) return .io_stdout;
        if (std.mem.eql(u8, name, "io.stderr")) return .io_stderr;
        if (std.mem.eql(u8, name, "clock")) return .clock;
        if (std.mem.eql(u8, name, "env")) return .env;
        if (std.mem.eql(u8, name, "unsafe_ffi")) return .unsafe_ffi;
        if (std.mem.eql(u8, name, "io.proc")) return .io_proc;
        if (std.mem.eql(u8, name, "thread")) return .thread;
        return error.UnknownCapability;
    }

    pub fn fromSlice(names: []const []const u8) CapError!CapSet {
        var saw_pure = false;
        var bits: u32 = 0;
        for (names) |name| {
            if (try fromName(name)) |bit| {
                bits |= bit.mask();
            } else {
                saw_pure = true;
            }
        }
        if (saw_pure and bits != 0) {
            return error.PureMixedWithEffects;
        }
        return .{ .bits = bits };
    }

    pub fn isPure(self: CapSet) bool {
        return self.bits == 0;
    }

    pub fn contains(self: CapSet, bit: CapBit) bool {
        return (self.bits & bit.mask()) != 0;
    }

    pub fn unionWith(a: CapSet, b: CapSet) CapSet {
        return .{ .bits = a.bits | b.bits };
    }

    pub fn isSubsetOf(callee: CapSet, caller: CapSet) bool {
        return (callee.bits & ~caller.bits) == 0;
    }

    pub fn missingFrom(callee: CapSet, caller: CapSet) CapSet {
        return .{ .bits = callee.bits & ~caller.bits };
    }

    pub fn formatCanonical(self: CapSet, writer: anytype) !void {
        if (self.isPure()) {
            try writer.writeAll("pure");
            return;
        }
        const all_bits = [_]CapBit{
            .alloc,
            .io_fs,
            .io_net,
            .io_stdin,
            .io_stdout,
            .io_stderr,
            .clock,
            .env,
            .unsafe_ffi,
            .io_proc,
            .thread,
        };
        var first = true;
        for (all_bits) |bit| {
            if (self.contains(bit)) {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writer.writeAll(bit.asStr());
            }
        }
    }
};

/// Canonical interned type handle. Equal types share the same `TypeId`
/// for structural types and deterministic declaration IDs for nominal types.
pub const TypeId = u32;

pub const invalid: TypeId = 0;
pub const void_ty: TypeId = 1;
pub const never_ty: TypeId = 2;
pub const bool_ty: TypeId = 3;
pub const untyped_int_ty: TypeId = 4;
pub const untyped_float_ty: TypeId = 5;
pub const i8_ty: TypeId = 6;
pub const i16_ty: TypeId = 7;
pub const i32_ty: TypeId = 8;
pub const i64_ty: TypeId = 9;
pub const i128_ty: TypeId = 10;
pub const isize_ty: TypeId = 11;
pub const u8_ty: TypeId = 12;
pub const u16_ty: TypeId = 13;
pub const u32_ty: TypeId = 14;
pub const u64_ty: TypeId = 15;
pub const u128_ty: TypeId = 16;
pub const usize_ty: TypeId = 17;
pub const f32_ty: TypeId = 18;
pub const f64_ty: TypeId = 19;
pub const str_ty: TypeId = 20;
pub const anyopaque_ty: TypeId = 21;


/// Target ABI/layout specification for zero-LLVM cross-compilation (Spec 17 §4.2, T44.2).
pub const TargetSpec = struct {
    name: []const u8,
    ptr_bits: u16,
    ptr_bytes: u64,
    ptr_align: u64,
    zig_cc_target: ?[]const u8 = null,
    qbe_target: ?[]const u8 = null,
    freestanding: bool = false,

    pub fn host() TargetSpec {
        return .{
            .name = "x86_64-linux",
            .ptr_bits = 64,
            .ptr_bytes = 8,
            .ptr_align = 8,
            .zig_cc_target = null,
            .qbe_target = "amd64_sysv",
            .freestanding = false,
        };
    }

    pub fn fromName(name: []const u8) ?TargetSpec {
        if (std.mem.eql(u8, name, "native")) return host();
        if (std.mem.eql(u8, name, "x86_64-linux")) {
            return .{
                .name = "x86_64-linux",
                .ptr_bits = 64,
                .ptr_bytes = 8,
                .ptr_align = 8,
                .zig_cc_target = "x86_64-linux-gnu",
                .qbe_target = "amd64_sysv",
                .freestanding = false,
            };
        }
        if (std.mem.eql(u8, name, "aarch64-linux")) {
            return .{
                .name = "aarch64-linux",
                .ptr_bits = 64,
                .ptr_bytes = 8,
                .ptr_align = 8,
                .zig_cc_target = "aarch64-linux-musl",
                .qbe_target = "arm64",
                .freestanding = false,
            };
        }
        if (std.mem.eql(u8, name, "riscv64-linux")) {
            return .{
                .name = "riscv64-linux",
                .ptr_bits = 64,
                .ptr_bytes = 8,
                .ptr_align = 8,
                .zig_cc_target = "riscv64-linux-musl",
                .qbe_target = "rv64",
                .freestanding = false,
            };
        }
        if (std.mem.eql(u8, name, "wasm32-wasi")) {
            return .{
                .name = "wasm32-wasi",
                .ptr_bits = 32,
                .ptr_bytes = 4,
                .ptr_align = 4,
                .zig_cc_target = "wasm32-wasi",
                .qbe_target = null,
                .freestanding = false,
            };
        }
        if (std.mem.eql(u8, name, "freestanding-c11")) {
            return .{
                .name = "freestanding-c11",
                .ptr_bits = 64,
                .ptr_bytes = 8,
                .ptr_align = 8,
                .zig_cc_target = null,
                .qbe_target = null,
                .freestanding = true,
            };
        }
        return null;
    }
};

pub var active_target: TargetSpec = TargetSpec.host();

pub const IntMeta = struct {
    bits: u16,
    is_signed: bool,
    is_ptr_sized: bool = false,

    pub fn effectiveBits(self: IntMeta) u16 {
        return if (self.is_ptr_sized) active_target.ptr_bits else self.bits;
    }

    pub fn minI128(self: IntMeta) ?i128 {
        if (!self.is_signed) return 0;
        const b = self.effectiveBits();
        return switch (b) {
            8 => std.math.minInt(i8),
            16 => std.math.minInt(i16),
            32 => std.math.minInt(i32),
            64 => std.math.minInt(i64),
            128 => std.math.minInt(i128),
            else => null,
        };
    }

    pub fn maxI128(self: IntMeta) ?i128 {
        const b = self.effectiveBits();
        if (self.is_signed) {
            return switch (b) {
                8 => std.math.maxInt(i8),
                16 => std.math.maxInt(i16),
                32 => std.math.maxInt(i32),
                64 => std.math.maxInt(i64),
                128 => std.math.maxInt(i128),
                else => null,
            };
        }
        return switch (b) {
            8 => std.math.maxInt(u8),
            16 => std.math.maxInt(u16),
            32 => std.math.maxInt(u32),
            64 => std.math.maxInt(u64),
            // u128::MAX exceeds i128::MAX, so represent as unbounded above in i128 space.
            128 => null,
            else => null,
        };
    }

    pub fn fitsLiteral(self: IntMeta, val: i128) bool {
        if (self.minI128()) |mn| {
            if (val < mn) return false;
        }
        if (self.maxI128()) |mx| {
            if (val > mx) return false;
        }
        return true;
    }
};

pub const FieldType = struct {
    name: []const u8,
    ty: TypeId,
    align_val: ?u64 = null,
    bit_width: ?u16 = null,
    bit_offset: u16 = 0,
};

pub const VariantType = struct {
    name: []const u8,
    payload: ?TypeId = null,
    discr: ?i128 = null,
};

pub const FnParamType = struct {
    mode: ast.PassMode,
    ty: TypeId,
};

pub const TypeInfo = union(enum) {
    invalid,
    void_type,
    never_type,
    bool_type,
    untyped_int,
    untyped_float,
    int_type: IntMeta,
    float_type: struct { bits: u16 },
    slice: struct { elem: TypeId, is_const: bool },
    array: struct { elem: TypeId, len: u64 },
    optional: struct { inner: TypeId },
    error_union: struct { err_set: ?TypeId, payload: TypeId },
    error_set: struct { name: []const u8, tags: []const []const u8 },
    arena: struct { elem: TypeId },
    handle: struct { elem: TypeId },
    anyopaque_type,
    raw_ptr: struct { kind: ast.PtrKind, is_const: bool, elem: TypeId },
    struct_type: struct {
        module_id: []const u8,
        name: []const u8,
        type_args: []const TypeId,
        const_args: []const u64 = &.{},
        is_linear: bool = false,
        layout_kind: ast.LayoutKind = .normal,
        align_val: ?u64 = null,
        packed_backing: ?TypeId = null,
        fields: []const FieldType,
    },
    enum_type: struct {
        module_id: []const u8,
        name: []const u8,
        type_args: []const TypeId = &.{},
        const_args: []const u64 = &.{},
        backing_int: ?TypeId,
        variants: []const VariantType,
    },
    interface_type: struct {
        module_id: []const u8,
        name: []const u8,
    },
    type_param: struct {
        owner_decl: []const u8,
        name: []const u8,
        constraint_iface: TypeId,
    },
    fn_sig: struct {
        params: []const FnParamType,
        ret: TypeId,
        caps: CapSet,
    },
};

const SliceKey = struct { elem: TypeId, is_const: bool };
const ArrayKey = struct { elem: TypeId, len: u64 };
const ErrorUnionKey = struct { err_set: ?TypeId, payload: TypeId };
const RawPtrKey = struct { kind: ast.PtrKind, is_const: bool, elem: TypeId };

/// Canonical type storage and structural interning pool.
/// Owns its interning maps and type list using the supplied allocator.
pub const TypePool = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(TypeInfo),
    slice_map: std.AutoHashMap(SliceKey, TypeId),
    array_map: std.AutoHashMap(ArrayKey, TypeId),
    optional_map: std.AutoHashMap(TypeId, TypeId),
    err_union_map: std.AutoHashMap(ErrorUnionKey, TypeId),
    arena_map: std.AutoHashMap(TypeId, TypeId),
    handle_map: std.AutoHashMap(TypeId, TypeId),
    ptr_map: std.AutoHashMap(RawPtrKey, TypeId),
    fn_sig_map: std.StringHashMap(TypeId),

    pub fn init(allocator: std.mem.Allocator) !TypePool {
        var pool = TypePool{
            .allocator = allocator,
            .items = std.ArrayList(TypeInfo).init(allocator),
            .slice_map = std.AutoHashMap(SliceKey, TypeId).init(allocator),
            .array_map = std.AutoHashMap(ArrayKey, TypeId).init(allocator),
            .optional_map = std.AutoHashMap(TypeId, TypeId).init(allocator),
            .err_union_map = std.AutoHashMap(ErrorUnionKey, TypeId).init(allocator),
            .arena_map = std.AutoHashMap(TypeId, TypeId).init(allocator),
            .handle_map = std.AutoHashMap(TypeId, TypeId).init(allocator),
            .ptr_map = std.AutoHashMap(RawPtrKey, TypeId).init(allocator),
            .fn_sig_map = std.StringHashMap(TypeId).init(allocator),
        };

        try pool.items.append(.invalid); // 0
        try pool.items.append(.void_type); // 1
        try pool.items.append(.never_type); // 2
        try pool.items.append(.bool_type); // 3
        try pool.items.append(.untyped_int); // 4
        try pool.items.append(.untyped_float); // 5
        try pool.items.append(.{ .int_type = .{ .bits = 8, .is_signed = true } }); // 6
        try pool.items.append(.{ .int_type = .{ .bits = 16, .is_signed = true } }); // 7
        try pool.items.append(.{ .int_type = .{ .bits = 32, .is_signed = true } }); // 8
        try pool.items.append(.{ .int_type = .{ .bits = 64, .is_signed = true } }); // 9
        try pool.items.append(.{ .int_type = .{ .bits = 128, .is_signed = true } }); // 10
        try pool.items.append(.{ .int_type = .{ .bits = 64, .is_signed = true, .is_ptr_sized = true } }); // 11
        try pool.items.append(.{ .int_type = .{ .bits = 8, .is_signed = false } }); // 12
        try pool.items.append(.{ .int_type = .{ .bits = 16, .is_signed = false } }); // 13
        try pool.items.append(.{ .int_type = .{ .bits = 32, .is_signed = false } }); // 14
        try pool.items.append(.{ .int_type = .{ .bits = 64, .is_signed = false } }); // 15
        try pool.items.append(.{ .int_type = .{ .bits = 128, .is_signed = false } }); // 16
        try pool.items.append(.{ .int_type = .{ .bits = 64, .is_signed = false, .is_ptr_sized = true } }); // 17
        try pool.items.append(.{ .float_type = .{ .bits = 32 } }); // 18
        try pool.items.append(.{ .float_type = .{ .bits = 64 } }); // 19

        // Pre-intern `[]const u8` at deterministic TypeId 20 (`str_ty`).
        const str_id = try pool.internSlice(u8_ty, true);
        std.debug.assert(str_id == str_ty);

        try pool.items.append(.anyopaque_type); // 21
        std.debug.assert(pool.items.items.len - 1 == anyopaque_ty);

        return pool;
    }

    pub fn deinit(self: *TypePool) void {
        self.items.deinit();
        self.slice_map.deinit();
        self.array_map.deinit();
        self.optional_map.deinit();
        self.err_union_map.deinit();
        self.arena_map.deinit();
        self.handle_map.deinit();
        self.ptr_map.deinit();
        var it = self.fn_sig_map.keyIterator();
        while (it.next()) |kp| {
            self.allocator.free(kp.*);
        }
        self.fn_sig_map.deinit();
    }

    pub fn get(self: *const TypePool, id: TypeId) TypeInfo {
        if (id >= self.items.items.len) return .invalid;
        return self.items.items[id];
    }

    pub fn isLinear(self: *const TypePool, id: TypeId) bool {
        return switch (self.get(id)) {
            .struct_type => |st| blk: {
                if (st.is_linear) break :blk true;
                for (st.fields) |f| {
                    if (self.isLinear(f.ty)) break :blk true;
                }
                break :blk false;
            },
            .array => |ar| self.isLinear(ar.elem),
            .optional => |op| self.isLinear(op.inner),
            .error_union => |eu| self.isLinear(eu.payload),
            else => false,
        };
    }

    pub fn lookupPrimitive(name: []const u8) ?TypeId {
        if (std.mem.eql(u8, name, "void")) return void_ty;
        if (std.mem.eql(u8, name, "never")) return never_ty;
        if (std.mem.eql(u8, name, "bool")) return bool_ty;
        if (std.mem.eql(u8, name, "i8")) return i8_ty;
        if (std.mem.eql(u8, name, "i16")) return i16_ty;
        if (std.mem.eql(u8, name, "i32")) return i32_ty;
        if (std.mem.eql(u8, name, "i64")) return i64_ty;
        if (std.mem.eql(u8, name, "i128")) return i128_ty;
        if (std.mem.eql(u8, name, "isize")) return isize_ty;
        if (std.mem.eql(u8, name, "u8")) return u8_ty;
        if (std.mem.eql(u8, name, "u16")) return u16_ty;
        if (std.mem.eql(u8, name, "u32")) return u32_ty;
        if (std.mem.eql(u8, name, "u64")) return u64_ty;
        if (std.mem.eql(u8, name, "u128")) return u128_ty;
        if (std.mem.eql(u8, name, "usize")) return usize_ty;
        if (std.mem.eql(u8, name, "f32")) return f32_ty;
        if (std.mem.eql(u8, name, "f64")) return f64_ty;
        return null;
    }

    fn appendType(self: *TypePool, info: TypeInfo) !TypeId {
        const id: TypeId = @intCast(self.items.items.len);
        try self.items.append(info);
        return id;
    }

    pub fn internSlice(self: *TypePool, elem: TypeId, is_const: bool) !TypeId {
        const key = SliceKey{ .elem = elem, .is_const = is_const };
        if (self.slice_map.get(key)) |existing| return existing;
        const id = try self.appendType(.{ .slice = .{ .elem = elem, .is_const = is_const } });
        try self.slice_map.put(key, id);
        return id;
    }

    pub fn internArray(self: *TypePool, elem: TypeId, len: u64) !TypeId {
        const key = ArrayKey{ .elem = elem, .len = len };
        if (self.array_map.get(key)) |existing| return existing;
        const id = try self.appendType(.{ .array = .{ .elem = elem, .len = len } });
        try self.array_map.put(key, id);
        return id;
    }

    pub fn internOptional(self: *TypePool, inner: TypeId) !TypeId {
        if (self.optional_map.get(inner)) |existing| return existing;
        const id = try self.appendType(.{ .optional = .{ .inner = inner } });
        try self.optional_map.put(inner, id);
        return id;
    }

    pub fn internErrorUnion(self: *TypePool, err_set: ?TypeId, payload: TypeId) !TypeId {
        const key = ErrorUnionKey{ .err_set = err_set, .payload = payload };
        if (self.err_union_map.get(key)) |existing| return existing;
        const id = try self.appendType(.{ .error_union = .{ .err_set = err_set, .payload = payload } });
        try self.err_union_map.put(key, id);
        return id;
    }

    pub fn internArena(self: *TypePool, elem: TypeId) !TypeId {
        if (self.arena_map.get(elem)) |existing| return existing;
        const id = try self.appendType(.{ .arena = .{ .elem = elem } });
        try self.arena_map.put(elem, id);
        return id;
    }

    pub fn internHandle(self: *TypePool, elem: TypeId) !TypeId {
        if (self.handle_map.get(elem)) |existing| return existing;
        const id = try self.appendType(.{ .handle = .{ .elem = elem } });
        try self.handle_map.put(elem, id);
        return id;
    }

    pub fn internRawPtr(self: *TypePool, kind: ast.PtrKind, is_const: bool, elem: TypeId) !TypeId {
        const key = RawPtrKey{ .kind = kind, .is_const = is_const, .elem = elem };
        if (self.ptr_map.get(key)) |existing| return existing;
        const id = try self.appendType(.{ .raw_ptr = .{ .kind = kind, .is_const = is_const, .elem = elem } });
        try self.ptr_map.put(key, id);
        return id;
    }

    /// Registers a struct shell so recursive types (e.g. `Node { next: ?Handle(Node) }`)
    /// can reference their own `TypeId` before `setStructFields` populates fields.
    pub fn registerStruct(
        self: *TypePool,
        module_id: []const u8,
        name: []const u8,
        type_args: []const TypeId,
    ) !TypeId {
        return self.registerStructInstance(module_id, name, type_args, &.{}, false);
    }

    pub fn registerStructInstance(
        self: *TypePool,
        module_id: []const u8,
        name: []const u8,
        type_args: []const TypeId,
        const_args: []const u64,
        is_linear: bool,
    ) !TypeId {
        for (self.items.items, 0..) |*item, idx| {
            if (item.* == .struct_type) {
                var st = &item.struct_type;
                if (std.mem.eql(u8, st.module_id, module_id) and
                    std.mem.eql(u8, st.name, name) and
                    std.mem.eql(TypeId, st.type_args, type_args) and
                    std.mem.eql(u64, st.const_args, const_args))
                {
                    if (is_linear) st.is_linear = true;
                    return @intCast(idx);
                }
            }
        }
        const owned_ta: []const TypeId = if (type_args.len > 0) try self.allocator.dupe(TypeId, type_args) else &.{};
        const owned_ca: []const u64 = if (const_args.len > 0) try self.allocator.dupe(u64, const_args) else &.{};
        return try self.appendType(.{
            .struct_type = .{
                .module_id = module_id,
                .name = name,
                .type_args = owned_ta,
                .const_args = owned_ca,
                .fields = &.{},
                .is_linear = is_linear,
            },
        });
    }

    pub fn setStructFields(self: *TypePool, struct_id: TypeId, fields: []const FieldType) void {
        std.debug.assert(struct_id < self.items.items.len);
        switch (self.items.items[struct_id]) {
            .struct_type => |*st| {
                if (fields.len > 0 or st.fields.len == 0) st.fields = fields;
            },
            else => @panic("setStructFields called on non-struct TypeId"),
        }
    }

    pub fn setStructLayout(
        self: *TypePool,
        struct_id: TypeId,
        layout_kind: ast.LayoutKind,
        align_val: ?u64,
        packed_backing: ?TypeId,
    ) void {
        std.debug.assert(struct_id < self.items.items.len);
        switch (self.items.items[struct_id]) {
            .struct_type => |*st| {
                st.layout_kind = layout_kind;
                st.align_val = align_val;
                st.packed_backing = packed_backing;
            },
            else => @panic("setStructLayout called on non-struct TypeId"),
        }
    }

    pub const LayoutMetrics = struct {
        size: u64,
        alignment: u64,
    };

    fn alignUpU64(v: u64, a: u64) u64 {
        const al = if (a == 0) 1 else a;
        return (v + al - 1) & ~(al - 1);
    }

    pub fn computeLayout(self: *const TypePool, ty: TypeId) LayoutMetrics {
        return self.computeLayoutDepth(ty, 0);
    }

    fn computeLayoutDepth(self: *const TypePool, ty: TypeId, depth: u32) LayoutMetrics {
        if (depth > 64 or ty == invalid or ty >= self.items.items.len) return .{ .size = 0, .alignment = 1 };
        return switch (self.items.items[ty]) {
            .invalid, .void_type, .never_type, .anyopaque_type, .interface_type, .type_param => .{ .size = 0, .alignment = 1 },
            .bool_type => .{ .size = 1, .alignment = 1 },
            .untyped_int, .untyped_float => .{ .size = 8, .alignment = 8 },
            .raw_ptr, .fn_sig => .{ .size = active_target.ptr_bytes, .alignment = active_target.ptr_align },
            .int_type => |im| blk: {
                const bits = im.effectiveBits();
                const bytes: u64 = @max(@as(u64, 1), @as(u64, (bits + 7) / 8));
                const al: u64 = if (bytes >= 16) 16 else if (bytes >= 8) 8 else if (bytes >= 4) 4 else if (bytes >= 2) 2 else 1;
                break :blk .{ .size = bytes, .alignment = al };
            },
            .float_type => |fl| if (fl.bits <= 32) .{ .size = 4, .alignment = 4 } else .{ .size = 8, .alignment = 8 },
            .slice => .{ .size = active_target.ptr_bytes * 2, .alignment = active_target.ptr_align },
            .array => |ar| blk: {
                const el = self.computeLayoutDepth(ar.elem, depth + 1);
                break :blk .{ .size = el.size * ar.len, .alignment = el.alignment };
            },
            .arena, .handle => .{ .size = 8, .alignment = 8 },
            .optional => |op| blk: {
                const inn = self.computeLayoutDepth(op.inner, depth + 1);
                const max_a = @max(@as(u64, 1), inn.alignment);
                const pay_off = alignUpU64(1, inn.alignment);
                break :blk .{ .size = alignUpU64(pay_off + inn.size, max_a), .alignment = max_a };
            },
            .error_union => |eu| blk: {
                const inn = self.computeLayoutDepth(eu.payload, depth + 1);
                const max_a = @max(@as(u64, 8), inn.alignment);
                break :blk .{ .size = alignUpU64(8 + @max(inn.size, 8), max_a), .alignment = max_a };
            },
            .error_set => .{ .size = 2, .alignment = 2 },
            .enum_type => |en| blk: {
                if (en.backing_int) |bi| break :blk self.computeLayoutDepth(bi, depth + 1);
                var max_p: u64 = 0;
                var max_a: u64 = 8;
                for (en.variants) |v| {
                    if (v.payload) |pt| {
                        const pl = self.computeLayoutDepth(pt, depth + 1);
                        if (pl.size > max_p) max_p = pl.size;
                        if (pl.alignment > max_a) max_a = pl.alignment;
                    }
                }
                break :blk .{ .size = alignUpU64(8 + @max(max_p, 8), max_a), .alignment = max_a };
            },
            .struct_type => |st| blk: {
                if (st.layout_kind == .packed_bits) {
                    if (st.packed_backing) |pb| {
                        var bm = self.computeLayoutDepth(pb, depth + 1);
                        if (st.align_val) |av| {
                            if (av > bm.alignment) bm.alignment = av;
                        }
                        break :blk bm;
                    }
                }
                if (st.layout_kind == .extern_union) {
                    var max_sz: u64 = 0;
                    var max_a: u64 = 1;
                    for (st.fields) |f| {
                        const fl = self.computeLayoutDepth(f.ty, depth + 1);
                        const fa = if (f.align_val) |av| @max(fl.alignment, av) else fl.alignment;
                        if (fa > max_a) max_a = fa;
                        if (fl.size > max_sz) max_sz = fl.size;
                    }
                    if (st.align_val) |av| {
                        if (av > max_a) max_a = av;
                    }
                    break :blk .{ .size = alignUpU64(max_sz, max_a), .alignment = max_a };
                }
                var cur_off: u64 = 0;
                var max_a: u64 = 1;
                for (st.fields) |f| {
                    const fl = self.computeLayoutDepth(f.ty, depth + 1);
                    const fa = if (f.align_val) |av| @max(fl.alignment, av) else fl.alignment;
                    if (fa > max_a) max_a = fa;
                    cur_off = alignUpU64(cur_off, fa);
                    cur_off += fl.size;
                }
                if (st.align_val) |av| {
                    if (av > max_a) max_a = av;
                }
                break :blk .{ .size = alignUpU64(cur_off, max_a), .alignment = max_a };
            },
        };
    }

    pub fn resolveByName(self: *const TypePool, name: []const u8) ?TypeId {
        if (std.mem.eql(u8, name, "bool")) return bool_ty;
        if (std.mem.eql(u8, name, "i8")) return i8_ty;
        if (std.mem.eql(u8, name, "i16")) return i16_ty;
        if (std.mem.eql(u8, name, "i32")) return i32_ty;
        if (std.mem.eql(u8, name, "i64")) return i64_ty;
        if (std.mem.eql(u8, name, "i128")) return i128_ty;
        if (std.mem.eql(u8, name, "u8")) return u8_ty;
        if (std.mem.eql(u8, name, "u16")) return u16_ty;
        if (std.mem.eql(u8, name, "u32")) return u32_ty;
        if (std.mem.eql(u8, name, "u64")) return u64_ty;
        if (std.mem.eql(u8, name, "u128")) return u128_ty;
        if (std.mem.eql(u8, name, "isize")) return isize_ty;
        if (std.mem.eql(u8, name, "usize")) return usize_ty;
        if (std.mem.eql(u8, name, "f32")) return f32_ty;
        if (std.mem.eql(u8, name, "f64")) return f64_ty;
        for (self.items.items, 0..) |item, idx| {
            if (item == .struct_type and std.mem.eql(u8, item.struct_type.name, name)) return @intCast(idx);
            if (item == .enum_type and std.mem.eql(u8, item.enum_type.name, name)) return @intCast(idx);
        }
        return null;
    }

    pub fn computeFieldOffset(self: *const TypePool, ty: TypeId, field_name: []const u8) ?u64 {
        if (ty == invalid or ty >= self.items.items.len) return null;
        if (self.items.items[ty] != .struct_type) return null;
        const st = self.items.items[ty].struct_type;
        if (st.layout_kind == .extern_union) {
            for (st.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) return 0;
            }
            return null;
        }
        var cur_off: u64 = 0;
        for (st.fields) |f| {
            const fl = self.computeLayout(f.ty);
            const fa = if (f.align_val) |av| @max(fl.alignment, av) else fl.alignment;
            cur_off = alignUpU64(cur_off, fa);
            if (std.mem.eql(u8, f.name, field_name)) return cur_off;
            cur_off += fl.size;
        }
        return null;
    }

    pub fn registerEnum(
        self: *TypePool,
        module_id: []const u8,
        name: []const u8,
        backing_int: ?TypeId,
        variants: []const VariantType,
    ) !TypeId {
        return self.registerEnumInstance(module_id, name, &.{}, &.{}, backing_int, variants);
    }

    pub fn registerEnumInstance(
        self: *TypePool,
        module_id: []const u8,
        name: []const u8,
        type_args: []const TypeId,
        const_args: []const u64,
        backing_int: ?TypeId,
        variants: []const VariantType,
    ) !TypeId {
        for (self.items.items, 0..) |*item, idx| {
            if (item.* == .enum_type) {
                var en = &item.enum_type;
                if (std.mem.eql(u8, en.module_id, module_id) and
                    std.mem.eql(u8, en.name, name) and
                    std.mem.eql(TypeId, en.type_args, type_args) and
                    std.mem.eql(u64, en.const_args, const_args))
                {
                    if (en.variants.len == 0 and variants.len > 0) {
                        en.backing_int = backing_int;
                        en.variants = variants;
                    }
                    return @intCast(idx);
                }
            }
        }
        const owned_ta: []const TypeId = if (type_args.len > 0) try self.allocator.dupe(TypeId, type_args) else &.{};
        const owned_ca: []const u64 = if (const_args.len > 0) try self.allocator.dupe(u64, const_args) else &.{};
        return try self.appendType(.{
            .enum_type = .{
                .module_id = module_id,
                .name = name,
                .type_args = owned_ta,
                .const_args = owned_ca,
                .backing_int = backing_int,
                .variants = variants,
            },
        });
    }

    pub fn setEnumVariants(
        self: *TypePool,
        enum_id: TypeId,
        backing_int: ?TypeId,
        variants: []const VariantType,
    ) void {
        std.debug.assert(enum_id < self.items.items.len);
        switch (self.items.items[enum_id]) {
            .enum_type => |*en| {
                en.backing_int = backing_int;
                en.variants = variants;
            },
            else => @panic("setEnumVariants called on non-enum TypeId"),
        }
    }

    pub fn registerErrorSet(
        self: *TypePool,
        name: []const u8,
        tags: []const []const u8,
    ) !TypeId {
        return try self.appendType(.{
            .error_set = .{
                .name = name,
                .tags = tags,
            },
        });
    }

    pub fn registerInterface(
        self: *TypePool,
        module_id: []const u8,
        name: []const u8,
    ) !TypeId {
        return try self.appendType(.{
            .interface_type = .{
                .module_id = module_id,
                .name = name,
            },
        });
    }

    pub fn registerTypeParam(
        self: *TypePool,
        owner_decl: []const u8,
        name: []const u8,
        constraint_iface: TypeId,
    ) !TypeId {
        for (self.items.items, 0..) |ti, i| {
            if (ti == .type_param and
                std.mem.eql(u8, ti.type_param.owner_decl, owner_decl) and
                std.mem.eql(u8, ti.type_param.name, name) and
                ti.type_param.constraint_iface == constraint_iface)
            {
                return @intCast(i);
            }
        }
        return try self.appendType(.{
            .type_param = .{
                .owner_decl = owner_decl,
                .name = name,
                .constraint_iface = constraint_iface,
            },
        });
    }

    pub fn internFnSig(
        self: *TypePool,
        params: []const FnParamType,
        ret: TypeId,
        caps: CapSet,
    ) !TypeId {
        var key_buf = std.ArrayList(u8).init(self.allocator);
        errdefer key_buf.deinit();
        const kw = key_buf.writer();
        try kw.writeAll("fn(");
        for (params, 0..) |p, i| {
            if (i > 0) try kw.writeByte(',');
            try kw.print("{s}:{d}", .{ p.mode.asStr(), p.ty });
        }
        try kw.print(")->{d}|caps:{d}", .{ ret, caps.bits });
        if (self.fn_sig_map.get(key_buf.items)) |existing| {
            key_buf.deinit();
            return existing;
        }
        const key_owned = try key_buf.toOwnedSlice();
        const id = try self.appendType(.{
            .fn_sig = .{
                .params = params,
                .ret = ret,
                .caps = caps,
            },
        });
        try self.fn_sig_map.put(key_owned, id);
        return id;
    }

    /// Strict implicit coercion policy:
    /// - Zero implicit integer widening or signed/unsigned conversion.
    /// - Allows `never -> T`, `untyped_int -> int_type`, `untyped_float -> float_type`,
    ///   `[]T -> []const T`, `T -> ?T`, `T -> Err!T`, `T -> !T`, and `Err!T -> !T`.
    pub fn canImplicitlyCoerce(self: *const TypePool, from: TypeId, to: TypeId) bool {
        if (from == to) return true;
        if (from == invalid or to == invalid) return false;
        if (from == never_ty) return true;

        const fi = self.get(from);
        const ti = self.get(to);

        if (fi == .untyped_int and ti == .int_type) return true;
        if (fi == .untyped_float and ti == .float_type) return true;

        if (fi == .slice and ti == .slice) {
            // Mutable slice coerces to const slice of the exact same element type.
            return fi.slice.elem == ti.slice.elem and !fi.slice.is_const and ti.slice.is_const;
        }
        if (fi == .raw_ptr and ti == .raw_ptr) {
            // Mutable raw pointer coerces to const raw pointer of exact same kind & element.
            return fi.raw_ptr.kind == ti.raw_ptr.kind and fi.raw_ptr.elem == ti.raw_ptr.elem and !fi.raw_ptr.is_const and ti.raw_ptr.is_const;
        }

        if (ti == .optional) {
            return fi == .optional and fi.optional.inner == ti.optional.inner or
                self.canImplicitlyCoerce(from, ti.optional.inner);
        }

        if (ti == .error_union) {
            if (fi == .error_union) {
                if (fi.error_union.payload != ti.error_union.payload) return false;
                if (ti.error_union.err_set == null) return true; // NamedErr!T -> !T
                return fi.error_union.err_set == ti.error_union.err_set;
            }
            return self.canImplicitlyCoerce(from, ti.error_union.payload);
        }

        return false;
    }

    /// Cycle-safe transitive check for whether a value of type `id` contains
    /// any second-class borrowed reference (e.g. a slice anywhere in nested fields).
    /// `Arena(T)` and `Handle(T)` break reference containment and return `false`.
    pub fn containsSecondClassRef(self: *const TypePool, id: TypeId) bool {
        var visited = std.AutoHashMap(TypeId, void).init(self.allocator);
        defer visited.deinit();
        return self.containsSecondClassRefRec(id, &visited);
    }

    fn containsSecondClassRefRec(self: *const TypePool, id: TypeId, visited: *std.AutoHashMap(TypeId, void)) bool {
        if (visited.contains(id)) return false;
        visited.put(id, {}) catch return true;

        return switch (self.get(id)) {
            .slice => true,
            .arena, .handle, .raw_ptr, .anyopaque_type => false,
            .array => |a| self.containsSecondClassRefRec(a.elem, visited),
            .optional => |o| self.containsSecondClassRefRec(o.inner, visited),
            .error_union => |eu| self.containsSecondClassRefRec(eu.payload, visited),
            .struct_type => |st| blk: {
                for (st.fields) |f| {
                    if (self.containsSecondClassRefRec(f.ty, visited)) break :blk true;
                }
                break :blk false;
            },
            .enum_type => |en| blk: {
                for (en.variants) |v| {
                    if (v.payload) |pt| {
                        if (self.containsSecondClassRefRec(pt, visited)) break :blk true;
                    }
                }
                break :blk false;
            },
            .invalid,
            .void_type,
            .never_type,
            .bool_type,
            .untyped_int,
            .untyped_float,
            .int_type,
            .float_type,
            .error_set,
            .interface_type,
            .type_param,
            .fn_sig,
            => false,
        };
    }


    /// Cycle-safe transitive Sendable check (Spec 18 §1.2).
    /// Rejects raw pointers, slices, and structs/enums/arrays transitively containing them.
    pub fn isSendable(self: *const TypePool, id: TypeId) bool {
        var visited = std.AutoHashMap(TypeId, void).init(self.allocator);
        defer visited.deinit();
        return self.isSendableRec(id, &visited);
    }

    fn isSendableRec(self: *const TypePool, id: TypeId, visited: *std.AutoHashMap(TypeId, void)) bool {
        if (visited.contains(id)) return true;
        visited.put(id, {}) catch return false;

        return switch (self.get(id)) {
            .slice, .raw_ptr, .anyopaque_type, .invalid, .interface_type => false,
            .arena => |a| self.isSendableRec(a.elem, visited),
            .handle => true,
            .array => |a| self.isSendableRec(a.elem, visited),
            .optional => |o| self.isSendableRec(o.inner, visited),
            .error_union => |eu| self.isSendableRec(eu.payload, visited),
            .struct_type => |st| blk: {
                for (st.fields) |f| {
                    if (!self.isSendableRec(f.ty, visited)) break :blk false;
                }
                break :blk true;
            },
            .enum_type => |en| blk: {
                for (en.variants) |v| {
                    if (v.payload) |pt| {
                        if (!self.isSendableRec(pt, visited)) break :blk false;
                    }
                }
                break :blk true;
            },
            .void_type,
            .never_type,
            .bool_type,
            .untyped_int,
            .untyped_float,
            .int_type,
            .float_type,
            .error_set,
            .type_param,
            .fn_sig,
            => true,
        };
    }

    pub fn formatCanonical(self: *const TypePool, id: TypeId, writer: anytype) anyerror!void {
        switch (self.get(id)) {
            .invalid => try writer.writeAll("<invalid>"),
            .void_type => try writer.writeAll("void"),
            .never_type => try writer.writeAll("never"),
            .bool_type => try writer.writeAll("bool"),
            .untyped_int => try writer.writeAll("{int}"),
            .untyped_float => try writer.writeAll("{float}"),
            .int_type => |im| {
                if (im.is_ptr_sized) {
                    try writer.writeAll(if (im.is_signed) "isize" else "usize");
                } else {
                    try writer.print("{s}{d}", .{ if (im.is_signed) "i" else "u", im.bits });
                }
            },
            .float_type => |fm| try writer.print("f{d}", .{fm.bits}),
            .slice => |sl| {
                try writer.writeAll("[]");
                if (sl.is_const) try writer.writeAll("const ");
                try self.formatCanonical(sl.elem, writer);
            },
            .array => |arr| {
                try writer.print("[{d}]", .{arr.len});
                try self.formatCanonical(arr.elem, writer);
            },
            .optional => |opt| {
                try writer.writeByte('?');
                try self.formatCanonical(opt.inner, writer);
            },
            .error_union => |eu| {
                if (eu.err_set) |es| {
                    try self.formatCanonical(es, writer);
                }
                try writer.writeByte('!');
                try self.formatCanonical(eu.payload, writer);
            },
            .error_set => |es| try writer.writeAll(es.name),
            .arena => |ar| {
                try writer.writeAll("Arena(");
                try self.formatCanonical(ar.elem, writer);
                try writer.writeByte(')');
            },
            .handle => |hd| {
                try writer.writeAll("Handle(");
                try self.formatCanonical(hd.elem, writer);
                try writer.writeByte(')');
            },
            .anyopaque_type => try writer.writeAll("anyopaque"),
            .raw_ptr => |rp| {
                switch (rp.kind) {
                    .single => try writer.writeByte('*'),
                    .many => try writer.writeAll("[*]"),
                    .sentinel_zero => try writer.writeAll("[*:0]"),
                }
                if (rp.is_const) try writer.writeAll("const ");
                try self.formatCanonical(rp.elem, writer);
            },
            .struct_type => |st| {
                try writer.writeAll(st.name);
                if (st.type_args.len > 0) {
                    try writer.writeByte('(');
                    for (st.type_args, 0..) |ta, i| {
                        if (i > 0) try writer.writeAll(", ");
                        try self.formatCanonical(ta, writer);
                    }
                    try writer.writeByte(')');
                }
            },
            .enum_type => |en| try writer.writeAll(en.name),
            .interface_type => |ifc| try writer.writeAll(ifc.name),
            .type_param => |tp| try writer.writeAll(tp.name),
            .fn_sig => |fs| {
                try writer.writeAll("fn(");
                for (fs.params, 0..) |p, i| {
                    if (i > 0) try writer.writeAll(", ");
                    if (p.mode != .value) try writer.print("{s} ", .{p.mode.asStr()});
                    try self.formatCanonical(p.ty, writer);
                }
                try writer.writeAll(") -> ");
                try self.formatCanonical(fs.ret, writer);
                try writer.writeAll(" caps(");
                try fs.caps.formatCanonical(writer);
                try writer.writeByte(')');
            },
        }
    }
};

test "TypePool structural interning identity" {
    var pool = try TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const s1 = try pool.internSlice(u8_ty, true);
    const s2 = try pool.internSlice(u8_ty, true);
    try std.testing.expectEqual(str_ty, s1);
    try std.testing.expectEqual(s1, s2);

    const mut_s = try pool.internSlice(u8_ty, false);
    try std.testing.expect(mut_s != str_ty);

    const a_i64 = try pool.internArena(i64_ty);
    const h_i64 = try pool.internHandle(i64_ty);
    try std.testing.expect(a_i64 != h_i64);
    try std.testing.expectEqual(a_i64, try pool.internArena(i64_ty));
    try std.testing.expectEqual(h_i64, try pool.internHandle(i64_ty));
}

test "TypePool strict implicit coercion rules" {
    var pool = try TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const mut_slice = try pool.internSlice(i64_ty, false);
    const const_slice = try pool.internSlice(i64_ty, true);
    const opt_i64 = try pool.internOptional(i64_ty);
    const err_set = try pool.registerErrorSet("BufErr", &.{"Full"});
    const named_err_i64 = try pool.internErrorUnion(err_set, i64_ty);
    const any_err_i64 = try pool.internErrorUnion(null, i64_ty);

    // Forbidden implicit integer widening and signedness changes.
    try std.testing.expect(!pool.canImplicitlyCoerce(i32_ty, i64_ty));
    try std.testing.expect(!pool.canImplicitlyCoerce(i64_ty, u64_ty));
    try std.testing.expect(!pool.canImplicitlyCoerce(u8_ty, u64_ty));

    // Slice mutability coercion is one-way.
    try std.testing.expect(pool.canImplicitlyCoerce(mut_slice, const_slice));
    try std.testing.expect(!pool.canImplicitlyCoerce(const_slice, mut_slice));

    // Bottom, literal, optional, and error union coercions.
    try std.testing.expect(pool.canImplicitlyCoerce(never_ty, i64_ty));
    try std.testing.expect(pool.canImplicitlyCoerce(untyped_int_ty, u8_ty));
    try std.testing.expect(!pool.canImplicitlyCoerce(untyped_int_ty, f64_ty));
    try std.testing.expect(pool.canImplicitlyCoerce(untyped_float_ty, f32_ty));
    try std.testing.expect(pool.canImplicitlyCoerce(i64_ty, opt_i64));
    try std.testing.expect(pool.canImplicitlyCoerce(i64_ty, named_err_i64));
    try std.testing.expect(pool.canImplicitlyCoerce(i64_ty, any_err_i64));
    try std.testing.expect(pool.canImplicitlyCoerce(named_err_i64, any_err_i64));
    try std.testing.expect(!pool.canImplicitlyCoerce(any_err_i64, named_err_i64));
}

test "TypePool IntMeta literal range bounds" {
    var pool = try TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const i8_meta = pool.get(i8_ty).int_type;
    const u8_meta = pool.get(u8_ty).int_type;
    const u128_meta = pool.get(u128_ty).int_type;

    try std.testing.expect(i8_meta.fitsLiteral(-128));
    try std.testing.expect(i8_meta.fitsLiteral(127));
    try std.testing.expect(!i8_meta.fitsLiteral(128));
    try std.testing.expect(!i8_meta.fitsLiteral(-129));
    try std.testing.expect(u8_meta.fitsLiteral(0));
    try std.testing.expect(u8_meta.fitsLiteral(255));
    try std.testing.expect(!u8_meta.fitsLiteral(-1));
    try std.testing.expect(u128_meta.fitsLiteral(0));
    try std.testing.expect(!u128_meta.fitsLiteral(-1));
}

test "TypePool containsSecondClassRef handles nested slices and recursive handles" {
    var pool = try TypePool.init(std.testing.allocator);
    defer pool.deinit();

    const u8_slice = try pool.internSlice(u8_ty, true);
    const inner_id = try pool.registerStruct("mod", "Inner", &.{});
    const inner_fields = [_]FieldType{.{ .name = "bytes", .ty = u8_slice }};
    pool.setStructFields(inner_id, &inner_fields);

    const outer_id = try pool.registerStruct("mod", "Outer", &.{});
    const outer_fields = [_]FieldType{.{ .name = "inner", .ty = inner_id }};
    pool.setStructFields(outer_id, &outer_fields);

    try std.testing.expect(pool.containsSecondClassRef(u8_slice));
    try std.testing.expect(pool.containsSecondClassRef(inner_id));
    try std.testing.expect(pool.containsSecondClassRef(outer_id));

    // Recursive node using Handle(Node) must terminate and be first-class.
    const node_id = try pool.registerStruct("mod", "Node", &.{});
    const node_handle = try pool.internHandle(node_id);
    const opt_handle = try pool.internOptional(node_handle);
    const node_fields = [_]FieldType{
        .{ .name = "val", .ty = i64_ty },
        .{ .name = "next", .ty = opt_handle },
    };
    pool.setStructFields(node_id, &node_fields);

    try std.testing.expect(!pool.containsSecondClassRef(node_id));
    try std.testing.expect(!pool.containsSecondClassRef(try pool.internArena(node_id)));
}

test "CapSet lattice subset, diff, and pure conflict rejection" {
    const pure = try CapSet.fromSlice(&.{"pure"});
    try std.testing.expect(pure.isPure());

    const io_stdout = try CapSet.fromSlice(&.{"io.stdout"});
    const full = try CapSet.fromSlice(&.{ "alloc", "io.stdout", "io.fs" });
    try std.testing.expect(pure.isSubsetOf(io_stdout));
    try std.testing.expect(io_stdout.isSubsetOf(full));
    try std.testing.expect(!full.isSubsetOf(io_stdout));

    const missing = full.missingFrom(io_stdout);
    try std.testing.expect(missing.contains(.alloc));
    try std.testing.expect(missing.contains(.io_fs));
    try std.testing.expect(!missing.contains(.io_stdout));

    try std.testing.expectError(error.PureMixedWithEffects, CapSet.fromSlice(&.{ "pure", "alloc" }));
    try std.testing.expectError(error.UnknownCapability, CapSet.fromSlice(&.{"gpu.cuda"}));

    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    try missing.formatCanonical(buf.writer());
    try std.testing.expectEqualStrings("alloc, io.fs", buf.items);
}


test "T44.2 TargetSpec 32-bit wasm32-wasi vs 64-bit x86_64-linux slice & usize layout" {
    const saved = active_target;
    defer active_target = saved;

    var pool = try TypePool.init(std.testing.allocator);
    defer pool.deinit();
    const slice_u8 = try pool.internSlice(u8_ty, false);
    const raw_u8 = try pool.internRawPtr(.single, false, u8_ty);

    active_target = TargetSpec.fromName("wasm32-wasi").?;
    try std.testing.expectEqual(@as(u64, 8), pool.computeLayout(slice_u8).size);
    try std.testing.expectEqual(@as(u64, 4), pool.computeLayout(slice_u8).alignment);
    try std.testing.expectEqual(@as(u64, 4), pool.computeLayout(usize_ty).size);
    try std.testing.expectEqual(@as(u64, 4), pool.computeLayout(raw_u8).size);

    active_target = TargetSpec.fromName("x86_64-linux").?;
    try std.testing.expectEqual(@as(u64, 16), pool.computeLayout(slice_u8).size);
    try std.testing.expectEqual(@as(u64, 8), pool.computeLayout(slice_u8).alignment);
    try std.testing.expectEqual(@as(u64, 8), pool.computeLayout(usize_ty).size);
    try std.testing.expectEqual(@as(u64, 8), pool.computeLayout(raw_u8).size);
}

test "TypePool isSendable and CapBit.thread (T45.1)" {
    try std.testing.expectEqual(CapBit.thread, (try CapSet.fromName("thread")).?);
    try std.testing.expectEqualStrings("thread", CapBit.thread.asStr());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool = try TypePool.init(arena.allocator());

    try std.testing.expect(pool.isSendable(i64_ty));
    try std.testing.expect(pool.isSendable(bool_ty));
    try std.testing.expect(pool.isSendable(try pool.internArena(u64_ty)));

    const mut_slice = try pool.internSlice(u8_ty, true);
    const const_slice = try pool.internSlice(u8_ty, false);
    const raw_p = try pool.internRawPtr(.single, true, u8_ty);
    try std.testing.expect(!pool.isSendable(mut_slice));
    try std.testing.expect(!pool.isSendable(const_slice));
    try std.testing.expect(!pool.isSendable(raw_p));

    const view_id = try pool.registerStruct("mod", "SliceView", &.{});
    const view_fields = [_]FieldType{.{ .name = "buf", .ty = mut_slice }};
    pool.setStructFields(view_id, &view_fields);
    try std.testing.expect(!pool.isSendable(view_id));

    const ok_id = try pool.registerStruct("mod", "Msg", &.{});
    const ok_fields = [_]FieldType{ .{ .name = "id", .ty = u64_ty }, .{ .name = "val", .ty = i64_ty } };
    pool.setStructFields(ok_id, &ok_fields);
    try std.testing.expect(pool.isSendable(ok_id));
}
