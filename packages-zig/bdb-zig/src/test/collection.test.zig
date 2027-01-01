const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const bdb = @import("bdb-zig");
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const merkle_tree = @import("merkle-tree-zig").merkle_tree;
const fixtures = @import("fixtures.zig");
const test_clock = @import("test-clock.zig");
const sort_index_walk = @import("sort-index-walk.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const bson = serialization_zig.bson;
const BsonDocument = bson.BsonDocument;
const BsonCollection = bdb.collection.BsonCollection;
const IInternalRecord = bdb.shard.IInternalRecord;
const errors = utils.errors;
const js_object_builders = @import("js-object-builders.zig");

const io = std.testing.io;

//
// Counts onDirty notifications.
//
var dirty_notifications: u32 = 0;

//
// The onDirty callback given to the collection under test.
//
fn onDirty(context: *anyopaque) void {
    _ = context;
    dirty_notifications += 1;
}

//
// Generates tree and page ids.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

//
// Creates the collection under test.
//
fn newCollection(allocator: std.mem.Allocator, storage: *MemoryStorage) !*BsonCollection {
    const collection = try allocator.create(BsonCollection);
    collection.* = BsonCollection.init(allocator, "users", "", storage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider(), .{ .context = storage, .function = onDirty });
    return collection;
}

//
// Builds a TestUser record in internal form.
//
fn makeUser(allocator: std.mem.Allocator, id: []const u8, name: []const u8, age: f64, role: []const u8) !IInternalRecord {
    return .{
        ._id = id,
        .fields = try BsonDocument.fromFields(allocator, &.{
            .{ .key = "name", .value = .{ .string = name } },
            .{ .key = "email", .value = .{ .string = try std.mem.concat(allocator, u8, &.{ name, "@example.com" }) } },
            .{ .key = "age", .value = .{ .number = age } },
            .{ .key = "role", .value = .{ .string = role } },
        }),
        .metadata = .empty,
    };
}

//
// Gets a record by id through its shard.
//
fn getRecord(collection: *BsonCollection, log: ILog, id: []const u8) !?IInternalRecord {
    const shardId = try collection.getShardId(id);
    defer collection.allocator.free(shardId);
    const shard = try collection.shard(shardId);
    return shard.record(io, log, id);
}

//
// Frees the records and the continuation token of one getAll page.
//
fn freeGetAllResult(allocator: std.mem.Allocator, result: bdb.collection.IGetAllResult) void {
    for (result.records) |externalRecord| {
        var recordDocument = externalRecord;
        recordDocument.deinitFields(allocator);
    }
    allocator.free(result.records);
    if (result.next) |next| {
        allocator.free(next);
    }
}

//
// Frees the records and the record slice of one sort index page.
//
fn freeSortIndexPage(allocator: std.mem.Allocator, result: bdb.sort_index.ISortIndexResult) void {
    freeSortIndexRecords(allocator, result.records);
}

//
// Frees a slice of sort index records and each record's field list.
//
fn freeSortIndexRecords(allocator: std.mem.Allocator, records: []const bdb.sort_index.ISortIndexRecord) void {
    for (records) |record| {
        var freedRecord = record;
        freedRecord.deinitFields(allocator);
    }
    allocator.free(records);
}

//
// Frees a listing of sort indexes, including the field names the listing owns.
//
fn freeSortIndexes(allocator: std.mem.Allocator, indexes: []const bdb.collection.ISortIndexInfo) void {
    for (indexes) |indexInfo| {
        if (indexInfo.ownsFieldName) {
            allocator.free(indexInfo.fieldName);
        }
    }
    allocator.free(indexes);
}

//
// Frees an external record document these tests built: its field lists, the generated id when there is one, and
// the email the record helper concatenated. The other string values are borrowed from the test.
//
fn freeExternalUser(allocator: std.mem.Allocator, user: BsonDocument, generatedId: bool) void {
    if (generatedId) {
        allocator.free(user.get("_id").?.string);
    }
    allocator.free(user.get("email").?.string);
    js_object_builders.deinitDocumentTree(allocator, user);
}

test "should delete a record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const user = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    // The record's field array is freed when it is deleted, so the value to free is captured before that.
    const email = user.fields.get("email").?.string;
    defer allocator.free(email);

    // (setInternalRecord inserts the record.)
    try collection.setInternalRecord(io, log, user);

    try std.testing.expect(try collection.deleteOne(io, log, user._id));
    try std.testing.expect((try collection.getOne(io, log, user._id)) == null);
}

//
// Builds a record whose fields are `{ properties: { <key>: <value> } }`, stamped with the given timestamp.
//
fn nestedRecord(allocator: std.mem.Allocator, id: []const u8, key: []const u8, value: []const u8, timestamp: f64) !IInternalRecord {
    const nested = try js_object_builders.objectValue(allocator, &.{js_object_builders.property(key, js_object_builders.stringValue(value))});
    return .{
        ._id = id,
        .fields = (try js_object_builders.objectValue(allocator, &.{js_object_builders.property("properties", nested)})).document,
        .metadata = (try js_object_builders.objectValue(allocator, &.{js_object_builders.property("timestamp", js_object_builders.numberValue(timestamp))})).document,
    };
}

test "should free a merged record with a nested document when it is deleted" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const id = "123e4567-e89b-12d3-a456-426614174000";

    // Both records hold a nested document, so the merge builds a new one for the merged record to own.
    const record1 = try nestedRecord(allocator, id, "camera", "x100", 1000);
    defer js_object_builders.deinitDocumentTree(allocator, record1.fields);
    defer js_object_builders.deinitDocumentTree(allocator, record1.metadata);
    const record2 = try nestedRecord(allocator, id, "lens", "23mm", 2000);
    defer js_object_builders.deinitDocumentTree(allocator, record2.fields);
    defer js_object_builders.deinitDocumentTree(allocator, record2.metadata);

    try collection.setInternalRecord(io, log, try bdb.merge_records.mergeRecords(allocator, record1, record2));

    try std.testing.expect(try collection.deleteOne(io, log, id));
    try std.testing.expect((try collection.getOne(io, log, id)) == null);
}

