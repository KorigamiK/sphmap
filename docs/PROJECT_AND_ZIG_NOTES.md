# sphmap — Architecture, Build/Dev Guide, and Zig Field Notes

> A working document compiled while porting this project from Zig 0.14 to Zig 0.16.
> It has two halves:
>
> 1. **The project** — what it is, how it's built, how the pieces fit, how to run/test/develop it.
> 2. **Zig** — idiomatic patterns as used here, the breaking changes between 0.14 → 0.16 (with a migration cheat‑sheet), and observations on where the language is heading.

---

# Part 1 — The Project

## 1.1 Problem statement

`sphmap` ("Sphaerophoria's map") is a **configurable transit + walking path planner**. The motivating complaint: mainstream map apps make opaque routing choices — they assume you won't walk a few blocks, they trust bus schedules implicitly, and they don't let you express preferences ("don't make me walk uphill", "prefer quiet side streets", "avoid this area at night").

The goal is a router where **cost is fully under your control**. Each map attribute (a `highway=footway` tag, a `highway=secondary` tag, etc.) can be assigned a **cost multiplier**, turning costs can be tuned, transit can be toggled, and start time / walking speed matter (so a missed transfer is modeled, not hand‑waved). You watch the path planner's decisions live and adjust the weights until it gives you a route you actually like.

It was developed live on stream, so the codebase favors *direct, legible* code over heavy abstraction.

## 1.2 The big picture

There are two execution environments sharing one core (`App.zig`):

```
                         ┌─────────────────────────────────────────┐
   OSM .osm (XML)  ─┐    │              make_site (CLI)             │
   GTFS .zip       ─┼──▶ │  parse OSM + GTFS  →  flat binary +      │
   image tiles     ─┘    │  JSON metadata, link www/ + index.wasm   │
                         └───────────────────┬─────────────────────┘
                                             │ writes  output/
                                             ▼
              output/{map_data.bin, map_data.json, image_tile_data.json,
                      index.html, index.js, index.wasm, ...}
                                             │
                 ┌───────────────────────────┴───────────────────────────┐
                 ▼                                                         ▼
   ┌──────────────────────────┐                          ┌────────────────────────────┐
   │  Browser (the real UI)   │                          │  Native binaries (dev/test) │
   │  index.js loads .wasm,    │                          │  sphmap      (GLFW+OpenGL+   │
   │  fetches map_data.*,       │                         │              imgui GUI)      │
   │  provides WebGL + fetch    │                         │  sphmap_nogui(headless,      │
   │  as wasm imports, drives    │                        │              valgrind lint)  │
   │  App via exported fns       │                        │  pp_benchmark(router timing) │
   └──────────────────────────┘                           └────────────────────────────┘
                 ▲                                                         ▲
                 └──────────────── shared core: App.zig ───────────────────┘
                       map_data.zig · PathPlanner.zig · Renderer.zig ·
                       monitored_attributes.zig · lin.zig
```

Key idea: **the application core is rendering‑backend‑agnostic.** It talks to "OpenGL" through a thin set of extern functions (`gui_bindings.zig`). In the browser those are implemented in JS against WebGL2 (`www/index.js`); natively they're real OpenGL via `glad` (`native_glfw.zig`). The core never knows which it's talking to.

## 1.3 The five build targets

Defined in `build.zig` (one `Builder` struct, one method per artifact):

| Target | Root file | Kind | Links | Purpose |
|--------|-----------|------|-------|---------|
| `index.wasm` | `src/index.zig` | `wasm32-freestanding` exe (no entry, `rdynamic`) | — | The browser app. Exposes `pushMapData`, `init`, `render`, `mouseMove`, `startPath`, … as wasm exports; imports `logWasm`, `gl*`, `fetchTexture` from JS. |
| `make_site` | `src/make_site.zig` | native exe | `sqlite3`, `expat`, libc | Build pipeline: OSM/GTFS → `output/`. |
| `sphmap` | `src/native_glfw.zig` | native exe | cimgui (+imgui), glad, stb_image, glfw3, libc/libc++ | Desktop GUI replica of the web app, with an imgui control panel. Needs a display. |
| `sphmap_nogui` | `src/native_nogui.zig` | native exe | libc | Headless driver that exercises the core (mouse, zoom, path) so it can be run under valgrind for leak/UB checking. |
| `pp_benchmark` | `src/pp_benchmark.zig` | native exe | libc | Loads prebuilt map data and times `PathPlanner.run()` over N iterations. |

