const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const recording_task_context = @import("recording-task-context.zig");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const createAutoImportScanner = node_api.create_auto_import_scanner.createAutoImportScanner;
const IAutoImportScannerProgress = node_api.auto_import_scanner.IAutoImportScannerProgress;
const HashCache = node_api.hash_cache.HashCache;
const IScannedImportFile = node_api.import_scanner.IScannedImportFile;
const ScannerState = node_api.file_scanner.ScannerState;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const createMediaFileDatabase = node_api.media_file_database.createMediaFileDatabase;
const createDatabase = node_api.media_file_database.createDatabase;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const path = node_utils.path;
const Sha256 = std.crypto.hash.sha2.Sha256;
const storage_factory = @import("storage-zig").storage_factory;

//
// What decides whether a photo already in the database is copied and hashed a second time.
//
// This is the whole cost of a run over a library that has already been imported, on every platform:
// a watched folder on the desktop and the CLI, and the device photo library on a mobile. An item the
// cache answers for is never opened, so on a mobile it is never copied out of the library and never
// read back, and on the desktop it is never read or hashed.
//
// The tests drive a real folder source and a real hash cache, because the question they are asking
// is whether the identity the import writes into the cache is one a later listing produces again.
// The metadata collection is a real one too, holding the assets the test says the database holds.
//

//
// Nothing listening.
//
fn ignoreScannerProgress(context: ?*anyopaque, _: std.Io, _: @import("ziggy").timers.Timers, _: ILog, progress: IAutoImportScannerProgress) void {
    _ = context;
    _ = progress;
}

//
// Nothing listening.
//
fn ignoreScanProgress(context: ?*anyopaque, _: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
    _ = context;
    _ = currentlyScanning;
    _ = state;
}

//
//
// Gathers what a scan pushes.
//
const Pushed = struct {
    // Allocates the copies.
    allocator: std.mem.Allocator,

    // What was pushed.
    files: std.ArrayList(IScannedImportFile) = .empty,

    //
    // Records one file.
    //
    fn visit(context: ?*anyopaque, _: ILog, result: IScannedImportFile) anyerror!void {
        const self: *Pushed = @ptrCast(@alignCast(context.?));
        var copy = result;
        copy.filePath = try self.allocator.dupe(u8, result.filePath);
        copy.logicalPath = try self.allocator.dupe(u8, result.logicalPath);
        if (result.cacheIdentity) |identity| {
            copy.cacheIdentity = .{
                .key = try self.allocator.dupe(u8, identity.key),
                .length = identity.length,
                .lastModified = identity.lastModified,
            };
        }
        try self.files.append(self.allocator, copy);
    }

    //
    // Frees the copies of every file pushed and the list of them.
    //
    fn deinit(self: *Pushed) void {
        for (self.files.items) |file| {
            self.allocator.free(file.filePath);
            self.allocator.free(file.logicalPath);
            if (file.cacheIdentity) |identity| {
                self.allocator.free(identity.key);
            }
        }
        self.files.deinit(self.allocator);
    }
};

