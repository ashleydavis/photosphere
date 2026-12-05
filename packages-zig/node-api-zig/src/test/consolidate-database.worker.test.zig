const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const errors = utils.errors;
const consolidateDatabaseHandler = node_api.consolidate_database_worker.consolidateDatabaseHandler;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// The thumbnail of the one asset in test/dbs/1-asset-2, which a database consolidated into it pulls down.
//
const REMOTE_THUMB_PATH = "thumb/476dffbb-af9e-4cda-8006-b02f3851e86c";

//
// The directories of a test: a copy of one test database as the local database and a copy of another as the remote.
//
const Directories = struct {
    // The directory holding the local database.
    localRoot: []const u8,

    // The directory holding the remote database.
    remoteRoot: []const u8,

    // The local database.
    local: []const u8,

    // The remote database.
    remote: []const u8,
};

//
// Copies the local and remote test databases.
//
fn makeDirectories(allocator: std.mem.Allocator, io: std.Io, localName: []const u8, remoteName: []const u8) !Directories {
    const local = try temp_dirs.copyTestDatabase(allocator, io, localName);
    const remote = try temp_dirs.copyTestDatabase(allocator, io, remoteName);
    return .{
        .localRoot = std.fs.path.dirname(local).?,
        .remoteRoot = std.fs.path.dirname(remote).?,
        .local = local,
        .remote = remote,
    };
}

//
// Deletes the directories of a test and frees the paths that named them.
//
fn removeDirectories(allocator: std.mem.Allocator, io: std.Io, dirs: Directories) void {
    temp_dirs.removeTempDir(io, dirs.localRoot);
    temp_dirs.removeTempDir(io, dirs.remoteRoot);
    allocator.free(dirs.local);
    allocator.free(dirs.remote);
}

//
// The payload a run is asked for, with the paths of the test's databases.
//
fn makeData(allocator: std.mem.Allocator, databasePath: []const u8, remotePath: []const u8) !std.json.Value {
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "databasePath", .{ .string = databasePath });
    try data.put(allocator, "remotePath", .{ .string = remotePath });
    try data.put(allocator, "sessionId", .{ .string = "session-1" });
    return .{ .object = data };
}

//
// The path of a file in a directory.
//
fn pathIn(allocator: std.mem.Allocator, dir: []const u8, fileName: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ dir, fileName });
}

//
// Reads the merkle tree file of a database, which consolidation rewrites when it acts on the database.
//
fn readTreeFile(allocator: std.mem.Allocator, io: std.Io, databaseDir: []const u8) ![]const u8 {
    const filePath = try pathIn(allocator, databaseDir, ".db/files.dat");
    defer allocator.free(filePath);
    return test_files.readFile(allocator, io, filePath);
}

test "a missing database path is refused rather than acted on" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);
    const remoteTree = try readTreeFile(allocator, io, dirs.remote);
    defer allocator.free(remoteTree);

    var data = try makeData(allocator, "", dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
    const remoteTreeAfter = try readTreeFile(allocator, io, dirs.remote);
    defer allocator.free(remoteTreeAfter);
    try std.testing.expectEqualStrings(remoteTree, remoteTreeAfter);
}

test "a missing remote path is refused rather than acted on" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);
    const localTree = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTree);

    var data = try makeData(allocator, dirs.local, "");
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expectEqualStrings("remotePath is required", errors.lastErrorMessage());
    const localTreeAfter = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTreeAfter);
    try std.testing.expectEqualStrings(localTree, localTreeAfter);
}

test "a remote with no database in it is refused, rather than consolidated into nothing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);
    const localTree = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTree);
    const emptyRemote = try pathIn(allocator, dirs.remoteRoot, "empty");
    defer allocator.free(emptyRemote);
    var data = try makeData(allocator, dirs.local, emptyRemote);
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "no database at") != null);
    const localTreeAfter = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTreeAfter);
    try std.testing.expectEqualStrings(localTree, localTreeAfter);
}

test "returns what the consolidation did" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.

    // test/dbs/50-assets holds the one photo of test/dbs/1-asset-2 and 59 others, 10 of which have no metadata
    // record and are skipped.
    const dirs = try makeDirectories(allocator, io, "50-assets", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);

    var data = try makeData(allocator, dirs.local, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(i64, 49), result.object.get("pushedCount").?.integer);
    try std.testing.expectEqual(@as(i64, 1), result.object.get("alreadyPresentCount").?.integer);
}

