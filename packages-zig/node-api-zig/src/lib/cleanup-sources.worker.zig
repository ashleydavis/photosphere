const std = @import("std");
const builtin = @import("builtin");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const storage_zig = @import("storage-zig");
const bdb = @import("bdb-zig");
const resolve_storage_credentials = @import("resolve-storage-credentials.zig");
const hash_cache = @import("hash-cache.zig");
const media_source = @import("media-source.zig");
const media_source_registry = @import("media-source-registry.zig");
const create_auto_import_scanner = @import("create-auto-import-scanner.zig");
const errors = utils.errors;
const swallowError = utils.swallow_error.swallowError;
const path = node_utils.path;
const ensureDir = node_utils.fs.ensureDir;
const remove = node_utils.fs.remove;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const normaliseAutoImportSettings = api.auto_import_settings.normaliseAutoImportSettings;
const runSourceCleanup = api.source_cleanup.runSourceCleanup;
const createStorage = storage_zig.storage_factory.createStorage;
const database_base_dir = @import("database-base-dir.zig");
const loadEncryptionKeysFromPem = @import("encryption-zig").key_utils.loadEncryptionKeysFromPem;
const BsonDatabase = bdb.database.BsonDatabase;
const IBsonCollection = bdb.collection.IBsonCollection;
const resolveStorageCredentials = resolve_storage_credentials.resolveStorageCredentials;
const getHashCacheDir = hash_cache.getHashCacheDir;
const HashCache = hash_cache.HashCache;
const IMediaItem = media_source.IMediaItem;
const buildMediaSource = media_source_registry.buildMediaSource;
const IAutoImportSource = api.auto_import_settings.IAutoImportSource;
const foldersAsSources = api.auto_import.foldersAsSources;
const getDefaultPhotoFolders = node_utils.photo_folders.getDefaultPhotoFolders;

//
// Deleting the photos a device still holds that the database already has.
//
// This used to happen inside automatic import, on whatever one batch had just confirmed. That tied
// the number of deletions per request to the size of an import batch, and on a mobile every request
// raises a system confirmation dialog, so the user was asked once per handful of photos. It is now
// its own operation, run when the user asks for it: one walk, one set of dialogs, at a moment they
// chose.
//
// It answers its own question rather than being told what to delete. For each item the device still
// holds it asks the hash cache what that photo hashes to, and the database whether it holds that
// hash. Nothing is deleted on the strength of an import having reported success: the database
// saying it holds the content is the only thing that counts.
//
// What it cannot see: a photo imported on another device and synced into this database. This device
// never hashed it, so the cache has no entry for it, and finding out would mean copying and hashing
// every photo in the library, which is the cost automatic import exists to avoid. Such a photo is
// left on the device.
//

//
// How many source files are deleted per request.
//
// Batched because Android and iOS both put a system confirmation in front of deleting media the app
// does not own, and one dialog per photo would be unusable. Whether one request can carry every
// pending item, and what the real ceiling is on each platform, has not been established: this is
// the number that was already here.
//
pub const SOURCE_CLEANUP_BATCH_SIZE = 50;

//
// How many items are read from the source per page while looking for what to delete.
//
pub const CLEANUP_PAGE_SIZE = 50;

//
// Payload for the cleanup-sources task.
// (The settings are kept as the raw JSON they were queued as, because the sources in them are told apart by their
// "type" field, which std.json cannot parse into a tagged union; normaliseAutoImportSettings reads them.)
//
pub const ICleanupSourcesData = struct {
    // Identifies the database to check against, and its optional encryption key.
    storageDescriptor: IDatabaseDescriptor,

    // Where to look for photos to delete: the same sources automatic import watches.
    settings: std.json.Value,

    // When true, nothing is deleted and the result says what would have been. This is what the
    // button uses to show a count before the user commits to anything.
    dryRun: bool,
};

//
// What a cleanup run did.
//
pub const ICleanupSourcesResult = struct {
    // How many items the source was asked about.
    considered: u64,

    // The source ids that are in the database and can go.
    deletableSourceIds: []const []const u8,

    // The source ids that were actually deleted. Empty for a dry run.
    deletedSourceIds: []const []const u8,

    // The source ids the device refused or failed to delete.
    failedSourceIds: []const []const u8,
};

