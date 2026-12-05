const std = @import("std");
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const fixtures = @import("fixtures.zig");
const test_clock = @import("test-clock.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const bson = serialization_zig.bson;
const merkle_tree = bdb.merkle_tree;
const IInternalRecord = bdb.shard.IInternalRecord;

const io = std.testing.io;

//
// Generates tree ids.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

test "hashRecord matches the golden hashes for the synthetic records" {
    const allocator = std.testing.allocator;
    const parsed = try fixtures.readJsonFixture(allocator, io, "hash-records.json");
    defer parsed.deinit();
    const fixture = parsed.value;
    const decoder = std.base64.standard.Decoder;
    for (fixture.object.get("synthetic").?.array.items) |item| {
        const encoded = item.object.get("bson").?.string;
        const bsonBytes = try allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
        defer allocator.free(bsonBytes);
        try decoder.decode(bsonBytes, encoded);
        var fields = try bson.deserialize(allocator, bsonBytes);
        defer fields.deinit(allocator);
        const hashedItem = try merkle_tree.hashRecord(allocator, io, "00000000-0000-4000-8000-000000000000", fields);
        defer allocator.free(hashedItem.hash);
        const hashHex = std.fmt.bytesToHex(hashedItem.hash[0..32].*, .lower);
        std.testing.expectEqualStrings(item.object.get("hash").?.string, &hashHex) catch |err| {
            std.debug.print("synthetic record: {s}\n", .{item.object.get("name").?.string});
            return err;
        };
        try std.testing.expectEqual(@as(u64, @intCast(item.object.get("length").?.integer)), hashedItem.length);
        try std.testing.expectEqualStrings("00000000-0000-4000-8000-000000000000", hashedItem.name);
    }
}

test "hashRecord matches the hashes stored for every test database record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const parsed = try fixtures.readJsonFixture(allocator, io, "hash-records.json");
    defer parsed.deinit();
    const fixture = parsed.value;
    var currentDatabase: []const u8 = "";
    var records: std.StringHashMapUnmanaged(IInternalRecord) = .empty;
    defer records.deinit(allocator);
    // The storage and database the records came from, kept alive while their records and ids are in the map.
    var storageHandle: ?*MemoryStorage = null;
    defer if (storageHandle) |storage| {
        storage.deinit(allocator);
        allocator.destroy(storage);
    };
    var databaseHandle: ?*bdb.database.BsonDatabase = null;
    defer if (databaseHandle) |handle| handle.deinit();
    for (fixture.object.get("real").?.array.items) |item| {
        const databaseName = item.object.get("database").?.string;
        if (!std.mem.eql(u8, databaseName, currentDatabase)) {
            currentDatabase = databaseName;
            records.deinit(allocator);
            records = .empty;
            if (databaseHandle) |handle| {
                handle.deinit();
                databaseHandle = null;
            }
            if (storageHandle) |storage| {
                storage.deinit(allocator);
                allocator.destroy(storage);
                storageHandle = null;
            }
            const storage = try allocator.create(MemoryStorage);
            storage.* = MemoryStorage.init(allocator);
            storageHandle = storage;
            const databaseDirectory = try std.fs.path.join(allocator, &.{ fixtures.TEST_DBS_DIR, databaseName, ".db", "bson" });
            defer allocator.free(databaseDirectory);
            try storage.loadDirectory(io, databaseDirectory, ".db/bson");
            const database = try bdb.database.BsonDatabase.init(allocator, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
            databaseHandle = database;
            const collection = try database.collection("metadata");
            var iterator = collection.iterateRecords();
            while (try iterator.next(io, log)) |record| {
                try records.put(allocator, record._id, record);
            }
        }
        const record = records.get(item.object.get("id").?.string).?;
        const hashedItem = try merkle_tree.hashRecord(allocator, io, record._id, record.fields);
        defer allocator.free(hashedItem.hash);
        const hashHex = std.fmt.bytesToHex(hashedItem.hash[0..32].*, .lower);
        try std.testing.expectEqualStrings(item.object.get("hash").?.string, &hashHex);
        try std.testing.expectEqual(@as(u64, @intCast(item.object.get("length").?.integer)), hashedItem.length);
    }
}

test "buildShardMerkleTree adds a leaf per record" {
    const allocator = std.testing.allocator;
    var records = [_]IInternalRecord{
        .{ ._id = "123e4567-e89b-12d3-a456-426614174000", .fields = try bson.BsonDocument.fromFields(allocator, &.{.{ .key = "a", .value = .{ .number = 1 } }}), .metadata = .empty },
        .{ ._id = "aabbccdd-1122-3344-5566-778899aabbcc", .fields = try bson.BsonDocument.fromFields(allocator, &.{.{ .key = "a", .value = .{ .number = 2 } }}), .metadata = .empty },
    };
    defer {
        for (&records) |*record| {
            record.fields.deinitFields(allocator);
        }
    }
    var tree = try merkle_tree.buildShardMerkleTree(allocator, io, &records, test_uuid_generator.uuidGenerator());
    defer tree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), tree.sort.?.leafCount);
    try std.testing.expect(tree.dirty);
    var empty = try merkle_tree.buildShardMerkleTree(allocator, io, &.{}, test_uuid_generator.uuidGenerator());
    defer empty.deinit(allocator);
    try std.testing.expect(empty.sort == null);
}

