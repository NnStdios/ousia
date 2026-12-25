// The parts of a material only some have, read through the push
// constants' `sections` pointer; see src/renderer/vulkan/MaterialSections.zig.

// Must match `Glass` in src/renderer/vulkan/MaterialSections.zig.
public struct Glass
{
    // x, y, width, height of the scene in the target, as `vk.Viewport` has them.
    public float4 viewport;
    public float2 inverse_size;
    // A layer's depth d is stored as depth_min + d * depth_scale.
    public float depth_min;
    public float depth_scale;
    // Slots in `textures`.
    public uint behind;
    public uint behind_depth;
    public uint back;
    public float behind_last_level;
    // x0, y0, x1, y1 in pixels: where the back faces are.
    public float4 rect;
    // Wavelengths dispersive glass is followed at; 1 disperses nothing.
    public uint spectrum_samples;
    // Across the piece drawn, its box's diagonal, in metres; 0 keeps its
    // every `GlassDetail` part at any distance.
    public float piece_size;
    // Past this view depth, m, glass over `rect` was drawn before this.
    public float far;
    // Slot of how much of each smaller level of `behind` is left in it, from its second on; 0 for all.
    public uint coverage;
    // For glass tinting what is behind it: the box it is in, as its middle and
    // the way from there to each face's middle. All zero for no box.
    public float4 box_center;
    public float4 box_axes[3];
    // Where each step of `GlassDetail` starts giving its part up, in
    // apparent metres, and one over the distance it takes: dispersion,
    // trace, refraction, unused. Off steps start too far to reach.
    public float4 detail_start;
    public float4 detail_inverse_fade;
};

// Which fragments a transparent draw keeps, by depth images: slots in
// `textures`, 0 for none. Must match `Peel` in src/renderer/vulkan/MaterialSections.zig.
public struct Peel
{
    // Only fragments nearer than this are kept.
    public uint farther;
    // Only fragments farther than this are kept.
    public uint nearer;
    // Only fragments at this depth are kept.
    public uint layer;
    // Only fragments not hidden by the scene's depth are kept.
    public uint scene;
};

// Must match `MaterialSections` in src/renderer/vulkan/MaterialSections.zig.
public struct Sections
{
    // Colour, weight.
    public float4 transmission;
    // Scatter colour, anisotropy.
    public float4 scatter;
    // Depth, dispersion scale, Abbe number.
    public float3 detail;
    public uint bits;
    public uint images[4];
    public Glass glass;
    public Peel peel;
    public Layers layers;
    public Subsurface subsurface;
    // The horizons' images, even in the low 16 bits and odd in the high; see `Relief`.
    public uint relief;
    // The flat sides of a closed convex piece of glass, in the world: outward normal, and how far along it.
    public uint flat_side_count;
    public float4* flat_sides;
};

// Must match `Bits` in src/renderer/vulkan/MaterialSections.zig.
public static const uint bit_thin_walled = 1;
public static const uint weight_channel = 1;
public static const uint depth_channel = 3;
public static const uint scatter_anisotropy_channel = 5;
public static const uint dispersion_scale_channel = 7;
public static const uint abbe_number_channel = 9;

// Indices of `Sections.images`.
public static const uint weight_image = 0;
public static const uint color_image = 1;
public static const uint depth_image = 2;
public static const uint scatter_image = 3;
public static const uint scatter_anisotropy_image = 4;
public static const uint dispersion_scale_image = 5;
public static const uint abbe_number_image = 6;

// The coat, fuzz, and thin film; see `Surface`. Must match `Layers` in src/renderer/vulkan/MaterialSections.zig.
public struct Layers
{
    // Colour, weight.
    public float4 coat;
    // Roughness, anisotropy, IOR, darkening.
    public float4 coat_detail;
    // Colour, weight.
    public float4 fuzz;
    // Fuzz roughness; thin film weight, thickness in micrometres, and IOR.
    public float4 film;
    // The coat tangent's turn as cosine and sine.
    public float2 coat_turn;
    public float coat_normal_scale;
    public uint bits;
    public uint images[8];
};

// Must match `LayerBits` in src/renderer/vulkan/MaterialSections.zig: each value's channel.
public static const uint coat_weight_channel = 0;
public static const uint coat_roughness_channel = 2;
public static const uint coat_anisotropy_channel = 4;
public static const uint coat_ior_channel = 6;
public static const uint coat_darkening_channel = 8;
public static const uint fuzz_weight_channel = 10;
public static const uint fuzz_roughness_channel = 12;
public static const uint film_weight_channel = 14;
public static const uint film_thickness_channel = 16;
public static const uint film_ior_channel = 18;

// Indices of `Layers.images`; must match `LayerImages` in src/renderer/vulkan/MaterialSections.zig.
public static const uint coat_weight_image = 0;
public static const uint coat_color_image = 1;
public static const uint coat_roughness_image = 2;
public static const uint coat_anisotropy_image = 3;
public static const uint coat_ior_image = 4;
public static const uint coat_darkening_image = 5;
public static const uint coat_normal_image = 6;
public static const uint coat_tangent_image = 7;
public static const uint fuzz_weight_image = 8;
public static const uint fuzz_color_image = 9;
public static const uint fuzz_roughness_image = 10;
public static const uint film_weight_image = 11;
public static const uint film_thickness_image = 12;
public static const uint film_ior_image = 13;

// Light scattered inside; see `Surface`. Must match `Subsurface` in src/renderer/vulkan/MaterialSections.zig.
public struct Subsurface
{
    // Colour, weight.
    public float4 color;
    // Each colour's share of the radius, and the radius, m.
    public float4 radius;
    public float anisotropy;
    public uint bits;
    public uint padding[2];
    public uint images[4];
};

// Must match `SubsurfaceBits` in src/renderer/vulkan/MaterialSections.zig: each value's channel.
public static const uint subsurface_weight_channel = 0;
public static const uint subsurface_radius_channel = 2;
public static const uint subsurface_anisotropy_channel = 4;

// Indices of `Subsurface.images`; must match `SubsurfaceImages` in src/renderer/vulkan/MaterialSections.zig.
public static const uint subsurface_weight_image = 0;
public static const uint subsurface_color_image = 1;
public static const uint subsurface_radius_image = 2;
public static const uint subsurface_radius_scale_image = 3;
public static const uint subsurface_anisotropy_image = 4;
