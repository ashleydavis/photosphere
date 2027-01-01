const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const recording_task_context = @import("recording-task-context.zig");
const ziggy = @import("ziggy");
const task_queue_zig = ziggy.task_queue;
const Timers = ziggy.timers.Timers;
const serialization_zig = @import("serialization-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const zip_fixture = @import("zip-fixture.zig");
const BatchSizeLog = @import("batch-size-log.zig").BatchSizeLog;
const ImportProgressLog = @import("import-progress-log.zig").ImportProgressLog;
const buildZip = zip_fixture.buildZip;
const import_assets_worker = node_api.import_assets_worker;
const importAssetsHandler = import_assets_worker.importAssetsHandler;
const describeImportProgress = import_assets_worker.describeImportProgress;
const IImportAssetsData = import_assets_worker.IImportAssetsData;
const IHashFileData = node_api.hash_file_worker.IHashFileData;
const IUploadAssetData = node_api.upload_asset_worker.IUploadAssetData;
const encodeAssetRecord = node_api.upload_asset_worker.encodeAssetRecord;
const HashCache = node_api.hash_cache.HashCache;
const getHashCacheDir = node_api.hash_cache.getHashCacheDir;
const freeEntries = node_api.hash_cache.freeEntries;
const getImportRecordPath = node_api.database_cache_dir.getImportRecordPath;
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const loadImportRecord = node_api.import_record_storage.loadImportRecord;
const IMediaSource = node_api.media_source.IMediaSource;
const IMediaItem = node_api.media_source.IMediaItem;
const IMediaSourceListPage = node_api.media_source.IMediaSourceListPage;
const IImportSource = api.import_settings.IImportSource;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const TaskStatus = task_queue_zig.types.TaskStatus;
const TaskPriority = task_queue_zig.types.TaskPriority;
const ITaskResult = task_queue_zig.types.ITaskResult;
const IQueueBackend = task_queue_zig.queue_backend.IQueueBackend;
const WorkerTaskCompletionCallback = task_queue_zig.types.WorkerTaskCompletionCallback;
const TaskEventCallback = task_queue_zig.types.TaskEventCallback;
const TaskAddedCallback = task_queue_zig.types.TaskAddedCallback;
const TasksCancelledCallback = task_queue_zig.types.TasksCancelledCallback;
const UnsubscribeFn = task_queue_zig.types.UnsubscribeFn;
const setQueueBackend = task_queue_zig.queue_backend.setQueueBackend;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const path = node_utils.path;
const errors = utils.errors;

//
// These tests run the handler over real files, a real
// database and a real hash cache in the test's own directory, and check what it did to them. The queue backend is
// replaced by a MockBackend.
//

//
// Allocator for the backend's state and the recorded messages, the test thread's own: the import, its backend and its recorder all run on the
// test thread.
//
threadlocal var backend_allocator_state: @import("ziggy").utils.thread_allocator.ThreadAllocator = .init;

//
// What a task added to the backend was.
//
const IAddedTask = struct {
    // The task type.
    type: []const u8,

    // The task data, as JSON text.
    data: []const u8,

    // The source tag.
    source: []const u8,

    // The task ID.
    taskId: []const u8,
};

//
// Frees the arrays and objects of task data a test built from string literals. The keys and string values belong to
// the test's source, so they are left alone.
//
fn freeBuiltTaskData(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .array => |*array| {
            for (array.items) |*item| {
                freeBuiltTaskData(allocator, item);
            }
            array.deinit();
        },
        .object => |*object| {
            for (object.values()) |*item| {
                freeBuiltTaskData(allocator, item);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

//
// What a result factory says a task did.
//
const IMockResult = struct {
    // Whether the task succeeded.
    status: TaskStatus,

    // The outputs, as JSON text, or null.
    outputs: ?[]const u8 = null,

    // The error message of a failed task.
    errorMessage: ?[]const u8 = null,
};

//
// Makes the result of a task from its type and data. Null leaves the task running forever.
//
const ResultFactory = *const fn (backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult;

//
// Minimal mock IQueueBackend that records addTask calls, fires onTaskAdded callbacks,
// and completes tasks via a result factory.
//
// Completions fire on the thread that waits, as a real backend's do, while it waits for a message (waitForMessage), and only once no
// task has been added for `idleMs`: the import gets to queue what it wants before anything completes, so the concurrency tests
// measure the limit rather than a backend that completes everything at once. The thread that waits gives it
// its timers, which run while it waits.
//
const MockBackend = struct {
    // The tasks added so far.
    addedTasks: std.ArrayList(IAddedTask) = .empty,

    // The onTaskAdded registrations.
    taskAddedCallbacks: std.ArrayList(TaskAddedCallback) = .empty,

    // The onTaskComplete registrations (null once unsubscribed).
    completionCallbacks: std.ArrayList(?WorkerTaskCompletionCallback) = .empty,

    // Makes the result of each task.
    resultFactory: ResultFactory,

    // Test-specific state the factory reads.
    factoryState: ?*anyopaque = null,

    // Tasks added and not completed.
    inFlight: usize = 0,

    // The most tasks there have ever been in flight at once.
    peakTasksInFlight: usize = 0,

    // How often cancelTasks was called.
    cancelCount: usize = 0,

    // Completions waiting to fire, as JSON text of the ITaskResult.
    pendingCompletions: std.ArrayList([]const u8) = .empty,

    // Every completion read so far. What a callback keeps can borrow from the parse, so the parses are
    // kept until the backend is freed.
    parsedCompletions: std.ArrayList(std.json.Parsed(ITaskResult)) = .empty,

    // When the last task was added.
    lastAddedAt: i64 = 0,

    // How long the backend waits after the last addTask before completing tasks.
    idleMs: i64 = 0,

    //
    // Frees the backend's state.
    //
    fn deinit(self: *MockBackend) void {
        for (self.addedTasks.items) |task| {
            backend_allocator_state.allocator().free(task.type);
            backend_allocator_state.allocator().free(task.data);
            backend_allocator_state.allocator().free(task.source);
            backend_allocator_state.allocator().free(task.taskId);
        }
        self.addedTasks.deinit(backend_allocator_state.allocator());
        self.taskAddedCallbacks.deinit(backend_allocator_state.allocator());
        self.completionCallbacks.deinit(backend_allocator_state.allocator());
        for (self.pendingCompletions.items) |completion| {
            backend_allocator_state.allocator().free(completion);
        }
        self.pendingCompletions.deinit(backend_allocator_state.allocator());
        for (self.parsedCompletions.items) |*parsedCompletion| {
            parsedCompletion.deinit();
        }
        self.parsedCompletions.deinit(std.testing.allocator);
    }

    //
    // Fires the next completion, when one is waiting and no task has been added for idleMs, or else waits a millisecond, and then
    // runs the timers that are due, with the Io, the allocator and the timers of the thread that waits. A caller that waits for
    // something loops until it has come, so a wait that ends with nothing is only a look.
    //
    fn waitForMessage(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, log: ILog) void {
        const self: *MockBackend = @ptrCast(@alignCast(ptr));
        if (self.pendingCompletions.items.len == 0 and timers.nextTimeout() == .none) {
            @panic("The import waited with no task left to complete and no timer set, so the wait would never end.");
        }
        const idleFor = std.Io.Clock.real.now(io).toMilliseconds() - self.lastAddedAt;
        if (self.pendingCompletions.items.len > 0 and idleFor >= self.idleMs) {
            self.completeNext(io, log, allocator, timers);
        }
        else {
            utils.sleep.sleep(io, 1) catch |err| {
                std.debug.panic("The mock backend could not wait: {s}", .{@errorName(err)});
            };
        }
        // The timers run as a worker's do, with the services of the task the import runs in, whose log is the one the wait was
        // given. The mock runs no task, so only the log is filled in.
        const services: ziggy.task_runner.TaskServices = .{
            .task = undefined,
            .log = log,
        };
        timers.runDue(io, allocator, &services);
    }

    //
    // Fires the first completion waiting.
    //
    fn completeNext(self: *MockBackend, io: std.Io, log: ILog, allocator: std.mem.Allocator, timers: Timers) void {
        const completion = self.pendingCompletions.orderedRemove(0);
        defer backend_allocator_state.allocator().free(completion);
        self.inFlight -= 1;
        // A callback may unsubscribe or subscribe, so the list is copied first.
        const callbacks = backend_allocator_state.allocator().dupe(?WorkerTaskCompletionCallback, self.completionCallbacks.items) catch |err| {
            std.debug.panic("The mock backend could not copy its completion callbacks: {s}", .{@errorName(err)});
        };
        defer backend_allocator_state.allocator().free(callbacks);
        const result = std.json.parseFromSlice(ITaskResult, std.testing.allocator, completion, .{}) catch |err| {
            std.debug.panic("The mock backend could not read back a completion: {s}", .{@errorName(err)});
        };
        // A callback may keep a pointer into the result (the import records a file's path from it), so the
        // parse lives until the backend is freed rather than until this callback returns.
        self.parsedCompletions.append(std.testing.allocator, result) catch |err| {
            std.debug.panic("The mock backend could not keep a completion: {s}", .{@errorName(err)});
        };
        for (callbacks) |registration| {
            if (registration) |callback| {
                callback.call(io, allocator, timers, log, result.value) catch |err| {
                    std.debug.panic("The queue failed to take a completion from the mock backend: {s}", .{@errorName(err)});
                };
            }
        }
    }

    //
    // Gets the IQueueBackend interface of this backend.
    //
    fn queueBackend(self: *MockBackend) IQueueBackend {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The IQueueBackend functions of this backend.
    //
    const vtable: IQueueBackend.VTable = .{
        .addTask = addTask,
        .onTaskAdded = onTaskAdded,
        .onTaskComplete = onTaskComplete,
        .onTaskEvent = onTaskEvent,
        .onAnyTaskEvent = onAnyTaskEvent,
        .cancelTasks = cancelTasks,
        .onTasksCancelled = onTasksCancelled,
        .shutdown = shutdown,
        .waitForMessage = waitForMessage,
    };

    //
    // Records the task, tells the queue it was added, and schedules its completion.
    //
    fn addTask(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, taskType: []const u8, data: std.json.Value, source: []const u8, taskId: ?[]const u8, priority: ?TaskPriority) anyerror![]const u8 {
        _ = priority;
        const self: *MockBackend = @ptrCast(@alignCast(ptr));
        const id = if (taskId) |given| try backend_allocator_state.allocator().dupe(u8, given) else try std.fmt.allocPrint(backend_allocator_state.allocator(), "{s}-{d}", .{ taskType, self.addedTasks.items.len });
        const dataText = try std.json.Stringify.valueAlloc(backend_allocator_state.allocator(), data, .{});
        try self.addedTasks.append(backend_allocator_state.allocator(), .{
            .type = try backend_allocator_state.allocator().dupe(u8, taskType),
            .data = dataText,
            .source = try backend_allocator_state.allocator().dupe(u8, source),
            .taskId = id,
        });
        self.inFlight += 1;
        self.peakTasksInFlight = @max(self.peakTasksInFlight, self.inFlight);
        self.lastAddedAt = std.Io.Clock.real.now(io).toMilliseconds();
        const addedCallbacks = try backend_allocator_state.allocator().dupe(TaskAddedCallback, self.taskAddedCallbacks.items);
        defer backend_allocator_state.allocator().free(addedCallbacks);

        for (addedCallbacks) |callback| {
            callback.call(allocator, log, id);
        }

        const mockResult = try self.resultFactory(self, std.testing.allocator, taskType, data) orelse {
            return allocator.dupe(u8, id);
        };
        defer if (mockResult.outputs) |text| std.testing.allocator.free(text);
        const outputsParsed = if (mockResult.outputs) |text| try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{}) else null;
        defer if (outputsParsed) |parsed| parsed.deinit();
        const outputs: ?std.json.Value = if (outputsParsed) |parsed| parsed.value else null;
        const result: ITaskResult = .{
            .taskId = id,
            .status = mockResult.status,
            .errorMessage = mockResult.errorMessage,
            .outputs = outputs,
            .type = taskType,
            .inputs = data,
        };
        const resultText = try std.json.Stringify.valueAlloc(backend_allocator_state.allocator(), result, .{ .emit_null_optional_fields = false });
        try self.pendingCompletions.append(backend_allocator_state.allocator(), resultText);
        return allocator.dupe(u8, id);
    }

    //
    // Registers a callback for added tasks.
    //
    fn onTaskAdded(ptr: *anyopaque, _: std.mem.Allocator, source: []const u8, callback: TaskAddedCallback) anyerror!UnsubscribeFn {
        _ = source;
        const self: *MockBackend = @ptrCast(@alignCast(ptr));
        try self.taskAddedCallbacks.append(backend_allocator_state.allocator(), callback);
        return noUnsubscribe();
    }

    //
    // Registers a completion callback.
    //
    fn onTaskComplete(ptr: *anyopaque, _: std.mem.Allocator, callback: WorkerTaskCompletionCallback) anyerror!UnsubscribeFn {
        const self: *MockBackend = @ptrCast(@alignCast(ptr));
        try self.completionCallbacks.append(backend_allocator_state.allocator(), callback);
        return .{
            .context = self,
            .key = self.completionCallbacks.items.len - 1,
            .function = unsubscribeCompletion,
        };
    }

    //
    // Removes a completion callback.
    //
    fn unsubscribeCompletion(context: ?*anyopaque, _: std.mem.Allocator, key: usize) void {
        const self: *MockBackend = @ptrCast(@alignCast(context.?));
        self.completionCallbacks.items[key] = null;
    }

    //
    // Events are not sent by the mock's tasks.
    //
    fn onTaskEvent(ptr: *anyopaque, _: std.mem.Allocator, eventType: []const u8, callback: TaskEventCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = eventType;
        _ = callback;
        return noUnsubscribe();
    }

    //
    // Events are not sent by the mock's tasks.
    //
    fn onAnyTaskEvent(ptr: *anyopaque, _: std.mem.Allocator, callback: TaskEventCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = callback;
        return noUnsubscribe();
    }

    //
    // Counts the cancellation.
    //
    fn cancelTasks(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, _: ILog, source: []const u8) void {
        _ = source;
        const self: *MockBackend = @ptrCast(@alignCast(ptr));
        self.cancelCount += 1;
    }

    //
    // Cancellation callbacks are never fired by the mock.
    //
    fn onTasksCancelled(ptr: *anyopaque, _: std.mem.Allocator, source: []const u8, callback: TasksCancelledCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = source;
        _ = callback;
        return noUnsubscribe();
    }

    //
    // Nothing to shut down.
    //
    fn shutdown(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator) void {
        _ = ptr;
    }

    //
    // The tasks added of one type.
    //
    fn tasksOfType(self: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8) !ParsedTasks {
        var tasks: std.ArrayList(std.json.Value) = .empty;
        errdefer tasks.deinit(allocator);
        var parsedTasks: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty;
        errdefer {
            for (parsedTasks.items) |*parsedTask| {
                parsedTask.deinit();
            }
            parsedTasks.deinit(allocator);
        }
        for (self.addedTasks.items) |task| {
            if (std.mem.eql(u8, task.type, taskType)) {
                const parsedTask = try std.json.parseFromSlice(std.json.Value, allocator, task.data, .{});
                try parsedTasks.append(allocator, parsedTask);
                try tasks.append(allocator, parsedTask.value);
            }
        }
        return .{
            .values = try tasks.toOwnedSlice(allocator),
            .parsed = try parsedTasks.toOwnedSlice(allocator),
        };
    }
};

//
// The tasks of one type, parsed, kept alive until deinit.
//
const ParsedTasks = struct {
    // The parsed task data, in the order the tasks were added.
    values: []std.json.Value,

    // What the values were parsed into, freed by deinit.
    parsed: []std.json.Parsed(std.json.Value),

    //
    // Frees the parsed task data and the list of values.
    //
    fn deinit(self: *ParsedTasks, allocator: std.mem.Allocator) void {
        for (self.parsed) |*parsedTask| {
            parsedTask.deinit();
        }
        allocator.free(self.parsed);
        allocator.free(self.values);
    }
};

//
// An unsubscribe function that does nothing.
//
fn noUnsubscribe() UnsubscribeFn {
    return .{
        .context = null,
        .key = 0,
        .function = ignoreUnsubscribe,
    };
}

//
// Does nothing.
//
fn ignoreUnsubscribe(context: ?*anyopaque, _: std.mem.Allocator, key: usize) void {
    _ = context;
    _ = key;
}

//
// A 32-byte hash, hex encoded, made of one repeated byte.
//
fn repeatedHash(comptime byteHex: []const u8) []const u8 {
    return byteHex ** 32;
}

//
// The hash every hash-file task reports unless a test says otherwise, and which the database holds by default,
// so a run with no upload results finishes.
//
const DEFAULT_HASH = repeatedHash("00");

//
// A different hash for the files a test wants to be new.
//
const NEW_HASH = repeatedHash("aa");

//
// Hash-file reports the default hash.
//
fn hashFileReportsDefault(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    _ = data;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        return .{
            .status = .Succeeded,
            .outputs = try hashOutputs(allocator, DEFAULT_HASH),
        };
    }
    return null;
}

//
// The outputs of a hash-file task reporting a hash.
//
fn hashOutputs(allocator: std.mem.Allocator, hash: []const u8) ![]const u8 {
    return try utils.json.stringify(allocator, .{
        .hash = hash,
        .hashFromCache = false,
        .hashMs = 0,
        .cacheLookupMs = 0,
        .taskMs = 0,
        .cacheLoadMs = 0,
        .bytesHashed = 0,
    });
}

//
// The outputs of an upload-asset task that succeeded for the asset id it was given.
//
fn uploadOutputs(allocator: std.mem.Allocator, data: std.json.Value) ![]const u8 {
    const assetId = data.object.get("assetId").?.string;
    // The size of the file the import scanned, as the real upload worker records it.
    var properties: BsonDocument = .empty;
    defer properties.deinitFields(allocator);
    try properties.put(allocator, "fileSize", .{
        .number = @floatFromInt(data.object.get("fileStat").?.object.get("length").?.integer),
    });
    var assetRecord = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = assetId },
        },
        .{
            .key = "hash",
            .value = .{ .string = data.object.get("expectedHash").?.string },
        },
        .{
            .key = "properties",
            .value = .{ .document = properties },
        },
    });
    defer assetRecord.deinitFields(allocator);
    const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
    defer allocator.free(assetPath);
    const encodedRecord = try encodeAssetRecord(allocator, assetRecord);
    defer allocator.free(encodedRecord);
    return try utils.json.stringify(allocator, .{
        .assetData = .{
            .assetId = assetId,
            .assetPath = assetPath,
            .assetHash = NEW_HASH,
            .assetLength = 1000,
            .assetLastModified = 1704067200000,
            .assetRecord = encodedRecord,
        },
        .totalSize = 1000,
        .taskMs = 0,
        .metadataMs = 0,
        .microMs = 0,
        .thumbnailMs = 0,
        .displayMs = 0,
        .uploadMs = 0,
        .geocodeMs = 0,
        .dominantColorMs = 0,
        .otherMs = 0,
        .openStorageMs = 0,
        .probeMs = 0,
        .isVideo = false,
    });
}