test "should return false when deleting non-existent record" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    try std.testing.expect(!try collection.deleteOne(io, log, "123e4567-e89b-12d3-a456-000000000000"));
}

test "should iterate through all records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const ids = [_][]const u8{ "123e4567-e89b-12d3-a456-426614174001", "123e4567-e89b-12d3-a456-426614174002", "123e4567-e89b-12d3-a456-426614174003" };
    for (ids) |id| {
        const user = try makeUser(allocator, id, "User", 30, "user");
        const email = user.fields.get("email").?.string;
    defer allocator.free(email);
        try collection.setInternalRecord(io, log, user);
    }

    var retrieved: std.ArrayList([]const u8) = .empty;
    defer retrieved.deinit(allocator);
    var iterator = collection.iterateRecords();
    while (try iterator.next(io, log)) |record| {
        try retrieved.append(allocator, record._id);
    }

    try std.testing.expectEqual(ids.len, retrieved.items.len);
    for (ids) |id| {
        var found = false;
        for (retrieved.items) |retrievedId| {
            if (std.mem.eql(u8, retrievedId, id)) {
                found = true;
            }
        }
        try std.testing.expect(found);
    }
}

test "should list and delete sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();

    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);
    try (try collection.sortIndex("role", .asc)).ensure(io, log, collection, .string);
    try (try collection.sortIndex("name", .desc)).ensure(io, log, collection, .string);

    const indexes = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, indexes);
    try std.testing.expectEqual(@as(usize, 3), indexes.len);
    // (Zig: listDirs sorts the directory names, so the order is known.)
    try std.testing.expectEqualStrings("age", indexes[0].fieldName);
    try std.testing.expectEqual(bdb.sort_index.SortDirection.asc, indexes[0].direction);
    try std.testing.expectEqualStrings("name", indexes[1].fieldName);
    try std.testing.expectEqual(bdb.sort_index.SortDirection.desc, indexes[1].direction);
    try std.testing.expectEqualStrings("role", indexes[2].fieldName);

    // Delete an index
    const deleteResult = try (try collection.sortIndex("age", .asc)).drop(io);
    try std.testing.expect(deleteResult);

    // Check that the index is deleted
    const indexesAfterDelete = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, indexesAfterDelete);
    try std.testing.expectEqual(@as(usize, 2), indexesAfterDelete.len);
    for (indexesAfterDelete) |indexInfo| {
        try std.testing.expect(!(std.mem.eql(u8, indexInfo.fieldName, "age") and indexInfo.direction == .asc));
    }
}

//
// sortIndexes parses each directory name with `/^(.+)_(asc|desc)$/`, whose `.+` is greedy, so the field name is
// everything before the LAST "_asc" or "_desc". A name that is exactly "_asc" has nothing in front of the direction and so
// does not match, and a name with no direction at all does not match either.
//
test "sortIndexes takes the field name from before the last _asc or _desc" {
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    try storage.putFile("indexes/users/photo_date_asc/tree.dat", "x");
    try storage.putFile("indexes/users/name_desc/tree.dat", "x");
    try storage.putFile("indexes/users/x_desc_asc/tree.dat", "x");
    try storage.putFile("indexes/users/_asc/tree.dat", "x");
    try storage.putFile("indexes/users/_desc/tree.dat", "x");
    try storage.putFile("indexes/users/plain/tree.dat", "x");
    try storage.putFile("indexes/users/ascending/tree.dat", "x");

    const indexes = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, indexes);

    // listDirs sorts the directory names, so the three that matched come back as name_desc, photo_date_asc, x_desc_asc.
    try std.testing.expectEqual(@as(usize, 3), indexes.len);
    try std.testing.expectEqualStrings("name", indexes[0].fieldName);
    try std.testing.expectEqual(bdb.sort_index.SortDirection.desc, indexes[0].direction);
    try std.testing.expectEqualStrings("photo_date", indexes[1].fieldName);
    try std.testing.expectEqual(bdb.sort_index.SortDirection.asc, indexes[1].direction);
    try std.testing.expectEqualStrings("x_desc", indexes[2].fieldName);
    try std.testing.expectEqual(bdb.sort_index.SortDirection.asc, indexes[2].direction);
}

//
// sortIndexes returns nothing at all when the collection has no index directory, so a collection that has never been
// indexed reports no indexes rather than throwing.
//
test "sortIndexes reports no indexes when the collection has no index directory" {
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const noIndexes = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, noIndexes);
    try std.testing.expectEqual(@as(usize, 0), noIndexes.len);

    // A directory that holds no index at all is reported as no indexes too.
    try storage.putFile("indexes/users/notes/readme.txt", "not a sort index");
    const noIndexesFromDirectory = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, noIndexesFromDirectory);
    try std.testing.expectEqual(@as(usize, 0), noIndexesFromDirectory.len);
}

test "should update sort index when record is updated" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const john = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "John Doe", 30, "user");
    defer allocator.free(john.fields.get("email").?.string);
    const alice = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "Alice Smith", 25, "admin");
    defer allocator.free(alice.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, john);
    try collection.setInternalRecord(io, log, alice);

    const ageIndex = try collection.sortIndex("age", .asc);
    try ageIndex.ensure(io, log, collection, .number);

    // Verify initial sort order
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, ageIndex);
    defer allocator.free(values);
    try std.testing.expectEqual(@as(f64, 25), values[0].number); // Alice first
    try std.testing.expectEqual(@as(f64, 30), values[1].number); // John second

    // Update John's age to 20 (should move him before Alice)
    var updates = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "age",
            .value = .{ .number = 20 },
        },
    });
    defer updates.deinitFields(allocator);
    _ = try collection.updateOne(io, log, john._id, updates, .{});

    const updatedValues = try sort_index_walk.sortIndexValues(allocator, io, log, ageIndex);
    defer allocator.free(updatedValues);
    try std.testing.expectEqual(@as(f64, 20), updatedValues[0].number); // John first now
    try std.testing.expectEqual(@as(f64, 25), updatedValues[1].number); // Alice second now
}

