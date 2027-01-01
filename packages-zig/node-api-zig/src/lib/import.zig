const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const task_queue_zig = @import("ziggy").task_queue;
const media_file_database = @import("media-file-database.zig");
const import_assets_worker = @import("import-assets.worker.zig");
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const registerTerminationCallback = node_utils.termination.registerTerminationCallback;
const unregisterTerminationCallback = node_utils.termination.unregisterTerminationCallback;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const TaskStatus = task_queue_zig.types.TaskStatus;
const errors = utils.errors;
const Timers = @import("ziggy").timers.Timers;
const ITaskEventData = task_queue_zig.types.ITaskEventData;
const IJobTag = task_queue_zig.types.IJobTag;
const IAddSummary = media_file_database.IAddSummary;
const IImportOptions = import_assets_worker.IImportOptions;

//
// Progress callback invoked after each file event during import, receiving the running summary.
// A closure: `function` is called with `context`. The values are only valid during the call.
//
pub const AddPathsProgressCallback = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function. The allocator is the caller's own, and is only valid during the call.
    function: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, log: ILog, currentlyScanning: ?[]const u8, summary: *const IAddSummary) void,
};

//
// What the callbacks addPaths registers share.
//
const AddPathsState = struct {
    // The running summary.
    summary: IAddSummary,

    // What the import is scanning now.
    currentlyScanning: ?[]const u8,

    // Called after each file event.
    onProgress: ?AddPathsProgressCallback,

    // The queue the import runs on, shut down on Ctrl-C.
    queue: *TaskQueue,

    //
    // Counts one task event.
    //
    fn onAnyTaskEvent(context: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, _: Timers, log: ILog, data: ITaskEventData) anyerror!void {
        const self: *AddPathsState = @ptrCast(@alignCast(context.?));
        // A message that is not an object has no type.
        const message: std.json.ObjectMap = if (data.event == .object) data.event.object else .empty;
        const messageTypeValue = message.get("type") orelse std.json.Value.null;
        const messageType: []const u8 = if (messageTypeValue == .string) messageTypeValue.string else "";

        if (std.mem.eql(u8, messageType, "import-success")) {
            self.summary.filesAdded += 1;
            self.summary.filesProcessed += 1;
            const fileSize = message.get("fileSize") orelse std.json.Value.null;
            self.summary.totalSize += switch (fileSize) {
                .integer => |integer| @floatFromInt(integer),
                .float => |float| float,
                else => std.math.nan(f64),
            };
        }
        else if (std.mem.eql(u8, messageType, "import-skipped")) {
            self.summary.filesAlreadyAdded += 1;
            self.summary.filesProcessed += 1;
        }
        else if (std.mem.eql(u8, messageType, "file-ignored")) {
            const count = message.get("count") orelse std.json.Value.null;
            self.summary.filesIgnored += switch (count) {
                .integer => |integer| @floatFromInt(integer),
                .float => |float| float,
                else => std.math.nan(f64),
            };
        }
        else if (std.mem.eql(u8, messageType, "import-failed")) {
            self.summary.filesFailed += 1;
            self.summary.filesProcessed += 1;
        }
        else if (std.mem.eql(u8, messageType, "scan-progress")) {
            const currentPath = message.get("currentPath") orelse std.json.Value.null;
            if (self.currentlyScanning) |previousPath| {
                allocator.free(previousPath);
                self.currentlyScanning = null;
            }
            self.currentlyScanning = if (currentPath == .string) try allocator.dupe(u8, currentPath.string) else null;
        }
        else if (std.mem.eql(u8, messageType, "import-pending")) {
            // no-op: pending messages are informational only
            return;
        }

        if (self.onProgress) |onProgress| {
            onProgress.function(onProgress.context, allocator, log, self.currentlyScanning, &self.summary);
        }
    }

    //
    // Ctrl-C has to reach the task, not just this process.
    //
    fn shutdownOnTermination(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, exitCode: u8) anyerror!void {
        _ = exitCode;
        const self: *AddPathsState = @ptrCast(@alignCast(context.?));
        self.queue.shutdown(io, allocator, log);
    }
};

