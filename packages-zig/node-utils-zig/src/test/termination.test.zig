const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const test_options = @import("test-options");
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const termination = node_utils.termination;

//
// Records the calls made to a termination callback.
//
const CallbackRecorder = struct {
    // Exit codes passed to the callback, in call order.
    exitCodes: [8]u8 = undefined,

    // Number of calls.
    calls: usize = 0,

    // When true the callback throws.
    fails: bool = false,

    //
    // The termination callback.
    //
    fn callback(context: ?*anyopaque, _: std.mem.Allocator, io: std.Io, _: ILog, exitCode: u8) anyerror!void {
        _ = io;
        const self: *CallbackRecorder = @ptrCast(@alignCast(context.?));
        self.exitCodes[self.calls] = exitCode;
        self.calls += 1;
        if (self.fails) {
            return utils.errors.throwError("Callback failed", .{});
        }
    }

    //
    // Gets the TerminationCallback for this recorder.
    //
    fn terminationCallback(self: *CallbackRecorder) termination.TerminationCallback {
        return .{ .context = self, .function = callback };
    }
};

test "invokeTerminationCallbacks calls every registered callback in order with the exit code" {
    const log = utils.mute_log.MuteLog.init();
    const io = std.testing.io;
    termination.clearTerminationCallbacks();
    defer termination.clearTerminationCallbacks();
    var first: CallbackRecorder = .{};
    var second: CallbackRecorder = .{};
    try termination.registerTerminationCallback(io, first.terminationCallback());
    try termination.registerTerminationCallback(io, second.terminationCallback());

    try termination.invokeTerminationCallbacks(io, std.testing.allocator, log, 3);

    try std.testing.expectEqual(@as(usize, 1), first.calls);
    try std.testing.expectEqual(@as(u8, 3), first.exitCodes[0]);
    try std.testing.expectEqual(@as(usize, 1), second.calls);
    try std.testing.expectEqual(@as(u8, 3), second.exitCodes[0]);
}

test "unregisterTerminationCallback removes the callback that closes over the context" {
    const log = utils.mute_log.MuteLog.init();
    const io = std.testing.io;
    termination.clearTerminationCallbacks();
    defer termination.clearTerminationCallbacks();
    var first: CallbackRecorder = .{};
    var second: CallbackRecorder = .{};
    try termination.registerTerminationCallback(io, first.terminationCallback());
    try termination.registerTerminationCallback(io, second.terminationCallback());

    termination.unregisterTerminationCallback(first.terminationCallback().context);

    try termination.invokeTerminationCallbacks(io, std.testing.allocator, log, 0);
    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expectEqual(@as(usize, 1), second.calls);
}

test "invokeTerminationCallbacks stops at a callback that throws" {
    const log = utils.mute_log.MuteLog.init();
    const io = std.testing.io;
    termination.clearTerminationCallbacks();
    defer termination.clearTerminationCallbacks();
    var failing: CallbackRecorder = .{ .fails = true };
    var after: CallbackRecorder = .{};
    try termination.registerTerminationCallback(io, failing.terminationCallback());
    try termination.registerTerminationCallback(io, after.terminationCallback());

    try std.testing.expectError(error.Thrown, termination.invokeTerminationCallbacks(io, std.testing.allocator, log, 0));
    try std.testing.expectEqual(@as(usize, 0), after.calls);
}

test "exit terminates the process (compiled, not run: it would end the test process)" {
    const exit_pointer: *const fn (std.Io, std.mem.Allocator, ILog, u8) noreturn = &termination.exit;
    try std.testing.expect(@intFromPtr(exit_pointer) != 0);
}

test "exit runs the termination callbacks, then logs the exit code like the 'exit' handler and exits with it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ test_options.termination_child_path, "exit-verbose" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var buffer: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const output = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(output);
    const term = try child.wait(io);

    try std.testing.expectEqualStrings("callback 7\nProcess exiting with code: 7\n", output);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, term);
}

//
// What a terminated child process wrote and how it exited.
//
const ChildOutcome = struct {
    // The exit code of the child.
    exitCode: u8,

    // Everything the child wrote to stdout after "ready".
    output: []const u8,

    // Everything the child wrote to stderr, where a console log writes its errors, the signal watcher thread's included.
    errorOutput: []const u8,
};

//
// Frees the output a child wrote.
//
fn freeOutcome(allocator: std.mem.Allocator, outcome: ChildOutcome) void {
    allocator.free(outcome.output);
    allocator.free(outcome.errorOutput);
}

//
// Starts the termination child with the callback mode, waits for it to be ready, sends it the signal and
// waits for it to exit.
//
fn terminateChild(allocator: std.mem.Allocator, callbackMode: []const u8, signal: std.posix.SIG) !ChildOutcome {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ test_options.termination_child_path, callbackMode },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffer: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const ready = try reader.interface.takeDelimiterExclusive('\n');
    try std.testing.expectEqualStrings("ready", ready);
    reader.interface.toss(1);
    try std.posix.kill(child.id.?, signal);
    const output = try reader.interface.allocRemaining(allocator, .unlimited);
    var error_buffer: [256]u8 = undefined;
    var error_reader = child.stderr.?.readerStreaming(io, &error_buffer);
    const errorOutput = try error_reader.interface.allocRemaining(allocator, .unlimited);
    const term = try child.wait(io);
    const exitCode: u8 = switch (term) {
        .exited => |code| code,
        else => return error.ChildDidNotExit,
    };
    return .{
        .exitCode = exitCode,
        .output = output,
        .errorOutput = errorOutput,
    };
}

