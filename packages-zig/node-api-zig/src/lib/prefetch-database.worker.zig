const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const task_queue_zig = @import("ziggy").task_queue;
const api = @import("api-zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const tree = @import("tree.zig");
const media_file_database = @import("media-file-database.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const batchGenerator = utils.batch_generator.batchGenerator;
const IStorage = storage_zig.storage.IStorage;
const walk_directory = storage_zig.walk_directory;
const walkDirectory = walk_directory.walkDirectory;
const DirectoryWalker = walk_directory.DirectoryWalker;
const IJobTag = task_queue_zig.types.IJobTag;
const openStorage = open_storage.openStorage;
const loadMerkleTree = tree.loadMerkleTree;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const LARGE_FILE_TIMEOUT = api.constants.LARGE_FILE_TIMEOUT;

//
// Number of simultaneous file fetch requests during prefetch.
//
const PREFETCH_CONCURRENCY = 3;

//
// Input data for the prefetch-database task.
// (The `= ""` and `= null` defaults let std.json parse data that leaves keys out.)
//
pub const IPrefetchDatabaseData = struct {
    //
    // Path to the partial database to prefetch.
    //
    databasePath: []const u8 = "",

    //
    // Names the job this task belongs to, so filling a replica in shows up in the interface's job
    // list. It carries no cancel source: a background pass is queued by the host under a source the
    // interface never learns, and it is switched off from Settings rather than stopped from the job
    // list.
    //
    job: ?IJobTag = null,
};

//
// What one prefetch pass did, which is what tells the background loop whether to keep going.
//
// A pass that fetched nothing and found nothing missing has filled the replica in, and the loop that
// asked for it can stop until a database is opened again. Anything else means there is more to do, or
// that something is in the way, and the loop asks again after its gap.
//
pub const IPrefetchDatabaseResult = struct {
    //
    // How many files this pass copied down from the origin.
    //
    filesFetched: u64,

    //
    // How many files this pass found missing and did not copy, because it was cancelled part way
    // through. Zero when the pass got to the end of what it found.
    //
    filesStillMissing: u64,
};

//
// Gets the config's origin when it is a non-empty string, and null otherwise.
//
fn configOrigin(config: ?std.json.Parsed(std.json.Value)) ?[]const u8 {
    const parsed = config orelse {
        return null;
    };
    const value = parsed.value;
    const object = switch (value) {
        .object => |object| object,
        else => {
            return null;
        },
    };
    const origin = object.get("origin") orelse {
        return null;
    };
    return switch (origin) {
        .string => |text| if (text.len > 0) text else null,
        else => null,
    };
}

//
// Yields file paths that exist in origin but are missing locally,
// covering thumbnails and the BSON database (collections + sort indexes).
// An iterator: call `next` for each path.
//
const MissingFilesIterator = struct {
    // Allocates the walks and the paths.
    allocator: std.mem.Allocator,

    // Used for the storage calls.
    io: std.Io,

    // The storage the files are fetched from.
    originStorage: IStorage,

    // The partial replica the files are fetched into.
    localStorage: IStorage,

    // The directories walked, in order.
    dirs: []const []const u8 = &.{ "thumb", ".db/bson" },

    // The index of the next directory of `dirs` to walk.
    dirIndex: usize = 0,

    // The walk of the current directory, or null between directories.
    walker: ?DirectoryWalker = null,

    //
    // Frees the walk of the directory in progress, if there is one. Safe to call when the iterator is finished.
    //
    pub fn deinit(self: *MissingFilesIterator) void {
        if (self.walker) |*walker| {
            walker.deinit();
        }
        self.walker = null;
    }

    //
    // Returns the next missing file, or null when every directory has been walked.
    //
    pub fn next(self: *MissingFilesIterator, log: ILog) !?[]const u8 {
        while (true) {
            if (self.walker == null) {
                if (self.dirIndex >= self.dirs.len) {
                    return null;
                }
                self.walker = try walkDirectory(self.allocator, self.io, self.originStorage, self.dirs[self.dirIndex], &walk_directory.default_ignore_patterns);
                self.dirIndex += 1;
            }
            const file = try self.walker.?.next(log) orelse {
                // The walk is finished, so the walker's own allocations are freed now rather than at the end of the pass.
                self.deinit();
                continue;
            };
            if (!try self.localStorage.fileExists(self.allocator, self.io, file.fileName)) {
                return file.fileName;
            }
            // The file the replica already has is skipped, and the path the walk gave for it is this iterator's to free.
            self.allocator.free(file.fileName);
        }
    }
};

//
// Copies one missing file down from the origin, with its own allocator, which is freed when the file is done.
//
const FetchFileTask = struct {
    // The storage the file is fetched from.
    originStorage: IStorage,

    // The partial replica the file is fetched into.
    localStorage: IStorage,

    // The file to fetch.
    filePath: []const u8,

    // The error the fetch failed with, or null when it succeeded.
    failure: ?anyerror = null,

    // The message of the error the fetch failed with, captured on the thread that ran it.
    errorRecord: errors.ErrorRecord = .{},

    //
    // Fetches the file, recording the error when it fails.
    //
    fn run(self: *FetchFileTask, io: std.Io, log: ILog) void {
        // One fetched file's work lives here, including the copy's temporary data, and is freed when the task ends.
        // TODO: On an S3 origin this also frees the request call that readStream leaves unfreed. It cannot be removed
        // until that ownership is fixed. See docs/s3-call-ownership-problem.md.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        self.fetch(arena.allocator(), io, log) catch |err| {
            self.failure = err;
            errors.captureError(&self.errorRecord);
        };
    }

    //
    // Fetches the file.
    //
    fn fetch(self: *FetchFileTask, allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
        // The long timeout, because this is a file copy and a file copy is allowed to take a
        // while. `retry`'s thirty second default was what applied here, and the metadata hash
        // index of a real database is nine files of about 13 MB each: a mobile cannot pull one of
        // those down and write it in thirty seconds, so each timed out, was retried, timed out
        // again, and eventually one exhausted its attempts and took the whole prefetch with it.
        // Measured on a Pixel 6, that killed the prefetch 38 minutes in, with every thumbnail
        // already fetched and the index files left behind.
        //
        // sync.zig and replicate.zig pass it at exactly this point in their own copy loops and
        // sync.zig carries a comment about having been bitten by it on a mobile. This is the same
        // mistake in a third place.
        var copyOperation: retry_operations.CopyStreamOperation("async () => {\n        const stream = await originStorage.readStream(filePath);\n        await localStorage.writeStream(filePath, undefined, stream);\n      }") = .{
            .sourceStorage = self.originStorage,
            .destStorage = self.localStorage,
            .fileName = self.filePath,
            .contentType = null,
        };
        try retry(allocator, io, log, &copyOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, try std.fmt.allocPrint(allocator, "Failed to prefetch {s}", .{self.filePath}));
    }
};

//
// Fetches a batch of files, one after another, and throws the error of the first one that failed.
//
fn fetchBatch(allocator: std.mem.Allocator, io: std.Io, log: ILog, originStorage: IStorage, localStorage: IStorage, batch: []const []const u8) !void {
    const tasks = try allocator.alloc(FetchFileTask, batch.len);
    defer allocator.free(tasks);
    for (batch, tasks) |filePath, *task| {
        task.* = .{
            .originStorage = originStorage,
            .localStorage = localStorage,
            .filePath = filePath,
        };
    }

    // The files of a batch are fetched one after another, on the task's own thread.
    for (tasks) |*task| {
        task.run(io, log);
    }

    for (tasks) |*task| {
        if (task.failure) |failure| {
            errors.restoreError(&task.errorRecord);
            return failure;
        }
    }
}

//
// Converts the prefetch result to the JSON value returned as the task output.
//
fn prefetchResultToJson(allocator: std.mem.Allocator, result: IPrefetchDatabaseResult) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, result, .{});
}