test "shard, collection and database merkle trees save, load and delete at the v6 paths" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var records = [_]IInternalRecord{
        .{ ._id = "123e4567-e89b-12d3-a456-426614174000", .fields = try bson.BsonDocument.fromFields(allocator, &.{.{ .key = "a", .value = .{ .number = 1 } }}), .metadata = .empty },
    };
    defer {
        for (&records) |*record| {
            record.fields.deinitFields(allocator);
        }
    }
    var tree = try merkle_tree.buildShardMerkleTree(allocator, io, &records, test_uuid_generator.uuidGenerator());
    defer tree.deinit(allocator);

    try merkle_tree.saveShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", "7", &tree);
    try std.testing.expect(!tree.dirty);
    try std.testing.expect(storage.getFile(".db/bson/collections/metadata/shards/7.dat") != null);
    var loadedShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", "7")).?;
    defer loadedShardTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, tree.merkle.?.hash, loadedShardTree.merkle.?.hash);
    try merkle_tree.deleteShardMerkleTree(allocator, io, storage.asStorage(), ".db/bson", "metadata", "7");
    try std.testing.expect((try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", "7")) == null);

    try merkle_tree.saveCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", &tree);
    try std.testing.expect(storage.getFile(".db/bson/collections/metadata/collection.dat") != null);
    var loadedCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer loadedCollectionTree.deinit(allocator);
    try merkle_tree.deleteCollectionMerkleTree(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    try std.testing.expect((try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")) == null);

    try merkle_tree.saveDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", &tree);
    const databaseFile = storage.getFile(".db/bson/db.dat").?;
    try std.testing.expectEqualStrings("BDBT", databaseFile[4..8]);
    var loadedDatabaseTree = (try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer loadedDatabaseTree.deinit(allocator);
    try merkle_tree.deleteDatabaseMerkleTree(allocator, io, storage.asStorage(), ".db/bson");
    try std.testing.expect((try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson")) == null);
}

test "loadDatabaseMerkleTree loads the tree stored for the v6 test database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/v6/.db/bson", ".db/bson");
    var databaseTree = (try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer databaseTree.deinit(allocator);
    var collectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer collectionTree.deinit(allocator);
    var shardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", "96")).?;
    defer shardTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), databaseTree.sort.?.leafCount);
    try std.testing.expectEqualSlices(u8, collectionTree.merkle.?.hash, databaseTree.sort.?.contentHash.?);
    try std.testing.expectEqualSlices(u8, shardTree.merkle.?.hash, collectionTree.sort.?.contentHash.?);
}

test "getDatabaseRootHash returns the root hash of the database merkle tree, or undefined when there is none" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try std.testing.expect((try merkle_tree.getDatabaseRootHash(allocator, io, log, storage.asStorage(), ".db/bson")) == null);

    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/v6/.db/bson", ".db/bson");
    var databaseTree = (try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer databaseTree.deinit(allocator);
    const rootHash = (try merkle_tree.getDatabaseRootHash(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer allocator.free(rootHash);
    try std.testing.expectEqualSlices(u8, databaseTree.merkle.?.hash, rootHash);
}

//
// The state of a merkle tree update test.
//
const UpdateFixture = struct {
    // The storage the database writes to.
    storage: *MemoryStorage,

    // The database under test.
    database: *bdb.database.BsonDatabase,

    // The "test" collection of the database.
    collection: *bdb.collection.BsonCollection,
};

//
// Creates the database and collection of a merkle tree update test.
//
fn newUpdateFixture(allocator: std.mem.Allocator) !UpdateFixture {
    const storage = try allocator.create(MemoryStorage);
    storage.* = MemoryStorage.init(allocator);
    const database = try bdb.database.BsonDatabase.init(allocator, storage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
    return .{
        .storage = storage,
        .database = database,
        .collection = try database.collection("test"),
    };
}

//
// Builds the `{ _id, name, age }` record the merkle tree update tests insert.
//
fn makePerson(allocator: std.mem.Allocator, recordId: []const u8, name: []const u8, age: f64) !bson.BsonDocument {
    var record: bson.BsonDocument = .empty;
    try record.put(allocator, "_id", .{ .string = recordId });
    try record.put(allocator, "name", .{ .string = name });
    try record.put(allocator, "age", .{ .number = age });
    return record;
}

test "insertOne should update shard, collection, and database merkle trees" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const fixture = try newUpdateFixture(allocator);
    defer {
        fixture.storage.deinit(allocator);
        allocator.destroy(fixture.storage);
    }
    defer fixture.database.deinit();
    const recordId = try test_uuid_generator.uuidGenerator().generate(allocator, io);
    defer allocator.free(recordId);
    var record = try makePerson(allocator, recordId, "John", 30);
    defer record.deinitFields(allocator);
    try fixture.collection.insertOne(io, log, &record, null);
    try fixture.database.commit(io, log);

    // Determine which shard the record went to (v6: collection dir = collections/test)
    const shardIds = try merkle_tree.listShards(allocator, io, fixture.storage.asStorage(), "", "test");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    try std.testing.expect(shardIds.len > 0);
    const shardId = shardIds[0];

    // Check shard merkle tree exists
    var shardTree = try merkle_tree.loadShardMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test", shardId);
    defer if (shardTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(shardTree != null);
    try std.testing.expect(shardTree.?.merkle != null);
    try std.testing.expect(shardTree.?.sort != null);

    // Check collection merkle tree exists
    var collectionTree = try merkle_tree.loadCollectionMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test");
    defer if (collectionTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(collectionTree != null);
    try std.testing.expect(collectionTree.?.merkle != null);

    // Check database merkle tree exists
    var databaseTree = try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, fixture.storage.asStorage(), "");
    defer if (databaseTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(databaseTree != null);
}

test "updateOne should update shard, collection, and database merkle trees" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const fixture = try newUpdateFixture(allocator);
    defer {
        fixture.storage.deinit(allocator);
        allocator.destroy(fixture.storage);
    }
    defer fixture.database.deinit();
    const recordId = try test_uuid_generator.uuidGenerator().generate(allocator, io);
    defer allocator.free(recordId);

    // Insert initial record
    var record = try makePerson(allocator, recordId, "John", 30);
    defer record.deinitFields(allocator);
    try fixture.collection.insertOne(io, log, &record, null);
    try fixture.database.commit(io, log);

    // Determine which shard the record went to
    const shardIds = try merkle_tree.listShards(allocator, io, fixture.storage.asStorage(), "", "test");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    try std.testing.expect(shardIds.len > 0);
    const shardId = shardIds[0];

    // Get initial shard tree hash
    var initialShardTree = try merkle_tree.loadShardMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test", shardId);
    defer if (initialShardTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(initialShardTree != null);
    try std.testing.expect(initialShardTree.?.merkle != null);
    const initialShardHash = initialShardTree.?.merkle.?.hash;

    // Update the record
    var updates: bson.BsonDocument = .empty;
    defer updates.deinitFields(allocator);
    try updates.put(allocator, "name", .{ .string = "Jane" });
    try updates.put(allocator, "age", .{ .number = 31 });
    _ = try fixture.collection.updateOne(io, log, recordId, updates, .{});
    try fixture.database.commit(io, log);

    // Get updated shard tree hash
    var updatedShardTree = try merkle_tree.loadShardMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test", shardId);
    defer if (updatedShardTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(updatedShardTree != null);
    try std.testing.expect(updatedShardTree.?.merkle != null);
    const updatedShardHash = updatedShardTree.?.merkle.?.hash;

    // The shard tree hash should have changed
    try std.testing.expect(!std.mem.eql(u8, initialShardHash, updatedShardHash));

    // Collection tree should also be updated
    var collectionTree = try merkle_tree.loadCollectionMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test");
    defer if (collectionTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(collectionTree != null);
    try std.testing.expect(collectionTree.?.merkle != null);
}

test "deleteOne should update shard, collection, and database merkle trees" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const fixture = try newUpdateFixture(allocator);
    defer {
        fixture.storage.deinit(allocator);
        allocator.destroy(fixture.storage);
    }
    defer fixture.database.deinit();
    const recordId = try test_uuid_generator.uuidGenerator().generate(allocator, io);
    defer allocator.free(recordId);

    // Insert initial record
    var record = try makePerson(allocator, recordId, "John", 30);
    defer record.deinitFields(allocator);
    try fixture.collection.insertOne(io, log, &record, null);
    try fixture.database.commit(io, log);

    // Determine which shard the record went to
    const shardIds = try merkle_tree.listShards(allocator, io, fixture.storage.asStorage(), "", "test");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    try std.testing.expect(shardIds.len > 0);
    const shardId = shardIds[0];

    // Get initial shard tree
    var initialShardTree = try merkle_tree.loadShardMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test", shardId);
    defer if (initialShardTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(initialShardTree != null);
    try std.testing.expect(initialShardTree.?.sort != null);

    // Delete the record
    const deleted = try fixture.collection.deleteOne(io, log, recordId);
    try std.testing.expect(deleted);
    try fixture.database.commit(io, log);

    // Get updated shard tree
    var updatedShardTree = try merkle_tree.loadShardMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test", shardId);
    defer if (updatedShardTree) |*loadedTree| loadedTree.deinit(allocator);

    // After deleting the last record, the shard tree file is deleted (empty shards don't have tree files)
    try std.testing.expect(updatedShardTree == null);

    // Collection tree is also deleted when the collection becomes empty (no shards with records)
    var collectionTree = try merkle_tree.loadCollectionMerkleTree(allocator, io, log, fixture.storage.asStorage(), "", "test");
    defer if (collectionTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(collectionTree == null);
}

test "getDatabaseMerkleTree matches persisted database merkle after commit" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const fixture = try newUpdateFixture(allocator);
    defer {
        fixture.storage.deinit(allocator);
        allocator.destroy(fixture.storage);
    }
    defer fixture.database.deinit();
    const recordId = try test_uuid_generator.uuidGenerator().generate(allocator, io);
    defer allocator.free(recordId);
    var record = try makePerson(allocator, recordId, "John", 30);
    defer record.deinitFields(allocator);
    try fixture.collection.insertOne(io, log, &record, null);
    try fixture.database.commit(io, log);
    const memoryTree = try (try fixture.database.merkleTree()).get(io, log);
    var diskTree = try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, fixture.storage.asStorage(), "");
    defer if (diskTree) |*loadedTree| loadedTree.deinit(allocator);
    try std.testing.expect(memoryTree != null and memoryTree.?.merkle != null);
    try std.testing.expect(diskTree != null and diskTree.?.merkle != null);
    try std.testing.expectEqualSlices(u8, memoryTree.?.merkle.?.hash, diskTree.?.merkle.?.hash);
}

//
// Writes a shard file that holds no records (the version 2 shard format is a record count followed by the records).
//
fn writeEmptyShard(allocator: std.mem.Allocator, recordCount: u32, serializer: serialization_zig.serialization.ISerializer) anyerror!void {
    _ = allocator;
    try serializer.writeUInt32(recordCount);
}

//
// Returns the root hash of a tree, building the merkle tree first when the tree is dirty.
//
fn treeRootHash(allocator: std.mem.Allocator, tree: *merkle_tree_zig.merkle_tree.IMerkleTree) ![]const u8 {
    if (tree.dirty) {
        tree.merkle = try merkle_tree_zig.merkle_tree.buildMerkleTree(allocator, tree.sort);
    }
    return tree.merkle.?.hash;
}

test "listShards lists the shards of a collection in name order, skipping the merkle tree files" {
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", ".db/bson");

    const shardIds = try merkle_tree.listShards(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    try std.testing.expectEqual(@as(usize, 40), shardIds.len);
    var previousShardNumber: ?u32 = null;
    for (shardIds) |shardId| {
        // Numeric collation, so "2" comes before "13", and no ".dat" file is listed.
        const shardNumber = try std.fmt.parseInt(u32, shardId, 10);
        if (previousShardNumber) |previous| {
            try std.testing.expect(previous < shardNumber);
        }
        previousShardNumber = shardNumber;
    }

    const noShardIds = try merkle_tree.listShards(allocator, io, storage.asStorage(), ".db/bson", "nonexistent");
    defer {
        for (noShardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(noShardIds);
    }
    try std.testing.expectEqual(@as(usize, 0), noShardIds.len);
}

test "buildDatabaseMerkleTree with rebuild reproduces the stored merkle trees" {    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", ".db/bson");
    const originalDatabaseHash = (try merkle_tree.getDatabaseRootHash(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer allocator.free(originalDatabaseHash);
    var originalCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer originalCollectionTree.deinit(allocator);
    const shardIds = try merkle_tree.listShards(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    var originalShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0])).?;
    defer originalShardTree.deinit(allocator);

    // A rebuild writes every tree again, so the stale shard tree written here must be replaced.
    var staleShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[1])).?;
    defer staleShardTree.deinit(allocator);
    try merkle_tree.saveShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0], &staleShardTree);

    var databaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), null, null, true);
    defer databaseTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), databaseTree.sort.?.leafCount);
    try std.testing.expectEqualSlices(u8, originalDatabaseHash, try treeRootHash(allocator, &databaseTree));

    var rebuiltCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer rebuiltCollectionTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 40), rebuiltCollectionTree.sort.?.leafCount);
    try std.testing.expectEqualSlices(u8, originalCollectionTree.merkle.?.hash, rebuiltCollectionTree.merkle.?.hash);
    var rebuiltShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0])).?;
    defer rebuiltShardTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, originalShardTree.merkle.?.hash, rebuiltShardTree.merkle.?.hash);
}

