//! State for the Wayland dma-buf present path that needs no compositor:
//! format negotiation and the wl_buffer ring.

const std = @import("std");
const hal = @import("../hal.zig");

pub const fourcc_argb8888: u32 = 0x34325241;
pub const fourcc_xrgb8888: u32 = 0x34325258;
pub const fourcc_abgr8888: u32 = 0x34324241;
pub const fourcc_xbgr8888: u32 = 0x34324258;

pub const modifier_linear: u64 = 0;
pub const modifier_invalid: u64 = 0x00ff_ffff_ffff_ffff;

pub const FormatModifier = struct {
    format: u32,
    modifier: u64,
};

/// The (format, modifier) pairs the compositor can import. Only the 8-bit
/// formats the present path can produce are stored.
pub const FormatSet = struct {
    entries: std.ArrayList(FormatModifier) = .empty,

    pub fn deinit(self: *FormatSet, gpa: std.mem.Allocator) void {
        self.entries.deinit(gpa);
    }

    pub fn add(self: *FormatSet, gpa: std.mem.Allocator, format: u32, modifier: u64) !void {
        if (!isTracked(format)) return;
        if (self.contains(format, modifier)) return;
        try self.entries.append(gpa, .{ .format = format, .modifier = modifier });
    }

    pub fn contains(self: FormatSet, format: u32, modifier: u64) bool {
        for (self.entries.items) |e| {
            if (e.format == format and e.modifier == modifier) return true;
        }
        return false;
    }

    /// Choose the fourcc to import a buffer exported as (`format`, `modifier`).
    /// The opaque twin of an alpha format is preferred so the window does not
    /// become translucent, as it would not with the wl_shm path.
    pub fn select(self: FormatSet, format: u32, modifier: u64) ?u32 {
        if (opaqueVariant(format)) |twin| {
            if (self.contains(twin, modifier)) return twin;
        }
        if (self.contains(format, modifier)) return format;
        return null;
    }
};

fn opaqueVariant(format: u32) ?u32 {
    return switch (format) {
        fourcc_argb8888 => fourcc_xrgb8888,
        fourcc_abgr8888 => fourcc_xbgr8888,
        else => null,
    };
}

fn isTracked(format: u32) bool {
    return switch (format) {
        fourcc_argb8888, fourcc_xrgb8888, fourcc_abgr8888, fourcc_xbgr8888 => true,
        else => false,
    };
}

pub const slot_count = 3;

pub const Slot = struct {
    /// Identity of the exported resource. 0 when the slot is empty.
    key: usize = 0,
    buffer_id: u32 = 0,
    desc: hal.DmaBufDesc = undefined,
    busy: bool = false,
};

pub const Ring = struct {
    slots: [slot_count]Slot = @splat(.{}),
    /// The slot attached to the surface most recently.
    current: ?usize = null,

    pub const State = enum {
        /// No buffer exists for the key.
        absent,
        /// The compositor does not hold the buffer.
        idle,
        /// The compositor holds the buffer and it is the attached one. It is
        /// released only after another buffer replaces it.
        current,
        /// The compositor holds an older buffer and will release it.
        pending,
    };

    pub fn find(self: Ring, key: usize) ?usize {
        for (self.slots, 0..) |s, i| {
            if (s.buffer_id != 0 and s.key == key) return i;
        }
        return null;
    }

    pub fn state(self: Ring, key: usize) State {
        const i = self.find(key) orelse return .absent;
        if (!self.slots[i].busy) return .idle;
        return if (self.current == i) .current else .pending;
    }

    /// Pick the slot that receives a buffer for `key`: the key's own slot,
    /// an empty slot, or an idle slot. Null when every slot is held.
    pub fn victim(self: Ring, key: usize) ?usize {
        if (self.find(key)) |i| return i;
        for (self.slots, 0..) |s, i| {
            if (s.buffer_id == 0) return i;
        }
        for (self.slots, 0..) |s, i| {
            if (!s.busy and self.current != i) return i;
        }
        for (self.slots, 0..) |s, i| {
            if (!s.busy) return i;
        }
        return null;
    }

    pub fn install(self: *Ring, index: usize, key: usize, buffer_id: u32, desc: hal.DmaBufDesc) void {
        std.debug.assert(buffer_id != 0);
        self.slots[index] = .{ .key = key, .buffer_id = buffer_id, .desc = desc };
        if (self.current == index) self.current = null;
    }

    pub fn markAttached(self: *Ring, index: usize) void {
        std.debug.assert(self.slots[index].buffer_id != 0);
        self.slots[index].busy = true;
        self.current = index;
    }

    /// A non-dma-buf buffer replaced the attached one.
    pub fn detach(self: *Ring) void {
        self.current = null;
    }

    /// Handle wl_buffer.release. False when the id is not a ring buffer.
    pub fn release(self: *Ring, buffer_id: u32) bool {
        for (&self.slots) |*s| {
            if (s.buffer_id == buffer_id) {
                s.busy = false;
                return true;
            }
        }
        return false;
    }

    pub fn clear(self: *Ring, index: usize) void {
        self.slots[index] = .{};
        if (self.current == index) self.current = null;
    }
};

