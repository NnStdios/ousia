# Core tour

A walk through `core`, why it is shaped that way, and what you can poke at.
Read `doc/ARCHITECTURE.md` for the rules and every other layer.

## Core, module by module

### Logging - `src/core/log.zig`

Scoped, timestamped lines: `log.info(.server, "connected {}", .{addr})`.
Scopes mirror the layers (`core`, `server`, `net`, `platform`, ...). Call
`log.init(io)` once in `main`, with the `Io` std hands to
`main(init: std.process.Init)`, before any thread logs. Until then (and in
tests) it falls back to std's `std.Options.debug_io` - one of many 0.17
quirks recorded in `doc/ZIG_NOTES.md`.

### Math - `src/core/math/` (re-exported from `src/core/math.zig`)

`Vec2`, `Vec3`, `Quat`, `Mat4`, `Plane`, `Aabb`, `Ray`, plus `angles`
helpers (yaw/pitch wrap and shortest-delta). All are `extern struct`s with
compile-time layout asserts, because simulation state must serialize
byte-stably later. The actual arithmetic is zmath (vendored in `zig-pkg/`);
our types are thin, convention-carrying wrappers.

**Conventions (decided early, see ARCHITECTURE.md "World conventions"):**
+X right, +Y up, +Z forward (a left-handed frame, so zmath's `*Lh`
view/projection variants), 1 unit = 1 metre, yaw 0 faces +Z and increases
turning right, positive pitch looks up. glTF import will be a reflection
(negate X), not a rotation - noted for step 7.1.

Nothing consumes the math yet; the sim starts in phase 4. The tests
(`zig build test`) are the current users, including axis-pinning tests that
freeze the conventions so nobody "fixes" them later.

### Bit serialization - `src/core/BitWriter.zig`, `BitReader.zig`

Bit-level writer/reader built for the future netcode and replays: LSB-first
within bytes, transactional (a failed write leaves the buffer untouched),
strict LEB128 varints (overlong encodings rejected), quantized floats
(written in f64 with an explicit clamp so a value one step above the max
can't silently wrap), strings capped at 65535 bytes.

Built and fully tested in step 1.2, **used by nothing yet** - first real
consumer is the netcode in phase 5.

### Cvars - `src/core/Cvar.zig` + `src/core/CvarRegistry.zig`

The engine's typed configuration variables. A cvar is `{name, description,
flags, type, min/max, value, default, callbacks}` with four value types
(`bool`, `i64`, `f64`, string) and flags (`server`, `client`, `replicated`,
`readonly`).

Design points that survived two review rounds:

- **Validate-then-commit.** A failed set leaves the old value untouched;
  callbacks fire only on a *real* change. Floats compare by bit pattern, so
  setting `-0.0` over `0.0` counts as a change (a real bug the round-trip
  tests caught).
- **No mutation escape hatches.** `get` and `register` return `*const Cvar`;
  everything goes through `set`/`setFromString`, which validate: bounds on
  numerics only, non-finite floats and NaN bounds rejected, string length
  capped at `Cvar.max_string_len` (512).
- **Registration is the only way to set a readonly cvar** (e.g. a `version`).
- **Arena ownership.** Names, descriptions, string values and callback lists
  live in one arena freed by `deinit`. Trade-off, documented in the code:
  repeatedly setting a string cvar grows the arena until deinit - fine at
  config rate, wrong for per-tick churn.
- **One definition of the engine cvars:** `CvarRegistry.registerEngineCvars`
  registers `sv_tick_rate` (default 128, range 1..1000, `server|replicated`);
  server and tests share it so they cannot drift.

`applyEnvMap(reg, env, "AGON_")` applies `AGON_<NAME>` overrides from anything with a
`get` (tested with a fake map). **Not wired to the real process environment
yet** - that hookup, and verifying `std.process.Environ.Map` against this
API, is noted on step 5.8.

### Config files - `src/core/config_file.zig`

The `name value` format: one entry per line, `#` comments, quoted strings
with escapes (`\" \\ \n \r \t`). `save` skips readonly cvars and sanitizes
descriptions (non-printable -> space); `loadFromString` skips unknown names
and bad values with a warning so one config can target several builds.
String round-trips are exact - including values containing newlines (they
are escaped, so a crafted `motd` value can't inject extra entries) and
tricky float bit patterns (`1e300`, denormals, `-0.0`).

`saveChanged` writes only the cvars that differ from their default, which
is what the client's saved settings use (below); the server does not load
or save configs from disk yet (noted on step 5.8).

### Virtual filesystem - `src/core/Vfs.zig` + `src/core/vfs_path.zig`

The engine's file layer, built for the CS-style mod pattern: **ordered
mounts with overlay semantics**. A newer mount shadows an older one
file-by-file, and a miss falls through - so a mod mounted over the base
game replaces exactly the files it carries and nothing else. `exists`
checks every covering mount; `list` returns the sorted, deduplicated
union across them.

- Mounts go through a `Source` vtable (`read`/`exists`/`list`, and an
  optional `write`). Only `DirSource` (a real directory tree) exists
  today; zip/pack mounts will implement the same interface, and callers
  won't change.
- `write` goes to the newest covering mount that accepts writes. A
  `DirSource` is read-only unless made `writable`; the client makes only
  the user data folder writable, mounted at `/user`. Writes stream into a
  temporary file that is renamed over the old one, so a failed or
  interrupted save never leaves half a file.
- `vfs_path.zig` owns the path rules once: `/`-separated, normalised
  (`//` and `.` collapse, `..` cancels but never climbs past the root),
  and `\`, `:`, NUL rejected outright - so Windows separators and drive
  letters can't smuggle an escape. Everything is bounded: paths cap at
  1024 bytes, dir-source reads at 1 MiB.
- The server mounts the working directory at `/`, and the console's
  `exec` goes through it with **relative game paths only** - `exec
  /etc/passwd` and `exec ../x` are refused before the VFS even looks.
- Known rough edge, documented in the code: `read` returning null covers
  "missing" and "unreadable" alike, so a broken newer override silently
  serves the older mount's copy - a real error union is planned when mods
  exist. Mount points are also not synthesised as directories, and
  `DirSource` follows symlinks (fine for local content, revisited before
  serving downloaded mods).

### Console tokenizer - `src/core/tokenizer.zig`

Splits a console line into arguments: whitespace runs, double quotes group
(including empty args like `""`), the config escape set applies *inside*
quotes only, `#` at a token start comments to end of line (literal inside
quotes). Hard caps: 1024-byte lines, 64 arguments. Unterminated quotes are
an error, never a silent partial token.

