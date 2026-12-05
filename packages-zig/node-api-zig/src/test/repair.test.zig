const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const node_utils = @import("node-utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const console_capture = @import("console-capture.zig");
const test_environment = @import("test-environment.zig");
const progress_recorder = @import("progress-recorder.zig");
const media_file_database = node_api.media_file_database;
const repair = node_api.repair.repair;

//
// Valid BSON document id (uuid) for tests that hit the real collection implementation.
//
const ASSET_ID = "a1b2c3d4-e5f6-7890-abcd-ef1234567890";

//
// The generators given to the databases the tests create.
//
const Generators = struct {
    // Deterministic uuids.
    uuidGenerator: node_utils.test_uuid_generator.TestUuidGenerator,

    // A fixed clock.
    timestampProvider: node_utils.test_timestamp_provider.TestTimestampProvider,
};

//
// A database created in a temporary directory.
//
const TestDatabase = struct {
    // The temporary directory the database is in.
    dir: []const u8,

    // The storage of the database.
    assetStorage: @import("storage-zig").storage.IStorage,

    // The raw storage of the database.
    rawStorage: @import("storage-zig").storage.IStorage,

    // The BSON database and its metadata collection.
    database: media_file_database.IMediaFileDatabase,

    // The storage result, freed by the caller.
    created: @import("storage-zig").storage_factory.ICreateStorageResult,

    // The generators the database reads ids and time from, freed by the caller.
    generators: *Generators,
};

//
// Creates a new database in a temporary directory.
//
fn createTestDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, name: []const u8) !TestDatabase {
    const generators = try allocator.create(Generators);
    generators.* = .{
        .uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator),
        .timestampProvider = .{},
    };
    const dir = try temp_dirs.makeTempDir(allocator, io, name);
    const created = try @import("storage-zig").storage_factory.createStorage(allocator, io, "", dir, null, null);
    const database = try media_file_database.createMediaFileDatabase(allocator, created.storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider());
    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, generators.uuidGenerator.uuidGenerator(), database.metadataCollection, null);
    return .{ .dir = dir, .assetStorage = created.storage, .rawStorage = created.rawStorage, .database = database, .created = created, .generators = generators };
}

test "bumps lastModifiedAt when records are repaired" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var testDatabase = try createTestDatabase(allocator, io, log, "repair-bump");
    defer allocator.free(testDatabase.dir);
    defer temp_dirs.removeTempDir(io, testDatabase.dir);
    defer testDatabase.database.deinit();
    defer testDatabase.created.deinit(allocator);
    defer {
        testDatabase.generators.uuidGenerator.deinit(allocator);
        allocator.destroy(testDatabase.generators);
    }
    const assetStorage = testDatabase.assetStorage;

    //
    // Write an asset file and add it to the merkle tree without inserting a metadata record.
    // Repair should detect the missing record and synthesize one.
    //
    const assetFileName = "asset/" ++ ASSET_ID;
    try assetStorage.write(allocator, io, assetFileName, "application/octet-stream", "fake asset bytes for repair test");
    const assetInfo = (try assetStorage.info(allocator, io, assetFileName)).?;
    const stream = try assetStorage.readStream(allocator, io, log, assetFileName);
    const assetHash = try node_api.hash.computeHash(stream.reader());
    stream.destroy(allocator, io);

    var merkleTree = (try node_api.tree.loadMerkleTree(allocator, io, log, assetStorage)).?;
    defer merkleTree.deinit(allocator);
    merkleTree = try merkle_tree_zig.merkle_tree.addItem(allocator, &merkleTree, .{
        .name = assetFileName,
        .hash = &assetHash,
        .length = assetInfo.length,
        .lastModified = assetInfo.lastModified,
    });
    try node_api.tree.saveMerkleTree(allocator, io, log, &merkleTree, assetStorage);

    const result = try repair(allocator, io, log, assetStorage, testDatabase.rawStorage, assetStorage, testDatabase.database.bsonDatabase, testDatabase.database.metadataCollection, .{
        .source = testDatabase.dir,
    }, null);
    defer freeRepairResult(allocator, &result);

    var found = false;
    for (result.recordsRepaired) |recordRepaired| {
        if (std.mem.eql(u8, recordRepaired, assetFileName)) {
            found = true;
        }
    }
    try std.testing.expect(found);

    var state = (try api.database_state.loadDatabaseState(allocator, io, log, testDatabase.rawStorage)).?;
    defer api.database_state.deinitDatabaseState(allocator, &state);
    try std.testing.expect(state.lastModifiedAt != null);
    try std.testing.expect(!std.math.isNan(@import("serialization-zig").js_date.parseDate(state.lastModifiedAt.?)));
}

