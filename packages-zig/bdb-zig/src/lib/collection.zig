//
// A collection in a database that stores BSON records in a sharded format.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const sort_index = @import("sort-index.zig");
const updateMetadata = @import("update-metadata.zig").updateMetadata;
const updateFields = @import("update-fields.zig").updateFields;
const merkle_tree = @import("merkle-tree.zig");
const merkle_tree_ref = @import("merkle-tree-ref.zig");
const shard_zig = @import("shard.zig");
const errors = utils.errors;
const IStorage = storage_zig.storage.IStorage;
const IListResult = storage_zig.storage.IListResult;
const pathJoin = storage_zig.storage_factory.pathJoin;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const SortIndex = sort_index.SortIndex;
const SortDirection = sort_index.SortDirection;
const MerkleRef = merkle_tree_ref.MerkleRef;
const BsonShard = shard_zig.BsonShard;
const IInternalRecord = shard_zig.IInternalRecord;
const Md5 = std.crypto.hash.Md5;
const bson = @import("serialization-zig").bson;
const serialization_js_number = @import("serialization-zig").js_number;

//
// A callback that tells the owner of an object that the object became dirty
// (passed to the constructors of the objects that report to a collection or database).
//
pub const DirtyCallback = struct {
    // The object to notify.
    context: *anyopaque,

    // The function to call with the context.
    function: *const fn (context: *anyopaque) void,
};

//
// A record: a document with an `_id`.
// (Zig: a record is the BSON document it is stored as; `_id` is its string field.)
//
pub const IRecord = bson.BsonDocument;

//
// Per-field version metadata: root timestamp plus optional nested field metadata (recursive).
// (Zig: the metadata is the BSON document it is stored as, with an optional `timestamp` number and an optional
// `fields` document of nested metadata documents.)
//
pub const Metadata = bson.BsonDocument;

//
// Convert external IRecord to internal IInternalRecord format
// (Zig: the timestamp is milliseconds since the epoch, or null when there is none.)
//
pub fn toInternal(allocator: std.mem.Allocator, record: IRecord, timestamp: ?i64) !IInternalRecord {
    var fields: bson.BsonDocument = .empty;
    var recordId: []const u8 = "";
    for (record.fields.items) |field| {
        if (std.mem.eql(u8, field.key, "_id")) {
            recordId = field.value.string;
            continue;
        }
        try fields.put(allocator, field.key, field.value);
    }

    // Initialize metadata as ObjectMetadata (records have no timestamp)
    var metadata: bson.BsonDocument = .empty;
    try metadata.put(allocator, "timestamp", if (timestamp) |milliseconds| .{ .number = @floatFromInt(milliseconds) } else .undefined);

    return .{
        ._id = recordId,
        .fields = fields,
        .metadata = metadata,
    };
}

//
// Convert internal IInternalRecord to external IRecord format
//
pub fn toExternal(allocator: std.mem.Allocator, internal: IInternalRecord) !IRecord {
    var record: bson.BsonDocument = .empty;
    try record.put(allocator, "_id", .{ .string = internal._id });
    for (internal.fields.fields.items) |field| {
        try record.put(allocator, field.key, field.value);
    }
    return record;
}

//
// One page of records from getAll plus an optional continuation token for the next shard slice.
//
pub const IGetAllResult = struct {
    //
    // Records returned for this request.
    //
    records: []const IRecord,

    //
    // Opaque token to pass to getAll() to fetch the next page, if any.
    //
    next: ?[]const u8,
};

//
// Number of shard buckets for record distribution (record id hash mod NUM_SHARDS).
//
const NUM_SHARDS = 100;

//
// BSON collection API: CRUD, sort indexes, sharding, and deferred commit/flush.
// (Zig: IBsonCollection has a single implementation, so callers use *BsonCollection directly.)
//
pub const IBsonCollection = BsonCollection;

//
// The field and direction of a sort index.
//
pub const ISortIndexInfo = struct {
    // The indexed field.
    fieldName: []const u8,

    // The sort direction.
    direction: SortDirection,

    // True when fieldName was allocated for the caller, which frees it with the collection's allocator. False when
    // it is a slice into storage the caller does not own.
    ownsFieldName: bool = false,
};

//
// The options of updateOne.
//
pub const IUpdateOptions = struct {
    // Creates the record when it does not exist (null does not upsert).
    upsert: ?bool = null,

    // Unix timestamp in milliseconds for field metadata (null means the current time from the timestamp provider).
    timestamp: ?i64 = null,
};