//
// Task handler that pre-fetches all files missing from a partial database replica.
//
// Fetches thumbnails and BSON database files (collections + sort indexes) that
// are missing from the local replica, copying them from origin storage.
//
// Exits immediately when called against a full (non-partial) database.
// The task data and output are JSON values holding IPrefetchDatabaseData and IPrefetchDatabaseResult.
//
pub fn prefetchDatabaseHandler(
    services: ziggy.task_runner.TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = try std.json.parseFromValue(IPrefetchDatabaseData, allocator, taskData, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const data = parsed.value;
    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const runStartedAt = std.Io.Clock.real.now(io).toMilliseconds();

    // Each stage before the first progress message is logged. In the Release iOS app smoke job scenario 58's prefetch logged
    // "Filling in" and then nothing for three minutes, never reaching that message, which left no way to tell a task that never
    // started from one stuck opening the replica or the origin.
    const startedMessage = try std.fmt.allocPrint(allocator, "Prefetch started for \"{s}\"", .{data.databasePath});
    defer allocator.free(startedMessage);
    log.verbose(startedMessage);

    //
    // Nothing to fetch is a result, not a failure, and both of the ways of having nothing to fetch
    // are answered the same way: no files copied and none left behind, which is what tells the
    // background loop the replica is complete and it can stop asking.
    //
    const nothingToFetch: IPrefetchDatabaseResult = .{
        .filesFetched = 0,
        .filesStillMissing = 0,
    };

    //
    // Check whether this is a partial database. Skip immediately for full databases.
    //
    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var local = try openStorage(allocator, io, log, base_dir, data.databasePath, null, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer local.deinit(allocator);
    const localStorage = local.storage;
    const rawStorage = local.rawStorage;
    const replicaMessage = try std.fmt.allocPrint(allocator, "Prefetch opened the replica \"{s}\"", .{data.databasePath});
    defer allocator.free(replicaMessage);
    log.verbose(replicaMessage);
    var merkleTree = try loadMerkleTree(allocator, io, log, localStorage);
    // The tree and every node and string it was deserialized into belong to this handler.
    defer if (merkleTree) |*loadedTree| loadedTree.deinit(allocator);
    if (merkleTree == null or !media_file_database.isPartialDatabase(merkleTree.?.databaseMetadata)) {
        return try prefetchResultToJson(allocator, nothingToFetch);
    }

    //
    // Load the database config to find the origin URL.
    //
    const config = try loadDatabaseConfig(allocator, io, log, rawStorage);
    defer {
        if (config) |configParsed| {
            configParsed.deinit();
        }
    }
    const origin = configOrigin(config) orelse {
        return try prefetchResultToJson(allocator, nothingToFetch);
    };

    const openingOriginMessage = try std.fmt.allocPrint(allocator, "Prefetch opening the origin {s}", .{origin});
    defer allocator.free(openingOriginMessage);
    log.verbose(openingOriginMessage);
    var originOpened = try openStorage(allocator, io, log, base_dir, origin, null, null, native_caller);
    // The origin's result owns its storage objects, keys and S3 client, released like the replica's.
    defer originOpened.deinit(allocator);
    const originStorage = originOpened.storage;
    const openedOriginMessage = try std.fmt.allocPrint(allocator, "Prefetch opened the origin {s}", .{origin});
    defer allocator.free(openedOriginMessage);
    log.verbose(openedOriginMessage);

    var missingFiles: MissingFilesIterator = .{
        .allocator = allocator,
        .io = io,
        .originStorage = originStorage,
        .localStorage = localStorage,
    };
    // The walk in progress owns the paths it has not yielded yet, so it is finished with on every way out of the pass.
    defer missingFiles.deinit();

    var filesFetched: u64 = 0;
    var filesStillMissing: u64 = 0;

    // The job the interface lists. Sent before the walk starts, because walking the origin is itself
    // minutes of work on a mobile and a job that appears only once bytes move looks like nothing is
    // happening.
    if (data.job) |job_tag| {
        try services.sendEvent(io, allocator, .{
            .type = "job-progress",
            .job = .{
                .id = job_tag.id,
                .name = job_tag.name,
                .cancelSource = job_tag.cancelSource,
            },
            .startedAt = runStartedAt,
            .progressMessage = @as(?[]const u8, null),
        });
    }

    //
    // Fetch missing files PREFETCH_CONCURRENCY at a time without accumulating them in memory.
    //
    var batches = batchGenerator([]const u8, allocator, &missingFiles, PREFETCH_CONCURRENCY);
    while (try batches.next(log)) |batch| {
        // The batch and every path in it were allocated for this pass. The paths are the walk's and were handed over to the
        // batch, so they are freed once the batch has been fetched (or is left behind by a cancellation).
        defer {
            for (batch) |filePath| {
                allocator.free(filePath);
            }
            allocator.free(batch);
        }
        if (services.isCancelled(io, allocator)) {
            // The batch was drawn from the walk and is not going to be fetched, so it is left behind.
            // Reporting it is what stops the loop reading a cancelled pass as a finished one.
            filesStillMissing += batch.len;
            break;
        }
        try fetchBatch(allocator, io, log, originStorage, localStorage, batch);
        filesFetched += batch.len;

        if (data.job) |job_tag| {
            const progressMessage = try std.fmt.allocPrint(allocator, "{d} files fetched", .{filesFetched});
            defer allocator.free(progressMessage);
            try services.sendEvent(io, allocator, .{
                .type = "job-progress",
                .job = .{
                    .id = job_tag.id,
                    .name = job_tag.name,
                    .cancelSource = job_tag.cancelSource,
                },
                .startedAt = runStartedAt,
                .progressMessage = progressMessage,
            });
        }
    }

    return try prefetchResultToJson(allocator, .{
        .filesFetched = filesFetched,
        .filesStillMissing = filesStillMissing,
    });
}