test "does not bump lastModifiedAt when no repairs were needed" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var testDatabase = try createTestDatabase(allocator, io, log, "repair-no-bump");
    defer allocator.free(testDatabase.dir);
    defer temp_dirs.removeTempDir(io, testDatabase.dir);
    defer testDatabase.database.deinit();
    defer testDatabase.created.deinit(allocator);
    defer {
        testDatabase.generators.uuidGenerator.deinit(allocator);
        allocator.destroy(testDatabase.generators);
    }

    var before = try api.database_state.loadDatabaseState(allocator, io, log, testDatabase.rawStorage);
    defer if (before) |*beforeState| api.database_state.deinitDatabaseState(allocator, beforeState);
    try std.testing.expect(before == null or before.?.lastModifiedAt == null);

    const result = try repair(allocator, io, log, testDatabase.assetStorage, testDatabase.rawStorage, testDatabase.assetStorage, testDatabase.database.bsonDatabase, testDatabase.database.metadataCollection, .{
        .source = testDatabase.dir,
    }, null);
    defer freeRepairResult(allocator, &result);

    try std.testing.expectEqual(@as(usize, 0), result.recordsRepaired.len);
    try std.testing.expectEqual(@as(usize, 0), result.repaired.len);

    var after = try api.database_state.loadDatabaseState(allocator, io, log, testDatabase.rawStorage);
    defer if (after) |*afterState| api.database_state.deinitDatabaseState(allocator, afterState);
    try std.testing.expect(after == null or after.?.lastModifiedAt == null);
}

//
// The id of the one asset in test/dbs/v6.
//
const V6_ASSET_ID = "89171cd9-a652-4047-b869-1154bf2c95a1";

//
// A copy of test/dbs/v6 opened for repair.
//
const IV6Copy = struct {
    // The directory of the copy.
    dir: []const u8,

    // Its storage.
    storage: @import("storage-zig").storage.IStorage,

    // Its BSON database and metadata collection.
    database: media_file_database.IMediaFileDatabase,

    // The generators the database was opened with, freed by deinit.
    generators: *Generators,

    // What the storage was created with, freed by deinit.
    created: @import("storage-zig").storage_factory.ICreateStorageResult,

    //
    // Frees the database, the storage objects and the generators.
    //
    fn deinit(self: *IV6Copy, allocator: std.mem.Allocator) void {
        self.database.deinit();
        self.created.deinit(allocator);
        self.generators.uuidGenerator.deinit(allocator);
        allocator.destroy(self.generators);
    }
};

//
// Copies test/dbs/v6 into a temporary directory and opens it.
//
fn copyV6(allocator: std.mem.Allocator, io: std.Io) !IV6Copy {
    const generators = try allocator.create(Generators);
    generators.* = .{
        .uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator),
        .timestampProvider = .{},
    };
    const dir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    var created = try test_files.directoryStorage(allocator, io, dir);
    errdefer created.deinit(allocator);
    const storage = created.storage;
    return .{
        .dir = dir,
        .storage = storage,
        .database = try media_file_database.createMediaFileDatabase(allocator, storage, generators.uuidGenerator.uuidGenerator(), generators.timestampProvider.timestampProvider()),
        .generators = generators,
        .created = created,
    };
}

//
// Records the progress messages of a repair.
//
fn recordProgress(context: ?*anyopaque, _: std.Io, _: ILog, message: ?[]const u8) void {
    const recorder: *progress_recorder.ProgressRecorder = @ptrCast(@alignCast(context.?));
    recorder.record(message.?);
}

//
// Frees the lists a repair result holds. Their strings belong to the tree and the records, so only the lists are freed.
//
fn freeRepairResult(allocator: std.mem.Allocator, result: *const node_api.repair.IRepairResult) void {
    for ([_][]const []const u8{ result.modified, result.new, result.removed, result.repaired, result.unrepaired, result.recordsRepaired }) |list| {
        for (list) |name| {
            allocator.free(name);
        }
        allocator.free(list);
    }
}

//
// True when the list holds the name.
//
fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) {
            return true;
        }
    }
    return false;
}

