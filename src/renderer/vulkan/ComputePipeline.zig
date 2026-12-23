//! A compute pipeline: one entry point, push constants, and its descriptor sets.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const spirv_code = @import("spirv.zig");

const log = core.log;

/// Owns the pipeline and its layout; free with `deinit` once the GPU is
/// done with them.
pub const ComputePipeline = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{PipelineCreateFailed} || std.mem.Allocator.Error;

/// What to build.
pub const Desc = struct {
    spirv: []align(4) const u8,
    entry: [:0]const u8,
    /// Bytes of push constants, starting at offset 0.
    push_constant_size: u32 = 0,
    /// The descriptor sets the shader reads, in order.
    set_layouts: []const vk.DescriptorSetLayout,
    /// For the log.
    name: []const u8,
};

handle: vk.Pipeline,
layout: vk.PipelineLayout,

/// Builds the pipeline through `cache`, so a cached build is fast. Any thread
/// may, if `gpa` allows it, which is only used during the call.
pub fn init(gpa: std.mem.Allocator, device: *const Device, cache: vk.PipelineCache, desc: Desc) Error!ComputePipeline {
    const vkd = device.api();
    const words = try spirv_code.onlyEntry(gpa, @ptrCast(desc.spirv), desc.entry);
    defer gpa.free(words);
    const module = vkd.createShaderModule(&.{
        .code_size = words.len * @sizeOf(u32),
        .p_code = words.ptr,
    }, null) catch |err| return failed(desc.name, "vkCreateShaderModule", err);
    defer vkd.destroyShaderModule(module, null);

    const push_constants = [_]vk.PushConstantRange{.{
        .stage_flags = .{ .compute = true },
        .offset = 0,
        .size = desc.push_constant_size,
    }};
    const layout = vkd.createPipelineLayout(&.{
        .set_layout_count = @intCast(desc.set_layouts.len),
        .p_set_layouts = desc.set_layouts.ptr,
        .push_constant_range_count = if (desc.push_constant_size > 0) push_constants.len else 0,
        .p_push_constant_ranges = &push_constants,
    }, null) catch |err| return failed(desc.name, "vkCreatePipelineLayout", err);
    errdefer vkd.destroyPipelineLayout(layout, null);

    var handle: vk.Pipeline = .null;
    _ = vkd.createComputePipelines(cache, &.{.{
        .stage = .{ .stage = .{ .compute = true }, .module = module, .p_name = desc.entry },
        .layout = layout,
        .base_pipeline_index = -1,
    }}, null, (&handle)[0..1]) catch |err| return failed(desc.name, "vkCreateComputePipelines", err);
    return .{ .handle = handle, .layout = layout };
}

pub fn deinit(pipeline: *ComputePipeline, device: *const Device) void {
    const vkd = device.api();
    vkd.destroyPipeline(pipeline.handle, null);
    vkd.destroyPipelineLayout(pipeline.layout, null);
}

fn failed(name: []const u8, what: []const u8, err: anyerror) Error {
    log.err(.render, "building the {s} pipeline failed in {s}: {t}", .{ name, what, err });
    return error.PipelineCreateFailed;
}
