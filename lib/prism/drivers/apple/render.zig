//! HAL render passes using asahi.zig's G13 command and state encoders.
const std = @import("std");
const asahi = @import("asahi");
const r = asahi.render;
const hal = @import("../../hal.zig");
const Device = @import("device.zig").Device;
const aserr = @import("device.zig").aserr;
const Resource = @import("resource.zig").Resource;
const Pipeline = @import("pipeline.zig").Pipeline;
const PAGE = asahi.PAGE;
const Program = @import("graphics.zig").Program;
const sync = @import("sync.zig");

pub const Draw = struct {
    pipeline: *Pipeline,
    vertex: ?*Resource,
    count: u32,
    first: u32,
    instances: u32 = 1,
    uniforms: [8]?*Resource = @splat(null),
    textures: [8]?hal.TextureBinding = @splat(null),
};

/// Most draws recorded in one render pass. Per-draw scratch buffers scale with the draw count.
pub const max_draws = 256;

/// Scratch buffers that hold one record per draw, and the bytes each record needs.
const per_draw_slots = [_]usize{ 3, 4, 7, 8, 10, 16, 18 };
const per_draw_bytes = [_]usize{ 64, 64, 128, 256, 256, 128, 256 };
const slot_stride: u64 = 0x10_0000;

comptime {
    for (per_draw_bytes) |bytes| std.debug.assert(bytes * (max_draws + 1) + 8 <= slot_stride);
}

/// Size in bytes of scratch buffer `index` for a pass of `draw_count` draws.
fn scratchSize(index: usize, draw_count: usize, vertex_bytes: usize, fragment_bytes: usize) usize {
    const bytes = switch (index) {
        0 => vertex_bytes,
        1 => fragment_bytes,
        else => for (per_draw_slots, per_draw_bytes) |slot, each| {
            if (slot == index) break (draw_count + 1) * each + 8;
        } else PAGE,
    };
    return @max(PAGE, std.mem.alignForward(usize, bytes, PAGE));
}

/// Address space of one scratch set. The depth buffer starts after the last set.
const set_stride: u64 = 0x0400_0000;
const depth_offset: u64 = 0x1000_0000;

comptime {
    std.debug.assert((sync.ring_len - 1) * set_stride + 0x0300_0000 + per_draw_slots.len * slot_stride <= depth_offset);
}

/// GPU address of scratch buffer `index` in `set`. Per-draw buffers each get a
/// slot that holds the largest pass.
fn scratchVa(set: usize, index: usize) u64 {
    const base = asahi.USC_EXEC_BASE + set * set_stride;
    if (index == 0) return base + 0x0100_0000;
    if (index == 1) return base + 0x0200_0000;
    for (per_draw_slots, 0..) |slot, n| {
        if (slot == index) return base + 0x0300_0000 + n * slot_stride;
    }
    return base + (index + 1) * PAGE;
}

/// Write the 64-bit address that two long immediate moves at `offset` load.
fn patchAddress(code: []u8, offset: usize, va: u64) void {
    std.mem.writeInt(u32, code[offset + 2 ..][0..4], @truncate(va), .little);
    std.mem.writeInt(u32, code[offset + 10 ..][0..4], @truncate(va >> 32), .little);
}

fn patchProgram(code: []u8, program: *const Program, bases: []const u64) hal.Error!void {
    for (program.uniform_patches[0..program.uniform_patch_count]) |patch| {
        if (patch.binding >= bases.len or bases[patch.binding] == 0) return error.InvalidArgument;
        patchAddress(code, patch.offset, bases[patch.binding]);
    }
}

pub const Depth = struct { resource: *Resource, clear: ?f32 };

/// OPTIONAL: keep the tiled depth between passes and write it back to the linear
/// image only when the CPU asks for that image. Set to false to write back after every pass.
const lazy_depth_readback = true;

fn depthOffset(x: usize, y: usize, width: usize) usize {
    var morton: usize = 0;
    for (0..6) |i| {
        const shift: u6 = @intCast(i);
        morton |= ((x >> shift) & 1) << @intCast(2 * i);
        morton |= ((y >> shift) & 1) << @intCast(2 * i + 1);
    }
    return (((y / 64) * (width / 64) + x / 64) * 4096 + morton) * 4;
}

const morton_table: [64 * 64]u16 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [64 * 64]u16 = undefined;
    for (0..64) |y| for (0..64) |x| {
        table[y * 64 + x] = @intCast(depthOffset(x, y, 64) / 4);
    };
    break :blk table;
};

