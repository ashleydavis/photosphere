const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const api_zig = @import("api-zig");
const utils = @import("utils-zig");
const bdb = @import("bdb-zig");
const serialization_zig = @import("serialization-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDatabase = bdb.database.BsonDatabase;
const asset_query = api_zig.asset_query;
const listAssetPage = asset_query.listAssetPage;
const searchAssets = asset_query.searchAssets;
const getAsset = asset_query.getAsset;
const streamAssetToFile = asset_query.streamAssetToFile;
const IAsset = asset_query.IAsset;
const io = std.testing.io;

//
// UUID v4 record IDs used across the tests. The bdb collection layer rejects non-16-byte IDs.
//
const ID_A = "11111111-1111-4111-a111-111111111111";

//
// The second record ID of the tests.
//
const ID_B = "22222222-2222-4222-a222-222222222222";

//
// The third record ID of the tests.
//
const ID_C = "33333333-3333-4333-a333-333333333333";

//
// Generates the IDs the database needs (none of the tests insert a record without one).
//
var uuid_generator: utils.random_uuid_generator.RandomUuidGenerator = .{};

//
// Provides the timestamps of the inserted records.
//
var timestamp_provider: utils.timestamp_provider.TimestampProvider = .{};

//
// A field of a test asset that overrides the default.
//
const IAssetOverride = struct {
    // The name of the field.
    name: []const u8,

    // Its value.
    value: BsonValue,
};

//
// Builds a minimal IAsset for tests; overrides win.
//
fn makeAsset(allocator: std.mem.Allocator, overrides: []const IAssetOverride) !IAsset {
    var now: std.Io.Writer.Allocating = .init(allocator);
    defer now.deinit();
    try serialization_zig.js_date.writeIsoString(&now.writer, timestamp_provider.timestampProvider().now(io));
    const fileDate = try allocator.dupe(u8, now.written());
    errdefer allocator.free(fileDate);
    const uploadDate = try allocator.dupe(u8, now.written());
    errdefer allocator.free(uploadDate);
    const color = try allocator.alloc(BsonValue, 3);
    for (color) |*component| {
        component.* = .{ .number = 0 };
    }
    var asset: BsonDocument = .empty;
    try asset.put(allocator, "_id", .{ .string = "asset-1" });
    try asset.put(allocator, "origFileName", .{ .string = "x.jpg" });
    try asset.put(allocator, "contentType", .{ .string = "image/jpeg" });
    try asset.put(allocator, "width", .{ .number = 1 });
    try asset.put(allocator, "height", .{ .number = 1 });
    try asset.put(allocator, "hash", .{ .string = "ab" });
    try asset.put(allocator, "fileDate", .{ .string = fileDate });
    try asset.put(allocator, "uploadDate", .{ .string = uploadDate });
    try asset.put(allocator, "micro", .{ .string = "" });
    try asset.put(allocator, "color", .{ .array = color });
    for (overrides) |override| {
        try asset.put(allocator, override.name, override.value);
    }
    return asset;
}

//
// Builds a fresh BsonDatabase backed by an in-memory MockStorage and inserts the supplied
// assets. Ensures the photoDate sort index so listAssetPage works.
//
fn buildDatabase(log: ILog, allocator: std.mem.Allocator, storage: *MemoryStorage, assets: []const IAsset) !*BsonDatabase {
    const database = try BsonDatabase.init(allocator, storage.asStorage(), "", uuid_generator.uuidGenerator(), timestamp_provider.timestampProvider());
    const collection = try database.collection("metadata");
    try (try collection.sortIndex("photoDate", .desc)).ensure(io, log, collection, .date);
    for (assets) |asset| {
        var record = asset;
        try collection.insertOne(io, log, &record, null);
    }
    return database;
}

//
// Frees the arrays and field list of a test asset. Its string values are literals, except the two date strings makeAsset
// allocates, so only its arrays, its fields list and those two strings were allocated.
//
fn freeAsset(allocator: std.mem.Allocator, asset: IAsset) void {
    for (asset.fields.items) |field| {
        switch (field.value) {
            .array => |elements| {
                allocator.free(elements);
            },
            .string => |text| {
                if (std.mem.eql(u8, field.key, "fileDate") or std.mem.eql(u8, field.key, "uploadDate")) {
                    allocator.free(text);
                }
            },
            else => {},
        }
    }
    var mutable = asset;
    mutable.fields.deinit(allocator);
}

//
// Frees a list of assets a query returned: each asset's field list and the list itself.
//
fn freeReturnedAssets(allocator: std.mem.Allocator, assets: []const IAsset) void {
    for (assets) |asset| {
        var mutable = asset;
        mutable.deinitFields(allocator);
    }
    allocator.free(assets);
}

//
// The IDs of assets, in order.
//
fn assetIds(allocator: std.mem.Allocator, assets: []const IAsset) ![]const []const u8 {
    const ids = try allocator.alloc([]const u8, assets.len);
    for (assets, 0..) |asset, assetIndex| {
        ids[assetIndex] = asset.get("_id").?.string;
    }
    return ids;
}

//
// The IDs of assets, sorted.
//
fn sortedAssetIds(allocator: std.mem.Allocator, assets: []const IAsset) ![]const []const u8 {
    const unsortedIds = try assetIds(allocator, assets);
    defer allocator.free(unsortedIds);
    const ids = try allocator.dupe([]const u8, unsortedIds);
    std.mem.sort([]const u8, ids, {}, lessThanString);
    return ids;
}

//
// Orders strings by their bytes, which is the order of UTF-16 code units for these ASCII IDs.
//
fn lessThanString(context: void, left: []const u8, right: []const u8) bool {
    _ = context;
    return std.mem.lessThan(u8, left, right);
}

//
// Expects a list of IDs.
//
fn expectIds(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedId, actualId| {
        try std.testing.expectEqualStrings(expectedId, actualId);
    }
}

test "listAssetPage returns assets sorted by photoDate descending" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .{ .string = "a.jpg" } }, .{ .name = "photoDate", .value = .{ .string = "2023-01-01T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "origFileName", .value = .{ .string = "b.jpg" } }, .{ .name = "photoDate", .value = .{ .string = "2024-06-15T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "origFileName", .value = .{ .string = "c.jpg" } }, .{ .name = "photoDate", .value = .{ .string = "2022-12-31T00:00:00.000Z" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const page = try listAssetPage(io, log, database, 10, null);
    defer {
        for (page.assets) |asset| {
            var mutableAsset = asset;
            mutableAsset.deinitFields(database.allocator);
        }
        database.allocator.free(page.assets);
    }

    const ids = try assetIds(allocator, page.assets);
    defer allocator.free(ids);
    try expectIds(&.{ ID_B, ID_A, ID_C }, ids);
}

test "listAssetPage limits the page size" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "photoDate", .value = .{ .string = "2023-01-01T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "photoDate", .value = .{ .string = "2024-06-15T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "photoDate", .value = .{ .string = "2022-12-31T00:00:00.000Z" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const page = try listAssetPage(io, log, database, 2, null);
    defer {
        for (page.assets) |asset| {
            var mutableAsset = asset;
            mutableAsset.deinitFields(database.allocator);
        }
        database.allocator.free(page.assets);
    }

    try std.testing.expectEqual(@as(usize, 2), page.assets.len);
}

test "searchAssets filters by case-insensitive substring on origFileName" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .{ .string = "Beach.jpg" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "origFileName", .value = .{ .string = "mountain.png" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "origFileName", .value = .{ .string = "BEACH_party.mp4" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, "beach", null, null, null, 10);
    defer freeReturnedAssets(allocator, matches);

    const sortedIds = try sortedAssetIds(allocator, matches);
    defer allocator.free(sortedIds);
    try expectIds(&.{ ID_A, ID_C }, sortedIds);
}

test "searchAssets filters by content type prefix" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "contentType", .value = .{ .string = "image/jpeg" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "contentType", .value = .{ .string = "video/mp4" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "contentType", .value = .{ .string = "image/png" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, "", "image/", null, null, 10);
    defer freeReturnedAssets(allocator, matches);

    const sortedIds = try sortedAssetIds(allocator, matches);
    defer allocator.free(sortedIds);
    try expectIds(&.{ ID_A, ID_C }, sortedIds);
}

test "searchAssets filters by date range" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "photoDate", .value = .{ .string = "2020-01-01T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "photoDate", .value = .{ .string = "2024-01-01T00:00:00.000Z" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "photoDate", .value = .{ .string = "2022-06-01T00:00:00.000Z" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, "", null, "2021-01-01", "2023-12-31", 10);
    defer freeReturnedAssets(allocator, matches);

    const ids = try assetIds(allocator, matches);
    defer allocator.free(ids);
    try expectIds(&.{ID_C}, ids);
}

test "searchAssets stops at the requested limit" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .{ .string = "one.jpg" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "origFileName", .value = .{ .string = "two.jpg" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "origFileName", .value = .{ .string = "three.jpg" } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, ".jpg", null, null, null, 2);
    defer freeReturnedAssets(allocator, matches);

    try std.testing.expectEqual(@as(usize, 2), matches.len);
}

test "getAsset returns the asset when present" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .{ .string = "found.jpg" } } })};
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    var asset = try getAsset(io, log, database, ID_A);
    defer if (asset) |*found| {
        found.deinitFields(allocator);
    };

    try std.testing.expectEqualStrings("found.jpg", asset.?.get("origFileName").?.string);
}