The escape mapping lives here (`tokenizer.unescape`) and `config_file` calls
it - one shared definition, so the console and config formats cannot drift.

### Console commands - `src/core/CommandRegistry.zig`

The console: `execute(line, writer)` tokenizes, dispatches a registered
command, or falls back to cvar get/set:

- `sv_tick_rate` -> `sv_tick_rate 128 # Simulation ticks per second (default 128)`
- `sv_tick_rate 64` -> sets it, prints the same line back
- failures render as readable one-liners: `error: sv_tick_rate out of range
  [1, 1000]`, `... is readonly`, `... invalid value` - and a failed set
  never changes the value.

Worth knowing:

- **Handlers write to a caller-supplied `*std.Io.Writer`**, never stdout -
  that is what makes the whole console testable; the in-game console
  passes `ui.Console.writer()`.
- **Handlers take `*CommandRegistry` and a context pointer** - the registry
  reaches cvars; the `ctx` given at `register` reaches the command's own
  state (an app's `bind` gets its `Bindings` table this way).
- **Command names allow `+`/`-`** (`+attack`, `-move_back`) for the input
  impulses step 2.2 adds. Lookup is case-sensitive.
- **A command may not shadow a cvar** - `register` rejects the name with
  `DuplicateName`. The reverse order (a cvar registered after a same-named
  command) is caught once at bootstrap by `verifyNoShadows`.
- **Registering a command during dispatch is safe** - dispatch runs on a
  by-value copy, so a handler can install new commands. Tested.
- **`exec <file>` reads through an injected `ExecSource`,** not the
  filesystem: core imports no file I/O at all. The server plugs in a
  VFS-backed source (`core.ConsoleExec`, shared with the client); tests
  plug an in-memory one. Any command running commands (exec files, binds)
  is capped at 8 levels deep (a file execing itself terminates with a
  message), failures are reported
  per line with a `file.cfg:3:` prefix, and a broken output writer stops
  the file instead of running it blind.
- Built-ins: `help [name]`, `cvar_list [prefix]` (registration order), `echo`.