Build steps: default (`zig build`) installs everything; `zig build wasm` builds just the wasm; `zig build pp_benchmark`; `zig build check` type‑checks all artifacts without installing (fast feedback / used by the `check` step). `-Dlto=true|false` toggles LTO on the native GUI binary.

## 1.4 The data format (`map_data.bin` + `map_data.json`)

`make_site` emits a **flat little‑endian binary** plus a JSON sidecar:

- **`map_data.bin`** is three concatenated regions:
  1. **Points** — interleaved `f32` `lon, lat` pairs. Index = point id. OSM nodes first, then GTFS stops.
  2. **Ways** — sequences of `u32` point indices, each way delimited by a `0xffffffff` sentinel (`parseIndexBuffer` walks these). OSM ways first, then transit "ways" (the ordered stop list of each trip).
  3. **String table** — length‑prefixed (`u16`) strings, for tag keys/values referenced by index elsewhere.
- **`map_data.json`** (`Metadata`) holds the bounding box (`min/max lat/lon`), the byte offsets where nodes end / ways end, the indices where transit nodes/ways begin, per‑way tag pairs, and transit trip stop times.

The split matters: bulk geometry stays as a tight binary blob (cheap to ship and `@memcpy`/cast into typed slices), while the small structured metadata is JSON. `App.init` slices the binary into `PointLookup` / `WayLookup` / a `StringTable` and builds derived structures.

`make_site` builds the transit DB by shelling out to the `sqlite3` CLI: it extracts the GTFS zip into a temp dir, runs `src/TransitDb/create_sqlite_db.sql` against it (`std.process.run`), then queries stops/trips/routes (`TransitDb.zig`).

## 1.5 The core (`App.zig`) and its collaborators

`App.zig` (a file‑as‑struct, ~20 KB) is the heart. Notable fields/collaborators:

- **`map_data.zig`** — the data model and most of the cleverness:
  - `PointLookup` / `WayLookup` — typed views over the binary.
  - `NodeAdjacencyMap` — CSR‑style adjacency (segment‑start offsets + flat neighbor array) built from ways; this is what the router walks.
  - `MapBuckets` / `WayBuckets` — a spatial grid for "what's near this click" without scanning every way.
  - `latLongToMeters` / `CoordinateSpaceConverter` / `MeterMetadata` — projects lat/long into a local meters space so distances/costs are physical.
  - `NodePairMap`, `WaysForTagPair`, sidewalk‑parenting helpers — relate sidewalks to their parent streets.
- **`PathPlanner.zig`** — A* over the adjacency map. Uses `std.PriorityQueue` keyed on f‑score; cost combines distance, turning cost, per‑attribute multipliers, and (optionally) transit. `pp_benchmark` exists to keep this fast.
- **`monitored_attributes.zig`** — the "configurable" part: a set of (key,val) tag pairs the user is watching, each with a render color and a cost multiplier; the UI mutates these and the router/render react.
- **`Renderer.zig` / `HeuristicRenderer.zig` / `TextureRenderer.zig` / `gl_utils.zig`** — draw geometry, debug overlays, and image tiles via the `gui_bindings.zig` GL shim. GLSL shaders live next to them (`*.glsl`, `@embedFile`d).
- **`lin.zig`** — small `Point`/`Vec` math.

The web layer (`index.zig`) is almost pure glue: a `GlobalState`, `export fn`s that the JS calls, and chunked upload of the data files into wasm memory (`global_chunk` + `pushMapData`/`pushMetadata`).

## 1.6 How to build

Prerequisites:

- **Zig 0.16.0** (the working tree targets 0.16; the original git history targeted 0.14 — see Part 2).
- System libraries: `glfw3`, `sqlite3`, `expat` (Arch: `glfw`, `sqlite`, `expat`). The desktop GUI also needs an OpenGL driver and `sqlite3` *CLI* at runtime for `make_site`.
- The `cimgui` git submodule checked out (`git submodule update --init --recursive`). `glad` and `stb_image` are vendored in‑tree.

```bash
zig build            # all five targets → zig-out/bin/
zig build wasm       # just index.wasm
zig build check      # type-check everything, no install (fast)
zig build -Dlto=true # native GUI with LTO
```

