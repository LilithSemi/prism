const std = @import("std");
const mali = @import("mali");
const hal = @import("../../hal.zig");

pub const Resource = struct {
    kind: hal.ResourceKind,
    desc: hal.ResourceDesc,
    bo: mali.Bo,
    gpa: std.mem.Allocator,
    /// HAL image mappings are tightly packed even when Panthor's linear image
    /// descriptor needs a padded GPU row stride. Null for buffers and images
    /// whose packed and GPU strides already match.
    cpu_shadow: ?[]u8 = null,
    cpu_dirty: bool = false,
    gpu_dirty: bool = false,
    byte_size: usize,
    width: u32 = 0,
    height: u32 = 0,
    row_stride: u32 = 0,
    mip_levels: u8 = 1,
    format: hal.Format = .rgba8_unorm,
    dma_fd: ?std.posix.fd_t = null,

    pub fn map(self: *Resource) []u8 {
        const shadow = self.cpu_shadow orelse return self.bo.cpu[0..self.byte_size];
        if (self.gpu_dirty) {
            self.unpackRows(shadow);
            self.gpu_dirty = false;
        }
        // The HAL cannot distinguish a read mapping from a write mapping. Mark
        // it dirty conservatively; uploading unchanged bytes is harmless.
        self.cpu_dirty = true;
        return shadow;
    }

    pub fn syncForGpu(self: *Resource) void {
        const shadow = self.cpu_shadow orelse return;
        if (!self.cpu_dirty) return;
        self.packRows(shadow);
        self.cpu_dirty = false;
        self.gpu_dirty = false;
    }

    pub fn markGpuWritten(self: *Resource) void {
        if (self.cpu_shadow == null) return;
        self.cpu_dirty = false;
        self.gpu_dirty = true;
    }

    pub fn deinitShadow(self: *Resource) void {
        if (self.cpu_shadow) |shadow| self.gpa.free(shadow);
        self.cpu_shadow = null;
    }

    pub const Level = struct { offset: usize, width: u32, height: u32, row_stride: u32 };

    /// Position of a mip level in GPU memory. Each row is aligned to 64 bytes.
    pub fn level(width: u32, height: u32, index: u8) Level {
        var offset: usize = 0;
        var i: u8 = 0;
        while (true) : (i += 1) {
            const size = hal.mipLevelSize(width, height, i);
            const row_stride = std.mem.alignForward(u32, size[0] * 4, 64);
            if (i == index) return .{ .offset = offset, .width = size[0], .height = size[1], .row_stride = row_stride };
            offset += @as(usize, row_stride) * size[1];
        }
    }

    /// A mipmapped image keeps one plane descriptor per level after its texels.
    pub fn planeTableOffset(width: u32, height: u32, levels: u8) usize {
        const last = level(width, height, levels - 1);
        return last.offset + @as(usize, last.row_stride) * last.height;
    }

    fn packRows(self: *Resource, shadow: []const u8) void {
        var packed_offset: usize = 0;
        for (0..self.mip_levels) |i| {
            const mip = level(self.width, self.height, @intCast(i));
            const packed_stride = @as(usize, mip.width) * 4;
            for (0..mip.height) |y| {
                @memcpy(self.bo.cpu[mip.offset + y * mip.row_stride ..][0..packed_stride], shadow[packed_offset + y * packed_stride ..][0..packed_stride]);
            }
            packed_offset += packed_stride * mip.height;
        }
    }

    fn unpackRows(self: *Resource, shadow: []u8) void {
        var packed_offset: usize = 0;
        for (0..self.mip_levels) |i| {
            const mip = level(self.width, self.height, @intCast(i));
            const packed_stride = @as(usize, mip.width) * 4;
            for (0..mip.height) |y| {
                @memcpy(shadow[packed_offset + y * packed_stride ..][0..packed_stride], self.bo.cpu[mip.offset + y * mip.row_stride ..][0..packed_stride]);
            }
            packed_offset += packed_stride * mip.height;
        }
    }
};

test "Mali mip chain packs each level at an aligned stride" {
    try std.testing.expectEqual(Resource.Level{ .offset = 0, .width = 20, .height = 12, .row_stride = 128 }, Resource.level(20, 12, 0));
    try std.testing.expectEqual(Resource.Level{ .offset = 1536, .width = 10, .height = 6, .row_stride = 64 }, Resource.level(20, 12, 1));
    try std.testing.expectEqual(Resource.Level{ .offset = 1920, .width = 5, .height = 3, .row_stride = 64 }, Resource.level(20, 12, 2));
    try std.testing.expectEqual(@as(usize, 2112), Resource.planeTableOffset(20, 12, 3));
}