/// Copy a linear depth image into the tiled layout of the depth buffer.
fn depthToTiled(tiled: []u8, linear: []const u8, width: usize, height: usize, tiled_width: usize) void {
    for (0..height) |y| {
        const row = morton_table[(y & 63) * 64 ..][0..64];
        const tile_row = (y >> 6) * (tiled_width / 64);
        for (0..width) |x| {
            const to = ((tile_row + (x >> 6)) * 4096 + row[x & 63]) * 4;
            const from = (y * width + x) * 4;
            @memcpy(tiled[to..][0..4], linear[from..][0..4]);
        }
    }
}

/// Inverse of depthToTiled.
fn depthFromTiled(linear: []u8, tiled: []const u8, width: usize, height: usize, tiled_width: usize) void {
    for (0..height) |y| {
        const row = morton_table[(y & 63) * 64 ..][0..64];
        const tile_row = (y >> 6) * (tiled_width / 64);
        for (0..width) |x| {
            const from = ((tile_row + (x >> 6)) * 4096 + row[x & 63]) * 4;
            const to = (y * width + x) * 4;
            @memcpy(linear[to..][0..4], tiled[from..][0..4]);
        }
    }
}

/// Render infrastructure buffers kept between passes. Each pass that can run at the
/// same time uses its own set, so a pass can fill its buffers while earlier passes run.
pub const Scratch = struct {
    sets: [sync.ring_len][19]?asahi.Bo = @splat(@splat(null)),
    depth: ?asahi.Bo = null,
    /// Newest pass that used `depth`.
    depth_seq: u64 = 0,
    /// Image whose newest depth is in `depth` while its own linear copy is stale.
    depth_owner: ?*Resource = null,

    pub fn release(self: *Scratch, dev: *Device) void {
        dev.drain() catch {};
        for (&self.sets) |*set| for (set) |*slot| if (slot.*) |bo| {
            dev.dev.freeBo(dev.vm_id, bo);
            slot.* = null;
        };
        self.flushDepth(dev, null) catch {};
        if (self.depth) |bo| dev.dev.freeBo(dev.vm_id, bo);
        self.depth = null;
    }

    /// Write the tiled depth back to the linear copy of its owner. With `only` set,
    /// this runs when that image owns the depth.
    pub fn flushDepth(self: *Scratch, dev: *Device, only: ?*Resource) hal.Error!void {
        const owner = self.depth_owner orelse return;
        if (only != null and only.? != owner) return;
        const bo = self.depth orelse return;
        try dev.waitSeq(self.depth_seq);
        asahi.cleanInvalidateToPoC(bo.cpu);
        depthFromTiled(owner.bo.cpu, bo.cpu, owner.width, owner.height, std.mem.alignForward(u32, owner.width, 64));
        asahi.cleanToPoC(owner.bo.cpu);
        self.depth_owner = null;
    }

    fn acquire(self: *Scratch, dev: *Device, set: usize, index: usize, size: usize, va: u64) hal.Error!asahi.Bo {
        if (self.sets[set][index]) |bo| {
            if (bo.size >= size) {
                var view = bo;
                view.cpu = bo.cpu[0..size];
                @memset(view.cpu, 0);
                return view;
            }
            dev.dev.freeBo(dev.vm_id, bo);
            self.sets[set][index] = null;
        }
        const bo = dev.dev.allocBo(dev.vm_id, size, va) catch |e| return aserr(e);
        self.sets[set][index] = bo;
        @memset(bo.cpu, 0);
        return bo;
    }

    fn acquireDepth(self: *Scratch, dev: *Device, size: usize) hal.Error!asahi.Bo {
        if (self.depth) |bo| {
            if (bo.size == size) return bo;
            try self.flushDepth(dev, null);
            try dev.waitSeq(self.depth_seq);
            dev.dev.freeBo(dev.vm_id, bo);
            self.depth = null;
        }
        const bo = dev.dev.allocBo(dev.vm_id, size, asahi.USC_EXEC_BASE + depth_offset) catch |e| return aserr(e);
        self.depth = bo;
        return bo;
    }
};

fn put(buf: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], value, .little);
}
fn get(buf: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, buf[offset..][0..4], .little);
}

fn put64(buf: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, buf[offset..][0..8], value, .little);
}

fn wrap(mode: hal.AddressMode) u64 {
    return switch (mode) {
        .clamp_to_edge => 0,
        .repeat => 1,
        .mirrored_repeat => 2,
    };
}

