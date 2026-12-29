const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const recording_task_context = @import("recording-task-context.zig");
const serialization_zig = @import("serialization-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const cleanup_sources_worker = node_api.cleanup_sources_worker;
const cleanupSourcesHandler = cleanup_sources_worker.cleanupSourcesHandler;
const ICleanupSourcesResult = cleanup_sources_worker.ICleanupSourcesResult;
const HashCache = node_api.hash_cache.HashCache;
const getHashCacheDir = node_api.hash_cache.getHashCacheDir;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const path = node_utils.path;
const FolderMediaSource = node_api.folder_media_source.FolderMediaSource;
const IFolderImportSource = @import("api-zig").import_settings.IFolderImportSource;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const buildZip = @import("zip-fixture.zig").buildZip;
const errors = utils.errors;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// The database is a real one in the test's directory, holding the records a test says it holds.
//

//
//
// The state each test starts from.
//
const CleanupTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The watched folder.
    photosDir: []const u8,

    // The home folder the test gives the handler, whose photo folders a run with no sources looks in.
    homeDir: []const u8,

    // The database checked against.
    databaseDir: []const u8,

    // The database.
    database: node_api.media_file_database.IMediaFileDatabase,

    // The storage of the database, freed by deinit.
    created: storage_zig.storage_factory.ICreateStorageResult,

    // Generates ids.
    uuidGenerator: TestUuidGenerator,

    // Provides the time.
    timestampProvider: TestTimestampProvider,

    // The task context.
    context: RecordingTaskContext,

    // The strings the database's records borrow, freed by deinit.
    recordStrings: std.ArrayList([]const u8),

    //
    // Makes the folder, points the temp and cache directories at the test's own and creates the database.
    //
    fn init(self: *CleanupTest, log: ILog) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "cleanup-sources-worker");
        self.photosDir = try path.join(allocator, &.{ self.tempDir, "photos" });
        self.recordStrings = .empty;
        try std.Io.Dir.cwd().createDirPath(io, self.photosDir);
        try test_environment.setEnv("PHOTOSPHERE_TMP_DIR", self.tempDir);

        // A run with no sources looks in the photo folders under the home folder, so the home folder is the test's own: the
        // handler never looks at the developer's photos.
        self.homeDir = try path.join(allocator, &.{ self.tempDir, "home" });
        try std.Io.Dir.cwd().createDirPath(io, self.homeDir);
        try test_environment.setEnv("HOME", self.homeDir);
        try test_environment.setEnv("USERPROFILE", self.homeDir);

        // The hash cache this test writes to and reads back lives in the platform's cache location,
        // so pointing that at the test's own directory is what keeps the test off the developer's
        // real cache and out of the way of any other run on the machine.
        const cacheDir = try path.join(allocator, &.{ self.tempDir, "cache" });
        defer allocator.free(cacheDir);
        try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDir);

        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        self.databaseDir = try path.join(allocator, &.{ self.tempDir, "db" });
        self.created = try @import("storage-zig").storage_factory.createStorage(allocator, io, "", self.databaseDir, null, null);
        self.database = try node_api.media_file_database.createMediaFileDatabase(allocator, self.created.storage, self.uuidGenerator.uuidGenerator(), self.timestampProvider.timestampProvider());
        try node_api.media_file_database.createDatabase(allocator, io, log, self.created.storage, self.created.rawStorage, self.uuidGenerator.uuidGenerator(), self.database.metadataCollection, null);
        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
    }

    //
    // Puts the environment back and removes the directory.
    //
    fn deinit(self: *CleanupTest, log: ILog) void {
        self.database.deinit();
        self.created.deinit(std.testing.allocator);
        test_environment.restoreTmpDir() catch |err| {
            std.debug.panic("PHOTOSPHERE_TMP_DIR could not be put back: {s}", .{@errorName(err)});
        };
        test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", null) catch |err| {
            std.debug.panic("PHOTOSPHERE_CACHE_DIR could not be put back: {s}", .{@errorName(err)});
        };
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.photosDir);
        std.testing.allocator.free(self.homeDir);
        std.testing.allocator.free(self.databaseDir);
        for (self.recordStrings.items) |text| {
            std.testing.allocator.free(text);
        }
        self.recordStrings.deinit(std.testing.allocator);
        self.context.deinit();
        self.uuidGenerator.deinit(std.testing.allocator);
        self.test_env.deinit(log);
    }

    //
    // Writes a photo into the watched folder.
    //
    fn writePhoto(self: *CleanupTest, fileName: []const u8, contents: []const u8) ![]const u8 {
        const filePath = try path.join(std.testing.allocator, &.{ self.photosDir, fileName });
        try test_files.writeFile(std.testing.io, filePath, contents);
        return filePath;
    }

    //
    // Records against a file what an earlier import would have: the hash of its contents, filed
    // under the source id a folder source gives it, which is its own path.
    //
    fn seedCacheEntry(self: *CleanupTest, log: ILog, filePath: []const u8, contents: []const u8, assetId: ?[]const u8) !void {
        const io = std.testing.io;
        var hash: [32]u8 = undefined;
        Sha256.hash(contents, &hash, .{});
        const fileStat = try std.Io.Dir.cwd().statFile(io, filePath, .{});

        const hashCacheDir = try getHashCacheDir(std.testing.allocator, self.databaseDir);
        defer std.testing.allocator.free(hashCacheDir);
        var hashCache = try HashCache.init(std.testing.allocator, hashCacheDir, false);
        defer hashCache.deinit(std.testing.allocator);
        _ = try hashCache.load(std.testing.allocator, io, log);
        try hashCache.addSourceHash(std.testing.allocator, filePath, .{
            .hash = &hash,
            .length = fileStat.size,
            .lastModified = @intCast(@divFloor(fileStat.mtime.nanoseconds, std.time.ns_per_ms)),
        });
        if (assetId) |id| {
            _ = try hashCache.setAssetId(std.testing.allocator, filePath, id);
        }
        try hashCache.save(std.testing.allocator, io, log);
    }

    //
    // Puts an asset holding the hash of the contents in the database.
    //
    fn holdInDatabase(self: *CleanupTest, log: ILog, contents: []const u8) !void {
        const allocator = std.testing.allocator;
        var hash: [32]u8 = undefined;
        Sha256.hash(contents, &hash, .{});
        const hashText = try allocator.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
        try self.recordStrings.append(allocator, hashText);
        var record = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "_id",
                .value = .{ .string = "a1b2c3d4-e5f6-4890-abcd-ef1234567890" },
            },
            .{
                .key = "hash",
                .value = .{ .string = hashText },
            },
        });
        defer record.deinitFields(allocator);
        try self.database.metadataCollection.insertOne(std.testing.io, log, &record, null);
        try self.database.bsonDatabase.commit(std.testing.io, log);
    }

    //
    // Runs the handler over the watched folder.
    //
    fn run(self: *CleanupTest, log: ILog, dryRun: bool, withSources: bool) !std.json.Parsed(ICleanupSourcesResult) {
        const allocator = std.testing.allocator;
        var descriptor: std.json.ObjectMap = .empty;
        try descriptor.put(allocator, "databasePath", .{ .string = self.databaseDir });
        var sources: std.json.Array = .init(allocator);
        if (withSources) {
            var folder: std.json.ObjectMap = .empty;
            try folder.put(allocator, "type", .{ .string = "folder" });
            try folder.put(allocator, "path", .{ .string = self.photosDir });
            try folder.put(allocator, "recurse", .{ .bool = true });
            try sources.append(.{ .object = folder });
        }
        var settings: std.json.ObjectMap = .empty;
        try settings.put(allocator, "enabled", .{ .bool = true });
        try settings.put(allocator, "sources", .{ .array = sources });
        var data: std.json.ObjectMap = .empty;
        try data.put(allocator, "storageDescriptor", .{ .object = descriptor });
        try data.put(allocator, "settings", .{ .object = settings });
        try data.put(allocator, "dryRun", .{ .bool = dryRun });
        var dataValue: std.json.Value = .{ .object = data };
        defer test_environment.freeBuiltContainers(allocator, &dataValue);
        const resultJson = try cleanupSourcesHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), dataValue) orelse return error.MissingResult;
        defer allocator.free(resultJson);
        const output = try test_environment.parseResult(allocator, resultJson);
        defer output.deinit();
        return std.json.parseFromValue(ICleanupSourcesResult, allocator, output.value, .{});
    }
};

