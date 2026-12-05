//
// Tests for asset-server-core.zig.
//
// These run the core against real databases in directories of their own, and look at what ended up on disk.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const test_files = @import("test-files.zig");
const DatabaseFixture = @import("database-fixture.zig").DatabaseFixture;
const asset_server_core = node_api.asset_server_core;
const media_file_database = node_api.media_file_database;
const IStorage = storage_zig.storage.IStorage;

//
// The session id the core is made with.
//
const SESSION_ID = "test-session";

//
// A database op the page sends, with its inner op given as text.
//
const IOpJson = struct {
    // The path of the database the op is for.
    databaseId: []const u8,

    // The collection the op is for.
    collectionName: []const u8,

    // The id of the record the op changes.
    recordId: []const u8,

    // The inner op, as JSON text.
    op: utils.json.Raw,
};

//
// The fields a set op writes in the test.
//
const IAssetFieldsJson = struct {
    // The name of the original file.
    origFileName: []const u8,
};

//
// A set op: the fields to write into the record.
//
const ISetOpJson = struct {
    // Always "set".
    type: []const u8,

    // The fields to write.
    fields: IAssetFieldsJson,
};

//
// A virtual-time io and a database to serve, with a core over them.
//
const CoreFixture = struct {
    // A virtual-time io, so that the retries of a failing step do not wait for real.
    virtual_time: virtual_time_io.VirtualTimeIo,

    // The database the core serves.
    database: DatabaseFixture,

    // The core.
    core: *asset_server_core.AssetServerCore,

    //
    // Starts the io, makes the database and the core.
    //
    fn init(fixture: *CoreFixture, log: ILog, allocator: std.mem.Allocator, name: []const u8) !void {
        fixture.virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
        const io = fixture.virtual_time.io();
        try fixture.database.init(allocator, io, log, name);
        fixture.core = try asset_server_core.createAssetServerCore(std.testing.allocator, .{
            .uuidGenerator = fixture.database.uuidGenerator.uuidGenerator(),
            .timestampProvider = fixture.database.timestampProvider.timestampProvider(),
            .baseDir = "",
            .sessionId = SESSION_ID,
            .nativeCaller = null,
        });
    }

    //
    // Frees the core, the database and the io.
    //
    fn deinit(fixture: *CoreFixture, log: ILog) void {
        const io = fixture.virtual_time.io();
        const allocator = std.testing.allocator;
        var cachedStorages = fixture.core.storageCache.iterator();
        while (cachedStorages.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            var cachedStorage = entry.value_ptr.*;
            cachedStorage.deinit(allocator);
        }
        fixture.core.storageCache.deinit(allocator);
        fixture.core.deinit(allocator);
        fixture.database.deinit(io, log);
        fixture.virtual_time.deinit();
    }

    //
    // Writes four bytes into the database as an asset of the type.
    //
    fn putAsset(fixture: *CoreFixture, log: ILog, allocator: std.mem.Allocator, assetId: []const u8, assetType: []const u8) !void {
        var stream = std.Io.Reader.fixed("abcd");
        const io = fixture.virtual_time.io();
        try media_file_database.writeAssetStream(allocator, io, log, fixture.database.database.assetStorage, fixture.database.rawStorage, "putter", assetId, assetType, "image/jpeg", &stream, 4);
    }

    //
    // Reads what the core serves for an asset. The allocator, the test's, is also what the core keeps its cache in, as a connection
    // thread's arena is.
    //
    fn served(fixture: *CoreFixture, log: ILog, allocator: std.mem.Allocator, assetId: []const u8, assetType: []const u8, databasePath: []const u8) ![]u8 {
        const io = fixture.virtual_time.io();
        const stream = try fixture.core.assetServerCore().serveAsset(allocator, allocator, io, log, assetId, assetType, databasePath);
        defer stream.destroy(allocator, io);
        return stream.reader().allocRemaining(allocator, .unlimited);
    }
};