test "getAsset returns undefined when missing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const database = try buildDatabase(log, allocator, &storage, &.{});
    defer database.deinit();

    const asset = try getAsset(io, log, database, ID_B);

    try std.testing.expect(asset == null);
}

test "streamAssetToFile streams bytes from storage to disk, creating parent directories" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const payload = "hello world";
    try storage.asStorage().write(allocator, io, "asset/original-asset-id", "application/octet-stream", payload);

    const outputPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "out", "nested", "original.bin" });
    defer allocator.free(outputPath);
    const bytes = try streamAssetToFile(allocator, io, log, storage.asStorage(), "original-asset-id", outputPath, "original");

    try std.testing.expectEqual(@as(u64, payload.len), bytes);
    const written = try std.Io.Dir.cwd().readFileAlloc(io, outputPath, allocator, .unlimited);
    defer allocator.free(written);
    try std.testing.expectEqualStrings(payload, written);
}

test "streamAssetToFile maps type 'display' to the display/ storage prefix" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const payload = "display-bytes";
    try storage.asStorage().write(allocator, io, "display/display-asset-id", "image/jpeg", payload);

    const outputPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "display.bin" });
    defer allocator.free(outputPath);
    const bytes = try streamAssetToFile(allocator, io, log, storage.asStorage(), "display-asset-id", outputPath, "display");

    try std.testing.expectEqual(@as(u64, payload.len), bytes);
}

