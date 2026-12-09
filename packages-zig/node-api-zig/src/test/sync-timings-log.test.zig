//
// Tests that a push prints no "Sync timings" lines.
//
// The timings were a diagnostic for where a push's time went. They are no longer printed, because
// they are the user's output and a diagnostic line does not belong in it. The measurements are still
// made, for the telemetry that will replace the line.
//

const std = @import("std");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const pushFiles = node_api.sync.pushFiles;
const throughTheDatabases = node_api.sync.throughTheDatabases;

//
// The id of the test databases.
//
const dbId = "5b2c3d4e-6f7a-4b8c-9d0e-1f2a3b4c5d6e";

//
// Names count files from a pattern: `<prefix><index><suffix>`, the index padded to three digits when asked.
//
fn namesFrom(allocator: std.mem.Allocator, count: usize, prefix: []const u8, suffix: []const u8, padded: bool) ![]const []const u8 {
    const names = try allocator.alloc([]const u8, count);
    for (names, 0..) |*name, index| {
        name.* = if (padded)
            try std.fmt.allocPrint(allocator, "{s}{d:0>3}{s}", .{ prefix, index, suffix })
        else
            try std.fmt.allocPrint(allocator, "{s}{d}{s}", .{ prefix, index, suffix });
    }
    return names;
}

//
// Deleted asset ids, sorted after the files to copy.
// A real BsonDatabase only takes ids that are hex, so these are hex ids that sort after `a-`.
//
fn deletedAssetIds(allocator: std.mem.Allocator, count: usize) ![]const []const u8 {
    return namesFrom(allocator, count, "fe000000-0000-0000-0000-000000000", "", true);
}

//
// The file names of assets.
//
fn assetPaths(allocator: std.mem.Allocator, assetIds: []const []const u8) ![]const []const u8 {
    const paths = try allocator.alloc([]const u8, assetIds.len);
    for (assetIds, 0..) |assetId, index| {
        paths[index] = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
    }
    return paths;
}

//
// Joins two lists of names.
//
fn concat(allocator: std.mem.Allocator, first: []const []const u8, second: []const []const u8) ![]const []const u8 {
    return std.mem.concat(allocator, []const u8, &.{ first, second });
}

//
// The lines of the text that start with the prefix.
//
fn linesStartingWith(allocator: std.mem.Allocator, text: []const u8, prefix: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.splitScalar(u8, text, '\n');
    while (iterator.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) {
            try lines.append(allocator, line);
        }
    }
    return lines.toOwnedSlice(allocator);
}

//
// The leaves a push walks and does not copy are nearly all of them on a real library: an origin
// holding 8,481 photos was missing a handful. None of them prints a timings line.
//
test "the leaves a push walks without copying print no sync timings" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fileNames = try namesFrom(allocator, 40, "asset/same-", ".jpg", false);
    defer {
        for (fileNames) |name| {
            allocator.free(name);
        }
        allocator.free(fileNames);
    }
    const sourceFiles = try sync_helpers.filesNamed(allocator, fileNames);
    defer allocator.free(sourceFiles);
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, source.asStorage(), dbId, sourceFiles, &.{});

    // Every file but the last, so most leaves are walked and matched before anything is copied.
    const targetFiles = try sync_helpers.filesNamed(allocator, fileNames[0 .. fileNames.len - 1]);
    defer allocator.free(targetFiles);
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, target.asStorage(), dbId, targetFiles, &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.asStorage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, memory.log, source.asStorage(), target.asStorage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), target.asStorage()));

    const timingLines = try linesStartingWith(allocator, memory.stdout(), "Sync timings:");
    defer allocator.free(timingLines);
    try std.testing.expectEqual(@as(usize, 0), timingLines.len);
    const completionLines = try linesStartingWith(allocator, memory.stdout(), "Push completed:");
    defer allocator.free(completionLines);
    try std.testing.expectEqual(@as(usize, 1), completionLines.len);
}

//
// A run of leaves that copy nothing after the twentieth file used to repeat the timings line for
// every leaf. None of them prints one now.
//
test "a run of leaves that copy nothing after the twentieth file prints no sync timings" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Twenty files to copy, named so they sort first, and then a long run of leaves the push
    // walks and copies nothing for because their assets are deleted. That is the count resting on
    // twenty while leaf after leaf goes by, which is what a real library does: a Pixel 6 pushing
    // to an origin it shares most of its photos with walked 479 leaves and copied 98.
    const toCopy = try namesFrom(allocator, 20, "asset/a-", ".jpg", true);
    defer {
        for (toCopy) |name| {
            allocator.free(name);
        }
        allocator.free(toCopy);
    }
    const deleted = try deletedAssetIds(allocator, 50);
    defer {
        for (deleted) |name| {
            allocator.free(name);
        }
        allocator.free(deleted);
    }
    const deletedPaths = try assetPaths(allocator, deleted);
    defer {
        for (deletedPaths) |path| {
            allocator.free(path);
        }
        allocator.free(deletedPaths);
    }
    const sourceNames = try concat(allocator, toCopy, deletedPaths);
    defer allocator.free(sourceNames);
    const sourceFiles = try sync_helpers.filesNamed(allocator, sourceNames);
    defer allocator.free(sourceFiles);

    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, source.asStorage(), dbId, sourceFiles, deleted);
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, target.asStorage(), dbId, &.{}, &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.asStorage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, memory.log, source.asStorage(), target.asStorage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), target.asStorage()));

    // Nothing is said during the push or at the end of it.
    const timingLines = try linesStartingWith(allocator, memory.stdout(), "Sync timings:");
    defer allocator.free(timingLines);
    try std.testing.expectEqual(@as(usize, 0), timingLines.len);
    const completionLines = try linesStartingWith(allocator, memory.stdout(), "Push completed:");
    defer allocator.free(completionLines);
    try std.testing.expectEqual(@as(usize, 1), completionLines.len);
}

test "a push that copies files prints no sync timings" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fileNames = try namesFrom(allocator, 45, "asset/new-", ".jpg", false);
    defer {
        for (fileNames) |name| {
            allocator.free(name);
        }
        allocator.free(fileNames);
    }
    const sourceFiles = try sync_helpers.filesNamed(allocator, fileNames);
    defer allocator.free(sourceFiles);
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, memory.log, target.asStorage(), dbId, &.{}, &.{});

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.asStorage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, memory.log, source.asStorage(), target.asStorage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), target.asStorage()));

    // Nothing is said during the push or at the end of it, and the push still copies every file.
    const timingLines = try linesStartingWith(allocator, memory.stdout(), "Sync timings:");
    defer allocator.free(timingLines);
    try std.testing.expectEqual(@as(usize, 0), timingLines.len);
    const completionLines = try linesStartingWith(allocator, memory.stdout(), "Push completed:");
    defer allocator.free(completionLines);
    try std.testing.expectEqual(@as(usize, 1), completionLines.len);
    try std.testing.expect(std.mem.indexOf(u8, completionLines[0], "45 files copied") != null);
}
