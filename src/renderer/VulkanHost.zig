//! Someone else who makes the renderer's Vulkan objects, as a headset's
//! software wants to, so that both can use the same images. Handles are plain
//! numbers and results `VkResult`s, so it needs no Vulkan bindings of ours.

/// Set in `Renderer.createOn`; must outlive the renderer.
pub const VulkanHost = @This();

ctx: *anyopaque,
/// `vkCreateInstance`, found through `get_instance_proc_addr`: `create_info`
/// points at a `VkInstanceCreateInfo`, to which the host may add extensions.
createInstance: *const fn (ctx: *anyopaque, get_instance_proc_addr: *const anyopaque, create_info: *const anyopaque, instance: *usize) i32,
/// The `VkPhysicalDevice` of `instance` to draw with, or null with the reason logged.
chooseGpu: *const fn (ctx: *anyopaque, instance: usize) ?usize,
/// `vkCreateDevice` on `gpu` of the instance it created, as `createInstance`: `create_info` points at a `VkDeviceCreateInfo`.
createDevice: *const fn (ctx: *anyopaque, gpu: usize, create_info: *const anyopaque, device: *usize) i32,

/// What the host needs to draw or show on the renderer's device itself.
pub const Handles = struct {
    instance: usize,
    gpu: usize,
    device: usize,
    /// Queue 0 of it is the renderer's, used only inside its calls.
    queue_family: u32,
};