test "should update sort index when record is deleted" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const john = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "John Doe", 30, "user");
    defer allocator.free(john.fields.get("email").?.string);
    const alice = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "Alice Smith", 25, "admin");
    // The record's field array is freed when it is deleted, so the value to free is captured before that.
    const aliceEmail = alice.fields.get("email").?.string;
    defer allocator.free(aliceEmail);
    try collection.setInternalRecord(io, log, john);
    try collection.setInternalRecord(io, log, alice);

    const ageIndex = try collection.sortIndex("age", .asc);
    try ageIndex.ensure(io, log, collection, .number);
    try std.testing.expectEqual(@as(i64, 2), ageIndex.totalEntries);

    // Delete Alice
    _ = try collection.deleteOne(io, log, alice._id);

    const values = try sort_index_walk.sortIndexValues(allocator, io, log, ageIndex);
    defer allocator.free(values);
    try std.testing.expectEqual(@as(usize, 1), values.len);
    try std.testing.expectEqual(@as(i64, 1), ageIndex.totalEntries);
    try std.testing.expectEqual(@as(f64, 30), values[0].number); // Only John remains
}

test "should set an internal record preserving metadata" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var nameMetadata = try BsonDocument.fromFields(allocator, &.{.{ .key = "timestamp", .value = .{ .number = 999 } }});
    defer nameMetadata.deinitFields(allocator);
    var fieldsMetadata = try BsonDocument.fromFields(allocator, &.{.{ .key = "name", .value = .{ .document = nameMetadata } }});
    defer fieldsMetadata.deinitFields(allocator);
    const internalRecord: IInternalRecord = .{
        ._id = "123e4567-e89b-12d3-a456-426614174000",
        .fields = try BsonDocument.fromFields(allocator, &.{
            .{ .key = "name", .value = .{ .string = "Sync User" } },
            .{ .key = "age", .value = .{ .number = 42 } },
        }),
        .metadata = try BsonDocument.fromFields(allocator, &.{
            .{ .key = "timestamp", .value = .{ .number = 1000000 } },
            .{ .key = "fields", .value = .{ .document = fieldsMetadata } },
        }),
    };

    try collection.setInternalRecord(io, log, internalRecord);
    try collection.commit(io, log);

    // Reload from storage with a fresh collection: the metadata survives exactly.
    const reloaded = try newCollection(allocator, &storage);
    defer reloaded.deinit();
    const retrieved = (try getRecord(reloaded, log, internalRecord._id)).?;
    try std.testing.expectEqualStrings("Sync User", retrieved.fields.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 42), retrieved.fields.get("age").?.number);
    try std.testing.expect(retrieved.metadata.eql(internalRecord.metadata));
}

test "setInternalRecord should upsert (update existing record)" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const id = "123e4567-e89b-12d3-a456-426614174000";
    const original = try makeUser(allocator, id, "Original", 20, "user");
    defer allocator.free(original.fields.get("email").?.string);
    const updated = try makeUser(allocator, id, "Updated", 21, "admin");
    defer allocator.free(updated.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, original);
    try collection.setInternalRecord(io, log, updated);

    const retrieved = (try getRecord(collection, log, id)).?;
    try std.testing.expectEqualStrings("Updated", retrieved.fields.get("name").?.string);
    try std.testing.expectEqual(@as(f64, 21), retrieved.fields.get("age").?.number);
}

//
// Returns true when the directory of a sort index exists.
//
fn sortIndexExists(allocator: std.mem.Allocator, storage: *MemoryStorage, collection: *BsonCollection, fieldName: []const u8, direction: bdb.sort_index.SortDirection) !bool {
    return storage.dirExists(allocator, io, (try collection.sortIndex(fieldName, direction)).indexDirectory);
}

test "deleteIndex should delete both asc and desc indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);
    try (try collection.sortIndex("age", .desc)).ensure(io, log, collection, .number);

    try std.testing.expect(try sortIndexExists(allocator, &storage, collection, "age", .asc));
    try std.testing.expect(try sortIndexExists(allocator, &storage, collection, "age", .desc));

    const resultAsc = try (try collection.sortIndex("age", .asc)).drop(io);
    const resultDesc = try (try collection.sortIndex("age", .desc)).drop(io);
    const result = resultAsc or resultDesc;
    try std.testing.expect(result);

    try std.testing.expect(!try sortIndexExists(allocator, &storage, collection, "age", .asc));
    try std.testing.expect(!try sortIndexExists(allocator, &storage, collection, "age", .desc));
}

test "deleteIndex should return false when neither index exists" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const resultAsc = try (try collection.sortIndex("nonexistent", .asc)).drop(io);
    const resultDesc = try (try collection.sortIndex("nonexistent", .desc)).drop(io);
    try std.testing.expect(!resultAsc);
    try std.testing.expect(!resultDesc);
}

test "drop should return false for non-existent index" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const result = try (try collection.sortIndex("nonexistent", .asc)).drop(io);
    try std.testing.expect(!result);
}

test "getSorted should return empty when sort index does not exist" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const result = try (try collection.sortIndex("age", .asc)).getPage(io, log, null);
    defer freeSortIndexPage(std.testing.allocator, result);
    try std.testing.expectEqual(@as(usize, 0), result.records.len);
    try std.testing.expectEqual(@as(i64, 0), result.totalRecords);
}

test "findByIndex should return empty when no index exists on either direction" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const result = try (try collection.sortIndex("role", .asc)).findByValue(io, log, .{ .string = "user" }, null);
    defer freeSortIndexRecords(std.testing.allocator, result);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "getShardId should return consistent shard IDs for the same record" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const id = "123e4567-e89b-12d3-a456-426614174000";
    const shardId1 = try collection.getShardId(id);
    defer collection.allocator.free(shardId1);
    const shardId2 = try collection.getShardId(id);
    defer collection.allocator.free(shardId2);
    try std.testing.expectEqualStrings(shardId1, shardId2);
    const shardNumber = try std.fmt.parseInt(u32, shardId1, 10);
    try std.testing.expect(shardNumber < 100);
}

