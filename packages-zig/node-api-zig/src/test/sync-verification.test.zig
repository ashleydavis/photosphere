//
// Tests for how a sync checks its copies against the target's own hash.
//

const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const ILog = @import("utils-zig").log.ILog;
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const sync_helpers = @import("sync-test-helpers.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const tree = node_api.tree;
const media_file_database = node_api.media_file_database;
const hash = node_api.hash;
const IStorage = storage_zig.storage.IStorage;
const createStorage = storage_zig.storage_factory.createStorage;
const ICreateStorageResult = storage_zig.storage_factory.ICreateStorageResult;
const BsonDocument = serialization_zig.bson.BsonDocument;
const SpyStorage = sync_helpers.SpyStorage;
const SettableTimestampProvider = sync_helpers.SettableTimestampProvider;
const syncDatabases = node_api.sync.syncDatabases;

//
// The asset the source database holds and the sync has to push.
//
const assetId = "11111111-2222-3333-4444-555555555555";

//
// The bytes of that asset.
//
const assetBytes = "the-bytes-of-a-photo";

//
// A second asset, sorted after the first, so a test can say the sync carried on past a file it
// could not copy.
//
const laterAssetId = "99999999-2222-3333-4444-555555555555";

//
// The bytes of the second asset.
//
const laterAssetBytes = "the-bytes-of-another-photo";

//
// Writes an asset file and records it in the database's merkle tree.
// (This does what writeAsset does for a test, without the write lock.)
//
fn writeAsset(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, rawStorage: IStorage, id: []const u8, contentType: []const u8, buffer: []const u8) !void {
    const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", id });
    defer allocator.free(assetPath);
    var merkleTree = (try tree.loadMerkleTree(allocator, io, log, assetStorage)).?;
    defer merkleTree.deinit(allocator);
    try assetStorage.write(allocator, io, assetPath, contentType, buffer);
    const assetInfo = (try assetStorage.info(allocator, io, assetPath)).?;
    const stream = try assetStorage.readStream(allocator, io, log, assetPath);
    defer stream.destroy(allocator, io);
    const hashedAsset = try hash.computeAssetHash(allocator, stream.reader(), .{
        .contentType = assetInfo.contentType,
        .length = assetInfo.length,
        .lastModified = assetInfo.lastModified,
    });
    // The tree borrows the hash (it did not take ownership of it), so the caller frees it.
    defer allocator.free(hashedAsset.hash);
    merkleTree = try merkle_tree.addItem(allocator, &merkleTree, .{
        .name = assetPath,
        .hash = hashedAsset.hash,
        .length = hashedAsset.length,
        .lastModified = hashedAsset.lastModified,
    });
    const filesImported = media_file_database.getFilesImported(merkleTree.databaseMetadata);
    try merkleTree.databaseMetadata.?.put(allocator, "filesImported", .{ .number = @floatFromInt(filesImported + 1) });
    try tree.saveMerkleTree(allocator, io, log, &merkleTree, assetStorage);
    try tree.stampDatabaseModified(allocator, io, log, assetStorage, rawStorage);
}

//
// Inserts a metadata record and commits it.
//
fn insertRecord(allocator: std.mem.Allocator, io: std.Io, log: ILog, database: media_file_database.IMediaFileDatabase, id: []const u8, origFileName: []const u8) !void {
    var record = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = id },
        },
        .{
            .key = "origFileName",
            .value = .{ .string = origFileName },
        },
        .{
            .key = "contentType",
            .value = .{ .string = "image/jpeg" },
        },
    });
    defer record.deinitFields(allocator);
    try database.metadataCollection.insertOne(io, log, &record, null);
    try database.bsonDatabase.commit(io, log);
}

