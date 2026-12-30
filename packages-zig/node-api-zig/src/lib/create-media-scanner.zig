const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const api = @import("api-zig");
const bdb = @import("bdb-zig");
const storage_zig = @import("storage-zig");
const ziggy = @import("ziggy");
const media_scanner = @import("media-scanner.zig");
const hash_cache = @import("hash-cache.zig");
const media_source = @import("media-source.zig");
const folder_media_source = @import("folder-media-source.zig");
const device_media_source = @import("device-media-source.zig");
const errors = utils.errors;
const sleep = utils.sleep.sleep;
const swallowError = utils.swallow_error.swallowError;
const IImportSource = api.import_settings.IImportSource;
const IFolderImportSource = api.import_settings.IFolderImportSource;
const normaliseImportSettings = api.import_settings.normaliseImportSettings;
const ImportQueue = api.import_queue.ImportQueue;
const IBsonCollection = bdb.collection.IBsonCollection;
const IStorage = storage_zig.storage.IStorage;
const MediaScanner = media_scanner.MediaScanner;
const IMediaScannerProgress = media_scanner.IMediaScannerProgress;
const OnImportProgressFn = media_scanner.OnImportProgressFn;
const OnFileFailedFn = media_scanner.OnFileFailedFn;
const OnFileSkippedFn = media_scanner.OnFileSkippedFn;
const WaitForRoomFn = media_scanner.WaitForRoomFn;
const HashCache = hash_cache.HashCache;
const IMediaItem = media_source.IMediaItem;
const IMediaSource = media_source.IMediaSource;
const FolderMediaSource = folder_media_source.FolderMediaSource;
const DeviceMediaSource = device_media_source.DeviceMediaSource;
const Timers = ziggy.timers.Timers;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
pub const IMediaSourceOptions = struct {
    sessionTempDir: []const u8,
    uuidGenerator: IUuidGenerator,
    nativeCaller: ?utils.native_caller.INativeCaller,
};

//
// Builds the scanner that feeds an media import, and everything it needs from the database.
//
// This is the part of media import that needs storage, a database and a task context. The
// decisions are in MediaScanner, kept apart so they can be tested with no filesystem, no photo
// library and no clock.
//
// It used to be a task of its own (`import`), which ran a loop and started a separate
// `import-assets` task for every handful of photos the loop released. One import task fed by a
// scanner replaced both, which is what stopped the scan, the write lock and the hash cache being
// paid for per handful.
//

//
// Everything the factory needs to build a scanner.
// The import options are the raw JSON the import was queued with, which is what normaliseImportSettings reads.
//
pub const ICreateMediaScannerOptions = struct {
    // How the import runs.
    importOptions: std.json.Value,

    // The database's storage, for reading the merkle tree and the saved backfill position.
    storage: IStorage,

    // The database's asset records, for the one question the hash cache cannot answer on its own:
    // whether a file that has been hashed before is in this database.
    metadataCollection: *IBsonCollection,

    // The import's hash cache, already loaded. Shared with the import rather than loaded again,
    // because loading it reads and decodes the whole file.
    localHashCache: *HashCache,

    // Where the media source materialises its temporary copies.
    sessionTempDir: []const u8,

    // The task services, for cancellation.
    services: ziggy.task_runner.TaskServices,

    // The native caller of the task, for the media sources it builds.
    nativeCaller: ?utils.native_caller.INativeCaller,

    // Reports what the scanner is doing, so the user interface can show it.
    // Reports an item skipped because it was already imported.
    onFileSkipped: OnFileSkippedFn,

    // Reports an item that could not be opened.
    onFileFailed: OnFileFailedFn,

    // Waits until the import can take another file.
    waitForRoom: WaitForRoomFn,

    onProgress: OnImportProgressFn,
};

