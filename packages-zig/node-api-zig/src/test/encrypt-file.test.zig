//
// Tests for encryptFile.
//

const std = @import("std");
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const encryption = @import("encryption-zig");
const node_api = @import("node-api-zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const fixture_keys = @import("fixture-keys.zig");
const sync_helpers = @import("sync-test-helpers.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const errors = utils.errors;
const IMerkleTree = merkle_tree.IMerkleTree;
const hashPublicKey = encryption.key_utils.hashPublicKey;
const encryptFile = node_api.encrypt.encryptFile;
const computeHash = node_api.hash.computeHash;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// Stable UUID used for tree construction in tests.
//
const VALID_UUID = "12345678-1234-5678-9abc-123456789abc";

//
// Gets the hash of the public key of the key pair used across all encryptFile tests, loaded from the fixture keys.
//
fn getPublicKeyHash(allocator: std.mem.Allocator) ![]const u8 {
    const encryptKeyPair = try fixture_keys.loadFixtureKeyPair(allocator, std.testing.io);
    defer encryptKeyPair.deinit(allocator);
    const digest = try hashPublicKey(allocator, encryptKeyPair.publicKey);
    return try allocator.dupe(u8, &digest);
}

//
// Returns a deterministic SHA-256 hash derived from a string seed.
//
fn makeHash(allocator: std.mem.Allocator, seed: []const u8) ![]const u8 {
    const digest = try allocator.create([32]u8);
    Sha256.hash(seed, digest, .{});
    return digest;
}

//
// Builds a minimal merkle tree containing the given leaf file names.
//
fn buildTree(allocator: std.mem.Allocator, leafNames: []const []const u8) !IMerkleTree {
    var tree = merkle_tree.createTree(VALID_UUID);
    for (leafNames) |name| {
        tree = try merkle_tree.addItem(allocator, &tree, .{
            .name = name,
            .hash = try makeHash(allocator, name),
            .length = 0,
            .lastModified = std.Io.Clock.real.now(std.testing.io).toMilliseconds(),
            .ownsHash = true,
        });
    }
    tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
    tree.dirty = false;
    return tree;
}

test "encryptFile writes file to writeStorage" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var readStore = MemoryStorage.init(allocator);
    defer readStore.deinit(allocator);
    var writeStore = MemoryStorage.init(allocator);
    defer writeStore.deinit(allocator);
    const readStorage = readStore.asStorage();
    const writeStorage = writeStore.asStorage();
    var tree = try buildTree(allocator, &.{"asset/f1"});
    defer tree.deinit(allocator);
    try readStorage.write(allocator, io, "asset/f1", "application/octet-stream", "hello");

    const publicKeyHash = try getPublicKeyHash(allocator);
    defer allocator.free(publicKeyHash);
    _ = try encryptFile(allocator, io, log, "asset/f1", readStorage, writeStorage, readStorage, publicKeyHash, &tree);

    try std.testing.expect(try writeStorage.fileExists(allocator, io, "asset/f1"));
    const written = try writeStorage.read(allocator, io, log, "asset/f1");
    defer if (written) |content| allocator.free(content);
    try std.testing.expectEqualStrings("hello", written.?);
}

test "encryptFile updates merkle tree entry after writing" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var readStore = MemoryStorage.init(allocator);
    defer readStore.deinit(allocator);
    var writeStore = MemoryStorage.init(allocator);
    defer writeStore.deinit(allocator);
    const readStorage = readStore.asStorage();
    const writeStorage = writeStore.asStorage();
    const content = "update me";
    var contentReader: std.Io.Reader = .fixed(content);
    const contentHash = try computeHash(&contentReader);
    var tree = try buildTree(allocator, &.{});
    defer tree.deinit(allocator);
    tree = try merkle_tree.upsertItem(allocator, &tree, .{
        .name = "asset/f1",
        .hash = try allocator.dupe(u8, &contentHash),
        .length = content.len,
        .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
        .ownsHash = true,
    });
    tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
    tree.dirty = false;
    try readStorage.write(allocator, io, "asset/f1", "application/octet-stream", content);

    const publicKeyHash = try getPublicKeyHash(allocator);
    defer allocator.free(publicKeyHash);
    _ = try encryptFile(allocator, io, log, "asset/f1", readStorage, writeStorage, readStorage, publicKeyHash, &tree);

    const info = try merkle_tree.getItemInfo(&tree, "asset/f1");
    try std.testing.expect(info != null);
    try std.testing.expectEqualSlices(u8, &contentHash, info.?.hash);
}

test "encryptFile does not update merkle tree when file has no existing tree entry" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var readStore = MemoryStorage.init(allocator);
    defer readStore.deinit(allocator);
    var writeStore = MemoryStorage.init(allocator);
    defer writeStore.deinit(allocator);
    const readStorage = readStore.asStorage();
    const writeStorage = writeStore.asStorage();
    // Tree has no entry for "asset/f1"
    var tree = try buildTree(allocator, &.{});
    defer tree.deinit(allocator);
    try readStorage.write(allocator, io, "asset/f1", "application/octet-stream", "no tree entry");

    const publicKeyHash = try getPublicKeyHash(allocator);
    defer allocator.free(publicKeyHash);
    _ = try encryptFile(allocator, io, log, "asset/f1", readStorage, writeStorage, readStorage, publicKeyHash, &tree);

    try std.testing.expect(try writeStorage.fileExists(allocator, io, "asset/f1"));
    try std.testing.expect(try merkle_tree.getItemInfo(&tree, "asset/f1") == null);
}

test "encryptFile does not update merkle tree for .db/ files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var readStore = MemoryStorage.init(allocator);
    defer readStore.deinit(allocator);
    var writeStore = MemoryStorage.init(allocator);
    defer writeStore.deinit(allocator);
    const readStorage = readStore.asStorage();
    const writeStorage = writeStore.asStorage();
    var tree = try buildTree(allocator, &.{});
    defer tree.deinit(allocator);
    try readStorage.write(allocator, io, ".db/something", "application/octet-stream", "db file");

    const publicKeyHash = try getPublicKeyHash(allocator);
    defer allocator.free(publicKeyHash);
    _ = try encryptFile(allocator, io, log, ".db/something", readStorage, writeStorage, readStorage, publicKeyHash, &tree);

    try std.testing.expect(try writeStorage.fileExists(allocator, io, ".db/something"));
    // Tree should be unmodified (no entry for .db/ files)
    const info = try merkle_tree.getItemInfo(&tree, ".db/something");
    try std.testing.expect(info == null);
}

test "encryptFile throws when source file does not exist" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();
    var readStore = MemoryStorage.init(allocator);
    defer readStore.deinit(allocator);
    var writeStore = MemoryStorage.init(allocator);
    defer writeStore.deinit(allocator);
    const readStorage = readStore.asStorage();
    const writeStorage = writeStore.asStorage();
    var tree = try buildTree(allocator, &.{});
    defer tree.deinit(allocator);

    const publicKeyHash = try getPublicKeyHash(allocator);
    defer allocator.free(publicKeyHash);
    try std.testing.expectError(error.Thrown, encryptFile(allocator, io, log, "missing/file.dat", readStorage, writeStorage, readStorage, publicKeyHash, &tree));
    try std.testing.expect(std.mem.indexOf(u8, errors.errorMessage(error.Thrown), "does not exist") != null);
}
