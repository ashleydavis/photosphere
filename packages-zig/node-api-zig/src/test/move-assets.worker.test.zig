const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const database_fixture = @import("database-fixture.zig");
const sequence_uuid_generator = @import("sequence-uuid-generator.zig");
const test_environment = @import("test-environment.zig");
const test_task_context = @import("test-task-context.zig");
const moveAssetsHandler = node_api.move_assets_worker.moveAssetsHandler;
const IMoveAssetsResult = node_api.move_assets_worker.IMoveAssetsResult;
const media_file_database = node_api.media_file_database;
const DatabaseFixture = database_fixture.DatabaseFixture;
const SequenceUuidGenerator = sequence_uuid_generator.SequenceUuidGenerator;
const TestTaskContext = test_task_context.TestTaskContext;
const errors = utils.errors;

// Record ids must be uuids.
const ASSET_ONE = "11111111-1111-4111-8111-111111111111";
const ASSET_TWO = "22222222-2222-4222-8222-222222222222";
const NEW_ASSET_ID = "33333333-3333-4333-8333-333333333333";
const NEW_ONE = "44444444-4444-4444-8444-444444444444";
const NEW_TWO = "55555555-5555-4555-8555-555555555555";
const BsonDocument = serialization_zig.bson.BsonDocument;

//
// These tests build two real databases in directories of their own, put the assets
// the test describes in the source, and check what ended up in each.
//

//
// A log that counts the messages loadSortIndexes writes.
//
const LoadCountingLog = struct {
    // How many "Loaded existing media file database" messages were logged.
    loadedCount: usize = 0,

    //
    // Gets the ILog interface for this log.
    //
    fn ilog(self: *LoadCountingLog) utils.log.ILog {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The ILog functions of this log.
    //
    const vtable: utils.log.ILog.VTable = .{
        .info = ignoreMessage,
        .verbose = countVerbose,
        .err = ignoreMessage,
        .exception = ignoreException,
        .warn = ignoreMessage,
        .debug = ignoreMessage,
        .tool = ignoreTool,
        .event = ignoreMessage,
        .verboseEnabled = verboseEnabled,
        .getLogDetails = logDetails,
        .logFilePath = logFilePath,
    };

    //
    // Counts a verbose message when loadSortIndexes wrote it.
    //
    fn countVerbose(ptr: *anyopaque, message: []const u8) void {
        const self: *LoadCountingLog = @ptrCast(@alignCast(ptr));
        if (std.mem.startsWith(u8, message, "Loaded existing media file database from: ")) {
            self.loadedCount += 1;
        }
    }

    //
    // Drops a message.
    //
    fn ignoreMessage(ptr: *anyopaque, message: []const u8) void {
        _ = ptr;
        _ = message;
    }

    //
    // Drops an exception.
    //
    fn ignoreException(_: *anyopaque, _: []const u8, _: anyerror) void {}

    //
    // Drops tool output.
    //
    fn ignoreTool(ptr: *anyopaque, toolName: []const u8, data: utils.log.IToolOutput) void {
        _ = ptr;
        _ = toolName;
        _ = data;
    }

    //
    // Verbose logging is off.
    //
    fn verboseEnabled(ptr: *anyopaque) bool {
        _ = ptr;
        return false;
    }

    //
    // Returns the placeholder log details.
    //
    fn logDetails(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!utils.log.ILogDetails {
        _ = ptr;
        _ = allocator;
        _ = io;
        return utils.log.noLogDetails;
    }

    //
    // This log writes no file.
    //
    fn logFilePath(ptr: *anyopaque) ?[]const u8 {
        _ = ptr;
        return null;
    }
};

//
// The source and destination databases and the context the handler runs with.
//
const World = struct {
    // The source database.
    source: DatabaseFixture,

    // The destination database.
    dest: DatabaseFixture,

    // Hands the new asset ids to the handler.
    newIds: SequenceUuidGenerator,

    // The task context.
    testContext: TestTaskContext,

    //
    // Creates the databases. The handler is given the new ids in order.
    //
    fn init(world: *World, allocator: std.mem.Allocator, io: std.Io, log: ILog, newIds: []const []const u8) !void {
        try world.source.init(allocator, io, log, "move-assets-source");
        try world.dest.init(allocator, io, log, "move-assets-dest");
        world.newIds = .{
            .ids = newIds,
        };
        try world.testContext.init(allocator, world.newIds.uuidGenerator());
    }

    //
    // Deletes the directories.
    //
    fn deinit(world: *World, allocator: std.mem.Allocator, io: std.Io, log: ILog) void {
        world.source.deinit(io, log);
        world.dest.deinit(io, log);
        world.newIds.deinit(allocator);
        world.testContext.deinit();
    }

    //
    // Puts an asset's metadata record in the source database.
    //
    fn addSourceMetadata(world: *World, allocator: std.mem.Allocator, io: std.Io, log: ILog, assetId: []const u8) !void {
        var record: BsonDocument = .empty;
        defer record.deinitFields(allocator);
        try record.put(allocator, "_id", .{ .string = assetId });
        try record.put(allocator, "hash", .{ .string = "abc123" });
        try record.put(allocator, "photoDate", .{ .string = "2024-01-01" });
        try world.source.database.metadataCollection.insertOne(io, log, &record, null);
        try world.source.database.bsonDatabase.commit(io, log);
    }

    //
    // Puts an asset file in the source database, recorded in its merkle tree.
    //
    fn addSourceFile(world: *World, allocator: std.mem.Allocator, io: std.Io, log: ILog, assetType: []const u8, assetId: []const u8, content: []const u8) !void {
        try media_file_database.writeAsset(allocator, io, log, world.source.database.assetStorage, world.source.rawStorage, "test-session", assetId, assetType, null, content);
    }

    //
    // Runs the handler for the asset ids.
    //
    fn run(world: *World, allocator: std.mem.Allocator, io: std.Io, log: ILog, assetIds: []const []const u8) !std.json.Parsed(IMoveAssetsResult) {
        var items: std.json.Array = .init(allocator);
        for (assetIds) |assetId| {
            try items.append(.{ .string = assetId });
        }
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "sourceDatabasePath", .{ .string = world.source.dir });
        try object.put(allocator, "destDatabasePath", .{ .string = world.dest.dir });
        try object.put(allocator, "assetIds", .{ .array = items });
        var data: std.json.Value = .{ .object = object };
        defer test_environment.freeBuiltContainers(allocator, &data);
        const resultJson = try moveAssetsHandler(world.testContext.services(log), test_timers.timers(), io, allocator, world.testContext.context(), data) orelse return error.MissingResult;
        defer allocator.free(resultJson);
        const output = try test_environment.parseResult(allocator, resultJson);
        defer output.deinit();
        return std.json.parseFromValue(IMoveAssetsResult, allocator, output.value, .{});
    }

    //
    // Opens a database afresh from its storage, so that what the handler committed is read back from disk.
    //
    fn reopen(fixture: *DatabaseFixture, allocator: std.mem.Allocator, uuidGenerator: utils.uuid_generator.IUuidGenerator) !media_file_database.IMediaFileDatabase {
        var timestampProvider: utils.timestamp_provider.TimestampProvider = .{};
        return media_file_database.createMediaFileDatabase(allocator, fixture.database.assetStorage, uuidGenerator, timestampProvider.timestampProvider());
    }
};

test "opens source storage with sourceDatabasePath" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    // The record that was in the source database is no longer there, so the handler read and emptied that one.
    var sourceDb = try World.reopen(&world.source, allocator, world.source.uuidGenerator.uuidGenerator());
    defer sourceDb.deinit();
    try std.testing.expect(try sourceDb.metadataCollection.getOne(io, log, ASSET_ONE) == null);
}

