//
// Every insertion order produces the same tree.
// (One test checks all of the permutations.)
//

const std = @import("std");
const merkle_tree_zig = @import("merkle-tree-zig");
const merkle_verify = @import("merkle-verify.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const IMerkleTree = merkle_tree.IMerkleTree;

//
// Builds a tree by adding the files in the permutation order and builds its merkle tree.
//
fn createPermutationTree(allocator: std.mem.Allocator, permutation: []const []const u8) !IMerkleTree {
    var tree = try merkle_verify.buildTree(allocator, permutation);
    tree.dirty = false;
    tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort); // Force tree rebuild.
    return tree;
}

test "should produce same tree for permutation 1 [a-b-c-d-e] and N" {
    const allocator = std.testing.allocator;

    const permutations = try merkle_verify.generatePermutations(allocator, &.{ "a", "b", "c", "d", "e" });
    defer merkle_verify.freePermutations(allocator, permutations);
    var comparisonTree = try createPermutationTree(allocator, permutations[0]);
    defer comparisonTree.deinit(allocator);

    // Test that every other permutation produces the same tree as the first permutation.
    for (permutations[1..]) |permutation| {
        var permutationTree = try createPermutationTree(allocator, permutation);
        defer permutationTree.deinit(allocator);
        const root = permutationTree.merkle;
        try std.testing.expect(root != null);
        try std.testing.expectEqualSlices(u8, comparisonTree.merkle.?.hash, root.?.hash);
    }
}