fn testDesc(fd: i32) hal.DmaBufDesc {
    return .{ .fd = fd, .width = 64, .height = 64, .format = fourcc_argb8888, .stride = 256, .offset = 0, .modifier = modifier_linear };
}

test "select prefers the opaque twin and falls back to the exported format" {
    const gpa = std.testing.allocator;
    var set: FormatSet = .{};
    defer set.deinit(gpa);
    try set.add(gpa, fourcc_argb8888, modifier_linear);
    try std.testing.expectEqual(@as(?u32, fourcc_argb8888), set.select(fourcc_argb8888, modifier_linear));
    try set.add(gpa, fourcc_xrgb8888, modifier_linear);
    try std.testing.expectEqual(@as(?u32, fourcc_xrgb8888), set.select(fourcc_argb8888, modifier_linear));
}

test "select rejects a modifier the compositor did not advertise" {
    const gpa = std.testing.allocator;
    var set: FormatSet = .{};
    defer set.deinit(gpa);
    try set.add(gpa, fourcc_xrgb8888, modifier_invalid);
    try set.add(gpa, fourcc_argb8888, 0x0300_0000_0000_0001);
    try std.testing.expectEqual(@as(?u32, null), set.select(fourcc_argb8888, modifier_linear));
    try std.testing.expectEqual(@as(?u32, null), set.select(fourcc_abgr8888, modifier_linear));
}

test "add ignores untracked formats and duplicates" {
    const gpa = std.testing.allocator;
    var set: FormatSet = .{};
    defer set.deinit(gpa);
    try set.add(gpa, 0x48344241, modifier_linear);
    try set.add(gpa, fourcc_xrgb8888, modifier_linear);
    try set.add(gpa, fourcc_xrgb8888, modifier_linear);
    try std.testing.expectEqual(@as(usize, 1), set.entries.items.len);
}

test "ring reports state for a key through attach and release" {
    var ring: Ring = .{};
    try std.testing.expectEqual(Ring.State.absent, ring.state(10));
    ring.install(0, 10, 100, testDesc(5));
    try std.testing.expectEqual(Ring.State.idle, ring.state(10));
    ring.markAttached(0);
    try std.testing.expectEqual(Ring.State.current, ring.state(10));
    ring.install(1, 11, 101, testDesc(6));
    ring.markAttached(1);
    try std.testing.expectEqual(Ring.State.pending, ring.state(10));
    try std.testing.expect(ring.release(100));
    try std.testing.expectEqual(Ring.State.idle, ring.state(10));
    try std.testing.expect(!ring.release(999));
}

test "victim reuses the key slot, then empty, then idle slots" {
    var ring: Ring = .{};
    ring.install(0, 10, 100, testDesc(5));
    ring.markAttached(0);
    try std.testing.expectEqual(@as(?usize, 0), ring.victim(10));
    try std.testing.expectEqual(@as(?usize, 1), ring.victim(11));
    ring.install(1, 11, 101, testDesc(6));
    ring.markAttached(1);
    ring.install(2, 12, 102, testDesc(7));
    ring.markAttached(2);
    try std.testing.expectEqual(@as(?usize, null), ring.victim(13));
    _ = ring.release(100);
    _ = ring.release(102);
    try std.testing.expectEqual(@as(?usize, 0), ring.victim(13));
}

test "victim leaves the attached slot for last" {
    var ring: Ring = .{};
    for (0..slot_count) |i| ring.install(i, 10 + i, @intCast(100 + i), testDesc(5));
    ring.markAttached(0);
    _ = ring.release(100);
    try std.testing.expectEqual(@as(?usize, 1), ring.victim(99));
}

test "detach makes the held buffer pending" {
    var ring: Ring = .{};
    ring.install(0, 10, 100, testDesc(5));
    ring.markAttached(0);
    ring.detach();
    try std.testing.expectEqual(Ring.State.pending, ring.state(10));
}
