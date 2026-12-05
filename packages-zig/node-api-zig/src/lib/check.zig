const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const api = @import("api-zig");
const storage_zig = @import("storage-zig");
const task_queue_zig = @import("ziggy").task_queue;
const hash_cache = @import("hash-cache.zig");
const file_scanner = @import("file-scanner.zig");
const media_file_database = @import("media-file-database.zig");
const check_worker = @import("check.worker.zig");
const create_auto_import_scanner = @import("create-auto-import-scanner.zig");
const errors = utils.errors;
const retryOrLog = utils.retry_or_log.retryOrLog;
const swallowError = utils.swallow_error.swallowError;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const getHashCacheDir = hash_cache.getHashCacheDir;
const HashCache = hash_cache.HashCache;
const scanPaths = file_scanner.scanPaths;
const FileScannedResult = file_scanner.FileScannedResult;
const ScannerState = file_scanner.ScannerState;
const IAddSummary = media_file_database.IAddSummary;
const TaskStatus = task_queue_zig.types.TaskStatus;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const Timers = @import("ziggy").timers.Timers;
const ITaskResult = task_queue_zig.types.ITaskResult;
const ICheckFileData = check_worker.ICheckFileData;
const ICheckFileResult = check_worker.ICheckFileResult;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const saveHashCacheSwallowed = create_auto_import_scanner.saveHashCacheSwallowed;
const saveHashCacheWithRetry = create_auto_import_scanner.saveHashCacheWithRetry;
const parseISOString = storage_zig.storage.parseISOString;

//
// Progress callback for checkPaths that includes the current summary
// (Zig: a closure; `function` is called with `context`. The values are only valid during the call.)
//
pub const CheckPathsProgressCallback = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function. The allocator is the caller's own, and is only valid during the call.
    function: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, log: ILog, currentlyScanning: ?[]const u8, summary: *const IAddSummary) void,
};

//
// What the callbacks checkPaths registers share.
//
const CheckPathsState = struct {
    // Allocates the task data and the parsed task results.
    allocator: std.mem.Allocator,

    // Saves the hash cache.
    io: std.Io,

    // The running summary.
    summary: IAddSummary,

    // The hash cache of the database, updated with the hashes the tasks compute.
    localHashCache: *HashCache,

    // How many hashes were added to the cache.
    filesAddedToCache: u64,

    // The queue the check-file tasks are added to.
    queue: *TaskQueue,

    // Identifies the database for the tasks.
    storageDescriptor: IDatabaseDescriptor,

    // The directory of the hash cache.
    hashCacheDir: []const u8,

    // Called as files are scanned.
    progressCallback: ?CheckPathsProgressCallback,

    //
    // Registers a callback to integrate results as tasks complete.
    //
    fn onTaskComplete(context: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: Timers, log: ILog, result: ITaskResult) anyerror!void {
        const self: *CheckPathsState = @ptrCast(@alignCast(context.?));
        const allocator = self.allocator;
        const inputs_parsed = try std.json.parseFromValue(ICheckFileData, allocator, result.inputs, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
        defer inputs_parsed.deinit();
        const inputs = inputs_parsed.value;

        if (result.status == TaskStatus.Succeeded) {

            self.summary.filesProcessed += 1;

            const check_result_parsed = try std.json.parseFromValue(ICheckFileResult, allocator, result.outputs.?, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            });
            defer check_result_parsed.deinit();
            const checkResult = check_result_parsed.value;

            // Add hash to cache if computation was successful and hash wasn't already in cache
            if (checkResult.hashedFile) |hashedFile| {
                if (!checkResult.hashFromCache) {
                    var hash: [32]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&hash, hashedFile.hash);
                    const lastModified = parseISOString(hashedFile.lastModified) orelse {
                        return errors.throwError("Invalid lastModified \"{s}\" in the result of check-file", .{hashedFile.lastModified});
                    };
                    try self.localHashCache.addHash(allocator, inputs.filePath, .{
                        .hash = &hash,
                        .lastModified = lastModified.epochMilliseconds,
                        .length = hashedFile.length,
                    });

                    self.filesAddedToCache += 1;

                    // Save cache periodically (every 100 files added to cache)
                    if (self.filesAddedToCache % 100 == 0) {

                        saveHashCacheSwallowed(allocator, self.localHashCache, self.io, log);
                    }
                }

                // Use database lookup result from worker
                // Use logicalPath for display (always set)
                if (checkResult.matchingRecordsCount > 0) {
                    log.verbose(try std.fmt.allocPrint(allocator, "File \"{s}\" with hash \"{s}\", matches {d} existing records.", .{ inputs.logicalPath, hashedFile.hash, checkResult.matchingRecordsCount }));
                    self.summary.filesAlreadyAdded += 1;
                }
                else {
                    log.verbose(try std.fmt.allocPrint(allocator, "File \"{s}\" has not been added to the media file database.", .{inputs.logicalPath}));
                    self.summary.filesAdded += 1;
                    self.summary.totalSize += @floatFromInt(inputs.fileStat.length);
                }
            }
            else {
                log.err(try std.fmt.allocPrint(allocator, "Failed to get hash for file {s}", .{inputs.logicalPath}));
                self.summary.filesFailed += 1;
            }
        }
        else if (result.status == TaskStatus.Failed) {
            const logicalPath = if (inputs.logicalPath.len > 0) inputs.logicalPath else "unknown";
            const errorMessage = result.errorMessage orelse "";
            const message = try std.fmt.allocPrint(allocator, "Failed to check file \"{s}\": {s}", .{ logicalPath, errorMessage });
            if (result.@"error") |taskError| {
                errors.recordError(taskError.name, "{s}", .{taskError.message});
                log.exception(message, error.Thrown);
            }
            else {
                log.err(message);
            }
            self.summary.filesFailed += 1;
            self.summary.filesProcessed += 1;
        }
    }

    //
    // Queues a check-file task for a scanned file.
    //
    fn visitFile(context: ?*anyopaque, log: ILog, result: FileScannedResult) anyerror!void {
        const self: *CheckPathsState = @ptrCast(@alignCast(context.?));
        const allocator = self.allocator;
        // The scanner hands over the path it made for this file, and the check keeps its own copy in the task text.
        defer allocator.free(result.filePath);
        defer if (result.logicalPath.ptr != result.filePath.ptr or result.logicalPath.len != result.filePath.len) allocator.free(result.logicalPath);

        // Queue all files for worker processing (workers will check cache and database)
        const data: ICheckFileData = .{
            .filePath = result.filePath,
            .fileStat = result.fileStat,
            .contentType = result.contentType,
            .storageDescriptor = self.storageDescriptor,
            .hashCacheDir = self.hashCacheDir,
            .logicalPath = result.logicalPath,
        };
        const text = try std.json.Stringify.valueAlloc(allocator, data, .{
            .emit_null_optional_fields = false,
        });
        defer allocator.free(text);
        const taskData = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
        defer taskData.deinit();
        const taskId = try self.queue.addTask(self.io, allocator, log, "check-file", taskData.value, null, null);
        allocator.free(taskId);
    }

    //
    // Reports scanning progress.
    //
    fn onScanProgress(context: ?*anyopaque, log: ILog, currentlyScanning: ?[]const u8, state: *const ScannerState) void {
        const self: *CheckPathsState = @ptrCast(@alignCast(context.?));
        self.summary.filesIgnored = @floatFromInt(state.numFilesIgnored);
        if (self.progressCallback) |progressCallback| {
            progressCallback.function(progressCallback.context, self.allocator, log, currentlyScanning, &self.summary);
        }
    }
};

