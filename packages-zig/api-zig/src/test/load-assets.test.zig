const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const api_zig = @import("api-zig");
const task_queue_zig = @import("ziggy").task_queue;
const utils = @import("utils-zig");
const loadAssets = api_zig.load_assets.loadAssets;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const IQueueBackend = task_queue_zig.queue_backend.IQueueBackend;
const setQueueBackend = task_queue_zig.queue_backend.setQueueBackend;
const types = task_queue_zig.types;
const TaskPriority = types.TaskPriority;
const UnsubscribeFn = types.UnsubscribeFn;
const TaskAddedCallback = types.TaskAddedCallback;
const TaskEventCallback = types.TaskEventCallback;
const TasksCancelledCallback = types.TasksCancelledCallback;
const WorkerTaskCompletionCallback = types.WorkerTaskCompletionCallback;

const io = std.testing.io;

//
// What one call to addTask was given, so a test can assert on the priority it asked for.
//
const IRecordedTask = struct {
    // The handler name.
    type: []const u8,

    // The input data, as JSON text.
    dataJson: []const u8,

    // The explicit task id, or null when the queue was left to mint one.
    taskId: ?[]const u8,

    // The priority asked for, or null when none was named.
    priority: ?TaskPriority,
};

//
// A queue backend that records what it was asked to add and does nothing else. loadAssets only ever
// queues, so this is the whole of what it touches.
//
const RecordingQueueBackend = struct {
    // Allocates the recorded tasks.
    allocator: std.mem.Allocator,

    // Every task added through this backend, in order.
    addedTasks: std.ArrayList(IRecordedTask) = .empty,

    //
    // Frees the tasks recorded and the copies of their input data.
    //
    fn deinit(self: *RecordingQueueBackend) void {
        for (self.addedTasks.items) |task| {
            self.allocator.free(task.dataJson);
        }
        self.addedTasks.deinit(self.allocator);
    }

    //
    // Gets the IQueueBackend interface of this backend.
    //
    fn queueBackend(self: *RecordingQueueBackend) IQueueBackend {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    //
    // The IQueueBackend functions of this backend.
    //
    const vtable: IQueueBackend.VTable = .{
        .addTask = addTaskErased,
        .onTaskAdded = onTaskAddedErased,
        .onTaskComplete = onTaskCompleteErased,
        .onTaskEvent = onTaskEventErased,
        .onAnyTaskEvent = onAnyTaskEventErased,
        .cancelTasks = cancelTasksErased,
        .onTasksCancelled = onTasksCancelledErased,
        .shutdown = shutdownErased,
        .waitForMessage = waitForMessageErased,
    };

    //
    // Records the task.
    //
    fn addTaskErased(ptr: *anyopaque, allocator: std.mem.Allocator, _: std.Io, _: ILog, taskType: []const u8, data: std.json.Value, source: []const u8, taskId: ?[]const u8, priority: ?TaskPriority) anyerror![]const u8 {
        _ = source;
        const self: *RecordingQueueBackend = @ptrCast(@alignCast(ptr));
        try self.addedTasks.append(self.allocator, .{
            .type = taskType,
            .dataJson = try std.json.Stringify.valueAlloc(self.allocator, data, .{}),
            .taskId = taskId,
            .priority = priority,
        });
        return allocator.dupe(u8, taskId orelse "generated-id");
    }

    //
    // Nothing is ever in flight here, so a subscription has nothing to remove.
    //
    fn noSubscription() UnsubscribeFn {
        return .{
            .context = null,
            .key = 0,
            .function = removeNothing,
        };
    }

    //
    // Removes a subscription that was never kept.
    //
    fn removeNothing(context: ?*anyopaque, _: std.mem.Allocator, key: usize) void {
        _ = context;
        _ = key;
    }

    //
    // Nothing subscribed.
    //
    fn onTaskAddedErased(ptr: *anyopaque, _: std.mem.Allocator, source: []const u8, callback: TaskAddedCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = source;
        _ = callback;
        return noSubscription();
    }

    //
    // Nothing subscribed.
    //
    fn onTaskCompleteErased(ptr: *anyopaque, _: std.mem.Allocator, callback: WorkerTaskCompletionCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = callback;
        return noSubscription();
    }

    //
    // Nothing subscribed.
    //
    fn onTaskEventErased(ptr: *anyopaque, _: std.mem.Allocator, eventType: []const u8, callback: TaskEventCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = eventType;
        _ = callback;
        return noSubscription();
    }

    //
    // Nothing subscribed.
    //
    fn onAnyTaskEventErased(ptr: *anyopaque, _: std.mem.Allocator, callback: TaskEventCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = callback;
        return noSubscription();
    }

    //
    // Nothing is ever running here, so there is nothing to cancel.
    //
    fn cancelTasksErased(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, _: ILog, source: []const u8) void {
        _ = ptr;
        _ = source;
    }

    //
    // Nothing subscribed.
    //
    fn onTasksCancelledErased(ptr: *anyopaque, _: std.mem.Allocator, source: []const u8, callback: TasksCancelledCallback) anyerror!UnsubscribeFn {
        _ = ptr;
        _ = source;
        _ = callback;
        return noSubscription();
    }

    //
    // Nothing to shut down.
    //
    fn shutdownErased(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator) void {
        _ = ptr;
    }

    //
    // loadAssets only queues and never waits for a task, and no message ever comes here, so a wait would never end.
    //
    fn waitForMessageErased(ptr: *anyopaque, _: std.Io, _: std.mem.Allocator, _: @import("ziggy").timers.Timers, _: ILog) void {
        _ = ptr;
        @panic("loadAssets waited for a message, which a backend that only records tasks never sends");
    }
};

test "loadAssets queues the load as interactive, because the user is waiting on an empty gallery" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var backend: RecordingQueueBackend = .{
        .allocator = allocator,
    };
    defer backend.deinit();
    setQueueBackend(backend.queueBackend());
    defer setQueueBackend(null);
    var uuidGenerator: utils.test_uuid_generator.TestUuidGenerator = .{};
    const queue = try TaskQueue.init(allocator, uuidGenerator.uuidGenerator(), "load-1");
    defer queue.deinit(io, allocator, log);

    try loadAssets(allocator, io, log, queue, "/photos/db", "load-1");

    try std.testing.expectEqual(@as(usize, 1), backend.addedTasks.items.len);
    try std.testing.expectEqual(TaskPriority.Interactive, backend.addedTasks.items[0].priority.?);
}