test "restores a missing file and a corrupted one from the source database" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var target = try copyV6(allocator, io);
    defer allocator.free(target.dir);
    defer target.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(target.dir).?);
    var source = try copyV6(allocator, io);
    defer allocator.free(source.dir);
    defer source.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(source.dir).?);

    // The asset goes missing and the display file is overwritten with other bytes.
    const assetPath = "asset/" ++ V6_ASSET_ID;
    const displayPath = "display/" ++ V6_ASSET_ID;
    try target.storage.deleteFile(allocator, io, assetPath);
    try target.storage.write(allocator, io, displayPath, "image/jpeg", "corrupted bytes");

    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const result = try repair(allocator, io, log, target.storage, target.storage, source.storage, target.database.bsonDatabase, target.database.metadataCollection, .{
        .source = source.dir,
    }, .{ .context = &recorder, .function = recordProgress });
    defer freeRepairResult(allocator, &result);

    try std.testing.expect(containsName(result.repaired, assetPath));
    try std.testing.expect(containsName(result.repaired, displayPath));
    try std.testing.expectEqual(@as(usize, 0), result.unrepaired.len);
    const sourceDisplayPath = try std.fs.path.join(allocator, &.{ source.dir, displayPath });
    defer allocator.free(sourceDisplayPath);
    const sourceDisplay = try test_files.readFile(allocator, io, sourceDisplayPath);
    defer allocator.free(sourceDisplay);
    const targetDisplayPath = try std.fs.path.join(allocator, &.{ target.dir, displayPath });
    defer allocator.free(targetDisplayPath);
    const targetDisplay = try test_files.readFile(allocator, io, targetDisplayPath);
    defer allocator.free(targetDisplay);
    try std.testing.expectEqualSlices(u8, sourceDisplay, targetDisplay);
    try std.testing.expect(containsName(recorder.messages.items, "Repairing missing file: " ++ assetPath));
    try std.testing.expect(containsName(recorder.messages.items, "Repairing corrupted file: " ++ displayPath));

    // A repair was made, so the database is stamped as modified.
    var modifiedState = (try api.database_state.loadDatabaseState(allocator, io, log, target.storage)).?;
    defer api.database_state.deinitDatabaseState(allocator, &modifiedState);
    try std.testing.expect(modifiedState.lastModifiedAt != null);
}

test "reports what the source cannot restore: a file it does not have, or has with other bytes" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(memory.log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var target = try copyV6(allocator, io);
    defer allocator.free(target.dir);
    defer target.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(target.dir).?);
    var source = try copyV6(allocator, io);
    defer allocator.free(source.dir);
    defer source.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(source.dir).?);

    // The asset is missing from both, and the thumb is corrupted in both.
    const assetPath = "asset/" ++ V6_ASSET_ID;
    const thumbPath = "thumb/" ++ V6_ASSET_ID;
    try target.storage.deleteFile(allocator, io, assetPath);
    try source.storage.deleteFile(allocator, io, assetPath);
    try target.storage.write(allocator, io, thumbPath, "image/jpeg", "corrupted bytes");
    try source.storage.write(allocator, io, thumbPath, "image/jpeg", "other corrupted bytes");

    const result = try repair(allocator, io, memory.log, target.storage, target.storage, source.storage, target.database.bsonDatabase, target.database.metadataCollection, .{
        .source = source.dir,
    }, null);
    defer freeRepairResult(allocator, &result);

    try std.testing.expect(containsName(result.removed, assetPath));
    try std.testing.expect(containsName(result.modified, thumbPath));
    try std.testing.expect(containsName(result.unrepaired, assetPath));
    try std.testing.expect(containsName(result.unrepaired, thumbPath));
    try std.testing.expectEqual(@as(usize, 0), result.repaired.len);
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Source file not found for repair: " ++ assetPath) != null);
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Source file hash mismatch for: " ++ thumbPath) != null);
}

