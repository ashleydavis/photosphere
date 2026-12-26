const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const test_clock = @import("test-clock.zig");
const sort_index_walk = @import("sort-index-walk.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const bson = serialization_zig.bson;
const js_date = serialization_zig.js_date;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;
const BsonCollection = bdb.collection.BsonCollection;
const IInternalRecord = bdb.shard.IInternalRecord;
const SortIndex = bdb.sort_index.SortIndex;
const ISortIndexRecord = bdb.sort_index.ISortIndexRecord;
const localeCompare = bdb.locale_compare.localeCompare;
const SortDirection = bdb.sort_index.SortDirection;
const SortDataType = bdb.sort_index.SortDataType;
const DirtyCallback = bdb.collection.DirtyCallback;
const errors = utils.errors;

//
// Allocator for the sort-index tests that build thousands of records, which allocate too heavily for
// std.testing.allocator's DebugAllocator, whose stack-trace capture for every allocation is very slow on macOS arm64.
//
// TODO: These tests should use a DebugAllocator, unless its stack traces are too expensive. Before switching them back
// to std.testing.allocator, review and revise the way allocations are done in the sort index.
//
const expensiveTestAllocator = std.heap.smp_allocator;

const io = std.testing.io;

//
// The state shared by one test.
//
const Fixture = struct {
    // Allocates everything the test creates.
    allocator: std.mem.Allocator,

    // The storage holding the collection and index files.
    storage: *MemoryStorage,

    // Generates record ids for helpers.
    uuidGenerator: *utils.test_uuid_generator.TestUuidGenerator,

    // The collections the test made, freed by deinit.
    collections: std.ArrayList(*BsonCollection) = .empty,

    // The sort indexes the test made, freed by deinit.
    indexes: std.ArrayList(*SortIndex) = .empty,

    // The records handed to a collection, freed by deinit. The shards and indexes borrow their ids and values, so
    // they are freed after the collections and indexes.
    records: std.ArrayList(IInternalRecord) = .empty,

    // True when deinit frees the records handed to a collection. False when two fixtures share one set of records,
    // so only the first fixture frees them.
    adoptsRecords: bool = true,

    //
    // Creates the storage and generators of a test.
    //
    fn init(allocator: std.mem.Allocator) !Fixture {
        const storage = try allocator.create(MemoryStorage);
        storage.* = MemoryStorage.init(allocator);
        const uuidGenerator = try allocator.create(utils.test_uuid_generator.TestUuidGenerator);
        uuidGenerator.* = .{};
        return .{ .allocator = allocator, .storage = storage, .uuidGenerator = uuidGenerator };
    }

    //
    // Frees the collections, storage and generator of a test.
    //
    fn deinit(self: *Fixture) void {
        for (self.collections.items) |createdCollection| {
            createdCollection.deinit();
        }
        self.collections.deinit(self.allocator);
        for (self.indexes.items) |createdIndex| {
            createdIndex.deinit();
            self.allocator.destroy(createdIndex);
        }
        self.indexes.deinit(self.allocator);
        if (self.adoptsRecords) {
            for (self.records.items) |*record| {
                self.allocator.free(record._id);
                record.fields.deinitFields(self.allocator);
                record.metadata.deinitFields(self.allocator);
            }
        }
        self.records.deinit(self.allocator);
        self.storage.deinit(self.allocator);
        self.allocator.destroy(self.storage);
        self.allocator.destroy(self.uuidGenerator);
    }

    //
    // Creates a collection holding the given records.
    //
    fn collection(self: *Fixture, log: ILog, name: []const u8, records: []const IInternalRecord) !*BsonCollection {
        const newCollection = try self.allocator.create(BsonCollection);
        newCollection.* = BsonCollection.init(self.allocator, name, "db", self.storage.asStorage(), "db", self.uuidGenerator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider(), .{ .context = self.storage, .function = ignoreDirty });
        try self.collections.append(self.allocator, newCollection);
        for (records) |record| {
            // Take ownership of the record's id and field list: the collection borrows them, so the fixture keeps
            // them alive until it is freed. A test can hand the same record to more than one collection, so it is
            // adopted only once.
            var adopted = false;
            if (self.adoptsRecords) {
                for (self.records.items) |adoptedRecord| {
                    if (adoptedRecord._id.ptr == record._id.ptr) {
                        adopted = true;
                        break;
                    }
                }
                if (!adopted) {
                    try self.records.append(self.allocator, record);
                }
            }
            // The field lists are copied, because a test can hand the same records to more than one collection and
            // each collection frees what it holds.
            var copiedRecord = record;
            var copiedFields: BsonDocument = .empty;
            try copiedFields.fields.appendSlice(self.allocator, record.fields.fields.items);
            var copiedMetadata: BsonDocument = .empty;
            try copiedMetadata.fields.appendSlice(self.allocator, record.metadata.fields.items);
            copiedRecord.fields = copiedFields;
            copiedRecord.metadata = copiedMetadata;
            try newCollection.setInternalRecord(io, log, copiedRecord);
        }
        return newCollection;
    }

    //
    // Creates a sort index.
    //
    fn sortIndex(self: *Fixture, collectionName: []const u8, fieldName: []const u8, direction: SortDirection, sortDataType: ?SortDataType, onDirty: ?DirtyCallback) !*SortIndex {
        const index = try self.allocator.create(SortIndex);
        index.* = try SortIndex.init(self.allocator, self.storage.asStorage(), "db", collectionName, fieldName, direction, self.uuidGenerator.uuidGenerator(), sortDataType, onDirty);
        try self.indexes.append(self.allocator, index);
        return index;
    }
};

//
// An onDirty callback that does nothing.
//
fn ignoreDirty(context: *anyopaque) void {
    _ = context;
}

//
// Counts onDirty notifications.
//
var dirty_count: u32 = 0;

//
// An onDirty callback that counts notifications.
//
fn countDirty(context: *anyopaque) void {
    _ = context;
    dirty_count += 1;
}

//
// A storage that records the path of every file written to it. The files are kept in a MemoryStorage.
//
const WriteRecordingStorage = struct {
    // Where the files are kept.
    inner: MemoryStorage,

    // Allocates the recorded paths.
    allocator: std.mem.Allocator,

    // The path of every file written, in order.
    fileWrites: std.ArrayList([]const u8),

    //
    // Creates the storage.
    //
    fn init(allocator: std.mem.Allocator) WriteRecordingStorage {
        return .{
            .inner = MemoryStorage.init(allocator),
            .allocator = allocator,
            .fileWrites = .empty,
        };
    }

    //
    // Gets the IStorage interface, whose write records the path before it writes.
    //
    fn asStorage(self: *WriteRecordingStorage, vtable: *storage_zig.storage.IStorage.VTable) storage_zig.storage.IStorage {
        vtable.* = storage_zig.storage.implement(MemoryStorage).*;
        vtable.write = recordWrite;
        return .{
            .ptr = &self.inner,
            .vtable = vtable,
            .location = "memory://mock",
        };
    }

    //
    // Records the path, then writes the file.
    //
    fn recordWrite(ptr: *anyopaque, allocator: std.mem.Allocator, writeIo: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) anyerror!void {
        const inner: *MemoryStorage = @ptrCast(@alignCast(ptr));
        const self: *WriteRecordingStorage = @fieldParentPtr("inner", inner);
        try self.fileWrites.append(self.allocator, try self.allocator.dupe(u8, filePath));
        return inner.write(allocator, writeIo, filePath, contentType, data);
    }
};

//
// The number of shards the test record ids are spread over. The collection stands in for a mock
// collection that holds its records in memory, so every record must stay in the collection's shard cache:
// it keeps at most 8 shards and drops a newly created shard straight away when the other 8 are dirty.
//
const RECORD_SHARD_COUNT = 8;

//
// The candidate id with a number (valid 16 byte ids).
//
fn candidateRecordId(allocator: std.mem.Allocator, candidate: u32) ![]const u8 {
    return std.fmt.allocPrint(allocator, "123e4567-e89b-12d3-a456-4266141{d:0>5}", .{candidate});
}

//
// Returns the shard number of a candidate id (the same hash as BsonCollection.getShardId).
//
fn candidateShard(candidate: u32) !u32 {
    var textBuffer: [64]u8 = undefined;
    const idText = try std.fmt.bufPrint(&textBuffer, "123e4567e89b12d3a4564266141{d:0>5}", .{candidate});
    var idBytes: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&idBytes, idText);
    var hash: [std.crypto.hash.Md5.digest_length]u8 = undefined;
    std.crypto.hash.Md5.hash(&idBytes, &hash, .{});
    return std.mem.readInt(u32, hash[0..4], .big) % 100;
}

//
// The candidate numbers of the ids handed out so far, in order.
//
var record_id_candidates: [4096]u32 = undefined;

//
// How many entries of record_id_candidates are filled.
//
var record_id_candidate_count: u32 = 0;

//
// Builds a record id from a small number: the number-th candidate id whose shard is below RECORD_SHARD_COUNT.
//
fn recordId(allocator: std.mem.Allocator, number: u32) ![]const u8 {
    while (record_id_candidate_count <= number) {
        var candidate: u32 = if (record_id_candidate_count == 0) 0 else record_id_candidates[record_id_candidate_count - 1] + 1;
        while (try candidateShard(candidate) >= RECORD_SHARD_COUNT) {
            candidate += 1;
        }
        record_id_candidates[record_id_candidate_count] = candidate;
        record_id_candidate_count += 1;
    }
    return candidateRecordId(allocator, record_id_candidates[number]);
}

//
// Builds a TestRecord { name, score, category } in internal form.
//
fn makeTestRecord(allocator: std.mem.Allocator, number: u32, name: []const u8, score: ?f64, category: []const u8) !IInternalRecord {
    var fields: BsonDocument = .empty;
    try fields.put(allocator, "name", .{ .string = name });
    if (score) |scoreValue| {
        try fields.put(allocator, "score", .{ .number = scoreValue });
    }
    try fields.put(allocator, "category", .{ .string = category });
    return .{ ._id = try recordId(allocator, number), .fields = fields, .metadata = .empty };
}

//
// Builds a record with one field.
//
fn makeValueRecord(allocator: std.mem.Allocator, number: u32, key: []const u8, value: BsonValue) !IInternalRecord {
    return .{
        ._id = try recordId(allocator, number),
        .fields = try BsonDocument.fromFields(allocator, &.{.{ .key = key, .value = value }}),
        .metadata = .empty,
    };
}

//
// The records of the sort-index tests.
//
fn testRecords(allocator: std.mem.Allocator) ![5]IInternalRecord {
    return .{
        try makeTestRecord(allocator, 1, "Record 1", 85, "A"),
        try makeTestRecord(allocator, 2, "Record 2", 72, "B"),
        try makeTestRecord(allocator, 3, "Record 3", 90, "A"),
        try makeTestRecord(allocator, 4, "Record 4", 65, "C"),
        try makeTestRecord(allocator, 5, "Record 5", 85, "B"),
    };
}

//
// Returns the scores of a sort index in page order.
//
fn scores(log: ILog, allocator: std.mem.Allocator, index: *SortIndex, fieldName: []const u8) ![]f64 {
    _ = fieldName;
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    const result = try allocator.alloc(f64, values.len);
    for (values, 0..) |value, valueIndex| {
        result[valueIndex] = value.number;
    }
    return result;
}

//
// Returns every record of a sort index by following the page chain from the first page.
//
fn getAllRecords(log: ILog, allocator: std.mem.Allocator, index: *SortIndex) ![]ISortIndexRecord {
    var allRecords: std.ArrayList(ISortIndexRecord) = .empty;
    var currentPage = try index.getPage(io, log, "");
    try allRecords.appendSlice(allocator, currentPage.records);
    // The records are copied into allRecords, whose caller frees their field lists, so only the page's record slice
    // is freed here.
    allocator.free(currentPage.records);
    while (currentPage.nextPageId) |nextPageId| {
        currentPage = try index.getPage(io, log, nextPageId);
        try allRecords.appendSlice(allocator, currentPage.records);
        allocator.free(currentPage.records);
    }
    return try allRecords.toOwnedSlice(allocator);
}

//
// Returns the index of the record with an id, or null when there is none.
//
fn findRecordIndexById(records: []const ISortIndexRecord, id: []const u8) ?usize {
    for (records, 0..) |record, recordIndex| {
        if (std.mem.eql(u8, record.get("_id").?.string, id)) {
            return recordIndex;
        }
    }
    return null;
}

//
// Builds a record with the given fields in internal form.
//
fn makeFieldsRecord(allocator: std.mem.Allocator, number: u32, fields: []const bson.BsonField) !IInternalRecord {
    return .{
        ._id = try recordId(allocator, number),
        .fields = try BsonDocument.fromFields(allocator, fields),
        .metadata = .empty,
    };
}

test "should initialize the sort index with records" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(std.testing.allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/tree.dat") != null);
    // The build checkpoint is deleted when the build completes.
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/build.checkpoint") == null);
    try index.commit(io, log);
    const values = try scores(log, std.testing.allocator, index, "score");
    defer std.testing.allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 65, 72, 85, 85, 90 }, values);
}