//
// The operation that removes the session temp directory, passed to swallowError.
//
const RemoveSessionTempDirOperation = struct {
    // The directory to remove.
    dirPath: []const u8,

    //
    // Removes the directory.
    //
    pub fn run(self: *RemoveSessionTempDirOperation, io: std.Io, _: ILog) !void {
        try remove(io, self.dirPath);
    }
};

//
// Whether the database holds the photo this item is, going by what this device recorded when it
// hashed it. All three parts of the entry have to agree, because a photo library may reuse the
// id of an item that has been deleted, and deleting the wrong photo is not recoverable.
//
fn isInTheDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, localHashCache: *HashCache, metadataCollection: *IBsonCollection, item: IMediaItem) !bool {
    var cacheEntry = try localHashCache.getHash(allocator, item.sourceId) orelse {
        return false;
    };
    defer cacheEntry.deinit(allocator);

    if (cacheEntry.length != item.size or cacheEntry.lastModified != item.createdAt) {
        return false;
    }

    // Asked of the database itself even when an asset id is recorded, because this deletes the
    // user's only copy of a photo. An id in the cache is good enough to skip an import; it is
    // not good enough to delete anything.
    const hashText = try std.fmt.allocPrint(allocator, "{x}", .{cacheEntry.hash});
    defer allocator.free(hashText);
    const hashIndex = try metadataCollection.sortIndex("hash", .asc);
    const existingRecords = try hashIndex.findByValue(io, log, .{
        .string = hashText,
    }, null);
    defer {
        for (@constCast(existingRecords)) |*record| {
            record.deinitFields(hashIndex.allocator);
        }
        hashIndex.allocator.free(existingRecords);
    }
    return existingRecords.len > 0;
}

//
// Where to look when the settings name no sources: the same places automatic import watches then, which is the whole photo
// library on a mobile and the operating system's photo folders on a desktop. No sources is the usual setup, so refusing it made
// the cleanup button fail for everyone who had not added a folder.
//
fn defaultSources(allocator: std.mem.Allocator, io: std.Io) ![]const IAutoImportSource {
    if (builtin.os.tag == .ios or builtin.abi.isAndroid()) {
        return &api.auto_import.WHOLE_LIBRARY_SOURCES;
    }
    const folderPaths = try getDefaultPhotoFolders(allocator, io);
    // The sources borrow the paths, so only the list is freed here.
    defer allocator.free(folderPaths);
    return foldersAsSources(allocator, folderPaths);
}

