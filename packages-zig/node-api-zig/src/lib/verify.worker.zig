//
// Verify worker handler - handles file verification tasks
//

const std = @import("std");
const ziggy = @import("ziggy");
const ILog = @import("utils-zig").log.ILog;
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const api = @import("api-zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const hash = @import("hash.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const formatFileSize = utils.format.formatFileSize;
const SortNode = merkle_tree_zig.merkle_tree.SortNode;
const IHashedData = merkle_tree_zig.merkle_tree.IHashedData;
const IStorage = storage_zig.storage.IStorage;
const IFileInfo = storage_zig.storage.IFileInfo;
const LARGE_FILE_TIMEOUT = api.constants.LARGE_FILE_TIMEOUT;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const computeAssetHash = hash.computeAssetHash;

//
// The options of a verify-file task.
//
pub const IVerifyFileOptions = struct {
    // Makes the handler hash the file even when its size and timestamp match the tree, so a
    // change to the content that kept both is found.
    full: ?bool = null,
};

//
// The data of a verify-file task.
//
pub const IVerifyFileData = struct {
    // The sort tree leaf of the file to verify.
    node: SortNode,

    // Identifies the database that holds the file.
    storageDescriptor: IDatabaseDescriptor,

    // The verification options.
    options: ?IVerifyFileOptions = null,
};

//
// The status of a verified file.
//
pub const VerifyFileStatus = enum {
    // The file is unchanged.
    unmodified,

    // The file content has changed.
    modified,

    // The file is missing.
    removed,

    // The file is new.
    new,
};

//
// The result of a verify-file task.
//
pub const IVerifyFileResult = struct {
    // The file that was verified.
    fileName: []const u8,

    // The verification status.
    status: VerifyFileStatus,

    // Why the file is considered modified.
    reasons: ?[]const []const u8 = null,
};

//
// Converts verify-file task data to the JSON value that is queued. The queue carries JSON, so the leaf's
// content hash is a hex string and lastModified is milliseconds since the epoch. Only the leaf fields are sent
// (the leaf has no children).
//
pub fn verifyFileDataToJson(allocator: std.mem.Allocator, data: IVerifyFileData) !std.json.Value {
    var node: std.json.ObjectMap = .empty;
    if (data.node.contentHash) |contentHash| {
        const text = try std.fmt.allocPrint(allocator, "{x}", .{contentHash});
        try putOwnedField(allocator, &node, "contentHash", .{ .string = text });
    }
    if (data.node.name) |name| {
        try putOwnedString(allocator, &node, "name", name);
    }
    try putOwnedField(allocator, &node, "nodeCount", .{ .integer = data.node.nodeCount });
    try putOwnedField(allocator, &node, "leafCount", .{ .integer = data.node.leafCount });
    try putOwnedField(allocator, &node, "size", .{ .integer = @intCast(data.node.size) });
    if (data.node.lastModified) |lastModified| {
        try putOwnedField(allocator, &node, "lastModified", .{ .integer = lastModified });
    }
    try putOwnedString(allocator, &node, "minName", data.node.minName);

    var storageDescriptor: std.json.ObjectMap = .empty;
    try putOwnedString(allocator, &storageDescriptor, "databasePath", data.storageDescriptor.databasePath);
    if (data.storageDescriptor.encryptionKey) |encryptionKey| {
        try putOwnedString(allocator, &storageDescriptor, "encryptionKey", encryptionKey);
    }

    var object: std.json.ObjectMap = .empty;
    try putOwnedField(allocator, &object, "node", .{ .object = node });
    try putOwnedField(allocator, &object, "storageDescriptor", .{ .object = storageDescriptor });
    if (data.options) |options| {
        var optionsObject: std.json.ObjectMap = .empty;
        if (options.full) |full| {
            try putOwnedField(allocator, &optionsObject, "full", .{ .bool = full });
        }
        try putOwnedField(allocator, &object, "options", .{ .object = optionsObject });
    }
    return .{ .object = object };
}

//
// Puts a field of a JSON object, owning a copy of its key and an already owned value.
//
fn putOwnedField(allocator: std.mem.Allocator, object: *std.json.ObjectMap, key: []const u8, value: std.json.Value) !void {
    try object.put(allocator, try allocator.dupe(u8, key), value);
}

//
// Puts a string field of a JSON object, owning copies of its key and text.
//
fn putOwnedString(allocator: std.mem.Allocator, object: *std.json.ObjectMap, key: []const u8, text: []const u8) !void {
    try putOwnedField(allocator, object, key, .{ .string = try allocator.dupe(u8, text) });
}

//
// Gets a string property of a JSON object (null when it is absent or not a string).
//
fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse {
        return null;
    };
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

//
// Gets an integer property of a JSON object (null when it is absent or not an integer).
//
fn jsonInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = object.get(key) orelse {
        return null;
    };
    return switch (value) {
        .integer => |integer| integer,
        else => null,
    };
}

