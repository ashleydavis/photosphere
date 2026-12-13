//
// Tests for a metadata edit reaching the origin through a sync.
//

const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const sync_helpers = @import("sync-test-helpers.zig");
const tree = node_api.tree;
const media_file_database = node_api.media_file_database;
const createStorage = storage_zig.storage_factory.createStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const SettableTimestampProvider = sync_helpers.SettableTimestampProvider;
const syncDatabases = node_api.sync.syncDatabases;
const replicate = node_api.replicate.replicate;
const deinitReplicationResult = node_api.replicate.deinitReplicationResult;

//
// The asset whose description is edited.
//
const assetId = "11111111-2222-3333-4444-555555555555";

//
// Builds a database at the given directory holding one metadata record, and returns its path.
// `originDescription` is the description the record is created with. Passing null leaves the
// field off the record entirely; passing "" is what the real add path does, because
// the upload asset task writes `description: ""` on every asset it imports without one. The
// two are not interchangeable in a merge: an absent field loses to any present one outright,
// while an empty string is a value that competes on its timestamp like any other.
//
fn makeOriginDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, workingDir: []const u8, clock: *SettableTimestampProvider, originDescription: ?[]const u8) ![]const u8 {
    const originPath = try std.fs.path.join(allocator, &.{ workingDir, "origin" });
    try std.Io.Dir.cwd().createDirPath(io, originPath);

    var uuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer uuidGenerator.deinit(allocator);
    var created = try createStorage(allocator, io, "", originPath, null, null);
    defer created.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, created.storage, uuidGenerator.interface, clock.timestampProvider());
    defer database.deinit();
    try media_file_database.createDatabase(allocator, io, log, created.storage, created.rawStorage, uuidGenerator.interface, database.metadataCollection, null);

    var originRecord = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = assetId },
        },
        .{
            .key = "origFileName",
            .value = .{ .string = "test.jpg" },
        },
        .{
            .key = "contentType",
            .value = .{ .string = "image/jpeg" },
        },
    });
    defer originRecord.deinitFields(allocator);
    // A nested document, as real assets carry, so the sync merges it recursively and the merged record must free it.
    var nestedProperties = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "camera",
            .value = .{ .string = "x100" },
        },
    });
    defer nestedProperties.deinitFields(allocator);
    try originRecord.put(allocator, "properties", .{ .document = nestedProperties });
    if (originDescription) |description| {
        try originRecord.put(allocator, "description", .{ .string = description });
    }

    try database.metadataCollection.insertOne(io, log, &originRecord, null);
    try database.bsonDatabase.commit(io, log);

    return originPath;
}

//
// Applies a "set" op to a record of the metadata collection of the database at a path.
// (This is what applyDatabaseOps does for a "set" op on the metadata collection.)
//
fn applySetOp(allocator: std.mem.Allocator, io: std.Io, log: ILog, clock: *SettableTimestampProvider, databasePath: []const u8, recordId: []const u8, fields: BsonDocument) !void {
    var created = try createStorage(allocator, io, "", databasePath, null, null);
    defer created.deinit(allocator);
    var assetStorage = try media_file_database.openLazyOriginStorageOwned(allocator, io, log, "", created.storage, created.rawStorage, null);
    defer assetStorage.deinit(allocator);
    const storage = assetStorage.storage;
    var databaseUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer databaseUuidGenerator.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, storage, databaseUuidGenerator.interface, clock.timestampProvider());
    defer database.deinit();
    try media_file_database.loadSortIndexes(allocator, log, storage, database.metadataCollection);

    if (!try api.write_lock.acquireWriteLock(allocator, io, log, created.rawStorage, "session-edit", 3)) {
        return error.FailedToAcquireWriteLock;
    }
    _ = try database.metadataCollection.updateOne(io, log, recordId, fields, .{ .upsert = true });
    try database.bsonDatabase.commit(io, log);
    try tree.stampDatabaseModified(allocator, io, log, storage, created.rawStorage);
    try api.write_lock.releaseWriteLock(allocator, io, log, created.rawStorage);
}