//
// The state the scanner's callbacks share.
//
const MediaScannerCallbacks = struct {
    // The options the scanner was built with.
    options: ICreateMediaScannerOptions,

    // How many asset ids this run has recorded in the cache, so the cache is saved every so often
    // rather than only at the end: a run that is killed part way still keeps most of what it learnt.
    cacheEntriesRecorded: u64,

    //
    // Answers whether an item is already in this database, without opening it.
    //
    // Three states, in the order they are cheapest to answer:
    //
    //  - An asset id recorded against the item means it is in the database. Nothing is read at all.
    //    A hard delete of that asset would make this wrong until the cache is cleared, which is a
    //    cost the user can undo with `psi hash-cache clear` and which no import path can produce:
    //    deleting an asset in Photosphere is a flag on the record, and the record and its hash stay.
    //  - A hash but no asset id means the item was hashed by an earlier run that did not get as far
    //    as recording where it landed. The database is asked for that hash, exactly as the import
    //    does, and the answer is recorded so it is not asked twice.
    //  - Nothing at all, or an entry whose size or created time no longer matches, means the item
    //    has to be opened, copied and hashed the long way. A photo library may reuse the id of a
    //    deleted item, so all three parts have to agree before an entry is believed.
    //
    fn onFileSkipped(context: ?*anyopaque, io: std.Io, log: ILog, item: IMediaItem) void {
        const self: *MediaScannerCallbacks = @ptrCast(@alignCast(context.?));
        self.options.onFileSkipped.function(self.options.onFileSkipped.context, io, log, item);
    }

    fn alreadyImportedContentHash(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, item: IMediaItem) anyerror!?[]const u8 {
        const self: *MediaScannerCallbacks = @ptrCast(@alignCast(context.?));
        const options = self.options;
        var cacheEntry = try options.localHashCache.getHash(allocator, item.sourceId) orelse {
            return null;
        };
        defer cacheEntry.deinit(allocator);

        if (cacheEntry.length != item.size or cacheEntry.lastModified != item.createdAt) {
            return null;
        }

        if (cacheEntry.assetId != null) {
            return try std.fmt.allocPrint(allocator, "{x}", .{cacheEntry.hash});
        }

        const contentHash = try std.fmt.allocPrint(allocator, "{x}", .{cacheEntry.hash});
        const hashIndex = try options.metadataCollection.sortIndex("hash", .asc);
        // The id-only lookup avoids decoding every record's fields and keeps no decoded leaf page in memory.
        const existingId = try hashIndex.findFirstRecordIdByStringValue(io, log, contentHash);
        defer if (existingId) |id| hashIndex.allocator.free(id);
        if (existingId == null) {
            allocator.free(contentHash);
            return null;
        }

        _ = try options.localHashCache.setAssetId(allocator, item.sourceId, existingId.?);
        self.cacheEntriesRecorded += 1;
        if (self.cacheEntriesRecorded % 100 == 0) {
            saveHashCacheSwallowed(allocator, options.localHashCache, io, log);
            options.metadataCollection.flushCaches();
        }

        return contentHash;
    }

    //
    // Drops what the cache knows about photos that are no longer on the device.
    //
    // Only entries filed under a source id are considered, and only those the walk did not see. A
    // file path that is not in the photo library is not a dead entry, it is a manual import, and
    // sweeping those would throw away the desktop's whole cache the first time media import
    // walked a folder.
    //
    fn onLibraryWalked(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, liveSourceIds: []const []const u8) anyerror!void {
        const self: *MediaScannerCallbacks = @ptrCast(@alignCast(context.?));
        const removed = try self.options.localHashCache.removeSourceEntriesNotIn(allocator, liveSourceIds);
        if (removed > 0) {
            const message = try std.fmt.allocPrint(allocator, "Media import dropped {d} hash cache entry/entries for items no longer in the source.", .{removed});
            defer allocator.free(message);
            log.info(message);
            saveHashCacheSwallowed(allocator, self.options.localHashCache, io, log);
        }
    }

    //
    // Answers whether the task this scanner runs inside has been cancelled.
    //
    fn isCancelled(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) bool {
        const self: *MediaScannerCallbacks = @ptrCast(@alignCast(context.?));
        self.options.services.handleMessages(io, allocator, null);
        return self.options.services.isCancelled();
    }

    //
    // Sleeps for a number of milliseconds.
    //
    fn sleepFor(context: ?*anyopaque, io: std.Io, milliseconds: u64) anyerror!void {
        _ = context;
        try sleep(io, milliseconds);
    }
};

//
// Saves the hash cache, swallowing any failure, for a save that must not fail the work that made the changes.
//
pub fn saveHashCacheSwallowed(allocator: std.mem.Allocator, cache: *HashCache, io: std.Io, log: ILog) void {
    cache.save(allocator, io, log) catch {};
}

