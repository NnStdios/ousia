//! A graphics pipeline that draws triangles, with
//! at most one vertex buffer binding, into a colour attachment, perhaps some
//! more, and an optional depth attachment with dynamic rendering.
//! Viewport and scissor are dynamic, so a window resize does not rebuild it.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const spirv_code = @import("spirv.zig");
const Overlay = @import("../Overlay.zig");

const log = core.log;

/// Owns the pipeline and its layout; free with `deinit` once the GPU is
/// done with them.
pub const Pipeline = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{PipelineCreateFailed} || std.mem.Allocator.Error;

/// How output combines with the target.
pub const Blend = enum {
    /// Replaces it.
    none,
    /// Over it by the output's alpha (straight, not premultiplied).
    alpha,
    /// Over it by the output's alpha, which its colour is already multiplied by.
    premultiplied,
    /// Adds the output, scaled by its alpha, leaving the target's alpha.
    additive,
    /// Adds the output's colour to the target's, multiplied per channel by
    /// the shader's second output (location 0, index 1): glass tinting what
    /// is behind it without a copy. Alpha as `premultiplied`.
    tinted,
};

/// Every GPU draws into this many colour attachments, with the first.
pub const extra_colors_max = 3;

/// What to build.
pub const Desc = struct {
    /// One SPIR-V module holding both entry points, or only the vertex one.
    spirv: []align(4) const u8,
    /// The module holding the fragment entry point, when it is not `spirv`.
    fragment_spirv: ?[]align(4) const u8 = null,
    /// The module of the same fragment entry points tracing rays, which
    /// `PipelineVariants` puts in `fragment_spirv` for keys that are `traced`.
    traced_spirv: ?[]align(4) const u8 = null,
    vertex_entry: [:0]const u8,
    /// Null runs no fragment stage, for pipelines that only write depth.
    fragment_entry: ?[:0]const u8,
    /// Divides triangles into finer ones; only where `Device.tessellation` is.
    tessellation: ?Tessellation = null,
    /// `.undefined` when rendering has no colour attachment.
    color_format: vk.Format = .undefined,
    /// Of the colour attachments after the first, which `blend` is for too;
    /// at most `extra_colors_max`. Must outlive the pipeline's making.
    extra_color_formats: []const vk.Format = &.{},
    /// The depth attachment's format, or `.undefined` when rendering has none.
    depth_format: vk.Format = .undefined,
    /// Tests depth, reverse (nearer is greater); needs `depth_format`.
    depth_test: bool = false,
    /// Also writes depth when `depth_test` is on.
    depth_write: bool = true,
    /// Keeps the farther of two depths in place of the nearer.
    depth_farthest: bool = false,
    /// Makes depth this many of the smallest steps a float there has nearer.
    depth_bias: f32 = 0,
    /// Which winding, as seen on screen with +Y up, faces the camera; the back is culled.
    front_face: vk.FrontFace = .counter_clockwise,
    /// Which side is not drawn, unless `dynamic_cull_mode`.
    cull_mode: vk.CullModeFlags = .{ .back = true },
    /// Set per draw with `cmdSetCullMode`.
    dynamic_cull_mode: bool = false,
    /// Bytes of push constants, starting at offset 0, read by `push_constant_stages`.
    push_constant_size: u32 = 0,
    /// Pushes must name exactly these stages.
    push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true },
    /// Inputs read from vertex buffer binding 0; empty means no vertex buffer.
    vertex_attributes: []const vk.VertexInputAttributeDescription = &.{},
    /// Bytes between consecutive entries of binding 0.
    vertex_stride: u32 = 0,
    /// Binding 0 advances once per instance instead of once per vertex.
    instanced: bool = false,
    /// The descriptor set the shaders read.
    set_layout: vk.DescriptorSetLayout = .null,
    blend: Blend = .none,
    /// Whether the fragment stage reads suns' shadow maps. Built in, not
    /// branched on, as only having that code slows a surface by about a fifth.
    sun_shadows: bool = false,
    /// Whether the material's relief shades the surface. Built in for the same reason.
    relief_shadows: bool = false,
    /// Whether ground fog in front of what blends hides it. Built in for the same reason.
    ground_fog: bool = false,
    /// Which of the game's overlays the surface has. Built in for the same reason.
    overlays: Overlay.Set = .empty,
    /// For the log.
    name: []const u8,
};