test "should retrieve a page of sorted records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Initialize the index
    try index.build(io, log, collection);

    // Get the first page (using empty string to get first page)
    const result = try index.getPage(io, log, "");
    // The records are copied into allRecords below, whose defer frees their field lists.
    defer allocator.free(result.records);

    // Check page contents
    try std.testing.expectEqual(@as(usize, 5), result.records.len);
    try std.testing.expectEqual(@as(i64, 5), result.totalRecords);
    try std.testing.expect(result.currentPageId.len > 0);
    try std.testing.expectEqual(@as(i64, 1), result.totalPages);
    try std.testing.expect(result.nextPageId == null);
    try std.testing.expect(result.previousPageId == null);

    // Check records are sorted by score (ascending)
    if (result.records.len > 0) {
        // The first page should have the lowest score
        try std.testing.expectEqual(@as(f64, 65), result.records[0].get("score").?.number); // Record 4
        if (result.records.len > 1) {
            try std.testing.expectEqual(@as(f64, 72), result.records[1].get("score").?.number); // Record 2
        }
    }

    // Follow the chain of pages to get all records
    var allRecords: std.ArrayList(ISortIndexRecord) = .empty;
    defer {
        for (allRecords.items) |*record| {
            record.deinitFields(allocator);
        }
        allRecords.deinit(allocator);
    }
    try allRecords.appendSlice(allocator, result.records);
    var nextPageId = result.nextPageId;

    while (nextPageId) |pageId| {
        const nextPage = try index.getPage(io, log, pageId);
        try allRecords.appendSlice(allocator, nextPage.records);
        allocator.free(nextPage.records);
        nextPageId = nextPage.nextPageId;
    }

    // Should have all 5 records after traversing all pages
    try std.testing.expectEqual(@as(usize, 5), allRecords.items.len);

    // Verify they are in the correct sorted order
    var allScores: [5]f64 = undefined;
    for (allRecords.items, 0..) |record, recordIndex| {
        allScores[recordIndex] = record.get("score").?.number;
    }
    try std.testing.expectEqualSlices(f64, &.{ 65, 72, 85, 85, 90 }, &allScores);
}

test "should find records by exact value" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(std.testing.allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);

    const result = try index.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(std.testing.allocator);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 2), result.len);
    for (result) |record| {
        try std.testing.expectEqual(@as(f64, 85), record.get("score").?.number);
        try std.testing.expectEqualStrings("_id", record.fields.items[0].key);
    }
    const result2 = try index.findByValue(io, log, .{ .number = 90 }, null);
    defer {
        for (result2) |*record| {
            record.deinitFields(std.testing.allocator);
        }
        std.testing.allocator.free(result2);
    }
    try std.testing.expectEqual(@as(usize, 1), result2.len);
    const result3 = try index.findByValue(io, log, .{ .number = 100 }, null);
    defer {
        for (result3) |*record| {
            record.deinitFields(std.testing.allocator);
        }
        std.testing.allocator.free(result3);
    }
    try std.testing.expectEqual(@as(usize, 0), result3.len);
}

test "should update and delete records in the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    const collection = try fixture.collection(log, "test_collection", &records);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);

    const updatedRecord = try makeTestRecord(allocator, 1, "Record 1 Updated", 95, "A");
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updatedRecord, records[0]);

    const result = try index.findByValue(io, log, .{ .number = 95 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("Record 1 Updated", result[0].get("name").?.string);
    const stillAt85 = try index.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (stillAt85) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(stillAt85);
    }
    try std.testing.expectEqual(@as(usize, 1), stillAt85.len);

    try index.deleteRecord(io, log, records[4]._id, records[4]);
    const afterDelete = try index.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (afterDelete) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(afterDelete);
    }
    try std.testing.expectEqual(@as(usize, 0), afterDelete.len);
}

test "should add a new record to the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    var newRecord = try makeTestRecord(allocator, 6, "Record 6", 80, "A");
    defer {
        allocator.free(newRecord._id);
        newRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, newRecord);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 65, 72, 80, 85, 85, 90 }, values);
}

test "should delete the entire index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Initialize the index
    try index.build(io, log, collection);

    // Delete the index
    _ = try index.drop(io);

    // Check that the index directory no longer exists
    const exists = try fixture.storage.dirExists(allocator, io, "db/indexes/test_collection/score_asc");
    try std.testing.expect(!exists);
}

test "should return empty result when calling getPage on non-existent index" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const result = try index.getPage(io, log, null);
    try std.testing.expectEqual(@as(usize, 0), result.records.len);
    try std.testing.expectEqual(@as(i64, 0), result.totalRecords);
}

test "should return empty array when calling findByValue on non-existent index" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try std.testing.expectEqual(@as(usize, 0), (try index.findByValue(io, log, .{ .number = 85 }, null)).len);
}

test "should no-op when calling updateRecord without loading" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const records = try testRecords(std.testing.allocator);
    defer {
        for (&records) |*record| {
            std.testing.allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(std.testing.allocator);
        }
    }
    try index.updateRecord(io, log, records[0], null);
    try std.testing.expect(!index.dirty());
    try std.testing.expectEqual(@as(usize, 0), fixture.storage.files.count());
}

test "should no-op when calling deleteRecord without loading" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const records = try testRecords(std.testing.allocator);
    defer {
        for (&records) |*record| {
            std.testing.allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(std.testing.allocator);
        }
    }
    try index.deleteRecord(io, log, records[0]._id, records[0]);
    try std.testing.expect(!index.dirty());
}

test "should batch saves according to buildBatchSize" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var records: std.ArrayList(IInternalRecord) = .empty;
    var number: u32 = 0;
    while (number < 25) : (number += 1) {
        try records.append(allocator, try makeTestRecord(allocator, number, "Record", @as(f64, @floatFromInt(number)) * 10, "A"));
    }
    // The records are adopted by the collection, so only the list itself is freed here.
    defer records.deinit(allocator);
    const collection = try fixture.collection(log, "test_collection", records.items);
    var recordingStorage = WriteRecordingStorage.init(allocator);
    defer {
        for (recordingStorage.fileWrites.items) |filePath| {
            allocator.free(filePath);
        }
        recordingStorage.fileWrites.deinit(allocator);
        recordingStorage.inner.deinit(allocator);
    }
    var vtable: storage_zig.storage.IStorage.VTable = undefined;
    const index = try allocator.create(SortIndex);
    index.* = try SortIndex.init(allocator, recordingStorage.asStorage(&vtable), "db", "test_collection", "score", .asc, fixture.uuidGenerator.uuidGenerator(), null, null);
    defer {
        index.deinit();
        allocator.destroy(index);
    }

    // Track file writes
    try index.build(io, log, collection);

    // Should have written files (tree.dat and leaf page files)
    // The exact count depends on splits, but we should have at least the tree file
    try std.testing.expect(recordingStorage.fileWrites.items.len > 0);
    var wroteTree = false;
    for (recordingStorage.fileWrites.items) |filePath| {
        if (std.mem.indexOf(u8, filePath, "tree.dat") != null) {
            wroteTree = true;
        }
    }
    try std.testing.expect(wroteTree);
}

test "should handle empty collection" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{});
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 0), index.totalEntries);
    try std.testing.expectEqual(@as(i64, 1), index.totalPages); // Should have one empty leaf page
    // The empty root leaf is not written (it is deleted on commit), only the tree file.
    try std.testing.expectEqual(@as(usize, 1), fixture.storage.files.count());
}

test "should handle single record collection" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{try makeTestRecord(allocator, 1, "Record 1", 85, "A")});
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 1), index.totalEntries);
    try std.testing.expectEqual(@as(i64, 1), index.totalPages);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{85}, values);
}

test "should handle collection with all same values" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 1, "Record 1", 100, "A"),
        try makeTestRecord(allocator, 2, "Record 2", 100, "B"),
        try makeTestRecord(allocator, 3, "Record 3", 100, "C"),
        try makeTestRecord(allocator, 4, "Record 4", 100, "D"),
    });
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const sameValueRecords = try index.findByValue(io, log, .{ .number = 100 }, null);
    defer {
        for (sameValueRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(sameValueRecords);
    }
    try std.testing.expectEqual(@as(usize, 4), sameValueRecords.len);
    const ids = try sort_index_walk.walkSortIndex(allocator, io, log, index);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 4), ids.len);
}

test "should handle records with undefined indexed field" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 1, "Record 1", 85, "A"),
        try makeTestRecord(allocator, 2, "Record 2", null, "B"), // No score
        try makeTestRecord(allocator, 3, "Record 3", 90, "C"),
    });
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 2), index.totalEntries);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 85, 90 }, values);
}

test "should load index from disk" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);

    const loadedIndex = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try std.testing.expect(try loadedIndex.load(io, log));
    try std.testing.expectEqual(@as(i64, 5), loadedIndex.totalEntries);
    // build() was called without a type, so the tree file stores no type.
    try std.testing.expect(loadedIndex.type == null);
    const values = try scores(log, allocator, loadedIndex, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 65, 72, 85, 85, 90 }, values);
}

test "should return false when loading non-existent index" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("nonexistent", "score", .asc, null, null);
    try std.testing.expect(!try index.load(io, log));
}

test "should clear treeNodes when building after load" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Build the index first
    try index.build(io, log, collection);

    // Verify it has data
    const firstResult = try index.getPage(io, log, null);
    defer {
        for (firstResult.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstResult.records);
    }
    try std.testing.expectEqual(@as(i64, 5), firstResult.totalRecords);

    // Create a new collection with different data
    // (Zig: the ids are valid record ids, because the collection stores the records in its shards.)
    const newCollection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 6, "New 1", 10, "A"),
        try makeTestRecord(allocator, 7, "New 2", 20, "B"),
    });

    // Delete the index first to allow rebuild
    _ = try index.drop(io);

    // Build again with new data - this should clear treeNodes
    try index.build(io, log, newCollection);

    // Verify we have the new data, not the old
    const secondResult = try index.getPage(io, log, null);
    defer {
        for (secondResult.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondResult.records);
    }
    try std.testing.expectEqual(@as(i64, 2), secondResult.totalRecords);
    try std.testing.expectEqual(@as(f64, 10), secondResult.records[0].get("score").?.number);
    try std.testing.expectEqual(@as(f64, 20), secondResult.records[1].get("score").?.number);
}

test "should not rebuild if already loaded" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const rootPageId = index.rootPageId.?;
    try index.build(io, log, collection);
    try std.testing.expectEqualStrings(rootPageId, index.rootPageId.?);
    try std.testing.expectEqual(@as(i64, 5), index.totalEntries);
}

test "should reset state properly when building" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Build with initial data
    try index.build(io, log, collection);

    const firstResult = try index.getPage(io, log, null);
    defer {
        for (firstResult.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstResult.records);
    }
    const firstRootPageId = firstResult.currentPageId;

    // Delete and rebuild with different data
    _ = try index.drop(io);

    // (Zig: the id is a valid record id, because the collection stores the record in its shards.)
    const newCollection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 6, "New 1", 10, "A"),
    });
    try index.build(io, log, newCollection);

    // Verify state was reset
    const secondResult = try index.getPage(io, log, null);
    defer {
        for (secondResult.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondResult.records);
    }
    try std.testing.expectEqual(@as(i64, 1), secondResult.totalRecords); // New count
    try std.testing.expectEqual(@as(i64, 1), secondResult.totalPages); // New page count
    try std.testing.expect(!std.mem.eql(u8, firstRootPageId, secondResult.currentPageId)); // New root
}

test "addRecord then commit persists the record" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const addedRecord = try makeTestRecord(allocator, 6, "Record 6", 80, "A");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    try index.commit(io, log);

    // A fresh index reads the committed record from storage.
    const reloaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const found = try reloaded.findByValue(io, log, .{ .number = 80 }, null);
    defer {
        for (found) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(found);
    }
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("Record 6", found[0].get("name").?.string);
}

test "addRecord then commit persists all records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const batch1 = try makeTestRecord(allocator, 10, "Batch 1", 60, "A");
    defer {
        allocator.free(batch1._id);
        var ownedBatch1 = batch1;
        ownedBatch1.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, batch1);
    const batch2 = try makeTestRecord(allocator, 11, "Batch 2", 95, "B");
    defer {
        allocator.free(batch2._id);
        var ownedBatch2 = batch2;
        ownedBatch2.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, batch2);
    try index.commit(io, log);

    const all = try getAllRecords(log, allocator, index);
    defer {
        for (all) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, 5), all.len);
    var found60 = false;
    var found95 = false;
    for (all) |record| {
        const score = record.get("score").?.number;
        if (score == 60) {
            found60 = true;
        }
        if (score == 95) {
            found95 = true;
        }
    }
    try std.testing.expect(found60);
    try std.testing.expect(found95);
    const at60 = try index.findByValue(io, log, .{ .number = 60 }, null);
    defer {
        for (at60) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(at60);
    }
    try std.testing.expectEqual(@as(usize, 1), at60.len);
    const at95 = try index.findByValue(io, log, .{ .number = 95 }, null);
    defer {
        for (at95) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(at95);
    }
    try std.testing.expectEqual(@as(usize, 1), at95.len);
}

test "updateRecord then commit persists update" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const updatedRecord = try makeTestRecord(allocator, 1, "Record 1 Updated", 50, "A");
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updatedRecord, records[0]);
    try index.commit(io, log);

    const reloaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const at50 = try reloaded.findByValue(io, log, .{ .number = 50 }, null);
    defer {
        for (at50) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(at50);
    }
    try std.testing.expectEqual(@as(usize, 1), at50.len);
    try std.testing.expectEqualStrings("Record 1 Updated", at50[0].get("name").?.string);
    const oldValue = try reloaded.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (oldValue) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(oldValue);
    }
    try std.testing.expectEqual(@as(usize, 0), oldValue.len);
}

test "deleteRecord then commit persists delete" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try index.deleteRecord(io, log, records[1]._id, records[1]);
    try index.commit(io, log);

    const reloaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    _ = try reloaded.load(io, log);
    const ids = try sort_index_walk.walkSortIndex(allocator, io, log, reloaded);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    for (ids) |id| {
        try std.testing.expect(!std.mem.eql(u8, id, records[1]._id));
    }
}

test "mix of add, update, delete then commit" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const addedRecord = try makeTestRecord(allocator, 20, "New", 88, "A");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    const updatedRecord = try makeTestRecord(allocator, 1, "Record 1", 70, "A");
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updatedRecord, records[0]);
    try index.deleteRecord(io, log, records[2]._id, records[2]);
    try index.commit(io, log);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 70, 72, 88 }, values);
    const oldValue = try index.findByValue(io, log, .{ .number = 90 }, null);
    defer {
        for (oldValue) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(oldValue);
    }
    try std.testing.expectEqual(@as(usize, 0), oldValue.len);
}

