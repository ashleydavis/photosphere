//
// Merkle tree utilities for BSON database.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const json_stable_stringify = @import("json-stable-stringify.zig");
const js_value = @import("js-value.zig");
const shard_zig = @import("shard.zig");
const collection_zig = @import("collection.zig");
const bson = serialization_zig.bson;
const merkle_tree = merkle_tree_zig.merkle_tree;
const IMerkleTree = merkle_tree.IMerkleTree;
const HashedItem = merkle_tree.HashedItem;
const IStorage = storage_zig.storage.IStorage;
const pathJoin = storage_zig.storage_factory.pathJoin;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const IInternalRecord = shard_zig.IInternalRecord;
const BsonCollection = collection_zig.BsonCollection;
const TimestampProvider = utils.timestamp_provider.TimestampProvider;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// Hashes a record and returns a HashedItem.
// (Zig: `io` reads the clock for `new Date()`. The hash is a new 32 byte allocation.)
//
pub fn hashRecord(allocator: std.mem.Allocator, io: std.Io, recordId: []const u8, fields: bson.BsonDocument) !HashedItem {
    const jsonString = try json_stable_stringify.stringifyDocument(allocator, fields);
    defer allocator.free(jsonString);
    const recordHash = try allocator.alloc(u8, Sha256.digest_length);
    Sha256.hash(jsonString, recordHash[0..Sha256.digest_length], .{});
    return .{
        .name = recordId,
        .hash = recordHash,
        .length = js_value.utf16Length(jsonString),
        .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
        .ownsHash = true,
    };
}

//
// Builds a merkle tree for a shard with record hashes as leaves.
// Records are sorted by their _id before being added to the tree.
//
pub fn buildShardMerkleTree(allocator: std.mem.Allocator, io: std.Io, records: []const IInternalRecord, uuidGenerator: IUuidGenerator) !IMerkleTree {

    var merkleTree = merkle_tree.createTree(try uuidGenerator.generate(allocator, io));
    // The generated id belongs to the tree, which frees it when it is destroyed.
    merkleTree.ownsId = true;

    for (records) |record| {
        const hashedItem = try hashRecord(allocator, io, record._id, record.fields);
        merkleTree = try merkle_tree.addItem(allocator, &merkleTree, hashedItem);
    }

    return merkleTree;
}

//
// Saves a shard merkle tree next to the shard file.
//
pub fn saveShardMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8, shardId: []const u8, tree: *IMerkleTree) !void {

    if (tree.dirty) {
        // The rebuild replaces the old merkle nodes. A holder tree with no sort tree frees exactly the nodes and
        // hashes the old merkle tree owns, leaving the sort tree alone.
        const oldMerkle = tree.merkle;
        tree.merkle = null;
        var holder = merkle_tree.createTree("");
        holder.merkle = oldMerkle;
        holder.deinit(allocator);
        tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
        tree.dirty = false;
    }

    const shardFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "shards", shardId });
    const treeFilePath = try std.mem.concat(allocator, u8, &.{ shardFilePath, ".dat" });
    defer allocator.free(shardFilePath);
    defer allocator.free(treeFilePath);
    try merkle_tree.saveTree(allocator, io, log, treeFilePath, tree, storage, "COLT");
}

//
// Deletes a shard merkle tree file.
//
pub fn deleteShardMerkleTree(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8, shardId: []const u8) !void {
    const shardFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "shards", shardId });
    const treeFilePath = try std.mem.concat(allocator, u8, &.{ shardFilePath, ".dat" });
    defer allocator.free(shardFilePath);
    defer allocator.free(treeFilePath);
    try storage.deleteFile(allocator, io, treeFilePath);
}

//
// Loads a shard merkle tree.
//
pub fn loadShardMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8, shardId: []const u8) !?IMerkleTree {
    const shardFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "shards", shardId });
    const treeFilePath = try std.mem.concat(allocator, u8, &.{ shardFilePath, ".dat" });
    defer allocator.free(shardFilePath);
    defer allocator.free(treeFilePath);
    return merkle_tree.loadTree(allocator, io, log, treeFilePath, storage, "COLT");
}

//
// Sort predicate for shard ids: `shardIds.sort(compareNames)`.
//
fn compareNamesLessThan(context: void, leftName: []const u8, rightName: []const u8) bool {
    _ = context;
    return merkle_tree.compareNames(leftName, rightName) < 0;
}

