//! A handle to a game's own shader, for `DrawList.Quad.shader` or
//! `Frame.fullscreen`: an index plus a generation, so a handle kept after
//! `Renderer.destroyShader` is detected. Plain data; copy it freely.

const zpool = @import("zpool");
const Frame = @import("Frame.zig");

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
};

/// How a full-screen shader will be used.
pub const Output = struct {
    format: Frame.Format,
    blend: Frame.Blend = .replace,
};

/// What to create.
pub const Desc = struct {
    /// Compiled from a Slang file that imports what its `kind` says and has a
    /// fragment entry point `fragmentMain` (see `ContentTools.addShaders`).
    /// Must outlive the shader; an embedded file does.
    spirv: []align(4) const u8,
    kind: Kind = .quad,
    /// What a full-screen shader is compiled for now; any other use compiles
    /// the first time it is drawn, which can be felt. Must outlive the shader.
    outputs: []const Output = &.{},
    /// For the log; must outlive the shader.
    name: []const u8,
};

handle: Handle,
