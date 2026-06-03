---
title: "sphmap"
subtitle: "Architecture, Build & Development Guide, and Zig 0.14 → 0.16 Field Notes"
author:
  - korigamik-hypr
date: "2026-06-04"
abstract: |
  `sphmap` is a fully configurable transit-and-walking path planner: a router
  whose cost model is entirely under the user's control, developed live on
  stream. This white paper documents the project end to end — the problem it
  solves, its architecture (a shared application core driving both a browser
  WebAssembly target and native binaries), its data pipeline and binary format,
  and how to build, run, test, and extend it. The second half is a field
  report on the Zig programming language, compiled while porting the codebase
  across roughly two minor releases (0.14 → 0.16): the idioms the project
  exemplifies, a practical migration cheat-sheet for the breaking changes
  (dominated by the new `Io` interface, "Writergate", and unmanaged
  collections), and observations on the language's trajectory toward 1.0.
lang: en
toc: true
toc-depth: 3
numbersections: true
geometry: margin=1in
fontsize: 11pt
monofont: "Berkeley Mono"
monofontoptions:
  - Scale=0.78
linkcolor: RoyalBlue
urlcolor: RoyalBlue
toccolor: black
colorlinks: true
header-includes: |
  \usepackage{fvextra}
  \DefineVerbatimEnvironment{Highlighting}{Verbatim}{breaklines,breaknonspaceingroup,commandchars=\\\{\}}
  \usepackage{etoolbox}
  \AtBeginEnvironment{longtable}{\small}
  \usepackage{booktabs}
  \setlength{\emergencystretch}{3em}
  \usepackage{sectsty}
  \allsectionsfont{\sffamily}
  \usepackage{tikz}
  \usetikzlibrary{arrows.meta,positioning,fit,backgrounds}
---

# Part I — The Project

## Problem statement

`sphmap` ("Sphaerophoria's map") is a **configurable transit + walking path
planner**. The motivating complaint: mainstream map apps make opaque routing
choices — they assume you won't walk a few blocks, they trust bus schedules
implicitly, and they don't let you express preferences ("don't make me walk
uphill", "prefer quiet side streets", "avoid this area at night").

The goal is a router where **cost is fully under your control**. Each map
attribute (a `highway=footway` tag, a `highway=secondary` tag, etc.) can be
assigned a **cost multiplier**, turning costs can be tuned, transit can be
toggled, and start time / walking speed matter (so a missed transfer is
modeled, not hand-waved). You watch the path planner's decisions live and
adjust the weights until it produces a route you actually like.

It was developed live on stream, so the codebase favors *direct, legible* code
over heavy abstraction.

## The big picture

There are two execution environments sharing one core (`App.zig`):