//
// The state each test starts from.
//
const ScannerTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.


    // The directory of the test.
    tempDir: []const u8,

    // The watched folder.
    watchedDir: []const u8,

    // The one photo in it.
    photoPath: []const u8,

    // The hash cache the scanner asks.
    hashCache: HashCache,

    // The database the scanner asks when the cache knows a hash but not where it landed.
    database: node_api.media_file_database.IMediaFileDatabase,

    // The storage of the database, freed by deinit.
    created: storage_factory.ICreateStorageResult,

    // Generates ids.
    uuidGenerator: TestUuidGenerator,

    // Provides the time.
    timestampProvider: TestTimestampProvider,

    // The task the scanner runs in.
    context: RecordingTaskContext,

    // The id and hash strings the database's in-memory records point into, freed by deinit.
    recordStrings: std.ArrayList([]const u8),

    //
    // Makes the folder with one photo in it, an empty hash cache and an empty database.
    //
    fn init(self: *ScannerTest, log: ILog) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);

        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "create-auto-import-scanner");
        self.watchedDir = try path.join(allocator, &.{ self.tempDir, "watched" });
        self.recordStrings = .empty;
        try std.Io.Dir.cwd().createDirPath(io, self.watchedDir);

        self.photoPath = try path.join(allocator, &.{ self.watchedDir, "photo.jpg" });
        try test_files.writeFile(io, self.photoPath, "the contents of a photo");

        const hashCacheDir = try path.join(allocator, &.{ self.tempDir, "hash-cache" });
        defer allocator.free(hashCacheDir);
        self.hashCache = try HashCache.init(allocator, hashCacheDir, false);
        _ = try self.hashCache.load(allocator, io, log);

        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        const databaseDir = try path.join(allocator, &.{ self.tempDir, "database" });
        defer allocator.free(databaseDir);
        self.created = try createDatabaseStorage(allocator, io, databaseDir);
        self.database = try createMediaFileDatabase(allocator, self.created.storage, self.uuidGenerator.uuidGenerator(), self.timestampProvider.timestampProvider());
        try createDatabase(allocator, io, log, self.created.storage, self.created.rawStorage, self.uuidGenerator.uuidGenerator(), self.database.metadataCollection, null);
        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *ScannerTest, log: ILog) void {
        self.database.deinit();
        self.created.deinit(std.testing.allocator);
        self.hashCache.deinit(std.testing.allocator);
        self.context.deinit();
        self.uuidGenerator.deinit(std.testing.allocator);
        for (self.recordStrings.items) |text| {
            std.testing.allocator.free(text);
        }
        self.recordStrings.deinit(std.testing.allocator);
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.watchedDir);
        std.testing.allocator.free(self.photoPath);
        self.test_env.deinit(log);
    }

    //
    // Records that the database holds an asset with the given content hash, and commits it.
    //
    fn addAsset(self: *ScannerTest, log: ILog, assetId: []const u8, contentHash: []const u8) !void {
        try self.insertAsset(log, assetId, contentHash);
        try self.database.bsonDatabase.commit(std.testing.io, log);
    }

    //
    // Puts an asset with the given content hash in the database, without committing it.
    //
    fn insertAsset(self: *ScannerTest, log: ILog, assetId: []const u8, contentHash: []const u8) !void {
        const allocator = std.testing.allocator;
        // The collection keeps the strings it is given, so they live until the test's database is freed.
        const ownedId = try allocator.dupe(u8, assetId);
        try self.recordStrings.append(allocator, ownedId);
        const ownedHash = try allocator.dupe(u8, contentHash);
        try self.recordStrings.append(allocator, ownedHash);
        var record = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "_id",
                .value = .{ .string = ownedId },
            },
            .{
                .key = "hash",
                .value = .{ .string = ownedHash },
            },
        });
        defer record.deinitFields(allocator);
        try self.database.metadataCollection.insertOne(std.testing.io, log, &record, null);
    }

    //
    // Runs one pass over the watched folder and returns the files it pushed at the import.
    //
    // A file that is pushed is one the run is about to open, read and hash. An empty list is a run
    // that recognised everything it saw and did none of that.
    //
    fn runOnePass(self: *ScannerTest, log: ILog) !Pushed {
        const allocator = std.testing.allocator;
        var options: std.json.ObjectMap = .empty;
        try options.put(allocator, "auto", .{ .bool = true });
        var sources: std.json.Array = .init(allocator);
        var folder: std.json.ObjectMap = .empty;
        try folder.put(allocator, "type", .{ .string = "folder" });
        try folder.put(allocator, "path", .{ .string = self.watchedDir });
        try folder.put(allocator, "recurse", .{ .bool = true });
        try sources.append(.{ .object = folder });
        try options.put(allocator, "sources", .{ .array = sources });
        var optionsValue: std.json.Value = .{ .object = options };
        defer test_environment.freeBuiltContainers(allocator, &optionsValue);

        const scanner = try createAutoImportScanner(allocator, .{
            .importOptions = optionsValue,
            .storage = self.database.assetStorage,
            .metadataCollection = self.database.metadataCollection,
            .localHashCache = &self.hashCache,
            .sessionTempDir = self.tempDir,
            .services = self.context.services(log),
            .nativeCaller = null,
            .onProgress = .{
                .context = null,
                .function = ignoreScannerProgress,
            },
        });

        defer {
            scanner.deinit(allocator);
            allocator.destroy(scanner);
        }
        var pushed: Pushed = .{
            .allocator = allocator,
        };
        try scanner.scan(allocator, std.testing.io, log, test_timers.timers(), .{
            .context = &pushed,
            .function = Pushed.visit,
        }, .{
            .context = null,
            .function = ignoreScanProgress,
        });
        return pushed;
    }

    //
    // What the folder listing reports about the photo, which is what the import records against it.
    //
    fn photoIdentity(self: *ScannerTest) !node_api.hash_cache.IHashToCache {
        const stat = try std.Io.Dir.cwd().statFile(std.testing.io, self.photoPath, .{});
        return .{
            .hash = "",
            .length = stat.size,
            .lastModified = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        };
    }

    //
    // Records the photo in the cache the way a finished import does: the content hash under the
    // identity the listing reports, and the id the asset was given in the database.
    //
    fn recordAsImported(self: *ScannerTest, assetId: []const u8) !void {
        var identity = try self.photoIdentity();
        const contentHash = photoHash();
        identity.hash = &contentHash;
        try self.hashCache.addSourceHash(std.testing.allocator, self.photoPath, identity);
        _ = try self.hashCache.setAssetId(std.testing.allocator, self.photoPath, assetId);
    }
};

