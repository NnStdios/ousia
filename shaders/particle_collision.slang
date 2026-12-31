// How particles stop at, bounce off, and slide along what is around them,
// as functions of plain data like `particle_model`. A particle is a point,
// and only ever moves along a path tested against the map, so however long
// a frame is, it is never found behind a wall.

import particle_model;

// How far from a surface particles stop, metres. One this far behind a
// surface is still held by it, so rounding lets nothing through.
static const float skin = 0.001;
// How far past a triangle's edges it still stops particles, metres, so none
// slip between two that share an edge.
static const float seam = 1e-4;
// Cells of a grid one path looks into. Past them the particle waits for the next frame.
static const uint path_cells_max = 32;
// Surfaces a particle meets in one frame. At the last it waits for the next
// frame, going along with a shape so as not to end up in it.
static const uint hits_max = 4;
// Slower than this against a surface a particle rests on it, metres per second.
static const float rest_speed = 0.05;

// Must match `Cell` in src/renderer/CollisionGrid.zig.
public struct CollisionCell
{
    // Of its run of references; in an empty cell, how many cells away the
    // nearest that is not empty is.
    public uint first;
    public uint count;
};

// Must match `Triangle` in src/renderer/CollisionGrid.zig.
public struct CollisionTriangle
{
    public float3 corner;
    public float normal_x;
    public float3 edge_b;
    public float normal_y;
    public float3 edge_c;
    public float normal_z;

    // Out of the solid: only paths against it hit.
    public float3 normal() { return float3(normal_x, normal_y, normal_z); }
};

// A grid of triangles. Must match `GpuGrid` in
// src/renderer/vulkan/ParticleCollisions.zig.
public struct CollisionGrid
{
    public CollisionCell* cells;
    public uint* references;
    public CollisionTriangle* triangles;
    public float cell_size;
    public uint padding;
    public float3 low;
    public uint padding_2;
    // All 0 when it holds no triangles.
    public uint3 counts;
    public uint padding_3;
};

public static const uint shape_sphere = 0;
public static const uint shape_box = 1;
// Above `shape_box`, `form` less this is its grid: never the first, which is the map's.
public static const uint shape_grid = 1;

// Something that moves. Must match `GpuShape` in src/renderer/ParticleShapes.zig.
public struct CollisionShape
{
    // Its rotations and places at the start and the end of the frame's motion.
    public float4 rotation_before;
    public float4 rotation;
    public float3 position_before;
    public uint form;
    public float3 position;
    public float padding;
    // Half its size; a sphere's radius in x.
    public float3 half_size;
    public float padding_2;
    // A ball holding all of it all along.
    public float3 middle;
    public float reach;
};

// Must match `GpuWorld` in src/renderer/vulkan/ParticleCollisions.zig.
public struct ParticleWorld
{
    // The first holds what never moves, in world space.
    public CollisionGrid* grids;
    public CollisionShape* shapes;
    public uint shape_count;
    // How long the shapes take from their start to their end.
    public float seconds;
};

// How far a path goes before something stops it.
public struct PathEnd
{
    // Of the path, 0 to 1; where the particle is to stop, `skin` before the surface.
    public float share;
    public bool hit;
    // Of what it hits.
    public float3 normal;
    // How much farther off the surface it belongs, metres.
    public float lift;
};

PathEnd freePath()
{
    return { 1.0, false, float3(0.0), 0.0 };
}

