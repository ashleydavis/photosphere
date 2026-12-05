const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const task_queue_zig = @import("ziggy").task_queue;
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const progress_recorder = @import("progress-recorder.zig");
const errors = utils.errors;
const replicateDatabase = node_api.replicate_database.replicateDatabase;
const ReplicateProgressCallback = node_api.replicate_database.ReplicateProgressCallback;

//
// Records the progress strings of replicateDatabase.
//
fn recordProgress(context: ?*anyopaque, _: std.Io, _: ILog, progress: []const u8) void {
    const recorder: *progress_recorder.ProgressRecorder = @ptrCast(@alignCast(context.?));
    recorder.record(progress);
}

test "replicateDatabase runs the replicate-database task and returns its result and progress" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(sourceDir);
    const root = std.fs.path.dirname(sourceDir).?;
    defer temp_dirs.removeTempDir(io, root);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);

    var recorder: progress_recorder.ProgressRecorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const onProgress: ReplicateProgressCallback = .{ .context = &recorder, .function = recordProgress };
    const destPath = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(destPath);
    const result = try replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{
        .sourcePath = sourceDir,
        .destPath = destPath,
        .partial = false,
        .force = false,
    }, &onProgress);
    defer {
        for (result.prunedFiles) |name| {
            allocator.free(name);
        }
        allocator.free(result.prunedFiles);
        for (result.missingFromSource) |name| {
            allocator.free(name);
        }
        allocator.free(result.missingFromSource);
    }

    try std.testing.expectEqual(@as(u64, 1), result.filesImported);
    try std.testing.expectEqual(@as(u64, 3), result.copiedFiles);
    try std.testing.expectEqual(@as(u64, 1), result.copiedRecords);
    try std.testing.expectEqual(@as(usize, 0), result.prunedFiles.len);
    try std.testing.expectEqual(@as(usize, 4), recorder.messages.items.len);
    try std.testing.expectEqualStrings("Copied 1", recorder.messages.items[0]);
    try std.testing.expectEqualStrings("Copied 3 files, 1 records", recorder.messages.items[3]);
}

test "replicateDatabase throws the task error message when replication fails" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const root = try temp_dirs.makeTempDir(allocator, io, "replicate-database-missing");
    defer allocator.free(root);
    defer temp_dirs.removeTempDir(io, root);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);

    const missingPath = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missingPath);
    const missingDestPath = try std.fs.path.join(allocator, &.{ root, "dest" });
    defer allocator.free(missingDestPath);
    try std.testing.expectError(error.Thrown, replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{
        .sourcePath = missingPath,
        .destPath = missingDestPath,
        .partial = false,
        .force = false,
    }, null));
    try std.testing.expectEqualStrings("Failed to load merkle tree", errors.lastErrorMessage());
}

test "replicateDatabase fails when the destination is an unrelated database" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironmentWith(io, allocator);
    defer test_env.deinitWith(log, allocator);
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(sourceDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(sourceDir).?);
    const destDir = try temp_dirs.copyTestDatabase(allocator, io, "50-assets");
    defer allocator.free(destDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(destDir).?);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);

    try std.testing.expectError(error.Thrown, replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{
        .sourcePath = sourceDir,
        .destPath = destDir,
        .partial = false,
        .force = false,
    }, null));
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "You are trying to replicate to a database that has a different ID than the source database.\nSource database ID: "));
}

test "replicateDatabaseDataToJson leaves out the optional keys that are not set" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    var value = try node_api.replicate_database.replicateDatabaseDataToJson(allocator, .{ .sourcePath = "/a", .destPath = "/b", .destEncryptionKey = "key", .partial = true, .force = false });
    defer node_utils.fs.deinitJsonValue(allocator, &value);
    const text = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"sourcePath\":\"/a\",\"destPath\":\"/b\",\"destEncryptionKey\":\"key\",\"partial\":true,\"force\":false}", text);
}

//
// What the recording backend saw: the sources and the cancelled lists.
//
const Recorded = struct {
    // The source of each task added.
    sources: std.ArrayList([]const u8) = .empty,

    // The data of each task added, as JSON text.
    inputs: std.ArrayList([]const u8) = .empty,

    // Each source cancelled.
    cancelled: std.ArrayList([]const u8) = .empty,

    // Allocates the recordings.
    allocator: std.mem.Allocator,

    //
    // Frees every recorded string and the lists holding them.
    //
    fn deinit(self: *Recorded) void {
        for (self.sources.items) |source| {
            self.allocator.free(source);
        }
        self.sources.deinit(self.allocator);
        for (self.inputs.items) |input| {
            self.allocator.free(input);
        }
        self.inputs.deinit(self.allocator);
        for (self.cancelled.items) |source| {
            self.allocator.free(source);
        }
        self.cancelled.deinit(self.allocator);
    }
};

//
// The recordings of the current test.
//
var recorded: Recorded = undefined;

//
// The functions of the backend the recording backend forwards to.
//
var forwardedVTable: task_queue_zig.queue_backend.IQueueBackend.VTable = undefined;

