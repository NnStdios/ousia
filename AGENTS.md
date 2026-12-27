# AGENTS.md

Instructions for AI coding agents working on Ousia.
Humans: edit the "Project settings" section freely; the rest is the stable rulebook.

---

## Project settings (edit me)

- **Project name:** Ousia (prose name). Repo, package, and C symbols use lowercase `ousia`.
- **Language / version:** Zig 0.17 (release). Pin the exact version in `build.zig.zon` once known.
- **Docs location:** dependency docs live in the dependencies themselves, as doc comments in the Zig bindings. Look there first: the fetched packages are in `zig-pkg/` (one directory per package; the binding's `src/` holds the commented API, and its tests show usage), then the wrapped library's own headers and `docs/` in its source package. `doc/` at the repo root is the exception: project docs, plus the Zig language reference split into one file per chapter in `doc/generated/zig/`. All of these can be large: follow "Reading documentation and large files" below.
- **Zig std source:** found via `zig env` (the `.std_dir` field). Do not hard-code the path.
- **Primary dev platform:** Linux, Wayland. Windows second. No macOS yet.
- **First game on it:** Agon, usually checked out at `../agon`. Its `TODO.md` and `ROADMAP.md` plan the work of both projects for now; "`TODO.md`" below means that file.

---

## What this project is

A minimal, from-scratch game engine in Zig that everything else plugs into: physics, sound, Steam Audio, networking, and the rest are layers a game takes or leaves.
Goals: instant startup, snappy feel, and nothing a game does not use.
Read `doc/ARCHITECTURE.md` before touching anything structural.

---

## Hard rules (never break these)

1. **Never push, and never run branch, tag, rebase, amend, or other repo-management commands.** Committing is required: commit each step's work as soon as it is done and verified, so the human always has a clean commit to review and forward; review fixes (e.g. the external reviewer's corrections) land as a separate follow-up commit, never amended into the step's own commit. Match the human's commit style from `git log` (`feat:`, `fix:`, `docs:`, `chore:`, `style:`, ... plus a short capitalized description, one line), splitting sensibly by type. The human still reviews everything; a local commit is reversible, a push is not. Do not touch licenses, CI, or repo metadata. Reading (`git status`, `git diff`, `git log`) is fine.
2. **One step at a time.** Do exactly one step from `TODO.md`, make it pass its "Done when" checks, then **stop** and report. Do not start the next step. Tick the step's checkbox in `TODO.md` yourself once it is fully done: every "Done when" check passes, nothing is waiting on the human (a dependency fix, an `ASK`), and you are confident the implementation is right. Commit the tick with the step's final work. If anything is still pending, leave it unticked and say what is missing.
3. **Do not trust your memory of Zig.** Zig changes between versions and you were likely trained on older ones. Before using a std or build API you are not 100% sure about, look it up in the std source or `doc/generated/zig/`. When you hit a gotcha, add a line to `doc/ZIG_NOTES.md`.
4. **Ask before adding any dependency** (library, tool, vendored code). Stop and propose: what it is, why it is needed, what the alternative is (often "write it ourselves, ~N lines"). Wait for approval. Dependencies already listed in `doc/ARCHITECTURE.md` are pre-approved. To add, remove, or update a dependency in `build.zig.zon`, ask the human first and name the exact change (e.g. the `zig fetch --save=<name> <url>` you will run, or the entries you will delete); once they approve, make the change yourself, then wire it up in `build.zig`. Never touch `build.zig.zon` dependencies without that explicit approval.
5. **Respect the layering** in `doc/ARCHITECTURE.md`. `build.zig` gives each module only the imports it is allowed; never "fix" a compile error by loosening these boundaries, ask instead. No layer may name a game, its files, or its rules.
6. **Do not ask the human about things you can verify yourself** (APIs, compile errors, test failures). Ask about design choices, dependencies, and anything marked `ASK` in the TODO.
7. **Do not invent features.** Implement what the step says. If you notice something worth doing, add a short note under "Notes for the human" in your final report, not in code.
8. **Plan first for big steps.** If a step is marked `PLAN FIRST` in `TODO.md`, or you find it will touch more than about five files, post a short plan (files to create or change, key types, order of work) and wait for the human's go-ahead before writing code.
9. **Small follow-ups go into `TODO.md`, not the report.** When your work leaves a small concrete task for later (debug logging to remove, a stopgap to replace, a cleanup a later step makes possible), add it as one line to the `Do:` of the future step where it belongs, so the agent doing that step does it then. Write it as a plain task; do not label it temporary. Report only what needs the human: questions, design concerns, and bugs or missing bindings in dependencies (verify those fully before reporting, and add each as an unticked item under its project in `UPSTREAM.md`, Ousia's for the engine's dependencies).
10. **Plain ASCII only.** Code, comments, docs, commit messages, and docs use plain ASCII characters: `-` (never an em or en dash, or a Unicode minus), `*` (never a multiplication sign), `->`, `<=`, `>=`, `+/-`, `^2`, `deg`, `pi`. Write non-ASCII test data with `\u{...}` escapes. The only exception is the human's own text that is non-ASCII on purpose (the Greek in `README.md`). Before committing, check with `git diff --cached | grep -P '[^\x00-\x7F]'`.

