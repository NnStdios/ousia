// The particles one scene shows, each with a key that sorts it into the
// scene's transparent things, far to near. `ParticleView` runs it, then
// `particle_sort.slang` on what it wrote.

import particle_model;
import particle_sort_counts;

// Must match `Viewpoint` in src/renderer/vulkan/ParticleView.zig.
struct Viewpoint
{
    // Facing inward.
    float4 planes[5];
    // Gives the depth along the view direction, metres.
    float4 depth;
    // Give clip space's x and y, whose w is the depth.
    float4 clip_x;
    float4 clip_y;
    // How much of clip space's x and y a metre facing the camera takes.
    float2 clip_scale;
    uint boundary_count;
    uint crossing_count;
    // Depths of the surfaces particles go between, far to near.
    float* boundaries;
    // Groups of surfaces particles cross, far to near.
    ParticleCrossing* crossings;
};

// Must match `vk.DrawIndirectCommand`.
struct DrawArguments
{
    uint vertex_count;
    uint instance_count;
    uint first_vertex;
    uint first_instance;
};

// Must match `Constants` in src/renderer/vulkan/ParticleView.zig.
struct ViewConstants
{
    ParticleState* particles;
    uint* alive;
    ParticleKind* kinds;
    ParticleCounters* counters;
    Viewpoint* viewpoint;
    uint* keys;
    // Particles' slots in the pool.
    uint* values;
    // Particles in each gap: those between boundaries, then those of the
    // crossings; 0 before and after a scene.
    uint* gap_counts;
    SortCounts* sort;
    // One for each gap.
    DrawArguments* draws;
};

[[vk::push_constant]]
ConstantBuffer<ViewConstants> view_pass;

[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void view(uint3 thread : SV_DispatchThreadID)
{
    if (thread.x >= view_pass.counters.alive)
        return;
    uint slot = view_pass.alive[thread.x];
    ParticleState particle = view_pass.particles[slot];
    // One may be born and die within a long frame.
    if (isParticleDead(particle) || (particle.kind & particle_hidden) != 0)
        return;
    ParticleKind kind = view_pass.kinds[particleKind(particle)];
    float3 streak = particleStreak(particle, kind);
    float radius = particleRadius(particleSize(particle) * landedGrowth(particle, kind)) + length(streak);
    float4 position = float4(particleMiddle(particle) + streak, 1.0);
    for (uint i = 0; i < 5; i++)
    {
        if (dot(view_pass.viewpoint.planes[i], position) < -radius)
            return;
    }
    float depth = dot(view_pass.viewpoint.depth, position);
    uint boundary_count = view_pass.viewpoint.boundary_count;
    uint crossing_count = view_pass.viewpoint.crossing_count;
    float3 clip = float3(dot(view_pass.viewpoint.clip_x, position), dot(view_pass.viewpoint.clip_y, position), depth);
    uint crossing = particleCrossing(view_pass.viewpoint.crossings, crossing_count, clip, radius * view_pass.viewpoint.clip_scale);
    uint gap = crossing < crossing_count
        ? boundary_count + 1 + crossing
        : particleGap(view_pass.viewpoint.boundaries, boundary_count, depth);
    uint at;
    InterlockedAdd(view_pass.gap_counts[gap], 1);
    InterlockedAdd(view_pass.sort.appended, 1, at);
    view_pass.keys[at] = particleKey(gap, depth);
    view_pass.values[at] = slot;
}

// Works out the draw of each gap, and what the sort dispatches.
[shader("compute")]
[numthreads(1, 1, 1)]
void ranges()
{
    uint first = 0;
    uint gap_count = view_pass.viewpoint.boundary_count + 1 + view_pass.viewpoint.crossing_count;
    for (uint gap = 0; gap < gap_count; gap++)
    {
        uint count = view_pass.gap_counts[gap];
        view_pass.gap_counts[gap] = 0;
        DrawArguments arguments = { count * 6, 1, first * 6, 0 };
        view_pass.draws[gap] = arguments;
        first += count;
    }
    *view_pass.sort = sortCounts(first);
    view_pass.counters.visible += first;
}
