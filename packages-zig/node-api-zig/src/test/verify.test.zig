const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const progress_recorder = @import("progress-recorder.zig");
const verify = node_api.verify;

//
// The id of the asset in test/dbs/v6.
//
const ASSET_ID = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// Records progress messages.
//
fn recordProgress(context: ?*anyopaque, _: std.Io, _: ILog, message: ?[]const u8) void {
    const recorder: *progress_recorder.ProgressRecorder = @ptrCast(@alignCast(context.?));
    recorder.record(message orelse "");
}

//
// Runs verify on a database directory.
//
fn runVerify(allocator: std.mem.Allocator, io: std.Io, log: ILog, databaseDir: []const u8, options: ?verify.IVerifyOptions, recorder: ?*progress_recorder.ProgressRecorder) !verify.IVerifyResult {
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer allocator.free(uuidGenerator.counterFilePath);
    defer allocator.free(uuidGenerator.lockFilePath);
    var timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider = .{};
    var opened = try node_api.open_storage.openStorage(allocator, io, log, "", databaseDir, null, null, null);
    // The S3 client and the created storage result are released when this run ends.
    defer {
        node_api.open_storage.closeStorage(opened);
        opened.created.deinit(allocator);
    }
    var database = try node_api.media_file_database.createMediaFileDatabase(allocator, opened.storage, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider());
    defer database.deinit();
    const progressCallback: ?node_api.media_file_database.ProgressCallback = if (recorder) |progressRecorder| .{ .context = progressRecorder, .function = recordProgress } else null;
    return verify.verify(allocator, io, log, test_timers.timers(), .{ .databasePath = databaseDir }, opened.storage, uuidGenerator.uuidGenerator(), database.metadataCollection, options, progressCallback);
}

test "verify reports every file of an intact database as unmodified" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();

    const result = try runVerify(allocator, io, log, databaseDir, null, &recorder);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 1), result.totalImports);
    try std.testing.expectEqual(@as(u64, 4), result.totalFiles);
    try std.testing.expectEqual(@as(u64, 4), result.numUnmodified);
    try std.testing.expectEqual(@as(u64, 0), result.numFailures);
    try std.testing.expectEqual(@as(u64, 4), result.filesProcessed);
    try std.testing.expectEqual(@as(u64, 7), result.nodesProcessed);
    try std.testing.expectEqual(@as(usize, 0), result.modified.len);
    try std.testing.expectEqual(@as(usize, 0), result.removed.len);
    try std.testing.expectEqual(@as(usize, 0), result.new.len);
    try std.testing.expectEqual(@as(usize, 0), result.recordMismatches.?.len);
    try std.testing.expectEqualStrings("Verifying files...", recorder.messages.items[0]);
    try std.testing.expectEqualStrings("Loaded database records... 1 loaded", recorder.messages.items[1]);
    try std.testing.expectEqualStrings("Verified file 4 of 4", recorder.messages.items[recorder.messages.items.len - 1]);
}

test "verify detects removed and modified files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const displayPath = try std.fs.path.join(allocator, &.{ databaseDir, "display", ASSET_ID });
    defer allocator.free(displayPath);
    try std.Io.Dir.cwd().deleteFile(io, displayPath);
    const thumbPath = try std.fs.path.join(allocator, &.{ databaseDir, "thumb", ASSET_ID });
    defer allocator.free(thumbPath);
    try test_files.writeFile(io, thumbPath, "modified");

    const result = try runVerify(allocator, io, log, databaseDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 2), result.numUnmodified);
    try std.testing.expectEqual(@as(usize, 1), result.removed.len);
    try std.testing.expectEqualStrings("display/" ++ ASSET_ID, result.removed[0]);
    try std.testing.expectEqual(@as(usize, 1), result.modified.len);
    try std.testing.expectEqualStrings("thumb/" ++ ASSET_ID, result.modified[0]);
}

//
// Checks that a full verify finds a change to a file's content that kept its size and
// modification time, which a quick verify of the same database misses. The thumb is
// corrupted without changing its size, and its modification time is put back to the one the tree
// records.
//
test "verify with full finds a change that kept the size and timestamp, which a quick verify misses" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);

    const thumbName = "thumb/" ++ ASSET_ID;
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    const thumbNode = merkle_tree_zig.merkle_tree.findItemInTree(filesTree.sort, thumbName).?;
    const thumbPath = try std.fs.path.join(allocator, &.{ databaseDir, thumbName });
    defer allocator.free(thumbPath);
    const thumb = try test_files.readFile(allocator, io, thumbPath);
    defer allocator.free(thumb);
    @memset(thumb[0..16], 0);
    try test_files.writeFile(io, thumbPath, thumb);
    const thumbFile = try std.Io.Dir.cwd().openFile(io, thumbPath, .{ .mode = .read_write });
    try thumbFile.setTimestamps(io, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(@as(i96, thumbNode.lastModified.?) * std.time.ns_per_ms) } });
    thumbFile.close(io);

    const quick = try runVerify(allocator, io, log, databaseDir, null, null);
    defer {
        var ownedQuick = quick;
        ownedQuick.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), quick.modified.len);

    const full = try runVerify(allocator, io, log, databaseDir, .{ .full = true }, null);
    defer {
        var ownedFull = full;
        ownedFull.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 1), full.modified.len);
    try std.testing.expectEqualStrings(thumbName, full.modified[0]);
    try std.testing.expectEqual(@as(u64, 4), full.filesProcessed);
}

