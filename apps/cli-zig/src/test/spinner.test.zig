const std = @import("std");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const MockLog = @import("mock-log.zig").MockLog;

const spinner = cli.spinner.spinner;

//
// Captures what the console log writes while a test runs.
//
const ICapture = struct {
    // What was written to stdout.
    stdout: std.Io.Writer.Allocating,

    // What was written to stderr.
    stderr: std.Io.Writer.Allocating,
};

//
// Starts capturing the console output.
//
fn startCapture(allocator: std.mem.Allocator) !*ICapture {
    const capture = try allocator.create(ICapture);
    capture.* = .{
        .stdout = std.Io.Writer.Allocating.init(allocator),
        .stderr = std.Io.Writer.Allocating.init(allocator),
    };
    utils.console.setCapture(&capture.stdout.writer, &capture.stderr.writer);
    return capture;
}

//
// Stops capturing and frees the capture.
//
fn stopCapture(allocator: std.mem.Allocator, capture: *ICapture) void {
    utils.console.setCapture(null, null);
    capture.stdout.deinit();
    capture.stderr.deinit();
    allocator.destroy(capture);
}

test "uses the animated spinner when a user is watching" {
    const allocator = std.testing.allocator;
    const capture = try startCapture(allocator);
    defer stopCapture(allocator, capture);
    var mock = MockLog.init(allocator);
    defer mock.deinit();

    const spin = try spinner(allocator, std.testing.io, true);
    defer switch (spin) {
        .animated => |animated| cli.prompts.spinner_module.deinitSpinner(allocator, animated),
        .plain => {},
    };

    // The animated spinner draws on the terminal; starting it here would draw on the test runner's stdout, so the
    // test checks which kind it is and that nothing was logged.
    try std.testing.expect(spin == .animated);
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expectEqual(@as(usize, 0), mock.callCount(.info));
}

test "does not create an animated spinner when non-interactive" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const capture = try startCapture(allocator);
    defer stopCapture(allocator, capture);

    // The animated spinner takes hold of the terminal, which stops the process outright when it
    // is not the terminal's foreground job. With --yes there is nobody watching it anyway.
    const spin = try spinner(allocator, std.testing.io, false);

    try spin.start(log, "Waiting");

    try std.testing.expect(spin == .plain);
}

test "reports the same messages as plain log lines when non-interactive" {
    const allocator = std.testing.allocator;
    const capture = try startCapture(allocator);
    defer stopCapture(allocator, capture);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    const spin = try spinner(allocator, std.testing.io, false);

    try spin.start(log, "Waiting for sender");
    spin.message(log, "Still waiting");
    try spin.stop(log, "Payload received");

    try std.testing.expect(mock.wasCalledWith(.info, "Waiting for sender"));
    try std.testing.expect(mock.wasCalledWith(.info, "Still waiting"));
    try std.testing.expect(mock.wasCalledWith(.info, "Payload received"));
    try std.testing.expectEqualStrings("", capture.stdout.written());
}

test "reports nothing as cancelled when non-interactive" {
    const spin = try spinner(std.testing.allocator, std.testing.io, false);

    try std.testing.expect(!spin.isCancelled());
}
