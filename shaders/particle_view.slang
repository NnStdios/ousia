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
    // Depths of the surfaces particles go between, far to near.
    float* boundaries;
    uint boundary_count;
    uint padding;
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
    ParticleCounters* counters;
    Viewpoint* viewpoint;
    uint* keys;
    // Particles' slots in the pool.
    uint* values;
    // Particles in each gap between boundaries; 0 before and after a scene.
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
    if (isParticleDead(particle))
        return;
    float radius = particleRadius(particleSize(particle));
    float4 position = float4(particle.position, 1.0);
    for (uint i = 0; i < 5; i++)
    {
        if (dot(view_pass.viewpoint.planes[i], position) < -radius)
            return;
    }
    float depth = dot(view_pass.viewpoint.depth, position);
    uint gap = particleGap(view_pass.viewpoint.boundaries, view_pass.viewpoint.boundary_count, depth);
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
    for (uint gap = 0; gap <= view_pass.viewpoint.boundary_count; gap++)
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
