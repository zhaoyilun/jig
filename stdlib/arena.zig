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
            slot.generation +%= 1; // invalidate all existing handles to this slot
            if (slot.generation == 0) slot.generation = 1;
            self.free_list.append(h.index) catch {};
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