//
// Checks a list of files or directories to find files already added to the media file database.
//
pub fn checkPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    timers: Timers,
    storageDescriptor: IDatabaseDescriptor,
    paths: []const []const u8,
    progressCallback: ?CheckPathsProgressCallback,
    uuidGenerator: IUuidGenerator,
    sessionTempDir: []const u8,
) !IAddSummary {
    // Create hash cache for file hashing optimization
    const hashCacheDir = try getHashCacheDir(allocator, storageDescriptor.databasePath);
    var localHashCache = try HashCache.init(allocator, hashCacheDir, false);
    defer localHashCache.deinit(allocator);
    _ = try localHashCache.load(allocator, io, log);

    const queue = try TaskQueue.init(allocator, uuidGenerator, storageDescriptor.databasePath);
    defer queue.deinit(io, allocator, log);
    defer queue.shutdown(io, allocator, log);

    var state: CheckPathsState = .{
        .allocator = allocator,
        .io = io,
        .summary = .{
            .filesAdded = 0,
            .filesAlreadyAdded = 0,
            .filesIgnored = 0,
            .filesFailed = 0,
            .filesProcessed = 0,
            .totalSize = 0,
            .averageSize = 0,
        },
        .localHashCache = &localHashCache,
        .filesAddedToCache = 0,
        .queue = queue,
        .storageDescriptor = storageDescriptor,
        .hashCacheDir = hashCacheDir,
        .progressCallback = progressCallback,
    };

    //
    // Registers a callback to integrate results as tasks complete.
    //
    _ = try queue.onTaskComplete(allocator, .{
        .context = &state,
        .function = CheckPathsState.onTaskComplete,
    });

    //
    // Queue up all checking tasks as files are scanned.
    // All files are queued - workers will check cache and database.
    //
    try scanPaths(allocator, io, log, paths, .{
        .context = &state,
        .function = CheckPathsState.visitFile,
    }, .{
        .context = &state,
        .function = CheckPathsState.onScanProgress,
    }, .{
        .ignorePatterns = &.{".db"},
    }, sessionTempDir, uuidGenerator);

    //
    // Wait for all tasks to complete.
    //
    try queue.awaitAllTasks(io, allocator, timers, log);

    // Final save of hash cache
    saveHashCacheWithRetry(allocator, &localHashCache, io, log, "Failed to save hash cache");

    state.summary.averageSize = if (state.summary.filesAdded > 0) @floor(state.summary.totalSize / state.summary.filesAdded) else 0;
    return state.summary;
}
