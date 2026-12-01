// C entry points into tinybvh, whose API is C++, for tools/assetc/Bvh.zig.
// A built tree is read-only, so any number of threads may trace it at once.

// The plain binary tree with the watertight triangle test: the faster
// 4-wide tree's SIMD test lets rays slip through edges shared by two
// triangles, which leaked light through quad diagonals in the baker's tests.
#define WATERTIGHT_TRITEST
#define TINYBVH_IMPLEMENTATION
#include "tiny_bvh.h"

struct OusiaBvhHit {
    float t;
    uint32_t triangle;
};

// Builds a tree over `triangle_count` triangles, three vertices each, four
// floats per vertex (x, y, z, unused). `vertices` must outlive the tree.
extern "C" void *ousia_bvh_create(const float *vertices, uint32_t triangle_count)
{
    tinybvh::BVH *bvh = new tinybvh::BVH();
    bvh->Build(reinterpret_cast<const tinybvh::bvhvec4 *>(vertices), triangle_count);
    return bvh;
}

extern "C" void ousia_bvh_destroy(void *handle)
{
    delete static_cast<tinybvh::BVH *>(handle);
}

// The nearest triangle the ray hits before `t_max`, either side; false when none.
extern "C" bool ousia_bvh_intersect(const void *handle, const float *origin, const float *direction, float t_max, OusiaBvhHit *hit)
{
    tinybvh::Ray ray(tinybvh::bvhvec3(origin[0], origin[1], origin[2]), tinybvh::bvhvec3(direction[0], direction[1], direction[2]), t_max);
    static_cast<const tinybvh::BVH *>(handle)->Intersect(ray);
    if (!(ray.hit.t < t_max))
        return false;
    hit->t = ray.hit.t;
    hit->triangle = ray.hit.prim;
    return true;
}

// Whether any triangle lies on the ray before `t_max`.
extern "C" bool ousia_bvh_occluded(const void *handle, const float *origin, const float *direction, float t_max)
{
    tinybvh::Ray ray(tinybvh::bvhvec3(origin[0], origin[1], origin[2]), tinybvh::bvhvec3(direction[0], direction[1], direction[2]), t_max);
    return static_cast<const tinybvh::BVH *>(handle)->IsOccluded(ray);
}
