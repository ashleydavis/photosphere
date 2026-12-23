//
// Implements a BSON-based database that can store multiple collections of documents.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const collection_zig = @import("collection.zig");
const merkle_tree = @import("merkle-tree.zig");
const merkle_tree_ref = @import("merkle-tree-ref.zig");
const IStorage = storage_zig.storage.IStorage;
const pathJoin = storage_zig.storage_factory.pathJoin;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const BsonCollection = collection_zig.BsonCollection;
const IBsonCollection = collection_zig.IBsonCollection;
const MerkleRef = merkle_tree_ref.MerkleRef;
const errors = utils.errors;

//
// (Zig: IBsonDatabase has a single implementation, so callers use *BsonDatabase directly.)
//
pub const IBsonDatabase = BsonDatabase;

//
// A BSON database.
// Create it with init, which allocates it on the heap, because its collections point back at it.
//
pub const BsonDatabase = struct {

    //
    // Allocates the collections and everything the database keeps (normally an arena).
    //
    allocator: std.mem.Allocator,

    //
    // Caches created collections.
    //
    _collections: std.StringArrayHashMapUnmanaged(*BsonCollection) = .empty,

    //
    // Lazily-created ref for the database-level merkle tree.
    //
    _merkleRef: ?*MerkleRef = null,

    //
    // Aggregate dirty flag: true if any collection is dirty since last commit.
    //
    dirty: bool = false,

    //
    // The storage holding the database files.
    //
    storage: IStorage,

    //
    // The database root in storage.
    //
    bsonDbPath: []const u8,

    //
    // Generates ids for new merkle trees and sort index pages.
    //
    uuidGenerator: IUuidGenerator,

    //
    // Provides the current time to collections.
    //
    timestampProvider: ITimestampProvider,

    //
    // Creates a database.
    //
    pub fn init(allocator: std.mem.Allocator, storage: IStorage, bsonDbPath: []const u8, uuidGenerator: IUuidGenerator, timestampProvider: ITimestampProvider) !*BsonDatabase {
        const database = try allocator.create(BsonDatabase);
        database.* = .{
            .allocator = allocator,
            .storage = storage,
            .bsonDbPath = bsonDbPath,
            .uuidGenerator = uuidGenerator,
            .timestampProvider = timestampProvider,
        };
        return database;
    }

    //
    // Frees the database, its collections and everything they hold in memory. Changes that were not committed are dropped.
    //
    pub fn deinit(self: *BsonDatabase) void {
        const allocator = self.allocator;
        for (self._collections.keys(), self._collections.values()) |name, cachedCollection| {
            allocator.free(name);
            cachedCollection.deinit();
        }
        self._collections.deinit(allocator);
        if (self._merkleRef) |merkleRef| {
            merkleRef.deinit();
            allocator.destroy(merkleRef);
        }
        allocator.destroy(self);
    }

    //
    // Frees every cached collection entry that has no uncommitted changes.
    //
    pub fn flushCaches(self: *BsonDatabase) void {
        for (self._collections.values()) |cachedCollection| {
            cachedCollection.flushCaches();
        }
    }

    //
    // Marks the database as having uncommitted changes.
    //
    fn markDirty(self: *BsonDatabase) void {
        self.dirty = true;
    }

    //
    // The onDirty callback given to collections.
    //
    fn markDirtyCallback(context: *anyopaque) void {
        const self: *BsonDatabase = @ptrCast(@alignCast(context));
        self.markDirty();
    }

    //
    // Clears the dirty flag after a successful commit.
    //
    fn clearDirty(self: *BsonDatabase) void {
        self.dirty = false;
    }

    //
    // Gets the names of all collections in the database.
    // The caller frees the returned slice and each name in it with the database's allocator.
    //
    pub fn collections(self: *BsonDatabase, io: std.Io) ![]const []const u8 {

        var uniqueSet: std.StringArrayHashMapUnmanaged(void) = .empty;
        // The set's backing arrays are freed here; its keys are copies the caller frees.
        defer uniqueSet.deinit(self.allocator);
        errdefer {
            for (uniqueSet.keys()) |name| {
                self.allocator.free(name);
            }
        }

        const collectionsPath = try pathJoin(self.allocator, &.{ self.bsonDbPath, "collections" });
        defer self.allocator.free(collectionsPath);
        if (try self.storage.dirExists(self.allocator, io, collectionsPath)) {
            var next: ?[]const u8 = null;
            // The token is this loop's copy, not the caller's, so an error frees the one it holds.
            errdefer {
                if (next) |token| {
                    self.allocator.free(token);
                }
            }
            while (true) {
                const storageResult = try self.storage.listDirs(self.allocator, io, collectionsPath, 1000, next);
                // The listing owns its names and token, so everything kept is copied before it is freed.
                errdefer storageResult.deinit(self.allocator);
                for (storageResult.names) |name| {
                    if (uniqueSet.contains(name)) {
                        continue;
                    }
                    const copiedName = try self.allocator.dupe(u8, name);
                    errdefer self.allocator.free(copiedName);
                    try uniqueSet.put(self.allocator, copiedName, {});
                }
                const copiedNext: ?[]const u8 = if (storageResult.next) |token| try self.allocator.dupe(u8, token) else null;
                storageResult.deinit(self.allocator);
                if (next) |previousToken| {
                    self.allocator.free(previousToken);
                }
                next = copiedNext;
                // `while (next)`: an empty token ends the listing like a missing one.
                if (!utils.js_string.isTruthy(next)) {
                    break;
                }
            }
            if (next) |lastToken| {
                self.allocator.free(lastToken);
            }
            next = null;
        }

        for (self._collections.keys()) |name| {
            if (uniqueSet.contains(name)) {
                continue;
            }
            const copiedName = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(copiedName);
            try uniqueSet.put(self.allocator, copiedName, {});
        }

        // The set is freed by the defer above, so the caller gets its own slice of the keys it frees.
        return try self.allocator.dupe([]const u8, uniqueSet.keys());
    }

    //
    // Gets a named collection (v6 layout: directory = collections/<name>).
    //
    pub fn collection(self: *BsonDatabase, name: []const u8) !*IBsonCollection {
        if (self._collections.get(name)) |cached| {
            return cached;
        }
        const ownedName = try self.allocator.dupe(u8, name);
        const newCollection = try self.allocator.create(BsonCollection);
        newCollection.* = BsonCollection.init(
            self.allocator,
            ownedName,
            self.bsonDbPath,
            self.storage,
            self.bsonDbPath,
            self.uuidGenerator,
            self.timestampProvider,
            .{ .context = self, .function = markDirtyCallback },
        );
        try self._collections.put(self.allocator, ownedName, newCollection);
        return newCollection;
    }

    //
    // Flushes all pending writes to disk across all collections and updates the database merkle tree.
    // Dirty flags are cleared; the in-memory cache remains populated for fast subsequent reads.
    //
    pub fn commit(self: *BsonDatabase, io: std.Io, log: ILog) !void {
        if (!self.dirty) {
            return;
        }

        for (self._collections.keys(), self._collections.values()) |collName, coll| {
            if (!coll.dirty()) {
                continue;
            }

            try coll.commit(io, log);

            const collMerkleRef = try coll.merkleTree();
            const collMerkle = try collMerkleRef.get(io, log);
            const databaseMerkleRef = try self.merkleTree();
            if (collMerkle != null and collMerkle.?.merkle != null) {
                // The database's leaf keeps this hash, so it owns a copy: the collection's tree frees
                // its own copy of it when it next rebuilds, and a leaf pointing at that would read
                // freed memory on the next rebuild of this tree.
                const leafHash = try self.allocator.dupe(u8, collMerkle.?.merkle.?.hash);
                errdefer self.allocator.free(leafHash);
                try databaseMerkleRef.upsert(io, log, .{
                    .name = collName,
                    .hash = leafHash,
                    .length = collMerkle.?.merkle.?.nodeCount,
                    .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
                    .ownsHash = true,
                });
            }
            else {
                try databaseMerkleRef.remove(io, log, collName);
            }
        }

        const merkleRef = try self.merkleTree();
        try merkleRef.commit(io, log);
        self.clearDirty();
    }

    //
    // Returns the database-level merkle ref, creating it on first use.
    //
    pub fn merkleTree(self: *BsonDatabase) !*MerkleRef {
        if (self._merkleRef == null) {
            const merkleRef = try self.allocator.create(MerkleRef);
            merkleRef.* = MerkleRef.init(self.allocator, self, merkleLoader, merkleSaver, merkleDeleter, merkleCreator);
            self._merkleRef = merkleRef;
        }
        return self._merkleRef.?;
    }

    //
    // The merkle ref loader.
    //
    fn merkleLoader(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog) anyerror!?IMerkleTree {
        const self: *BsonDatabase = @ptrCast(@alignCast(context));
        return try merkle_tree.loadDatabaseMerkleTree(allocator, io, log, self.storage, self.bsonDbPath);
    }

    //
    // The merkle ref saver.
    //
    fn merkleSaver(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, tree: *IMerkleTree) anyerror!void {
        const self: *BsonDatabase = @ptrCast(@alignCast(context));
        return merkle_tree.saveDatabaseMerkleTree(allocator, io, log, self.storage, self.bsonDbPath, tree);
    }

    //
    // The merkle ref deleter.
    //
    fn merkleDeleter(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!void {
        const self: *BsonDatabase = @ptrCast(@alignCast(context));
        return merkle_tree.deleteDatabaseMerkleTree(allocator, io, self.storage, self.bsonDbPath);
    }

    //
    // The merkle ref creator.
    //
    fn merkleCreator(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IMerkleTree {
        const self: *BsonDatabase = @ptrCast(@alignCast(context));
        var tree = merkle_tree_zig.merkle_tree.createTree(try self.uuidGenerator.generate(allocator, io));
        // The generated id belongs to the tree, which frees it when it is destroyed.
        tree.ownsId = true;
        return tree;
    }
};
