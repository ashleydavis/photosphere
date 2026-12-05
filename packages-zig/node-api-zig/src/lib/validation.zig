const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const tools = @import("tools-zig");
const node_utils = @import("node-utils-zig");
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const file_scanner = @import("file-scanner.zig");
const getFileInfo = tools.getFileInfo;
const IFileStat = file_scanner.IFileStat;

//
// Validates that a file is good before allowing it to be added to the merkle tree.
// filePath must be a path to a locally extracted file (not a zip file path).
//
pub fn validateFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, filePath: []const u8, contentType: []const u8, fileStat: IFileStat) !bool {
    // Check that it's not a zero-byte file.
    if (fileStat.length == 0) {
        const message = try std.fmt.allocPrint(allocator, "Invalid file {s} - zero-byte file", .{filePath});
        log.err(message);
        allocator.free(message);
        return false;
    }

    if (std.mem.eql(u8, contentType, "image/vnd.adobe.photoshop")) {
        // Not sure how to validate PSD files just yet.
        return true;
    }

    if (std.mem.startsWith(u8, contentType, "image")) {
        return try validateImage(allocator, io, log, toolRunner, filePath, contentType);
    }
    else if (std.mem.startsWith(u8, contentType, "video")) {
        return try validateVideo(allocator, io, log, toolRunner, filePath, contentType);
    }

    return true;
}

//
// Validates an image file by checking if it has valid dimensions
// filePath must be a path to a locally extracted file.
//
fn validateImage(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, filePath: []const u8, contentType: []const u8) !bool {
    const fileInfo = getFileInfo(allocator, io, log, toolRunner, filePath, contentType) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Invalid image {s} - analysis failed", .{filePath});
        log.exception(message, err);
        allocator.free(message);
        return false;
    } orelse {
        const message = try std.fmt.allocPrint(allocator, "Invalid image {s} - failed to get file info", .{filePath});
        log.err(message);
        allocator.free(message);
        return false;
    };
    // Only the dimensions are used, and the metadata the information holds is this call's to free.
    var info = fileInfo;
    defer info.deinit(allocator);

    if (info.dimensions.width > 0 and info.dimensions.height > 0) {
        const message = try std.fmt.allocPrint(allocator, "Valid image {s} - dimensions: {d}x{d}", .{ filePath, info.dimensions.width, info.dimensions.height });
        log.verbose(message);
        allocator.free(message);
        return true;
    }
    else {
        const message = try std.fmt.allocPrint(allocator, "Invalid image {s} - invalid dimensions: {d}x{d}", .{ filePath, info.dimensions.width, info.dimensions.height });
        log.err(message);
        allocator.free(message);
        return false;
    }
}

//
// Validates a video file by checking if it has valid dimensions
// filePath must be a path to a locally extracted file.
//
fn validateVideo(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, filePath: []const u8, contentType: []const u8) !bool {
    const fileInfo = getFileInfo(allocator, io, log, toolRunner, filePath, contentType) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Invalid video {s} - analysis failed", .{filePath});
        log.exception(message, err);
        allocator.free(message);
        return false;
    } orelse {
        const message = try std.fmt.allocPrint(allocator, "Invalid video {s} - failed to get file info", .{filePath});
        log.err(message);
        allocator.free(message);
        return false;
    };
    // Only the dimensions are used, and the metadata the information holds is this call's to free.
    var info = fileInfo;
    defer info.deinit(allocator);

    if (info.dimensions.width > 0 and info.dimensions.height > 0) {
        const message = try std.fmt.allocPrint(allocator, "Valid video {s} - dimensions: {d}x{d}", .{ filePath, info.dimensions.width, info.dimensions.height });
        log.verbose(message);
        allocator.free(message);
        return true;
    }
    else {
        const message = try std.fmt.allocPrint(allocator, "Invalid video {s} - invalid dimensions: {d}x{d}", .{ filePath, info.dimensions.width, info.dimensions.height });
        log.err(message);
        allocator.free(message);
        return false;
    }
}
