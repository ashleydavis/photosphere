const std = @import("std");
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const createDatabaseHandler = node_api.create_database_worker.createDatabaseHandler;
const checkDatabaseExists = node_api.media_file_database.checkDatabaseExists;
const getDatabaseSummary = node_api.media_file_database.getDatabaseSummary;
const openStorage = node_api.open_storage.openStorage;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// Runs the handler for a path.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: utils.log.ILog, context: *RecordingTaskContext, databasePath: []const u8) !?std.json.Parsed(std.json.Value) {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{ .string = databasePath });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);
    const result = try createDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data);
    if (result == null) {
        return null;
    }
    defer allocator.free(result.?);
    return try test_environment.parseResult(allocator, result);
}

test "initializes a new empty database at a directory that does not exist yet" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const rootDir = try temp_dirs.makeTempDir(allocator, io, "create-database-new");
    defer allocator.free(rootDir);
    defer temp_dirs.removeTempDir(io, rootDir);
    const databaseDir = try std.fs.path.join(allocator, &.{ rootDir, "new-db" });
    defer allocator.free(databaseDir);
    try std.testing.expect(!try checkDatabaseExists(allocator, io, log, "", databaseDir, null));

    const output = try run(allocator, io, log, &context, databaseDir);
    defer if (output) |parsed| parsed.deinit();

    try std.testing.expect(output == null);
    try std.testing.expect(try checkDatabaseExists(allocator, io, log, "", databaseDir, null));
    const opened = try openStorage(allocator, io, log, "", databaseDir, null, null, null);
    defer opened.deinit(allocator);
    const summary = try getDatabaseSummary(allocator, io, log, opened.storage);
    defer node_api.media_file_database.deinitDatabaseSummary(allocator, &summary);
    try std.testing.expectEqual(@as(u64, 0), summary.totalImports);
    // The one file a new database holds is its README.
    try std.testing.expectEqual(@as(u64, 1), summary.totalFiles);
    const databaseConfigPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "config.json" });
    defer allocator.free(databaseConfigPath);
    try std.testing.expect(test_files.fileExists(io, databaseConfigPath));
}

test "initializes a new empty database in an empty directory" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const emptyDir = try temp_dirs.makeTempDir(allocator, io, "create-database-empty");
    defer allocator.free(emptyDir);
    defer temp_dirs.removeTempDir(io, emptyDir);

    {
        const ignored = try run(allocator, io, log, &context, emptyDir);
        defer if (ignored) |parsed| parsed.deinit();
    }

    try std.testing.expect(try checkDatabaseExists(allocator, io, log, "", emptyDir, null));
}

test "refuses a directory that already holds a database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    const rootDir = std.fs.path.dirname(databaseDir).?;
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, rootDir);

    try std.testing.expectError(error.Thrown, run(allocator, io, log, &context, databaseDir));

    // The location is `pathJoin("fs:", path)` with forward slashes, so on Windows it reads "fs:/C:/...".
    const forwardSlashDir = try allocator.dupe(u8, databaseDir);
    defer allocator.free(forwardSlashDir);
    std.mem.replaceScalar(u8, forwardSlashDir, '\\', '/');
    const location = try storage_zig.storage_factory.pathJoin(allocator, &.{ "fs:", forwardSlashDir });
    defer allocator.free(location);
    const expectedMessage = try std.fmt.allocPrint(allocator, "Cannot create new media file database in {s}. This storage location already contains files! Please create your database in a new empty directory.", .{location});
    defer allocator.free(expectedMessage);
    try std.testing.expectEqualStrings(expectedMessage, errors.lastErrorMessage());
}

test "throws when no database path is supplied" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try std.testing.expectError(error.Thrown, run(allocator, io, log, &context, ""));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws when the task data has no database path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try std.testing.expectError(error.Thrown, createDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), .{ .object = .empty }));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws a descriptive error when the database path is not a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{ .integer = 5 });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, createDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data));
    try std.testing.expectEqualStrings("The create-database task data is not valid: databasePath must be a string", errors.lastErrorMessage());
}