```{=latex}
\begin{figure}[ht]
\centering
\begin{tikzpicture}[
  font=\footnotesize,
  >=Stealth,
  node distance=9mm and 16mm,
  box/.style={draw=black!55, rounded corners=2pt, align=center,
              inner sep=6pt, fill=black!3},
  proc/.style={box, fill=blue!8, draw=blue!55},
  data/.style={box, fill=black!4},
  core/.style={box, fill=blue!6, draw=blue!55, very thick},
  lbl/.style={midway, font=\scriptsize\itshape, fill=white, inner sep=1.5pt},
  arr/.style={->, thick, draw=black!65},
]
  \node[box] (in) {OSM \texttt{.osm} (XML)\\ GTFS \texttt{.zip}\\ image tiles};
  \node[proc, right=of in] (ms)
    {\textbf{\texttt{make\_site}} (CLI)\\[2pt]
     parse OSM + GTFS $\rightarrow$ flat binary\\
     + JSON metadata; link \texttt{www/} + \texttt{index.wasm}};
  \node[data, below=of ms] (out)
    {\texttt{output/}\\[2pt]
     \texttt{map\_data.bin} \;\textbullet\; \texttt{map\_data.json}\\
     \texttt{image\_tile\_data.json}\\
     \texttt{index.html} \;\textbullet\; \texttt{index.js} \;\textbullet\; \texttt{index.wasm}};
  \node[box, below=18mm of out.south west, anchor=north east, xshift=-6mm] (web)
    {\textbf{Browser} (the real UI)\\[2pt]
     loads \texttt{.wasm}, fetches \texttt{map\_data.*},\\
     provides WebGL + \texttt{fetch} as wasm\\
     imports, drives \texttt{App} via exports};
  \node[box, below=18mm of out.south east, anchor=north west, xshift=6mm] (nat)
    {\textbf{Native binaries} (dev/test)\\[2pt]
     \texttt{sphmap} — GLFW/OpenGL + imgui GUI\\
     \texttt{sphmap\_nogui} — headless (valgrind)\\
     \texttt{pp\_benchmark} — router timing};
  \node[core, below=14mm of out, yshift=-30mm]
    (core) {\textbf{Shared core: \texttt{App.zig}}\\[2pt]
     \texttt{map\_data.zig} \;\textbullet\; \texttt{PathPlanner.zig} \;\textbullet\;
     \texttt{Renderer.zig}\\
     \texttt{monitored\_attributes.zig} \;\textbullet\; \texttt{lin.zig}};

  \draw[arr] (in) -- (ms);
  \draw[arr] (ms) -- node[lbl, right] {writes} (out);
  \draw[arr] (out.south) -- ++(0,-4mm) -| (web.north);
  \draw[arr] (out.south) -- ++(0,-4mm) -| (nat.north);
  \draw[arr] (core.north -| web) -- (web.south);
  \draw[arr] (core.north -| nat) -- (nat.south);
\end{tikzpicture}
\caption{Two execution environments (browser WebAssembly and native binaries)
share one rendering-backend-agnostic core, fed by the \texttt{make\_site} data
pipeline.}
\end{figure}
```

The key idea: **the application core is rendering-backend-agnostic.** It talks
to "OpenGL" through a thin set of extern functions (`gui_bindings.zig`). In the
browser those are implemented in JavaScript against WebGL2 (`www/index.js`);
natively they are real OpenGL via `glad` (`native_glfw.zig`). The core never
knows which it is talking to.

## The five build targets

Defined in `build.zig` (one `Builder` struct, one method per artifact):

| Target | Root file | Kind | Links | Purpose |
|--------|-----------|------|-------|---------|
| `index.wasm` | `src/index.zig` | `wasm32-freestanding` exe (no entry, `rdynamic`) | — | The browser app. Exposes `pushMapData`, `init`, `render`, `mouseMove`, `startPath`, … as wasm exports; imports `logWasm`, `gl*`, `fetchTexture` from JS. |
| `make_site` | `src/make_site.zig` | native exe | `sqlite3`, `expat`, libc | Build pipeline: OSM/GTFS → `output/`. |
| `sphmap` | `src/native_glfw.zig` | native exe | cimgui (+imgui), glad, stb_image, glfw3, libc/libc++ | Desktop GUI replica of the web app, with an imgui control panel. Needs a display. |
| `sphmap_nogui` | `src/native_nogui.zig` | native exe | libc | Headless driver that exercises the core (mouse, zoom, path) so it can run under valgrind for leak/UB checking. |
| `pp_benchmark` | `src/pp_benchmark.zig` | native exe | libc | Loads prebuilt map data and times `PathPlanner.run()` over N iterations. |

Build steps: the default (`zig build`) installs everything; `zig build wasm`
builds just the wasm; `zig build pp_benchmark`; `zig build check` type-checks
all artifacts without installing (fast feedback, used by editors/LSP).
`-Dlto=true|false` toggles LTO on the native GUI binary.

## The data format

`make_site` emits a **flat little-endian binary** plus a JSON sidecar.

`map_data.bin` is three concatenated regions:

1. **Points** — interleaved `f32` `lon, lat` pairs. Index = point id. OSM nodes
   first, then GTFS stops.
