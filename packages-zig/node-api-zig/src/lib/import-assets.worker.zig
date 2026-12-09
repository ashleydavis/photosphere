const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const Timers = ziggy.timers.Timers;
const TimerId = ziggy.timers.TimerId;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const storage_zig = @import("storage-zig");
const bdb = @import("bdb-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const serialization_zig = @import("serialization-zig");
const task_queue_zig = ziggy.task_queue;
const resolve_storage_credentials = @import("resolve-storage-credentials.zig");
const tree = @import("tree.zig");
const hash_cache = @import("hash-cache.zig");
const import_scanner = @import("import-scanner.zig");
const manual_import_scanner = @import("manual-import-scanner.zig");
const create_auto_import_scanner = @import("create-auto-import-scanner.zig");
const auto_import_scanner = @import("auto-import-scanner.zig");
const hash_file_worker = @import("hash-file.worker.zig");
const upload_asset_worker = @import("upload-asset.worker.zig");
const bson_json = @import("bson-json.zig");
const import_record_storage = @import("import-record-storage.zig");
const file_scanner = @import("file-scanner.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const retryOrLog = utils.retry_or_log.retryOrLog;
const sleep = utils.sleep.sleep;
const swallowError = utils.swallow_error.swallowError;
const path = node_utils.path;
const ensureDir = node_utils.fs.ensureDir;
const remove = node_utils.fs.remove;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const IAutoImportSource = api.auto_import_settings.IAutoImportSource;
const acquireWriteLock = api.write_lock.acquireWriteLock;
const releaseWriteLock = api.write_lock.releaseWriteLock;
const IImportedAsset = api.import_assets_types.IImportedAsset;
const ISkippedImport = api.import_assets_types.ISkippedImport;
const IImportAssetsResult = api.import_assets_types.IImportAssetsResult;
const IImportRecordEntry = api.import_record.IImportRecordEntry;
const ImportSource = api.import_record.ImportSource;
const createStorage = storage_zig.storage_factory.createStorage;
const database_base_dir = @import("database-base-dir.zig");
const loadEncryptionKeysFromPem = @import("encryption-zig").key_utils.loadEncryptionKeysFromPem;
const IStorage = storage_zig.storage.IStorage;
const BsonDatabase = bdb.database.BsonDatabase;
const IBsonCollection = bdb.collection.IBsonCollection;
const addItem = merkle_tree_zig.merkle_tree.addItem;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const BufferSet = merkle_tree_zig.buffer_set.BufferSet;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const TaskStatus = task_queue_zig.types.TaskStatus;
const ITaskResult = task_queue_zig.types.ITaskResult;
const IJobTag = task_queue_zig.types.IJobTag;
const resolveStorageCredentials = resolve_storage_credentials.resolveStorageCredentials;
const stampDatabaseModified = tree.stampDatabaseModified;
const getHashCacheDir = hash_cache.getHashCacheDir;
const HashCache = hash_cache.HashCache;
const IImportScanner = import_scanner.IImportScanner;
const IScannedImportFile = import_scanner.IScannedImportFile;
const ManualImportScanner = manual_import_scanner.ManualImportScanner;
const createAutoImportScanner = create_auto_import_scanner.createAutoImportScanner;
const saveHashCacheSwallowed = create_auto_import_scanner.saveHashCacheSwallowed;
const saveHashCacheWithRetry = create_auto_import_scanner.saveHashCacheWithRetry;
const IAutoImportScannerProgress = auto_import_scanner.IAutoImportScannerProgress;
const IHashFileData = hash_file_worker.IHashFileData;
const IHashFileResult = hash_file_worker.IHashFileResult;
const IUploadAssetData = upload_asset_worker.IUploadAssetData;
const IUploadAssetResult = upload_asset_worker.IUploadAssetResult;
const IAssetDatabaseData = upload_asset_worker.IAssetDatabaseData;
const decodeAssetRecord = upload_asset_worker.decodeAssetRecord;
const encodeAssetRecord = upload_asset_worker.encodeAssetRecord;
const recordImports = import_record_storage.recordImports;
const ScannerState = file_scanner.ScannerState;
const LoadMerkleTreeOperation = retry_operations.LoadMerkleTreeOperation;
const SaveMerkleTreeOperation = retry_operations.SaveMerkleTreeOperation;

//
// How many import record entries pile up before they are written out.
//
// One hundred, the same as the hash cache, and for the same reason: each flush is a full
// read-modify-write of one file, so flushing per file would make a long import mostly writing.
//
pub const IMPORT_RECORD_FLUSH_SIZE = 100;

//
// How many freshly hashed files pile up before the hash cache is written out.
//
pub const CACHE_FLUSH_SIZE = 100;

//
// How many finished assets pile up before they are written to the database as one batch.
//
// Every batch pays for a full database commit, and that commit costs more as the database grows:
// measured on a Pixel 6 it went from 6.4 seconds for the first batch to 10.2 seconds by the fifth,
// against an item count that did not change. So the cost is per commit and per database size, not
// per asset, and the way to reduce it is fewer commits.
//
// A hundred was measured over a seventy minute import of a real library rather than the ten minute
// passes the earlier numbers came from: 1,416 photos taken in against 1,061 for fifty, with commit
// falling from 51% of the import to 39%. Two hundred and fifty was tried at the same time and was
// ahead for seventy minutes before stopping dead, which was put down to a commit of that many
// records holding the write lock long enough for every upload to queue behind it. That was wrong: a
// hundred stops dead in the same way, and the cause was the caught-up escape in
// shouldWriteDatabaseBatch giving every remaining photo a commit of its own. With that fixed, two
// hundred and fifty took a full import from 55 minutes to 50 and held a steady rate to the end.
//
// The cost is that a photo waits longer to appear in the gallery during a bulk backfill, and that a
// run interrupted before a batch fills loses the assets in it from the database, having already paid
// to upload and process them. That is the right trade for a first backup of a whole library, which
// is what this number is for; the scanner's caught-up escape means a mobile that has finished
// backfilling still writes a photo it has just taken without waiting for the rest of a batch.
//
pub const DATABASE_BATCH_SIZE = 250;

//
// Whether the assets waiting to go into the database should be written now.
//
// A batch's worth is the usual answer, because every write pays for a full database commit whatever
// its size, and a commit rewrites every shard it touches, so it costs more as the database grows.
//
// The other answer is a run that has genuinely finished with everything: an automatic import that
// brought in a handful of photos and then went quiet has to write those few rather than hold them
// for a batch that may be hours away. That is only true when nothing is in flight as well. The
// scanner reports itself caught up the moment it has read the library to the end, which on a
// backfill happens while hundreds of the photos it handed over are still being hashed and uploaded,
// and writing on that alone gave every one of those photos a full commit to itself: measured on a
// Pixel 6 against a real library, an import ran at sixty photos a minute until the scanner finished
// its walk and then fell to four and a half a minute, one twenty-six second commit per photo.
//
pub fn shouldWriteDatabaseBatch(pendingCount: usize, scannerHasNothingLeft: bool, hasWorkInFlight: bool) bool {
    if (pendingCount == 0) {
        return false;
    }

    if (pendingCount >= DATABASE_BATCH_SIZE) {
        return true;
    }

    return scannerHasNothingLeft and !hasWorkInFlight;
}

//
// Payload for the import-assets task. Contains the paths to scan plus the configuration
// needed by downstream hash-file and upload-asset tasks.
// (The `= null` defaults let std.json parse task data that leaves the optional keys out. The options are kept as
// the raw JSON they were queued as, because the sources in them are told apart by their "type" field, which
// std.json cannot parse into a tagged union; normaliseAutoImportSettings reads them.)
//
pub const IImportAssetsData = struct {
    // Filesystem paths (files or directories) to import.
    paths: []const []const u8,

    // Identifies the target database and optional encryption key name.
    storageDescriptor: IDatabaseDescriptor,

    // Google Maps API key for reverse geocoding (optional).
    googleApiKey: ?[]const u8 = null,

    // Unique identifier for the session, used to acquire the write lock.
    sessionId: []const u8,

    // When true, files are scanned and hashed but not written to the database.
    dryRun: bool,

    // How this import runs. Absent is the default: `paths` above is walked once and the import
    // ends, which is what every manual import does.
    options: ?std.json.Value = null,

    // Names the job this task belongs to, so the import shows up in the interface's job list.
    // Automatic and manual imports both carry one; they differ only in what the row is called.
    job: ?IJobTag = null,
};

//
// One line saying what an import has done so far, for the job row in the interface.
//
// Failures are only mentioned once there are some. A run that has not failed anything should not
// have to say so, and "0 failed" reads as a warning at a glance.
//
pub fn describeImportProgress(allocator: std.mem.Allocator, imported: u64, skipped: u64, failed: u64) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (parts.items) |part| {
            allocator.free(part);
        }
        parts.deinit(allocator);
    }
    try parts.append(allocator, try std.fmt.allocPrint(allocator, "{d} imported", .{imported}));
    try parts.append(allocator, try std.fmt.allocPrint(allocator, "{d} already there", .{skipped}));
    if (failed > 0) {
        try parts.append(allocator, try std.fmt.allocPrint(allocator, "{d} failed", .{failed}));
    }
    return std.mem.join(allocator, ", ", parts.items);
}

//
// How an import runs, and what it watches when it is an automatic one.
//
pub const IImportOptions = struct {
    // Take photos from the sources below rather than walking `paths`. The import is then fed by a
    // scanner that reads those sources to the end, at the pace set below, and the run ends there.
    auto: bool,

    // The places that are watched for new media.
    sources: []const IAutoImportSource,

    //
    // Converts the options to the JSON object they are queued as.
    //
    pub fn toJson(self: IImportOptions, allocator: std.mem.Allocator) !std.json.Value {
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "auto", .{
            .bool = self.auto,
        });
        try object.put(allocator, "sources", try api.auto_import_settings.autoImportSourcesToJson(allocator, self.sources));
        return .{
            .object = object,
        };
    }
};