//
// Deletes the photos the device still holds that the database already has.
// (Zig: the task data and output are JSON values holding ICleanupSourcesData and ICleanupSourcesResult.)
//
pub fn cleanupSourcesHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = try std.json.parseFromValue(ICleanupSourcesData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    var settings = try normaliseAutoImportSettings(allocator, data.settings);
    defer allocator.free(settings.sources);
    var sourcesOwnPaths = false;
    if (settings.sources.len == 0) {
        settings.sources = try defaultSources(allocator, io);
        sourcesOwnPaths = true;
    }
    // The default sources own the paths they were built with; configured ones borrow theirs.
    defer if (sourcesOwnPaths) {
        for (settings.sources) |source| {
            switch (source) {
                .folder => |folder| allocator.free(folder.path),
                .@"device-album" => |album| allocator.free(album.albumId),
            }
        }
    };
    if (settings.sources.len == 0) {
        return errors.throwError("Cleanup was asked to run with no sources configured, and this device has no photo folders to look in instead. There is nowhere to look.", .{});
    }

    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    const sessionId = try services.task.worker.uuid_generator.generate(allocator, io);
    defer allocator.free(sessionId);
    const sessionTempDir = try path.join(allocator, &.{ processTmpDir, "photosphere", sessionId });
    defer allocator.free(sessionTempDir);
    try ensureDir(io, sessionTempDir);

    const credentials = try resolveStorageCredentials(allocator, io, log, data.storageDescriptor.databasePath, data.storageDescriptor.encryptionKey, null, native_caller);
    // Frees the geocoding key copied for this task, once the storage built from the credentials is done with them.
    defer credentials.deinit(allocator);
    var loadedKeys = try loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    // The storage keeps a copy of the keys, so the originals are freed last, after every use of the storage.
    defer loadedKeys.deinit(allocator);
    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);
    var created = try createStorage(allocator, io, base_dir, data.storageDescriptor.databasePath, credentials.s3Config, loadedKeys.options);
    // Frees the storage objects and key copies this result owns, and the S3 client.
    defer created.deinit(allocator);
    var bsonDatabase = try BsonDatabase.init(allocator, created.storage, ".db/bson", services.task.worker.uuid_generator, services.task.worker.timestamp_provider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer bsonDatabase.deinit();
    const metadataCollection = try bsonDatabase.collection("metadata");

    const hashCacheDir = try getHashCacheDir(allocator, data.storageDescriptor.databasePath);
    defer allocator.free(hashCacheDir);
    var localHashCache = try HashCache.init(allocator, hashCacheDir, true);
    defer localHashCache.deinit(allocator);
    _ = try localHashCache.load(allocator, io, log);

    const source = try buildMediaSource(allocator, settings.sources, .{
        .sessionTempDir = sessionTempDir,
        .uuidGenerator = services.task.worker.uuid_generator,
        .nativeCaller = native_caller,
    });
    // The source was built for this task, whatever its types, so it owns everything it holds.
    defer source.deinit(allocator);

    defer {
        var removeOperation: RemoveSessionTempDirOperation = .{
            .dirPath = sessionTempDir,
        };
        _ = swallowError(io, log, &removeOperation);
    }

    var deletableSourceIds: std.ArrayList([]const u8) = .empty;
    defer deletableSourceIds.deinit(allocator);
    var considered: u64 = 0;
    var cursor: ?[]const u8 = null;

    while (true) {
        const page = try source.listPage(allocator, io, log, cursor, CLEANUP_PAGE_SIZE);
        for (page.items) |item| {
            considered += 1;
            if (try isInTheDatabase(allocator, io, log, &localHashCache, metadataCollection, item)) {
                try deletableSourceIds.append(allocator, item.sourceId);
            }
        }
        cursor = page.nextCursor;
        if (cursor == null or services.isCancelled(io, allocator)) {
            break;
        }
    }

    if (data.dryRun or deletableSourceIds.items.len == 0) {
        const resultJson = try resultToJson(allocator, .{
            .considered = considered,
            .deletableSourceIds = deletableSourceIds.items,
            .deletedSourceIds = &.{},
            .failedSourceIds = &.{},
        });
        defer resultJson.deinit();
        return try std.json.Stringify.valueAlloc(allocator, resultJson.value, .{ .emit_null_optional_fields = false });
    }

    const cleanupResult = try runSourceCleanup(allocator, io, source, deletableSourceIds.items, SOURCE_CLEANUP_BATCH_SIZE);
    defer allocator.free(cleanupResult.deletedSourceIds);
    defer allocator.free(cleanupResult.failedSourceIds);
    if (cleanupResult.failedSourceIds.len > 0) {
        // Not retried: a source that refused once will refuse again, and looping would ask the
        // user the same question forever. Said out loud so the files are known to still be there.
        log.err(try std.fmt.allocPrint(allocator, "Cleanup could not delete {d} source file(s): {s}", .{ cleanupResult.failedSourceIds.len, try std.mem.join(allocator, ", ", cleanupResult.failedSourceIds) }));
    }

    const resultJson = try resultToJson(allocator, .{
        .considered = considered,
        .deletableSourceIds = deletableSourceIds.items,
        .deletedSourceIds = cleanupResult.deletedSourceIds,
        .failedSourceIds = cleanupResult.failedSourceIds,
    });
    defer resultJson.deinit();
    return try std.json.Stringify.valueAlloc(allocator, resultJson.value, .{ .emit_null_optional_fields = false });
}

//
// Converts the result to the JSON value returned as the task output.
//
fn resultToJson(allocator: std.mem.Allocator, result: ICleanupSourcesResult) !std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(allocator, result, .{});
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}
