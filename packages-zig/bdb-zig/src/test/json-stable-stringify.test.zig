const std = @import("std");
const bdb = @import("bdb-zig");
const serialization_zig = @import("serialization-zig");
const utils = @import("utils-zig");
const fixtures = @import("fixtures.zig");
const test_clock = @import("test-clock.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const json_stable_stringify = bdb.json_stable_stringify;
const bson = serialization_zig.bson;

test "stringify matches json-stable-stringify for the synthetic records" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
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
        const actual = try json_stable_stringify.stringifyDocument(allocator, fields);
        defer allocator.free(actual);
        std.testing.expectEqualStrings(item.object.get("stable").?.string, actual) catch |err| {
            std.debug.print("synthetic record: {s}\n", .{item.object.get("name").?.string});
            return err;
        };
    }
}

test "stringify matches json-stable-stringify for every record in the test databases" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const parsed = try fixtures.readJsonFixture(allocator, io, "hash-records.json");
    defer parsed.deinit();
    const fixture = parsed.value;
    var testUuidGenerator: utils.test_uuid_generator.TestUuidGenerator = .{};
    var currentDatabase: []const u8 = "";
    var records: std.StringHashMapUnmanaged(bdb.shard.IInternalRecord) = .empty;
    // The database the records came from, kept alive while its records and ids are in the map.
    var databaseHandle: ?*bdb.database.BsonDatabase = null;
    var storageHandle: ?*MemoryStorage = null;
    defer if (storageHandle) |storage| {
        storage.deinit(allocator);
        allocator.destroy(storage);
    };
    defer if (databaseHandle) |handle| handle.deinit();
    defer records.deinit(allocator);
    var checked: usize = 0;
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
            var storage = try allocator.create(MemoryStorage);
            storage.* = MemoryStorage.init(allocator);
            storageHandle = storage;
            const databaseDir = try std.fs.path.join(allocator, &.{ fixtures.TEST_DBS_DIR, databaseName, ".db", "bson" });
            defer allocator.free(databaseDir);
            try storage.loadDirectory(io, databaseDir, ".db/bson");
            const database = try bdb.database.BsonDatabase.init(allocator, storage.asStorage(), ".db/bson", testUuidGenerator.uuidGenerator(), test_clock.timestamp_provider.timestampProvider());
            databaseHandle = database;
            const collection = try database.collection("metadata");
            var iterator = collection.iterateRecords();
            while (try iterator.next(io, log)) |record| {
                try records.put(allocator, record._id, record);
            }
        }
        const record = records.get(item.object.get("id").?.string).?;
        const actual = try json_stable_stringify.stringifyDocument(allocator, record.fields);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(item.object.get("stable").?.string, actual);
        checked += 1;
    }
    try std.testing.expect(checked > 100);
}

test "stringify returns null for undefined" {
    try std.testing.expectEqual(@as(?[]const u8, null), try json_stable_stringify.stringify(std.testing.allocator, .undefined));
}

test "stringify sorts keys and leaves out undefined fields" {
    const allocator = std.testing.allocator;
    var document = try bson.BsonDocument.fromFields(allocator, &.{
        .{ .key = "b", .value = .{ .number = 1 } },
        .{ .key = "a", .value = .{ .string = "x\ny" } },
        .{ .key = "u", .value = .undefined },
    });
    defer document.deinitFields(allocator);
    const actual = try json_stable_stringify.stringifyDocument(allocator, document);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings("{\"a\":\"x\\ny\",\"b\":1}", actual);
}

test "stringify writes null for an array element JSON cannot hold, as JSON.stringify does" {
    const allocator = std.testing.allocator;
    const elements = try allocator.dupe(bson.BsonValue, &.{ .{ .number = 1 }, .undefined, .{ .string = "x" } });
    defer allocator.free(elements);
    var document = try bson.BsonDocument.fromFields(allocator, &.{
        .{ .key = "list", .value = .{ .array = elements } },
    });
    defer document.deinitFields(allocator);
    const actual = try json_stable_stringify.stringifyDocument(allocator, document);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings("{\"list\":[1,null,\"x\"]}", actual);
}