//
// Makes the storage of a database directory.
//
fn createDatabaseStorage(allocator: std.mem.Allocator, io: std.Io, databaseDir: []const u8) !storage_factory.ICreateStorageResult {
    return storage_factory.createStorage(allocator, io, "", databaseDir, null, null);
}

//
// The content hash of the photo.
//
fn photoHash() [32]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash("the contents of a photo", &digest, .{});
    return digest;
}

test "a photo nothing is known about is pushed to the import" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();

    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    try std.testing.expectEqualStrings(context.photoPath, pushed.files.items[0].filePath);
}

test "a photo with an asset id recorded against it is never pushed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // Nothing is read at all here: not the file, not the database. This is the state a library
    // that has already been imported is in, and it is why such a run costs almost nothing.
    try context.recordAsImported("asset-1");

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();
    try std.testing.expectEqual(@as(usize, 0), pushed.files.items.len);
}

test "a photo the cache knows the hash of, but not where it landed, is looked up in the database" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // An earlier run hashed it but was stopped before it recorded where it went. The database is
    // asked for that hash, exactly as the import itself would. (The id is a UUID, because the database is a
    // real one and it takes only UUIDs.)
    var identity = try context.photoIdentity();
    const contentHash = photoHash();
    identity.hash = &contentHash;
    try context.hashCache.addSourceHash(std.testing.allocator, context.photoPath, identity);
    try context.addAsset(log, "a1b2c3d4-e5f6-4890-abcd-ef1234567890", &std.fmt.bytesToHex(contentHash, .lower));

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();
    try std.testing.expectEqual(@as(usize, 0), pushed.files.items.len);

    // And the answer is recorded, so the database is not asked a second time.
    var entry = (try context.hashCache.getHash(allocator, context.photoPath)).?;
    defer entry.deinit(allocator);
    try std.testing.expectEqualStrings("a1b2c3d4-e5f6-4890-abcd-ef1234567890", entry.assetId.?);
}

test "a photo the cache has hashed that the database does not hold is pushed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    var identity = try context.photoIdentity();
    const contentHash = photoHash();
    identity.hash = &contentHash;
    try context.hashCache.addSourceHash(std.testing.allocator, context.photoPath, identity);

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();
    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    try std.testing.expectEqualStrings(context.photoPath, pushed.files.items[0].filePath);
}

test "a photo whose size no longer matches is pushed, however well known its identity is" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    try context.recordAsImported("asset-1");
    try test_files.writeFile(std.testing.io, context.photoPath, "the contents of a photo, edited and now longer");

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();
    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    try std.testing.expectEqualStrings(context.photoPath, pushed.files.items[0].filePath);
}

test "a photo whose modified time no longer matches is pushed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const io = std.testing.io;
    // The same bytes at a different time. A photo library is free to hand a deleted item's
    // identity to a new one, so an entry is only believed when all three parts agree.
    try context.recordAsImported("asset-1");
    const stat = try std.Io.Dir.cwd().statFile(io, context.photoPath, .{});
    const movedOn: std.Io.Timestamp = .{ .nanoseconds = stat.mtime.nanoseconds + 60000 * std.time.ns_per_ms };
    // Set through the open file, like libuv's utimes on Windows: Zig 0.16 panics in Dir.setTimestamps
    // on Windows ("TODO implement dirSetTimestamps windows"), while File.setTimestamps is implemented.
    const photoFile = try std.Io.Dir.cwd().openFile(io, context.photoPath, .{ .mode = .write_only });
    defer photoFile.close(io);
    try photoFile.setTimestamps(io, .{
        .access_timestamp = .{ .new = movedOn },
        .modify_timestamp = .{ .new = movedOn },
    });

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();
    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    try std.testing.expectEqualStrings(context.photoPath, pushed.files.items[0].filePath);
}

test "what the import records is an identity the next listing produces again" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    // The whole thing rests on this. The identity written into the cache when a photo is imported
    // has to be the one a later listing of the same source reports, or the lookup can never
    // match and every photo is copied and hashed again on every run.
    var pushed = try context.runOnePass(log);
    defer pushed.deinit();

    const identity = try context.photoIdentity();
    try std.testing.expectEqualStrings(context.photoPath, pushed.files.items[0].cacheIdentity.?.key);
    try std.testing.expectEqual(identity.length, pushed.files.items[0].cacheIdentity.?.length);
    try std.testing.expectEqual(identity.lastModified, pushed.files.items[0].cacheIdentity.?.lastModified);
}

