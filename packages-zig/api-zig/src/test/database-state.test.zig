const std = @import("std");
const api_zig = @import("api-zig");
const utils = @import("utils-zig");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const storage_zig = @import("storage-zig");
const database_state = api_zig.database_state;
const IDatabaseState = database_state.IDatabaseState;
const loadDatabaseState = database_state.loadDatabaseState;
const saveDatabaseState = database_state.saveDatabaseState;
const mergeDatabaseState = database_state.mergeDatabaseState;
const updateDatabaseStateLocked = database_state.updateDatabaseStateLocked;

const io = std.testing.io;

//
// Path of the database state file.
//
const STATE_PATH = ".db/state.dat";

//
// Path of the database write lock file.
//
const LOCK_PATH = ".db/write.lock";

//
// Asserts that two optional strings are equal (both absent or both the same text).
//
fn expectOptionalString(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |expectedText| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualStrings(expectedText, actual.?);
    }
    else {
        try std.testing.expect(actual == null);
    }
}

//
// Asserts that two states hold the same fields.
//
fn expectState(expected: IDatabaseState, actual: IDatabaseState) !void {
    try expectOptionalString(expected.contentHash, actual.contentHash);
    try expectOptionalString(expected.lastModifiedAt, actual.lastModifiedAt);
    try expectOptionalString(expected.lastSyncedAt, actual.lastSyncedAt);
    try expectOptionalString(expected.lastReplicatedAt, actual.lastReplicatedAt);
}

test "round-trips all fields" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var contentHash: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&contentHash, "0123456789abcdef0123456789abcdef");
    const state: IDatabaseState = .{
        .contentHash = &contentHash,
        .lastModifiedAt = "2026-01-02T03:04:05.000Z",
        .lastSyncedAt = "2026-01-02T03:04:06.000Z",
        .lastReplicatedAt = "2026-01-02T03:04:07.000Z",
    };

    try saveDatabaseState(allocator, io, log, storage.asStorage(), state);
    var loaded = try loadDatabaseState(allocator, io, log, storage.asStorage());
    defer if (loaded) |*loadedState| {
        database_state.deinitDatabaseState(allocator, loadedState);
    };

    try std.testing.expect(loaded != null);
    try expectState(state, loaded.?);
    try std.testing.expectEqualSlices(u8, state.contentHash.?, loaded.?.contentHash.?);
}

test "a field survives a merge that does not mention it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try saveDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastReplicatedAt = "2026-01-02T03:04:07.000Z",
    });
    try mergeDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastSyncedAt = "2026-01-02T03:04:06.000Z",
    });
    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);

    try expectOptionalString("2026-01-02T03:04:07.000Z", loaded.lastReplicatedAt);
    try expectOptionalString("2026-01-02T03:04:06.000Z", loaded.lastSyncedAt);
}

test "omits absent fields on load" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try saveDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastSyncedAt = "2026-01-02T03:04:06.000Z",
    });
    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);

    try expectState(.{
        .lastSyncedAt = "2026-01-02T03:04:06.000Z",
    }, loaded);
    try std.testing.expect(loaded.contentHash == null);
    try std.testing.expect(loaded.lastModifiedAt == null);
}

test "returns undefined when the file is missing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try std.testing.expect((try loadDatabaseState(allocator, io, log, storage.asStorage())) == null);
}

test "returns undefined for a zero-byte file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try storage.asStorage().write(allocator, io, STATE_PATH, null, "");
    try std.testing.expect((try loadDatabaseState(allocator, io, log, storage.asStorage())) == null);
}

test "returns undefined for a garbage file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try storage.asStorage().write(allocator, io, STATE_PATH, null, &([_]u8{0xff} ** 20));
    try std.testing.expect((try loadDatabaseState(allocator, io, log, storage.asStorage())) == null);
}

test "returns undefined when the checksum does not match" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try saveDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastModifiedAt = "2026-01-02T03:04:05.000Z",
    });

    // Flip the last checksum byte so the stored checksum no longer matches the payload.
    const good = (try storage.asStorage().read(allocator, io, log, STATE_PATH)).?;
    defer allocator.free(good);
    const corrupt = try allocator.dupe(u8, good);
    defer allocator.free(corrupt);
    corrupt[corrupt.len - 1] = corrupt[corrupt.len - 1] ^ 0xff;
    try storage.asStorage().write(allocator, io, STATE_PATH, null, corrupt);

    try std.testing.expect((try loadDatabaseState(allocator, io, log, storage.asStorage())) == null);
}

