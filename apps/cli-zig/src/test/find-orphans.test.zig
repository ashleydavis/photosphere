const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const cli = @import("cli-zig");
const node_api = @import("node-api-zig");
const storage_zig = @import("storage-zig");
const helpers = @import("test-helpers.zig");
const findOrphans = cli.find_orphans.findOrphans;

//
// Writes a file of one byte, making its directory.
//
fn writeStray(allocator: std.mem.Allocator, db: []const u8, fileName: []const u8) !void {
    const filePath = try std.fs.path.join(allocator, &.{ db, fileName });
    defer allocator.free(filePath);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(filePath).?);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = filePath,
        .data = "x",
    });
}

test "findOrphans lists the files that are not in the merkle tree, skipping .db, metadata and .DS_Store" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try helpers.makeTempDir(allocator, "find-orphans");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", db);
    try writeStray(allocator, db, "asset/orphan-1");
    try writeStray(allocator, db, ".db/stray");
    try writeStray(allocator, db, "metadata/stray");
    try writeStray(allocator, db, ".DS_Store");
    try writeStray(allocator, db, "other/file");

    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", db, null, null);
    defer created.deinit(allocator);
    var merkleTree = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer merkleTree.deinit(allocator);
    const orphans = try findOrphans(allocator, io, log, created.storage, &merkleTree);
    defer {
        for (orphans) |orphan| {
            allocator.free(orphan);
        }
        allocator.free(orphans);
    }

    try std.testing.expectEqual(@as(usize, 2), orphans.len);
    try std.testing.expectEqualStrings("asset/orphan-1", orphans[0]);
    try std.testing.expectEqualStrings("other/file", orphans[1]);
}

test "findOrphans finds nothing in a database without strays" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const root = try helpers.makeTempDir(allocator, "find-orphans-none");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const db = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(db);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", db);

    var created = try storage_zig.storage_factory.createStorage(allocator, io, "", db, null, null);
    defer created.deinit(allocator);
    var merkleTree = (try node_api.tree.loadMerkleTree(allocator, io, log, created.storage)).?;
    defer merkleTree.deinit(allocator);
    const orphans = try findOrphans(allocator, io, log, created.storage, &merkleTree);
    defer {
        for (orphans) |orphan| {
            allocator.free(orphan);
        }
        allocator.free(orphans);
    }

    try std.testing.expectEqual(@as(usize, 0), orphans.len);
}
