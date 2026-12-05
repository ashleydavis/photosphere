const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const test_task_context = @import("test-task-context.zig");
const resetAppStorageHandler = node_api.reset_app_storage_worker.resetAppStorageHandler;
const resetAppStorage = node_api.reset_app_storage_worker.resetAppStorage;
const IResetAppStorageResult = node_api.reset_app_storage_worker.IResetAppStorageResult;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTaskContext = test_task_context.TestTaskContext;

//
// The handler reads the app's config and cache directories from the environment, so every test
// points both at directories of its own. This is what keeps the test off the developer's real
// settings and caches, and out of the way of any other run on the machine.
//

//
// Copies an optional string, because the environment frees the value it held when the variable is set again.
//
fn copyOptional(allocator: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    const value = text orelse {
        return null;
    };
    return try allocator.dupe(u8, value);
}

//
// The directories the environment named before a test pointed it at its own, which it puts back at the end.
//
const SavedDirectories = struct {
    // The value of PHOTOSPHERE_CONFIG_DIR before the test.
    configDir: ?[]const u8,

    // The value of PHOTOSPHERE_CACHE_DIR before the test.
    cacheDir: ?[]const u8,

    //
    // Remembers the directories the environment names now.
    //
    fn save(allocator: std.mem.Allocator) !SavedDirectories {
        const configDir = try copyOptional(allocator, node_utils.process_env.getEnv("PHOTOSPHERE_CONFIG_DIR"));
        errdefer if (configDir) |text| allocator.free(text);
        return .{
            .configDir = configDir,
            .cacheDir = try copyOptional(allocator, node_utils.process_env.getEnv("PHOTOSPHERE_CACHE_DIR")),
        };
    }

    //
    // Frees the copies of the directories the test saved, after restore has put them back.
    //
    fn deinit(self: SavedDirectories, allocator: std.mem.Allocator) void {
        if (self.configDir) |text| {
            allocator.free(text);
        }
        if (self.cacheDir) |text| {
            allocator.free(text);
        }
    }

    //
    // Puts the environment variables back the way the test found them, so one test's directories are not
    // still in force for whatever runs next.
    //
    fn restore(self: SavedDirectories) void {
        test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", self.configDir) catch @panic("Could not restore PHOTOSPHERE_CONFIG_DIR.");
        test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", self.cacheDir) catch @panic("Could not restore PHOTOSPHERE_CACHE_DIR.");
    }
};

//
// Points the app's config and cache directories at the given paths.
//
fn useDirectories(configDir: []const u8, cacheDir: []const u8) !void {
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDir);
}

//
// Writes a file with the given content, making the directories above it.
//
fn writeTestFile(allocator: std.mem.Allocator, io: std.Io, directoryPath: []const u8, fileName: []const u8, content: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, directoryPath);
    const filePath = try std.fs.path.join(allocator, &.{ directoryPath, fileName });
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = filePath,
        .data = content,
    });
}

//
// Runs the handler and reads its result.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: ILog, testContext: *TestTaskContext) !std.json.Parsed(IResetAppStorageResult) {
    const resultJson = try resetAppStorageHandler(testContext.services(log), test_timers.timers(), io, allocator, testContext.context(), .{ .object = .empty }) orelse {
        return error.MissingResult;
    };
    defer allocator.free(resultJson);
    const output = try test_environment.parseResult(allocator, resultJson);
    defer output.deinit();
    return std.json.parseFromValue(IResetAppStorageResult, allocator, output.value, .{});
}

test "empties the config and cache directories and leaves the directories in place" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    var uuidGenerator = try TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var testContext: TestTaskContext = undefined;
    try testContext.init(allocator, uuidGenerator.uuidGenerator());
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    const configDir = try std.fs.path.join(allocator, &.{ tempDir, "config" });
    defer allocator.free(configDir);
    const cacheDir = try std.fs.path.join(allocator, &.{ tempDir, "cache" });
    defer allocator.free(cacheDir);
    try writeTestFile(allocator, io, configDir, "databases.toml", "databases = []");
    try writeTestFile(allocator, io, configDir, "config.toml", "theme: dark\n");
    try writeTestFile(allocator, io, cacheDir, "hashes.dat", "hashes");
    try useDirectories(configDir, cacheDir);

    const result_parsed = try run(allocator, io, log, &testContext);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    const configEntries = try node_utils.node_fs.readdir(allocator, io, configDir);
    defer node_utils.node_fs.deinitReaddir(allocator, configEntries);
    try std.testing.expectEqual(@as(usize, 0), configEntries.len);
    const cacheEntries = try node_utils.node_fs.readdir(allocator, io, cacheDir);
    defer node_utils.node_fs.deinitReaddir(allocator, cacheEntries);
    try std.testing.expectEqual(@as(usize, 0), cacheEntries.len);
    try std.testing.expectEqual(@as(u64, 3), result.entriesRemoved);
    try std.testing.expectEqual(@as(usize, 2), result.directoriesCleared.len);
    try std.testing.expectEqualStrings(configDir, result.directoriesCleared[0]);
    try std.testing.expectEqualStrings(cacheDir, result.directoriesCleared[1]);
}

