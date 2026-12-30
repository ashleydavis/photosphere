const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const helpers = @import("test-helpers.zig");
const ziggy = @import("ziggy");
const task_queue = ziggy.task_queue;
const media_tools = @import("media-tools-zig");
const WorkerPool = ziggy.worker_pool.WorkerPool;
const types = task_queue.types;
const Timers = ziggy.timers.Timers;
const TimerList = ziggy.timers.TimerList;

//
// The results collected by the completion callback of a test.
//
pub const Collector = struct {
    // The allocator the text of each result is copied into (the arena of the test, which outlives the
    // collector). The text is copied because it belongs to the result, which the pool frees as soon as
    // the callbacks have run, and it is not kept in a fixed buffer because its length is not known here: a
    // handler's error message can be any length, and a fixed buffer overflowed and took the whole test
    // binary down.
    allocator: std.mem.Allocator,

    // Number of completed tasks.
    completed: usize = 0,

    // Number of failed tasks.
    failed: usize = 0,

    // The error message of the last failed task.
    lastErrorMessage: []const u8 = &.{},

    // The error name of the last failed task.
    lastErrorName: []const u8 = &.{},

    // The string output of the last successful task.
    lastOutput: []const u8 = &.{},

    // Number of messages received by the typed message callback.
    typedMessages: usize = 0,

    // Number of messages received by the any-message callback.
    anyMessages: usize = 0,

    // Number of tasks added (onTaskAdded).
    added: usize = 0,

    // Number of cancellations (onTasksCancelled).
    cancellations: usize = 0,

    //
    // Creates a collector that copies the text of each result into the allocator.
    //
    pub fn init(allocator: std.mem.Allocator) Collector {
        return .{
            .allocator = allocator,
        };
    }

    //
    // Frees the text the completion callback copied.
    //
    pub fn deinit(self: *Collector) void {
        if (self.lastErrorMessage.len > 0) {
            self.allocator.free(self.lastErrorMessage);
        }
        if (self.lastErrorName.len > 0) {
            self.allocator.free(self.lastErrorName);
        }
        if (self.lastOutput.len > 0) {
            self.allocator.free(self.lastOutput);
        }
    }

    //
    // The completion callback.
    //
    pub fn onComplete(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, _: ILog, result: types.ITaskResult) anyerror!void {
        _ = io;
        _ = allocator;
        _ = timers;
        const self: *Collector = @ptrCast(@alignCast(context.?));
        self.completed += 1;
        if (result.status == .Failed) {
            self.failed += 1;
            const message = result.errorMessage orelse "";
            if (self.lastErrorMessage.len > 0) {
                self.allocator.free(self.lastErrorMessage);
            }
            self.lastErrorMessage = try self.allocator.dupe(u8, message);
            const name = result.@"error".?.name;
            if (self.lastErrorName.len > 0) {
                self.allocator.free(self.lastErrorName);
            }
            self.lastErrorName = try self.allocator.dupe(u8, name);
        }
        else {
            if (result.outputs) |outputs| {
                if (outputs == .string) {
                    if (self.lastOutput.len > 0) {
                        self.allocator.free(self.lastOutput);
                    }
                    self.lastOutput = try self.allocator.dupe(u8, outputs.string);
                }
            }
        }
    }

    //
    // The typed message callback.
    //
    fn onTypedMessage(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, _: ILog, data: types.ITaskEventData) anyerror!void {
        _ = io;
        _ = allocator;
        _ = timers;
        const self: *Collector = @ptrCast(@alignCast(context.?));
        self.typedMessages += 1;
        _ = data;
    }

    //
    // The any-message callback.
    //
    fn onAnyMessage(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, _: ILog, data: types.ITaskEventData) anyerror!void {
        _ = io;
        _ = allocator;
        _ = timers;
        const self: *Collector = @ptrCast(@alignCast(context.?));
        self.anyMessages += 1;
        _ = data;
    }

    //
    // The onTaskAdded callback.
    //
    fn onAdded(context: ?*anyopaque, allocator: std.mem.Allocator, _: ILog, taskId: []const u8) void {
        _ = allocator;
        const self: *Collector = @ptrCast(@alignCast(context.?));
        _ = taskId;
        self.added += 1;
    }

    //
    // The onTasksCancelled callback.
    //
    fn onCancelled(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator) void {
        _ = io;
        _ = allocator;
        const self: *Collector = @ptrCast(@alignCast(context.?));
        self.cancellations += 1;
    }

    //
    // Reads the pool's messages on this thread, its main thread, until the number of completed tasks reaches the count. A task that
    // never ends fails at the pool's timeout, so the wait always ends. The allocator is the one the pool was made with.
    //
    pub fn waitForCompleted(self: *Collector, log: ILog, pool: *WorkerPool, allocator: std.mem.Allocator, timers: Timers, count: usize) !void {
        while (self.completed < count) {
            pool.waitForMessage(std.testing.io, allocator, timers, log);
        }
    }
};