fn textureDescriptor(out: []u8, binding: hal.TextureBinding, image: *Resource, va: u64, stride: u32) void {
    var channels: u64 = 0;
    for (binding.swizzle, 0..) |swizzle, i| {
        var channel: u64 = switch (swizzle) {
            .r => 0,
            .g => 1,
            .b => 2,
            .a => 3,
            .one => 4,
            .zero => 5,
        };
        if (image.format == .bgra8_unorm and channel < 3 and channel != 1) channel = 2 - channel;
        channels |= channel << @intCast(16 + i * 3);
    }
    const mipmaps = image.desc.image.mip_levels > 1;
    const first = @min(binding.base_level, image.desc.image.mip_levels - 1);
    const last = @min(binding.max_level, image.desc.image.mip_levels - 1);
    put64(out, 0, 2 | (if (mipmaps) @as(u64, 2 << 4) else 0) | (0x28 << 6) | channels | (@as(u64, image.width - 1) << 28) | (@as(u64, image.height - 1) << 42) | (@as(u64, first) << 56) | (@as(u64, last) << 60));
    const decode_srgb: u64 = @intFromBool(image.format == .rgba8_srgb);
    put64(out, 8, ((va >> 4) << 2) | (decode_srgb << 44) | (if (mipmaps) @as(u64, 1 << 38) else @as(u64, (stride - 16) / 16) << 46));
    put64(out, 16, 0);
}

fn samplerDescriptor(out: []u8, binding: hal.TextureBinding) void {
    const min_lod: u64 = @intFromFloat(std.math.clamp(binding.min_lod * 64, 0, 896));
    const max_lod: u64 = @intFromFloat(std.math.clamp(binding.max_lod * 64, 0, 896));
    const mip: u64 = switch (binding.mip_filter) {
        .none => 0,
        .nearest => 1,
        .linear => 2,
    };
    const anisotropy: u64 = std.math.log2_int(u32, @intFromFloat(std.math.clamp(binding.max_anisotropy, 1, 16)));
    put64(out, 0, min_lod | (max_lod << 10) | (anisotropy << 20) | (mip << 27) | (@as(u64, @intFromBool(binding.filter == .linear)) << 23) |
        (@as(u64, @intFromBool(binding.min_filter == .linear)) << 25) |
        (wrap(binding.address_u) << 29) | (wrap(binding.address_v) << 32));
}

/// Return the address of the tiled or row-padded copy of `image`. The copy is
/// built again only after the image changes.
fn sampleCopy(dev: *Device, image: *Resource, stride: u32) hal.Error!u64 {
    const texture = @import("texture.zig");
    const levels = image.desc.image.mip_levels;
    const layout = texture.layout(image.width, image.height, levels);
    const copy = try dev.sampleBo(image, if (levels > 1) layout.size else @as(usize, stride) * image.height);
    if (!image.cache.takeStaleCopy()) return copy.gpu_va;
    try dev.waitResource(image);
    if (image.cache.beforeCpuRead()) asahi.cleanInvalidateToPoC(image.bo.cpu);
    if (levels > 1) {
        texture.upload(copy.cpu, image.bo.cpu, layout);
    } else {
        const row = @as(usize, image.width) * 4;
        for (0..image.height) |y| @memcpy(copy.cpu[y * stride ..][0..row], image.bo.cpu[y * row ..][0..row]);
    }
    asahi.cleanToPoC(copy.cpu);
    return copy.gpu_va;
}