test "removes nested directory trees" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    var uuidGenerator = try TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var testContext: TestTaskContext = undefined;
    try testContext.init(allocator, uuidGenerator.uuidGenerator());
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    const configDir = try std.fs.path.join(allocator, &.{ tempDir, "config" });
    defer allocator.free(configDir);
    const cacheDir = try std.fs.path.join(allocator, &.{ tempDir, "cache" });
    defer allocator.free(cacheDir);
    try std.Io.Dir.cwd().createDirPath(io, cacheDir);
    const bsonDir = try std.fs.path.join(allocator, &.{ configDir, "a-database", ".db", "bson" });
    defer allocator.free(bsonDir);
    try writeTestFile(allocator, io, bsonDir, "metadata.bson", "bytes");
    try useDirectories(configDir, cacheDir);

    const result_parsed = try run(allocator, io, log, &testContext);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    const configEntries = try node_utils.node_fs.readdir(allocator, io, configDir);
    defer node_utils.node_fs.deinitReaddir(allocator, configEntries);
    try std.testing.expectEqual(@as(usize, 0), configEntries.len);
    try std.testing.expectEqual(@as(u64, 1), result.entriesRemoved);
}

test "leaves everything outside the two directories alone" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    var uuidGenerator = try TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var testContext: TestTaskContext = undefined;
    try testContext.init(allocator, uuidGenerator.uuidGenerator());
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    const configDir = try std.fs.path.join(allocator, &.{ tempDir, "config" });
    defer allocator.free(configDir);
    const cacheDir = try std.fs.path.join(allocator, &.{ tempDir, "cache" });
    defer allocator.free(cacheDir);
    const photosDir = try std.fs.path.join(allocator, &.{ tempDir, "photos" });
    defer allocator.free(photosDir);
    try std.Io.Dir.cwd().createDirPath(io, cacheDir);
    try writeTestFile(allocator, io, configDir, "databases.toml", "databases = []");
    try writeTestFile(allocator, io, photosDir, "holiday.jpg", "a photo nobody may delete");
    try useDirectories(configDir, cacheDir);

    const result_parsed = try run(allocator, io, log, &testContext);
    result_parsed.deinit();

    const photoPath = try std.fs.path.join(allocator, &.{ photosDir, "holiday.jpg" });
    defer allocator.free(photoPath);
    try std.testing.expect(node_utils.fs.pathExists(io, photoPath));
}

test "empties one directory once when the config and the cache are the same place" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    var uuidGenerator = try TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var testContext: TestTaskContext = undefined;
    try testContext.init(allocator, uuidGenerator.uuidGenerator());
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    // The device case: getConfigDir() and getCacheDir() both answer the app's storage sandbox
    // root, so the same directory is named twice and must be emptied and counted once.
    const sandboxDir = try std.fs.path.join(allocator, &.{ tempDir, "sandbox" });
    defer allocator.free(sandboxDir);
    try writeTestFile(allocator, io, sandboxDir, "databases.toml", "databases = []");
    const photosSubdir = try std.fs.path.join(allocator, &.{ sandboxDir, "my-photos" });
    defer allocator.free(photosSubdir);
    try std.Io.Dir.cwd().createDirPath(io, photosSubdir);
    try useDirectories(sandboxDir, sandboxDir);

    const result_parsed = try run(allocator, io, log, &testContext);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    const sandboxEntries = try node_utils.node_fs.readdir(allocator, io, sandboxDir);
    defer node_utils.node_fs.deinitReaddir(allocator, sandboxEntries);
    try std.testing.expectEqual(@as(usize, 0), sandboxEntries.len);
    try std.testing.expectEqual(@as(u64, 2), result.entriesRemoved);
    try std.testing.expectEqual(@as(usize, 1), result.directoriesCleared.len);
    try std.testing.expectEqualStrings(sandboxDir, result.directoriesCleared[0]);
}