//
// Hash-file reports a new file and upload-asset succeeds.
//
fn newFileUploads(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        return .{
            .status = .Succeeded,
            .outputs = try hashOutputs(allocator, NEW_HASH),
        };
    }
    if (std.mem.eql(u8, taskType, "upload-asset")) {
        return .{
            .status = .Succeeded,
            .outputs = try uploadOutputs(allocator, data),
        };
    }
    return null;
}

//
// Every file is new, each with its own hash, and every upload succeeds.
//
fn everyFileNew(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data.object.get("logicalPath").?.string, &digest, .{});
        return .{
            .status = .Succeeded,
            .outputs = try hashOutputs(allocator, &std.fmt.bytesToHex(digest, .lower)),
        };
    }
    if (std.mem.eql(u8, taskType, "upload-asset")) {
        return .{
            .status = .Succeeded,
            .outputs = try uploadOutputs(allocator, data),
        };
    }
    return null;
}

//
// Every hash-file task reports the same new hash, and uploads fail.
//
fn sameNewHashUploadFails(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    _ = data;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        return .{
            .status = .Succeeded,
            .outputs = try hashOutputs(allocator, NEW_HASH),
        };
    }
    if (std.mem.eql(u8, taskType, "upload-asset")) {
        return .{
            .status = .Failed,
            .errorMessage = "test-skip",
        };
    }
    return null;
}