test "mergeDatabaseState merges into an existing state" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try saveDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastModifiedAt = "A",
        .lastSyncedAt = "B",
    });

    try mergeDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastSyncedAt = "C",
    });

    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);
    try expectState(.{
        .lastModifiedAt = "A",
        .lastSyncedAt = "C",
    }, loaded);
}

test "mergeDatabaseState creates the state when absent" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    try mergeDatabaseState(allocator, io, log, storage.asStorage(), .{
        .lastModifiedAt = "A",
    });
    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);
    try expectState(.{
        .lastModifiedAt = "A",
    }, loaded);
}

test "updateDatabaseStateLocked writes while holding the lock, then releases it" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();

    try updateDatabaseStateLocked(allocator, io, log, storage.asStorage(), "session-1", .{
        .lastSyncedAt = "X",
    });

    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);
    try expectState(.{
        .lastSyncedAt = "X",
    }, loaded);
    // The lock is released afterwards, so another owner can acquire it.
    try std.testing.expect(try storage.asStorage().acquireWriteLock(allocator, io, log, LOCK_PATH, "other"));
}

test "updateDatabaseStateLocked does nothing when the lock is held by another owner" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.init(std.testing.allocator);
    defer virtual_time.deinit();
    const virtual_io = virtual_time.io();
    _ = try storage.asStorage().acquireWriteLock(allocator, virtual_io, memory.log, LOCK_PATH, "other-owner");

    try updateDatabaseStateLocked(allocator, virtual_io, memory.log, storage.asStorage(), "session-1", .{
        .lastSyncedAt = "X",
    });

    try std.testing.expect((try loadDatabaseState(allocator, virtual_io, memory.log, storage.asStorage())) == null);
    try std.testing.expect(std.mem.startsWith(u8, memory.stderr(), "Failed to acquire write lock after 3 attempts. Lock is currently held by \"other-owner\" since "));
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "s ago (acquired at ") != null);
}

test "the state file is byte-identical to the expected file" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var storage = MemoryStorage.init(allocator);
    defer storage.deinit();
    var contentHash: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&contentHash, "0123456789abcdef0123456789abcdef");
    try saveDatabaseState(allocator, io, log, storage.asStorage(), .{
        .contentHash = &contentHash,
        .lastModifiedAt = "2026-01-02T03:04:05.000Z",
        .lastReplicatedAt = "2026-01-02T03:04:07.000Z",
    });
    const expected = try std.Io.Dir.cwd().readFileAlloc(io, "api-zig/src/test/fixtures/database-state.dat", allocator, .unlimited);
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, storage.getFile(STATE_PATH).?);

    try storage.putFile(STATE_PATH, expected);
    const loaded = (try loadDatabaseState(allocator, io, log, storage.asStorage())).?;
    defer database_state.deinitDatabaseState(allocator, &loaded);
    try expectState(.{
        .contentHash = &contentHash,
        .lastModifiedAt = "2026-01-02T03:04:05.000Z",
        .lastReplicatedAt = "2026-01-02T03:04:07.000Z",
    }, loaded);
}

test "updateDatabaseStateLocked releases the lock and passes the error on when the merge fails" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    var tempDir = std.testing.tmpDir(.{});
    defer tempDir.cleanup();
    const directory = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tempDir.sub_path });
    defer allocator.free(directory);
    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", directory, null, null);
    defer created.deinit(allocator);
    const storage = created.storage;

    // A directory where the state file goes, so saving the state fails.
    try tempDir.dir.createDirPath(io, STATE_PATH);

    // (Zig: retry writes its last failure straight to the console, so that is captured so that nothing reaches stderr.)
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(null, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    var backoff_time: virtual_time_io.VirtualTimeIo = undefined;
    backoff_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.backoff);
    defer backoff_time.deinit();

    try std.testing.expect(std.meta.isError(updateDatabaseStateLocked(allocator, backoff_time.io(), memory.log, storage, "session-1", .{
        .lastSyncedAt = "X",
    })));
    try std.testing.expect(std.mem.indexOf(u8, memory.stderr(), "Failed to read .db/state.dat") != null);

    // The lock is released afterwards, so another owner can acquire it.
    try std.testing.expect(try storage.acquireWriteLock(allocator, io, memory.log, LOCK_PATH, "other"));
}
