const std = @import("std");
const ziggy = @import("ziggy");
const utils = @import("utils-zig");
const ILog = utils.log.ILog;
const recording_task_context = @import("recording-task-context.zig");
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// The task a handler test runs with, for a test that needs only what the task hands out: it wraps the recorder, and the ids the
// handler makes come from the test's own generator.
//
pub const TestTaskContext = struct {
    // The task the handler is run as, and the queue its events go to.
    recording: RecordingTaskContext,

    //
    // Fills in the task. It must not move afterwards, because the worker, the task and the generator point into it.
    //
    pub fn init(self: *TestTaskContext, allocator: std.mem.Allocator, uuidGenerator: utils.uuid_generator.IUuidGenerator) !void {
        try self.recording.init(allocator, null, null);
        self.recording.useUuidGenerator(uuidGenerator);
    }

    //
    // Frees what the recorder holds.
    //
    pub fn deinit(self: *TestTaskContext) void {
        self.recording.deinit();
    }

    //
    // Gets the services the handler under test is run with.
    //
    pub fn services(self: *TestTaskContext, log: ILog) ziggy.task_runner.TaskServices {
        return self.recording.services(log);
    }

    //
    // Gets the context the handler under test is run with.
    //
    pub fn context(self: *TestTaskContext) ziggy.task_runner.TaskContext {
        return self.recording.context();
    }

    //
    // Cancels the task, as the main thread does: the handler's next look for a cancel finds it.
    //
    pub fn cancel(self: *TestTaskContext) void {
        self.recording.cancel();
    }
};
