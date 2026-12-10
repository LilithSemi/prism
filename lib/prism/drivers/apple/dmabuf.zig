//! Linear dma-buf export for AGX images. The render path writes linear
//! rows, so the export needs no de-tiling.

const std = @import("std");
const linux = std.os.linux;
const hal = @import("../../hal.zig");

const drm_magic: u8 = 'd';
const nr_prime_handle_to_fd: u8 = 0x2d;

const PrimeHandle = extern struct {
    handle: u32,
    flags: u32,
    fd: i32 = -1,
};

const prime_request = linux.IOCTL.IOWR(drm_magic, nr_prime_handle_to_fd, PrimeHandle);

const fourcc_argb8888: u32 = 0x3432_5241;
const fourcc_abgr8888: u32 = 0x3432_4241;

/// The Asahi kernel driver maps GEM objects in 16 KiB GPU pages. A dma-buf
/// can be mapped by a CPU that uses 64 KiB pages, so exported buffers use that size.
pub const export_alignment: u64 = 64 * 1024;

/// Importers read each row at a multiple of this many bytes.
const pitch_alignment: u32 = 64;

/// DRM fourcc for the byte order of a linear 32-bit image.
pub fn fourcc(format: hal.Format) hal.Error!u32 {
    return switch (format) {
        .bgra8_unorm => fourcc_argb8888,
        .rgba8_unorm => fourcc_abgr8888,
        else => error.Unsupported,
    };
}

pub fn alignedPitch(width: u32, bytes_per_pixel: u32) u32 {
    return std.mem.alignForward(u32, width * bytes_per_pixel, pitch_alignment);
}

pub fn exportSize(pitch: u32, height: u32) u64 {
    return std.mem.alignForward(u64, @as(u64, pitch) * height, export_alignment);
}

/// Copy `height` rows of `row_bytes` between two row pitches.
pub fn copyRows(dst: []u8, dst_pitch: usize, src: []const u8, src_pitch: usize, row_bytes: usize, height: u32) void {
    for (0..height) |y| {
        @memcpy(dst[y * dst_pitch ..][0..row_bytes], src[y * src_pitch ..][0..row_bytes]);
    }
}

/// DRM_IOCTL_PRIME_HANDLE_TO_FD. The returned fd belongs to the caller.
pub fn handleToFd(drm_fd: std.posix.fd_t, handle: u32) error{ExportFailed}!std.posix.fd_t {
    var prime: PrimeHandle = .{
        .handle = handle,
        .flags = @as(u32, @bitCast(linux.O{ .ACCMODE = .RDWR, .CLOEXEC = true })),
    };
    if (linux.errno(linux.ioctl(drm_fd, prime_request, @intFromPtr(&prime))) != .SUCCESS)
        return error.ExportFailed;
    return prime.fd;
}

test "alignedPitch rounds the row pitch up to 64 bytes" {
    try std.testing.expectEqual(@as(u32, 12096), alignedPitch(3024, 4));
    try std.testing.expectEqual(@as(u32, 3264), alignedPitch(801, 4));
    try std.testing.expectEqual(@as(u32, 64), alignedPitch(1, 4));
}

test "exportSize rounds up to the 64 KiB page" {
    try std.testing.expectEqual(@as(u64, 64 * 1024), exportSize(64, 1));
    try std.testing.expectEqual(@as(u64, 64 * 1024), exportSize(256, 256));
    try std.testing.expect(exportSize(12096, 1964) >= 12096 * 1964);
}

test "fourcc follows the byte order of the image" {
    try std.testing.expectEqual(@as(u32, 0x3432_5241), try fourcc(.bgra8_unorm));
    try std.testing.expectEqual(@as(u32, 0x3432_4241), try fourcc(.rgba8_unorm));
    try std.testing.expectError(error.Unsupported, fourcc(.depth32_float));
}

test "copyRows repacks to a wider pitch" {
    const src = [_]u8{ 1, 2, 3, 4, 5, 6 };
    var dst = @as([8]u8, @splat(0));
    copyRows(&dst, 4, &src, 3, 3, 2);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 0, 4, 5, 6, 0 }, &dst);
}
