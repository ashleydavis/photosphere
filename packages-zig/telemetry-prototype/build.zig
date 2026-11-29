const std = @import("std");

//
// Builds the telemetry example and its test step.
//
pub fn build(b: *std.Build) !void {
    try loadEnvLocal(b);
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
    // The token telemetry is sent with and the URL it is sent to are built into the code from the environment. A build without
    // either sends nothing.
    const telemetry_options = b.addOptions();
    telemetry_options.addOption(?[]const u8, "source_token", b.graph.environ_map.get("BETTERSTACK_SOURCE_TOKEN"));
    telemetry_options.addOption(?[]const u8, "source_url", b.graph.environ_map.get("BETTERSTACK_SOURCE_URL"));
    exe.root_module.addOptions("telemetry_options", telemetry_options);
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
    // The unit tests build with a fixed test token and URL, so they need no environment variable. The .invalid domain never
    // resolves, so nothing a test sends there leaves the machine.
    const telemetry_test_options = b.addOptions();
    telemetry_test_options.addOption(?[]const u8, "source_token", "test-token");
    telemetry_test_options.addOption(?[]const u8, "source_url", "https://telemetry.invalid");
    telemetry_tests.root_module.addOptions("telemetry_options", telemetry_test_options);
    const run_telemetry_tests = b.addRunArtifact(telemetry_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_telemetry_tests.step);
}

//
// Adds the variables of the git-ignored .env.local to the build's environment, so that no build has to have the file loaded into
// its shell. A variable the environment sets already is kept. The file is looked for in the build root and then in each directory
// above it, nearest first. The file has one NAME=value line per variable, read as a shell's `source` reads it: blank lines and #
// comments are skipped, and one pair of quotes around a value is removed.
//
fn loadEnvLocal(b: *std.Build) !void {
    const io = b.graph.io;
    var directory: ?[]const u8 = try b.build_root.handle.realPathFileAlloc(io, ".", b.allocator);
    const contents = while (directory) |directory_path| : (directory = std.fs.path.dirname(directory_path)) {
        const env_file_path = try std.fs.path.join(b.allocator, &.{ directory_path, ".env.local" });
        break std.Io.Dir.cwd().readFileAlloc(io, env_file_path, b.allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    else {
        return;
    };
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') {
            continue;
        }
        const equals_index = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const name = std.mem.trim(u8, line[0..equals_index], " \t");
        if (b.graph.environ_map.contains(name)) {
            continue;
        }
        var value = std.mem.trim(u8, line[equals_index + 1 ..], " \t");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
            value = value[1 .. value.len - 1];
        }
        try b.graph.environ_map.put(name, value);
    }
}