> **Library policy (decided during the port):** use system libs where they exist (`glfw3`/`sqlite3`/`expat`); keep `cimgui`/`glad`/`stb_image` vendored. There is no usable system `cimgui` that includes the GLFW/OpenGL3 *backends* the code needs (`cimgui_impl.h`, `ImGui_ImplGlfw_*`, `ImGui_ImplOpenGL3_*`); the AUR `cimgui` is core‑only and a version behind. Compiling the vendored cimgui is the reliable choice and it's cached in `.zig-cache` after the first build.

## 1.7 How to run

**End‑to‑end (mirrors `lint.sh`):**

```bash
zig build
# package the sample GTFS feed
( cd res/gtfs && zip ../../reduced_transit.zip * )
# generate the site into output/
./zig-out/bin/make_site \
  --input-www www \
  --output output \
  --index-wasm ./zig-out/bin/index.wasm \
  --osm-data ./res/planet_-123.114,49.284_-123.107,49.287.osm \
  --gtfs-data reduced_transit.zip
```

**Web UI:** serve `output/` with any static server (it contains `index.html`, `index.js`, `index.wasm`, and the data files) and open it. `index.js` fetches the wasm + data, wires WebGL2 as the GL backend, and calls `init`/`render`.

**Desktop GUI:** `./zig-out/bin/sphmap output` (pass the `output/` dir; it reads `map_data.bin`/`.json`/`image_tile_data.json` from there).

## 1.8 How to test / lint

There's no unit‑test suite; correctness is guarded by `lint.sh`, which is the de‑facto CI:

```bash
./lint.sh
```

It runs: `prettier -c www`, `zig fmt --check src`, `zig build`, the `make_site` pipeline above, then runs **`sphmap_nogui`** and **`pp_benchmark`** under **valgrind** (`--leak-check=full --track-fds=yes --error-exitcode=1`, with `suppressions.valgrind`). So the testing strategy is: *drive the real core headlessly over real data and assert no leaks / no fd leaks / no UB*. When you add allocations, run `sphmap_nogui` under valgrind.

`pp_benchmark` doubles as a perf regression check; it prints average path‑plan time.

## 1.9 How to develop

- **Add a routing knob:** thread it through `App` fields, expose an `export fn` in `index.zig`, wire a control in `www/index.js` (+ the imgui panel in `native_glfw.zig` if you want it on desktop).
- **Change geometry/costs:** most logic is in `map_data.zig` and `PathPlanner.zig`; `monitored_attributes.zig` is the per‑tag cost/color layer.
- **Fast loop:** `zig build check` for type errors; `zig build wasm` to iterate on the browser app; `sphmap_nogui` for a no‑display run.
- **Editor/LSP:** the `check` step exists specifically so ZLS can compile all roots without producing binaries.

---

# Part 2 — Zig: idioms, the 0.14 → 0.16 migration, and where it's heading

## 2.1 Idiomatic Zig as it appears in this codebase

These are the patterns worth internalizing; this repo is a good, unpretentious example of each.

- **File‑as‑struct.** A file whose top level declares fields *is* a struct; `const App = @This();` names it, and `@import("App.zig")` yields the type. Used for `App`, `MouseTracker`, `Metadata`, `TransitDb`, etc. Methods are just `pub fn`s taking `self: *App`.

- **Allocators are explicit and passed in.** Nothing allocates from a hidden global. Functions take `alloc: std.mem.Allocator`. The wasm build uses `std.heap.wasm_allocator`; native tools use a `DebugAllocator` (leak‑checking) and free everything so valgrind stays quiet.

- **`defer` / `errdefer` for cleanup.** `defer x.deinit()` for the happy path; `errdefer` to unwind partially‑constructed state when a later `try` fails (see `MapData.init` / `PathPlanner.init`). This is the language's answer to RAII without destructors.

- **Errors are values, propagated with `try`.** Error sets are inferred (`!T`). Recoverable control flow uses `catch |e| { … }` or `orelse`. Pattern here: top‑level `export fn`s `catch` and log, while internal fns `try`.

- **Tagged unions + exhaustive `switch`.** CLI option parsing (`std.meta.stringToEnum` + `switch (opt)`) and `Term`/`Cwd` unions. The compiler forces you to handle every case.

