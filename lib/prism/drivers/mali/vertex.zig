//! Scalar, straight-line GLSL vertex arithmetic lowered to native Valhall.
//! The driver FAU header occupies words 0..17; binding 0 starts at word 18.
//! Loads that a FAU word cannot serve read the uniform block from memory. The
//! driver stores the 64-bit block address in the FAU pair at `memory_word`.
const std = @import("std");
const ir = @import("vulcan-ir");
const F = ir.function;
const hal = @import("../../hal.zig");
const Value = F.Value;
const Function = F.Function;
const Error = error{ Unsupported, OutOfMemory };

pub const Program = struct {
    code: []u8,
    uniform_bytes: usize,
    attributes: u16,
    varying_code: ?[]u8 = null,
    varying_mask: u32 = 0,
    varying_size: u32 = 0,
    /// The program reads the zero-based instance index from the preloaded register.
    reads_instance_index: bool = false,
    /// First FAU word of the uniform block address pair, or zero when no load
    /// reads the block from memory.
    memory_word: u8 = 0,

    pub fn deinit(self: Program, gpa: std.mem.Allocator) void {
        gpa.free(self.code);
        if (self.varying_code) |code| gpa.free(code);
    }
};
/// An `address` is a 64-bit block address in registers `reg` and `reg + 1`, plus a constant byte offset.
const Scalar = union(enum) { unknown, integer: i64, float: u32, fau: u8, pointer: usize, register: u6, instance, address: struct { reg: u6, offset: usize } };
/// First FAU word that binding 0 occupies.
const user_fau_word = 18;
/// Bytes of binding 0 that the FAU window holds when no load reads memory.
const fau_window_bytes = 952;
/// Last even FAU word that can start the block address pair.
const last_memory_word = 254;
/// Largest byte offset of a memory load immediate.
const max_load_offset = std.math.maxInt(i16);
/// `vulcan.gpu` builtin number of SPIR-V InstanceIndex.
const instance_index_builtin = 33;
/// Zero-based instance id in the vertex preload range R59 to R61.
const instance_register = 61;

pub fn compile(gpa: std.mem.Allocator, spirv: []const u8) Error!Program {
    return compileWithMask(gpa, spirv, std.math.maxInt(u32));
}