/// The entry points in `Desc.spirv` that divide a triangle, both of them.
pub const Tessellation = struct {
    /// Says into how many.
    control_entry: [:0]const u8,
    /// Says where each corner is.
    evaluation_entry: [:0]const u8,
};

/// Must match `sun_shadows_on` in `shaders/sun_shadows.slang`.
const sun_shadows_constant = 0;
/// Must match `relief_shadows_on` in `shaders/scene.slang`.
const relief_shadows_constant = 1;
/// Must match `ground_fog_on` in `shaders/ground_fogs.slang`.
const ground_fog_constant = 2;
/// Of the first overlay, the others after it. Must match `tools/ContentTools.zig`.
const first_overlay_constant = 8;

handle: vk.Pipeline,
layout: vk.PipelineLayout,

/// Builds the pipeline through `cache`, so a cached build is fast. Any thread
/// may, if `gpa` allows it, which is only used during the call.
pub fn init(gpa: std.mem.Allocator, device: *const Device, cache: vk.PipelineCache, desc: Desc) Error!Pipeline {
    const vkd = device.api();
    // A shader module is only read while pipelines are created.
    const module = try createModule(gpa, vkd, desc.spirv, desc.vertex_entry, desc);
    defer vkd.destroyShaderModule(module, null);
    const fragment_module: vk.ShaderModule = if (desc.fragment_entry) |entry| try createModule(gpa, vkd, desc.fragment_spirv orelse desc.spirv, entry, desc) else .null;
    defer vkd.destroyShaderModule(fragment_module, null);
    const control_module: vk.ShaderModule = if (desc.tessellation) |own| try createModule(gpa, vkd, desc.spirv, own.control_entry, desc) else .null;
    defer vkd.destroyShaderModule(control_module, null);
    const evaluation_module: vk.ShaderModule = if (desc.tessellation) |own| try createModule(gpa, vkd, desc.spirv, own.evaluation_entry, desc) else .null;
    defer vkd.destroyShaderModule(evaluation_module, null);

    const push_constants = [_]vk.PushConstantRange{.{
        .stage_flags = desc.push_constant_stages,
        .offset = 0,
        .size = desc.push_constant_size,
    }};
    const push_constant_count: u32 = if (desc.push_constant_size > 0) push_constants.len else 0;
    const layout = vkd.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{desc.set_layout},
        .push_constant_range_count = push_constant_count,
        .p_push_constant_ranges = &push_constants,
    }, null) catch |err| return failed(desc.name, "vkCreatePipelineLayout", err);
    errdefer vkd.destroyPipelineLayout(layout, null);

    var stages_buffer: [4]vk.PipelineShaderStageCreateInfo = undefined;
    var stages: std.ArrayList(vk.PipelineShaderStageCreateInfo) = .initBuffer(&stages_buffer);
    stages.appendAssumeCapacity(.{ .stage = .{ .vertex = true }, .module = module, .p_name = desc.vertex_entry });
    if (desc.tessellation) |own| stages.appendSliceAssumeCapacity(&.{
        .{ .stage = .{ .tessellation_control = true }, .module = control_module, .p_name = own.control_entry },
        .{ .stage = .{ .tessellation_evaluation = true }, .module = evaluation_module, .p_name = own.evaluation_entry },
    });
    if (desc.fragment_entry) |entry| stages.appendAssumeCapacity(.{ .stage = .{ .fragment = true }, .module = fragment_module, .p_name = entry });
    const triangles: vk.PipelineTessellationStateCreateInfo = .{ .patch_control_points = 3 };
    var color_formats: [1 + extra_colors_max]vk.Format = @splat(.undefined);
    color_formats[0] = desc.color_format;
    @memcpy(color_formats[1..][0..desc.extra_color_formats.len], desc.extra_color_formats);
    const color_count: u32 = if (desc.color_format == .undefined) 0 else @intCast(1 + desc.extra_color_formats.len);
    // Fragments are as large as the rendering's image of shading rates says, and one pixel without one.
    const shading_rate: vk.PipelineFragmentShadingRateStateCreateInfoKHR = .{ .fragment_size = .{ .width = 1, .height = 1 }, .combiner_ops = .{ .keep_khr, .replace_khr } };
    const rendering: vk.PipelineRenderingCreateInfo = .{
        .p_next = if (device.shading_rate_tile != null) &shading_rate else null,
        .view_mask = 0,
        .color_attachment_count = color_count,
        .p_color_attachment_formats = &color_formats,
        .depth_attachment_format = desc.depth_format,
        .stencil_attachment_format = .undefined,
    };
    // Alike, as not every GPU can blend them apart.
    const blend_attachments: [1 + extra_colors_max]vk.PipelineColorBlendAttachmentState = @splat(.{
        .blend_enable = if (desc.blend == .none) .false else .true,
        .src_color_blend_factor = switch (desc.blend) {
            .premultiplied, .tinted => .one,
            .none, .alpha, .additive => .src_alpha,
        },
        .dst_color_blend_factor = switch (desc.blend) {
            .additive => .one,
            .tinted => .src1_color,
            .none, .alpha, .premultiplied => .one_minus_src_alpha,
        },
        .color_blend_op = .add,
        .src_alpha_blend_factor = if (desc.blend == .additive) .zero else .one,
        .dst_alpha_blend_factor = if (desc.blend == .additive) .one else .one_minus_src_alpha,
        .alpha_blend_op = .add,
        .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
    });
    const dynamic_states = [_]vk.DynamicState{ .viewport, .scissor, .cull_mode };
    const dynamic_state_count: u32 = if (desc.dynamic_cull_mode) dynamic_states.len else dynamic_states.len - 1;
    const vertex_bindings = [_]vk.VertexInputBindingDescription{.{ .binding = 0, .stride = desc.vertex_stride, .input_rate = if (desc.instanced) .instance else .vertex }};
    const binding_count: u32 = if (desc.vertex_attributes.len > 0) vertex_bindings.len else 0;

    var handle: vk.Pipeline = .null;
    _ = vkd.createGraphicsPipelines(cache, &.{.{
        .p_next = &rendering,
        .flags = .{ .rendering_fragment_shading_rate_attachment_khr = device.shading_rate_tile != null },
        .stage_count = @intCast(stages.items.len),
        .p_stages = stages.items.ptr,
        .p_tessellation_state = if (desc.tessellation == null) null else &triangles,
        .p_vertex_input_state = &.{
            .vertex_binding_description_count = binding_count,
            .p_vertex_binding_descriptions = &vertex_bindings,
            .vertex_attribute_description_count = @intCast(desc.vertex_attributes.len),
            .p_vertex_attribute_descriptions = desc.vertex_attributes.ptr,
        },
        .p_input_assembly_state = &.{ .topology = if (desc.tessellation == null) .triangle_list else .patch_list, .primitive_restart_enable = .false },
        .p_viewport_state = &.{ .viewport_count = 1, .scissor_count = 1 },
        .p_rasterization_state = &.{
            .depth_clamp_enable = .false,
            .rasterizer_discard_enable = .false,
            .polygon_mode = .fill,
            .cull_mode = desc.cull_mode,
            // Vulkan judges winding in framebuffer space. The flipped viewport
            // keeps that matching +Y-up clip space.
            .front_face = desc.front_face,
            .depth_bias_enable = if (desc.depth_bias != 0) .true else .false,
            .depth_bias_constant_factor = desc.depth_bias,
            .depth_bias_clamp = 0,
            .depth_bias_slope_factor = 0,
            .line_width = 1,
        },
        .p_multisample_state = &.{
            .rasterization_samples = .{ .@"1" = true },
            .sample_shading_enable = .false,
            .min_sample_shading = 0,
            .alpha_to_coverage_enable = .false,
            .alpha_to_one_enable = .false,
        },
        .p_depth_stencil_state = &.{
            .depth_test_enable = if (desc.depth_test) .true else .false,
            .depth_write_enable = if (desc.depth_test and desc.depth_write) .true else .false,
            .depth_compare_op = if (desc.depth_farthest) .less_or_equal else .greater_or_equal,
            .depth_bounds_test_enable = .false,
            .stencil_test_enable = .false,
            .front = no_stencil,
            .back = no_stencil,
            .min_depth_bounds = 0,
            .max_depth_bounds = 1,
        },
        .p_color_blend_state = &.{
            .logic_op_enable = .false,
            .logic_op = .copy,
            .attachment_count = color_count,
            .p_attachments = &blend_attachments,
            .blend_constants = @splat(0),
        },
        .p_dynamic_state = &.{ .dynamic_state_count = dynamic_state_count, .p_dynamic_states = &dynamic_states },
        .layout = layout,
        .subpass = 0,
        .base_pipeline_index = -1,
    }}, null, (&handle)[0..1]) catch |err| return failed(desc.name, "vkCreateGraphicsPipelines", err);

    return .{ .handle = handle, .layout = layout };
}

