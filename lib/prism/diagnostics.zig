//! A caller-owned sink for notes about pipeline creation and driver selection.
//! Nothing is recorded unless the caller attaches a sink.

const std = @import("std");

pub const Severity = enum { note, warning };

pub const Code = enum {
    /// The fragment stage reads a varying location the vertex stage does not write.
    varying_not_written,
    /// A driver was skipped while picking a device.
    driver_skipped,
};

pub const Entry = struct {
    severity: Severity,
    code: Code,
    text_buffer: [120]u8 = undefined,
    text_len: usize = 0,

    pub fn text(self: *const Entry) []const u8 {
        return self.text_buffer[0..self.text_len];
    }
};

pub const Diagnostics = struct {
    entries: [32]Entry = undefined,
    count: usize = 0,
    /// Entries that did not fit in `entries`.
    dropped: usize = 0,

    pub fn slice(self: *const Diagnostics) []const Entry {
        return self.entries[0..self.count];
    }

    pub fn add(self: *Diagnostics, severity: Severity, code: Code, comptime fmt: []const u8, args: anytype) void {
        if (self.count == self.entries.len) {
            self.dropped += 1;
            return;
        }
        const entry = &self.entries[self.count];
        entry.* = .{ .severity = severity, .code = code };
        const written = std.fmt.bufPrint(&entry.text_buffer, fmt, args) catch entry.text_buffer[0..];
        entry.text_len = written.len;
        self.count += 1;
    }
};

/// A sink plus the SPIR-V of both stages. The caller passes it in `PipelineDesc.diagnostics`.
pub const Attach = struct {
    sink: *Diagnostics,
    vertex_code: []const u8,
    fragment_code: []const u8,
};

const op_decorate = 71;
const op_member_decorate = 72;
const op_variable = 59;
const op_type_pointer = 32;
const op_type_array = 28;
const op_type_matrix = 24;
const op_constant = 43;
const decoration_location = 30;
const storage_input = 1;
const storage_output = 3;

const max_locations = 128;

const Interface = struct {
    /// Bit per location covered by a variable of the wanted storage class.
    covered: std.StaticBitSet(max_locations) = .empty,
    /// A block interface decorates members. The check skips such a module.
    uses_members: bool = false,
};

fn wordsOf(code: []const u8) ?[]const u32 {
    if (code.len < 20 or code.len % 4 != 0) return null;
    const words = std.mem.bytesAsSlice(u32, code);
    if (words[0] != 0x07230203) return null;
    return @alignCast(words);
}

/// Collect the locations a stage covers in `storage` class. Arrays and matrices cover one
/// location per element or column.
fn collect(code: []const u8, storage: u32) ?Interface {
    const words = wordsOf(code) orelse return null;
    const bound = words[3];
    if (bound > 1 << 16) return null;
    var result = Interface{};
    var cursor: usize = 5;

    var locations: [max_locations * 4]?u32 = @splat(null);
    if (bound > locations.len) return null;

    // First pass: decorations, constants, types.
    var pointee: [max_locations * 4]u32 = @splat(0);
    var kind: [max_locations * 4]u8 = @splat(0); // 1 array, 2 matrix
    var elem: [max_locations * 4]u32 = @splat(0);
    var count: [max_locations * 4]u32 = @splat(0);
    var constant: [max_locations * 4]u32 = @splat(0);
    while (cursor < words.len) {
        const head = words[cursor];
        const length = head >> 16;
        const opcode = head & 0xffff;
        if (length == 0 or cursor + length > words.len) return null;
        const operands = words[cursor + 1 .. cursor + length];
        switch (opcode) {
            op_decorate => if (operands.len >= 3 and operands[1] == decoration_location and operands[0] < locations.len) {
                locations[operands[0]] = operands[2];
            },
            op_member_decorate => if (operands.len >= 4 and operands[2] == decoration_location) {
                result.uses_members = true;
            },
            op_type_pointer => if (operands.len >= 3 and operands[0] < pointee.len) {
                pointee[operands[0]] = operands[2];
            },
            op_type_array => if (operands.len >= 3 and operands[0] < kind.len) {
                kind[operands[0]] = 1;
                elem[operands[0]] = operands[1];
                count[operands[0]] = operands[2];
            },
            op_type_matrix => if (operands.len >= 3 and operands[0] < kind.len) {
                kind[operands[0]] = 2;
                count[operands[0]] = operands[2];
            },
            op_constant => if (operands.len >= 3 and operands[1] < constant.len) {
                constant[operands[1]] = operands[2];
            },
            else => {},
        }
        cursor += length;
    }

    // Second pass: variables of the wanted storage class.
    cursor = 5;
    while (cursor < words.len) {
        const head = words[cursor];
        const length = head >> 16;
        const opcode = head & 0xffff;
        const operands = words[cursor + 1 .. cursor + length];
        if (opcode == op_variable and operands.len >= 3 and operands[2] == storage and operands[1] < locations.len) {
            if (locations[operands[1]]) |first| {
                var span: u32 = 1;
                if (operands[0] < pointee.len) {
                    const type_id = pointee[operands[0]];
                    if (type_id < kind.len) switch (kind[type_id]) {
                        1 => span = if (count[type_id] < constant.len) @max(constant[count[type_id]], 1) else 1,
                        2 => span = count[type_id],
                        else => {},
                    };
                }
                var l: u32 = 0;
                while (l < span and first + l < max_locations) : (l += 1) result.covered.set(first + l);
            }
        }
        cursor += length;
    }
    return result;
}

