const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "voipdialer",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    // Codecs (Opus, G.722) are loaded at runtime with dlopen, so the build
    // needs libc but no codec development packages.
    exe.linkLibC();
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run voipdialer");
    run_step.dependOn(&run_cmd.step);

    // Compile-only check that the sources stay cross-compilable: this builds a
    // Windows binary but never installs it. `zig build check-windows` fails on
    // POSIX-only code that slipped past a platform guard.
    const windows_exe = b.addExecutable(.{
        .name = "voipdialer",
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .abi = .gnu,
        }),
        .optimize = .Debug,
    });
    windows_exe.linkLibC();
    const check_windows = b.step("check-windows", "Cross-compile for x86_64-windows-gnu (compile check only)");
    check_windows.dependOn(&windows_exe.step);

    // ReleaseSafe keeps every safety check but drops std's Debug-only
    // "error.Unexpected" stack dumps, which a test that exercises a failing
    // syscall would otherwise print on Windows. Pass -Dtest-debug when a
    // trace is exactly what you need.
    const test_debug = b.option(bool, "test-debug", "Build the unit tests in Debug") orelse false;
    const unit_tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = if (test_debug) .Debug else .ReleaseSafe,
    });
    unit_tests.linkLibC();
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
