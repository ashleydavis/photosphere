const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const console_capture = @import("console-capture.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const errors = utils.errors;
const prefetchDatabaseHandler = node_api.prefetch_database_worker.prefetchDatabaseHandler;
const replicateDatabaseHandler = node_api.replicate_database_worker.replicateDatabaseHandler;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// The id of the asset in test/dbs/v6.
//
const ASSET_ID = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// The thumbnail of the asset in test/dbs/v6.
//
const THUMB_PATH = "thumb/" ++ ASSET_ID;

//
// A metadata shard of test/dbs/v6.
//
const SHARD_PATH = ".db/bson/collections/metadata/shards/96.dat";

//
// The metadata collection file of test/dbs/v6.
//
const COLLECTION_PATH = ".db/bson/collections/metadata/collection.dat";

//
// Builds the task the handler runs as, cancelled from the start when isCancelled is true.
//
fn makeContext(allocator: std.mem.Allocator, isCancelled: bool) !*RecordingTaskContext {
    const testContext = try allocator.create(RecordingTaskContext);
    try testContext.init(allocator, if (isCancelled) @as(?u64, 0) else null, null);
    return testContext;
}

//
// The directories of a test: a copy of test/dbs/v6 as the origin and a partial replica of it.
//
const Directories = struct {
    // The directory holding everything.
    root: []const u8,

    // The origin database.
    origin: []const u8,

    // The partial replica of the origin.
    local: []const u8,
};

//
// Creates a copy of test/dbs/v6 and a partial replica of it holding all of its thumbnails and BSON files, naming the
// copy as the replica's origin when withOrigin is true.
//
fn makePartialReplica(allocator: std.mem.Allocator, io: std.Io, log: ILog, testContext: *RecordingTaskContext, withOrigin: bool) !Directories {
    const origin = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    const root = std.fs.path.dirname(origin).?;
    const local = try std.fs.path.join(allocator, &.{ root, "local" });
    var replicateData = try node_api.replicate_database.replicateDatabaseDataToJson(allocator, .{
        .sourcePath = origin,
        .destPath = local,
        .partial = true,
        .force = false,
    });
    defer node_utils.fs.deinitJsonValue(allocator, &replicateData);
    const replicateResult = try replicateDatabaseHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), replicateData);
    defer if (replicateResult) |text| allocator.free(text);
    var localCreated = try test_files.directoryStorage(allocator, io, local);
    defer localCreated.deinit(allocator);
    const localRawStorage = localCreated.storage;

    // The replica starts out holding every thumbnail and BSON file of the origin, so each test decides what it is
    // missing.
    const originThumbDir = try pathIn(allocator, origin, "thumb");
    defer allocator.free(originThumbDir);
    const localThumbDir = try pathIn(allocator, local, "thumb");
    defer allocator.free(localThumbDir);
    try temp_dirs.copyDirectory(allocator, io, originThumbDir, localThumbDir);
    const originBsonDir = try pathIn(allocator, origin, ".db/bson");
    defer allocator.free(originBsonDir);
    const localBsonDir = try pathIn(allocator, local, ".db/bson");
    defer allocator.free(localBsonDir);
    try temp_dirs.copyDirectory(allocator, io, originBsonDir, localBsonDir);

    if (withOrigin) {
        try api.database_config.updateDatabaseConfig(allocator, io, log, localRawStorage, .{
            .origin = origin,
        });
    }
    else {
        try deleteFileIn(allocator, io, local, ".db/config.json");
    }
    return .{
        .root = root,
        .origin = origin,
        .local = local,
    };
}

//
// The path of a file in a directory.
//
fn pathIn(allocator: std.mem.Allocator, dir: []const u8, fileName: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ dir, fileName });
}

//
// Deletes a file of a directory, so the replica is missing it.
//
fn deleteFileIn(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, fileName: []const u8) !void {
    const filePath = try pathIn(allocator, dir, fileName);
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().deleteFile(io, filePath);
}

//
// Builds the prefetch-database task data for a database path.
//
fn makeData(allocator: std.mem.Allocator, databasePath: []const u8) !std.json.Value {
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "databasePath", .{ .string = databasePath });
    return .{ .object = data };
}

//
// Runs the handler over the database at the path and reads its result.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, databasePath: []const u8) !std.json.Parsed(std.json.Value) {
    var data = try makeData(allocator, databasePath);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try prefetchDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    return test_environment.parseResult(allocator, resultJson);
}

//
// Runs the handler over the database at the path and frees what it returned.
//
fn runIgnoringResult(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, databasePath: []const u8) !void {
    var data = try makeData(allocator, databasePath);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try prefetchDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data);
    defer if (resultJson) |text| allocator.free(text);
}

//
// Checks a prefetch result against the expected counts.
//
fn expectResult(result: std.json.Value, filesFetched: i64, filesStillMissing: i64) !void {
    try std.testing.expectEqual(filesFetched, result.object.get("filesFetched").?.integer);
    try std.testing.expectEqual(filesStillMissing, result.object.get("filesStillMissing").?.integer);
}

