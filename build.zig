const std = @import("std");

/// The library modules (core, SDL shim, GPU backend, stb font backend) built for
/// one optimization mode.
const Libs = struct {
    core: *std.Build.Module,
    sdl: *std.Build.Module,
    gpu: *std.Build.Module,
    stb: *std.Build.Module,
    sdl_c: *std.Build.Module,
};

/// Where SDL3 comes from for one target.
const Sdl = struct {
    include: ?std.Build.LazyPath = null,
    /// A directory to search for the library (`-Dsdl_lib`).
    lib_dir: ?std.Build.LazyPath = null,
    /// An import library to link directly (the downloaded Windows package).
    import_lib: ?std.Build.LazyPath = null,
    /// The DLL that has to sit beside a Windows program.
    dll: ?std.Build.LazyPath = null,
    /// Link the system's `sdl3` (found with pkg-config).
    system: bool = false,

    fn find(b: *std.Build, target: std.Build.ResolvedTarget, include: ?[]const u8, lib_dir: ?[]const u8) Sdl {
        const windows = target.result.os.tag == .windows;
        if (include != null or lib_dir != null) {
            var s: Sdl = .{};
            if (include) |p| s.include = .{ .cwd_relative = p };
            if (lib_dir) |p| {
                s.lib_dir = .{ .cwd_relative = p };
                if (windows) s.dll = .{ .cwd_relative = b.pathJoin(&.{ p, "SDL3.dll" }) };
            }
            return s;
        }
        if (!windows) return .{ .system = true };
        const arch = switch (target.result.cpu.arch) {
            .x86_64 => "x64",
            .aarch64 => "arm64",
            .x86 => "x86",
            else => @panic("no prebuilt SDL3 for this CPU: pass -Dsdl_include and -Dsdl_lib"),
        };
        // Fetched only when a Windows target asks for it. Null on the first pass:
        // the build runs again once it has been downloaded.
        const dep = b.lazyDependency("sdl3_windows", .{}) orelse return .{};
        return .{
            .include = dep.path("include"),
            .import_lib = dep.path(b.fmt("lib/{s}/SDL3.lib", .{arch})),
            .dll = dep.path(b.fmt("lib/{s}/SDL3.dll", .{arch})),
        };
    }

    fn link(s: Sdl, m: *std.Build.Module) void {
        if (s.include) |p| m.addIncludePath(p);
        if (s.system) return m.linkSystemLibrary("sdl3", .{});
        if (s.import_lib) |p| return m.addObjectFile(p);
        if (s.lib_dir) |p| {
            m.addLibraryPath(p);
            m.linkSystemLibrary("SDL3", .{ .use_pkg_config = .no });
        }
    }
};

const Checks = struct { ui_checks: ?bool, ui_strict: bool };

