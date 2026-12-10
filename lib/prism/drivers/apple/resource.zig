const std = @import("std");
const asahi = @import("asahi");
const hal = @import("../../hal.zig");

/// Tracks which side of the CPU cache a buffer needs maintenance on. A set
/// `cpu_dirty` means the CPU may hold unwritten lines. A set `gpu_dirty` means
/// the GPU wrote the buffer and CPU cache lines may be stale.
pub const CacheState = struct {
    cpu_dirty: bool = true,
    gpu_dirty: bool = false,

    /// Returns true when the caller must clean the buffer before the GPU reads it.
    pub fn beforeGpu(self: *CacheState) bool {
        const needed = self.cpu_dirty;
        self.cpu_dirty = false;
        return needed;
    }

    /// Returns true when the caller must invalidate the buffer before the CPU reads it.
    pub fn beforeCpuRead(self: *CacheState) bool {
        const needed = self.gpu_dirty;
        self.gpu_dirty = false;
        return needed;
    }

    pub fn afterGpuWrite(self: *CacheState) void {
        self.gpu_dirty = true;
    }

    /// The CPU got a mapping and can read or write at will.
    pub fn mapped(self: *CacheState) void {
        self.cpu_dirty = true;
        self.gpu_dirty = false;
    }
};

/// A GPU-backed HAL resource on the Apple Silicon (AGX) path: an asahi GEM BO
/// (handle + GPU VA + CPU mapping), bound into the device's VM at a bump-allocated
/// 16-KiB-aligned GPU VA above the render-infra range. Buffers and images share
/// this type. An image carries its dimensions + format so the context can clear it.
pub const Resource = struct {
    kind: hal.ResourceKind,
    bo: asahi.Bo,
    desc: hal.ResourceDesc,
    byte_size: usize,
    // image-only metadata (zero for buffers), cached for the clear/present paths.
    width: u32 = 0,
    height: u32 = 0,
    format: hal.Format = .rgba8_unorm,
    /// Cached dma-buf of `bo`, or of `export_bo` when the row pitch needs repacking.
    dma_fd: ?std.posix.fd_t = null,
    export_bo: ?asahi.Bo = null,
    cache: CacheState = .{},
};

test "cache state cleans once and invalidates only after a GPU write" {
    var state: CacheState = .{};
    try std.testing.expect(state.beforeGpu());
    try std.testing.expect(!state.beforeGpu());
    try std.testing.expect(!state.beforeCpuRead());
    state.afterGpuWrite();
    try std.testing.expect(!state.beforeGpu());
    try std.testing.expect(state.beforeCpuRead());
    try std.testing.expect(!state.beforeCpuRead());
    state.afterGpuWrite();
    state.mapped();
    try std.testing.expect(!state.beforeCpuRead());
    try std.testing.expect(state.beforeGpu());
}
