//
// Tests for the write locks of CloudStorage.
//

const std = @import("std");
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");

const CloudStorage = storage_zig.cloud_storage.CloudStorage;
const s3_client = storage_zig.s3_client;
const S3Command = s3_client.S3Command;
const S3CommandOutput = s3_client.S3CommandOutput;
const Date = utils.timestamp_provider.Date;

//
// The error S3 returns from a conditional write when the lock object already exists.
//
fn preconditionFailed() anyerror {
    return s3_client.throwServiceException("PreconditionFailed", "At least one of the pre-conditions you specified did not hold", 412);
}

//
// The error S3 returns from a read when the object is not there.
//
fn noSuchKey() anyerror {
    return s3_client.throwServiceException("NoSuchKey", "The specified key does not exist.", 404);
}

//
// A lock object body as S3 hands it back, naming its owner and when it was taken.
//
fn lockBody(sender: *Sender, owner: []const u8, timestamp: i64) !S3CommandOutput {
    const acquiredAt = try (Date{ .epochMilliseconds = timestamp }).toISOString(sender.allocator);
    defer sender.allocator.free(acquiredAt);
    const body = try utils.json.stringify(sender.allocator, .{
        .owner = owner,
        .acquiredAt = acquiredAt,
        .timestamp = timestamp,
    });
    try sender.owned.append(sender.allocator, body);
    return .{ .GetObject = .{
        .Body = body,
        .ContentRange = null,
    } };
}

//
// The name of a command.
//
fn commandName(command: S3Command) []const u8 {
    return @tagName(command);
}

//
// Answers a command for a test.
//
const Handler = *const fn (sender: *Sender, name: []const u8) anyerror!S3CommandOutput;

//
// Replaces the storage's S3 client with one that answers from a handler and records the commands it was sent,
// so a test can drive acquireWriteLock through an exact server response.
//
const Sender = struct {
    // Allocates the recorded command names and the answers.
    allocator: std.mem.Allocator,

    // The names of the commands sent, in order.
    sent: std.ArrayList([]const u8),

    // The lock bodies the answers allocated, freed with the sender.
    owned: std.ArrayList([]const u8),

    // Answers each command.
    handler: Handler,

    // The number of PutObjectCommands answered so far (used by one test's handler).
    puts: u32,

    //
    // Frees the recorded commands and the answers.
    //
    fn deinit(sender: *Sender) void {
        for (sender.owned.items) |text| {
            sender.allocator.free(text);
        }
        sender.owned.deinit(sender.allocator);
        sender.sent.deinit(sender.allocator);
    }

    //
    // Records the command and answers it with the handler.
    //
    fn send(context: *anyopaque, command: S3Command) anyerror!S3CommandOutput {
        const sender: *Sender = @ptrCast(@alignCast(context));
        const name = commandName(command);
        try sender.sent.append(sender.allocator, name);
        return sender.handler(sender, name);
    }

    //
    // True when a command with the name was sent.
    //
    fn wasSent(sender: *const Sender, name: []const u8) bool {
        for (sender.sent.items) |sentName| {
            if (std.mem.eql(u8, sentName, name)) {
                return true;
            }
        }
        return false;
    }
};

//
// A CloudStorage whose S3 client answers from the handler.
//
fn createStorage(allocator: std.mem.Allocator, sender: *Sender, handler: Handler) CloudStorage {
    sender.* = .{
        .allocator = allocator,
        .sent = .empty,
        .owned = .empty,
        .handler = handler,
        .puts = 0,
    };
    var storage = CloudStorage.init("s3:", null);
    storage.s3.send = .{ .context = sender, .function = Sender.send };
    return storage;
}