test "loadAssets queues a load-assets task naming the database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var backend: RecordingQueueBackend = .{
        .allocator = allocator,
    };
    defer backend.deinit();
    setQueueBackend(backend.queueBackend());
    defer setQueueBackend(null);
    var uuidGenerator: utils.test_uuid_generator.TestUuidGenerator = .{};
    const queue = try TaskQueue.init(allocator, uuidGenerator.uuidGenerator(), "load-1");
    defer queue.deinit(io, allocator, log);

    try loadAssets(allocator, io, log, queue, "/photos/db", "load-1");

    try std.testing.expectEqualStrings("load-assets", backend.addedTasks.items[0].type);
    try std.testing.expectEqualStrings("load-1", backend.addedTasks.items[0].taskId.?);
    try std.testing.expectEqualStrings(
        "{\"databasePath\":\"/photos/db\",\"job\":{\"id\":\"load:/photos/db\",\"name\":\"Loading assets\",\"cancelSource\":\"load-1\"}}",
        backend.addedTasks.items[0].dataJson,
    );
}

// The load is tagged with the id of that one load, never with the database path. cancelTasks() takes a source and a cancelled load
// stops paging and reports success with no assets, so a load tagged with the path is killed by every cancel of that path: the load it
// replaced and the load that replaced it both reported 0 assets and the gallery stayed empty (smoke test 26).
test "loadAssets cancels by the id of the one load, which is the source its caller's queue is tagged with" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var backend: RecordingQueueBackend = .{
        .allocator = allocator,
    };
    defer backend.deinit();
    setQueueBackend(backend.queueBackend());
    defer setQueueBackend(null);
    var uuidGenerator: utils.test_uuid_generator.TestUuidGenerator = .{};
    const queue = try TaskQueue.init(allocator, uuidGenerator.uuidGenerator(), "load-1");
    defer queue.deinit(io, allocator, log);

    try loadAssets(allocator, io, log, queue, "/photos/db", "load-1");

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, backend.addedTasks.items[0].dataJson, .{});
    defer parsed.deinit();
    const data = parsed.value;
    try std.testing.expectEqualStrings("load-1", data.object.get("job").?.object.get("cancelSource").?.string);
    try std.testing.expectEqualStrings(queue.source, data.object.get("job").?.object.get("cancelSource").?.string);
}

test "loadAssets cancels a second load of the same database under its own id" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var backend: RecordingQueueBackend = .{
        .allocator = allocator,
    };
    defer backend.deinit();
    setQueueBackend(backend.queueBackend());
    defer setQueueBackend(null);
    var uuidGenerator: utils.test_uuid_generator.TestUuidGenerator = .{};
    const firstQueue = try TaskQueue.init(allocator, uuidGenerator.uuidGenerator(), "load-1");
    defer firstQueue.deinit(io, allocator, log);
    const secondQueue = try TaskQueue.init(allocator, uuidGenerator.uuidGenerator(), "load-2");
    defer secondQueue.deinit(io, allocator, log);

    try loadAssets(allocator, io, log, firstQueue, "/photos/db", "load-1");
    try loadAssets(allocator, io, log, secondQueue, "/photos/db", "load-2");

    try std.testing.expectEqual(@as(usize, 2), backend.addedTasks.items.len);
    var firstParsed = try std.json.parseFromSlice(std.json.Value, allocator, backend.addedTasks.items[0].dataJson, .{});
    defer firstParsed.deinit();
    const firstData = firstParsed.value;
    var secondParsed = try std.json.parseFromSlice(std.json.Value, allocator, backend.addedTasks.items[1].dataJson, .{});
    defer secondParsed.deinit();
    const secondData = secondParsed.value;
    try std.testing.expectEqualStrings("load-1", firstData.object.get("job").?.object.get("cancelSource").?.string);
    try std.testing.expectEqualStrings("load-2", secondData.object.get("job").?.object.get("cancelSource").?.string);
}
