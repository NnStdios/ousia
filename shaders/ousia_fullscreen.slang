// What a full-screen pass's fragment shader works with: `import
// ousia_fullscreen;` in a shader made with `Shader.Kind.fullscreen`, whose
// entry point is
//
//     [shader("fragment")]
//     float4 fragmentMain(FullscreenInput input) : SV_Target
//     {
//         return readTarget(0, input.uv);
//     }

// One pixel of the target.
public struct FullscreenInput
{
    public float4 position : SV_Position;
    // 0 to 1 over the pass's area, from its top left.
    public float2 uv : TEXCOORD0;
};

// Must match `Constants` in src/renderer/vulkan/FullscreenPass.zig.
struct FullscreenConstants
{
    uint reads[8];
    float nears[8];
    void* params;
    float2 pixel;
};

[[vk::push_constant]]
ConstantBuffer<FullscreenConstants> fullscreen;

// Bindings must match src/renderer/vulkan/Textures.zig.
[[vk::binding(0, 0)]]
Texture2D textures[];
[[vk::binding(1, 0)]]
SamplerState clamp_sampler;
[[vk::binding(4, 0)]]
TextureCube cubes[];

// Must match `held_depth_min` in src/renderer/vulkan/depth.zig.
static const float held_depth_min = 0.5;

// The largest value an `hdr` target holds. Clamp what is read from one to it
// before spreading it, or one broken pixel spreads too.
public static const float half_float_max = 65504.0;

// What `FullscreenPass.params` holds, as the struct it was made from.
public T readParams<T>()
{
    return *(T*)fullscreen.params;
}

// One pixel of the target being drawn, in `uv`.
public float2 targetPixel()
{
    return fullscreen.pixel;
}

// The size in pixels of target `index` of `FullscreenPass.read`.
public float2 readSize(uint index)
{
    uint width;
    uint height;
    textures[fullscreen.reads[index]].GetDimensions(width, height);
    return float2(width, height);
}

// Target `index` of `FullscreenPass.read` at `uv`, smooth between pixels.
public float4 readTarget(uint index, float2 uv)
{
    return textures[fullscreen.reads[index]].SampleLevel(clamp_sampler, uv, 0.0);
}

// One whole pixel of target `index`, nearest to `uv`.
public float4 readTargetPixel(uint index, float2 uv)
{
    float2 size = readSize(index);
    return textures[fullscreen.reads[index]].Load(int3(int2(clamp(uv * size, 0.0, size - 1.0)), 0));
}

// Cubemap `slot` (`Texture.handle.index()` of a `Renderer.createCubemap`
// one a frame has kept faces in) along `direction`, at mip `level`.
public float4 readCube(uint slot, float3 direction, float level)
{
    return cubes[NonUniformResourceIndex(slot)].SampleLevel(clamp_sampler, direction, level);
}

// How far in front of the camera the surface in depth target `index` is at
// `uv`, in metres along the view; huge where nothing was drawn.
public float readDepth(uint index, float2 uv)
{
    float stored = readTargetPixel(index, uv).r;
    float depth = (stored > held_depth_min ? stored - held_depth_min : stored) / held_depth_min;
    return fullscreen.nears[index] / max(depth, 1e-9);
}