// Whether the path from `from` along `path` goes through `triangle` from its
// front, or `either_side`, sooner than `share`, which it then sets, `end` with it.
bool crossTriangle(CollisionTriangle triangle, float3 from, float3 path, bool either_side, inout float share, inout PathEnd end)
{
    float3 normal = triangle.normal();
    float height = dot(normal, from - triangle.corner);
    float approach = -dot(normal, path);
    if (either_side && approach < 0.0)
    {
        height = -height;
        approach = -approach;
        // One held by the surface leaves it.
        if (height <= skin)
            return false;
    }
    if (approach <= 0.0 || height >= approach || height < -skin)
        return false;
    float crossing = max(height, 0.0) / approach;
    if (crossing >= share)
        return false;
    float3 at = from + path * crossing - triangle.corner;
    // Twice the areas facing each corner: over an edge's length, how far inside that edge.
    float facing_b = dot(normal, cross(at, triangle.edge_c));
    float facing_c = dot(normal, cross(triangle.edge_b, at));
    float facing_a = dot(normal, cross(triangle.edge_b, triangle.edge_c)) - facing_b - facing_c;
    if (facing_b < -seam * length(triangle.edge_c) || facing_c < -seam * length(triangle.edge_b) || facing_a < -seam * length(triangle.edge_c - triangle.edge_b))
        return false;
    share = crossing;
    end = { max(height - skin, 0.0) / approach, true, normal, max(skin - height, 0.0) };
    return true;
}

// Where the path from `from` along `path` first meets a triangle of `grid`
// from its front, or from `either_side`.
public PathEnd traceGrid(CollisionGrid grid, float3 from, float3 path, bool either_side = false)
{
    PathEnd end = freePath();
    if (grid.counts.x == 0)
        return end;
    // In cells. No axis stands still, so that nothing is divided by 0.
    float3 start = (from - grid.low) / grid.cell_size;
    float3 along = path / grid.cell_size;
    along = select(abs(along) < 1e-9, float3(1e-9), along);
    float3 per_cell = 1.0 / along;
    float3 to_low = -start * per_cell;
    float3 to_high = (float3(grid.counts) - start) * per_cell;
    float3 entries = min(to_low, to_high);
    float3 exits = max(to_low, to_high);
    float share = max(0.0, max(entries.x, max(entries.y, entries.z)));
    float last = min(1.0, min(exits.x, min(exits.y, exits.z)));
    if (share > last)
        return end;

    int3 cells_last = int3(grid.counts) - 1;
    int3 step = int3(sign(along));
    int3 cell = clamp(int3(floor(start + along * share)), int3(0), cells_last);
    float along_length = length(along);
    float nearest = 1.0;
    for (uint i = 0; i < path_cells_max; i++)
    {
        CollisionCell found = grid.cells[(uint(cell.z) * grid.counts.y + uint(cell.y)) * grid.counts.x + uint(cell.x)];
        if (found.count == 0 && found.first > 1)
        {
            share += float(found.first - 1) / along_length;
            if (share >= last)
                return end;
            cell = clamp(int3(floor(start + along * share)), int3(0), cells_last);
            continue;
        }
        for (uint j = 0; j < found.count; j++)
            crossTriangle(grid.triangles[grid.references[found.first + j]], from, path, either_side, nearest, end);
        float3 leaves = (float3(cell + max(step, int3(0))) - start) * per_cell;
        share = min(leaves.x, min(leaves.y, leaves.z));
        // Whatever the later cells hold is farther.
        if (share >= last || (end.hit && nearest <= share))
            return end;
        if (leaves.x == share)
            cell.x += step.x;
        else if (leaves.y == share)
            cell.y += step.y;
        else
            cell.z += step.z;
        if (any(cell < int3(0)) || any(cell > cells_last))
            return end;
    }
    // Something may be in the cells not looked into, also before a hit past
    // them on a triangle that reaches back to those that were.
    if (!end.hit || nearest > share)
    {
        end = freePath();
        end.share = max(share, 0.0);
    }
    return end;
}

float3 rotate(float4 rotation, float3 v)
{
    float3 twice = 2.0 * cross(rotation.xyz, v);
    return v + rotation.w * twice + cross(rotation.xyz, twice);
}

struct ShapePose
{
    float4 rotation;
    float3 position;

    float3 apply(float3 point) { return rotate(rotation, point) + position; }
    float3 unapply(float3 point) { return rotate(float4(-rotation.xyz, rotation.w), point - position); }
};

// Where `shape` is `share` of the way through its motion.
ShapePose poseAt(CollisionShape shape, float share)
{
    return { normalize(lerp(shape.rotation_before, shape.rotation, share)), lerp(shape.position_before, shape.position, share) };
}