2. **Ways** — sequences of `u32` point indices, each way delimited by a
   `0xffffffff` sentinel (`parseIndexBuffer` walks these). OSM ways first, then
   transit "ways" (the ordered stop list of each trip).
3. **String table** — length-prefixed (`u16`) strings, for tag keys/values
   referenced by index elsewhere.

`map_data.json` (`Metadata`) holds the bounding box (`min/max lat/lon`), the
byte offsets where nodes end / ways end, the indices where transit nodes/ways
begin, per-way tag pairs, and transit trip stop times.

The split matters: bulk geometry stays as a tight binary blob (cheap to ship
and `@memcpy`/cast into typed slices), while the small structured metadata is
JSON. `App.init` slices the binary into `PointLookup` / `WayLookup` / a
`StringTable` and builds derived structures.

`make_site` builds the transit database by shelling out to the `sqlite3` CLI:
it extracts the GTFS zip into a temp directory, runs
`src/TransitDb/create_sqlite_db.sql` against it (`std.process.run`), then
queries stops/trips/routes (`TransitDb.zig`).

## The core and its collaborators

`App.zig` (a file-as-struct, ~20 KB) is the heart. Notable collaborators:

- **`map_data.zig`** — the data model and most of the cleverness:
  - `PointLookup` / `WayLookup` — typed views over the binary.
  - `NodeAdjacencyMap` — CSR-style adjacency (segment-start offsets + a flat
    neighbor array) built from ways; this is what the router walks.
  - `MapBuckets` / `WayBuckets` — a spatial grid for "what's near this click"
    without scanning every way.
  - `latLongToMeters` / `CoordinateSpaceConverter` / `MeterMetadata` — projects
    lat/long into a local meters space so distances and costs are physical.
  - `NodePairMap`, `WaysForTagPair`, and sidewalk-parenting helpers — relate
    sidewalks to their parent streets.
- **`PathPlanner.zig`** — A\* over the adjacency map. Uses `std.PriorityQueue`
  keyed on f-score; cost combines distance, turning cost, per-attribute
  multipliers, and (optionally) transit. `pp_benchmark` exists to keep this
  fast.
- **`monitored_attributes.zig`** — the "configurable" part: a set of (key, val)
  tag pairs the user is watching, each with a render color and a cost
  multiplier; the UI mutates these and the router/renderer react.
- **`Renderer.zig` / `HeuristicRenderer.zig` / `TextureRenderer.zig` /
  `gl_utils.zig`** — draw geometry, debug overlays, and image tiles via the
  `gui_bindings.zig` GL shim. GLSL shaders live next to them (`*.glsl`,
  `@embedFile`d).
- **`lin.zig`** — small `Point` / `Vec` math.

The web layer (`index.zig`) is almost pure glue: a `GlobalState`, `export fn`s
the JavaScript calls, and chunked upload of the data files into wasm memory
(`global_chunk` + `pushMapData` / `pushMetadata`).

## How to build

Prerequisites:

- **Zig 0.16.0** (the working tree targets 0.16; the original git history
  targeted 0.14 — see Part II).
- System libraries: `glfw3`, `sqlite3`, `expat` (Arch: `glfw`, `sqlite`,
  `expat`). The desktop GUI also needs an OpenGL driver, and `make_site` needs
  the `sqlite3` *CLI* at runtime.
- The `cimgui` git submodule checked out
  (`git submodule update --init --recursive`). `glad` and `stb_image` are
  vendored in-tree.

```bash
zig build            # all five targets → zig-out/bin/
zig build wasm       # just index.wasm
zig build check      # type-check everything, no install (fast)
zig build -Dlto=true # native GUI with LTO
```

> **Library policy (decided during the port):** use system libraries where they
> exist (`glfw3` / `sqlite3` / `expat`); keep `cimgui` / `glad` / `stb_image`
> vendored. There is no usable system `cimgui` that includes the GLFW/OpenGL3
> *backends* the code needs (`cimgui_impl.h`, `ImGui_ImplGlfw_*`,
> `ImGui_ImplOpenGL3_*`); the AUR `cimgui` is core-only and a version behind.
> Compiling the vendored cimgui is the reliable choice, and it is cached in
> `.zig-cache` after the first build.

