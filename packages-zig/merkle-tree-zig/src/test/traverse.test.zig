//
// Tests for traverseTreeSync and traverseTreeAsync.
// (The callbacks are blocking functions.)
//

const std = @import("std");
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const merkle_verify = @import("merkle-verify.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const traverse = merkle_tree_zig.traverse;
const errors = @import("utils-zig").errors;
const SortNode = merkle_tree.SortNode;
const buildTree = merkle_verify.buildTree;
const leaf = merkle_verify.leaf;
const node = merkle_verify.node;

//
// Records the nodes a traversal visits and decides when to stop.
//
const Recorder = struct {
    // Allocates the recorded lists.
    allocator: std.mem.Allocator,

    // The minName of every visited node, in visit order.
    visited: std.ArrayList([]const u8) = .empty,

    // The names of the visited leaves.
    leafNames: std.ArrayList([]const u8) = .empty,

    // The nodeCount of every visited node.
    nodeCounts: std.ArrayList(u32) = .empty,

    // When true, returning false for the internal node with nodeCount 3 and minName 'A'.
    stopAtFirstInternal: bool = false,

    // When true, returning false for every leaf.
    stopAtLeaves: bool = false,

    // When set, returning false once this many nodes have been visited.
    limit: ?usize = null,

    // When set, failing with 'Stop here' when this many nodes have been visited.
    failAt: ?usize = null,

    //
    // Frees the recorded lists.
    //
    fn deinit(self: *Recorder) void {
        self.visited.deinit(self.allocator);
        self.leafNames.deinit(self.allocator);
        self.nodeCounts.deinit(self.allocator);
    }

    //
    // Records a node and returns whether to continue into its children.
    //
    fn visit(self: *Recorder, current: *SortNode) !bool {
        try self.visited.append(self.allocator, current.minName);
        try self.nodeCounts.append(self.allocator, current.nodeCount);
        if (self.failAt) |failAt| {
            if (self.visited.items.len == failAt) {
                return errors.throwError("Stop here", .{});
            }
        }
        if (current.name) |name| {
            try self.leafNames.append(self.allocator, name);
            if (self.stopAtLeaves) {
                return false;
            }
        }
        if (self.stopAtFirstInternal and current.nodeCount == 3 and std.mem.eql(u8, current.minName, "A")) {
            return false;
        }
        if (self.limit) |limit| {
            return self.visited.items.len < limit;
        }
        return true;
    }

    //
    // The traverseTreeAsync callback.
    //
    fn asyncCallback(self: *Recorder, _: utils.log.ILog, current: *SortNode) anyerror!bool {
        return self.visit(current);
    }

    //
    // The traverseTreeSync callback.
    //
    fn syncCallback(self: *Recorder, current: *SortNode) anyerror!bool {
        return self.visit(current);
    }
};

//
// Traverses a tree with the async traversal and a recorder.
//
fn traverseAsync(log: utils.log.ILog, root: ?*SortNode, recorder: *Recorder) !void {
    try traverse.traverseTreeAsync(SortNode, root, log, recorder, Recorder.asyncCallback);
}

//
// Traverses a tree with the sync traversal and a recorder.
//
fn traverseSync(root: ?*SortNode, recorder: *Recorder) !void {
    try traverse.traverseTreeSync(SortNode, root, recorder, Recorder.syncCallback);
}

//
// Counts the nodes whose nodeCount is greater than 1.
//
fn countInternalNodes(nodeCounts: []const u32) usize {
    var internalCount: usize = 0;
    for (nodeCounts) |nodeCount| {
        if (nodeCount > 1) {
            internalCount += 1;
        }
    }
    return internalCount;
}

//
// A traverseTreeSync callback that records leaves with children.
//
fn collectInvalidNodes(invalidNodes: *std.ArrayList(*SortNode), current: *SortNode) anyerror!bool {
    if (current.nodeCount == 1 and (current.left != null or current.right != null)) {
        try invalidNodes.append(std.testing.allocator, current); // Leaf shouldn't have children
    }
    return true;
}

test "traverseTreeSync handles undefined node" {
    var recorder: Recorder = .{ .allocator = std.testing.allocator };
    defer recorder.deinit();
    try traverseSync(null, &recorder);
    try std.testing.expectEqual(@as(usize, 0), recorder.visited.items.len);
}

test "traverseTreeSync traverses single leaf node" {
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseSync(sortTree, &recorder);
    try expectNames(&.{"A"}, recorder.visited.items);
}

test "traverseTreeSync traverses two leaf nodes" {
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseSync(sortTree, &recorder);
    try expectNames(&.{ "A", "A", "B" }, recorder.visited.items);
}

test "traverseTreeSync performs pre-order traversal (parent, left, right)" {
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try node(allocator, try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100)), try leaf(allocator, "C", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseSync(sortTree, &recorder);
    try expectNames(&.{ "A", "A", "A", "B", "C" }, recorder.visited.items);
}

test "traverseTreeSync visits all nodes in pre-order for balanced tree" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);

    // Should have 7 nodes total: 1 root + 2 internal + 4 leaves
    try std.testing.expectEqual(@as(usize, 7), recorder.visited.items.len);

    // First node should be root with highest nodeCount
    try std.testing.expect(recorder.nodeCounts.items[0] > recorder.nodeCounts.items[1]);
}

