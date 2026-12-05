//
// Tests for the early-out of syncDatabases.
//

const std = @import("std");
const utils = @import("utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const ThrowingStorage = sync_helpers.ThrowingStorage;
const syncDatabases = node_api.sync.syncDatabases;
const saveDatabaseState = api.database_state.saveDatabaseState;

test "returns synced:false without touching the databases when content hashes match" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var sourceRaw = MemoryStorage.init(allocator);
    defer sourceRaw.deinit(allocator);
    var targetRaw = MemoryStorage.init(allocator);
    defer targetRaw.deinit(allocator);
    const contentHash = [_]u8{7} ** 32;
    try saveDatabaseState(allocator, io, log, sourceRaw.asStorage(), .{ .contentHash = &contentHash });
    try saveDatabaseState(allocator, io, log, targetRaw.asStorage(), .{ .contentHash = &contentHash });

    // Stand-ins that throw if any of them is used: storages that throw on every call, and databases over them.
    var sourceAsset: ThrowingStorage = .{ .label = "sourceAsset" };
    var targetAsset: ThrowingStorage = .{ .label = "targetAsset" };
    var sourceBsonStorage: ThrowingStorage = .{ .label = "sourceBson" };
    var targetBsonStorage: ThrowingStorage = .{ .label = "targetBson" };
    var sourceBson = try sync_helpers.makeBsonDatabase(allocator, sourceBsonStorage.storage());
    defer sourceBson.deinit(allocator);
    var targetBson = try sync_helpers.makeBsonDatabase(allocator, targetBsonStorage.storage());
    defer targetBson.deinit(allocator);

    const result = try syncDatabases(
        allocator,
        io,
        log,
        sourceAsset.storage(),
        sourceRaw.asStorage(),
        sourceBson.database,
        targetAsset.storage(),
        targetRaw.asStorage(),
        targetBson.database,
        "session-1",
        null,
    );

    try std.testing.expectEqual(false, result.synced);
}

test "proceeds past the early-out when content hashes differ" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var sourceRaw = MemoryStorage.init(allocator);
    defer sourceRaw.deinit(allocator);
    var targetRaw = MemoryStorage.init(allocator);
    defer targetRaw.deinit(allocator);
    try saveDatabaseState(allocator, io, log, sourceRaw.asStorage(), .{ .contentHash = &([_]u8{1} ** 32) });
    try saveDatabaseState(allocator, io, log, targetRaw.asStorage(), .{ .contentHash = &([_]u8{2} ** 32) });

    var sourceAsset: ThrowingStorage = .{ .label = "sourceAsset" };
    var targetAsset: ThrowingStorage = .{ .label = "targetAsset" };
    var sourceBsonStorage: ThrowingStorage = .{ .label = "sourceBson" };
    var targetBsonStorage: ThrowingStorage = .{ .label = "targetBson" };
    var sourceBson = try sync_helpers.makeBsonDatabase(allocator, sourceBsonStorage.storage());
    defer sourceBson.deinit(allocator);
    var targetBson = try sync_helpers.makeBsonDatabase(allocator, targetBsonStorage.storage());
    defer targetBson.deinit(allocator);

    // The early-out is skipped, so the sync goes on and touches a storage that throws. Only a run
    // that got past the early-out can produce that error.
    try std.testing.expectError(error.Thrown, syncDatabases(
        allocator,
        io,
        log,
        sourceAsset.storage(),
        sourceRaw.asStorage(),
        sourceBson.database,
        targetAsset.storage(),
        targetRaw.asStorage(),
        targetBson.database,
        "session-1",
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "unexpected access to") != null);
}

test "proceeds past the early-out when a content hash is missing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var sourceRaw = MemoryStorage.init(allocator);
    defer sourceRaw.deinit(allocator);
    var targetRaw = MemoryStorage.init(allocator);
    defer targetRaw.deinit(allocator);
    try saveDatabaseState(allocator, io, log, sourceRaw.asStorage(), .{ .contentHash = &([_]u8{1} ** 32) });
    // The target has no state file, so there is no content hash to compare.

    var sourceAsset: ThrowingStorage = .{ .label = "sourceAsset" };
    var targetAsset: ThrowingStorage = .{ .label = "targetAsset" };
    var sourceBsonStorage: ThrowingStorage = .{ .label = "sourceBson" };
    var targetBsonStorage: ThrowingStorage = .{ .label = "targetBson" };
    var sourceBson = try sync_helpers.makeBsonDatabase(allocator, sourceBsonStorage.storage());
    defer sourceBson.deinit(allocator);
    var targetBson = try sync_helpers.makeBsonDatabase(allocator, targetBsonStorage.storage());
    defer targetBson.deinit(allocator);

    // The early-out is skipped, so the sync goes on and touches a storage that throws. Only a run
    // that got past the early-out can produce that error.
    try std.testing.expectError(error.Thrown, syncDatabases(
        allocator,
        io,
        log,
        sourceAsset.storage(),
        sourceRaw.asStorage(),
        sourceBson.database,
        targetAsset.storage(),
        targetRaw.asStorage(),
        targetBson.database,
        "session-1",
        null,
    ));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "unexpected access to") != null);
}