//
// Every hash-file task reports the same new hash, and uploads end as the pool ends a task it dropped on a cancel: failed with
// "Cancelled".
//
fn sameNewHashUploadCancelled(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    _ = data;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        return .{
            .status = .Succeeded,
            .outputs = try hashOutputs(allocator, NEW_HASH),
        };
    }
    if (std.mem.eql(u8, taskType, "upload-asset")) {
        return .{
            .status = .Failed,
            .errorMessage = "Cancelled",
        };
    }
    return null;
}

//
// The events of one type the task sent, in the order they were sent.
//
fn eventsOfType(recording: *RecordingTaskContext, allocator: std.mem.Allocator, messageType: []const u8) ![]std.json.ObjectMap {
    var found: std.ArrayList(std.json.ObjectMap) = .empty;
    for (recording.events()) |message| {
        const object = message.object;
        const typeValue = object.get("type") orelse {
            continue;
        };
        if (std.mem.eql(u8, typeValue.string, messageType)) {
            try found.append(allocator, object);
        }
    }
    return found.toOwnedSlice(allocator);
}

//
// The state each test starts from.
//
const ImportTest = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Holds the test's allocations.

    // The directory of the test.
    tempDir: []const u8,

    // The folder of photos that is imported.
    photosDir: []const u8,

    // The path of every photo written, freed by deinit.
    writtenFiles: std.ArrayList([]const u8),

    // The database imported into.
    databaseDir: []const u8,

    // The database.
    database: node_api.media_file_database.IMediaFileDatabase,

    // The storage of the database, freed by deinit.
    created: storage_zig.storage_factory.ICreateStorageResult,

    // Generates ids.
    uuidGenerator: TestUuidGenerator,

    // Provides the time.
    timestampProvider: TestTimestampProvider,


    // The task context.
    context: RecordingTaskContext,

    // The queue backend.
    backend: MockBackend,

    //
    // Makes the directories and the database, and installs the backend.
    //
    fn init(self: *ImportTest, log: ILog, resultFactory: ResultFactory) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "import-assets-worker");
        self.photosDir = try path.join(allocator, &.{ self.tempDir, "photos" });
        self.writtenFiles = .empty;
        try std.Io.Dir.cwd().createDirPath(io, self.photosDir);
        const scratchDir = try path.join(allocator, &.{ self.tempDir, "scratch" });
        defer allocator.free(scratchDir);
        try test_environment.setEnv("PHOTOSPHERE_TMP_DIR", scratchDir);
        const cacheDir = try path.join(allocator, &.{ self.tempDir, "cache" });
        defer allocator.free(cacheDir);
        try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDir);

        self.uuidGenerator = try TestUuidGenerator.init(allocator);
        self.timestampProvider = .{};
        self.databaseDir = try path.join(allocator, &.{ self.tempDir, "db" });
        self.created = try storage_zig.storage_factory.createStorage(allocator, io, "", self.databaseDir, null, null);
        self.database = try node_api.media_file_database.createMediaFileDatabase(allocator, self.created.storage, self.uuidGenerator.uuidGenerator(), self.timestampProvider.timestampProvider());
        try node_api.media_file_database.createDatabase(allocator, io, log, self.created.storage, self.created.rawStorage, self.uuidGenerator.uuidGenerator(), self.database.metadataCollection, null);

        // The default hash-file result reports DEFAULT_HASH, and the database already holds it, so no upload is
        // queued and the run can finish.
        try self.holdInDatabase(log, "b0b0b0b0-0000-4000-8000-000000000000", DEFAULT_HASH);

        try self.context.init(allocator, null, null);
        self.context.useUuidGenerator(self.uuidGenerator.uuidGenerator());
        self.backend = .{
            .resultFactory = resultFactory,
        };
        setQueueBackend(self.backend.queueBackend());
    }

    //
    // Puts the environment back and removes the directory.
    //
    fn deinit(self: *ImportTest, log: ILog) void {
        test_environment.restoreQueueBackend();
        self.backend.deinit();
        self.context.deinit();
        self.database.deinit();
        self.created.deinit(std.testing.allocator);
        self.uuidGenerator.deinit(std.testing.allocator);
        test_environment.restoreTmpDir() catch |err| {
            std.debug.panic("PHOTOSPHERE_TMP_DIR could not be put back: {s}", .{@errorName(err)});
        };
        test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", null) catch |err| {
            std.debug.panic("PHOTOSPHERE_CACHE_DIR could not be put back: {s}", .{@errorName(err)});
        };
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        for (self.writtenFiles.items) |filePath| {
            std.testing.allocator.free(filePath);
        }
        self.writtenFiles.deinit(std.testing.allocator);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.photosDir);
        std.testing.allocator.free(self.databaseDir);
        self.test_env.deinit(log);
    }

    //
    // Puts an asset holding a hash in the database.
    //
    fn holdInDatabase(self: *ImportTest, log: ILog, assetId: []const u8, hash: []const u8) !void {
        var record = try BsonDocument.fromFields(std.testing.allocator, &.{
            .{
                .key = "_id",
                .value = .{ .string = assetId },
            },
            .{
                .key = "hash",
                .value = .{ .string = hash },
            },
        });
        defer record.deinitFields(std.testing.allocator);
        try self.database.metadataCollection.insertOne(std.testing.io, log, &record, null);
        try self.database.bsonDatabase.commit(std.testing.io, log);
    }

    //
    // Writes a photo into the folder that is imported.
    //
    fn writePhoto(self: *ImportTest, fileName: []const u8) ![]const u8 {
        const filePath = try path.join(std.testing.allocator, &.{ self.photosDir, fileName });
        try test_files.writeFile(std.testing.io, filePath, fileName);
        // Kept until the test ends, so a caller that ignores the path does not leak it.
        try self.writtenFiles.append(std.testing.allocator, filePath);
        return filePath;
    }

    //
    // Builds the task data of a manual import of the photos folder.
    //
    fn makeData(self: *ImportTest, dryRun: bool) !std.json.Value {
        const allocator = std.testing.allocator;
        var data: std.json.ObjectMap = .empty;
        var paths: std.json.Array = .init(allocator);
        try paths.append(.{ .string = self.photosDir });
        try data.put(allocator, "paths", .{ .array = paths });
        var descriptor: std.json.ObjectMap = .empty;
        try descriptor.put(allocator, "databasePath", .{ .string = self.databaseDir });
        try data.put(allocator, "storageDescriptor", .{ .object = descriptor });
        try data.put(allocator, "sessionId", .{ .string = "session-1" });
        try data.put(allocator, "dryRun", .{ .bool = dryRun });
        var options: std.json.ObjectMap = .empty;
        try options.put(allocator, "watch", .{ .bool = false });
        var sources: std.json.Array = .init(allocator);
        var folder: std.json.ObjectMap = .empty;
        try folder.put(allocator, "type", .{ .string = "folder" });
        try folder.put(allocator, "path", .{ .string = self.photosDir });
        try folder.put(allocator, "recurse", .{ .bool = true });
        try sources.append(.{ .object = folder });
        try options.put(allocator, "sources", .{ .array = sources });
        try data.put(allocator, "options", .{ .object = options });
        return .{ .object = data };
    }

    //
    // Builds the task data of an media import of the photos folder.
    //
    fn mediaImportData(self: *ImportTest) !std.json.Value {
        const allocator = std.testing.allocator;
        var data = try self.makeData(false);
        const oldPaths = data.object.getPtr("paths").?;
        oldPaths.array.deinit();
        oldPaths.* = .{ .array = .init(allocator) };
        if (data.object.getPtr("options")) |oldOptions| {
            freeBuiltTaskData(allocator, oldOptions);
        }
        var options: std.json.ObjectMap = .empty;
        try options.put(allocator, "watch", .{ .bool = true });
        try data.object.put(allocator, "importSource", .{ .string = "media" });
        var sources: std.json.Array = .init(allocator);
        var folder: std.json.ObjectMap = .empty;
        try folder.put(allocator, "type", .{ .string = "folder" });
        try folder.put(allocator, "path", .{ .string = self.photosDir });
        try folder.put(allocator, "recurse", .{ .bool = true });
        try sources.append(.{ .object = folder });
        try options.put(allocator, "sources", .{ .array = sources });
        try data.object.put(allocator, "options", .{ .object = options });
        return data;
    }

    //
    // Adds a job tag to task data.
    //
    fn withJob(_: *ImportTest, data: std.json.Value, id: []const u8, name: []const u8, cancelSource: []const u8) !std.json.Value {
        const allocator = std.testing.allocator;
        var job: std.json.ObjectMap = .empty;
        try job.put(allocator, "id", .{ .string = id });
        try job.put(allocator, "name", .{ .string = name });
        try job.put(allocator, "cancelSource", .{ .string = cancelSource });
        var tagged = data;
        try tagged.object.put(allocator, "job", .{ .object = job });
        return tagged;
    }

    //
    // Runs the handler and returns its output.
    //
    fn run(self: *ImportTest, log: ILog, data: std.json.Value) !std.json.Parsed(std.json.Value) {
        return self.runWithIo(std.testing.io, log, data);
    }

    //
    // Runs the handler on the given Io and returns its output.
    //
    fn runWithIo(self: *ImportTest, io: std.Io, log: ILog, data: std.json.Value) !std.json.Parsed(std.json.Value) {
        // The backend's timers and waits are the import's thread's, so they run on the same Io as the import.
        const allocator = std.testing.allocator;
        var taskData = data;
        defer freeBuiltTaskData(allocator, &taskData);
        const resultJson = try importAssetsHandler(self.context.services(log), test_timers.timers(), io, allocator, self.context.context(), taskData) orelse {
            return errors.throwError("The import returned no result.", .{});
        };
        defer allocator.free(resultJson);
        return test_environment.parseResult(allocator, resultJson);
    }

    //
    // The hash cache of the database, loaded from disk.
    //
    fn loadHashCache(self: *ImportTest, log: ILog) !HashCache {
        const cacheDir = try getHashCacheDir(std.testing.allocator, self.databaseDir);
        defer std.testing.allocator.free(cacheDir);
        var cache = try HashCache.init(std.testing.allocator, cacheDir, true);
        _ = try cache.load(std.testing.allocator, std.testing.io, log);
        return cache;
    }
};