//
// Lists existing shard IDs in a collection.
// The caller frees the returned slice and each name in it with the allocator.
//
pub fn listShards(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8) ![]const []const u8 {
    const shardsDir = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "shards" });
    defer allocator.free(shardsDir);
    var shardIds: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (shardIds.items) |shardId| {
            allocator.free(shardId);
        }
        shardIds.deinit(allocator);
    }
    var next: ?[]const u8 = null;
    // The token is this loop's copy, not the caller's, so an error frees the one it holds.
    errdefer {
        if (next) |token| {
            allocator.free(token);
        }
    }

    while (true) {
        const storageResult = try storage.listFiles(allocator, io, shardsDir, 1000, next);
        // The listing owns its names and token, so everything kept is copied before it is freed.
        errdefer storageResult.deinit(allocator);
        for (storageResult.names) |fileName| {
            if (std.mem.indexOfScalar(u8, fileName, '.') != null) {
                continue;
            }
            const copiedName = try allocator.dupe(u8, fileName);
            errdefer allocator.free(copiedName);
            try shardIds.append(allocator, copiedName);
        }
        const copiedNext: ?[]const u8 = if (storageResult.next) |token| try allocator.dupe(u8, token) else null;
        storageResult.deinit(allocator);
        if (next) |previousToken| {
            allocator.free(previousToken);
        }
        next = copiedNext;
        // `while (next)`: an empty token ends the listing like a missing one.
        if (!utils.js_string.isTruthy(next)) {
            break;
        }
    }
    if (next) |lastToken| {
        allocator.free(lastToken);
    }
    next = null;

    std.mem.sort([]const u8, shardIds.items, {}, compareNamesLessThan);
    return try shardIds.toOwnedSlice(allocator);
}

//
// The onDirty callback given to the collection that buildCollectionMerkleTree reads shards through
// (a no-op). The collection is never written to, so there is nothing to propagate.
//
fn ignoreDirty(context: *anyopaque) void {
    _ = context;
}

//
// Builds a merkle tree for a collection with shard root hashes as leaves.
//
pub fn buildCollectionMerkleTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    storage: IStorage,
    bsonDbPath: []const u8,
    collectionName: []const u8,
    uuidGenerator: IUuidGenerator,
    rebuild: bool,
) !IMerkleTree {

    const shardIds = try listShards(allocator, io, storage, bsonDbPath, collectionName);
    defer {
        for (shardIds) |shardId| {
            allocator.free(shardId);
        }
        allocator.free(shardIds);
    }
    var collectionTree = merkle_tree.createTree(try uuidGenerator.generate(allocator, io));
    // The generated id belongs to the tree, which frees it when it is destroyed.
    collectionTree.ownsId = true;

    for (shardIds) |shardId| {
        const timestampProvider = try allocator.create(TimestampProvider);
        timestampProvider.* = .{};
        const collection = try allocator.create(BsonCollection);
        collection.* = BsonCollection.init(
            allocator,
            collectionName,
            bsonDbPath,
            storage,
            bsonDbPath,
            uuidGenerator,
            timestampProvider.timestampProvider(),
            .{ .context = collection, .function = ignoreDirty },
        );
        const records = try (try collection.shard(shardId)).records(io, log);
        var shardTree: ?IMerkleTree = null;

        if (records.count() == 0) {
            // If the shard is empty, delete the tree file instead of saving it
            try deleteShardMerkleTree(allocator, io, storage, bsonDbPath, collectionName, shardId);
        }
        else if (rebuild) {
            shardTree = try buildShardMerkleTree(allocator, io, records.values(), uuidGenerator);
            try saveShardMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, shardId, &shardTree.?);
        }
        else {
            shardTree = try loadShardMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, shardId);
            if (shardTree == null) {
                // Shard tree doesn't exist, build it.
                shardTree = try buildShardMerkleTree(allocator, io, records.values(), uuidGenerator);
                try saveShardMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, shardId, &shardTree.?);
            }
        }

        if (shardTree != null and shardTree.?.merkle != null) {
            // The parent tree keeps its leaves' name and hash by reference, so it gets its own copies: the name
            // belongs to the shard id list and the hash to the shard tree, both freed below.
            const copiedName = try allocator.dupe(u8, shardId);
            errdefer allocator.free(copiedName);
            const copiedHash = try allocator.dupe(u8, shardTree.?.merkle.?.hash);
            errdefer allocator.free(copiedHash);
            const hashedItem: HashedItem = .{
                .name = copiedName,
                .hash = copiedHash,
                .length = shardTree.?.merkle.?.nodeCount,
                .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
                .ownsName = true,
                .ownsHash = true,
            };
            collectionTree = try merkle_tree.addItem(allocator, &collectionTree, hashedItem);
        }

        // The collection tree keeps copies of the name and hash, so the shard tree can be freed now.
        if (shardTree) |*tree| {
            tree.deinit(allocator);
        }

        // The collection only read this shard, so its cache and records are freed now rather than at the end of the
        // build.
        collection.deinit();
        allocator.destroy(timestampProvider);
    }

    return collectionTree;
}

