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
const check_worker = node_api.check_worker;
const checkFileHandler = check_worker.checkFileHandler;
const ICheckFileData = check_worker.ICheckFileData;
const ICheckFileResult = check_worker.ICheckFileResult;
const HashCache = node_api.hash_cache.HashCache;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const path = node_utils.path;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// These tests give the handler a real file, a real hash cache and a real database holding the records a test says
// it holds.
//

//
// 2023-01-01T00:00:00.000Z, the modified time of the file checked.
//
const LAST_MODIFIED: i64 = 1672531200000;

//
// The state each test starts from.
//
const CheckTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The photo that is checked (a real PNG).
    filePath: []const u8,

    // The bytes of the photo.
    contents: []const u8,

    // The directory of the hash cache.
    hashCacheDir: []const u8,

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

    // The task the handler runs as.
    context: RecordingTaskContext,

    //
    // Copies the test photo into a directory of the test's own and creates the database.
    //
    fn init(self: *CheckTest, log: ILog) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "check-worker");
        self.contents = try test_files.readFile(allocator, io, "../test/test.png");
        self.filePath = try path.join(allocator, &.{ self.tempDir, "photos", "asset.png" });
        try test_files.writeFile(io, self.filePath, self.contents);
        self.hashCacheDir = try path.join(allocator, &.{ self.tempDir, "hash-cache" });
        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        self.databaseDir = try path.join(allocator, &.{ self.tempDir, "db" });
        self.created = try storage_zig.storage_factory.createStorage(allocator, io, "", self.databaseDir, null, null);
        self.database = try node_api.media_file_database.createMediaFileDatabase(allocator, self.created.storage, self.uuidGenerator.uuidGenerator(), self.timestampProvider.timestampProvider());
        try node_api.media_file_database.createDatabase(allocator, io, log, self.created.storage, self.created.rawStorage, self.uuidGenerator.uuidGenerator(), self.database.metadataCollection, null);
        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *CheckTest, log: ILog) void {
        self.database.deinit();
        self.created.deinit(std.testing.allocator);
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.contents);
        std.testing.allocator.free(self.filePath);
        std.testing.allocator.free(self.hashCacheDir);
        std.testing.allocator.free(self.databaseDir);
        self.context.deinit();
        self.uuidGenerator.deinit(std.testing.allocator);
        self.test_env.deinit(log);
    }

    //
    // Builds check-file input for the photo.
    //
    fn makeData(self: *CheckTest) ICheckFileData {
        return .{
            .filePath = self.filePath,
            .fileStat = .{
                .length = self.contents.len,
                .lastModified = LAST_MODIFIED,
            },
            .contentType = "image/png",
            .storageDescriptor = .{
                .databasePath = self.databaseDir,
            },
            .hashCacheDir = self.hashCacheDir,
            .logicalPath = self.filePath,
        };
    }

    //
    // Puts a hash in the cache on disk under the photo's path, matching the photo's stat.
    //
    fn cacheHash(self: *CheckTest, log: ILog, hash: []const u8) !void {
        var cache = try HashCache.init(std.testing.allocator, self.hashCacheDir, false);
        defer cache.deinit(std.testing.allocator);
        _ = try cache.load(std.testing.allocator, std.testing.io, log);
        try cache.addHash(std.testing.allocator, self.filePath, .{
            .hash = hash,
            .length = self.contents.len,
            .lastModified = LAST_MODIFIED,
        });
        try cache.save(std.testing.allocator, std.testing.io, log);
    }

    //
    // Puts an asset holding the hash in the database.
    //
    fn holdInDatabase(self: *CheckTest, log: ILog, assetId: []const u8, hashHex: []const u8) !void {
        const allocator = std.testing.allocator;
        var record = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "_id",
                .value = .{
                    .string = assetId,
                },
            },
            .{
                .key = "hash",
                .value = .{
                    .string = hashHex,
                },
            },
        });
        defer record.deinitFields(allocator);
        try self.database.metadataCollection.insertOne(std.testing.io, log, &record, null);
        try self.database.bsonDatabase.commit(std.testing.io, log);
    }

    //
    // Runs the handler and reads its result.
    //
    fn run(self: *CheckTest, log: ILog, data: ICheckFileData) !std.json.Parsed(ICheckFileResult) {
        const allocator = std.testing.allocator;
        const text = try std.json.Stringify.valueAlloc(allocator, data, .{
            .emit_null_optional_fields = false,
        });
        defer allocator.free(text);
        const taskData_parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer taskData_parsed.deinit();
        const taskData = taskData_parsed.value;
        const resultJson = try checkFileHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), taskData);
        defer if (resultJson) |json| allocator.free(json);
        const output = try test_environment.parseResult(allocator, resultJson);
        defer output.deinit();
        return std.json.parseFromValue(ICheckFileResult, allocator, output.value, .{});
    }

    //
    // The hex SHA-256 of the photo.
    //
    fn photoHash(self: *CheckTest) [64]u8 {
        var digest: [32]u8 = undefined;
        Sha256.hash(self.contents, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }
};

test "uses the cached hash and counts matching database records" {
    const log = utils.mute_log.MuteLog.init();
    var context: CheckTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // Not the photo's own hash, so the result can only have come from the cache.
    const cachedHash = [_]u8{0xab} ** 32;
    const cachedHashHex = std.fmt.bytesToHex(cachedHash, .lower);
    try context.cacheHash(log, &cachedHash);
    try context.holdInDatabase(log, "a1b2c3d4-e5f6-4890-abcd-ef1234567891", &cachedHashHex);
    try context.holdInDatabase(log, "a1b2c3d4-e5f6-4890-abcd-ef1234567892", &cachedHashHex);

    const result_parsed = try context.run(log, context.makeData());
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(true, result.hashFromCache);
    try std.testing.expectEqual(@as(u64, 2), result.matchingRecordsCount);
    try std.testing.expectEqualStrings(&cachedHashHex, result.hashedFile.?.hash);
    try std.testing.expectEqualStrings("2023-01-01T00:00:00.000Z", result.hashedFile.?.lastModified);
    try std.testing.expectEqual(@as(u64, context.contents.len), result.hashedFile.?.length);
}

test "computes the hash on a cache miss and reports hashFromCache false" {
    const log = utils.mute_log.MuteLog.init();
    var context: CheckTest = undefined;
    try context.init(log);
    defer context.deinit(log);

    const result_parsed = try context.run(log, context.makeData());
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(false, result.hashFromCache);
    try std.testing.expectEqual(@as(u64, 0), result.matchingRecordsCount);
    try std.testing.expectEqualStrings(&context.photoHash(), result.hashedFile.?.hash);
}

test "returns an empty result without opening storage when the file cannot be hashed" {
    const log = utils.mute_log.MuteLog.init();
    var context: CheckTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // The handler logs the image that cannot be read; a passing test must write nothing to stderr, so the log is muted.
    try test_files.writeFile(std.testing.io, context.filePath, "this is not a png");
    var data = context.makeData();
    data.fileStat.length = 17;
    // A database that cannot be opened: opening it would fail the handler.
    data.storageDescriptor.databasePath = "s3:";

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expect(result.hashedFile == null);
    try std.testing.expectEqual(@as(u64, 0), result.matchingRecordsCount);
    try std.testing.expectEqual(false, result.hashFromCache);
}