test "verify with a path filter only verifies the matching files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();

    const result = try runVerify(allocator, io, log, databaseDir, .{ .pathFilter = "thumb" }, &recorder);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 1), result.filesProcessed);
    try std.testing.expectEqual(@as(u64, 7), result.nodesProcessed);
    try std.testing.expectEqualStrings("Verifying files matching: thumb", recorder.messages.items[0]);
}

test "verify reports a long path filter in full" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const longFilter = "thumb/" ++ "x" ** 2000;

    const result = try runVerify(allocator, io, log, databaseDir, .{ .pathFilter = longFilter }, &recorder);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 0), result.filesProcessed);
    try std.testing.expectEqualStrings("Verifying files matching: " ++ longFilter, recorder.messages.items[0]);
}

test "verify reports a missing database record as a record mismatch" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const missingShardPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "collections", "metadata", "shards", "96" });
    defer allocator.free(missingShardPath);
    try std.Io.Dir.cwd().deleteFile(io, missingShardPath);

    const result = try runVerify(allocator, io, log, databaseDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), result.recordMismatches.?.len);
    try std.testing.expectEqualStrings("asset/" ++ ASSET_ID, result.recordMismatches.?[0]);
}

test "verify ignores missing files and records of a partial database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(sourceDir);
    const root = std.fs.path.dirname(sourceDir).?;
    defer temp_dirs.removeTempDir(io, root);
    const partialDir = try std.fs.path.join(allocator, &.{ root, "partial" });
    defer allocator.free(partialDir);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer allocator.free(uuidGenerator.counterFilePath);
    defer allocator.free(uuidGenerator.lockFilePath);
    _ = try node_api.replicate_database.replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{ .sourcePath = sourceDir, .destPath = partialDir, .partial = true, .force = false }, null);

    const result = try runVerify(allocator, io, log, partialDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 4), result.numUnmodified);
    try std.testing.expectEqual(@as(usize, 0), result.removed.len);
    try std.testing.expectEqual(@as(usize, 0), result.recordMismatches.?.len);
}

test "verifyDatabaseFiles verifies the trees, shards and sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();

    const result = try verify.verifyDatabaseFiles(allocator, io, log, storage, .{ .context = &recorder, .function = recordProgress });
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 8), result.totalFiles);
    try std.testing.expectEqual(@as(u64, 8), result.validFiles);
    try std.testing.expectEqual(@as(usize, 0), result.invalidFiles.len);
    try std.testing.expect(result.totalSize > 0);
    try std.testing.expectEqualStrings("Verifying database files...", recorder.messages.items[0]);
    try std.testing.expectEqualStrings("Verified database file 8 of 8", recorder.messages.items[8]);
}

test "verifyDatabaseFiles reports a corrupted shard" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const shardPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "collections", "metadata", "shards", "96" });
    defer allocator.free(shardPath);
    const shard = try test_files.readFile(allocator, io, shardPath);
    defer allocator.free(shard);
    shard[shard.len / 2] ^= 0xff;
    try test_files.writeFile(io, shardPath, shard);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    const result = try verify.verifyDatabaseFiles(allocator, io, log, storage, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 7), result.validFiles);
    try std.testing.expectEqual(@as(usize, 1), result.invalidFiles.len);
    try std.testing.expectEqualStrings(".db/bson/collections/metadata/shards/96", result.invalidFiles[0]);
    try std.testing.expect(std.mem.startsWith(u8, result.errors[0].@"error", "Checksum mismatch: expected "));
}

