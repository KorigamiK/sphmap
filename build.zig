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
        const mod = self.b.createModule(.{
            .root_source_file = self.b.path("src/make_site.zig"),
            .target = self.target,
            .optimize = self.opt,
            .link_libc = true,
        });
        mod.linkSystemLibrary("sqlite3", .{});
        mod.linkSystemLibrary("expat", .{});
        const exe = self.b.addExecutable(.{
            .name = "make_site",
            .root_module = mod,
        });
        _ = self.installAndCheck(exe);
    }

    fn buildApp(self: *Builder) void {
        const wasm = self.b.addExecutable(.{
            .name = "index",
            .root_module = self.b.createModule(.{
                .root_source_file = self.b.path("src/index.zig"),
                .target = self.wasm_target,
                .optimize = self.opt,
            }),
        });
        wasm.entry = .disabled;
        wasm.rdynamic = true;
        const installed = self.installAndCheck(wasm);
        self.wasm_step.dependOn(&installed.step);
    }

    fn buildLinterApp(self: *Builder) void {
        const exe = self.b.addExecutable(.{
            .name = "sphmap_nogui",
            .root_module = self.b.createModule(.{
                .root_source_file = self.b.path("src/native_nogui.zig"),
                .target = self.target,
                .optimize = self.opt,
            }),
        });
        _ = self.installAndCheck(exe);
    }

    fn buildLocalApp(self: *Builder) void {
        const cimgui_mod = self.b.createModule(.{
            .target = self.target,
            .optimize = self.opt,
            .link_libcpp = true,
        });
        cimgui_mod.addCSourceFiles(.{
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
        cimgui_mod.addIncludePath(self.b.path("cimgui"));
        cimgui_mod.addIncludePath(self.b.path("cimgui/generator/output"));
        cimgui_mod.addIncludePath(self.b.path("cimgui/imgui/backends"));
        cimgui_mod.addIncludePath(self.b.path("cimgui/imgui"));
        cimgui_mod.addCMacro("IMGUI_IMPL_API", "extern \"C\"");
        cimgui_mod.linkSystemLibrary("glfw3", .{});
        const cimgui_lib = self.b.addLibrary(.{
            .name = "cimgui",
            .linkage = .static,
            .root_module = cimgui_mod,
        });

        const glad_mod = self.b.createModule(.{
            .target = self.target,
            .optimize = self.opt,
            .link_libc = true,
        });
        glad_mod.addCSourceFiles(.{ .files = &.{"glad/src/glad.c"} });
        glad_mod.addIncludePath(self.b.path("glad/include"));
        const glad_lib = self.b.addLibrary(.{
            .name = "glad",
            .linkage = .static,
            .root_module = glad_mod,
        });

        const stb_mod = self.b.createModule(.{
            .target = self.target,
            .optimize = self.opt,
            .link_libc = true,
        });
        stb_mod.addCSourceFiles(.{ .files = &.{"src/stb_image.c"} });
        stb_mod.addIncludePath(self.b.path("stb_image"));
        const stb_lib = self.b.addLibrary(.{
            .name = "stb_image",
            .linkage = .static,
            .root_module = stb_mod,
        });

        const exe_mod = self.b.createModule(.{
            .root_source_file = self.b.path("src/native_glfw.zig"),
            .target = self.target,
            .optimize = self.opt,
            .link_libc = true,
            .link_libcpp = true,
        });
        exe_mod.addIncludePath(self.b.path("cimgui"));
        exe_mod.addIncludePath(self.b.path("cimgui/generator/output"));
        exe_mod.addIncludePath(self.b.path("cimgui/imgui/backends"));
        exe_mod.addIncludePath(self.b.path("cimgui/imgui"));
        exe_mod.addIncludePath(self.b.path("stb_image"));
        exe_mod.addIncludePath(self.b.path("glad/include"));
        exe_mod.addCMacro("IMGUI_IMPL_API", "extern \"C\"");
        exe_mod.linkLibrary(cimgui_lib);
        exe_mod.linkLibrary(glad_lib);
        exe_mod.linkLibrary(stb_lib);
        exe_mod.linkSystemLibrary("glfw3", .{});

        const exe = self.b.addExecutable(.{
            .name = "sphmap",
            .root_module = exe_mod,
        });
        exe.lto = .none;

        if (self.lto) |val| {
            exe.lto = if (val) .full else .none;
        }

        _ = self.installAndCheck(exe);
    }

    fn buildPathPlannerBenchmark(self: *Builder) void {
        const exe = self.b.addExecutable(.{
            .name = "pp_benchmark",
            .root_module = self.b.createModule(.{
                .root_source_file = self.b.path("src/pp_benchmark.zig"),
                .target = self.target,
                .optimize = self.opt,
            }),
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