- **`comptime` for zero‑cost generics.** `MapBuckets(comptime T: type)`, `NodePairMap(comptime T: type)` are generic containers generated at compile time — no runtime type erasure. `comptime std.debug.assert(builtin.cpu.arch.endian() == .little)` bakes a platform assumption in for free.

- **Slices over pointers+length.** Everything is `[]T` / `[]const u8`; `std.mem.asBytes`, `std.mem.span` (for C strings), and `@ptrCast`/`@alignCast` at the C boundary.

- **C interop is first‑class but explicit.** `@cImport`/`@cInclude` with `@cDefine` for feature flags; `[*c]` C pointers; `callconv(.c)` callbacks; `extern fn` for the JS/GL boundary. `export fn` makes a Zig fn callable from C/JS/wasm.

- **Managed vs unmanaged collections (see below).** Choosing one is a real design decision in modern Zig.

Style: run `zig fmt` (the repo lints with `zig fmt --check`). Match the surrounding density — short functions, few comments, names spelled out.

## 2.2 What changed between 0.14 and 0.16 (the migration cheat‑sheet)

This was the bulk of the porting effort. The changes cluster into a few themes. **The single biggest one is "Writergate" / the `Io` interface** — I/O, the filesystem, time, and subprocesses all moved behind an explicit `std.Io` handle that you now thread through your program.

### Entry point & `Io`
`main` may now take a parameter that hands you the runtime:

```zig
// 0.14
pub fn main() !void { ... std.process.argsAlloc(alloc) ... }

// 0.16
pub fn main(init: std.process.Init) !void {
    const io = init.io;                 // the Io handle — needed for files/time/subprocess
    // init.gpa, init.arena also available
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    ...
}
```

- `std.process.argsAlloc` / `argsWithAllocator` / `std.process.ArgIterator` → **`std.process.Args` + `std.process.Args.Iterator`** (obtained from `init.minimal.args` / `init.args`). There is no global argv anymore; you must take the `Init` parameter.
- If you don't need args/io, `pub fn main() !void` still works.

### Filesystem: `std.fs` → `std.Io.Dir` / `std.Io.File`
Every file op now takes `io`:

| 0.14 | 0.16 |
|------|------|
| `std.fs.cwd()` | `std.Io.Dir.cwd()` |
| `dir.openFile(path, .{})` | `dir.openFile(io, path, .{})` |
| `dir.createFile(path, .{})` | `dir.createFile(io, path, .{})` |
| `dir.openDir(path, .{})` | `dir.openDir(io, path, .{})` |
| `f.close()` | `f.close(io)` |
| `f.readToEndAlloc(alloc, max)` | `dir.readFileAlloc(io, path, alloc, .unlimited)` (or `.limited(n)`) |
| `dir.makePath(p)` | `dir.createDirPath(io, p)` |
| `dir.makeOpenPath(p, .{})` | `dir.createDirPathOpen(io, p, .{})` |
| `dir.deleteTree(p)` / `deleteFile(p)` | `dir.deleteTree(io, p)` / `deleteFile(io, p)` |
| `dir.symLink(t, l, .{})` | `dir.symLink(io, t, l, .{})` |
| `it.next()` (dir iterator) | `it.next(io)` |
| `std.fs.path.relative(alloc, from, to)` | `std.fs.path.relative(alloc, cwd, environ_map, from, to)` — now needs cwd + environ |

### Writers/Readers: "Writergate"
The old `std.io.*` adaptor zoo collapsed into one unified `std.Io.Writer` / `std.Io.Reader` with **buffering built in** (you pass the buffer).

```zig
// 0.14
var bw = std.io.bufferedWriter(file.writer());
var cw = std.io.countingWriter(bw.writer());
const w: std.io.AnyWriter = cw.writer().any();
... w.writeInt(u32, x, .little) ...
const n = cw.bytes_written;
try bw.flush();

// 0.16
var buf: [64 * 1024]u8 = undefined;
var fw = file.writer(io, &buf);        // File.Writer; buffering is intrinsic
const w: *std.Io.Writer = &fw.interface;
... w.writeInt(u32, x, .little) ...    // writeInt/writeAll/print still exist
const n = fw.logicalPos();             // replaces countingWriter.bytes_written (= pos + buffered)
try fw.interface.flush();
```

