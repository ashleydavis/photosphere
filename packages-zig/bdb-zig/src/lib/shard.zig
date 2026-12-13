const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const merkle_tree = @import("merkle-tree.zig");
const merkle_tree_ref = @import("merkle-tree-ref.zig");
const locale_compare = @import("locale-compare.zig");
const errors = utils.errors;
const serialization = serialization_zig.serialization;
const bson = serialization_zig.bson;
const ISerializer = serialization.ISerializer;
const IDeserializer = serialization.IDeserializer;
const IStorage = storage_zig.storage.IStorage;
const pathJoin = storage_zig.storage_factory.pathJoin;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const MerkleRef = merkle_tree_ref.MerkleRef;

//
// On-disk shard file format (SHAR).
//
const SHARD_FILE_VERSION = 2;

//
// Internal record structure with fields separated into a subobject.
// Used internally for storage, but converted to/from IRecord at API boundaries.
//
pub const IInternalRecord = struct {
    //
    // The record id (UUID string).
    //
    _id: []const u8,

    //
    // Payload fields (everything except id and metadata envelope).
    //
    fields: bson.BsonDocument,

    //
    // Field-level timestamps and tombstones for merge/sync.
    // (Zig: the Metadata object is kept as the BSON document it is stored as.)
    //
    metadata: bson.BsonDocument,

    //
    // True when the id and the documents came from a deserialized shard file, so this record owns them. A record built
    // from an in-memory document borrows the values, and only its document arrays are freed.
    //
    ownsAllocations: bool = false,

    //
    // True when this record frees the document arrays even though it does not own the values in them. A record copied
    // from another shard shares both the values and the arrays with that shard, and frees neither.
    //
    ownsDocumentArrays: bool = true,

    //
    // True when this record owns the whole metadata document tree, so deinit frees it recursively. A record updateOne
    // built owns the metadata tree it made, whose field names stay borrowed; a record built from a document frees only
    // its top-level metadata array.
    //
    ownsMetadataTree: bool = false,

    //
    // True when this record frees its metadata document at all. A record whose metadata is the document of the record it
    // replaced borrows it, and that replaced record, retired until the shard is freed, frees it instead.
    //
    ownsMetadata: bool = true,

    //
    // True when this record owns the whole fields document tree, so deinit frees it recursively. The record updateOne
    // builds owns the fields tree it made, whose field names stay borrowed; a record built from a document frees only
    // its top-level fields array.
    //
    ownsFieldsTree: bool = false,
};

//
// Decodes a record id like `Buffer.from(id.replace(/-/g, ''), 'hex')`: dashes are removed, then pairs of hex digits are
// decoded until the first pair that is not hex (Node truncates there instead of failing).
//
pub fn recordIdToBuffer(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    var hexDigits: std.ArrayList(u8) = .empty;
    defer hexDigits.deinit(allocator);
    for (id) |character| {
        if (character != '-') {
            try hexDigits.append(allocator, character);
        }
    }
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var index: usize = 0;
    while (index + 1 < hexDigits.items.len) : (index += 2) {
        const high = std.fmt.charToDigit(hexDigits.items[index], 16) catch {
            break;
        };
        const low = std.fmt.charToDigit(hexDigits.items[index + 1], 16) catch {
            break;
        };
        try bytes.append(allocator, high * 16 + low);
    }
    return try bytes.toOwnedSlice(allocator);
}

//
// Normalizes a record id to the map key used within shards (32-char hex, no dashes).
//
pub fn getRecordKey(allocator: std.mem.Allocator, id: []const u8) ![]const u8 {
    const idBuffer = try recordIdToBuffer(allocator, id);
    defer allocator.free(idBuffer);
    if (idBuffer.len != 16) {
        return errors.throwError("Invalid record ID {s} with length {d}", .{ id, idBuffer.len });
    }
    const hex = std.fmt.bytesToHex(idBuffer[0..16].*, .lower);
    return allocator.dupe(u8, &hex);
}

//
// One bucket of records within a collection.
// (Zig: IShard has a single implementation, so callers use *BsonShard directly.)
//
pub const IShard = BsonShard;

//
// The records of a shard keyed by normalized id, in insertion order like a JS Map.
//
pub const RecordMap = std.StringArrayHashMapUnmanaged(IInternalRecord);

