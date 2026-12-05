//
// Each listing loop ends when the continuation token is empty, so a storage that answers an empty continuation token
// ends the listing like one that answers none. These tests list through a storage that answers "" where it would answer
// nothing, and fail if anything asks it for the page after an empty token.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const test_clock = @import("test-clock.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const IStorage = storage_zig.storage.IStorage;
const IListResult = storage_zig.storage.IListResult;

const io = std.testing.io;

//
// A valid record id.
//
const RECORD_ID = "11111111-1111-4111-a111-111111111111";

//
// Generates tree ids.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

//
// Fails a listing that continues from an empty token, and answers "" in place of no token.
//
fn answerEmptyToken(next: ?[]const u8, result: IListResult) !IListResult {
    if (next != null and next.?.len == 0) {
        return error.ListedAgainAfterAnEmptyToken;
    }
    var answer = result;
    if (answer.next == null) {
        answer.next = "";
    }
    return answer;
}

//
// MemoryStorage.listFiles, answering "" in place of no continuation token.
//
fn listFilesWithEmptyToken(ptr: *anyopaque, allocator: std.mem.Allocator, ioValue: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
    const memoryStorage: *MemoryStorage = @ptrCast(@alignCast(ptr));
    if (next != null and next.?.len == 0) {
        return error.ListedAgainAfterAnEmptyToken;
    }
    return answerEmptyToken(next, try memoryStorage.listFiles(allocator, ioValue, path, max, next));
}

//
// MemoryStorage.listDirs, answering "" in place of no continuation token.
//
fn listDirsWithEmptyToken(ptr: *anyopaque, allocator: std.mem.Allocator, ioValue: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
    const memoryStorage: *MemoryStorage = @ptrCast(@alignCast(ptr));
    if (next != null and next.?.len == 0) {
        return error.ListedAgainAfterAnEmptyToken;
    }
    return answerEmptyToken(next, try memoryStorage.listDirs(allocator, ioValue, path, max, next));
}

//
// The vtable of MemoryStorage with the two listings replaced.
//
var empty_token_vtable: IStorage.VTable = undefined;

//
// Gets an IStorage over the memory storage whose listings answer "" in place of no continuation token.
//
fn emptyTokenStorage(memoryStorage: *MemoryStorage) IStorage {
    empty_token_vtable = storage_zig.storage.implement(MemoryStorage).*;
    empty_token_vtable.listFiles = listFilesWithEmptyToken;
    empty_token_vtable.listDirs = listDirsWithEmptyToken;
    return .{
        .ptr = memoryStorage,
        .vtable = &empty_token_vtable,
        .location = "memory://mock",
    };
}

//
// Writes one record into collection "users" and commits it through a normal storage.
//
fn writeOneRecord(log: ILog, allocator: std.mem.Allocator, memoryStorage: *MemoryStorage) !void {
    const database = try bdb.database.BsonDatabase.init(allocator, memoryStorage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
    defer database.deinit();
    const collection = try database.collection("users");
    try collection.setInternalRecord(io, log, .{
        ._id = RECORD_ID,
        .fields = try BsonDocument.fromFields(allocator, &.{.{ .key = "name", .value = .{ .string = "Ann" } }}),
        .metadata = .empty,
    });
    try database.commit(io, log);
}

test "BsonDatabase.collections stops listing on an empty continuation token" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var memoryStorage = MemoryStorage.init(allocator);
    defer memoryStorage.deinit(allocator);
    try writeOneRecord(log, allocator, &memoryStorage);

    const database = try bdb.database.BsonDatabase.init(allocator, emptyTokenStorage(&memoryStorage), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
    defer database.deinit();
    const names = try database.collections(io);
    defer {
        for (names) |name| {
            allocator.free(name);
        }
        allocator.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("users", names[0]);
}

test "BsonCollection.iterateShards stops listing on an empty continuation token" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var memoryStorage = MemoryStorage.init(allocator);
    defer memoryStorage.deinit(allocator);
    try writeOneRecord(log, allocator, &memoryStorage);

    const database = try bdb.database.BsonDatabase.init(allocator, emptyTokenStorage(&memoryStorage), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
    defer database.deinit();
    const collection = try database.collection("users");
    var shards = collection.iterateShards();
    const firstShard = (try shards.next(io, log)).?;
    try std.testing.expectEqual(@as(usize, 1), firstShard.len);
    try std.testing.expectEqualStrings(RECORD_ID, firstShard[0]._id);
    try std.testing.expect(try shards.next(io, log) == null);
}

test "listShards stops listing on an empty continuation token" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var memoryStorage = MemoryStorage.init(allocator);
    defer memoryStorage.deinit(allocator);
    try writeOneRecord(log, allocator, &memoryStorage);

    const shardIds = try bdb.merkle_tree.listShards(allocator, io, emptyTokenStorage(&memoryStorage), "", "users");
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    try std.testing.expectEqual(@as(usize, 1), shardIds.len);
}

test "buildDatabaseMerkleTree stops listing collections on an empty continuation token" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var memoryStorage = MemoryStorage.init(allocator);
    defer memoryStorage.deinit(allocator);
    try writeOneRecord(log, allocator, &memoryStorage);

    var tree = try bdb.merkle_tree.buildDatabaseMerkleTree(allocator, io, log, emptyTokenStorage(&memoryStorage), "", test_uuid_generator.uuidGenerator(), null, null, true);
    defer tree.deinit(allocator);
    try std.testing.expect(tree.merkle != null or tree.sort != null);
}

