const std = @import("std");
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const fixtures = @import("fixtures.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const bson = serialization_zig.bson;
const BsonShard = bdb.shard.BsonShard;
const IInternalRecord = bdb.shard.IInternalRecord;
const getRecordKey = bdb.shard.getRecordKey;
const errors = utils.errors;

const io = std.testing.io;

//
// The database root used by the tests.
//
const testBsonDbPath = "";

//
// The collection used by the tests.
//
const testCollectionName = "test";

//
// Generates ids for the shard merkle trees.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

//
// Creates a shard over a storage.
//
fn newTestShard(allocator: std.mem.Allocator, shardId: []const u8, storage: *MemoryStorage) BsonShard {
    return BsonShard.init(allocator, shardId, storage.asStorage(), testBsonDbPath, testCollectionName, test_uuid_generator.uuidGenerator());
}

//
// Creates a record with a name field.
//
fn makeRecord(allocator: std.mem.Allocator, id: []const u8, name: []const u8) !IInternalRecord {
    return .{
        ._id = id,
        .fields = try bson.BsonDocument.fromFields(allocator, &.{.{ .key = "name", .value = .{ .string = name } }}),
        .metadata = .empty,
    };
}

//
// Asserts two records are deeply equal.
//
fn expectRecordEqual(expected: IInternalRecord, actual: ?IInternalRecord) !void {
    try std.testing.expect(actual != null);
    try std.testing.expectEqualStrings(expected._id, actual.?._id);
    try std.testing.expect(expected.fields.eql(actual.?.fields));
    try std.testing.expect(expected.metadata.eql(actual.?.metadata));
}

//
// Record ids used by the tests.
//
const recordId1 = "123e4567-e89b-12d3-a456-426614174000";

//
// A second record id.
//
const recordId2 = "aabbccdd-1122-3344-5566-778899aabbcc";

//
// A third record id (sorts first).
//
const recordId3 = "00000000-0000-0000-0000-000000000001";

test "normalizeShardRecordId strips dashes and returns 32-char hex" {
    const result = try getRecordKey(std.testing.allocator, recordId1);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", result);
    try std.testing.expectEqual(@as(usize, 32), result.len);
}

test "normalizeShardRecordId accepts already-normalized id" {
    const result = try getRecordKey(std.testing.allocator, "123e4567e89b12d3a456426614174000");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", result);
}

test "normalizeShardRecordId throws for an invalid id" {
    try std.testing.expectError(error.Thrown, getRecordKey(std.testing.allocator, "not-a-uuid"));
    try std.testing.expectEqualStrings("Invalid record ID not-a-uuid with length 0", errors.lastErrorMessage());
}

test "getRecordKey lowercases and truncates at invalid hex like Buffer.from" {
    const normalized = try getRecordKey(std.testing.allocator, "123E4567-E89B-12D3-A456-426614174000");
    defer std.testing.allocator.free(normalized);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", normalized);
    try std.testing.expectError(error.Thrown, getRecordKey(std.testing.allocator, "123e4567-e89b-12d3-a456-4266141740zz"));
    try std.testing.expectEqualStrings("Invalid record ID 123e4567-e89b-12d3-a456-4266141740zz with length 15", errors.lastErrorMessage());
}

//
// Buffer.from(id.replace(/-/g, ""), "hex") decodes whole pairs of hex digits, so a trailing odd digit is dropped rather
// than refused. An id of 33 hex digits is therefore the same 16 bytes as the 32 digit one it starts with.
//
test "getRecordKey drops a trailing odd hex digit the way Buffer.from does" {
    const withDash = try getRecordKey(std.testing.allocator, "123e4567-e89b-12d3-a456-426614174000a");
    defer std.testing.allocator.free(withDash);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", withDash);
    const withoutDash = try getRecordKey(std.testing.allocator, "123e4567e89b12d3a456426614174000a");
    defer std.testing.allocator.free(withoutDash);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", withoutDash);
}

//
// The other side of the same rule: an id whose hex digits run out at an odd count decodes to fewer than 16 bytes and is
// refused, and the length in the message is the number of whole pairs that did decode, not the digit count.
//
test "getRecordKey refuses an odd run of hex digits, reporting the whole pairs it decoded" {
    try std.testing.expectError(error.Thrown, getRecordKey(std.testing.allocator, "123e4567-e89b-12d3-a456-4266141740a"));
    try std.testing.expectEqualStrings("Invalid record ID 123e4567-e89b-12d3-a456-4266141740a with length 15", errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, getRecordKey(std.testing.allocator, "123456"));
    try std.testing.expectEqualStrings("Invalid record ID 123456 with length 3", errors.lastErrorMessage());
}

//
// Dashes are removed before the decoding, so an id that is nothing but dashes decodes to nothing, and an id whose dashes
// only pad an odd digit count still decodes the whole pairs.
//
test "getRecordKey removes every dash before decoding, so a run of them decodes to nothing" {
    try std.testing.expectError(error.Thrown, getRecordKey(std.testing.allocator, "----"));
    try std.testing.expectEqualStrings("Invalid record ID ---- with length 0", errors.lastErrorMessage());
    const result = try getRecordKey(std.testing.allocator, "--1--2--3--e--4--5--6--7--e--8--9--b--1--2--d--3--a--4--5--6--4--2--6--6--1--4--1--7--4--0--0--0--");
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("123e4567e89b12d3a456426614174000", result);
}

test "BsonShard markDirty sets dirty flag" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    try std.testing.expect(!shard.dirty());
    shard.markDirty();
    try std.testing.expect(shard.dirty());
}