const RecordingLog = struct {
    // The verbose messages written.
    messages: std.Io.Writer.Allocating,

    // Whether verbose logging is on.
    verbose_enabled: bool,

    //
    // Gets the ILog interface for this log.
    //
    fn ilog(self: *RecordingLog) utils.log.ILog {
        return .{ .ptr = self, .vtable = &vtable };
    }

    //
    // Keeps a verbose message.
    //
    fn verbose(ptr: *anyopaque, message: []const u8) void {
        const self: *RecordingLog = @ptrCast(@alignCast(ptr));
        self.messages.writer.writeAll(message) catch {};
        self.messages.writer.writeByte('\n') catch {};
    }

    //
    // Ignores a message.
    //
    fn ignoreMessage(ptr: *anyopaque, message: []const u8) void {
        _ = ptr;
        _ = message;
    }

    //
    // Ignores an exception.
    //
    fn ignoreException(ptr: *anyopaque, message: []const u8, err: anyerror) void {
        _ = ptr;
        _ = message;
        _ = @errorName(err);
    }

    //
    // Ignores tool output.
    //
    fn ignoreTool(ptr: *anyopaque, toolName: []const u8, data: utils.log.IToolOutput) void {
        _ = ptr;
        _ = toolName;
        _ = data;
    }

    //
    // Returns whether verbose logging is enabled.
    //
    fn verboseEnabled(ptr: *anyopaque) bool {
        const self: *RecordingLog = @ptrCast(@alignCast(ptr));
        return self.verbose_enabled;
    }

    //
    // Returns no log details.
    //
    fn getLogDetails(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!utils.log.ILogDetails {
        _ = ptr;
        _ = allocator;
        _ = io;
        return utils.log.noLogDetails;
    }

    //
    // This log writes no file.
    //
    fn logFilePath(ptr: *anyopaque) ?[]const u8 {
        _ = ptr;
        return null;
    }

    //
    // The vtable that forwards to this log.
    //
    const vtable: utils.log.ILog.VTable = .{
        .info = ignoreMessage,
        .verbose = verbose,
        .err = ignoreMessage,
        .exception = ignoreException,
        .warn = ignoreMessage,
        .debug = ignoreMessage,
        .tool = ignoreTool,
        .event = ignoreMessage,
        .verboseEnabled = verboseEnabled,
        .getLogDetails = getLogDetails,
        .logFilePath = logFilePath,
    };
};

//
// The lock the tests acquire.
//
const lockPath = "test-bucket/db/.db/write.lock";

//
// The current time in milliseconds.
//
fn now() i64 {
    return std.Io.Clock.real.now(std.testing.io).toMilliseconds();
}

//
// Handler: another owner holds a live lock.
//
fn liveLockHandler(sender: *Sender, name: []const u8) anyerror!S3CommandOutput {
    if (std.mem.eql(u8, name, "PutObjectCommand")) {
        return preconditionFailed();
    }
    return lockBody(sender, "owner-a", now());
}

test "refuses the lock while another owner holds a live one" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, liveLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try std.testing.expectEqual(false, try storage.acquireWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));
    try std.testing.expect(!sender.wasSent("DeleteObjectCommand"));
}

//
// Handler: the lock is there, but reading it back returns nothing.
//
fn absentOnReadHandler(sender: *Sender, name: []const u8) anyerror!S3CommandOutput {
    _ = sender;
    if (std.mem.eql(u8, name, "PutObjectCommand")) {
        return preconditionFailed();
    }
    return noSuchKey();
}

//
// The failure this pins: the lock is there, because the conditional write was refused, but
// reading it back returns nothing because the read raced its owner. Treating that as a corrupt
// lock and breaking it put three processes in the critical section at once.
//
test "refuses the lock when it is there but reads back as absent" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, absentOnReadHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try std.testing.expectEqual(false, try storage.acquireWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));
    try std.testing.expect(!sender.wasSent("DeleteObjectCommand"));
}

//
// Handler: a stale lock is there until it is deleted.
//
fn staleLockHandler(sender: *Sender, name: []const u8) anyerror!S3CommandOutput {
    if (std.mem.eql(u8, name, "PutObjectCommand")) {
        sender.puts += 1;
        if (sender.puts == 1) {
            return preconditionFailed(); // The stale lock is still there.
        }
        return .none; // The write after the delete takes it.
    }
    if (std.mem.eql(u8, name, "DeleteObjectCommand")) {
        return .none;
    }
    return lockBody(sender, "owner-a", now() - 60_000);
}

test "still breaks a lock that has aged past the timeout and takes it" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, staleLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try std.testing.expectEqual(true, try storage.acquireWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));
    try std.testing.expect(sender.wasSent("DeleteObjectCommand"));
}

//
// What readableLength says of an S3 object is pinned here.
//
test "readableLength is the length in the info, because an object hands out what it holds" {
    var storage = CloudStorage.init("s3:", null);
    defer storage.s3.deinit();

    try std.testing.expectEqual(@as(?u64, 1234), storage.storage().readableLength(.{
        .contentType = null,
        .length = 1234,
        .lastModified = 0,
    }));
}