## Reading documentation and large files

Binding sources, library headers, the Zig language reference in `doc/`, and many other source files are thousands of lines long. Loading them whole wastes your context and makes your work worse.

**Rules**
1. **Never open, `cat`, or view a whole large file.** This applies to files in `doc/` over about 300 lines, to Zig std source files, to vendored C headers and sources, and to any file over about 300 lines that you did not write in this session.
2. **Search first, then read a narrow window.** (a) Search for the specific term with line numbers. (b) Read roughly 40 to 120 lines around the best hit. (c) Widen the window only if you still need more.
3. If a search returns more than about 20 hits, refine the pattern instead of skimming them.
4. Prefer your tool's built-in search and line-range reading. Otherwise use the shell commands below.

**Searching dependency docs (bindings first)**
```sh
ls zig-pkg/                                        # fetched packages; binding dirs are named after the dependency
rg -n "pub fn createBody" zig-pkg/<binding>/src/   # find the API and its doc comment
rg -n "pattern" zig-pkg/<binding>/src/ -g '*test*' # usage examples in the binding's tests
```
If the binding's comments are not enough, search the wrapped library's headers and `docs/` (its source package is also under `zig-pkg/`; find it with `rg -l` on a header name).

**Searching and reading docs in `doc/`**
```sh
rg -n "pattern" doc/generated/zig/langref.md            # search with line numbers (rg if installed)
grep -n "pattern" doc/generated/zig/langref.md          # fallback if rg is not installed
rg -n "^#{1,3} " doc/generated/zig/langref.md           # outline of headings, to find the right section
sed -n '1200,1280p' doc/generated/zig/langref.md        # read lines 1200 to 1280 only
```

**The Zig standard library: the source is the documentation**
```sh
ls doc/generated/zig/                              # chapter list (one file per langref section; names tell you the topic)
rg -n "pattern" doc/generated/zig/                 # search all chapters, shows file name and line number
rg -l "pattern" doc/generated/zig/                 # just list which chapters mention it
grep -rn "pattern" doc/generated/zig/              # fallback if rg is not installed
wc -l doc/generated/zig/<file>.md                  # check a chapter's size before opening it
sed -n '120,200p' doc/generated/zig/<file>.md      # read lines 120 to 200 only
```
Chapters under about 300 lines may be read whole; check with `wc -l` first. For larger chapters, search for what you need and read a window around the hit.
Read the doc comments and signatures at the hit, and look at the file's `test` blocks for usage examples. Std changes between Zig versions, so never rely on memory for a std API: look it up this way every time you are unsure.

## Priorities

1. **Readability and maintainability.** The human reviews and maintains all of this code.
2. **Performance**, a very close second. Do not write slow code carelessly, but never trade clarity for a micro-optimisation without a measured reason. If you do optimise, leave a comment saying why.
3. Cleverness is last. Prefer boring, obvious code.