// The end of a path starting `height` off a surface, no farther than `skin`,
// or behind it: held if it goes against `normal`, or was behind.
PathEnd holdPath(float height, float3 normal, float3 path)
{
    if (dot(path, normal) >= 0.0 && height >= 0.0)
        return freePath();
    return { 0.0, true, normal, skin - height };
}

PathEnd traceSphere(float radius, float3 from, float3 path)
{
    float distance = length(from);
    if (distance <= radius + skin)
        return holdPath(distance - radius, distance > 0.0 ? from / distance : float3(0.0, 1.0, 0.0), path);
    PathEnd end = freePath();
    float outer = radius + skin;
    float along = -dot(from, path);
    float length_squared = dot(path, path);
    float under = along * along - length_squared * (distance * distance - outer * outer);
    if (along <= 0.0 || under < 0.0)
        return end;
    float share = (along - sqrt(under)) / length_squared;
    if (share >= 1.0)
        return end;
    return { share, true, normalize(from + path * share), 0.0 };
}

PathEnd traceBox(float3 half_size, float3 from, float3 path)
{
    float3 side = select(from < 0.0, float3(-1.0), float3(1.0));
    float3 heights = abs(from) - half_size;
    float height = max(heights.x, max(heights.y, heights.z));
    if (height <= skin)
        return holdPath(height, heights.x == height ? float3(side.x, 0.0, 0.0) : heights.y == height ? float3(0.0, side.y, 0.0) : float3(0.0, 0.0, side.z), path);
    // Entered last through the side facing the path's start.
    float3 along = select(abs(path) < 1e-9, float3(1e-9), path);
    float3 entries = (-sign(along) * (half_size + skin) - from) / along;
    float3 exits = (sign(along) * (half_size + skin) - from) / along;
    float share = max(entries.x, max(entries.y, entries.z));
    if (share < 0.0 || share >= 1.0 || share > min(exits.x, min(exits.y, exits.z)))
        return freePath();
    float3 normal = entries.x == share ? float3(-sign(along.x), 0.0, 0.0) : entries.y == share ? float3(0.0, -sign(along.y), 0.0) : float3(0.0, 0.0, -sign(along.z));
    return { share, true, normal, 0.0 };
}

// `path` against `shape`, both in the shape's own space.
PathEnd traceShape(CollisionGrid* grids, CollisionShape shape, float3 from, float3 path)
{
    if (shape.form == shape_sphere)
        return traceSphere(shape.half_size.x, from, path);
    if (shape.form == shape_box)
        return traceBox(shape.half_size, from, path);
    return traceGrid(grids[shape.form - shape_grid], from, path);
}

// Whether the path from `from` along `path` comes near `shape` at all.
bool nearsShape(CollisionShape shape, float3 from, float3 path)
{
    float3 toward = shape.middle - from;
    float3 off = toward - path * saturate(dot(toward, path) / max(dot(path, path), 1e-12));
    return dot(off, off) < shape.reach * shape.reach;
}

// The velocity a particle leaves a surface with that itself moves at
// `surface`, having met it no slower than resting if under `rest`.
float3 bounceOff(float3 velocity, float3 surface, float3 normal, ParticleKind kind, float rest)
{
    float3 relative = velocity - surface;
    float against = -dot(relative, normal);
    if (against <= 0.0)
        return velocity;
    float3 sliding = relative + normal * against;
    float rebound = against > rest ? against * kind.bounce : 0.0;
    float speed = length(sliding);
    float kept = max(speed - kind.friction * (against + rebound), 0.0);
    return surface + sliding * (speed > 0.0 ? kept / speed : 0.0) + normal * rebound;
}

// Puts a particle that met a shape with `left` seconds of the frame to go
// back on its surface, as far as the map allows, for a turning shape's
// surface does not move straight. With `stays` it goes with the surface to
// the frame's end. Turns `normal` to world space, and returns the velocity
// of the surface there until the frame's end.
float3 meetShape(inout float3 position, inout float3 normal, ParticleWorld world, uint index, float left, float lift, bool stays)
{
    CollisionShape shape = world.shapes[index];
    ShapePose now = poseAt(shape, world.seconds > 0.0 ? saturate(1.0 - left / world.seconds) : 1.0);
    ShapePose last = poseAt(shape, 1.0);
    float3 at = now.unapply(position) + normal * lift;
    normal = rotate(now.rotation, normal);
    float3 onto = (stays ? last : now).apply(at) - position;
    if (dot(onto, onto) > 1e-10)
        position += onto * traceGrid(world.grids[0], position, onto).share;
    return left > 1e-6 ? (last.apply(at) - now.apply(at)) / left : float3(0.0);
}

