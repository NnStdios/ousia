//! The depth the 3D scene is tested against: one 32-bit float per pixel with
//! reverse depth (cleared to 0, nearer is greater).

const vk = @import("vulkan");
const Context = @import("Context.zig");
const DrawList = @import("../DrawList.zig");

/// Every desktop GPU can render to it; float keeps reverse depth precise far away.
pub const format: vk.Format = .d32_sfloat;

/// What depth is cleared to: the farthest.
pub const clear_depth: f32 = 0;

/// The format of shadow maps: 16 bits where the device compares them
/// filtered, as over a whole map they still step by millimetres, else `format`.
pub fn shadowFormat(context: *const Context) vk.Format {
    var features: vk.FormatProperties3 = .{};
    var properties: vk.FormatProperties2 = .{ .p_next = &features, .format_properties = undefined };
    context.instance.api().getPhysicalDeviceFormatProperties2(context.gpu.handle, .d16_unorm, &properties);
    const has = features.optimal_tiling_features;
    const usable = has.sampled_image and has.sampled_image_filter_linear and has.sampled_image_depth_comparison and has.depth_stencil_attachment;
    return if (usable) .d16_unorm else format;
}

/// How far apart the depths `shadowFormat` stores are, of its range 0 to 1.
pub fn shadowStep(shadow_format: vk.Format) f32 {
    return if (shadow_format == .d16_unorm) 1.0 / 65535.0 else 1.0 / 8388608.0;
}

/// Where the depth range is split between the layers: `DrawList.Layer.scene`
/// below it, `held` above. Half each costs the scene one bit of a float's
/// precision and leaves a held mesh far more than it needs. Must match
/// `held_depth_min` in `shaders/ousia_fullscreen.slang` and `shaders/ground_fogs.slang`.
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

/// The stored depths a layer's normalised ones, 0 to 1, become.
pub const Range = struct { min: f32, max: f32 };

/// The share of the depth range `layerViewport` gives `layer`.
pub fn layerRange(layer: DrawList.Layer) Range {
    const full: vk.Viewport = .{ .x = 0, .y = 0, .width = 1, .height = 1, .min_depth = 0, .max_depth = 1 };
    const narrowed = layerViewport(full, layer);
    return .{ .min = narrowed.min_depth, .max = narrowed.max_depth };
}