## How to run

End-to-end (mirrors `lint.sh`):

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

**Web UI:** serve `output/` with any static server (it contains `index.html`,
`index.js`, `index.wasm`, and the data files) and open it. `index.js` fetches
the wasm + data, wires WebGL2 as the GL backend, and calls `init` / `render`.

**Desktop GUI:** `./zig-out/bin/sphmap output` (pass the `output/` directory; it
reads `map_data.bin` / `.json` / `image_tile_data.json` from there).

## How to test and lint

There is no unit-test suite; correctness is guarded by `lint.sh`, the de-facto
CI:

```bash
./lint.sh
```

It runs `prettier -c www`, `zig fmt --check src`, `zig build`, the `make_site`
pipeline above, then runs **`sphmap_nogui`** and **`pp_benchmark`** under
**valgrind** (`--leak-check=full --track-fds=yes --error-exitcode=1`, with
`suppressions.valgrind`). The testing strategy is therefore: *drive the real
core headlessly over real data and assert no leaks, no fd leaks, and no
undefined behavior.* When you add allocations, run `sphmap_nogui` under
valgrind. `pp_benchmark` doubles as a perf regression check; it prints average
path-plan time.

## How to develop

- **Add a routing knob:** thread it through `App` fields, expose an `export fn`
  in `index.zig`, and wire a control in `www/index.js` (plus the imgui panel in
  `native_glfw.zig` if you want it on desktop).
- **Change geometry/costs:** most logic is in `map_data.zig` and
  `PathPlanner.zig`; `monitored_attributes.zig` is the per-tag cost/color layer.
- **Fast loop:** `zig build check` for type errors; `zig build wasm` to iterate
  on the browser app; `sphmap_nogui` for a no-display run.
- **Editor/LSP:** the `check` step exists specifically so ZLS can compile all
  roots without producing binaries.

# Part II — Zig: Idioms, Migration, and Trajectory

## Idiomatic Zig as it appears in this codebase

These are the patterns worth internalizing; this repository is a good,
unpretentious example of each.

- **File-as-struct.** A file whose top level declares fields *is* a struct;
  `const App = @This();` names it, and `@import("App.zig")` yields the type.
  Used for `App`, `MouseTracker`, `Metadata`, `TransitDb`, etc. Methods are just
  `pub fn`s taking `self: *App`.
- **Allocators are explicit and passed in.** Nothing allocates from a hidden
  global. Functions take `alloc: std.mem.Allocator`. The wasm build uses
  `std.heap.wasm_allocator`; native tools use a `DebugAllocator` (leak-checking)
  and free everything so valgrind stays quiet.
- **`defer` / `errdefer` for cleanup.** `defer x.deinit()` for the happy path;
  `errdefer` to unwind partially-constructed state when a later `try` fails (see
  `MapData.init` / `PathPlanner.init`). This is the language's answer to RAII
  without destructors.
- **Errors are values, propagated with `try`.** Error sets are inferred (`!T`).
  Recoverable control flow uses `catch |e| { … }` or `orelse`. The pattern here:
  top-level `export fn`s `catch` and log, while internal functions `try`.
- **Tagged unions + exhaustive `switch`.** CLI option parsing
  (`std.meta.stringToEnum` + `switch (opt)`) and the `Term` / `Cwd` unions. The
  compiler forces you to handle every case.
- **`comptime` for zero-cost generics.** `MapBuckets(comptime T: type)`,
  `NodePairMap(comptime T: type)` are generic containers generated at compile
  time — no runtime type erasure.
  `comptime std.debug.assert(builtin.cpu.arch.endian() == .little)` bakes a
  platform assumption in for free.
- **Slices over pointer+length.** Everything is `[]T` / `[]const u8`;
  `std.mem.asBytes`, `std.mem.span` (for C strings), and `@ptrCast` /
  `@alignCast` at the C boundary.
