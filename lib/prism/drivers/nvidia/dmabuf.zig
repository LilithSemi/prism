//! Linear buffers allocated through nvidia-drm. The nvidia EGL and Vulkan
//! importers accept a dma-buf only when its GEM object is nvidia-drm memory,
//! so a dma-buf made from pinned user pages (nvidia.memToDmaBuf) is rejected.

const std = @import("std");
const linux = std.os.linux;
const nvidia = @import("nvidia");

const drm_magic: u8 = 'd';
const command_base: u8 = 0x40;
const nr_map_offset: u8 = 0x0a;
const nr_alloc_nvkms_memory: u8 = 0x0b;

const AllocParams = extern struct {
    handle: u32 = 0,
    block_linear: u8 = 0,
    compressible: u8 = 0,
    pad0: u16 = 0,
    memory_size: u64,
    flags: u32 = 0,
    pad1: u32 = 0,
};

const MapOffsetParams = extern struct {
    handle: u32,
    pad: u32 = 0,
    offset: u64 = 0,
};

const alloc_request = linux.IOCTL.IOWR(drm_magic, command_base + nr_alloc_nvkms_memory, AllocParams);
const map_offset_request = linux.IOCTL.IOWR(drm_magic, command_base + nr_map_offset, MapOffsetParams);

/// nvidia-drm rejects allocation sizes that are not a multiple of the 64 KiB GPU page.
const alloc_granularity: usize = 64 * 1024;

pub const Error = error{ AllocFailed, MapFailed, ExportFailed };

/// Pitch the importers accept for a linear 32-bit surface.
pub fn alignedStride(width: u32, bytes_per_pixel: u32) u32 {
    return std.mem.alignForward(u32, width * bytes_per_pixel, 256);
}

pub const Buffer = struct {
    drm_fd: std.posix.fd_t,
    handle: u32,
    map: []align(std.heap.page_size_min) u8,
    /// Real dma-buf fd. Owned by the Buffer.
    fd: std.posix.fd_t,

    pub fn create(size: usize) (Error || nvidia.drm.DrmError)!Buffer {
        const len = std.mem.alignForward(usize, size, alloc_granularity);
        const drm_fd = try nvidia.drm.openNvidiaDrmNode();
        errdefer _ = linux.close(drm_fd);

        var alloc: AllocParams = .{ .memory_size = len };
        if (linux.errno(linux.ioctl(drm_fd, alloc_request, @intFromPtr(&alloc))) != .SUCCESS)
            return error.AllocFailed;
        errdefer closeHandle(drm_fd, alloc.handle);

        var offset: MapOffsetParams = .{ .handle = alloc.handle };
        if (linux.errno(linux.ioctl(drm_fd, map_offset_request, @intFromPtr(&offset))) != .SUCCESS)
            return error.MapFailed;
        const map = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, drm_fd, offset.offset) catch
            return error.MapFailed;
        errdefer std.posix.munmap(map);

        var prime: nvidia.drm.PrimeHandleToFd = .{
            .handle = alloc.handle,
            .flags = nvidia.drm.PrimeHandleToFd.FLAGS_RDWR_CLOEXEC,
        };
        if (linux.errno(linux.ioctl(drm_fd, nvidia.drm.PrimeHandleToFd.req, @intFromPtr(&prime))) != .SUCCESS)
            return error.ExportFailed;
        return .{ .drm_fd = drm_fd, .handle = alloc.handle, .map = map, .fd = prime.fd };
    }

    pub fn destroy(self: *Buffer) void {
        _ = linux.close(self.fd);
        std.posix.munmap(self.map);
        closeHandle(self.drm_fd, self.handle);
        _ = linux.close(self.drm_fd);
        self.* = undefined;
    }
};

fn closeHandle(drm_fd: std.posix.fd_t, handle: u32) void {
    var close: nvidia.drm.GemClose = .{ .handle = handle };
    _ = linux.ioctl(drm_fd, nvidia.drm.GemClose.req, @intFromPtr(&close));
}

test "alignedStride rounds the row pitch up to 256 bytes" {
    try std.testing.expectEqual(@as(u32, 1024), alignedStride(256, 4));
    try std.testing.expectEqual(@as(u32, 3328), alignedStride(801, 4));
    try std.testing.expectEqual(@as(u32, 256), alignedStride(1, 4));
}

test "nvidia-drm buffer maps and exports a dma-buf (skips without a GPU)" {
    var buf = Buffer.create(64 * 64 * 4) catch return error.SkipZigTest;
    defer buf.destroy();
    @memset(buf.map[0 .. 64 * 64 * 4], 0xAB);
    var link: [128]u8 = undefined;
    var path: [48:0]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&path, "/proc/self/fd/{d}", .{buf.fd}, 0);
    const n = linux.readlink(p.ptr, &link, link.len);
    try std.testing.expect(std.mem.indexOf(u8, link[0..n], "dmabuf") != null);
}
