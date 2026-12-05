const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const TaskServices = ziggy.task_runner.TaskServices;
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const task_queue_zig = @import("ziggy").task_queue;
const api = @import("api-zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const tree = @import("tree.zig");
const sync = @import("sync.zig");
const bson_json = @import("bson-json.zig");
const errors = utils.errors;
const IJobTag = task_queue_zig.types.IJobTag;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const merkleTreeExists = tree.merkleTreeExists;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const syncDatabases = sync.syncDatabases;
const SyncChangeCallback = sync.SyncChangeCallback;
const ISyncDatabaseData = api.sync_database_types.ISyncDatabaseData;
const ISyncChange = api.sync_database_types.ISyncChange;
const ISyncBatchEvent = api.sync_database_types.ISyncBatchEvent;
const ISyncSkippedEvent = api.sync_database_types.ISyncSkippedEvent;
const ISyncCompletedEvent = api.sync_database_types.ISyncCompletedEvent;

//
// Number of changes to accumulate before flushing a sync-batch message.
//
const SYNC_BATCH_SIZE = 50;

//
// Gets `config?.origin` when it is a non-empty string (null otherwise).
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
// Converts a task event to the JSON value that is sent.
//
fn messageToJson(allocator: std.mem.Allocator, message: anytype) !std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(allocator, message, .{});
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Accumulates changes and flushes them as sync-batch task events in groups of SYNC_BATCH_SIZE.
//
const SyncBatcher = struct {
    // Allocates the batches and their messages.
    allocator: std.mem.Allocator,

    // The services the messages are sent with.
    services: TaskServices,

    // The path of the local database (data.databasePath).
    databasePath: []const u8,

    // The job the task belongs to (data.job).
    job: ?IJobTag,

    // When the handler started (runStartedAt).
    runStartedAt: i64,

    // How many records have moved so far, so the job row says more than that a sync is running.
    changesSynced: u64 = 0,

    // Accumulates changes and flushes them as sync-batch task events in groups of SYNC_BATCH_SIZE.
    pendingBatch: std.ArrayList(ISyncChange) = .empty,

    //
    // Sends the pending changes as one sync-batch message.
    //
    fn flushBatch(self: *SyncBatcher, io: std.Io, log: utils.log.ILog) !void {
        _ = log;
        if (self.pendingBatch.items.len == 0) {
            return;
        }

        var added: std.ArrayList(std.json.Value) = .empty;
        var updated: std.ArrayList(std.json.Value) = .empty;
        var deletedIds: std.ArrayList([]const u8) = .empty;

        // Frees the containers the conversions allocated once the batch has been serialized into its event. Their
        // strings and keys are the BSON records' own slices, so those are left alone, and the lists are freed too.
        defer {
            const JsonContainers = struct {
                fn free(innerAllocator: std.mem.Allocator, value: *std.json.Value) void {
                    switch (value.*) {
                        .array => |*array| {
                            for (array.items) |*nestedItem| {
                                free(innerAllocator, nestedItem);
                            }
                            array.deinit();
                        },
                        .object => |*object| {
                            for (object.values()) |*nestedValue| {
                                free(innerAllocator, nestedValue);
                            }
                            object.deinit(innerAllocator);
                        },
                        else => {},
                    }
                }
            };
            for (added.items) |*value| {
                JsonContainers.free(self.allocator, value);
            }
            for (updated.items) |*value| {
                JsonContainers.free(self.allocator, value);
            }
            added.deinit(self.allocator);
            updated.deinit(self.allocator);
            deletedIds.deinit(self.allocator);
            // The batch owns the asset documents; free each once its message has been sent.
            for (self.pendingBatch.items) |*change| {
                if (change.asset) |*asset| {
                    asset.deinitFields(self.allocator);
                }
            }
            self.pendingBatch.deinit(self.allocator);
            self.pendingBatch = .empty;
        }

        for (self.pendingBatch.items) |change| {
            if (change.type == .added and change.asset != null) {
                try added.append(self.allocator, .{ .object = try bson_json.bsonDocumentToJsonObject(self.allocator, change.asset.?) });
            }
            else if (change.type == .updated and change.asset != null) {
                try updated.append(self.allocator, .{ .object = try bson_json.bsonDocumentToJsonObject(self.allocator, change.asset.?) });
            }
            else if (change.type == .deleted and change.assetId != null and change.assetId.?.len > 0) {
                try deletedIds.append(self.allocator, change.assetId.?);
            }
        }

        const batchMessage: ISyncBatchEvent = .{
            .type = "sync-batch",
            .databasePath = self.databasePath,
            .added = added.items,
            .updated = updated.items,
            .deletedIds = deletedIds.items,
        };
        const batchJson = try messageToJson(self.allocator, batchMessage);
        defer batchJson.deinit();
        try self.services.sendEvent(io, self.allocator, batchJson.value);

        self.changesSynced += added.items.len + updated.items.len + deletedIds.items.len;
        if (self.job) |job_tag| {
            const progressMessage = try std.fmt.allocPrint(self.allocator, "{d} changes synced", .{self.changesSynced});
            defer self.allocator.free(progressMessage);
            try self.services.sendEvent(io, self.allocator, .{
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
    // Adds a change to the pending batch, flushing the batch when it is full.
    //
    fn onLocalChange(callbackContext: ?*anyopaque, io: std.Io, log: utils.log.ILog, change: ISyncChange) anyerror!void {
        const self: *SyncBatcher = @ptrCast(@alignCast(callbackContext.?));
        try self.pendingBatch.append(self.allocator, change);
        if (self.pendingBatch.items.len >= SYNC_BATCH_SIZE) {
            try self.flushBatch(io, log);
        }
    }
};

//
// Syncs the local database with its origin and sends the events about it.
// (Zig has no try block that can be left with return and still reach a catch, so this is a function of its own.)
// baseDir is the directory a relative database or origin path is resolved against.
//
fn syncDatabase(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    baseDir: []const u8,
    data: ISyncDatabaseData,
    services: TaskServices,
    runStartedAt: i64,
) anyerror!void {
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const uuidGenerator = services.task.worker.uuid_generator;
    const timestampProvider = services.task.worker.timestamp_provider;
    const sessionId = services.task.worker.session_id;

    var local = try openStorage(allocator, io, log, baseDir, data.databasePath, null, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer local.deinit(allocator);
    const localStorage = local.storage;
    const localRawStorage = local.rawStorage;

    const config = try loadDatabaseConfig(allocator, io, log, localRawStorage);
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    const origin = configOrigin(config) orelse {
        const reason = "no origin configured";
        const skipLog = try std.fmt.allocPrint(allocator, "Sync skipped for \"{s}\": {s}", .{ data.databasePath, reason });
        defer allocator.free(skipLog);
        log.info(skipLog);
        const skippedMessage: ISyncSkippedEvent = .{
            .type = "sync-skipped",
            .databasePath = data.databasePath,
            .reason = reason,
        };
        const skippedJson = try messageToJson(allocator, skippedMessage);
        defer skippedJson.deinit();
        try services.sendEvent(io, allocator, skippedJson.value);
        return;
    };

    // Open the origin storage up-front so credentials, encryption keys, etc. are resolved via
    // the standard openStorage path. The connectivity check then runs against that storage,
    // which avoids false-negative skips when the origin needs credentials the worker would not
    // otherwise have (e.g. S3 origins registered in databases.toml with an s3_key).
    var originOpened = try openStorage(allocator, io, log, baseDir, origin, null, null, native_caller);
    // The origin's result owns its storage objects, keys and S3 client, released like the local one.
    defer originOpened.deinit(allocator);
    const originStorage = originOpened.storage;
    const originRawStorage = originOpened.rawStorage;

    const connected = try merkleTreeExists(allocator, io, originStorage);
    if (!connected) {
        const reason = try std.fmt.allocPrint(allocator, "origin not accessible ({s})", .{origin});
        defer allocator.free(reason);
        const skipLog = try std.fmt.allocPrint(allocator, "Sync skipped for \"{s}\": {s}", .{ data.databasePath, reason });
        defer allocator.free(skipLog);
        log.info(skipLog);
        const skippedMessage: ISyncSkippedEvent = .{
            .type = "sync-skipped",
            .databasePath = data.databasePath,
            .reason = reason,
        };
        const skippedJson = try messageToJson(allocator, skippedMessage);
        defer skippedJson.deinit();
        try services.sendEvent(io, allocator, skippedJson.value);
        return;
    }

    const startLog = try std.fmt.allocPrint(allocator, "Sync started for \"{s}\" (origin: {s})", .{ data.databasePath, origin });
    defer allocator.free(startLog);
    log.info(startLog);

    const startedJson = try messageToJson(allocator, .{
        .type = "sync-started",
        .databasePath = data.databasePath,
    });
    defer startedJson.deinit();
    try services.sendEvent(io, allocator, startedJson.value);

    // The job the interface lists. Sent here rather than at the top of the handler so a sync
    // that returns early, having found no origin or an unreachable one, never puts a row up for
    // work it did not do.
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

    var localDb = try createMediaFileDatabase(allocator, localStorage, uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer localDb.deinit();

    var originDb = try createMediaFileDatabase(allocator, originStorage, uuidGenerator, timestampProvider);
    defer originDb.deinit();

    var batcher: SyncBatcher = .{
        .allocator = allocator,
        .services = services,
        .databasePath = data.databasePath,
        .job = data.job,
        .runStartedAt = runStartedAt,
    };

    // source = local, target = origin.
    // syncDatabases pulls target → source then pushes source → target.
    // So local receives origin changes, then origin receives local changes.
    // syncDatabases records lastSyncedAt and the content hash in both state files when it runs.
    const result = try syncDatabases(
        allocator,
        io,
        log,
        localStorage,
        localRawStorage,
        localDb.bsonDatabase,
        originStorage,
        originRawStorage,
        originDb.bsonDatabase,
        sessionId,
        SyncChangeCallback{
            .context = &batcher,
            .function = SyncBatcher.onLocalChange,
        },
    );

    // Flush any remaining changes that didn't fill a full batch.
    try batcher.flushBatch(io, log);

    if (result.synced) {
        const completedLog = try std.fmt.allocPrint(allocator, "Sync completed for \"{s}\"", .{data.databasePath});
        defer allocator.free(completedLog);
        log.info(completedLog);
    }
    else {
        const skippedLog = try std.fmt.allocPrint(allocator, "Sync skipped for \"{s}\": databases already identical", .{data.databasePath});
        defer allocator.free(skippedLog);
        log.info(skippedLog);
    }

    const completedMessage: ISyncCompletedEvent = .{
        .type = "sync-completed",
        .databasePath = data.databasePath,
        .synced = result.synced,
    };
    const completedJson = try messageToJson(allocator, completedMessage);
    defer completedJson.deinit();
    try services.sendEvent(io, allocator, completedJson.value);
}

//
// Background task handler that syncs a local database with its configured origin.
// Returns early (synced: false) if there is no origin or the origin is unreachable.
// Sends sync-started / sync-completed messages so the main process can relay them to the frontend.
// Sends incremental sync-batch messages as records are synced so the UI can update live.
// (Zig: the task data is a JSON value holding ISyncDatabaseData, and the output is JSON null.
// The work is done by syncDatabase, which this function calls so that its errors reach the log
// before they are thrown on.)
//
pub fn syncDatabaseHandler(
    services: TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    const parsed = try std.json.parseFromValue(ISyncDatabaseData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    const timestampProvider = services.task.worker.timestamp_provider;
    const runStartedAt = timestampProvider.now(io);

    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    syncDatabase(allocator, io, log, base_dir, data, services, runStartedAt) catch |err| {
        const failureLog = try std.fmt.allocPrint(allocator, "Sync failed for \"{s}\"", .{data.databasePath});
        defer allocator.free(failureLog);
        log.exception(failureLog, err);
        return err;
    };
    return try allocator.dupe(u8, "null");
}
