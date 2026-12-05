//
// A new, empty media file database in a directory of its own, with the generators the tests give to the code under test.//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const media_file_database = node_api.media_file_database;

//
// The database and what the tests need to reach it.
//
pub const DatabaseFixture = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // The directory of the database.
    dir: []const u8,

    // The storage the database was opened on, which owns the storage objects and the credentials' copies.
    opened: node_api.open_storage.IOpenStorageResult,

    // The storage of the database's assets, and the BSON database over it.
    database: media_file_database.IMediaFileDatabase,

    // The raw storage of the database.
    rawStorage: storage_zig.storage.IStorage,

    // Deterministic uuids.
    uuidGenerator: node_utils.test_uuid_generator.TestUuidGenerator,

    // The real clock.
    timestampProvider: utils.timestamp_provider.TimestampProvider,

    //
    // Creates the database.
    //
    pub fn init(fixture: *DatabaseFixture, allocator: std.mem.Allocator, io: std.Io, log: ILog, name: []const u8) !void {
        fixture.test_env = try test_environment.setupEnvironment(io);
        fixture.uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
        fixture.timestampProvider = .{};
        fixture.dir = try temp_dirs.makeTempDir(allocator, io, name);
        fixture.opened = try node_api.open_storage.openStorage(allocator, io, log, "", fixture.dir, null, null, null);
        fixture.rawStorage = fixture.opened.rawStorage;
        fixture.database = try media_file_database.createMediaFileDatabase(allocator, fixture.opened.storage, fixture.uuidGenerator.uuidGenerator(), fixture.timestampProvider.timestampProvider());
        try media_file_database.createDatabase(allocator, io, log, fixture.opened.storage, fixture.opened.rawStorage, fixture.uuidGenerator.uuidGenerator(), fixture.database.metadataCollection, null);
    }

    //
    // Deletes the directory of the database and frees the storage, the generators and the environment it holds.
    //
    pub fn deinit(fixture: *DatabaseFixture, io: std.Io, log: ILog) void {
        temp_dirs.removeTempDir(io, fixture.dir);
        std.testing.allocator.free(fixture.dir);
        fixture.database.deinit();
        fixture.opened.deinit(std.testing.allocator);
        fixture.uuidGenerator.deinit(std.testing.allocator);
        fixture.test_env.deinit(log);
    }
};