fn makeLibs(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, exported: bool, checks: Checks, sdl: Sdl) Libs {
    // Shadow-copy dirty checker: on in Debug and ReleaseSafe, off in
    // ReleaseFast/ReleaseSmall (unless overridden with -Dui_checks).
    const ui_checks = checks.ui_checks orelse (optimize == .debug or optimize == .safe);
    const ui_strict = checks.ui_strict;

    const options = b.addOptions();
    options.addOption(bool, "ui_checks", ui_checks);
    options.addOption(bool, "ui_strict", ui_strict);

    const core_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const core = if (exported) b.addModule("zigui", core_opts) else b.createModule(core_opts);
    core.addOptions("build_options", options);
    // The comptime debugger's build script and patch ship inside the IDE (`dap/zigct.zig`
    // writes them out when the user asks for zigct), so a project needs no copy of this repo.
    core.addAnonymousImport("zigct_build_sh", .{ .root_source_file = b.path("tools/zigct/build.sh") });
    core.addAnonymousImport("zigct_patch_0001", .{ .root_source_file = b.path("tools/zigct/patches/0.17.0/0001-zigct-comptime-debugger.patch") });

    // SDL3 platform shim. Kept out of the core module so core and its tests
    // never need SDL. `Sdl.find` says where SDL3 comes from.
    const sdl_c = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/sdl_c.h"),
        .target = target,
        .optimize = optimize,
    });
    if (sdl.include) |p| sdl_c.addIncludePath(p);
    if (sdl.system) sdl_c.linkSystemLibrary("sdl3", .{});
    const sdl_c_mod = sdl_c.createModule();
    sdl.link(sdl_c_mod);

    const sdl_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/platform/sdl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    };
    const sdl_mod = if (exported) b.addModule("zigui_sdl", sdl_opts) else b.createModule(sdl_opts);
    sdl_mod.addImport("sdl_c", sdl_c_mod);
    sdl_mod.addImport("zigui", core);

    // SDL3 GPU renderer backend (Vulkan today). Shaders are SPIR-V committed
    // under src/platform/shaders; `zig build shaders` regenerates them (needs glslc).
    const gpu_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/platform/sdl_gpu.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    };
    const gpu_mod = if (exported) b.addModule("zigui_gpu", gpu_opts) else b.createModule(gpu_opts);
    gpu_mod.addImport("sdl_c", sdl_c_mod);
    gpu_mod.addImport("zigui", core);

    // stb_truetype font backend. Separate module so core never needs C.
    const stb_c = b.addTranslateC(.{
        .root_source_file = b.path("src/text/stb_c.h"),
        .target = target,
        .optimize = optimize,
    });
    stb_c.addIncludePath(b.path("third_party/stb"));
    const stb_opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/text/stb.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    };
    const stb_mod = if (exported) b.addModule("zigui_stb", stb_opts) else b.createModule(stb_opts);
    stb_mod.addImport("zigui", core);
    stb_mod.addImport("stb_c", stb_c.createModule());
    stb_mod.addIncludePath(b.path("third_party/stb"));
    stb_mod.addCSourceFile(.{ .file = b.path("src/text/stb_impl.c"), .flags = &.{} });

    return .{ .core = core, .sdl = sdl_mod, .gpu = gpu_mod, .stb = stb_mod, .sdl_c = sdl_c_mod };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The example programs are interactive and software rendering in a Debug
    // build is far too slow to judge them by, so they default to ReleaseSafe
    // (still checked, but optimized). `-Dexample_optimize=Debug` to debug them.
    const example_optimize = b.option(
        std.builtin.OptimizeMode,
        "example_optimize",
        "Optimization mode for the example programs (default ReleaseSafe when building Debug)",
    ) orelse (if (optimize == .debug) .safe else optimize);

    // -Dui_checks=true|false forces the debug checks on or off; -Dui_strict makes
    // the dirty checker panic instead of logging.
    const checks: Checks = .{
        .ui_checks = b.option(bool, "ui_checks", "Enable debug checks such as the shadow-copy dirty checker"),
        .ui_strict = b.option(bool, "ui_strict", "Make debug checks panic instead of logging warnings") orelse false,
    };
    const sdl = Sdl.find(
        b,
        target,
        b.option([]const u8, "sdl_include", "Directory holding SDL3/SDL.h (default: system on Linux/macOS, downloaded on Windows)"),
        b.option([]const u8, "sdl_lib", "Directory holding the SDL3 library (and SDL3.dll on Windows)"),
    );
    // Windows: programs need SDL3.dll beside them. A project depending on zigui
    // installs it with `dep.namedLazyPath("SDL3.dll")`.
    if (sdl.dll) |dll| {
        b.addNamedLazyPath("SDL3.dll", dll);
        b.getInstallStep().dependOn(&b.addInstallBinFile(dll, "SDL3.dll").step);
    }
    const libs = makeLibs(b, target, optimize, true, checks, sdl);
    const ex = if (example_optimize == optimize) libs else makeLibs(b, target, example_optimize, false, checks, sdl);

    const tests = b.addTest(.{ .root_module = libs.core });
    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);

    // Boundary check: no C calling conventions or extern types in the Zig core.
    const boundary = b.addExecutable(.{
        .name = "check_boundary",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/check_boundary.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_boundary = b.addRunArtifact(boundary);
    run_boundary.setCwd(b.path("."));
    const boundary_step = b.step("check-boundary", "Fail if C-convention code appears in the Zig core");
    boundary_step.dependOn(&run_boundary.step);
    test_step.dependOn(&run_boundary.step);
    const boundary_tests = b.addTest(.{ .root_module = boundary.root_module });
    test_step.dependOn(&b.addRunArtifact(boundary_tests).step);

    const gpu_tests = b.addTest(.{ .root_module = libs.gpu });
    const run_gpu_tests = b.addRunArtifact(gpu_tests);
    // Windows looks for DLLs in the working directory too; these tests do not care where they run.
    if (sdl.dll) |dll| run_gpu_tests.setCwd(dll.dirname());
    test_step.dependOn(&run_gpu_tests.step);
    const stb_tests = b.addTest(.{ .root_module = libs.stb });
    test_step.dependOn(&b.addRunArtifact(stb_tests).step);

    const shaders_step = b.step("shaders", "Recompile the GLSL shaders to SPIR-V (needs glslc)");
    for ([_][2][]const u8{ .{ "vertex", "ui.vert" }, .{ "fragment", "ui.frag" } }) |sh| {
        const run = b.addSystemCommand(&.{
            "glslc",
            b.fmt("-fshader-stage={s}", .{sh[0]}),
            b.fmt("src/platform/shaders/{s}", .{sh[1]}),
            "-o",
            b.fmt("src/platform/shaders/{s}.spv", .{sh[1]}),
        });
        run.setCwd(b.path("."));
        shaders_step.dependOn(&run.step);
    }

    const demo = addExample(b, ex, target, example_optimize, "demo", "examples/demo.zig", true);
    b.installArtifact(demo);
    const dedit = addExample(b, ex, target, example_optimize, "dedit", "examples/dedit.zig", false);
    const builder_exe = addExample(b, ex, target, example_optimize, "builder", "examples/builder.zig", false);
    b.installArtifact(builder_exe);
    const workbench_exe = addExample(b, ex, target, example_optimize, "workbench", "examples/workbench.zig", false);
    b.installArtifact(workbench_exe);
    const docking_exe = addExample(b, ex, target, example_optimize, "docking", "examples/docking.zig", false);
    b.installArtifact(docking_exe);
    const ide_exe = addExample(b, ex, target, example_optimize, "ide", "examples/ide.zig", false);
    b.installArtifact(ide_exe);
    const paint_exe = addExample(b, ex, target, example_optimize, "paint", "examples/paint.zig", false);
    b.installArtifact(paint_exe);

    const run_demo = runExample(b, demo, sdl);
    const demo_step = b.step("demo", "Build and run the demo window (needs SDL3)");
    demo_step.dependOn(&run_demo.step);

    const run_builder = runExample(b, builder_exe, sdl);
    const builder_step = b.step("builder", "Build and run the UI builder (edits ui.zon; or run zig-out/bin/builder FILE)");
    builder_step.dependOn(&run_builder.step);

    const run_workbench = runExample(b, workbench_exe, sdl);
    const workbench_step = b.step("workbench", "Build and run the workbench: ZON text beside the visual builder");
    workbench_step.dependOn(&run_workbench.step);

    const run_ide = runExample(b, ide_exe, sdl);
    const ide_step = b.step("ide", "Build and run the IDE on a folder (default: the current one)");
    ide_step.dependOn(&run_ide.step);

    const run_docking = runExample(b, docking_exe, sdl);
    const docking_step = b.step("docking", "Build and run the docking demo (tabs, splits, floating panels)");
    docking_step.dependOn(&run_docking.step);

    const run_paint = runExample(b, paint_exe, sdl);
    const paint_step = b.step("paint", "Build and run the paint example (canvas with an offscreen surface)");
    paint_step.dependOn(&run_paint.step);

    const run_dedit = runExample(b, dedit, sdl);
    const dedit_step = b.step("dedit", "Build and run the demo editor");
    dedit_step.dependOn(&run_dedit.step);
}

/// The step that runs an example. On Windows the program and SDL3.dll are
/// copied side by side first, because there is no rpath.
fn runExample(b: *std.Build, exe: *std.Build.Step.Compile, sdl: Sdl) *std.Build.Step.Run {
    const dll = sdl.dll orelse return b.addRunArtifact(exe);
    const dir = b.addWriteFiles();
    const program = dir.addCopyFile(exe.getEmittedBin(), b.fmt("{s}.exe", .{exe.name}));
    _ = dir.addCopyFile(dll, "SDL3.dll");
    const run = std.Build.Step.Run.create(b, b.fmt("run {s}", .{exe.name}));
    run.addFileArg(program);
    run.stdio = .inherit;
    return run;
}

fn addExample(
    b: *std.Build,
    libs: Libs,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    path: []const u8,
    with_gpu: bool,
) *std.Build.Step.Compile {
    const m = b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    m.addImport("zigui", libs.core);
    m.addImport("zigui_sdl", libs.sdl);
    m.addImport("zigui_stb", libs.stb);
    if (with_gpu) m.addImport("zigui_gpu", libs.gpu);
    return b.addExecutable(.{ .name = name, .root_module = m });
}
