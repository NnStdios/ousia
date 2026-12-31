//! Renderer layer: the drawing interface the game uses, and the Vulkan
//! backend behind it. Only the interface is public, so Vulkan types never
//! leave this layer.

const std = @import("std");
const zpool = @import("zpool");
const vulkan_bindings = @import("vulkan");

/// Draws a window's frames from draw lists.
pub const Renderer = @import("Renderer.zig");
/// One frame's drawing, filled by the game.
pub const DrawList = @import("DrawList.zig");
/// One frame as a list of passes, for a game that puts its frames together itself.
pub const Frame = @import("Frame.zig");
/// An image of someone else's that `Frame.show` copies into.
pub const HostImage = @import("HostImage.zig");
pub const CoarseShading = @import("CoarseShading.zig");
/// Someone else making the Vulkan objects to draw with, as a headset's software does.
pub const VulkanHost = @import("VulkanHost.zig");
/// Passes to add to a `Frame`, the standard frame among them.
pub const passes = @import("passes.zig");
/// A handle to a texture on the GPU.
pub const Texture = @import("Texture.zig");
/// A handle to a triangle mesh on the GPU.
pub const Mesh = @import("Mesh.zig");
/// A handle to a game's own shader.
pub const Shader = @import("Shader.zig");
/// Captures one reflection probe into a cubemap, as frame passes.
pub const ReflectionCapture = @import("ReflectionCapture.zig");
/// A map's reflection probes, captured a few a frame.
pub const ReflectionProbes = @import("ReflectionProbes.zig");
/// A game's shader on a `DrawList.Material`.
pub const Overlay = @import("Overlay.zig");
pub const SurfaceShader = @import("SurfaceShader.zig");
/// How far `Renderer.warmUp` has come.
pub const WarmUpProgress = @import("WarmUpProgress.zig");
/// KTX2 textures from `assetc`, transcoded to BC7 on any thread.
pub const ktx2 = @import("ktx2.zig");
/// What a camera sees, for culling boxes.
pub const Frustum = @import("Frustum.zig");
/// The most dynamic lights the renderer draws at once, whatever `Renderer.setDynamicLightsMax` asks for.
pub const dynamic_lights_max = @import("DynamicLights.zig").lights_max;
/// What glass gives up with distance; see `Renderer.setGlassDetail`.
pub const GlassDetail = @import("GlassDetail.zig");
/// A sky drawn behind 3D scenes and lighting them; see `Renderer.setSky`.
pub const Sky = @import("Sky.zig");
/// How the shadows of a sky's suns are drawn; see `Renderer.setSunShadows`.
pub const SunShadows = @import("SunShadows.zig");
/// How the shadows of dynamic lights are drawn; see `Renderer.setLightShadows`.
pub const LightShadows = @import("LightShadows.zig");
/// How surfaces scattering light inside are drawn; see `Renderer.setSubsurfaceScattering`.
pub const SubsurfaceScattering = @import("SubsurfaceScattering.zig");
/// How shiny surfaces mirror moving things; see `Renderer.setTracedReflections`.
pub const TracedReflections = @import("TracedReflections.zig");
/// The most suns of a sky that cast shadows at once; the others light softly.
pub const shadowed_suns_max = Sky.shadowed_suns_max;
/// Equirectangular sky images on the CPU: reading `.hdr` files, their mip chain, and their sun.
pub const sky_image = @import("sky_image.zig");
/// How many transparent layers are peeled unless `Renderer.setTransparentLayersMax` changes it.
pub const transparent_layers_default = @import("vulkan/TransparentPass.zig").layers_max_default;
/// The most transparent layers `Renderer.setTransparentLayersMax` peels, whatever it asks for.
pub const transparent_layers_limit = @import("vulkan/TransparentPass.zig").layers_limit;
/// How many wavelengths dispersive glass is followed at unless `Renderer.setGlassSpectrumSamples` changes it.
pub const glass_spectrum_samples_default = @import("vulkan/GlassPass.zig").spectrum_samples_default;
/// The most wavelengths `Renderer.setGlassSpectrumSamples` takes.
pub const glass_spectrum_samples_max = @import("vulkan/GlassPass.zig").spectrum_samples_max;
/// One kind of particles, such as sparks or smoke.
pub const ParticleEmitter = @import("ParticleEmitter.zig");
/// Particles of one emitter, all born at once.
pub const ParticleBurst = @import("ParticleBurst.zig");
/// Particles in the air all round the view, such as snow; see `Renderer.setWeather`.
pub const Weather = @import("Weather.zig");
/// What particles collide with that does not change; see `Renderer.setParticleWorld`.
pub const ParticleWorld = @import("ParticleWorld.zig");
/// Something moving that particles collide with; see `Renderer.setParticleShapes`.
pub const ParticleShape = @import("ParticleShape.zig");
/// How many particles there are; see `Renderer.particleCounts`.
pub const ParticleCounts = @import("ParticleCounts.zig");
/// How many particles may live at once unless `Renderer.setParticlesMax` changes it.
pub const particles_max_default = @import("vulkan/ParticlePool.zig").particles_max_default;
/// The most particles alive at once, whatever `Renderer.setParticlesMax` asks for.
pub const particles_limit = @import("vulkan/ParticlePool.zig").particles_limit;
/// Fog lying over the ground, which what moves through it stirs; see `Renderer.setGroundFogs`.
pub const GroundFog = @import("GroundFog.zig");
/// Haze in the open air; see `DrawList.haze`.
pub const Haze = @import("Haze.zig");
/// Snow or sand lying on a floor, which can be pressed into; see `Renderer.setLooseGround`.
pub const LooseGround = @import("LooseGround.zig");
/// Its surface as closed meshes, and what makes them; see `Renderer.setLooseGroundSkin`.
pub const LooseGroundSkin = @import("LooseGroundSkin.zig");
pub const LooseGroundSkinMaker = @import("LooseGroundSkinMaker.zig");
/// How finely ground fog is drawn; see `Renderer.setGroundFogQuality`.
pub const GroundFogQuality = @import("GroundFogQuality.zig");
/// Content size and scale modes: how the game's content maps onto the window.
pub const scaling = @import("scaling.zig");

