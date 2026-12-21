//
// Tests for the lengths a push hands over.
//
// A database that is encrypted at rest holds ciphertext and reads out plaintext, and the plaintext's
// length cannot be worked back out of the ciphertext's, so the store says it cannot say. Taking the
// stored size instead and handing it over as the length of the stream made the target declare a
// Content-Length it then fell short of by the encryption's overhead. Measured on a Pixel 6 pushing to
// MinIO on the same LAN, S3 waited thirty seconds for a remainder that was never coming and refused
// every file with "A timeout occurred while trying to lock a resource, please reduce your request
// rate", three attempts each, and the sync copied nothing at all for as long as it was left running.
//

const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const merkle_tree_zig = @import("merkle-tree-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const SpyStorage = sync_helpers.SpyStorage;
const merkle_tree = merkle_tree_zig.merkle_tree;
const IStorage = @import("storage-zig").storage.IStorage;
const BsonDocument = @import("serialization-zig").bson.BsonDocument;
const pushFiles = node_api.sync.pushFiles;

//
// The id of the test databases.
//
const dbId = "7c3d4e5f-8a9b-4c0d-9e1f-2a3b4c5d6e7f";

//
// How much longer the stored file is than what the database holds, as the encrypted format makes it.
//
const ENCRYPTION_OVERHEAD = 576;

//
// The file the tests push.
//
const fileName = "asset/one.jpg";

//
// Fills a storage with the given files and a merkle tree describing exactly them, under the lengths
// the store reports, which is what every import records.
//
fn fillDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, fileNames: []const []const u8) !void {
    var tree = merkle_tree.createTree(dbId);
    defer tree.deinit(allocator);
    // The hashes the tree borrows from, which its deinit does not free.
    var hashes: std.ArrayList([]const u8) = .empty;
    defer {
        for (hashes.items) |hash| {
            allocator.free(hash);
        }
        hashes.deinit(allocator);
    }
    for (fileNames) |name| {
        try storage.write(allocator, io, name, "image/jpeg", name);
        const info = (try storage.info(allocator, io, name)).?;
        const hash = try sync_helpers.hashOf(allocator, name);
        try hashes.append(allocator, hash);
        tree = try merkle_tree.addItem(allocator, &tree, .{
            .name = name,
            .hash = hash,
            .length = info.length,
            .lastModified = 1767225600000, // 2026-01-01T00:00:00.000Z
        });
    }
    var databaseMetadata: BsonDocument = .empty;
    try databaseMetadata.put(allocator, "filesImported", .{ .number = @floatFromInt(fileNames.len) });
    tree.databaseMetadata = databaseMetadata;
    tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
    tree.dirty = false;
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &tree, storage, "FTRE");
}

test "a source that cannot say how long it reads has no length declared for it" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var sourceStore = MemoryStorage.init(allocator);
    defer sourceStore.deinit(allocator);
    var source: SpyStorage = .{ .allocator = allocator, .inner = sourceStore.asStorage(), .infoLengthOverhead = ENCRYPTION_OVERHEAD, .readableLengthUnknown = true };
    defer source.deinit(allocator);
    try fillDatabase(allocator, io, log, source.storage(), &.{fileName});

    var targetStore = MemoryStorage.init(allocator);
    defer targetStore.deinit(allocator);
    var target: SpyStorage = .{ .allocator = allocator, .inner = targetStore.asStorage() };
    defer target.deinit(allocator);
    try fillDatabase(allocator, io, log, target.storage(), &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage(), target.storage(), bsonDatabase.database, source.storage(), target.storage(), false);

    try std.testing.expect(target.declaredLengths.contains(fileName));
    try std.testing.expectEqual(@as(?u64, null), target.declaredLengths.get(fileName).?);
}

test "a source that reads out what it stores has its own length declared for it" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try fillDatabase(allocator, io, log, source.asStorage(), &.{fileName});

    var targetStore = MemoryStorage.init(allocator);
    defer targetStore.deinit(allocator);
    var target: SpyStorage = .{ .allocator = allocator, .inner = targetStore.asStorage() };
    defer target.deinit(allocator);
    try fillDatabase(allocator, io, log, target.storage(), &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.asStorage(), target.storage(), bsonDatabase.database, source.asStorage(), target.storage(), false);

    try std.testing.expectEqual(@as(?u64, fileName.len), target.declaredLengths.get(fileName).?);
}

test "the target's tree records the target storage's length, so the file is not copied again" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var sourceStore = MemoryStorage.init(allocator);
    defer sourceStore.deinit(allocator);
    var source: SpyStorage = .{ .allocator = allocator, .inner = sourceStore.asStorage(), .infoLengthOverhead = ENCRYPTION_OVERHEAD, .readableLengthUnknown = true };
    defer source.deinit(allocator);
    try fillDatabase(allocator, io, log, source.storage(), &.{fileName});

    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try fillDatabase(allocator, io, log, target.asStorage(), &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.asStorage());
    defer bsonDatabase.deinit(allocator);
    const sourceContentStorage = source.storage();
    const targetContentStorage = target.asStorage();
    try pushFiles(allocator, io, log, source.storage(), target.asStorage(), bsonDatabase.database, sourceContentStorage, targetContentStorage, false);

    var targetTree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", target.asStorage(), "FTRE")).?;
    defer targetTree.deinit(allocator);
    const targetEntry = (try merkle_tree.getItemInfo(&targetTree, fileName)).?;
    const targetInfo = (try target.asStorage().info(allocator, io, fileName)).?;
    defer targetInfo.deinit(allocator);
    try std.testing.expectEqual(targetInfo.length, targetEntry.length);
    try std.testing.expectEqual(targetInfo.lastModified, targetEntry.lastModified);

    const readsAfterFirstPush = source.readStreamPaths.items.len;
    try pushFiles(allocator, io, log, source.storage(), target.asStorage(), bsonDatabase.database, sourceContentStorage, targetContentStorage, false);
    try std.testing.expectEqual(readsAfterFirstPush, source.readStreamPaths.items.len);

    var targetTreeAfterSecondPush = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", target.asStorage(), "FTRE")).?;
    defer targetTreeAfterSecondPush.deinit(allocator);
    const targetEntryAfterSecondPush = (try merkle_tree.getItemInfo(&targetTreeAfterSecondPush, fileName)).?;
    try std.testing.expectEqual(targetEntry.length, targetEntryAfterSecondPush.length);
    try std.testing.expectEqual(targetEntry.lastModified, targetEntryAfterSecondPush.lastModified);
}
