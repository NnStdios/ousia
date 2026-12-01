//! The depth the 3D scene is tested against: one 32-bit float per pixel with
//! reverse depth (cleared to 0, nearer is greater).

const vk = @import("vulkan");
const DrawList = @import("../DrawList.zig");

/// Every desktop GPU can render to it; float keeps reverse depth precise far away.
pub const format: vk.Format = .d32_sfloat;

/// What depth is cleared to: the farthest.
pub const clear_depth: f32 = 0;

/// Where the depth range is split between the layers: `DrawList.Layer.scene`
/// below it, `held` above. Half each costs the scene one bit of a float's
/// precision and leaves a held mesh far more than it needs. Must match
/// `held_depth_min` in `shaders/ousia_fullscreen.slang`.
const held_depth_min: f32 = 0.5;

/// `viewport` with its depth range narrowed to `layer`'s share, so every
/// pixel of a held mesh is nearer than any of the scene.
pub fn layerViewport(viewport: vk.Viewport, layer: DrawList.Layer) vk.Viewport {
    var narrowed = viewport;
    switch (layer) {
        .scene => narrowed.max_depth = held_depth_min,
        .held => narrowed.min_depth = held_depth_min,
    }
    return narrowed;
}
