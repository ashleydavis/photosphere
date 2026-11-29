const std = @import("std");

//
// Builds the telemetry example and its test step.
//
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const curl = b.dependency("curl", .{
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "telemetry-prototype",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("curl", curl.module("curl"));
    b.installArtifact(exe);

    const run_step = b.step("run", "Send telemetry to Better Stack");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_tests = b.addRunArtifact(tests);

    const telemetry_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/lib/telemetry.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    telemetry_tests.root_module.addImport("curl", curl.module("curl"));
    const run_telemetry_tests = b.addRunArtifact(telemetry_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_telemetry_tests.step);
}
