// The sky: a stack of layers (`Sky`) drawn back to front: a physically based
// atmosphere after Hillaire, "A Scalable and Production Ready Sky and
// Atmosphere Rendering Technique" (EGSR 2020), equirectangular images, and
// suns. Compute entries remake the atmosphere's tables and reduce the sky's
// light to spherical harmonics and its suns' light (`SkyLight`); the draw
// entries put the sky behind the scene, where nothing was drawn.
// Distances are in km; the planet's centre is straight below the scene's
// origin, `view_height` under it, and +Y is up.

import ousia_noise;
import scene;

static const float pi = 3.14159265358979;

// Must match `Atmosphere` in src/renderer/vulkan/SkyPass.zig, written there
// from `Sky.Atmosphere`, whose fields explain these.
struct Atmosphere
{
    float3 rayleigh_scattering;
    float rayleigh_height;
    float3 ozone_absorption;
    float ozone_height;
    float3 ground_albedo;
    float ozone_thickness;
    float mie_scattering;
    float mie_absorption;
    float mie_height;
    float mie_anisotropy;
    float view_height;
    float bottom;
    float top;
    // Slots in `textures` of the tables, which compute writes as `tables`.
    uint transmittance;
    uint multiple_scattering;
    uint sky_view;
    uint2 padding;
};

// Must match `Layer.Kind` in src/renderer/vulkan/SkyPass.zig.
static const uint layer_atmosphere = 1;
static const uint layer_image = 2;
static const uint layer_sun = 3;
static const uint layer_clouds = 4;

// Must match `Layer.Use` in src/renderer/vulkan/SkyPass.zig.
static const uint use_soft = 1;
static const uint use_first_shadowed = 2;

// Must match `Layer` in src/renderer/vulkan/SkyPass.zig: one of `Sky`'s
// layers. Fields not of its kind are 0.
struct SkyLayer
{
    uint kind;
    // Image: its slot in `textures`; 1 to pick mip levels when drawing it.
    uint image;
    uint mipmaps;
    // Image: how much it covers what is behind it; clouds: how much of the sky they cover.
    float opacity;
    // Image: its tint; sun: its illuminance.
    float3 color;
    // Sun: the cosine of its disc's angular radius.
    float sun_cos_radius;
    // Sun: toward it, unit length.
    float3 direction;
    // Sun: `use_soft`, its shadow slot from `use_first_shadowed` on, or 0.
    uint use;
    // Image: rows of the matrix turning a world direction into the image's (xyz).
    float4 world_to_image[3];
    // Sun: 1 when it is in the scene's lightmap too.
    uint baked;
    // Clouds: their optical depth, their height, how much of the suns' colour they take on, how far
    // they drifted along x and z, and how much more they light the scene than they show.
    float optical_depth;
    float height;
    float colored;
    float2 drift;
    float light_gain;
    uint padding2;
};

// Must match `layers_max` in src/renderer/Sky.zig.
static const uint layers_max = 8;

// Must match `Layers` in src/renderer/vulkan/SkyPass.zig.
struct SkyLayers
{
    Atmosphere atmosphere;
    // 1 when one of the layers is the atmosphere.
    uint has_atmosphere;
    uint count;
    // 1 when the scene's lightmap holds this sky's light, without clouds.
    uint is_baked;
    uint padding;
    SkyLayer layers[layers_max];
};

// Must match `Data` in src/renderer/vulkan/SkyPass.zig: what the shaders
// work out first, then what the CPU writes.
struct SkyData
{
    SkyLight light;
    SkyLayers sky;
};

// Must match `table_size` and the table order in src/renderer/vulkan/SkyPass.zig.
static const uint2 transmittance_size = uint2(256, 64);
static const uint2 multiple_scattering_size = uint2(32, 32);
static const uint2 sky_view_size = uint2(384, 108);

// Must match `Constants` in src/renderer/vulkan/SkyPass.zig.
struct SkyConstants
{
    SkyData* sky;
    Scene* scene;
};

[[vk::push_constant]]
ConstantBuffer<SkyConstants> constants;