/// Add a warning for every fragment input location that the vertex stage does not write.
/// Locations come from each stage's own declaration order, so a reordered or missing varying
/// shows up here before it reads garbage on the device.
pub fn checkVaryings(sink: *Diagnostics, vertex_code: []const u8, fragment_code: []const u8) void {
    const written = collect(vertex_code, storage_output) orelse return;
    const read = collect(fragment_code, storage_input) orelse return;
    if (written.uses_members or read.uses_members) return;
    var it = read.covered.iterator(.{});
    while (it.next()) |location| {
        if (!written.covered.isSet(location))
            sink.add(.warning, .varying_not_written, "fragment input location {d} is not written by the vertex stage", .{location});
    }
}

test "a fragment varying the vertex stage does not write is reported" {
    const glsl = @import("glsl.zig");
    const gpa = std.testing.allocator;
    const vs = try glsl.compileForStage(gpa,
        \\attribute vec4 aPos;
        \\varying vec3 vNormal;
        \\varying vec3 vWorld;
        \\void main() { gl_Position = aPos; vNormal = aPos.xyz; vWorld = aPos.xyz; }
    , .vertex);
    defer gpa.free(vs);
    const fs = try glsl.compileForStage(gpa,
        \\precision mediump float;
        \\varying vec3 vNormal;
        \\varying vec3 vWorld;
        \\varying vec2 vUv;
        \\void main() { gl_FragColor = vec4(vNormal + vWorld, vUv.x); }
    , .fragment);
    defer gpa.free(fs);
    var sink = Diagnostics{};
    checkVaryings(&sink, vs, fs);
    try std.testing.expectEqual(@as(usize, 1), sink.count);
    try std.testing.expectEqual(Code.varying_not_written, sink.slice()[0].code);
}

test "matching varyings produce no entries" {
    const glsl = @import("glsl.zig");
    const gpa = std.testing.allocator;
    const vs = try glsl.compileForStage(gpa,
        \\attribute vec4 aPos;
        \\varying vec3 vColor;
        \\void main() { gl_Position = aPos; vColor = aPos.xyz; }
    , .vertex);
    defer gpa.free(vs);
    const fs = try glsl.compileForStage(gpa,
        \\precision mediump float;
        \\varying vec3 vColor;
        \\void main() { gl_FragColor = vec4(vColor, 1.0); }
    , .fragment);
    defer gpa.free(fs);
    var sink = Diagnostics{};
    checkVaryings(&sink, vs, fs);
    try std.testing.expectEqual(@as(usize, 0), sink.count);
}
