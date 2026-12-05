//
// Tests for iterateNodes and iterateLeaves.
//

const std = @import("std");
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const merkle_verify = @import("merkle-verify.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const SortNode = merkle_tree.SortNode;
const buildTree = merkle_verify.buildTree;
const leaf = merkle_verify.leaf;
const node = merkle_verify.node;

//
// Collects every node iterateLeaves yields.
//
fn allLeaves(allocator: std.mem.Allocator, root: ?*SortNode) ![]const *SortNode {
    var nodes: std.ArrayList(*SortNode) = .empty;
    errdefer nodes.deinit(allocator);
    var iterator = merkle_tree.iterateLeaves(SortNode, allocator, root);
    defer iterator.deinit();
    while (try iterator.next()) |current| {
        try nodes.append(allocator, current);
    }
    return nodes.toOwnedSlice(allocator);
}

//
// Collects every node iterateNodes yields.
//
fn allNodes(allocator: std.mem.Allocator, root: ?*SortNode) ![]const *SortNode {
    var nodes: std.ArrayList(*SortNode) = .empty;
    errdefer nodes.deinit(allocator);
    var iterator = merkle_tree.iterateNodes(SortNode, allocator, root);
    defer iterator.deinit();
    while (try iterator.next()) |current| {
        try nodes.append(allocator, current);
    }
    return nodes.toOwnedSlice(allocator);
}

//
// The names of the nodes that have a name.
//
fn namesOf(allocator: std.mem.Allocator, nodes: []const *SortNode) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    for (nodes) |current| {
        if (current.name) |name| {
            try names.append(allocator, name);
        }
    }
    return names.toOwnedSlice(allocator);
}

//
// Checks two lists of names are equal.
//
fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedName, actualName| {
        try std.testing.expectEqualStrings(expectedName, actualName);
    }
}

//
// Names like `file_000`, with the number padded with zeros to three digits.
//
fn paddedFileNames(allocator: std.mem.Allocator, count: usize, width: usize) ![]const []const u8 {
    const names = try allocator.alloc([]const u8, count);
    for (names, 0..) |*name, index| {
        const digits = try std.fmt.allocPrint(allocator, "{d}", .{index});
        defer allocator.free(digits);
        const padding = try allocator.alloc(u8, width -| digits.len);
        defer allocator.free(padding);
        @memset(padding, '0');
        name.* = try std.mem.concat(allocator, u8, &.{ "file_", padding, digits });
    }
    return names;
}

//
// Frees the names paddedFileNames allocated.
//
fn freePaddedFileNames(allocator: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| {
        allocator.free(name);
    }
    allocator.free(names);
}

test "iterateNodes returns nothing for undefined node" {
    const nodes = try allNodes(std.testing.allocator, null);
    defer std.testing.allocator.free(nodes);
    try std.testing.expectEqual(@as(usize, 0), nodes.len);
}

test "iterateNodes iterates single leaf node" {
    const allocator = std.testing.allocator;
    const sortTree = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    const nodes = try allNodes(allocator, sortTree);
    defer allocator.free(nodes);
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("A", nodes[0].name.?);
    try std.testing.expectEqualStrings("A", nodes[0].contentHash.?);
}

test "iterateNodes iterates two leaf nodes" {
    const allocator = std.testing.allocator;
    const sortTree = try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    const nodes = try allNodes(allocator, sortTree);
    defer allocator.free(nodes);

    // Should return parent node, then left child, then right child
    try std.testing.expectEqual(@as(usize, 3), nodes.len);
    try std.testing.expectEqualStrings("A", nodes[0].minName); // Parent node
    try std.testing.expectEqualStrings("A", nodes[1].name.?); // Left leaf
    try std.testing.expectEqualStrings("B", nodes[2].name.?); // Right leaf
}