- `std.io.bufferedWriter` / `countingWriter` / `AnyWriter` → gone. Use `File.Writer` (`.interface` is the `*std.Io.Writer`); count bytes via `File.Writer.logicalPos()`.
- Reading a stream: `var fr = file.reader(io, &buf); fr.interface.readSliceShort(dst)` returns bytes read (0 at EOF) — the clean replacement for `bufferedReader(...).read(...)`.
- `std.fs.File.reader()`/`writer()` now require `io` and a buffer.

### JSON
- `std.json.stringify(v, .{}, writer)` → **`std.json.Stringify.value(v, .{}, writer)`** (writer is `*std.Io.Writer`); or `std.json.fmt(v, .{})` for use with `"{f}"` formatting.
- `std.json.reader(alloc, stream)` → **`std.json.Reader.init(alloc, io_reader)`** where `io_reader` is `*std.Io.Reader`. `parseFromTokenSource` is unchanged.
- `std.json.parseFromSlice` is unchanged (still the easy path).

### Time & subprocess (also via `Io`)
- `std.time.Instant.now()` / `.since()` → **`std.Io.Clock.Timestamp.now(io, .awake)`** then `start.durationTo(end).raw.nanoseconds`. (Monotonic clock is now `.awake`; wall clock is `.real`.)
- `std.process.Child.run(.{ .allocator, .argv, .cwd_dir })` → **`std.process.run(gpa, io, .{ .argv, .cwd = .{ .dir = dir } })`**. `RunResult.term` is now a union with **lowercase** tags: `.exited` (was `.Exited`), `.signal`, …. Free `result.stdout`/`result.stderr`.
- `std.zip.extract(dir, file.seekableStream(), .{})` → **`std.zip.extract(dir, &file_reader, .{})`** (takes a `*File.Reader`).
- `std.posix.getrandom` is gone from that path; seed PRNGs from a clock timestamp or `std.crypto.random`.