//
// Gets an object property of a JSON object (an empty object when it is absent or not an object).
//
fn jsonObject(object: std.json.ObjectMap, key: []const u8) std.json.ObjectMap {
    const value = object.get(key) orelse {
        return .empty;
    };
    return switch (value) {
        .object => |child| child,
        else => .empty,
    };
}

//
// Converts the JSON value of a verify-file task back to IVerifyFileData (the reverse of verifyFileDataToJson).
//
pub fn verifyFileDataFromJson(allocator: std.mem.Allocator, value: std.json.Value) !IVerifyFileData {
    const object = switch (value) {
        .object => |object| object,
        else => std.json.ObjectMap.empty,
    };
    const node = jsonObject(object, "node");
    var contentHash: ?[]const u8 = null;
    if (jsonString(node, "contentHash")) |contentHashHex| {
        const bytes = try allocator.alloc(u8, contentHashHex.len / 2);
        contentHash = try std.fmt.hexToBytes(bytes, contentHashHex);
    }
    const storageDescriptor = jsonObject(object, "storageDescriptor");
    var options: ?IVerifyFileOptions = null;
    if (object.get("options")) |optionsValue| {
        if (optionsValue == .object) {
            const full = optionsValue.object.get("full");
            options = .{ .full = if (full != null and full.? == .bool) full.?.bool else null };
        }
    }
    return .{
        .node = .{
            .contentHash = contentHash,
            .name = jsonString(node, "name"),
            .nodeCount = @intCast(jsonInteger(node, "nodeCount") orelse 1),
            .leafCount = @intCast(jsonInteger(node, "leafCount") orelse 1),
            .size = @intCast(jsonInteger(node, "size") orelse 0),
            .lastModified = jsonInteger(node, "lastModified"),
            .minName = jsonString(node, "minName") orelse "",
        },
        .storageDescriptor = .{
            .databasePath = jsonString(storageDescriptor, "databasePath") orelse "",
            .encryptionKey = jsonString(storageDescriptor, "encryptionKey"),
        },
        .options = options,
    };
}

//
// Converts a verify-file result to the JSON value returned as the task output.
//
pub fn verifyFileResultToJson(allocator: std.mem.Allocator, result: IVerifyFileResult) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try putOwnedString(allocator, &object, "fileName", result.fileName);
    const statusText = switch (result.status) {
        .unmodified => "unmodified",
        .modified => "modified",
        .removed => "removed",
        .new => "new",
    };
    try putOwnedString(allocator, &object, "status", statusText);
    if (result.reasons) |reasons| {
        var items: std.json.Array = .init(allocator);
        for (reasons) |reason| {
            try items.append(.{ .string = try allocator.dupe(u8, reason) });
        }
        try putOwnedField(allocator, &object, "reasons", .{ .array = items });
    }
    return .{ .object = object };
}