test "buildDatabaseMerkleTree without rebuild loads the saved trees and builds the missing ones" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", ".db/bson");
    const originalDatabaseHash = (try merkle_tree.getDatabaseRootHash(allocator, io, log, storage.asStorage(), ".db/bson")).?;
    defer allocator.free(originalDatabaseHash);
    var originalCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer originalCollectionTree.deinit(allocator);
    const shardIds = try merkle_tree.listShards(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    var originalShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0])).?;
    defer originalShardTree.deinit(allocator);

    // The collection tree and one shard tree are missing, so both are built and saved.
    try merkle_tree.deleteCollectionMerkleTree(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    try merkle_tree.deleteShardMerkleTree(allocator, io, storage.asStorage(), ".db/bson", "metadata", shardIds[0]);

    var databaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), null, null, false);
    defer databaseTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, originalDatabaseHash, try treeRootHash(allocator, &databaseTree));
    var builtCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer builtCollectionTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, originalCollectionTree.merkle.?.hash, builtCollectionTree.merkle.?.hash);
    var builtShardTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0])).?;
    defer builtShardTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, originalShardTree.merkle.?.hash, builtShardTree.merkle.?.hash);

    // A saved collection tree is used as it is, without reading the shards: a stale one gives a different root.
    try merkle_tree.saveCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", &builtShardTree);
    var staleDatabaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), null, null, false);
    defer staleDatabaseTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, builtShardTree.merkle.?.hash, staleDatabaseTree.sort.?.contentHash.?);
}

