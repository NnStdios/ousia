// How much light ground fog adds and takes away along a ray. The fog lies in
// a box, its density `amount(x, z) * (1 - h)^2` with `h` from 0 at the floor
// to 1 at the top, so only `amount` has to be looked up, and what a step
// crosses follows from a formula: nothing is random and nothing shows bands.

// The fog's box, in the world, m.
public struct GroundFogBox
{
    public float3 low;
    // Light lost per metre in the thickest fog at the floor.
    public float density;
    public float3 high;
};

// Where the fog is thick and how it is lit, seen from above.
public interface IGroundFogField
{
    // The share of the thickest fog around `place` (world x and z), the mean
    // over about `width` metres.
    float amount(float2 place, float width);
    // The light the fog scatters there, already coloured.
    float3 light(float2 place);
};

// Of a ray, or a part of one.
public struct GroundFogSeen
{
    // Added by the fog.
    public float3 light;
    // The share of the light from behind that gets through.
    public float passed;
};

public GroundFogSeen noGroundFog()
{
    return { float3(0.0), 1.0 };
}

// `front` with `behind` seen through it.
public GroundFogSeen groundFogBehind(GroundFogSeen front, GroundFogSeen behind)
{
    return { front.light + front.passed * behind.light, front.passed * behind.passed };
}

// What blends over a scene already seen through all its fog shows of itself
// with `front`, the fog before it, where `color` is what it is without and
// premultiplied: what it hides of the scene, it hides of that fog too.
public float4 groundFogOver(GroundFogSeen front, float4 color)
{
    return float4(front.passed * color.rgb + color.a * front.light, color.a);
}

// The same for what adds `color` to the scene and multiplies that by `tint`.
public float3 groundFogOverTinted(GroundFogSeen front, float3 color, float3 tint)
{
    return front.passed * color + (1.0 - tint) * front.light;
}

// From where to where a ray from `origin` along `direction` is inside the
// box, in multiples of `direction`; nothing when the second is not larger.
public float2 groundFogSpan(GroundFogBox box, float3 origin, float3 direction)
{
    float3 safe = select(abs(direction) < 1e-7, 1e-7, direction);
    float3 to_low = (box.low - origin) / safe;
    float3 to_high = (box.high - origin) / safe;
    float3 enters = min(to_low, to_high);
    float3 leaves = max(to_low, to_high);
    return float2(max(max(enters.x, enters.y), max(enters.z, 0.0)), min(leaves.x, min(leaves.y, leaves.z)));
}

// Steps grow with distance from this far before the camera, m, as what is
// far away is small on the screen.
static const float step_growth_start = 2.0;

float profile(float height)
{
    float left = 1.0 - saturate(height);
    return left * left;
}

// The fog between `span.x` and `span.y` metres along a ray from `origin`
// along unit `direction`, both inside the box, in `steps` steps. With the
// amount straight between a step's ends its density is a cubic, which
// Simpson's rule adds up exactly.
public GroundFogSeen groundFogWithin<Field : IGroundFogField>(Field field, GroundFogBox box, float3 origin, float3 direction, float2 span, uint steps)
{
    GroundFogSeen seen = noGroundFog();
    if (span.y <= span.x)
        return seen;
    float growth = pow((span.y + step_growth_start) / (span.x + step_growth_start), 1.0 / float(steps));
    float across = length(direction.xz);
    float per_metre = direction.y / (box.high.y - box.low.y);
    float height = (origin.y - box.low.y) / (box.high.y - box.low.y);

    float from = span.x;
    float width = (from + step_growth_start) * (growth - 1.0) * across;
    float from_amount = field.amount(origin.xz + direction.xz * from, width);
    for (uint i = 0; i < steps; i++)
    {
        float to = i + 1 == steps ? span.y : (from + step_growth_start) * growth - step_growth_start;
        float to_amount = field.amount(origin.xz + direction.xz * to, (to - from) * across);
        float middle = 0.5 * (from + to);
        float thick = from_amount * profile(height + per_metre * from)
            + 2.0 * (from_amount + to_amount) * profile(height + per_metre * middle)
            + to_amount * profile(height + per_metre * to);
        float lost = box.density * thick * (to - from) / 6.0;
        float passed = seen.passed * exp(-lost);
        seen.light += (seen.passed - passed) * field.light(origin.xz + direction.xz * middle);
        seen.passed = passed;
        from = to;
        from_amount = to_amount;
    }
    return seen;
}