test "serveAsset streams the asset bytes for the given id/type/db" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-serve");
    defer fixture.deinit(log);
    try fixture.putAsset(log, allocator, "asset-1", "thumb");

    const bytes = try fixture.served(log, allocator, "asset-1", "thumb", fixture.database.dir);
    defer allocator.free(bytes);

    try std.testing.expectEqualStrings("abcd", bytes);
}

test "serveAsset serves each asset type from the same storage" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-types");
    defer fixture.deinit(log);
    for ([_][]const u8{ "thumb", "display", "asset" }) |assetType| {
        try fixture.putAsset(log, allocator, "asset-1", assetType);
    }

    for ([_][]const u8{ "thumb", "display", "asset" }) |assetType| {
        const bytes = try fixture.served(log, allocator, "asset-1", assetType, fixture.database.dir);
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings("abcd", bytes);
    }
    try std.testing.expectEqual(@as(u32, 1), fixture.core.storageCache.count());
}

test "serveAsset caches storage per database path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-cache");
    defer fixture.deinit(log);
    try fixture.putAsset(log, allocator, "asset-1", "thumb");
    try fixture.putAsset(log, allocator, "asset-2", "thumb");

    const firstBytes = try fixture.served(log, allocator, "asset-1", "thumb", fixture.database.dir);
    allocator.free(firstBytes);
    const first = fixture.core.storageCache.get(fixture.database.dir).?.storage;
    const secondBytes = try fixture.served(log, allocator, "asset-2", "thumb", fixture.database.dir);
    allocator.free(secondBytes);
    const second = fixture.core.storageCache.get(fixture.database.dir).?.storage;

    // Storage is only created once for the same database path.
    try std.testing.expectEqual(@as(u32, 1), fixture.core.storageCache.count());
    try std.testing.expectEqual(first.ptr, second.ptr);
}

test "serveAsset creates separate storage for different database paths" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-paths-one");
    defer fixture.deinit(log);
    var other: DatabaseFixture = undefined;
    try other.init(allocator, fixture.virtual_time.io(), log, "core-paths-two");
    defer other.deinit(fixture.virtual_time.io(), log);
    try fixture.putAsset(log, allocator, "asset-1", "thumb");
    var stream = std.Io.Reader.fixed("wxyz");
    try media_file_database.writeAssetStream(allocator, fixture.virtual_time.io(), log, other.database.assetStorage, other.rawStorage, "putter", "asset-1", "thumb", "image/jpeg", &stream, 4);

    const one = try fixture.served(log, allocator, "asset-1", "thumb", fixture.database.dir);
    defer allocator.free(one);
    const two = try fixture.served(log, allocator, "asset-1", "thumb", other.dir);
    defer allocator.free(two);

    try std.testing.expectEqual(@as(u32, 2), fixture.core.storageCache.count());
    try std.testing.expectEqualStrings("abcd", one);
    try std.testing.expectEqualStrings("wxyz", two);
}

test "serveAsset propagates a missing-asset error" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-missing");
    defer fixture.deinit(log);

    try std.testing.expect(std.meta.isError(fixture.served(log, allocator, "missing", "thumb", fixture.database.dir)));
}