//
// Iterates all records of a collection shard by shard.
//
pub const RecordIterator = struct {
    // The collection being iterated.
    collection: *BsonCollection,

    // The next shard to load.
    shardId: u32 = 0,

    // The records of the current shard.
    shardRecords: []IInternalRecord = &.{},

    // The index of the next record in the current shard.
    recordIndex: usize = 0,

    //
    // Returns the next record, or null when every shard has been iterated.
    //
    pub fn next(self: *RecordIterator, io: std.Io, log: ILog) !?IInternalRecord {
        while (self.recordIndex >= self.shardRecords.len) {
            if (self.shardId >= NUM_SHARDS) {
                return null;
            }
            const shardName = try std.fmt.allocPrint(self.collection.allocator, "{d}", .{self.shardId});
            defer self.collection.allocator.free(shardName);
            const shard = try self.collection.shard(shardName);
            const recordMap = try shard.records(io, log);
            self.shardRecords = recordMap.values();
            self.recordIndex = 0;
            self.shardId += 1;
        }
        const record = self.shardRecords[self.recordIndex];
        self.recordIndex += 1;
        return record;
    }
};

//
// Iterates the non-empty shards of a collection.
//
pub const ShardIterator = struct {
    // The collection being iterated.
    collection: *BsonCollection,

    // The next shard to load.
    shardId: u32 = 0,

    // The ids of the shards to read; null until the first call to next() lists them.
    shardIdsToRead: ?std.StringHashMapUnmanaged(void) = null,

    //
    // Returns the records of the next shard that has records, or null when every shard has been iterated.
    //
    pub fn next(self: *ShardIterator, io: std.Io, log: ILog) !?[]IInternalRecord {
        const allocator = self.collection.allocator;
        // The listed ids are copies the map owns, so an error ends the iteration and frees them with it.
        errdefer if (self.shardIdsToRead) |*shardIds| {
            var shardIdIterator = shardIds.keyIterator();
            while (shardIdIterator.next()) |shardIdKey| {
                allocator.free(shardIdKey.*);
            }
            shardIds.deinit(allocator);
            self.shardIdsToRead = null;
        };
        if (self.shardIdsToRead == null) {
            // The shards that exist are listed once, rather than reading all NUM_SHARDS of them to find
            // out. A shard file that was never written still costs a storage read to discover, and on a
            // remote store that read is a network round trip: scanning an empty collection cost 100 of
            // them, and building the two sort indexes a new database starts with cost 200.
            //
            // That is what made 41-s3-database-lifecycle fail in CI. Creating a database on S3 from an
            // emulator on QEMU's NAT spent over five minutes on those round trips and was killed before
            // it finished, while the same test takes 24 seconds against a bridged emulator where the
            // host is a fast hop away. One list in place of a hundred reads removes the difference
            // rather than widening the timeout until it fits.
            const shardsPath = try pathJoin(allocator, &.{ self.collection.bsonDbPath, "collections", self.collection.name, "shards" });
            defer allocator.free(shardsPath);
            var shardIdsToRead: std.StringHashMapUnmanaged(void) = .empty;
            // The map owns its keys, so an error before it is handed to the iterator frees them with it.
            errdefer {
                var shardIdIterator = shardIdsToRead.keyIterator();
                while (shardIdIterator.next()) |shardIdKey| {
                    allocator.free(shardIdKey.*);
                }
                shardIdsToRead.deinit(allocator);
            }
            var nextToken: ?[]const u8 = null;
            errdefer if (nextToken) |token| allocator.free(token);
            while (true) {
                const listed: IListResult = try self.collection.storage.listFiles(allocator, io, shardsPath, NUM_SHARDS, nextToken);
                // The listing owns its names and token, so everything kept is copied before it is freed.
                errdefer listed.deinit(allocator);
                for (listed.names) |name| {
                    // A repeated name is already in the map, whose copy the map owns; the listing's copy is not kept.
                    if (shardIdsToRead.contains(name)) {
                        continue;
                    }
                    const copiedName = try allocator.dupe(u8, name);
                    shardIdsToRead.put(allocator, copiedName, {}) catch |err| {
                        allocator.free(copiedName);
                        return err;
                    };
                }
                const listingNext = listed.next;
                const copiedNext: ?[]const u8 = if (listingNext) |token| try allocator.dupe(u8, token) else null;
                listed.deinit(allocator);
                if (nextToken) |previousToken| {
                    allocator.free(previousToken);
                }
                nextToken = copiedNext;
                // `while (next)`: an empty token ends the listing like a missing one.
                if (!utils.js_string.isTruthy(nextToken)) {
                    break;
                }
            }
            if (nextToken) |lastToken| {
                allocator.free(lastToken);
            }
            nextToken = null;

            // Shards already held in memory are included whether or not they have been written yet.
            // Records live in the shard cache from the moment they are inserted until a commit flushes
            // them, so a listing on its own would miss everything written since the last commit.
            for (self.collection.shardCache.keys()) |cachedShardId| {
                if (shardIdsToRead.contains(cachedShardId)) {
                    continue;
                }
                const copiedShardId = try allocator.dupe(u8, cachedShardId);
                shardIdsToRead.put(allocator, copiedShardId, {}) catch |err| {
                    allocator.free(copiedShardId);
                    return err;
                };
            }

            self.shardIdsToRead = shardIdsToRead;
        }

        while (self.shardId < NUM_SHARDS) {
            const shardName = try std.fmt.allocPrint(allocator, "{d}", .{self.shardId});
            defer allocator.free(shardName);
            self.shardId += 1;
            if (!self.shardIdsToRead.?.contains(shardName)) {
                continue;
            }
            const shard = try self.collection.shard(shardName);
            const recordMap = try shard.records(io, log);
            if (recordMap.count() > 0) {
                return recordMap.values();
            }
        }
        // The listed ids were copied, so the map and its keys are freed now that the iteration is over.
        if (self.shardIdsToRead) |*shardIds| {
            var shardIdIterator = shardIds.keyIterator();
            while (shardIdIterator.next()) |shardIdKey| {
                allocator.free(shardIdKey.*);
            }
            shardIds.deinit(allocator);
        }
        self.shardIdsToRead = std.StringHashMapUnmanaged(void).empty;
        return null;
    }
};