fn createModule(gpa: std.mem.Allocator, vkd: vk.DeviceProxy, spirv: []align(4) const u8, entry: []const u8, desc: Desc) Error!vk.ShaderModule {
    const own = try spirv_code.onlyEntry(gpa, @ptrCast(spirv), entry);
    defer gpa.free(own);
    // Not `VkSpecializationInfo`: the validation layers check a module with
    // specialization constants again for each pipeline, half a second for a scene's.
    const with_suns = try spirv_code.frozen(gpa, own, sun_shadows_constant, desc.sun_shadows);
    defer gpa.free(with_suns);
    const with_relief = try spirv_code.frozen(gpa, with_suns, relief_shadows_constant, desc.relief_shadows);
    defer gpa.free(with_relief);
    var words = try spirv_code.frozen(gpa, with_relief, ground_fog_constant, desc.ground_fog);
    defer gpa.free(words);
    for (0..Overlay.max) |i| {
        const with_overlay = try spirv_code.frozen(gpa, words, @intCast(first_overlay_constant + i), desc.overlays.isSet(i));
        gpa.free(words);
        words = with_overlay;
    }
    return vkd.createShaderModule(&.{
        .code_size = words.len * @sizeOf(u32),
        .p_code = words.ptr,
    }, null) catch |err| failed(desc.name, "vkCreateShaderModule", err);
}