test "getShardId matches the shard files of the test databases" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    try storage.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", "db");
    const collection = try allocator.create(BsonCollection);
    collection.* = BsonCollection.init(allocator, "metadata", "db", storage.asStorage(), "db", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider(), .{ .context = &storage, .function = onDirty });
    defer collection.deinit();
    var checked: usize = 0;
    var shards = collection.iterateShards();
    var shardIdsSeen: std.ArrayList([]const u8) = .empty;
    defer {
        for (shardIdsSeen.items) |seenShardId| {
            allocator.free(seenShardId);
        }
        shardIdsSeen.deinit(allocator);
    }
    for (collection.shardCache.keys()) |key| {
        _ = key;
    }
    while (try shards.next(io, log)) |shardRecords| {
        for (shardRecords) |record| {
            const shardId = try collection.getShardId(record._id);
            const shardPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "db", "collections", "metadata", "shards", shardId });
            defer allocator.free(shardPath);
            try std.testing.expect(storage.getFile(shardPath) != null);
            const shard = try collection.shard(shardId);
            try std.testing.expect((try shard.record(io, log, record._id)) != null);
            try shardIdsSeen.append(allocator, shardId);
            checked += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 50), checked);
}

test "getShardId should throw for an invalid record ID" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    try std.testing.expectError(error.Thrown, collection.getShardId("not-a-valid-uuid"));
    try std.testing.expectEqualStrings("Invalid record ID not-a-valid-uuid with length 0", errors.lastErrorMessage());
}

test "iterateShards should only yield non-empty shards" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const first = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "A", 10, "user");
    defer allocator.free(first.fields.get("email").?.string);
    const second = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "B", 20, "user");
    defer allocator.free(second.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, first);
    try collection.setInternalRecord(io, log, second);

    var totalRecords: usize = 0;
    var shards = collection.iterateShards();
    while (try shards.next(io, log)) |shardRecords| {
        try std.testing.expect(shardRecords.len > 0);
        totalRecords += shardRecords.len;
    }
    try std.testing.expectEqual(@as(usize, 2), totalRecords);
}

test "commit should clear dirty state" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const notificationsBefore = dirty_notifications;
    const committed = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "Committed", 30, "user");
    defer allocator.free(committed.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, committed);
    try std.testing.expect(collection.dirty());
    try std.testing.expectEqual(notificationsBefore + 1, dirty_notifications);

    try collection.commit(io, log);
    try std.testing.expect(!collection.dirty());

    // The commit wrote the shard, its merkle tree and the collection merkle tree.
    const shardId = try collection.getShardId("123e4567-e89b-12d3-a456-426614174000");
    defer allocator.free(shardId);
    const shardPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "collections", "users", "shards", shardId });
    defer allocator.free(shardPath);
    const shardTreeName = try std.mem.concat(allocator, u8, &.{ shardId, ".dat" });
    defer allocator.free(shardTreeName);
    const shardTreePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "collections", "users", "shards", shardTreeName });
    defer allocator.free(shardTreePath);
    try std.testing.expect(storage.getFile(shardPath) != null);
    try std.testing.expect(storage.getFile(shardTreePath) != null);
    try std.testing.expect(storage.getFile("collections/users/collection.dat") != null);
}

test "merkleTree should return a usable IMerkleRef" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    const merkleRef = try collection.merkleTree();
    // A fresh uncommitted collection has no persisted tree yet
    try std.testing.expect((try merkleRef.get(io, log)) == null);
    try std.testing.expectEqual(merkleRef, try collection.merkleTree());
}

test "sortIndex load should populate the sort index cache" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const first = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "A", 10, "user");
    defer allocator.free(first.fields.get("email").?.string);
    const second = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "B", 20, "user");
    defer allocator.free(second.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, first);
    try collection.setInternalRecord(io, log, second);
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);

    // load on a non-existent index should be a no-op (no throw)
    try std.testing.expect(!try (try collection.sortIndex("name", .asc)).load(io, log));

    // load on an existing index should succeed
    try std.testing.expect(try (try collection.sortIndex("age", .asc)).load(io, log));
    try std.testing.expectEqual(try collection.sortIndex("age", .asc), try collection.sortIndex("age", .asc));
}

test "shard should return the same cached instance for the same shardId" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    const collection = try newCollection(std.testing.allocator, &storage);
    defer collection.deinit();
    try std.testing.expectEqual(try collection.shard("0"), try collection.shard("0"));
}

test "deleteOne removes the record from every sort index and the merkle trees" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);
    try (try collection.sortIndex("name", .desc)).ensure(io, log, collection, .string);
    const id = "123e4567-e89b-12d3-a456-426614174001";
    const user = try makeUser(allocator, id, "A", 10, "user");
    // The record's field array is freed when it is deleted, so the value to free is captured before that.
    const email = user.fields.get("email").?.string;
    defer allocator.free(email);
    try collection.setInternalRecord(io, log, user);
    try collection.commit(io, log);
    try std.testing.expect(try collection.deleteOne(io, log, id));
    try collection.commit(io, log);
    try std.testing.expectEqual(@as(i64, 0), (try collection.sortIndex("age", .asc)).totalEntries);
    try std.testing.expectEqual(@as(i64, 0), (try collection.sortIndex("name", .desc)).totalEntries);
    try std.testing.expect(storage.getFile("collections/users/collection.dat") == null);
}

