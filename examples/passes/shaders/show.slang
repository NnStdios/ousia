// A target as it is.

import ousia_fullscreen;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    return readTarget(0, input.uv);
}