pub fn validate(target: *Resource, draws: []const Draw) hal.Error!void {
    if (target.kind != .image) return error.InvalidArgument;
    if (target.format == .rgba8_srgb) return error.Unsupported;
    if (draws.len > max_draws) return error.Unsupported;
    var vs_bytes: usize = 0;
    var fs_bytes: usize = 0;
    for (draws) |draw| {
        for ([_]*const @import("graphics.zig").Program{ &draw.pipeline.vertex, &draw.pipeline.fragment }) |program| {
            for (program.uniform_patches[0..program.uniform_patch_count]) |patch| {
                const buffer = draw.uniforms[patch.binding] orelse return error.InvalidArgument;
                if (buffer.kind != .buffer or @as(u64, patch.byte_offset) + 4 > buffer.desc.buffer.size) return error.InvalidArgument;
            }
            for (0..8) |unit| if (program.texture_mask & (@as(u8, 1) << @intCast(unit)) != 0) {
                const binding = draw.textures[unit] orelse return error.InvalidArgument;
                const image: *Resource = @ptrCast(@alignCast(binding.image));
                if (image.kind != .image) return error.Unsupported;
                switch (image.format) {
                    .rgba8_unorm, .rgba8_srgb, .bgra8_unorm => {},
                    else => return error.Unsupported,
                }
            };
        }
        if (draw.pipeline.color_format != target.format) return error.InvalidArgument;
        if (draw.count % 3 != 0) return error.Unsupported;
        const end = (@as(u64, draw.first) + draw.count) * draw.pipeline.stride;
        if (draw.vertex) |vertex| {
            if (vertex.kind != .buffer or end > vertex.desc.buffer.size) return error.InvalidArgument;
        } else if (draw.pipeline.stride != 0) return error.InvalidArgument;
        vs_bytes = std.mem.alignForward(usize, vs_bytes, 64) + draw.pipeline.vertex.len;
        fs_bytes = std.mem.alignForward(usize, fs_bytes, 64) + draw.pipeline.fragment.len;
    }
    if (vs_bytes > max_draws * 16384 or fs_bytes > max_draws * 16384) return error.Unsupported;
}

fn bindings(out: []u8, vs: *const @import("graphics.zig").Program, fs: *const @import("graphics.zig").Program) u32 {
    if (fs.input_count == 0) return 0;
    // One coefficient for reciprocal W, followed by the linked user scalars.
    put(out, 0, (1 + vs.varying_count) | ((1 + fs.input_count) << 8));
    put(out, 4, 3 << 2); // W, linear interpolation, UVS base slot 0
    for (fs.inputs[0..fs.input_count], 0..) |slot, i| {
        const uvs = vs.outputs[slot].?;
        put(out, 8 + i * 4, (7 << 2) | ((uvs - 3) << 8) | (@as(u32, @intCast(i + 1)) << 16));
    }
    return fs.input_count + 1;
}

pub fn run(dev: *Device, target: *Resource, clear: ?hal.Color, draws: []const Draw, depth: ?Depth) hal.Error!void {
    try validate(target, draws);
    if (depth) |d| {
        if (d.resource.width != target.width or d.resource.height != target.height) return error.InvalidArgument;
    }

    try runPass(dev, target, clear, draws, depth);
}

/// Record pass `seq` on every resource the GPU reads or writes in it.
fn markUsed(seq: u64, target: *Resource, output: *Resource, draws: []const Draw) void {
    target.gpu_seq = seq;
    output.gpu_seq = seq;
    for (draws) |draw| {
        if (draw.vertex) |vertex| vertex.gpu_seq = seq;
        for (draw.uniforms) |uniform| if (uniform) |res| {
            res.gpu_seq = seq;
        };
        for (draw.textures) |texture| if (texture) |binding| {
            const image: *Resource = @ptrCast(@alignCast(binding.image));
            image.gpu_seq = seq;
        };
    }
}