test "buildDatabaseMerkleTree uses the preloaded collection tree in place of the saved one" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", ".db/bson");
    const shardIds = try merkle_tree.listShards(allocator, io, storage.asStorage(), ".db/bson", "metadata");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    var preloadedTree = (try merkle_tree.loadShardMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", shardIds[0])).?;
    defer preloadedTree.deinit(allocator);
    const collectionFile = storage.getFile(".db/bson/collections/metadata/collection.dat").?;

    var databaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), "metadata", preloadedTree, true);
    defer databaseTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), databaseTree.sort.?.leafCount);
    try std.testing.expectEqualSlices(u8, preloadedTree.merkle.?.hash, databaseTree.sort.?.contentHash.?);
    // The preloaded collection is not rebuilt, so its saved tree is untouched.
    try std.testing.expectEqualSlices(u8, collectionFile, storage.getFile(".db/bson/collections/metadata/collection.dat").?);

    // A preloaded tree without a merkle tree adds nothing.
    var emptyTree = merkle_tree_zig.merkle_tree.createTree("empty");
    defer emptyTree.deinit(allocator);
    var emptyDatabaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), "metadata", emptyTree, false);
    defer emptyDatabaseTree.deinit(allocator);
    try std.testing.expect(emptyDatabaseTree.sort == null);
}