//
// Saves the hash cache, retrying a failing save three times with the backoff retryOrLog uses, and logging the
// failure instead of throwing it.
//
pub fn saveHashCacheWithRetry(allocator: std.mem.Allocator, cache: *HashCache, io: std.Io, log: ILog, errorMessage: []const u8) void {
    var attempts_left: u32 = 3;
    var wait_time: u64 = 1000;
    while (attempts_left > 0) {
        attempts_left -= 1;
        cache.save(allocator, io, log) catch |err| {
            if (attempts_left >= 1) {
                log.exception("Operation failed, will retry.", err);
                sleep(io, wait_time) catch {};
                wait_time *= 2;
                continue;
            }
            log.exception(errorMessage, err);
            return;
        };
        return;
    }
}

//
// Builds the scanner for one media import.
// The scanner and its state are allocated with the allocator.
//
pub fn createMediaScanner(allocator: std.mem.Allocator, options: ICreateMediaScannerOptions) !*MediaScanner {
    const settings = try normaliseImportSettings(allocator, options.importOptions);
    defer allocator.free(settings.sources);
    if (settings.sources.len == 0) {
        return errors.throwError("Media import was started with no sources configured. Nothing would be imported.", .{});
    }

    // Every run reads the source from the beginning. Nothing is carried over from the last one, so
    // a photo that arrived since is found, and one already imported costs a hash cache lookup.
    const queue = try allocator.create(ImportQueue);
    queue.* = ImportQueue.init(allocator);

    const source = try mediaSourceFor(allocator, settings.sources, .{
        .sessionTempDir = options.sessionTempDir,
        .uuidGenerator = options.services.task.worker.uuid_generator,
        .nativeCaller = options.nativeCaller,
    });

    const callbacks = try allocator.create(MediaScannerCallbacks);
    callbacks.* = .{
        .options = options,
        .cacheEntriesRecorded = 0,
    };

    const scanner = try allocator.create(MediaScanner);
    scanner.* = MediaScanner.init(allocator, .{
        .source = source,
        .queue = queue,
        .isCancelled = .{
            .context = callbacks,
            .function = MediaScannerCallbacks.isCancelled,
        },
        .sleep = .{
            .context = callbacks,
            .function = MediaScannerCallbacks.sleepFor,
        },
        .sessionTempDir = options.sessionTempDir,
        .uuidGenerator = options.services.task.worker.uuid_generator,
        .alreadyImportedContentHash = .{
            .context = callbacks,
            .function = MediaScannerCallbacks.alreadyImportedContentHash,
        },
        .onFileSkipped = .{
            .context = callbacks,
            .function = MediaScannerCallbacks.onFileSkipped,
        },
        .onFileFailed = options.onFileFailed,
        .waitForRoom = options.waitForRoom,
        .onLibraryWalked = .{
            .context = callbacks,
            .function = MediaScannerCallbacks.onLibraryWalked,
        },
        .onProgress = options.onProgress,
    });
    scanner.ownedQueue = queue;
    scanner.ownedSource = source;
    scanner.ownedCallbacks = callbacks;
    scanner.freeOwnedCallbacks = freeCallbacks;
    return scanner;
}

//
// Frees the callbacks block the scanner was built with.
//
fn freeCallbacks(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const callbacks: *MediaScannerCallbacks = @ptrCast(@alignCast(ptr));
    allocator.destroy(callbacks);
}

//
// Creates the media source for the configured import sources. A program without a mobile native
// caller cannot read device albums, which is an error naming that.
//
pub fn mediaSourceFor(allocator: std.mem.Allocator, sources: []const IImportSource, options: IMediaSourceOptions) !IMediaSource {
    var folderCount: usize = 0;
    var deviceCount: usize = 0;
    for (sources) |source| {
        switch (source) {
            .folder => folderCount += 1,
            .@"device-album" => deviceCount += 1,
        }
    }
    if (folderCount > 0 and deviceCount > 0) {
        return errors.throwError("Media import cannot mix folder and device-album sources on one platform.", .{});
    }
    if (deviceCount > 0) {
        const nativeCaller = options.nativeCaller orelse {
            return errors.throwError("The device photo library can only be read in the Photosphere app on a mobile.", .{});
        };
        const source = try allocator.create(DeviceMediaSource);
        errdefer allocator.destroy(source);
        source.* = try DeviceMediaSource.init(allocator, sources, nativeCaller);
        return source.mediaSource();
    }
    const folders = try allocator.alloc(IFolderImportSource, sources.len);
    errdefer allocator.free(folders);
    for (sources, 0..) |source, index| {
        folders[index] = source.folder;
    }
    const folderMediaSource = try allocator.create(FolderMediaSource);
    folderMediaSource.* = FolderMediaSource.init(allocator, folders, options.sessionTempDir, options.uuidGenerator);
    return folderMediaSource.mediaSource();
}

