const std = @import("std");
const asahi = @import("asahi");
const hal = @import("../../hal.zig");
const Resource = @import("resource.zig").Resource;
const ShaderModule = @import("shader.zig").ShaderModule;
const dmabuf = @import("dmabuf.zig");
const sync = @import("sync.zig");

/// Map an asahi (asahi.zig) transport error onto the Prism-wide error set.
pub fn aserr(e: anyerror) hal.Error {
    return switch (e) {
        error.OpenFailed, error.NoDevice => error.InitializationFailed,
        error.OutOfMemory => error.OutOfMemory,
        // A failed ioctl / mmap / VM-bind / fence timeout is a lost device from
        // the HAL's point of view (the GPU did not honor the request).
        error.IoctlFailed, error.MapFailed, error.Timeout => error.DeviceLost,
        else => error.InitializationFailed,
    };
}

/// 16-KiB GPU page (Apple Silicon). Every VM_BIND addr + range must be aligned to
/// this or VM_BIND returns EINVAL (the P3 iter-1 lesson, see prism-asahi-driver).
const PAGE: u64 = asahi.PAGE; // 0x4000

/// Base GPU VA for HAL-allocated resources. Placed above the asahi render infrastructure:
/// clearColorTo allocates its fixed render-infra BOs at USC_EXEC_BASE(0x1_0000_0000)
/// + 1..18 * PAGE, i.e. below 0x1_0005_0000. Starting HAL resources at 0x2_0000_0000
/// ensures no resource VA collides with the render infra.
const RESOURCE_VA_BASE: u64 = 0x2_0000_0000;