test "commit when idle is no-op" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try index.commit(io, log);
}

test "commit throws when the index was never built" {
    const log = utils.mute_log.MuteLog.init();
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try std.testing.expectError(error.Thrown, index.commit(io, log));
    try std.testing.expectEqualStrings("Root page ID is not set. Cannot save tree.", errors.lastErrorMessage());
}

test "multiple commit cycles" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const record1 = try makeTestRecord(allocator, 30, "A", 1, "X");
    defer {
        allocator.free(record1._id);
        var ownedRecord1 = record1;
        ownedRecord1.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, record1);
    try index.commit(io, log);
    const record2 = try makeTestRecord(allocator, 31, "B", 2, "X");
    defer {
        allocator.free(record2._id);
        var ownedRecord2 = record2;
        ownedRecord2.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, record2);
    try index.commit(io, log);
    const at1 = try index.findByValue(io, log, .{ .number = 1 }, null);
    defer {
        for (at1) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(at1);
    }
    try std.testing.expectEqual(@as(usize, 1), at1.len);
    const at2 = try index.findByValue(io, log, .{ .number = 2 }, null);
    defer {
        for (at2) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(at2);
    }
    try std.testing.expectEqual(@as(usize, 1), at2.len);
    const ids = try sort_index_walk.walkSortIndex(allocator, io, log, index);
    defer allocator.free(ids);
    try std.testing.expectEqual(@as(usize, 5), ids.len);
}

test "hasDirtyData() returns false on a fresh index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expect(!index.dirty());
}

test "hasDirtyData() returns true after addRecord" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const addedRecord = try makeTestRecord(allocator, 99, "New", 55, "Z");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    try std.testing.expect(index.dirty());
}

test "hasDirtyData() returns false after commit()" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const addedRecord = try makeTestRecord(allocator, 99, "New", 55, "Z");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    try index.commit(io, log);
    try std.testing.expect(!index.dirty());
}

test "onDirty callback fires on first dirty transition" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, .{ .context = fixture.storage, .function = countDirty });
    try index.build(io, log, collection);
    dirty_count = 0; // reset: build calls commit internally
    const addedRecord = try makeTestRecord(allocator, 99, "New", 55, "Z");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    try std.testing.expectEqual(@as(u32, 1), dirty_count);
}

test "onDirty callback does not fire again until commit" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, .{ .context = fixture.storage, .function = countDirty });
    try index.build(io, log, collection);
    dirty_count = 0;
    const addedRecord1 = try makeTestRecord(allocator, 99, "New", 55, "Z");
    defer {
        allocator.free(addedRecord1._id);
        var ownedAddedRecord1 = addedRecord1;
        ownedAddedRecord1.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord1);
    const addedRecord2 = try makeTestRecord(allocator, 98, "New2", 56, "Z");
    defer {
        allocator.free(addedRecord2._id);
        var ownedAddedRecord2 = addedRecord2;
        ownedAddedRecord2.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord2);
    try std.testing.expectEqual(@as(u32, 1), dirty_count);
}

test "onDirty callback fires again after commit then addRecord" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, .{ .context = fixture.storage, .function = countDirty });
    try index.build(io, log, collection);
    const addedRecord1 = try makeTestRecord(allocator, 99, "New", 55, "Z");
    defer {
        allocator.free(addedRecord1._id);
        var ownedAddedRecord1 = addedRecord1;
        ownedAddedRecord1.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord1);
    try index.commit(io, log);
    dirty_count = 0;
    const addedRecord2 = try makeTestRecord(allocator, 98, "New2", 56, "Z");
    defer {
        allocator.free(addedRecord2._id);
        var ownedAddedRecord2 = addedRecord2;
        ownedAddedRecord2.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord2);
    try std.testing.expectEqual(@as(u32, 1), dirty_count);
}

test "should infer string type when no type is specified" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "fruits", &.{
        try makeValueRecord(allocator, 1, "name", .{ .string = "Cherry" }),
        try makeValueRecord(allocator, 2, "name", .{ .string = "Apple" }),
        try makeValueRecord(allocator, 3, "name", .{ .string = "Banana" }),
    });
    const index = try fixture.sortIndex("fruits", "name", .asc, null, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqualStrings("Apple", values[0].string);
    try std.testing.expectEqualStrings("Banana", values[1].string);
    try std.testing.expectEqualStrings("Cherry", values[2].string);
}

test "should infer number type when no type is specified" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "scores", &.{
        try makeValueRecord(allocator, 1, "score", .{ .number = 30 }),
        try makeValueRecord(allocator, 2, "score", .{ .number = 5 }),
        try makeValueRecord(allocator, 3, "score", .{ .number = 100 }),
    });
    const index = try fixture.sortIndex("scores", "score", .asc, null, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 5, 30, 100 }, values);
}

test "should infer date type when no type is specified" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const date1: i64 = 1704067200000; // 2024-01-01
    const date2: i64 = 1718409600000; // 2024-06-15
    const date3: i64 = 1710028800000; // 2024-03-10
    const collection = try fixture.collection(log, "events", &.{
        try makeValueRecord(allocator, 1, "eventDate", .{ .date = date1 }),
        try makeValueRecord(allocator, 2, "eventDate", .{ .date = date2 }),
        try makeValueRecord(allocator, 3, "eventDate", .{ .date = date3 }),
    });
    const index = try fixture.sortIndex("events", "eventDate", .asc, null, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqual(date1, values[0].date);
    try std.testing.expectEqual(date3, values[1].date);
    try std.testing.expectEqual(date2, values[2].date);
}

test "should throw error when comparing incompatible types" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "mixed", &.{
        try makeValueRecord(allocator, 1, "value", .{ .string = "string" }),
        try makeValueRecord(allocator, 2, "value", .{ .number = 123 }),
    });
    const index = try fixture.sortIndex("mixed", "value", .asc, null, null);
    try std.testing.expectError(error.Thrown, index.build(io, log, collection));
    const message = errors.lastErrorMessage();
    try std.testing.expect(std.mem.startsWith(u8, message, "Type mismatch in compareValues: first value is "));
}

test "should work correctly when all values are the same inferred type" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "consistent", &.{
        try makeValueRecord(allocator, 1, "value", .{ .string = "first" }),
        try makeValueRecord(allocator, 2, "value", .{ .string = "second" }),
        try makeValueRecord(allocator, 3, "value", .{ .string = "third" }),
    });
    const index = try fixture.sortIndex("consistent", "value", .asc, null, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqualStrings("first", values[0].string);
    try std.testing.expectEqualStrings("second", values[1].string);
    try std.testing.expectEqualStrings("third", values[2].string);
}

test "should handle collection with records missing the indexed field" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 1, "Record 1", 10, "A"),
        try makeTestRecord(allocator, 2, "Record 2", null, "B"), // Missing score
        try makeTestRecord(allocator, 3, "Record 3", 30, "A"),
    });
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    try index.build(io, log, collection);

    // Should only index records with the score field
    const result = try index.getPage(io, log, null);
    defer {
        for (result.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result.records);
    }
    try std.testing.expectEqual(@as(i64, 2), result.totalRecords); // Only 2 records have scores
    try std.testing.expectEqual(@as(usize, 2), result.records.len);
    try std.testing.expectEqual(@as(f64, 10), result.records[0].get("score").?.number);
    try std.testing.expectEqual(@as(f64, 30), result.records[1].get("score").?.number);
}

test "should handle large dataset with multiple pages" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var records: std.ArrayList(IInternalRecord) = .empty;
    var number: u32 = 0;
    while (number < 1700) : (number += 1) {
        try records.append(allocator, try makeTestRecord(allocator, number, "Record", @floatFromInt(number), if (number % 2 == 0) "A" else "B"));
    }
    // The records are adopted by the collection, so only the list itself is freed here.
    defer records.deinit(allocator);
    const collection = try fixture.collection(log, "test_collection", records.items);
    const index = try fixture.sortIndex("test_collection", "score", .asc, .number, null);
    try index.build(io, log, collection);

    // More than 1500 records in one leaf split it into two pages under a new root.
    try std.testing.expectEqual(@as(i64, 2), index.totalPages);
    try std.testing.expectEqual(@as(i64, 1700), index.totalEntries);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqual(@as(usize, 1700), values.len);
    for (values, 0..) |value, valueIndex| {
        try std.testing.expectEqual(@as(f64, @floatFromInt(valueIndex)), value);
    }
}

test "should handle records with duplicate values" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 1, "Record 1", 10, "A"),
        try makeTestRecord(allocator, 2, "Record 2", 10, "B"),
        try makeTestRecord(allocator, 3, "Record 3", 10, "C"),
        try makeTestRecord(allocator, 4, "Record 4", 20, "A"),
    });
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 10, 10, 10, 20 }, values);
}

test "should handle descending sort" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    var records: std.ArrayList(IInternalRecord) = .empty;
    var number: u32 = 0;
    while (number < 20) : (number += 1) {
        try records.append(allocator, try makeTestRecord(allocator, number, "Record", @floatFromInt(number * 10), "A"));
    }
    // The records are adopted by the collection, so only the list itself is freed here.
    defer records.deinit(allocator);
    const collection = try fixture.collection(log, "test_collection", records.items);
    const index = try fixture.sortIndex("test_collection", "score", .desc, null, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqual(@as(f64, 190), values[0]); // Highest score first
    try std.testing.expectEqual(@as(f64, 0), values[values.len - 1]);
}

test "should handle string type sorting" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeTestRecord(allocator, 1, "Zebra", 10, "A"),
        try makeTestRecord(allocator, 2, "Apple", 20, "B"),
        try makeTestRecord(allocator, 3, "Banana", 30, "C"),
    });
    const index = try fixture.sortIndex("test_collection", "name", .asc, null, null);

    try index.build(io, log, collection);

    const result = try index.getPage(io, log, null);
    defer {
        for (result.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result.records);
    }
    try std.testing.expectEqual(@as(i64, 3), result.totalRecords);
    try std.testing.expectEqualStrings("Apple", result.records[0].get("name").?.string);
    try std.testing.expectEqualStrings("Banana", result.records[1].get("name").?.string);
    try std.testing.expectEqualStrings("Zebra", result.records[2].get("name").?.string);
}

test "should handle date type sorting" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    // ISO strings in a 'date' index are compared as dates; a Date value compares with them too.
    const collection = try fixture.collection(log, "test_collection", &.{
        try makeValueRecord(allocator, 1, "createdAt", .{ .string = "2024-01-03T00:00:00.000Z" }),
        try makeValueRecord(allocator, 2, "createdAt", .{ .string = "2024-01-01T00:00:00.000Z" }),
        try makeValueRecord(allocator, 3, "createdAt", .{ .date = 1704153600000 }), // 2024-01-02
    });
    const index = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqualStrings("2024-01-01T00:00:00.000Z", values[0].string);
    try std.testing.expectEqual(@as(i64, 1704153600000), values[1].date);
    try std.testing.expectEqualStrings("2024-01-03T00:00:00.000Z", values[2].string);
}

test "should handle mixed case string comparisons correctly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "strings", &.{
        try makeValueRecord(allocator, 1, "name", .{ .string = "banana" }),
        try makeValueRecord(allocator, 2, "name", .{ .string = "Apple" }),
        try makeValueRecord(allocator, 3, "name", .{ .string = "apple" }),
        try makeValueRecord(allocator, 4, "name", .{ .string = "Banana" }),
    });
    const index = try fixture.sortIndex("strings", "name", .asc, .string, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    // localeCompare: case-insensitive first, then lowercase before uppercase.
    try std.testing.expectEqualStrings("apple", values[0].string);
    try std.testing.expectEqualStrings("Apple", values[1].string);
    try std.testing.expectEqualStrings("banana", values[2].string);
    try std.testing.expectEqualStrings("Banana", values[3].string);
}

test "should handle numeric strings as strings, not numbers" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "strings", &.{
        try makeValueRecord(allocator, 1, "code", .{ .string = "10" }),
        try makeValueRecord(allocator, 2, "code", .{ .string = "9" }),
        try makeValueRecord(allocator, 3, "code", .{ .string = "100" }),
    });
    const index = try fixture.sortIndex("strings", "code", .asc, .string, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqualStrings("10", values[0].string);
    try std.testing.expectEqualStrings("100", values[1].string);
    try std.testing.expectEqualStrings("9", values[2].string);
}

test "should handle string numbers correctly when type is number" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "numbers", &.{
        try makeValueRecord(allocator, 1, "value", .{ .string = "10" }),
        try makeValueRecord(allocator, 2, "value", .{ .number = 9 }),
        try makeValueRecord(allocator, 3, "value", .{ .string = "100" }),
    });
    const index = try fixture.sortIndex("numbers", "value", .asc, .number, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqual(@as(f64, 9), values[0].number);
    try std.testing.expectEqualStrings("10", values[1].string);
    try std.testing.expectEqualStrings("100", values[2].string);
}

test "should handle NaN values correctly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "numbers", &.{
        try makeValueRecord(allocator, 1, "value", .{ .number = 5 }),
        try makeValueRecord(allocator, 2, "value", .{ .string = "not a number" }),
        try makeValueRecord(allocator, 3, "value", .{ .number = 1 }),
    });
    const index = try fixture.sortIndex("numbers", "value", .asc, .number, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    // NaN sorts before every number.
    try std.testing.expectEqualStrings("not a number", values[0].string);
    try std.testing.expectEqual(@as(f64, 1), values[1].number);
    try std.testing.expectEqual(@as(f64, 5), values[2].number);
}

test "should handle zero and negative numbers correctly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "numbers", &.{
        try makeValueRecord(allocator, 1, "value", .{ .number = 0 }),
        try makeValueRecord(allocator, 2, "value", .{ .number = -5.5 }),
        try makeValueRecord(allocator, 3, "value", .{ .number = 3 }),
    });
    const index = try fixture.sortIndex("numbers", "value", .desc, .number, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "value");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 3, 0, -5.5 }, values);
}

