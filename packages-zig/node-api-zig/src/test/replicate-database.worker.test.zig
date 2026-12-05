const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const replicateDatabaseHandler = node_api.replicate_database_worker.replicateDatabaseHandler;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const IReplicateDatabaseData = @import("api-zig").replicate_database_types.IReplicateDatabaseData;

//
// The id of the asset in test/dbs/v6.
//
const ASSET_ID = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// Builds the task the handler runs as.
//
fn makeContext(allocator: std.mem.Allocator) !*RecordingTaskContext {
    const recording = try allocator.create(RecordingTaskContext);
    try recording.init(allocator, null, null);
    return recording;
}

//
// The directories of a test: a copy of test/dbs/v6 as the source and a path for the destination.
//
const Directories = struct {
    // The directory holding everything.
    root: []const u8,

    // The source database.
    source: []const u8,

    // The destination database (does not exist yet).
    dest: []const u8,
};

//
// Creates the directories of a test.
//
fn makeDirectories(allocator: std.mem.Allocator, io: std.Io) !Directories {
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    const root = std.fs.path.dirname(sourceDir).?;
    return .{ .root = root, .source = sourceDir, .dest = try std.fs.path.join(allocator, &.{ root, "dest" }) };
}

//
// Builds a minimal IReplicateDatabaseData for testing, as the JSON the queue carries.
//
fn makeData(allocator: std.mem.Allocator, data: IReplicateDatabaseData) !std.json.Value {
    return node_api.replicate_database.replicateDatabaseDataToJson(allocator, data);
}

//
// Runs the handler over the data and reads its result.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, data: IReplicateDatabaseData) !std.json.Parsed(std.json.Value) {
    var value = try makeData(allocator, data);
    defer node_utils.fs.deinitJsonValue(allocator, &value);
    const resultJson = try replicateDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), value) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    return test_environment.parseResult(allocator, resultJson);
}

//
// Runs the handler over the data and frees what it returned.
//
fn runIgnoringResult(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, data: IReplicateDatabaseData) !void {
    var value = try makeData(allocator, data);
    defer node_utils.fs.deinitJsonValue(allocator, &value);
    const resultJson = try replicateDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), value);
    defer if (resultJson) |text| allocator.free(text);
}

//
// Reads a file of a directory.
//
fn readFileIn(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]const u8 {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    return test_files.readFile(allocator, io, path);
}

test "opens source storage via openStorage with sourcePath and sourceEncryptionKey" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);
    const keyFile = fixture_dirs.KEYS_DIR ++ "/ts-private.pem";

    // Make an encrypted copy, then replicate the encrypted copy back to a plain database with the source key.
    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .destEncryptionKey = keyFile, .partial = false, .force = false });
    const plainDir = try std.fs.path.join(allocator, &.{ dirs.root, "plain" });
    defer allocator.free(plainDir);
    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.dest, .destPath = plainDir, .sourceEncryptionKey = keyFile, .partial = false, .force = false });

    const assetPath = "asset/" ++ ASSET_ID;
    const sourceBytes = try readFileIn(allocator, io, dirs.source, assetPath);
    defer allocator.free(sourceBytes);
    const plainBytes = try readFileIn(allocator, io, plainDir, assetPath);
    defer allocator.free(plainBytes);
    try std.testing.expectEqualStrings(sourceBytes, plainBytes);
    const sourceBytesAgain = try readFileIn(allocator, io, dirs.source, assetPath);
    defer allocator.free(sourceBytesAgain);
    const destBytes = try readFileIn(allocator, io, dirs.dest, assetPath);
    defer allocator.free(destBytes);
    try std.testing.expect(!std.mem.eql(u8, sourceBytesAgain, destBytes));
}

test "opens destination storage via openStorage with destPath, destEncryptionKey and destS3Key" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);
    const keyFile = fixture_dirs.KEYS_DIR ++ "/ts2-private.pem";

    // destS3Key is only used for s3: destinations (see resolve-storage-credentials tests); here it is ignored.
    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .destEncryptionKey = keyFile, .destS3Key = "dest-s3", .partial = false, .force = false });

    const dest = try node_api.open_storage.openStorage(allocator, io, log, "", dirs.dest, keyFile, null, null);
    defer dest.deinit(allocator);
    const assetPath = "asset/" ++ ASSET_ID;
    const sourceBytes = try readFileIn(allocator, io, dirs.source, assetPath);
    defer allocator.free(sourceBytes);
    const destBytes = (try dest.storage.read(allocator, io, log, assetPath)).?;
    defer allocator.free(destBytes);
    try std.testing.expectEqualStrings(sourceBytes, destBytes);
}