test "SIGTERM runs the termination callbacks and exits with EXIT_SUCCESS" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    const outcome = try terminateChild(std.testing.allocator, "succeed", .TERM);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_SUCCESS, outcome.exitCode);
}

test "SIGINT whose callbacks throw runs them again with EXIT_FAILURE and exits with EXIT_SIGINT_CLEANUP_FAILED" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    const outcome = try terminateChild(std.testing.allocator, "fail-once", .INT);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\ncallback 1\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_SIGINT_CLEANUP_FAILED, outcome.exitCode);
}

test "callbacks that throw again during a signal shutdown end it like an unhandled rejection" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    const outcome = try terminateChild(std.testing.allocator, "fail-always", .TERM);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\ncallback 1\ncallback 65\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_UNHANDLED_REJECTION_CLEANUP_FAILED, outcome.exitCode);
}

test "the unhandled rejection of a failed signal shutdown logs the thrown error as new Error(reason) does" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    // The signal watcher thread writes to its own console log, so its lines are on stderr and the callbacks' on stdout. The
    // rejection's reason is the Error the handler threw, and `new Error(reason)` takes String(reason) as its message.
    const outcome = try terminateChild(std.testing.allocator, "fail-always", .TERM);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\ncallback 1\ncallback 65\n", outcome.output);
    try std.testing.expectEqualStrings(
        "Error during SIGTERM shutdown.\nError: Callback failed\n" ++
            "Unhandled promise rejection.\nError: Error: Callback failed\n" ++
            "Error during unhandled rejection shutdown.\nError: Callback failed\n",
        outcome.errorOutput,
    );
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_UNHANDLED_REJECTION_CLEANUP_FAILED, outcome.exitCode);
}

//
// Runs the termination child with the callback mode to its end and returns what it wrote and its exit code.
//
fn runChild(allocator: std.mem.Allocator, callbackMode: []const u8) !ChildOutcome {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ test_options.termination_child_path, callbackMode },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var buffer: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const output = try reader.interface.allocRemaining(allocator, .unlimited);
    var error_buffer: [256]u8 = undefined;
    var error_reader = child.stderr.?.readerStreaming(io, &error_buffer);
    const errorOutput = try error_reader.interface.allocRemaining(allocator, .unlimited);
    const term = try child.wait(io);
    const exitCode: u8 = switch (term) {
        .exited => |code| code,
        else => return error.ChildDidNotExit,
    };
    return .{
        .exitCode = exitCode,
        .output = output,
        .errorOutput = errorOutput,
    };
}

test "an uncaught exception is logged, runs the termination callbacks and exits with EXIT_UNCAUGHT_EXCEPTION" {

    const outcome = try runChild(std.testing.allocator, "uncaught");
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("exception Uncaught exception. Boom\ncallback 64\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_UNCAUGHT_EXCEPTION, outcome.exitCode);
}

test "an uncaught exception whose callbacks throw exits with EXIT_UNCAUGHT_EXCEPTION_CLEANUP_FAILED" {

    const outcome = try runChild(std.testing.allocator, "uncaught-fail");
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("exception Uncaught exception. Boom\ncallback 64\nexception Error during uncaught exception shutdown. Callback failed\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_UNCAUGHT_EXCEPTION_CLEANUP_FAILED, outcome.exitCode);
}

test "exit whose callbacks throw logs the error and exits with EXIT_TERMINATION_CALLBACKS_THREW" {

    const outcome = try runChild(std.testing.allocator, "exit-fail");
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 7\nexception Error during exit termination callbacks. Callback failed\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_TERMINATION_CALLBACKS_THREW, outcome.exitCode);
}

test "an uncaught exception before the termination handlers are set up exits with 1, as Bun does" {

    const outcome = try runChild(std.testing.allocator, "uncaught-uninitialized");
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("", outcome.output);
    try std.testing.expectEqual(@as(u8, 1), outcome.exitCode);
}

test "registering a second callback keeps the handlers set up once, and both callbacks run on SIGTERM" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    const outcome = try terminateChild(std.testing.allocator, "register-twice", .TERM);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\ncallback 0\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_SUCCESS, outcome.exitCode);
}

//
// Goal: the main thread ending the process while a signal is already ending it leaves the callbacks to the signal. Method: the child
// calls exit with 7 while its callback is still running for SIGTERM, which would call the callback a second time, with 7.
//
test "exit during a signal shutdown does not run the callbacks again" {
    if (builtin.os.tag == .windows) {
        // Windows has no signals: Ctrl+C reaches a console process through its console control handler.
        return error.SkipZigTest;
    }

    const outcome = try terminateChild(std.testing.allocator, "exit-during-signal", .TERM);
    defer freeOutcome(std.testing.allocator, outcome);

    try std.testing.expectEqualStrings("callback 0\n", outcome.output);
    try std.testing.expectEqual(node_utils.exit_codes.EXIT_SUCCESS, outcome.exitCode);
}