test "traverseTreeSync stops node children when callback returns false" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .stopAtFirstInternal = true };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    try std.testing.expect(recorder.visited.items.len > 2);
    try std.testing.expect(recorder.visited.items.len < 7); // Less than all nodes
}

test "traverseTreeSync stops traversing children of node when it returns false" {
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator, .stopAtFirstInternal = true };
    defer recorder.deinit();
    const sortTree = try buildFourLeafTree(allocator);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseSync(sortTree, &recorder);

    // Should visit: root, left internal (stops), right internal, C, D
    try std.testing.expect(merkle_verify.containsName(recorder.visited.items, "C"));
    try std.testing.expect(merkle_verify.containsName(recorder.visited.items, "D"));

    // Should NOT visit leaf nodes A or B (children of stopped node)
    try expectNames(&.{ "C", "D" }, recorder.leafNames.items);
    try std.testing.expect(!merkle_verify.containsName(recorder.leafNames.items, "A"));
    try std.testing.expect(!merkle_verify.containsName(recorder.leafNames.items, "B"));
}

test "traverseTreeSync continues traversal when callback returns true" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);

    // Should visit all 9 nodes
    try std.testing.expectEqual(@as(usize, 9), recorder.visited.items.len);
}

test "traverseTreeSync prevents children traversal for leaf nodes when returning false" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .stopAtLeaves = true };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);

    // Should still find all leaves
    try expectNames(&.{ "A", "B", "C", "D" }, recorder.leafNames.items);
}

test "traverseTreeSync collects all leaf nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    try expectNames(&.{ "A", "B", "C", "D" }, recorder.leafNames.items);
}

test "traverseTreeSync collects all internal nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    try std.testing.expectEqual(@as(usize, 3), countInternalNodes(recorder.nodeCounts.items)); // 1 root + 2 internal
}

test "traverseTreeSync counts total nodes" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    try std.testing.expectEqual(@as(usize, 9), recorder.visited.items.len); // 5 leaves + 4 internal nodes
}

test "traverseTreeSync verifies all nodes have required properties" {
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    var allValid = true;
    for (recorder.visited.items) |minName| {
        if (minName.len == 0) {
            allValid = false;
        }
    }
    try std.testing.expectEqual(@as(usize, 7), recorder.visited.items.len);
    try std.testing.expect(allValid);
}

test "traverseTreeSync can validate tree structure" {
    var tree = try buildTree(std.testing.allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(std.testing.allocator);
    var invalidNodes: std.ArrayList(*SortNode) = .empty;
    defer invalidNodes.deinit(std.testing.allocator);
    try traverse.traverseTreeSync(SortNode, tree.sort, &invalidNodes, collectInvalidNodes);
    try std.testing.expectEqual(@as(usize, 0), invalidNodes.items.len);
}

test "traverseTreeSync: traverses tree with 100 nodes" {
    const allocator = std.testing.allocator;
    const names = try paddedFileNames(allocator, 100);
    defer freePaddedFileNames(allocator, names);
    var tree = try buildTree(allocator, names);
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);
    try std.testing.expect(recorder.visited.items.len >= 100);
}

test "traverseTreeSync: can limit traversal in large tree" {
    const allocator = std.testing.allocator;
    const names = try paddedFileNames(allocator, 100);
    defer freePaddedFileNames(allocator, names);
    var tree = try buildTree(allocator, names);
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .limit = 50 };
    defer recorder.deinit();
    try traverseSync(tree.sort, &recorder);

    // Should visit fewer nodes than the full tree
    try std.testing.expect(recorder.visited.items.len < 199); // 100 leaves + 99 internal = 199 total
    try std.testing.expect(recorder.visited.items.len > 0);
}

test "traverseTreeSync: handles nodes with only left child" {
    const allocator = std.testing.allocator;
    const leftLeaf = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, leftLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = leftLeaf.size, .minName = "A", .left = leftLeaf };
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(&parent, &recorder);
    try expectNames(&.{ "A", "A" }, recorder.visited.items); // Parent and left child
}