//
// Adds media to the database and waits for the import to finish.
//
// One import task does the work either way. Without `options.watch` it walks `paths` once and ends,
// which is `psi add`. With it, the same task is fed by a scanner that watches those places and
// imports what turns up, so it runs until it is cancelled: that is `psi add --watch`. Everything
// between the two is the same code, which is the point of it.
//
// Progress is reported via the optional onProgress callback.
// The queue and the state the callbacks share are allocated with the allocator and are never freed, because
// the termination callback registered here can run at any time until the process exits.
//
pub fn addPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    timers: Timers,
    uuidGenerator: IUuidGenerator,
    storageDescriptor: IDatabaseDescriptor,
    paths: []const []const u8,
    googleApiKey: ?[]const u8,
    sessionId: []const u8,
    dryRun: bool,
    onProgress: ?AddPathsProgressCallback,
    options: ?IImportOptions,
) !IAddSummary {
    const queue = try TaskQueue.init(allocator, uuidGenerator, storageDescriptor.databasePath);
    defer queue.deinit(io, allocator, log);

    const state = try allocator.create(AddPathsState);
    defer allocator.destroy(state);
    state.* = .{
        .summary = .{
            .filesAdded = 0,
            .filesAlreadyAdded = 0,
            .filesIgnored = 0,
            .filesFailed = 0,
            .filesProcessed = 0,
            .totalSize = 0,
            .averageSize = 0,
        },
        .currentlyScanning = null,
        .onProgress = onProgress,
        .queue = queue,
    };
    defer if (state.currentlyScanning) |text| allocator.free(text);

    _ = try queue.onAnyTaskEvent(allocator, .{
        .context = state,
        .function = AddPathsState.onAnyTaskEvent,
    });

    var taskData: std.json.ObjectMap = .empty;
    var pathValues: std.json.Array = .init(allocator);
    for (paths) |pathValue| {
        try pathValues.append(.{ .string = pathValue });
    }
    try taskData.put(allocator, "paths", .{ .array = pathValues });
    var descriptor: std.json.ObjectMap = .empty;
    try descriptor.put(allocator, "databasePath", .{ .string = storageDescriptor.databasePath });
    if (storageDescriptor.encryptionKey) |encryptionKey| {
        try descriptor.put(allocator, "encryptionKey", .{ .string = encryptionKey });
    }
    try taskData.put(allocator, "storageDescriptor", .{ .object = descriptor });
    if (googleApiKey) |key| {
        try taskData.put(allocator, "googleApiKey", .{ .string = key });
    }
    try taskData.put(allocator, "sessionId", .{ .string = sessionId });
    try taskData.put(allocator, "dryRun", .{ .bool = dryRun });
    var optionsValue: ?std.json.Value = null;
    var watchImport = false;
    if (options) |importOptions| {
        watchImport = importOptions.watch;
        if (importOptions.sources.len == 0 and paths.len > 0) {
            const builtSources = try api.import.foldersAsSources(allocator, paths);
            defer allocator.free(builtSources);
            const effective = IImportOptions{ .watch = importOptions.watch, .sources = builtSources };
            optionsValue = try effective.toJson(allocator);
        }
        else {
            optionsValue = try importOptions.toJson(allocator);
        }
        try taskData.put(allocator, "options", optionsValue.?);
        try taskData.put(allocator, "importSource", .{ .string = if (watchImport) "media" else "manual" });
    }
    else if (paths.len > 0) {
        const builtSources = try api.import.foldersAsSources(allocator, paths);
        defer allocator.free(builtSources);
        const effective = IImportOptions{ .watch = false, .sources = builtSources };
        optionsValue = try effective.toJson(allocator);
        try taskData.put(allocator, "options", optionsValue.?);
        try taskData.put(allocator, "importSource", .{ .string = "manual" });
    }
    // Tagged even though the CLI has no job list to show it in, so that the rule holds
    // everywhere: work a user would want to watch carries a job tag, and whatever is watching
    // decides what to do with it.
    var job: std.json.ObjectMap = .empty;
    try job.put(allocator, "id", .{ .string = sessionId });
    try job.put(allocator, "name", .{ .string = if (options != null and options.?.watch) "Media import" else "Importing photos" });
    try job.put(allocator, "cancelSource", .{ .string = storageDescriptor.databasePath });
    try taskData.put(allocator, "job", .{ .object = job });

    const taskId = try queue.addTask(io, allocator, log, "import-assets", .{ .object = taskData }, null, null);
    defer allocator.free(taskId);
    if (optionsValue) |*value| {
        api.import_settings.deinitImportJson(allocator, value);
    }
    pathValues.deinit();
    descriptor.deinit(allocator);
    job.deinit(allocator);
    taskData.deinit(allocator);

    // Ctrl-C has to reach the task, not just this process: the task is what holds the temporary
    // directory, and shutting the queue down is what tells it to stop. An media import only ends
    // this way; a one-shot import ends on its own and never needs it.
    try registerTerminationCallback(io, .{
        .context = state,
        .function = AddPathsState.shutdownOnTermination,
    });
    defer unregisterTerminationCallback(state);

    var completion_parsed = try queue.awaitTask(io, allocator, timers, log, taskId);
    defer {
        if (completion_parsed) |*parsed| {
            parsed.deinit();
        }
    }

    queue.shutdown(io, allocator, log);

    // An import task that fails has left photos out of the database, such as when the last database write fails, so the caller is
    // given the error rather than a summary that counts those photos as added.
    if (completion_parsed) |parsed| {
        if (parsed.value.status == TaskStatus.Failed) {
            return errors.throwError("The import failed: {s}", .{parsed.value.errorMessage orelse "no reason was given"});
        }
    }

    state.summary.averageSize = if (state.summary.filesAdded > 0)
        @floor(state.summary.totalSize / state.summary.filesAdded)
    else
        0;

    return state.summary;
}