// Steeper than this, as how much it faces up or down, a surface is a wall.
static const float wall_level = 0.6;

// As `traceGrid`, for a particle that stops `off` metres before walls.
PathEnd traceBefore(CollisionGrid map, float3 from, float3 path, float off)
{
    PathEnd end = traceGrid(map, from, path);
    float far = length(path);
    if (off <= 0.0 || far <= 0.0)
        return end;
    float3 ahead = path * (1.0 + off / far);
    PathEnd wall = traceGrid(map, from, ahead);
    float share = max(wall.share * (1.0 + off / far) - off / far, 0.0);
    if (!wall.hit || abs(wall.normal.y) > wall_level || share >= end.share)
        return end;
    return { share, true, wall.normal, 0.0 };
}

// Whether anything solid may be nearer to `at` than `radius`.
public bool nearsSolid(ParticleWorld world, float3 at, float radius)
{
    for (uint i = 0; i < world.shape_count; i++)
    {
        if (distance(world.shapes[i].middle, at) < world.shapes[i].reach + radius)
            return true;
    }
    CollisionGrid map = world.grids[0];
    if (map.counts.x == 0)
        return false;
    int3 cell = clamp(int3(floor((at - map.low) / map.cell_size)), int3(0), int3(map.counts) - 1);
    CollisionCell found = map.cells[(uint(cell.z) * map.counts.y + uint(cell.y)) * map.counts.x + uint(cell.x)];
    return found.count > 0 || (float(found.first) - 1.0) * map.cell_size < radius;
}

// What is on a floor is hidden from below by it alone, and is only not to show under it: how much farther than it such paths go.
static const float floor_slack = 1.3;

// How much of the path from `from` along `path` is free of what is solid, as shapes are at their end.
public float freeShare(ParticleWorld world, float3 from, float3 path)
{
    PathEnd end = traceGrid(world.grids[0], from, path);
    float share = end.hit && end.normal.y > wall_level ? min(end.share * floor_slack, 1.0) : end.share;
    for (uint i = 0; i < world.shape_count; i++)
    {
        CollisionShape shape = world.shapes[i];
        if (!nearsShape(shape, from, path))
            continue;
        ShapePose pose = poseAt(shape, 1.0);
        float3 start = pose.unapply(from);
        share = min(share, traceShape(world.grids, shape, start, pose.unapply(from + path) - start).share);
    }
    return share;
}

// Has a particle just born at `origin` start no farther out than what is solid lets it.
public void startBefore(inout ParticleState particle, ParticleWorld world, float3 origin)
{
    float3 out_ = particle.position - origin;
    if (dot(out_, out_) <= 0.0)
        return;
    float share = traceGrid(world.grids[0], origin, out_).share;
    for (uint i = 0; i < world.shape_count; i++)
    {
        CollisionShape shape = world.shapes[i];
        if (!nearsShape(shape, origin, out_))
            continue;
        ShapePose pose = poseAt(shape, 1.0);
        float3 from = pose.unapply(origin);
        share = min(share, traceShape(world.grids, shape, from, pose.unapply(particle.position) - from).share);
    }
    particle.position = origin + out_ * share;
}