//
// Reads the pool's messages without waiting for one, for the number of milliseconds, for a test that waits on something other than
// a task's end. The allocator is the one the pool was made with.
//
fn readMessagesFor(pool: *WorkerPool, log: ILog, allocator: std.mem.Allocator, timers: Timers, milliseconds: usize) void {
    var waited: usize = 0;
    while (waited < milliseconds) {
        pool.drainMessages(std.testing.io, allocator, timers, log);
        std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
        waited += 5;
    }
    pool.drainMessages(std.testing.io, allocator, timers, log);
}

//
// Makes the WorkerPool of a test: the given number of workers, the given task timeout in milliseconds, the task types of these tests
// and the session id given, allocated with the allocator, which every call on the pool must be given. The workers report a failed
// task's error as the CLI's pool does.
//
pub fn createPool(allocator: std.mem.Allocator, workers: u32, timeoutMs: u64, sessionId: []const u8, tasks: []const ziggy.task_runner.TaskHandlerEntry) !*WorkerPool {
    return try WorkerPool.create(allocator, .{
        .max_workers = workers,
        .tasks = tasks,
        .worker_options = .{
            .workerId = 0,
            .sessionId = sessionId,
            .maxConcurrentChildTasks = 10,
        },
        .task_timeout_ms = timeoutMs,
    });
}

//
// Adds a task to the pool, with the allocator the pool was made with, and frees the id the pool returns.
//
fn addTask(pool: *WorkerPool, log: ILog, allocator: std.mem.Allocator, @"type": []const u8, data: std.json.Value, source: []const u8, taskId: ?[]const u8) !void {
    const id = try pool.queueBackend().addTask(allocator, std.testing.io, log, @"type", data, source, taskId, null);
    allocator.free(id);
}

//
// Returns the text of the task data.
//
fn echoHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = io;
    _ = context;
    const echoText = try std.fmt.allocPrint(allocator, "echo {s}", .{data.string});
    defer allocator.free(echoText);
    const value: std.json.Value = .{ .string = echoText };
    return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
}

//
// Always fails.
//
fn failingHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = allocator;
    _ = io;
    _ = data;
    _ = context;
    return utils.errors.throwError("boom {d}", .{42});
}

//
// Sends two messages, one of type "progress".
//
fn messagingHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = data;
    var progress: std.json.ObjectMap = .empty;
    defer progress.deinit(allocator);
    try progress.put(allocator, "type", .{ .string = "progress" });
    try services.sendEvent(io, allocator, std.json.Value{ .object = progress });
    var other: std.json.ObjectMap = .empty;
    defer other.deinit(allocator);
    try other.put(allocator, "type", .{ .string = "other" });
    try services.sendEvent(io, allocator, std.json.Value{ .object = other });
    return null;
}

//
// The queues the blocking tasks tell the test thread they started and ended through, and the test thread releases them through.
//
var blocking_queues: helpers.BlockingTaskQueues = .init();

//
// Blocks until released (or cancelled), telling the test thread when it starts and ends.
//
fn blockingHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = data;
    blocking_queues.events.post(io, 0, comptime ziggy.json.stringifyComptime(.{ .type = "started" })) catch @panic("out of memory telling the test a task started");
    defer blocking_queues.events.post(io, 0, comptime ziggy.json.stringifyComptime(.{ .type = "ended" })) catch @panic("out of memory telling the test a task ended");
    while (!services.isCancelled()) {
        services.handleMessages(io, allocator, null);
        if (blocking_queues.release.take(io, allocator, .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } })) |message| {
            allocator.free(message.text);
        }
        if (blocking_queues.release.isClosed(io)) {
            return null;
        }
    }
    return null;
}