pub fn compileWithMask(gpa: std.mem.Allocator, spirv: []const u8, varying_mask: u32) Error!Program {
    var func = @import("../apple/spirv_sampling.zig").parse(gpa, spirv) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
    defer func.deinit();
    @import("../apple/flatten.zig").run(&func) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.Unsupported;
    const block: F.Block = @fromBackingInt(0);
    switch (func.terminator(block) orelse return error.Unsupported) {
        .ret => {},
        else => return error.Unsupported,
    }
    const values = try gpa.alloc(Scalar, func.valueCount());
    defer gpa.free(values);
    @memset(values, .unknown);
    const last_use = try gpa.alloc(usize, func.valueCount());
    defer gpa.free(last_use);
    @memset(last_use, 0);
    const live = try gpa.alloc(bool, func.valueCount());
    defer gpa.free(live);
    @memset(live, false);
    const insts = func.blockInsts(block);
    var reverse = insts.len;
    while (reverse != 0) {
        reverse -= 1;
        const inst = insts[reverse];
        const op = func.opcode(inst);
        if (op == .store) {
            const slot = attr(&func, op.store.ptr, "out_attr") orelse return error.Unsupported;
            if (!selectedOutput(slot, varying_mask)) continue;
            live[idx(op.store.value)] = true;
            last_use[idx(op.store.value)] = insts.len + 1;
        } else if (func.instResult(inst)) |result| {
            if (!live[idx(result)]) continue;
            switch (op) {
                .arith => |a| {
                    live[idx(a.lhs)] = true;
                    live[idx(a.rhs)] = true;
                    last_use[idx(a.lhs)] = @max(last_use[idx(a.lhs)], reverse + 1);
                    last_use[idx(a.rhs)] = @max(last_use[idx(a.rhs)], reverse + 1);
                },
                .load => |l| {
                    live[idx(l.ptr)] = true;
                    last_use[idx(l.ptr)] = @max(last_use[idx(l.ptr)], reverse + 1);
                },
                .icmp => |c| {
                    markUse(live, last_use, c.lhs, reverse + 1);
                    markUse(live, last_use, c.rhs, reverse + 1);
                },
                .select => |c| {
                    markUse(live, last_use, c.cond, reverse + 1);
                    markUse(live, last_use, c.then, reverse + 1);
                    markUse(live, last_use, c.@"else", reverse + 1);
                },
                .unary => |u| markUse(live, last_use, u.value, reverse + 1),
                .convert => |c| markUse(live, last_use, c.value, reverse + 1),
                .fconst, .iconst => {},
                else => return error.Unsupported,
            }
        } else return error.Unsupported;
    }
    var compiler = Compiler{ .gpa = gpa };
    defer compiler.code.deinit(gpa);
    defer compiler.patches.deinit(gpa);
    var attributes: u16 = 0;
    var reads_instance_index = false;
    for (func.blockParams(block)) |param| {
        if (attr(&func, param, "binding")) |binding| {
            if (binding != 0) return error.Unsupported;
            values[idx(param)] = .{ .pointer = 0 };
        } else if (attr(&func, param, "builtin")) |builtin| {
            // gl_InstanceIndex. The vertex preload mask keeps the zero-based
            // instance id in R61.
            if (builtin != instance_index_builtin or !isI32(&func, param)) return error.Unsupported;
            values[idx(param)] = .instance;
            if (last_use[idx(param)] != 0) reads_instance_index = true;
        } else if (attr(&func, param, "attr")) |slot| {
            if (slot < 0x80 or slot >= 0x180 or slot % 4 != 0 or !isF32(&func, param)) return error.Unsupported;
            if (last_use[idx(param)] == 0) continue;
            const location = (slot - 0x80) / 16;
            const component = ((slot - 0x80) % 16) / 4;
            const reg = try compiler.alloc();
            // Fetch vec4 into reserved scratch registers 52..55. The
            // descriptor supplies absent components according to its format.
            try compiler.emit(0x0066_8000_3200_3d3c | (@as(u64, 52) << 40) | (@as(u64, 4) << 33) | (@as(u64, location) << 20));
            try compiler.mov(58, 0xc0, @as(u64, 1) << 59);
            try compiler.mov(reg, @intCast(52 + component), 0);
            values[idx(param)] = .{ .register = reg };
            attributes |= @as(u16, 1) << @as(u4, @intCast(location));
        } else return error.Unsupported;
    }
    var outputs: [36]?u6 = @splat(null);
    var uniform_bytes: usize = 0;
    for (insts, 0..) |inst, i| {
        const result = func.instResult(inst);
        // Constants which are only frontend metadata need no GPU registers.
        const needed = if (result) |v| live[idx(v)] else true;
        if (!needed) continue;
        switch (func.opcode(inst)) {
            .iconst => |n| if (result) |v| {
                values[idx(v)] = .{ .integer = n };
            },
            .fconst => |n| if (needed) {
                values[idx(result.?)] = .{ .float = @bitCast(@as(f32, @floatCast(n))) };
            },
            .arith => |a| {
                const left = values[idx(a.lhs)];
                const right = values[idx(a.rhs)];
                if (left == .pointer and right == .integer and a.op == .add) {
                    const offset = std.math.add(i64, @intCast(left.pointer), right.integer) catch return error.Unsupported;
                    if (offset < 0) return error.Unsupported;
                    values[idx(result.?)] = .{ .pointer = @intCast(offset) };
                } else if (left == .pointer and a.op == .add and (right == .register or right == .instance)) {
                    if (left.pointer > max_load_offset or left.pointer % 4 != 0) return error.Unsupported;
                    const index = try compiler.operand(right, 49);
                    const pair = try compiler.allocPair();
                    try compiler.emitPatched(shaddx(pair, index));
                    values[idx(result.?)] = .{ .address = .{ .reg = pair, .offset = left.pointer } };
                } else if (left == .integer and right == .integer) {
                    values[idx(result.?)] = .{ .integer = switch (a.op) {
                        .add => std.math.add(i64, left.integer, right.integer) catch return error.Unsupported,
                        .mul => std.math.mul(i64, left.integer, right.integer) catch return error.Unsupported,
                        else => return error.Unsupported,
                    } };
                } else if (isI32(&func, result.?)) {
                    const l = try compiler.operand(left, 48);
                    const r = try compiler.operand(right, 49);
                    const reg = try compiler.alloc();
                    switch (a.op) {
                        .add => try compiler.emit(destination(0xa0, reg) | l | (@as(u64, r) << 8)),
                        .mul => try compiler.emit(destination(0xa0, reg) | l | (@as(u64, r) << 8) | (@as(u64, 0xa) << 16)),
                        else => return error.Unsupported,
                    }
                    values[idx(result.?)] = .{ .register = reg };
                } else {
                    if (!isF32(&func, result.?)) return error.Unsupported;
                    const l = try compiler.operand(left, 48);
                    const r = try compiler.operand(right, 49);
                    const reg = try compiler.alloc();
                    switch (a.op) {
                        .add, .sub => try compiler.emit(destination(0xa4, reg) | l | (@as(u64, r) << 8) | (if (a.op == .sub) @as(u64, 1) << 36 else 0)),
                        .mul => try compiler.fma(reg, l, r, 0xc0),
                        .div => {
                            try compiler.emit(destination(0x9c, 52) | r);
                            try compiler.fma(reg, l, 52, 0xc0);
                        },
                        else => return error.Unsupported,
                    }
                    values[idx(result.?)] = .{ .register = reg };
                }
            },
            .icmp => |compare| {
                const a = try compiler.operand(values[idx(compare.lhs)], 48);
                const b = try compiler.operand(values[idx(compare.rhs)], 49);
                const reg = try compiler.alloc();
                const condition: u64 = switch (compare.op) {
                    .eq => 0,
                    .ne => 3,
                    .lt => 4,
                    .le => 5,
                    .gt => 1,
                    .ge => 2,
                };
                try compiler.constant(50, 1);
                const kind = func.types.type_kind(func.valueType(compare.lhs));
                const opcode: u64 = if (isF32(&func, compare.lhs)) 0x154 else if (kind == .int and kind.int.signedness == .signed) 0x158 else 0x150;
                try compiler.emit(destination(opcode, reg) | (condition << 32) | a | (@as(u64, b) << 8) | (@as(u64, 50) << 16) | (@as(u64, 0xc0) << 24));
                values[idx(result.?)] = .{ .register = reg };
            },
            .select => |select| {
                const condition = values[idx(select.cond)];
                const yes = values[idx(select.then)];
                const no = values[idx(select.@"else")];
                if (condition == .integer) {
                    const value = if (condition.integer != 0) yes else no;
                    if (value == .integer) values[idx(result.?)] = value else {
                        const reg = try compiler.alloc();
                        try compiler.mov(reg, try compiler.operand(value, 48), 0);
                        values[idx(result.?)] = .{ .register = reg };
                    }
                } else {
                    const c = try compiler.operand(condition, 48);
                    const a = try compiler.operand(yes, 49);
                    const b = try compiler.operand(no, 50);
                    const reg = try compiler.alloc();
                    try compiler.emit(destination(0x150, reg) | (@as(u64, 3) << 32) | c | (@as(u64, 0xc0) << 8) | (@as(u64, a) << 16) | (@as(u64, b) << 24));
                    values[idx(result.?)] = .{ .register = reg };
                }
            },
            .unary => |unary| {
                if (!isF32(&func, result.?)) return error.Unsupported;
                const source = try compiler.operand(values[idx(unary.value)], 48);
                const reg = try compiler.alloc();
                switch (unary.op) {
                    .sqrt => {
                        const math = @import("math.zig").Emitter{ .gpa = gpa, .code = &compiler.code };
                        try math.sqrt(reg, source);
                    },
                    .floor, .ceil, .trunc, .nearest => {
                        const rounding: u64 = switch (unary.op) {
                            .floor => 2,
                            .ceil => 1,
                            .trunc => 3,
                            else => 0,
                        };
                        try compiler.emit(destination(0x90, reg) | (@as(u64, 13) << 16) | (rounding << 30) | source);
                    },
                    .reinterpret => try compiler.mov(reg, source, 0),
                }
                values[idx(result.?)] = .{ .register = reg };
            },
            .convert => |convert| {
                const value = values[idx(convert.value)];
                const kind = func.types.type_kind(func.valueType(convert.value));
                if (kind != .int or kind.int.bits != 32 or !isF32(&func, result.?)) return error.Unsupported;
                if (value == .instance) {
                    const reg = try compiler.alloc();
                    const convert_op: u64 = if (kind.int.signedness == .signed) 0x9 else 0x19;
                    try compiler.emit(destination(0x90, reg) | (convert_op << 16) | instance_register);
                    values[idx(result.?)] = .{ .register = reg };
                } else {
                    if (value != .integer) return error.Unsupported;
                    const number: f32 = if (kind.int.signedness == .signed) @floatFromInt(@as(i32, @truncate(value.integer))) else @floatFromInt(@as(u32, @truncate(@as(u64, @bitCast(value.integer)))));
                    values[idx(result.?)] = .{ .float = @bitCast(number) };
                }
            },
            .load => |load| {
                const address = values[idx(load.ptr)];
                if (load.mask != null or load.@"volatile" or !isF32(&func, result.?)) return error.Unsupported;
                if (address == .address) {
                    const reg = try compiler.alloc();
                    try compiler.emit(load32(reg, address.address.reg, address.address.offset));
                    try compiler.mov(58, 0xc0, @as(u64, 1) << 59);
                    values[idx(result.?)] = .{ .register = reg };
                } else if (address == .pointer and address.pointer % 4 == 0 and address.pointer >= fau_window_bytes) {
                    if (address.pointer > max_load_offset) return error.Unsupported;
                    const reg = try compiler.alloc();
                    try compiler.emitPatched(load32(reg, 0x80, address.pointer));
                    try compiler.mov(58, 0xc0, @as(u64, 1) << 59);
                    values[idx(result.?)] = .{ .register = reg };
                } else {
                    if (address != .pointer or address.pointer % 4 != 0) return error.Unsupported;
                    const word = user_fau_word + address.pointer / 4;
                    values[idx(result.?)] = .{ .fau = @intCast(word) };
                    uniform_bytes = @max(uniform_bytes, address.pointer + 4);
                }
            },
            .store => |store| {
                if (store.mask != null or store.@"volatile") return error.Unsupported;
                const slot = attr(&func, store.ptr, "out_attr").?;
                if (!selectedOutput(slot, varying_mask)) continue;
                const value = values[idx(store.value)];
                if (!isF32(&func, store.value)) return error.Unsupported;
                outputs[(slot - 0x70) / 4] = if (value == .register) value.register else out: {
                    const reg = try compiler.alloc();
                    try compiler.mov(reg, try compiler.operand(value, 48), 0);
                    break :out reg;
                };
            },
            else => return error.Unsupported,
        }
        for (values, last_use) |*value, last| {
            if (last != i + 1) continue;
            switch (value.*) {
                .register => |reg| compiler.used[reg] = false,
                .address => |address| {
                    compiler.used[address.reg] = false;
                    compiler.used[address.reg + 1] = false;
                },
                else => continue,
            }
            value.* = .unknown;
        }
    }
    var memory_word: u8 = 0;
    if (compiler.patches.items.len != 0) {
        const word = std.mem.alignForward(usize, user_fau_word + (uniform_bytes + 3) / 4, 2);
        if (word > last_memory_word) return error.Unsupported;
        memory_word = @intCast(word);
        for (compiler.patches.items) |offset| {
            const bytes = compiler.code.items[offset..][0..8];
            const raw = std.mem.readInt(u64, bytes, .little);
            const cleared = raw & ~(@as(u64, 0xff) | (@as(u64, 3) << 57));
            std.mem.writeInt(u64, bytes, cleared | fauSource(word), .little);
        }
    }
    for (outputs[0..4]) |output| if (output == null) return error.Unsupported;
    var varying = Compiler{ .gpa = gpa };
    defer varying.code.deinit(gpa);
    var written_mask: u32 = 0;
    var varying_size: u32 = 0;
    for (outputs[4..], 0..) |output, i| if (output != null) {
        written_mask |= @as(u32, 1) << @as(u5, @intCast(i));
        varying_size = @intCast((i + 1) * 4);
    };
    if (written_mask != 0) {
        // IDVS invokes a separate vertex stage for live generic varyings.
        // Reuse the exact arithmetic, including matrix/uniform calculations,
        // then write the linked packet with external-stream stores.
        try varying.code.appendSlice(gpa, compiler.code.items);
        try varying.emit(0x005e_b804_0000_0d3b);
        try varying.mov(58, 0xc0, @as(u64, 1) << 59);
        for (outputs[4..], 0..) |output, i| if (output) |reg| {
            const is_last = (i + 1) * 4 == varying_size;
            try varying.emit(0x0061_4002_1a00_0038 | (@as(u64, reg) << 40) | (@as(u64, i * 4) << 8) | (@as(u64, if (is_last) 15 else 1) << 59));
        };
    }
    // Project to screen coordinates; keep reciprocal W for interpolation.
    try compiler.emit(destination(0x9c, 48) | outputs[3].?);
    try compiler.fma(49, outputs[0].?, 48, 0xc0);
    try compiler.mov(53, 0x83, 0); // viewport X bias
    try compiler.fma(49, 49, 0x80, 53);
    try compiler.fma(50, outputs[1].?, 48, 0xc0);
    try compiler.mov(53, 0x84, 0); // viewport Y bias
    try compiler.fma(50, 50, 0x81, 53);
    try compiler.fma(51, outputs[2].?, 48, 0xc0);
    try compiler.constant(53, 0x3f00_0000);
    try compiler.fma(51, 51, 53, 53);
    try compiler.mov(53, 0x85, 0); // viewport depth bias
    try compiler.fma(51, 51, 0x82, 53);
    // Position packet pointer, followed by four scalar stores. Wait for the
    // LEA before using the address and for each store before reusing slot 0.
    try compiler.emit(0x005e_8004_0000_0d3b | (@as(u64, 56) << 40));
    try compiler.mov(58, 0xc0, @as(u64, 1) << 59);
    for ([_]u6{ 49, 50, 51, 48 }, 0..) |reg, component| {
        try compiler.emit(0x0061_4002_1900_0038 | (@as(u64, reg) << 40) | (@as(u64, component * 4) << 8) | (@as(u64, if (component == 3) 15 else 1) << 59));
    }
    const code = try compiler.code.toOwnedSlice(gpa);
    errdefer gpa.free(code);
    return .{
        .code = code,
        .uniform_bytes = uniform_bytes,
        .attributes = attributes,
        .varying_code = if (written_mask != 0) try varying.code.toOwnedSlice(gpa) else null,
        .varying_mask = written_mask,
        .varying_size = varying_size,
        .reads_instance_index = reads_instance_index,
        .memory_word = memory_word,
    };
}