test "says what has been imported and what was already there" {
    const progress = try describeImportProgress(std.testing.allocator, 12, 3, 0);
    defer std.testing.allocator.free(progress);
    try std.testing.expectEqualStrings("12 imported, 3 already there", progress);
}

test "mentions failures only once there are some" {
    const progress = try describeImportProgress(std.testing.allocator, 12, 3, 2);
    defer std.testing.allocator.free(progress);
    try std.testing.expectEqualStrings("12 imported, 3 already there, 2 failed", progress);
}

test "no more child tasks than the configured limit are in flight at once, and every file is still hashed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNew);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const fileCount = 20;
    const limit = 3;
    context.backend.idleMs = 50;
    context.context.useMaxConcurrentChildTasks(limit);

    // Every file is new, so each one needs an upload after its hash: both kinds of child task
    // count against the same limit, because both hold a worker.
    var fileNumber: usize = 0;
    while (fileNumber < fileCount) : (fileNumber += 1) {
        const photoName = try std.fmt.allocPrint(allocator, "img{d}.jpg", .{fileNumber});
        defer allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    try std.testing.expect(context.backend.peakTasksInFlight <= limit);
    var hashFileTasks = try context.backend.tasksOfType(allocator, "hash-file");
    defer hashFileTasks.deinit(allocator);
    try std.testing.expectEqual(@as(usize, fileCount), hashFileTasks.values.len);
}

test "the limit is read from the task data, so a different caller gets a different limit" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const fileCount = 20;
    context.backend.idleMs = 50;
    var fileNumber: usize = 0;
    while (fileNumber < fileCount) : (fileNumber += 1) {
        const photoName = try std.fmt.allocPrint(allocator, "img{d}.jpg", .{fileNumber});
        defer allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }

    context.context.useMaxConcurrentChildTasks(2);
    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }
    try std.testing.expect(context.backend.peakTasksInFlight <= 2);

    var secondBackend: MockBackend = .{
        .resultFactory = hashFileReportsDefault,
        .idleMs = 50,
    };
    defer secondBackend.deinit();
    setQueueBackend(secondBackend.queueBackend());

    fileNumber = 0;
    while (fileNumber < fileCount) : (fileNumber += 1) {
        const photoName = try std.fmt.allocPrint(allocator, "second{d}.jpg", .{fileNumber});
        defer allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }

    context.context.useMaxConcurrentChildTasks(8);
    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }
    try std.testing.expect(secondBackend.peakTasksInFlight > 2);
    try std.testing.expect(secondBackend.peakTasksInFlight <= 8);
}

//
// How many files copied out of zips are on the disk while an import runs.
//
const CopyCounter = struct {
    // The directory the import works in.
    scratchDir: []const u8,

    // The most copies seen at once.
    copiesMax: usize = 0,

    //
    // Counts the photos in the import's working directory.
    //
    fn countCopies(self: *const CopyCounter) !usize {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        var directory = try std.Io.Dir.cwd().openDir(io, self.scratchDir, .{ .iterate = true });
        defer directory.close(io);
        var walker = try directory.walk(allocator);
        defer walker.deinit();
        var count: usize = 0;
        while (try walker.next(io)) |entry| {
            if (std.mem.endsWith(u8, entry.path, ".jpg")) {
                count += 1;
            }
        }
        return count;
    }
};

//
// Every file is new, and the copies on the disk are counted as each child task is added.
//
fn everyFileNewCountingCopies(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    const counter: *CopyCounter = @ptrCast(@alignCast(backend.factoryState.?));
    counter.copiesMax = @max(counter.copiesMax, try counter.countCopies());
    // A file must still be there for each task that reads it.
    try std.testing.expect(test_files.fileExists(std.testing.io, data.object.get("filePath").?.string));
    return everyFileNew(backend, allocator, taskType, data);
}

//
// Writes a zip holding a zip holding a zip, with ten photos at each level, into the folder that is imported. Returns
// the path of the outermost.
//
fn writeNestedZips(context: *ImportTest) ![]const u8 {
    const allocator = std.testing.allocator;
    var nestedZip: []u8 = try allocator.dupe(u8, "");
    defer allocator.free(nestedZip);
    for ([_][]const u8{ "inner", "middle", "outer" }) |level| {
        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| {
                allocator.free(name);
            }
            names.deinit(allocator);
        }
        var entries: std.ArrayList(zip_fixture.IZipEntry) = .empty;
        defer entries.deinit(allocator);
        if (nestedZip.len > 0) {
            try entries.append(allocator, .{
                .name = "nested.zip",
                .data = nestedZip,
            });
        }
        for (0..10) |photoNumber| {
            const name = try std.fmt.allocPrint(allocator, "{s}{d}.jpg", .{ level, photoNumber });
            try names.append(allocator, name);
            try entries.append(allocator, .{
                .name = name,
                .data = name,
            });
        }
        const zipData = try buildZip(allocator, entries.items);
        allocator.free(nestedZip);
        nestedZip = zipData;
    }
    const zipPath = try context.writePhoto("photos.zip");
    try test_files.writeFile(std.testing.io, zipPath, nestedZip);
    return zipPath;
}

//
// Imports thirty photos from zips nested three deep. The files on the disk at any moment must be bounded by the number
// that are being imported and waiting, not by the number in the zips, and all of them must be gone at the end.
//
test "photos in nested zips are imported with only a few copied out at a time" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNewCountingCopies);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const limit = 3;
    context.context.useMaxConcurrentChildTasks(limit);
    const scratchDir = try path.join(allocator, &.{ context.tempDir, "scratch" });
    defer allocator.free(scratchDir);
    var counter: CopyCounter = .{
        .scratchDir = scratchDir,
    };
    context.backend.factoryState = &counter;
    const zipPath = try writeNestedZips(&context);

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var uploadTasks = try context.backend.tasksOfType(allocator, "upload-asset");
    defer uploadTasks.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 30), uploadTasks.values.len);
    const firstLogicalPath = try std.fmt.allocPrint(allocator, "{s}/nested.zip/nested.zip/inner0.jpg", .{zipPath});
    defer allocator.free(firstLogicalPath);
    try std.testing.expectEqualStrings(firstLogicalPath, uploadTasks.values[0].object.get("logicalPath").?.string);
    // As many running as the limit, as many waiting, and the one being opened.
    try std.testing.expect(counter.copiesMax > 1);
    try std.testing.expect(counter.copiesMax <= limit * 2 + 1);
    try std.testing.expectEqual(@as(usize, 0), try counter.countCopies());
}

//
// The second import of the same zip must recognise every photo in it from the zip's index, so it hashes nothing.
//
test "photos in a zip that have been imported are not copied out again" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNew);
    defer context.deinit(log);
    _ = try writeNestedZips(&context);
    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var secondBackend: MockBackend = .{
        .resultFactory = everyFileNew,
    };
    defer secondBackend.deinit();
    setQueueBackend(secondBackend.queueBackend());
    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    try std.testing.expectEqual(@as(usize, 0), secondBackend.addedTasks.items.len);
}

//
// One damaged photo in a zip must be recorded as failed under its path in the zip, with the others imported.
//
test "a damaged photo in a zip is recorded as failed and the others are imported" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNew);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const zipData = try buildZip(allocator, &.{
        .{
            .name = "a.jpg",
            .data = "first photo",
        },
        .{
            .name = "b.jpg",
            .data = "damaged photo",
        },
        .{
            .name = "c.jpg",
            .data = "third photo",
        },
    });
    defer allocator.free(zipData);
    zipData[std.mem.indexOf(u8, zipData, "damaged").?] = 'D';
    const zipPath = try context.writePhoto("photos.zip");
    try test_files.writeFile(std.testing.io, zipPath, zipData);

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var uploadTasks = try context.backend.tasksOfType(allocator, "upload-asset");
    defer uploadTasks.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), uploadTasks.values.len);
    const damagedPath = try std.fmt.allocPrint(allocator, "{s}/b.jpg", .{zipPath});
    defer allocator.free(damagedPath);
    const failedMessages = try eventsOfType(&context.context, allocator, "import-failed");
    defer allocator.free(failedMessages);
    try std.testing.expectEqual(@as(usize, 1), failedMessages.len);
    try std.testing.expectEqualStrings(damagedPath, failedMessages[0].get("logicalPath").?.string);

    const record = try loadImportRecord(allocator, std.testing.io, context.databaseDir);
    defer api.import_record.freeImportRecord(allocator, record);
    var failedCount: usize = 0;
    for (record.entries) |entry| {
        if (entry.outcome == .failed) {
            failedCount += 1;
            try std.testing.expectEqualStrings(damagedPath, entry.logicalPath);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), failedCount);
    try std.testing.expectEqual(@as(usize, 3), record.entries.len);
}