test "forwards partial flag to replicate() when partial is true" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = true, .force = false });

    const dest = try node_api.open_storage.openStorage(allocator, io, log, "", dirs.dest, null, null, null);
    defer dest.deinit(allocator);
    var destTree = (try node_api.tree.loadMerkleTree(allocator, io, log, dest.storage)).?;
    defer destTree.deinit(allocator);
    try std.testing.expect(node_api.media_file_database.isPartialDatabase(destTree.databaseMetadata));
    const assetPath = try std.fs.path.join(allocator, &.{ dirs.dest, "asset", ASSET_ID });
    defer allocator.free(assetPath);
    try std.testing.expect(!test_files.fileExists(io, assetPath));
    const shardDataPath = try std.fs.path.join(allocator, &.{ dirs.dest, ".db", "bson", "collections", "metadata", "shards", "96.dat" });
    defer allocator.free(shardDataPath);
    try std.testing.expect(test_files.fileExists(io, shardDataPath));
    const shardIndexPath = try std.fs.path.join(allocator, &.{ dirs.dest, ".db", "bson", "collections", "metadata", "shards", "96" });
    defer allocator.free(shardIndexPath);
    try std.testing.expect(!test_files.fileExists(io, shardIndexPath));
}

test "forwards partial flag to replicate() when partial is false" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false });

    const dest = try node_api.open_storage.openStorage(allocator, io, log, "", dirs.dest, null, null, null);
    defer dest.deinit(allocator);
    var destTree = (try node_api.tree.loadMerkleTree(allocator, io, log, dest.storage)).?;
    defer destTree.deinit(allocator);
    try std.testing.expect(!node_api.media_file_database.isPartialDatabase(destTree.databaseMetadata));
    const assetPath = try std.fs.path.join(allocator, &.{ dirs.dest, "asset", ASSET_ID });
    defer allocator.free(assetPath);
    try std.testing.expect(test_files.fileExists(io, assetPath));
    const shardIndexPath = try std.fs.path.join(allocator, &.{ dirs.dest, ".db", "bson", "collections", "metadata", "shards", "96" });
    defer allocator.free(shardIndexPath);
    try std.testing.expect(test_files.fileExists(io, shardIndexPath));
}

test "forwards pathFilter to replicate() options" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    const output_parsed = try run(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false, .pathFilter = "display/" ++ ASSET_ID });
    defer output_parsed.deinit();
    const output = output_parsed.value;

    try std.testing.expectEqual(@as(i64, 1), output.object.get("copiedFiles").?.integer);
    const displayPath = try std.fs.path.join(allocator, &.{ dirs.dest, "display", ASSET_ID });
    defer allocator.free(displayPath);
    try std.testing.expect(test_files.fileExists(io, displayPath));
    const thumbPath = try std.fs.path.join(allocator, &.{ dirs.dest, "thumb", ASSET_ID });
    defer allocator.free(thumbPath);
    try std.testing.expect(!test_files.fileExists(io, thumbPath));
}

test "emits a replicate-progress task message for each progress callback fired by replicate()" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false });

    // (The job-progress events that follow each one are left out when the task carries no job tag.)
    const sent = recording.events();
    try std.testing.expectEqual(@as(usize, 4), sent.len);
    const first = sent[0].object;
    try std.testing.expectEqualStrings("replicate-progress", first.get("type").?.string);
    try std.testing.expectEqualStrings(dirs.source, first.get("databasePath").?.string);
    try std.testing.expectEqualStrings("Copied 1", first.get("progress").?.string);
    const last = sent[3].object;
    try std.testing.expectEqualStrings("replicate-progress", last.get("type").?.string);
    try std.testing.expectEqualStrings(dirs.source, last.get("databasePath").?.string);
    try std.testing.expectEqualStrings("Copied 3 files, 1 records", last.get("progress").?.string);
}

//
// The recorded job-progress events.
//
fn jobMessages(allocator: std.mem.Allocator, recording: *RecordingTaskContext) ![]const std.json.Value {
    const events = recording.events();
    var messages: std.ArrayList(std.json.Value) = .empty;
    for (events) |message| {
        if (std.mem.eql(u8, message.object.get("type").?.string, "job-progress")) {
            try messages.append(allocator, message);
        }
    }
    return messages.toOwnedSlice(allocator);
}

