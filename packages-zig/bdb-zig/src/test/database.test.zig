const std = @import("std");
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const fixtures = @import("fixtures.zig");
const test_clock = @import("test-clock.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonDatabase = bdb.database.BsonDatabase;
const IInternalRecord = bdb.shard.IInternalRecord;

const io = std.testing.io;

//
// Valid UUID v4 strings for use as record IDs in tests.
//
const ID1 = "11111111-1111-4111-a111-111111111111";

//
// A second record id.
//
const ID2 = "22222222-2222-4222-a222-222222222222";

//
// Generates tree ids.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

//
// Creates the database under test.
//
fn newDatabase(allocator: std.mem.Allocator, storage: *MemoryStorage) !*BsonDatabase {
    return BsonDatabase.init(allocator, storage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
}

//
// Builds a record with one string field.
//
fn makeRecord(allocator: std.mem.Allocator, id: []const u8, key: []const u8, value: []const u8) !IInternalRecord {
    return .{
        ._id = id,
        .fields = try BsonDocument.fromFields(allocator, &.{.{ .key = key, .value = .{ .string = value } }}),
        .metadata = .empty,
    };
}

test "should create a new collection" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    const collection = try database.collection("users");
    try std.testing.expectEqualStrings("users", collection.name);
}

test "should return the same collection instance for the same name" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try std.testing.expectEqual(try database.collection("users"), try database.collection("users"));
}

test "should return different collection instances for different names" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try std.testing.expect(try database.collection("users") != try database.collection("products"));
}

//
// Returns true when the list holds the name.
//
fn containsName(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) {
            return true;
        }
    }
    return false;
}

test "should list collections created in memory" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    _ = try database.collection("users");
    _ = try database.collection("products");
    _ = try database.collection("orders");

    const collections = try database.collections(io);
    defer {
        for (collections) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(collections);
    }

    try std.testing.expect(containsName(collections, "users"));
    try std.testing.expect(containsName(collections, "products"));
    try std.testing.expect(containsName(collections, "orders"));
}

test "should list collections from storage" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try storage.write(std.testing.allocator, io, "collections/metadata/shards/0", null, "test");

    const collections = try database.collections(io);
    defer {
        for (collections) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(collections);
    }

    try std.testing.expect(containsName(collections, "metadata"));
}

test "should merge in-memory and storage collections without duplicates" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    _ = try database.collection("users");
    try storage.write(std.testing.allocator, io, "collections/users/shards/0", null, "test");
    try storage.write(std.testing.allocator, io, "collections/photos/shards/0", null, "test");

    const collections = try database.collections(io);
    defer {
        for (collections) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(collections);
    }

    var userEntries: usize = 0;
    for (collections) |name| {
        if (std.mem.eql(u8, name, "users")) {
            userEntries += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), userEntries);
    try std.testing.expect(containsName(collections, "photos"));
}

test "should return empty array when no collections exist" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();

    const collections = try database.collections(io);
    defer {
        for (collections) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(collections);
    }

    try std.testing.expectEqual(@as(usize, 0), collections.len);
}

test "commit should be a no-op when not dirty" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try database.commit(io, log);
    try std.testing.expectEqual(@as(usize, 0), storage.files.count());
}

test "commit clears dirty flag so a second commit is a no-op" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
defer database.deinit();
    const users = try database.collection("users");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try std.testing.expect(database.dirty);

    try database.commit(io, log);
    try std.testing.expect(!database.dirty);
    const databaseTree = storage.getFile("db.dat").?;

    // Second commit should not throw and should be a no-op
    try database.commit(io, log);
    try std.testing.expectEqual(databaseTree.ptr, storage.getFile("db.dat").?.ptr);
}

test "commit processes multiple collections" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
defer database.deinit();
    const users = try database.collection("users");
    const products = try database.collection("products");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try products.setInternalRecord(io, log, try makeRecord(allocator, ID2, "title", "Widget"));

    try database.commit(io, log);
    try std.testing.expect(!users.dirty());
    try std.testing.expect(!products.dirty());
    try std.testing.expect(storage.getFile("collections/users/collection.dat") != null);
    try std.testing.expect(storage.getFile("collections/products/collection.dat") != null);
    const databaseTree = (try (try database.merkleTree()).get(io, log)).?;
    try std.testing.expectEqual(@as(u32, 2), databaseTree.sort.?.leafCount);
}

test "merkleTree should return an IMerkleRef" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    const ref = try database.merkleTree();
    try std.testing.expect(@intFromPtr(ref) != 0);
    try std.testing.expect(@hasDecl(@TypeOf(ref.*), "get"));
    try std.testing.expect(@hasDecl(@TypeOf(ref.*), "upsert"));
    try std.testing.expect(@hasDecl(@TypeOf(ref.*), "remove"));
    try std.testing.expect(@hasDecl(@TypeOf(ref.*), "commit"));
}

test "merkleTree should return the same instance on repeated calls" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try std.testing.expectEqual(try database.merkleTree(), try database.merkleTree());
}