test "BsonShard markClean clears dirty flag" {
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    shard.markDirty();
    shard.markClean();
    try std.testing.expect(!shard.dirty());
}

test "BsonShard load with missing file leaves empty records map" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    try shard.load(io, log);
    try std.testing.expectEqual(@as(usize, 0), (try shard.records(io, log)).count());
}

test "BsonShard load is idempotent - second call does not reset records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try shard.load(io, log); // should be a no-op because _records is already set
    try std.testing.expectEqual(@as(usize, 1), (try shard.records(io, log)).count());
}

test "BsonShard setRecord marks shard dirty" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try std.testing.expect(!shard.dirty());
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try std.testing.expect(shard.dirty());
}

test "BsonShard record returns undefined for unknown id" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    try std.testing.expect((try shard.record(io, log, recordId1)) == null);
}

test "BsonShard setRecord and record round-trip" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const rec = try makeRecord(allocator, recordId1, "a");
    try shard.setRecord(io, log, recordId1, rec);
    try expectRecordEqual(rec, try shard.record(io, log, recordId1));
}

test "BsonShard setRecord stores multiple records independently" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const rec1 = try makeRecord(allocator, recordId1, "a");
    const rec2 = try makeRecord(allocator, recordId2, "b");
    try shard.setRecord(io, log, recordId1, rec1);
    try shard.setRecord(io, log, recordId2, rec2);
    try std.testing.expectEqual(@as(usize, 2), (try shard.records(io, log)).count());
    try expectRecordEqual(rec1, try shard.record(io, log, recordId1));
    try expectRecordEqual(rec2, try shard.record(io, log, recordId2));
}

test "BsonShard deleteRecord removes the record and keeps dirty" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try shard.deleteRecord(io, log, recordId1);
    try std.testing.expect(shard.dirty());
    try std.testing.expect((try shard.record(io, log, recordId1)) == null);
}

test "BsonShard deleteRecord on nonexistent id does not throw" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    try shard.deleteRecord(io, log, recordId1);
}

test "BsonShard deleteRecord leaves other records intact" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const rec1 = try makeRecord(allocator, recordId1, "a");
    const rec2 = try makeRecord(allocator, recordId2, "b");
    try shard.setRecord(io, log, recordId1, rec1);
    try shard.setRecord(io, log, recordId2, rec2);
    try shard.deleteRecord(io, log, recordId1);
    try std.testing.expect((try shard.record(io, log, recordId1)) == null);
    try expectRecordEqual(rec2, try shard.record(io, log, recordId2));
}

test "BsonShard setRecord getRecord deleteRecord use normalized ids" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const record = try makeRecord(allocator, recordId1, "a");
    try std.testing.expect(!shard.dirty());
    try shard.setRecord(io, log, recordId1, record);
    try std.testing.expect(shard.dirty());
    try expectRecordEqual(record, try shard.record(io, log, recordId1));
    try shard.deleteRecord(io, log, recordId1);
    try std.testing.expect(shard.dirty());
    try std.testing.expect((try shard.record(io, log, recordId1)) == null);
}

test "BsonShard setRecord builds merkle tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "0", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    const tree = try (try shard.merkleTree()).get(io, log);
    try std.testing.expect(tree != null);
    try std.testing.expect(tree.?.sort != null);
}