//
// Creates the media scanner for a manual import: a fixed list of files and folders walked once
// through a folder media source.
//
pub fn createPathMediaScanner(allocator: std.mem.Allocator, paths: []const []const u8, sessionTempDir: []const u8, uuidGenerator: IUuidGenerator) !*MediaScanner {
    const queue = try allocator.create(ImportQueue);
    errdefer allocator.destroy(queue);
    queue.* = ImportQueue.init(allocator);
    const scanner = try allocator.create(MediaScanner);
    errdefer allocator.destroy(scanner);
    const folders = try allocator.alloc(IFolderImportSource, paths.len);
    errdefer allocator.free(folders);
    for (paths, 0..) |filePath, index| {
        folders[index] = .{ .path = filePath, .recurse = true };
    }
    const folderMediaSource = try allocator.create(FolderMediaSource);
    errdefer allocator.destroy(folderMediaSource);
    folderMediaSource.* = FolderMediaSource.init(allocator, folders, sessionTempDir, uuidGenerator);
    folderMediaSource.reportScanProgress = true;
    scanner.* = MediaScanner.init(allocator, .{
        .source = folderMediaSource.mediaSource(),
        .queue = queue,
        .isCancelled = .{ .context = null, .function = pathImportIsCancelled },
        .sleep = .{ .context = null, .function = pathImportSleep },
        .sessionTempDir = sessionTempDir,
        .uuidGenerator = uuidGenerator,
        .alreadyImportedContentHash = .{ .context = null, .function = pathImportAlreadyImportedContentHash },
        .onFileSkipped = .{ .context = null, .function = pathImportOnFileSkipped },
        .onFileFailed = .{ .context = null, .function = pathImportOnFileFailed },
        .waitForRoom = .{ .context = null, .function = pathImportWaitForRoom },
        .onLibraryWalked = .{ .context = null, .function = pathImportOnLibraryWalked },
        .onProgress = .{ .context = null, .function = pathImportOnProgress },
    });
    scanner.ownedQueue = queue;
    scanner.ownedSource = folderMediaSource.mediaSource();
    return scanner;
}

fn pathImportIsCancelled(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) bool {
    _ = context;
    _ = io;
    _ = allocator;
    return false;
}

fn pathImportSleep(context: ?*anyopaque, io: std.Io, milliseconds: u64) anyerror!void {
    _ = context;
    _ = io;
    _ = milliseconds;
}

fn pathImportAlreadyImportedContentHash(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, item: IMediaItem) anyerror!?[]const u8 {
    _ = context;
    _ = allocator;
    _ = io;
    _ = log;
    _ = item;
    return null;
}

fn pathImportOnLibraryWalked(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, liveSourceIds: []const []const u8) anyerror!void {
    _ = context;
    _ = allocator;
    _ = io;
    _ = log;
    _ = liveSourceIds;
}

fn pathImportOnFileSkipped(_: ?*anyopaque, _: std.Io, _: ILog, _: IMediaItem) void {}

//
// Logs a file that could not be opened.
//
fn pathImportOnFileFailed(_: ?*anyopaque, _: std.Io, log: ILog, _: IMediaItem, err: anyerror) void {
    log.exception("Failed to open a file to import", err);
}

//
// Returns at once, because the visitor of a path import is finished with each file when it returns.
//
fn pathImportWaitForRoom(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: Timers, _: ILog) void {}

fn pathImportOnProgress(context: ?*anyopaque, io: std.Io, timers: Timers, log: ILog, progress: IMediaScannerProgress) void {
    _ = context;
    _ = io;
    _ = timers;
    _ = log;
    _ = progress;
}
