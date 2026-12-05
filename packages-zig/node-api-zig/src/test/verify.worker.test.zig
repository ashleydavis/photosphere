const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const verify_worker = node_api.verify_worker;
const SortNode = merkle_tree_zig.merkle_tree.SortNode;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// The thumbnail of the asset in test/dbs/v6.
//
const THUMB_PATH = "thumb/89171cd9-a652-4047-b869-1154bf2c95a1";

//
// Runs the handler for the tree leaf of a file of a database, as a quick verify does.
//
fn runHandler(allocator: std.mem.Allocator, io: std.Io, log: ILog, databaseDir: []const u8, fileName: []const u8, adjust: *const fn (*SortNode) void) !std.json.Parsed(verify_worker.IVerifyFileResult) {
    return runHandlerWithFull(allocator, io, log, databaseDir, fileName, adjust, false);
}

//
// Runs the handler for the tree leaf of a file of a database, with the task's full option set to
// `full`, so tests can compare a quick verify of a file with a full one.
//
fn runHandlerWithFull(allocator: std.mem.Allocator, io: std.Io, log: ILog, databaseDir: []const u8, fileName: []const u8, adjust: *const fn (*SortNode) void, full: bool) !std.json.Parsed(verify_worker.IVerifyFileResult) {
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;
    var tree = (try node_api.tree.loadMerkleTree(allocator, io, log, storage)).?;
    defer tree.deinit(allocator);
    const leaf = merkle_tree_zig.merkle_tree.findItemInTree(tree.sort, fileName).?;
    var node = leaf.*;
    adjust(&node);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    var data = try verify_worker.verifyFileDataToJson(allocator, .{ .node = node, .storageDescriptor = .{ .databasePath = databaseDir }, .options = .{ .full = full } });
    defer node_utils.fs.deinitJsonValue(allocator, &data);
    const resultJson = try verify_worker.verifyFileHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingVerifyResult;
    defer allocator.free(resultJson);
    const output = try test_environment.parseResult(allocator, resultJson);
    defer output.deinit();
    return std.json.parseFromValue(verify_worker.IVerifyFileResult, allocator, output.value, .{});
}

//
// Leaves the node as it is.
//
fn keepNode(node: *SortNode) void {
    _ = node;
}

//
// Makes the node's timestamp differ from the file's.
//
fn changeTimestamp(node: *SortNode) void {
    node.lastModified = 0;
}

//
// Makes the node's size and timestamp differ from the file's.
//
fn changeSizeAndTimestamp(node: *SortNode) void {
    node.lastModified = 0;
    node.size = 1536;
}

test "verifyFileHandler reports unmodified, removed and modified files" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const filePath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(filePath);

    // The copy has new timestamps, so the handler hashes the file and finds the content unchanged.
    const unmodified_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, keepNode);
    defer unmodified_parsed.deinit();
    const unmodified = unmodified_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.unmodified, unmodified.status);
    try std.testing.expectEqualStrings(THUMB_PATH, unmodified.fileName);

    // Content changed: modified with the reasons.
    try test_files.writeFile(io, filePath, "changed");
    const modified_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, changeSizeAndTimestamp);
    defer modified_parsed.deinit();
    const modified = modified_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.modified, modified.status);
    try std.testing.expectEqual(@as(usize, 3), modified.reasons.?.len);
    try std.testing.expectEqualStrings("size changed (1.5 KB → 7 B)", modified.reasons.?[0]);
    try std.testing.expect(std.mem.startsWith(u8, modified.reasons.?[1], "timestamp changed (1/1/1970, 12:00:00 AM → "));
    try std.testing.expectEqualStrings("content hash changed", modified.reasons.?[2]);

    // Missing file: removed.
    try std.Io.Dir.cwd().deleteFile(io, filePath);
    const removed_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, changeTimestamp);
    defer removed_parsed.deinit();
    const removed = removed_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.removed, removed.status);
    try std.testing.expect(removed.reasons == null);
}

//
// Makes the node's timestamp differ from the file's and takes its content hash away.
//
fn dropContentHash(node: *SortNode) void {
    node.lastModified = 0;
    node.contentHash = null;
}

