//! Engine core: logging, math, bit serialization, and cvars now; VFS and
//! serialization formats later.

const std = @import("std");
const zmath = @import("zmath");

/// The scoped logger, e.g. `log.info(.net, "connected to {s}", .{addr})`.
pub const log = @import("log.zig");

/// Plain-data math types over zmath (`math.Vec3`, `math.Mat4`, ...).
pub const math = @import("math.zig");

/// Bit-level writer; LSB-first, no allocator, transactional errors.
pub const BitWriter = @import("BitWriter.zig").BitWriter;

/// Bit-level reader; the inverse of `BitWriter`.
pub const BitReader = @import("BitReader.zig").BitReader;

/// How the wind comes in gusts, the same at a place for all that ask.
pub const Gusts = @import("Gusts.zig");

/// Where a client frame's time goes, per zone.
pub const FrameProfile = @import("FrameProfile.zig");

/// Cvar value types, flags, and parsing.
pub const Cvar = @import("Cvar.zig");

/// Registry of typed configuration variables.
pub const CvarRegistry = @import("CvarRegistry.zig");

/// The `name value` config file format.
pub const config_file = @import("config_file.zig");

/// Console-line tokenizer (quoting, escapes, comments).
pub const tokenizer = @import("tokenizer.zig");

/// Console command registry and built-ins.
pub const CommandRegistry = @import("CommandRegistry.zig");

/// The console's `exec` file source, sandboxed to the VFS game tree.
pub const ConsoleExec = @import("ConsoleExec.zig");

/// Virtual filesystem over ordered mounts.
pub const Vfs = @import("Vfs.zig");

/// VFS path rules (normalisation, `..` rejection).
pub const vfs_path = @import("vfs_path.zig");

/// The packed, versioned model format `assetc` writes and the game loads.
pub const material_format = @import("material_format.zig");
pub const model_format = @import("model_format.zig");

/// The folder of converted game data the build installs.
pub const built_data = @import("built_data.zig");

/// HDR colour in four bytes, and image files of it.
pub const shared_exponent = @import("shared_exponent.zig");
pub const plain_ktx2 = @import("plain_ktx2.zig");

/// The packed, versioned map format the game loads.
pub const map_format = @import("map_format.zig");

/// What sound can hit in a map.
pub const AcousticGeometry = @import("AcousticGeometry.zig");

/// A map's baked sound.
pub const acoustics_format = @import("acoustics_format.zig");
pub const openness_format = @import("openness_format.zig");

test {
    _ = &log;
    _ = &FrameProfile;
    _ = &Gusts;
    _ = &math;
    _ = &BitWriter;
    _ = &BitReader;
    _ = &Cvar;
    _ = &CvarRegistry;
    _ = &config_file;
    _ = &tokenizer;
    _ = &CommandRegistry;
    _ = &ConsoleExec;
    _ = &Vfs;
    _ = &vfs_path;
    _ = &material_format;
    _ = &model_format;
    _ = &map_format;
    _ = &acoustics_format;
    _ = &openness_format;
    _ = &AcousticGeometry;
}

test "zmath compiles on this Zig version" {
    std.testing.refAllDecls(zmath);
}