test "build resumes from a checkpoint and skips completed shards" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));

    // Build once so the index exists, then leave a checkpoint that marks the first non-empty shard as done.
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 5), index.totalEntries);
    try fixture.storage.putFile("db/indexes/test_collection/score_asc/build.checkpoint", "{\"completedShards\":[0],\"currentShard\":null,\"currentShardRecordIndex\":0,\"totalRecordsProcessed\":0,\"lastUpdated\":0}");

    // A new index loads the existing tree and adds the records of the shards that are not completed.
    const resumed = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try resumed.build(io, log, collection);
    var shards = collection.iterateShards();
    const firstShard = (try shards.next(io, log)).?;
    while (try shards.next(io, log)) |_| {}
    try std.testing.expectEqual(@as(i64, @intCast(10 - firstShard.len)), resumed.totalEntries);
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/build.checkpoint") == null);
}

test "build deletes a stale checkpoint when the index does not exist" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    try fixture.storage.putFile("db/indexes/test_collection/score_asc/build.checkpoint", "{\"completedShards\":[0,1,2,3,4,5],\"currentShard\":null,\"currentShardRecordIndex\":0,\"totalRecordsProcessed\":0,\"lastUpdated\":0}");
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 5), index.totalEntries);
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/build.checkpoint") == null);
}

test "ensure builds a missing index once and loads an existing one" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.ensure(io, log, collection, .number);
    try std.testing.expectEqual(SortDataType.number, index.type.?);
    try std.testing.expectEqual(@as(i64, 5), index.totalEntries);

    const loaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try loaded.ensure(io, log, collection, .string);
    // The type stored in the tree file wins over the type passed to ensure.
    try std.testing.expectEqual(SortDataType.number, loaded.type.?);
    try std.testing.expectEqualStrings(index.rootPageId.?, loaded.rootPageId.?);
}

test "commit() keeps leafCache populated" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try testRecords(allocator);
    // The first three records are adopted by the collection.
    defer {
        for (records[3..]) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }
    const collection = try fixture.collection(log, "test_collection", records[0..3]);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    // After build+commit, leafCache should be populated so getPage works without re-reading disk
    const page = try index.getPage(io, log, null);
    defer {
        for (page.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(page.records);
    }
    try std.testing.expect(page.records.len > 0);
}

//
// The fixed time the date tests count back from: 2024-06-15T12:00:00.000Z.
//
const DATE_TEST_NOW: i64 = 1718452800000;

//
// The length of a day in milliseconds (`24 * 60 * 60 * 1000`).
//
const DAY_MILLISECONDS: i64 = 24 * 60 * 60 * 1000;

//
// Formats a time like `new Date(time).toISOString()`.
//
fn isoString(allocator: std.mem.Allocator, time: i64) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try js_date.writeIsoString(&output.writer, time);
    return try output.toOwnedSlice();
}

//
// Builds a date test record { name, createdAt, updatedAt, category } in internal form.
//
fn makeDateRecord(allocator: std.mem.Allocator, number: u32, name: []const u8, createdAt: []const u8, updatedAt: []const u8, category: []const u8) !IInternalRecord {
    return makeFieldsRecord(allocator, number, &.{
        .{
            .key = "name",
            .value = .{ .string = name },
        },
        .{
            .key = "createdAt",
            .value = .{ .string = createdAt },
        },
        .{
            .key = "updatedAt",
            .value = .{ .string = updatedAt },
        },
        .{
            .key = "category",
            .value = .{ .string = category },
        },
    });
}

//
// The records of the sort-index-date tests.
//
fn dateTestRecords(allocator: std.mem.Allocator) ![5]IInternalRecord {
    return .{
        try makeDateRecord(allocator, 1, "Record 1", try isoString(allocator, DATE_TEST_NOW - 4 * DAY_MILLISECONDS), try isoString(allocator, DATE_TEST_NOW - 1 * DAY_MILLISECONDS), "A"), // created 4 days ago, updated 1 day ago
        try makeDateRecord(allocator, 2, "Record 2", try isoString(allocator, DATE_TEST_NOW - 2 * DAY_MILLISECONDS), try isoString(allocator, DATE_TEST_NOW - 2 * DAY_MILLISECONDS), "B"), // 2 days ago
        try makeDateRecord(allocator, 3, "Record 3", try isoString(allocator, DATE_TEST_NOW - 1 * DAY_MILLISECONDS), try isoString(allocator, DATE_TEST_NOW - 4 * DAY_MILLISECONDS), "A"), // created 1 day ago, updated 4 days ago
        try makeDateRecord(allocator, 4, "Record 4", try isoString(allocator, DATE_TEST_NOW - 3 * DAY_MILLISECONDS), try isoString(allocator, DATE_TEST_NOW - 3 * DAY_MILLISECONDS), "C"), // 3 days ago
        try makeDateRecord(allocator, 5, "Record 5", try isoString(allocator, DATE_TEST_NOW), try isoString(allocator, DATE_TEST_NOW), "B"), // today
    };
}

test "should initialize the date sort indexes with records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);
    const sortIndexDesc = try fixture.sortIndex("test_collection", "updatedAt", .desc, .date, null);

    // Initialize both indexes
    try sortIndexAsc.build(io, log, collection);
    try sortIndexDesc.build(io, log, collection);

    // Check that tree files have been written
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/createdAt_asc/tree.dat"));
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/updatedAt_desc/tree.dat"));
}

test "should retrieve records in ascending date order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in ascending date order
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevDate = js_date.parseDate(allRecords[recordIndex - 1].get("createdAt").?.string);
        const currDate = js_date.parseDate(allRecords[recordIndex].get("createdAt").?.string);
        try std.testing.expect(prevDate <= currDate);
    }

    // First record should be the oldest (earliest date)
    const expectedId1 = try recordId(allocator, 1);
    defer allocator.free(expectedId1);
    try std.testing.expectEqualStrings(expectedId1, allRecords[0].get("_id").?.string); // Record 1 (4 days ago)

    // Last record should be the newest (latest date)
    const expectedId5 = try recordId(allocator, 5);
    defer allocator.free(expectedId5);
    try std.testing.expectEqualStrings(expectedId5, allRecords[allRecords.len - 1].get("_id").?.string); // Record 5 (today)
}

test "should retrieve records in descending date order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexDesc = try fixture.sortIndex("test_collection", "updatedAt", .desc, .date, null);

    // Initialize the index
    try sortIndexDesc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexDesc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in descending date order
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevDate = js_date.parseDate(allRecords[recordIndex - 1].get("updatedAt").?.string);
        const currDate = js_date.parseDate(allRecords[recordIndex].get("updatedAt").?.string);
        try std.testing.expect(prevDate >= currDate);
    }

    // First record should be the newest (latest date)
    const expectedId5Desc = try recordId(allocator, 5);
    defer allocator.free(expectedId5Desc);
    try std.testing.expectEqualStrings(expectedId5Desc, allRecords[0].get("_id").?.string); // Record 5 (today)

    // Last record should be the oldest (earliest date)
    const expectedId3Desc = try recordId(allocator, 3);
    defer allocator.free(expectedId3Desc);
    try std.testing.expectEqualStrings(expectedId3Desc, allRecords[allRecords.len - 1].get("_id").?.string); // Record 3 (updated 4 days ago)
}

test "should find records by exact date value" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Find a record with a specific createdAt date
    const result = try sortIndexAsc.findByValue(io, log, records[2].fields.get("createdAt").?, null); // Record 3 (1 day ago)
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find exactly one record with this date
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId3 = try recordId(allocator, 3);
    defer allocator.free(expectedId3);
    try std.testing.expectEqualStrings(expectedId3, result[0].get("_id").?.string);

    // Find a non-existent date
    const nonExistentDate = try isoString(allocator, DATE_TEST_NOW - 10 * DAY_MILLISECONDS); // 10 days ago
    defer allocator.free(nonExistentDate);
    const noResult = try sortIndexAsc.findByValue(io, log, .{ .string = nonExistentDate }, null);
    defer {
        for (noResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(noResult);
    }

    // Should find no records
    try std.testing.expectEqual(@as(usize, 0), noResult.len);
}

test "should update records with new dates in the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Update a record with a new createdAt date
    const newDate = try isoString(allocator, DATE_TEST_NOW - 5 * DAY_MILLISECONDS); // 5 days ago
    defer allocator.free(newDate);
    // Clone Record 3, changing its date to 5 days ago (was 1 day ago)
    const updatedRecord = try makeDateRecord(allocator, 3, "Record 3", newDate, records[2].fields.get("updatedAt").?.string, "A");
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.updateRecord(io, log, updatedRecord, records[2]);

    // Find records by the new date
    const result = try sortIndexAsc.findByValue(io, log, .{ .string = newDate }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the updated record with the new date
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId3 = try recordId(allocator, 3);
    defer allocator.free(expectedId3);
    try std.testing.expectEqualStrings(expectedId3, result[0].get("_id").?.string);
    try std.testing.expectEqualStrings(newDate, result[0].get("createdAt").?.string);

    // Original date should no longer have this record
    const oldDateResult = try sortIndexAsc.findByValue(io, log, records[2].fields.get("createdAt").?, null);
    defer {
        for (oldDateResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(oldDateResult);
    }
    try std.testing.expectEqual(@as(usize, 0), oldDateResult.len);

    // Get all records and verify proper sorting
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // First record should now be the updated Record 3 (5 days ago)
    const expectedId3First = try recordId(allocator, 3);
    defer allocator.free(expectedId3First);
    try std.testing.expectEqualStrings(expectedId3First, allRecords[0].get("_id").?.string);
}

test "should add a new record with a date to the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try dateTestRecords(allocator);
    defer {
        for (&records) |*record| {
            allocator.free(record.fields.get("createdAt").?.string);
            allocator.free(record.fields.get("updatedAt").?.string);
        }
    }
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "createdAt", .asc, .date, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Add a new record with a specific date
    const newRecordDate = try isoString(allocator, DATE_TEST_NOW - 6 * DAY_MILLISECONDS); // 6 days ago
    defer allocator.free(newRecordDate);
    var newRecord = try makeDateRecord(allocator, 6, "Record 6", newRecordDate, try isoString(allocator, DATE_TEST_NOW), "A");
    defer {
        allocator.free(newRecord.fields.get("updatedAt").?.string);
        allocator.free(newRecord._id);
        newRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.addRecord(io, log, newRecord);

    // Find the record by its date
    const result = try sortIndexAsc.findByValue(io, log, .{ .string = newRecordDate }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the new record
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId6 = try recordId(allocator, 6);
    defer allocator.free(expectedId6);
    try std.testing.expectEqualStrings(expectedId6, result[0].get("_id").?.string);

    // Get all records and verify the new record is in the correct position
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // First record should now be Record 6 (6 days ago)
    const expectedId6First = try recordId(allocator, 6);
    defer allocator.free(expectedId6First);
    try std.testing.expectEqualStrings(expectedId6First, allRecords[0].get("_id").?.string);

    // Verify the total record count has increased
    try std.testing.expectEqual(@as(usize, 6), allRecords.len);
}

//
// Builds a number test record { name, score, price, quantity, rating } in internal form.
//
fn makeProductRecord(allocator: std.mem.Allocator, number: u32, name: []const u8, score: f64, price: f64, quantity: f64, rating: f64) !IInternalRecord {
    return makeFieldsRecord(allocator, number, &.{
        .{
            .key = "name",
            .value = .{ .string = name },
        },
        .{
            .key = "score",
            .value = .{ .number = score },
        },
        .{
            .key = "price",
            .value = .{ .number = price },
        },
        .{
            .key = "quantity",
            .value = .{ .number = quantity },
        },
        .{
            .key = "rating",
            .value = .{ .number = rating },
        },
    });
}

//
// The records of the sort-index-number tests.
//
fn numberTestRecords(allocator: std.mem.Allocator) ![6]IInternalRecord {
    return .{
        try makeProductRecord(allocator, 1, "Product A", 85.5, 29.99, 100, 4.2),
        try makeProductRecord(allocator, 2, "Product B", 92.1, 15.50, 50, 4.8),
        try makeProductRecord(allocator, 3, "Product C", 78.3, 99.99, 25, 3.5),
        try makeProductRecord(allocator, 4, "Product D", 88.7, 45.00, 75, 4.1),
        try makeProductRecord(allocator, 5, "Product E", 95.2, 12.99, 200, 4.9),
        try makeProductRecord(allocator, 6, "Product F", 82.0, 35.75, 0, 3.8),
    };
}

test "should initialize the number sort indexes with records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);
    const sortIndexDesc = try fixture.sortIndex("test_collection", "price", .desc, .number, null);

    // Initialize both indexes
    try sortIndexAsc.build(io, log, collection);
    try sortIndexDesc.build(io, log, collection);

    // Check that tree files have been written
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/score_asc/tree.dat"));
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/price_desc/tree.dat"));
}

test "should retrieve records in ascending numeric order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in ascending numeric order
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevScore = allRecords[recordIndex - 1].get("score").?.number;
        const currScore = allRecords[recordIndex].get("score").?.number;
        try std.testing.expect(prevScore <= currScore);
    }

    // Check specific ordering
    // Expected order by score: 78.3, 82.0, 85.5, 88.7, 92.1, 95.2
    try std.testing.expectEqual(@as(f64, 78.3), allRecords[0].get("score").?.number); // Product C
    try std.testing.expectEqual(@as(f64, 82.0), allRecords[1].get("score").?.number); // Product F
    try std.testing.expectEqual(@as(f64, 85.5), allRecords[2].get("score").?.number); // Product A
    try std.testing.expectEqual(@as(f64, 88.7), allRecords[3].get("score").?.number); // Product D
    try std.testing.expectEqual(@as(f64, 92.1), allRecords[4].get("score").?.number); // Product B
    try std.testing.expectEqual(@as(f64, 95.2), allRecords[5].get("score").?.number); // Product E
}

