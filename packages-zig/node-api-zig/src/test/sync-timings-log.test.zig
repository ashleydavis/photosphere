//
// Tests for how often a push says where its time went.
//
// It is meant to be every twenty files, and zero divides by twenty exactly, so a pass that copied
// nothing said it on every leaf it walked instead. On a Pixel 6 pushing to an origin holding 8,481
// photos that was one line per leaf, thousands of them saying the same thing, and the line that
// mattered (the copy that had failed) was somewhere in the middle of them.
//
// Saying it once at the end covers the pass that copies nothing, which is exactly the pass whose
// time needs explaining: the one that spent forty-six minutes and moved no bytes.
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
// The leaves a push walks and does not copy are what the counter sat at zero through, and on a
// real library they are nearly all of them: an origin holding 8,481 photos was missing a handful.
//
test "the leaves a push walks without copying say nothing, and the end says it once" {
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
    try std.testing.expectEqual(@as(usize, 1), timingLines.len);
    try std.testing.expect(std.mem.indexOf(u8, timingLines[0], "\"filesCopied\":1") != null);
}

//
// The line is meant to come every twenty files, and it is reached once per leaf, so a count
// resting on a multiple of twenty said the same thing again for every leaf walked and matched
// after it. On a Pixel 6 that was five identical lines in a row with the count stuck at sixty.
//
test "a run of leaves that copy nothing after the twentieth file says nothing more" {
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

    // The twentieth file's line, and the one at the end of the push.
    const timingLines = try linesStartingWith(allocator, memory.stdout(), "Sync timings:");
    defer allocator.free(timingLines);
    try std.testing.expectEqual(@as(usize, 2), timingLines.len);
}

test "a push that copies files says it while it works and again at the end" {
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

    // Twenty and forty files in, then the one at the end.
    const timingLines = try linesStartingWith(allocator, memory.stdout(), "Sync timings:");
    defer allocator.free(timingLines);
    try std.testing.expectEqual(@as(usize, 3), timingLines.len);
    try std.testing.expect(std.mem.indexOf(u8, timingLines[timingLines.len - 1], "\"filesCopied\":45") != null);
}
