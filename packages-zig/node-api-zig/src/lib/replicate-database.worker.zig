const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const task_queue_zig = @import("ziggy").task_queue;
const api = @import("api-zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const errors = utils.errors;
const TaskServices = ziggy.task_runner.TaskServices;
const IJobTag = task_queue_zig.types.IJobTag;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const ProgressCallback = media_file_database.ProgressCallback;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const replicate = @import("replicate.zig").replicate;
const deinitReplicationResult = @import("replicate.zig").deinitReplicationResult;
const IReplicationResult = @import("replicate.zig").IReplicationResult;
const IsCancelledCallback = @import("replicate.zig").IsCancelledCallback;
const IReplicateDatabaseData = api.replicate_database_types.IReplicateDatabaseData;

//
// Sends a replicate-progress task event for replicateDatabaseHandler.
//
const ProgressMessageSender = struct {
    // The task services used to send the event.
    services: TaskServices,

    // The source database path put in each event.
    databasePath: []const u8,

    // The job the task belongs to (data.job).
    job: ?IJobTag,

    // When the handler started (runStartedAt).
    runStartedAt: i64,

    // The error the first failed event ended with, or null when none has failed. (Zig: the progress callback returns
    // nothing, so an event that fails to send records its error here and the handler throws it once replicate has
    // returned.)
    failure: ?anyerror = null,

    // The error message the first failed event ended with.
    errorRecord: errors.ErrorRecord = .{},

    //
    // Sends one progress event.
    //
    fn send(callbackContext: ?*anyopaque, io: std.Io, log: utils.log.ILog, progress: ?[]const u8) void {
        const self: *ProgressMessageSender = @ptrCast(@alignCast(callbackContext.?));
        if (self.failure != null) {
            return;
        }
        self.sendMessages(io, log, progress) catch |err| {
            self.failure = err;
            errors.captureError(&self.errorRecord);
        };
    }

    //
    // Sends the replicate-progress event and the job progress for one progress line.
    //
    fn sendMessages(self: *ProgressMessageSender, io: std.Io, log: utils.log.ILog, progress: ?[]const u8) !void {
        _ = log;
        var buffer: [16 * 1024]u8 = undefined;
        var bufferAllocator = std.heap.FixedBufferAllocator.init(&buffer);
        const allocator = bufferAllocator.allocator();
        var message: std.json.ObjectMap = .empty;
        try message.ensureTotalCapacity(allocator, 3);
        message.putAssumeCapacity("type", .{ .string = "replicate-progress" });
        message.putAssumeCapacity("databasePath", .{ .string = self.databasePath });
        message.putAssumeCapacity("progress", .{ .string = progress orelse "" });
        try self.services.sendEvent(io, allocator, std.json.Value{ .object = message });

        // The same line again, as the job the interface lists and can cancel, so a replication can
        // be watched after its dialog has been closed. Indeterminate: replicate() reports what it is
        // copying, not how much is left.
        if (self.job) |job_tag| {
            try self.services.sendEvent(io, allocator, .{
                .type = "job-progress",
                .job = .{
                    .id = job_tag.id,
                    .name = job_tag.name,
                    .cancelSource = job_tag.cancelSource,
                },
                .startedAt = self.runStartedAt,
                .progressMessage = progress,
            });
        }
    }
};

//
// Answers whether the task has been cancelled.
//
fn isTaskCancelled(callbackContext: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) bool {
    const services: *const TaskServices = @ptrCast(@alignCast(callbackContext.?));
    services.handleMessages(io, allocator, null);
    return services.isCancelled();
}

//
// Converts the replication result to the JSON value returned as the task output.
//
pub fn replicationResultToJson(allocator: std.mem.Allocator, result: IReplicationResult) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, result, .{});
}

//
// Background task handler that replicates a source database to a destination path.
// Wraps the pure replicate() function, opening source and destination storage via the unified
// openStorage helper. Forwards progress strings via replicate-progress task events and returns
// the replication summary as task output.
// The task data and output are JSON values holding IReplicateDatabaseData and IReplicationResult.
//
pub fn replicateDatabaseHandler(
    services: TaskServices,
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
    const parsed = try std.json.parseFromValue(IReplicateDatabaseData, allocator, taskData, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const data = parsed.value;
    const uuidGenerator = services.task.worker.uuid_generator;
    const timestampProvider = services.task.worker.timestamp_provider;
    const runStartedAt = timestampProvider.now(io);

    if (data.sourcePath.len == 0) {
        return errors.throwError("sourcePath is required", .{});
    }

    if (data.destPath.len == 0) {
        return errors.throwError("destPath is required", .{});
    }

    //
    // Open source storage. When the source is registered in databases.json its credentials come
    // from there; otherwise data.sourceEncryptionKey (file path or vault name) supplies the key.
    //
    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var source = try openStorage(allocator, io, log, base_dir, data.sourcePath, data.sourceEncryptionKey, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer source.deinit(allocator);
    const sourceStorage = source.storage;
    var sourceDb = try createMediaFileDatabase(allocator, sourceStorage, uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer sourceDb.deinit();

    //
    // Open destination storage. The destination need not be registered in databases.json: the
    // caller passes destEncryptionKey (file path or vault name) and destS3Key (vault name) directly.
    //
    var dest = try openStorage(
        allocator,
        io,
        log,
        base_dir,
        data.destPath,
        data.destEncryptionKey,
        data.destS3Key,
        native_caller,
    );
    // The destination's result owns its storage objects, keys and S3 client, released like the source's.
    defer dest.deinit(allocator);
    const destStorage = dest.storage;
    const destRawStorage = dest.rawStorage;
    const destPems = dest.encryptionKeyPems;

    const startedMessage = try std.fmt.allocPrint(allocator, "Replication started from {s} to {s}", .{ data.sourcePath, data.destPath });
    defer allocator.free(startedMessage);
    log.info(startedMessage);

    var progressMessageSender: ProgressMessageSender = .{
        .services = services,
        .databasePath = data.sourcePath,
        .job = data.job,
        .runStartedAt = runStartedAt,
    };
    const progressCallback: ProgressCallback = .{
        .context = &progressMessageSender,
        .function = ProgressMessageSender.send,
    };

    const result = try replicate(
        allocator,
        io,
        log,
        data.sourcePath,
        sourceStorage,
        sourceDb.bsonDatabase,
        uuidGenerator,
        timestampProvider,
        destStorage,
        destRawStorage,
        .{
            .force = data.force,
            .partial = data.partial,
            .pathFilter = data.pathFilter,
            .isCancelled = .{
                .context = @constCast(&services),
                .function = isTaskCancelled,
            },
        },
        progressCallback,
    );
    // The result owns its name lists and every name in them; the JSON at the end holds its own copies of the text.
    defer deinitReplicationResult(allocator, &result);

    if (progressMessageSender.failure) |failure| {
        errors.restoreError(&progressMessageSender.errorRecord);
        return failure;
    }

    //
    // If the destination is encrypted, write the public key PEM so the database can be opened later.
    //
    if (destPems.len > 0) {
        try destRawStorage.write(allocator, io, ".db/encryption.pub", null, destPems[0].publicKeyPem);
    }

    const completedMessage = try std.fmt.allocPrint(allocator, "Replication completed from {s} to {s}", .{ data.sourcePath, data.destPath });
    defer allocator.free(completedMessage);
    log.info(completedMessage);

    return try replicationResultToJson(allocator, result);
}