test "opens dest storage with destDatabasePath" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    var destDb = try World.reopen(&world.dest, allocator, world.dest.uuidGenerator.uuidGenerator());
    defer destDb.deinit();
    var found = try destDb.metadataCollection.getOne(io, log, NEW_ASSET_ID);
    defer if (found) |*record| {
        record.deinitFields(allocator);
    };
    try std.testing.expect(found != null);
}

test "calls loadSortIndexes for both source and dest" {
    var countingLog: LoadCountingLog = .{};
    const log = countingLog.ilog();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    try std.testing.expectEqual(@as(usize, 2), countingLog.loadedCount);
}

test "throws when asset is not found in source" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);

    try std.testing.expectError(error.Thrown, world.run(allocator, io, log, &.{ASSET_ONE}));
    const expectedMessage = try std.fmt.allocPrint(allocator, "Asset \"" ++ ASSET_ONE ++ "\" not found in source database \"{s}\".", .{world.source.dir});
    defer allocator.free(expectedMessage);
    try std.testing.expectEqualStrings(
        expectedMessage,
        errors.lastErrorMessage(),
    );
}

test "skips writing binary file when it does not exist in source" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    const destStorage = world.dest.database.assetStorage;
    try std.testing.expect(!try destStorage.fileExists(allocator, io, "thumb/" ++ NEW_ASSET_ID));
    try std.testing.expect(!try destStorage.fileExists(allocator, io, "display/" ++ NEW_ASSET_ID));
    try std.testing.expect(!try destStorage.fileExists(allocator, io, "asset/" ++ NEW_ASSET_ID));
}

test "copies existing binary files to destination via writeAssetStreamVerified" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);
    try world.addSourceFile(allocator, io, log, "thumb", ASSET_ONE, "the thumbnail bytes");

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    const destStorage = world.dest.database.assetStorage;
    const copied = (try destStorage.read(allocator, io, log, "thumb/" ++ NEW_ASSET_ID)).?;
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("the thumbnail bytes", copied);
    try std.testing.expect(!try destStorage.fileExists(allocator, io, "asset/" ++ NEW_ASSET_ID));
}