test "a full repair hashes every file, and puts right the hash of a record" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var target = try copyV6(allocator, io);
    defer allocator.free(target.dir);
    defer target.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(target.dir).?);

    // The record's hash is wrong.
    var updates: @import("serialization-zig").bson.BsonDocument = .empty;
    defer updates.deinitFields(allocator);
    try updates.put(allocator, "hash", .{ .string = "0000" });
    try std.testing.expect(try target.database.metadataCollection.updateOne(io, log, V6_ASSET_ID, updates, .{}));
    try target.database.bsonDatabase.commit(io, log);

    // The thumb's bytes change while its size and modification time stay as the tree has them, which only a
    // full repair notices.
    const thumbName = "thumb/" ++ V6_ASSET_ID;
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, target.storage)).?;
    defer filesTree.deinit(allocator);
    const thumbNode = merkle_tree_zig.merkle_tree.findItemInTree(filesTree.sort, thumbName).?;
    const thumbPath = try std.fs.path.join(allocator, &.{ target.dir, thumbName });
    defer allocator.free(thumbPath);
    const thumb = try test_files.readFile(allocator, io, thumbPath);
    defer allocator.free(thumb);
    @memset(thumb[0..16], 0);
    try test_files.writeFile(io, thumbPath, thumb);
    const thumbFile = try std.Io.Dir.cwd().openFile(io, thumbPath, .{ .mode = .read_write });
    try thumbFile.setTimestamps(io, .{ .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(@as(i96, thumbNode.lastModified.?) * std.time.ns_per_ms) } });
    thumbFile.close(io);

    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    console_capture.captureStderr(&stderr_capture.writer);
    defer console_capture.endConsoleCapture();

    const result = try repair(allocator, io, log, target.storage, target.storage, target.storage, target.database.bsonDatabase, target.database.metadataCollection, .{
        .source = target.dir,
        .full = true,
    }, null);
    defer freeRepairResult(allocator, &result);

    try std.testing.expectEqual(result.filesProcessed - 1, result.numUnmodified);
    try std.testing.expect(containsName(result.modified, thumbName));
    try std.testing.expect(containsName(result.recordsRepaired, "asset/" ++ V6_ASSET_ID));
    var record = (try target.database.metadataCollection.getOne(io, log, V6_ASSET_ID)).?;
    defer record.deinitFields(allocator);
    try std.testing.expect(!std.mem.eql(u8, "0000", record.get("hash").?.string));
}

// The error of a copy that fails is logged and the file is reported as unrepaired.
test "reports a file as unrepaired when it cannot be copied into the database" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(memory.log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var target = try copyV6(allocator, io);
    defer allocator.free(target.dir);
    defer target.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(target.dir).?);
    var source = try copyV6(allocator, io);
    defer allocator.free(source.dir);
    defer source.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(source.dir).?);

    // The asset is missing from the target, and a directory sits where the copy would be written.
    const assetPath = "asset/" ++ V6_ASSET_ID;
    try target.storage.deleteFile(allocator, io, assetPath);
    const blockingDirPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ target.dir, assetPath });
    defer allocator.free(blockingDirPath);
    try std.Io.Dir.cwd().createDirPath(io, blockingDirPath);

    const result = try repair(allocator, io, memory.log, target.storage, target.storage, source.storage, target.database.bsonDatabase, target.database.metadataCollection, .{
        .source = source.dir,
    }, null);
    defer freeRepairResult(allocator, &result);

    try std.testing.expect(containsName(result.removed, assetPath));
    try std.testing.expect(containsName(result.unrepaired, assetPath));
    try std.testing.expectEqual(@as(usize, 0), result.repaired.len);
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Error repairing file " ++ assetPath) != null);
}

test "logs a file whose restore fails part way and reports it as unrepaired" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(memory.log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var target = try copyV6(allocator, io);
    defer allocator.free(target.dir);
    defer target.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(target.dir).?);
    var source = try copyV6(allocator, io);
    defer allocator.free(source.dir);
    defer source.deinit(allocator);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(source.dir).?);

    // The source can restore the thumb, but the target has a folder that is not empty where the thumb goes, so writing it fails.
    const thumbPath = "thumb/" ++ V6_ASSET_ID;
    try target.storage.deleteFile(allocator, io, thumbPath);
    const inTheWayPath = try std.fs.path.join(allocator, &.{ target.dir, thumbPath, "in-the-way" });
    defer allocator.free(inTheWayPath);
    try test_files.writeFile(io, inTheWayPath, "in the way");

    const result = try repair(allocator, io, memory.log, target.storage, target.storage, source.storage, target.database.bsonDatabase, target.database.metadataCollection, .{
        .source = source.dir,
    }, null);
    defer freeRepairResult(allocator, &result);

    try std.testing.expect(containsName(result.unrepaired, thumbPath));
    try std.testing.expect(!containsName(result.repaired, thumbPath));
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Error repairing file " ++ thumbPath ++ ": ") != null);
}