//
// MemoryStorage.listFiles, one name per page.
//
fn listFilesOneAtATime(ptr: *anyopaque, allocator: std.mem.Allocator, ioValue: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
    _ = max;
    const memoryStorage: *MemoryStorage = @ptrCast(@alignCast(ptr));
    return memoryStorage.listFiles(allocator, ioValue, path, 1, next);
}

//
// MemoryStorage.listDirs, one name per page.
//
fn listDirsOneAtATime(ptr: *anyopaque, allocator: std.mem.Allocator, ioValue: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
    _ = max;
    const memoryStorage: *MemoryStorage = @ptrCast(@alignCast(ptr));
    return memoryStorage.listDirs(allocator, ioValue, path, 1, next);
}

//
// The vtable of MemoryStorage with listings of one name per page.
//
var one_at_a_time_vtable: IStorage.VTable = undefined;

//
// Gets an IStorage over the memory storage whose listings answer one name per page, as a storage with more names than
// fit in one page answers.
//
fn oneAtATimeStorage(memoryStorage: *MemoryStorage) IStorage {
    one_at_a_time_vtable = storage_zig.storage.implement(MemoryStorage).*;
    one_at_a_time_vtable.listFiles = listFilesOneAtATime;
    one_at_a_time_vtable.listDirs = listDirsOneAtATime;
    return .{
        .ptr = memoryStorage,
        .vtable = &one_at_a_time_vtable,
        .location = "memory://mock",
    };
}

test "listShards and buildDatabaseMerkleTree follow the continuation token through every page of a listing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var memoryStorage = MemoryStorage.init(allocator);
    defer memoryStorage.deinit(allocator);
    const database = try bdb.database.BsonDatabase.init(allocator, memoryStorage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
    defer database.deinit();
    for ([_][]const u8{ "users", "photos" }) |collectionName| {
        const collection = try database.collection(collectionName);
        for ([_][]const u8{ RECORD_ID, "22222222-2222-4222-a222-222222222222", "33333333-3333-4333-a333-333333333333", "44444444-4444-4444-a444-444444444444", "55555555-5555-4555-a555-555555555555" }) |recordId| {
            try collection.setInternalRecord(io, log, .{
                ._id = recordId,
                .fields = try BsonDocument.fromFields(allocator, &.{.{ .key = "name", .value = .{ .string = "Ann" } }}),
                .metadata = .empty,
            });
        }
    }
    try database.commit(io, log);
    const wholeShards = try bdb.merkle_tree.listShards(allocator, io, memoryStorage.asStorage(), "", "users");
    defer {
        for (wholeShards) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(wholeShards);
    }
    try std.testing.expect(wholeShards.len >= 2);

    const pagedShards = try bdb.merkle_tree.listShards(allocator, io, oneAtATimeStorage(&memoryStorage), "", "users");
    defer {
        for (pagedShards) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(pagedShards);
    }
    try std.testing.expectEqual(wholeShards.len, pagedShards.len);
    for (wholeShards, pagedShards) |whole, paged| {
        try std.testing.expectEqualStrings(whole, paged);
    }
    var wholeTree = try bdb.merkle_tree.buildDatabaseMerkleTree(allocator, io, log, memoryStorage.asStorage(), "", test_uuid_generator.uuidGenerator(), null, null, true);
    defer wholeTree.deinit(allocator);
    var pagedTree = try bdb.merkle_tree.buildDatabaseMerkleTree(allocator, io, log, oneAtATimeStorage(&memoryStorage), "", test_uuid_generator.uuidGenerator(), null, null, true);
    defer pagedTree.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), pagedTree.sort.?.leafCount);
    try std.testing.expectEqualSlices(u8, wholeTree.sort.?.left.?.contentHash.?, pagedTree.sort.?.left.?.contentHash.?);
    try std.testing.expectEqualSlices(u8, wholeTree.sort.?.right.?.contentHash.?, pagedTree.sort.?.right.?.contentHash.?);
}