test "records inserted into many shards are all committed" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const writer = try newCollection(allocator, &storage);
    defer writer.deinit();

    // An import inserts a batch of records and then commits once, so the batch dirties many
    // shards at once. Every one of them has to reach storage.
    var recordIds: std.ArrayList([]const u8) = .empty;
    defer {
        for (recordIds.items) |recordId| {
            allocator.free(recordId);
        }
        recordIds.deinit(allocator);
    }
    var shardIds: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer {
        for (shardIds.keys()) |shardId| {
            allocator.free(shardId);
        }
        shardIds.deinit(allocator);
    }
    var emails: std.ArrayList([]const u8) = .empty;
    defer {
        for (emails.items) |email| {
            allocator.free(email);
        }
        emails.deinit(allocator);
    }
    var recordNumber: u32 = 0;
    while (recordNumber < 60) : (recordNumber += 1) {
        const recordId = try std.fmt.allocPrint(allocator, "123e4567-e89b-12d3-a456-4266141740{x:0>2}", .{recordNumber});
        try recordIds.append(allocator, recordId);
        const shardId = try writer.getShardId(recordId);
        if (shardIds.contains(shardId)) {
            allocator.free(shardId);
        }
        else {
            try shardIds.put(allocator, shardId, {});
        }
        var user = try makeExternalUser(allocator, recordId, "User", 30, "user");
        defer user.deinitFields(allocator);
        try emails.append(allocator, user.get("email").?.string);
        try writer.insertOne(io, log, &user, null);
    }
    try writer.commit(io, log);

    // More shards than a batch would touch in one go, so the commit has many of them to write.
    try std.testing.expect(shardIds.count() > 8);

    const reader = try newCollection(allocator, &storage);
    defer reader.deinit();
    var recordsFound: usize = 0;
    for (recordIds.items) |recordId| {
        const found = try reader.getOne(io, log, recordId);
        if (found) |foundRecord| {
            var freedRecord = foundRecord;
            freedRecord.deinitFields(allocator);
            recordsFound += 1;
        }
    }
    try std.testing.expectEqual(recordIds.items.len, recordsFound);
}

test "iterateShards reads the shards a listing finds as well as the ones held in memory" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const writer = try newCollection(allocator, &storage);
    defer writer.deinit();
    const stored = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "A", 10, "user");
    defer allocator.free(stored.fields.get("email").?.string);
    try writer.setInternalRecord(io, log, stored);
    try writer.commit(io, log);

    // A fresh collection holds nothing in memory, so the committed record is found through the listing.
    const reader = try newCollection(allocator, &storage);
    defer reader.deinit();
    const added = try makeUser(allocator, "223e4567-e89b-12d3-a456-426614174002", "B", 20, "user");
    defer allocator.free(added.fields.get("email").?.string);
    try reader.setInternalRecord(io, log, added);

    var totalRecords: usize = 0;
    var shards = reader.iterateShards();
    while (try shards.next(io, log)) |shardRecords| {
        totalRecords += shardRecords.len;
    }
    try std.testing.expectEqual(@as(usize, 2), totalRecords);
}

//
// Builds a TestUser record in external form.
//
fn makeExternalUser(allocator: std.mem.Allocator, id: []const u8, name: []const u8, age: f64, role: []const u8) !BsonDocument {
    return BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = id },
        },
        .{
            .key = "name",
            .value = .{ .string = name },
        },
        .{
            .key = "email",
            .value = .{ .string = try std.mem.concat(allocator, u8, &.{ name, "@example.com" }) },
        },
        .{
            .key = "age",
            .value = .{ .number = age },
        },
        .{
            .key = "role",
            .value = .{ .string = role },
        },
    });
}

test "should insert and retrieve a record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    defer freeExternalUser(allocator, user, false);

    try collection.insertOne(io, log, &user, null);

    var retrieved = (try collection.getOne(io, log, "123e4567-e89b-12d3-a456-426614174000")).?;
    defer retrieved.deinitFields(allocator);
    try std.testing.expect(retrieved.eql(user));
}

test "should generate an ID if not provided" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "", "Jane Doe", 25, "admin"); // Empty ID will be replaced
    defer freeExternalUser(allocator, user, true);

    try collection.insertOne(io, log, &user, null);

    // Get all records to find the one we inserted
    const result = try collection.getAll(io, log, null);
    defer freeGetAllResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.records.len);

    const retrieved = result.records[0];
    try std.testing.expectEqualStrings("Jane Doe", retrieved.get("name").?.string);
    try std.testing.expect(retrieved.get("_id").?.string.len > 0); // ID should have been generated
    try std.testing.expectEqual(@as(usize, 36), retrieved.get("_id").?.string.len); // UUID format
}

test "should update a record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    defer freeExternalUser(allocator, user, false);

    try collection.insertOne(io, log, &user, null);

    var updates = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "age",
            .value = .{ .number = 31 },
        },
        .{
            .key = "role",
            .value = .{ .string = "admin" },
        },
    });
    defer updates.deinitFields(allocator);

    const updateResult = try collection.updateOne(io, log, "123e4567-e89b-12d3-a456-426614174000", updates, .{});
    try std.testing.expect(updateResult);

    var updated = (try collection.getOne(io, log, "123e4567-e89b-12d3-a456-426614174000")).?;
    defer updated.deinitFields(allocator);
    const expected = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 31, "admin");
    defer freeExternalUser(allocator, expected, false);
    try std.testing.expect(updated.eql(expected));
}

test "should return false when updating non-existent record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const nonExistentId = "123e4567-e89b-12d3-a456-000000000000";
    var updates = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "name",
            .value = .{ .string = "New Name" },
        },
    });
    defer updates.deinitFields(allocator);

    const updateResult = try collection.updateOne(io, log, nonExistentId, updates, .{});
    try std.testing.expect(!updateResult);
}

test "should upsert a record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const id = "123e4567-e89b-12d3-a456-426614174001";
    var updates = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "name",
            .value = .{ .string = "Upserted User" },
        },
        .{
            .key = "email",
            .value = .{ .string = "upsert@example.com" },
        },
        .{
            .key = "age",
            .value = .{ .number = 40 },
        },
        .{
            .key = "role",
            .value = .{ .string = "guest" },
        },
    });
    defer updates.deinitFields(allocator);

    const updateResult = try collection.updateOne(io, log, id, updates, .{ .upsert = true });
    try std.testing.expect(updateResult);

    var upserted = (try collection.getOne(io, log, id)).?;
    defer upserted.deinitFields(allocator);
    var expected = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = id },
        },
    });
    defer expected.deinitFields(allocator);
    for (updates.fields.items) |updateField| {
        try expected.put(allocator, updateField.key, updateField.value);
    }
    try std.testing.expect(upserted.eql(expected));
}

