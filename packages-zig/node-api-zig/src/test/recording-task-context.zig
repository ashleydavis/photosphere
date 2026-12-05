const std = @import("std");
const ziggy = @import("ziggy");
const node_utils = @import("node-utils-zig");
const task_queue_zig = ziggy.task_queue;
const utils = @import("utils-zig");
const ILog = utils.log.ILog;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const MessageQueue = ziggy.message_queue.MessageQueue;
const WorkerRuntime = ziggy.worker.WorkerRuntime;
const RunningTask = ziggy.task_runner.RunningTask;
const TaskServices = ziggy.task_runner.TaskServices;
const TaskContext = ziggy.task_runner.TaskContext;

//
// The task a handler test runs with: a task of its own on a worker of its own, so a handler that sends events, asks
// whether it is cancelled or keeps its failure text reaches a real task and not a stand-in for one.
//
// The task's worker is the recorder itself: it reads the cancel a test posts into it, its events go to a queue the test
// reads, and it never runs a task of its own. The recorder must not move while it is used, because the worker's port, the
// task and the generator all point into it.
//
pub const RecordingTaskContext = struct {
    // Owns the recorded messages. Must outlive the recorder.
    allocator: std.mem.Allocator,

    // Deterministic uuids, which the handler makes the ids it writes with.
    uuidGenerator: TestUuidGenerator,

    // Deterministic time, used when clockOverride is null.
    testClock: TestTimestampProvider,

    // The clock the task hands out instead of testClock, or null to use testClock.
    clockOverride: ?ITimestampProvider,

    // Every event the handler sent so far, in order, read out of its messages.
    messages: std.ArrayList(std.json.Value),

    // The parsed message each recorded event points into, freed by deinit (the events themselves are not
    // freed separately, because they are part of these).
    parsedMessages: std.ArrayList(std.json.Parsed(std.json.Value)),

    // How many times isCancelled may be called before it starts to answer true. Only 0 (cancelled from the start) and
    // null (never cancelled) are supported, which is what the tests use.
    cancelAfterCalls: ?u64,

    // The messages the handler posts to the main thread: its events, its child tasks and its native app requests.
    outgoing: MessageQueue,

    // The messages the main thread posts to the handler's worker, where a test's cancel comes.
    incoming: MessageQueue,

    // The worker the task runs on: the recorder, reached through the fields below.
    worker: WorkerRuntime,

    // The task the handler is run as.
    task: RunningTask,

    // The source of the task, which a cancel must name to cancel it.
    const task_source = "test-source";

    //
    // Fills in the recorder. It must not move afterwards, because the worker, the task, the port and the generator point
    // into it.
    //
    pub fn init(self: *RecordingTaskContext, allocator: std.mem.Allocator, cancelAfterCalls: ?u64, clockOverride: ?ITimestampProvider) !void {
        if (cancelAfterCalls) |calls| {
            if (calls != 0) {
                @panic("a test asked to cancel a task after some of its checks, which the recorder does not support");
            }
        }
        self.* = .{
            .allocator = allocator,
            .uuidGenerator = try TestUuidGenerator.init(allocator),
            .testClock = .{},
            .clockOverride = clockOverride,
            .messages = .empty,
            .parsedMessages = .empty,
            .cancelAfterCalls = cancelAfterCalls,
            .outgoing = MessageQueue.init(),
            .incoming = MessageQueue.init(),
            .worker = undefined,
            .task = undefined,
        };
        self.worker = .{
            .options = .{
                .workerId = 0,
                .maxConcurrentChildTasks = 10,
            },
            .queue = &self.incoming,
            .port = .{
                .main_queue = &self.outgoing,
                .worker_id = 0,
            },
            .tasks = &.{},
            .kept = .empty,
            .current = null,
            .shutdown_requested = false,
            .next_request_id = 1,
            .native_responses = .empty,
            .backend = undefined,
            .uuid_generator = self.uuidGenerator.uuidGenerator(),
            .timestamp_provider = clockOverride orelse self.testClock.timestampProvider(),
            .session_id = "session-1",
            .log = utils.mute_log.MuteLog.init(),
        };
        self.worker.backend = task_queue_zig.worker_queue_backend.WorkerQueueBackend.init(.{
            .context = null,
            .function = unexpectedBackendPost,
        }, .{
            .context = null,
            .function = unexpectedBackendWait,
        }, self.uuidGenerator.uuidGenerator());
        self.task = .{
            .worker = &self.worker,
            .task_id = "task-1",
            .task_source = task_source,
            .cancelled = false,
            .children = .empty,
            .inflight_children = 0,
            .next_child = 0,
            .failure = null,
        };
        self.worker.current = &self.task;
        if (cancelAfterCalls != null) {
            self.cancel();
        }
    }

    //
    // Frees the recorder: every message it read, its worker's lists and its uuid generator's paths.
    //
    pub fn deinit(self: *RecordingTaskContext) void {
        for (self.parsedMessages.items) |*message| {
            message.deinit();
        }
        self.parsedMessages.deinit(self.allocator);
        self.messages.deinit(self.allocator);
        self.outgoing.deinit();
        self.incoming.deinit();
        for (self.worker.kept.items) |message| {
            self.allocator.free(message.text);
        }
        self.worker.kept.deinit(self.allocator);
        self.worker.native_responses.deinit(self.allocator);
        self.uuidGenerator.deinit(self.allocator);
    }

    //
    // Makes the task hand out ids from the generator given, in place of one of its own, for a test that compares what
    // the handler made with ids from the test's generator.
    //
    pub fn useUuidGenerator(self: *RecordingTaskContext, generator: utils.uuid_generator.IUuidGenerator) void {
        self.worker.uuid_generator = generator;
    }

    //
    // Makes the task read the time from the provider given, in place of its test clock, for a test that watches when the
    // handler reads it.
    //
    pub fn useTimestampProvider(self: *RecordingTaskContext, provider: ITimestampProvider) void {
        self.worker.timestamp_provider = provider;
    }

    //
    // Sets how many child tasks the task may have in flight at once, as the worker's options set it.
    //
    pub fn useMaxConcurrentChildTasks(self: *RecordingTaskContext, count: u32) void {
        self.worker.options.maxConcurrentChildTasks = count;
    }

    //
    // Makes the task read its messages from the queue given, in place of its own, for a test that runs the handler on a thread and
    // cancels it from another: the test posts to the queue and the handler's thread reads it, as a worker's queue is read.
    //
    pub fn useCancelQueue(self: *RecordingTaskContext, queue: *MessageQueue) void {
        self.worker.queue = queue;
    }

    //
    // Gets the services the handler under test is run with: this task, and the log the test gives.
    //
    pub fn services(self: *RecordingTaskContext, log: ILog) TaskServices {
        return .{
            .task = &self.task,
            .log = log,
        };
    }

    //
    // Gets the context the handler under test is run with.
    //
    pub fn context(self: *RecordingTaskContext) TaskContext {
        return .{
            .task_id = "task-1",
            .task_type = "",
            .source = task_source,
            .max_concurrent_child_tasks = self.worker.options.maxConcurrentChildTasks,
            .data_dir = "",
            .config_path = "",
            .state_path = "",
        };
    }

    //
    // Cancels the task, as the main thread does: the handler's next look for a cancel finds it.
    //
    pub fn cancel(self: *RecordingTaskContext) void {
        const text = std.fmt.allocPrint(self.allocator, "{{\"type\":\"cancel-tasks\",\"source\":\"{s}\"}}", .{task_source}) catch @panic("could not make a cancel message");
        defer self.allocator.free(text);
        self.incoming.post(std.testing.io, 0, text) catch @panic("could not post a cancel message");
    }

    //
    // Reads every message the handler posted so far out of its queue, keeping the events among them. The text of each
    // message is kept for as long as the recorded value points into it.
    //
    pub fn drain(self: *RecordingTaskContext) void {
        while (self.outgoing.tryTake(std.testing.io, self.allocator)) |message| {
            defer self.allocator.free(message.text);
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, message.text, .{}) catch @panic("a message a task sent was not valid JSON");
            if (parsed.value != .object) {
                @panic("a message a task sent was not an object");
            }
            // The event points into the parsed message, which is kept until deinit.
            const event = parsed.value.object.get("message") orelse {
                // A child task or a native app request, which no test reads here.
                parsed.deinit();
                continue;
            };
            self.parsedMessages.append(self.allocator, parsed) catch @panic("could not keep a task message");
            self.messages.append(self.allocator, event) catch @panic("could not record a task message");
        }
    }

    //
    // Every event the handler sent so far, in order, read out of its messages.
    //
    pub fn events(self: *RecordingTaskContext) []const std.json.Value {
        self.drain();
        return self.messages.items;
    }

    //
    // Forgets the events recorded so far, for a test that runs the handler again and reads only what the second run sent.
    //
    pub fn clearEvents(self: *RecordingTaskContext) void {
        self.drain();
        self.messages.clearRetainingCapacity();
    }

    //
    // The messages whose type is the given one, in the order they were sent.
    //
    pub fn messagesOfType(self: *RecordingTaskContext, messageType: []const u8) ![]const std.json.Value {
        self.drain();
        var matching: std.ArrayList(std.json.Value) = .empty;
        for (self.messages.items) |message| {
            if (task_queue_zig.types.eventTypeOf(message)) |foundType| {
                if (std.mem.eql(u8, foundType, messageType)) {
                    try matching.append(self.allocator, message);
                }
            }
        }
        return matching.toOwnedSlice(self.allocator);
    }

    //
    // A task of a test never queues its children through the worker's backend, so a post through it is a test asking for
    // something the recorder does not do.
    //
    fn unexpectedBackendPost(_: ?*anyopaque, _: std.Io, _: []const u8) anyerror!void {
        @panic("a handler test posted through the worker's queue backend, which the recorder does not support");
    }

    //
    // A task of a test never waits on the worker's backend, for the same reason.
    //
    fn unexpectedBackendWait(_: ?*anyopaque, _: std.Io, _: std.mem.Allocator, _: ziggy.timers.Timers) void {
        @panic("a handler test waited on the worker's queue backend, which the recorder does not support");
    }
};