//
// Converts what an import reports back to the JSON value returned as the task output.
// (Each asset record is carried as the base64
// of its BSON serialization, as in IAssetDatabaseData.)
//
pub fn importAssetsResultToJson(allocator: std.mem.Allocator, result: IImportAssetsResult) ![]const u8 {
    var imported: std.json.Array = .init(allocator);
    defer {
        for (imported.items) |item| {
            var object = item.object;
            // The asset text is the only string this function allocated for the object; the id and path borrow.
            if (object.get("asset")) |assetValue| {
                if (assetValue == .string) {
                    allocator.free(assetValue.string);
                }
            }
            object.deinit(allocator);
        }
        imported.deinit();
    }
    for (result.imported) |importedAsset| {
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "assetId", .{
            .string = importedAsset.assetId,
        });
        try object.put(allocator, "logicalPath", .{
            .string = importedAsset.logicalPath,
        });
        try object.put(allocator, "asset", .{
            .string = try encodeAssetRecord(allocator, importedAsset.asset),
        });
        try imported.append(.{
            .object = object,
        });
    }
    var skipped: std.json.Array = .init(allocator);
    defer {
        for (skipped.items) |item| {
            var object = item.object;
            object.deinit(allocator);
        }
        skipped.deinit();
    }
    for (result.skipped) |skippedImport| {
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "logicalPath", .{
            .string = skippedImport.logicalPath,
        });
        try object.put(allocator, "contentHash", .{
            .string = skippedImport.contentHash,
        });
        try skipped.append(.{
            .object = object,
        });
    }
    var output: std.json.ObjectMap = .empty;
    defer output.deinit(allocator);
    try output.put(allocator, "imported", .{
        .array = imported,
    });
    try output.put(allocator, "skipped", .{
        .array = skipped,
    });
    try output.put(allocator, "failedCount", .{
        .integer = @intCast(result.failedCount),
    });
    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = output }, .{ .emit_null_optional_fields = false });
}

//
// A single pending database update gathered from a completed upload-asset task.
//
const IPendingDatabaseUpdate = struct {
    // The asset data returned by the upload-asset worker, as JSON text.
    assetDataText: []const u8,

    // Logical path of the file being imported (for logging).
    logicalPath: []const u8,

    // Total size of the uploaded asset + derivatives in bytes.
    totalSize: u64,

    // Pre-computed hash, kept here so it can be deleted from hashesQueuedForImport after commit.
    expectedHash: []const u8,

    // What this file's hash cache entry is filed under, so the asset id can be recorded against it
    // once the database write has actually landed.
    cacheKey: []const u8,
};

//
// Frees what a pending database update owns once it has been written.
//
fn freePendingDatabaseUpdate(allocator: std.mem.Allocator, item: IPendingDatabaseUpdate) void {
    allocator.free(item.assetDataText);
    allocator.free(item.logicalPath);
    allocator.free(item.expectedHash);
    allocator.free(item.cacheKey);
}

//
// Frees the copies a waiting hash-file entry owns.
//
fn freeHashFileData(allocator: std.mem.Allocator, hashData: IHashFileData) void {
    allocator.free(hashData.filePath);
    if (hashData.fileStat.contentType) |contentType| {
        allocator.free(contentType);
    }
    allocator.free(hashData.contentType);
    if (hashData.cacheIdentity) |cacheIdentity| {
        allocator.free(cacheIdentity.key);
    }
    allocator.free(hashData.logicalPath);
    allocator.free(hashData.assetId);
}

//
// The operation that flushes the import record, passed to swallowError.
//
const FlushImportRecordOperation = struct {
    // The import whose record is flushed.
    run_state: *ImportRun,

    //
    // Flushes the import record.
    //
    pub fn run(self: *FlushImportRecordOperation, io: std.Io, log: ILog) !void {
        _ = io;
        try self.run_state.flushImportRecord(log);
    }
};

