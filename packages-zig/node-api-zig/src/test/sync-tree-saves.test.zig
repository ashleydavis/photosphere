//
// Tests for the periodic save of the target's merkle tree during a push.
//
// It exists so an interrupted push does not start again from nothing, and it is meant to happen every
// hundred files. Zero divides by a hundred exactly, so a push that copied nothing saved the whole
// tree after every leaf it looked at instead. Measured on a Pixel 6 pushing to an S3 origin holding
// 8,481 photos, one pass reported:
//
//   {"filesCopied":0,"leavesVisited":99,"copyFileMs":11,"treeSaveMs":2751699,"elapsedMs":2753394}
//
// 46 minutes, of which 11 milliseconds was the copying and all the rest was writing a megabyte of
// merkle tree back, once per leaf, to record that nothing had changed.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const SpyStorage = sync_helpers.SpyStorage;
const merkle_tree = @import("merkle-tree-zig").merkle_tree;
const getFilesImported = node_api.media_file_database.getFilesImported;
const pushFiles = node_api.sync.pushFiles;
const throughTheDatabases = node_api.sync.throughTheDatabases;

//
// The id of the test databases.
//
const dbId = "6f1b2c3d-4e5f-4a6b-8c9d-0e1f2a3b4c5d";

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
// A push that only copies, into a target that counts its tree writes.
//
fn pushCountingTreeWrites(allocator: std.mem.Allocator, io: std.Io, log: ILog, source: *MemoryStorage, targetStore: *MemoryStorage) !*SpyStorage {
    const target = try allocator.create(SpyStorage);
    target.* = .{ .allocator = allocator, .inner = targetStore.asStorage() };
    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.asStorage(), target.storage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), target.storage()));
    return target;
}

//
// A pass that put nothing in the tree leaves it exactly as it was loaded, so writing it back
// sends a megabyte to say so. On a Pixel 6 pushing to an origin holding 8,481 photos that write
// took twenty-nine seconds of a thirty-one second pass, every five minutes, on the same
// connection the import was trying to use.
//
test "a push that copies nothing does not write the tree back" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    const shared = try namesFrom(allocator, 3, "asset/shared-", ".jpg", false);
    defer {
        for (shared) |name| {
            allocator.free(name);
        }
        allocator.free(shared);
    }

    // The target holds everything the source does and more, so the trees differ (the push is not
    // skipped) and yet there is nothing for the push to copy.
    const sourceFiles = try sync_helpers.filesNamed(allocator, shared);
    defer allocator.free(sourceFiles);
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    const targetNames = try std.mem.concat(allocator, []const u8, &.{ shared, &.{"asset/only-at-the-target.jpg"} });
    defer allocator.free(targetNames);
    const targetFiles = try sync_helpers.filesNamed(allocator, targetNames);
    defer allocator.free(targetFiles);
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, targetFiles, &.{});

    const counted = try pushCountingTreeWrites(allocator, io, log, &source, &target);
    defer allocator.destroy(counted);
    defer counted.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 0), counted.treeWrites);
}

//
// The save is meant to happen every hundred files, and it is reached once per leaf, so a count
// resting on a multiple of a hundred saved the whole tree again for every leaf walked and matched
// after it. That is the same megabyte per leaf the zero case was, needing only a hundred copies
// in front of it.
//
test "a run of leaves that copy nothing after the hundredth file does not write the tree again" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    // A hundred files to copy, named so they sort first, and then a long run of leaves the push
    // walks and copies nothing for because their assets are deleted. That is the count resting on
    // a hundred while leaf after leaf goes by, which is what a real library does: a Pixel 6
    // pushing to an origin it shares most of its photos with walked 479 leaves and copied 98.
    // (A real BsonDatabase only takes ids that are hex, so the deleted ids are hex ids that sort after `a-`.)
    const toCopy = try namesFrom(allocator, 100, "asset/a-", ".jpg", true);
    defer {
        for (toCopy) |name| {
            allocator.free(name);
        }
        allocator.free(toCopy);
    }
    const deleted = try namesFrom(allocator, 50, "fe000000-0000-0000-0000-000000000", "", true);
    defer {
        for (deleted) |name| {
            allocator.free(name);
        }
        allocator.free(deleted);
    }
    const deletedPaths = try namesFrom(allocator, 50, "asset/fe000000-0000-0000-0000-000000000", "", true);
    defer {
        for (deletedPaths) |name| {
            allocator.free(name);
        }
        allocator.free(deletedPaths);
    }

    const sourceNames = try std.mem.concat(allocator, []const u8, &.{ toCopy, deletedPaths });
    defer allocator.free(sourceNames);
    const sourceFiles = try sync_helpers.filesNamed(allocator, sourceNames);
    defer allocator.free(sourceFiles);
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, deleted);
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, &.{}, &.{});

    const counted = try pushCountingTreeWrites(allocator, io, log, &source, &target);
    defer allocator.destroy(counted);
    defer counted.deinit(allocator);

    // The hundredth file's save, and the one at the end of the push.
    try std.testing.expectEqual(@as(u32, 2), counted.treeWrites);
}