//
// The goal is that a whole record can be passed to updateOne without its id being stored twice. The method is to upsert a record that
// holds its id, then read the stored fields and look for the id among them.
//
test "an upsert leaves the id out of the fields" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const id = "123e4567-e89b-12d3-a456-426614174001";
    var record = try makeExternalUser(allocator, id, "User 1", 30, "user");
    defer record.deinitFields(allocator);
    defer allocator.free(record.get("email").?.string);

    try std.testing.expect(try collection.updateOne(io, log, id, record, .{ .upsert = true }));

    const stored = (try getRecord(collection, log, id)).?;
    try std.testing.expectEqualStrings(id, stored._id);
    try std.testing.expect(stored.fields.get("_id") == null);
    try std.testing.expectEqualStrings("User 1", stored.fields.get("name").?.string);
    try std.testing.expect(stored.metadata.get("fields").?.document.get("_id") == null);
}

test "should paginate through records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var users = [_]BsonDocument{
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "User 1", 30, "user"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "User 2", 35, "admin"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174003", "User 3", 25, "user"),
    };
    defer {
        for (&users) |*user| {
            freeExternalUser(allocator, user.*, false);
        }
    }

    // Insert all users
    for (&users) |*user| {
        try collection.insertOne(io, log, user, null);
    }

    // Get first page
    var result = try collection.getAll(io, log, null);
    var pages: std.ArrayList(bdb.collection.IGetAllResult) = .empty;
    defer {
        for (pages.items) |page| {
            freeGetAllResult(allocator, page);
        }
        pages.deinit(allocator);
    }
    try pages.append(allocator, result);
    try std.testing.expect(result.records.len > 0);
    try std.testing.expect(result.next != null);

    var allUsers: std.ArrayList(BsonDocument) = .empty;
    defer allUsers.deinit(allocator);
    try allUsers.appendSlice(allocator, result.records);

    // Continue pagination if there are more pages
    while (result.next) |next| {
        result = try collection.getAll(io, log, next);
        try pages.append(allocator, result);
        try allUsers.appendSlice(allocator, result.records);
    }

    // Check that all users were retrieved
    try std.testing.expectEqual(users.len, allUsers.items.len);

    // Check that each user was retrieved
    for (users) |user| {
        var found = false;
        for (allUsers.items) |retrieved| {
            if (std.mem.eql(u8, retrieved.get("_id").?.string, user.get("_id").?.string)) {
                found = true;
            }
        }
        try std.testing.expect(found);
    }
}

//
// The users of the sort index tests.
//
fn sortIndexTestUsers(allocator: std.mem.Allocator) ![3]BsonDocument {
    return .{
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "John Doe", 30, "user"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "Alice Smith", 25, "admin"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174003", "Bob Johnson", 35, "user"),
    };
}

test "should create and use a sort index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var users = try sortIndexTestUsers(allocator);
    defer {
        for (&users) |*user| {
            freeExternalUser(allocator, user.*, false);
        }
    }

    // Insert all users
    for (&users) |*user| {
        try collection.insertOne(io, log, user, null);
    }

    // Create an index on the age field
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);

    // Get sorted records
    const result = try (try collection.sortIndex("age", .asc)).getPage(io, log, null);
    defer freeSortIndexPage(allocator, result);

    // Check that the records are sorted by age
    try std.testing.expectEqual(users.len, result.records.len);
    try std.testing.expectEqual(@as(f64, 25), result.records[0].get("age").?.number); // Alice
    try std.testing.expectEqual(@as(f64, 30), result.records[1].get("age").?.number); // John
    try std.testing.expectEqual(@as(f64, 35), result.records[2].get("age").?.number); // Bob
}

test "should find records by index value" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var users = [_]BsonDocument{
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "User 1", 30, "user"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174002", "User 2", 35, "admin"),
        try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174003", "User 3", 30, "user"),
    };
    defer {
        for (&users) |*user| {
            freeExternalUser(allocator, user.*, false);
        }
    }

    // Insert all users
    for (&users) |*user| {
        try collection.insertOne(io, log, user, null);
    }

    // Create an index on the role field
    try (try collection.sortIndex("role", .asc)).ensure(io, log, collection, .string);

    // Find users with role 'user'
    const userRoleResults = try (try collection.sortIndex("role", .asc)).findByValue(io, log, .{ .string = "user" }, null);
    defer freeSortIndexRecords(allocator, userRoleResults);
    try std.testing.expectEqual(@as(usize, 2), userRoleResults.len);
    for (userRoleResults) |userRoleResult| {
        try std.testing.expectEqualStrings("user", userRoleResult.get("role").?.string);
    }

    // Find users with role 'admin'
    const adminRoleResults = try (try collection.sortIndex("role", .asc)).findByValue(io, log, .{ .string = "admin" }, null);
    defer freeSortIndexRecords(allocator, adminRoleResults);
    try std.testing.expectEqual(@as(usize, 1), adminRoleResults.len);
    try std.testing.expectEqualStrings("admin", adminRoleResults[0].get("role").?.string);

    // Create an index on the age field
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);

    // Find users with age 30
    const age30Results = try (try collection.sortIndex("age", .asc)).findByValue(io, log, .{ .number = 30 }, null);
    defer freeSortIndexRecords(allocator, age30Results);
    try std.testing.expectEqual(@as(usize, 2), age30Results.len);
    for (age30Results) |age30Result| {
        try std.testing.expectEqual(@as(f64, 30), age30Result.get("age").?.number);
    }
}