//
// Builds a source database holding one asset file, and an empty target replicated from it, and
// runs a sync between them with the target wrapped so its storedHash answers can be chosen.
//
// Returns the wrapper, so a test can read what was streamed back out of the target.
//
fn syncOneAsset(allocator: std.mem.Allocator, io: std.Io, log: ILog, workingDir: []const u8, targetHashes: *const std.StringHashMapUnmanaged([]const u8), verifiesWhatItWrites: ?bool, reopenedTargetResult: *ICreateStorageResult) !*SpyStorage {
    const clock = try allocator.create(SettableTimestampProvider);
    clock.* = .{ .current = 1767225600000 }; // 2026-01-01T00:00:00.000Z
    defer allocator.destroy(clock);

    const sourcePath = try std.fs.path.join(allocator, &.{ workingDir, "source" });
    defer allocator.free(sourcePath);
    try std.Io.Dir.cwd().createDirPath(io, sourcePath);
    var source = try createStorage(allocator, io, "", sourcePath, null, null);
    defer source.deinit(allocator);
    var sourceDatabaseUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer sourceDatabaseUuidGenerator.deinit(allocator);
    var sourceDatabase = try media_file_database.createMediaFileDatabase(allocator, source.storage, sourceDatabaseUuidGenerator.interface, clock.timestampProvider());
    defer sourceDatabase.deinit();
    var sourceCreateUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer sourceCreateUuidGenerator.deinit(allocator);
    try media_file_database.createDatabase(allocator, io, log, source.storage, source.rawStorage, sourceCreateUuidGenerator.interface, sourceDatabase.metadataCollection, null);

    try insertRecord(allocator, io, log, sourceDatabase, assetId, "test.jpg");
    try writeAsset(allocator, io, log, source.storage, source.rawStorage, assetId, "image/jpeg", assetBytes);

    try insertRecord(allocator, io, log, sourceDatabase, laterAssetId, "later.jpg");
    try writeAsset(allocator, io, log, source.storage, source.rawStorage, laterAssetId, "image/jpeg", laterAssetBytes);

    // The target is a database of its own, holding nothing, carrying the source's database id so
    // the two are related and a sync between them is allowed.
    //
    // Replicating one would not do: a replica arrives with the source's merkle tree, so it claims
    // to hold every file already and the sync copies nothing. Copying the id across is what
    // `replicate --force` does to a destination whose id does not match.
    const targetPath = try std.fs.path.join(allocator, &.{ workingDir, "target" });
    defer allocator.free(targetPath);
    try std.Io.Dir.cwd().createDirPath(io, targetPath);
    var target = try createStorage(allocator, io, "", targetPath, null, null);
    defer target.deinit(allocator);
    var targetDatabaseUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer targetDatabaseUuidGenerator.deinit(allocator);
    var targetDatabase = try media_file_database.createMediaFileDatabase(allocator, target.storage, targetDatabaseUuidGenerator.interface, clock.timestampProvider());
    defer targetDatabase.deinit();
    var targetCreateUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer targetCreateUuidGenerator.deinit(allocator);
    try media_file_database.createDatabase(allocator, io, log, target.storage, target.rawStorage, targetCreateUuidGenerator.interface, targetDatabase.metadataCollection, null);

    var sourceTree = try tree.loadMerkleTree(allocator, io, log, source.storage);
    defer {
        if (sourceTree) |*loadedTree| {
            loadedTree.deinit(allocator);
        }
    }
    var targetTree = try tree.loadMerkleTree(allocator, io, log, target.storage);
    defer {
        if (targetTree) |*loadedTree| {
            loadedTree.deinit(allocator);
        }
    }
    if (sourceTree == null or targetTree == null) {
        return error.BothDatabasesMustHaveAMerkleTree;
    }
    const sourceId = try allocator.dupe(u8, sourceTree.?.id);
    if (targetTree.?.ownsId) {
        allocator.free(targetTree.?.id);
    }
    targetTree.?.id = sourceId;
    targetTree.?.ownsId = true;
    try tree.saveMerkleTree(allocator, io, log, &targetTree.?, target.storage);

    var reopenedSource = try createStorage(allocator, io, "", sourcePath, null, null);
    defer reopenedSource.deinit(allocator);
    var reopenedSourceUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer reopenedSourceUuidGenerator.deinit(allocator);
    var reopenedSourceDatabase = try media_file_database.createMediaFileDatabase(allocator, reopenedSource.storage, reopenedSourceUuidGenerator.interface, clock.timestampProvider());
    defer reopenedSourceDatabase.deinit();
    reopenedTargetResult.* = try createStorage(allocator, io, "", targetPath, null, null);
    const wrappedTarget = try allocator.create(SpyStorage);
    wrappedTarget.* = .{
        .allocator = allocator,
        .inner = reopenedTargetResult.storage,
        .hashes = targetHashes,
        .verifiesWhatItWrites = verifiesWhatItWrites,
    };
    var reopenedTargetUuidGenerator = try sync_helpers.testUuidGenerator(allocator);
    defer reopenedTargetUuidGenerator.deinit(allocator);
    var reopenedTargetDatabase = try media_file_database.createMediaFileDatabase(allocator, wrappedTarget.storage(), reopenedTargetUuidGenerator.interface, clock.timestampProvider());
    defer reopenedTargetDatabase.deinit();

    _ = try syncDatabases(
        allocator,
        io,
        log,
        reopenedSource.storage,
        reopenedSource.rawStorage,
        reopenedSourceDatabase.bsonDatabase,
        wrappedTarget.storage(),
        reopenedTargetResult.rawStorage,
        reopenedTargetDatabase.bsonDatabase,
        "session-sync",
        null,
    );

    return wrappedTarget;
}

//
// The path of an asset's file.
//
fn assetPathOf(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    return storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", id });
}