test "buildCollectionMerkleTree deletes the merkle tree of an empty shard and leaves the shard out" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/v6/.db/bson", ".db/bson");
    var originalCollectionTree = (try merkle_tree.loadCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata")).?;
    defer originalCollectionTree.deinit(allocator);
    try serialization_zig.serialization.save(allocator, io, log, storage.asStorage(), ".db/bson/collections/metadata/shards/5", @as(u32, 0), 2, "SHAR", writeEmptyShard);
    try storage.putFile(".db/bson/collections/metadata/shards/5.dat", storage.getFile(".db/bson/collections/metadata/shards/96.dat").?);

    for ([_]bool{ true, false }) |rebuild| {
        var collectionTree = try merkle_tree.buildCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", test_uuid_generator.uuidGenerator(), rebuild);
        defer collectionTree.deinit(allocator);
        try std.testing.expect(storage.getFile(".db/bson/collections/metadata/shards/5.dat") == null);
        try std.testing.expectEqual(@as(u32, 1), collectionTree.sort.?.leafCount);
        try std.testing.expectEqualSlices(u8, originalCollectionTree.merkle.?.hash, try treeRootHash(allocator, &collectionTree));
    }
}

test "buildDatabaseMerkleTree deletes the tree of a collection that has no records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    for ([_]bool{ true, false }) |rebuild| {
        var storage = MemoryStorage.init(allocator);
        defer storage.deinit(allocator);
        try serialization_zig.serialization.save(allocator, io, log, storage.asStorage(), ".db/bson/collections/metadata/shards/5", @as(u32, 0), 2, "SHAR", writeEmptyShard);
        if (rebuild) {
            // A rebuild replaces a saved collection tree, so a stale one is deleted.
            var staleTree = merkle_tree_zig.merkle_tree.createTree(try test_uuid_generator.uuidGenerator().generate(allocator, io));
            staleTree.ownsId = true;
            defer staleTree.deinit(allocator);
            try merkle_tree.saveCollectionMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", "metadata", &staleTree);
        }

        var databaseTree = try merkle_tree.buildDatabaseMerkleTree(allocator, io, log, storage.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), null, null, rebuild);
        defer databaseTree.deinit(allocator);
        try std.testing.expect(databaseTree.sort == null);
        try std.testing.expect(storage.getFile(".db/bson/collections/metadata/collection.dat") == null);
    }
}