test "should support pagination with sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var users = try sortIndexTestUsers(allocator);
    defer {
        for (&users) |*user| {
            freeExternalUser(allocator, user.*, false);
        }
    }

    // Insert users
    for (&users) |*user| {
        try collection.insertOne(io, log, user, null);
    }

    // Create an index on age
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);

    // Get first page
    var result = try (try collection.sortIndex("age", .asc)).getPage(io, log, null);
    var pages: std.ArrayList(bdb.sort_index.ISortIndexResult) = .empty;
    defer {
        for (pages.items) |page| {
            freeSortIndexPage(allocator, page);
        }
        pages.deinit(allocator);
    }
    try pages.append(allocator, result);
    try std.testing.expect(result.records.len > 0);
    try std.testing.expectEqual(@as(i64, 3), result.totalRecords);
    try std.testing.expect(result.totalPages > 0);

    // Collect all records across pages
    var allRecords: std.ArrayList(BsonDocument) = .empty;
    defer allRecords.deinit(allocator);
    try allRecords.appendSlice(allocator, result.records);
    var currentPageId = result.nextPageId;

    while (currentPageId) |pageId| {
        result = try (try collection.sortIndex("age", .asc)).getPage(io, log, pageId);
        try pages.append(allocator, result);
        try allRecords.appendSlice(allocator, result.records);
        currentPageId = result.nextPageId;
    }

    // Verify we got all records
    try std.testing.expectEqual(@as(usize, 3), allRecords.items.len);

    // Verify they're sorted correctly
    try std.testing.expectEqual(@as(f64, 25), allRecords.items[0].get("age").?.number); // Alice
    try std.testing.expectEqual(@as(f64, 30), allRecords.items[1].get("age").?.number); // John
    try std.testing.expectEqual(@as(f64, 35), allRecords.items[2].get("age").?.number); // Bob
}

test "should support descending order with sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var users = try sortIndexTestUsers(allocator);
    defer {
        for (&users) |*user| {
            freeExternalUser(allocator, user.*, false);
        }
    }

    // Insert users
    for (&users) |*user| {
        try collection.insertOne(io, log, user, null);
    }

    // Create a descending index on age
    try (try collection.sortIndex("age", .desc)).ensure(io, log, collection, .number);

    // Get sorted records in descending order
    const result = try (try collection.sortIndex("age", .desc)).getPage(io, log, null);
    defer freeSortIndexPage(allocator, result);

    // Verify records are sorted in descending order
    try std.testing.expectEqual(users.len, result.records.len);
    try std.testing.expectEqual(@as(f64, 35), result.records[0].get("age").?.number); // Bob first
    try std.testing.expectEqual(@as(f64, 30), result.records[1].get("age").?.number); // John second
    try std.testing.expectEqual(@as(f64, 25), result.records[2].get("age").?.number); // Alice last
}

test "should throw when inserting a record with a duplicate ID" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    defer freeExternalUser(allocator, user, false);

    try collection.insertOne(io, log, &user, null);

    try std.testing.expectError(error.Thrown, collection.insertOne(io, log, &user, null));
}

//
// insertOne stores the record's fields apart from its id and stamps the time it was written, as
// toInternal does.
//
test "insertOne stores the fields apart from the id and stamps the write time" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    defer freeExternalUser(allocator, user, false);

    try collection.insertOne(io, log, &user, 1234);

    const stored = (try getRecord(collection, log, "123e4567-e89b-12d3-a456-426614174000")).?;
    try std.testing.expect(stored.fields.get("_id") == null);
    try std.testing.expectEqualStrings("name", stored.fields.fields.items[0].key);
    try std.testing.expectEqual(@as(f64, 1234), stored.metadata.get("timestamp").?.number);
}

//
// insertOne gives a record a new id when its `_id` is falsy (`if (!record._id)`), and a truthy `_id` that is not a
// string cannot be read as a record id, so it throws instead of being replaced.
//
test "insertOne generates an id for a falsy _id and throws for an _id that is not a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();

    var zeroId = try makeExternalUser(allocator, "", "Jane Doe", 25, "admin");
    defer freeExternalUser(allocator, zeroId, true);
    try zeroId.put(allocator, "_id", .{
        .number = 0,
    });
    try collection.insertOne(io, log, &zeroId, null);
    try std.testing.expect(zeroId.get("_id").? == .string);
    try std.testing.expect((try getRecord(collection, log, zeroId.get("_id").?.string)) != null);

    var numberId = try makeExternalUser(allocator, "", "John Doe", 30, "user");
    defer freeExternalUser(allocator, numberId, false);
    try numberId.put(allocator, "_id", .{
        .number = 5,
    });
    try std.testing.expectError(error.Thrown, collection.insertOne(io, log, &numberId, null));
    try std.testing.expectEqualStrings("Record ID must be a string, not number", errors.lastErrorMessage());
}

//
// getAll reads its continuation token with `parseInt(next)`: "-2" starts two shards before the first (shards that
// hold nothing), so the listing still reaches the records in the first shard, and " 0x0" is shard 0 as well.
//
test "getAll reads its continuation token like parseInt" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "", "Jane Doe", 25, "admin");
    defer freeExternalUser(allocator, user, true);
    try collection.insertOne(io, log, &user, null);

    const fromStart = try collection.getAll(io, log, null);
    defer freeGetAllResult(allocator, fromStart);
    try std.testing.expectEqual(@as(usize, 1), fromStart.records.len);

    const fromNegative = try collection.getAll(io, log, "-2");
    defer freeGetAllResult(allocator, fromNegative);
    try std.testing.expectEqual(@as(usize, 1), fromNegative.records.len);
    try std.testing.expectEqualStrings(fromStart.next.?, fromNegative.next.?);

    const fromHex = try collection.getAll(io, log, " 0x0");
    defer freeGetAllResult(allocator, fromHex);
    try std.testing.expectEqual(@as(usize, 1), fromHex.records.len);

    const fromNothing = try collection.getAll(io, log, "abc");
    defer freeGetAllResult(allocator, fromNothing);
    try std.testing.expectEqual(@as(usize, 0), fromNothing.records.len);
    try std.testing.expect(fromNothing.next == null);
}