const Compiler = struct {
    gpa: std.mem.Allocator,
    code: std.ArrayList(u8) = .empty,
    used: [48]bool = @splat(false),
    /// Code offsets of instructions whose address source is the block address pair.
    patches: std.ArrayList(usize) = .empty,
    fn alloc(self: *Compiler) Error!u6 {
        for (&self.used, 0..) |*used, i| if (!used.*) {
            used.* = true;
            return @intCast(i);
        };
        return error.Unsupported;
    }
    fn allocPair(self: *Compiler) Error!u6 {
        var i: usize = 0;
        while (i < self.used.len) : (i += 2) if (!self.used[i] and !self.used[i + 1]) {
            self.used[i] = true;
            self.used[i + 1] = true;
            return @intCast(i);
        };
        return error.Unsupported;
    }
    fn emit(self: *Compiler, raw: u64) Error!void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, raw, .little);
        try self.code.appendSlice(self.gpa, &bytes);
    }
    fn emitPatched(self: *Compiler, raw: u64) Error!void {
        try self.patches.append(self.gpa, self.code.items.len);
        try self.emit(raw);
    }
    fn mov(self: *Compiler, dest: u6, source: u8, extra: u64) Error!void {
        try self.emit(destination(0x91, dest) | source | extra);
    }
    fn constant(self: *Compiler, dest: u6, bits: u32) Error!void {
        try self.emit(destination(0x110, dest) | 0xc0 | (@as(u64, bits) << 8));
    }
    fn operand(self: *Compiler, value: Scalar, scratch: u6) Error!u6 {
        return switch (value) {
            .register => |reg| reg,
            .instance => instance_register,
            .integer => |number| blk: {
                try self.constant(scratch, @truncate(@as(u64, @bitCast(number))));
                break :blk scratch;
            },
            .float => |bits| blk: {
                try self.constant(scratch, bits);
                break :blk scratch;
            },
            .fau => |word| blk: {
                try self.mov(scratch, 0x80 | (word % 64), @as(u64, word / 64) << 57);
                break :blk scratch;
            },
            else => error.Unsupported,
        };
    }
    fn fma(self: *Compiler, dest: u6, a: u8, b: u8, c: u8) Error!void {
        try self.emit(destination(0xb2, dest) | a | (@as(u64, b) << 8) | (@as(u64, c) << 16));
    }
};
fn destination(opcode: u64, reg: u6) u64 {
    return (opcode << 48) | ((@as(u64, reg) | 0xc0) << 40);
}
/// Source byte and FAU page bits for the 64-bit FAU pair that starts at `word`.
fn fauSource(word: usize) u64 {
    return 0x80 | (word % 64) | (@as(u64, word / 64) << 57);
}
/// SHADDX.u64 pair, FAU pair, zero-extended `index` register. The FAU source is patched later.
fn shaddx(pair: u6, index: u8) u64 {
    return destination(0x1a3, pair) | 0x80 | (@as(u64, index) << 8) | (@as(u64, 7) << 16) | (@as(u64, 0x20) << 24);
}
/// LOAD.i32 into `dest` from the 64-bit address in register `address` plus `offset`.
fn load32(dest: u6, address: u8, offset: usize) u64 {
    return (@as(u64, 0x60) << 48) | address | (@as(u64, offset) << 8) | (@as(u64, 3) << 27) |
        (@as(u64, 1) << 33) | (@as(u64, 1) << 39) | ((@as(u64, dest) | 0x80) << 40);
}
fn idx(value: Value) usize {
    return @backingInt(value);
}
fn isF32(func: *const Function, value: Value) bool {
    return switch (func.types.type_kind(func.valueType(value))) {
        .float => |kind| kind == .f32,
        else => false,
    };
}
fn attr(func: *const Function, value: Value, key: []const u8) ?u32 {
    var attrs = func.attributesOf(.{ .value = value });
    while (attrs.next()) |a| switch (a) {
        .custom => |c| if (std.mem.eql(u8, c.namespace, "vulcan.gpu") and std.mem.eql(u8, c.key, key)) {
            return switch (c.value) {
                .int => |n| @intCast(n),
                else => null,
            };
        },
        else => {},
    };
    return null;
}

