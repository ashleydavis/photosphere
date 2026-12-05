const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const recording_task_context = @import("recording-task-context.zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const hash_file_worker = node_api.hash_file_worker;
const hashFileHandler = hash_file_worker.hashFileHandler;
const IHashFileData = hash_file_worker.IHashFileData;
const IHashFileResult = hash_file_worker.IHashFileResult;
const HashCache = node_api.hash_cache.HashCache;
const forgetSharedHashCaches = node_api.hash_cache.forgetSharedHashCaches;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const errors = utils.errors;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// These tests give the handler a real file and a real hash cache and check what it made of them.
//

//
// The state each test starts from.
//
const HandlerTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The photo that is hashed (a real PNG).
    filePath: []const u8,

    // The bytes of the photo.
    contents: []const u8,

    // The directory of the hash cache.
    hashCacheDir: []const u8,

    // Generates ids.
    uuidGenerator: TestUuidGenerator,

    // Provides the time.
    timestampProvider: TestTimestampProvider,

    // The task the handler runs as.
    context: RecordingTaskContext,

    //
    // Copies the test photo into a directory of the test's own.
    //
    fn init(self: *HandlerTest) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        forgetSharedHashCaches(std.testing.allocator);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "hash-file-worker");
        self.contents = try test_files.readFile(allocator, io, "../test/test.png");
        self.filePath = try std.fs.path.join(allocator, &.{ self.tempDir, "photos", "img.png" });
        try test_files.writeFile(io, self.filePath, self.contents);
        self.hashCacheDir = try std.fs.path.join(allocator, &.{ self.tempDir, "hash-cache" });
        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *HandlerTest, log: ILog) void {
        forgetSharedHashCaches(std.testing.allocator);
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.contents);
        std.testing.allocator.free(self.filePath);
        std.testing.allocator.free(self.hashCacheDir);
        self.context.deinit();
        self.uuidGenerator.deinit(std.testing.allocator);
        self.test_env.deinit(log);
    }

    //
    // Builds a minimal IHashFileData for testing.
    //
    fn makeData(self: *HandlerTest) IHashFileData {
        return .{
            .filePath = self.filePath,
            .fileStat = .{
                .length = self.contents.len,
                .lastModified = 1704067200000,
            },
            .contentType = "image/png",
            .storageDescriptor = .{
                .databasePath = "/test/db",
            },
            .hashCacheDir = self.hashCacheDir,
            .logicalPath = self.filePath,
            .labels = &.{"photos"},
            .sessionId = "session-1",
            .dryRun = false,
            .assetId = "asset-1",
        };
    }

    //
    // Puts a hash in the cache on disk under a key.
    //
    fn cacheHash(self: *HandlerTest, log: ILog, key: []const u8, hash: []const u8, length: u64, lastModified: i64) !void {
        var cache = try HashCache.init(std.testing.allocator, self.hashCacheDir, false);
        defer cache.deinit(std.testing.allocator);
        _ = try cache.load(std.testing.allocator, std.testing.io, log);
        try cache.addHash(std.testing.allocator, key, .{
            .hash = hash,
            .length = length,
            .lastModified = lastModified,
        });
        try cache.save(std.testing.allocator, std.testing.io, log);
    }

    //
    // Runs the handler and reads its result.
    //
    fn run(self: *HandlerTest, log: ILog, data: IHashFileData) !std.json.Parsed(IHashFileResult) {
        const allocator = std.testing.allocator;
        const text = try std.json.Stringify.valueAlloc(allocator, data, .{ .emit_null_optional_fields = false });
        defer allocator.free(text);
        const taskData_parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer taskData_parsed.deinit();
        const taskData = taskData_parsed.value;
        const resultJson = try hashFileHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), taskData);
        defer if (resultJson) |json| allocator.free(json);
        const output = try test_environment.parseResult(allocator, resultJson);
        defer output.deinit();
        return std.json.parseFromValue(IHashFileResult, allocator, output.value, .{});
    }

    //
    // The hex SHA-256 of the photo.
    //
    fn photoHash(self: *HandlerTest) [64]u8 {
        var digest: [32]u8 = undefined;
        Sha256.hash(self.contents, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }
};