test "a missing or nonsensical concurrency limit fails loudly rather than importing unbounded" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    context.context.useMaxConcurrentChildTasks(0);

    try std.testing.expectError(error.Thrown, context.run(log, try context.makeData(false)));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "maxConcurrentChildTasks") != null);
}

//
// Adding any hash-file task fails, which stops the scan with an error.
//
fn addingHashFileFails(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = backend;
    _ = allocator;
    _ = data;
    if (std.mem.eql(u8, taskType, "hash-file")) {
        return error.ScanFailed;
    }
    return null;
}

test "childQueue.shutdown is called in the finally block even when scanPaths throws" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, addingHashFileFails);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");
    // The failure of the scan is logged; a passing test must write nothing to stderr, so the log is muted.

    try std.testing.expectError(error.ScanFailed, context.run(log, try context.makeData(false)));

    // shutdown() cancels the queue's tasks through the backend, confirming the finally block ran.
    try std.testing.expect(context.backend.cancelCount > 0);
}

//
// Releases the write lock another owner holds, once the import has waited for it for a second of the time of its Io. That time
// is the one the back-off sleeps of the import move, so the import has certainly been refused the lock and is waiting by the
// time it is released, however fast the machine is.
//
// The thread makes its own allocator, Io and storage of the database, from a copy of its directory, so it shares no storage with the
// import. What it reads of the import's Io is the time the import's sleeps have moved it, which VirtualTimeIo keeps for another thread
// to read.
//
fn releaseLockLater(databaseDir: [512]u8, databaseDirLength: usize, importTime: *virtual_time_io.VirtualTimeIo) void {
    // The thread's own log, which writes to the console.
    const log = utils.mute_log.MuteLog.init();
    var thread_allocator: @import("ziggy").utils.thread_allocator.ThreadAllocator = .init;
    defer thread_allocator.deinit();
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = thread_allocator.allocator();
    defer threaded.deinit();
    const io = threaded.io();
    while (importTime.jumped_nanoseconds.load(.monotonic) < 1_000_000_000) {
        utils.sleep.sleep(io, 1) catch {};
    }
    var created = storage_zig.storage_factory.createStorage(std.testing.allocator, io, "", databaseDir[0..databaseDirLength], null, null) catch |err| {
        std.debug.panic("The releaser could not open the database's storage: {s}", .{@errorName(err)});
    };
    defer created.deinit(std.testing.allocator);
    created.rawStorage.releaseWriteLock(std.testing.allocator, io, log, ".db/write.lock") catch {};
}

test "when acquireWriteLock returns false, retries until lock is acquired and sleep is called" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    _ = try context.writePhoto("img1.jpg");
    // Another owner holds the lock when the import first asks for it, and lets go of it a while later.
    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", context.databaseDir, null, null);
    defer created.deinit(allocator);
    try std.testing.expect(try created.rawStorage.acquireWriteLock(allocator, io, log, ".db/write.lock", "other-owner"));
    // Waiting for the lock logs each failed attempt; a passing test must write nothing to stderr, so the log is muted.
    var databaseDir: [512]u8 = undefined;
    @memcpy(databaseDir[0..context.databaseDir.len], context.databaseDir);
    const releaser = try std.Thread.spawn(.{}, releaseLockLater, .{ databaseDir, context.databaseDir.len, &virtual_time });
    defer releaser.join();

    const startedAt = std.Io.Clock.awake.now(io).toMilliseconds();
    const output_parsed = try context.runWithIo(io, log, try context.makeData(true));
    defer output_parsed.deinit();

    // The import waited for the lock rather than giving up.
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - startedAt >= 1000);
    const arrivals = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
}

test "localHashCache.save is called after all tasks complete" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const filePath = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // What the run learnt is on disk for the next run.
    var cache = try context.loadHashCache(log);
    defer cache.deinit(std.testing.allocator);
    const cached = try cache.getHash(allocator, filePath);
    if (cached) |entry| {
        var ownedEntry = entry;
        ownedEntry.deinit(allocator);
    }
    try std.testing.expect(cached != null);
}

test "after a successful upload, merkle-tree.addItem and metadataCollection.insertOne are called" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.writePhoto("img1.jpg");

    const output_parsed = try context.run(log, try context.makeData(false));
    defer output_parsed.deinit();

    const arrivals = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    const assetId = arrivals[0].get("assetId").?.string;
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expect(node_api.media_file_database.getFilesImported(filesTree.databaseMetadata) == 1);
    const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
    defer allocator.free(assetPath);
    try std.testing.expect(@import("merkle-tree-zig").merkle_tree.findItemInTree(filesTree.sort, assetPath) != null);

    var reopened = try node_api.media_file_database.createMediaFileDatabase(allocator, storage, context.uuidGenerator.uuidGenerator(), context.timestampProvider.timestampProvider());
    defer reopened.deinit();
    var found = false;
    var next: ?[]const u8 = null;
    while (true) {
        const page = try reopened.metadataCollection.getAll(io, log, next);
        for (page.records) |record| {
            if (std.mem.eql(u8, record.get("_id").?.string, assetId)) {
                found = true;
            }
        }
        for (@constCast(page.records)) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(page.records);
        if (next) |token| {
            allocator.free(token);
        }
        next = page.next;
        if (next == null) {
            break;
        }
    }
    try std.testing.expect(found);
}

test "sends import-success when hash-file reports a new file and upload-asset succeeds" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(true));
        defer ignored.deinit();
    }

    const successMessages = try eventsOfType(&context.context, std.testing.allocator, "import-success");
    defer std.testing.allocator.free(successMessages);
    try std.testing.expectEqual(@as(usize, 1), successMessages.len);
}

test "a child that ended cancelled is not counted as a failed file, and an ordinary failure is" {
        const log = utils.mute_log.MuteLog.init();
    {
        var context: ImportTest = undefined;
        try context.init(log, sameNewHashUploadCancelled);
        defer context.deinit(log);
        _ = try context.writePhoto("img1.jpg");

        {
        const ignored = try context.run(log, try context.makeData(true));
        defer ignored.deinit();
    }

        const failedMessages = try eventsOfType(&context.context, std.testing.allocator, "import-failed");
        defer std.testing.allocator.free(failedMessages);
        try std.testing.expectEqual(@as(usize, 0), failedMessages.len);
    }
    {
        var context: ImportTest = undefined;
        try context.init(log, sameNewHashUploadFails);
        defer context.deinit(log);
        // The failed upload is logged; a passing test must write nothing to stderr, so the log is muted.
        _ = try context.writePhoto("img1.jpg");

        {
        const ignored = try context.run(log, try context.makeData(true));
        defer ignored.deinit();
    }

        const failedMessages = try eventsOfType(&context.context, std.testing.allocator, "import-failed");
        defer std.testing.allocator.free(failedMessages);
        try std.testing.expectEqual(@as(usize, 1), failedMessages.len);
    }
}

test "queues a hash-file task for each file found by scanPaths" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const firstPath = try context.writePhoto("img1.jpg");
    const secondPath = try context.writePhoto("img2.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var hashFileTasks = try context.backend.tasksOfType(allocator, "hash-file");
    defer hashFileTasks.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), hashFileTasks.values.len);
    try std.testing.expectEqualStrings(firstPath, hashFileTasks.values[0].object.get("filePath").?.string);
    try std.testing.expectEqualStrings("image/jpeg", hashFileTasks.values[0].object.get("contentType").?.string);
    try std.testing.expectEqualStrings(context.databaseDir, hashFileTasks.values[0].object.get("storageDescriptor").?.object.get("databasePath").?.string);
    try std.testing.expectEqualStrings("session-1", hashFileTasks.values[0].object.get("sessionId").?.string);
    try std.testing.expectEqual(false, hashFileTasks.values[0].object.get("dryRun").?.bool);
    try std.testing.expectEqualStrings(secondPath, hashFileTasks.values[1].object.get("filePath").?.string);
}

test "sends scan-progress messages during scanning" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    const scanProgress = try eventsOfType(&context.context, std.testing.allocator, "scan-progress");
    defer std.testing.allocator.free(scanProgress);
    try std.testing.expect(scanProgress.len > 0);
    try std.testing.expectEqualStrings("photos", scanProgress[0].get("currentPath").?.string);
}

test "reports its job as it scans, carrying the tag it was queued with" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    const allocator = std.testing.allocator;

    {
        const ignored = try context.run(log, try context.withJob(try context.makeData(false), "session-1", "Importing photos", "session-1"));
        defer ignored.deinit();
    }

    const jobMessages = try eventsOfType(&context.context, allocator, "job-progress");
    defer allocator.free(jobMessages);
    try std.testing.expect(jobMessages.len > 0);
    const job = jobMessages[0].get("job").?.object;
    try std.testing.expectEqualStrings("session-1", job.get("id").?.string);
    try std.testing.expectEqualStrings("Importing photos", job.get("name").?.string);
    // The session id the import was queued under, so Cancel stops this import's tasks.
    try std.testing.expectEqualStrings("session-1", job.get("cancelSource").?.string);
    try std.testing.expectEqualStrings("0 imported, 0 already there", jobMessages[0].get("progressMessage").?.string);
}

test "reports no job when the import was queued without a tag" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    const jobMessages = try eventsOfType(&context.context, std.testing.allocator, "job-progress");
    defer std.testing.allocator.free(jobMessages);
    try std.testing.expectEqual(@as(usize, 0), jobMessages.len);
}