fn selectedOutput(slot: u32, mask: u32) bool {
    if (slot >= 0x70 and slot < 0x80 and slot % 4 == 0) return true;
    if (slot >= 0x80 and slot < 0x100 and slot % 4 == 0) return mask & (@as(u32, 1) << @as(u5, @intCast((slot - 0x80) / 4))) != 0;
    return false;
}

fn markUse(live: []bool, last: []usize, value: Value, position: usize) void {
    live[idx(value)] = true;
    last[idx(value)] = @max(last[idx(value)], position);
}

fn isI32(func: *const Function, value: Value) bool {
    return switch (func.types.type_kind(func.valueType(value))) {
        .int => |kind| kind.bits == 32,
        else => false,
    };
}

fn instanceShader(gpa: std.mem.Allocator) ![]u32 {
    const op = @import("vulcan-spirv").opcodes;
    const sc = op.StorageClass;
    var b = try @import("vulcan-spirv").binary.Builder.init(gpa, 20);
    errdefer b.deinit(gpa);
    try b.emit(gpa, op.EntryPoint, &.{ op.ExecutionModel.vertex, 12, 0, 9, 10 });
    try b.emit(gpa, op.Decorate, &.{ 9, op.Decoration.builtin, op.BuiltIn.position });
    try b.emit(gpa, op.Decorate, &.{ 10, op.Decoration.builtin, op.BuiltIn.instance_index });
    try b.emit(gpa, op.TypeVoid, &.{1});
    try b.emit(gpa, op.TypeFunction, &.{ 2, 1 });
    try b.emit(gpa, op.TypeFloat, &.{ 3, 32 });
    try b.emit(gpa, op.TypeVector, &.{ 4, 3, 4 });
    try b.emit(gpa, op.TypeInt, &.{ 5, 32, 1 });
    try b.emit(gpa, op.TypePointer, &.{ 6, sc.output, 4 });
    try b.emit(gpa, op.TypePointer, &.{ 7, sc.input, 5 });
    try b.emit(gpa, op.Constant, &.{ 3, 8, @bitCast(@as(f32, 0.0)) });
    try b.emit(gpa, op.Variable, &.{ 6, 9, sc.output });
    try b.emit(gpa, op.Variable, &.{ 7, 10, sc.input });
    try b.emit(gpa, op.Constant, &.{ 3, 11, @bitCast(@as(f32, 1.0)) });
    try b.emit(gpa, op.Function, &.{ 1, 12, 0, 2 });
    try b.emit(gpa, op.Label, &.{13});
    try b.emit(gpa, op.Load, &.{ 5, 14, 10 });
    try b.emit(gpa, op.ConvertSToF, &.{ 3, 15, 14 });
    try b.emit(gpa, op.CompositeConstruct, &.{ 4, 16, 15, 8, 8, 11 });
    try b.emit(gpa, op.Store, &.{ 9, 16 });
    try b.emit(gpa, op.Return, &.{});
    try b.emit(gpa, op.FunctionEnd, &.{});
    return b.words.toOwnedSlice(gpa);
}

