//
// Computes the hash of a file using the same algorithm as the database.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const encryption = @import("encryption-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const path = node_utils.path;
const Date = utils.timestamp_provider.Date;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const computeHash = node_api.hash.computeHash;
const exit = node_utils.termination.exit;
const resolveKeyPems = init_cmd.resolveKeyPems;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const createStorageForPath = storage_helper.createStorageForPath;

//
// Options of the hash command.
//
pub const IHashCommandOptions = struct {
    // Enables verbose logging.
    verbose: ?bool = null,

    // Non-interactive mode: use defaults and command line arguments.
    yes: ?bool = null,

    // The encryption key file(s) used to read the file, comma-separated.
    key: ?[]const u8 = null,
};

//
// Compute the hash of a file.
//
pub fn hashCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, options: *const IHashCommandOptions) !void {
    if (filePath.len == 0) {
        const message_42_1 = try pc.red(allocator, "File path is required.");
        defer allocator.free(message_42_1);
        log.err(message_42_1);
        exit(io, allocator, log, 1);
    }

    if (std.mem.startsWith(u8, filePath, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, options.yes orelse false);
    }

    const keyPems = try resolveKeyPems(allocator, io, options.key);
    const storageOptions = (try loadEncryptionKeysFromPem(allocator, keyPems)).options;

    const dirPath = path.dirname(filePath);
    const fileName = path.basename(filePath);
    var created = try createStorageForPath(allocator, io, dirPath, storageOptions);
    defer created.deinit(allocator);
    const storage = created.storage;

    if (options.verbose orelse false) {
        const message_59_1 = try std.fmt.allocPrint(allocator, "Storage type: {s}", .{created.type});
        defer allocator.free(message_59_1);
        const message_59_2 = try pc.cyan(allocator, message_59_1);
        defer allocator.free(message_59_2);
        log.info(message_59_2);
        const message_60_1 = try std.fmt.allocPrint(allocator, "Path for storage operations: {s}", .{created.normalizedPath});
        defer allocator.free(message_60_1);
        const message_60_2 = try pc.cyan(allocator, message_60_1);
        defer allocator.free(message_60_2);
        log.info(message_60_2);
    }

    const fileInfo = try storage.info(allocator, io, fileName) orelse {
        const message_64_1 = try std.fmt.allocPrint(allocator, "File not found: {s}", .{filePath});
        defer allocator.free(message_64_1);
        const message_64_2 = try pc.red(allocator, message_64_1);
        defer allocator.free(message_64_2);
        log.err(message_64_2);
        exit(io, allocator, log, 1);
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer fileInfo.deinit(allocator);

    const stream = try storage.readStream(allocator, io, log, fileName);
    defer stream.destroy(allocator, io);
    const hashBuffer = try computeHash(stream.reader());
    const hashHex = std.fmt.bytesToHex(hashBuffer, .lower);

    // Print results
    const message_74_1 = try std.fmt.allocPrint(allocator, "File: {s}", .{filePath});
    defer allocator.free(message_74_1);
    const message_74_2 = try pc.green(allocator, message_74_1);
    defer allocator.free(message_74_2);
    log.info(message_74_2);
    const message_75_1 = try std.fmt.allocPrint(allocator, "Hash: {s}", .{&hashHex});
    defer allocator.free(message_75_1);
    const message_75_2 = try pc.green(allocator, message_75_1);
    defer allocator.free(message_75_2);
    log.info(message_75_2);
    const isoDate = try allocator.dupe(u8, try (Date{ .epochMilliseconds = fileInfo.lastModified }).toISOString(allocator));
    std.mem.replaceScalar(u8, isoDate, 'T', ' ');
    const message_78_1 = try std.fmt.allocPrint(allocator, "Date: {s}", .{isoDate[0..19]});
    defer allocator.free(message_78_1);
    const message_78_2 = try pc.green(allocator, message_78_1);
    defer allocator.free(message_78_2);
    log.info(message_78_2);
    const message_79_1 = try std.fmt.allocPrint(allocator, "Size: {d} bytes", .{fileInfo.length});
    defer allocator.free(message_79_1);
    const message_79_2 = try pc.green(allocator, message_79_1);
    defer allocator.free(message_79_2);
    log.info(message_79_2);
}
