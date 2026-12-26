// A material with no shader of its own, for `ContentTools.addOverlays` to put a game's overlays on.

import ousia_surface;

public Surface surface(SurfaceInput input)
{
    return readMaterial(input, input.uv);
}
