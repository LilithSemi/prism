const platform = @import("../../platform.zig");

/// A HAL surface is a handle onto a platform (Wayland / headless / DRM) surface.
/// present() CPU-blits the rendered framebuffer into its current buffer.
/// Mirrors the nvidia driver's surface shim.
pub const Surface = struct {
    platform: *platform.Surface,
    /// Set once the zero-copy dma-buf present failed, so later frames use the CPU blit.
    dmabuf_off: bool = false,
};