test "reports its job alongside each progress string, carrying the tag it was queued with" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    var data = try makeData(allocator, .{
        .sourcePath = dirs.source,
        .destPath = dirs.dest,
        .partial = false,
        .force = false,
        .job = .{
            .id = "replicate:/fake/dest",
            .name = "Replicating to dest",
            .cancelSource = "/fake/source",
        },
    });
    defer node_utils.fs.deinitJsonValue(allocator, &data);
    const resultJson = try replicateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data);
    defer if (resultJson) |text| allocator.free(text);

    // One job message for each of the four progress strings.
    const messages = try jobMessages(allocator, recording);
    defer allocator.free(messages);
    try std.testing.expectEqual(@as(usize, 4), messages.len);
    const job = messages[0].object.get("job").?.object;
    try std.testing.expectEqualStrings("replicate:/fake/dest", job.get("id").?.string);
    try std.testing.expectEqualStrings("Replicating to dest", job.get("name").?.string);
    try std.testing.expectEqualStrings("/fake/source", job.get("cancelSource").?.string);
    try std.testing.expectEqualStrings("Copied 1", messages[0].object.get("progressMessage").?.string);
    try std.testing.expectEqualStrings("Copied 3 files, 1 records", messages[3].object.get("progressMessage").?.string);
}

test "reports no job when the replication was queued without a tag" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false });

    const messages = try jobMessages(allocator, recording);
    defer allocator.free(messages);
    try std.testing.expectEqual(@as(usize, 0), messages.len);
}

test "hands replicate() a way to ask whether the task has been cancelled" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    // Asked at the time rather than read once when the task started, so a cancel that arrives
    // mid-copy is noticed.
    recording.cancel();

    var data = try makeData(allocator, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false });
    defer node_utils.fs.deinitJsonValue(allocator, &data);
    try std.testing.expectError(error.Thrown, replicateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expectEqualStrings("Replication was cancelled.", errors.lastErrorMessage());
}

test "writes encryption.pub to dest raw storage when destination is encrypted" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .destEncryptionKey = fixture_dirs.KEYS_DIR ++ "/ts-private.pem", .partial = true, .force = false });

    const publicKey = try test_files.readFile(allocator, io, fixture_dirs.KEYS_DIR ++ "/ts-public.pem");
    defer allocator.free(publicKey);
    const writtenKey = try readFileIn(allocator, io, dirs.dest, ".db/encryption.pub");
    defer allocator.free(writtenKey);
    try std.testing.expectEqualStrings(publicKey, writtenKey);
}

test "does not write encryption.pub when destination is not encrypted" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    try runIgnoringResult(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = true, .force = false });

    const encryptionPubPath = try std.fs.path.join(allocator, &.{ dirs.dest, ".db", "encryption.pub" });
    defer allocator.free(encryptionPubPath);
    try std.testing.expect(!test_files.fileExists(io, encryptionPubPath));
}

test "returns the IReplicationResult from replicate()" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    const dirs = try makeDirectories(allocator, io);
    defer allocator.free(dirs.source);
    defer allocator.free(dirs.dest);
    defer temp_dirs.removeTempDir(io, dirs.root);

    const output_parsed = try run(allocator, io, log, recording, .{ .sourcePath = dirs.source, .destPath = dirs.dest, .partial = false, .force = false });
    defer output_parsed.deinit();
    const output = output_parsed.value;

    const outputJson = try std.json.Stringify.valueAlloc(allocator, output, .{});
    defer allocator.free(outputJson);
    try std.testing.expectEqualStrings("{\"filesImported\":1,\"copiedFiles\":3,\"copiedRecords\":1,\"prunedFiles\":[],\"missingFromSource\":[]}", outputJson);
}

test "throws when sourcePath is empty" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    var data = try makeData(allocator, .{ .sourcePath = "", .destPath = "/fake/dest", .partial = true, .force = false });
    defer node_utils.fs.deinitJsonValue(allocator, &data);
    try std.testing.expectError(error.Thrown, replicateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expectEqualStrings("sourcePath is required", errors.lastErrorMessage());
}

test "throws when destPath is empty" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const recording = try makeContext(allocator);
    defer {
        recording.deinit();
        allocator.destroy(recording);
    }
    var data = try makeData(allocator, .{ .sourcePath = "/fake/source", .destPath = "", .partial = true, .force = false });
    defer node_utils.fs.deinitJsonValue(allocator, &data);
    try std.testing.expectError(error.Thrown, replicateDatabaseHandler(recording.services(log), test_timers.timers(), io, allocator, recording.context(), data));
    try std.testing.expectEqualStrings("destPath is required", errors.lastErrorMessage());
}
