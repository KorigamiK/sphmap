# Repository Guidelines

## Project Structure & Module Organization

This is a Zig 0.16 transit and walking path-planning project. Core source lives in `src/`: `App.zig` coordinates the application, `PathPlanner.zig` handles routing, `map_data.zig` models geometry, and `Renderer.zig` plus adjacent `*.glsl` files handle rendering. Web assets are in `www/`. Sample OSM and GTFS data live under `res/`, documentation under `docs/`, and vendored/native dependencies under `cimgui/`, `glad/`, and `stb_image/`. Build configuration is centralized in `build.zig`.

## Build, Test, and Development Commands

- `zig build`: builds all main artifacts into `zig-out/bin/`, including `index.wasm`, `make_site`, `sphmap`, `sphmap_nogui`, and `pp_benchmark`.
- `zig build check`: type-checks all configured artifacts without relying on a manual run path; use this for quick feedback.
- `zig build wasm`: builds the browser WebAssembly target.
- `zig build pp_benchmark`: builds the path-planner benchmark binary.
- `./lint.sh`: runs Prettier checks for `www/`, Zig format checks for `src/`, builds, generates sample output data, then runs Valgrind checks.

For end-to-end local data generation, follow the `make_site` invocation in `lint.sh` after creating `reduced_transit.zip` from `res/gtfs/`.

## Coding Style & Naming Conventions

Run `zig fmt src` before committing Zig changes, and keep `prettier -c www` clean for web assets. Match existing Zig conventions: 4-space indentation from `zig fmt`, `PascalCase` for major file-as-struct modules such as `App.zig` and `TransitDb.zig`, and descriptive `camelCase` functions such as `buildLocalApp`. Keep comments sparse and focused on non-obvious data layout, ownership, or rendering details.

## Testing Guidelines

There is no dedicated unit-test suite in the current tree. Treat `./lint.sh` as the main regression check because it exercises formatting, build integrity, site generation, headless app execution, and `pp_benchmark` under Valgrind. For routing or allocation changes, run at least `zig build check` and prefer the full `./lint.sh` before opening a PR.

## Commit & Pull Request Guidelines

History uses short imperative or scoped messages, for example `ci: bump setup-zig...`, `docs: add...`, and `Port from Zig...`. Keep commits focused and mention the affected area when useful. PRs should include a concise description, any linked issue, platform notes for build or dependency changes, and the verification command output, especially `zig build` or `./lint.sh`.

## Security & Configuration Tips

Do not commit generated `output/`, `zig-out/`, `.zig-cache/`, or local transit archives unless explicitly needed. System dependencies include `glfw3`, `sqlite3`, `expat`, `pkg-config`, and Zig 0.16.0; keep vendored dependency updates separate from application logic changes.