//
// Sharded BSON document store: records partitioned into shard files, sort indexes, and merkle trees.
// Writes are buffered until commit(). Everything loaded stays in memory until deinit frees it.
// (Zig: the collection must stay at the same address, because its shards, sort indexes and merkle ref point back
// at it. The database allocates its collections on the heap.)
//
pub const BsonCollection = struct {
    //
    // Allocates the caches and everything the collection keeps (normally an arena).
    //
    allocator: std.mem.Allocator,

    //
    // Collection id.
    //
    name: []const u8,

    //
    // Database root in storage (shard/merkle paths use bsonDbPath/collections/name/...).
    //
    bsonDbPath: []const u8,

    //
    // Backing storage for shard files, merkle files, and sort indexes.
    //
    storage: IStorage,

    //
    // Root passed to sort indexes (indexes/...); usually the same path as bsonDbPath.
    //
    baseDirectory: []const u8,

    //
    // UUID generator for creating unique identifiers.
    //
    uuidGenerator: IUuidGenerator,

    //
    // Timestamp provider for generating timestamps.
    //
    timestampProvider: ITimestampProvider,

    //
    // Cache of sort indexes, keyed by "fieldName_direction".
    // Each sort index lazily loads from disk on first use.
    //
    sortIndexCache: std.StringArrayHashMapUnmanaged(*SortIndex) = .empty,

    // Shard cache; each shard carries a dirty flag until commit (BSON + merkle).
    //
    // Bounded, and least-recently-used first out. A shard holds every record in it, so an unbounded
    // cache holds the whole collection once enough of it has been touched, and a sync's record merge
    // touches every differing shard on both sides. Measured on a Pixel 6 against a database of 8,231
    // photos, an unbounded cache made that merge run out of memory ("Scudo ERROR: internal map failure
    // (error desc=Out of memory)"), thirteen to eighteen minutes in, having pushed nothing.
    shardCache: std.StringArrayHashMapUnmanaged(*BsonShard) = .empty,

    // Lazily-created ref for this collection's merkle tree.
    _merkleRef: ?*MerkleRef = null,

    // Aggregate dirty flag: true if any child is dirty since last commit
    _dirty: bool = false,

    // Callback to notify the database when this collection first becomes dirty.
    onDirtyCallback: DirtyCallback,

    //
    // name: collection id; bsonDbPath: database root in storage (shard/merkle paths use bsonDbPath/collections/name/...).
    // baseDirectory: BSON root passed to sort indexes (usually same as bsonDbPath).
    // onDirty: invoked on first transition to dirty each commit cycle.
    //
    pub fn init(
        allocator: std.mem.Allocator,
        name: []const u8,
        bsonDbPath: []const u8,
        storage: IStorage,
        baseDirectory: []const u8,
        uuidGenerator: IUuidGenerator,
        timestampProvider: ITimestampProvider,
        onDirty: DirtyCallback,
    ) BsonCollection {
        return .{
            .allocator = allocator,
            .name = name,
            .bsonDbPath = bsonDbPath,
            .storage = storage,
            .baseDirectory = baseDirectory,
            .uuidGenerator = uuidGenerator,
            .timestampProvider = timestampProvider,
            .onDirtyCallback = onDirty,
        };
    }

    //
    // Frees the collection, its shards, its sort indexes and its merkle ref.
    //
    pub fn deinit(self: *BsonCollection) void {
        const allocator = self.allocator;
        if (self._merkleRef) |merkleRef| {
            merkleRef.deinit();
            allocator.destroy(merkleRef);
        }
        for (self.sortIndexCache.keys(), self.sortIndexCache.values()) |cacheKey, index| {
            allocator.free(cacheKey);
            index.deinit();
            allocator.destroy(index);
        }
        self.sortIndexCache.deinit(allocator);
        for (self.shardCache.keys(), self.shardCache.values()) |shardId, cachedShard| {
            allocator.free(shardId);
            cachedShard.deinit();
            allocator.destroy(cachedShard);
        }
        self.shardCache.deinit(allocator);
        allocator.destroy(self);
    }

    //
    // Frees every cached sort index leaf page and every cached shard that has no uncommitted changes.
    //
    pub fn flushCaches(self: *BsonCollection) void {
        const allocator = self.allocator;
        for (self.sortIndexCache.values()) |index| {
            index.flushCaches();
        }
        var shardIndex: usize = self.shardCache.count();
        while (shardIndex > 0) {
            shardIndex -= 1;
            const shardId = self.shardCache.keys()[shardIndex];
            const cachedShard = self.shardCache.get(shardId) orelse continue;
            if (cachedShard.dirty()) {
                continue;
            }
            if (self.shardCache.fetchOrderedRemove(shardId)) |removed| {
                allocator.free(removed.key);
                removed.value.deinit();
                allocator.destroy(removed.value);
            }
        }
    }

    //
    // True if this collection has uncommitted changes since the last commit.
    //
    pub fn dirty(self: *const BsonCollection) bool {
        return self._dirty;
    }

    //
    // Sets the dirty flag and fires the onDirty callback on first transition per commit cycle.
    //
    fn markDirty(self: *BsonCollection) void {
        if (!self._dirty) {
            self._dirty = true;
            self.onDirtyCallback.function(self.onDirtyCallback.context);
        }
    }

    //
    // The onDirty callback given to sort indexes.
    //
    fn markDirtyCallback(context: *anyopaque) void {
        const self: *BsonCollection = @ptrCast(@alignCast(context));
        self.markDirty();
    }

    //
    // Clears the dirty flag after a successful commit or drop.
    //
    fn clearDirty(self: *BsonCollection) void {
        self._dirty = false;
    }

    //
    // Returns the sort index for the given field and direction (lazily loaded on first use).
    // The sort index is created once; disk access is deferred until first operation.
    //
    pub fn sortIndex(self: *BsonCollection, fieldName: []const u8, direction: SortDirection) !*SortIndex {
        const cacheKey = try std.mem.concat(self.allocator, u8, &.{ fieldName, "_", @tagName(direction) });
        if (self.sortIndexCache.get(cacheKey)) |cached| {
            self.allocator.free(cacheKey);
            return cached;
        }
        const newSortIndex = try self.allocator.create(SortIndex);
        newSortIndex.* = try SortIndex.init(
            self.allocator,
            self.storage,
            self.baseDirectory,
            self.name,
            fieldName,
            direction,
            self.uuidGenerator,
            null, //todo: Might be good if the data type was passed into sortIndex as well!
            .{ .context = self, .function = markDirtyCallback },
        );

        try self.sortIndexCache.put(self.allocator, cacheKey, newSortIndex);
        return newSortIndex;
    }

    //
    // Adds a record to all existing sort indexes.
    //
    fn addRecordToSortIndexes(self: *BsonCollection, io: std.Io, log: ILog, record: IInternalRecord) !void {
        const indexes = try self.sortIndexes(io);
        defer {
            for (indexes) |indexInfo| {
                if (indexInfo.ownsFieldName) {
                    self.allocator.free(indexInfo.fieldName);
                }
            }
            self.allocator.free(indexes);
        }
        for (indexes) |indexInfo| {
            const index = try self.sortIndex(indexInfo.fieldName, indexInfo.direction);
            try index.addRecord(io, log, record);
        }
    }

    //
    // Updates a record in all sort indexes.
    //
    fn updateRecordInSortIndexes(self: *BsonCollection, io: std.Io, log: ILog, updatedRecord: IInternalRecord, oldRecord: ?IInternalRecord) !void {
        const indexes = try self.sortIndexes(io);
        defer {
            for (indexes) |indexInfo| {
                if (indexInfo.ownsFieldName) {
                    self.allocator.free(indexInfo.fieldName);
                }
            }
            self.allocator.free(indexes);
        }
        for (indexes) |indexInfo| {
            const index = try self.sortIndex(indexInfo.fieldName, indexInfo.direction);
            try index.updateRecord(io, log, updatedRecord, oldRecord);
        }
    }

    //
    // Deletes a record from all existing sort indexes.
    //
    fn deleteRecordFromSortIndexes(self: *BsonCollection, io: std.Io, log: ILog, recordId: []const u8, record: IInternalRecord) !void {
        const indexes = try self.sortIndexes(io);
        defer {
            for (indexes) |indexInfo| {
                if (indexInfo.ownsFieldName) {
                    self.allocator.free(indexInfo.fieldName);
                }
            }
            self.allocator.free(indexes);
        }
        for (indexes) |indexInfo| {
            const index = try self.sortIndex(indexInfo.fieldName, indexInfo.direction);
            try index.deleteRecord(io, log, recordId, record);
        }
    }

    //
    // Returns the collection merkle ref (lazily loads from disk or builds on first use).
    //
    pub fn merkleTree(self: *BsonCollection) !*MerkleRef {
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
        const self: *BsonCollection = @ptrCast(@alignCast(context));
        return try merkle_tree.loadCollectionMerkleTree(allocator, io, log, self.storage, self.bsonDbPath, self.name);
    }

    //
    // The merkle ref saver.
    //
    fn merkleSaver(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, tree: *IMerkleTree) anyerror!void {
        const self: *BsonCollection = @ptrCast(@alignCast(context));
        return merkle_tree.saveCollectionMerkleTree(allocator, io, log, self.storage, self.bsonDbPath, self.name, tree);
    }

    //
    // The merkle ref deleter.
    //
    fn merkleDeleter(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!void {
        const self: *BsonCollection = @ptrCast(@alignCast(context));
        return merkle_tree.deleteCollectionMerkleTree(allocator, io, self.storage, self.bsonDbPath, self.name);
    }

    //
    // The merkle ref creator.
    //
    fn merkleCreator(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IMerkleTree {
        const self: *BsonCollection = @ptrCast(@alignCast(context));
        var tree = merkle_tree_zig.merkle_tree.createTree(try self.uuidGenerator.generate(allocator, io));
        // The generated id belongs to the tree, which frees it when it is destroyed.
        tree.ownsId = true;
        return tree;
    }

    //
    // Returns the shard bucket for shardId (creates a BsonShard once; BSON reads are lazy).
    //
    pub fn shard(self: *BsonCollection, shardId: []const u8) !*BsonShard {
        if (self.shardCache.getEntry(shardId)) |entry| {
            return entry.value_ptr.*;
        }
        const bsonShard = try self.allocator.create(BsonShard);
        const ownedShardId = try self.allocator.dupe(u8, shardId);
        bsonShard.* = BsonShard.init(self.allocator, ownedShardId, self.storage, self.bsonDbPath, self.name, self.uuidGenerator);
        try self.shardCache.put(self.allocator, ownedShardId, bsonShard);
        return bsonShard;
    }

    //
    // Returns the shard id for a record (hash of id mod numShards).
    //
    pub fn getShardId(self: *BsonCollection, recordId: []const u8) ![]const u8 {
        const recordIdBuffer = try shard_zig.recordIdToBuffer(self.allocator, recordId);
        defer self.allocator.free(recordIdBuffer);
        if (recordIdBuffer.len != 16) {
            return errors.throwError("Invalid record ID {s} with length {d}", .{ recordId, recordIdBuffer.len });
        }

        var hash: [Md5.digest_length]u8 = undefined;
        Md5.hash(recordIdBuffer, &hash, .{});
        const decimal = std.mem.readInt(u32, hash[0..4], .big);
        return std.fmt.allocPrint(self.allocator, "{d}", .{decimal % NUM_SHARDS});
    }

    //
    // Insert a new record into the collection.
    // Throws an error if a document with the same ID already exists.
    // The timestamp parameter is null when not given; a record whose `_id` is missing or falsy (undefined, null,
    // false, 0, NaN or an empty string) gets one written into it.
    // An `_id` that is set to anything but a string throws, because the record id is read as a string to find its
    // shard; the error names the type, where the runtime's own message would name the string method it called.
    //
    pub fn insertOne(self: *BsonCollection, io: std.Io, log: ILog, record: *IRecord, timestamp: ?i64) !void {
        const existingId: bson.BsonValue = record.get("_id") orelse .undefined;
        const idIsFalsy = switch (existingId) {
            .undefined, .null => true,
            .boolean => |boolean| !boolean,
            .number, .double => |number| number == 0 or std.math.isNan(number),
            .int32 => |int32| int32 == 0,
            .string => |string| string.len == 0,
            else => false,
        };
        if (idIsFalsy) {
            try record.put(self.allocator, "_id", .{
                .string = try self.uuidGenerator.generate(self.allocator, io),
            });
        }
        else if (existingId != .string) {
            return errors.throwError("Record ID must be a string, not {s}", .{@tagName(existingId)});
        }
        const recordId = record.get("_id").?.string;

        const shardId = try self.getShardId(recordId);
        defer self.allocator.free(shardId);
        const recordShard = try self.shard(shardId);
        if (try recordShard.record(io, log, recordId) != null) {
            return errors.throwError("Document with ID {s} already exists in shard {s}", .{ recordId, shardId });
        }

        const versionTimestamp = timestamp orelse self.timestampProvider.now(io);
        const internalRecord = try toInternal(self.allocator, record.*, versionTimestamp);
        try recordShard.setRecord(io, log, recordId, internalRecord);
        try self.addRecordToSortIndexes(io, log, internalRecord);

        self.markDirty();
    }

    //
    // Gets one record by ID (null when it does not exist).
    //
    pub fn getOne(self: *BsonCollection, io: std.Io, log: ILog, id: []const u8) !?IRecord {
        const shardId = try self.getShardId(id);
        defer self.allocator.free(shardId);
        const recordShard = try self.shard(shardId);

        const record = try recordShard.record(io, log, id) orelse {
            return null; // Record not found
        };

        return try toExternal(self.allocator, record);
    }

    //
    // Iterate all records in the collection without loading all into memory.
    //
    pub fn iterateRecords(self: *BsonCollection) RecordIterator {
        return .{ .collection = self };
    }

    //
    // Iterate each shard in the collection without loading all into memory.
    // Yields only shards that have records.
    //
    pub fn iterateShards(self: *BsonCollection) ShardIterator {
        return .{ .collection = self };
    }

    //
    // Gets one shard's worth of records, starting at the shard the continuation token names (the first shard
    // when there is none), and the token of the shard after it.
    //
    pub fn getAll(self: *BsonCollection, io: std.Io, log: ILog, next: ?[]const u8) !IGetAllResult {
        // (Zig: shardId is a JS number, as parseInt gives it: NaN ends the listing at once, and a negative start
        // walks up through shards that hold nothing.)
        var shardId: f64 = if (utils.js_string.isTruthy(next)) utils.js_number.parseInt(next.?, null) else 0;
        while (shardId < NUM_SHARDS) {
            const shardIdText = try jsNumberToString(self.allocator, shardId);
            defer self.allocator.free(shardIdText);
            const recordShard = try self.shard(shardIdText);
            const records = try recordShard.records(io, log);
            if (records.count() > 0) {
                var externalRecords: std.ArrayList(IRecord) = .empty;
                for (records.values()) |internal| {
                    try externalRecords.append(self.allocator, try toExternal(self.allocator, internal));
                }
                return .{
                    .records = try externalRecords.toOwnedSlice(self.allocator),
                    .next = try jsNumberToString(self.allocator, shardId + 1),
                };
            }

            shardId += 1;
        }

        return .{
            .records = &.{},
            .next = null,
        }; // No more records
    }

    //
    // Updates a record.
    // An `_id` among the updates is left out, because the record already holds its id.
    //
    pub fn updateOne(self: *BsonCollection, io: std.Io, log: ILog, id: []const u8, updates: bson.BsonDocument, options: IUpdateOptions) !bool {
        const shardId = try self.getShardId(id);
        defer self.allocator.free(shardId);
        const recordShard = try self.shard(shardId);

        var existingRecord = try recordShard.record(io, log, id);

        if (!(options.upsert orelse false)) {
            //
            // If not upserting, the record must exist.
            //
            if (existingRecord == null) {
                return false; // Record not found.
            }
        }

        if (existingRecord == null) {
            // Creating new record via upsert.
            existingRecord = .{
                ._id = id,
                .fields = .empty,
                .metadata = .empty,
            };
        }

        //
        // Updates the record fields.
        //

        var fieldUpdates: bson.BsonDocument = .empty;
        defer fieldUpdates.deinitFields(self.allocator);
        for (updates.fields.items) |field| {
            if (!std.mem.eql(u8, field.key, "_id")) {
                try fieldUpdates.put(self.allocator, field.key, field.value);
            }
        }

        const timestamp = options.timestamp orelse self.timestampProvider.now(io);
        const updatedRecord: IInternalRecord = .{
            ._id = id,
            .fields = (try updateFields(self.allocator, .{ .document = existingRecord.?.fields }, .{ .document = fieldUpdates })).document,
            .metadata = try updateMetadata(self.allocator, .{ .document = existingRecord.?.fields }, .{ .document = fieldUpdates }, existingRecord.?.metadata, @floatFromInt(timestamp)),
            // With nothing to update the two calls hand back the existing documents, which the retired record owns.
            .ownsDocumentArrays = fieldUpdates.count() > 0,
            // updateFields builds an owned fields tree unless there is nothing to update.
            .ownsFieldsTree = fieldUpdates.count() > 0,
            // updateMetadata builds an owned metadata tree unless there is nothing to update, where it hands back the
            // existing metadata the retired record still owns.
            .ownsMetadataTree = fieldUpdates.count() > 0,
        };

        // The sort indexes read the old record, so they are updated before setRecord frees it.
        try self.updateRecordInSortIndexes(io, log, updatedRecord, existingRecord);
        try recordShard.setRecord(io, log, id, updatedRecord);

        self.markDirty();

        return true;
    }

    //
    // Sets an internal record directly, preserving all timestamps and metadata.
    // This is useful for sync operations where timestamps must be preserved exactly.
    // Always upserts (creates if doesn't exist, updates if it does).
    //
    pub fn setInternalRecord(self: *BsonCollection, io: std.Io, log: ILog, record: IInternalRecord) !void {
        const shardId = try self.getShardId(record._id);
        defer self.allocator.free(shardId);
        const recordShard = try self.shard(shardId);

        const existingRecord = try recordShard.record(io, log, record._id);

        // The sort indexes read the old record, so they are updated before setRecord frees it.
        try self.updateRecordInSortIndexes(io, log, record, existingRecord);
        // Set the record directly with all its metadata preserved
        try recordShard.setRecord(io, log, record._id, record);

        self.markDirty();
    }

    //
    // Deletes a record.
    //
    pub fn deleteOne(self: *BsonCollection, io: std.Io, log: ILog, recordId: []const u8) !bool {
        const shardId = try self.getShardId(recordId);
        defer self.allocator.free(shardId);
        const recordShard = try self.shard(shardId);

        //
        // Find the record to delete.
        //
        const existingRecord = try recordShard.record(io, log, recordId) orelse {
            return false; // Record not found
        };

        //
        // Delete the record from the sort indexes while the shard still owns it, then from the shard, which frees it.
        //
        try self.deleteRecordFromSortIndexes(io, log, recordId, existingRecord);
        try recordShard.deleteRecord(io, log, recordId);
        self.markDirty();

        return true;
    }

    //
    // Returns the field name and direction of a sort index directory named "fieldname_direction"
    // or null when the name does not match.
    //
    fn parseSortIndexDirectory(directoryName: []const u8) ?ISortIndexInfo {
        if (std.mem.endsWith(u8, directoryName, "_asc") and directoryName.len > "_asc".len) {
            return .{ .fieldName = directoryName[0 .. directoryName.len - "_asc".len], .direction = .asc };
        }
        if (std.mem.endsWith(u8, directoryName, "_desc") and directoryName.len > "_desc".len) {
            return .{ .fieldName = directoryName[0 .. directoryName.len - "_desc".len], .direction = .desc };
        }
        return null;
    }

    //
    // List all sort indexes for this collection.
    // The caller frees the returned slice with the collection's allocator, and each field name whose ownsFieldName is
    // set with the same allocator.
    //
    pub fn sortIndexes(self: *BsonCollection, io: std.Io) ![]ISortIndexInfo {
        const collectionIndexPath = try storage_zig.storage_factory.pathJoin(self.allocator, &.{ self.baseDirectory, "indexes", self.name });
        defer self.allocator.free(collectionIndexPath);

        if (!try self.storage.dirExists(self.allocator, io, collectionIndexPath)) {
            return &.{};
        }

        const result = try self.storage.listDirs(self.allocator, io, collectionIndexPath, 1000, null);
        // A storage that frees the listing with it owns the names; a field name taken from one is copied below.
        defer result.deinit(self.allocator);
        const directories = result.names;

        var indexes: std.ArrayList(ISortIndexInfo) = .empty;
        errdefer {
            for (indexes.items) |indexInfo| {
                if (indexInfo.ownsFieldName) {
                    self.allocator.free(indexInfo.fieldName);
                }
            }
            indexes.deinit(self.allocator);
        }

        for (directories) |directory| {
            // Parse the directory name, which should be in format "fieldname_direction"
            if (parseSortIndexDirectory(directory)) |indexInfo| {
                // A name from a listing the storage frees must be copied. One from a listing the storage keeps stays
                // valid for as long as the storage does, so it is borrowed.
                if (result.ownsNames) {
                    const ownedFieldName = try self.allocator.dupe(u8, indexInfo.fieldName);
                    errdefer self.allocator.free(ownedFieldName);
                    try indexes.append(self.allocator, .{
                        .fieldName = ownedFieldName,
                        .direction = indexInfo.direction,
                        .ownsFieldName = true,
                    });
                }
                else {
                    try indexes.append(self.allocator, .{
                        .fieldName = indexInfo.fieldName,
                        .direction = indexInfo.direction,
                        .ownsFieldName = false,
                    });
                }
            }
        }

        return try indexes.toOwnedSlice(self.allocator);
    }

    //
    // Flushes all pending writes to disk: dirty shards, merkle trees, and sort index pages.
    // Dirty flags are cleared; the in-memory cache remains populated for fast subsequent reads.
    // Returns the current collection merkle tree for the database to incorporate.
    //
    pub fn commit(self: *BsonCollection, io: std.Io, log: ILog) !void {

        for (self.shardCache.keys(), self.shardCache.values()) |shardId, cachedShard| {
            if (!cachedShard.dirty()) {
                continue;
            }

            try cachedShard.commit(io, log);

            const shardMerkleRef = try cachedShard.merkleTree();
            const shardTree = try shardMerkleRef.get(io, log);
            const collectionMerkleRef = try self.merkleTree();
            if (shardTree != null and shardTree.?.merkle != null) {
                // The collection's leaf keeps this hash, so it owns a copy: the shard's tree frees its
                // own copy of it when it next rebuilds, and a leaf pointing at that would read freed
                // memory on the next rebuild of this tree.
                const leafHash = try self.allocator.dupe(u8, shardTree.?.merkle.?.hash);
                errdefer self.allocator.free(leafHash);
                // A new leaf owns a copy of the shard's name, because flushCaches frees the cache's copy while this tree is
                // still in use. A leaf the tree already holds keeps the name it has.
                const collectionTree = try collectionMerkleRef.get(io, log);
                const isNewLeaf = collectionTree == null or merkle_tree_zig.merkle_tree.findItemInTree(collectionTree.?.sort, shardId) == null;
                var leafName = shardId;
                if (isNewLeaf) {
                    leafName = try self.allocator.dupe(u8, shardId);
                }
                errdefer if (isNewLeaf) {
                    self.allocator.free(leafName);
                };
                try collectionMerkleRef.upsert(io, log, .{
                    .name = leafName,
                    .hash = leafHash,
                    .length = shardTree.?.merkle.?.nodeCount,
                    .lastModified = std.Io.Clock.real.now(io).toMilliseconds(),
                    .ownsName = isNewLeaf,
                    .ownsHash = true,
                });
            }
            else {
                try collectionMerkleRef.remove(io, log, shardId);
            }
        }

        for (self.sortIndexCache.values()) |cachedSortIndex| {
            try cachedSortIndex.commit(io, log);
        }

        const merkleRef = try self.merkleTree();
        try merkleRef.commit(io, log);

        self.clearDirty();
    }
};

//
// Formats a number like `String(number)`.
//
fn jsNumberToString(allocator: std.mem.Allocator, number: f64) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try serialization_js_number.writeNumber(&output.writer, number);
    return output.toOwnedSlice();
}