//
// The operation that releases a file back to the scanner, passed to swallowError.
//
const ReleaseFileOperation = struct {
    // The import whose scanner releases the file.
    run_state: *ImportRun,

    // The file to release.
    filePath: []const u8,

    //
    // Releases the file.
    //
    pub fn run(self: *ReleaseFileOperation, io: std.Io, _: ILog) !void {
        try self.run_state.scanner.release(self.run_state.allocator, io, self.filePath);
    }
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
// Everything importAssetsHandler's inner functions share.
//
// Everything runs on the task's worker thread. The database writer's timer (see scheduleProcessQueue) and the queue's callbacks run
// while the import waits for a message (for the queue, or in waitAWhile), which is where a timer or a callback is allowed to run,
// as in JavaScript.
//
const ImportRun = struct {
    // Allocates everything the run keeps (the task's arena).
    allocator: std.mem.Allocator,

    // Io for files, the clock and the lock.
    io: std.Io,

    // The task data.
    data: IImportAssetsData,

    // The task's services.
    services: ziggy.task_runner.TaskServices,

    // The task's context.
    task_context: ziggy.task_runner.TaskContext,

    // The same outcome the messages report, gathered so a caller that cannot see the messages
    // (an orchestrator task running in a worker) can still read what happened.
    imported: std.ArrayList(IImportedAsset),

    // The files the database already held.
    skipped: std.ArrayList(ISkippedImport),

    // How many files failed.
    failedCount: u64,

    // When the run started, so a job row can say how long it has been going.
    runStartedAt: i64,

    // True once the scanner has nothing left to hand over, which is when a part-filled batch of
    // database writes should go out rather than wait for more that are not coming.
    scannerHasNothingLeft: bool,

    // What this run did, for the database's import record. Gathered as it goes and flushed in
    // batches, so a long import is a handful of writes rather than one per file.
    recordEntries: std.ArrayList(IImportRecordEntry),

    // Whether a write of the hash cache and the import record is happening right now, so two of them
    // cannot overlap.
    flushing: bool,

    // How many files have been recorded in the hash cache since it was last written out. Only used to
    // say so in the log, and to say nothing when there was nothing to write.
    pendingCacheWrites: u64,

    // Whether the user asked for this import or it arrived on its own. Recorded against every entry
    // so the Import page can say which is which.
    importSource: ImportSource,

    // Where the hash cache lives.
    hashCacheDir: []const u8,

    // The database's storage.
    storage: IStorage,

    // The database's storage without encryption, for the write lock and the state file.
    rawStorage: IStorage,

    // Every hash the database already holds, and the asset it belongs to. The keys and values borrow from
    // the records of the database the handler read; the handler frees that database after the run is destroyed.
    existingAssetIdsByHash: std.StringHashMapUnmanaged([]const u8),

    // The import's hash cache.
    localHashCache: HashCache,

    // What each file in flight is filed under in the hash cache, when that is not its own path.
    cacheKeysByPath: std.StringHashMapUnmanaged([]const u8),

    // Tracks hashes already queued for import in this scan to prevent duplicate uploads.
    hashesQueuedForImport: BufferSet,

    // How many files have been hashed and added to the cache.
    filesAddedToCache: u64,

    // Whether a batch is being written.
    isProcessingQueue: bool,

    // The queue the child tasks go to.
    queue: *TaskQueue,

    // The finished uploads waiting to be written to the database.
    pendingDatabaseUpdates: std.ArrayList(IPendingDatabaseUpdate),

    // Files the scan has found that have not been handed to a hash-file task yet. The scan runs far
    // faster than the hashing, so without this the whole library would be queued in seconds and every
    // other task on the machine would wait behind it.
    filesAwaitingHash: std.ArrayList(IHashFileData),

    // The index of the first file in filesAwaitingHash that has not been handed out.
    filesAwaitingHashHead: usize,

    // Files that have been hashed and are waiting for an upload-asset task, as their task data JSON. Held here rather than
    // queued straight away for the same reason, and drained ahead of the hash queue below.
    assetsAwaitingUpload: std.ArrayList([]const u8),

    // The index of the first upload in assetsAwaitingUpload that has not been handed out.
    assetsAwaitingUploadHead: usize,

    // How many hash-file and upload-asset tasks this import currently has in flight. Never allowed
    // above maxConcurrentChildTasks.
    childTasksInFlight: u32,

    // The timer that next drains pendingDatabaseUpdates in a batch, or null when none is set (see scheduleProcessQueue).
    processQueueTimer: ?TimerId,

    // Where the files come from.
    scanner: IImportScanner,

    // How many items the scanner recognised as already imported without opening them. Kept so the
    // run can report once more at the end, after the photos it pushed have finished being imported.
    skippedBeforeOpening: u64,

    // How many files the scan had reported as ignored, so one file-ignored message is sent per newly
    // ignored file (scanPaths reports a cumulative count).
    prevIgnoredCount: u64,

    //
    // Frees everything the run owns: the result lists, the work still waiting its turn, and the
    // maps.
    //
    // Only the slices this struct allocated are freed. The paths, ids and hashes the lists carry
    // borrow from the parsed task data, the uploaded asset records or the database's own records,
    // and are freed by whoever owns them.
    //
    fn deinit(self: *ImportRun) void {
        const allocator = self.allocator;

        // Keys and values both borrow from the reader database's records, which the handler frees
        // after this run is deinitialized.
        self.existingAssetIdsByHash.deinit(allocator);

        // Both the path and the cache key are the run's own copies, made in visitFile.
        var cacheKeyIterator = self.cacheKeysByPath.iterator();
        while (cacheKeyIterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.cacheKeysByPath.deinit(allocator);

        // Entries before the head have already been handed to a hash-file task and freed there.
        for (self.filesAwaitingHash.items[self.filesAwaitingHashHead..]) |hashData| {
            freeHashFileData(allocator, hashData);
        }
        self.filesAwaitingHash.deinit(allocator);

        // Entries before the head have already been queued and are not freed here.
        for (self.assetsAwaitingUpload.items[self.assetsAwaitingUploadHead..]) |text| {
            allocator.free(text);
        }
        self.assetsAwaitingUpload.deinit(allocator);

        // Uploads whose database write never happened still own every string in them.
        for (self.pendingDatabaseUpdates.items) |item| {
            freePendingDatabaseUpdate(allocator, item);
        }
        self.pendingDatabaseUpdates.deinit(allocator);

        // Each entry owns its id, path and timestamp.
        for (self.recordEntries.items) |entry| {
            allocator.free(entry.assetId);
            allocator.free(entry.logicalPath);
            allocator.free(entry.importedAt);
        }
        self.recordEntries.deinit(allocator);

        // Each imported asset owns the record decoded for it, and copies of its id and path.
        for (self.imported.items) |*entry| {
            allocator.free(entry.assetId);
            allocator.free(entry.logicalPath);
            entry.asset.deinit(allocator);
        }
        self.imported.deinit(allocator);

        // Each skipped file owns its path and hash.
        for (self.skipped.items) |entry| {
            allocator.free(entry.logicalPath);
            allocator.free(entry.contentHash);
        }
        self.skipped.deinit(allocator);

        // The buffers in the set are the run's copies, kept for files whose database write has not landed; free them with
        // the buckets.
        var queuedHashIterator = self.hashesQueuedForImport.values();
        while (queuedHashIterator.next()) |hash| {
            allocator.free(hash);
        }
        self.hashesQueuedForImport.deinit();
    }

    //
    // Waits for the given milliseconds, reading the worker's messages meanwhile, so the callbacks of the child tasks and the timers
    // run, as an `await` on a timer lets them run in JavaScript.
    //
    fn waitAWhile(self: *ImportRun, log: ILog, timers: Timers, milliseconds: u64) !void {
        const backend = try task_queue_zig.queue_backend.getQueueBackend();
        var passed = false;
        const timer = try timers.setTimeout(self.io, .{
            .context = &passed,
            .function = setFlag,
        }, milliseconds);
        defer if (!passed) timers.clearTimeout(timer);
        while (!passed) {
            backend.waitForMessage(self.io, self.allocator, timers, log);
        }
    }

    //
    // Sets the flag a timer points at.
    //
    fn setFlag(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: Timers, _: ?*const anyopaque) void {
        const flag: *bool = @ptrCast(@alignCast(context.?));
        flag.* = true;
    }

    //
    // `new Date(timestampProvider.dateNow()).toISOString()`.
    //
    fn nowIsoString(self: *ImportRun) ![]const u8 {
        return self.services.task.worker.timestamp_provider.dateNow(self.io).toISOString(self.allocator);
    }

    //
    // Sends a task event made of string fields.
    //
    fn sendStringMessage(self: *ImportRun, log: ILog, fields: []const [2][]const u8) !void {
        _ = log;
        var message: std.json.ObjectMap = .empty;
        defer message.deinit(self.allocator);
        for (fields) |field| {
            try message.put(self.allocator, field[0], .{
                .string = field[1],
            });
        }
        try self.services.sendEvent(self.io, self.allocator, std.json.Value{
            .object = message,
        });
    }

    //
    // Writes what has been gathered for the import record so far, and forgets it.
    //
    // Flushed part way through rather than only at the end, because the end used to be the only
    // place it happened: an import of two thousand photos that died at nineteen hundred wrote no
    // record at all, and an automatic import that runs until the app quits never reached the end.
    // Each flush is a full read-modify-write of one local JSON file, which is why it is every
    // hundred rather than every file. A dry run records nothing, because it changed nothing.
    //
    fn flushImportRecord(self: *ImportRun, log: ILog) !void {
        if (self.data.dryRun or self.recordEntries.items.len == 0) {
            return;
        }

        const entriesToWrite = self.recordEntries;
        self.recordEntries = .empty;
        recordImports(self.allocator, self.io, log, self.data.storageDescriptor.databasePath, entriesToWrite.items);
        // recordImports has written them out, so the strings each entry owns and the list's buffer are
        // freed here.
        for (entriesToWrite.items) |entry| {
            self.allocator.free(entry.assetId);
            self.allocator.free(entry.logicalPath);
            self.allocator.free(entry.importedAt);
        }
        self.allocator.free(entriesToWrite.allocatedSlice());
    }

    //
    // Records what happened to one file, flushing when enough have piled up or enough time has
    // passed.
    //
    fn recordImportOutcome(self: *ImportRun, log: ILog, entry: IImportRecordEntry) !void {
        // The strings the caller passes borrow from a parsed task result that is freed when it is done, and the
        // record is written later, so the entry keeps its own copies.
        var ownedEntry = entry;
        ownedEntry.assetId = try self.allocator.dupe(u8, entry.assetId);
        errdefer self.allocator.free(ownedEntry.assetId);
        ownedEntry.logicalPath = try self.allocator.dupe(u8, entry.logicalPath);
        errdefer self.allocator.free(ownedEntry.logicalPath);
        try self.recordEntries.append(self.allocator, ownedEntry);
        if (self.recordEntries.items.len >= IMPORT_RECORD_FLUSH_SIZE) {
            var flushOperation: FlushImportRecordOperation = .{
                .run_state = self,
            };
            _ = swallowError(self.io, log, &flushOperation);
        }
    }

    //
    // Saves the hash cache once enough files have been hashed. The timer above is what covers an
    // import that stops short of the next hundred.
    //
    fn flushCacheIfDue(self: *ImportRun, log: ILog) void {
        if (self.filesAddedToCache % CACHE_FLUSH_SIZE != 0) {
            return;
        }

        saveHashCacheSwallowed(self.allocator, &self.localHashCache, self.io, log);
    }

    //
    // Whether the import still has a file it has not finished with.
    //
    // That is a task running, a file waiting to be hashed, or an asset waiting to be uploaded. The
    // scanner being caught up says only that it has nothing left to hand over, which on a backfill
    // happens while hundreds of the photos it already handed over are still being worked on.
    //
    fn hasWorkInFlight(self: *ImportRun) bool {
        return self.childTasksInFlight > 0 or self.filesAwaitingHashCount() > 0 or self.assetsAwaitingUploadCount() > 0;
    }

    //
    // `filesAwaitingHash.length`.
    //
    fn filesAwaitingHashCount(self: *ImportRun) usize {
        return self.filesAwaitingHash.items.len - self.filesAwaitingHashHead;
    }

    //
    // `assetsAwaitingUpload.length`.
    //
    fn assetsAwaitingUploadCount(self: *ImportRun) usize {
        return self.assetsAwaitingUpload.items.len - self.assetsAwaitingUploadHead;
    }

    //
    // What one file's hash cache entry is filed under: the identity the scanner gave it, or its own
    // path when it did not give one.
    //
    fn cacheKeyOfPath(self: *ImportRun, filePath: []const u8) []const u8 {
        return self.cacheKeysByPath.get(filePath) orelse filePath;
    }

    //
    // Tells the scanner the import has finished with a file, whatever it made of it.
    //
    // For a photo library item this is what deletes the temporary copy that had to be made to read
    // it. Doing it here rather than at the end of the run is what keeps a long automatic import from
    // filling the sandbox with copies of every photo it has ever looked at.
    //
    fn releaseFile(self: *ImportRun, log: ILog, filePath: []const u8) void {
        if (self.cacheKeysByPath.fetchRemove(filePath)) |removed| {
            // Both are the run's own copies, made in visitFile, so they go with the entry.
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
        // Started rather than waited for. This runs inside the completion callback of a child task,
        // and anything awaited there lets the end of the run arrive before the callback has finished
        // recording what the child did: an upload whose database write had not been queued yet was
        // dropped on the floor. Deleting a temporary copy is not something the import waits on, and
        // a failure to delete one must not fail the import, which is what the swallow is for.
        var releaseOperation: ReleaseFileOperation = .{
            .run_state = self,
            .filePath = filePath,
        };
        _ = swallowError(self.io, log, &releaseOperation);
    }

    //
    // Records a hashed file whose content the database already holds, or that an earlier file in
    // this scan is already being imported with, as skipped: in the run's result, in the import
    // record and as an import-skipped event, so addPaths and the import panel count it as already
    // added. Then tells the scanner the import has finished with it.
    //
    fn skipFile(self: *ImportRun, log: ILog, hashFileData: IHashFileData, contentHash: []const u8) !void {
        // The task's parsed result, which these borrow, is freed when its outcome is recorded, and the report
        // is built at the end of the run, so the entry keeps its own copies.
        try self.skipped.append(self.allocator, .{
            .logicalPath = try self.allocator.dupe(u8, hashFileData.logicalPath),
            .contentHash = try self.allocator.dupe(u8, contentHash),
        });
        try self.recordImportOutcome(log, .{
            .assetId = hashFileData.assetId,
            .logicalPath = hashFileData.logicalPath,
            .outcome = .skipped,
            .importedAt = try self.nowIsoString(),
            .source = self.importSource,
        });
        try self.sendStringMessage(log, &.{
            .{ "type", "import-skipped" },
            .{ "assetId", hashFileData.assetId },
            .{ "logicalPath", hashFileData.logicalPath },
        });
        // Nothing more will read this file.
        self.releaseFile(log, hashFileData.filePath);
    }

    //
    // Hands as many waiting files to the queue as the concurrency limit allows.
    //
    // Uploads go before hashes, because an upload finishes a file that has already been paid for:
    // draining them first keeps the number of half-imported files down and gets assets into the
    // database sooner. Called once per completion, so a slot is refilled the moment one frees.
    //
    fn dispatchChildTasks(self: *ImportRun, log: ILog) !void {
        if (self.services.isCancelled(self.io, self.allocator)) {
            // Nothing more goes to the queue once the import has been cancelled. What is already
            // waiting is abandoned, and awaitAllTasks below stops as soon as the running ones settle.
            return;
        }

        while (self.childTasksInFlight < self.task_context.max_concurrent_child_tasks) {
            if (self.assetsAwaitingUploadCount() > 0) {
                const upload_text = self.assetsAwaitingUpload.items[self.assetsAwaitingUploadHead];
                self.assetsAwaitingUploadHead += 1;
                defer self.allocator.free(upload_text);
                self.childTasksInFlight += 1;
                const upload_json = try std.json.parseFromSlice(std.json.Value, self.allocator, upload_text, .{});
                defer upload_json.deinit();
                // The id is made here and handed over, so the queue is never mid-way through making one of
                // its own when adding the task fails.
                const uploadTaskId = try self.services.task.worker.uuid_generator.generate(self.allocator, self.io);
                defer self.allocator.free(uploadTaskId);
                _ = try self.queue.addTask(self.io, self.allocator, log, "upload-asset", upload_json.value, uploadTaskId, null);
                continue;
            }

            if (self.filesAwaitingHashCount() == 0) {
                return;
            }
            const hashData = self.filesAwaitingHash.items[self.filesAwaitingHashHead];
            self.filesAwaitingHashHead += 1;
            // The queue copies the task data, so the strings this waiting entry owns are freed whether the
            // task was added or adding it failed.
            defer freeHashFileData(self.allocator, hashData);

            self.childTasksInFlight += 1;
            const hashDataText = try std.json.Stringify.valueAlloc(self.allocator, hashData, .{
                .emit_null_optional_fields = false,
            });
            defer self.allocator.free(hashDataText);
            const hashDataJson = try std.json.parseFromSlice(std.json.Value, self.allocator, hashDataText, .{});
            defer hashDataJson.deinit();
            // The id is made here and handed over, so the queue is never mid-way through making one of its
            // own when adding the task fails.
            const hashTaskId = try self.services.task.worker.uuid_generator.generate(self.allocator, self.io);
            defer self.allocator.free(hashTaskId);
            _ = try self.queue.addTask(self.io, self.allocator, log, "hash-file", hashDataJson.value, hashTaskId, null);
        }
    }

    //
    // Writes a batch of completed uploads to the Merkle tree and BSON database under the write lock.
    // Returns true on success, false if the write lock could not be acquired.
    //
    fn processPendingDatabaseUpdates(self: *ImportRun, log: ILog, itemsToProcess: []const IPendingDatabaseUpdate) !bool {
        const allocator = self.allocator;
        const io = self.io;

        if (itemsToProcess.len == 0) {
            return true;
        }

        if (!try acquireWriteLock(allocator, io, log, self.rawStorage, self.data.sessionId, 1)) {
            return false;
        }

        const message = try std.fmt.allocPrint(allocator, "Have write lock, processing {d} items.", .{itemsToProcess.len});
        defer allocator.free(message);
        log.verbose(message);

        const writeResult = self.writeLockedBatch(log, itemsToProcess);
        try releaseWriteLock(allocator, io, log, self.rawStorage);
        log.verbose("Released write lock.");
        return writeResult;
    }

    //
    // The body of processPendingDatabaseUpdates' try block, run holding the write lock.
    // (Zig needs it as a function to release the lock
    // in the finally block whether it failed or not.)
    //
    fn writeLockedBatch(self: *ImportRun, log: ILog, itemsToProcess: []const IPendingDatabaseUpdate) !bool {
        const allocator = self.allocator;
        const io = self.io;

        // The run read the database when it started, to work out which files it already held, and
        // another writer may have committed since. A shard written from that earlier copy loses the
        // other writer's record, because the commit writes the whole shard. This database is only
        // opened now, with the write lock held, so its collection's cache is empty and every shard
        // it touches is read from storage at that moment. It owns its own shards and is freed when
        // the batch ends, which is before the lock is released. The database the run read is left
        // to the handler, which frees it once the run is over and which keeps the records
        // existingAssetIdsByHash borrows from alive.
        var writeDatabase = try BsonDatabase.init(allocator, self.storage, ".db/bson", self.services.task.worker.uuid_generator, self.services.task.worker.timestamp_provider);
        defer writeDatabase.deinit();
        const writeCollection = try writeDatabase.collection("metadata");

        var loadOperation: LoadMerkleTreeOperation("() => loadMerkleTree(storage)") = .{
            .storage = self.storage,
        };
        var merkleTree: IMerkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
            return errors.throwError("Failed to load merkle tree.", .{});
        };
        // Frees the loaded file buffer, the string and hash tables, the sort tree and the merkle tree this batch ends with.
        defer merkleTree.deinit(allocator);

        for (itemsToProcess) |item| {
            const asset_data_parsed = try std.json.parseFromSlice(IAssetDatabaseData, allocator, item.assetDataText, .{});
            defer asset_data_parsed.deinit();
            const assetData = asset_data_parsed.value;
            const logicalPath = item.logicalPath;

            merkleTree = try addItem(allocator, &merkleTree, .{
                .name = try allocator.dupe(u8, assetData.assetPath),
                .hash = try hexToBuffer(allocator, assetData.assetHash),
                .length = assetData.assetLength,
                .lastModified = assetData.assetLastModified,
                .ownsName = true,
                .ownsHash = true,
            });

            if (assetData.thumbPath) |thumbPath| {
                merkleTree = try addItem(allocator, &merkleTree, .{
                    .name = try allocator.dupe(u8, thumbPath),
                    .hash = try hexToBuffer(allocator, assetData.thumbHash.?),
                    .length = assetData.thumbLength.?,
                    .lastModified = assetData.thumbLastModified.?,
                    .ownsName = true,
                    .ownsHash = true,
                });
            }

            if (assetData.displayPath) |displayPath| {
                merkleTree = try addItem(allocator, &merkleTree, .{
                    .name = try allocator.dupe(u8, displayPath),
                    .hash = try hexToBuffer(allocator, assetData.displayHash.?),
                    .length = assetData.displayLength.?,
                    .lastModified = assetData.displayLastModified.?,
                    .ownsName = true,
                    .ownsHash = true,
                });
            }

            var assetRecord = try decodeAssetRecord(allocator, assetData.assetRecord);
            if (!self.data.dryRun) {
                // The collection copies the field list into its shard but keeps the keys and values, pointing into this
                // record. The record is kept in `imported` until the run ends, so ImportRun.deinit frees those keys and
                // values once, after the last write and before the database is freed.
                try writeCollection.insertOne(io, log, &assetRecord, null);

                // Recorded only here, on the far side of the write, so an id in the cache always
                // means the asset really is in the database rather than that an import once
                // intended to put it there. The next run reads this and skips the file without
                // asking the database. A dry run records nothing, because it wrote nothing: an id
                // from a dry run would make the next real import skip a file it never took in.
                _ = try self.localHashCache.setAssetId(self.allocator, item.cacheKey, assetData.assetId);
            }

            const message = try std.fmt.allocPrint(allocator, "Added file \"{s}\" to the database with ID \"{s}\".", .{ logicalPath, assetData.assetId });
            defer allocator.free(message);
            log.verbose(message);
            const micro = recordMicro(assetRecord);
            // The id comes from the parsed upload result, which is freed at the end of this batch, and the path
            // from the pending update, which is freed once the batch is written. The report is serialized long
            // after both, so the entry keeps its own copies.
            try self.imported.append(allocator, .{
                .assetId = try allocator.dupe(u8, assetData.assetId),
                .logicalPath = try allocator.dupe(u8, logicalPath),
                .asset = assetRecord,
            });
            try self.recordImportOutcome(log, .{
                .assetId = assetData.assetId,
                .logicalPath = logicalPath,
                .outcome = .imported,
                .importedAt = try self.nowIsoString(),
                .source = self.importSource,
                .micro = micro,
            });

            // The database is named on every arrival, because the gallery has to know which one
            // the photo landed in: automatic import writes to the default database, which is not
            // necessarily the one on screen, and an arrival in another one is not that gallery's
            // to show.
            var arrival: std.json.ObjectMap = .empty;
            defer arrival.deinit(allocator);
            try arrival.put(allocator, "type", .{
                .string = "import-success",
            });
            try arrival.put(allocator, "databasePath", .{
                .string = self.data.storageDescriptor.databasePath,
            });
            try arrival.put(allocator, "assetId", .{
                .string = assetData.assetId,
            });
            // The size of the file, so whoever counts the imports can add it up without reading
            // the record itself.
            try arrival.put(allocator, "fileSize", .{
                .integer = @intCast(recordFileSize(assetRecord)),
            });
            try arrival.put(allocator, "logicalPath", .{
                .string = logicalPath,
            });
            try arrival.put(allocator, "source", .{
                .string = @tagName(self.importSource),
            });
            if (micro) |microText| {
                try arrival.put(allocator, "micro", .{
                    .string = microText,
                });
            }
            // (Zig: the upload carries the record encoded, so this sends the decoded record as
            // JSON. The gallery sets its layout fields on it, so it has to be an object.)
            var assetObject = try bson_json.bsonDocumentToJsonObject(allocator, assetRecord);
            // Frees the strings, arrays and nested objects the conversion allocated. The keys borrow the record's field
            // names, so they are left alone. sendEvent serializes the arrival before these defers run.
            defer {
                for (assetObject.values()) |*value| {
                    bson_json.freeJsonValue(allocator, value);
                }
                assetObject.deinit(allocator);
            }
            try arrival.put(allocator, "asset", .{
                .object = assetObject,
            });
            try self.services.sendEvent(self.io, self.allocator, std.json.Value{
                .object = arrival,
            });
        }

        var databaseMetadata = merkleTree.databaseMetadata orelse BsonDocument.empty;
        if (merkleTree.databaseMetadata == null) {
            try databaseMetadata.put(allocator, "filesImported", .{
                .number = 0,
            });
        }
        const filesImported = databaseMetadata.get("filesImported") orelse BsonValue.undefined;
        try databaseMetadata.put(allocator, "filesImported", .{
            .number = jsNumber(filesImported) + @as(f64, @floatFromInt(itemsToProcess.len)),
        });
        merkleTree.databaseMetadata = databaseMetadata;

        if (!self.data.dryRun) {
            var saveOperation: SaveMerkleTreeOperation("() => saveMerkleTree(merkleTree, storage)") = .{
                .merkleTree = &merkleTree,
                .storage = self.storage,
            };
            try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);

            try writeDatabase.commit(io, log);

            try stampDatabaseModified(allocator, io, log, self.storage, self.rawStorage);
        }

        return true;
    }

    //
    // Drains the waiting database updates in a batch.
    //
    fn processQueue(self: *ImportRun, log: ILog) !void {
        if (self.isProcessingQueue or self.pendingDatabaseUpdates.items.len == 0) {
            return;
        }

        // Hold back until enough assets have piled up to be worth a batch, unless the scan has run
        // dry, in which case what is waiting is all there is ever going to be.
        //
        // The timer (scheduleProcessQueue) coalesces completions that arrive within a second of each other, which
        // does nothing at all on a mobile: an item there takes over ten seconds to reach this point,
        // so every item got a batch to itself. Measured on a Pixel 6, that was 37 batches for 42
        // photos, and each batch pays for a full database commit whatever its size. Committing is
        // 47% of the write stage and the write stage is half the import.
        //
        // The end of the run is covered without this: the final drain below calls
        // processPendingDatabaseUpdates directly rather than going through here, so nothing is left
        // stranded in a part-filled batch. The rule itself is in shouldWriteDatabaseBatch.
        if (!shouldWriteDatabaseBatch(self.pendingDatabaseUpdates.items.len, self.scannerHasNothingLeft, self.hasWorkInFlight())) {
            return;
        }

        self.isProcessingQueue = true;
        defer self.isProcessingQueue = false;

        const pending = self.pendingDatabaseUpdates;
        self.pendingDatabaseUpdates = .empty;
        // The list is detached so a completion arriving while the batch is written goes to a fresh
        // list. Its buffer is freed however the write ends: on success each entry's strings are
        // freed too, and on failure the entries are copied back to the fresh list which then owns them.
        defer self.allocator.free(pending.allocatedSlice());
        const itemsToProcess = pending.items;

        const processed = self.processPendingDatabaseUpdates(log, itemsToProcess) catch |err| {
            try self.pendingDatabaseUpdates.appendSlice(self.allocator, itemsToProcess);
            return err;
        };
        if (!processed) {
            try self.pendingDatabaseUpdates.appendSlice(self.allocator, itemsToProcess);
        }
        else {
            for (itemsToProcess) |item| {
                // The removed buffer is the copy queued for this file, which this run owns.
                if (try self.hashesQueuedForImport.delete(item.expectedHash)) |queuedHash| {
                    self.allocator.free(queuedHash);
                }
                freePendingDatabaseUpdate(self.allocator, item);
            }
        }
    }

    //
    // Has the queue drained a second from now, unless a drain is already due, so that completions that arrive close together share
    // one write lock.
    //
    fn scheduleProcessQueue(self: *ImportRun, io: std.Io, timers: Timers) !void {
        if (self.processQueueTimer != null) {
            return;
        }
        self.processQueueTimer = try timers.setTimeout(io, .{
            .context = self,
            .function = processQueueDue,
        }, 1000);
    }

    //
    // The drain the timer runs, on the task's worker, whose task services give the log.
    //
    fn processQueueDue(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: Timers, services: ?*const anyopaque) void {
        const self: *ImportRun = @ptrCast(@alignCast(context.?));
        self.processQueueTimer = null;
        const log = ziggy.task_runner.taskServicesOf(services).log;
        self.processQueue(log) catch |err| {
            log.exception("Error processing pending database updates", err);
        };
    }

    //
    // Subscribe to task completions for hash-file and upload-asset tasks that belong
    // to this import session. The source filter prevents concurrent imports from
    // processing each other's completions.
    // Runs on the task's thread while it waits in awaitAllTasks.
    //
    fn onTaskComplete(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator, timers: Timers, log: ILog, taskResult: ITaskResult) anyerror!void {
        const self: *ImportRun = @ptrCast(@alignCast(context.?));
        const outcome = self.recordChildTaskOutcome(log, timers, taskResult);

        // In a finally so a slot is released even when handling the outcome threw. A slot leaked
        // here would be leaked for the life of the import, and enough of them would stop the
        // import dead with files still waiting and nothing running.
        self.childTasksInFlight -= 1;
        try self.dispatchChildTasks(log);
        return outcome;
    }

    //
    // Records what one finished child task did: caches the hash, queues the upload of a file that is
    // new, or counts the failure.
    //
    fn recordChildTaskOutcome(self: *ImportRun, log: ILog, timers: Timers, taskResult: ITaskResult) !void {
        const allocator = self.allocator;

        if (self.services.isCancelled(self.io, self.allocator)) {
            return;
        }

        // A child the pool dropped because the import's source was cancelled ends failed with "Cancelled", and that can arrive
        // before the import reads its own cancel. It is the cancel, not a failure: counted as one, scenario 33-import-cancel failed
        // on Windows and macOS with "Failed to upload file ...: Cancelled" and "Failed to hash file ...: Cancelled" in app.log.
        if (taskResult.status == TaskStatus.Failed and std.mem.eql(u8, taskResult.errorMessage orelse "", "Cancelled")) {
            return;
        }

        if (std.mem.eql(u8, taskResult.type, "hash-file")) {
            const hash_file_data_parsed = try std.json.parseFromValue(IHashFileData, allocator, taskResult.inputs, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            });
            defer hash_file_data_parsed.deinit();
            const hashFileData = hash_file_data_parsed.value;
            if (taskResult.status == TaskStatus.Succeeded) {
                const hash_result_parsed = try std.json.parseFromValue(IHashFileResult, allocator, taskResult.outputs orelse .null, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                });
                defer hash_result_parsed.deinit();
                const hashResult = hash_result_parsed.value;
                const hashBuffer = try hexToBuffer(allocator, hashResult.hash);
                // The set of hashes queued for import compares buffer contents and does not own them, and it outlives this
                // callback, so a buffer put in it is kept until the file's database write lands and freed there.
                var hashBufferOwned = true;
                defer if (hashBufferOwned) allocator.free(hashBuffer);

                if (!hashResult.hashFromCache) {
                    if (hashFileData.cacheIdentity) |cacheIdentity| {
                        // Filed under the item's source id, and against the size and created time the
                        // photo library reported, not the temporary copy's own path and modified time:
                        // the copy is deleted the moment the import finishes and its modified time was
                        // minted by the copy, so an entry describing it would never match anything again.
                        try self.localHashCache.addSourceHash(self.allocator, cacheIdentity.key, .{
                            .hash = hashBuffer,
                            .lastModified = cacheIdentity.lastModified,
                            .length = cacheIdentity.length,
                        });
                    }
                    else {
                        try self.localHashCache.addHash(self.allocator, hashFileData.filePath, .{
                            .hash = hashBuffer,
                            .lastModified = hashFileData.fileStat.lastModified,
                            .length = hashFileData.fileStat.length,
                        });
                    }
                    self.filesAddedToCache += 1;
                    self.pendingCacheWrites += 1;
                    self.flushCacheIfDue(log);
                }

                // Whether the database already holds this hash, answered from a map built once when
                // the run started.
                //
                // Asked synchronously, and that is not incidental. This is a task completion
                // callback, and anything awaited here lets the end of the run arrive before the
                // callback has finished recording what the child did: an upload whose database write
                // had not been queued yet is dropped on the floor. The comment further down says the
                // same thing about the upload branch, and it was learned the same way.
                //
                // The query this replaces ran inside the hash-file task, which built its own
                // database object per file, so the collection's sort index cache was fresh every
                // time and the whole hash index was loaded again to answer one question. That
                // measured 69% of an import on a Pixel 6.
                const existingAssetId = self.existingAssetIdsByHash.get(hashResult.hash);
                const filesAlreadyAdded = existingAssetId != null;

                // The database already holds this file, and now the cache says so too, which is what
                // lets the next run skip it without asking the database at all.
                if (existingAssetId) |assetId| {
                    _ = try self.localHashCache.setAssetId(self.allocator, self.cacheKeyOfPath(hashFileData.filePath), assetId);
                }

                if (filesAlreadyAdded) {
                    try self.skipFile(log, hashFileData, hashResult.hash);
                }
                else {
                    if (try self.hashesQueuedForImport.has(hashBuffer)) {
                        // The file name in this log line is empty: the logical path is not included in it.
                        log.verbose("File \"\" is a duplicate in this scan, skipping.");
                        try self.skipFile(log, hashFileData, hashResult.hash);
                    }
                    else {
                        _ = try self.hashesQueuedForImport.add(hashBuffer);
                        hashBufferOwned = false;
                        const upload_data: IUploadAssetData = .{
                            .filePath = hashFileData.filePath,
                            .fileStat = hashFileData.fileStat,
                            .contentType = hashFileData.contentType,
                            .storageDescriptor = hashFileData.storageDescriptor,
                            .logicalPath = hashFileData.logicalPath,
                            .labels = hashFileData.labels,
                            .googleApiKey = hashFileData.googleApiKey,
                            .sessionId = hashFileData.sessionId,
                            .dryRun = hashFileData.dryRun,
                            .assetId = hashFileData.assetId,
                            .expectedHash = hashResult.hash,
                        };
                        try self.assetsAwaitingUpload.append(allocator, try std.json.Stringify.valueAlloc(allocator, upload_data, .{
                            .emit_null_optional_fields = false,
                        }));
                    }
                }
            }
            else if (taskResult.status == TaskStatus.Failed) {
                // A recording the camera never finished has no container to read and nothing to import. It is not
                // an import error, so it is ignored and the rest of the import carries on.
                const cannotBeRead = std.mem.indexOf(u8, taskResult.errorMessage orelse "", "Failed to validate and hash file") != null;
                if (std.mem.startsWith(u8, hashFileData.contentType, "video/") and cannotBeRead) {
                    const ignoredMessage = try std.fmt.allocPrint(allocator, "Ignoring file \"{s}\" because it cannot be read as a video.", .{hashFileData.logicalPath});
                    defer allocator.free(ignoredMessage);
                    log.verbose(ignoredMessage);
                    var ignoredEvent: std.json.ObjectMap = .empty;
                    defer ignoredEvent.deinit(allocator);
                    try ignoredEvent.put(allocator, "type", .{ .string = "file-ignored" });
                    try ignoredEvent.put(allocator, "count", .{ .integer = 1 });
                    try self.services.sendEvent(self.io, self.allocator, std.json.Value{ .object = ignoredEvent });
                    self.releaseFile(log, hashFileData.filePath);
                    return;
                }
                const message = try std.fmt.allocPrint(allocator, "Failed to hash file \"{s}\": {s}", .{ hashFileData.logicalPath, taskResult.errorMessage orelse "undefined" });
                defer allocator.free(message);
                log.err(message);
                self.failedCount += 1;
                try self.recordImportOutcome(log, .{
                    .assetId = hashFileData.assetId,
                    .logicalPath = hashFileData.logicalPath,
                    .outcome = .failed,
                    .importedAt = try self.nowIsoString(),
                    .source = self.importSource,
                });
                try self.sendStringMessage(log, &.{
                    .{ "type", "import-failed" },
                    .{ "assetId", hashFileData.assetId },
                    .{ "logicalPath", hashFileData.logicalPath },
                });
                self.releaseFile(log, hashFileData.filePath);
            }
        }
        else if (std.mem.eql(u8, taskResult.type, "upload-asset")) {
            const upload_data_parsed = try std.json.parseFromValue(IUploadAssetData, allocator, taskResult.inputs, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            });
            defer upload_data_parsed.deinit();
            const uploadData = upload_data_parsed.value;
            if (taskResult.status == TaskStatus.Succeeded) {
                const outputs = taskResult.outputs orelse .null;
                if (outputs == .null) {
                    return errors.throwError("The upload-asset task succeeded but returned no output", .{});
                }
                const upload_result_parsed = try std.json.parseFromValue(IUploadAssetResult, allocator, outputs, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                });
                defer upload_result_parsed.deinit();
                const uploadResult = upload_result_parsed.value;

                const asset_data_text = try std.json.Stringify.valueAlloc(allocator, uploadResult.assetData, .{
                    .emit_null_optional_fields = false,
                });
                errdefer allocator.free(asset_data_text);
                const logical_path = try allocator.dupe(u8, uploadData.logicalPath);
                errdefer allocator.free(logical_path);
                const cache_key = try allocator.dupe(u8, self.cacheKeyOfPath(uploadData.filePath));
                errdefer allocator.free(cache_key);
                try self.pendingDatabaseUpdates.append(allocator, .{
                    .assetDataText = asset_data_text,
                    .logicalPath = logical_path,
                    .totalSize = uploadResult.totalSize,
                    .expectedHash = try hexToBuffer(allocator, uploadData.expectedHash),
                    .cacheKey = cache_key,
                });
                // Queued and scheduled with nothing awaited in between, so the update is on the list
                // before this callback yields. An await here would let the end of the run look at an
                // empty list and finish without writing this asset to the database at all.
                try self.scheduleProcessQueue(self.io, timers);

                // The upload has read the file and written what it needs into storage, and the
                // database write works from what it returned, so the local copy is finished with
                // even though the record has not landed yet.
                self.releaseFile(log, uploadData.filePath);
            }
            else if (taskResult.status == TaskStatus.Failed) {
                const message = try std.fmt.allocPrint(allocator, "Failed to upload file \"{s}\": {s}", .{ uploadData.logicalPath, taskResult.errorMessage orelse "undefined" });
                defer allocator.free(message);
                log.err(message);
                self.failedCount += 1;
                try self.recordImportOutcome(log, .{
                    .assetId = uploadData.assetId,
                    .logicalPath = uploadData.logicalPath,
                    .outcome = .failed,
                    .importedAt = try self.nowIsoString(),
                    .source = self.importSource,
                });
                try self.sendStringMessage(log, &.{
                    .{ "type", "import-failed" },
                    .{ "assetId", uploadData.assetId },
                    .{ "logicalPath", uploadData.logicalPath },
                });
                self.releaseFile(log, uploadData.filePath);
            }
        }
    }

    //
    // Saves what has been learnt when the scanner says it is caught up, and reports progress.
    // (Runs on the task's thread, which runs the scan.)
    //
    fn onScannerProgress(context: ?*anyopaque, io: std.Io, timers: Timers, log: ILog, scannerProgress: IAutoImportScannerProgress) void {
        const self: *ImportRun = @ptrCast(@alignCast(context.?));
        self.skippedBeforeOpening = scannerProgress.skippedAsAlreadyImported;

        // Save the hash cache and the import record once there is nothing left to import.
        //
        // Saving on a count alone only works for an import that ends, and this one may not:
        // automatic import brings in a handful of photos and then waits, so without this a mobile
        // that imported five photos and stayed running saved none of those entries, and the next run
        // hashed and copied the same photos again. Being caught up is the moment that matters, and
        // the moment it costs nothing: nothing more is coming, and hours may pass before anything is.
        //
        // It is deliberately not a timer. This task runs inside an embedded engine on a
        // mobile, where a timer fires outside the task's own control flow, can overlap the task's own
        // writes, and outlives the task if a clear is ever missed. This runs on the scanner's own
        // loop instead. Both writes cost nothing when nothing has changed, so repeating it on every
        // idle tick is free.
        self.scannerHasNothingLeft = scannerProgress.caughtUp;

        if (scannerProgress.caughtUp) {
            // Nudged from here because the escape above waits for the work in flight to finish, and
            // the last of that work finishes inside a completion callback that has already asked the
            // queue whether it should write. Without this an automatic import that brought in a
            // handful of photos and then went quiet would leave them in a part-filled batch, unwritten
            // until something else happened to arrive.
            self.scheduleProcessQueue(io, timers) catch |err| {
                log.exception("Could not set the timer of the database writer", err);
            };
        }

        if (scannerProgress.caughtUp and !self.flushing) {
            self.flushing = true;
            var flushOperation: CaughtUpFlushOperation = .{
                .run_state = self,
            };
            _ = swallowError(self.io, log, &flushOperation);
        }

        self.sendImportProgress(log, scannerProgress.currentItem) catch |err| {
            log.exception("Failed to send import progress", err);
        };
    }

    //
    // Reports what the run has done so far, so the panel on the Import page can show it without
    // waiting for the run to end. Sent by both kinds of import, because there is nothing about it
    // that is particular to one of them.
    //
    // The counters come from this task, because it is the one that knows them: it is what sends
    // import-success, import-skipped and import-failed per file.
    //
    fn sendImportProgress(self: *ImportRun, log: ILog, currentItem: ?[]const u8) !void {
        _ = log;
        const allocator = self.allocator;
        const importedCount: u64 = self.imported.items.len;
        const skippedCount: u64 = self.skipped.items.len;
        var message: std.json.ObjectMap = .empty;
        defer message.deinit(allocator);
        try message.put(allocator, "type", .{
            .string = "import-progress",
        });
        try message.put(allocator, "seen", .{
            .integer = @intCast(importedCount + skippedCount + self.failedCount + self.skippedBeforeOpening),
        });
        try message.put(allocator, "imported", .{
            .integer = @intCast(importedCount),
        });
        // What the import recognised, plus what the scanner recognised before it went to the
        // trouble of copying the photo out of the library at all.
        try message.put(allocator, "skipped", .{
            .integer = @intCast(skippedCount + self.skippedBeforeOpening),
        });
        try message.put(allocator, "skippedBeforeOpening", .{
            .integer = @intCast(self.skippedBeforeOpening),
        });
        try message.put(allocator, "failed", .{
            .integer = @intCast(self.failedCount),
        });
        if (currentItem) |item| {
            try message.put(allocator, "currentItem", .{
                .string = item,
            });
        }
        try self.services.sendEvent(self.io, self.allocator, std.json.Value{
            .object = message,
        });

        // The same counters again, as the job the interface lists and can cancel. Indeterminate,
        // because the scanner streams: how many files there are to import is not known until the
        // run that imports them has finished.
        if (self.data.job) |job_tag| {
            const progressMessage = try describeImportProgress(allocator, importedCount, skippedCount + self.skippedBeforeOpening, self.failedCount);
            // sendEvent serializes the value before it returns, so the description is freed afterwards.
            defer allocator.free(progressMessage);
            try self.services.sendEvent(self.io, self.allocator, .{
                .type = "job-progress",
                .job = .{
                    .id = job_tag.id,
                    .name = job_tag.name,
                    .cancelSource = job_tag.cancelSource,
                },
                .startedAt = self.runStartedAt,
                .progressMessage = progressMessage,
            });
        }
    }

    //
    // Queues one file the scanner found. Runs on the task's thread.
    //
    fn visitFile(context: ?*anyopaque, log: ILog, result: IScannedImportFile) anyerror!void {
        const self: *ImportRun = @ptrCast(@alignCast(context.?));
        const allocator = self.allocator;
        // The paths belong to the scanner that pushed the file, and are only valid during this call: the import keeps its own
        // copies of them.
        if (self.services.isCancelled(self.io, self.allocator)) {
            return;
        }

        if (result.cacheIdentity) |cacheIdentity| {
            try self.cacheKeysByPath.put(allocator, try allocator.dupe(u8, result.filePath), try allocator.dupe(u8, cacheIdentity.key));
        }

        try self.filesAwaitingHash.append(allocator, .{
            .filePath = try allocator.dupe(u8, result.filePath),
            .fileStat = .{
                .contentType = if (result.fileStat.contentType) |contentType| try allocator.dupe(u8, contentType) else null,
                .length = result.fileStat.length,
                .lastModified = result.fileStat.lastModified,
            },
            .contentType = try allocator.dupe(u8, result.contentType),
            .storageDescriptor = self.data.storageDescriptor,
            .hashCacheDir = self.hashCacheDir,
            .cacheIdentity = if (result.cacheIdentity) |cacheIdentity| .{
                .key = try allocator.dupe(u8, cacheIdentity.key),
                .length = cacheIdentity.length,
                .lastModified = cacheIdentity.lastModified,
            } else null,
            .logicalPath = try allocator.dupe(u8, result.logicalPath),
            .labels = result.labels,
            .googleApiKey = self.data.googleApiKey,
            .sessionId = self.data.sessionId,
            .dryRun = self.data.dryRun,
            .assetId = try self.services.task.worker.uuid_generator.generate(allocator, self.io),
        });
        try self.dispatchChildTasks(log);
    }

    //
    // Reports the scan's progress. Runs on the task's thread.
    //
    fn onScanProgress(context: ?*anyopaque, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
        const self: *ImportRun = @ptrCast(@alignCast(context.?));
        self.reportScanProgress(log, currentlyScanning, state) catch |err| {
            log.exception("Failed to report scan progress", err);
        };
    }

    //
    // The body of onScanProgress.
    //
    fn reportScanProgress(self: *ImportRun, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) !void {
        const allocator = self.allocator;
        const newIgnored = state.numFilesIgnored - self.prevIgnoredCount;
        self.prevIgnoredCount = state.numFilesIgnored;
        if (newIgnored > 0) {
            var message: std.json.ObjectMap = .empty;
            defer message.deinit(allocator);
            try message.put(allocator, "type", .{
                .string = "file-ignored",
            });
            try message.put(allocator, "count", .{
                .integer = @intCast(newIgnored),
            });
            try self.services.sendEvent(self.io, self.allocator, std.json.Value{
                .object = message,
            });
        }
        if (currentlyScanning) |scanning| {
            if (scanning.len > 0) {
                try self.sendStringMessage(log, &.{
                    .{ "type", "scan-progress" },
                    .{ "currentPath", scanning },
                });
            }
        }

        // The same progress a watching run reports. Nothing about it is particular to one
        // kind of import, so the panel shows either without knowing which it is watching.
        try self.sendImportProgress(log, currentlyScanning);
    }
};