test "throws when databasePath is empty" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }

    var data = try makeData(allocator, "");
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, prefetchDatabaseHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), data));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "returns without copying for a full (non-partial) database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const local = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(local);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(local).?);
    const origin = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer allocator.free(origin);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(origin).?);
    var configCreated = try test_files.directoryStorage(allocator, io, local);
    defer configCreated.deinit(allocator);
    try api.database_config.updateDatabaseConfig(allocator, io, log, configCreated.storage, .{
        .origin = origin,
    });

    try runIgnoringResult(allocator, io, log, testContext, local);

    const missingThumbPath = try pathIn(allocator, local, "thumb/63e9c63a-9164-6376-13e9-ef4d00000000");
    defer allocator.free(missingThumbPath);
    try std.testing.expect(!test_files.fileExists(io, missingThumbPath));
}

test "returns without copying when the partial database has no origin configured" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, false);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);

    try runIgnoringResult(allocator, io, log, testContext, dirs.local);

    const missingThumbPath = try pathIn(allocator, dirs.local, THUMB_PATH);
    defer allocator.free(missingThumbPath);
    try std.testing.expect(!test_files.fileExists(io, missingThumbPath));
}

test "copies files missing from the partial replica out of origin storage" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);

    // thumb/ has one file missing, .db/bson another.
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);
    try deleteFileIn(allocator, io, dirs.local, SHARD_PATH);

    try runIgnoringResult(allocator, io, log, testContext, dirs.local);

    const originThumbPath = try pathIn(allocator, dirs.origin, THUMB_PATH);
    defer allocator.free(originThumbPath);
    const originThumb = try test_files.readFile(allocator, io, originThumbPath);
    defer allocator.free(originThumb);
    const localThumbPath = try pathIn(allocator, dirs.local, THUMB_PATH);
    defer allocator.free(localThumbPath);
    const localThumb = try test_files.readFile(allocator, io, localThumbPath);
    defer allocator.free(localThumb);
    try std.testing.expectEqualStrings(originThumb, localThumb);
    const originShardPath = try pathIn(allocator, dirs.origin, SHARD_PATH);
    defer allocator.free(originShardPath);
    const originShard = try test_files.readFile(allocator, io, originShardPath);
    defer allocator.free(originShard);
    const localShardPath = try pathIn(allocator, dirs.local, SHARD_PATH);
    defer allocator.free(localShardPath);
    const localShard = try test_files.readFile(allocator, io, localShardPath);
    defer allocator.free(localShard);
    try std.testing.expectEqualStrings(originShard, localShard);
}

test "skips files that already exist in the local replica" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);

    // The local copy differs from the origin's, so copying it again would show.
    const thumbPath = try pathIn(allocator, dirs.local, THUMB_PATH);
    defer allocator.free(thumbPath);
    try test_files.writeFile(io, thumbPath, "local copy");

    try runIgnoringResult(allocator, io, log, testContext, dirs.local);

    const localCopy = try test_files.readFile(allocator, io, thumbPath);
    defer allocator.free(localCopy);
    try std.testing.expectEqualStrings("local copy", localCopy);
}

test "reports what it fetched, so the background loop knows whether to keep going" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);

    // The loop stops when a pass reports nothing fetched and nothing missing, and asks again
    // otherwise, so these two numbers are the whole of what it decides on.
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);
    try deleteFileIn(allocator, io, dirs.local, SHARD_PATH);
    try deleteFileIn(allocator, io, dirs.local, COLLECTION_PATH);

    const result_parsed = try run(allocator, io, log, testContext, dirs.local);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectResult(result, 3, 0);
}

test "reports nothing fetched and nothing missing for a replica that is already complete" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);

    // This is what tells the loop the replica is filled in and it can stop, rather than walking
    // every object at the origin again on every gap.
    const result_parsed = try run(allocator, io, log, testContext, dirs.local);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectResult(result, 0, 0);
}

test "reports nothing fetched and nothing missing for a full database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const local = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(local);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(local).?);

    const result_parsed = try run(allocator, io, log, testContext, local);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectResult(result, 0, 0);
}

test "stops copying when the task is cancelled" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const setupContext = try makeContext(allocator, false);
    defer {
        setupContext.deinit();
        allocator.destroy(setupContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, setupContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);

    // Cancelled before any batch runs, so nothing is copied.
    const cancelledContext = try makeContext(allocator, true);
    defer {
        cancelledContext.deinit();
        allocator.destroy(cancelledContext);
    }
    const result_parsed = try run(allocator, io, log, cancelledContext, dirs.local);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    const thumbPath = try pathIn(allocator, dirs.local, THUMB_PATH);
    defer allocator.free(thumbPath);
    try std.testing.expect(!test_files.fileExists(io, thumbPath));

    // And the file it had already found is reported as still missing. A cancelled pass that
    // reported nothing left behind would read to the loop exactly like a finished one, and the
    // loop would stop with the replica half filled in.
    try expectResult(result, 0, 1);
}

