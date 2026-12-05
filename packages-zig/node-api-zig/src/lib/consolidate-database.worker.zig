const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const tree = @import("tree.zig");
const consolidate = @import("consolidate.zig");
const prefetch_database_worker = @import("prefetch-database.worker.zig");
const errors = utils.errors;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const merkleTreeExists = tree.merkleTreeExists;
const consolidateDatabases = consolidate.consolidateDatabases;
const IConsolidationResult = consolidate.IConsolidationResult;
const IConsolidationProgressCallback = consolidate.IConsolidationProgressCallback;
const prefetchDatabaseHandler = prefetch_database_worker.prefetchDatabaseHandler;

//
// Payload for the consolidate-database task.
// (The `= ""` defaults let std.json parse data that leaves keys out, which the checks below then refuse.)
//
pub const IConsolidateDatabaseData = struct {
    // Path of the standalone local database to join to the remote.
    databasePath: []const u8 = "",

    // Path or URI of the remote database to join it to.
    remotePath: []const u8 = "",

    // Identifies the session, used to take the write locks on both databases.
    sessionId: []const u8 = "",
};

//
// Streamed as consolidation pushes assets, so the user interface can show progress on what may be a
// long upload.
//
pub const IConsolidateProgressEvent = struct {
    // Discriminator matched by onTaskEvent("consolidate-progress").
    type: []const u8 = "consolidate-progress",

    // How many assets have been pushed to the remote so far.
    pushed: u64,

    // How many assets are being pushed in total.
    total: u64,
};

//
// Sends a consolidate-progress task event, using the task context it holds.
//
const ProgressMessageSender = struct {
    // The task services used to send the event.
    services: ziggy.task_runner.TaskServices,

    //
    // Sends one progress event.
    //
    fn send(callbackContext: ?*anyopaque, io: std.Io, log: utils.log.ILog, pushed: u64, total: u64) void {

        const self: *ProgressMessageSender = @ptrCast(@alignCast(callbackContext.?));
        // An allocator of this call's own, made on the task's thread: the callback is given none, and sendEvent writes the whole
        // message with it, which a fixed buffer is too small for.
        // The progress callback is given no allocator, and the event message is too large for a fixed buffer, so this arena holds it
        // and frees it when the event has been sent.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const message: IConsolidateProgressEvent = .{
            .pushed = pushed,
            .total = total,
        };
        const text = std.json.Stringify.valueAlloc(allocator, message, .{}) catch |err| {
            std.debug.panic("The consolidate-progress message could not be written: {s}", .{@errorName(err)});
        };
        const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch |err| {
            std.debug.panic("The consolidate-progress message could not be read back: {s}", .{@errorName(err)});
        };
        self.services.sendEvent(io, allocator, value) catch |err| log.exception("Error sending a consolidate-progress event", err);
    }
};

//
// Converts a JSON-serializable value to the JSON value a task handler returns or passes on.
//
fn toJson(allocator: std.mem.Allocator, value: anytype) !std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(allocator, value, .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Joins a standalone local database to a remote that already has content in it.
// (Zig: the task data and output are JSON values holding IConsolidateDatabaseData and IConsolidationResult.)
//
pub fn consolidateDatabaseHandler(
    services: ziggy.task_runner.TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = try std.json.parseFromValue(IConsolidateDatabaseData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }
    if (data.remotePath.len == 0) {
        return errors.throwError("remotePath is required", .{});
    }

    const uuidGenerator = services.task.worker.uuid_generator;
    const timestampProvider = services.task.worker.timestamp_provider;

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var local = try openStorage(allocator, io, log, base_dir, data.databasePath, null, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer local.deinit(allocator);
    var remote = try openStorage(allocator, io, log, base_dir, data.remotePath, null, null, native_caller);
    defer remote.deinit(allocator);

    if (!try merkleTreeExists(allocator, io, remote.storage)) {
        return errors.throwError("There is no database at \"{s}\" to consolidate into.", .{data.remotePath});
    }

    var localDatabase = try createMediaFileDatabase(allocator, local.storage, uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer localDatabase.deinit();
    var remoteDatabase = try createMediaFileDatabase(allocator, remote.storage, uuidGenerator, timestampProvider);
    defer remoteDatabase.deinit();

    const consolidatingMessage = try std.fmt.allocPrint(allocator, "Consolidating \"{s}\" into \"{s}\".", .{ data.databasePath, data.remotePath });
    defer allocator.free(consolidatingMessage);
    log.info(consolidatingMessage);

    var progressMessageSender: ProgressMessageSender = .{
        .services = services,
    };
    const result = try consolidateDatabases(
        allocator,
        io,
        log,
        data.databasePath,
        local.storage,
        local.rawStorage,
        localDatabase.bsonDatabase,
        data.remotePath,
        remote.storage,
        remote.rawStorage,
        remoteDatabase.bsonDatabase,
        data.sessionId,
        uuidGenerator,
        timestampProvider,
        IConsolidationProgressCallback{
            .context = &progressMessageSender,
            .function = ProgressMessageSender.send,
        },
    );

    // The result owns its database id; the JSON at the end holds its own copy of the text.
    defer allocator.free(result.databaseId);

    // The local database is now a partial replica whose records and thumbnails live on the remote.
    // Pulling them down is what makes it usable: without it the gallery is empty until something
    // happens to read each file, and a machine that goes offline straight after connecting would
    // show nothing at all. This is the same prefetch a partial replica gets after replication.
    const prefetchData = try toJson(allocator, prefetch_database_worker.IPrefetchDatabaseData{
        .databasePath = data.databasePath,
    });
    defer prefetchData.deinit();
    // The prefetch handler's output is the task JSON the worker would free if it had called it, so this call frees it.
    const prefetchOutput = try prefetchDatabaseHandler(services, timers, io, allocator, context, prefetchData.value);
    defer if (prefetchOutput) |output| allocator.free(output);

    const consolidatedMessage = try std.fmt.allocPrint(allocator, "Consolidated \"{s}\" into \"{s}\": {d} pushed, {d} already there.", .{ data.databasePath, data.remotePath, result.pushedCount, result.alreadyPresentCount });
    defer allocator.free(consolidatedMessage);
    log.info(consolidatedMessage);

    const resultJson = try toJson(allocator, result);
    defer resultJson.deinit();
    return try std.json.Stringify.valueAlloc(allocator, resultJson.value, .{ .emit_null_optional_fields = false });
}