//
// getAll reads its token with `next ? parseInt(next) : 0`, and an empty string is falsy, so an empty token means the
// listing starts at the first shard rather than at shard zero of a parse of nothing.
//
test "getAll treats an empty continuation token as no token" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    var user = try makeExternalUser(allocator, "", "Jane Doe", 25, "admin");
    defer freeExternalUser(allocator, user, true);
    try collection.insertOne(io, log, &user, null);

    const fromNothing = try collection.getAll(io, log, null);
    defer freeGetAllResult(allocator, fromNothing);
    const fromEmpty = try collection.getAll(io, log, "");
    defer freeGetAllResult(allocator, fromEmpty);
    try std.testing.expectEqual(fromNothing.records.len, fromEmpty.records.len);
    try std.testing.expectEqual(@as(usize, 1), fromEmpty.records.len);
    try std.testing.expectEqualStrings(fromNothing.next.?, fromEmpty.next.?);
}

test "insertOne adds the record to every sort index the collection has, and sortIndexes skips directories that are not sort indexes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const older = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "Older", 40, "user");
    defer allocator.free(older.fields.get("email").?.string);
    try collection.setInternalRecord(io, log, older);
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);
    try (try collection.sortIndex("name", .desc)).ensure(io, log, collection, .string);
    try storage.putFile("indexes/users/notes/readme.txt", "not a sort index");
    try collection.commit(io, log);

    var user = try makeExternalUser(allocator, "123e4567-e89b-12d3-a456-426614174001", "Younger", 20, "user");
    defer freeExternalUser(allocator, user, false);
    try collection.insertOne(io, log, &user, null);

    const indexes = try collection.sortIndexes(io);
    defer freeSortIndexes(allocator, indexes);
    try std.testing.expectEqual(@as(usize, 2), indexes.len);
    const byAge = try sort_index_walk.sortIndexValues(allocator, io, log, try collection.sortIndex("age", .asc));
    defer allocator.free(byAge);
    try std.testing.expectEqual(@as(usize, 2), byAge.len);
    try std.testing.expectEqual(@as(f64, 20), byAge[0].number);
    const byName = try sort_index_walk.sortIndexValues(allocator, io, log, try collection.sortIndex("name", .desc));
    defer allocator.free(byName);
    try std.testing.expectEqual(@as(usize, 2), byName.len);
    try std.testing.expectEqualStrings("Younger", byName[0].string);

    // Once committed, the sort indexes and the pages they loaded stay in memory for the next read.
    try collection.commit(io, log);
    const sortIndex = try collection.sortIndex("age", .asc);
    try std.testing.expect(sortIndex.leafCache.count() > 0);
    const page = try sortIndex.getPage(io, log, null);
    defer freeSortIndexPage(allocator, page);
    try std.testing.expectEqual(@as(usize, 2), page.records.len);
}

test "flushCaches drops committed shards and leaf pages but keeps uncommitted shards" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    const user = try makeUser(allocator, "123e4567-e89b-12d3-a456-426614174000", "John Doe", 30, "user");
    const email = user.fields.get("email").?.string;
    defer allocator.free(email);
    try collection.setInternalRecord(io, log, user);
    try (try collection.sortIndex("age", .asc)).ensure(io, log, collection, .number);

    collection.flushCaches();
    try std.testing.expect(collection.shardCache.count() > 0);

    try collection.commit(io, log);
    try std.testing.expect(collection.shardCache.count() > 0);
    const age_index = try collection.sortIndex("age", .asc);
    const page = try age_index.getPage(io, log, null);
    defer freeSortIndexPage(allocator, page);
    try std.testing.expect(age_index.leafCache.count() > 0);

    collection.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), collection.shardCache.count());
    try std.testing.expectEqual(@as(usize, 0), (try collection.sortIndex("age", .asc)).leafCache.count());

    const loaded = try getRecord(collection, log, "123e4567-e89b-12d3-a456-426614174000");
    try std.testing.expect(loaded != null);
}

//
// The goal is that the collection's merkle tree does not depend on shards that have been freed. The method is to save and flush after
// each record, with records in more than one shard and two in the same one, then read the saved tree and look for each shard in it.
//
test "commits after flushCaches keep the merkle tree naming every shard" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const collection = try newCollection(allocator, &storage);
    defer collection.deinit();
    // The record made first is set again at the end, which updates its shard's leaf instead of adding one.
    const recordIds = [_][]const u8{
        "123e4567-e89b-12d3-a456-426614174000",
        "123e4567-e89b-12d3-a456-426614174001",
        "123e4567-e89b-12d3-a456-426614174002",
        "123e4567-e89b-12d3-a456-426614174000",
    };
    var emails: [recordIds.len][]const u8 = undefined;
    var emailCount: usize = 0;
    defer for (emails[0..emailCount]) |email| {
        allocator.free(email);
    };
    for (recordIds) |recordId| {
        const user = try makeUser(allocator, recordId, "John Doe", 30, "user");
        emails[emailCount] = user.fields.get("email").?.string;
        emailCount += 1;
        try collection.setInternalRecord(io, log, user);
        try collection.commit(io, log);
        collection.flushCaches();
    }

    const reopened = try newCollection(allocator, &storage);
    defer reopened.deinit();
    const savedTree = (try (try reopened.merkleTree()).get(io, log)).?;
    var shardIds: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var names = shardIds.keyIterator();
        while (names.next()) |shardId| {
            allocator.free(shardId.*);
        }
        shardIds.deinit(allocator);
    }
    for (recordIds) |recordId| {
        const shardId = try reopened.getShardId(recordId);
        try std.testing.expect(merkle_tree.findItemInTree(savedTree.sort, shardId) != null);
        if (shardIds.contains(shardId)) {
            allocator.free(shardId);
        }
        else {
            try shardIds.put(allocator, shardId, {});
        }
    }
    try std.testing.expect(shardIds.count() > 1);
    try std.testing.expectEqual(@as(u64, shardIds.count()), savedTree.sort.?.leafCount);
}