test "returns without copying when the config of the partial database is not an object or has no origin" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, false);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);

    const configs = [_][]const u8{ "[\"origin\"]", "{\"other\":1}" };
    const configPath = try pathIn(allocator, dirs.local, ".db/config.json");
    defer allocator.free(configPath);
    const thumbPath = try pathIn(allocator, dirs.local, THUMB_PATH);
    defer allocator.free(thumbPath);
    for (configs) |config| {
        try test_files.writeFile(io, configPath, config);

        const result_parsed = try run(allocator, io, log, testContext, dirs.local);
        defer result_parsed.deinit();
        const result = result_parsed.value;

        try expectResult(result, 0, 0);
        try std.testing.expect(!test_files.fileExists(io, thumbPath));
    }
}

test "fails with the error of a file it could not fetch" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);

    // A directory where the thumbnail should be: the replica does not hold the file, and cannot write it.
    try deleteFileIn(allocator, io, dirs.local, THUMB_PATH);
    const inTheWayPath = try pathIn(allocator, dirs.local, THUMB_PATH ++ "/in-the-way");
    defer allocator.free(inTheWayPath);
    try std.Io.Dir.cwd().createDirPath(io, inTheWayPath);
    // The retries log each failure; a passing test must write nothing to stderr, so the log is muted.
    // The last failure is written to the console's stderr; captured here so nothing reaches the real one.
    var stderrCapture = std.Io.Writer.Allocating.init(allocator);
    defer stderrCapture.deinit();
    console_capture.captureStderr(&stderrCapture.writer);
    defer console_capture.endConsoleCapture();

    var data = try makeData(allocator, dirs.local);
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, prefetchDatabaseHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), data));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "Failed to prefetch " ++ THUMB_PATH));
}

//
// How long the one file takes to come out of the origin, in milliseconds. Comfortably over retry's 30 second default and far
// under the long timeout a file copy is meant to get, so it separates the two: with the default the copy is abandoned, with the
// long one it finishes. The metadata hash index of a real database is nine files of about 13 MB each, and a mobile cannot pull one
// of those down and write it inside thirty seconds.
//
const SLOW_READ_DELAY_MS: i64 = 45_000;

//
// Opens a file as the virtual time Io does, after waiting SLOW_READ_DELAY_MS on its clock first when the file is the origin's
// copy of SHARD_PATH. The local replica's copy (under the directory named "local") opens at once.
//
fn openOriginShardSlowly(userdata: ?*anyopaque, dir: std.Io.Dir, subPath: []const u8, options: std.Io.Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
    const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata.?));
    const virtualTime: *virtual_time_io.VirtualTimeIo = @fieldParentPtr("threaded", threaded);
    const virtualIo = virtualTime.io();
    var isLocal = false;
    var components = std.mem.tokenizeAny(u8, subPath, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "local")) {
            isLocal = true;
        }
    }
    const isShard = std.mem.endsWith(u8, subPath, SHARD_PATH) or std.mem.endsWith(u8, subPath, "collections\\metadata\\shards\\96.dat");
    if (isShard and !isLocal) {
        virtualIo.sleep(.fromMilliseconds(SLOW_READ_DELAY_MS), .awake) catch {
            return error.Canceled;
        };
    }
    return virtualTime.vtable.dirOpenFile(userdata, dir, subPath, options);
}

test "copies a file that takes longer than the default retry timeout to read" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const testContext = try makeContext(allocator, false);
    defer {
        testContext.deinit();
        allocator.destroy(testContext);
    }
    const dirs = try makePartialReplica(allocator, io, log, testContext, true);
    defer allocator.free(dirs.origin);
    defer temp_dirs.removeTempDir(io, dirs.root);
    defer allocator.free(dirs.local);
    try deleteFileIn(allocator, io, dirs.local, SHARD_PATH);

    // The origin hands the file over slowly. The Io is wrapped rather than replaced so everything else about it is untouched.
    var slowVTable = virtual_time.vtable;
    slowVTable.dirOpenFile = openOriginShardSlowly;
    const slowIo: std.Io = .{
        .userdata = io.userdata,
        .vtable = &slowVTable,
    };

    const result_parsed = try run(allocator, slowIo, log, testContext, dirs.local);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectResult(result, 1, 0);
    const originShardPath = try pathIn(allocator, dirs.origin, SHARD_PATH);
    defer allocator.free(originShardPath);
    const originShard = try test_files.readFile(allocator, io, originShardPath);
    defer allocator.free(originShard);
    const localShardPath = try pathIn(allocator, dirs.local, SHARD_PATH);
    defer allocator.free(localShardPath);
    const localShard = try test_files.readFile(allocator, io, localShardPath);
    defer allocator.free(localShard);
    try std.testing.expectEqualStrings(originShard, localShard);
}
