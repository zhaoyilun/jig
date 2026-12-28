const std = @import("std");

/// Generational handle: prevents dangling/UAF reads after slot removal or reuse.
pub fn Handle(comptime T: type) type {
    _ = T;
    return struct {
        index: u32,
        generation: u32,
    };
}

/// Generational arena allocator for safe cyclic/linked structures in zero-GC Jig.
pub fn Arena(comptime T: type) type {
    const H = Handle(T);
    const Slot = struct {
        value: T = undefined,
        generation: u32 = 1,
        alive: bool = false,
    };
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        slots: std.ArrayList(Slot),
        free_list: std.ArrayList(u32),

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .slots = std.ArrayList(Slot).init(allocator),
                .free_list = std.ArrayList(u32).init(allocator),
            };
        }

        pub fn withCapacity(allocator: std.mem.Allocator, cap: usize) !Self {
            var s = Self.init(allocator);
            try s.slots.ensureTotalCapacity(cap);
            try s.free_list.ensureTotalCapacity(cap);
            return s;
        }

        pub fn deinit(self: *Self) void {
            self.slots.deinit();
            self.free_list.deinit();
        }

        pub fn alloc(self: *Self, value: T) !H {
            if (self.free_list.items.len > 0) {
                const idx = self.free_list.pop();
                var slot = &self.slots.items[idx];
                slot.value = value;
                slot.alive = true;
                return H{ .index = idx, .generation = slot.generation };
            }
            const idx: u32 = @intCast(self.slots.items.len);
            try self.slots.append(.{ .value = value, .generation = 1, .alive = true });
            return H{ .index = idx, .generation = 1 };
        }

        pub fn get(self: *const Self, h: H) ?T {
            if (h.index >= self.slots.items.len) return null;
            const slot = self.slots.items[h.index];
            if (!slot.alive or slot.generation != h.generation) return null;
            return slot.value;
        }

        pub fn isAlive(self: *const Self, h: H) bool {
            return self.get(h) != null;
        }

        pub fn remove(self: *Self, h: H) bool {
            if (h.index >= self.slots.items.len) return false;
            var slot = &self.slots.items[h.index];
            if (!slot.alive or slot.generation != h.generation) return false;
            slot.alive = false;
            if (slot.generation != std.math.maxInt(u32)) {
                slot.generation += 1; // invalidate all existing handles to this slot
                self.free_list.append(h.index) catch {};
            } // else: permanently retire slot to prevent u32 ABA wrap
            return true;
        }
    };
}

test "Arena generational handle invalidation prevents UAF" {
    const Node = struct { val: i64, next: ?Handle(@This()) };
    var arena = Arena(Node).init(std.testing.allocator);
    defer arena.deinit();

    const h2 = try arena.alloc(.{ .val = 20, .next = null });
    const h1 = try arena.alloc(.{ .val = 10, .next = h2 });
    try std.testing.expectEqual(@as(i64, 10), arena.get(h1).?.val);
    try std.testing.expectEqual(@as(i64, 20), arena.get(arena.get(h1).?.next.?).?.val);

    // Remove h2 and reuse its slot
    try std.testing.expect(arena.remove(h2));
    try std.testing.expect(arena.get(h2) == null);

    const h3 = try arena.alloc(.{ .val = 99, .next = null });
    try std.testing.expectEqual(h2.index, h3.index); // slot reused
    try std.testing.expect(h2.generation != h3.generation); // generation bumped!
    try std.testing.expect(arena.get(h2) == null); // stale handle STILL rejected!
    try std.testing.expectEqual(@as(i64, 99), arena.get(h3).?.val);
}

test "T29.3: Arena permanently retires slot at maxInt(u32) generation and grows >64" {
    var arena = try Arena(i64).withCapacity(std.testing.allocator, 4);
    defer arena.deinit();

    // Test dynamic growth past 64 live elements (100 live).
    var handles: [100]Handle(i64) = undefined;
    for (0..100) |i| {
        handles[i] = try arena.alloc(@intCast(i));
    }
    for (0..100) |i| {
        try std.testing.expectEqual(@as(i64, @intCast(i)), arena.get(handles[i]).?);
    }

    // Simulate maxInt(u32) generation exhaustion on slot 0.
    arena.slots.items[0].generation = std.math.maxInt(u32);
    const old_h = Handle(i64){ .index = 0, .generation = std.math.maxInt(u32) };
    try std.testing.expect(arena.remove(old_h));
    try std.testing.expect(arena.get(old_h) == null);
    const next_h = try arena.alloc(777);
    try std.testing.expect(next_h.index != 0); // slot 0 retired permanently!
    try std.testing.expectEqual(@as(i64, 777), arena.get(next_h).?);
}