//
// Formats a date in the en-US locale ("M/D/YYYY, h:mm:ss AM"), in UTC.
// Zig's standard library has no time zone or locale database, so the machine's own time zone and locale cannot be
// looked up; the date is always written in UTC (the time zone of the environments the tests run in).
//
pub fn toLocaleString(allocator: std.mem.Allocator, epochMilliseconds: i64) ![]const u8 {
    const millisecondsPerDay: i64 = 24 * 60 * 60 * 1000;
    const days = @divFloor(epochMilliseconds, millisecondsPerDay);
    const millisecondOfDay = @mod(epochMilliseconds, millisecondsPerDay);

    // Howard Hinnant's civil_from_days algorithm.
    const shiftedDays = days + 719468;
    const era = @divFloor(shiftedDays, 146097);
    const dayOfEra = shiftedDays - era * 146097;
    const yearOfEra = @divFloor(dayOfEra - @divFloor(dayOfEra, 1460) + @divFloor(dayOfEra, 36524) - @divFloor(dayOfEra, 146096), 365);
    const dayOfYear = dayOfEra - (365 * yearOfEra + @divFloor(yearOfEra, 4) - @divFloor(yearOfEra, 100));
    const monthIndex = @divFloor(5 * dayOfYear + 2, 153);
    const day = dayOfYear - @divFloor(153 * monthIndex + 2, 5) + 1;
    const month = if (monthIndex < 10) monthIndex + 3 else monthIndex - 9;
    const year = yearOfEra + era * 400 + @as(i64, if (month <= 2) 1 else 0);

    const hours = @divFloor(millisecondOfDay, 60 * 60 * 1000);
    const minutes = @mod(@divFloor(millisecondOfDay, 60 * 1000), 60);
    const seconds = @mod(@divFloor(millisecondOfDay, 1000), 60);
    const hour12 = if (@mod(hours, 12) == 0) 12 else @mod(hours, 12);
    const meridiem = if (hours < 12) "AM" else "PM";
    return std.fmt.allocPrint(allocator, "{d}/{d}/{d}, {d}:{d:0>2}:{d:0>2} {s}", .{
        @as(u64, @intCast(month)),
        @as(u64, @intCast(day)),
        @as(u64, @intCast(year)),
        @as(u64, @intCast(hour12)),
        @as(u64, @intCast(minutes)),
        @as(u64, @intCast(seconds)),
        meridiem,
    });
}

//
// Computes the hash of an asset by streaming it from a storage.
//
const ComputeAssetHashOperation = struct {
    // The text retryOnce puts in its timeout message.
    pub const source = "async () => computeAssetHash(await storage.readStream(fileName), fileInfo)";

    // The storage holding the file.
    storage: IStorage,

    // The file to hash.
    fileName: []const u8,

    // The information about the file.
    fileInfo: IFileInfo,

    //
    // Streams the file and hashes it.
    //
    pub fn run(self: *ComputeAssetHashOperation, allocator: std.mem.Allocator, io: std.Io, log: ILog) !IHashedData {
        const readStream = try self.storage.readStream(allocator, io, log, self.fileName);
        defer readStream.destroy(allocator, io);
        return computeAssetHash(allocator, readStream.reader(), .{
            .contentType = self.fileInfo.contentType,
            .length = self.fileInfo.length,
            .lastModified = self.fileInfo.lastModified,
        });
    }
};