test "BsonShard deleteRecord drops merkle tree when the last record is removed" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "0", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try shard.deleteRecord(io, log, recordId1);
    try std.testing.expect((try (try shard.merkleTree()).get(io, log)) == null);
}

test "BsonShard merkle tree is not undefined when one record remains after delete" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "0", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try shard.setRecord(io, log, recordId2, try makeRecord(allocator, recordId2, "b"));
    try shard.deleteRecord(io, log, recordId1);
    try std.testing.expect((try (try shard.merkleTree()).get(io, log)) != null);
}

test "BsonShard commit is a no-op when not dirty" {
    const log = utils.mute_log.MuteLog.init();
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);
    var shard = newTestShard(std.testing.allocator, "s1", &storage);
    defer shard.deinit();
    try shard.commit(io, log); // should not throw or write anything
    try std.testing.expect(!shard.dirty());
    try std.testing.expectEqual(@as(usize, 0), storage.files.count());
}

test "BsonShard commit persists records and clears dirty flag" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "hello"));
    try shard.commit(io, log);
    try std.testing.expect(!shard.dirty());
    try std.testing.expect(storage.getFile("collections/test/shards/s1") != null);
    try std.testing.expect(storage.getFile("collections/test/shards/s1.dat") != null);
}

test "BsonShard commit refuses to write a record whose id is not 16 bytes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();

    // The map handed out by records() can be written to directly, which skips the id check that setRecord makes.
    // The map owns its keys, so this one is an owned copy like the ones setRecord makes.
    try (try shard.records(io, log)).put(allocator, try allocator.dupe(u8, "not-valid"), try makeRecord(allocator, "not-valid", "hello"));
    shard.markDirty();
    try std.testing.expectError(error.Thrown, shard.commit(io, log));
    try std.testing.expectEqualStrings("Invalid record ID not-valid with length 0", errors.lastErrorMessage());
}

//
// The shard file holds each record's own `_id` as 16 bytes, so a record whose `_id` is not a record id cannot be
// written, even when it was stored under a valid key.
//
test "BsonShard commit throws for a record whose _id is not a record id" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, "not-a-record-id", "hello"));

    try std.testing.expectError(error.Thrown, shard.commit(io, log));
    try std.testing.expectEqualStrings("Invalid record ID not-a-record-id with length 0", errors.lastErrorMessage());
}

test "BsonShard commit round-trips records through storage" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const rec = try makeRecord(allocator, recordId1, "hello");
    try shard.setRecord(io, log, recordId1, rec);
    try shard.commit(io, log);

    // Load a fresh shard from the same storage
    var shard2 = newTestShard(allocator, "s1", &storage);
    defer shard2.deinit();
    try shard2.load(io, log);
    try std.testing.expectEqual(@as(usize, 1), (try shard2.records(io, log)).count());
    try expectRecordEqual(rec, try shard2.record(io, log, recordId1));
}

test "BsonShard commit round-trips multiple records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    const rec1 = try makeRecord(allocator, recordId1, "a");
    const rec2 = try makeRecord(allocator, recordId2, "b");
    const rec3 = try makeRecord(allocator, recordId3, "c");
    try shard.setRecord(io, log, recordId1, rec1);
    try shard.setRecord(io, log, recordId2, rec2);
    try shard.setRecord(io, log, recordId3, rec3);
    try shard.commit(io, log);

    var shard2 = newTestShard(allocator, "s1", &storage);
    defer shard2.deinit();
    try shard2.load(io, log);
    try std.testing.expectEqual(@as(usize, 3), (try shard2.records(io, log)).count());
    try expectRecordEqual(rec1, try shard2.record(io, log, recordId1));
    try expectRecordEqual(rec2, try shard2.record(io, log, recordId2));
    try expectRecordEqual(rec3, try shard2.record(io, log, recordId3));

    // Records are written sorted by id (localeCompare), so they load in that order.
    const loadedIds = (try shard2.records(io, log)).values();
    try std.testing.expectEqualStrings(recordId3, loadedIds[0]._id);
    try std.testing.expectEqualStrings(recordId1, loadedIds[1]._id);
    try std.testing.expectEqualStrings(recordId2, loadedIds[2]._id);
}

