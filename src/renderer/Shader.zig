//! A handle to a game's own 2D shader, for `DrawList.Quad.shader`: an index
//! plus a generation, so a handle kept after `Renderer.destroyShader` is
//! detected. Plain data; copy it freely.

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

/// What to create.
pub const Desc = struct {
    /// Compiled from a Slang file that imports `ousia_quad` and has a
    /// fragment entry point `fragmentMain` (see `ContentTools.addShaders`).
    /// Must outlive the shader; an embedded file does.
    spirv: []align(4) const u8,
    /// For the log; must outlive the shader.
    name: []const u8,
};

handle: Handle,