//
// Checks a list of strings.
//
fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedString, actualString| {
        try std.testing.expectEqualStrings(expectedString, actualString);
    }
}

test "offers a photo the database holds" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const filePath = try context.writePhoto("in-the-database.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "a1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(u64, 1), result.considered);
    try expectStrings(&.{filePath}, result.deletableSourceIds);
}

//
// A photo inside a zip that the database holds must be counted and not offered, because it cannot be deleted without
// its zip. The cache entry is made from the source's own listing, so it matches the way an import's would.
//
test "does not offer a photo inside a zip, though the database holds it" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const zipData = try buildZip(allocator, &.{.{
        .name = "inside.jpg",
        .data = "one",
    }});
    defer allocator.free(zipData);
    allocator.free(try context.writePhoto("photos.zip", zipData));
    try context.holdInDatabase(log, "one");
    {
        var generator: RandomUuidGenerator = .{};
        const folders = try allocator.dupe(IFolderImportSource, &.{.{
            .path = context.photosDir,
            .recurse = true,
        }});
        const source = try allocator.create(FolderMediaSource);
        source.* = FolderMediaSource.init(allocator, folders, context.tempDir, generator.uuidGenerator());
        defer source.deinit(allocator);
        const page = try source.listPage(allocator, io, log, null, 10);
        const item = page.items[0];

        var hash: [32]u8 = undefined;
        Sha256.hash("one", &hash, .{});
        const hashCacheDir = try getHashCacheDir(allocator, context.databaseDir);
        defer allocator.free(hashCacheDir);
        var hashCache = try HashCache.init(allocator, hashCacheDir, false);
        defer hashCache.deinit(allocator);
        _ = try hashCache.load(allocator, io, log);
        try hashCache.addSourceHash(allocator, item.sourceId, .{
            .hash = &hash,
            .length = item.size,
            .lastModified = item.createdAt,
        });
        try hashCache.save(allocator, io, log);
    }

    const result = try context.run(log, true, true);
    defer result.deinit();

    try std.testing.expectEqual(@as(u64, 1), result.value.considered);
    try std.testing.expectEqual(@as(usize, 0), result.value.deletableSourceIds.len);
}

