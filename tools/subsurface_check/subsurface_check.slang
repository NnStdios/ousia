// Runs the functions of `shaders/subsurface.slang` over cases from Zig,
// compiled to C++ by `shaderc --cpp` for `subsurface_check.zig`.

import subsurface;

// Must match `Case` in subsurface_check.zig.
struct Case
{
    float3 color;
    float3 mean_free_path;
    float anisotropy;
    // The slab's thickness, m; how far to the side, in d; how many bins past the nearest; or a cosine.
    float at;
    uint bins;
    float3 result;
};

RWStructuredBuffer<Case> cases;

[shader("compute")]
[numthreads(1, 1, 1)]
void checkSpread(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    cases[group.x].result = spreadOf(c.color, c.mean_free_path, c.anisotropy);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkThrough(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    cases[group.x].result = slabShares(c.color, c.mean_free_path, c.anisotropy, c.at).through;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkReturned(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    cases[group.x].result = slabShares(c.color, c.mean_free_path, c.anisotropy, c.at).returned;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkOutside(uint3 group : SV_GroupID)
{
    cases[group.x].result = spreadOutside(float3(cases[group.x].at));
}

// What the nearest of the blur's bins and the next `at` hold for colours of
// `color` times the widest d. An `anisotropy` of 1 goes through every other
// bin from the first past the nearest, and 2 from the second.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkShares(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    BinShares shares = binShares(c.bins, c.color, c.anisotropy == 0.0 ? Bins.all : c.anisotropy == 1.0 ? Bins.odd : Bins.even);
    float3 sum = shares.nearest;
    for (uint i = 0; i < uint(c.at); i++)
        sum += shares.next();
    cases[group.x].result = sum;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkWrapped(uint3 group : SV_GroupID)
{
    cases[group.x].result = wrappedCosine(cases[group.x].at, cases[group.x].color);
}

// `color` as the spreads, through packing and back.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkRatios(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    float widest = max(max(c.color.r, c.color.g), c.color.b);
    cases[group.x].result = unpackRatios(packRatios(c.color, widest));
}

// A sample `at` metres behind, `mean_free_path.x` beside, in a material of spreads `color`.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkSameSurface(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    cases[group.x].result = sameSurface(c.mean_free_path.x, c.at, surfaceFalloff(c.color));
}