test "an automatic import with no sources is refused rather than run over nothing" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    var options: std.json.ObjectMap = .empty;
    try options.put(allocator, "auto", .{ .bool = true });
    try options.put(allocator, "sources", .{ .array = .init(allocator) });
    var optionsValue: std.json.Value = .{ .object = options };
    defer test_environment.freeBuiltContainers(allocator, &optionsValue);

    try std.testing.expectError(error.Thrown, createAutoImportScanner(allocator, .{
        .importOptions = optionsValue,
        .storage = context.database.assetStorage,
        .metadataCollection = context.database.metadataCollection,
        .localHashCache = &context.hashCache,
        .sessionTempDir = context.tempDir,
        .services = context.context.services(log),
        .nativeCaller = null,
        .onProgress = .{
            .context = null,
            .function = ignoreScannerProgress,
        },
    }));
    try std.testing.expectEqualStrings("Automatic import was started with no sources configured. Nothing would be imported.", utils.errors.lastErrorMessage());
}

test "entries of photos no longer in the source are dropped from the cache after a walk" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const allocator = std.testing.allocator;

    // A photo imported from the folder that has since been deleted from it, and a manual import from elsewhere.
    const gonePath = try path.join(allocator, &.{ context.watchedDir, "gone.jpg" });
    defer allocator.free(gonePath);
    var identity = try context.photoIdentity();
    const contentHash = photoHash();
    identity.hash = &contentHash;
    try context.hashCache.addSourceHash(std.testing.allocator, gonePath, identity);
    const manualPath = try path.join(allocator, &.{ context.tempDir, "manual.jpg" });
    defer allocator.free(manualPath);
    try context.hashCache.addHash(std.testing.allocator, manualPath, identity);

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();

    const goneEntry = try context.hashCache.getHash(allocator, gonePath);
    if (goneEntry) |entry| {
        var ownedEntry = entry;
        ownedEntry.deinit(allocator);
    }
    try std.testing.expect(goneEntry == null);
    var manualEntry = (try context.hashCache.getHash(allocator, manualPath)).?;
    defer manualEntry.deinit(allocator);
    try std.testing.expect(manualEntry.hash.len == 32);
}

test "the cache is saved every hundred photos the database is asked about" {
    const log = utils.mute_log.MuteLog.init();
    var context: ScannerTest = undefined;
    try context.init(log);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // A hundred photos an earlier run hashed without recording where they went, all of them in the database.
    for (0..100) |index| {
        const photoName = try std.fmt.allocPrint(allocator, "batch-{d:0>3}.jpg", .{index});
        defer allocator.free(photoName);
        const photoPath = try path.join(allocator, &.{ context.watchedDir, photoName });
        defer allocator.free(photoPath);
        const contents = try std.fmt.allocPrint(allocator, "photo number {d}", .{index});
        defer allocator.free(contents);
        try test_files.writeFile(io, photoPath, contents);
        const stat = try std.Io.Dir.cwd().statFile(io, photoPath, .{});
        var digest: [32]u8 = undefined;
        Sha256.hash(contents, &digest, .{});
        try context.hashCache.addSourceHash(std.testing.allocator, photoPath, .{
            .hash = &digest,
            .length = stat.size,
            .lastModified = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        });
        // (The record keeps the hex it is given, so it gets a copy of its own.)
        const assetId = try std.fmt.allocPrint(allocator, "a1b2c3d4-e5f6-4890-abcd-ef1234567{d:0>3}", .{index});
        defer allocator.free(assetId);
        const contentHash = try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        defer allocator.free(contentHash);
        try context.insertAsset(log, assetId, contentHash);
    }
    try context.database.bsonDatabase.commit(io, log);

    var pushed = try context.runOnePass(log);
    defer pushed.deinit();

    // Only the original photo is new; the hundredth answer saved the cache, so a fresh load sees the asset ids.
    try std.testing.expectEqual(@as(usize, 1), pushed.files.items.len);
    const reloadedCacheDir = try path.join(allocator, &.{ context.tempDir, "hash-cache" });
    defer allocator.free(reloadedCacheDir);
    var reloaded = try HashCache.init(allocator, reloadedCacheDir, true);
    defer reloaded.deinit(allocator);
    try std.testing.expect(try reloaded.load(allocator, io, log));
    try std.testing.expect(reloaded.getEntryCount() >= 100);
    const first = try path.join(allocator, &.{ context.watchedDir, "batch-000.jpg" });
    defer allocator.free(first);
    var firstEntry = (try reloaded.getHash(allocator, first)).?;
    defer firstEntry.deinit(allocator);
    try std.testing.expectEqualStrings("a1b2c3d4-e5f6-4890-abcd-ef1234567000", firstEntry.assetId.?);
}
