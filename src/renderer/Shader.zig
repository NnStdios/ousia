//! A handle to a game's own shader, for `DrawList.Quad.shader`,
//! `Frame.fullscreen`, or `Material.shader`: an index plus a generation, so a handle kept after
//! `Renderer.destroyShader` is detected. Plain data; copy it freely.

const zpool = @import("zpool");

/// Create with `Renderer.createShader`, free with `Renderer.destroyShader`.
pub const Shader = @This();

/// Index bits plus generation bits; 256 live shaders at most.
pub const Handle = zpool.Handle(index_bits, generation_bits, Shader);

/// Bits of `Handle` that pick the slot; the backend sizes its pool with these.
pub const index_bits = 8;
/// Bits of `Handle` that tell reuses of one slot apart.
pub const generation_bits = 32 - index_bits;

/// How many shaders can be alive at once.
pub const max_count: u32 = Handle.max_count;

/// What a shader draws.
pub const Kind = enum {
    /// A 2D quad's pixels; imports `ousia_quad`.
    quad,
    /// A whole target's pixels; imports `ousia_fullscreen`.
    fullscreen,
    /// 3D surfaces: imports `ousia_surface` and defines `surface`.
    surface,
};

/// What to create.
pub const Desc = struct {
    /// Compiled from a Slang file that imports what its `kind` says: by
    /// `ContentTools.addSurfaceShaders` for `surface`, and for the others by
    /// `addShaders`, with a fragment entry point `fragmentMain`.
    /// Must outlive the shader; an embedded file does.
    spirv: []align(4) const u8,
    /// For `surface`: the same file's `_traced` module, which also mirrors
    /// what moves (`Renderer.setTracedReflections`). Give it to shaders whose
    /// surfaces are smooth somewhere, as it costs more on every pixel,
    /// whatever the material's roughness; null mirrors only what reflection
    /// probes hold. Must outlive the shader too.
    traced_spirv: ?[]align(4) const u8 = null,
    kind: Kind = .quad,
    /// For `surface`: draws the parts of OpenPBR few materials use (anisotropy,
    /// diffuse roughness, the specular colour, and the coat, fuzz, and thin
    /// film), which costs about a third more per pixel, and more for layers.
    /// Materials using them themselves are always drawn so.
    detailed: bool = false,
    /// For the log; must outlive the shader.
    name: []const u8,
};

handle: Handle,