test "verifyDatabaseFiles reports every kind of database file that is corrupted, and skips build checkpoints" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);

    // The database tree, a shard's tree and a sort index's tree have a byte flipped; the collection tree is too short
    // to be one.
    const flipped = [_][]const u8{ ".db/files.dat", ".db/bson/collections/metadata/shards/96.dat", ".db/bson/indexes/metadata/hash_asc/tree.dat" };
    for (flipped) |relativePath| {
        const filePath = try std.fs.path.join(allocator, &.{ databaseDir, relativePath });
        defer allocator.free(filePath);
        const contents = try test_files.readFile(allocator, io, filePath);
        defer allocator.free(contents);
        contents[contents.len / 2] ^= 0xff;
        try test_files.writeFile(io, filePath, contents);
    }
    const collectionDatPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "collections", "metadata", "collection.dat" });
    defer allocator.free(collectionDatPath);
    try test_files.writeFile(io, collectionDatPath, "short");
    const checkpointPath = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "bson", "indexes", "metadata", "hash_asc", "build.checkpoint" });
    defer allocator.free(checkpointPath);
    try test_files.writeFile(io, checkpointPath, "not a serialized file");
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    const result = try verify.verifyDatabaseFiles(allocator, io, log, storage, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(u64, 4), result.validFiles);
    try std.testing.expectEqual(@as(usize, 4), result.invalidFiles.len);
    for (result.invalidFiles) |invalidFile| {
        try std.testing.expect(!std.mem.endsWith(u8, invalidFile, "build.checkpoint"));
    }
    var sawTooSmall = false;
    for (result.errors) |fileError| {
        if (std.mem.eql(u8, fileError.file, ".db/bson/collections/metadata/collection.dat")) {
            try std.testing.expect(std.mem.startsWith(u8, fileError.@"error", "File too small for v6 format (5 bytes"));
            sawTooSmall = true;
        }
    }
    try std.testing.expect(sawTooSmall);
}

test "verify reports a database record whose hash is wrong as a record mismatch" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer allocator.free(uuidGenerator.counterFilePath);
    defer allocator.free(uuidGenerator.lockFilePath);
    var timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider = .{};
    var opened = try node_api.open_storage.openStorage(allocator, io, log, "", databaseDir, null, null, null);
    // The S3 client and the created storage result are released when this test ends.
    defer {
        node_api.open_storage.closeStorage(opened);
        opened.created.deinit(allocator);
    }
    var database = try node_api.media_file_database.createMediaFileDatabase(allocator, opened.storage, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider());
    defer database.deinit();
    var updates: @import("serialization-zig").bson.BsonDocument = .empty;
    defer updates.deinitFields(allocator);
    try updates.put(allocator, "hash", .{ .string = "0000" });
    try std.testing.expect(try database.metadataCollection.updateOne(io, log, ASSET_ID, updates, .{}));
    try database.bsonDatabase.commit(io, log);

    const result = try runVerify(allocator, io, log, databaseDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), result.recordMismatches.?.len);
    try std.testing.expectEqualStrings("asset/" ++ ASSET_ID, result.recordMismatches.?[0]);
}

test "verify reports orphaned files in storage that are not in the tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const orphanPath = try std.fs.path.join(allocator, &.{ databaseDir, "asset", "orphan-1" });
    defer allocator.free(orphanPath);
    try test_files.writeFile(io, orphanPath, "x");

    const result = try runVerify(allocator, io, log, databaseDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 1), result.new.len);
    try std.testing.expectEqualStrings("asset/orphan-1", result.new[0]);
    try std.testing.expectEqual(@as(u64, 4), result.numUnmodified);
    try std.testing.expectEqual(@as(usize, 0), result.removed.len);

    const filtered = try runVerify(allocator, io, log, databaseDir, .{ .pathFilter = "thumb/" }, null);
    defer {
        var ownedFiltered = filtered;
        ownedFiltered.deinit(allocator);
    }
    try std.testing.expectEqual(@as(usize, 0), filtered.new.len);
}

test "verify ignores missing files on a partial database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(sourceDir);
    const root = std.fs.path.dirname(sourceDir).?;
    defer temp_dirs.removeTempDir(io, root);
    const partialDir = try std.fs.path.join(allocator, &.{ root, "partial-missing" });
    defer allocator.free(partialDir);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer allocator.free(uuidGenerator.counterFilePath);
    defer allocator.free(uuidGenerator.lockFilePath);
    _ = try node_api.replicate_database.replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{ .sourcePath = sourceDir, .destPath = partialDir, .partial = true, .force = false }, null);
    const orphanPath = try std.fs.path.join(allocator, &.{ partialDir, "orphan.txt" });
    defer allocator.free(orphanPath);
    try test_files.writeFile(io, orphanPath, "x");

    const result = try runVerify(allocator, io, log, partialDir, null, null);
    defer {
        var ownedResult = result;
        ownedResult.deinit(allocator);
    }

    try std.testing.expectEqual(@as(usize, 0), result.removed.len);
    try std.testing.expectEqual(@as(u64, 4), result.numUnmodified);
    try std.testing.expectEqual(@as(usize, 1), result.new.len);
    try std.testing.expectEqualStrings("orphan.txt", result.new[0]);
}

test "verify fails for a directory that holds no database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const emptyDir = try temp_dirs.makeTempDir(allocator, io, "verify-no-database");
    defer allocator.free(emptyDir);
    defer temp_dirs.removeTempDir(io, emptyDir);

    try std.testing.expectError(error.Thrown, runVerify(allocator, io, log, emptyDir, null, null));
    try std.testing.expectEqualStrings("Failed to load merkle tree", utils.errors.lastErrorMessage());
}