[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> tables[3];

// What the air holds at one height.
struct Medium
{
    float3 rayleigh;
    float mie;
    float3 scattering;
    float3 extinction;
};

Medium mediumAt(Atmosphere a, float height)
{
    float rayleigh_density = exp(-height / a.rayleigh_height);
    float mie_density = exp(-height / a.mie_height);
    float ozone_density = max(0.0, 1.0 - abs(height - a.ozone_height) / (0.5 * a.ozone_thickness));
    Medium m;
    m.rayleigh = a.rayleigh_scattering * rayleigh_density;
    m.mie = a.mie_scattering * mie_density;
    m.scattering = m.rayleigh + m.mie;
    m.extinction = m.scattering + a.mie_absorption * mie_density + a.ozone_absorption * ozone_density;
    return m;
}

// The distance along `direction` from `origin` to the sphere of `radius`
// around the planet's centre where the ray leaves or first enters it, or -1.
float sphereDistance(float3 origin, float3 direction, float radius)
{
    float b = dot(origin, direction);
    float c = dot(origin, origin) - radius * radius;
    float discriminant = b * b - c;
    if (discriminant < 0.0)
        return -1.0;
    float root = sqrt(discriminant);
    float near = -b - root;
    float far = -b + root;
    if (near >= 0.0)
        return near;
    return far >= 0.0 ? far : -1.0;
}

float rayleighPhase(float cos_angle)
{
    return 3.0 / (16.0 * pi) * (1.0 + cos_angle * cos_angle);
}

// Cornette-Shanks, as Hillaire uses for haze.
float miePhase(float g, float cos_angle)
{
    float g2 = g * g;
    float k = 3.0 / (8.0 * pi) * (1.0 - g2) / (2.0 + g2);
    return k * (1.0 + cos_angle * cos_angle) / pow(max(1.0 + g2 - 2.0 * g * cos_angle, 1e-4), 1.5);
}

// Where the transmittance table holds the light from height `r` (from the
// planet's centre) toward the top along a ray of zenith cosine `mu` (Bruneton 2017).
float2 transmittanceUv(Atmosphere a, float r, float mu)
{
    float h = sqrt(a.top * a.top - a.bottom * a.bottom);
    float rho = sqrt(max(r * r - a.bottom * a.bottom, 0.0));
    float discriminant = r * r * (mu * mu - 1.0) + a.top * a.top;
    float d = max(0.0, -r * mu + sqrt(max(discriminant, 0.0)));
    float d_min = a.top - r;
    float d_max = rho + h;
    return float2((d - d_min) / max(d_max - d_min, 1e-6), rho / h);
}

float3 transmittanceTo(Atmosphere a, float r, float mu)
{
    return textures[a.transmittance].SampleLevel(clamp_sampler, transmittanceUv(a, r, mu), 0).rgb;
}

// The light scattered more than once at height `r`, for a sun of zenith
// cosine `sun_mu` and illuminance 1.
float3 multipleScatteringAt(Atmosphere a, float r, float sun_mu)
{
    float2 uv = float2(sun_mu * 0.5 + 0.5, (r - a.bottom) / (a.top - a.bottom));
    return textures[a.multiple_scattering].SampleLevel(clamp_sampler, saturate(uv), 0).rgb;
}

// The light from the sun reaching `position` (from the planet's centre),
// for illuminance 1: 0 in the planet's shadow.
float3 sunlightAt(Atmosphere a, float3 position, float3 sun)
{
    float r = length(position);
    float mu = dot(position, sun) / r;
    float horizon = -sqrt(max(1.0 - (a.bottom * a.bottom) / (r * r), 0.0));
    if (mu < horizon)
        return float3(0.0);
    return transmittanceTo(a, r, mu);
}

// The light the air scatters toward `origin` along `direction`, over at most
// `steps` steps, plus the lit ground where the ray ends on it, for a sun of
// illuminance 1; with `multiple`, the light scattered more than once too.
float3 marchSky(Atmosphere a, float3 origin, float3 direction, float3 sun, uint steps, bool multiple, out float3 transmittance)
{
    transmittance = float3(1.0);
    float to_ground = sphereDistance(origin, direction, a.bottom);
    float to_top = sphereDistance(origin, direction, a.top);
    bool hits_ground = to_ground > 0.0;
    float length_ = hits_ground ? to_ground : to_top;
    if (length_ <= 0.0)
        return float3(0.0);
    float cos_angle = dot(direction, sun);
    float rayleigh_phase = rayleighPhase(cos_angle);
    float mie_phase = miePhase(a.mie_anisotropy, cos_angle);
    float3 light = float3(0.0);
    float step_length = length_ / float(steps);
    for (uint i = 0; i < steps; i++)
    {
        float3 position = origin + direction * ((float(i) + 0.5) * step_length);
        float r = length(position);
        Medium m = mediumAt(a, r - a.bottom);
        float3 sunlight = sunlightAt(a, position, sun);
        float3 scattered = sunlight * (m.rayleigh * rayleigh_phase + m.mie * mie_phase);
        if (multiple)
            scattered += multipleScatteringAt(a, r, dot(position, sun) / r) * m.scattering;
        float3 step_transmittance = exp(-m.extinction * step_length);
        // Integrated over the step with the light it loses on the way (Hillaire 2015).
        light += transmittance * (scattered - scattered * step_transmittance) / max(m.extinction, 1e-7);
        transmittance *= step_transmittance;
    }
    if (hits_ground)
    {
        float3 ground = origin + direction * to_ground;
        float3 normal = normalize(ground);
        light += transmittance * a.ground_albedo / pi * saturate(dot(normal, sun)) * sunlightAt(a, ground, sun);
    }
    return light;
}

// Uv over the transmittance table back to height and zenith cosine.
void transmittanceParameters(Atmosphere a, float2 uv, out float r, out float mu)
{
    float h = sqrt(a.top * a.top - a.bottom * a.bottom);
    float rho = h * uv.y;
    r = sqrt(rho * rho + a.bottom * a.bottom);
    float d_min = a.top - r;
    float d_max = rho + h;
    float d = d_min + uv.x * (d_max - d_min);
    mu = d == 0.0 ? 1.0 : clamp((h * h - rho * rho - d * d) / (2.0 * r * d), -1.0, 1.0);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void computeTransmittance(uint3 id : SV_DispatchThreadID)
{
    if (any(id.xy >= transmittance_size))
        return;
    Atmosphere a = constants.sky.sky.atmosphere;
    float r;
    float mu;
    transmittanceParameters(a, (float2(id.xy) + 0.5) / float2(transmittance_size), r, mu);
    float3 origin = float3(0.0, r, 0.0);
    float3 direction = float3(sqrt(max(1.0 - mu * mu, 0.0)), mu, 0.0);
    float length_ = max(sphereDistance(origin, direction, a.top), 0.0);
    static const uint steps = 40;
    float step_length = length_ / float(steps);
    float3 depth = float3(0.0);
    for (uint i = 0; i < steps; i++)
    {
        float3 position = origin + direction * ((float(i) + 0.5) * step_length);
        depth += mediumAt(a, length(position) - a.bottom).extinction * step_length;
    }
    tables[0][id.xy] = float4(exp(-depth), 1.0);
}

// The `i`th of `count` directions spread evenly over the sphere (a Fibonacci spiral).
float3 sphereDirection(uint i, uint count)
{
    float golden_angle = pi * (3.0 - sqrt(5.0));
    float y = 1.0 - 2.0 * (float(i) + 0.5) / float(count);
    float radius = sqrt(max(1.0 - y * y, 0.0));
    float angle = golden_angle * float(i);
    return float3(cos(angle) * radius, y, sin(angle) * radius);
}

static const uint multiple_scattering_directions = 64;
groupshared float3 second_order_sums[multiple_scattering_directions];
groupshared float3 transfer_sums[multiple_scattering_directions];

// Light scattered more than once, as a geometric series of the second order
// over a uniform phase (Hillaire 2020, section 5.5), per height and sun angle:
// a group per texel, a thread per direction, as there are few texels.
[shader("compute")]
[numthreads(multiple_scattering_directions, 1, 1)]
void computeMultipleScattering(uint3 texel : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Atmosphere a = constants.sky.sky.atmosphere;
    float2 uv = (float2(texel.xy) + 0.5) / float2(multiple_scattering_size);
    float sun_mu = uv.x * 2.0 - 1.0;
    float3 sun = float3(sqrt(max(1.0 - sun_mu * sun_mu, 0.0)), sun_mu, 0.0);
    float r = a.bottom + clamp(uv.y, 1e-3, 1.0 - 1e-3) * (a.top - a.bottom);
    float3 origin = float3(0.0, r, 0.0);
    static const uint steps = 20;
    static const float uniform_phase = 1.0 / (4.0 * pi);
    float3 second_order = float3(0.0);
    float3 transfer = float3(0.0);
    float3 direction = sphereDirection(thread.x, multiple_scattering_directions);
    float to_ground = sphereDistance(origin, direction, a.bottom);
    float to_top = sphereDistance(origin, direction, a.top);
    bool hits_ground = to_ground > 0.0;
    float length_ = hits_ground ? to_ground : max(to_top, 0.0);
    float step_length = length_ / float(steps);
    float3 transmittance = float3(1.0);
    for (uint i = 0; i < steps; i++)
    {
        float3 position = origin + direction * ((float(i) + 0.5) * step_length);
        Medium m = mediumAt(a, length(position) - a.bottom);
        float3 step_transmittance = exp(-m.extinction * step_length);
        float3 keep = (1.0 - step_transmittance) / max(m.extinction, 1e-7);
        second_order += transmittance * m.scattering * uniform_phase * sunlightAt(a, position, sun) * keep;
        transfer += transmittance * m.scattering * keep;
        transmittance *= step_transmittance;
    }
    if (hits_ground)
    {
        float3 ground = origin + direction * to_ground;
        float3 normal = normalize(ground);
        second_order += transmittance * a.ground_albedo / pi * saturate(dot(normal, sun)) * sunlightAt(a, ground, sun);
    }
    second_order_sums[thread.x] = second_order;
    transfer_sums[thread.x] = transfer;
    for (uint width = multiple_scattering_directions / 2; width > 0; width /= 2)
    {
        GroupMemoryBarrierWithGroupSync();
        if (thread.x < width)
        {
            second_order_sums[thread.x] += second_order_sums[thread.x + width];
            transfer_sums[thread.x] += transfer_sums[thread.x + width];
        }
    }
    if (thread.x != 0)
        return;
    float3 mean_second_order = second_order_sums[0] / float(multiple_scattering_directions);
    float3 mean_transfer = transfer_sums[0] * uniform_phase * 4.0 * pi / float(multiple_scattering_directions);
    tables[1][texel.xy] = float4(mean_second_order / max(1.0 - mean_transfer, 1e-3), 1.0);
}

// The zenith angle at which the ground's horizon lies from `r`, and how far
// the ground's half of the sky reaches below it.
void horizonAngles(Atmosphere a, float r, out float zenith_horizon, out float beta)
{
    float cos_beta = sqrt(max(r * r - a.bottom * a.bottom, 0.0)) / r;
    beta = acos(cos_beta);
    zenith_horizon = pi - beta;
}

// The equirectangular uv of unit `direction`: u turns about +Y with 0.5
// toward +Z, v runs from straight up (0) to straight down (1).
float2 equirectangularUv(float3 direction)
{
    return float2(0.5 + atan2(direction.x, direction.z) / (2.0 * pi), acos(clamp(direction.y, -1.0, 1.0)) / pi);
}

// The sky-view table's uv for unit `direction`: u is the azimuth as
// `equirectangularUv`'s, so every sun fits in one table; v gives the
// horizon more texels, as Hillaire's does.
float2 skyViewUv(Atmosphere a, float3 direction)
{
    float r = a.bottom + a.view_height;
    float zenith_horizon;
    float beta;
    horizonAngles(a, r, zenith_horizon, beta);
    float zenith = acos(clamp(direction.y, -1.0, 1.0));
    float v = zenith < zenith_horizon
        ? 0.5 * (1.0 - sqrt(max(1.0 - zenith / zenith_horizon, 0.0)))
        : 0.5 + 0.5 * sqrt(max((zenith - zenith_horizon) / beta, 0.0));
    return float2(equirectangularUv(direction).x, v);
}

// The light the atmosphere scatters toward the scene from every sun in
// the sky, plus the lit ground below the horizon.
[shader("compute")]
[numthreads(8, 8, 1)]
void computeSkyView(uint3 id : SV_DispatchThreadID)
{
    if (any(id.xy >= sky_view_size))
        return;
    SkyLayers sky = constants.sky.sky;
    Atmosphere a = sky.atmosphere;
    float2 uv = (float2(id.xy) + 0.5) / float2(sky_view_size);
    float r = a.bottom + a.view_height;
    float zenith_horizon;
    float beta;
    horizonAngles(a, r, zenith_horizon, beta);
    float zenith;
    if (uv.y < 0.5)
    {
        float c = 1.0 - 2.0 * uv.y;
        zenith = zenith_horizon * (1.0 - c * c);
    }
    else
    {
        float c = uv.y * 2.0 - 1.0;
        zenith = zenith_horizon + beta * c * c;
    }
    float azimuth = (uv.x - 0.5) * 2.0 * pi;
    float3 direction = float3(sin(zenith) * sin(azimuth), cos(zenith), sin(zenith) * cos(azimuth));
    float3 light = float3(0.0);
    for (uint i = 0; i < sky.count; i++)
    {
        SkyLayer layer = sky.layers[i];
        if (layer.kind != layer_sun)
            continue;
        float3 transmittance;
        light += marchSky(a, float3(0.0, r, 0.0), direction, layer.direction, 32, true, transmittance) * layer.color;
    }
    tables[2][id.xy] = float4(light, 1.0);
}

// The sampler wrapping u and clamping v; must match
// `Textures.materialSampler(.repeat, .clamp)`, so an equirectangular image
// and the sky-view table blend across their wrap-around.
static const uint wrap_u_sampler = 3;

// What the atmosphere adds along unit `direction`, and how much of what is
// behind it shows through (none where the ground is).
float3 atmosphereLight(Atmosphere a, float3 direction, out float3 transmittance)
{
    float r = a.bottom + a.view_height;
    float3 origin = float3(0.0, r, 0.0);
    transmittance = sphereDistance(origin, direction, a.bottom) > 0.0 ? float3(0.0) : transmittanceTo(a, r, direction.y);
    return textures[a.sky_view].SampleLevel(material_samplers[wrap_u_sampler], skyViewUv(a, direction), 0).rgb;
}

// How much of the light from along unit `direction` the atmosphere lets
// through to the scene: none from below the horizon.
float3 atmosphereTransmittance(Atmosphere a, float3 direction)
{
    return sunlightAt(a, float3(0.0, a.bottom + a.view_height, 0.0), direction);
}

// The image layer's light from along unit `direction`, from mip `level`.
float3 imageLight(SkyLayer layer, float3 direction, float level)
{
    float3 turned = float3(dot(layer.world_to_image[0].xyz, direction), dot(layer.world_to_image[1].xyz, direction), dot(layer.world_to_image[2].xyz, direction));
    float2 uv = equirectangularUv(turned);
    return textures[NonUniformResourceIndex(layer.image)].SampleLevel(material_samplers[wrap_u_sampler], uv, level).rgb * layer.color;
}

// The mip level of the image layer whose texels are `footprint` radians
// apart: picked from the angle, not from uv, which jumps where the image
// wraps around and would pick the smallest level there (a seam).
float imageLevel(SkyLayer layer, float footprint)
{
    uint width;
    uint height;
    uint levels;
    textures[NonUniformResourceIndex(layer.image)].GetDimensions(0, width, height, levels);
    return max(log2(footprint * float(height) / pi), 0.0);
}

// The sun layer's disc where unit `direction` looks at it, dimmed toward its edge.
float3 sunDisc(SkyLayer layer, float3 direction)
{
    float cos_angle = dot(direction, layer.direction);
    if (cos_angle < layer.sun_cos_radius)
        return float3(0.0);
    float solid_angle = 2.0 * pi * (1.0 - layer.sun_cos_radius);
    float edge = saturate((1.0 - cos_angle) / max(1.0 - layer.sun_cos_radius, 1e-7));
    float limb = 1.0 - 0.6 * (1.0 - sqrt(max(1.0 - edge, 0.0)));
    return layer.color * limb / solid_angle;
}

// How thick the clouds are, as an optical depth, where their pattern is
// `n`, 0 to 1: a layer covering more has less of it cut away.
float cloudDepth(SkyLayer layer, float n)
{
    static const float none_from = 1.05;
    static const float all_from = -0.7;
    return layer.optical_depth * max(n - lerp(none_from, all_from, layer.opacity), 0.0);
}

// How much of the light on top of a cloud of optical `depth` comes out
// below it, scattered every way.
float cloudThrough(float depth)
{
    static const float forward = 0.85;
    return 1.0 / (1.0 + 0.75 * (1.0 - forward) * depth);
}

// The clouds' pattern at `p`, km, 0 to 1, in the detail a pixel of `width` km shows.
float cloudPattern(float2 p, float width)
{
    float2 warp = noisePairExact(p * 0.21) - 0.5;
    p = p * 0.38 + warp * 0.7;
    width *= 0.38;
    float sum = 0.0;
    float amplitude = 0.5;
    for (uint octave = 0; octave < 6; octave++)
    {
        sum += amplitude * detailLeft(width) * (noisePairExact(p).x - 0.5);
        p = float2(1.62 * p.x - 1.22 * p.y, 1.22 * p.x + 1.62 * p.y) + 17.3;
        width *= 2.03;
        amplitude *= 0.6;
    }
    return saturate(0.5 + 1.5 * sum);
}

// What the suns behind layer `clouds` give the top of it, on a level surface.
float3 sunsOver(SkyData* data, uint clouds)
{
    float3 sum = float3(0.0);
    for (uint i = 0; i < clouds; i++)
    {
        SkyLayer layer = data.sky.layers[i];
        if (layer.kind == layer_sun)
            sum += layer.color * max(layer.direction.y, 0.0) * transmittanceBetween(data, i + 1, clouds, layer.direction);
    }
    return sum;
}

// `behind`, the light from along unit `direction`, with the clouds of layer
// `index` in front of it: drawn cloud by cloud, or else as their average.
float3 cloudsOver(SkyData* data, uint index, float3 direction, float3 behind, bool drawn, float footprint)
{
    SkyLayer layer = data.sky.layers[index];
    float3 suns = sunsOver(data, index);
    suns = lerp(float3(luminance(suns)), suns, layer.colored);
    // The share of the light from behind that comes straight through, and of what is scattered below.
    float straight = 0.0;
    float scattered = 0.0;
    float3 flash = float3(0.0);
    if (drawn && direction.y > 0.0)
    {
        float r = data.sky.atmosphere.bottom + data.sky.atmosphere.view_height;
        float down = r * direction.y;
        float distance = sqrt(down * down + layer.height * (2.0 * r + layer.height)) - down;
        float2 p = direction.xz * distance - layer.drift;
        float depth = cloudDepth(layer, cloudPattern(p, footprint * distance * distance / layer.height));
        straight = exp(-depth);
        scattered = (1.0 - straight) * cloudThrough(depth);
        // The air between hides far clouds as it does the sky behind them, unless they are all there is.
        static const float seen_far = 30.0;
        float hidden = (1.0 - exp(-distance / seen_far)) * (1.0 - smoothstep(0.6, 1.0, layer.opacity));
        straight = lerp(straight, 1.0, hidden);
        scattered *= 1.0 - hidden;
        flash = data.light.flash.rgb * (1.0 - straight) * flashIn(data.light, direction, depth / layer.optical_depth);
    }
    else
    {
        float2 mean = cloudMean(layer);
        straight = mean.x;
        scattered = mean.y * layer.light_gain;
    }
    // The planet's ground is lit by what comes through.
    if (direction.y <= 0.0)
        return behind * (straight + scattered);
    // An overcast sky is three times as bright straight up as at the horizon (CIE).
    float3 below = suns / pi * (9.0 / 7.0) * (1.0 + 2.0 * direction.y) / 3.0;
    return behind * (straight + scattered) + below * scattered + flash;
}

// How bright the clouds along `direction` are lit by lightning of the mean 1 inside of them, where they are
// `thick`, a share of the thickest.
float flashIn(SkyLight light, float3 direction, float thick)
{
    float toward = max(dot(direction, light.flash_direction.xyz), 0.0);
    // What is thick stays darker, so that the clouds' shape shows.
    return (0.5 + 1.2 * pow(toward, 5.0) + 2.6 * pow(toward, 60.0)) * exp(-1.6 * thick);
}


// The average of what `cloudsOver` finds over all the clouds of a layer:
// what comes straight through, and what is scattered below.
float2 cloudMean(SkyLayer layer)
{
    static const uint samples = 8;
    float2 sum = float2(0.0);
    for (uint i = 0; i < samples; i++)
    {
        float depth = cloudDepth(layer, lerp(0.15, 0.85, (float(i) + 0.5) / float(samples)));
        float straight = exp(-depth);
        sum += float2(straight, (1.0 - straight) * cloudThrough(depth));
    }
    return sum / float(samples);
}

// The sky's light from along unit `direction`: every layer drawn over the
// ones behind it. Images are read from the mip level for `footprint`
// radians, or for drawing (`drawn`) from the full-size image when their
// mipmaps are off; suns' discs are only drawn, as the light has them apart.
float3 skyLight(SkyData* data, float3 direction, bool drawn, float footprint)
{
    float3 light = float3(0.0);
    for (uint i = 0; i < data.sky.count; i++)
    {
        SkyLayer layer = data.sky.layers[i];
        if (layer.kind == layer_atmosphere)
        {
            float3 transmittance;
            float3 scattered = atmosphereLight(data.sky.atmosphere, direction, transmittance);
            light = light * transmittance + scattered;
        }
        else if (layer.kind == layer_image)
        {
            float level = drawn && layer.mipmaps == 0 ? 0.0 : imageLevel(layer, footprint);
            light = lerp(light, imageLight(layer, direction, level), layer.opacity);
        }
        else if (layer.kind == layer_sun && drawn)
            light += sunDisc(layer, direction);
        else if (layer.kind == layer_clouds)
            light = cloudsOver(data, i, direction, light, drawn, footprint);
    }
    return light;
}

// How much of the light from along unit `direction` the layers from
// `first` to before `end` let through.
float3 transmittanceBetween(SkyData* data, uint first, uint end, float3 direction)
{
    float3 through = float3(1.0);
    for (uint i = first; i < end; i++)
    {
        SkyLayer layer = data.sky.layers[i];
        if (layer.kind == layer_atmosphere)
            through *= atmosphereTransmittance(data.sky.atmosphere, direction);
        else if (layer.kind == layer_image)
            through *= 1.0 - layer.opacity;
        else if (layer.kind == layer_clouds)
            through *= cloudMean(layer).x;
    }
    return through;
}

// How much light the clouds from layer `first` on let straight through.
float cloudsThrough(SkyData* data, uint first)
{
    float through = 1.0;
    for (uint i = first; i < data.sky.count; i++)
    {
        if (data.sky.layers[i].kind == layer_clouds)
            through *= cloudMean(data.sky.layers[i]).x;
    }
    return through;
}

static const uint light_threads = 256;
static const uint light_samples = 8;
// How many times farther apart than the light's samples the texels it reads
// from images are: 1.5 mip levels, where a sun counts within 5% however turned.
static const float light_texel_spacings = 2.83;
groupshared float3 light_sums[light_threads][4];

// The sky's light without the suns' discs as L1 spherical harmonics, for
// `SkyLight`, with the soft suns' added, and each other sun's light reaching
// the ground: one group, each thread taking a few directions.
[shader("compute")]
[numthreads(light_threads, 1, 1)]
void computeLight(uint3 thread : SV_GroupThreadID)
{
    SkyData* data = constants.sky;
    static const uint count = light_threads * light_samples;
    // Each sample stands for the sky around it, so images are read from a
    // level whose texels are wider than the samples are apart: a small
    // bright sun is then neither missed nor overcounted. Texels as wide as
    // that distance would let a sun's light swing by half as the image turns.
    float footprint = light_texel_spacings * sqrt(4.0 * pi / float(count));
    float3 sums[4] = { float3(0.0), float3(0.0), float3(0.0), float3(0.0) };
    for (uint s = 0; s < light_samples; s++)
    {
        float3 direction = sphereDirection(thread.x * light_samples + s, count);
        float3 light = skyLight(data, direction, false, footprint);
        sums[0] += light;
        sums[1] += light * direction.x;
        sums[2] += light * direction.y;
        sums[3] += light * direction.z;
    }
    for (uint k = 0; k < 4; k++)
        light_sums[thread.x][k] = sums[k];
    for (uint width = light_threads / 2; width > 0; width /= 2)
    {
        GroupMemoryBarrierWithGroupSync();
        if (thread.x < width)
        {
            for (uint k = 0; k < 4; k++)
                light_sums[thread.x][k] += light_sums[thread.x + width][k];
        }
    }
    if (thread.x != 0)
        return;
    // Projected on Y00 = 0.282095 and Y1 = 0.488603 * axis, then multiplied
    // back by the same factors, so `SkyLight` holds the light itself.
    float solid_angle = 4.0 * pi / float(count);
    data.light.ambient = float4(light_sums[0][0] * solid_angle * 0.282095 * 0.282095, 0.0);
    for (uint axis = 0; axis < 3; axis++)
        data.light.directional[axis] = float4(light_sums[0][axis + 1] * solid_angle * 0.488603 * 0.488603, 0.0);
    uint suns = 0;
    float baked_through = data.sky.is_baked != 0 ? cloudsThrough(data, 0) : 1.0;
    for (uint i = 0; i < data.sky.count; i++)
    {
        SkyLayer layer = data.sky.layers[i];
        if (layer.kind != layer_sun)
            continue;
        float3 light = layer.color * transmittanceBetween(data, i + 1, data.sky.count, layer.direction);
        if (layer.baked != 0)
            baked_through = cloudsThrough(data, i + 1);
        if (layer.use == use_soft)
        {
            data.light.ambient.rgb += light * 0.282095 * 0.282095;
            for (uint axis = 0; axis < 3; axis++)
                data.light.directional[axis].rgb += light * (layer.direction[axis] * 0.488603 * 0.488603);
            continue;
        }
        float shadow_slot = layer.use >= use_first_shadowed ? float(layer.use - use_first_shadowed + 1) : 0.0;
        data.light.suns[suns].light = float4(light, shadow_slot);
        data.light.suns[suns].direction = float4(layer.direction, layer.sun_cos_radius);
        suns++;
    }
    data.light.sun_count = suns;
    data.light.baked_through = baked_through;
    data.light.share = data.sky.is_baked != 0 ? 1.0 - baked_through : 1.0;
}

// From -1 to 1, by whole `n` and `seed`.
float boltRandom(float n, float seed)
{
    return 2.0 * frac(sin(n * 127.1 + seed * 0.3183) * 43758.5453) - 1.0;
}

// How far to the side a bolt is where it came the share `down` of its way, in lengths of it.
float boltSide(float down, float seed)
{
    float side = 0.0;
    float reach = 0.075;
    float bends = 5.0;
    for (uint octave = 0; octave < 4; octave++)
    {
        float at = down * bends;
        side += reach * lerp(boltRandom(floor(at), seed + float(octave) * 31.0), boltRandom(floor(at) + 1.0, seed + float(octave) * 31.0), frac(at));
        reach *= 0.42;
        bends *= 2.7;
    }
    return side;
}

// How bright a line `half_width` wide is `off` from its middle, with a glow, where a pixel is `pixel` wide.
float boltLine(float off, float half_width, float pixel)
{
    float core = saturate((half_width - off) / pixel + 0.5) * min(2.0 * half_width / pixel, 1.0);
    return core + 0.12 * exp(-off / (14.0 * half_width));
}

// The bolt of lightning along `direction`, seen in pixels `footprint` radians wide.
float3 boltLight(SkyLight light, float3 direction, float footprint)
{
    if (light.flash.w <= 0.0 || direction.y <= 0.0)
        return float3(0.0);
    static const uint branches = 4;
    float3 to = light.flash_direction.xyz;
    float2 ahead = normalize(to.xz);
    float along = dot(direction.xz, ahead);
    if (along <= 0.0)
        return float3(0.0);
    // Angles from where it hits the ground.
    float aside = atan2(direction.x * ahead.y - direction.z * ahead.x, along) * length(direction.xz);
    float height = asin(direction.y);
    float top = asin(to.y);
    // What is high up is near.
    float half_width = 0.0008 + 0.0022 * top;
    float down = 1.0 - height / top;
    if (down < 0.0 || abs(aside) > 0.6 * top)
        return float3(0.0);
    float seed = light.flash_direction.w;
    // It comes out of the clouds.
    float shown = smoothstep(0.0, 0.12, down);
    float sum = boltLine(abs(aside - top * boltSide(down, seed)) * 0.8, half_width, footprint);
    for (uint i = 0; i < branches; i++)
    {
        float branch = seed + 101.0 * float(i + 1);
        float from = 0.1 + 0.6 * abs(boltRandom(1.0, branch));
        float reach = 0.15 + 0.2 * abs(boltRandom(2.0, branch));
        float past = down - from;
        if (past < 0.0 || past > reach)
            continue;
        float lean = 0.7 * boltRandom(3.0, branch);
        float side = boltSide(from, seed) + lean * past + 0.6 * (boltSide(down, branch) - boltSide(from, branch));
        sum += 0.45 * (1.0 - past / reach) * boltLine(abs(aside - top * side) * 0.8, 0.6 * half_width, footprint);
    }
    return 14.0 * light.flash.w * shown * sum * float3(0.86, 0.9, 1.0);
}

struct SkyVertex
{
    float4 position : SV_Position;
    // Clip-space xy, interpolated to each pixel.
    float2 ndc : TEXCOORD0;
};

// One triangle over the whole target, at the farthest depth.
[shader("vertex")]
SkyVertex vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    float2 ndc = float2(vertex_index == 1 ? 3.0 : -1.0, vertex_index == 2 ? 3.0 : -1.0);
    SkyVertex output;
    output.position = float4(ndc, 0.0, 1.0);
    output.ndc = ndc;
    return output;
}

[shader("fragment")]
float4 fragmentMain(SkyVertex v) : SV_Target
{
    Scene* scene = constants.scene;
    float3 view_direction = float3(v.ndc / scene.projection_scale, 1.0);
    float3 direction = normalize(mul((float3x3)scene.view, view_direction));
    float footprint = max(length(ddx(direction)), length(ddy(direction)));
    float3 light = skyLight(constants.sky, direction, true, footprint) + boltLight(constants.sky.light, direction, footprint);
    return float4(min(light, half_float_max_sky) * scene.brightness, 1.0);
}

// The largest value an `hdr` target holds.
static const float half_float_max_sky = 65504.0;