test "leaves a photo the database does not hold, whatever the cache says" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // The cache says this device hashed it and recorded an asset id, but the database is the only
    // thing that counts here: this deletes the user's only copy.
    const filePath = try context.writePhoto("not-in-the-database.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "b1b2c3d4-e5f6-4890-abcd-ef1234567890");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(usize, 0), result.deletableSourceIds.len);
}

test "asks the database even when an asset id is recorded" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // (The database holds the photo under an asset id other than the one recorded, and the photo is offered, which
    // only asking the database can find out.)
    const filePath = try context.writePhoto("in-the-database.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "b1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectStrings(&.{filePath}, result.deletableSourceIds);
}

test "leaves a photo this device has never hashed" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // A photo imported on another device and synced in. This device has no entry for it, and
    // finding out would mean hashing the whole library, which is the cost this all exists to
    // avoid. So it stays. (The database holds it, so only the missing cache entry keeps it.)
    const writtenPath = try context.writePhoto("from-another-device.jpg", "one");
    defer std.testing.allocator.free(writtenPath);
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(u64, 1), result.considered);
    try std.testing.expectEqual(@as(usize, 0), result.deletableSourceIds.len);
}

test "leaves a photo whose cache entry no longer describes it" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // A photo library may hand a deleted item's id to a new one, and deleting the wrong photo is
    // not recoverable.
    const filePath = try context.writePhoto("changed.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "a1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try test_files.writeFile(std.testing.io, filePath, "a completely different photo");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(usize, 0), result.deletableSourceIds.len);
}

test "a counting pass deletes nothing" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const filePath = try context.writePhoto("in-the-database.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "a1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(usize, 0), result.deletedSourceIds.len);
    try std.testing.expect(test_files.fileExists(std.testing.io, filePath));
}

test "a deleting pass deletes what it offered" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const filePath = try context.writePhoto("in-the-database.jpg", "one");
    defer std.testing.allocator.free(filePath);
    try context.seedCacheEntry(log, filePath, "one", "a1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, false, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try expectStrings(&.{filePath}, result.deletedSourceIds);
    try std.testing.expect(!test_files.fileExists(std.testing.io, filePath));
}

test "a deleting pass leaves the photos it did not offer" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const keptPath = try context.writePhoto("not-in-the-database.jpg", "two");
    defer std.testing.allocator.free(keptPath);
    const deletedPath = try context.writePhoto("in-the-database.jpg", "one");
    defer std.testing.allocator.free(deletedPath);
    try context.seedCacheEntry(log, deletedPath, "one", "a1b2c3d4-e5f6-4890-abcd-ef1234567890");
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, false, true);
    result_parsed.deinit();

    try std.testing.expect(test_files.fileExists(std.testing.io, keptPath));
    try std.testing.expect(!test_files.fileExists(std.testing.io, deletedPath));
}

// No sources is the usual setup: media import then watches the operating system's photo folders on a desktop, so this does
// too. Refusing it made the cleanup button fail for everyone who had not added a folder.
test "with no sources configured, looks in the photo folders media import watches" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const picturesDir = try path.join(std.testing.allocator, &.{ context.homeDir, "Pictures" });
    defer std.testing.allocator.free(picturesDir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, picturesDir);
    const filePath = try path.join(std.testing.allocator, &.{ picturesDir, "in-the-database.jpg" });
    defer std.testing.allocator.free(filePath);
    try test_files.writeFile(std.testing.io, filePath, "one");
    try context.seedCacheEntry(log, filePath, "one", null);
    try context.holdInDatabase(log, "one");

    const result_parsed = try context.run(log, true, false);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(u64, 1), result.considered);
    try expectStrings(&.{filePath}, result.deletableSourceIds);
}

test "refuses to run with no sources configured and no photo folders, rather than looking nowhere and reporting success" {
    const log = utils.mute_log.MuteLog.init();
    var context: CleanupTest = undefined;
    try context.init(log);
    defer context.deinit(log);

    try std.testing.expectError(error.Thrown, context.run(log, true, false));
    try std.testing.expect(std.ascii.indexOfIgnoreCase(errors.lastErrorMessage(), "no sources configured") != null);
}