/// HAL device backed by a real Apple Silicon (AGX) GPU via the kernel `asahi` DRM
/// driver (asahi.zig). Owns the render node, a GPU VM, and a submission
/// queue with usc_exec_base = USC_EXEC_BASE (so the clear render pass's USC-relative
/// addresses resolve). Resources are GEM BOs bound into the VM at bump-allocated
/// 16-KiB-aligned VAs. destroyResource releases each BO (freeBo: VM_BIND/UNBIND +
/// munmap + GEM_CLOSE) so a create/destroy cycle does not leak, and rolls back the
/// bump pointer when freeing the most-recent VA.
pub const Device = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dev: asahi.Device,
    info: asahi.GpuInfo,
    vm_id: u32,
    queue_id: u32,
    /// Bump GPU-VA allocator for resources. Monotonic, 16-KiB-page aligned, above
    /// the render-infra range so resource VAs never collide with it.
    next_va: u64 = RESOURCE_VA_BASE,
    /// Render pass buffers kept between passes. The asahi clear and compute helpers use the same fixed VAs, so release them first.
    scratch: @import("render.zig").Scratch = .{},
    /// Order of the render passes that were sent to the GPU.
    timeline: sync.Timeline = .{},
    /// Destroyed resources that a running pass can still use.
    pending_free: std.ArrayList(*Resource) = .empty,

    pub fn halDevice(self: *Device) hal.Device {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn create(gpa: std.mem.Allocator, io: std.Io) hal.Error!hal.Device {
        const self = gpa.create(Device) catch return error.OutOfMemory;
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.io = io;
        self.next_va = RESOURCE_VA_BASE;
        self.scratch = .{};
        self.timeline = .{};
        self.pending_free = .empty;

        self.dev = asahi.Device.open(io) catch |e| return aserr(e);
        errdefer self.dev.deinit();
        self.info = self.dev.getParams() catch |e| return aserr(e);
        self.vm_id = self.dev.vmCreate(self.info) catch |e| return aserr(e);
        errdefer self.dev.vmDestroy(self.vm_id);
        // The queue must be created with usc_exec_base = USC_EXEC_BASE so the
        // clear render pass's USC-relative shader offsets resolve on the GPU.
        self.queue_id = self.dev.queueCreate(
            self.vm_id,
            asahi.uapi.PRIORITY_MEDIUM,
            asahi.USC_EXEC_BASE,
        ) catch |e| return aserr(e);
        errdefer self.dev.queueDestroy(self.queue_id);
        var created: usize = 0;
        errdefer for (self.timeline.handles[0..created]) |handle| self.dev.syncobjDestroy(handle);
        while (created < sync.ring_len) : (created += 1) {
            self.timeline.handles[created] = self.dev.syncobjCreate(false) catch |e| return aserr(e);
        }

        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Wait for the pass that signals `handle`.
    pub fn waitSyncobj(self: *Device, handle: u32) hal.Error!void {
        self.dev.syncobjWait(&.{handle}, 1_000_000_000) catch |e| return aserr(e);
    }

    /// Wait until pass `seq` is complete. The CPU calls this before it touches memory that pass uses.
    pub fn waitSeq(self: *Device, seq: u64) hal.Error!void {
        try self.timeline.waitFor(self, seq);
        self.reap();
    }

    pub fn waitResource(self: *Device, r: *const Resource) hal.Error!void {
        try self.waitSeq(r.gpu_seq);
    }

    /// Wait until every pass is complete.
    pub fn drain(self: *Device) hal.Error!void {
        try self.timeline.drain(self);
        self.reap();
    }

    pub fn beginPass(self: *Device) hal.Error!sync.Timeline.Pass {
        const pass = try self.timeline.begin(self);
        self.reap();
        return pass;
    }

    /// Free the destroyed resources that no running pass uses any more.
    fn reap(self: *Device) void {
        var i: usize = 0;
        while (i < self.pending_free.items.len) {
            const r = self.pending_free.items[i];
            if (r.gpu_seq > self.timeline.done) {
                i += 1;
                continue;
            }
            _ = self.pending_free.swapRemove(i);
            self.freeResource(r);
        }
    }

    /// Formats the AGX render/texture path supports. RGBA8 / BGRA8 unorm are
    /// the proven 8-bit color formats (the clear render pass writes linear RGBA8).
    const supported_formats = [_]hal.Format{ .rgba8_unorm, .rgba8_srgb, .bgra8_unorm, .depth32_float };

    fn caps(ptr: *anyopaque) hal.DeviceCaps {
        const self: *Device = @ptrCast(@alignCast(ptr));
        return .{
            .device_name = self.info.name, // e.g. "Apple M1 Pro (G13S, T6000)"
            .formats = &supported_formats,
            .hdr = hal.DeviceCaps.deriveHdr(&supported_formats),
            // Native G13 graphics accepts the supported scalar SPIR-V subset.
            .spirv = self.info.gpu_generation == 13,
            // Compute modules continue to use raw AGX kernels.
            .compute = true,
            .graphics = self.info.gpu_generation == 13,
            // Present works via a CPU blit of the cleared framebuffer to the
            // platform surface (proven in the present test, like nvidia).
            .present = true,
            // AGX (G13/M1) supports up to 16384 for 2D textures.
            .max_texture_dim = 16384,
        };
    }

    /// Reserve the next 16-KiB-page-aligned GPU VA for `size` bytes. Monotonic +
    /// non-colliding: each call advances past the page-rounded size, so VAs are
    /// strictly increasing and never overlap, and all stay above the render-infra
    /// range (RESOURCE_VA_BASE). Both the VA and the size handed to VM_BIND are
    /// 16-KiB aligned (AGX VM_BIND requires it).
    fn reserveVa(self: *Device, size: u64) u64 {
        const va = std.mem.alignForward(u64, self.next_va, PAGE);
        self.next_va = va + std.mem.alignForward(u64, size, PAGE);
        return va;
    }

    /// The sampling copy of `r`, allocated on first use and freed with it.
    pub fn sampleBo(self: *Device, r: *Resource, size: usize) hal.Error!asahi.Bo {
        if (r.sample_bo) |bo| return bo;
        const alloc = std.mem.alignForward(u64, size, PAGE);
        const va = self.reserveVa(alloc);
        errdefer self.next_va = va;
        r.sample_bo = self.dev.allocBo(self.vm_id, alloc, va) catch |e| return aserr(e);
        return r.sample_bo.?;
    }

    fn validateResourceDesc(desc: hal.ResourceDesc) hal.Error!void {
        switch (desc) {
            .buffer => |b| {
                if (b.size == 0 or b.size > std.math.maxInt(u64) - PAGE) return error.InvalidArgument;
            },
            .image => |i| {
                if (i.width == 0 or i.height == 0 or i.width > 16384 or i.height > 16384)
                    return error.InvalidArgument;
                switch (i.format) {
                    .rgba8_unorm, .bgra8_unorm, .depth32_float => {},
                    // Sampled only: the PBE descriptor does not encode sRGB on write.
                    .rgba8_srgb => if (i.usage.render_target) return error.Unsupported,
                    else => return error.Unsupported,
                }
                if (i.samples != 1 or i.mip_levels == 0 or i.mip_levels > 1 + std.math.log2_int(u32, @max(i.width, i.height)) or i.cube or i.depth != 1 or i.array)
                    return error.Unsupported;
            },
        }
    }

    fn createResource(ptr: *anyopaque, desc: hal.ResourceDesc) hal.Error!*hal.Resource {
        const self: *Device = @ptrCast(@alignCast(ptr));
        try validateResourceDesc(desc);
        const size: u64 = switch (desc) {
            .buffer => |b| b.size,
            // A linear RGBA8 image is width*4 per row (the clear/PBE path is
            // linear, no tiling) * height.
            .image => |i| blk: {
                var bytes: u64 = 0;
                var w = i.width;
                var h = i.height;
                for (0..i.mip_levels) |_| {
                    bytes += @as(u64, w) * h * i.format.bytesPerPixel();
                    w = @max(1, w / 2);
                    h = @max(1, h / 2);
                }
                break :blk bytes;
            },
        };
        if (size == 0) return error.InvalidArgument;
        // VM_BIND wants a 16-KiB-aligned range. Round the BO up to a page.
        const alloc: u64 = std.mem.alignForward(u64, size, switch (desc) {
            .buffer => PAGE,
            .image => dmabuf.export_alignment,
        });
        const va = self.reserveVa(alloc);
        errdefer self.next_va = va;
        const bo = self.dev.allocBo(self.vm_id, alloc, va) catch |e| return aserr(e);
        errdefer self.dev.freeBo(self.vm_id, bo);

        const r = self.gpa.create(Resource) catch return error.OutOfMemory;
        r.* = switch (desc) {
            .buffer => .{ .kind = .buffer, .bo = bo, .desc = desc, .byte_size = @intCast(size) },
            .image => |i| .{ .kind = .image, .bo = bo, .desc = desc, .byte_size = @intCast(size), .width = i.width, .height = i.height, .format = i.format },
        };
        return @ptrCast(r);
    }

    fn destroyResource(ptr: *anyopaque, resource: *hal.Resource) void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const r: *Resource = @ptrCast(@alignCast(resource));
        if (self.scratch.depth_owner == r) self.scratch.depth_owner = null;
        // A pass that is still running can use the resource, so free it after that pass.
        if (r.gpu_seq > self.timeline.done) {
            self.pending_free.append(self.gpa, r) catch {
                self.waitSeq(r.gpu_seq) catch {};
                self.freeResource(r);
            };
            return;
        }
        self.freeResource(r);
    }

    /// Release the GEM BO + its VM binding (VM_BIND/UNBIND the VA range, munmap
    /// the CPU mapping, GEM_CLOSE the handle) so a create/destroy cycle does not
    /// leak the BO until the fd closes.
    fn freeResource(self: *Device, r: *Resource) void {
        if (r.dma_fd) |fd| _ = std.os.linux.close(fd);
        if (r.export_bo) |bo| self.dev.freeBo(self.vm_id, bo);
        if (r.sample_bo) |bo| self.dev.freeBo(self.vm_id, bo);
        self.dev.freeBo(self.vm_id, r.bo);
        // If this was the most-recently-bumped resource, roll the bump pointer back
        // so its VA is reclaimed (the common create-clear-present-destroy-resize
        // loop frees the resource it just made). Out-of-order frees leave the VA
        // stranded, which is harmless since the VA space is huge.
        const alloc: u64 = std.mem.alignForward(u64, r.bo.size, PAGE);
        if (self.next_va == r.bo.gpu_va + alloc) self.next_va = r.bo.gpu_va;
        self.gpa.destroy(r);
    }

    fn mapResource(ptr: *anyopaque, resource: *hal.Resource) hal.Error![]u8 {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const r: *Resource = @ptrCast(@alignCast(resource));
        try self.waitResource(r);
        try self.scratch.flushDepth(self, r);
        asahi.cleanInvalidateToPoC(r.bo.cpu);
        r.cache.mapped();
        // allocBo already CPU-mapped the BO (held for the resource's life, like
        // the nvidia driver). Expose the logical size.
        const want = r.byte_size;
        return r.bo.cpu[0..@min(want, r.bo.cpu.len)];
    }

    fn unmapResource(ptr: *anyopaque, resource: *hal.Resource) void {
        // The CPU mapping is held for the life of the resource.
        _ = ptr;
        const r: *Resource = @ptrCast(@alignCast(resource));
        r.cache.unmapped();
    }

    /// Export an image as a linear dma-buf. Rows are written linear, so a
    /// row pitch that already meets the importer alignment shares the render
    /// BO. Other widths are repacked into a cached export BO on each call.
    pub fn exportResource(ptr: *anyopaque, resource: *hal.Resource) hal.Error!hal.DmaBufDesc {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const r: *Resource = @ptrCast(@alignCast(resource));
        if (r.kind != .image) return error.Unsupported;
        try self.waitResource(r);
        const format = try dmabuf.fourcc(r.format);
        const bpp = r.format.bytesPerPixel();
        const tight = r.width * bpp;
        const pitch = dmabuf.alignedPitch(r.width, bpp);

        if (r.cache.beforeGpu()) asahi.cleanToPoC(r.bo.cpu);
        var source = r.bo;
        if (pitch != tight) {
            if (r.cache.beforeCpuRead()) asahi.cleanInvalidateToPoC(r.bo.cpu);
            if (r.export_bo == null) {
                const size = dmabuf.exportSize(pitch, r.height);
                const va = self.reserveVa(size);
                errdefer self.next_va = va;
                r.export_bo = self.dev.allocBo(self.vm_id, size, va) catch |e| return aserr(e);
            }
            const export_bo = r.export_bo.?;
            dmabuf.copyRows(export_bo.cpu, pitch, r.bo.cpu, tight, tight, r.height);
            asahi.cleanToPoC(export_bo.cpu);
            source = export_bo;
        }
        if (r.dma_fd == null) r.dma_fd = dmabuf.handleToFd(self.dev.fd, source.handle) catch return error.DeviceLost;
        return .{
            .fd = r.dma_fd.?,
            .width = r.width,
            .height = r.height,
            .format = format,
            .stride = pitch,
            .offset = 0,
            .modifier = 0,
        };
    }

    fn createContext(ptr: *anyopaque) hal.Error!hal.Context {
        const self: *Device = @ptrCast(@alignCast(ptr));
        return @import("context.zig").Context.create(self);
    }

    // Compute: createShaderModule(.compute) wraps hand-assembled AGX kernel bytes.
    // dispatchCompute runs the proven asahi compute path on the real GPU.
    fn createShaderModule(ptr: *anyopaque, desc: hal.ShaderModuleDesc) hal.Error!*hal.ShaderModule {
        const self: *Device = @ptrCast(@alignCast(ptr));
        // Graphics retains SPIR-V for pipeline compilation; compute retains AGX ISA.
        const m = try ShaderModule.create(self.gpa, desc);
        return @ptrCast(m);
    }
    fn destroyShaderModule(ptr: *anyopaque, module: *hal.ShaderModule) void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const m: *ShaderModule = @ptrCast(@alignCast(module));
        m.destroy(self.gpa);
    }

    /// Max storage buffers a single dispatch can bind. Each buffer occupies one
    /// uniform pair u(2i)_u(2i+1) (4 halves), so 8 buffers = 32 uniform halves,
    /// well within the launch's uniform-register budget and the proven path.
    const MAX_COMPUTE_BUFFERS = 8;

    /// One-shot GPU compute dispatch through the HAL. Casts the shader to the
    /// apple ShaderModule (the AGX kernel bytes) and collects each caller-owned
    /// storage buffer's bo.gpu_va in binding order (d.buffers[i].bo.gpu_va ->
    /// uniform pair u(2i)_u(2i+1)), then calls asahi.runCompute with the kernel
    /// bytes, those VAs, and the threadgroup grid. runCompute allocates + frees
    /// only the launch infra (shader/USC/CDM/uniform-data BOs) and never
    /// re-allocates the caller's storage BOs (the P5b lesson), freeing the infra
    /// after the fence (the P5d lesson) so this is repeatable.
    fn dispatchCompute(ptr: *anyopaque, d: hal.ComputeDispatch) hal.Error!void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const m: *ShaderModule = @ptrCast(@alignCast(d.shader));
        if (d.buffers.len == 0 or d.buffers.len > MAX_COMPUTE_BUFFERS) return error.InvalidArgument;
        // Collect the caller-owned storage VAs in binding order. buffers[i]'s
        // 64-bit GPU VA becomes the uniform pair u(2i)_u(2i+1).
        var vas: [MAX_COMPUTE_BUFFERS]u64 = undefined;
        for (d.buffers, 0..) |res, i| {
            const r: *Resource = @ptrCast(@alignCast(res));
            vas[i] = r.bo.gpu_va;
        }
        // CPU->GPU cache flush (P5e stale-input fix). The caller fills its
        // input/storage BOs via mapResource, but those writes can sit dirty in
        // the CPU data cache and never reach the point of coherency where the GPU
        // loads them, so the GPU reads a stale recycled-DRAM value (addbuf
        // loaded 0x3F800000 instead of the CPU's 0x00010000). Clean each storage
        // BO to PoC before the dispatch so the GPU reads fresh input. runCompute
        // already does the same on its own infra BOs (UNIFORM_DATA etc.) but
        // never touches the caller's storage BOs, so we do it here.
        for (d.buffers) |res| {
            const r: *Resource = @ptrCast(@alignCast(res));
            asahi.cleanToPoC(r.bo.cpu);
        }
        self.scratch.release(self);
        asahi.runCompute(
            &self.dev,
            self.vm_id,
            self.queue_id,
            m.code,
            vas[0..d.buffers.len],
            d.groups,
        ) catch |e| return aserr(e);
        // runCompute fences (the GPU is done) before returning. Clean+invalidate
        // each storage BO to PoC after it so the CPU reads the GPU's fresh output
        // without a stale cache line. The pre-flush is what inputs need. The
        // post-invalidate is safe for every buffer (outputs especially).
        for (d.buffers) |res| {
            const r: *Resource = @ptrCast(@alignCast(res));
            asahi.cleanInvalidateToPoC(r.bo.cpu);
            r.cache.afterGpuWrite();
        }
    }

    fn createPipeline(ptr: *anyopaque, desc: hal.PipelineDesc) hal.Error!*hal.Pipeline {
        const self: *Device = @ptrCast(@alignCast(ptr));
        if (self.info.gpu_generation != 13) return error.Unsupported;
        return @ptrCast(try @import("pipeline.zig").Pipeline.create(self.gpa, desc));
    }
    fn destroyPipeline(ptr: *anyopaque, pipeline: *hal.Pipeline) void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        self.gpa.destroy(@as(*@import("pipeline.zig").Pipeline, @ptrCast(@alignCast(pipeline))));
    }

    fn createSurface(ptr: *anyopaque, platform_surface: *anyopaque) hal.Error!*hal.Surface {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const s = self.gpa.create(@import("surface.zig").Surface) catch return error.OutOfMemory;
        s.* = .{ .platform = @ptrCast(@alignCast(platform_surface)) };
        return @ptrCast(s);
    }
    fn destroySurface(ptr: *anyopaque, surface: *hal.Surface) void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        self.gpa.destroy(@as(*@import("surface.zig").Surface, @ptrCast(@alignCast(surface))));
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        const gpa = self.gpa;
        self.scratch.release(self);
        for (self.pending_free.items) |r| self.freeResource(r);
        self.pending_free.deinit(gpa);
        for (self.timeline.handles) |handle| self.dev.syncobjDestroy(handle);
        self.dev.queueDestroy(self.queue_id);
        self.dev.vmDestroy(self.vm_id);
        self.dev.deinit();
        gpa.destroy(self);
    }

    fn waitIdle(ptr: *anyopaque) hal.Error!void {
        const self: *Device = @ptrCast(@alignCast(ptr));
        try self.drain();
    }

    const vtable = hal.Device.VTable{
        .caps = &caps,
        .createContext = &createContext,
        .createResource = &createResource,
        .destroyResource = &destroyResource,
        .mapResource = &mapResource,
        .unmapResource = &unmapResource,
        .exportResource = &exportResource,
        .waitIdle = &waitIdle,
        .createShaderModule = &createShaderModule,
        .destroyShaderModule = &destroyShaderModule,
        .dispatchCompute = &dispatchCompute,
        .createPipeline = &createPipeline,
        .destroyPipeline = &destroyPipeline,
        .createSurface = &createSurface,
        .destroySurface = &destroySurface,
        .deinit = &deinit,
    };
};

