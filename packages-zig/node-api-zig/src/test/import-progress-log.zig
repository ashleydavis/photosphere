//
// A log for tests that runs a function each time an import adds a file to the database, and another when the import logs an exception.
//
const std = @import("std");
const log = @import("utils-zig").log;

//
// Lets a test read or change what is on disk part way through a write, which is the only time a write's progress can be seen.
//
pub const ImportProgressLog = struct {
    // Passed to both functions.
    context: *anyopaque,

    // Called with the number of files added so far.
    onFileAdded: *const fn (context: *anyopaque, fileCount: usize) anyerror!void,

    // Called when the import logs an exception.
    onException: *const fn (context: *anyopaque) anyerror!void,

    // How many files the import has logged as added.
    fileCount: usize = 0,

    //
    // Gets the ILog interface for this log.
    //
    pub fn ilog(self: *ImportProgressLog) log.ILog {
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
    // Counts each "Added file" message and passes the count to the test.
    //
    fn verbose(ptr: *anyopaque, message: []const u8) void {
        const self: *ImportProgressLog = @ptrCast(@alignCast(ptr));
        if (!std.mem.startsWith(u8, message, "Added file ")) {
            return;
        }
        self.fileCount += 1;
        self.onFileAdded(self.context, self.fileCount) catch |err| {
            std.debug.panic("The test's file added function failed: {s}", .{@errorName(err)});
        };
    }

    //
    // Passes an exception to the test.
    //
    fn exception(ptr: *anyopaque, _: []const u8, _: anyerror) void {
        const self: *ImportProgressLog = @ptrCast(@alignCast(ptr));
        self.onException(self.context) catch |err| {
            std.debug.panic("The test's exception function failed: {s}", .{@errorName(err)});
        };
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
    // Verbose logging is on, because the message that names an added file is a verbose one.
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