- **C interop is first-class but explicit.** `@cImport` / `@cInclude` with
  `@cDefine` for feature flags; `[*c]` C pointers; `callconv(.c)` callbacks;
  `extern fn` for the JS/GL boundary. `export fn` makes a Zig function callable
  from C/JS/wasm.
- **Managed vs unmanaged collections.** Choosing one is a real design decision
  in modern Zig (see below).

Style: run `zig fmt` (the repo lints with `zig fmt --check`). Match the
surrounding density — short functions, few comments, names spelled out.

## What changed between 0.14 and 0.16

This was the bulk of the porting effort. The changes cluster into a few themes.
The single biggest one is **"Writergate" / the `Io` interface**: I/O, the
filesystem, time, and subprocesses all moved behind an explicit `std.Io` handle
that you now thread through your program.

### Entry point and `Io`

`main` may now take a parameter that hands you the runtime:

```zig
// 0.14
pub fn main() !void { ... std.process.argsAlloc(alloc) ... }

// 0.16
pub fn main(init: std.process.Init) !void {
    const io = init.io;   // the Io handle — needed for files/time/subprocess
    // init.gpa, init.arena also available
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    ...
}
```

- `std.process.argsAlloc` / `argsWithAllocator` / `std.process.ArgIterator` →
  **`std.process.Args` + `std.process.Args.Iterator`** (obtained from
  `init.minimal.args` / `init.args`). There is no global argv anymore; you must
  take the `Init` parameter.
- If you need neither args nor io, `pub fn main() !void` still works.

### Filesystem: `std.fs` → `std.Io.Dir` / `std.Io.File`

Every file operation now takes `io`:

| 0.14 | 0.16 |
|------|------|
| `std.fs.cwd()` | `std.Io.Dir.cwd()` |
| `dir.openFile(path, .{})` | `dir.openFile(io, path, .{})` |
| `dir.createFile(path, .{})` | `dir.createFile(io, path, .{})` |
| `dir.openDir(path, .{})` | `dir.openDir(io, path, .{})` |
| `f.close()` | `f.close(io)` |
| `f.readToEndAlloc(alloc, max)` | `dir.readFileAlloc(io, path, alloc, .unlimited)` |
| `dir.makePath(p)` | `dir.createDirPath(io, p)` |
| `dir.makeOpenPath(p, .{})` | `dir.createDirPathOpen(io, p, .{})` |
| `dir.deleteTree(p)` / `deleteFile(p)` | `dir.deleteTree(io, p)` / `deleteFile(io, p)` |
| `dir.symLink(t, l, .{})` | `dir.symLink(io, t, l, .{})` |
| `it.next()` (dir iterator) | `it.next(io)` |
| `std.fs.path.relative(alloc, from, to)` | `std.fs.path.relative(alloc, cwd, environ_map, from, to)` |

### Writers and readers ("Writergate")