// Pull the context + surface + shader tests into the driver's test set.
test {
    _ = @import("context.zig");
    _ = @import("render.zig");
    _ = @import("shader.zig");
    _ = @import("dmabuf.zig");
    _ = @import("sync.zig");
    _ = @import("pipeline.zig");
    _ = @import("e2e_test.zig");
}

test "apple Device vtable is complete (every method bound, no null)" {
    const vt = Device.vtable;
    // Required methods are non-optional `*const fn` pointers, so the type itself
    // guarantees no method is null. Assert each required one points at a real address
    // and that the count matches the HAL contract so a missing binding would not compile.
    // Four optional methods (`?*const fn`, default null) the apple driver does not provide
    // are skipped by the loop:
    // readbackPresent (present fast-path, apple falls back to mapResource),
    // captureTransformFeedback (transform-feedback capture, software-only path),
    // finalizeDepthTexture (tiled render-depth to sampled ZF32 bridge, nvidia-only),
    // flushMappedImage (re-swizzle a mapped scratch back to a tiled surface, nvidia-only).
    const info = @typeInfo(hal.Device.VTable).@"struct";
    try std.testing.expectEqual(@as(usize, 21), info.field_names.len);
    inline for (info.field_names, info.field_types) |name, F| {
        const is_optional = switch (@typeInfo(F)) {
            .optional => true,
            else => false,
        };
        if (is_optional) continue;
        const fn_ptr = @field(vt, name);
        try std.testing.expect(@intFromPtr(fn_ptr) != 0);
    }
}