test "merkleTree get should return undefined for an empty database" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
defer database.deinit();
    try std.testing.expect((try (try database.merkleTree()).get(io, log)) == null);
}

test "commit removes a collection from the database tree when its last record is deleted" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
defer database.deinit();
    const users = try database.collection("users");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try database.commit(io, log);
    try std.testing.expect(storage.getFile("db.dat") != null);

    _ = try users.deleteOne(io, log, ID1);
    try database.commit(io, log);
    try std.testing.expect(storage.getFile("db.dat") == null);
    try std.testing.expect(storage.getFile("collections/users/collection.dat") == null);
}

test "a database committed by Zig has the root hash of the stored test database for the same records" {
    const log = utils.mute_log.MuteLog.init();
    // The 50-assets test database was written earlier and is stored in the repository. Re-setting every record into an empty database gives
    // the same collection root hash, because merkle hashes only depend on the record hashes.
    const allocator = std.testing.allocator;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try source.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", ".db/bson");
    var destination = MemoryStorage.init(allocator);
    defer destination.deinit(allocator);
    const sourceDatabase = try BsonDatabase.init(allocator, source.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
defer sourceDatabase.deinit();
    const destinationDatabase = try BsonDatabase.init(allocator, destination.asStorage(), ".db/bson", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
defer destinationDatabase.deinit();
    const sourceCollection = try sourceDatabase.collection("metadata");
    const destinationCollection = try destinationDatabase.collection("metadata");
    var iterator = sourceCollection.iterateRecords();
    while (try iterator.next(io, log)) |record| {
        // The destination shard copies the record into its map but shares the source's allocations, so it frees
        // neither them nor their document arrays.
        var copiedRecord = record;
        copiedRecord.ownsAllocations = false;
        copiedRecord.ownsDocumentArrays = false;
        try destinationCollection.setInternalRecord(io, log, copiedRecord);

        // Committed after every record: the collection keeps at most 8 shards cached and drops a newly created
        // shard straight away when the other 8 are dirty, which would lose its record.
        try destinationDatabase.commit(io, log);
    }

    var sourceTree = (try bdb.merkle_tree.loadDatabaseMerkleTree(allocator, io, log, source.asStorage(), ".db/bson")).?;
    defer sourceTree.deinit(allocator);
    var destinationTree = (try bdb.merkle_tree.loadDatabaseMerkleTree(allocator, io, log, destination.asStorage(), ".db/bson")).?;
    defer destinationTree.deinit(allocator);
    try std.testing.expectEqualSlices(u8, sourceTree.merkle.?.hash, destinationTree.merkle.?.hash);
}

//
// Builds an external record with one string field.
//
fn makeExternalRecord(allocator: std.mem.Allocator, id: []const u8, key: []const u8, value: []const u8) !BsonDocument {
    var record: BsonDocument = .empty;
    try record.put(allocator, "_id", .{ .string = id });
    try record.put(allocator, key, .{ .string = value });
    return record;
}

test "commit should complete" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
defer database.deinit();
    const users = try database.collection("users");
    var alice = try makeExternalRecord(allocator, ID1, "name", "Alice");
    defer alice.deinitFields(allocator);
    try users.insertOne(io, log, &alice, null);

    try database.commit(io, log);
}

test "commit writes only the collections that changed" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
defer database.deinit();
    const users = try database.collection("users");
    const products = try database.collection("products");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try products.setInternalRecord(io, log, try makeRecord(allocator, ID2, "title", "Widget"));
    try database.commit(io, log);
    const productsTree = storage.getFile("collections/products/collection.dat").?;

    // Only users changes, so the products tree is left as it was.
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alicia"));
    try std.testing.expect(!products.dirty());
    try database.commit(io, log);
    try std.testing.expectEqual(productsTree.ptr, storage.getFile("collections/products/collection.dat").?.ptr);
    try std.testing.expect(!users.dirty());
}

test "flushCaches flushes the caches of the collections loaded in the database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
    defer database.deinit();
    const users = try database.collection("users");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try database.commit(io, log);
    try std.testing.expect(users.shardCache.count() > 0);

    database.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), users.shardCache.count());
    try std.testing.expect(try database.collection("users") == users);
}

test "flushCaches leaves dirty collections alone and drops clean ones" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const database = try newDatabase(allocator, &storage);
    defer database.deinit();
    const users = try database.collection("users");
    try users.setInternalRecord(io, log, try makeRecord(allocator, ID1, "name", "Alice"));
    try database.commit(io, log);
    const products = try database.collection("products");
    try products.setInternalRecord(io, log, try makeRecord(allocator, ID2, "title", "Widget"));

    database.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), users.shardCache.count());
    try std.testing.expect(products.shardCache.count() > 0);

    try database.commit(io, log);
    database.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), products.shardCache.count());
}

test "flushCaches does nothing when no collections are loaded" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const database = try newDatabase(std.testing.allocator, &storage);
    defer database.deinit();
    database.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), database._collections.count());
}