The old `std.io.*` adaptor zoo collapsed into one unified `std.Io.Writer` /
`std.Io.Reader` with **buffering built in** (you pass the buffer).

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
var fw = file.writer(io, &buf);     // File.Writer; buffering is intrinsic
const w: *std.Io.Writer = &fw.interface;
... w.writeInt(u32, x, .little) ...  // writeInt/writeAll/print still exist
const n = fw.logicalPos();           // replaces countingWriter.bytes_written
try fw.interface.flush();
```

- `std.io.bufferedWriter` / `countingWriter` / `AnyWriter` are gone. Use
  `File.Writer` (`.interface` is the `*std.Io.Writer`); count bytes via
  `File.Writer.logicalPos()` (= file position + buffered).
- Reading a stream: `var fr = file.reader(io, &buf); fr.interface.readSliceShort(dst)`
  returns bytes read (0 at EOF) — the clean replacement for
  `bufferedReader(...).read(...)`.
- `std.fs.File.reader()` / `writer()` now require `io` and a buffer.

### JSON

- `std.json.stringify(v, .{}, writer)` → **`std.json.Stringify.value(v, .{}, writer)`**
  (writer is `*std.Io.Writer`); or `std.json.fmt(v, .{})` for `"{f}"`
  formatting.
- `std.json.reader(alloc, stream)` → **`std.json.Reader.init(alloc, io_reader)`**
  where `io_reader` is `*std.Io.Reader`. `parseFromTokenSource` is unchanged.
- `std.json.parseFromSlice` is unchanged (still the easy path).

### Time and subprocess (also via `Io`)

- `std.time.Instant.now()` / `.since()` →
  **`std.Io.Clock.Timestamp.now(io, .awake)`** then
  `start.durationTo(end).raw.nanoseconds`. (Monotonic clock is now `.awake`;
  wall clock is `.real`.)
- `std.process.Child.run(.{ .allocator, .argv, .cwd_dir })` →
  **`std.process.run(gpa, io, .{ .argv, .cwd = .{ .dir = dir } })`**.
  `RunResult.term` is now a union with **lowercase** tags: `.exited` (was
  `.Exited`), `.signal`, … . Free `result.stdout` / `result.stderr`.
- `std.zip.extract(dir, file.seekableStream(), .{})` →
  **`std.zip.extract(dir, &file_reader, .{})`** (takes a `*File.Reader`).
- `std.posix.getrandom` is gone from that path; seed PRNGs from a clock
  timestamp or `std.crypto.random`.

### Collections

- **`std.ArrayList(T)` is now the *unmanaged* type.** The old managed API
  (`.init(alloc)`, `.append(x)`, `.deinit()`) lives at
  **`std.array_list.Managed(T)`**. Migrating: either switch the type alias
  (minimal diff, keeps call sites) or adopt unmanaged and pass `alloc` to every
  `append` / `deinit`.
- Unmanaged empty-init: `.{}` / `T{}` → **`.empty`** (the struct no longer has
  defaulted fields). For example `std.ArrayListUnmanaged(T).empty`, and
  `@memset(slice, .empty)`.
- **`std.PriorityQueue` went unmanaged too:** `init(alloc, ctx)` → `.empty` (or
  `.initContext(ctx)`); `add` → `push(alloc, x)`; `removeOrNull` → `pop()`;
  `ensureTotalCapacity(n)` → `ensureTotalCapacity(alloc, n)`; `deinit()` →
  `deinit(alloc)`.
- `std.AutoHashMap` / `StringArrayHashMapUnmanaged` are largely unchanged here,
  but prefer `.empty` over `.{}` going forward.

### Allocators

- **`std.heap.GeneralPurposeAllocator(.{})` → `std.heap.DebugAllocator(.{})`**
  (same API; `.init` is provided as `pub const init`). The non-debug general
  allocator is `std.heap.SmpAllocator`.

### Language surface

- **`usingnamespace` was removed.** `pub usingnamespace @cImport(...)` →
  `pub const c = @cImport(...)`, and update importers to reference `.c`
  (`@import("c.zig").c`).
- **`callconv(.C)` → `callconv(.c)`** (calling conventions are lowercase
  enum/union members now). Likewise tagged-union members trend lowercase
  (`.exited`).

### build.zig

The build graph is now **module-centric**:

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
                              .link_libc = true });          // libc/libcpp are module flags
mod.linkSystemLibrary("z", .{});                             // link/include moved to the MODULE
mod.addIncludePath(...); mod.addCMacro("K", "V"); mod.addCSourceFiles(.{ ... });
const exe = b.addExecutable(.{ .name = "x", .root_module = mod });
const lib = b.addLibrary(.{ .name = "y", .linkage = .static, .root_module = libmod });
exe.lto = .none;                                             // was `want_lto: bool`
```

- `root_source_file` / `target` / `optimize` move into a `*Module` created by
  `b.createModule`.