//
// Mutable shard instance held in the collection shard cache.
// (Zig: the shard must stay at the same address once merkleTree() has been called, because its merkle ref points
// back at it. The collection allocates its shards on the heap.)
//
pub const BsonShard = struct {

    //
    // Allocates the records, the merkle tree and everything else the shard keeps (normally an arena).
    //
    allocator: std.mem.Allocator,

    //
    // Set to true when the shard is changed and must eventually be written to storage.
    //
    _dirty: bool = false,

    //
    // In-memory records; undefined until load() or the first setRecord().
    //
    _records: ?RecordMap = null,

    //
    // Records that a setRecord replaced. A record built by updateOne shares the unchanged field values with the record
    // it replaced, so the replaced record stays alive here until the shard is freed.
    //
    _retired: std.ArrayList(IInternalRecord) = .empty,

    //
    // Lazily-created ref for this shard's merkle tree.
    //
    _merkleRef: ?*MerkleRef = null,

    //
    // The id of the shard (the shard file name).
    //
    shardId: []const u8,

    //
    // The storage holding the shard files.
    //
    storage: IStorage,

    //
    // The database root in storage.
    //
    bsonDbPath: []const u8,

    //
    // The collection the shard belongs to.
    //
    collectionName: []const u8,

    //
    // Generates ids for new merkle trees.
    //
    uuidGenerator: IUuidGenerator,

    //
    // Creates a shard.
    //
    pub fn init(allocator: std.mem.Allocator, shardId: []const u8, storage: IStorage, bsonDbPath: []const u8, collectionName: []const u8, uuidGenerator: IUuidGenerator) BsonShard {
        return .{
            .allocator = allocator,
            .shardId = shardId,
            .storage = storage,
            .bsonDbPath = bsonDbPath,
            .collectionName = collectionName,
            .uuidGenerator = uuidGenerator,
        };
    }

    //
    // Frees the records and the merkle tree the shard holds. The shard id belongs to the collection that made the shard.
    //
    pub fn deinit(self: *BsonShard) void {
        const allocator = self.allocator;
        if (self._merkleRef) |merkleRef| {
            merkleRef.deinit();
            allocator.destroy(merkleRef);
        }
        if (self._records) |*recordMap| {
            var entryIterator = recordMap.iterator();
            while (entryIterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                const storedRecord = entry.value_ptr;
                // Everything when the record came from a shard file, and only the document arrays when it was
                // built from an in-memory document whose values belong to the caller.
                if (storedRecord.ownsAllocations) {
                    allocator.free(storedRecord._id);
                    storedRecord.fields.deinit(allocator);
                    if (storedRecord.ownsMetadata) {
                        storedRecord.metadata.deinit(allocator);
                    }
                }
                else if (storedRecord.ownsDocumentArrays) {
                    if (storedRecord.ownsFieldsTree) {
                        storedRecord.fields.deinit(allocator);
                    }
                    else {
                        storedRecord.fields.fields.deinit(allocator);
                    }
                    if (storedRecord.ownsMetadata) {
                        if (storedRecord.ownsMetadataTree) {
                            storedRecord.metadata.deinit(allocator);
                        }
                        else {
                            storedRecord.metadata.fields.deinit(allocator);
                        }
                    }
                }
            }
            recordMap.deinit(allocator);
        }
        for (self._retired.items) |*retiredRecord| {
            if (retiredRecord.ownsAllocations) {
                allocator.free(retiredRecord._id);
                retiredRecord.fields.deinit(allocator);
                if (retiredRecord.ownsMetadata) {
                    retiredRecord.metadata.deinit(allocator);
                }
            }
            else if (retiredRecord.ownsDocumentArrays) {
                if (retiredRecord.ownsFieldsTree) {
                    retiredRecord.fields.deinit(allocator);
                }
                else {
                    retiredRecord.fields.fields.deinit(allocator);
                }
                if (retiredRecord.ownsMetadata) {
                    if (retiredRecord.ownsMetadataTree) {
                        retiredRecord.metadata.deinit(allocator);
                    }
                    else {
                        retiredRecord.metadata.fields.deinit(allocator);
                    }
                }
            }
        }
        self._retired.deinit(allocator);
    }

    //
    // True when the shard has uncommitted changes.
    //
    pub fn dirty(self: *const BsonShard) bool {
        return self._dirty;
    }

    //
    // Marks this shard as having uncommitted BSON and/or shard merkle changes.
    //
    pub fn markDirty(self: *BsonShard) void {
        self._dirty = true;
    }

    //
    // Clears dirty after this shard's data has been written on commit.
    //
    pub fn markClean(self: *BsonShard) void {
        self._dirty = false;
    }

    //
    // Adds a record to this shard's in-memory map (keyed by normalized id).
    //
    pub fn setRecord(self: *BsonShard, io: std.Io, log: ILog, recordId: []const u8, newRecord: IInternalRecord) !void {
        try self.load(io, log); // Lazily load the shard.

        const key = try getRecordKey(self.allocator, recordId);

        //
        // Add the record to the shard. An existing key stays in the map, so the lookup key is freed instead, and the
        // record it held is retired until the shard is freed, because the new record shares the unchanged values.
        //
        if (self._records.?.getPtr(key)) |existing| {
            // Reserve the retired slot first, so the append cannot fail after the map has been changed.
            try self._retired.ensureUnusedCapacity(self.allocator, 1);
            // A record that keeps the replaced record's metadata document borrows it: the retired record frees it.
            var recordToStore = newRecord;
            if (existing.metadata.fields.items.len > 0 and
                existing.metadata.fields.items.ptr == newRecord.metadata.fields.items.ptr)
            {
                recordToStore.ownsMetadata = false;
            }
            self.allocator.free(key);
            self._retired.appendAssumeCapacity(existing.*);
            existing.* = recordToStore;
        }
        else {
            try self._records.?.put(self.allocator, key, newRecord);
        }

        //
        // Update the shard's merkle tree.
        //
        const merkleRef = try self.merkleTree();
        try merkleRef.upsert(io, log, try merkle_tree.hashRecord(self.allocator, io, recordId, newRecord.fields));

        self.markDirty();
    }

    //
    // Gets a record by logical id from this shard's map.
    //
    pub fn record(self: *BsonShard, io: std.Io, log: ILog, recordId: []const u8) !?IInternalRecord {
        try self.load(io, log); // Lazily load the shard.

        if (self._records.?.count() == 0) {
            // No records.
            return null;
        }

        const key = try getRecordKey(self.allocator, recordId);
        defer self.allocator.free(key);
        return self._records.?.get(key);
    }

    //
    // Get the map of record it to records.
    //
    pub fn records(self: *BsonShard, io: std.Io, log: ILog) !*RecordMap {
        try self.load(io, log); // Lazily load the shard.
        return &self._records.?;
    }

    //
    // Deletes a record by logical id from this shard's map.
    //
    pub fn deleteRecord(self: *BsonShard, io: std.Io, log: ILog, recordId: []const u8) !void {
        try self.load(io, log); // Lazily load the shard.

        if (self._records.?.count() == 0) {
            // No record to delete.
            return;
        }

        const key = try getRecordKey(self.allocator, recordId);
        defer self.allocator.free(key);

        //
        // Update the shard merkle tree while the record's id is still alive: an in-memory tree's nodes borrow
        // their names from the records it was built from.
        //
        const merkleRef = try self.merkleTree();
        try merkleRef.remove(io, log, recordId);

        //
        // Remove the record from the shard, freeing the key and the record it stored.
        //
        if (self._records.?.fetchOrderedRemove(key)) |removed| {
            self.allocator.free(removed.key);
            var removedRecord = removed.value;
            if (removedRecord.ownsAllocations) {
                self.allocator.free(removedRecord._id);
                removedRecord.fields.deinit(self.allocator);
                removedRecord.metadata.deinit(self.allocator);
            }
            else if (removedRecord.ownsDocumentArrays) {
                if (removedRecord.ownsFieldsTree) {
                    removedRecord.fields.deinit(self.allocator);
                }
                else {
                    removedRecord.fields.fields.deinit(self.allocator);
                }
                if (removedRecord.ownsMetadataTree) {
                    removedRecord.metadata.deinit(self.allocator);
                }
                else {
                    removedRecord.metadata.fields.deinit(self.allocator);
                }
            }
        }

        self.markDirty();
    }

    //
    // Returns this shard's merkle ref (lazily loads from disk or builds from records on first use).
    //
    pub fn merkleTree(self: *BsonShard) !*MerkleRef {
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
        const self: *BsonShard = @ptrCast(@alignCast(context));
        return try merkle_tree.loadShardMerkleTree(allocator, io, log, self.storage, self.bsonDbPath, self.collectionName, self.shardId);
    }

    //
    // The merkle ref saver.
    //
    fn merkleSaver(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, tree: *IMerkleTree) anyerror!void {
        const self: *BsonShard = @ptrCast(@alignCast(context));
        return merkle_tree.saveShardMerkleTree(allocator, io, log, self.storage, self.bsonDbPath, self.collectionName, self.shardId, tree);
    }

    //
    // The merkle ref deleter.
    //
    fn merkleDeleter(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!void {
        const self: *BsonShard = @ptrCast(@alignCast(context));
        return merkle_tree.deleteShardMerkleTree(allocator, io, self.storage, self.bsonDbPath, self.collectionName, self.shardId);
    }

    //
    // The merkle ref creator.
    //
    fn merkleCreator(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!IMerkleTree {
        const self: *BsonShard = @ptrCast(@alignCast(context));
        return try merkle_tree.buildShardMerkleTree(allocator, io, &.{}, self.uuidGenerator);
    }

    //
    // Persists dirty shard data (BSON and merkle tree) to storage; no-op when not dirty.
    //
    pub fn commit(self: *BsonShard, io: std.Io, log: ILog) !void {
        if (!self._dirty) {
            return;
        }

        const shardFilePath = try pathJoin(self.allocator, &.{ self.bsonDbPath, "collections", self.collectionName, "shards", self.shardId });
        defer self.allocator.free(shardFilePath);
        if (self._records == null or self._records.?.count() == 0) {
            if (try self.storage.fileExists(self.allocator, io, shardFilePath)) {
                try self.storage.deleteFile(self.allocator, io, shardFilePath);
            }
        }
        else {
            try self.writeBsonFile(io, log, shardFilePath);
        }

        const merkleRef = try self.merkleTree();
        try merkleRef.commit(io, log);

        self.markClean();
    }

    //
    // Serializes a single record for shard file format v2+.
    //
    fn serializeRecord(allocator: std.mem.Allocator, recordToWrite: IInternalRecord, serializer: ISerializer) !void {
        const recordIdBuffer = try recordIdToBuffer(allocator, recordToWrite._id);
        defer allocator.free(recordIdBuffer);
        if (recordIdBuffer.len != 16) {
            return errors.throwError("Invalid record ID {s} with length {d}", .{ recordToWrite._id, recordIdBuffer.len });
        }
        try serializer.writeBytes(recordIdBuffer);
        try serializer.writeBSON(recordToWrite.fields);
        try serializer.writeBSON(recordToWrite.metadata);
    }

    //
    // Sort predicate for records: `recordA._id.localeCompare(recordB._id)`.
    //
    fn recordLessThan(context: void, recordA: IInternalRecord, recordB: IInternalRecord) bool {
        _ = context;
        return locale_compare.localeCompare(recordA._id, recordB._id) < 0;
    }

    //
    // Writes all records in this shard to the serializer in a deterministic order.
    //
    fn serializeShard(allocator: std.mem.Allocator, self: *BsonShard, serializer: ISerializer) anyerror!void {
        const recordMap = self._records orelse {
            return errors.throwError("Cannot serialize shard without a records map", .{});
        };
        try serializer.writeUInt32(@intCast(recordMap.count()));
        const sortedRecords = try allocator.dupe(IInternalRecord, recordMap.values());
        defer allocator.free(sortedRecords);
        std.mem.sort(IInternalRecord, sortedRecords, {}, recordLessThan);
        for (sortedRecords) |sortedRecord| {
            try serializeRecord(allocator, sortedRecord, serializer);
        }
    }

    //
    // Writes the shard BSON blob to storage.
    //
    fn writeBsonFile(self: *BsonShard, io: std.Io, log: ILog, filePath: []const u8) !void {
        try serialization.save(
            self.allocator,
            io,
            log,
            self.storage,
            filePath,
            self,
            SHARD_FILE_VERSION,
            "SHAR",
            serializeShard,
        );
    }

    //
    // Migrates old flat format to new format with fields subobject
    // Deserializer function for version 1 shard data
    //
    fn deserializeShardV1(allocator: std.mem.Allocator, self: *BsonShard, deserializer: IDeserializer) anyerror![]IInternalRecord {
        _ = self;
        var loadedRecords: std.ArrayList(IInternalRecord) = .empty;

        // Read record count (4 bytes LE)
        const recordCount = try deserializer.readUInt32();

        var recordIndex: u32 = 0;
        while (recordIndex < recordCount) : (recordIndex += 1) {
            try loadedRecords.append(allocator, try deserializeRecordV1(allocator, deserializer));
        }

        return try loadedRecords.toOwnedSlice(allocator);
    }

    //
    // Deserializer function for version 2 shard data
    // Returns records in internal format.
    //
    fn deserializeShardV2(allocator: std.mem.Allocator, self: *BsonShard, deserializer: IDeserializer) anyerror![]IInternalRecord {
        _ = self;
        var loadedRecords: std.ArrayList(IInternalRecord) = .empty;

        // Read record count (4 bytes LE)
        const recordCount = try deserializer.readUInt32();

        var recordIndex: u32 = 0;
        while (recordIndex < recordCount) : (recordIndex += 1) {
            try loadedRecords.append(allocator, try deserializeRecordV2(allocator, deserializer));
        }

        return try loadedRecords.toOwnedSlice(allocator);
    }

    //
    // Deserializes a version 2 record (fields and metadata)
    //
    fn deserializeRecordV2(allocator: std.mem.Allocator, deserializer: IDeserializer) !IInternalRecord {
        // Read 16 byte uuid
        const recordIdBuffer = try deserializer.readBytes(16);
        const hexString = std.fmt.bytesToHex(recordIdBuffer[0..16].*, .lower);
        const recordId = try std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{
            hexString[0..8],
            hexString[8..12],
            hexString[12..16],
            hexString[16..20],
            hexString[20..],
        });

        // Read and deserialize the record fields
        const fields = try deserializer.readBSON();

        // Read and deserialize metadata
        const metadata = try deserializer.readBSON();

        return .{
            ._id = recordId,
            .fields = fields,
            .metadata = metadata,
            .ownsAllocations = true,
        };
    }

    //
    // Deserializes a version 1 record (fields only, no metadata)
    //
    fn deserializeRecordV1(allocator: std.mem.Allocator, deserializer: IDeserializer) !IInternalRecord {
        // Read 16 byte uuid
        const recordIdBuffer = try deserializer.readBytes(16);
        const hexString = std.fmt.bytesToHex(recordIdBuffer[0..16].*, .lower);
        const recordId = try std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{
            hexString[0..8],
            hexString[8..12],
            hexString[12..16],
            hexString[16..20],
            hexString[20..],
        });

        // Read and deserialize the record fields
        const fields = try deserializer.readBSON();

        return .{
            ._id = recordId,
            .fields = fields,
            .metadata = .empty,
            .ownsAllocations = true,
        };
    }

    //
    // The deserializers for every supported version of the shard file.
    //
    const shard_deserializers = [_]serialization.DeserializerEntry([]IInternalRecord, *BsonShard){
        .{ .version = 1, .deserializer = deserializeShardV1 },
        .{ .version = 2, .deserializer = deserializeShardV2 },
    };

    //
    // Loads all records from a shard file.
    // Supports version 1 and 2.
    // Returns records in internal format.
    //
    fn loadRecords(self: *BsonShard, io: std.Io, log: ILog, shardFilePath: []const u8) ![]IInternalRecord {
        const loadResult = try serialization.loadWithBuffer(
            []IInternalRecord,
            self.allocator,
            io,
            log,
            self.storage,
            shardFilePath,
            "SHAR",
            self,
            &shard_deserializers,
        );
        // The deserializer copies every record out of the file, so the file buffer is no longer needed.
        if (loadResult.buffer) |buffer| {
            self.allocator.free(buffer);
        }

        // Return empty array if file doesn't exist (loadWithBuffer returns no data)
        return loadResult.data orelse &.{};
    }

    //
    // Loads records from a shard file into this shard's map (replaces prior contents).
    //
    pub fn load(self: *BsonShard, io: std.Io, log: ILog) !void {
        if (self._records != null) {
            // Already loaded.
            return;
        }
        const shardFilePath = try pathJoin(self.allocator, &.{ self.bsonDbPath, "collections", self.collectionName, "shards", self.shardId });
        defer self.allocator.free(shardFilePath);
        const loaded = try self.loadRecords(io, log, shardFilePath);
        defer self.allocator.free(loaded);
        var recordMap: RecordMap = .empty;
        for (loaded) |loadedRecord| {
            const key = try getRecordKey(self.allocator, loadedRecord._id);
            try recordMap.put(self.allocator, key, loadedRecord);
        }
        self._records = recordMap;
        // A merkle ref made before the records were loaded came from the same shard file, so it stays valid.
    }
};