test "succeeds when the directories do not exist yet" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    var uuidGenerator = try TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);
    var testContext: TestTaskContext = undefined;
    try testContext.init(allocator, uuidGenerator.uuidGenerator());
    defer testContext.deinit();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    const neverWrittenConfig = try std.fs.path.join(allocator, &.{ tempDir, "never-written-config" });
    defer allocator.free(neverWrittenConfig);
    const neverWrittenCache = try std.fs.path.join(allocator, &.{ tempDir, "never-written-cache" });
    defer allocator.free(neverWrittenCache);
    try useDirectories(neverWrittenConfig, neverWrittenCache);

    const result_parsed = try run(allocator, io, log, &testContext);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(u64, 0), result.entriesRemoved);
}

test "empties a mobile's data directory as well, where the databases are, when it is neither the config nor the cache directory" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    // The iOS case: the config and cache directories are not the data directory the databases are made in.
    const configDir = try std.fs.path.join(allocator, &.{ tempDir, "config" });
    defer allocator.free(configDir);
    const cacheDir = try std.fs.path.join(allocator, &.{ tempDir, "cache" });
    defer allocator.free(cacheDir);
    const dataDir = try std.fs.path.join(allocator, &.{ tempDir, "Application Support", "the.app.id" });
    defer allocator.free(dataDir);
    try writeTestFile(allocator, io, configDir, "databases.toml", "databases = []");
    try std.Io.Dir.cwd().createDirPath(io, cacheDir);
    const filesDbDir = try std.fs.path.join(allocator, &.{ dataDir, "test-db", ".db" });
    defer allocator.free(filesDbDir);
    try writeTestFile(allocator, io, filesDbDir, "files.dat", "bytes");
    try useDirectories(configDir, cacheDir);

    const result = try resetAppStorage(allocator, io, dataDir, .{ .configPath = "", .statePath = "" });
    defer {
        for (result.directoriesCleared) |directoryPath| {
            allocator.free(directoryPath);
        }
        allocator.free(result.directoriesCleared);
    }

    const configEntries = try node_utils.node_fs.readdir(allocator, io, configDir);
    defer node_utils.node_fs.deinitReaddir(allocator, configEntries);
    try std.testing.expectEqual(@as(usize, 0), configEntries.len);
    const dataEntries = try node_utils.node_fs.readdir(allocator, io, dataDir);
    defer node_utils.node_fs.deinitReaddir(allocator, dataEntries);
    try std.testing.expectEqual(@as(usize, 0), dataEntries.len);
    try std.testing.expectEqual(@as(u64, 2), result.entriesRemoved);
    try std.testing.expectEqual(@as(usize, 3), result.directoriesCleared.len);
    try std.testing.expectEqualStrings(dataDir, result.directoriesCleared[2]);
}

test "empties a mobile's data directory once when the cache directory is the same place" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const saved = try SavedDirectories.save(allocator);
    defer saved.deinit(allocator);
    defer saved.restore();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "reset-app-storage-worker");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    // The Android case: the cache directory is the home directory, which is the data directory.
    const configDir = try std.fs.path.join(allocator, &.{ tempDir, "config" });
    defer allocator.free(configDir);
    const sandboxDir = try std.fs.path.join(allocator, &.{ tempDir, "sandbox" });
    defer allocator.free(sandboxDir);
    try std.Io.Dir.cwd().createDirPath(io, configDir);
    const testDbDir = try std.fs.path.join(allocator, &.{ sandboxDir, "test-db" });
    defer allocator.free(testDbDir);
    try writeTestFile(allocator, io, testDbDir, "files.dat", "bytes");
    try useDirectories(configDir, sandboxDir);

    const result = try resetAppStorage(allocator, io, sandboxDir, .{ .configPath = "", .statePath = "" });
    defer {
        for (result.directoriesCleared) |directoryPath| {
            allocator.free(directoryPath);
        }
        allocator.free(result.directoriesCleared);
    }

    const sandboxEntries = try node_utils.node_fs.readdir(allocator, io, sandboxDir);
    defer node_utils.node_fs.deinitReaddir(allocator, sandboxEntries);
    try std.testing.expectEqual(@as(usize, 0), sandboxEntries.len);
    try std.testing.expectEqual(@as(u64, 1), result.entriesRemoved);
    try std.testing.expectEqual(@as(usize, 2), result.directoriesCleared.len);
}