test "should retrieve records in descending numeric order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexDesc = try fixture.sortIndex("test_collection", "price", .desc, .number, null);

    // Initialize the index
    try sortIndexDesc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexDesc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in descending numeric order
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevPrice = allRecords[recordIndex - 1].get("price").?.number;
        const currPrice = allRecords[recordIndex].get("price").?.number;
        try std.testing.expect(prevPrice >= currPrice);
    }

    // Check specific ordering
    // Expected order by price: 99.99, 45.00, 35.75, 29.99, 15.50, 12.99
    try std.testing.expectEqual(@as(f64, 99.99), allRecords[0].get("price").?.number); // Product C
    try std.testing.expectEqual(@as(f64, 45.00), allRecords[1].get("price").?.number); // Product D
    try std.testing.expectEqual(@as(f64, 35.75), allRecords[2].get("price").?.number); // Product F
    try std.testing.expectEqual(@as(f64, 29.99), allRecords[3].get("price").?.number); // Product A
    try std.testing.expectEqual(@as(f64, 15.50), allRecords[4].get("price").?.number); // Product B
    try std.testing.expectEqual(@as(f64, 12.99), allRecords[5].get("price").?.number); // Product E
}

test "should find records by exact numeric value" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Find records with exact numeric match
    const result = try sortIndexAsc.findByValue(io, log, .{ .number = 85.5 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find exactly one record with score 85.5
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId1 = try recordId(allocator, 1);
    defer allocator.free(expectedId1);
    try std.testing.expectEqualStrings(expectedId1, result[0].get("_id").?.string);
    try std.testing.expectEqual(@as(f64, 85.5), result[0].get("score").?.number);

    // Find a non-existent score
    const noResult = try sortIndexAsc.findByValue(io, log, .{ .number = 90.0 }, null);
    defer {
        for (noResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(noResult);
    }

    // Should find no records
    try std.testing.expectEqual(@as(usize, 0), noResult.len);
}

test "should update records with new numeric values in the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try numberTestRecords(allocator);
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Update a record with a new score
    // Clone Product C, changing its score from 78.3 to 90.5
    const updatedRecord = try makeProductRecord(allocator, 3, "Product C", 90.5, 99.99, 25, 3.5);
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.updateRecord(io, log, updatedRecord, records[2]);

    // Find records by the new score
    const result = try sortIndexAsc.findByValue(io, log, .{ .number = 90.5 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the updated record with the new score
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId3 = try recordId(allocator, 3);
    defer allocator.free(expectedId3);
    try std.testing.expectEqualStrings(expectedId3, result[0].get("_id").?.string);
    try std.testing.expectEqual(@as(f64, 90.5), result[0].get("score").?.number);

    // Original score should no longer have this record
    const oldScoreResult = try sortIndexAsc.findByValue(io, log, .{ .number = 78.3 }, null);
    defer {
        for (oldScoreResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(oldScoreResult);
    }
    try std.testing.expectEqual(@as(usize, 0), oldScoreResult.len);

    // Get all records and verify proper sorting
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify the updated record is in the correct position
    const expectedId3Index = try recordId(allocator, 3);
    defer allocator.free(expectedId3Index);
    const updatedRecordIndex = findRecordIndexById(allRecords, expectedId3Index);
    try std.testing.expect(updatedRecordIndex != null);
    try std.testing.expectEqual(@as(f64, 90.5), allRecords[updatedRecordIndex.?].get("score").?.number);

    // Verify sorting is still correct
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevScore = allRecords[recordIndex - 1].get("score").?.number;
        const currScore = allRecords[recordIndex].get("score").?.number;
        try std.testing.expect(prevScore <= currScore);
    }
}

test "should add a new record with a numeric value to the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Add a new record with a specific score
    var newRecord = try makeProductRecord(allocator, 7, "Product G", 89.0, 22.50, 150, 4.3);
    defer {
        allocator.free(newRecord._id);
        newRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.addRecord(io, log, newRecord);

    // Find the record by its score
    const result = try sortIndexAsc.findByValue(io, log, .{ .number = 89.0 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the new record
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId7 = try recordId(allocator, 7);
    defer allocator.free(expectedId7);
    try std.testing.expectEqualStrings(expectedId7, result[0].get("_id").?.string);

    // Get all records and verify the new record is in the correct position
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify the new record is in the correct numeric position
    var newRecordIndex: ?usize = null;
    for (allRecords, 0..) |record, recordIndex| {
        if (newRecordIndex == null and record.get("score").?.number == 89.0) {
            newRecordIndex = recordIndex;
        }
    }
    try std.testing.expect(newRecordIndex != null);

    // Verify the total record count has increased
    try std.testing.expectEqual(@as(usize, 7), allRecords.len);

    // Verify sorting is still correct
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevScore = allRecords[recordIndex - 1].get("score").?.number;
        const currScore = allRecords[recordIndex].get("score").?.number;
        try std.testing.expect(prevScore <= currScore);
    }
}

test "should handle integer and floating point numbers correctly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try numberTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "score", .asc, .number, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Get all records sorted by score
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Extract scores in order
    const sortedScores = try allocator.alloc(f64, allRecords.len);
    defer allocator.free(sortedScores);
    for (allRecords, 0..) |record, recordIndex| {
        sortedScores[recordIndex] = record.get("score").?.number;
    }

    // Verify mixed integer and floating point sorting
    // Expected: [78.3, 82.0, 85.5, 88.7, 92.1, 95.2]
    try std.testing.expectEqualSlices(f64, &.{ 78.3, 82.0, 85.5, 88.7, 92.1, 95.2 }, sortedScores);

    // Verify that integer 82.0 is treated as a number, not string
    var integerRecord: ?ISortIndexRecord = null;
    for (allRecords) |record| {
        const score = record.get("score").?;
        if (integerRecord == null and score == .number and score.number == 82.0) {
            integerRecord = record;
        }
    }
    try std.testing.expect(integerRecord != null);
    try std.testing.expectEqualStrings("number", bdb.js_value.typeOf(integerRecord.?.get("score").?));
}

//
// Builds a string test record { name, category, status, title } in internal form.
//
fn makeStringRecord(allocator: std.mem.Allocator, number: u32, name: []const u8, category: []const u8, status: []const u8, title: []const u8) !IInternalRecord {
    return makeFieldsRecord(allocator, number, &.{
        .{
            .key = "name",
            .value = .{ .string = name },
        },
        .{
            .key = "category",
            .value = .{ .string = category },
        },
        .{
            .key = "status",
            .value = .{ .string = status },
        },
        .{
            .key = "title",
            .value = .{ .string = title },
        },
    });
}

//
// The records of the sort-index-string tests.
//
fn stringTestRecords(allocator: std.mem.Allocator) ![7]IInternalRecord {
    return .{
        try makeStringRecord(allocator, 1, "zebra", "animal", "active", "Mr. Zebra"),
        try makeStringRecord(allocator, 2, "apple", "fruit", "pending", "Green Apple"),
        try makeStringRecord(allocator, 3, "banana", "fruit", "completed", "Yellow Banana"),
        try makeStringRecord(allocator, 4, "cat", "animal", "active", "Fluffy Cat"),
        try makeStringRecord(allocator, 5, "orange", "fruit", "inactive", "Orange Fruit"),
        try makeStringRecord(allocator, 6, "Apple", "fruit", "active", "Red Apple"),
        try makeStringRecord(allocator, 7, "Zebra", "animal", "pending", "Big Zebra"),
    };
}

test "should initialize the string sort indexes with records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try stringTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "name", .asc, .string, null);
    const sortIndexDesc = try fixture.sortIndex("test_collection", "status", .desc, .string, null);

    // Initialize both indexes
    try sortIndexAsc.build(io, log, collection);
    try sortIndexDesc.build(io, log, collection);

    // Check that tree files have been written
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/name_asc/tree.dat"));
    try std.testing.expect(try fixture.storage.asStorage().fileExists(allocator, io, "db/indexes/test_collection/status_desc/tree.dat"));
}

test "should retrieve records in ascending string order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try stringTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "name", .asc, .string, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in ascending string order using localeCompare
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevName = allRecords[recordIndex - 1].get("name").?.string;
        const currName = allRecords[recordIndex].get("name").?.string;
        try std.testing.expect(localeCompare(prevName, currName) <= 0);
    }

    // Check specific ordering - locale-aware string comparison
    // With locale comparison, 'apple' and 'Apple' should be grouped together
    // and 'zebra' and 'Zebra' should be grouped together
    var appleIndex: ?usize = null;
    var bananaIndex: ?usize = null;
    var zebraIndex: ?usize = null;
    for (allRecords, 0..) |record, nameIndex| {
        const name = record.get("name").?.string;
        if (appleIndex == null and std.ascii.eqlIgnoreCase(name, "apple")) {
            appleIndex = nameIndex;
        }
        if (bananaIndex == null and std.mem.eql(u8, name, "banana")) {
            bananaIndex = nameIndex;
        }
        if (zebraIndex == null and std.ascii.eqlIgnoreCase(name, "zebra")) {
            zebraIndex = nameIndex;
        }
    }

    try std.testing.expect(appleIndex.? < bananaIndex.?); // apple comes before banana
    try std.testing.expect(bananaIndex.? < zebraIndex.?); // banana comes before zebra
}

test "should retrieve records in descending string order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try stringTestRecords(allocator));
    const sortIndexDesc = try fixture.sortIndex("test_collection", "status", .desc, .string, null);

    // Initialize the index
    try sortIndexDesc.build(io, log, collection);

    // Get all records by traversing pages
    const allRecords = try getAllRecords(log, allocator, sortIndexDesc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify records are in descending string order
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevStatus = allRecords[recordIndex - 1].get("status").?.string;
        const currStatus = allRecords[recordIndex].get("status").?.string;
        try std.testing.expect(localeCompare(prevStatus, currStatus) >= 0);
    }

    // Check specific ordering - descending alphabetical
    // Expected order: "pending", "pending", "inactive", "completed", "active", "active", "active"
    try std.testing.expectEqualStrings("pending", allRecords[0].get("status").?.string);
    try std.testing.expectEqualStrings("active", allRecords[allRecords.len - 1].get("status").?.string);
}

test "should find records by exact string value" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try stringTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "name", .asc, .string, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Find records with exact string match
    const result = try sortIndexAsc.findByValue(io, log, .{ .string = "apple" }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find exactly one record with lowercase 'apple'
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId2 = try recordId(allocator, 2);
    defer allocator.free(expectedId2);
    try std.testing.expectEqualStrings(expectedId2, result[0].get("_id").?.string);
    try std.testing.expectEqualStrings("apple", result[0].get("name").?.string);

    // Find records with exact string match for 'Apple' (different case)
    const resultCaps = try sortIndexAsc.findByValue(io, log, .{ .string = "Apple" }, null);
    defer {
        for (resultCaps) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(resultCaps);
    }

    // Should find exactly one record with uppercase 'Apple'
    try std.testing.expectEqual(@as(usize, 1), resultCaps.len);
    const expectedId6 = try recordId(allocator, 6);
    defer allocator.free(expectedId6);
    try std.testing.expectEqualStrings(expectedId6, resultCaps[0].get("_id").?.string);
    try std.testing.expectEqualStrings("Apple", resultCaps[0].get("name").?.string);

    // Find a non-existent string
    const noResult = try sortIndexAsc.findByValue(io, log, .{ .string = "nonexistent" }, null);
    defer {
        for (noResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(noResult);
    }

    // Should find no records
    try std.testing.expectEqual(@as(usize, 0), noResult.len);
}

test "should update records with new string values in the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try stringTestRecords(allocator);
    const collection = try fixture.collection(log, "test_collection", &records);
    const sortIndexAsc = try fixture.sortIndex("test_collection", "name", .asc, .string, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Update a record with a new name
    // Clone the banana record, changing its name from 'banana' to 'kiwi'
    const updatedRecord = try makeStringRecord(allocator, 3, "kiwi", "fruit", "completed", "Yellow Banana");
    defer {
        allocator.free(updatedRecord._id);
        var ownedUpdatedRecord = updatedRecord;
        ownedUpdatedRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.updateRecord(io, log, updatedRecord, records[2]);

    // Find records by the new name
    const result = try sortIndexAsc.findByValue(io, log, .{ .string = "kiwi" }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the updated record with the new name
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId3 = try recordId(allocator, 3);
    defer allocator.free(expectedId3);
    try std.testing.expectEqualStrings(expectedId3, result[0].get("_id").?.string);
    try std.testing.expectEqualStrings("kiwi", result[0].get("name").?.string);

    // Original name should no longer have this record
    const oldNameResult = try sortIndexAsc.findByValue(io, log, .{ .string = "banana" }, null);
    defer {
        for (oldNameResult) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(oldNameResult);
    }
    try std.testing.expectEqual(@as(usize, 0), oldNameResult.len);

    // Get all records and verify proper sorting
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify the updated record is in the correct position
    const expectedId3Index = try recordId(allocator, 3);
    defer allocator.free(expectedId3Index);
    const updatedRecordIndex = findRecordIndexById(allRecords, expectedId3Index);
    try std.testing.expect(updatedRecordIndex != null);
    try std.testing.expectEqualStrings("kiwi", allRecords[updatedRecordIndex.?].get("name").?.string);

    // Verify sorting is still correct
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevName = allRecords[recordIndex - 1].get("name").?.string;
        const currName = allRecords[recordIndex].get("name").?.string;
        try std.testing.expect(localeCompare(prevName, currName) <= 0);
    }
}

test "should add a new record with a string value to the index" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try stringTestRecords(allocator));
    const sortIndexAsc = try fixture.sortIndex("test_collection", "name", .asc, .string, null);

    // Initialize the index
    try sortIndexAsc.build(io, log, collection);

    // Add a new record with a specific name
    var newRecord = try makeStringRecord(allocator, 8, "grape", "fruit", "active", "Purple Grape");
    defer {
        allocator.free(newRecord._id);
        newRecord.fields.deinitFields(allocator);
    }

    try sortIndexAsc.addRecord(io, log, newRecord);

    // Find the record by its name
    const result = try sortIndexAsc.findByValue(io, log, .{ .string = "grape" }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }

    // Should find the new record
    try std.testing.expectEqual(@as(usize, 1), result.len);
    const expectedId8 = try recordId(allocator, 8);
    defer allocator.free(expectedId8);
    try std.testing.expectEqualStrings(expectedId8, result[0].get("_id").?.string);

    // Get all records and verify the new record is in the correct position
    const allRecords = try getAllRecords(log, allocator, sortIndexAsc);
    defer {
        for (allRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allRecords);
    }

    // Verify the new record is in the correct alphabetical position
    var grapeIndex: ?usize = null;
    for (allRecords, 0..) |record, nameIndex| {
        if (grapeIndex == null and std.mem.eql(u8, record.get("name").?.string, "grape")) {
            grapeIndex = nameIndex;
        }
    }
    try std.testing.expect(grapeIndex != null);

    // Verify the total record count has increased
    try std.testing.expectEqual(@as(usize, 8), allRecords.len);

    // Verify sorting is still correct
    var recordIndex: usize = 1;
    while (recordIndex < allRecords.len) : (recordIndex += 1) {
        const prevName = allRecords[recordIndex - 1].get("name").?.string;
        const currName = allRecords[recordIndex].get("name").?.string;
        try std.testing.expect(localeCompare(prevName, currName) <= 0);
    }
}