test "traverseTreeSync: handles nodes with only right child" {
    const allocator = std.testing.allocator;
    const rightLeaf = try leaf(allocator, "B", 100);
    defer merkle_verify.freeSortTree(allocator, rightLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = rightLeaf.size, .minName = "B", .right = rightLeaf };
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseSync(&parent, &recorder);
    try expectNames(&.{ "B", "B" }, recorder.visited.items); // Parent and right child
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
// Names like `file_000`.
//
fn paddedFileNames(allocator: std.mem.Allocator, count: usize) ![]const []const u8 {
    const names = try allocator.alloc([]const u8, count);
    for (names, 0..) |*name, index| {
        name.* = try std.fmt.allocPrint(allocator, "file_{d:0>3}", .{index});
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

//
// Builds the tree ((A, B), (C, D)) from leaves.
//
fn buildFourLeafTree(allocator: std.mem.Allocator) !*SortNode {
    return node(
        allocator,
        try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100)),
        try node(allocator, try leaf(allocator, "C", 100), try leaf(allocator, "D", 100)),
    );
}

test "traverseTreeAsync: handles undefined node" {
    const log = utils.mute_log.MuteLog.init();
    var recorder: Recorder = .{ .allocator = std.testing.allocator };
    defer recorder.deinit();
    try traverseAsync(log, null, &recorder);
    try std.testing.expectEqual(@as(usize, 0), recorder.visited.items.len);
}

test "traverseTreeAsync: traverses single leaf node" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseAsync(log, sortTree, &recorder);
    try expectNames(&.{"A"}, recorder.visited.items);
}

test "traverseTreeAsync: traverses two leaf nodes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseAsync(log, sortTree, &recorder);
    try expectNames(&.{ "A", "A", "B" }, recorder.visited.items);
}

test "traverseTreeAsync: performs pre-order traversal (parent, left, right)" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    const sortTree = try node(allocator, try node(allocator, try leaf(allocator, "A", 100), try leaf(allocator, "B", 100)), try leaf(allocator, "C", 100));
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseAsync(log, sortTree, &recorder);
    try expectNames(&.{ "A", "A", "A", "B", "C" }, recorder.visited.items);
}

test "traverseTreeAsync: visits all nodes in pre-order for balanced tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expectEqual(@as(usize, 7), recorder.visited.items.len);
}

test "traverseTreeAsync: waits for async callback to complete" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expectEqual(@as(usize, 5), recorder.visited.items.len);
}

test "traverseTreeAsync: processes nodes sequentially in pre-order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);

    // Should be sequential: 0, 1, 2, 3, 4, 5, 6 (the root first)
    try std.testing.expectEqual(@as(usize, 7), recorder.visited.items.len);
    try std.testing.expectEqual(@as(u32, 7), recorder.nodeCounts.items[0]);
}

test "traverseTreeAsync: can perform async operations in callback" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expectEqual(@as(usize, 5), recorder.visited.items.len);
}

test "traverseTreeAsync: stops node children when callback returns false" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var recorder: Recorder = .{ .allocator = allocator, .stopAtFirstInternal = true };
    defer recorder.deinit();
    const sortTree = try buildFourLeafTree(allocator);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    try traverseAsync(log, sortTree, &recorder);
    try std.testing.expect(merkle_verify.containsName(recorder.visited.items, "C"));
    try std.testing.expect(merkle_verify.containsName(recorder.visited.items, "D"));
    try std.testing.expect(recorder.visited.items.len < 7);
}

test "traverseTreeAsync: stops after async operation returns false" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .stopAtLeaves = true };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try expectNames(&.{ "A", "B", "C", "D" }, recorder.leafNames.items);
}

test "traverseTreeAsync: can conditionally terminate based on async check" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .limit = 4 };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expect(recorder.visited.items.len > 0);
    try std.testing.expect(recorder.visited.items.len <= 7);
}

test "traverseTreeAsync: collects all leaf nodes asynchronously" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try expectNames(&.{ "A", "B", "C", "D" }, recorder.leafNames.items);
}

test "traverseTreeAsync: can perform async filtering" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    var filtered: usize = 0;
    for (recorder.nodeCounts.items) |nodeCount| {
        if (nodeCount > 1) {
            filtered += 1;
        }
    }
    try std.testing.expect(filtered > 0);
}

//
// A traverseTreeAsync callback that always fails.
//
fn failingCallback(context: void, _: utils.log.ILog, current: *SortNode) anyerror!bool {
    _ = context;
    _ = current;
    return errors.throwError("Callback error", .{});
}

test "traverseTreeAsync: propagates errors from async callback" {
    const console_log = utils.mute_log.MuteLog.init();
    var tree = try buildTree(std.testing.allocator, &.{ "A", "B", "C" });
    defer tree.deinit(std.testing.allocator);
    try std.testing.expectError(error.Thrown, traverse.traverseTreeAsync(SortNode, tree.sort, console_log, {}, failingCallback));
    try std.testing.expectEqualStrings("Callback error", errors.lastErrorMessage());
}

