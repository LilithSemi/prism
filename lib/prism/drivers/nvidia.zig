const std = @import("std");
const drv = @import("../driver.zig");
const nvidia = @import("nvidia");
const Driver = drv.Driver;
const Device = drv.Device;
const Error = drv.Error;
const NvDevice = @import("nvidia/device.zig").Device;

const State = struct {};
var state: State = .{};

fn available(ptr: *anyopaque, io: std.Io) bool {
    _ = io;
    _ = ptr;
    // Probe for a usable NVIDIA GPU: open the control device and run the RM
    // version handshake. If that succeeds, the from-scratch driver can drive it.
    var client = nvidia.Client.open() catch return false;
    client.deinit();
    return true;
}
fn createDevice(ptr: *anyopaque, gpa: std.mem.Allocator, io: std.Io) Error!Device {
    _ = ptr;
    return NvDevice.create(gpa, io);
}

const vtable = Driver.VTable{ .isAvailable = &available, .createDevice = &createDevice };

pub const driver = Driver{ .name = "nvidia", .ptr = &state, .vtable = &vtable, .drm_driver = "nvidia" };

test "nvidia driver exposes its name and a real device path" {
    try std.testing.expectEqualStrings("nvidia", driver.name);
    // Availability and device creation both need real hardware. Exercise the
    // full path when a GPU is present, otherwise just confirm it reports absent.
    if (driver.isAvailable(std.testing.io)) {
        const dev = try driver.createDevice(std.testing.allocator, std.testing.io);
        dev.deinit();
    }
}

test {
    _ = @import("nvidia/tex_slots.zig");
    _ = @import("nvidia/dmabuf.zig");
}