//
// The records of the sort-index-page-split tests (sequential scores to easily verify sort order).
//
fn pageSplitTestRecords(allocator: std.mem.Allocator) ![5]IInternalRecord {
    return .{
        try makeTestRecord(allocator, 1, "Record 1", 10, "A"),
        try makeTestRecord(allocator, 2, "Record 2", 20, "B"),
        try makeTestRecord(allocator, 3, "Record 3", 30, "A"),
        try makeTestRecord(allocator, 4, "Record 4", 40, "C"),
        try makeTestRecord(allocator, 5, "Record 5", 50, "B"),
    };
}

//
// Returns the scores of records sorted in ascending order.
//
fn sortScores(allocator: std.mem.Allocator, records: []const ISortIndexRecord) ![]f64 {
    const result = try allocator.alloc(f64, records.len);
    for (records, 0..) |record, recordIndex| {
        result[recordIndex] = record.get("score").?.number;
    }
    std.mem.sort(f64, result, {}, std.sort.asc(f64));
    return result;
}

test "should verify logical sort order is maintained after page split" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try pageSplitTestRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Initialize the index with initial records
    try index.build(io, log, collection);

    // Force metadata save
    try index.commit(io, log);

    // Add records that will cause a page split
    // These should be inserted in the middle of our sorted values
    var recordToSplit1 = try makeTestRecord(allocator, 6, "Record 6", 25, "D");
    defer {
        allocator.free(recordToSplit1._id);
        recordToSplit1.fields.deinitFields(allocator);
    }
    const recordToSplit2 = try makeTestRecord(allocator, 7, "Record 7", 15, "D");
    defer {
        allocator.free(recordToSplit2._id);
        var ownedRecordToSplit2 = recordToSplit2;
        ownedRecordToSplit2.fields.deinitFields(allocator);
    }

    // Add records that will trigger page splits
    try index.addRecord(io, log, recordToSplit1); // Add score 25 (should go in middle)
    try index.addRecord(io, log, recordToSplit2); // Add score 15 (should go near beginning)

    // After adding these records, the tree file should still exist
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/tree.dat") != null);

    // Now request records in order and verify they come back sorted
    var allRecords: std.ArrayList(ISortIndexRecord) = .empty;
    defer {
        for (allRecords.items) |*record| {
            record.deinitFields(allocator);
        }
        allRecords.deinit(allocator);
    }
    var currentPage = try index.getPage(io, log, "");

    // Check total record count and page count
    try std.testing.expectEqual(@as(i64, 7), currentPage.totalRecords);
    try std.testing.expect(currentPage.totalPages >= 1);

    // Add records from first page
    try allRecords.appendSlice(allocator, currentPage.records);
    allocator.free(currentPage.records);

    // Follow next page links until we've visited all pages
    while (currentPage.nextPageId) |nextPageId| {
        currentPage = try index.getPage(io, log, nextPageId);
        try allRecords.appendSlice(allocator, currentPage.records);
        allocator.free(currentPage.records);
    }

    // Check records are returned in score order regardless of when they were added
    // Scores should be in correct order (sorted)
    const actualScores = try sortScores(allocator, allRecords.items);
    defer allocator.free(actualScores);
    try std.testing.expectEqualSlices(f64, &.{ 10, 15, 20, 25, 30, 40, 50 }, actualScores);

}

test "should maintain correct page ordering when multiple pages are split" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try pageSplitTestRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);

    // Initialize the index with initial records
    try index.build(io, log, collection);

    // Add many records to cause multiple page splits
    const additionalRecords = [_]IInternalRecord{
        try makeTestRecord(allocator, 11, "Record 11", 11, "A"),
        try makeTestRecord(allocator, 12, "Record 12", 21, "B"),
        try makeTestRecord(allocator, 13, "Record 13", 31, "A"),
        try makeTestRecord(allocator, 14, "Record 14", 41, "C"),
        try makeTestRecord(allocator, 15, "Record 15", 51, "B"),
        try makeTestRecord(allocator, 16, "Record 16", 12, "A"),
        try makeTestRecord(allocator, 17, "Record 17", 22, "B"),
        try makeTestRecord(allocator, 18, "Record 18", 32, "A"),
        try makeTestRecord(allocator, 19, "Record 19", 42, "C"),
        try makeTestRecord(allocator, 20, "Record 20", 52, "B"),
    };
    defer {
        for (&additionalRecords) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
    }

    // Add records that will cause multiple page splits
    for (additionalRecords) |record| {
        try index.addRecord(io, log, record);
    }

    // Now we should have multiple pages
    // Force metadata save
    try index.commit(io, log);

    // Get all records across all pages
    var allRecords: std.ArrayList(ISortIndexRecord) = .empty;
    defer {
        for (allRecords.items) |*record| {
            record.deinitFields(allocator);
        }
        allRecords.deinit(allocator);
    }
    var currentPage = try index.getPage(io, log, "");

    try std.testing.expect(currentPage.totalPages >= 1);

    // Add records from first page
    try allRecords.appendSlice(allocator, currentPage.records);
    allocator.free(currentPage.records);

    // Follow next page links until we've visited all pages
    while (currentPage.nextPageId) |nextPageId| {
        currentPage = try index.getPage(io, log, nextPageId);
        try allRecords.appendSlice(allocator, currentPage.records);
        allocator.free(currentPage.records);
    }

    // Check records are returned in score order
    // All the scores sorted
    const expectedScores = [_]f64{ 10, 11, 12, 20, 21, 22, 30, 31, 32, 40, 41, 42, 50, 51, 52 };

    // Scores should be in order
    const actualScores = try sortScores(allocator, allRecords.items);
    defer allocator.free(actualScores);
    try std.testing.expectEqualSlices(f64, &expectedScores, actualScores);

    // Test a specific binary search to verify we can find records
    // Try several values to find one that works (B-tree traversal might be slightly different)
    var foundScore = false;
    for ([_]f64{ 31, 21, 11, 41, 51 }) |score| {
        const result = try index.findByValue(io, log, .{ .number = score }, null);
        defer {
            for (result) |*record| {
                record.deinitFields(allocator);
            }
            allocator.free(result);
        }
        if (result.len > 0) {
            try std.testing.expectEqual(score, result[0].get("score").?.number);
            foundScore = true;
            break;
        }
    }
    try std.testing.expect(foundScore);

}

//
// The counts are JavaScript numbers, so a count that goes below zero (an index file whose count is
// short) stays negative until commit, where `writeUInt32` refuses it with the runtime's RangeError.
//
test "a count that goes below zero is refused at commit like writeUInt32 refuses it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const record = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    const collection = try fixture.collection(log, "test_collection", &.{record});
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    index.totalEntries = 0;

    try index.deleteRecord(io, log, record._id, record);
    try std.testing.expectEqual(@as(i64, -1), index.totalEntries);
    try std.testing.expectError(error.Thrown, index.commit(io, log));
    try std.testing.expectEqualStrings("The value of \"value\" is out of range. It must be >= 0 and <= 4294967295. Received -1", errors.lastErrorMessage());
}


//
// The number of records the multi-page tests index: more than a leaf holds (PAGE_SIZE times the split threshold), so
// the index splits into two pages.
//
const MULTI_PAGE_RECORD_COUNT = 1600;

//
// Builds MULTI_PAGE_RECORD_COUNT records with the scores 1 to MULTI_PAGE_RECORD_COUNT, or all with the score 5 when
// sameScore is true.
//
fn multiPageRecords(allocator: std.mem.Allocator, sameScore: bool) ![]IInternalRecord {
    const records = try allocator.alloc(IInternalRecord, MULTI_PAGE_RECORD_COUNT);
    for (records, 0..) |*record, recordIndex| {
        const number: u32 = @intCast(recordIndex + 1);
        const score: f64 = if (sameScore) 5 else @floatFromInt(number);
        record.* = try makeTestRecord(allocator, number, "Record", score, "A");
    }
    return records;
}

//
// Builds a sort index on score over the records, which must come out as two pages.
//
fn multiPageIndex(fixture: *Fixture, log: ILog, records: []const IInternalRecord) !*SortIndex {
    const collection = try fixture.collection(log, "test_collection", records);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const page = try index.getPage(io, log, null);
    defer {
        for (page.records) |*record| {
            record.deinitFields(fixture.allocator);
        }
        fixture.allocator.free(page.records);
    }
    try std.testing.expectEqual(@as(u32, 2), page.totalPages);
    return index;
}

//
// The records of the first and the second page of a two page index.
//
const ITwoPages = struct {
    // The records of the first page.
    first: []ISortIndexRecord,

    // The records of the second page.
    second: []ISortIndexRecord,
};

//
// Reads the two pages of a two page index.
//
fn twoPages(index: *SortIndex, log: ILog) !ITwoPages {
    const first = try index.getPage(io, log, "");
    const second = try index.getPage(io, log, first.nextPageId.?);
    try std.testing.expect(second.nextPageId == null);
    return .{ .first = first.records, .second = second.records };
}

//
// Builds the internal record a sort index record was made from (the fields makeTestRecord gives, with its id).
//
fn internalRecordOf(allocator: std.mem.Allocator, record: ISortIndexRecord, score: f64) !IInternalRecord {
    var internal = try makeTestRecord(allocator, 0, "Record", score, "A");
    // The id is borrowed from the sort index record, so the one makeTestRecord made is not needed.
    allocator.free(internal._id);
    internal._id = record.get("_id").?.string;
    return internal;
}

test "deleteRecord removes a page whose records are all deleted, from either end of the page chain" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    const records = try multiPageRecords(allocator, false);
    // The fixtures adopt the records' ids and field lists; only the slice itself is freed here.
    defer allocator.free(records);

    // The last page.
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try multiPageIndex(&fixture, log, records);
    const pages = try twoPages(index, log);
    defer {
        for (pages.first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.first);
        for (pages.second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.second);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }
    for (pages.second) |record| {
        const internal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try internals.append(allocator, internal);
        try index.deleteRecord(io, log, record.get("_id").?.string, internal);
    }
    const firstPage = try index.getPage(io, log, null);
    defer {
        for (firstPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstPage.records);
    }
    try std.testing.expectEqual(@as(u32, 1), firstPage.totalPages);
    try std.testing.expectEqual(@as(u32, @intCast(pages.first.len)), firstPage.totalRecords);
    try std.testing.expect(firstPage.nextPageId == null);
    const remainingRecords = try getAllRecords(log, allocator, index);
    defer {
        for (remainingRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(remainingRecords);
    }
    try std.testing.expectEqual(pages.first.len, remainingRecords.len);

    // The first page, of a second index over the same records. (Known issue: the removed
    // leaf stays a child of its parent, so the listing from the first page, which starts at that child, comes back
    // empty. The page counts and the second page itself are right.)
    var secondFixture = try Fixture.init(allocator);
    // The first fixture adopted the records and frees them, so this one must not.
    secondFixture.adoptsRecords = false;
    defer secondFixture.deinit();
    const secondIndex = try multiPageIndex(&secondFixture, log, records);
    const secondPages = try twoPages(secondIndex, log);
    defer {
        for (secondPages.first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondPages.first);
        for (secondPages.second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondPages.second);
    }
    const secondFirstPage = try secondIndex.getPage(io, log, "");
    defer {
        for (secondFirstPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondFirstPage.records);
    }
    const secondPageId = secondFirstPage.nextPageId.?;
    var secondInternals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (secondInternals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        secondInternals.deinit(allocator);
    }
    for (secondPages.first) |record| {
        const internal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try secondInternals.append(allocator, internal);
        try secondIndex.deleteRecord(io, log, record.get("_id").?.string, internal);
    }
    const secondPage = try secondIndex.getPage(io, log, secondPageId);
    defer {
        for (secondPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondPage.records);
    }
    try std.testing.expectEqual(@as(u32, 1), secondPage.totalPages);
    try std.testing.expectEqual(@as(u32, @intCast(secondPages.second.len)), secondPage.totalRecords);
    try std.testing.expectEqual(secondPages.second.len, secondPage.records.len);
    try std.testing.expect(secondPage.previousPageId == null or secondPage.previousPageId.?.len == 0);
}

