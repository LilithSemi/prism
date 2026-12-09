//! AGX graphics shader compilation. The compiler lives in vulcan-target.
const std = @import("std");
const hal = @import("../../hal.zig");
const apple = @import("vulcan-target").apple;

pub const Program = apple.Program;

pub fn compile(gpa: std.mem.Allocator, code: []const u8, stage: hal.ShaderStage, layout: hal.VertexLayout, color_format: hal.Format) hal.Error!Program {
    return compileWithBlend(gpa, code, stage, layout, color_format, .{});
}

pub fn compileWithBlend(gpa: std.mem.Allocator, code: []const u8, stage: hal.ShaderStage, layout: hal.VertexLayout, color_format: hal.Format, blend: hal.BlendState) hal.Error!Program {
    const apple_stage: apple.Stage = switch (stage) {
        .vertex => .vertex,
        .fragment => .fragment,
        .compute => return error.Unsupported,
    };
    var attributes: [16]apple.VertexAttribute = undefined;
    if (layout.attributes.len > attributes.len) return error.Unsupported;
    for (layout.attributes, 0..) |a, i| attributes[i] = .{
        .location = a.location,
        .format = switch (a.format) {
            .r32_float => .r32_float,
            .r32g32_float => .r32g32_float,
            .r32g32b32_float => .r32g32b32_float,
            .r32g32b32a32_float => .r32g32b32a32_float,
            else => .unsupported,
        },
        .offset = a.offset,
    };
    return apple.compile(gpa, code, apple_stage, .{
        .stride = layout.stride,
        .attributes = attributes[0..layout.attributes.len],
    }, if (color_format == .bgra8_unorm) .bgra8_unorm else .rgba8_unorm, .{
        .enable = blend.enable,
        .src_color = std.meta.stringToEnum(apple.BlendFactor, @tagName(blend.src_color)) orelse return error.Unsupported,
        .dst_color = std.meta.stringToEnum(apple.BlendFactor, @tagName(blend.dst_color)) orelse return error.Unsupported,
        .src_alpha = std.meta.stringToEnum(apple.BlendFactor, @tagName(blend.src_alpha)) orelse return error.Unsupported,
        .dst_alpha = std.meta.stringToEnum(apple.BlendFactor, @tagName(blend.dst_alpha)) orelse return error.Unsupported,
        .color_op = std.meta.stringToEnum(apple.BlendOp, @tagName(blend.color_op)) orelse return error.Unsupported,
        .alpha_op = std.meta.stringToEnum(apple.BlendOp, @tagName(blend.alpha_op)) orelse return error.Unsupported,
        .constant = blend.constant,
        .write_mask = blend.write_mask,
    });
}
