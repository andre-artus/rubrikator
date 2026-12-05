//! rubrikator: a Markdown viewer for Windows, built on lattice (window, menus, trees) with
//! mdview's document renderer (vellum for Markdown; qwire for math, SVG and CSS).
//!
//!     zig build run -- D:\notes            (a folder)
//!     zig build run -- D:\notes\README.md  (a file)
//!     zig build test
//!     zig build --release -p zig-out-release   (the build to register with Explorer)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    // `zig build --release` makes a ReleaseSafe build: optimized, with the safety checks kept.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    const lattice = b.dependency("lattice", .{ .target = target, .optimize = optimize });
    const vellum = b.dependency("vellum", .{ .target = target, .optimize = optimize });
    const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("lattice", lattice.module("lattice"));
    mod.addImport("vellum", vellum.module("vellum"));
    mod.addImport("qmath", qwire.module("math"));
    mod.addImport("qsvg", qwire.module("svg"));
    mod.addImport("qdraw", qwire.module("draw"));
    mod.addImport("qdiag", qwire.module("diag"));
    mod.addImport("qcss", qwire.module("css"));
    mod.addImport("qwin", qwire.module("win"));
    for ([_][]const u8{ "kernel32", "user32", "gdi32", "d2d1", "dwrite", "shell32", "advapi32", "dwmapi", "ole32", "shlwapi" }) |lib| mod.linkSystemLibrary(lib, .{});
    // Icon and version info (res/rubrikator.ico comes from scripts/make-icon.ps1).
    mod.addWin32ResourceFile(.{ .file = b.path("res/rubrikator.rc") });

    const exe = b.addExecutable(.{
        .name = "rubrikator",
        .root_module = mod,
        .win32_manifest = b.path("res/rubrikator.manifest"),
    });
    exe.subsystem = .windows;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run rubrikator").dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    addTests(b, test_step, target, optimize, lattice, vellum, qwire);
}

/// One test binary per source file that has tests (as in mdview): the renderer's files are
/// tested on their own, with the samples they read.
fn addTests(b: *std.Build, step: *std.Build.Step, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, lattice: *std.Build.Dependency, vellum: *std.Build.Dependency, qwire: *std.Build.Dependency) void {
    const renderer_libs = &[_][]const u8{ "kernel32", "user32", "gdi32", "d2d1", "dwrite", "ole32", "advapi32", "shell32" };
    const Spec = struct { file: []const u8, lattice: bool = false };
    const specs = [_]Spec{
        .{ .file = "src/tests.zig", .lattice = true },
        .{ .file = "src/doc.zig" },
        .{ .file = "src/images.zig" },
        .{ .file = "src/math.zig" },
        .{ .file = "src/warnings.zig" },
        .{ .file = "src/style.zig" },
        .{ .file = "src/tasks.zig" },
        .{ .file = "src/view.zig" },
        .{ .file = "src/lightbox.zig" },
    };
    const samples = [_][2][]const u8{
        .{ "handbook.md", "samples/handbook.md" },
        .{ "sample_rubrikator.css", "samples/project/rubrikator.css" },
        .{ "sample_extra.css", "samples/project/extra.css" },
        .{ "sample_macros.tex", "samples/project/macros.tex" },
        .{ "sample_extra_macros.tex", "samples/project/extra-macros.tex" },
    };
    for (specs) |s| {
        const m = b.createModule(.{ .root_source_file = b.path(s.file), .target = target, .optimize = optimize });
        if (s.lattice) m.addImport("lattice", lattice.module("lattice"));
        m.addImport("vellum", vellum.module("vellum"));
        m.addImport("qmath", qwire.module("math"));
        m.addImport("qsvg", qwire.module("svg"));
        m.addImport("qdraw", qwire.module("draw"));
        m.addImport("qdiag", qwire.module("diag"));
        m.addImport("qcss", qwire.module("css"));
        m.addImport("qwin", qwire.module("win"));
        for (samples) |sm| m.addAnonymousImport(sm[0], .{ .root_source_file = b.path(sm[1]) });
        for (renderer_libs) |lib| m.linkSystemLibrary(lib, .{});
        step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }
}
