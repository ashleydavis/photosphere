const std = @import("std");
const builtin = @import("builtin");
const node_utils = @import("node-utils-zig");
const utils = @import("utils-zig");
const node_fs = node_utils.node_fs;
const errors = utils.errors;

//
// Creates a unique temp directory under the package's .zig-cache directory.
//
fn makeTempDir(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const dirPath = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/photosphere-node-fs-test-{x}", .{std.mem.readInt(u64, &random_bytes, .little)});
    try std.Io.Dir.cwd().createDirPath(io, dirPath);
    return dirPath;
}

//
// Expects an action to throw the given message (the messages are what Bun's fs throws for the same cases).
//
fn expectThrown(expected: []const u8, result: anytype) !void {
    if (result) |_| {
        return error.TestExpectedError;
    }
    else |err| {
        try std.testing.expectEqual(error.Thrown, err);
        try std.testing.expectEqualStrings(expected, errors.lastErrorMessage());
    }
}

test "readFile reads a file, and throws the messages Node's readFile throws" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(allocator, io);
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const filePath = try std.fs.path.join(allocator, &.{ root, "file.txt" });
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = filePath, .data = "content" });
    const content = try node_fs.readFile(allocator, io, filePath);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("content", content);

    const missing = try std.fs.path.join(allocator, &.{ root, "missing.txt" });
    defer allocator.free(missing);
    const missingMessage = try std.fmt.allocPrint(allocator, "ENOENT: no such file or directory, open '{s}'", .{missing});
    defer allocator.free(missingMessage);
    try expectThrown(missingMessage, node_fs.readFile(allocator, io, missing));
    try expectThrown("EISDIR: illegal operation on a directory, read", node_fs.readFile(allocator, io, root));
    const underFile = try std.fs.path.join(allocator, &.{ filePath, "x" });
    defer allocator.free(underFile);
    if (builtin.os.tag == .windows) {
        // Windows reports a path under a file as ERROR_PATH_NOT_FOUND, which libuv (and so Node, and Bun, whose own
        // tests accept either message there) maps to ENOENT, and Zig to FileNotFound, so there it fails like a missing
        // file, with Node's ENOENT message. Every other platform reports ENOTDIR, a file where a directory was expected.
        const windowsMessage = try std.fmt.allocPrint(allocator, "ENOENT: no such file or directory, open '{s}'", .{underFile});
        defer allocator.free(windowsMessage);
        try expectThrown(windowsMessage, node_fs.readFile(allocator, io, underFile));
    }
    else {
        const unixMessage = try std.fmt.allocPrint(allocator, "ENOTDIR: not a directory, open '{s}'", .{underFile});
        defer allocator.free(unixMessage);
        try expectThrown(unixMessage, node_fs.readFile(allocator, io, underFile));
    }
}

test "writeFile writes a file, and throws the messages Node's writeFile throws" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(allocator, io);
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const filePath = try std.fs.path.join(allocator, &.{ root, "file.json" });
    defer allocator.free(filePath);
    try node_fs.writeFile(io, filePath, "{}");
    const content = try node_fs.readFile(allocator, io, filePath);
    defer allocator.free(content);
    try std.testing.expectEqualStrings("{}", content);

    const underMissing = try std.fs.path.join(allocator, &.{ root, "nodir", "x.json" });
    defer allocator.free(underMissing);
    const missingMessage = try std.fmt.allocPrint(allocator, "ENOENT: no such file or directory, open '{s}'", .{underMissing});
    defer allocator.free(missingMessage);
    try expectThrown(missingMessage, node_fs.writeFile(io, underMissing, "a"));
    const directoryMessage = try std.fmt.allocPrint(allocator, "EISDIR: illegal operation on a directory, open '{s}'", .{root});
    defer allocator.free(directoryMessage);
    try expectThrown(directoryMessage, node_fs.writeFile(io, root, "a"));
}

test "readdir lists the names of a directory's entries, and throws the messages Node's readdir throws" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(allocator, io);
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const emptyEntries = try node_fs.readdir(allocator, io, root);
    defer node_fs.deinitReaddir(allocator, emptyEntries);
    try std.testing.expectEqual(@as(usize, 0), emptyEntries.len);

    const filePath = try std.fs.path.join(allocator, &.{ root, "file.json" });
    defer allocator.free(filePath);
    try node_fs.writeFile(io, filePath, "{}");
    const nestedDir = try std.fs.path.join(allocator, &.{ root, "sub", "nested" });
    defer allocator.free(nestedDir);
    try std.Io.Dir.cwd().createDirPath(io, nestedDir);
    const entryNames = try node_fs.readdir(allocator, io, root);
    defer node_fs.deinitReaddir(allocator, entryNames);
    try std.testing.expectEqual(@as(usize, 2), entryNames.len);
    var sawFile = false;
    var sawDirectory = false;
    for (entryNames) |entryName| {
        if (std.mem.eql(u8, entryName, "file.json")) {
            sawFile = true;
        }
        if (std.mem.eql(u8, entryName, "sub")) {
            sawDirectory = true;
        }
    }
    try std.testing.expect(sawFile);
    try std.testing.expect(sawDirectory);

    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    const missingMessage = try std.fmt.allocPrint(allocator, "ENOENT: no such file or directory, scandir '{s}'", .{missing});
    defer allocator.free(missingMessage);
    try expectThrown(missingMessage, node_fs.readdir(allocator, io, missing));
}

test "statfsPath reports the free space of the filesystem holding a path, and a missing path is error.FileNotFound" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(allocator, io);
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    const stats = try node_fs.statfsPath(allocator, root);

    try std.testing.expect(stats.bsize > 0);
    try std.testing.expect(stats.bavail > 0);
    const missing = try std.fs.path.join(allocator, &.{ root, "missing" });
    defer allocator.free(missing);
    try std.testing.expectError(error.FileNotFound, node_fs.statfsPath(allocator, missing));
}

test "statfsPath measures the filesystem holding a regular file, as Node's statfs does on every platform" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(allocator, io);
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const filePath = try std.fs.path.join(allocator, &.{ root, "a-file" });
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = filePath,
        .data = "not a directory",
    });

    const stats = try node_fs.statfsPath(allocator, filePath);

    try std.testing.expect(stats.bsize > 0);
    try std.testing.expect(stats.bavail > 0);
}
