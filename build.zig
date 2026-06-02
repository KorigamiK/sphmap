const std = @import("std");

const Builder = struct {
    b: *std.Build,
    opt: std.builtin.OptimizeMode,
    target: std.Build.ResolvedTarget,
    wasm_target: std.Build.ResolvedTarget,
    check_step: *std.Build.Step,
    wasm_step: *std.Build.Step,
    pp_step: *std.Build.Step,
    lto: ?bool,

    fn init(b: *std.Build) Builder {
        const check_step = b.step("check", "check");
        const wasm_step = b.step("wasm", "wasm");
        const lto = b.option(bool, "lto", "");
        const pp_step = b.step("pp_benchmark", "");

        return .{
            .b = b,
            .opt = b.standardOptimizeOption(.{}),
            .target = b.standardTargetOptions(.{}),
            .wasm_target = b.resolveTargetQuery(std.Target.Query.parse(
                .{ .arch_os_abi = "wasm32-freestanding" },
            ) catch unreachable),
            .check_step = check_step,
            .wasm_step = wasm_step,
            .pp_step = pp_step,
            .lto = lto,
        };
    }

    fn installAndCheck(self: *Builder, elem: *std.Build.Step.Compile) *std.Build.Step.InstallArtifact {
        const duped = self.b.allocator.create(std.Build.Step.Compile) catch unreachable;
        duped.* = elem.*;
        self.b.installArtifact(elem);
        const install_artifact = self.b.addInstallArtifact(elem, .{});
        self.b.getInstallStep().dependOn(&install_artifact.step);
        self.check_step.dependOn(&duped.step);
        return install_artifact;
    }

    fn generateMapData(self: *Builder) void {
        const exe = self.b.addExecutable(.{
            .name = "make_site",
            .root_source_file = self.b.path("src/make_site.zig"),
            .target = self.target,
            .optimize = self.opt,
        });
        exe.linkSystemLibrary("sqlite3");
        exe.linkSystemLibrary("expat");
        exe.linkLibC();
        _ = self.installAndCheck(exe);
    }

    fn buildApp(self: *Builder) void {
        const wasm = self.b.addExecutable(.{
            .name = "index",
            .root_source_file = self.b.path("src/index.zig"),
            .target = self.wasm_target,
            .optimize = self.opt,
        });
        wasm.entry = .disabled;
        wasm.rdynamic = true;
        const installed = self.installAndCheck(wasm);
        self.wasm_step.dependOn(&installed.step);
    }

    fn buildLinterApp(self: *Builder) void {
        const exe = self.b.addExecutable(.{
            .name = "sphmap_nogui",
            .root_source_file = self.b.path("src/native_nogui.zig"),
            .target = self.target,
            .optimize = self.opt,
        });
        _ = self.installAndCheck(exe);
    }

    fn buildLocalApp(self: *Builder) void {
        const cimgui_lib = self.b.addStaticLibrary(.{
            .name = "cimgui",
            .target = self.target,
            .optimize = self.opt,
        });
        cimgui_lib.addCSourceFiles(.{
            .files = &.{
                "cimgui/cimgui.cpp",
                "cimgui/imgui/imgui.cpp",
                "cimgui/imgui/imgui_draw.cpp",
                "cimgui/imgui/imgui_demo.cpp",
                "cimgui/imgui/imgui_tables.cpp",
                "cimgui/imgui/imgui_widgets.cpp",
                "cimgui/imgui/backends/imgui_impl_glfw.cpp",
                "cimgui/imgui/backends/imgui_impl_opengl3.cpp",
            },
        });
        cimgui_lib.addIncludePath(self.b.path("cimgui"));
        cimgui_lib.addIncludePath(self.b.path("cimgui/generator/output"));
        cimgui_lib.addIncludePath(self.b.path("cimgui/imgui/backends"));
        cimgui_lib.addIncludePath(self.b.path("cimgui/imgui"));
        cimgui_lib.root_module.addCMacro("IMGUI_IMPL_API", "extern \"C\"");
        cimgui_lib.linkLibCpp();
        // Do not link glfw3 at the library level, let the executable link it
        // cimgui_lib.linkSystemLibrary("glfw3");

        const glad_lib = self.b.addStaticLibrary(.{
            .name = "glad",
            .target = self.target,
            .optimize = self.opt,
        });
        glad_lib.addCSourceFiles(.{ .files = &.{"glad/src/glad.c"} });
        glad_lib.addIncludePath(self.b.path("glad/include"));
        glad_lib.linkLibC();

        const stb_lib = self.b.addStaticLibrary(.{
            .name = "stb_image",
            .target = self.target,
            .optimize = self.opt,
        });
        stb_lib.addCSourceFiles(.{ .files = &.{"src/stb_image.c"} });
        stb_lib.addIncludePath(self.b.path("stb_image"));
        stb_lib.linkLibC();

        const exe = self.b.addExecutable(.{
            .name = "sphmap",
            .root_source_file = self.b.path("src/native_glfw.zig"),
            .target = self.target,
            .optimize = self.opt,
        });
        exe.want_lto = false;

        exe.addIncludePath(self.b.path("cimgui"));
        exe.addIncludePath(self.b.path("cimgui/generator/output"));
        exe.addIncludePath(self.b.path("cimgui/imgui/backends"));
        exe.addIncludePath(self.b.path("cimgui/imgui"));
        exe.addIncludePath(self.b.path("stb_image"));
        exe.addIncludePath(self.b.path("glad/include"));
        exe.root_module.addCMacro("IMGUI_IMPL_API", "extern \"C\"");

        exe.linkLibrary(cimgui_lib);
        exe.linkLibrary(glad_lib);
        exe.linkLibrary(stb_lib);

        exe.linkSystemLibrary("glfw3");
        exe.linkLibC();
        exe.linkLibCpp();

        if (self.lto) |val| {
            exe.want_lto = val;
        }

        _ = self.installAndCheck(exe);
    }

    fn buildPathPlannerBenchmark(self: *Builder) void {
        const exe = self.b.addExecutable(.{
            .name = "pp_benchmark",
            .root_source_file = self.b.path("src/pp_benchmark.zig"),
            .target = self.target,
            .optimize = self.opt,
        });
        const artifact = self.installAndCheck(exe);
        self.pp_step.dependOn(&artifact.step);
    }
};

pub fn build(b: *std.Build) void {
    var builder = Builder.init(b);
    builder.generateMapData();
    builder.buildApp();
    builder.buildPathPlannerBenchmark();
    builder.buildLinterApp();
    builder.buildLocalApp();
}