test "returns hash from cache when cache hit" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const data = context.makeData();
    const cachedHash = [_]u8{0xaa} ** 32;
    try context.cacheHash(log, data.filePath, &cachedHash, data.fileStat.length, data.fileStat.lastModified);

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(true, result.hashFromCache);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(cachedHash, .lower), result.hash);
    try std.testing.expectEqual(@as(u64, 0), result.bytesHashed);
}

test "computes hash via validateAndHash when not in cache" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const data = context.makeData();

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(false, result.hashFromCache);
    try std.testing.expectEqualStrings(&context.photoHash(), result.hash);
    try std.testing.expectEqual(@as(u64, data.fileStat.length), result.bytesHashed);
}

test "does not ask the database whether the hash is already there" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // That question is answered by the orchestrator now, from a map it builds once when the run
    // starts. (The database named in the data does not exist, so any attempt to open it would fail.)
    const data = context.makeData();

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqualStrings(&context.photoHash(), result.hash);
    try std.testing.expect(!test_files.fileExists(std.testing.io, "/test/db"));
}

test "throws when validateAndHash returns undefined" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // The validation logs the failure; a passing test must write nothing to stderr, so the log is muted.
    var data = context.makeData();
    // A file that is not the image it claims to be fails its validation.
    try test_files.writeFile(std.testing.io, data.filePath, "not a png at all");
    data.fileStat.length = 16;

    try std.testing.expectError(error.Thrown, context.run(log, data));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "Failed to validate and hash file") != null);
}

test "dryRun true does not change the return value (hash-file is read-only regardless)" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const data = context.makeData();
    const cachedHash = [_]u8{0xaa} ** 32;
    try context.cacheHash(log, data.filePath, &cachedHash, data.fileStat.length, data.fileStat.lastModified);

    const resultNoDryRun_parsed = try context.run(log, data);
    defer resultNoDryRun_parsed.deinit();
    const resultNoDryRun = resultNoDryRun_parsed.value;
    var dryRunData = data;
    dryRunData.dryRun = true;
    const resultDryRun_parsed = try context.run(log, dryRunData);
    defer resultDryRun_parsed.deinit();
    const resultDryRun = resultDryRun_parsed.value;

    try std.testing.expectEqualStrings(resultNoDryRun.hash, resultDryRun.hash);
    try std.testing.expectEqual(resultNoDryRun.hashFromCache, resultDryRun.hashFromCache);
}

test "looks a photo library item up by the identity it was given, not by its temporary path" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    // The temporary copy the item was exported to has a path and a modified time that were both
    // minted by the copy, so looking it up by those would miss every time.
    var data = context.makeData();
    data.cacheIdentity = .{
        .key = "1000000042",
        .length = 4096,
        .lastModified = 1700000000000,
    };
    const cachedHash = [_]u8{0xbb} ** 32;
    var cache = try HashCache.init(std.testing.allocator, context.hashCacheDir, false);
    defer cache.deinit(std.testing.allocator);
    _ = try cache.load(std.testing.allocator, std.testing.io, log);
    try cache.addSourceHash(std.testing.allocator, "1000000042", .{
        .hash = &cachedHash,
        .length = 4096,
        .lastModified = 1700000000000,
    });
    try cache.save(std.testing.allocator, std.testing.io, log);

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(true, result.hashFromCache);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(cachedHash, .lower), result.hash);
}

test "looks an ordinary file up by nothing but its own path, which is what keeps the desktop unchanged" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const data = context.makeData();
    // An entry under some other key, even with the same size and date, is not this file's.
    const cachedHash = [_]u8{0xcc} ** 32;
    try context.cacheHash(log, "1000000042", &cachedHash, data.fileStat.length, data.fileStat.lastModified);

    const result_parsed = try context.run(log, data);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(false, result.hashFromCache);
    try std.testing.expectEqualStrings(&context.photoHash(), result.hash);
}

test "does not send any messages" {
    const log = utils.mute_log.MuteLog.init();
    var context: HandlerTest = undefined;
    try context.init();
    defer context.deinit(log);
    const data = context.makeData();
    const cachedHash = [_]u8{0xaa} ** 32;
    try context.cacheHash(log, data.filePath, &cachedHash, data.fileStat.length, data.fileStat.lastModified);

    const result_parsed = try context.run(log, data);
    result_parsed.deinit();

    try std.testing.expectEqual(@as(usize, 0), context.context.events().len);
}