test "iterateNodes performs pre-order traversal (parent, left, right)" {
    const allocator = std.testing.allocator;

    // Build tree: ((A, B), C)
    const sortTree = try node(
        allocator,
        try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100)),
        try leaf(allocator, "C", 100),
    );
    defer merkle_verify.freeSortTree(allocator, sortTree);
    const nodes = try allNodes(allocator, sortTree);
    defer allocator.free(nodes);

    // Pre-order: root, left subtree (parent, A, B), right (C)
    try std.testing.expectEqual(@as(usize, 5), nodes.len);

    // First node is root
    try std.testing.expectEqualStrings("A", nodes[0].minName);
    try std.testing.expectEqual(@as(u32, 5), nodes[0].nodeCount);

    // Second node is left child (parent of A and B)
    try std.testing.expectEqualStrings("A", nodes[1].minName);
    try std.testing.expectEqual(@as(u32, 3), nodes[1].nodeCount);

    // Third node is leaf A
    try std.testing.expectEqualStrings("A", nodes[2].name.?);

    // Fourth node is leaf B
    try std.testing.expectEqualStrings("B", nodes[3].name.?);

    // Fifth node is leaf C
    try std.testing.expectEqualStrings("C", nodes[4].name.?);
}

test "iterateNodes visits all nodes in correct order for balanced tree" {
    const allocator = std.testing.allocator;

    // Build tree with 4 leaves: ((A, B), (C, D))
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);

    // Should have 7 nodes total: 1 root + 2 internal + 4 leaves
    try std.testing.expectEqual(@as(usize, 7), nodes.len);

    // Verify all nodes are present
    const leafNames = try namesOf(allocator, nodes);
    defer allocator.free(leafNames);
    try std.testing.expectEqual(@as(usize, 4), leafNames.len);
    try expectNames(&.{ "A", "B", "C", "D" }, leafNames);
}

test "iterateNodes counts all nodes correctly for small tree" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);

    // Tree structure: ((A, B), C) = 5 nodes total
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    try std.testing.expectEqual(@as(usize, 5), nodes.len);
}

test "iterateNodes counts all nodes correctly for power of 2 leaves" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F", "G", "H" });
    defer tree.deinit(allocator);

    // For 8 leaves in a binary tree, we have 15 total nodes (8 leaves + 7 internal)
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    try std.testing.expectEqual(@as(usize, 15), nodes.len);
}

test "iterateNodes counts all nodes correctly for non-power of 2 leaves" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);

    // For 5 leaves, we should have 9 total nodes
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    try std.testing.expectEqual(@as(usize, 9), nodes.len);
}

test "iterateNodes all nodes have valid nodeCount property" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F" });
    defer tree.deinit(allocator);
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    for (nodes) |current| {
        try std.testing.expect(current.nodeCount >= 1);
    }
}

test "iterateNodes all nodes have valid minFileName property" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    for (nodes) |current| {
        try std.testing.expect(current.minName.len > 0);
    }
}

test "iterateNodes leaf nodes have name property" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);

    var leafCount: usize = 0;
    for (nodes) |current| {
        if (current.name != null) {
            leafCount += 1;
            try std.testing.expect(current.contentHash != null);
            try std.testing.expectEqual(@as(u32, 1), current.nodeCount);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), leafCount);
}

test "iterateNodes iterates large tree with 100 nodes" {
    const allocator = std.testing.allocator;
    const fileNames = try paddedFileNames(allocator, 100, 3);
    defer freePaddedFileNames(allocator, fileNames);
    var tree = try buildTree(allocator, fileNames);
    defer tree.deinit(allocator);
    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);

    // Should have all nodes
    try std.testing.expect(nodes.len >= 100);

    // All 100 files should be present
    const names = try namesOf(allocator, nodes);
    defer allocator.free(names);
    try std.testing.expectEqual(@as(usize, 100), names.len);
}

test "iterateNodes can be used in for...of loop" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    var nodeNames: std.ArrayList([]const u8) = .empty;
    defer nodeNames.deinit(allocator);
    var iterator = merkle_tree.iterateNodes(SortNode, allocator, tree.sort);
    defer iterator.deinit();
    while (try iterator.next()) |current| {
        try nodeNames.append(allocator, current.minName);
    }
    try std.testing.expect(nodeNames.items.len > 0);
}

test "iterateNodes can be converted to array multiple times" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    const nodes1 = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes1);
    const nodes2 = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes2);
    try std.testing.expectEqual(nodes1.len, nodes2.len);
}

test "iterateNodes is lazy and does not iterate until consumed" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);

    // Creating the generator should not iterate
    var iterator = merkle_tree.iterateNodes(SortNode, allocator, tree.sort);
    defer iterator.deinit();
    try std.testing.expectEqual(@as(usize, 0), iterator.stack.items.len);

    // Only when we consume it does it iterate
    const firstNode = try iterator.next();
    try std.testing.expect(firstNode != null);
}