//
// mapAssetTypeToStorageKey has a `default` arm, so "original" and every type it does not name both read the original
// asset/ prefix. Only an asset stored under that prefix is found.
//
test "streamAssetToFile maps 'original' and an unrecognised type to the asset/ storage prefix" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const originalBytes = "original-bytes";
    const displayBytes = "display-bytes";
    try storage.asStorage().write(allocator, io, "asset/shared-asset-id", "application/octet-stream", originalBytes);
    try storage.asStorage().write(allocator, io, "display/shared-asset-id", "image/jpeg", displayBytes);

    const unknownPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "unknown.bin" });
    defer allocator.free(unknownPath);
    const unknownBytes = try streamAssetToFile(allocator, io, log, storage.asStorage(), "shared-asset-id", unknownPath, "not-a-type");
    try std.testing.expectEqual(@as(u64, originalBytes.len), unknownBytes);
    const unknownWritten = try std.Io.Dir.cwd().readFileAlloc(io, unknownPath, allocator, .unlimited);
    defer allocator.free(unknownWritten);
    try std.testing.expectEqualStrings(originalBytes, unknownWritten);

    // The type name is matched exactly, so a different case of "display" reads the asset/ prefix too.
    const upperCasePath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "upper-case.bin" });
    defer allocator.free(upperCasePath);
    const upperCaseBytes = try streamAssetToFile(allocator, io, log, storage.asStorage(), "shared-asset-id", upperCasePath, "DISPLAY");
    try std.testing.expectEqual(@as(u64, originalBytes.len), upperCaseBytes);

    // And the exact name does read the display/ prefix, so the two above are not reading the only copy there is.
    const displayPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "display.bin" });
    defer allocator.free(displayPath);
    const displayBytesWritten = try streamAssetToFile(allocator, io, log, storage.asStorage(), "shared-asset-id", displayPath, "display");
    try std.testing.expectEqual(@as(u64, displayBytes.len), displayBytesWritten);
}

//
// The output file is created before the read stream is opened, so exporting an asset that is not there fails and
// leaves an empty output file behind.
//
test "streamAssetToFile fails for a missing asset after creating the output file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    const databasePath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "db" });
    defer allocator.free(databasePath);
    var fileStorage = @import("storage-zig").file_storage.FileStorage.init("fs:");
    var assetStorage = try @import("storage-zig").storage_prefix_wrapper.StoragePrefixWrapper.init(allocator, fileStorage.storage(), databasePath);
    defer allocator.free(assetStorage.location);

    const outputPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "out", "missing.bin" });
    defer allocator.free(outputPath);
    try std.testing.expectError(error.Thrown, streamAssetToFile(allocator, io, log, assetStorage.storage(), "missing-asset-id", outputPath, "original"));

    const written = try std.Io.Dir.cwd().readFileAlloc(io, outputPath, allocator, .unlimited);
    defer allocator.free(written);
    try std.testing.expectEqual(@as(usize, 0), written.len);
}