- `addStaticLibrary` / `addSharedLibrary` → `b.addLibrary(.{ .linkage = … })`.
- `linkSystemLibrary` / `addIncludePath` / `addCSourceFiles` / `addCMacro` /
  `linkLibrary` are **methods on the `Module`**, not on the `Compile` step.
  `linkLibC()` / `linkLibCpp()` become `link_libc` / `link_libcpp` flags on the
  module.
- `want_lto: bool` → `lto: ?std.zig.LtoMode` (`.none` / `.full`).

## Where Zig seems to be heading

Having ported across roughly two minor versions in one sitting, the direction
is clear and opinionated:

- **Explicit capabilities over ambient ones.** First allocators, now I/O, time,
  the filesystem, and subprocesses all arrive through handles you pass down
  (`Allocator`, `Io`). Nothing reaches out to "the OS" implicitly. This is great
  for testability (swap in a fake `Io`), for `async` / green-threading (the `Io`
  vtable can be cooperative), and for freestanding/wasm (you simply do not have
  an `Io`). The cost is churn and ceremony: signatures grow an `io` parameter,
  and you thread it everywhere.
- **One good abstraction instead of many adaptors.** "Writergate" replaced a
  pile of `bufferedWriter` / `countingWriter` / `AnyWriter` / `fixedBufferStream`
  combinators with a single buffered `std.Io.Writer` / `Reader`. Less to learn,
  fewer wrapper types, and buffering is no longer something you forget.
- **Managed → unmanaged as the default.** The standard library is pushing toward
  containers that do not store their allocator. It is more honest about
  ownership and lets the allocator vary per call, at the cost of more verbose
  call sites. `Managed(T)` remains for convenience but reads as the legacy path.
- **Removing magic from the language core.** `usingnamespace` is gone; calling
  conventions and union tags are being normalized to lowercase values. The
  language is getting *smaller and more uniform*, deliberately.
- **Stability is still a work in progress.** These are real, frequent breaking
  changes with no in-repo migration shims. The pre-1.0 reality: pin your
  toolchain, expect to do this again, and keep build logic centralized (this
  repository's single `Builder` struct made the `build.zig` port a contained
  edit).

Net: Zig is converging on a coherent thesis — *no hidden control flow, no hidden
allocations, no hidden I/O* — and is willing to break code to get there. For a
project like this (explicit data layout, explicit allocators, a clean C/wasm
boundary) the language fits like a glove; the tax is tracking the moving target
until 1.0.

## What took the most time, and what is worth a closer look

- **The `Io` migration dominated.** Roughly 70% of the port was rediscovering
  where `std.fs` / `std.io` / `std.time` / `std.process` functionality moved and
  threading `io` through call chains (`make_site` → `TransitDb` especially). If
  you only learn one thing about modern Zig, learn the `Io` model.
- **`make_site` + `TransitDb` are the most fragile area.** They touch nearly
  every changed API (subprocess, zip, fs, writers, JSON, random) *and* depend on
  an external `sqlite3` CLI and the GTFS zip layout. Worth isolating behind tests
  or a fake `Io` so future toolchain bumps do not require a full manual
  re-verify.
- **The cimgui / imgui / glad / stb dependency story.** The version-matching trap
  (vendored imgui 1.91 vs system 1.92, cimgui backends not packaged) is the kind
  of thing that silently produces ABI mismatches; keep it vendored unless someone
  packages cimgui *with* backends.
- **Byte-offset bookkeeping in the binary format.** `make_site` records
  `end_nodes` / `end_ways` as stream offsets; under the new writer these come
  from `File.Writer.logicalPos()` (position + buffered). Get the flush/offset
  timing wrong and the reader mis-slices the binary — a good spot to add an
  assertion or a round-trip test.
- **Not yet verified at runtime.** Everything **compiles** and the CLI tools
  handle arguments correctly (verified), but the full `make_site` → render
  pipeline and the desktop GUI were not run end to end against the sample
  OSM/GTFS data. Running `./lint.sh` (valgrind included) is the recommended next
  step to confirm behavior, not just compilation.