## Code style

Follow idiomatic Zig and the official Zig style guide.

- **Naming:** types `PascalCase`; functions `camelCase`; variables, fields, parameters `snake_case`; constants `snake_case` (or `SCREAMING_SNAKE` only for true compile-time constants where the std uses it); enum values `snake_case`; namespace files `snake_case.zig`.
- **Cvar, command, and parameter names** follow the scheme in `doc/CVARS.md`: broad to narrow (`sv_air_acceleration`), full words (never `accel`; `min`/`max` are fine), limits last (`_max`), units as a suffix, one word per idea (crouch, bunnyhop). A name must say what it does to someone who never read the code. When you add, rename, or remove a cvar or command, update the tables in `doc/CVARS.md` in the same commit. If a new name has several good options, ask the human.
- **File per struct.** A struct gets its own file named `PascalCase.zig`, written as a file-level struct (`const Foo = @This();` with fields at the top). Files that are just collections of functions or constants are namespaces and use `snake_case.zig`. Types that cross serialization, GPU, or C ABI boundaries are declared `extern struct` inside their file instead, so their layout is fixed.
- **Separation of concerns.** A struct handles only its own concern. If a struct description needs the word "and", consider splitting it. Keep functions short and single-purpose.
- **Errors:** use error sets and `try`; no silent catches. `catch unreachable` and `@panic` only for genuine invariants, with a comment.
- **Memory:** pass allocators explicitly. Every struct that allocates has `init`/`deinit` and its ownership is documented in a doc comment. No hidden global allocators.
- **No globals** except where unavoidable (e.g. a logger); document them.
- **Inline comments are rare; doc comments are required.** Write code that reads clearly through good names and small functions, so it needs no inline comments. Add a `//` comment only when a reader would be confused or likely to "fix" something that is intentional: an edge case, a workaround, a non-obvious invariant, a surprising ordering requirement, or a measured optimisation. Keep it to one concise line that says *why* (three lines at most). Never write comments that:
  - restate what the code does, or narrate steps ("// loop over entities", "// create the buffer")
  - label sections with banners or separators
  - document self-explanatory declarations or parameters
  - contain commented-out code
  - are TODO or note-to-self comments (put follow-ups in `TODO.md`, see hard rule 9)

  Every **public** declaration gets a brief `///` doc comment in the style of the Zig standard library: one to three lines, written for someone *using* the engine - what it does, units, ownership, constraints, and which thread may call it. Do not repeat the name or narrate the body; write what a reader of the signature alone cannot know. Layer roots may carry a one-line `//!` header saying what belongs in that layer.

  Exceptions: tunable parameters in parameter structs get a short `///` comment (units and meaning). Ownership of allocated memory is stated in one line on the struct's `deinit` only when it is not obvious. If you are unsure whether an *inline* comment is needed, leave it out.
- **Magic numbers:** name them. Tunable gameplay values live in parameter structs (see below), never hard-coded inside logic.
- **Formatting:** run `zig fmt` on everything you touch.

## Testing

Use Zig's built-in `test` blocks, placed at the bottom of the file they test. Run with `zig build test`.

The rule: **test what a careful senior developer would be nervous about.** Use common sense.

Write tests for things that are easy to get subtly wrong:
- parsing and serialization (round-trips, truncated/corrupt input, boundary values)
- bit packing, quantization, delta compression
- math with edge cases
- state machines and anything with ordering or off-by-one risk
- the virtual filesystem (mount order, overrides), config/cvar handling
- network sequencing, acks, reordering, loss

Do **not** write tests for trivial getters/setters, thin wrappers, one-line glue, or code whose correctness is obvious on reading. A test that merely restates the implementation is noise.

When unsure whether something is risky enough, **write the test**: a missing useful test costs more than an extra one. Keep tests small, named for the behaviour (`test "friction is skipped on the landing tick"`), and free of heavy setup.

Renderer code that needs a GPU is verified by running it and by validation layers; add automated checks only where cheap.

## Design rules