//
// Saves a collection merkle tree in the collection directory.
//
pub fn saveCollectionMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8, tree: *IMerkleTree) !void {

    if (tree.dirty) {
        // The rebuild replaces the old merkle nodes. A holder tree with no sort tree frees exactly the nodes and
        // hashes the old merkle tree owns, leaving the sort tree alone.
        const oldMerkle = tree.merkle;
        tree.merkle = null;
        var holder = merkle_tree.createTree("");
        holder.merkle = oldMerkle;
        holder.deinit(allocator);
        tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
        tree.dirty = false;
    }

    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "collection.dat" });
    defer allocator.free(treeFilePath);
    try merkle_tree.saveTree(allocator, io, log, treeFilePath, tree, storage, "COLT");
}

//
// Loads a collection merkle tree.
//
pub fn loadCollectionMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8) !?IMerkleTree {
    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "collection.dat" });
    defer allocator.free(treeFilePath);
    return merkle_tree.loadTree(allocator, io, log, treeFilePath, storage, "COLT");
}

//
// Deletes a collection merkle tree file.
//
pub fn deleteCollectionMerkleTree(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8) !void {
    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "collections", collectionName, "collection.dat" });
    defer allocator.free(treeFilePath);
    try storage.deleteFile(allocator, io, treeFilePath);
}

//
// Lists all collections in the database (v6: databaseDir = "collections").
// The caller frees the returned slice and each name in it with the allocator.
//
fn listCollections(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, bsonDbPath: []const u8) ![]const []const u8 {
    var uniqueSet: std.StringArrayHashMapUnmanaged(void) = .empty;
    // The set's backing arrays are freed here; its keys are copies the caller frees.
    defer uniqueSet.deinit(allocator);
    errdefer {
        for (uniqueSet.keys()) |name| {
            allocator.free(name);
        }
    }

    const collectionsPath = try pathJoin(allocator, &.{ bsonDbPath, "collections" });
    defer allocator.free(collectionsPath);
    var next: ?[]const u8 = null;
    // The token is this loop's copy, not the caller's, so an error frees the one it holds.
    errdefer {
        if (next) |token| {
            allocator.free(token);
        }
    }
    while (true) {
        const storageResult = try storage.listDirs(allocator, io, collectionsPath, 1000, next);
        // The listing owns its names and token, so everything kept is copied before it is freed.
        errdefer storageResult.deinit(allocator);
        for (storageResult.names) |name| {
            if (uniqueSet.contains(name)) {
                continue;
            }
            const copiedName = try allocator.dupe(u8, name);
            errdefer allocator.free(copiedName);
            try uniqueSet.put(allocator, copiedName, {});
        }
        const copiedNext: ?[]const u8 = if (storageResult.next) |token| try allocator.dupe(u8, token) else null;
        storageResult.deinit(allocator);
        if (next) |previousToken| {
            allocator.free(previousToken);
        }
        next = copiedNext;
        // `while (next)`: an empty token ends the listing like a missing one.
        if (!utils.js_string.isTruthy(next)) {
            break;
        }
    }
    if (next) |lastToken| {
        allocator.free(lastToken);
    }
    next = null;

    // The set is freed by the defer above, so the caller gets its own slice of the keys it frees.
    return try allocator.dupe([]const u8, uniqueSet.keys());
}