// Steps a particle of a kind that collides, by `seconds`, up to when the
// shapes of `world` are at their end, in air that moves at `air`. One that
// the map holds as hard as it is pushed lies still, unturned, until a shape
// meets it.
public void stepCollidingParticle(inout ParticleState particle, ParticleKind kind, ParticleWorld world, float seconds, float3 air = float3(0.0))
{
    if ((particle.kind & particle_resting) != 0)
        particle.age += seconds;
    else
    {
        float rotation = particle.rotation;
        ageParticle(particle, kind.gravity, kind.drag, seconds, air);
        if ((particle.kind & particle_landed) != 0)
            particle.rotation = rotation;
    }
    // What a frame's gravity alone gives a particle at rest must not make it bounce.
    float rest = rest_speed + abs(kind.gravity) * seconds;
    CollisionGrid map = world.grids[0];
    float left = seconds;
    for (uint i = 0; i < hits_max; i++)
    {
        float3 path = particle.velocity * left;
        PathEnd end = freePath();
        if (dot(path, path) > 0.0)
            end = traceBefore(map, particle.position, path, kind.standoff * particleSize(particle));
        float shapes_share = world.seconds > 0.0 ? saturate(1.0 - left / world.seconds) : 1.0;
        uint hit_shape = world.shape_count;
        for (uint j = 0; j < world.shape_count; j++)
        {
            CollisionShape shape = world.shapes[j];
            if (!nearsShape(shape, particle.position, path))
                continue;
            float3 from = poseAt(shape, shapes_share).unapply(particle.position);
            float3 to = poseAt(shape, 1.0).unapply(particle.position + path);
            PathEnd found = traceShape(world.grids, shape, from, to - from);
            if (!found.hit || found.share > end.share)
                continue;
            end = found;
            hit_shape = j;
        }
        particle.position += path * end.share;
        left -= left * end.share;
        if (!end.hit)
            return;
        particle.kind &= ~(particle_resting | particle_standing);
        float3 surface = float3(0.0);
        float3 normal = end.normal;
        bool pressed = hit_shape == world.shape_count && -dot(particle.velocity, normal) <= rest;
        if (hit_shape < world.shape_count)
            surface = meetShape(particle.position, normal, world, hit_shape, left, end.lift, i + 1 == hits_max);
        particle.velocity = bounceOff(particle.velocity, surface, normal, kind, rest);
        if (hit_shape < world.shape_count && all(particle.velocity == surface))
            particle.kind |= particle_landed;
        // Weather stays where it lands, also when the wind does not press it on there.
        if ((pressed || (kind.weather != 0 && hit_shape == world.shape_count)) && all(particle.velocity == 0.0))
        {
            particle.kind |= particle_resting | (normal.y > 0.5 ? particle_standing : 0);
            return;
        }
    }
}

// Whether the path from `from` along `path` comes out of the solid parts of
// `map`, as from above a ceiling into the room below.
public bool leavesSolid(CollisionGrid map, float3 from, float3 path)
{
    PathEnd end = traceGrid(map, from, path, true);
    return end.hit && dot(end.normal, path) > 0.0;
}

// Parts of a long path looked into one after the other by `isCovered`.
static const uint cover_paths_max = 16;

// Whether something is between `position` and the open sky, back along
// `velocity`, or straight up if that does not fall. Maps leave out what nobody
// sees, such as the top of a ceiling with solid above it, so surfaces cover
// from behind too.
public bool isCovered(ParticleWorld world, float3 position, float3 velocity)
{
    CollisionGrid map = world.grids[0];
    float height = map.low.y + float(map.counts.y) * map.cell_size - position.y;
    if (map.counts.x == 0 || height <= 0.0)
        return false;
    // Flatter than this it is taken as straight, for paths would never end.
    float3 down = velocity.y < -0.05 * length(velocity) ? velocity / -velocity.y : float3(0.0, -1.0, 0.0);
    float3 path = down * height;
    float3 from = position - path;
    for (uint i = 0; i < world.shape_count; i++)
    {
        CollisionShape shape = world.shapes[i];
        if (!nearsShape(shape, from, path))
            continue;
        ShapePose pose = poseAt(shape, 1.0);
        float3 start = pose.unapply(from);
        if (traceShape(world.grids, shape, start, pose.unapply(position) - start).hit)
            return true;
    }
    for (uint i = 0; i < cover_paths_max; i++)
    {
        PathEnd end = traceGrid(map, from, path, true);
        if (end.hit)
            return true;
        if (end.share >= 1.0)
            return false;
        from += path * end.share;
        path *= 1.0 - end.share;
    }
    return true;
}
