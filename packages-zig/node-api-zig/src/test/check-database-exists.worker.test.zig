const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const checkDatabaseExistsHandler = node_api.check_database_exists_worker.checkDatabaseExistsHandler;
const ICheckDatabaseExistsResult = node_api.check_database_exists_worker.ICheckDatabaseExistsResult;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// Runs the handler for a path and reads its result.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: ILog, testContext: *RecordingTaskContext, databasePath: []const u8) !std.json.Parsed(ICheckDatabaseExistsResult) {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{
        .string = databasePath,
    });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try checkDatabaseExistsHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const output = try test_environment.parseResult(allocator, resultJson);
    defer output.deinit();
    return std.json.parseFromValue(ICheckDatabaseExistsResult, allocator, output.value, .{});
}

test "reports exists=true when the database's merkle tree file is present" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    const databaseRoot = std.fs.path.dirname(databaseDir).?;
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, databaseRoot);

    const result_parsed = try run(allocator, io, log, &testContext, databaseDir);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.exists);
}

test "reports exists=false when the directory exists but holds no database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();
    const emptyDir = try temp_dirs.makeTempDir(allocator, io, "check-db-exists-empty");
    defer allocator.free(emptyDir);
    defer temp_dirs.removeTempDir(io, emptyDir);

    const result_parsed = try run(allocator, io, log, &testContext, emptyDir);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(!result.exists);
}

test "reports exists=false when the path does not exist at all" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "check-db-exists-missing");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);

    const missingPath = try std.fs.path.join(allocator, &.{ tempDir, "does-not-exist" });
    defer allocator.free(missingPath);
    const result_parsed = try run(allocator, io, log, &testContext, missingPath);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(!result.exists);
}

test "throws when no database path is supplied" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();

    try std.testing.expectError(error.Thrown, run(allocator, io, log, &testContext, ""));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws when the task data has no database path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();

    try std.testing.expectError(error.Thrown, checkDatabaseExistsHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), .{
        .object = .empty,
    }));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws a descriptive error when the database path is not a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var testContext: RecordingTaskContext = undefined;
    try testContext.init(allocator, null, null);
    defer testContext.deinit();
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{
        .integer = 5,
    });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, checkDatabaseExistsHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), data));
    try std.testing.expectEqualStrings("The check-database-exists task data is not valid: databasePath must be a string", errors.lastErrorMessage());
}