test "sends file-ignored messages when files are ignored" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // Two files that are not media, and a photo after them, so the scan reports progress once both have
    // been ignored.
    _ = try context.writePhoto("a.txt");
    _ = try context.writePhoto("b.txt");
    _ = try context.writePhoto("c.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    const ignoredMessages = try eventsOfType(&context.context, allocator, "file-ignored");
    defer allocator.free(ignoredMessages);
    var ignored: i64 = 0;
    for (ignoredMessages) |message| {
        ignored += message.get("count").?.integer;
    }
    try std.testing.expectEqual(@as(i64, 2), ignored);
}

test "stops queuing tasks when cancelled" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");
    context.context.cancel();

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var hashFileTasks = try context.backend.tasksOfType(std.testing.allocator, "hash-file");
    defer hashFileTasks.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), hashFileTasks.values.len);
}

test "skips duplicate hashes discovered in the same scan" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, sameNewHashUploadFails);
    defer context.deinit(log);
    // The failed upload is logged; a passing test must write nothing to stderr, so the log is muted.
    // Both files return the same hash: the second should be skipped.
    _ = try context.writePhoto("img1.jpg");
    _ = try context.writePhoto("img2.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // Only one upload-asset task should be queued (duplicate skipped).
    var uploadTasks = try context.backend.tasksOfType(std.testing.allocator, "upload-asset");
    defer uploadTasks.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), uploadTasks.values.len);
}

//
// Checks that a file whose content an earlier file in the same scan is already being imported with
// is reported as skipped, so whatever counts the import's events counts it. Two files hash the same
// and the upload succeeds: one import-success and one import-skipped are expected, with no import-failed.
//
test "sends import-skipped message for a duplicate hash discovered in the same scan" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");
    _ = try context.writePhoto("img2.jpg");

    const result_parsed = try context.run(log, try context.makeData(false));
    defer result_parsed.deinit();

    const allocator = std.testing.allocator;
    const successMessages = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(successMessages);
    try std.testing.expectEqual(@as(usize, 1), successMessages.len);
    const skippedMessages = try eventsOfType(&context.context, allocator, "import-skipped");
    defer allocator.free(skippedMessages);
    try std.testing.expectEqual(@as(usize, 1), skippedMessages.len);
    const failedMessages = try eventsOfType(&context.context, allocator, "import-failed");
    defer allocator.free(failedMessages);
    try std.testing.expectEqual(@as(usize, 0), failedMessages.len);
}

test "sends import-skipped message when hash already in database" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    // The database already holds this hash, so the lookup in the hash sort index finds it and the
    // photo is treated as already imported.
    try context.holdInDatabase(log, "c0c0c0c0-0000-4000-8000-000000000000", NEW_HASH);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    const skippedMessages = try eventsOfType(&context.context, std.testing.allocator, "import-skipped");
    defer std.testing.allocator.free(skippedMessages);
    try std.testing.expectEqual(@as(usize, 1), skippedMessages.len);
}


test "reports an media import as a job under its own name" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.withJob(try context.mediaImportData(), "import:/test/db", "Media import", "import"));
        defer ignored.deinit();
    }

    // Media import is a job like any other. It runs the same handler as a manual import, so
    // the only thing separating them in the list is what the row is called.
    const jobMessages = try eventsOfType(&context.context, std.testing.allocator, "job-progress");
    defer std.testing.allocator.free(jobMessages);
    try std.testing.expect(jobMessages.len > 0);
    try std.testing.expectEqualStrings("Media import", jobMessages[0].get("job").?.object.get("name").?.string);
}



test "files an ordinary file under its own path and its own stat" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const filePath = try context.writePhoto("img1.jpg");
    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, filePath, .{});

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    var cache = try context.loadHashCache(log);
    defer cache.deinit(std.testing.allocator);
    const listing = try cache.getAllEntries(allocator);
    defer freeEntries(allocator, listing);
    try std.testing.expectEqual(@as(usize, 1), listing.items.len);
    try std.testing.expectEqual(false, listing.items[0].keyedBySourceId);
    try std.testing.expectEqual(@as(u64, stat.size), listing.items[0].size);
    var entry = (try cache.getHash(allocator, filePath)).?;
    defer entry.deinit(allocator);
    try std.testing.expectEqualStrings(NEW_HASH, &std.fmt.bytesToHex(entry.hash[0..32].*, .lower));
}

test "records the asset id against the cache entry once the database write has landed" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const filePath = try context.writePhoto("img1.jpg");

    const output_parsed = try context.run(log, try context.mediaImportData());
    defer output_parsed.deinit();

    // Under the source id, because that is what the entry is filed under, and with the id the
    // upload reported rather than anything invented here.
    const arrivals = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    const assetId = arrivals[0].get("assetId").?.string;
    var cache = try context.loadHashCache(log);
    defer cache.deinit(std.testing.allocator);
    var entry = (try cache.getHash(allocator, filePath)).?;
    defer entry.deinit(allocator);
    try std.testing.expectEqualStrings(assetId, entry.assetId.?);
}

test "records the id of an asset the database already held, so it is not looked up again" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    // The database holds this hash, which is what makes it already-imported. The import reads
    // that from the map it builds when the run starts, not from the task result.
    try context.holdInDatabase(log, "d0d0d0d0-0000-4000-8000-000000000000", NEW_HASH);
    const filePath = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.mediaImportData());
        defer ignored.deinit();
    }

    var cache = try context.loadHashCache(log);
    defer cache.deinit(std.testing.allocator);
    var entry = (try cache.getHash(allocator, filePath)).?;
    defer entry.deinit(allocator);
    try std.testing.expectEqualStrings("d0d0d0d0-0000-4000-8000-000000000000", entry.assetId.?);
}

//
// What the hash-file results below read the import record for.
//
const IRecordSnapshot = struct {
    // The database whose import record is read.
    databaseDir: []const u8,

    // The number of the task, counting from one, at which the record is read.
    atTask: usize,

    // How many entries the record held at that point, once it has been read.
    entriesAtThatPoint: ?usize = null,
};

//
// Every hash-file task reports the hash the database already holds, and the import record is read when the task numbered
// by the snapshot is added.
//
fn hashFileSnapshotsImportRecord(backend: *MockBackend, allocator: std.mem.Allocator, taskType: []const u8, data: std.json.Value) anyerror!?IMockResult {
    _ = data;
    if (!std.mem.eql(u8, taskType, "hash-file")) {
        return null;
    }
    const snapshot: *IRecordSnapshot = @ptrCast(@alignCast(backend.factoryState.?));
    if (backend.addedTasks.items.len == snapshot.atTask) {
        const record = try loadImportRecord(allocator, std.testing.io, snapshot.databaseDir);
        defer api.import_record.freeImportRecord(allocator, record);
        snapshot.entriesAtThatPoint = record.entries.len;
    }
    return .{
        .status = .Succeeded,
        .outputs = try hashOutputs(allocator, DEFAULT_HASH),
    };
}

test "writes the import record part way through a long import, not only at the end" {
    const log = utils.mute_log.MuteLog.init();
    // An import of two thousand photos that died at nineteen hundred used to write no record at
    // all, because the record was only written in the finally at the end of the run. Media
    // import made that worse: a run that goes on until the app quits never reaches the end.
    var context: ImportTest = undefined;
    try context.init(log, hashFileSnapshotsImportRecord);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const limit = 10;
    context.context.useMaxConcurrentChildTasks(limit);
    const fileCount = import_assets_worker.IMPORT_RECORD_FLUSH_SIZE + 50;
    var fileNumber: usize = 0;
    while (fileNumber < fileCount) : (fileNumber += 1) {
        const photoName = try std.fmt.allocPrint(allocator, "img{d}.jpg", .{fileNumber});
        defer allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }
    // At most as many tasks are in flight as the limit, so when this task is added more outcomes than the flush size have been
    // recorded. The scan is still going, because it keeps only as many files waiting as the limit, so the write it makes when it
    // ends has not happened yet.
    var snapshot: IRecordSnapshot = .{
        .databaseDir = context.databaseDir,
        .atTask = import_assets_worker.IMPORT_RECORD_FLUSH_SIZE + limit * 2,
    };
    context.backend.factoryState = &snapshot;

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // The record held one flush's worth at that point, written at the hundred mark, and holds every file at the end.
    try std.testing.expectEqual(@as(?usize, import_assets_worker.IMPORT_RECORD_FLUSH_SIZE), snapshot.entriesAtThatPoint);
    const record = try loadImportRecord(allocator, std.testing.io, context.databaseDir);
    defer api.import_record.freeImportRecord(allocator, record);
    try std.testing.expectEqual(@as(usize, fileCount), record.entries.len);
}

test "writes the import record once at the end of a short import" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    const record = try loadImportRecord(std.testing.allocator, std.testing.io, context.databaseDir);
    defer api.import_record.freeImportRecord(std.testing.allocator, record);
    try std.testing.expectEqual(@as(usize, 1), record.entries.len);
}

test "records against the database path, not the database's storage" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // The record is a local file worked out from the database path. Handing the record a storage
    // is what used to put it inside the database, where several machines overwrote each other's.
    const importRecordPath = try getImportRecordPath(allocator, context.databaseDir);
    defer allocator.free(importRecordPath);
    try std.testing.expect(test_files.fileExists(std.testing.io, importRecordPath));
    try std.testing.expect(!std.mem.startsWith(u8, importRecordPath, context.databaseDir));
}

test "a dry run records nothing, because it changed nothing" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, hashFileReportsDefault);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(true));
        defer ignored.deinit();
    }

    const importRecordPath = try getImportRecordPath(std.testing.allocator, context.databaseDir);
    defer std.testing.allocator.free(importRecordPath);
    try std.testing.expect(!test_files.fileExists(std.testing.io, importRecordPath));
}

//
// A folder media source that notes each item the import releases in a file beside the session directories. The scanner builds its
// own media source, so the releases are visible nowhere else.