test "verifyFileHandler fails like Buffer.compare in Bun for a changed file whose node has no content hash" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);

    try std.testing.expectError(error.Thrown, runHandler(allocator, io, log, databaseDir, THUMB_PATH, dropContentHash));
    try std.testing.expectEqualStrings("TypeError", utils.errors.lastErrorName());
    try std.testing.expectEqualStrings("The \"buf2\" argument must be of type Buffer or Uint8Array. Received undefined", utils.errors.lastErrorMessage());
}

test "verifyFileHandler does not hash a file whose size and timestamp are unchanged" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    // Corrupt the content but keep the size, and give the tree the new timestamp: only a hash would notice.
    const original = (try storage.read(allocator, io, log, THUMB_PATH)).?;
    defer allocator.free(original);
    const corrupted = try allocator.dupe(u8, original);
    defer allocator.free(corrupted);
    corrupted[0] ^= 0xff;
    const thumbPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(thumbPath);
    try test_files.writeFile(io, thumbPath, corrupted);
    const info = (try storage.info(allocator, io, THUMB_PATH)).?;
    const Adjust = struct {
        var lastModified: i64 = 0;
        fn call(node: *SortNode) void {
            node.lastModified = lastModified;
        }
    };
    Adjust.lastModified = info.lastModified;
    const result_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, Adjust.call);
    defer result_parsed.deinit();
    const result = result_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.unmodified, result.status);
}

//
// Checks that a full verify hashes a file whose size and timestamp match the tree, so it finds a
// change to the content that kept both. The file is corrupted without changing its size, and the
// tree's leaf is given the file's new timestamp, so only a hash can notice the change.
//
test "verifyFileHandler hashes a file whose size and timestamp are unchanged when full is set" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    const original = (try storage.read(allocator, io, log, THUMB_PATH)).?;
    defer allocator.free(original);
    const corrupted = try allocator.dupe(u8, original);
    defer allocator.free(corrupted);
    corrupted[0] ^= 0xff;
    const thumbPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(thumbPath);
    try test_files.writeFile(io, thumbPath, corrupted);
    const info = (try storage.info(allocator, io, THUMB_PATH)).?;
    const Adjust = struct {
        var lastModified: i64 = 0;
        fn call(node: *SortNode) void {
            node.lastModified = lastModified;
        }
    };
    Adjust.lastModified = info.lastModified;
    const result_parsed = try runHandlerWithFull(allocator, io, log, databaseDir, THUMB_PATH, Adjust.call, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.modified, result.status);
    try std.testing.expectEqual(@as(usize, 1), result.reasons.?.len);
    try std.testing.expectEqualStrings("content hash changed", result.reasons.?[0]);
}

//
// Checks that a full verify of an unchanged file reports it unmodified, so hashing every file
// raises no false change.
//
test "verifyFileHandler reports an unchanged file unmodified when full is set" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    const info = (try storage.info(allocator, io, THUMB_PATH)).?;
    const Adjust = struct {
        var lastModified: i64 = 0;
        fn call(node: *SortNode) void {
            node.lastModified = lastModified;
        }
    };
    Adjust.lastModified = info.lastModified;
    const result_parsed = try runHandlerWithFull(allocator, io, log, databaseDir, THUMB_PATH, Adjust.call, true);
    defer result_parsed.deinit();
    const result = result_parsed.value;
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.unmodified, result.status);
}

test "verifyFileDataToJson and verifyFileDataFromJson round trip a leaf" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const hash = [_]u8{ 0xab, 0x01 } ** 16;
    const data: verify_worker.IVerifyFileData = .{
        .node = .{ .contentHash = &hash, .name = "asset/x", .nodeCount = 1, .leafCount = 1, .size = 42, .lastModified = 1234, .minName = "asset/x" },
        .storageDescriptor = .{ .databasePath = "/db", .encryptionKey = "key" },
        .options = .{ .full = true },
    };
    var value = try verify_worker.verifyFileDataToJson(allocator, data);
    defer node_utils.fs.deinitJsonValue(allocator, &value);
    const text = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const back = try verify_worker.verifyFileDataFromJson(allocator, parsed.value);
    defer if (back.node.contentHash) |contentHash| {
        allocator.free(contentHash);
    };
    try std.testing.expectEqualSlices(u8, &hash, back.node.contentHash.?);
    try std.testing.expectEqualStrings("asset/x", back.node.name.?);
    try std.testing.expectEqual(@as(u64, 42), back.node.size);
    try std.testing.expectEqual(@as(?i64, 1234), back.node.lastModified);
    try std.testing.expectEqualStrings("/db", back.storageDescriptor.databasePath);
    try std.testing.expectEqualStrings("key", back.storageDescriptor.encryptionKey.?);
    try std.testing.expectEqual(@as(?bool, true), back.options.?.full);
}