test "a push that copies files still saves the tree, so an interrupted one does not start again from nothing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    const fileNames = try namesFrom(allocator, 5, "asset/new-", ".jpg", false);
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
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, &.{}, &.{});

    const counted = try pushCountingTreeWrites(allocator, io, log, &source, &target);
    defer allocator.destroy(counted);
    defer counted.deinit(allocator);

    try std.testing.expect(counted.treeWrites >= 1);
    for (fileNames) |fileName| {
        try std.testing.expect(try target.asStorage().fileExists(allocator, io, fileName));
    }
}

//
// Counts the originals a files tree records.
//
fn assetsInTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, store: *MemoryStorage, names: []const []const u8) !u64 {
    var tree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", store.asStorage(), "FTRE")).?;
    defer tree.deinit(allocator);
    var count: u64 = 0;
    for (names) |name| {
        if (try merkle_tree.getItemInfo(&tree, name) != null) {
            count += 1;
        }
    }
    return count;
}

//
// Reads the imported count from the files tree saved in a store.
//
fn savedFilesImported(allocator: std.mem.Allocator, io: std.Io, log: ILog, store: *MemoryStorage) !u64 {
    var tree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", store.asStorage(), "FTRE")).?;
    defer tree.deinit(allocator);
    return getFilesImported(tree.databaseMetadata);
}

//
// A push counts the originals it copies as imported. Its goal is to show that the count survives a
// push cut off part way through: the count saved with the tree matches the originals that tree
// records, and the push that picks up afterwards ends with every original counted once.
//
// Method: the target refuses the second tree write, so the push saves once at its hundredth file
// and then fails at its final save, as a mobile losing its connection does. The saved tree and its
// count are read back, then a second push runs with nothing refused.
//
test "a push cut off part way through keeps its imported count in step with the files it saved" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    // Originals sort before thumbnails, so the save at the hundredth file holds only originals and
    // the thumbnails come after it. Thumbnails are not imports and must not be counted.
    const assets = try namesFrom(allocator, 150, "asset/a-", ".jpg", true);
    defer {
        for (assets) |name| {
            allocator.free(name);
        }
        allocator.free(assets);
    }
    const thumbs = try namesFrom(allocator, 20, "thumb/a-", ".jpg", true);
    defer {
        for (thumbs) |name| {
            allocator.free(name);
        }
        allocator.free(thumbs);
    }
    const sourceNames = try std.mem.concat(allocator, []const u8, &.{ assets, thumbs });
    defer allocator.free(sourceNames);
    const sourceFiles = try sync_helpers.filesNamed(allocator, sourceNames);
    defer allocator.free(sourceFiles);
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var targetStore = MemoryStorage.init(allocator);
    defer targetStore.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, targetStore.asStorage(), dbId, &.{}, &.{});

    var interrupted: SpyStorage = .{
        .allocator = allocator,
        .inner = targetStore.asStorage(),
        .treeWritesAllowed = 1,
    };
    defer interrupted.deinit(allocator);
    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, interrupted.storage());
    defer bsonDatabase.deinit(allocator);
    const interruptedPush = pushFiles(allocator, io, log, source.asStorage(), interrupted.storage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), interrupted.storage()));
    // The retry around the final save gives up and throws, naming the save it was making.
    try std.testing.expectError(error.Thrown, interruptedPush);
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "Failed to save the target merkle tree after a push") != null);

    const savedAssets = try assetsInTree(allocator, io, log, &targetStore, assets);
    try std.testing.expectEqual(@as(u64, 100), savedAssets);
    try std.testing.expectEqual(savedAssets, try savedFilesImported(allocator, io, log, &targetStore));

    const counted = try pushCountingTreeWrites(allocator, io, log, &source, &targetStore);
    defer allocator.destroy(counted);
    defer counted.deinit(allocator);

    try std.testing.expectEqual(@as(u64, 150), try assetsInTree(allocator, io, log, &targetStore, assets));
    try std.testing.expectEqual(@as(u64, 150), try savedFilesImported(allocator, io, log, &targetStore));
}