test "apple bump-VA allocator: 16-KiB-aligned, monotonic, non-colliding, above render infra" {
    // Build a Device shell WITHOUT a GPU (no open) just to exercise reserveVa.
    var d: Device = undefined;
    d.next_va = RESOURCE_VA_BASE;

    const infra_top = asahi.USC_EXEC_BASE + 18 * PAGE; // highest render-infra VA
    var prev_end: u64 = RESOURCE_VA_BASE;
    const sizes = [_]u64{ 1, 256, PAGE, PAGE + 1, 3 * PAGE, 100 };
    for (sizes) |s| {
        const va = d.reserveVa(s);
        // 16-KiB aligned.
        try std.testing.expectEqual(@as(u64, 0), va % PAGE);
        // monotonic + non-overlapping with the previous reservation.
        try std.testing.expect(va >= prev_end);
        // above the render-infra range (never collides with USC_EXEC_BASE + N*PAGE).
        try std.testing.expect(va > infra_top);
        prev_end = va + std.mem.alignForward(u64, s, PAGE);
    }
    // strictly increasing across the whole sequence.
    try std.testing.expect(d.next_va > RESOURCE_VA_BASE);
}

test "apple resource descriptors reject unsupported layouts before allocation" {
    try std.testing.expectError(error.InvalidArgument, Device.validateResourceDesc(.{ .buffer = .{ .size = 0 } }));
    try std.testing.expectError(error.InvalidArgument, Device.validateResourceDesc(.{ .image = .{ .width = 0, .height = 64, .format = .rgba8_unorm } }));
    try Device.validateResourceDesc(.{ .image = .{ .width = 64, .height = 64, .format = .depth32_float } });
    try std.testing.expectError(error.Unsupported, Device.validateResourceDesc(.{ .image = .{ .width = 64, .height = 64, .format = .rgba8_unorm, .samples = 4 } }));
    try Device.validateResourceDesc(.{ .image = .{ .width = 64, .height = 64, .format = .rgba8_unorm, .mip_levels = 2 } });
    try Device.validateResourceDesc(.{ .image = .{ .width = 64, .height = 64, .format = .rgba8_srgb, .mip_levels = 7, .usage = .{ .sampled = true } } });
    try std.testing.expectError(error.Unsupported, Device.validateResourceDesc(.{ .image = .{ .width = 64, .height = 64, .format = .rgba8_srgb, .usage = .{ .render_target = true } } }));
}