test "toLocaleString formats dates like Date.toLocaleString in en-US" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const first = try verify_worker.toLocaleString(allocator, 1577836800000 + 13 * 3600000 + 5 * 60000 + 7000);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("1/1/2020, 1:05:07 PM", first);
    const epoch = try verify_worker.toLocaleString(allocator, 0);
    defer allocator.free(epoch);
    try std.testing.expectEqualStrings("1/1/1970, 12:00:00 AM", epoch);
    const noon = try verify_worker.toLocaleString(allocator, 43200000);
    defer allocator.free(noon);
    try std.testing.expectEqualStrings("1/1/1970, 12:00:00 PM", noon);
}

test "reports removed when the file no longer exists in storage" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const removedPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(removedPath);
    try std.Io.Dir.cwd().deleteFile(io, removedPath);

    const result_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, changeSizeAndTimestamp);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqualStrings(THUMB_PATH, result.fileName);
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.removed, result.status);
    try std.testing.expect(result.reasons == null);
}

test "reports unmodified when size and timestamp are unchanged" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    var created = try test_files.directoryStorage(allocator, io, databaseDir);
    defer created.deinit(allocator);
    const storage = created.storage;

    // The content is corrupted but keeps its size, so only a hash would notice: no content hash is needed when the
    // metadata matches.
    const original = (try storage.read(allocator, io, log, THUMB_PATH)).?;
    defer allocator.free(original);
    const corrupted = try allocator.dupe(u8, original);
    defer allocator.free(corrupted);
    corrupted[0] ^= 0xff;
    const thumbPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(thumbPath);
    try test_files.writeFile(io, thumbPath, corrupted);
    const info = (try storage.info(allocator, io, THUMB_PATH)).?;
    const Adjust = struct {
        var lastModified: i64 = 0;
        fn call(node: *SortNode) void {
            node.lastModified = lastModified;
        }
    };
    Adjust.lastModified = info.lastModified;

    const result_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, Adjust.call);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqualStrings(THUMB_PATH, result.fileName);
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.unmodified, result.status);
    try std.testing.expect(result.reasons == null);
}

test "reports modified when metadata and content hash both changed" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const changedPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(changedPath);
    try test_files.writeFile(io, changedPath, "changed");

    const result_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, changeSizeAndTimestamp);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(verify_worker.VerifyFileStatus.modified, result.status);
    var found = false;
    for (result.reasons.?) |reason| {
        if (std.mem.eql(u8, reason, "content hash changed")) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "reports unmodified when metadata changed but content hash matches" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);

    const result_parsed = try runHandler(allocator, io, log, databaseDir, THUMB_PATH, changeSizeAndTimestamp);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqualStrings(THUMB_PATH, result.fileName);
    try std.testing.expectEqual(verify_worker.VerifyFileStatus.unmodified, result.status);
    try std.testing.expect(result.reasons == null);
}

test "verifyFileDataFromJson reads a value with no node and no storage descriptor as an empty leaf" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{}", .{});
    defer parsed.deinit();

    const data = try verify_worker.verifyFileDataFromJson(allocator, parsed.value);

    try std.testing.expect(data.node.name == null);
    try std.testing.expect(data.node.contentHash == null);
    try std.testing.expect(data.node.lastModified == null);
    try std.testing.expectEqual(@as(u64, 0), data.node.size);
    try std.testing.expectEqualStrings("", data.storageDescriptor.databasePath);
    try std.testing.expect(data.storageDescriptor.encryptionKey == null);
    try std.testing.expect(data.options == null);
}