test "pulls the remote's records and thumbnails down afterwards" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);

    var data = try makeData(allocator, dirs.local, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);

    // Without this the local database is a partial replica with nothing local to show, so the
    // gallery is empty until something happens to read each file, and a machine that goes
    // offline straight after consolidating shows nothing at all.
    const remoteThumbPath = try pathIn(allocator, dirs.remote, REMOTE_THUMB_PATH);
    defer allocator.free(remoteThumbPath);
    const remoteThumb = try test_files.readFile(allocator, io, remoteThumbPath);
    defer allocator.free(remoteThumb);
    const localThumbPath = try pathIn(allocator, dirs.local, REMOTE_THUMB_PATH);
    defer allocator.free(localThumbPath);
    const localThumb = try test_files.readFile(allocator, io, localThumbPath);
    defer allocator.free(localThumb);
    try std.testing.expectEqualStrings(remoteThumb, localThumb);
    const shardPath = ".db/bson/collections/metadata/shards/10";
    const remoteShardPath = try pathIn(allocator, dirs.remote, shardPath);
    defer allocator.free(remoteShardPath);
    const remoteShard = try test_files.readFile(allocator, io, remoteShardPath);
    defer allocator.free(remoteShard);
    const localShardPath = try pathIn(allocator, dirs.local, shardPath);
    defer allocator.free(localShardPath);
    const localShard = try test_files.readFile(allocator, io, localShardPath);
    defer allocator.free(localShard);
    try std.testing.expectEqualStrings(remoteShard, localShard);
}

test "does not pull anything down when the consolidation failed" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);

    // Another session holds the remote's write lock, so the push blows up.
    var remoteCreated = try test_files.directoryStorage(allocator, io, dirs.remote);
    defer remoteCreated.deinit(allocator);
    const remoteRawStorage = remoteCreated.storage;
    try std.testing.expect(try api.write_lock.acquireWriteLock(allocator, io, log, remoteRawStorage, "another-session", 1));

    var data = try makeData(allocator, dirs.local, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "Failed to acquire the write lock on the remote database") != null);

    const localThumbPath = try pathIn(allocator, dirs.local, REMOTE_THUMB_PATH);
    defer allocator.free(localThumbPath);
    try std.testing.expect(!test_files.fileExists(io, localThumbPath));
}

test "streams progress as assets are pushed, so a long upload is not silent" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.

    // test/dbs/1-asset has one photo test/dbs/1-asset-2 does not, and test/dbs/v6 another, so a copy of 1-asset with
    // v6's photo pushed into it has two to push.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);
    const second = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(second);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(second).?);
    var firstData = try makeData(allocator, second, dirs.local);
    defer test_environment.freeBuiltContainers(allocator, &firstData);
    const firstResultJson = try consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), firstData) orelse return error.MissingResult;
    defer allocator.free(firstResultJson);
    recording.clearEvents();
    const twoAssets = try pathIn(allocator, dirs.localRoot, "two-assets");
    defer allocator.free(twoAssets);
    try temp_dirs.copyDirectory(allocator, io, dirs.local, twoAssets);

    var secondData = try makeData(allocator, twoAssets, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &secondData);
    const secondResultJson = try consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), secondData) orelse return error.MissingResult;
    defer allocator.free(secondResultJson);

    try std.testing.expectEqual(@as(usize, 2), recording.events().len);
    const sent = recording.events();
    try std.testing.expectEqualStrings("consolidate-progress", sent[0].object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 1), sent[0].object.get("pushed").?.integer);
    try std.testing.expectEqual(@as(i64, 2), sent[0].object.get("total").?.integer);
    try std.testing.expectEqualStrings("consolidate-progress", sent[1].object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 2), sent[1].object.get("pushed").?.integer);
    try std.testing.expectEqual(@as(i64, 2), sent[1].object.get("total").?.integer);
}

test "does nothing when the two databases are already the same database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.

    // Two copies of one test database carry the same database id.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset");
    defer removeDirectories(allocator, io, dirs);
    const localTreeBefore = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTreeBefore);

    var data = try makeData(allocator, dirs.local, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    const result_parsed = try test_environment.parseResult(allocator, resultJson);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(i64, 0), result.object.get("pushedCount").?.integer);
    try std.testing.expectEqual(@as(i64, 0), result.object.get("alreadyPresentCount").?.integer);
    const localTreeAfter = try readTreeFile(allocator, io, dirs.local);
    defer allocator.free(localTreeAfter);
    try std.testing.expectEqualStrings(localTreeBefore, localTreeAfter);
}

test "fails when another session holds the local database's write lock" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var recording: RecordingTaskContext = undefined;
    try recording.init(allocator, null, null);
    defer recording.deinit();
    // The handler logs what it skips and what it fails on; a passing test must write nothing to stderr, so the log is muted.
    const dirs = try makeDirectories(allocator, io, "1-asset", "1-asset-2");
    defer removeDirectories(allocator, io, dirs);

    var localCreated = try test_files.directoryStorage(allocator, io, dirs.local);
    defer localCreated.deinit(allocator);
    const localRawStorage = localCreated.storage;
    try std.testing.expect(try api.write_lock.acquireWriteLock(allocator, io, log, localRawStorage, "another-session", 1));

    var data = try makeData(allocator, dirs.local, dirs.remote);
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, consolidateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "Failed to acquire the write lock on the local database") != null);
}