//
// Runs the whole journey and returns what the origin ends up holding as the description:
// build an origin, replicate it, edit the replica as applyDatabaseOps does, sync back up, then
// reopen the origin from disk. `editClockOffsetMs` shifts the clock the edit is stamped with, so
// a device running behind the machine that wrote the origin can be expressed directly.
// `originDescription` is what the origin's record holds before the edit.
//
fn runEditAndSync(allocator: std.mem.Allocator, io: std.Io, log: ILog, workingDir: []const u8, partial: bool, editClockOffsetMs: i64, originDescription: ?[]const u8) !?[]const u8 {
    // The origin is written first, so its record carries the earlier timestamp.
    const clock = try allocator.create(SettableTimestampProvider);
    clock.* = .{ .current = 1767225600000 }; // 2026-01-01T00:00:00.000Z
    defer allocator.destroy(clock);
    const originPath = try makeOriginDatabase(allocator, io, log, workingDir, clock, originDescription);
    defer allocator.free(originPath);

    // The replica, exactly as the app makes it: a replicate of the origin, which records the
    // origin path in the replica's own config.
    const replicaPath = try std.fs.path.join(allocator, &.{ workingDir, "replica" });
    defer allocator.free(replicaPath);
    var sourceForReplicate = try createStorage(allocator, io, "", originPath, null, null);
    defer sourceForReplicate.deinit(allocator);
    var sourceDbForReplicateUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer sourceDbForReplicateUuidGenerator.deinit(allocator);
    var sourceDbForReplicate = try media_file_database.createMediaFileDatabase(allocator, sourceForReplicate.storage, sourceDbForReplicateUuidGenerator.interface, clock.timestampProvider());
    defer sourceDbForReplicate.deinit();
    var destForReplicate = try createStorage(allocator, io, "", replicaPath, null, null);
    defer destForReplicate.deinit(allocator);
    var replicateUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer replicateUuidGenerator.deinit(allocator);
    var replicationResult = try replicate(
        allocator,
        io,
        log,
        originPath,
        sourceForReplicate.storage,
        sourceDbForReplicate.bsonDatabase,
        replicateUuidGenerator.interface,
        clock.timestampProvider(),
        destForReplicate.storage,
        destForReplicate.rawStorage,
        .{ .partial = partial },
        null,
    );
    defer deinitReplicationResult(allocator, &replicationResult);

    // The edit happens after the origin was written, so on a last-write-wins merge it must win,
    // unless the caller has asked for a clock far enough behind to change that.
    clock.advance(60_000 + editClockOffsetMs);

    var editFields = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "description",
            .value = .{ .string = "Edited on the replica" },
        },
    });
    defer editFields.deinitFields(allocator);
    try applySetOp(allocator, io, log, clock, replicaPath, assetId, editFields);

    // Sync the replica up to its origin, the way syncDatabaseHandler does: source is the local
    // replica, target is the origin.
    var replicaStorage = try createStorage(allocator, io, "", replicaPath, null, null);
    defer replicaStorage.deinit(allocator);
    var originStorage = try createStorage(allocator, io, "", originPath, null, null);
    defer originStorage.deinit(allocator);
    var replicaDbUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer replicaDbUuidGenerator.deinit(allocator);
    var replicaDb = try media_file_database.createMediaFileDatabase(allocator, replicaStorage.storage, replicaDbUuidGenerator.interface, clock.timestampProvider());
    defer replicaDb.deinit();
    var originDbUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer originDbUuidGenerator.deinit(allocator);
    var originDb = try media_file_database.createMediaFileDatabase(allocator, originStorage.storage, originDbUuidGenerator.interface, clock.timestampProvider());
    defer originDb.deinit();

    const result = try syncDatabases(
        allocator,
        io,
        log,
        replicaStorage.storage,
        replicaStorage.rawStorage,
        replicaDb.bsonDatabase,
        originStorage.storage,
        originStorage.rawStorage,
        originDb.bsonDatabase,
        "session-sync",
        null,
    );

    try std.testing.expectEqual(true, result.synced);

    // Read the origin back from disk with a database of its own, so this cannot pass on anything
    // the sync left cached in memory.
    var verifyStorage = try createStorage(allocator, io, "", originPath, null, null);
    defer verifyStorage.deinit(allocator);
    var verifyDbUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer verifyDbUuidGenerator.deinit(allocator);
    var verifyDb = try media_file_database.createMediaFileDatabase(allocator, verifyStorage.storage, verifyDbUuidGenerator.interface, clock.timestampProvider());
    defer verifyDb.deinit();
    var originRecord = (try verifyDb.metadataCollection.getOne(io, log, assetId)) orelse {
        return null;
    };
    defer originRecord.deinitFields(allocator);

    const description = originRecord.get("description") orelse {
        return null;
    };
    return try allocator.dupe(u8, description.string);
}

//
// Runs the journey in a fresh working directory and checks the edit reached the origin.
//
fn expectEditReachesTheOrigin(log: ILog, partial: bool, editClockOffsetMs: i64, originDescription: ?[]const u8) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-edit");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    const description = try runEditAndSync(allocator, io, log, workingDir, partial, editClockOffsetMs, originDescription);
    defer {
        if (description) |text| {
            allocator.free(text);
        }
    }
    try std.testing.expectEqualStrings("Edited on the replica", description.?);
}

test "a description set on a full replica reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try expectEditReachesTheOrigin(log, false, 0, null);
}

test "a description set on a partial replica reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try expectEditReachesTheOrigin(log, true, 0, null);
}

test "a description set on a device whose clock is behind still reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    // The emulator the mobile suite runs on was measured 30 seconds behind the host that wrote
    // the origin. The edit is made a minute after the origin, so even 30 seconds behind it is
    // still the later write and must win.
    try expectEditReachesTheOrigin(log, true, -30_000, null);
}

test "a description set on a device whose clock is far behind still reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    // The failure this guards against is silent: last-write-wins compares timestamps taken from
    // two different machines' clocks, so a device far enough behind loses an edit it genuinely
    // made later, and the sync still reports that it pushed changes.
    try expectEditReachesTheOrigin(log, true, -600_000, null);
}

// The four cases above all leave the description off the origin record, and an absent field wins
// nothing and loses nothing: mergeValues returns the other side outright when one value is
// undefined, before it compares timestamps at all. That is why they passed while smoke test 45
// failed. Every asset the real import path writes carries `description: ""`
// (the upload asset task), which is a value, not an absence, so it competes on its timestamp.
// These are the cases test 45 actually exercises.

test "a description set over an empty one reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try expectEditReachesTheOrigin(log, true, 0, "");
}

test "a description set over an empty one on a device whose clock is behind reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    try expectEditReachesTheOrigin(log, true, -30_000, "");
}

test "a description set over an empty one on a device whose clock is far behind reaches the origin" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    // This is smoke test 45's failure, reproduced on the host in a second. The device edits the
    // description a minute after the origin was written, but its clock is far enough behind that
    // the edit is stamped earlier than the origin's record, so the origin's empty string wins and
    // the edit is dropped. The sync still reports that it pushed changes, so nothing fails loudly.
    try expectEditReachesTheOrigin(log, true, -600_000, "");
}