//
// The operation onScannerProgress passes to swallowError when the scanner is caught up.
//
const CaughtUpFlushOperation = struct {
    // The import whose hash cache and import record are written.
    run_state: *ImportRun,

    //
    // Writes the hash cache and the import record.
    //
    pub fn run(self: *CaughtUpFlushOperation, io: std.Io, log: ILog) !void {
        const run_state = self.run_state;
        defer run_state.flushing = false;
        const written = run_state.pendingCacheWrites;
        run_state.pendingCacheWrites = 0;
        try run_state.localHashCache.save(run_state.allocator, io, log);
        try run_state.flushImportRecord(log);
        if (written > 0) {
            // Said out loud because an entry that is only in memory does nothing for the
            // next run: it would hash and copy the same file again.
            const message = try std.fmt.allocPrint(run_state.allocator, "Import saved {d} hash cache entries.", .{written});
            defer run_state.allocator.free(message);
            log.info(message);
        }
    }
};

//
// Decodes hex text to the bytes it stands for.
//
fn hexToBuffer(allocator: std.mem.Allocator, hex: []const u8) ![]const u8 {
    const buffer = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(buffer);
    return std.fmt.hexToBytes(buffer, hex);
}

//
// A value used as a number when adding up (a missing value counts as NaN).
//
fn jsNumber(value: BsonValue) f64 {
    return switch (value) {
        .number, .double => |number| number,
        .int32 => |number| @floatFromInt(number),
        .int64 => |number| @floatFromInt(number),
        .null => 0,
        .boolean => |boolean| if (boolean) 1 else 0,
        else => std.math.nan(f64),
    };
}