test "searchAssets leaves out assets whose photoDate is missing, empty, not a date or not text, and reads a Date" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const ID_D = "44444444-4444-4444-a444-444444444444";
    const ID_E = "55555555-5555-4555-a555-555555555555";

    // 2022-06-01T00:00:00.500Z as a Date: Date.parse of its string form drops the milliseconds.
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{.{ .name = "_id", .value = .{ .string = ID_A } }}),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "photoDate", .value = .{ .string = "" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "photoDate", .value = .{ .date = 1654041600500 } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_D } }, .{ .name = "photoDate", .value = .{ .string = "not a date" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_E } }, .{ .name = "photoDate", .value = .{ .number = 1654041600000 } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, "", null, "2021-01-01", "2023-12-31", 10);
    defer freeReturnedAssets(allocator, matches);
    const ids = try assetIds(allocator, matches);
    defer allocator.free(ids);
    try expectIds(&.{ID_C}, ids);

    // The bound is inclusive of the Date once its milliseconds are dropped.
    const dateMatches = try searchAssets(allocator, io, log, database, "", null, "2022-06-01T00:00:00.000Z", "2022-06-01T00:00:00.000Z", 10);
    defer freeReturnedAssets(allocator, dateMatches);
    const dateIds = try assetIds(allocator, dateMatches);
    defer allocator.free(dateIds);
    try expectIds(&.{ID_C}, dateIds);
}

test "searchAssets reads a text field that is null, false or zero as empty" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .null }, .{ .name = "location", .value = .{ .string = "Beach" } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_B } }, .{ .name = "origFileName", .value = .{ .boolean = false } }, .{ .name = "location", .value = .{ .number = 0 } } }),
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_C } }, .{ .name = "origFileName", .value = .{ .int32 = 0 } }, .{ .name = "location", .value = .{ .int64 = 0 } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    const matches = try searchAssets(allocator, io, log, database, "beach", null, null, null, 10);
    defer freeReturnedAssets(allocator, matches);
    const ids = try assetIds(allocator, matches);
    defer allocator.free(ids);
    try expectIds(&.{ID_A}, ids);
}

test "searchAssets throws a TypeError for a text field that holds a number" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "origFileName", .value = .{ .number = 5 } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    try std.testing.expectError(error.Thrown, searchAssets(allocator, io, log, database, "beach", null, null, null, 10));
    try std.testing.expectEqualStrings("TypeError", utils.errors.lastErrorName());
    try std.testing.expectEqualStrings("(asset.origFileName || \"\").toLowerCase is not a function. (In '(asset.origFileName || \"\").toLowerCase()', '(asset.origFileName || \"\").toLowerCase' is undefined)", utils.errors.lastErrorMessage());
}

test "searchAssets throws a TypeError for a content type that holds a Date" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var assets = [_]IAsset{
        try makeAsset(allocator, &.{ .{ .name = "_id", .value = .{ .string = ID_A } }, .{ .name = "contentType", .value = .{ .date = 1654041600000 } } }),
    };
    defer {
        for (&assets) |*asset| {
            freeAsset(allocator, asset.*);
        }
    }
    const database = try buildDatabase(log, allocator, &storage, &assets);
    defer database.deinit();

    try std.testing.expectError(error.Thrown, searchAssets(allocator, io, log, database, "", "image/", null, null, 10));
    try std.testing.expectEqualStrings("(asset.contentType || \"\").toLowerCase is not a function. (In '(asset.contentType || \"\").toLowerCase()', '(asset.contentType || \"\").toLowerCase' is undefined)", utils.errors.lastErrorMessage());
}

test "streamAssetToFile maps type 'thumb' to the thumb/ storage prefix" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    const payload = "thumb-bytes";
    try storage.asStorage().write(allocator, io, "thumb/thumb-asset-id", "image/jpeg", payload);

    const outputPath = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path, "thumb.bin" });
    defer allocator.free(outputPath);
    const bytes = try streamAssetToFile(allocator, io, log, storage.asStorage(), "thumb-asset-id", outputPath, "thumb");

    try std.testing.expectEqual(@as(u64, payload.len), bytes);
    const written = try std.Io.Dir.cwd().readFileAlloc(io, outputPath, allocator, .unlimited);
    defer allocator.free(written);
    try std.testing.expectEqualStrings(payload, written);
}
