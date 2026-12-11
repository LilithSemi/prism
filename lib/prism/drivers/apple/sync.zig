//! Order of GPU passes. Each pass signals one sync object from a small ring. Passes
//! run in submit order. The CPU waits only when it needs a result.
const std = @import("std");

/// Passes that can run at the same time. Each one owns a set of scratch buffers.
pub const ring_len = 4;

pub const Timeline = struct {
    handles: [ring_len]u32 = @splat(0),
    /// Number of the newest pass sent to the GPU. Numbers start at 1.
    submitted: u64 = 0,
    /// Every pass up to this number is complete.
    done: u64 = 0,

    pub const Pass = struct {
        seq: u64,
        /// Sync object this pass signals.
        out: u32,
        /// Sync object of the pass before it, when that pass can still be running.
        after: ?u32,
    };

    /// Prepare the next pass. This waits when the ring has no free entry.
    pub fn begin(self: *Timeline, waiter: anytype) !Pass {
        const seq = self.submitted + 1;
        if (seq > ring_len) try self.waitFor(waiter, seq - ring_len);
        return .{
            .seq = seq,
            .out = self.handles[seq % ring_len],
            .after = if (self.submitted > self.done) self.handles[self.submitted % ring_len] else null,
        };
    }

    pub fn commit(self: *Timeline, pass: Pass) void {
        self.submitted = pass.seq;
    }

    /// Wait until pass `seq` is complete. A number past the newest pass means the newest.
    pub fn waitFor(self: *Timeline, waiter: anytype, seq: u64) !void {
        const target = @min(seq, self.submitted);
        if (target <= self.done) return;
        try waiter.waitSyncobj(self.handles[target % ring_len]);
        self.done = target;
    }

    pub fn drain(self: *Timeline, waiter: anytype) !void {
        try self.waitFor(waiter, self.submitted);
    }

    pub fn idle(self: *const Timeline) bool {
        return self.done == self.submitted;
    }
};

const Waiter = struct {
    waited: std.ArrayList(u32) = .empty,

    fn waitSyncobj(self: *Waiter, handle: u32) !void {
        try self.waited.append(std.testing.allocator, handle);
    }
};

test "timeline waits only for passes the CPU needs" {
    var waiter: Waiter = .{};
    defer waiter.waited.deinit(std.testing.allocator);
    var line: Timeline = .{ .handles = .{ 10, 11, 12, 13 } };

    // Passes run in order. A pass waits on the one before it, as long as that is still running.
    const first = try line.begin(&waiter);
    try std.testing.expectEqual(@as(u64, 1), first.seq);
    try std.testing.expectEqual(@as(?u32, null), first.after);
    line.commit(first);
    const second = try line.begin(&waiter);
    try std.testing.expectEqual(@as(?u32, 11), second.after);
    line.commit(second);
    try std.testing.expectEqual(@as(usize, 0), waiter.waited.items.len);

    // A pass that is already complete costs nothing. A newer one waits for its own sync object.
    try line.waitFor(&waiter, 2);
    try std.testing.expectEqualSlices(u32, &.{12}, waiter.waited.items);
    try line.waitFor(&waiter, 1);
    try line.waitFor(&waiter, 2);
    try std.testing.expectEqual(@as(usize, 1), waiter.waited.items.len);

    // A pass that is complete needs no ordering wait.
    const third = try line.begin(&waiter);
    try std.testing.expectEqual(@as(?u32, null), third.after);
    line.commit(third);

    // The ring holds four passes. The fifth pass waits for the first one before it starts.
    var full: Timeline = .{ .handles = .{ 10, 11, 12, 13 } };
    waiter.waited.clearRetainingCapacity();
    for (0..4) |_| full.commit(try full.begin(&waiter));
    try std.testing.expectEqual(@as(usize, 0), waiter.waited.items.len);
    const fifth = try full.begin(&waiter);
    try std.testing.expectEqual(@as(u64, 5), fifth.seq);
    try std.testing.expectEqualSlices(u32, &.{11}, waiter.waited.items);
    try std.testing.expectEqual(@as(u64, 1), full.done);
    full.commit(fifth);

    // A mark past the newest pass means the newest pass. Draining then has nothing left to wait for.
    try full.waitFor(&waiter, 99);
    try std.testing.expectEqual(@as(u64, 5), full.done);
    try full.drain(&waiter);
    try std.testing.expectEqual(@as(usize, 2), waiter.waited.items.len);
    try std.testing.expect(full.idle());
}