test "reports what an media import is doing, so the panel has something to show" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.mediaImportData());
        defer ignored.deinit();
    }

    const progressMessages = try eventsOfType(&context.context, std.testing.allocator, "import-progress");
    defer std.testing.allocator.free(progressMessages);
    try std.testing.expect(progressMessages.len > 0);
}

test "says how much of what it skipped was recognised without opening the file" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The first photo of the folder is recorded in the hash cache as already imported, so the scanner
    // recognises it without opening it.
    const skippedPath = try context.writePhoto("a.jpg");
    _ = try context.writePhoto("b.jpg");
    const stat = try std.Io.Dir.cwd().statFile(io, skippedPath, .{});
    const hashCacheDir = try getHashCacheDir(allocator, context.databaseDir);
    defer allocator.free(hashCacheDir);
    var cache = try HashCache.init(allocator, hashCacheDir, false);
    _ = try cache.load(allocator, io, log);
    var hash: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&hash, DEFAULT_HASH);
    try cache.addSourceHash(allocator, skippedPath, .{
        .hash = &hash,
        .length = stat.size,
        .lastModified = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms)),
    });
    _ = try cache.setAssetId(allocator, skippedPath, "b0b0b0b0-0000-4000-8000-000000000000");
    try cache.save(allocator, io, log);
    cache.deinit(allocator);

    {
        const ignored = try context.run(log, try context.mediaImportData());
        defer ignored.deinit();
    }

    const progressMessages = try eventsOfType(&context.context, allocator, "import-progress");
    defer allocator.free(progressMessages);
    try std.testing.expect(progressMessages.len > 0);
    for (progressMessages) |message| {
        try std.testing.expectEqual(@as(i64, 1), message.get("skippedBeforeOpening").?.integer);
        try std.testing.expectEqual(@as(i64, 1), message.get("skipped").?.integer);
    }
}

test "reports what a manual import is doing, through the very same message" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // One kind of progress event, sent by both kinds of import. The panel shows either without
    // knowing which it is watching.
    const progressMessages = try eventsOfType(&context.context, allocator, "import-progress");
    defer allocator.free(progressMessages);
    try std.testing.expect(progressMessages.len > 0);
    // It does not badge what the user imported by hand as something that arrived on its own.
    const successMessages = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(successMessages);
    for (successMessages) |message| {
        try std.testing.expectEqualStrings("manual", message.get("source").?.string);
    }
}

test "names the database an media arrival landed in, which the gallery needs" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    // Media import writes to the default database, which is not necessarily the one on
    // screen. An arrival in another database is not that gallery's to show.
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.mediaImportData());
        defer ignored.deinit();
    }

    const arrivals = try eventsOfType(&context.context, std.testing.allocator, "import-success");
    defer std.testing.allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    try std.testing.expectEqualStrings(context.databaseDir, arrivals[0].get("databasePath").?.string);
    try std.testing.expectEqualStrings("media", arrivals[0].get("source").?.string);
}

test "sends the arrival's asset as the record itself, which the gallery lays out" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    _ = try context.writePhoto("img1.jpg");

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // The gallery sets the layout fields on the asset it is given, so a string (the encoded record the upload carries) breaks it.
    const arrivals = try eventsOfType(&context.context, std.testing.allocator, "import-success");
    defer std.testing.allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    const asset = arrivals[0].get("asset").?;
    try std.testing.expect(asset == .object);
    try std.testing.expectEqualStrings(arrivals[0].get("assetId").?.string, asset.object.get("_id").?.string);
}

test "the arrival carries the size of the file that arrived" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const fileName = "img1.jpg";
    _ = try context.writePhoto(fileName);

    {
        const ignored = try context.run(log, try context.makeData(false));
        defer ignored.deinit();
    }

    // The writePhoto helper writes the file name as the file's content, so the size is its length.
    const arrivals = try eventsOfType(&context.context, std.testing.allocator, "import-success");
    defer std.testing.allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    const fileSize = arrivals[0].get("fileSize").?;
    try std.testing.expectEqual(@as(i64, fileName.len), fileSize.integer);
    const properties = arrivals[0].get("asset").?.object.get("properties").?.object;
    try std.testing.expectEqual(@as(i64, fileName.len), properties.get("fileSize").?.integer);
}

test "writes fewer assets than a batch holds rather than stranding them" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Assets are held back until a batch is worth committing, because every batch pays for a
    // full database commit whatever its size. What that must never do is strand the last few:
    // a run that took in fewer than a batch's worth has to write them anyway, and a mobile
    // taking in one photo is exactly that run.
    _ = try context.writePhoto("img1.jpg");

    const output_parsed = try context.run(log, try context.mediaImportData());
    defer output_parsed.deinit();

    const arrivals = try eventsOfType(&context.context, allocator, "import-success");
    defer allocator.free(arrivals);
    try std.testing.expectEqual(@as(usize, 1), arrivals.len);
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), node_api.media_file_database.getFilesImported(filesTree.databaseMetadata));
}


test "an import of more than 100 files flushes the reader caches without losing any files" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, newFileUploads);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    var fileNumber: usize = 0;
    while (fileNumber < 101) : (fileNumber += 1) {
        const photoName = try std.fmt.allocPrint(allocator, "flush-{d}.jpg", .{fileNumber});
        defer allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }

    const output_parsed = try context.run(log, try context.makeData(false));
    defer output_parsed.deinit();
    var hashFileTasks = try context.backend.tasksOfType(allocator, "hash-file");
    defer hashFileTasks.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 101), hashFileTasks.values.len);
}

//
// Writes the given number of photos into the folder that is imported, each with its own name and content.
//
fn writePhotos(context: *ImportTest, photoCount: usize) !void {
    for (0..photoCount) |photoNumber| {
        const photoName = try std.fmt.allocPrint(std.testing.allocator, "photo-{d}.jpg", .{photoNumber});
        defer std.testing.allocator.free(photoName);
        _ = try context.writePhoto(photoName);
    }
}

//
// The goal is that uploaded files never pile up in memory: the database is written each time a full batch is waiting. The method is
// to import two batches and ten more photos with a backend that always has another completion ready, and read the size of each write
// from the log.
//
test "the database is written each time a full batch is waiting" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNew);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const batchSize = import_assets_worker.DATABASE_BATCH_SIZE;
    const photoCount = batchSize * 2 + 10;
    try writePhotos(&context, photoCount);
    var batchSizeLog: BatchSizeLog = .{};
    defer batchSizeLog.deinit();

    const output_parsed = try context.run(batchSizeLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expectEqualSlices(usize, &.{ batchSize, batchSize, 10 }, batchSizeLog.batchSizes.items);
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer filesTree.deinit(allocator);
    try std.testing.expectEqual(@as(u64, photoCount), node_api.media_file_database.getFilesImported(filesTree.databaseMetadata));
}

//
// Counts the photo records saved in the test's database, reading them from disk.
//
fn countSavedRecords(context: *ImportTest) !usize {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log = utils.mute_log.MuteLog.init();
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    var reopened = try node_api.media_file_database.createMediaFileDatabase(allocator, created.storage, context.uuidGenerator.uuidGenerator(), context.timestampProvider.timestampProvider());
    defer reopened.deinit();
    var recordCount: usize = 0;
    var next: ?[]const u8 = null;
    while (true) {
        const page = try reopened.metadataCollection.getAll(io, log, next);
        recordCount += page.records.len;
        for (@constCast(page.records)) |*record| {
            record.deinitFields(allocator);
        }
        allocator.free(page.records);
        if (next) |token| {
            allocator.free(token);
        }
        next = page.next;
        if (next == null) {
            return recordCount;
        }
    }
}

//
// What the test of the release size reads from disk during a write.
//
const SavedRecordCounts = struct {
    // The import being watched.
    importTest: *ImportTest,

    // The records on disk after the last photo before the first save.
    beforeSave: usize = 0,

    // The records on disk after the first save.
    afterSave: usize = 0,

    //
    // Counts the records on disk on each side of the first save.
    //
    fn onFileAdded(context: *anyopaque, fileCount: usize) anyerror!void {
        const self: *SavedRecordCounts = @ptrCast(@alignCast(context));
        if (fileCount == import_assets_worker.DATABASE_RELEASE_SIZE - 1) {
            self.beforeSave = try countSavedRecords(self.importTest);
        }
        if (fileCount == import_assets_worker.DATABASE_RELEASE_SIZE) {
            self.afterSave = try countSavedRecords(self.importTest);
        }
    }

    //
    // Fails the test: this import should log no exception.
    //
    fn onException(_: *anyopaque) anyerror!void {
        return error.ImportLoggedAnException;
    }
};

