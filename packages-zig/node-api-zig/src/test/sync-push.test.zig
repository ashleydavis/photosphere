//
// Tests for what a push refuses, deletes and leaves out: databases that are not related, assets the
// source has deleted, and files a partial target does not keep.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const media_file_database = node_api.media_file_database;
const merkle_tree = merkle_tree_zig.merkle_tree;
const pushFiles = node_api.sync.pushFiles;
const throughTheDatabases = node_api.sync.throughTheDatabases;
const errors = utils.errors;

//
// The id of the test databases.
//
const dbId = "6f1b2c3d-4e5f-4a6b-8c9d-0e1f2a3b4c5d";

//
// The asset the tests delete or copy.
//
const ASSET_ID = "0a1b2c3d-4e5f-4a6b-8c9d-0e1f2a3b4c5d";

//
// Pushes everything the source holds into the target.
//
fn push(allocator: std.mem.Allocator, io: std.Io, log: ILog, source: *MemoryStorage, target: *MemoryStorage) !void {
    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.asStorage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.asStorage(), target.asStorage(), bsonDatabase.database, throughTheDatabases(source.asStorage(), target.asStorage()));
}

//
// Loads the files tree of a storage.
//
fn loadFilesTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: *MemoryStorage) !merkle_tree.IMerkleTree {
    return (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", storage.asStorage(), "FTRE")).?;
}

test "refuses to push between databases that are not related" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{"asset/a.jpg"});
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    const targetFiles = try sync_helpers.filesNamed(allocator, &.{"asset/b.jpg"});
    defer allocator.free(targetFiles);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), "ffffffff-4e5f-4a6b-8c9d-0e1f2a3b4c5d", targetFiles, &.{});

    try std.testing.expectError(error.FatalError, push(allocator, io, log, &source, &target));

    try std.testing.expectEqualStrings("You are trying to sync databases that have different IDs.\n" ++
        "Source database ID: " ++ dbId ++ "\n" ++
        "Target database ID: ffffffff-4e5f-4a6b-8c9d-0e1f2a3b4c5d\n" ++
        "The databases are not related to each other.", errors.lastErrorMessage());
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, "asset/a.jpg"));
}

test "deletes from the target an asset the source has deleted, and counts one fewer import" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const assetPath = "asset/" ++ ASSET_ID;
    const thumbPath = "thumb/" ++ ASSET_ID;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{"asset/kept.jpg"});
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{ASSET_ID});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    const targetFiles = try sync_helpers.filesNamed(allocator, &.{ "asset/kept.jpg", assetPath, thumbPath });
    defer allocator.free(targetFiles);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, targetFiles, &.{});

    try push(allocator, io, log, &source, &target);

    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, assetPath));
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, thumbPath));
    var targetTree = try loadFilesTree(allocator, io, log, &target);
    defer targetTree.deinit(allocator);
    try std.testing.expect((try merkle_tree.getItemInfo(&targetTree, assetPath)) == null);
    // The target was filled with three files, so it counted three imports.
    try std.testing.expectEqual(@as(u64, 2), media_file_database.getFilesImported(targetTree.databaseMetadata));
    const deletedAssetIds = targetTree.databaseMetadata.?.get("deletedAssetIds").?.array;
    try std.testing.expectEqual(@as(usize, 1), deletedAssetIds.len);
    try std.testing.expectEqualStrings(ASSET_ID, deletedAssetIds[0].string);
}

//
// A partial target's tree records every file the origin holds, including the originals it leaves at the
// origin: a partial replica is the origin's whole tree with only the thumbnails and root files stored.
//
test "records the originals a partial target does not keep in its tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const assetPath = "asset/" ++ ASSET_ID;
    const thumbPath = "thumb/" ++ ASSET_ID;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{ "README.md", assetPath, thumbPath });
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, &.{}, &.{});
    var partialTree = try loadFilesTree(allocator, io, log, &target);
    defer partialTree.deinit(allocator);
    try partialTree.databaseMetadata.?.put(allocator, "isPartial", .{ .boolean = true });
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &partialTree, target.asStorage(), "FTRE");

    try push(allocator, io, log, &source, &target);

    // The original stays at the origin, and its entry is in the partial tree all the same.
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, assetPath));
    var targetTree = try loadFilesTree(allocator, io, log, &target);
    defer targetTree.deinit(allocator);
    const targetEntry = try merkle_tree.getItemInfo(&targetTree, assetPath);
    try std.testing.expect(targetEntry != null);
    var sourceTree = try loadFilesTree(allocator, io, log, &source);
    defer sourceTree.deinit(allocator);
    const sourceEntry = (try merkle_tree.getItemInfo(&sourceTree, assetPath)).?;
    try std.testing.expectEqualStrings(sourceEntry.hash, targetEntry.?.hash);
    try std.testing.expectEqual(sourceEntry.length, targetEntry.?.length);
    try std.testing.expectEqual(sourceEntry.lastModified, targetEntry.?.lastModified);
}

