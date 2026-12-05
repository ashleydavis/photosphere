const std = @import("std");
const merkle_tree_zig = @import("merkle-tree-zig");
const node_api = @import("node-api-zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const IMerkleTree = merkle_tree.IMerkleTree;
const planConsolidation = node_api.consolidate.planConsolidation;

//
// One file to put in a database's merkle tree.
//
const ITreeFile = struct {
    // The path in the database, such as "asset/one".
    name: []const u8,

    // The content hash, as hex.
    hash: []const u8,
};

//
// A merkle tree holding the given files.
//
fn treeOf(allocator: std.mem.Allocator, files: []const ITreeFile) !IMerkleTree {
    var tree = merkle_tree.createTree("test-tree");
    errdefer tree.deinit(allocator);
    for (files) |file| {
        const hash = try allocator.alloc(u8, file.hash.len / 2);
        _ = try std.fmt.hexToBytes(hash, file.hash);
        tree = try merkle_tree.addItem(allocator, &tree, .{
            .name = file.name,
            .hash = hash,
            .length = 100,
            .lastModified = 1767225600000,
            .ownsHash = true,
        });
    }
    return tree;
}

//
// An original with the given asset id and content hash.
//
fn original(comptime assetId: []const u8, hash: []const u8) ITreeFile {
    return .{
        .name = "asset/" ++ assetId,
        .hash = hash,
    };
}

//
// Sorts asset ids.
//
fn sorted(allocator: std.mem.Allocator, assetIds: []const []const u8) ![]const []const u8 {
    const copy = try allocator.dupe([]const u8, assetIds);
    std.mem.sort([]const u8, copy, {}, lessThan);
    return copy;
}

//
// Orders two strings for sorted.
//
fn lessThan(context: void, left: []const u8, right: []const u8) bool {
    _ = context;
    return std.mem.lessThan(u8, left, right);
}

//
// Checks a list of asset ids against the expected one.
//
fn expectIds(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedId, actualId| {
        try std.testing.expectEqualStrings(expectedId, actualId);
    }
}

test "everything is absent from an empty remote" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{ original("one", "aaaa"), original("two", "bbbb") });
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    const absent = try sorted(allocator, plan.absentAssetIds);
    defer allocator.free(absent);
    try expectIds(&.{ "one", "two" }, absent);
    try expectIds(&.{}, plan.presentAssetIds);
}

test "content the remote already holds is not pushed, whatever id it has there" {
    const allocator = std.testing.allocator;

    // The same photo, given a different asset id in each database. The id says nothing about
    // whether the remote has the content; the hash does.
    var local = try treeOf(allocator, &.{original("local-id", "aaaa")});
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{original("remote-id", "aaaa")});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    try expectIds(&.{}, plan.absentAssetIds);
    try expectIds(&.{"local-id"}, plan.presentAssetIds);
}

test "separates what the remote has from what it does not" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{
        original("shared", "aaaa"),
        original("only-here", "bbbb"),
        original("also-only-here", "cccc"),
    });
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{ original("their-copy", "aaaa"), original("only-there", "dddd") });
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    const absent = try sorted(allocator, plan.absentAssetIds);
    defer allocator.free(absent);
    try expectIds(&.{ "also-only-here", "only-here" }, absent);
    try expectIds(&.{"shared"}, plan.presentAssetIds);
}

test "matches hashes regardless of letter case" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{original("one", "AABB")});
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{original("two", "aabb")});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }
    try expectIds(&.{"one"}, plan.presentAssetIds);
}

test "only originals are considered, not thumbnails or display copies" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{
        original("one", "aaaa"),
        .{
            .name = "thumb/one",
            .hash = "1111",
        },
        .{
            .name = "display/one",
            .hash = "2222",
        },
    });
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    try expectIds(&.{"one"}, plan.absentAssetIds);
    try expectIds(&.{}, plan.presentAssetIds);
}

test "a thumbnail on the remote with a matching hash does not count as the original" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{original("one", "aaaa")});
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{.{
        .name = "thumb/other",
        .hash = "aaaa",
    }});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }
    try expectIds(&.{"one"}, plan.absentAssetIds);
}

test "an empty local database has nothing to push" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{});
    defer local.deinit(allocator);
    var remote = try treeOf(allocator, &.{original("theirs", "aaaa")});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    try expectIds(&.{}, plan.absentAssetIds);
    try expectIds(&.{}, plan.presentAssetIds);
}

test "a missing local tree has nothing to push" {
    const allocator = std.testing.allocator;
    var remote = try treeOf(allocator, &.{original("theirs", "aaaa")});
    defer remote.deinit(allocator);

    const plan = try planConsolidation(allocator, null, &remote);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    try expectIds(&.{}, plan.absentAssetIds);
    try expectIds(&.{}, plan.presentAssetIds);
}

test "a missing remote tree means everything is absent" {
    const allocator = std.testing.allocator;
    var local = try treeOf(allocator, &.{original("one", "aaaa")});
    defer local.deinit(allocator);

    const plan = try planConsolidation(allocator, &local, null);
    defer {
        allocator.free(plan.absentAssetIds);
        allocator.free(plan.presentAssetIds);
    }

    try expectIds(&.{"one"}, plan.absentAssetIds);
}
