//
// Size calculation with file addition.
//

const std = @import("std");
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const merkle_verify = @import("merkle-verify.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;

test "leaf node should have size equal to file length" {
    const allocator = std.testing.allocator;

    const fileSize: u64 = 1024;
    const emptyTree = merkle_tree.createTree(merkle_verify.TEST_TREE_ID);
    var tree = try merkle_tree.addItem(allocator, &emptyTree, try merkle_verify.createSha256HashedItem(allocator, "test.txt", "test content", fileSize));
    defer tree.deinit(allocator);
    try std.testing.expectEqual(fileSize, tree.sort.?.size);
}

test "parent node should have size equal to sum of children" {
    const allocator = std.testing.allocator;

    var tree = merkle_tree.createTree(merkle_verify.TEST_TREE_ID);
    defer tree.deinit(allocator);
    tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, "file1.txt", "content 1", 500));
    tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, "file2.txt", "content 2", 1000));

    try std.testing.expectEqual(@as(u64, 1500), tree.sort.?.size);
    try std.testing.expectEqual(@as(u64, 500), tree.sort.?.left.?.size);
    try std.testing.expectEqual(@as(u64, 1000), tree.sort.?.right.?.size);
}

test "sizes are propagated correctly in a multi-level tree" {
    const allocator = std.testing.allocator;

    var tree = merkle_tree.createTree(merkle_verify.TEST_TREE_ID);
    defer tree.deinit(allocator);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| {
            allocator.free(name);
        }
        names.deinit(allocator);
    }
    const sizes = [_]u64{ 100, 200, 300, 400, 500, 600, 700 };
    for (sizes, 0..) |size, index| {
        const name = try std.fmt.allocPrint(allocator, "file{d}.txt", .{index});
        try names.append(allocator, name);
        const content = try std.fmt.allocPrint(allocator, "content {d}", .{index});
        defer allocator.free(content);
        tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, name, content, size));
    }

    try std.testing.expectEqual(@as(u64, 2800), tree.sort.?.size);
    try std.testing.expectEqual(@as(u64, 1500), tree.sort.?.left.?.size);
    try std.testing.expectEqual(@as(u64, 1300), tree.sort.?.right.?.size);
}

test "size is updated when adding files" {
    const allocator = std.testing.allocator;

    var tree = merkle_tree.createTree(merkle_verify.TEST_TREE_ID);
    defer tree.deinit(allocator);
    try std.testing.expect(tree.sort == null);

    tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, "file1.txt", "content 1", 1000));
    try std.testing.expectEqual(@as(u64, 1000), tree.sort.?.size);

    tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, "file2.txt", "content 2", 2000));
    try std.testing.expectEqual(@as(u64, 3000), tree.sort.?.size);

    tree = try merkle_tree.addItem(allocator, &tree, try merkle_verify.createSha256HashedItem(allocator, "file3.txt", "content 3", 3000));
    try std.testing.expectEqual(@as(u64, 6000), tree.sort.?.size);
}
