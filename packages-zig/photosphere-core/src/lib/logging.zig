//
// The logging messages: get-log-details and fps-measurement. The page's own log lines reach the log files through Ziggy's
// `window.ziggy.log`, which writes them tagged Frontend.
//
// The log is Ziggy's file log, which Ziggy starts when the app starts. get-log-details reads its log file, so it is
// a task type, given the path of the main thread's log file.
//

const std = @import("std");
const ziggy = @import("ziggy");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const telemetry = @import("telemetry").telemetry;

const TaskContext = ziggy.task_runner.TaskContext;
const TaskServices = ziggy.task_runner.TaskServices;
const HandlerServices = ziggy.core.HandlerServices;
const Timers = ziggy.timers.Timers;
const json = ziggy.json;
const logExceptions = @import("log-exceptions.zig").logExceptions;
const telemetry_metrics = @import("telemetry-metrics.zig");

//
// get-log-details: no payload. The reply is {logFilePath, logHeader} of the active log: the path of the log file and the header of
// the file, read from it on demand. A log that writes no file (the console log) replies with a null path and a placeholder header.
//
fn getLogDetails(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    const given_parsed = try std.json.parseFromValue(ILogDetailsData, allocator, data, .{
        .ignore_unknown_fields = true,
    });
    defer given_parsed.deinit();
    const given = given_parsed.value;
    const log_file = given.logFilePath orelse {
        return try std.json.Stringify.valueAlloc(allocator, utils.log.noLogDetails, .{});
    };
    const details = utils.file_log.readLogDetails(allocator, io, log_file) catch |err| {
        if (err == error.FileNotFound) {
            services.fail_with("A file or folder the request needs was not found.");
        }
        return err;
    };
    defer {
        if (details.logFilePath) |path| {
            allocator.free(path);
        }
        allocator.free(details.logHeader);
    }
    return try std.json.Stringify.valueAlloc(allocator, details, .{});
}

//
// What the main thread gives the get-log-details task: the log is the main thread's, which a task cannot reach.
//
const ILogDetailsData = struct {
    // The path of the main thread's log file, or null when its log writes no file (the console log).
    logFilePath: ?[]const u8 = null,
};

//
// fps-measurement: the payload is the frames per second the page measured, a number. A row of the time in milliseconds since the
// Unix epoch and the number is appended to photosphere-fps.csv, and the reply is null. It answers only when
// the environment variable FPS_LOGGING is 1, and it is an error otherwise.
//
// The file is in the app's data directory, because a fixed path under /tmp does not exist on Windows
// and nothing may claim a fixed machine-wide path. The column header row is written when the file is empty or not there,
// because the messages are a fixed list and there is no moment of registration to write it at. The
// environment variable is read for each message, and a message with it off is an error reply. A value that is
// not a number is refused by Ziggy as InvalidMessageData, because all failures here are noisy.
//
pub fn fpsMeasurementHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = timers;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(f64, allocator, message.data);
    defer parsed.deinit();
    const fps = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    const enabled = node_utils.process_env.getEnv("FPS_LOGGING") orelse "";
    if (!std.mem.eql(u8, enabled, "1")) {
        return utils.errors.throwError("FPS logging is off. Start Photosphere with the environment variable FPS_LOGGING set to 1 to record frame rates.", .{});
    }
    const fps_path = try std.fs.path.join(allocator, &.{ services.dataDir(), "photosphere-fps.csv" });
    defer allocator.free(fps_path);
    var rows = std.Io.Writer.Allocating.init(allocator);
    defer rows.deinit();
    const existing_length = existingLength(io, fps_path) catch |err| {
        return utils.errors.throwError("The frame rate file {s} could not be read: {s}", .{ fps_path, @errorName(err) });
    };
    if (existing_length == 0) {
        try rows.writer.writeAll("timestamp,fps\n");
    }
    try rows.writer.print("{d},", .{std.Io.Clock.real.now(io).toMilliseconds()});
    try utils.js_number.writeNumber(&rows.writer, fps);
    try rows.writer.writeAll("\n");
    appendToFile(io, fps_path, rows.written()) catch |err| {
        return utils.errors.throwError("The frame rate could not be written to {s}: {s}", .{ fps_path, @errorName(err) });
    };
    return .{
        .result = .none,
    };
}

//
// Appends text to the end of a file, creating it when it is not there.
//
fn appendToFile(io: std.Io, file_path: []const u8, content: []const u8) !void {
    // Opened for reading as well, because file.length needs read access on Windows, where Zig opens a file with GENERIC_WRITE alone
    // and the size query is refused.
    const file = try std.Io.Dir.cwd().createFile(io, file_path, .{
        .truncate = false,
        .read = true,
    });
    defer file.close(io);
    const length = try file.length(io);
    try file.writePositionalAll(io, content, length);
}

//
// The length of a file, or 0 when it is not there.
//
fn existingLength(io: std.Io, file_path: []const u8) !u64 {
    const file = std.Io.Dir.cwd().openFile(io, file_path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return 0;
        }
        return err;
    };
    defer file.close(io);
    return try file.length(io);
}

//
// The get-log-details message's handler: getLogDetails, with its errors logged.
//
pub const getLogDetailsHandler = logExceptions(getLogDetails, "Error getting log details");

//
// The data of get-log-details, which has none.
//
pub const NoRequest = struct {};

//
// get-log-details: answered by the get-log-details task. The response is the path of the log file and its header.
//
pub fn getLogDetailsMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(NoRequest, allocator, message.data);
    defer parsed.deinit();
    const request = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    _ = request;
    return .{
        .result = .{
            .task = .{
                .task_type = "get-log-details",
                .data = try json.stringify(allocator, ILogDetailsData{
                    .logFilePath = services.log.logFilePath(),
                }),
            },
        },
    };
}

//
// The app's on_log: sends every line the main thread's log writes to telemetry, which does nothing until telemetry is enabled. The
// line is sent at once, because a batch waits for a thousand lines otherwise. A log function is given no Io, so this uses the
// process-wide one.
//
pub fn onLog(line: ziggy.log.ILogLine) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const level: []const u8 = switch (line.level) {
        .info, .event, .tool => "info",
        .verbose, .debug => "debug",
        .warn => "warn",
        .@"error", .exception => "error",
    };
    telemetry.emitLog(io, .{
        .level = level,
        .message = line.message,
        .attributes = &.{},
    });
    telemetry.flushThread(io);
}

//
// Turns telemetry on or off, which does nothing when it already is as asked.
//
pub fn setTelemetryEnabled(io: std.Io, enabled: bool) void {
    if (enabled == telemetry.isEnabled()) {
        return;
    }
    if (enabled) {
        // Telemetry keeps what it allocates until it is turned off, long after the handler that turned it on, so it is given the page allocator.
        telemetry.initTelemetry(io, std.heap.page_allocator, reportTelemetryError);
        // Every point carries the platform, so a metric can be split by it.
        telemetry.setGlobalAttribute(io, "platform", telemetry_metrics.platformName());
    }
    else {
        telemetry.deinitTelemetry(io);
    }
}

//
// Telemetry's error handler. It writes to stderr and not to the log, because the log sends its lines to telemetry.
//
fn reportTelemetryError(io: std.Io, err: anyerror) void {
    _ = io;
    utils.console.errorFormat("Telemetry error: {s}", .{@errorName(err)});
}