//
// The byte size of the original file, from the record's properties, or zero when it has none.
//
fn recordFileSize(assetRecord: BsonDocument) u64 {
    const properties = assetRecord.get("properties") orelse {
        return 0;
    };
    const document = switch (properties) {
        .document => |document| document,
        else => return 0,
    };
    const fileSize = document.get("fileSize") orelse {
        return 0;
    };
    const number = jsNumber(fileSize);
    if (std.math.isNan(number) or number < 0) {
        return 0;
    }
    return @intFromFloat(number);
}

//
// The `micro` field of the record, or null when the record has none.
//
fn recordMicro(assetRecord: BsonDocument) ?[]const u8 {
    const micro = assetRecord.get("micro") orelse {
        return null;
    };
    return switch (micro) {
        .string => |text| text,
        else => null,
    };
}

//
// Orchestrator handler for the import-assets task. Scans filesystem paths, hashes the files it finds
// (no more than maxConcurrentChildTasks of them at a time), deduplicates by content hash, uploads the ones
// that are new, and batches all database writes under a single write lock per batch.
// (Zig: the task data and output are JSON values holding IImportAssetsData and IImportAssetsResult.)
//
pub fn importAssetsHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const data = try std.json.parseFromValueLeaky(IImportAssetsData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    // parseFromValueLeaky allocates every string and slice of the struct on the allocator, with nothing that tracks them, so
    // they are freed here. `options` is a std.json.Value, which the parser returns by reference into taskData, so it is not owned.
    defer {
        for (data.paths) |importPath| {
            allocator.free(importPath);
        }
        allocator.free(data.paths);
        allocator.free(data.storageDescriptor.databasePath);
        if (data.storageDescriptor.encryptionKey) |encryptionKey| {
            allocator.free(encryptionKey);
        }
        if (data.googleApiKey) |googleApiKey| {
            allocator.free(googleApiKey);
        }
        allocator.free(data.sessionId);
        if (data.job) |job| {
            allocator.free(job.id);
            allocator.free(job.name);
            if (job.cancelSource) |cancelSource| {
                allocator.free(cancelSource);
            }
        }
    }
    const uuidGenerator = services.task.worker.uuid_generator;
    const maxConcurrentChildTasks = context.max_concurrent_child_tasks;

    if (maxConcurrentChildTasks < 1) {
        return errors.throwError("import-assets needs maxConcurrentChildTasks to be a whole number of at least 1, got {d}.", .{maxConcurrentChildTasks});
    }

    const isAuto = isAutoImport(data.options);

    const hashCacheDir = try getHashCacheDir(allocator, data.storageDescriptor.databasePath);
    defer allocator.free(hashCacheDir);

    const credentials = try resolveStorageCredentials(allocator, io, log, data.storageDescriptor.databasePath, data.storageDescriptor.encryptionKey, null, native_caller);
    // Frees the resolved key PEMs, their list, and the S3 credential strings when they were copied rather than borrowed.
    defer {
        for (credentials.encryptionKeyPems) |keyPem| {
            allocator.free(keyPem.privateKeyPem);
            allocator.free(keyPem.publicKeyPem);
        }
        allocator.free(credentials.encryptionKeyPems);
        if (credentials.s3ConfigIsOwned) {
            if (credentials.s3Config) |s3Config| {
                if (s3Config.region) |region| {
                    allocator.free(region);
                }
                allocator.free(s3Config.accessKeyId);
                allocator.free(s3Config.secretAccessKey);
                if (s3Config.endpoint) |endpoint| {
                    allocator.free(endpoint);
                }
            }
        }
        if (credentials.googleApiKeyIsOwned) {
            if (credentials.googleApiKey) |key| {
                allocator.free(key);
            }
        }
    }
    var loadedKeys = try loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    // The storage keeps the key map it is given, so the keys are freed last, after every use of the storage.
    defer loadedKeys.deinit(allocator);
    const databaseBaseDir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(databaseBaseDir);
    var created = try createStorage(allocator, io, databaseBaseDir, data.storageDescriptor.databasePath, credentials.s3Config, loadedKeys.options);
    // Frees the storage objects and strings, its copy of the encryption keys and the S3 client with its threads and sockets.
    defer created.deinit(allocator);
    var bsonDatabase = try BsonDatabase.init(allocator, created.storage, ".db/bson", uuidGenerator, services.task.worker.timestamp_provider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer bsonDatabase.deinit();
    const metadataCollection = try bsonDatabase.collection("metadata");

    const run = try allocator.create(ImportRun);
    defer allocator.destroy(run);
    run.* = .{
        .allocator = allocator,
        .io = io,
        .data = data,
        .services = services,
        .task_context = context,
        .imported = .empty,
        .skipped = .empty,
        .failedCount = 0,
        .runStartedAt = std.Io.Clock.real.now(io).toMilliseconds(),
        .scannerHasNothingLeft = false,
        .recordEntries = .empty,
        .flushing = false,
        .pendingCacheWrites = 0,
        .importSource = if (isAuto) .automatic else .manual,
        .hashCacheDir = hashCacheDir,
        .storage = created.storage,
        .rawStorage = created.rawStorage,
        .existingAssetIdsByHash = .empty,
        .localHashCache = try HashCache.init(allocator, hashCacheDir, false),
        .cacheKeysByPath = .empty,
        .hashesQueuedForImport = BufferSet.init(allocator),
        .filesAddedToCache = 0,
        .isProcessingQueue = false,
        .queue = undefined,
        .pendingDatabaseUpdates = .empty,
        .filesAwaitingHash = .empty,
        .filesAwaitingHashHead = 0,
        .assetsAwaitingUpload = .empty,
        .assetsAwaitingUploadHead = 0,
        .childTasksInFlight = 0,
        .processQueueTimer = null,
        .scanner = undefined,
        .skippedBeforeOpening = 0,
        .prevIgnoredCount = 0,
    };
    // Frees the run's lists, maps and the strings they own, on every exit path including an error.
    // Registered before the later defers so it runs after them: the final flush and the queue
    // shutdown still read what it frees.
    defer run.deinit();
    defer run.localHashCache.deinit(allocator);

    // Every hash the database already holds, and the asset it belongs to.
    //
    // Built once, here, rather than asked per file. The question is "have I already got this photo",
    // and it used to be answered by an index query inside every hash-file task, each of which built
    // its own database object so the collection's sort index cache never survived to be used twice.
    // On a Pixel 6 that was 69% of an import, and it grew as the database did: 373 milliseconds a
    // file early in a run, 4.3 seconds a file by the end of one.
    //
    // A snapshot taken at the start is enough, because anything added during the run is added to
    // hashesQueuedForImport below, which is checked as well.
    //
    try loadExistingHashes(run, log, metadataCollection);

    _ = try run.localHashCache.load(allocator, io, log);

    // A drain still due when the run ends is cleared, so its timer never runs on a run that is gone.
    defer if (run.processQueueTimer) |id| {
        timers.clearTimeout(id);
    };

    run.queue = try TaskQueue.init(allocator, services.task.worker.uuid_generator, data.sessionId);
    defer run.queue.deinit(io, allocator, log);

    //
    // Subscribe to task completions for hash-file and upload-asset tasks that belong
    // to this import session. The source filter prevents concurrent imports from
    // processing each other's completions.
    //
    _ = try run.queue.onTaskComplete(allocator, .{
        .context = run,
        .function = ImportRun.onTaskComplete,
    });

    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    const sessionUuid = try uuidGenerator.generate(allocator, io);
    defer allocator.free(sessionUuid);
    const sessionTempDir = try path.join(allocator, &.{ processTmpDir, "photosphere", sessionUuid });
    defer allocator.free(sessionTempDir);
    try ensureDir(io, sessionTempDir);

    // The manual scanner is a plain struct, so freeing it needs no deinit. It is declared here so it outlives the scan
    // and is freed when the handler returns rather than at the end of the branch that creates it.
    var manualScanner: ?*ManualImportScanner = null;
    defer if (manualScanner) |scanner| allocator.destroy(scanner);

    // The automatic scanner holds the maps of what it pushed until the run has finished with every
    // file, so both its entries and the scanner itself are freed here, after the scan and the last
    // release call.
    var autoScanner: ?*auto_import_scanner.AutoImportScanner = null;
    defer if (autoScanner) |scanner| {
        scanner.deinit(allocator);
        allocator.destroy(scanner);
    };

    // Where the files come from. The orchestrator below does not know which of the two it has: it
    // asks for files and takes what it is given. The only difference it can see is that a manual
    // scan returns when the paths have been walked, and an automatic one does not return until the
    // task is cancelled.
    if (isAuto) {
        autoScanner = try createAutoImportScanner(allocator, .{
            .importOptions = data.options.?,
            .storage = created.storage,
            .metadataCollection = metadataCollection,
            .localHashCache = &run.localHashCache,
            .sessionTempDir = sessionTempDir,
            .services = services,
            .nativeCaller = native_caller,
            .onProgress = .{
                .context = run,
                .function = ImportRun.onScannerProgress,
            },
        });
        run.scanner = autoScanner.?.importScanner();
    }
    else {
        manualScanner = try allocator.create(ManualImportScanner);
        manualScanner.?.* = ManualImportScanner.init(data.paths, .{
            .ignorePatterns = &.{".db"},
        }, sessionTempDir, uuidGenerator);
        run.scanner = manualScanner.?.importScanner();
    }

    defer {
        run.queue.shutdown(io, allocator, log);
        var removeOperation: RemoveSessionTempDirOperation = .{
            .dirPath = sessionTempDir,
        };
        _ = swallowError(io, log, &removeOperation);

        // Whatever has not reached the flush size yet. Written even when the import failed part way,
        // because what it did take in before failing is exactly what a user asking "what happened?"
        // wants to see.
        var flushOperation: FlushImportRecordOperation = .{
            .run_state = run,
        };
        _ = swallowError(io, log, &flushOperation);
    }

    try run.scanner.scan(allocator, io, log, timers, .{
        .context = run,
        .function = ImportRun.visitFile,
    }, .{
        .context = run,
        .function = ImportRun.onScanProgress,
    });

    //
    // Wait for all child tasks to complete.
    // If the task is cancelled, childQueue.shutdown() in the finally block
    // will resolve this immediately rather than waiting for the backlog.
    //
    try run.queue.awaitAllTasks(io, allocator, timers, log);

    // The queue says its tasks are finished, which is not the same as this import having finished
    // with them: a completion callback may still be recording what one of them did, and a hash
    // that has just come back may still be waiting for its upload to be queued. Ending here left
    // an uploaded asset with its database write never queued, so the file was uploaded and then
    // not in the database.
    while (run.childTasksInFlight > 0 or run.filesAwaitingHashCount() > 0 or run.assetsAwaitingUploadCount() > 0) {
        if (services.isCancelled(io, allocator)) {
            break;
        }
        try run.waitAWhile(log, timers, 50);
    }

    if (services.isCancelled(io, allocator)) {
        return try importAssetsResultToJson(allocator, runResult(run));
    }

    // Drain what a due timer would have, now, and wait for any in-progress batch to finish.
    if (run.processQueueTimer) |id| {
        timers.clearTimeout(id);
        run.processQueueTimer = null;
        run.processQueue(log) catch |err| {
            log.exception("Error processing pending database updates", err);
        };
    }

    while (run.isProcessingQueue) {
        try run.waitAWhile(log, timers, 100);
    }

    // Process any remaining items, retrying until the write lock is acquired.
    while (run.pendingDatabaseUpdates.items.len > 0) {
        const processed = try run.processPendingDatabaseUpdates(log, run.pendingDatabaseUpdates.items);
        if (!processed) {
            const message = try std.fmt.allocPrint(allocator, "Failed to acquire write lock for final {d} pending database updates; retrying.", .{run.pendingDatabaseUpdates.items.len});
            defer allocator.free(message);
            log.err(message);
            try run.waitAWhile(log, timers, 1000);
        }
        else {
            for (run.pendingDatabaseUpdates.items) |item| {
                // The removed buffer is the copy queued for this file, which this run owns.
                if (try run.hashesQueuedForImport.delete(item.expectedHash)) |queuedHash| {
                    allocator.free(queuedHash);
                }
                freePendingDatabaseUpdate(allocator, item);
            }
            run.pendingDatabaseUpdates.clearRetainingCapacity();
        }
    }

    saveHashCacheWithRetry(allocator, &run.localHashCache, io, log, "Failed to save hash cache");

    // The last word on what this run did, sent after the photos it queued have actually landed.
    //
    // Every other progress report goes out on a scanner tick, and the scanner stops ticking the
    // moment it has read the source to the end, which is well before the last photo it pushed
    // has been hashed, uploaded and written. Without this the run's final report says nothing
    // was imported and is never corrected, which is exactly what a mobile importing one photo
    // looked like: `0 imported` repeatedly, and then the run ended.
    try run.sendImportProgress(log, null);

    return try importAssetsResultToJson(allocator, runResult(run));
}

//
// Whether the raw options ask for an automatic import (`options.auto`).
//
fn isAutoImport(options: ?std.json.Value) bool {
    const value = options orelse {
        return false;
    };
    if (value != .object) {
        return false;
    }
    const auto = value.object.get("auto") orelse {
        return false;
    };
    return auto == .bool and auto.bool;
}

//
// The result object the handler returns.
//
fn runResult(run: *ImportRun) IImportAssetsResult {
    return .{
        .imported = run.imported.items,
        .skipped = run.skipped.items,
        .failedCount = run.failedCount,
    };
}

//
// Reads every record's hash into existingAssetIdsByHash.
//
// TODO: this is expensive: it reads and copies every record in the metadata collection at the start of every import,
// and it should be unnecessary. Look each file's hash up in the metadata collection's hash sort index as it is hashed,
// instead of building a map of the whole database.
//
fn loadExistingHashes(run: *ImportRun, log: ILog, metadataCollection: *IBsonCollection) !void {
    var next: ?[]const u8 = null;
    while (true) {
        const page = try metadataCollection.getAll(run.io, log, next);
        defer {
            // The records are copies that borrow their values from the shard's internal records, so only the lists the
            // collection allocated are freed here.
            for (@constCast(page.records)) |*record| {
                record.deinitFields(run.allocator);
            }
            run.allocator.free(page.records);
        }
        // The token the previous page returned belongs to the caller and is no longer needed once the next page is read.
        if (next) |token| {
            run.allocator.free(token);
        }
        for (page.records) |record| {
            const hash = record.get("hash") orelse {
                continue;
            };
            if (hash != .string or hash.string.len == 0) {
                continue;
            }
            const recordId = record.get("_id") orelse {
                return errors.throwError("Record has no _id", .{});
            };
            try run.existingAssetIdsByHash.put(run.allocator, hash.string, recordId.string);
        }
        next = page.next;
        if (next == null) {
            break;
        }
    }
}