//
// Handler for verifying a single file
// The task data is the JSON value made by verifyFileDataToJson and the output is an IVerifyFileResult as JSON.
//
pub fn verifyFileHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const data = try verifyFileDataFromJson(allocator, taskData);
    defer if (data.node.contentHash) |contentHash| {
        allocator.free(contentHash);
    };
    const node = data.node;
    const storageDescriptor = data.storageDescriptor;
    const fileName = node.name orelse "";

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var opened = try openStorage(allocator, io, log, base_dir, storageDescriptor.databasePath, storageDescriptor.encryptionKey, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer opened.deinit(allocator);

    const storage = opened.storage;

    var infoOperation: retry_operations.InfoOperation("() => storage.info(fileName)") = .{ .storage = storage, .fileName = fileName };
    const fileInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
        var value = try verifyFileResultToJson(allocator, .{
            .fileName = fileName,
            .status = .removed,
        });
        defer node_utils.fs.deinitJsonValue(allocator, &value);
        return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer fileInfo.deinit(allocator);

    const sizeChanged = node.size != fileInfo.length;
    const timestampChanged = node.lastModified == null or node.lastModified.? != fileInfo.lastModified;
    const full = if (data.options) |options| options.full orelse false else false;
    if (sizeChanged or timestampChanged or full) {
        // File metadata has changed, or a full verify was asked for: check whether the content
        // changed by computing the hash.
        var hashOperation: ComputeAssetHashOperation = .{ .storage = storage, .fileName = fileName, .fileInfo = fileInfo };
        const freshHash = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
        defer allocator.free(freshHash.hash);
        const contentHash = node.contentHash orelse {
            errors.recordError("TypeError", "The \"buf2\" argument must be of type Buffer or Uint8Array. Received undefined", .{});
            return error.Thrown;
        };
        if (!std.mem.eql(u8, freshHash.hash, contentHash)) {
            // The file content has actually been modified. The two reason texts this builds are freed
            // with the list; the static text appended last is not owned and is never freed.
            var reasons: std.ArrayList([]const u8) = .empty;
            var sizeReason: ?[]const u8 = null;
            var timestampReason: ?[]const u8 = null;
            defer {
                if (sizeReason) |reason| {
                    allocator.free(reason);
                }
                if (timestampReason) |reason| {
                    allocator.free(reason);
                }
                reasons.deinit(allocator);
            }
            if (sizeChanged) {
                const oldSize = try formatFileSize(allocator, node.size);
                defer allocator.free(oldSize);
                const newSize = try formatFileSize(allocator, fileInfo.length);
                defer allocator.free(newSize);
                sizeReason = try std.fmt.allocPrint(allocator, "size changed ({s} → {s})", .{ oldSize, newSize });
                try reasons.append(allocator, sizeReason.?);
            }
            if (timestampChanged) {
                const lastModified = node.lastModified orelse {
                    errors.recordError("TypeError", "undefined is not an object (evaluating 'node.lastModified.toLocaleString')", .{});
                    return error.Thrown;
                };
                const oldTime = try toLocaleString(allocator, lastModified);
                defer allocator.free(oldTime);
                const newTime = try toLocaleString(allocator, fileInfo.lastModified);
                defer allocator.free(newTime);
                timestampReason = try std.fmt.allocPrint(allocator, "timestamp changed ({s} → {s})", .{ oldTime, newTime });
                try reasons.append(allocator, timestampReason.?);
            }
            try reasons.append(allocator, "content hash changed");

            if (log.verboseEnabled()) {
                const reasonsText = try std.mem.join(allocator, ", ", reasons.items);
                defer allocator.free(reasonsText);
                const message = try std.fmt.allocPrint(allocator, "Modified file: {s} - {s}", .{ fileName, reasonsText });
                defer allocator.free(message);
                log.verbose(message);
            }

            var value = try verifyFileResultToJson(allocator, .{
                .fileName = fileName,
                .status = .modified,
                .reasons = reasons.items,
            });
            defer node_utils.fs.deinitJsonValue(allocator, &value);
            return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
        }
        else {
            // The hash matches - file is unmodified.
            var value = try verifyFileResultToJson(allocator, .{
                .fileName = fileName,
                .status = .unmodified,
            });
            defer node_utils.fs.deinitJsonValue(allocator, &value);
            return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
        }
    }
    else {
        // File metadata hasn't changed - file is unmodified.
        var value = try verifyFileResultToJson(allocator, .{
            .fileName = fileName,
            .status = .unmodified,
        });
        defer node_utils.fs.deinitJsonValue(allocator, &value);
        return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
    }
}