test {
    _ = &Renderer;
    _ = &GlassDetail;
    _ = &CoarseShading;
    _ = @import("vulkan/Backend.zig");
    _ = @import("vulkan/Context.zig");
    _ = @import("vulkan/PhysicalDevice.zig");
    _ = @import("vulkan/Swapchain.zig");
    _ = @import("vulkan/PipelineCache.zig");
    _ = @import("vulkan/PipelineQueue.zig");
    _ = @import("vulkan/RangeAllocator.zig");
    _ = @import("vulkan/ShadingRates.zig");
    _ = @import("vulkan/MaterialConstants.zig");
    _ = @import("vulkan/Textures.zig");
    _ = @import("vulkan/UploadQueue.zig");
    _ = &Texture;
    _ = &Shader;
    _ = &Mesh;
    _ = @import("vulkan/Meshes.zig");
    _ = @import("vulkan/WorldPass.zig");
    _ = @import("vulkan/GpuCheckpoints.zig");
    _ = @import("vulkan/gpu_fault.zig");
    _ = @import("vulkan/GpuAddresses.zig");
    _ = @import("vulkan/GpuTimers.zig");
    _ = @import("vulkan/SpritePass.zig");
    _ = @import("vulkan/BufferUploads.zig");
    _ = @import("vulkan/Targets.zig");
    _ = @import("vulkan/FrameRecorder.zig");
    _ = @import("vulkan/SkyPass.zig");
    _ = @import("vulkan/spirv.zig");
    _ = @import("vulkan/SunShadowPass.zig");
    _ = @import("vulkan/ShadowDraws.zig");
    _ = @import("vulkan/LightShadowPass.zig");
    _ = @import("Sky.zig");
    _ = @import("sky_image.zig");
    _ = @import("vulkan/scene_constants.zig");
    _ = @import("vulkan/traced_things.zig");
    _ = @import("vulkan/BottomLevels.zig");
    _ = @import("vulkan/MaterialPipelines.zig");
    _ = @import("vulkan/PipelineVariants.zig");
    _ = @import("Material.zig");
    _ = @import("vulkan/ReflectionProbeList.zig");
    _ = &Frame;
    _ = &passes;
    _ = &ReflectionCapture;
    std.testing.refAllDecls(ReflectionProbes);
    _ = @import("frame_plan.zig");
    _ = @import("Batcher2d.zig");
    std.testing.refAllDecls(ParticleEmitter);
    std.testing.refAllDecls(ParticleBurst);
    std.testing.refAllDecls(Weather);
    _ = @import("CollisionGrid.zig");
    _ = &GroundFog;
    _ = &GroundFogQuality;
    _ = @import("GroundFogSteps.zig");
    _ = &LooseGround;
    _ = @import("LooseGroundTiles.zig");
    _ = @import("LooseGroundPieces.zig");
    _ = @import("LooseGroundSkinLight.zig");
    _ = @import("LooseGroundTunnels.zig");
    _ = @import("LooseGroundOutline.zig");
    _ = &LooseGroundSkin;
    _ = &LooseGroundSkinMaker;
    _ = @import("Triangulation.zig");
    _ = @import("ParticleBursts.zig");
    _ = @import("ParticleShapes.zig");
    std.testing.refAllDecls(ParticleWorld);
    _ = @import("vulkan/ParticleKinds.zig");
    _ = @import("vulkan/particle_order.zig");
    _ = @import("vulkan/ParticlePool.zig");
    _ = @import("vulkan/ParticleSort.zig");
    _ = &scaling;
    _ = &ktx2;
    _ = &Frustum;
    _ = @import("DynamicLights.zig");
    _ = @import("SunShadowLevels.zig");
    _ = @import("LightShadowFace.zig");
    _ = @import("LightShadowPlan.zig");
    _ = @import("MeshBounds.zig");
    _ = @import("noise_image.zig");
    _ = @import("vulkan/Shaders.zig");
    _ = @import("vulkan/slot_pool.zig");
    _ = @import("vulkan/MeshParts.zig");
    _ = @import("vulkan/TransparentPass.zig");
    _ = @import("vulkan/glass_cover.zig");
    _ = @import("vulkan/parting.zig");
    _ = @import("vulkan/transparent_order.zig");
    _ = @import("vulkan/GlassPass.zig");
    _ = @import("SubsurfaceScattering.zig");
    _ = @import("vulkan/SubsurfaceBlur.zig");
    _ = @import("openpbr_tables.zig");
    _ = @import("vulkan/SubsurfacePass.zig");
    _ = @import("vulkan/SubsurfaceTargets.zig");
    _ = @import("vulkan/PixelRect.zig");
    _ = @import("vulkan/GlassTargets.zig");
    _ = @import("vulkan/MaterialSections.zig");
}

test "zpool compiles on this Zig version" {
    std.testing.refAllDecls(zpool);
}

test "vulkan-zig bindings compile on this Zig version" {
    // The generated bindings are far past the default comptime branch quota.
    @setEvalBranchQuota(1_000_000);
    std.testing.refAllDecls(vulkan_bindings);
}