//
// A stream of four bytes that, when it is first read, looks at who holds the write lock of the database.
//
const LockSpyStream = struct {
    // The reader.
    interface: std.Io.Reader,

    // The storage holding the lock.
    rawStorage: IStorage,

    // The Io to ask the storage with.
    io: std.Io,

    // Allocates the owner copy.
    allocator: std.mem.Allocator,

    // The owner of the lock when the stream was read, or null if there was none.
    ownerSeen: ?[]const u8,

    // Whether the bytes have been given.
    sent: bool,

    //
    // Looks at the write lock the first time it is read, then gives the four bytes.
    //
    fn stream(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = limit;
        const self: *LockSpyStream = @fieldParentPtr("interface", reader);
        if (self.sent) {
            return error.EndOfStream;
        }
        self.sent = true;
        const lock = self.rawStorage.checkWriteLock(self.allocator, self.io, ".db/write.lock") catch return error.ReadFailed;
        if (lock) |held| {
            self.ownerSeen = self.allocator.dupe(u8, held.owner) catch return error.ReadFailed;
            var heldLock = held;
            heldLock.deinit(self.allocator);
        }
        try writer.writeAll("abcd");
        return 4;
    }

    //
    // Makes a stream over the storage that holds the lock.
    //
    fn init(rawStorage: IStorage, io: std.Io, allocator: std.mem.Allocator) LockSpyStream {
        return .{
            .interface = .{
                .vtable = &.{
                    .stream = stream,
                },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
            .rawStorage = rawStorage,
            .io = io,
            .allocator = allocator,
            .ownerSeen = null,
            .sent = false,
        };
    }
};

test "writeAsset writes the stream via writeAssetStream with the session id" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-write");
    defer fixture.deinit(log);
    const io = fixture.virtual_time.io();
    var spy = LockSpyStream.init(fixture.database.rawStorage, io, allocator);
    defer if (spy.ownerSeen) |ownerSeen| {
        allocator.free(ownerSeen);
    };

    try fixture.core.assetServerCore().writeAsset(allocator, io, log, "asset-1", "display", fixture.database.dir, "image/jpeg", &spy.interface, 4);

    // The bytes are in the database at the asset's path, and the core held the write lock under its session id while it wrote.
    const writtenPath = try std.fs.path.join(allocator, &.{ fixture.database.dir, "display", "asset-1" });
    defer allocator.free(writtenPath);
    const written = try test_files.readFile(allocator, io, writtenPath);
    defer allocator.free(written);
    try std.testing.expectEqualStrings("abcd", written);
    try std.testing.expectEqualStrings(SESSION_ID, spy.ownerSeen.?);
    try std.testing.expect((try fixture.database.rawStorage.checkWriteLock(allocator, io, ".db/write.lock")) == null);
}

test "applyDatabaseOps delegates to the apply-database-ops library with context identity" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var fixture: CoreFixture = undefined;
    try fixture.init(log, allocator, "core-apply");
    defer fixture.deinit(log);
    const io = fixture.virtual_time.io();
    const setOpText = try utils.json.stringify(allocator, ISetOpJson{
        .type = "set",
        .fields = .{
            .origFileName = "x.jpg",
        },
    });
    defer allocator.free(setOpText);
    const opText = try utils.json.stringify(allocator, IOpJson{
        .databaseId = fixture.database.dir,
        .collectionName = "metadata",
        .recordId = "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
        .op = .{
            .text = setOpText,
        },
    });
    defer allocator.free(opText);
    const opParsed = try std.json.parseFromSlice(std.json.Value, allocator, opText, .{});
    defer opParsed.deinit();
    const op = try api.database_op.databaseOpFromJson(opParsed.value);

    try fixture.core.assetServerCore().applyDatabaseOps(allocator, io, log, &.{op});

    const reopened = try node_api.open_storage.openStorage(allocator, io, log, "", fixture.database.dir, null, null, null);
    defer reopened.deinit(allocator);
    var database = try media_file_database.createMediaFileDatabase(allocator, reopened.storage, fixture.database.uuidGenerator.uuidGenerator(), fixture.database.timestampProvider.timestampProvider());
    defer database.deinit();
    var loaded = (try database.metadataCollection.getOne(io, log, "a1b2c3d4-e5f6-7890-abcd-ef1234567890")).?;
    defer loaded.deinitFields(allocator);
    try std.testing.expectEqualStrings("x.jpg", loaded.get("origFileName").?.string);
    try std.testing.expect((try fixture.database.rawStorage.checkWriteLock(allocator, io, ".db/write.lock")) == null);
}
