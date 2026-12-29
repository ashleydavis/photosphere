//
// A log for tests that records how many files each database write of an import held.
//
const std = @import("std");
const log = @import("utils-zig").log;

//
// Reads the size of each write from the message the import logs when it has the write lock, and keeps nothing else, so a test can
// check how the import split its files into writes.
//
pub const BatchSizeLog = struct {
    // The number of files in each write, in the order the writes were made.
    batchSizes: std.ArrayList(usize) = .empty,

    //
    // Frees the recorded sizes.
    //
    pub fn deinit(self: *BatchSizeLog) void {
        self.batchSizes.deinit(std.testing.allocator);
    }

    //
    // Gets the ILog interface for this log.
    //
    pub fn ilog(self: *BatchSizeLog) log.ILog {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The ILog functions of this log.
    //
    const vtable: log.ILog.VTable = .{
        .info = ignoreMessage,
        .verbose = verbose,
        .err = ignoreMessage,
        .exception = exception,
        .warn = ignoreMessage,
        .debug = ignoreMessage,
        .tool = tool,
        .event = ignoreMessage,
        .verboseEnabled = verboseEnabled,
        .getLogDetails = getLogDetails,
        .logFilePath = logFilePath,
    };

    //
    // Records the size of a write from "Have write lock, processing <count> items.".
    //
    fn verbose(ptr: *anyopaque, message: []const u8) void {
        const self: *BatchSizeLog = @ptrCast(@alignCast(ptr));
        const prefix = "Have write lock, processing ";
        if (!std.mem.startsWith(u8, message, prefix)) {
            return;
        }
        const countEnd = std.mem.indexOfScalarPos(u8, message, prefix.len, ' ') orelse {
            std.debug.panic("The write message has no count: {s}", .{message});
        };
        const count = std.fmt.parseInt(usize, message[prefix.len..countEnd], 10) catch |err| {
            std.debug.panic("The write message's count could not be read ({s}): {s}", .{ @errorName(err), message });
        };
        self.batchSizes.append(std.testing.allocator, count) catch |err| {
            std.debug.panic("The size of a write could not be recorded: {s}", .{@errorName(err)});
        };
    }

    //
    // Fails the test: none of the imports that use this log should log an exception.
    //
    fn exception(_: *anyopaque, message: []const u8, err: anyerror) void {
        std.debug.panic("The import logged an exception: {s}: {s}", .{ message, @errorName(err) });
    }

    //
    // Does nothing with a message.
    //
    fn ignoreMessage(_: *anyopaque, _: []const u8) void {}

    //
    // Does nothing with tool output.
    //
    fn tool(_: *anyopaque, _: []const u8, _: log.IToolOutput) void {}

    //
    // Verbose logging is on, because the message that carries the size of a write is a verbose one.
    //
    fn verboseEnabled(_: *anyopaque) bool {
        return true;
    }

    //
    // Returns the placeholder log details.
    //
    fn getLogDetails(_: *anyopaque, _: std.mem.Allocator, _: std.Io) anyerror!log.ILogDetails {
        return log.noLogDetails;
    }

    //
    // This log writes no file.
    //
    fn logFilePath(_: *anyopaque) ?[]const u8 {
        return null;
    }
};