//
// Records a task being added, then adds it to the real backend.
//
fn recordAddTask(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, taskType: []const u8, data: std.json.Value, source: []const u8, taskId: ?[]const u8, priority: ?task_queue_zig.types.TaskPriority) anyerror![]const u8 {
    try recorded.sources.append(recorded.allocator, try recorded.allocator.dupe(u8, source));
    try recorded.inputs.append(recorded.allocator, try std.json.Stringify.valueAlloc(recorded.allocator, data, .{}));
    return forwardedVTable.addTask(ptr, allocator, io, log, taskType, data, source, taskId, priority);
}

//
// Records a source being cancelled, then cancels it in the real backend.
//
fn recordCancelTasks(ptr: *anyopaque, io: std.Io, allocator: std.mem.Allocator, log: ILog, source: []const u8) void {
    recorded.cancelled.append(recorded.allocator, recorded.allocator.dupe(u8, source) catch source) catch {};
    forwardedVTable.cancelTasks(ptr, io, allocator, log, source);
}

//
// Replicates test/dbs/v6 to a new destination through a backend that records what it is asked to do.
// Returns the path of the source database (a directory that has been removed again).
//
fn replicateRecorded(allocator: std.mem.Allocator, io: std.Io, log: ILog) ![]const u8 {
    const sourceDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    const root = std.fs.path.dirname(sourceDir).?;
    defer temp_dirs.removeTempDir(io, root);
    var uuidGenerator = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    defer uuidGenerator.deinit(allocator);

    const realBackend = try task_queue_zig.queue_backend.getQueueBackend();
    forwardedVTable = realBackend.vtable.*;
    var recordingVTable = realBackend.vtable.*;
    recordingVTable.addTask = recordAddTask;
    recordingVTable.cancelTasks = recordCancelTasks;
    recorded = .{ .allocator = allocator };
    task_queue_zig.queue_backend.setQueueBackend(.{ .ptr = realBackend.ptr, .vtable = &recordingVTable });
    defer task_queue_zig.queue_backend.setQueueBackend(realBackend);

    const destPath = try std.fs.path.join(allocator, &.{ root, "backup", "my-database" });
    defer allocator.free(destPath);
    const result = try replicateDatabase(allocator, io, log, test_timers.timers(), uuidGenerator.uuidGenerator(), .{
        .sourcePath = sourceDir,
        .destPath = destPath,
        .partial = false,
        .force = false,
    }, null);
    for (result.prunedFiles) |name| {
        allocator.free(name);
    }
    allocator.free(result.prunedFiles);
    for (result.missingFromSource) |name| {
        allocator.free(name);
    }
    allocator.free(result.missingFromSource);
    return sourceDir;
}

test "queues the replication under the source database's path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const sourceDir = try replicateRecorded(allocator, io, log);
    defer allocator.free(sourceDir);
    defer recorded.deinit();
    try std.testing.expectEqual(@as(usize, 1), recorded.sources.items.len);
    try std.testing.expectEqualStrings(sourceDir, recorded.sources.items[0]);
}

test "does not tag the queue with a generated id" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const sourceDir = try replicateRecorded(allocator, io, log);
    defer allocator.free(sourceDir);
    defer recorded.deinit();

    // A throwaway tag would carry one of the generator's ids. The path must be used verbatim.
    for (recorded.sources.items) |source| {
        try std.testing.expectEqualStrings(sourceDir, source);
    }
}

test "cancels that same source when it shuts the queue down" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const sourceDir = try replicateRecorded(allocator, io, log);
    defer allocator.free(sourceDir);
    defer recorded.deinit();

    // This is what made a second replication vanish before the pool was fixed, so it is recorded
    // here rather than left implicit.
    try std.testing.expectEqual(@as(usize, 1), recorded.cancelled.items.len);
    try std.testing.expectEqualStrings(recorded.sources.items[0], recorded.cancelled.items[0]);
}

test "tags the task with a job named after the destination that cancels by the source" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const test_env = try test_environment.setupEnvironmentWith(std.testing.io, allocator);
    defer test_env.deinitWith(log, allocator);
    const io = std.testing.io;
    const sourceDir = try replicateRecorded(allocator, io, log);
    defer allocator.free(sourceDir);
    defer recorded.deinit();
    const destPath = try std.fs.path.join(allocator, &.{ std.fs.path.dirname(sourceDir).?, "backup", "my-database" });
    defer allocator.free(destPath);

    const inputs = try std.json.parseFromSlice(std.json.Value, allocator, recorded.inputs.items[0], .{});
    defer inputs.deinit();
    const jobId = try std.mem.concat(allocator, u8, &.{ "replicate:", destPath });
    defer allocator.free(jobId);
    const expectedJob = try utils.json.stringify(allocator, .{
        .id = jobId,
        .name = "Replicating to my-database",
        .cancelSource = sourceDir,
    });
    defer allocator.free(expectedJob);
    const actualJob = try std.json.Stringify.valueAlloc(allocator, inputs.value.object.get("job").?, .{});
    defer allocator.free(actualJob);
    try std.testing.expectEqualStrings(expectedJob, actualJob);
}