- **Minimal engine, everything plugs in.** A part a game may want to leave out is a layer of its own, named in `.layers`, with lazy dependencies wired only to it. Never make a lower layer need an optional one.
- **Useful outside Ousia.** Write each system so any Zig project could use it: plain parameter structs, explicit allocators, no dependence on cvars, commands, or the log inside it. Glue to Ousia goes in a bridge beside it. Never add a new `core` import to a system where a parameter would do.
- **Swappable.** Each subsystem and each `assetc` stage sits behind a small interface the engine owns, with plain data crossing it. Library types (SDL, Vulkan, Box3D, miniaudio) stay inside the layer that owns them. A file format a stage writes must also be producible by other tools, so no stage is mandatory.
- **The game owns its loop and rules.** Layers read no wall-clock time that could belong to a simulation, keep no game state, and take names, folders, and settings from the game.
- **Versioned formats.** Every on-disk or on-wire format carries a version number from its first commit.
- **Instant startup.** Show the window early, load lazily, no runtime shader compilation, persist caches, push slow work onto background threads.
- **Research the newest techniques first.** Before designing any feature, look up the current state of the art and what is coming (recent papers, specs, other engines and GPUs' newest features), not only the established way. Prefer the best modern technique when it is simple enough to use; put promising ideas that do not fit the step in `ROADMAP.md`. Use the `agy` CLI (Gemini) for the broad reading and web research, and verify what the next step depends on.
- **Specs are the target; tools are references.** Materials follow the OpenPBR specification; Cycles is a useful comparison, not the goal. Where they differ, follow the spec, list the difference in `doc/MODELS.md`, and use Cycles only to check, or for features beyond the spec.

## Workflow for each step

1. Read the step in `TODO.md` and the relevant part of `doc/ARCHITECTURE.md`.
2. Look up any API you are unsure of: dependency bindings' doc comments first, then the library's headers and docs, `doc/` for Zig itself. Never guess.
3. Implement the step, and only that step.
4. Run `zig fmt` and `zig build test`, build every example from its own folder, and build Agon on this checkout (`zig build test --fork=../ousia` there). Fix everything.
5. Tick the step in `TODO.md` if it is fully done (see rule 2), then commit the finished work (see rule 1).
6. Write a short final report:
   - what you changed (files)
   - how you verified it
   - gotchas added to `doc/ZIG_NOTES.md`
   - notes for the human (questions, concerns, follow-ups)
   - whether to clear, compact, or keep the conversation:
     - **clear** (`/clear`) when the step is committed, nothing is pending, and nothing from this session is needed next: the next step reads `TODO.md` and the code fresh. This is the usual case after a finished step.
     - **compact** (`/compact`) when the conversation is long but something must carry over: an open review, a half-verified fix, a question awaiting an answer, or feedback the human is still giving on this step.
     - **keep** when the conversation is short and work on this step continues.
7. **Stop.** Wait for the human. Review feedback is implemented as a new commit on top.

If a step is too big or its instructions seem wrong, stop and say so instead of improvising.

When a file degrades mid-session - fragmented edits, stale compiler errors, reads that do not match - rewrite it whole instead of patching. In long sessions, watch for edit discipline slipping and suggest a break before it costs a step. After any confusing stretch, re-verify the real state (`git status`, `ls`, a fresh build) instead of trusting remembered results: phantom tool outputs look identical to real ones.

## Where things are

| File | Purpose |
|------|---------|
| `doc/ARCHITECTURE.md` | Layers, using the engine, key decisions. |
| `doc/CVARS.md` | The engine's cvars and commands, and the naming scheme. |
| `doc/MAPS.md`, `doc/MODELS.md` | Making maps and models in Blender. |
| `doc/TOUR.md` | A walk through `core`. |
| `doc/VR.md` | Headsets: how they work here, trying one, and open choices. |
| `doc/ZIG_NOTES.md` | Zig 0.17 gotchas. Read before coding, append when you learn something. |
| `UPSTREAM.md` | Bugs found in dependencies, to report to their projects. |
