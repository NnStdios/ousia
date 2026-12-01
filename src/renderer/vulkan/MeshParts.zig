//! Draws the parts of a bound mesh, one indexed draw each with its own
//! material. Shared by `MeshPass` and `SkinnedPass`.

const core = @import("core");
const vk = @import("vulkan");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");

const log = core.log;

/// Remembers what was logged, so a bad list does not flood the log.
pub const MeshParts = @This();

warned_stale_texture: bool = false,
warned_bad_part: bool = false,

/// `constants` points at a pass's push constants, whose `material` is
/// filled in per part. A null `parts` draws all `index_count` indices
/// plainly. A part past the mesh's end is skipped, and a destroyed texture
/// reads as absent (each logged once).
pub fn draw(
    state: *MeshParts,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    layout: vk.PipelineLayout,
    stages: vk.ShaderStageFlags,
    textures: *const Textures,
    index_count: u32,
    parts: ?[]const DrawList.Part,
    constants: anytype,
) void {
    const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = index_count }};
    for (parts orelse &whole) |part| {
        if (@as(u64, part.first_index) + part.index_count > index_count) {
            if (!state.warned_bad_part) log.warn(.render, "a mesh part reaches past its mesh's indices; skipping it (logged once)", .{});
            state.warned_bad_part = true;
            continue;
        }
        var stale = false;
        constants.material = .init(part.material, textures, &stale);
        if (stale and !state.warned_stale_texture) {
            log.warn(.render, "a mesh part used a destroyed texture; drawing without it (logged once)", .{});
            state.warned_stale_texture = true;
        }
        vkd.cmdSetCullMode(command_buffer, MaterialConstants.cullMode(part.material));
        vkd.cmdPushConstants(command_buffer, layout, stages, 0, @sizeOf(@TypeOf(constants.*)), constants);
        vkd.cmdDrawIndexed(command_buffer, part.index_count, 1, part.first_index, 0, 0);
    }
}