test "a vertex shader reads the instance index from register 61" {
    const gpa = std.testing.allocator;
    const words = try instanceShader(gpa);
    defer gpa.free(words);
    const program = try compile(gpa, std.mem.sliceAsBytes(words));
    defer program.deinit(gpa);
    try std.testing.expect(program.reads_instance_index);
    var found = false;
    var offset: usize = 0;
    while (offset < program.code.len) : (offset += 8) {
        const raw = std.mem.readInt(u64, program.code[offset..][0..8], .little);
        if (raw >> 48 == 0x90 and (raw >> 16) & 0x1f == 0x9) {
            try std.testing.expectEqual(@as(u64, 61), raw & 0xff);
            found = true;
        }
    }
    try std.testing.expect(found);
}

/// Interprets the integer and load instructions that the block address path emits.
/// Every other instruction is skipped. `loads` receives the float index of each load.
const Probe = struct {
    registers: [64]u32 = @splat(0),
    base: u64,
    memory_word: u8,
    loads: std.ArrayList(u32) = .empty,

    fn source(self: *const Probe, byte: u64) u32 {
        return if (byte == 0xc0) 0 else self.registers[byte & 0x3f];
    }

    fn address(self: *const Probe, byte: u64) u64 {
        if (byte & 0x80 != 0 and byte != 0xc0) {
            std.debug.assert(byte & 0x3f == self.memory_word % 64);
            return self.base;
        }
        return self.registers[byte & 0x3f] | (@as(u64, self.registers[(byte & 0x3f) + 1]) << 32);
    }

    fn run(self: *Probe, gpa: std.mem.Allocator, code: []const u8, instance: u32) !void {
        self.registers[instance_register] = instance;
        var offset: usize = 0;
        while (offset < code.len) : (offset += 8) {
            const raw = std.mem.readInt(u64, code[offset..][0..8], .little);
            const opcode = (raw >> 48) & 0x1ff;
            const dest: usize = @intCast((raw >> 40) & 0x3f);
            const a = self.source(raw & 0xff);
            const b = self.source((raw >> 8) & 0xff);
            switch (opcode) {
                0x110 => self.registers[dest] = @truncate(raw >> 8),
                0x91 => self.registers[dest] = a,
                0xa0 => self.registers[dest] = if ((raw >> 16) & 0xf == 0xa) a *% b else a +% b,
                0x150, 0x158 => {
                    const signed = opcode == 0x158;
                    const order: std.math.Order = if (signed)
                        std.math.order(@as(i32, @bitCast(a)), @as(i32, @bitCast(b)))
                    else
                        std.math.order(a, b);
                    const hit = switch ((raw >> 32) & 7) {
                        0 => order == .eq,
                        1 => order == .gt,
                        2 => order != .lt,
                        3 => order != .eq,
                        4 => order == .lt,
                        5 => order != .gt,
                        else => unreachable,
                    };
                    self.registers[dest] = self.source(if (hit) (raw >> 16) & 0xff else (raw >> 24) & 0xff);
                },
                0x1a3 => {
                    std.debug.assert(raw & 0xff == fauSource(self.memory_word) & 0xff);
                    std.debug.assert((raw >> 57) & 3 == self.memory_word / 64);
                    const sum = self.base +% (@as(u64, b) << @intCast((raw >> 20) & 7));
                    self.registers[dest] = @truncate(sum);
                    self.registers[dest + 1] = @truncate(sum >> 32);
                },
                0x60 => {
                    const imm: i16 = @bitCast(@as(u16, @truncate(raw >> 8)));
                    const target = self.address(raw & 0xff) +% @as(u64, @bitCast(@as(i64, imm)));
                    try self.loads.append(gpa, @intCast((target - self.base) / 4));
                    self.registers[dest] = 0;
                },
                else => {},
            }
        }
    }
};