//
// Runs `magick -version` through the tools built into the program, made on the task's thread, and returns what it printed.
//
fn magickVersionHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    _ = context;
    _ = data;
    var tools = media_tools.ThreadTools.init();
    const result = try node_utils.in_process_tools.runTool(allocator, io, services.log, tools.runner(), "magick", &.{"-version"});
    defer if (result.stdout.len > 0) allocator.free(result.stdout);
    const value: std.json.Value = .{ .string = result.stdout };
    return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
}

//
// The task types the workers of the tests run.
//
pub const test_tasks = [_]ziggy.task_runner.TaskHandlerEntry{
    .{ .name = "echo", .handler = echoHandler },
    .{ .name = "fail", .handler = failingHandler },
    .{ .name = "message", .handler = messagingHandler },
    .{ .name = "block", .handler = blockingHandler },
    .{ .name = "magick-version", .handler = magickVersionHandler },
};

test "runs a task on a worker and reports its outputs" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 2, 10000, "session", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    const backend = pool.queueBackend();
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try backend.onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    const taskId = try backend.addTask(allocator, std.testing.io, log, "echo", .{ .string = "hi" }, "source", "task-1", null);
    defer allocator.free(taskId);
    try std.testing.expectEqualStrings("task-1", taskId);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 1);
    try std.testing.expectEqual(@as(usize, 0), collector.failed);
    try std.testing.expectEqualStrings("echo hi", collector.lastOutput);
}

test "generates a task ID when none is given" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    const taskId = try pool.queueBackend().addTask(allocator, std.testing.io, log, "echo", .{ .string = "x" }, "source", null, null);
    defer allocator.free(taskId);
    try std.testing.expectEqual(@as(usize, 36), taskId.len);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 1);
}

test "reports a failed task with the error name and message" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    try addTask(pool, log, allocator, "fail", .null, "source", null);
    try addTask(pool, log, allocator, "no-such-type", .null, "source", null);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 2);
    try std.testing.expectEqual(@as(usize, 2), collector.failed);
    try std.testing.expectEqualStrings("Error", collector.lastErrorName);
    // A Ziggy worker fails a task of a type it was not given as UnknownTaskType.
    try std.testing.expectEqualStrings("UnknownTaskType", collector.lastErrorMessage);
}

//
// Goal: the verbose log of a failed task gives the error's name and message.
// Method: run a task that fails, with verbose logging on and the console captured, and look for the line in what was written to
// stdout.
//
test "a failed task's error is logged when verbose logging is on" {
    const allocator = std.testing.allocator;
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = true,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    var stderr_capture = std.Io.Writer.Allocating.init(allocator);
    defer stderr_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stderr_capture.writer);
    defer utils.console.setCapture(null, null);

    const pool_allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(pool_allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, pool_allocator, timer_list.interface(), memory.log);
    // The CLI's pool writes the line from the completion callback initContext registers.
    _ = try pool.queueBackend().onTaskComplete(pool_allocator, .{ .context = null, .function = cli.init_cmd.writeFailedTaskLine });
    var collector = Collector.init(allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(pool_allocator, .{ .context = &collector, .function = Collector.onComplete });
    try addTask(pool, memory.log, pool_allocator, "fail", .null, "source", null);
    try collector.waitForCompleted(memory.log, pool, pool_allocator, timer_list.interface(), 1);
    try std.testing.expectEqual(@as(usize, 1), collector.failed);
    const expected = " failed: Error: boom 42\n";
    try std.testing.expect(std.mem.indexOf(u8, stdout_capture.written(), expected) != null);
}

test "forwards task messages to the message callbacks" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    _ = try pool.queueBackend().onTaskEvent(allocator, "progress", .{ .context = &collector, .function = Collector.onTypedMessage });
    const unsubscribe = try pool.queueBackend().onAnyTaskEvent(allocator, .{ .context = &collector, .function = Collector.onAnyMessage });
    try addTask(pool, log, allocator, "message", .null, "source", null);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 1);
    try std.testing.expectEqual(@as(usize, 1), collector.typedMessages);
    try std.testing.expectEqual(@as(usize, 2), collector.anyMessages);

    unsubscribe.call(allocator);
    try addTask(pool, log, allocator, "message", .null, "source", null);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 2);
    try std.testing.expectEqual(@as(usize, 2), collector.typedMessages);
    try std.testing.expectEqual(@as(usize, 2), collector.anyMessages);
}

