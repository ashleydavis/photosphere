//
// A collection's merkle leaf keeps each shard's root hash. The shard's tree frees the hash it reported
// when it rebuilds, so the leaf must hold a copy of its own. This test puts two records into each of two
// shards and commits, then puts a third record into each shard and commits again, so one commit rebuilds
// both shards and rebuilds the collection tree between their upserts. The collection uses
// std.heap.page_allocator, whose free returns the pages to the system: a leaf left pointing at a freed
// hash faults here instead of crashing on a mobile.
//
const std = @import("std");
const bdb = @import("bdb-zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const test_clock = @import("test-clock.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonCollection = bdb.collection.BsonCollection;

const io = std.testing.io;

//
// The onDirty callback given to the collection under test.
//
fn onDirty(context: *anyopaque) void {
    _ = context;
}

//
// Generates tree and page ids.
//
var test_uuid_generator: utils.test_uuid_generator.TestUuidGenerator = .{};

//
// Builds a user record with the given id and name.
//
fn makeUser(allocator: std.mem.Allocator, id: []const u8, name: []const u8) !BsonDocument {
    return BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = id },
        },
        .{
            .key = "name",
            .value = .{ .string = name },
        },
    });
}

test "a commit rebuilds the collection tree over each shard's own copy of its root hash" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.heap.page_allocator;
    var storage = MemoryStorage.init(std.testing.allocator);
    defer storage.deinit(std.testing.allocator);

    const collection = try allocator.create(BsonCollection);
    collection.* = BsonCollection.init(allocator, "users", "", storage.asStorage(), "", test_uuid_generator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider(), .{ .context = &storage, .function = onDirty });
    defer collection.deinit();

    // Three ids in each of two different shards.
    var shardA: ?[]const u8 = null;
    var shardB: ?[]const u8 = null;
    var idsA: [3]?[]const u8 = .{ null, null, null };
    var idsB: [3]?[]const u8 = .{ null, null, null };
    var number: u32 = 0;
    while (number < 800 and (idsA[2] == null or idsB[2] == null)) : (number += 1) {
        const id = try std.fmt.allocPrint(allocator, "123e4567-e89b-12d3-a456-4266141740{x:0>2}", .{number});
        const shardId = try collection.getShardId(id);
        if (shardA == null) {
            shardA = shardId;
            idsA[0] = id;
        }
        else if (std.mem.eql(u8, shardId, shardA.?)) {
            if (idsA[2] == null) {
                var index: usize = 0;
                while (idsA[index] != null) : (index += 1) {}
                idsA[index] = id;
            }
            else {
                allocator.free(id);
            }
            allocator.free(shardId);
        }
        else if (shardB == null) {
            shardB = shardId;
            idsB[0] = id;
        }
        else if (std.mem.eql(u8, shardId, shardB.?)) {
            if (idsB[2] == null) {
                var index: usize = 0;
                while (idsB[index] != null) : (index += 1) {}
                idsB[index] = id;
            }
            else {
                allocator.free(id);
            }
            allocator.free(shardId);
        }
        else {
            allocator.free(shardId);
            allocator.free(id);
        }
    }
    try std.testing.expect(idsA[2] != null);
    try std.testing.expect(idsB[2] != null);

    var firstA0 = try makeUser(allocator, idsA[0].?, "First A0");
    try collection.insertOne(io, log, &firstA0, null);
    var firstA1 = try makeUser(allocator, idsA[1].?, "First A1");
    try collection.insertOne(io, log, &firstA1, null);
    var firstB0 = try makeUser(allocator, idsB[0].?, "First B0");
    try collection.insertOne(io, log, &firstB0, null);
    var firstB1 = try makeUser(allocator, idsB[1].?, "First B1");
    try collection.insertOne(io, log, &firstB1, null);
    try collection.commit(io, log);

    // Both shards are rebuilt and their old root hashes freed. The collection tree's rebuild, triggered
    // by the second shard's upsert, hashes both leaves: each must hold the collection's own copy.
    var secondA = try makeUser(allocator, idsA[2].?, "Second A");
    try collection.insertOne(io, log, &secondA, null);
    var secondB = try makeUser(allocator, idsB[2].?, "Second B");
    try collection.insertOne(io, log, &secondB, null);
    try collection.commit(io, log);
}