### Collections
- **`std.ArrayList(T)` is now the *unmanaged* type.** The old managed API (`.init(alloc)`, `.append(x)`, `.deinit()`) lives at **`std.array_list.Managed(T)`**. Migrating: either switch the type alias (minimal diff, keeps call sites) or adopt unmanaged and pass `alloc` to every `append`/`deinit`.
- Unmanaged empty‑init: `.{}` / `T{}` → **`.empty`** (the struct no longer has defaulted fields). E.g. `std.ArrayListUnmanaged(T).empty`, and `@memset(slice, .empty)`.
- **`std.PriorityQueue` went unmanaged too:** `init(alloc, ctx)` → `.empty` (or `.initContext(ctx)`); `add` → `push(alloc, x)`; `removeOrNull` → `pop()`; `ensureTotalCapacity(n)` → `ensureTotalCapacity(alloc, n)`; `deinit()` → `deinit(alloc)`.
- `std.AutoHashMap` / `StringArrayHashMapUnmanaged` largely unchanged here (unmanaged maps still init from `.{}` in this codebase's version, but prefer `.empty` going forward).

### Allocators
- **`std.heap.GeneralPurposeAllocator(.{})` → `std.heap.DebugAllocator(.{})`** (same API; `.init` is provided as `pub const init`). The non‑debug general allocator is `std.heap.SmpAllocator`.

### Language surface
- **`usingnamespace` was removed.** `pub usingnamespace @cImport(...)` → `pub const c = @cImport(...)`, and update importers to reference `.c` (`@import("c.zig").c`).
- **`callconv(.C)` → `callconv(.c)`** (calling conventions are lowercase enum/union members now). Likewise tagged‑union members trend lowercase (`.exited`).

### build.zig
The build graph is now **module‑centric**:

```zig
// 0.14
const exe = b.addExecutable(.{ .name = "x", .root_source_file = b.path("..."),
                               .target = t, .optimize = o });
exe.linkSystemLibrary("z"); exe.linkLibC(); exe.addIncludePath(...);
const lib = b.addStaticLibrary(.{ ... });
exe.want_lto = false;

// 0.16
const mod = b.createModule(.{ .root_source_file = b.path("..."),
                              .target = t, .optimize = o,
                              .link_libc = true });           // libc/libcpp are module flags
mod.linkSystemLibrary("z", .{});                              // link/include moved to the MODULE
mod.addIncludePath(...); mod.addCMacro("K", "V"); mod.addCSourceFiles(.{ ... });
const exe = b.addExecutable(.{ .name = "x", .root_module = mod });
const lib = b.addLibrary(.{ .name = "y", .linkage = .static, .root_module = libmod });
exe.lto = .none;                                              // was `want_lto: bool`
```

- `root_source_file`/`target`/`optimize` move into a `*Module` created by `b.createModule`.
- `addStaticLibrary`/`addSharedLibrary` → `b.addLibrary(.{ .linkage = … })`.
- `linkSystemLibrary` / `addIncludePath` / `addCSourceFiles` / `addCMacro` / `linkLibrary` are **methods on the `Module`**, not on the `Compile` step. `linkLibC()`/`linkLibCpp()` become `link_libc`/`link_libcpp` flags on the module.
- `want_lto: bool` → `lto: ?std.zig.LtoMode` (`.none` / `.full`).

## 2.3 Observations: where Zig seems to be heading

Having ported across ~2 minor versions in one sitting, the direction is clear and opinionated:

- **Explicit capabilities over ambient ones.** First allocators, now I/O, time, the filesystem, and subprocesses all arrive through handles you pass down (`Allocator`, `Io`). Nothing reaches out to "the OS" implicitly. This is great for testability (swap in a fake `Io`), for `async`/green‑threading (the `Io` vtable can be cooperative), and for freestanding/wasm (you simply don't have an `Io`). The cost is churn and ceremony: signatures grow an `io` parameter, and you thread it everywhere.
- **One good abstraction instead of many adaptors.** "Writergate" replaced a pile of `bufferedWriter`/`countingWriter`/`AnyWriter`/`fixedBufferStream` combinators with a single buffered `std.Io.Writer`/`Reader`. Less to learn, fewer wrapper types, buffering is no longer something you forget.
- **Managed → unmanaged as the default.** The std is pushing toward containers that don't store their allocator. It's more honest about ownership and lets the allocator vary per call, at the cost of more verbose call sites. `Managed(T)` remains for convenience but reads as the legacy path.
- **Removing magic from the language core.** `usingnamespace` is gone; calling conventions and union tags are being normalized to lowercase values. The language is getting *smaller and more uniform*, deliberately.
- **Stability is still a work in progress.** These are real, frequent breaking changes with no in‑repo migration shims. The pre‑1.0 reality: pin your toolchain, expect to do this again, and keep build logic centralized (this repo's single `Builder` struct made the `build.zig` port a contained edit).

Net: Zig is converging on a coherent thesis — *no hidden control flow, no hidden allocations, no hidden I/O* — and is willing to break code to get there. For a project like this (explicit data layout, explicit allocators, a clean C/wasm boundary) the language fits like a glove; the tax is tracking the moving target until 1.0.

## 2.4 What took the most time / worth a closer look

- **The `Io` migration dominated.** Roughly 70% of the port was rediscovering where `std.fs` / `std.io` / `std.time` / `std.process` functionality moved and threading `io` through call chains (`make_site` → `TransitDb` especially). If you only learn one thing about modern Zig, learn the `Io` model.
- **`make_site` + `TransitDb` are the most fragile area.** They touch nearly every changed API (subprocess, zip, fs, writers, json, random) *and* depend on an external `sqlite3` CLI and the GTFS zip layout. Worth isolating behind tests or a fake `Io` so future toolchain bumps don't require a full manual re‑verify.
- **The cimgui/imgui/glad/stb dependency story.** Documented in §1.6. The version‑matching trap (vendored imgui 1.91 vs system 1.92, cimgui backends not packaged) is the kind of thing that silently produces ABI mismatches; keep it vendored unless someone packages cimgui *with* backends.
- **Byte‑offset bookkeeping in the binary format.** `make_site` records `end_nodes`/`end_ways` as stream offsets; under the new writer these come from `File.Writer.logicalPos()` (pos + buffered). Get the flush/offset timing wrong and the reader mis‑slices the binary — a good spot to add an assertion or round‑trip test.
- **Not yet verified at runtime.** Everything **compiles** and the CLI tools handle args correctly (verified), but the full `make_site` → render pipeline and the desktop GUI were not run end‑to‑end against the sample OSM/GTFS data here. Running `./lint.sh` (valgrind included) is the recommended next step to confirm behavior, not just compilation.