test "creates workers lazily up to maxWorkers" {
    const log = utils.mute_log.MuteLog.init();
    blocking_queues.reset();
    var blocking: helpers.BlockingTaskCount = .{};
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 2, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    var index: usize = 0;
    while (index < 4) {
        try addTask(pool, log, allocator, "block", .null, "source", null);
        index += 1;
    }
    var waited: usize = 0;
    while (blocking.running < 2 and waited < 2000) {
        pool.drainMessages(std.testing.io, allocator, timer_list.interface(), log);
        std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
        blocking.readEvents(&blocking_queues, allocator);
        waited += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), pool.workers.items.len);
    blocking_queues.release.close(std.testing.io);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 4);
    blocking.readEvents(&blocking_queues, allocator);
    try std.testing.expectEqual(@as(usize, 2), blocking.maxRunning);
    try std.testing.expectEqual(@as(usize, 0), collector.failed);
}

test "cancelTasks drops pending tasks and signals running tasks" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    blocking_queues.reset();
    var blocking: helpers.BlockingTaskCount = .{};
    const pool_allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(pool_allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, pool_allocator, timer_list.interface(), log);
    var collector = Collector.init(allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(pool_allocator, .{ .context = &collector, .function = Collector.onComplete });
    _ = try pool.queueBackend().onTaskAdded(pool_allocator, "db", .{ .context = &collector, .function = Collector.onAdded });
    _ = try pool.queueBackend().onTasksCancelled(pool_allocator, "db", .{ .context = &collector, .function = Collector.onCancelled });
    try addTask(pool, log, pool_allocator, "block", .null, "db", null);
    try addTask(pool, log, pool_allocator, "block", .null, "db", null);
    try addTask(pool, log, pool_allocator, "echo", .{ .string = "other" }, "other-source", null);
    try std.testing.expectEqual(@as(usize, 2), collector.added);
    var waited: usize = 0;
    while (blocking.running < 1 and waited < 2000) {
        pool.drainMessages(std.testing.io, pool_allocator, timer_list.interface(), log);
        std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
        blocking.readEvents(&blocking_queues, pool_allocator);
        waited += 1;
    }
    pool.queueBackend().cancelTasks(std.testing.io, pool_allocator, log, "db");
    try std.testing.expectEqual(@as(usize, 1), collector.cancellations);
    try collector.waitForCompleted(log, pool, pool_allocator, timer_list.interface(), 2);
    readMessagesFor(pool, log, pool_allocator, timer_list.interface(), 50);
    try std.testing.expectEqual(@as(usize, 2), collector.completed);
    try std.testing.expectEqualStrings("echo other", collector.lastOutput);
}

test "shutdown terminates the workers" {
    const log = utils.mute_log.MuteLog.init();
    // The CLI stops its workers as the process ends, which frees nothing, so the pool is made with the arena.
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 2, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    try addTask(pool, log, allocator, "echo", .{ .string = "x" }, "source", null);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 1);
    pool.stopWorkers(std.testing.io, allocator);
    try std.testing.expectEqual(@as(usize, 0), pool.workers.items.len);
}

test "a task on a worker runs the tools built into the program, made on its own thread" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var timer_list = TimerList.init();
    const pool = try createPool(allocator, 1, 10000, "", &test_tasks);
    defer pool.destroy(std.testing.io, allocator, timer_list.interface(), log);
    var collector = Collector.init(std.testing.allocator);
    defer collector.deinit();
    _ = try pool.queueBackend().onTaskComplete(allocator, .{ .context = &collector, .function = Collector.onComplete });
    try addTask(pool, log, allocator, "magick-version", .null, "source", null);
    try collector.waitForCompleted(log, pool, allocator, timer_list.interface(), 1);
    try std.testing.expectEqualStrings("", collector.lastErrorMessage);
    try std.testing.expectEqual(@as(usize, 0), collector.failed);

    // What the task printed is the version of the ImageMagick built into the program, read here from the library itself.
    const builtInRun = try media_tools.ImageMagick.runMagick(std.testing.io, log, std.testing.allocator, &.{"-version"});
    defer std.testing.allocator.free(builtInRun.output);
    const builtInVersion = builtInRun.output;
    try std.testing.expect(std.mem.indexOf(u8, builtInVersion, "Version: ImageMagick ") != null);
    try std.testing.expectEqualStrings(builtInVersion, collector.lastOutput);
}
