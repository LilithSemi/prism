//! sRGB transfer functions (IEC 61966-2-1) for 8-bit channels.

const std = @import("std");

/// Linear value of each sRGB-encoded byte.
pub const decode_table: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [256]f32 = undefined;
    for (&t, 0..) |*v, i| {
        const x: f64 = @as(f64, @floatFromInt(i)) / 255.0;
        v.* = @floatCast(if (x <= 0.04045) x / 12.92 else std.math.pow(f64, (x + 0.055) / 1.055, 2.4));
    }
    break :blk t;
};

/// Decode one sRGB-encoded byte to a linear value in [0, 1].
pub inline fn toLinear(b: u8) f32 {
    return decode_table[b];
}

/// Encode a linear value (clamped to [0, 1]) to an sRGB byte.
pub inline fn fromLinear(c: f32) u8 {
    const x = std.math.clamp(c, 0.0, 1.0);
    const s = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(s * 255.0));
}

test "round trip is exact for every byte" {
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        try std.testing.expectEqual(b, fromLinear(toLinear(b)));
    }
}

test "mid grey" {
    try std.testing.expectEqual(@as(u8, 188), fromLinear(0.5));
    try std.testing.expectEqual(@as(u8, 0), fromLinear(-1.0));
    try std.testing.expectEqual(@as(u8, 255), fromLinear(2.0));
}