fn expectIndexedLoads(gpa: std.mem.Allocator, program: Program, instance: u32, expected: []const u32) !void {
    var probe = Probe{ .base = 0x2_0000_0000, .memory_word = program.memory_word };
    defer probe.loads.deinit(gpa);
    try probe.run(gpa, program.code, instance);
    try std.testing.expectEqualSlices(u32, expected, probe.loads.items);
}

const instanced_source =
    \\uniform vec4 uInstance[512];
    \\void main() {
    \\    int i = gl_InstanceIndex * 4;
    \\    vec4 r0 = uInstance[i];
    \\    vec4 r3 = uInstance[i + 3];
    \\    gl_Position = r0 + r3;
    \\}
;

test "memory load encodings match the Valhall assembler" {
    // Words from Mesa's Valhall assembler for the same operands.
    try std.testing.expectEqual(@as(u64, 0x00a0_c500_0000_313d), destination(0xa0, 5) | 61 | (@as(u64, 49) << 8));
    try std.testing.expectEqual(@as(u64, 0x00a0_c500_000a_313d), destination(0xa0, 5) | 61 | (@as(u64, 49) << 8) | (@as(u64, 0xa) << 16));
    try std.testing.expectEqual(@as(u64, 0x01a3_c400_2007_0694), shaddx(4, 6) | fauSource(20));
    try std.testing.expectEqual(@as(u64, 0x07a3_ee00_2007_30be), shaddx(46, 48) | fauSource(254));
    try std.testing.expectEqual(@as(u64, 0x0060_8982_1800_2404), load32(9, 4, 36));
    try std.testing.expectEqual(@as(u64, 0x0060_af82_1804_0094), load32(47, 0x80, 1024) | fauSource(20));
    try std.testing.expectEqual(@as(u64, 0x0660_8382_187f_fcbe), load32(3, 0x80, 32764) | fauSource(254));
}