const no_stencil: vk.StencilOpState = .{
    .fail_op = .keep,
    .pass_op = .keep,
    .depth_fail_op = .keep,
    .compare_op = .always,
    .compare_mask = 0,
    .write_mask = 0,
    .reference = 0,
};

/// Destroys the pipeline and its layout. The GPU must be done with them.
pub fn deinit(pipeline: *Pipeline, device: *const Device) void {
    const vkd = device.api();
    vkd.destroyPipeline(pipeline.handle, null);
    vkd.destroyPipelineLayout(pipeline.layout, null);
}

/// A viewport covering `rect` with +Y up: Vulkan's clip space points Y
/// down, so the viewport starts at the rectangle's bottom edge with a negative height.
pub fn flippedViewport(rect: vk.Rect2D) vk.Viewport {
    const height: f32 = @floatFromInt(rect.extent.height);
    return .{
        .x = @floatFromInt(rect.offset.x),
        .y = @as(f32, @floatFromInt(rect.offset.y)) + height,
        .width = @floatFromInt(rect.extent.width),
        .height = -height,
        .min_depth = 0,
        .max_depth = 1,
    };
}

fn failed(name: []const u8, what: []const u8, err: anyerror) Error {
    log.err(.render, "building the {s} pipeline failed in {s}: {t}", .{ name, what, err });
    return error.PipelineCreateFailed;
}