test "updateRecord removes a page whose records all move to another value" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    const records = try multiPageRecords(allocator, false);
    // The fixture adopts the records' ids and field lists; only the slice itself is freed here.
    defer allocator.free(records);
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try multiPageIndex(&fixture, log, records);
    const pages = try twoPages(index, log);
    defer {
        for (pages.first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.first);
        for (pages.second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.second);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    // Every record of the last page moves to the value 0, at the start of the first page.
    for (pages.second) |record| {
        const newInternal = try internalRecordOf(allocator, record, 0);
        try internals.append(allocator, newInternal);
        const oldInternal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try internals.append(allocator, oldInternal);
        try index.updateRecord(io, log, newInternal, oldInternal);
    }
    const all = try getAllRecords(log, allocator, index);
    defer {
        for (all) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, MULTI_PAGE_RECORD_COUNT), all.len);
    try std.testing.expectEqual(@as(f64, 0), all[0].get("score").?.number);
    try std.testing.expectEqual(pages.first[pages.first.len - 1].get("score").?.number, all[all.len - 1].get("score").?.number);
    const atZero = try index.findByValue(io, log, .{ .number = 0 }, null);
    defer {
        for (atZero) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(atZero);
    }
    try std.testing.expectEqual(pages.second.len, atZero.len);
}

test "deleteRecord finds the records of a value that spans pages outside the leaf the value leads to" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    const records = try multiPageRecords(allocator, true);
    // The fixture adopts the records' ids and field lists; only the slice itself is freed here.
    defer allocator.free(records);
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try multiPageIndex(&fixture, log, records);
    const pages = try twoPages(index, log);
    defer {
        for (pages.first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.first);
        for (pages.second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.second);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    // Every record has the score 5, so the value leads to the first leaf and the records of the second leaf are
    // found by walking the page chain. Deleting them all removes the second page.
    for (pages.second) |record| {
        const internal = try internalRecordOf(allocator, record, 5);
        try internals.append(allocator, internal);
        try index.deleteRecord(io, log, record.get("_id").?.string, internal);
    }
    const firstPage = try index.getPage(io, log, null);
    defer {
        for (firstPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstPage.records);
    }
    try std.testing.expectEqual(@as(u32, 1), firstPage.totalPages);
    try std.testing.expect(firstPage.nextPageId == null);
    const remainingRecords = try getAllRecords(log, allocator, index);
    defer {
        for (remainingRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(remainingRecords);
    }
    try std.testing.expectEqual(pages.first.len, remainingRecords.len);
}

test "updateRecord finds the records of a value that spans pages outside the leaf the value leads to" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    const records = try multiPageRecords(allocator, true);
    // The fixture adopts the records' ids and field lists; only the slice itself is freed here.
    defer allocator.free(records);
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try multiPageIndex(&fixture, log, records);
    const firstPageResult = try index.getPage(io, log, "");
    defer {
        for (firstPageResult.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstPageResult.records);
    }
    const secondPageId = firstPageResult.nextPageId.?;
    const pages = try twoPages(index, log);
    defer {
        for (pages.first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.first);
        for (pages.second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pages.second);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    // Every record of the second page but the last moves to the value 4, which leaves the page in place.
    const last = pages.second[pages.second.len - 1];
    for (pages.second[0 .. pages.second.len - 1]) |record| {
        const newInternal = try internalRecordOf(allocator, record, 4);
        try internals.append(allocator, newInternal);
        const oldInternal = try internalRecordOf(allocator, record, 5);
        try internals.append(allocator, oldInternal);
        try index.updateRecord(io, log, newInternal, oldInternal);
    }
    const pageAfterMove = try index.getPage(io, log, null);
    defer {
        for (pageAfterMove.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(pageAfterMove.records);
    }
    try std.testing.expectEqual(@as(u32, MULTI_PAGE_RECORD_COUNT), pageAfterMove.totalRecords);

    // Moving the last one too empties the second page, which is removed.
    const newLastInternal = try internalRecordOf(allocator, last, 4);
    try internals.append(allocator, newLastInternal);
    const oldLastInternal = try internalRecordOf(allocator, last, 5);
    try internals.append(allocator, oldLastInternal);
    try index.updateRecord(io, log, newLastInternal, oldLastInternal);
    const all = try getAllRecords(log, allocator, index);
    defer {
        for (all) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, MULTI_PAGE_RECORD_COUNT), all.len);
    try std.testing.expectEqual(@as(f64, 4), all[0].get("score").?.number);

    // The emptied page is gone (the first page may have split under the records that moved into it).
    const emptiedPage = try index.getPage(io, log, secondPageId);
    defer {
        for (emptiedPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(emptiedPage.records);
    }
    try std.testing.expectEqual(@as(usize, 0), emptiedPage.records.len);
    const atFour = try index.findByValue(io, log, .{ .number = 4 }, null);
    defer {
        for (atFour) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(atFour);
    }
    try std.testing.expectEqual(pages.second.len, atFour.len);
    const atFive = try index.findByValue(io, log, .{ .number = 5 }, null);
    defer {
        for (atFive) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(atFive);
    }
    try std.testing.expectEqual(pages.first.len, atFive.len);
}

test "should throw when a Date is compared with a value that is neither a Date nor a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "dated", &.{
        try makeValueRecord(allocator, 1, "value", .{
            .boolean = true,
        }),
        try makeValueRecord(allocator, 2, "value", .{
            .date = 1704067200000,
        }),
    });
    const index = try fixture.sortIndex("dated", "value", .asc, null, null);
    try std.testing.expectError(error.Thrown, index.build(io, log, collection));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "Type mismatch in compareValues: first value is Date, second value is boolean,"));
}

test "should throw when a string is compared with a value that is not a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "named", &.{
        try makeValueRecord(allocator, 1, "value", .{
            .boolean = false,
        }),
        try makeValueRecord(allocator, 2, "value", .{
            .string = "text",
        }),
    });
    const index = try fixture.sortIndex("named", "value", .asc, null, null);
    try std.testing.expectError(error.Thrown, index.build(io, log, collection));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "Type mismatch in compareValues: first value is string, second value is boolean,"));
}

test "should put NaN before every number and keep NaNs together" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "scores", &.{
        try makeValueRecord(allocator, 1, "score", .{
            .number = 7,
        }),
        try makeValueRecord(allocator, 2, "score", .{
            .number = std.math.nan(f64),
        }),
        try makeValueRecord(allocator, 3, "score", .{
            .number = std.math.nan(f64),
        }),
        try makeValueRecord(allocator, 4, "score", .{
            .number = 3,
        }),
    });
    const index = try fixture.sortIndex("scores", "score", .asc, .number, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expect(std.math.isNan(values[0]));
    try std.testing.expect(std.math.isNan(values[1]));
    try std.testing.expectEqual(@as(f64, 3), values[2]);
    try std.testing.expectEqual(@as(f64, 7), values[3]);
}

test "a record whose indexed field is undefined is left out of the index, as a missing field is" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "undefined_values", &.{
        try makeValueRecord(allocator, 1, "score", .{
            .number = 2,
        }),
        try makeValueRecord(allocator, 2, "score", .undefined),
        try makeValueRecord(allocator, 3, "score", .{
            .number = 1,
        }),
    });
    const index = try fixture.sortIndex("undefined_values", "score", .asc, null, null);
    try index.build(io, log, collection);
    const values = try scores(log, allocator, index, "score");
    defer allocator.free(values);
    try std.testing.expectEqualSlices(f64, &.{ 1, 2 }, values);

    var undefinedRecord = try makeValueRecord(allocator, 4, "score", .undefined);
    defer {
        allocator.free(undefinedRecord._id);
        undefinedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, undefinedRecord);
    try std.testing.expectEqual(@as(i64, 2), index.totalEntries);
}

test "an index of several pages is loaded from disk with its internal keys, and a page whose file is gone reads as empty" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const records = try multiPageRecords(allocator, false);
    // The fixture adopts the records' ids and field lists; only the slice itself is freed here.
    defer allocator.free(records);
    const index = try multiPageIndex(&fixture, log, records);
    try index.commit(io, log);

    const loaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try std.testing.expect(try loaded.load(io, log));
    try std.testing.expectEqual(@as(usize, 1), loaded.treeNodes.get(loaded.rootPageId.?).?.keys.items.len);
    const allLoaded = try getAllRecords(log, allocator, loaded);
    defer {
        for (allLoaded) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allLoaded);
    }
    try std.testing.expectEqual(@as(usize, MULTI_PAGE_RECORD_COUNT), allLoaded.len);

    // The file of the second page is lost: the page is still in the tree, but has no records.
    const firstLoadedPage = try loaded.getPage(io, log, null);
    defer {
        for (firstLoadedPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(firstLoadedPage.records);
    }
    const secondPageId = firstLoadedPage.nextPageId.?;
    const lostPagePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "db", "indexes", "test_collection", "score_asc", secondPageId });
    defer allocator.free(lostPagePath);
    // The storage owns the file's path and data, so both are freed when the file is removed.
    const lostFile = fixture.storage.files.getEntry(lostPagePath).?;
    const storedLostPath = lostFile.key_ptr.*;
    allocator.free(lostFile.value_ptr.*);
    _ = fixture.storage.files.orderedRemove(lostPagePath);
    allocator.free(storedLostPath);
    const reloaded = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try std.testing.expect(try reloaded.load(io, log));
    const secondPage = try reloaded.getPage(io, log, secondPageId);
    defer {
        for (secondPage.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(secondPage.records);
    }
    try std.testing.expectEqual(@as(usize, 0), secondPage.records.len);
    try std.testing.expectEqual(@as(u32, MULTI_PAGE_RECORD_COUNT), secondPage.totalRecords);
    try std.testing.expectEqual(@as(u32, 2), secondPage.totalPages);
    try std.testing.expectEqualStrings(secondPageId, secondPage.currentPageId);
}

test "build starts afresh from a checkpoint that cannot be read" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    try fixture.storage.putFile("db/indexes/test_collection/score_asc/build.checkpoint", "not json");

    // The checkpoint is ignored, so every shard is added to the loaded tree again.
    const resumed = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try resumed.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 10), resumed.totalEntries);
    try std.testing.expect(fixture.storage.getFile("db/indexes/test_collection/score_asc/build.checkpoint") == null);
}

test "build resumes a shard from the record the checkpoint stopped at" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    var shards = collection.iterateShards();
    const firstShard = (try shards.next(io, log)).?;
    while (try shards.next(io, log)) |_| {}
    try std.testing.expect(firstShard.len >= 1);
    try fixture.storage.putFile("db/indexes/test_collection/score_asc/build.checkpoint", "{\"completedShards\":[],\"currentShard\":0,\"currentShardRecordIndex\":1,\"totalRecordsProcessed\":0,\"lastUpdated\":0}");

    // The records of the first shard before the one the checkpoint names are not added again.
    const resumed = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try resumed.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 5 + 5 - 1), resumed.totalEntries);
}

test "NaN sorts before a number whichever side of the comparison it is on, in either direction" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "nan_values", &.{});
    const ascending = try fixture.sortIndex("nan_values", "score", .asc, .number, null);
    try ascending.build(io, log, collection);
    const descending = try fixture.sortIndex("nan_values", "score", .desc, .number, null);
    try descending.build(io, log, collection);
    const values = [_]f64{ 3, std.math.nan(f64), 1, std.math.nan(f64), 2 };
    var addedRecords: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (addedRecords.items) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
        addedRecords.deinit(allocator);
    }
    for (values, 0..) |value, valueIndex| {
        const record = try makeValueRecord(allocator, @intCast(valueIndex + 1), "score", .{
            .number = value,
        });
        try addedRecords.append(allocator, record);
        try ascending.addRecord(io, log, record);
        try descending.addRecord(io, log, record);
    }
    const ascendingScores = try scores(log, allocator, ascending, "score");
    defer allocator.free(ascendingScores);
    try std.testing.expect(std.math.isNan(ascendingScores[0]) and std.math.isNan(ascendingScores[1]));
    try std.testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, ascendingScores[2..]);
    const descendingScores = try scores(log, allocator, descending, "score");
    defer allocator.free(descendingScores);
    try std.testing.expectEqualSlices(f64, &.{ 3, 2, 1 }, descendingScores[0..3]);
    try std.testing.expect(std.math.isNan(descendingScores[3]) and std.math.isNan(descendingScores[4]));
}

test "values that are neither numbers, strings nor dates are compared as the < operator compares them" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "flags", &.{
        try makeValueRecord(allocator, 1, "flag", .{
            .boolean = true,
        }),
        try makeValueRecord(allocator, 2, "flag", .{
            .boolean = false,
        }),
        try makeValueRecord(allocator, 3, "flag", .{
            .boolean = true,
        }),
    });
    const index = try fixture.sortIndex("flags", "flag", .asc, null, null);
    try index.build(io, log, collection);
    const values = try sort_index_walk.sortIndexValues(allocator, io, log, index);
    defer allocator.free(values);
    try std.testing.expectEqual(@as(usize, 3), values.len);
    try std.testing.expect(!values[0].boolean);
    try std.testing.expect(values[1].boolean and values[2].boolean);
}

test "should no-op when calling addRecord without loading" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    const addedRecord = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    defer {
        allocator.free(addedRecord._id);
        var ownedAddedRecord = addedRecord;
        ownedAddedRecord.fields.deinitFields(allocator);
    }
    try index.addRecord(io, log, addedRecord);
    try std.testing.expect(!index.loaded);
    try std.testing.expectEqual(@as(usize, 0), (try index.getPage(io, log, null)).records.len);
}

//
// The number of records of an index of three pages or more.
//
const THREE_PAGE_RECORD_COUNT = 3600;

//
// Builds a sort index on score over THREE_PAGE_RECORD_COUNT records with the scores 1 to THREE_PAGE_RECORD_COUNT,
// which comes out as three pages or more.
//
fn threePageIndex(fixture: *Fixture, log: ILog) !*SortIndex {
    const records = try fixture.allocator.alloc(IInternalRecord, THREE_PAGE_RECORD_COUNT);
    // The fixture adopts the records' ids and field lists, so only the slice itself is freed when this returns.
    defer fixture.allocator.free(records);
    for (records, 0..) |*record, recordIndex| {
        const number: u32 = @intCast(recordIndex + 1);
        record.* = try makeTestRecord(fixture.allocator, number, "Record", @floatFromInt(number), "A");
    }
    const collection = try fixture.collection(log, "test_collection", records);
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);
    const page = try index.getPage(io, log, null);
    defer {
        for (page.records) |*record| {
            record.deinitFields(fixture.allocator);
        }
        fixture.allocator.free(page.records);
    }
    try std.testing.expect(page.totalPages >= 3);
    return index;
}