test "a vertex shader indexes a uniform array by instance from memory" {
    const gpa = std.testing.allocator;
    const glsl = @import("../../glsl.zig");
    var compiled = try glsl.compileForStageWithLayout(gpa, instanced_source, .vertex);
    defer compiled.deinit(gpa);
    const program = try compile(gpa, compiled.spirv);
    defer program.deinit(gpa);
    try std.testing.expect(program.reads_instance_index);
    // No static load reads the block, so the address pair follows the header.
    try std.testing.expectEqual(@as(usize, 0), program.uniform_bytes);
    try std.testing.expectEqual(@as(u8, 18), program.memory_word);

    var loads: usize = 0;
    var offset: usize = 0;
    while (offset < program.code.len) : (offset += 8) {
        if ((std.mem.readInt(u64, program.code[offset..][0..8], .little) >> 48) & 0x1ff == 0x60) loads += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), loads);

    // Instance 3 reads vec4 12 and 15. An index past the end reads the last vec4.
    try expectIndexedLoads(gpa, program, 3, &.{ 48, 49, 50, 51, 60, 61, 62, 63 });
    try expectIndexedLoads(gpa, program, 0, &.{ 0, 1, 2, 3, 12, 13, 14, 15 });
    try expectIndexedLoads(gpa, program, 127, &.{ 2032, 2033, 2034, 2035, 2044, 2045, 2046, 2047 });
    try expectIndexedLoads(gpa, program, 200, &.{ 2044, 2045, 2046, 2047, 2044, 2045, 2046, 2047 });
    // A negative index clamps to the first vec4.
    try expectIndexedLoads(gpa, program, @bitCast(@as(i32, -5)), &.{ 0, 1, 2, 3, 0, 1, 2, 3 });
}