fn runPass(dev: *Device, target: *Resource, clear: ?hal.Color, draws: []const Draw, depth: ?Depth) hal.Error!void {
    // Fixed render infrastructure lives below HAL resource VAs. A pass takes the
    // set that no running pass uses, so it can reuse these VA slots.
    const pass = try dev.beginPass();
    const set = pass.seq % sync.ring_len;
    var bos: [19]asahi.Bo = undefined;
    var vertex_bytes: usize = 0;
    var fragment_bytes: usize = 0;
    for (draws) |draw| {
        vertex_bytes = std.mem.alignForward(usize, vertex_bytes, 64) + draw.pipeline.vertex.len;
        fragment_bytes = std.mem.alignForward(usize, fragment_bytes, 64) + draw.pipeline.fragment.len;
    }
    errdefer dev.scratch.release(dev);
    for (&bos, 0..) |*bo, i| {
        const size = scratchSize(i, draws.len, vertex_bytes, fragment_bytes);
        bo.* = try dev.scratch.acquire(dev, set, i, size, scratchVa(set, i));
    }
    const vs_code = bos[0];
    const fs_code = bos[1];
    const eot_code = bos[2];
    const vs_usc = bos[3];
    const fs_usc = bos[4];
    const bg_usc = bos[5];
    const eot_usc = bos[6];
    const vdm = bos[7];
    const ppp = bos[8];
    const pbe = bos[9];
    const cf = bos[10];
    const bg_code = bos[11];
    const init_ppp = bos[12];
    const scissor = bos[13];
    const dbias = bos[14];
    const viewport = bos[15];
    const sampler = bos[16];
    const dummy_uniform = bos[17];
    const texture_descriptors = bos[18];
    const depth_width = std.mem.alignForward(u32, target.width, 64);
    const depth_height = std.mem.alignForward(u32, target.height, 64);
    const depth_bo = if (depth != null) try dev.scratch.acquireDepth(dev, @as(usize, depth_width) * depth_height * 4) else null;
    if (depth) |d| {
        const bo = depth_bo.?;
        if (dev.scratch.depth_owner != d.resource) {
            try dev.scratch.flushDepth(dev, null);
            if (d.clear == null) {
                try dev.waitSeq(dev.scratch.depth_seq);
                depthToTiled(bo.cpu, d.resource.bo.cpu, target.width, target.height, depth_width);
                asahi.cleanToPoC(bo.cpu);
            }
        }
    }

    const bg_texture = draws.len * 256;
    const stride = std.mem.alignForward(u32, target.width * 4, 16);
    const temporary = if (stride != target.width * 4)
        try dev.halDevice().createResource(.{ .buffer = .{ .size = @as(usize, stride) * target.height } })
    else
        null;
    defer if (temporary) |res| dev.halDevice().destroyResource(res);
    const output: *Resource = if (temporary) |res| @ptrCast(@alignCast(res)) else target;
    _ = r.buildEotShader(eot_code.cpu);
    if (clear) |color| {
        _ = r.buildBgClearShaderColor(bg_code.cpu, if (target.format == .bgra8_unorm) .{ color.b, color.g, color.r, color.a } else .{ color.r, color.g, color.b, color.a });
        _ = r.buildBgUsc(bg_usc.cpu, @intCast(bg_code.gpu_va - asahi.USC_EXEC_BASE), 8);
        if (temporary == null and target.cache.beforeGpu()) asahi.cleanToPoC(target.bo.cpu);
    } else {
        if (temporary != null) {
            const row = @as(usize, target.width) * 4;
            try dev.waitResource(target);
            if (target.cache.beforeCpuRead()) asahi.cleanInvalidateToPoC(target.bo.cpu);
            for (0..target.height) |y| @memcpy(output.bo.cpu[y * stride ..][0..row], target.bo.cpu[y * row ..][0..row]);
        }
        if (output.cache.beforeGpu()) asahi.cleanToPoC(output.bo.cpu);
        const program = @import("graphics.zig").Program.backgroundLoad();
        @memcpy(bg_code.cpu[0..program.len], program.bytes[0..program.len]);
        var physical = target.*;
        physical.format = .rgba8_unorm;
        physical.desc.image.mip_levels = 1;
        textureDescriptor(texture_descriptors.cpu[bg_texture..], .{ .binding = 0, .image = @ptrCast(target) }, &physical, output.bo.gpu_va, stride);
        put64(bg_usc.cpu, 0, 0xdd | (1 << 20) | (((texture_descriptors.gpu_va + bg_texture) >> 3) << 27));
        put64(bg_usc.cpu, 8, 0x9d | (1 << 20) | ((sampler.gpu_va >> 3) << 27));
        _ = r.buildBgUsc(bg_usc.cpu[16..], @intCast(bg_code.gpu_va - asahi.USC_EXEC_BASE), program.registers);
    }
    _ = r.buildEotUsc(eot_usc.cpu, @intCast(eot_code.gpu_va - asahi.USC_EXEC_BASE), 2, pbe.gpu_va);
    _ = r.buildPbe(pbe.cpu, output.bo.gpu_va, stride, target.width, target.height);
    _ = r.buildTxfSampler(sampler.cpu);
    const init_len = r.buildInitPpp(init_ppp.cpu);
    _ = r.buildScissor(scissor.cpu, target.width, target.height);
    _ = r.buildDepthBias(dbias.cpu);
    const viewport_len = r.buildViewportScissorPpp(viewport.cpu, target.width, target.height);

    var vs_offset: usize = 0;
    var fs_offset: usize = 0;
    // A clear/zero-vertex pass still requires a valid barrier + terminate stream.
    put(vdm.cpu, 0, (1 << 29) | (1 << 3));
    var stream_len: usize = 4;
    for (draws, 0..) |draw, i| {
        if (draw.count == 0) continue;
        vs_offset = std.mem.alignForward(usize, vs_offset, 64);
        fs_offset = std.mem.alignForward(usize, fs_offset, 64);
        const vertex = &draw.pipeline.vertex;
        const fragment = &draw.pipeline.fragment;
        var bases: [8]u64 = @splat(0);
        for (draw.uniforms, 0..) |resource, binding| if (resource) |res| {
            bases[binding] = res.bo.gpu_va;
            if (res.cache.beforeGpu()) asahi.cleanToPoC(res.bo.cpu);
        };
        const vs_dst = vs_code.cpu[vs_offset..][0..vertex.len];
        @memcpy(vs_dst, vertex.bytes[0..vertex.len]);
        patchAddress(vs_dst, 0, if (draw.vertex) |v| v.bo.gpu_va else 0);
        try patchProgram(vs_dst, vertex, &bases);
        const fs_dst = fs_code.cpu[fs_offset..][0..fragment.len];
        @memcpy(fs_dst, fragment.bytes[0..fragment.len]);
        try patchProgram(fs_dst, fragment, &bases);
        const usc_offset = i * 64;
        const sampler_va = sampler.gpu_va + i * 128;
        _ = r.buildTxfSampler(sampler.cpu[i * 128 ..]);
        for (draw.textures, 0..) |binding, unit| if (binding) |b| {
            const image: *Resource = @ptrCast(@alignCast(b.image));
            const image_stride = std.mem.alignForward(u32, image.width * 4, 16);
            if (image.cache.beforeGpu()) asahi.cleanToPoC(image.bo.cpu);
            const in_place = image.desc.image.mip_levels == 1 and image_stride == image.width * 4;
            const image_va = if (in_place) image.bo.gpu_va else try sampleCopy(dev, image, image_stride);
            textureDescriptor(texture_descriptors.cpu[i * 256 + unit * 24 ..], b, image, image_va, image_stride);
            samplerDescriptor(sampler.cpu[i * 128 + (unit + 1) * 8 ..], b);
        };
        _ = r.buildVsUsc(vs_usc.cpu[usc_offset..], @intCast(vs_code.gpu_va + vs_offset - asahi.USC_EXEC_BASE), vertex.registers, sampler.gpu_va);
        const prefix: usize = if (fragment.texture_mask != 0) 8 else 0;
        if (prefix != 0) put64(fs_usc.cpu, usc_offset, 0xdd | (8 << 20) | (((texture_descriptors.gpu_va + i * 256) >> 3) << 27));
        _ = r.buildFsUsc(fs_usc.cpu[usc_offset + prefix ..], @intCast(fs_code.gpu_va + fs_offset - asahi.USC_EXEC_BASE), fragment.registers, sampler_va, dummy_uniform.gpu_va);
        if (prefix != 0) put(fs_usc.cpu, usc_offset + prefix, (get(fs_usc.cpu, usc_offset + prefix) & ~@as(u32, 127 << 20)) | (9 << 20));
        // buildFsUsc: sampler(8), uniform(8), shared(4), shader(6).
        // Set loads_varyings in the SHADER word when coefficients are used.
        if (fragment.input_count != 0) fs_usc.cpu[usc_offset + prefix + 21] |= 1;
        const ppp_offset = i * 256;
        const cf_offset = i * 256;
        const cf_count = bindings(cf.cpu[cf_offset..], vertex, fragment);
        const ppp_len = r.buildPpp(ppp.cpu[ppp_offset..], @intCast(fs_usc.gpu_va + usc_offset - asahi.USC_EXEC_BASE));
        const state = ppp.cpu[ppp_offset..][0..ppp_len];
        if (draw.pipeline.blend.enable or !std.mem.allEqual(bool, &draw.pipeline.blend.write_mask, true)) {
            put(state, 4, get(state, 4) | (1 << 29)); // translucent, reads destination tile color
            put(state, 8, get(state, 8) | (1 << 29));
        }
        const ds = draw.pipeline.depth;
        const compare: u32 = if (ds.test_enable and depth != null) switch (ds.compare_op) {
            .never => 0,
            .less => 1,
            .equal => 2,
            .less_or_equal => 3,
            .greater => 4,
            .not_equal => 5,
            .greater_or_equal => 6,
            .always => 7,
        } else 7;
        for ([_]usize{ 12, 16, 20, 24 }) |offset| {
            put(state, offset, (compare << 24) | (@as(u32, @intFromBool(!ds.test_enable or !ds.write_enable or depth == null)) << 21));
        }
        const cull = draw.pipeline.cull;
        put(state, 40, get(state, 40) |
            @as(u32, @intFromBool(cull.mode == .front)) |
            (@as(u32, @intFromBool(cull.mode == .back)) << 1) |
            (@as(u32, @intFromBool(cull.front_face == .counter_clockwise)) << 16));
        // buildPpp emits a fixed set of records; patch the variable linkage.
        put(state, 28, if (vertex.varying_count != 0) 1 << 16 else 0); // Output Select
        put(state, 32, vertex.varying_count); // Varying Counts 32: smooth
        put(state, 48, get(state, 48) | (cf_count << 16)); // FS Word 0
        if (prefix != 0) put(state, 48, (get(state, 48) & ~@as(u32, 7 << 9)) | (3 << 9));
        put(state, 56, if (cf_count != 0) @intCast(cf.gpu_va + cf_offset - asahi.USC_EXEC_BASE) else 0); // CF bindings, USC-relative
        put(state, ppp_len - 4, 4 + vertex.varying_count);
        var one: [128]u8 = @splat(0);
        const n = r.buildVdmStream(&one, @intCast(vs_usc.gpu_va + usc_offset - asahi.USC_EXEC_BASE), ppp.gpu_va + ppp_offset, @intCast(ppp_len / 4), init_ppp.gpu_va, @intCast(init_len / 4), viewport.gpu_va, @intCast(viewport_len / 4));
        put(&one, 24, (4 + vertex.varying_count) * 0x101); // VDM vertex outputs
        put(&one, n - 16, draw.count);
        put(&one, n - 12, draw.instances);
        put(&one, n - 8, draw.first);
        @memcpy(vdm.cpu[stream_len..][0 .. n - 8], one[4 .. n - 4]);
        stream_len += n - 8;
        vs_offset += vertex.len;
        fs_offset += fragment.len;
        if (draw.vertex) |v| if (v.cache.beforeGpu()) asahi.cleanToPoC(v.bo.cpu);
    }
    put(vdm.cpu, stream_len, 6 << 29);
    stream_len += 4;
    const bg = asahi.uapi.drm_asahi_bg_eot{ .usc = @as(u32, @intCast(bg_usc.gpu_va - asahi.USC_EXEC_BASE)) | 4, .rsrc_spec = (r.buildCounts(if (clear == null) 1 else 0, true) | (if (clear == null) @as(u32, 1 << 9) else 0)) };
    const eot = asahi.uapi.drm_asahi_bg_eot{ .usc = @as(u32, @intCast(eot_usc.gpu_va - asahi.USC_EXEC_BASE)) | 4, .rsrc_spec = r.buildCounts(1, false) };
    var command: [1024]u8 = @splat(0);
    const cmd_len = r.buildCmdbuf(&command, vdm.gpu_va, stream_len, output.bo.gpu_va, output.bo.size, bg, eot, scissor.gpu_va, dbias.gpu_va, target.width, target.height);
    if (depth) |d| {
        const offset = 2 * @sizeOf(asahi.uapi.drm_asahi_cmd_header) + @sizeOf(asahi.uapi.drm_asahi_attachment);
        const body: *align(1) asahi.uapi.drm_asahi_cmd_render = @ptrCast(&command[offset]);
        body.depth = .{ .base = depth_bo.?.gpu_va, .comp_base = 0, .stride = @intCast((depth_bo.?.size - PAGE) | 1), .comp_stride = 0 };
        // The backing uses paged GPU tiles, not a whole-image Morton swizzle.
        body.zls_ctrl = (1 << 19) | (if (d.clear == null) @as(u64, 1 << 15) else 0);
        body.isp_zls_pixels = (depth_width - 1) | ((depth_height - 1) << 15);
        body.isp_bgobjdepth = @bitCast(d.clear orelse @as(f32, 1));
    }
    for (bos) |bo| asahi.cleanToPoC(bo.cpu);
    // The pass starts after the one before it. The CPU does not wait here.
    const signals = [_]asahi.uapi.drm_asahi_sync{asahi.Device.binarySync(pass.out)};
    const earlier = [_]asahi.uapi.drm_asahi_sync{asahi.Device.binarySync(pass.after orelse 0)};
    dev.dev.submit(dev.queue_id, command[0..cmd_len], earlier[0..@intFromBool(pass.after != null)], &signals) catch |e| return aserr(e);
    dev.timeline.commit(pass);
    markUsed(pass.seq, target, output, draws);
    output.cache.afterGpuWrite();
    if (depth) |d| {
        dev.scratch.depth_owner = d.resource;
        dev.scratch.depth_seq = pass.seq;
        if (!lazy_depth_readback) try dev.scratch.flushDepth(dev, null);
    }
    if (temporary != null) {
        try dev.waitSeq(pass.seq);
        const row = @as(usize, target.width) * 4;
        if (output.cache.beforeCpuRead()) asahi.cleanInvalidateToPoC(output.bo.cpu);
        for (0..target.height) |y| @memcpy(target.bo.cpu[y * row ..][0..row], output.bo.cpu[y * stride ..][0..row]);
        asahi.cleanToPoC(target.bo.cpu);
        target.cache = .{ .cpu_dirty = false, .gpu_dirty = false };
    }
}