//
// The goal is that a write does not hold the whole batch in memory. The method is to import one part-filled batch, read the database
// from disk while the write is still going, and check that the first photos are saved before the rest are added.
//
test "a batch is saved a few photos at a time" {
    var context: ImportTest = undefined;
    try context.init(utils.mute_log.MuteLog.init(), everyFileNew);
    defer context.deinit(utils.mute_log.MuteLog.init());
    const releaseSize = import_assets_worker.DATABASE_RELEASE_SIZE;
    const photoCount = releaseSize * 2 + 10;
    try writePhotos(&context, photoCount);
    var counts: SavedRecordCounts = .{
        .importTest = &context,
    };
    var progressLog: ImportProgressLog = .{
        .context = &counts,
        .onFileAdded = SavedRecordCounts.onFileAdded,
        .onException = SavedRecordCounts.onException,
    };
    // The test's database holds a record before the import.
    const recordsBefore = try countSavedRecords(&context);

    const output_parsed = try context.run(progressLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expectEqual(recordsBefore, counts.beforeSave);
    try std.testing.expectEqual(recordsBefore + releaseSize, counts.afterSave);
    try std.testing.expectEqual(recordsBefore + photoCount, try countSavedRecords(&context));
}

//
// Counts the files named in the database's file list, reading the list from disk.
//
fn countListedFiles(context: *ImportTest) !u64 {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log = utils.mute_log.MuteLog.init();
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    var filesTree = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer filesTree.deinit(allocator);
    const sort = filesTree.sort orelse {
        return 0;
    };
    return sort.leafCount;
}

//
// What the test of the save order reads from disk when the first photo is added, which is before any metadata is saved.
//
const FirstPhotoCounts = struct {
    // The import being watched.
    importTest: *ImportTest,

    // The files in the file list on disk.
    listedFiles: u64 = 0,

    // The metadata records on disk.
    savedRecords: usize = 0,

    //
    // Counts what is on disk when the first photo is added.
    //
    fn onFileAdded(context: *anyopaque, fileCount: usize) anyerror!void {
        const self: *FirstPhotoCounts = @ptrCast(@alignCast(context));
        if (fileCount == 1) {
            self.listedFiles = try countListedFiles(self.importTest);
            self.savedRecords = try countSavedRecords(self.importTest);
        }
    }

    //
    // Fails the test: this import should log no exception.
    //
    fn onException(_: *anyopaque) anyerror!void {
        return error.ImportLoggedAnException;
    }
};

//
// The goal is that metadata is never saved for a photo whose files are missing from the file list. The method is to import one
// batch, read the database from disk when the first photo is added, and check that the list is complete before any metadata is saved.
//
test "the file list is saved before the metadata" {
    var context: ImportTest = undefined;
    try context.init(utils.mute_log.MuteLog.init(), everyFileNew);
    defer context.deinit(utils.mute_log.MuteLog.init());
    const photoCount = import_assets_worker.DATABASE_RELEASE_SIZE + 5;
    try writePhotos(&context, photoCount);
    var counts: FirstPhotoCounts = .{
        .importTest = &context,
    };
    var progressLog: ImportProgressLog = .{
        .context = &counts,
        .onFileAdded = FirstPhotoCounts.onFileAdded,
        .onException = FirstPhotoCounts.onException,
    };
    const filesBefore = try countListedFiles(&context);
    const recordsBefore = try countSavedRecords(&context);

    const output_parsed = try context.run(progressLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expect(counts.listedFiles >= filesBefore + photoCount);
    try std.testing.expectEqual(try countListedFiles(&context), counts.listedFiles);
    try std.testing.expectEqual(recordsBefore, counts.savedRecords);
    try std.testing.expectEqual(recordsBefore + photoCount, try countSavedRecords(&context));
}

//
// Puts a file where one of the database's directories is, part way through a write, so that the write's next save fails. The directory is
// put back when the import reports the failure.
//
const BlockedSave = struct {
    // The directory that is blocked.
    blockedDir: []const u8,

    // Where the directory is kept while it is blocked.
    movedDir: []const u8,

    // How many photos are added before the directory is blocked.
    blockedAfter: usize,

    // How many exceptions the import logged.
    exceptionCount: usize = 0,

    //
    // Blocks the directory once enough photos have been added.
    //
    fn onFileAdded(context: *anyopaque, fileCount: usize) anyerror!void {
        const self: *BlockedSave = @ptrCast(@alignCast(context));
        if (fileCount == self.blockedAfter) {
            const cwd = std.Io.Dir.cwd();
            try cwd.rename(self.blockedDir, cwd, self.movedDir, std.testing.io);
            try test_files.writeFile(std.testing.io, self.blockedDir, "blocked");
        }
    }

    //
    // Puts the directory back, so the next write can save.
    //
    fn onException(context: *anyopaque) anyerror!void {
        const self: *BlockedSave = @ptrCast(@alignCast(context));
        self.exceptionCount += 1;
        const cwd = std.Io.Dir.cwd();
        try cwd.deleteFile(std.testing.io, self.blockedDir);
        try cwd.rename(self.movedDir, cwd, self.blockedDir, std.testing.io);
    }
};

//
// The goal is that a write which fails after saving some of its photos is finished by the next one. The method is to make the second
// save of the first write fail, then check that every photo is in the database once.
//
test "a write that failed part way is finished by the next one" {
    const allocator = std.testing.allocator;
    var context: ImportTest = undefined;
    try context.init(utils.mute_log.MuteLog.init(), everyFileNew);
    defer context.deinit(utils.mute_log.MuteLog.init());
    const photoCount = import_assets_worker.DATABASE_BATCH_SIZE + 10;
    try writePhotos(&context, photoCount);
    const recordsDir = try path.join(allocator, &.{ context.databaseDir, ".db", "bson" });
    defer allocator.free(recordsDir);
    const movedDir = try path.join(allocator, &.{ context.databaseDir, ".db", "bson-moved" });
    defer allocator.free(movedDir);
    var blockedSave: BlockedSave = .{
        .blockedDir = recordsDir,
        .movedDir = movedDir,
        .blockedAfter = import_assets_worker.DATABASE_RELEASE_SIZE,
    };
    var progressLog: ImportProgressLog = .{
        .context = &blockedSave,
        .onFileAdded = BlockedSave.onFileAdded,
        .onException = BlockedSave.onException,
    };
    const recordsBefore = try countSavedRecords(&context);

    const output_parsed = try context.run(progressLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), blockedSave.exceptionCount);
    try std.testing.expectEqual(recordsBefore + photoCount, try countSavedRecords(&context));
}

//
// Counts the photos in the database's hash index, reading it from disk.
//
fn countIndexedRecords(context: *ImportTest) !usize {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log = utils.mute_log.MuteLog.init();
    var created = try test_files.directoryStorage(allocator, io, context.databaseDir);
    defer created.deinit(allocator);
    var reopened = try node_api.media_file_database.createMediaFileDatabase(allocator, created.storage, context.uuidGenerator.uuidGenerator(), context.timestampProvider.timestampProvider());
    defer reopened.deinit();
    const hashIndex = try reopened.metadataCollection.sortIndex("hash", .asc);
    var recordCount: usize = 0;
    var pageId: ?[]const u8 = null;
    while (true) {
        const page = try hashIndex.getPage(io, log, pageId);
        recordCount += page.records.len;
        for (page.records) |*record| {
            record.deinitFields(hashIndex.allocator);
        }
        hashIndex.allocator.free(page.records);
        pageId = page.nextPageId;
        if (pageId == null) {
            return recordCount;
        }
    }
}

//
// The goal is that no photo is left out of the indexes when a save stores the photos and then fails to store the indexes. The method is
// to block the hash index just before a save, then check that the next write puts every photo in the database and in the index once.
//
test "a write that failed before its indexes were saved is finished by the next one" {
    const allocator = std.testing.allocator;
    var context: ImportTest = undefined;
    try context.init(utils.mute_log.MuteLog.init(), everyFileNew);
    defer context.deinit(utils.mute_log.MuteLog.init());
    const photoCount = import_assets_worker.DATABASE_BATCH_SIZE + 10;
    try writePhotos(&context, photoCount);
    const indexDir = try path.join(allocator, &.{ context.databaseDir, ".db", "bson", "indexes", "metadata", "hash_asc" });
    defer allocator.free(indexDir);
    const movedDir = try path.join(allocator, &.{ context.databaseDir, ".db", "hash-index-moved" });
    defer allocator.free(movedDir);
    var blockedSave: BlockedSave = .{
        .blockedDir = indexDir,
        .movedDir = movedDir,
        // The last photo before the save, so the photos of this group are already in the loaded index.
        .blockedAfter = import_assets_worker.DATABASE_RELEASE_SIZE * 2 - 1,
    };
    var progressLog: ImportProgressLog = .{
        .context = &blockedSave,
        .onFileAdded = BlockedSave.onFileAdded,
        .onException = BlockedSave.onException,
    };
    const recordsBefore = try countSavedRecords(&context);
    const indexedBefore = try countIndexedRecords(&context);

    const output_parsed = try context.run(progressLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), blockedSave.exceptionCount);
    try std.testing.expectEqual(recordsBefore + photoCount, try countSavedRecords(&context));
    try std.testing.expectEqual(indexedBefore + photoCount, try countIndexedRecords(&context));
}

//
// The goal is that files do not pile up while another program holds the write lock. The method is to hold the lock when the first batch
// fills, let go of it a while later, and check that the import waited and that no write held more than a batch.
//
test "a full batch waits for the write lock rather than letting more files pile up" {
    const log = utils.mute_log.MuteLog.init();
    var context: ImportTest = undefined;
    try context.init(log, everyFileNew);
    defer context.deinit(log);
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.initWith(allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    const batchSize = import_assets_worker.DATABASE_BATCH_SIZE;
    try writePhotos(&context, batchSize + 10);
    var batchSizeLog: BatchSizeLog = .{};
    defer batchSizeLog.deinit();
    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", context.databaseDir, null, null);
    defer created.deinit(allocator);
    // The lock is dated an hour ahead. A lock expires ten seconds after its date, so on a slow machine one with the present date
    // can expire before the first batch fills, and the import then never waits.
    var lock_time: virtual_time_io.VirtualTimeIo = undefined;
    lock_time.init(allocator);
    defer lock_time.deinit();
    try utils.sleep.sleep(lock_time.io(), 60 * 60 * 1000);
    try std.testing.expect(try created.rawStorage.acquireWriteLock(allocator, lock_time.io(), log, ".db/write.lock", "other-owner"));
    var databaseDir: [512]u8 = undefined;
    @memcpy(databaseDir[0..context.databaseDir.len], context.databaseDir);
    const releaser = try std.Thread.spawn(.{}, releaseLockLater, .{ databaseDir, context.databaseDir.len, &virtual_time });
    defer releaser.join();

    const output_parsed = try context.runWithIo(io, batchSizeLog.ilog(), try context.makeData(false));
    defer output_parsed.deinit();

    try std.testing.expectEqualSlices(usize, &.{ batchSize, 10 }, batchSizeLog.batchSizes.items);
}