test "a constant offset beyond the FAU window reads memory" {
    const gpa = std.testing.allocator;
    const glsl = @import("../../glsl.zig");
    var compiled = try glsl.compileForStageWithLayout(gpa,
        \\uniform float pad[300];
        \\uniform float far;
        \\void main() { gl_Position = vec4(far, pad[0], 0.0, 1.0); }
    , .vertex);
    defer compiled.deinit(gpa);
    const program = try compile(gpa, compiled.spirv);
    defer program.deinit(gpa);
    // pad[0] stays a FAU word. The address pair follows it.
    try std.testing.expectEqual(@as(usize, 4), program.uniform_bytes);
    try std.testing.expectEqual(@as(u8, 20), program.memory_word);
    try expectIndexedLoads(gpa, program, 0, &.{300});
}

test "a vertex shader without memory loads keeps the FAU path" {
    const gpa = std.testing.allocator;
    const glsl = @import("../../glsl.zig");
    var compiled = try glsl.compileForStageWithLayout(gpa, "uniform vec4 c; void main() { gl_Position = c; }", .vertex);
    defer compiled.deinit(gpa);
    const program = try compile(gpa, compiled.spirv);
    defer program.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 0), program.memory_word);
    try std.testing.expectEqual(@as(usize, 16), program.uniform_bytes);
}
