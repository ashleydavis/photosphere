//
// The recent-database messages: get-recent-databases, get-last-database and remove-recent-database-name. They read and write the
// recents and the last database in state.json, checked against the records in databases.toml.
//
// Each is a task type, because they read and write a file, and the thread that handles the page's messages must not wait for that.
//
// What the page sees is JSON: get-last-database replies with the path, or null when no database is open, and
// remove-recent-database-name replies with null.
//

const std = @import("std");
const ziggy = @import("ziggy");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");

const TaskContext = ziggy.task_runner.TaskContext;
const TaskServices = ziggy.task_runner.TaskServices;
const HandlerServices = ziggy.core.HandlerServices;
const Timers = ziggy.timers.Timers;
const json = ziggy.json;
const databases_config = node_api.databases_config;
const logExceptions = @import("log-exceptions.zig").logExceptions;

//
// get-recent-databases: no payload. The reply is the most recently opened database entries, most recent first, as an array.
//
fn getRecentDatabases(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = data;
    const recent = try databases_config.getRecentDatabases(allocator, io, context.state_path);
    var recent_config: databases_config.IDatabasesConfig = .{
        .databases = recent,
    };
    defer databases_config.deinitDatabasesConfig(allocator, &recent_config);
    return try std.json.Stringify.valueAlloc(allocator, recent, .{ .emit_null_optional_fields = false });
}

//
// get-last-database: no payload. The reply is the path of the database to reopen on this launch, or null when none is open.
//
fn getLastDatabase(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = data;
    const last = try databases_config.getLastDatabase(allocator, io, context.state_path);
    defer if (last) |path| {
        allocator.free(path);
    };
    return try std.json.Stringify.valueAlloc(allocator, last, .{ .emit_null_optional_fields = false });
}

//
// remove-recent-database-name: the payload is a database name. Removes it from the recents only, not the database entry itself.
//
fn removeRecentDatabaseName(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    const log = services.log;
    _ = timers;
    if (data != .string) {
        return utils.errors.throwError("The database needs a name.", .{});
    }
    const name = data.string;
    try databases_config.removeRecentDatabaseName(allocator, io, context.state_path, name);
    const event_message = try std.fmt.allocPrint(allocator, "Recent database removed: {s}", .{name});
    defer allocator.free(event_message);
    log.event(event_message);
    return try allocator.dupe(u8, "null");
}

//
// The get-recent-databases message's handler: getRecentDatabases, with its errors logged.
//
pub const getRecentDatabasesHandler = logExceptions(getRecentDatabases, "Error getting recent databases");

//
// The get-last-database message's handler: getLastDatabase, with its errors logged.
//
pub const getLastDatabaseHandler = logExceptions(getLastDatabase, "Error getting the last database");

//
// The remove-recent-database-name message's handler: removeRecentDatabaseName, with its errors logged.
//
pub const removeRecentDatabaseNameHandler = logExceptions(removeRecentDatabaseName, "Error removing recent database name");

//
// The data of get-recent-databases and get-last-database, which have none.
//
pub const NoRequest = struct {};

//
// get-recent-databases: answered by the get-recent-databases task. The response is the most recently opened database entries.
//
pub fn getRecentDatabasesMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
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
    return .{
        .result = .{
            .task = .{
                .task_type = "get-recent-databases",
                .data = try std.json.Stringify.valueAlloc(allocator, request, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// get-last-database: answered by the get-last-database task. The response is the path of the database to reopen, or null.
//
pub fn getLastDatabaseMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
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
    return .{
        .result = .{
            .task = .{
                .task_type = "get-last-database",
                .data = try std.json.Stringify.valueAlloc(allocator, request, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// remove-recent-database-name: the data is a database name, answered by the remove-recent-database-name task. The response is null.
//
pub fn removeRecentDatabaseNameMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload([]const u8, allocator, message.data);
    defer parsed.deinit();
    const name = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    return .{
        .result = .{
            .task = .{
                .task_type = "remove-recent-database-name",
                .data = try std.json.Stringify.valueAlloc(allocator, name, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}
