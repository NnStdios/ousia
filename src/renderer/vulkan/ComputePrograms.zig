//! The compute passes of one shader: a pipeline per entry point, all taking
//! the same push constants, reaching memory through addresses in them, and
//! images, if any, through descriptor sets.

const std = @import("std");
const vk = @import("vulkan");
const ComputePipeline = @import("ComputePipeline.zig");
const Device = @import("Device.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");

/// `Entry`'s values are the names of the entry points, and `Constants` is
/// the shader's push constants. Free with `deinit` once the GPU is done with
/// it. Main thread only.
pub fn ComputePrograms(comptime Entry: type, comptime Constants: type) type {
    return struct {
        const Programs = @This();

        spirv: []align(4) const u8,
        /// For the log.
        name: []const u8,
        /// Of the sets `dispatchOver` is given. Must stay where they are and as they are from the first `warmUp` or `ready`.
        set_layouts: []const vk.DescriptorSetLayout = &.{},
        /// Null until `ready`.
        pipelines: ?std.EnumArray(Entry, ComputePipeline) = null,

        pub fn deinit(programs: *Programs, device: *const Device) void {
            if (programs.pipelines) |*pipelines| for (&pipelines.values) |*pipeline| pipeline.deinit(device);
        }

        /// Adds the pipelines to `warm_up`, unless they are built.
        pub fn warmUp(programs: *const Programs, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
            if (programs.pipelines != null) return;
            for (std.enums.values(Entry)) |entry| try warm_up.add(.{ .compute = programs.desc(entry) });
        }

        /// Takes the pipelines from the warm-up, building here those it does not have.
        pub fn ready(programs: *Programs, builder: PipelineVariants.Builder) ComputePipeline.Error!void {
            if (programs.pipelines != null) return;
            var pipelines: std.EnumArray(Entry, ComputePipeline) = undefined;
            var made: usize = 0;
            errdefer for (std.enums.values(Entry)[0..made]) |entry| pipelines.getPtr(entry).deinit(builder.device);
            for (std.enums.values(Entry)) |entry| {
                const wanted = programs.desc(entry);
                const built = builder.warm_up.takeBuilt(.{ .compute = wanted });
                pipelines.set(entry, if (built) |b| b.compute else try .init(builder.gpa, builder.device, builder.cache, wanted));
                made += 1;
            }
            programs.pipelines = pipelines;
        }

        /// Whether the pipelines are ready; compiles them in the background if they are not.
        pub fn readyLater(programs: *Programs, builder: PipelineVariants.Builder) ComputePipeline.Error!bool {
            if (programs.pipelines != null) return true;
            try programs.warmUp(builder.warm_up);
            builder.warm_up.start();
            if (!builder.warm_up.progress().isDone()) return false;
            try programs.ready(builder);
            return true;
        }

        fn desc(programs: *const Programs, entry: Entry) ComputePipeline.Desc {
            return .{
                .spirv = programs.spirv,
                .entry = @tagName(entry),
                .push_constant_size = @sizeOf(Constants),
                .set_layouts = programs.set_layouts,
                .name = programs.name,
            };
        }

        /// Runs `entry` in `groups` groups; `ready` first.
        pub fn dispatch(programs: *const Programs, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, entry: Entry, constants: *const Constants, groups: u32) void {
            programs.bind(vkd, command_buffer, entry, constants);
            vkd.cmdDispatch(command_buffer, groups, 1, 1);
        }

        /// Runs `entry` in `groups` groups along x and y, reading `sets`; `ready` first.
        pub fn dispatchOver(programs: *const Programs, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, entry: Entry, sets: []const vk.DescriptorSet, constants: *const Constants, groups: [2]u32) void {
            std.debug.assert(sets.len == programs.set_layouts.len);
            programs.bind(vkd, command_buffer, entry, constants);
            vkd.cmdBindDescriptorSets(command_buffer, .compute, programs.pipelines.?.get(entry).layout, 0, sets, null);
            vkd.cmdDispatch(command_buffer, groups[0], groups[1], 1);
        }

        /// Runs `entry` in as many groups as the `vk.DispatchIndirectCommand` at `offset` of `groups` says.
        pub fn dispatchIndirect(programs: *const Programs, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, entry: Entry, constants: *const Constants, groups: vk.Buffer, offset: u64) void {
            programs.bind(vkd, command_buffer, entry, constants);
            vkd.cmdDispatchIndirect(command_buffer, groups, offset);
        }

        fn bind(programs: *const Programs, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, entry: Entry, constants: *const Constants) void {
            const pipeline = programs.pipelines.?.get(entry);
            vkd.cmdBindPipeline(command_buffer, .compute, pipeline.handle);
            vkd.cmdPushConstants(command_buffer, pipeline.layout, .{ .compute = true }, 0, @sizeOf(Constants), constants);
        }

        comptime {
            std.debug.assert(@sizeOf(Constants) <= 128); // what every device has
        }
    };
}
