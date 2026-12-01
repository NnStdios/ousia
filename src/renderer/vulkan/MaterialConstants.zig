//! A `DrawList.Material` as the scene shaders read it from push constants.

const std = @import("std");
const vk = @import("vulkan");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Texture = @import("../Texture.zig");

/// Must match `Material` in `shaders/scene.slang`. Plain data.
pub const MaterialConstants = extern struct {
    color: DrawList.Color,
    emissive: [3]f32,
    normal_scale: f32,
    metallic: f32,
    roughness: f32,
    alpha_cutoff: f32,
    /// Slots in the bindless set; 0 is the white texture, and for
    /// `normal_texture` means flat.
    texture: u32,
    normal_texture: u32,
    metallic_roughness_texture: u32,
    emissive_texture: u32,
    /// 1 draws the grid.
    grid: u32,

    /// `material` with each texture's slot. A destroyed one reads as absent
    /// and sets `stale`, for the caller to log once.
    pub fn init(material: *const DrawList.Material, textures: *const Textures, stale: *bool) MaterialConstants {
        return .{
            .color = material.color,
            .emissive = material.emissive,
            .normal_scale = material.normal_scale,
            .metallic = material.metallic,
            .roughness = material.roughness,
            .alpha_cutoff = material.alpha_cutoff,
            .texture = slot(textures, material.texture, stale),
            .normal_texture = slot(textures, material.normal_texture, stale),
            .metallic_roughness_texture = slot(textures, material.metallic_roughness_texture, stale),
            .emissive_texture = slot(textures, material.emissive_texture, stale),
            .grid = @intFromBool(material.grid),
        };
    }

    /// Which faces `material` culls, for `cmdSetCullMode`.
    pub fn cullMode(material: *const DrawList.Material) vk.CullModeFlags {
        return if (material.double_sided) .{} else .{ .back = true };
    }
};

fn slot(textures: *const Textures, texture: ?Texture, stale: *bool) u32 {
    return textures.descriptorIndex(texture) orelse {
        stale.* = true;
        return 0;
    };
}

comptime {
    std.debug.assert(@sizeOf(MaterialConstants) == 64);
}