//
// The verbose log of a lock taken after a stale one was broken, and of one refused while a live one is held,
// says what happened at each step.
//
test "a lock taken after breaking a stale one is logged as taken after the timeout" {
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, staleLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    var recordingLog: RecordingLog = .{
        .messages = std.Io.Writer.Allocating.init(std.testing.allocator),
        .verbose_enabled = true,
    };
    defer recordingLog.messages.deinit();
    const log = recordingLog.ilog();

    try std.testing.expectEqual(true, try storage.acquireWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));

    const messages = recordingLog.messages.written();
    try std.testing.expect(std.mem.indexOf(u8, messages, "ACQUIRE_ATTEMPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "ACQUIRE_TIMEOUT_BREAK") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "ACQUIRE_SUCCESS_AFTER_TIMEOUT") != null);
}

test "a lock refused while a live one is held is logged with its age and owner" {
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, liveLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    var recordingLog: RecordingLog = .{
        .messages = std.Io.Writer.Allocating.init(std.testing.allocator),
        .verbose_enabled = true,
    };
    defer recordingLog.messages.deinit();
    const log = recordingLog.ilog();

    try std.testing.expectEqual(false, try storage.acquireWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));

    const messages = recordingLog.messages.written();
    try std.testing.expect(std.mem.indexOf(u8, messages, "ACQUIRE_FAILED_EXISTS") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "age:") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "owner:owner-a") != null);
}

//
// Handler: the lock is there and the owner holding it is owner-a; a write is accepted.
//
fn ownLockHandler(sender: *Sender, name: []const u8) anyerror!S3CommandOutput {
    if (std.mem.eql(u8, name, "PutObjectCommand")) {
        return .none;
    }
    return lockBody(sender, "owner-a", now() - 5_000);
}

test "refreshWriteLock writes the lock again, unconditionally, when the owner holds it" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, ownLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try storage.refreshWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-a");

    try std.testing.expect(sender.wasSent("GetObjectCommand"));
    try std.testing.expect(sender.wasSent("PutObjectCommand"));
}

test "refreshWriteLock fails, and writes nothing, when another owner holds the lock" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, ownLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try std.testing.expectError(error.Thrown, storage.refreshWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));
    try std.testing.expectEqualStrings("Cannot refresh write lock: lock is owned by owner-a, not owner-b for test-bucket/db/.db/write.lock", utils.errors.errorMessage(error.Thrown));
    try std.testing.expect(!sender.wasSent("PutObjectCommand"));
}

//
// Handler: there is no lock object.
//
fn noLockHandler(sender: *Sender, name: []const u8) anyerror!S3CommandOutput {
    _ = sender;
    _ = name;
    return noSuchKey();
}

test "refreshWriteLock fails when there is no lock" {
    const log = utils.mute_log.MuteLog.init();
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, noLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    try std.testing.expectError(error.Thrown, storage.refreshWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-a"));
    try std.testing.expectEqualStrings("Cannot refresh write lock: lock does not exist for test-bucket/db/.db/write.lock", utils.errors.errorMessage(error.Thrown));
    try std.testing.expect(!sender.wasSent("PutObjectCommand"));
}

//
// Each step of a refresh is written to the verbose log: the attempt, then the success, or the failure with its error.
//
test "refreshWriteLock logs the attempt, the success and the failure" {
    var sender: Sender = undefined;
    var storage = createStorage(std.testing.allocator, &sender, ownLockHandler);
    defer sender.deinit();
    defer storage.s3.deinit();

    var recordingLog: RecordingLog = .{
        .messages = std.Io.Writer.Allocating.init(std.testing.allocator),
        .verbose_enabled = true,
    };
    defer recordingLog.messages.deinit();
    const log = recordingLog.ilog();

    try storage.refreshWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-a");
    try std.testing.expectError(error.Thrown, storage.refreshWriteLock(std.testing.allocator, std.testing.io, log, lockPath, "owner-b"));

    const messages = recordingLog.messages.written();
    try std.testing.expect(std.mem.indexOf(u8, messages, "REFRESH_ATTEMPT") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "REFRESH_SUCCESS") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "REFRESH_FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages, "error:Cannot refresh write lock: lock is owned by owner-a, not owner-b") != null);
}