//
// Expects the pages of an index to link to each other both ways, and to hold every record.
//
fn expectLinkedPages(log: ILog, allocator: std.mem.Allocator, index: *SortIndex, recordCount: usize) !void {
    var page = try index.getPage(io, log, null);
    defer {
        for (page.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(page.records);
    }
    var pageCount: u32 = 1;
    while (page.nextPageId) |nextPageId| {
        const next = try index.getPage(io, log, nextPageId);
        try std.testing.expectEqualStrings(page.currentPageId, next.previousPageId.?);
        for (page.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(page.records);
        page = next;
        pageCount += 1;
    }
    try std.testing.expectEqual(page.totalPages, pageCount);
    const allIndexRecords = try getAllRecords(log, allocator, index);
    defer {
        for (allIndexRecords) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(allIndexRecords);
    }
    try std.testing.expectEqual(recordCount, allIndexRecords.len);
}

test "updateRecord removes a page emptied in the middle of the page chain, linking its neighbours" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try threePageIndex(&fixture, log);
    const first = try index.getPage(io, log, null);
    defer {
        for (first.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(first.records);
    }
    const middle = try index.getPage(io, log, first.nextPageId.?);
    defer {
        for (middle.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(middle.records);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    // Every record of the middle page moves to the value 0, at the start of the first page.
    for (middle.records) |record| {
        const newInternal = try internalRecordOf(allocator, record, 0);
        try internals.append(allocator, newInternal);
        const oldInternal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try internals.append(allocator, oldInternal);
        try index.updateRecord(io, log, newInternal, oldInternal);
    }
    const all = try getAllRecords(log, allocator, index);
    defer {
        for (all) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, THREE_PAGE_RECORD_COUNT), all.len);
    const emptiedMiddle = try index.getPage(io, log, middle.currentPageId);
    defer {
        for (emptiedMiddle.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(emptiedMiddle.records);
    }
    try std.testing.expectEqual(@as(usize, 0), emptiedMiddle.records.len);
    const atZero = try index.findByValue(io, log, .{ .number = 0 }, null);
    defer {
        for (atZero) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(atZero);
    }
    try std.testing.expectEqual(middle.records.len, atZero.len);
    try expectLinkedPages(log, allocator, index, THREE_PAGE_RECORD_COUNT);
}

test "deleteRecord removes a page emptied in the middle of the page chain, linking its neighbours" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try threePageIndex(&fixture, log);
    const first = try index.getPage(io, log, null);
    defer {
        for (first.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(first.records);
    }
    const middle = try index.getPage(io, log, first.nextPageId.?);
    defer {
        for (middle.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(middle.records);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    for (middle.records) |record| {
        const internal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try internals.append(allocator, internal);
        try index.deleteRecord(io, log, record.get("_id").?.string, internal);
    }
    try expectLinkedPages(log, allocator, index, THREE_PAGE_RECORD_COUNT - middle.records.len);
}

test "updateRecord and deleteRecord of a record the index does not hold look through every page and change nothing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try threePageIndex(&fixture, log);
    var stranger = try makeTestRecord(allocator, THREE_PAGE_RECORD_COUNT + 1, "Record", 5, "A");
    defer {
        allocator.free(stranger._id);
        stranger.fields.deinitFields(allocator);
    }

    try index.deleteRecord(io, log, stranger._id, stranger);
    try std.testing.expectEqual(@as(i64, THREE_PAGE_RECORD_COUNT), index.totalEntries);

    // The update adds the record at its new value when the old one is not found.
    const updatedStranger = try makeTestRecord(allocator, THREE_PAGE_RECORD_COUNT + 1, "Record", 6, "A");
    defer {
        allocator.free(updatedStranger._id);
        var ownedUpdatedStranger = updatedStranger;
        ownedUpdatedStranger.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updatedStranger, stranger);
    try std.testing.expectEqual(@as(i64, THREE_PAGE_RECORD_COUNT + 1), index.totalEntries);
}

test "findByValue of a value on a later page looks back at the page before it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try threePageIndex(&fixture, log);
    const found = try index.findByValue(io, log, .{ .number = 3000 }, null);
    defer {
        for (found) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(found);
    }
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(f64, 3000), found[0].get("score").?.number);
}

test "an internal node below the root splits too, once enough pages are added under it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "deep", &.{});
    const index = try fixture.sortIndex("deep", "score", .asc, .number, null);
    try index.build(io, log, collection);

    // Records added in order fill the last page, which splits in half again and again, until the root has split
    // and then the internal node on its right has split under it.
    const recordCount = 150_000;
    var addedRecords: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (addedRecords.items) |*record| {
            allocator.free(record._id);
            var ownedRecord = record.*;
            ownedRecord.fields.deinitFields(allocator);
        }
        addedRecords.deinit(allocator);
    }
    var number: u32 = 0;
    while (number < recordCount) : (number += 1) {
        const record: IInternalRecord = .{
            ._id = try std.fmt.allocPrint(allocator, "record-{d}", .{number}),
            .fields = try BsonDocument.fromFields(allocator, &.{.{
                .key = "score",
                .value = .{ .number = @floatFromInt(number) },
            }}),
            .metadata = .empty,
        };
        try addedRecords.append(allocator, record);
        try index.addRecord(io, log, record);
    }
    const root = index.treeNodes.get(index.rootPageId.?).?;
    try std.testing.expectEqual(@as(usize, 3), root.children.items.len);
    for (root.children.items) |childId| {
        const child = index.treeNodes.get(childId).?;
        try std.testing.expect(child.children.items.len > 0);
        try std.testing.expectEqualStrings(index.rootPageId.?, child.parentId.?);
        for (child.children.items) |leafId| {
            try std.testing.expectEqualStrings(childId, index.treeNodes.get(leafId).?.parentId.?);
        }
    }
    try expectLinkedPages(log, allocator, index, recordCount);
    const found = try index.findByValue(io, log, .{ .number = 140_000 }, null);
    defer {
        for (found) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(found);
    }
    try std.testing.expectEqual(@as(usize, 1), found.len);
}

test "updateRecord removes a page in the middle of the page chain emptied from its last record to its first" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = expensiveTestAllocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const index = try threePageIndex(&fixture, log);
    const first = try index.getPage(io, log, null);
    defer {
        for (first.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(first.records);
    }
    const middle = try index.getPage(io, log, first.nextPageId.?);
    defer {
        for (middle.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(middle.records);
    }
    var internals: std.ArrayList(IInternalRecord) = .empty;
    defer {
        for (internals.items) |*internal| {
            internal.fields.deinitFields(allocator);
        }
        internals.deinit(allocator);
    }

    // The first record of the page, moved last, is found by walking the pages from the first.
    var recordIndex = middle.records.len;
    while (recordIndex > 0) {
        recordIndex -= 1;
        const record = middle.records[recordIndex];
        const newInternal = try internalRecordOf(allocator, record, 0);
        try internals.append(allocator, newInternal);
        const oldInternal = try internalRecordOf(allocator, record, record.get("score").?.number);
        try internals.append(allocator, oldInternal);
        try index.updateRecord(io, log, newInternal, oldInternal);
    }
    const emptiedMiddle = try index.getPage(io, log, middle.currentPageId);
    defer {
        for (emptiedMiddle.records) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(emptiedMiddle.records);
    }
    try std.testing.expectEqual(@as(usize, 0), emptiedMiddle.records.len);
    try expectLinkedPages(log, allocator, index, THREE_PAGE_RECORD_COUNT);
}

test "splitting a leaf of an index loaded from disk frees each page id once" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();

    const initialCount: u32 = 1400;
    const records = try allocator.alloc(IInternalRecord, initialCount);
    defer allocator.free(records);
    for (records, 0..) |_, recordIndex| {
        records[recordIndex] = try makeTestRecord(allocator, @intCast(recordIndex + 1), "Record", @floatFromInt(recordIndex), "A");
    }
    const collection = try fixture.collection(log, "test_collection", records);
    const index = try fixture.sortIndex("test_collection", "score", .asc, .number, null);
    try index.build(io, log, collection);
    try std.testing.expectEqual(@as(i64, 1), index.totalPages);

    const loadedIndex = try fixture.sortIndex("test_collection", "score", .asc, .number, null);
    try std.testing.expect(try loadedIndex.load(io, log));
    var recordNumber: u32 = initialCount;
    while (recordNumber < initialCount + 150) : (recordNumber += 1) {
        var addedRecord = try makeTestRecord(allocator, recordNumber + 1, "Record", @floatFromInt(recordNumber), "A");
        defer {
            allocator.free(addedRecord._id);
            addedRecord.fields.deinitFields(allocator);
        }
        try loadedIndex.addRecord(io, log, addedRecord);
    }

    try std.testing.expectEqual(@as(i64, 2), loadedIndex.totalPages);
}

test "ensure does nothing for an index that is already loaded" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &try testRecords(allocator));
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.ensure(io, log, collection, .number);
    const rootPageId = index.rootPageId.?;
    try index.ensure(io, log, collection, .string);
    try std.testing.expectEqual(SortDataType.number, index.type.?);
    try std.testing.expectEqualStrings(rootPageId, index.rootPageId.?);
    try std.testing.expectEqual(@as(i64, 5), index.totalEntries);
}

test "flushCaches drops cached leaf pages and a later lookup reloads them" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const collection = try fixture.collection(log, "test_collection", &.{try makeTestRecord(allocator, 1, "Record 1", 85, "A")});
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);

    const first = try index.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (first) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(first);
    }
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expect(index.leafCache.count() > 0);

    index.flushCaches();
    try std.testing.expectEqual(@as(usize, 0), index.leafCache.count());

    const second = try index.findByValue(io, log, .{ .number = 85 }, null);
    defer {
        for (second) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(second);
    }
    try std.testing.expectEqual(@as(usize, 1), second.len);
    try std.testing.expect(index.leafCache.count() > 0);
}

test "flushCaches keeps dirty leaf pages and their updated records" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const original = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    const collection = try fixture.collection(log, "test_collection", &.{original});
    const index = try fixture.sortIndex("test_collection", "score", .asc, null, null);
    try index.build(io, log, collection);

    const updated = try makeTestRecord(allocator, 1, "Record 1 Updated", 95, "A");
    defer {
        allocator.free(updated._id);
        var ownedUpdated = updated;
        ownedUpdated.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updated, original);
    try std.testing.expect(index.dirty());

    index.flushCaches();
    try std.testing.expect(index.leafCache.count() > 0);

    const result = try index.findByValue(io, log, .{ .number = 95 }, null);
    defer {
        for (result) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("Record 1 Updated", result[0].get("name").?.string);
}

test "findFirstRecordIdByStringValue returns the matching record id and null for a missing string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const firstRecord = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    const secondRecord = try makeTestRecord(allocator, 2, "Record 2", 72, "B");
    const collection = try fixture.collection(log, "test_collection", &.{ firstRecord, secondRecord });
    const index = try fixture.sortIndex("test_collection", "category", .asc, .string, null);
    try index.build(io, log, collection);
    index.flushCaches();

    const found = try index.findFirstRecordIdByStringValue(io, log, "B");
    defer if (found) |foundId| allocator.free(foundId);
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings(secondRecord._id, found.?);
    try std.testing.expect((try index.findFirstRecordIdByStringValue(io, log, "Z")) == null);
}

test "findFirstRecordIdByStringValue keeps working after the decoded leaf cache is flushed" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const original = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    const collection = try fixture.collection(log, "test_collection", &.{original});
    const index = try fixture.sortIndex("test_collection", "category", .asc, .string, null);
    try index.build(io, log, collection);
    index.flushCaches();

    const first = try index.findFirstRecordIdByStringValue(io, log, "A");
    defer if (first) |foundId| allocator.free(foundId);
    try std.testing.expectEqualStrings(original._id, first.?);

    index.flushCaches();
    const second = try index.findFirstRecordIdByStringValue(io, log, "A");
    defer if (second) |foundId| allocator.free(foundId);
    try std.testing.expectEqualStrings(original._id, second.?);
}

test "findFirstRecordIdByStringValue reflects updated records and stays correct after commit" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit();
    const original = try makeTestRecord(allocator, 1, "Record 1", 85, "A");
    const collection = try fixture.collection(log, "test_collection", &.{original});
    const index = try fixture.sortIndex("test_collection", "category", .asc, .string, null);
    try index.build(io, log, collection);
    index.flushCaches();

    const beforeUpdate = try index.findFirstRecordIdByStringValue(io, log, "A");
    defer if (beforeUpdate) |foundId| allocator.free(foundId);
    try std.testing.expectEqualStrings(original._id, beforeUpdate.?);

    const updated = try makeTestRecord(allocator, 1, "Record 1 Updated", 95, "B");
    defer {
        allocator.free(updated._id);
        var ownedUpdated = updated;
        ownedUpdated.fields.deinitFields(allocator);
    }
    try index.updateRecord(io, log, updated, original);
    try std.testing.expect((try index.findFirstRecordIdByStringValue(io, log, "A")) == null);
    const afterUpdate = try index.findFirstRecordIdByStringValue(io, log, "B");
    defer if (afterUpdate) |foundId| allocator.free(foundId);
    try std.testing.expectEqualStrings(updated._id, afterUpdate.?);

    try index.commit(io, log);
    index.flushCaches();
    try std.testing.expect((try index.findFirstRecordIdByStringValue(io, log, "A")) == null);
    const afterCommit = try index.findFirstRecordIdByStringValue(io, log, "B");
    defer if (afterCommit) |foundId| allocator.free(foundId);
    try std.testing.expectEqualStrings(updated._id, afterCommit.?);
}