test "iterateLeaves returns nothing for undefined node" {
    const leaves = try allLeaves(std.testing.allocator, null);
    defer std.testing.allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 0), leaves.len);
}

test "iterateLeaves iterates single leaf node" {
    const allocator = std.testing.allocator;
    const sortTree = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    const leaves = try allLeaves(allocator, sortTree);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 1), leaves.len);
    try std.testing.expectEqualStrings("A", leaves[0].name.?);
    try std.testing.expectEqualStrings("A", leaves[0].contentHash.?);
}

test "iterateLeaves iterates two leaf nodes" {
    const allocator = std.testing.allocator;
    const sortTree = try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    const leaves = try allLeaves(allocator, sortTree);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{ "A", "B" }, names);
}

test "iterateLeaves only returns leaf nodes, not internal nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 4), leaves.len);
    for (leaves) |current| {
        try std.testing.expect(current.name != null);
        try std.testing.expect(current.contentHash != null);
        try std.testing.expectEqual(@as(u32, 1), current.nodeCount);
    }
}

test "iterateLeaves does not return parent nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const allNodeList = try allNodes(allocator, tree.sort);
    defer allocator.free(allNodeList);
    try std.testing.expect(leaves.len < allNodeList.len);
    try std.testing.expect(leaves.len < tree.sort.?.nodeCount);
    try std.testing.expectEqual(@as(usize, 5), leaves.len);
}

test "iterateLeaves preserves in-order traversal of leaves" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{ "A", "B", "C", "D" }, names);
}

test "iterateLeaves maintains sorted order for unsorted input" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "D", "A", "C", "B", "E" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{ "A", "B", "C", "D", "E" }, names);
}

test "iterateLeaves maintains order with UUID filenames" {
    const allocator = std.testing.allocator;
    const fileNames = [_][]const u8{
        "asset/3e4f1677-dfc1-4efe-be57-6969e0b1c9b6",
        "asset/7b4f6865-26a5-4316-98ba-41e528594ec0",
        "asset/7c86cb29-c6ee-40dc-9d08-a8dc5c5a0dc7",
    };
    var tree = try buildTree(allocator, &fileNames);
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&fileNames, names);
}

test "iterateLeaves counts leaves correctly for power of 2" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F", "G", "H" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 8), leaves.len);
}

test "iterateLeaves counts leaves correctly for non-power of 2" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F", "G" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 7), leaves.len);
}

test "iterateLeaves leaf count matches tree leafCount property" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, tree.sort.?.leafCount), leaves.len);
}

test "iterateLeaves all leaves have contentHash" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    for (leaves) |current| {
        try std.testing.expect(current.contentHash != null);
    }
}

test "iterateLeaves all leaves have name" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    for (leaves) |current| {
        try std.testing.expect(current.name != null);
    }
}

test "iterateLeaves all leaves have nodeCount of 1" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    for (leaves) |current| {
        try std.testing.expectEqual(@as(u32, 1), current.nodeCount);
    }
}

test "iterateLeaves all leaves have leafCount of 1" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    for (leaves) |current| {
        try std.testing.expectEqual(@as(u32, 1), current.leafCount);
    }
}

test "iterateLeaves all leaves have no children" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    for (leaves) |current| {
        try std.testing.expect(current.left == null);
        try std.testing.expect(current.right == null);
    }
}

test "iterateLeaves iterates 100 leaves efficiently" {
    const allocator = std.testing.allocator;
    const fileNames = try paddedFileNames(allocator, 100, 3);
    defer freePaddedFileNames(allocator, fileNames);
    var tree = try buildTree(allocator, fileNames);
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(fileNames, names);
}

test "iterateLeaves iterates 1000 leaves efficiently" {
    const allocator = std.testing.allocator;
    const fileNames = try paddedFileNames(allocator, 1000, 4);
    defer freePaddedFileNames(allocator, fileNames);
    var tree = try buildTree(allocator, fileNames);
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    try std.testing.expectEqual(@as(usize, 1000), leaves.len);
}

test "iterateLeaves can be used in for...of loop" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{ "A", "B", "C" }, names);
}