test "apple GPU triangle probe from the extracted library" {
    const driver = @import("../apple.zig").driver;
    if (!driver.isAvailable(std.testing.io)) return error.SkipZigTest;
    const dev = try Device.create(std.testing.allocator, std.testing.io);
    defer dev.deinit();
    if (!dev.caps().graphics) return error.SkipZigTest;
    const self: *Device = @ptrCast(@alignCast(dev.ptr));
    const pixel = try asahi.runTriangle(&self.dev, self.vm_id, self.queue_id);
    try std.testing.expectEqual(asahi.kTriColor, pixel);
}

test "apple destroyResource rolls back the bump pointer for the most-recent VA" {
    // The destroyResource bump-rollback (reclaim the VA of the just-freed
    // most-recent resource) without a GPU: reserve a VA, then apply the same
    // rollback condition destroyResource uses and confirm next_va is restored, so
    // a create/destroy/create cycle reuses the same VA instead of leaking VA space.
    var d: Device = undefined;
    d.next_va = RESOURCE_VA_BASE;

    const size: u64 = 3 * PAGE + 1;
    const alloc: u64 = std.mem.alignForward(u64, size, PAGE);
    const before = d.next_va;
    const va = d.reserveVa(alloc);
    try std.testing.expect(d.next_va > before);

    // Roll back as destroyResource does for the most-recently-bumped VA.
    if (d.next_va == va + alloc) d.next_va = va;
    try std.testing.expectEqual(before, d.next_va);

    // A subsequent reserve reuses the same VA (no leak).
    try std.testing.expectEqual(va, d.reserveVa(alloc));
}
