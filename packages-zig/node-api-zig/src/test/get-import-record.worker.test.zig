const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const getImportRecordHandler = node_api.get_import_record_worker.getImportRecordHandler;
const getImportRecordPath = node_api.database_cache_dir.getImportRecordPath;
const addDatabaseEntry = node_api.databases_config.addDatabaseEntry;
const openStorage = node_api.open_storage.openStorage;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// What each test works in: a cache directory of its own, so the record is read from a real filesystem without any test
// reaching the developer's real record or each other's.
//
const RecordTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory the test's files live in.
    runRoot: []const u8,

    // The context the handler is called with. It reads nothing from it.
    context: RecordingTaskContext,

    //
    // Points the cache directory at the test's own.
    //
    fn init(self: *RecordTest) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironmentWith(io, allocator);
        self.runRoot = try temp_dirs.makeTempDir(allocator, io, "get-import-record-test");
        const cacheDir = try std.fs.path.join(allocator, &.{ self.runRoot, "cache" });
        defer allocator.free(cacheDir);
        try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDir);
        try self.context.init(allocator, null, null);
    }

    //
    // Puts the cache directory back the way it was.
    //
    fn deinit(self: *RecordTest, log: ILog) void {
        test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", null) catch |err| {
            std.debug.panic("PHOTOSPHERE_CACHE_DIR could not be put back: {s}", .{@errorName(err)});
        };
        temp_dirs.removeTempDir(std.testing.io, self.runRoot);
        std.testing.allocator.free(self.runRoot);
        self.context.deinit();
        self.test_env.deinitWith(log, std.testing.allocator);
    }

    //
    // Writes the record this machine keeps for a database.
    //
    fn writeRecord(_: *RecordTest, databasePath: []const u8, contents: []const u8) !void {
        const allocator = std.testing.allocator;
        const record_path = try getImportRecordPath(allocator, databasePath);
        defer allocator.free(record_path);
        try test_files.writeFile(std.testing.io, record_path, contents);
    }

    //
    // Runs the handler for a path.
    //
    fn run(self: *RecordTest, log: ILog, databasePath: []const u8) !std.json.Parsed(std.json.Value) {
        const allocator = std.testing.allocator;
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "databasePath", .{ .string = databasePath });
        var data: std.json.Value = .{ .object = object };
        defer test_environment.freeBuiltContainers(allocator, &data);
        const resultJson = try getImportRecordHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), data);
        defer if (resultJson) |text| allocator.free(text);
        return test_environment.parseResult(allocator, resultJson);
    }
};

test "returns what this machine recorded" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);
    try recordTest.writeRecord("db", "{\"entries\":[{\"assetId\":\"a\",\"logicalPath\":\"one.png\",\"outcome\":\"imported\",\"importedAt\":\"\",\"source\":\"automatic\"}],\"truncated\":true}");

    const record_parsed = try recordTest.run(log, "db");
    defer record_parsed.deinit();
    const record = record_parsed.value;

    const entries = record.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("automatic", entries[0].object.get("source").?.string);
    try std.testing.expectEqualStrings("a", entries[0].object.get("assetId").?.string);
    try std.testing.expectEqualStrings("one.png", entries[0].object.get("logicalPath").?.string);
    try std.testing.expectEqualStrings("imported", entries[0].object.get("outcome").?.string);
    try std.testing.expect(entries[0].object.get("micro") == null);
    try std.testing.expectEqual(true, record.object.get("truncated").?.bool);
}

test "a database that has imported nothing comes back empty rather than failing" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);

    const record_parsed = try recordTest.run(log, "db");
    defer record_parsed.deinit();
    const record = record_parsed.value;

    try std.testing.expectEqual(@as(usize, 0), record.object.get("entries").?.array.items.len);
    try std.testing.expectEqual(false, record.object.get("truncated").?.bool);
}

test "a missing database path is refused rather than read as an empty database" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);
    try recordTest.writeRecord("", "{\"entries\":[{\"assetId\":\"a\",\"logicalPath\":\"one.png\",\"outcome\":\"imported\",\"importedAt\":\"\",\"source\":\"manual\"}],\"truncated\":false}");

    try std.testing.expectError(error.Thrown, recordTest.run(log, ""));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws when the task data has no database path" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);

    try std.testing.expectError(error.Thrown, getImportRecordHandler(recordTest.context.services(log), test_timers.timers(), std.testing.io, std.testing.allocator, recordTest.context.context(), .{ .object = .empty }));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws a descriptive error when the database path is not a string" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);
    const allocator = std.testing.allocator;
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{ .integer = 5 });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, getImportRecordHandler(recordTest.context.services(log), test_timers.timers(), std.testing.io, allocator, recordTest.context.context(), data));
    try std.testing.expectEqualStrings("The get-import-record task data is not valid: databasePath must be a string", errors.lastErrorMessage());
}

test "the record is read for the database path without opening the database" {
    const log = utils.mute_log.MuteLog.init();
    var recordTest: RecordTest = undefined;
    try recordTest.init();
    defer recordTest.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // A database whose credentials are missing: it is listed with the name of an encryption key that the vault does not
    // hold, so opening its storage throws. The record is a local file beside the hash cache, so nothing about the
    // database has to be reachable to read it: an S3 database with no credentials, or one whose remote is down, still
    // answers "what did I import?".
    const configDir = try temp_dirs.makeTempDir(allocator, io, "get-import-record-config");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    try addDatabaseEntry(allocator, io, .{
        .name = "photos",
        .description = "",
        .path = "s3:bucket:/photos",
        .encryptionKey = "get-import-record-missing-key",
    });
    try std.testing.expectError(error.Thrown, openStorage(allocator, io, log, "", "s3:bucket:/photos", null, null, null));
    try recordTest.writeRecord("s3:bucket:/photos", "{\"entries\":[{\"assetId\":\"b\",\"logicalPath\":\"two.png\",\"outcome\":\"skipped\",\"importedAt\":\"\",\"source\":\"manual\"}],\"truncated\":false}");

    const record_parsed = try recordTest.run(log, "s3:bucket:/photos");
    defer record_parsed.deinit();
    const record = record_parsed.value;

    const entries = record.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("two.png", entries[0].object.get("logicalPath").?.string);
}