test "traverseTreeAsync: stops traversal on error" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D" });
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .failAt = 3 };
    defer recorder.deinit();
    try std.testing.expectError(error.Thrown, traverseAsync(log, tree.sort, &recorder));
    try std.testing.expectEqual(@as(usize, 3), recorder.visited.items.len);
}

test "traverseTreeAsync: traverses tree with 100 nodes asynchronously" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const names = try paddedFileNames(allocator, 100);
    defer freePaddedFileNames(allocator, names);
    var tree = try buildTree(allocator, names);
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expect(recorder.visited.items.len >= 100);
}

test "traverseTreeAsync: can limit traversal in large tree" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const names = try paddedFileNames(allocator, 100);
    defer freePaddedFileNames(allocator, names);
    var tree = try buildTree(allocator, names);
    defer tree.deinit(allocator);
    var recorder: Recorder = .{ .allocator = allocator, .limit = 50 };
    defer recorder.deinit();
    try traverseAsync(log, tree.sort, &recorder);
    try std.testing.expect(recorder.visited.items.len < 199);
    try std.testing.expect(recorder.visited.items.len > 0);
}

test "traverseTreeAsync: handles nodes with only left child" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const leftLeaf = try leaf(allocator, "A", 100);
    defer merkle_verify.freeSortTree(allocator, leftLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = leftLeaf.size, .minName = "A", .left = leftLeaf };
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, &parent, &recorder);
    try expectNames(&.{ "A", "A" }, recorder.visited.items);
}

test "traverseTreeAsync: handles nodes with only right child" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const rightLeaf = try leaf(allocator, "B", 100);
    defer merkle_verify.freeSortTree(allocator, rightLeaf);
    var parent: SortNode = .{ .nodeCount = 2, .leafCount = 1, .size = rightLeaf.size, .minName = "B", .right = rightLeaf };
    var recorder: Recorder = .{ .allocator = allocator };
    defer recorder.deinit();
    try traverseAsync(log, &parent, &recorder);
    try expectNames(&.{ "B", "B" }, recorder.visited.items);
}

test "traverseTreeSync vs traverseTreeAsync: both produce same traversal order" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E" });
    defer tree.deinit(allocator);
    var syncRecorder: Recorder = .{ .allocator = allocator };
    defer syncRecorder.deinit();
    var asyncRecorder: Recorder = .{ .allocator = allocator };
    defer asyncRecorder.deinit();
    try traverseSync(tree.sort, &syncRecorder);
    try traverseAsync(log, tree.sort, &asyncRecorder);
    try expectNames(asyncRecorder.visited.items, syncRecorder.visited.items);
}

test "traverseTreeSync vs traverseTreeAsync: both handle early termination similarly" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;

    // Use a controlled tree structure
    const sortTree = try buildFourLeafTree(allocator);
    defer merkle_verify.freeSortTree(allocator, sortTree);
    var syncRecorder: Recorder = .{ .allocator = allocator, .stopAtFirstInternal = true };
    defer syncRecorder.deinit();
    var asyncRecorder: Recorder = .{ .allocator = allocator, .stopAtFirstInternal = true };
    defer asyncRecorder.deinit();
    try traverseSync(sortTree, &syncRecorder);
    try traverseAsync(log, sortTree, &asyncRecorder);
    try expectNames(asyncRecorder.visited.items, syncRecorder.visited.items);
}

test "traverseTreeSync vs traverseTreeAsync: both collect same nodes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    var tree = try buildTree(allocator, &.{ "A", "B", "C", "D", "E", "F" });
    defer tree.deinit(allocator);
    var syncRecorder: Recorder = .{ .allocator = allocator };
    defer syncRecorder.deinit();
    var asyncRecorder: Recorder = .{ .allocator = allocator };
    defer asyncRecorder.deinit();
    try traverseSync(tree.sort, &syncRecorder);
    try traverseAsync(log, tree.sort, &asyncRecorder);
    try expectNames(asyncRecorder.leafNames.items, syncRecorder.leafNames.items);
}

//
// A traverseTreeAsync callback that keeps the pointer of the log it is given.
//
fn keepLog(given: *?*anyopaque, log: utils.log.ILog, current: *SortNode) anyerror!bool {
    _ = current;
    given.* = log.ptr;
    return true;
}

test "traverseTreeAsync gives the callback the log it is given" {
    var tree = try buildTree(std.testing.allocator, &.{ "A", "B" });
    defer tree.deinit(std.testing.allocator);
    const traversal_log = utils.mute_log.MuteLog.init();
    var given: ?*anyopaque = null;
    try traverse.traverseTreeAsync(SortNode, tree.sort, traversal_log, &given, keepLog);
    try std.testing.expect(given == @as(?*anyopaque, traversal_log.ptr));
}