test "copies the thumbnail, the display copy and the original" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);
    try world.addSourceFile(allocator, io, log, "thumb", ASSET_ONE, "thumb bytes");
    try world.addSourceFile(allocator, io, log, "display", ASSET_ONE, "display bytes");
    try world.addSourceFile(allocator, io, log, "asset", ASSET_ONE, "original bytes");

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    const destStorage = world.dest.database.assetStorage;
    const thumbBytes = (try destStorage.read(allocator, io, log, "thumb/" ++ NEW_ASSET_ID)).?;
    defer allocator.free(thumbBytes);
    const displayBytes = (try destStorage.read(allocator, io, log, "display/" ++ NEW_ASSET_ID)).?;
    defer allocator.free(displayBytes);
    const originalBytes = (try destStorage.read(allocator, io, log, "asset/" ++ NEW_ASSET_ID)).?;
    defer allocator.free(originalBytes);
    try std.testing.expectEqualStrings("thumb bytes", thumbBytes);
    try std.testing.expectEqualStrings("display bytes", displayBytes);
    try std.testing.expectEqualStrings("original bytes", originalBytes);
}

test "writes metadata to destination with new asset ID" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    var destDb = try World.reopen(&world.dest, allocator, world.dest.uuidGenerator.uuidGenerator());
    defer destDb.deinit();
    var record = (try destDb.metadataCollection.getOne(io, log, NEW_ASSET_ID)).?;
    defer record.deinitFields(allocator);
    try std.testing.expectEqualStrings(NEW_ASSET_ID, record.get("_id").?.string);
    try std.testing.expectEqualStrings("abc123", record.get("hash").?.string);
    try std.testing.expectEqualStrings("2024-01-01", record.get("photoDate").?.string);
    try std.testing.expect(try destDb.metadataCollection.getOne(io, log, ASSET_ONE) == null);
}

test "commits the dest bsonDatabase after writing metadata" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    // A database opened afresh reads only what was committed to disk.
    var destDb = try World.reopen(&world.dest, allocator, world.dest.uuidGenerator.uuidGenerator());
    defer destDb.deinit();
    var found = try destDb.metadataCollection.getOne(io, log, NEW_ASSET_ID);
    defer if (found) |*record| {
        record.deinitFields(allocator);
    };
    try std.testing.expect(found != null);
}

test "hard-deletes the original asset from source after copying" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);
    try world.addSourceFile(allocator, io, log, "thumb", ASSET_ONE, "the thumbnail bytes");

    const result_parsed = try world.run(allocator, io, log, &.{ASSET_ONE});
    result_parsed.deinit();

    const sourceStorage = world.source.database.assetStorage;
    try std.testing.expect(!try sourceStorage.fileExists(allocator, io, "thumb/" ++ ASSET_ONE));
    var sourceDb = try World.reopen(&world.source, allocator, world.source.uuidGenerator.uuidGenerator());
    defer sourceDb.deinit();
    try std.testing.expect(try sourceDb.metadataCollection.getOne(io, log, ASSET_ONE) == null);
    // The id is recorded as deleted, because the handler removes the asset with recordDeleted set.
    var sourceTree = (try node_api.tree.loadMerkleTree(allocator, io, log, sourceStorage)).?;
    defer sourceTree.deinit(allocator);
    const deletedAssetIds = sourceTree.databaseMetadata.?.get("deletedAssetIds").?.array;
    try std.testing.expectEqual(@as(usize, 1), deletedAssetIds.len);
    try std.testing.expectEqualStrings(ASSET_ONE, deletedAssetIds[0].string);
}

test "returns movedCount equal to the number of asset IDs" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{ NEW_ONE, NEW_TWO });
    defer world.deinit(allocator, io, log);
    try world.addSourceMetadata(allocator, io, log, ASSET_ONE);
    try world.addSourceMetadata(allocator, io, log, ASSET_TWO);

    const result_parsed = try world.run(allocator, io, log, &.{ ASSET_ONE, ASSET_TWO });
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(u64, 2), result.movedCount);
    var destDb = try World.reopen(&world.dest, allocator, world.dest.uuidGenerator.uuidGenerator());
    defer destDb.deinit();
    var foundOne = try destDb.metadataCollection.getOne(io, log, NEW_ONE);
    defer if (foundOne) |*record| {
        record.deinitFields(allocator);
    };
    try std.testing.expect(foundOne != null);
    var foundTwo = try destDb.metadataCollection.getOne(io, log, NEW_TWO);
    defer if (foundTwo) |*record| {
        record.deinitFields(allocator);
    };
    try std.testing.expect(foundTwo != null);
}

test "throws a descriptive error when the task data is not valid" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var world: World = undefined;
    try world.init(allocator, io, log, &.{NEW_ASSET_ID});
    defer world.deinit(allocator, io, log);
    var object: std.json.ObjectMap = .empty;
    defer object.deinit(allocator);
    try object.put(allocator, "sourceDatabasePath", .{ .integer = 5 });

    try std.testing.expectError(error.Thrown, moveAssetsHandler(world.testContext.services(log), test_timers.timers(), io, allocator, world.testContext.context(), .{ .object = object }));
    try std.testing.expectEqualStrings("The move-assets task data is not valid: sourceDatabasePath and destDatabasePath must be strings, and assetIds must be a list of strings", errors.lastErrorMessage());
}