test "BsonShard commit deletes file when all records are removed" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    var shard = newTestShard(allocator, "s1", &storage);
    defer shard.deinit();
    try shard.setRecord(io, log, recordId1, try makeRecord(allocator, recordId1, "a"));
    try shard.commit(io, log);

    try shard.deleteRecord(io, log, recordId1);
    try shard.commit(io, log);
    try std.testing.expect(!shard.dirty());
    try std.testing.expect(storage.getFile("collections/test/shards/s1") == null);
    try std.testing.expect(storage.getFile("collections/test/shards/s1.dat") == null);

    // A fresh shard should see no records
    var shard2 = newTestShard(allocator, "s1", &storage);
    defer shard2.deinit();
    try shard2.load(io, log);
    try std.testing.expectEqual(@as(usize, 0), (try shard2.records(io, log)).count());
}

test "BsonShard loads a stored version 1 shard file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit(allocator);
    const shardV1 = try fixtures.readFixture(allocator, io, "shard-v1.bin");
    defer allocator.free(shardV1);
    try storage.putFile("collections/test/shards/v1", shardV1);
    var shard = newTestShard(allocator, "v1", &storage);
    defer shard.deinit();
    const records = try shard.records(io, log);
    try std.testing.expectEqual(@as(usize, 2), records.count());
    const first = (try shard.record(io, log, "0f8fad5b-d9cb-469f-a165-70867728950e")).?;
    try std.testing.expectEqualStrings("0f8fad5b-d9cb-469f-a165-70867728950e", first._id);
    try std.testing.expectEqualStrings("abc", first.fields.get("hash").?.string);
    try std.testing.expectEqual(@as(usize, 0), first.metadata.count());
    const second = (try shard.record(io, log, "123e4567-e89b-12d3-a456-426614174000")).?;
    try std.testing.expectEqual(@as(i64, 1609545600000), second.fields.get("photoDate").?.date);
}

test "BsonShard writes the same shard payload as the test database records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try source.loadDirectory(io, fixtures.TEST_DBS_DIR ++ "/50-assets/.db/bson", "db");
    var destination = MemoryStorage.init(allocator);
    defer destination.deinit(allocator);
    var compared: usize = 0;
    for (source.files.keys()) |filePath| {
        if (!std.mem.startsWith(u8, filePath, "db/collections/metadata/shards/") or std.mem.endsWith(u8, filePath, ".dat")) {
            continue;
        }
        const shardId = filePath["db/collections/metadata/shards/".len..];
        var sourceShard = BsonShard.init(allocator, shardId, source.asStorage(), "db", "metadata", test_uuid_generator.uuidGenerator());
        defer sourceShard.deinit();
        var destinationShard = BsonShard.init(allocator, shardId, destination.asStorage(), "db", "metadata", test_uuid_generator.uuidGenerator());
        defer destinationShard.deinit();
        const records = try sourceShard.records(io, log);
        // Insert in reverse order to prove the file is sorted by id on write.
        var recordIndex = records.count();
        while (recordIndex > 0) {
            recordIndex -= 1;
            const record = records.values()[recordIndex];
            // The destination shard copies the record into its map but shares the source's allocations, so it frees
            // neither them nor their document arrays.
            var copiedRecord = record;
            copiedRecord.ownsAllocations = false;
            copiedRecord.ownsDocumentArrays = false;
            try destinationShard.setRecord(io, log, record._id, copiedRecord);
        }
        try destinationShard.commit(io, log);

        // Some checked in files use the legacy framing [version][payload][checksum]; the current one adds the type
        // code [version]["SHAR"][payload][checksum]. Current files are identical, legacy ones have the same payload.
        const sourceFile = source.getFile(filePath).?;
        const destinationFile = destination.getFile(filePath).?;
        if (std.mem.eql(u8, sourceFile[4..8], "SHAR")) {
            try std.testing.expectEqualSlices(u8, sourceFile, destinationFile);
        }
        else {
            try std.testing.expectEqualStrings("SHAR", destinationFile[4..8]);
            try std.testing.expectEqualSlices(u8, sourceFile[0..4], destinationFile[0..4]);
            try std.testing.expectEqualSlices(u8, sourceFile[4 .. sourceFile.len - 32], destinationFile[8 .. destinationFile.len - 32]);
        }

        // The record hashes equal the hashes stored in the shard merkle tree.
        const sourceTree = (try (try sourceShard.merkleTree()).get(io, log)).?;
        const destinationTree = (try (try destinationShard.merkleTree()).get(io, log)).?;
        try std.testing.expectEqualSlices(u8, sourceTree.merkle.?.hash, destinationTree.merkle.?.hash);
        compared += 1;
    }
    try std.testing.expect(compared > 10);
}