//
// Builds a merkle tree for a database with collection root hashes as leaves.
//
pub fn buildDatabaseMerkleTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    storage: IStorage,
    bsonDbPath: []const u8,
    uuidGenerator: IUuidGenerator,
    preloadedCollectionName: ?[]const u8,
    preloadedCollectionTree: ?IMerkleTree,
    rebuild: bool,
) !IMerkleTree {

    const collections = try listCollections(allocator, io, storage, bsonDbPath);
    // The listing's slice and each name are this function's to free.
    defer {
        for (collections) |collectionName| {
            allocator.free(collectionName);
        }
        allocator.free(collections);
    }

    var databaseTree = merkle_tree.createTree(try uuidGenerator.generate(allocator, io));
    // The generated id belongs to the tree, which frees it when it is destroyed.
    databaseTree.ownsId = true;

    for (collections) |collectionName| {
        var collectionTree: ?IMerkleTree = null;
        // True when this function built or loaded the collection tree, so it frees it below. A preloaded tree
        // belongs to the caller.
        var ownsCollectionTree = false;
        if (preloadedCollectionName != null and std.mem.eql(u8, preloadedCollectionName.?, collectionName)) {
            // Use the pre-loaded collection tree.
            collectionTree = preloadedCollectionTree;
        }
        else if (rebuild) {
            // Rebuild the collection tree.
            collectionTree = try buildCollectionMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, uuidGenerator, rebuild);
            ownsCollectionTree = true;
            if (collectionTree.?.sort == null) {
                // Collection tree is empty, delete it.
                if (collectionTree) |*tree| {
                    tree.deinit(allocator);
                }
                collectionTree = null;
                try deleteCollectionMerkleTree(allocator, io, storage, bsonDbPath, collectionName);
            }
            else {
                try saveCollectionMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, &collectionTree.?);
            }
        }
        else {
            // Load the collection tree.
            collectionTree = try loadCollectionMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName);
            ownsCollectionTree = collectionTree != null;
            if (collectionTree == null) {
                // Collection tree doesn't exist, build it.
                collectionTree = try buildCollectionMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, uuidGenerator, rebuild);
                ownsCollectionTree = true;
                if (collectionTree.?.sort == null) {
                    // Collection tree is empty, delete it.
                    if (collectionTree) |*tree| {
                        tree.deinit(allocator);
                    }
                    collectionTree = null;
                    try deleteCollectionMerkleTree(allocator, io, storage, bsonDbPath, collectionName);
                }
                else {
                    try saveCollectionMerkleTree(allocator, io, log, storage, bsonDbPath, collectionName, &collectionTree.?);
                }
            }
        }

        if (collectionTree != null and collectionTree.?.merkle != null) {
            // The database tree keeps its leaves' name and hash by reference, so it gets its own copies: the name
            // belongs to the collections listing and the hash to the collection tree, both freed below.
            const copiedName = try allocator.dupe(u8, collectionName);
            errdefer allocator.free(copiedName);
            const copiedHash = try allocator.dupe(u8, collectionTree.?.merkle.?.hash);
            errdefer allocator.free(copiedHash);
            const hashedItem: HashedItem = .{
                .name = copiedName,
                .hash = copiedHash,
                .length = collectionTree.?.merkle.?.nodeCount,
                .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
                .ownsName = true,
                .ownsHash = true,
            };
            databaseTree = try merkle_tree.addItem(allocator, &databaseTree, hashedItem);
        }

        // The database tree keeps copies of the name and hash, so a collection tree this function made can be freed
        // now. A preloaded tree belongs to the caller.
        if (ownsCollectionTree) {
            if (collectionTree) |*tree| {
                tree.deinit(allocator);
            }
        }
    }

    return databaseTree;
}

//
// Saves a database merkle tree.
//
pub fn saveDatabaseMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8, tree: *IMerkleTree) !void {

    if (tree.dirty) {
        // The rebuild replaces the old merkle nodes. A holder tree with no sort tree frees exactly the nodes and
        // hashes the old merkle tree owns, leaving the sort tree alone.
        const oldMerkle = tree.merkle;
        tree.merkle = null;
        var holder = merkle_tree.createTree("");
        holder.merkle = oldMerkle;
        holder.deinit(allocator);
        tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
        tree.dirty = false;
    }

    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "db.dat" });
    defer allocator.free(treeFilePath);
    try merkle_tree.saveTree(allocator, io, log, treeFilePath, tree, storage, "BDBT");
}

//
// Loads a database merkle tree. path is the storage prefix under which the tree file is stored.
//
pub fn loadDatabaseMerkleTree(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8) !?IMerkleTree {
    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "db.dat" });
    defer allocator.free(treeFilePath);
    return merkle_tree.loadTree(allocator, io, log, treeFilePath, storage, "BDBT");
}

//
// Deletes a database merkle tree file.
//
pub fn deleteDatabaseMerkleTree(allocator: std.mem.Allocator, io: std.Io, storage: IStorage, bsonDbPath: []const u8) !void {
    const treeFilePath = try pathJoin(allocator, &.{ bsonDbPath, "db.dat" });
    defer allocator.free(treeFilePath);
    try storage.deleteFile(allocator, io, treeFilePath);
}

//
// Gets the root hash for the database from its merkle tree.
// Returns undefined if the database merkle tree doesn't exist or has no root hash.
// The returned hash is an allocation of the caller's, freed with the allocator it was given.
//
pub fn getDatabaseRootHash(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, bsonDbPath: []const u8) !?[]const u8 {
    var tree = try loadDatabaseMerkleTree(allocator, io, log, storage, bsonDbPath) orelse {
        return null;
    };
    defer tree.deinit(allocator);
    const merkle = tree.merkle orelse {
        return null;
    };
    // The tree owns the hash, so the caller gets a copy that outlives it.
    return try allocator.dupe(u8, merkle.hash);
}