test "depth tiling matches the Morton offset and round trips" {
    const gpa = std.testing.allocator;
    const width = 100;
    const height = 70;
    const tiled_width = 128;
    const linear = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(linear);
    for (linear, 0..) |*byte, i| byte.* = @truncate((i *% 2654435761) >> 7);
    const tiled = try gpa.alloc(u8, tiled_width * 128 * 4);
    defer gpa.free(tiled);
    @memset(tiled, 0);
    depthToTiled(tiled, linear, width, height, tiled_width);
    for ([_][2]usize{ .{ 0, 0 }, .{ 63, 0 }, .{ 64, 1 }, .{ 99, 69 }, .{ 5, 65 } }) |p| {
        const from = (p[1] * width + p[0]) * 4;
        try std.testing.expectEqualSlices(u8, linear[from..][0..4], tiled[depthOffset(p[0], p[1], tiled_width)..][0..4]);
    }
    const back = try gpa.alloc(u8, linear.len);
    defer gpa.free(back);
    depthFromTiled(back, tiled, width, height, tiled_width);
    try std.testing.expectEqualSlices(u8, linear, back);
}

test "scratch sizes grow with the draw count and fit their address slots" {
    try std.testing.expectEqual(@as(usize, PAGE), scratchSize(8, 1, 0, 0));
    try std.testing.expectEqual(@as(usize, 2 * PAGE), scratchSize(0, 1, PAGE + 1, 0));
    try std.testing.expectEqual(@as(usize, 5 * PAGE), scratchSize(8, 256, 0, 0));
    try std.testing.expectEqual(@as(usize, PAGE), scratchSize(5, 256, 0, 0));
    for (0..19) |i| {
        try std.testing.expect(scratchSize(i, max_draws, 0, 0) <= slot_stride);
        for (0..i) |j| try std.testing.expect(scratchVa(0, i) != scratchVa(0, j));
    }
}