//
// Takes the node's timestamp away.
//
fn dropTimestamp(node: *SortNode) void {
    node.lastModified = null;
}

test "verifyFileHandler fails like Bun for a changed file whose node has no timestamp" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const changedPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(changedPath);
    try test_files.writeFile(io, changedPath, "changed");

    try std.testing.expectError(error.Thrown, runHandler(allocator, io, log, databaseDir, THUMB_PATH, dropTimestamp));
    try std.testing.expectEqualStrings("TypeError", utils.errors.lastErrorName());
    try std.testing.expectEqualStrings("undefined is not an object (evaluating 'node.lastModified.toLocaleString')", utils.errors.lastErrorMessage());
}

//
// A log with verbose logging switched on that keeps the verbose lines and drops everything else.
//
const VerboseRecordingLog = struct {
    // Allocates the kept lines.
    allocator: std.mem.Allocator,

    // The verbose lines, in order.
    lines: std.ArrayList([]const u8) = .empty,

    //
    // Gets the ILog interface for this log.
    //
    fn ilog(self: *VerboseRecordingLog) utils.log.ILog {
        return .{
            .ptr = self,
            .vtable = &.{
                .info = dropMessage,
                .verbose = keepVerbose,
                .err = dropMessage,
                .exception = dropException,
                .warn = dropMessage,
                .debug = dropMessage,
                .tool = dropTool,
                .event = dropMessage,
                .verboseEnabled = verboseIsOn,
                .getLogDetails = noLogDetails,
                .logFilePath = logFilePath,
            },
        };
    }

    //
    // Keeps a verbose line.
    //
    fn keepVerbose(ptr: *anyopaque, message: []const u8) void {
        const self: *VerboseRecordingLog = @ptrCast(@alignCast(ptr));
        const copy = self.allocator.dupe(u8, message) catch {
            @panic("The test log ran out of memory.");
        };
        self.lines.append(self.allocator, copy) catch {
            @panic("The test log ran out of memory.");
        };
    }

    //
    // Drops a message that is not verbose.
    //
    fn dropMessage(ptr: *anyopaque, message: []const u8) void {
        _ = ptr;
        _ = message;
    }

    //
    // Drops an exception.
    //
    fn dropException(_: *anyopaque, _: []const u8, _: anyerror) void {}

    //
    // Frees the verbose lines the test kept.
    //
    fn deinit(self: *VerboseRecordingLog) void {
        for (self.lines.items) |line| {
            self.allocator.free(line);
        }
        self.lines.deinit(self.allocator);
    }

    //
    // Drops tool output.
    //
    fn dropTool(ptr: *anyopaque, toolName: []const u8, data: utils.log.IToolOutput) void {
        _ = ptr;
        _ = toolName;
        _ = data;
    }

    //
    // Verbose logging is on.
    //
    fn verboseIsOn(ptr: *anyopaque) bool {
        _ = ptr;
        return true;
    }

    //
    // Returns the placeholder log details.
    //
    fn noLogDetails(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!utils.log.ILogDetails {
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
};

test "verifyFileHandler logs the reasons a file was modified when verbose logging is on" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "v6");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    const changedPath = try std.fs.path.join(allocator, &.{ databaseDir, THUMB_PATH });
    defer allocator.free(changedPath);
    try test_files.writeFile(io, changedPath, "changed");
    var recordingLog: VerboseRecordingLog = .{
        .allocator = allocator,
    };
    defer recordingLog.deinit();

    const result_parsed = try runHandler(allocator, io, recordingLog.ilog(), databaseDir, THUMB_PATH, changeSizeAndTimestamp);
    result_parsed.deinit();

    var found = false;
    for (recordingLog.lines.items) |line| {
        if (std.mem.startsWith(u8, line, "Modified file: " ++ THUMB_PATH ++ " - size changed (1.5 KB → 7 B), timestamp changed (1/1/1970, 12:00:00 AM → ")) {
            try std.testing.expect(std.mem.endsWith(u8, line, "), content hash changed"));
            found = true;
        }
    }
    try std.testing.expect(found);
}