test "iterateLeaves can be converted to array multiple times" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    const leaves1 = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves1);
    const names1 = try namesOf(allocator, leaves1);
    defer allocator.free(names1);
    const leaves2 = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves2);
    const names2 = try namesOf(allocator, leaves2);
    defer allocator.free(names2);
    try expectNames(names1, names2);
}

test "iterateLeaves is lazy and does not iterate until consumed" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    var iterator = merkle_tree.iterateLeaves(SortNode, allocator, tree.sort);
    defer iterator.deinit();
    try std.testing.expectEqual(@as(usize, 0), iterator.stack.items.len);
    const firstLeaf = try iterator.next();
    try std.testing.expectEqualStrings("A", firstLeaf.?.name.?);
}

test "iterateLeaves can be partially consumed" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    var iterator = merkle_tree.iterateLeaves(SortNode, allocator, tree.sort);
    defer iterator.deinit();

    // Consume first 3 leaves
    try std.testing.expectEqualStrings("A", (try iterator.next()).?.name.?);
    try std.testing.expectEqualStrings("B", (try iterator.next()).?.name.?);
    try std.testing.expectEqualStrings("C", (try iterator.next()).?.name.?);

    // Can still get remaining leaves
    try std.testing.expectEqualStrings("D", (try iterator.next()).?.name.?);
    try std.testing.expectEqualStrings("E", (try iterator.next()).?.name.?);
    try std.testing.expect((try iterator.next()) == null);
}

//
// Collects leaves by manual recursion (like the existing tests).
//
fn collectLeaves(allocator: std.mem.Allocator, leaves: *std.ArrayList(*SortNode), sortNode: ?*SortNode) !void {
    const currentNode = sortNode orelse {
        return;
    };
    if (currentNode.left == null and currentNode.right == null) {
        try leaves.append(allocator, currentNode);
    }
    else {
        try collectLeaves(allocator, leaves, currentNode.left);
        try collectLeaves(allocator, leaves, currentNode.right);
    }
}

test "iterateLeaves produces same results as manual recursive collection" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F" });
    defer tree.deinit(allocator);

    var manualLeaves: std.ArrayList(*SortNode) = .empty;
    defer manualLeaves.deinit(allocator);
    try collectLeaves(allocator, &manualLeaves, tree.sort);
    const iteratorLeaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(iteratorLeaves);
    const manualNames = try namesOf(allocator, manualLeaves.items);
    defer allocator.free(manualNames);
    const iteratorNames = try namesOf(allocator, iteratorLeaves);
    defer allocator.free(iteratorNames);
    try expectNames(manualNames, iteratorNames);
}

test "iterateLeaves handles nodes with only left child" {
    const allocator = std.testing.allocator;
    const leftLeaf = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, leftLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = leftLeaf.size, .minName = "A", .left = leftLeaf };
    const leaves = try allLeaves(allocator, &parent);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{"A"}, names);
}

test "iterateLeaves handles nodes with only right child" {
    const allocator = std.testing.allocator;
    const rightLeaf = try leaf(allocator, "B", 100);
    defer merkle_verify.freeSortTree(allocator, rightLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = rightLeaf.size, .minName = "B", .right = rightLeaf };
    const leaves = try allLeaves(allocator, &parent);
    defer allocator.free(leaves);
    const names = try namesOf(allocator, leaves);
    defer allocator.free(names);
    try expectNames(&.{"B"}, names);
}

test "iterateNodes returns more nodes than iterateLeaves" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);

    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);

    try std.testing.expect(nodes.len > leaves.len);
}

test "all leaves from iterateLeaves are present in iterateNodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);

    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);

    const leafNames = try namesOf(allocator, leaves);
    defer allocator.free(leafNames);
    const nodeNames = try namesOf(allocator, nodes);
    defer allocator.free(nodeNames);
    try expectNames(leafNames, nodeNames);
}

test "difference in count equals number of internal nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F", "G", "H" });
    defer tree.deinit(allocator);

    const nodes = try allNodes(allocator, tree.sort);
    defer allocator.free(nodes);
    const leaves = try allLeaves(allocator, tree.sort);
    defer allocator.free(leaves);

    const internalNodeCount = nodes.len - leaves.len;

    // For a binary tree with n leaves, we have n-1 internal nodes
    // (but this can vary based on tree structure)
    try std.testing.expect(internalNodeCount > 0);
    try std.testing.expect(internalNodeCount < leaves.len);
}