test "scratch sets use separate addresses below the depth buffer" {
    for (0..sync.ring_len) |set| {
        for (0..19) |i| {
            try std.testing.expect(scratchVa(set, i) + scratchSize(i, max_draws, 0, 0) <= asahi.USC_EXEC_BASE + depth_offset);
            for (0..set) |other| for (0..19) |j| try std.testing.expect(scratchVa(set, i) != scratchVa(other, j));
        }
    }
}

test "address patching writes both halves and leaves other bytes alone" {
    var code: [32]u8 = @splat(0xaa);
    patchAddress(code[8..], 0, 0x1122_3344_5566_7788);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), std.mem.readInt(u32, code[10..14], .little));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, code[18..22], .little));
    try std.testing.expectEqual(@as(u8, 0xaa), code[9]);
    try std.testing.expectEqual(@as(u8, 0xaa), code[14]);

    var program: Program = .{};
    program.uniform_patches[0] = .{ .offset = 0, .binding = 1, .byte_offset = 0 };
    program.uniform_patch_count = 1;
    var bytes: [16]u8 = @splat(0);
    try std.testing.expectError(error.InvalidArgument, patchProgram(&bytes, &program, &.{ 0, 0 }));
    try patchProgram(&bytes, &program, &.{ 0, 0x2_0000_1000 });
    try std.testing.expectEqual(@as(u32, 0x1000), std.mem.readInt(u32, bytes[2..6], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, bytes[10..14], .little));
}

test "apple sampler descriptor stores anisotropy as a power of two" {
    var out: [8]u8 = undefined;
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 1 }, .{ 7, 2 }, .{ 8, 3 }, .{ 16, 4 }, .{ 64, 4 } }) |case| {
        samplerDescriptor(&out, .{ .binding = 0, .image = undefined, .max_anisotropy = case[0] });
        try std.testing.expectEqual(@as(u64, @intFromFloat(case[1])), (std.mem.readInt(u64, &out, .little) >> 20) & 7);
    }
}