//
// A partial target that already holds every thumbnail and root file has nothing to copy, and still records the
// originals it leaves at the origin: the tree is saved for what was recorded, not only for what was copied.
//
test "records an original in a partial target's tree when there is nothing to copy" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const assetPath = "asset/" ++ ASSET_ID;
    const thumbPath = "thumb/" ++ ASSET_ID;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{ "README.md", assetPath, thumbPath });
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    const targetFiles = try sync_helpers.filesNamed(allocator, &.{ "README.md", thumbPath });
    defer allocator.free(targetFiles);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, targetFiles, &.{});
    var partialTree = try loadFilesTree(allocator, io, log, &target);
    defer partialTree.deinit(allocator);
    try partialTree.databaseMetadata.?.put(allocator, "isPartial", .{ .boolean = true });
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &partialTree, target.asStorage(), "FTRE");

    try push(allocator, io, log, &source, &target);

    // Nothing was copied, because the thumbnail and the root file are already at the target.
    try std.testing.expect(try target.asStorage().fileExists(allocator, io, thumbPath));
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, assetPath));
    var targetTree = try loadFilesTree(allocator, io, log, &target);
    defer targetTree.deinit(allocator);
    const targetEntry = (try merkle_tree.getItemInfo(&targetTree, assetPath)).?;
    var sourceTree = try loadFilesTree(allocator, io, log, &source);
    defer sourceTree.deinit(allocator);
    const sourceEntry = (try merkle_tree.getItemInfo(&sourceTree, assetPath)).?;
    try std.testing.expectEqualStrings(sourceEntry.hash, targetEntry.hash);
    try std.testing.expectEqual(sourceEntry.length, targetEntry.length);
    try std.testing.expectEqual(sourceEntry.lastModified, targetEntry.lastModified);
}

//
// A sync into a partial target updates its tree and copies no files at all: the target keeps the origin's whole tree
// and leaves every file at the origin, as a partial replicate does.
//
test "copies no files into a partial target" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    const assetPath = "asset/" ++ ASSET_ID;
    const thumbPath = "thumb/" ++ ASSET_ID;
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{ "README.md", assetPath, thumbPath });
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, &.{}, &.{});
    var partialTree = try loadFilesTree(allocator, io, log, &target);
    defer partialTree.deinit(allocator);
    try partialTree.databaseMetadata.?.put(allocator, "isPartial", .{ .boolean = true });
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &partialTree, target.asStorage(), "FTRE");

    try push(allocator, io, log, &source, &target);

    // No file is copied, the original, the thumbnail and the root file included.
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, assetPath));
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, thumbPath));
    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, "README.md"));
    var targetTree = try loadFilesTree(allocator, io, log, &target);
    defer targetTree.deinit(allocator);
    const targetEntry = (try merkle_tree.getItemInfo(&targetTree, assetPath)).?;
    try std.testing.expect((try merkle_tree.getItemInfo(&targetTree, thumbPath)) != null);
    try std.testing.expect((try merkle_tree.getItemInfo(&targetTree, "README.md")) != null);
    var sourceTree = try loadFilesTree(allocator, io, log, &source);
    defer sourceTree.deinit(allocator);
    const sourceEntry = (try merkle_tree.getItemInfo(&sourceTree, assetPath)).?;
    try std.testing.expectEqual(sourceEntry.length, targetEntry.length);
    try std.testing.expectEqual(sourceEntry.lastModified, targetEntry.lastModified);
}

//
// A root file is recorded in a partial target's tree and left where it is, as every other file is.
//
test "copies a root file nowhere when the target is partial" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    const sourceFiles = try sync_helpers.filesNamed(allocator, &.{"README.md"});
    defer allocator.free(sourceFiles);
    try sync_helpers.fillDatabase(allocator, io, log, source.asStorage(), dbId, sourceFiles, &.{});
    var target = MemoryStorage.init(allocator);
    defer target.deinit(allocator);
    try sync_helpers.fillDatabase(allocator, io, log, target.asStorage(), dbId, &.{}, &.{});
    var partialTree = try loadFilesTree(allocator, io, log, &target);
    defer partialTree.deinit(allocator);
    try partialTree.databaseMetadata.?.put(allocator, "isPartial", .{ .boolean = true });
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &partialTree, target.asStorage(), "FTRE");

    try push(allocator, io, log, &source, &target);

    try std.testing.expect(!try target.asStorage().fileExists(allocator, io, "README.md"));
    var targetTree = try loadFilesTree(allocator, io, log, &target);
    defer targetTree.deinit(allocator);
    const targetEntry = (try merkle_tree.getItemInfo(&targetTree, "README.md")).?;
    var sourceTree = try loadFilesTree(allocator, io, log, &source);
    defer sourceTree.deinit(allocator);
    const sourceEntry = (try merkle_tree.getItemInfo(&sourceTree, "README.md")).?;
    try std.testing.expectEqual(sourceEntry.length, targetEntry.length);
    try std.testing.expectEqual(sourceEntry.lastModified, targetEntry.lastModified);
}
