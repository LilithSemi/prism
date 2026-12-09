const std = @import("std");

/// Pool slot table for one command buffer. Slot 0 is the null descriptor.
/// Equal keys share one slot, so the slot count follows the distinct textures.
pub fn TexSlots(comptime Key: type, comptime capacity: u32) type {
    return struct {
        const Self = @This();

        keys: [capacity]Key = undefined,
        next: u32 = 1,

        pub fn reset(self: *Self) void {
            self.next = 1;
        }

        /// Return the slot of `key`. Claim a new slot if the key is new.
        /// Fails with OutOfMemory when all slots hold other keys.
        pub fn slotFor(self: *Self, key: Key) error{OutOfMemory}!u32 {
            for (self.keys[1..self.next], 1..) |k, i| {
                if (std.meta.eql(k, key)) return @intCast(i);
            }
            if (self.next >= capacity) return error.OutOfMemory;
            const slot = self.next;
            self.keys[slot] = key;
            self.next += 1;
            return slot;
        }
    };
}

test "alternating textures keep one slot each over many draws" {
    const Key = struct { image: usize, level: u32 };
    var slots: TexSlots(Key, 128) = .{};
    const a: Key = .{ .image = 0x1000, .level = 0 };
    const b: Key = .{ .image = 0x2000, .level = 0 };
    var first: [2]u32 = undefined;
    for (0..300) |draw| {
        const slot = try slots.slotFor(if (draw % 2 == 0) a else b);
        if (draw < 2) first[draw] = slot;
        try std.testing.expectEqual(first[draw % 2], slot);
    }
    try std.testing.expect(first[0] != first[1]);
    try std.testing.expect(first[0] != 0 and first[1] != 0);
    try std.testing.expectEqual(@as(u32, 3), slots.next);
}

test "same image with different view parameters gets its own slot" {
    const Key = struct { image: usize, level: u32 };
    var slots: TexSlots(Key, 8) = .{};
    const s0 = try slots.slotFor(.{ .image = 1, .level = 0 });
    const s1 = try slots.slotFor(.{ .image = 1, .level = 2 });
    try std.testing.expect(s0 != s1);
}

test "a full table fails and does not alias" {
    const Key = struct { image: usize };
    var slots: TexSlots(Key, 4) = .{};
    for (1..4) |i| _ = try slots.slotFor(.{ .image = i });
    try std.testing.expectError(error.OutOfMemory, slots.slotFor(.{ .image = 9 }));
    try std.testing.expectEqual(@as(u32, 2), try slots.slotFor(.{ .image = 2 }));
}