test "a target that knows its own hash is not read back" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-verify");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // Reading every copied file back is what made syncing a mobile's library unusable: the file
    // crosses the network twice and is hashed in software.
    var hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var keyIterator = hashes.keyIterator();
        while (keyIterator.next()) |key| {
            allocator.free(key.*);
        }
        var valueIterator = hashes.valueIterator();
        while (valueIterator.next()) |value| {
            allocator.free(value.*);
        }
        hashes.deinit(allocator);
    }
    try hashes.put(allocator, try assetPathOf(allocator, assetId), try sync_helpers.hashOf(allocator, assetBytes));

    var reopenedTarget: ICreateStorageResult = undefined;
    const target = try syncOneAsset(allocator, io, log, workingDir, &hashes, null, &reopenedTarget);
    defer {
        target.deinit(allocator);
        allocator.destroy(target);
    }
    defer reopenedTarget.deinit(allocator);

    const assetPath = try assetPathOf(allocator, assetId);
    defer allocator.free(assetPath);

    // Said first, because "it was not read back" is true of a file that was never copied at all.
    try std.testing.expect(try target.storage().fileExists(allocator, io, assetPath));
    try std.testing.expect(!target.wasReadBack(assetPath));
}

test "a store that checked the bytes as it wrote them is not asked for its stored hash" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-verify");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // The store checked the copy as it wrote it, so the sync does not ask it for its own hash
    // afterwards. It asks once for the stored size and modified time the target tree records.
    const hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    var reopenedTarget: ICreateStorageResult = undefined;
    const target = try syncOneAsset(allocator, io, log, workingDir, &hashes, true, &reopenedTarget);
    defer {
        target.deinit(allocator);
        allocator.destroy(target);
    }
    defer reopenedTarget.deinit(allocator);

    const assetPath = try assetPathOf(allocator, assetId);
    defer allocator.free(assetPath);

    try std.testing.expect(try target.storage().fileExists(allocator, io, assetPath));
    var timesAskedAboutAsset: u32 = 0;
    for (target.askedAbout.items) |path| {
        if (std.mem.eql(u8, path, assetPath)) {
            timesAskedAboutAsset += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 1), timesAskedAboutAsset);
}

test "the hash the sync already has goes up with the file" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-verify");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // Nothing should have to compute it. The AWS SDK asked to checksum a body hashes it in
    // software, which is slow enough on a mobile that one large video held the upload for a
    // very long time with no byte reaching the server. The merkle tree is made of these hashes, so the sync already has it.
    const hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    var reopenedTarget: ICreateStorageResult = undefined;
    const target = try syncOneAsset(allocator, io, log, workingDir, &hashes, null, &reopenedTarget);
    defer {
        target.deinit(allocator);
        allocator.destroy(target);
    }
    defer reopenedTarget.deinit(allocator);

    const expectedHash = try sync_helpers.hashOf(allocator, assetBytes);
    defer allocator.free(expectedHash);
    const assetPath = try assetPathOf(allocator, assetId);
    defer allocator.free(assetPath);

    try std.testing.expectEqualSlices(u8, expectedHash, target.hashesWrittenWith.get(assetPath).?);
}

test "a target that does not know its own hash is checked by length, not read back" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-verify");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // Reading a file back to hash it is what made syncing a mobile's library impossible: each file
    // crossed the network twice and was hashed in software, which is slow. `psi verify` is the deep check.
    const hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    var reopenedTarget: ICreateStorageResult = undefined;
    const target = try syncOneAsset(allocator, io, log, workingDir, &hashes, null, &reopenedTarget);
    defer {
        target.deinit(allocator);
        allocator.destroy(target);
    }
    defer reopenedTarget.deinit(allocator);

    const assetPath = try assetPathOf(allocator, assetId);
    defer allocator.free(assetPath);

    try std.testing.expect(try target.storage().fileExists(allocator, io, assetPath));
    try std.testing.expect(!target.wasReadBack(assetPath));
}

test "a file that will not copy is left behind and the rest of the library still goes" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const log = memory.log;
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "psphere-sync-verify");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // The rest of the library has nothing to do with the bad file, and abandoning the pass on it
    // means everything after it in the tree never goes anywhere: measured on a Pixel 6 against a
    // real library, one video the server kept refusing held up all 2,292 assets, pass after pass.
    var hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var keyIterator = hashes.keyIterator();
        while (keyIterator.next()) |key| {
            allocator.free(key.*);
        }
        var valueIterator = hashes.valueIterator();
        while (valueIterator.next()) |value| {
            allocator.free(value.*);
        }
        hashes.deinit(allocator);
    }
    try hashes.put(allocator, try assetPathOf(allocator, assetId), try allocator.dupe(u8, &([_]u8{9} ** 32)));
    try hashes.put(allocator, try assetPathOf(allocator, laterAssetId), try sync_helpers.hashOf(allocator, laterAssetBytes));

    var reopenedTarget: ICreateStorageResult = undefined;
    const target = try syncOneAsset(allocator, io, log, workingDir, &hashes, null, &reopenedTarget);
    defer {
        target.deinit(allocator);
        allocator.destroy(target);
    }
    defer reopenedTarget.deinit(allocator);

    const laterAssetPath = try assetPathOf(allocator, laterAssetId);
    defer allocator.free(laterAssetPath);

    try std.testing.expect(try target.storage().fileExists(allocator, io, laterAssetPath));
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "Try syncing again to pick up 1 file that failed to copy") != null);
}
