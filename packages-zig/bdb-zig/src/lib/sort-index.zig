//
// Sort index that defers all writes until commit(). All loaded data is cached in memory;
// writes only update the cache and set dirty flags. Call commit() to flush to disk.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const storage_zig = @import("storage-zig");
const collection_zig = @import("collection.zig");
const shard_zig = @import("shard.zig");
const js_value = @import("js-value.zig");
const locale_compare = @import("locale-compare.zig");
const errors = utils.errors;
const serialization = serialization_zig.serialization;
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const BsonDocument = bson.BsonDocument;
const ISerializer = serialization.ISerializer;
const IDeserializer = serialization.IDeserializer;
const IStorage = storage_zig.storage.IStorage;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const IBsonCollection = collection_zig.IBsonCollection;
const DirtyCallback = collection_zig.DirtyCallback;
const IInternalRecord = shard_zig.IInternalRecord;
const JsPrimitive = js_value.JsPrimitive;

//
// The direction of a sort index (@tagName gives the string, 'asc' or 'desc').
//
pub const SortDirection = enum {
    // Ascending.
    asc,

    // Descending.
    desc,
};

//
// The data type of a sorted field ('date', 'string' or 'number').
//
pub const SortDataType = enum {
    // Dates (Date objects or date strings).
    date,

    // Strings (compared with localeCompare).
    string,

    // Numbers.
    number,
};

//
// The tree nodes of a sort index keyed by page id.
//
pub const TreeNodeMap = std.StringArrayHashMapUnmanaged(*IBTreeNode);

//
// Interface for tree data structure
//
const ITreeData = struct {
    // Total number of entries stored across all leaf nodes.
    totalEntries: i64,

    // Total number of pages (nodes) in the tree.
    totalPages: i64,

    // ID of the root B-tree node.
    rootPageId: []const u8,

    // Name of the field this index is sorted by.
    fieldName: []const u8,

    // Sort direction for this index (Zig: kept as the string read from the file).
    direction: []const u8,

    // Data type of the sorted field, if known.
    type: ?SortDataType,

    // In-memory cache of all loaded B-tree nodes, keyed by page ID.
    treeNodes: TreeNodeMap,
};

//
// Split internal nodes when they exceed 1.2x the key size.
//
const SPLIT_KEYS_THRESHOLD = 1.2;

//
// Split leaf nodes when they exceed 1.5x the page size
//
const LEAF_SPLIT_THRESHOLD = 1.5;

//
// Maximum number of keys per internal B-tree node.
//
pub const DEFAULT_KEY_SIZE = 100;

//
// Number of records to process per batch during index build.
//
const BUILD_BATCH_SIZE = 10000;

//
// Number of records per leaf page.
//
const PAGE_SIZE = 1000;

//
// Represents a single entry in the sorted index, including its ID, fields, and sort value.
//
pub const ISortedIndexEntry = struct {
    // The record ID.
    _id: []const u8,

    // The record fields.
    fields: BsonDocument,

    // The value used for sorting
    value: BsonValue,

    // (Zig only: stands in for JavaScript object identity. Points at the record field the value was taken from when
    // the entry was added in this session (so it is the same JS object as that field); null when the entry was loaded
    // from storage (a distinct JS object). See strictEqualsValue.)
    valueIdentity: ?*const BsonValue = null,

    // True when the entry owns its id, value and fields, as an entry loaded from a leaf file does, so deinit frees
    // them. False for an entry added in this session, whose strings and values belong to the record it came from.
    ownsData: bool = false,
};

//
// A field value together with the address of the field it came from (its JS object identity).
//
const IFieldValue = struct {
    // The value of the field.
    value: BsonValue,

    // The field slot the value lives in (shared by every copy of the same record, like a JS object reference).
    identity: *const BsonValue,
};

//
// Gets a record field with its identity; null when the field is missing or undefined.
//
fn getFieldValue(fields: BsonDocument, fieldName: []const u8) ?IFieldValue {
    for (fields.fields.items) |*field| {
        if (std.mem.eql(u8, field.key, fieldName)) {
            if (field.value == .undefined) {
                return null;
            }
            return .{ .value = field.value, .identity = &field.value };
        }
    }
    return null;
}

//
// Evaluates `left === right` for sort values: primitives compare by value, objects (dates, documents, arrays, ...)
// by identity, which is emulated with the address of the record field they came from. This matches JavaScript when
// the same record object is indexed and later passed as the old record (the replicate case); it does not model an
// object shared between two different records (for example after `{ ...fields }`), which is treated as distinct.
//
fn strictEqualsValue(left: BsonValue, leftIdentity: ?*const BsonValue, right: BsonValue, rightIdentity: ?*const BsonValue) bool {
    if (std.mem.eql(u8, js_value.typeOf(left), "object") and left != .null) {
        return leftIdentity != null and leftIdentity == rightIdentity;
    }
    return js_value.strictEquals(left, right);
}

//
// State for scanning a leaf file for the first record whose value matches, without decoding each record's fields.
//
const IFirstRecordIdLookup = struct {
    // The value to find.
    target: BsonValue,

    // The matching record id, owned by the allocator; null until a match is found.
    found_id: ?[]u8 = null,
};

//
// Returns the string value of a field in a BSON document without allocating, or null when it is not present.
//
fn bsonStringField(payload: []const u8, field_name: []const u8) ?[]const u8 {
    if (payload.len < 5) {
        return null;
    }
    const document_length = std.mem.readInt(u32, payload[0..4], .little);
    if (document_length > payload.len or document_length < 5) {
        return null;
    }
    const end: usize = document_length - 1;
    var position: usize = 4;
    while (position < end) {
        const element_type = payload[position];
        position += 1;
        const key_end = std.mem.indexOfScalarPos(u8, payload, position, 0) orelse return null;
        const key = payload[position..key_end];
        position = key_end + 1;
        switch (element_type) {
            0x02 => {
                if (position + 4 > payload.len) {
                    return null;
                }
                const string_length = std.mem.readInt(u32, payload[position..][0..4], .little);
                position += 4;
                if (string_length == 0 or position + string_length > payload.len) {
                    return null;
                }
                const text = payload[position .. position + string_length - 1];
                position += string_length;
                if (std.mem.eql(u8, key, field_name)) {
                    return text;
                }
            },
            0x01, 0x09, 0x11, 0x12 => position += 8,
            0x08 => position += 1,
            0x07 => position += 12,
            0x10 => position += 4,
            0x13 => position += 16,
            0x06, 0x0A => {},
            0x05 => {
                if (position + 5 > payload.len) {
                    return null;
                }
                const binary_length = std.mem.readInt(u32, payload[position..][0..4], .little);
                position += 5 + binary_length;
            },
            0x03, 0x04 => {
                if (position + 4 > payload.len) {
                    return null;
                }
                const nested_length = std.mem.readInt(u32, payload[position..][0..4], .little);
                position += nested_length;
            },
            else => return null,
        }
    }
    return null;
}

//
// A deserializer that reads nothing; used only to verify and read a leaf file's raw buffer into the cache.
//
const LeafBufferLoadContext = struct {};

fn deserializeLeafBuffer(_: std.mem.Allocator, _: *LeafBufferLoadContext, _: IDeserializer) anyerror!void {}

const leaf_buffer_deserializers = [_]serialization.DeserializerEntry(void, *LeafBufferLoadContext){
    .{ .version = 1, .deserializer = deserializeLeafBuffer },
};

//
// A record returned from a sort index query, with fields expanded to the top level
// (Zig: a document whose first field is _id, followed by the record fields).
//
pub const ISortIndexRecord = BsonDocument;

//
// Result of a paginated sort index query.
//
pub const ISortIndexResult = struct {
    // Records for the requested page. The caller frees this slice with the index's allocator and each record's field
    // list with deinitFields; the keys and values are borrowed from the leaf entries.
    records: []ISortIndexRecord,

    // Total number of records in the collection
    totalRecords: i64,

    // Current page ID
    currentPageId: []const u8,

    // Total number of leaf pages (navigable data pages)
    totalPages: i64,

    // Next page ID or undefined if this is the last page
    nextPageId: ?[]const u8 = null,

    // Previous page ID or undefined if this is the first page
    previousPageId: ?[]const u8 = null,
};

//
// The records of one leaf page (an array, shared by reference between the caches).
//
pub const LeafRecords = std.ArrayList(ISortedIndexEntry);

//
// A cached leaf page entry, holding its records and a dirty flag.
//
const ILeafCacheEntry = struct {
    // The records stored in this leaf page.
    records: *LeafRecords,

    // True if the records have been modified and need to be persisted.
    dirty: bool,
};

//
// Interface for a sort index that supports paginated, sorted queries over a collection of records.
// (Zig: ISortIndex has a single implementation, so callers use *SortIndex directly.)
//
pub const ISortIndex = SortIndex;

// B-tree node interface
pub const IBTreeNode = struct {
    // Values that divide ranges
    keys: std.ArrayList(BsonValue) = .empty,

    // For internal nodes, pageIds of children (empty array means this is a leaf node)
    children: std.ArrayList([]const u8) = .empty,

    // For leaf nodes, pageId of next leaf for sequential scans
    nextLeaf: ?[]const u8 = null,

    // For leaf nodes, pageId of previous leaf for reverse traversal
    previousLeaf: ?[]const u8 = null,

    // Reference to parent node
    parentId: ?[]const u8 = null,
    // A node is a leaf if children.length === 0, and NOT a leaf if children.length > 0
};

// Build checkpoint for incremental builds
const IBuildCheckpoint = struct {
    // Shard IDs that have been fully processed
    completedShards: []f64,

    // Current shard being processed (if build was interrupted)
    currentShard: ?f64,

    // Record index within current shard to resume from
    currentShardRecordIndex: f64,

    // Total records processed so far
    totalRecordsProcessed: f64,

    // Timestamp when checkpoint was created/updated
    lastUpdated: f64,
};

//
// Returns true when a page id is set (the empty string counts as not set).
//
fn isSet(pageId: ?[]const u8) bool {
    return pageId != null and pageId.?.len > 0;
}

//
// Returns true when two optional page ids are the same string, or both are missing.
//
fn samePageId(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) {
        return left == null and right == null;
    }
    return std.mem.eql(u8, left.?, right.?);
}

//
// Returns the index of a page id in a list of children, or null when it is not there.
//
fn indexOfChild(children: []const []const u8, pageId: []const u8) ?usize {
    for (children, 0..) |childId, childIndex| {
        if (std.mem.eql(u8, childId, pageId)) {
            return childIndex;
        }
    }
    return null;
}

//
// Returns the index of the entry with the given record id, or null when there is none.
//
fn findEntryIndex(leafRecords: *const LeafRecords, recordId: []const u8) ?usize {
    for (leafRecords.items, 0..) |entry, entryIndex| {
        if (std.mem.eql(u8, entry._id, recordId)) {
            return entryIndex;
        }
    }
    return null;
}

//
// Sort index: add/update/delete only update in-memory state; call commit() to persist.
//
pub const SortIndex = struct {
    // Allocates the tree nodes, leaf records and everything else the index keeps (normally an arena).
    allocator: std.mem.Allocator,

    // Storage backend used to persist index pages.
    storage: IStorage,

    // Directory path within storage where index pages are stored.
    indexDirectory: []const u8,

    // The record field name used as the sort key.
    fieldName: []const u8,

    // The sort direction (ascending or descending).
    direction: SortDirection,

    // Total number of entries across all leaf pages.
    totalEntries: i64 = 0,

    // Tracks only leaf nodes (user-facing pages).
    totalPages: i64 = 0,

    // Whether the index has been loaded from storage.
    loaded: bool = false,

    // The ID of the root page of the B-tree.
    rootPageId: ?[]const u8 = null,

    // True when rootPageId is an allocation of its own, freed in deinit, as a loaded index's is. False when it is a
    // key of treeNodes, which deinit frees with the map.
    ownsRootPageId: bool = false,

    // Optional type for value conversion.
    type: ?SortDataType,

    // Path to the single file that contains all tree nodes and metadata
    treeFilePath: []const u8,

    // Path to the checkpoint file for incremental builds
    checkpointFilePath: []const u8,

    // Map of all tree nodes
    treeNodes: TreeNodeMap = .empty,

    // Page ids freed from treeNodes by a drop or a rebuild, freed in deinit. A caller may still hold a page id that
    // getPage returned (those slices are borrowed), so the ids are kept alive until the index is freed.
    retiredPageIds: std.ArrayList([]const u8) = .empty,

    // UUID generator for creating unique identifiers
    uuidGenerator: IUuidGenerator,

    // In-memory cache of leaf page entries, keyed by page ID.
    leafCache: std.StringArrayHashMapUnmanaged(ILeafCacheEntry) = .empty,

    // Raw leaf file buffers used by lightweight id lookups, keyed by page ID. Bounded by the number of leaf pages.
    rawLeafBuffers: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    // Aggregate dirty flag: true if any dirty state exists since last commit
    _dirty: bool = false,

    // True once a load attempt has been made, preventing repeated disk reads on unbuilt indexes.
    _loadAttempted: bool = false,

    // Callback fired on first dirty transition per commit cycle
    onDirtyCallback: ?DirtyCallback,

    //
    // Creates a sort index. All writes are deferred until commit().
    // type: optional type for value conversion before comparison.
    // Supports 'date' for ISO string date parsing, 'string' for string comparison, 'number' for numeric comparison.
    // If not set, type will be inferred from the values.
    // onDirty: called when the sort index first transitions from clean to dirty (has uncommitted changes).
    // Used by BsonCollection to propagate the dirty flag upward.
    //
    pub fn init(
        allocator: std.mem.Allocator,
        storage: IStorage,
        baseDirectory: []const u8,
        collectionName: []const u8,
        fieldName: []const u8,
        direction: SortDirection,
        uuidGenerator: IUuidGenerator,
        sortDataType: ?SortDataType,
        onDirty: ?DirtyCallback,
    ) !SortIndex {
        const indexName = try std.mem.concat(allocator, u8, &.{ fieldName, "_", @tagName(direction) });
        defer allocator.free(indexName);
        const indexDirectory = try storage_zig.storage_factory.pathJoin(allocator, &.{ baseDirectory, "indexes", collectionName, indexName });
        // The index keeps its own copy of the field name: the caller's may be a temporary, such as a parsed listing name.
        const ownedFieldName = try allocator.dupe(u8, fieldName);
        errdefer allocator.free(ownedFieldName);
        return .{
            .allocator = allocator,
            .storage = storage,
            .indexDirectory = indexDirectory,
            .fieldName = ownedFieldName,
            .direction = direction,
            .type = sortDataType,
            .treeFilePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ indexDirectory, "tree.dat" }),
            .checkpointFilePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ indexDirectory, "build.checkpoint" }),
            .uuidGenerator = uuidGenerator,
            .onDirtyCallback = onDirty,
        };
    }

    //
    // Frees the paths the index made and the tree and leaf nodes it holds.
    //
    pub fn deinit(self: *SortIndex) void {
        const allocator = self.allocator;
        allocator.free(self.fieldName);
        allocator.free(self.indexDirectory);
        allocator.free(self.treeFilePath);
        allocator.free(self.checkpointFilePath);
        if (self.ownsRootPageId) {
            if (self.rootPageId) |rootPageId| {
                allocator.free(rootPageId);
            }
        }
        // The nodes are freed while every key is still in the map: a node's child or leaf id may be one of those keys
        // (the map owns it then), and ownsPageId can only tell while the key's bytes are intact. Freeing a key before
        // its node would make that lookup miss it and free the same id twice.
        for (self.treeNodes.values()) |node| {
            self.freeTreeNode(node);
        }
        for (self.treeNodes.keys()) |pageId| {
            allocator.free(pageId);
        }
        self.treeNodes.deinit(allocator);
        for (self.retiredPageIds.items) |retiredPageId| {
            allocator.free(retiredPageId);
        }
        self.retiredPageIds.deinit(allocator);
        for (self.leafCache.values()) |entry| {
            freeLeafRecords(allocator, entry.records);
        }
        self.leafCache.deinit(allocator);
        var rawLeafIterator = self.rawLeafBuffers.iterator();
        while (rawLeafIterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.rawLeafBuffers.deinit(allocator);
    }

    //
    // Frees every cached leaf page that has no uncommitted changes.
    //
    pub fn flushCaches(self: *SortIndex) void {
        const allocator = self.allocator;
        var index: usize = self.leafCache.count();
        while (index > 0) {
            index -= 1;
            const pageId = self.leafCache.keys()[index];
            const entry = self.leafCache.get(pageId) orelse continue;
            if (entry.dirty) {
                continue;
            }
            if (self.leafCache.fetchOrderedRemove(pageId)) |removed| {
                freeLeafRecords(allocator, removed.value.records);
            }
        }
    }

    //
    // Frees one leaf page's records: the entries loaded from its file own their data, and an entry added in this
    // session borrows it, so only the loaded ones are freed.
    //
    fn freeLeafRecords(allocator: std.mem.Allocator, records: *LeafRecords) void {
        for (records.items) |*record| {
            if (record.ownsData) {
                allocator.free(record._id);
                record.value.deinit(allocator);
                record.fields.deinit(allocator);
            }
        }
        records.deinit(allocator);
        allocator.destroy(records);
    }

    //
    // Returns true when a node owns the page id it holds, so it frees it. A node borrows an id when it is a key of
    // the tree node map or a retired page id, both of which are freed elsewhere, and an empty id is a shared literal
    // that nothing frees.
    //
    fn ownsPageId(self: *SortIndex, pageId: []const u8) bool {
        if (pageId.len == 0) {
            return false;
        }
        // The map's own key is the page id the index owns. A node's copy of the same id (a child or leaf pointer
        // built by a split) is a different allocation, so it is ours to free even though its text is equal.
        if (self.treeNodes.getKeyPtr(pageId)) |storedKey| {
            if (storedKey.ptr == pageId.ptr) {
                return false;
            }
        }
        for (self.retiredPageIds.items) |retiredPageId| {
            if (retiredPageId.ptr == pageId.ptr) {
                return false;
            }
        }
        return true;
    }

    //
    // Frees a tree node's keys, the child page ids and next/previous leaf ids it owns, and the node itself. The
    // caller frees the node's own page id, a key of the tree node map or a retired id, separately.
    //
    fn freeTreeNode(self: *SortIndex, node: *IBTreeNode) void {
        const allocator = self.allocator;
        for (node.keys.items) |*key| {
            key.deinit(allocator);
        }
        node.keys.deinit(allocator);
        for (node.children.items) |childId| {
            if (self.ownsPageId(childId)) {
                allocator.free(childId);
            }
        }
        node.children.deinit(allocator);
        if (node.nextLeaf) |nextLeaf| {
            if (self.ownsPageId(nextLeaf)) {
                allocator.free(nextLeaf);
            }
        }
        if (node.previousLeaf) |previousLeaf| {
            if (self.ownsPageId(previousLeaf)) {
                allocator.free(previousLeaf);
            }
        }
        allocator.destroy(node);
    }

    //
    // Loads from disk on first access; subsequent calls are no-ops.
    //
    fn tryLoad(self: *SortIndex, io: std.Io, log: ILog) !void {
        if (self._loadAttempted or self.loaded) {
            return;
        }
        self._loadAttempted = true;
        _ = try self.load(io, log);
    }

    //
    // Ensures the index is loaded; builds it from collection data if it does not exist on disk.
    //
    pub fn ensure(self: *SortIndex, io: std.Io, log: ILog, collection: *IBsonCollection, sortDataType: SortDataType) !void {
        if (self.loaded) {
            return;
        }
        self.type = sortDataType;
        if (!try self.load(io, log)) {
            try self.build(io, log, collection);
        }
    }

    //
    // Sets the dirty flag and fires the onDirty callback on first transition per commit cycle.
    //
    fn markDirty(self: *SortIndex) void {
        if (!self._dirty) {
            self._dirty = true;
            if (self.onDirtyCallback) |callback| {
                callback.function(callback.context);
            }
        }
    }

    //
    // Deserializer function for tree data
    //
    fn deserializeTree(allocator: std.mem.Allocator, self: *SortIndex, deserializer: IDeserializer) anyerror!ITreeData {
        // Read metadata directly as binary data
        const totalEntries = try deserializer.readUInt32();
        const totalPages = try deserializer.readUInt32();

        // Read rootPageId with length prefix
        const rootPageId = try allocator.dupe(u8, try deserializer.readBuffer());
        errdefer allocator.free(rootPageId);

        // Read fieldName with length prefix
        const fieldName = try allocator.dupe(u8, try deserializer.readBuffer());
        errdefer allocator.free(fieldName);

        // Read direction with length prefix
        const direction = try allocator.dupe(u8, try deserializer.readBuffer());
        errdefer allocator.free(direction);

        // Read type as a single byte: 0 for no type, 1 for date, 2 for string, 3 for number
        const typeValue = try deserializer.readUInt8();
        var sortDataType: ?SortDataType = null;
        if (typeValue == 1) {
            sortDataType = .date;
        }
        else if (typeValue == 2) {
            sortDataType = .string;
        }
        else if (typeValue == 3) {
            sortDataType = .number;
        }
        else {
            sortDataType = null;
        }

        // Skip what used to be the lastUpdatedAt timestamp (8 bytes LE)
        _ = try deserializer.readUInt64();

        // Read number of nodes (4 bytes LE)
        const nodeCount = try deserializer.readUInt32();

        // Read each node
        var treeNodes: TreeNodeMap = .empty;
        errdefer {
            for (treeNodes.keys(), treeNodes.values()) |pageId, node| {
                allocator.free(pageId);
                self.freeTreeNode(node);
            }
            treeNodes.deinit(allocator);
        }
        var nodeIndex: u32 = 0;
        while (nodeIndex < nodeCount) : (nodeIndex += 1) {
            // Read pageId with length prefix
            const pageId = try allocator.dupe(u8, try deserializer.readBuffer());

            // Deserialize node directly from the deserializer
            const node = deserializeNode(allocator, deserializer) catch |err| {
                allocator.free(pageId);
                return err;
            };
            treeNodes.put(allocator, pageId, node) catch |err| {
                allocator.free(pageId);
                self.freeTreeNode(node);
                return err;
            };
        }

        return .{
            .totalEntries = totalEntries,
            .totalPages = totalPages,
            .rootPageId = rootPageId,
            .fieldName = fieldName,
            .direction = direction,
            .type = sortDataType,
            .treeNodes = treeNodes,
        };
    }

    //
    // The deserializers for every supported version of the tree file.
    //
    const tree_deserializers = [_]serialization.DeserializerEntry(ITreeData, *SortIndex){
        .{ .version = 2, .deserializer = deserializeTree },
    };

    //
    // Loads the sort index metadata and tree nodes from disk.
    // Returns false if the sort index is not built.
    //
    pub fn load(self: *SortIndex, io: std.Io, log: ILog) !bool {
        if (self.loaded) {
            return true; // Already loaded
        }

        const loadResult = try serialization.loadWithBuffer(
            ITreeData,
            self.allocator,
            io,
            log,
            self.storage,
            self.treeFilePath,
            "IDXT",
            self,
            &tree_deserializers,
        );
        // The deserializer copies every string out of the file, so the file buffer is no longer needed.
        if (loadResult.buffer) |buffer| {
            self.allocator.free(buffer);
        }
        const treeData = loadResult.data orelse {
            return false;
        };
        // The field name and direction are part of the file format but are not kept: the index uses the ones it was
        // constructed with.
        defer self.allocator.free(treeData.fieldName);
        defer self.allocator.free(treeData.direction);

        self.totalEntries = treeData.totalEntries;
        self.totalPages = treeData.totalPages;
        if (treeData.rootPageId.len > 0) {
            self.rootPageId = treeData.rootPageId;
            // A loaded root page id is an allocation of its own; the tree node map holds a separate copy of the key.
            self.ownsRootPageId = true;
        }
        else {
            self.allocator.free(treeData.rootPageId);
        }
        self.treeNodes = treeData.treeNodes;
        self.type = treeData.type;

        self.reconstructParentChildRelationships();

        self.loaded = true;
        return true;
    }

    // Reconstruct parent-child relationships for all nodes
    fn reconstructParentChildRelationships(self: *SortIndex) void {
        const rootPageId = self.rootPageId orelse {
            return;
        };

        // Start with the root node, which has no parent
        const rootNode = self.treeNodes.get(rootPageId) orelse {
            return;
        };

        // Root node has no parent
        rootNode.parentId = null;

        // Start the recursion from the root
        self.setParentsForChildren(rootPageId);
    }

    //
    // Recursively set parents for all children.
    //
    fn setParentsForChildren(self: *SortIndex, nodeId: []const u8) void {
        const node = self.treeNodes.get(nodeId) orelse {
            return;
        };
        if (node.children.items.len == 0) {
            return;
        }

        // For each child of this node, set its parent to this node
        for (node.children.items) |childId| {
            if (self.treeNodes.get(childId)) |childNode| {
                childNode.parentId = nodeId;

                // If the child is an internal node, process its children
                if (childNode.children.items.len > 0) {
                    self.setParentsForChildren(childId);
                }
            }
        }
    }

    // Serialize a single node to a buffer
    fn serializeNode(allocator: std.mem.Allocator, node: *const IBTreeNode, serializer: ISerializer) !void {

        try serializer.writeUInt32(0); // Each node used to store a buffer prefixed with the length. Write this for backward compatibility.

        // Serialize keys as BSON. The document borrows the node's keys, so only its field list is freed.
        var keysDocument = try BsonDocument.fromFields(allocator, &.{.{ .key = "keys", .value = .{ .array = node.keys.items } }});
        defer keysDocument.deinitFields(allocator);
        try serializer.writeBSON(keysDocument);

        // Write children count (4 bytes) and children data
        // Note: A node is a leaf if children.length === 0, no need for separate isLeaf flag
        try serializer.writeUInt32(@intCast(node.children.items.len));

        for (node.children.items) |child| {
            try serializer.writeString(child);
        }

        // Write nextLeaf (empty string if undefined)
        try serializer.writeString(node.nextLeaf orelse "");

        // Write previousLeaf (empty string if undefined)
        try serializer.writeString(node.previousLeaf orelse "");

        // parentId is deliberately not serialized - it will be reconstructed during load
    }

    // Deserialize a single node from a deserializer
    fn deserializeNode(allocator: std.mem.Allocator, deserializer: IDeserializer) !*IBTreeNode {

        _ = try deserializer.readUInt32(); // Each node use to be stored a buffer prefixed with the lenght. Need to drop this.

        // Read keys as BSON. Each key is copied out of the document, which is freed at the end of this function, so the
        // node owns its keys.
        const keysData = try deserializer.readBSON();
        defer {
            var mutableKeysData = keysData;
            mutableKeysData.deinit(allocator);
        }
        var keys: std.ArrayList(BsonValue) = .empty;
        errdefer {
            for (keys.items) |*key| {
                key.deinit(allocator);
            }
            keys.deinit(allocator);
        }
        if (keysData.get("keys")) |keysValue| {
            if (keysValue == .array) {
                for (keysValue.array) |keyValue| {
                    var copiedKey = try copyLoadedValue(allocator, keyValue);
                    keys.append(allocator, copiedKey) catch |err| {
                        copiedKey.deinit(allocator);
                        return err;
                    };
                }
            }
        }

        // Read children count and data
        const childrenCount = try deserializer.readUInt32();
        var children: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (children.items) |childId| {
                allocator.free(childId);
            }
            children.deinit(allocator);
        }

        var childIndex: u32 = 0;
        while (childIndex < childrenCount) : (childIndex += 1) {
            const childId = try allocator.dupe(u8, try deserializer.readString());
            children.append(allocator, childId) catch |err| {
                allocator.free(childId);
                return err;
            };
        }

        // Read nextLeaf (empty string becomes undefined)
        const nextLeafText = try deserializer.readString();
        const nextLeaf: ?[]const u8 = if (nextLeafText.len > 0) try allocator.dupe(u8, nextLeafText) else null;
        errdefer if (nextLeaf) |nextLeafId| allocator.free(nextLeafId);

        // Read previousLeaf (empty string becomes undefined)
        const previousLeafText = try deserializer.readString();
        const previousLeaf: ?[]const u8 = if (previousLeafText.len > 0) try allocator.dupe(u8, previousLeafText) else null;
        errdefer if (previousLeaf) |previousLeafId| allocator.free(previousLeafId);

        // parentId is not present in the serialized format anymore
        // It will be reconstructed after loading all nodes

        const node = try allocator.create(IBTreeNode);
        node.* = .{
            .keys = keys,
            .children = children,
            .nextLeaf = nextLeaf,
            .previousLeaf = previousLeaf,
            // parentId is initially undefined
            // A node is a leaf if children.length === 0
        };
        return node;
    }

    //
    // Sort predicate for tree entries: `a.localeCompare(b)` on the page ids.
    //
    fn pageIdLessThan(context: void, left: []const u8, right: []const u8) bool {
        _ = context;
        return locale_compare.localeCompare(left, right) < 0;
    }

    //
    // Serializer function for tree data (without version, as save() handles that)
    //
    fn serializeTree(allocator: std.mem.Allocator, treeData: ITreeData, serializer: ISerializer) anyerror!void {
        // Sort entries by pageId for deterministic ordering
        const sortedPageIds = try allocator.dupe([]const u8, treeData.treeNodes.keys());
        defer allocator.free(sortedPageIds);
        std.mem.sort([]const u8, sortedPageIds, {}, pageIdLessThan);

        // Write metadata directly as binary data
        try serializer.writeUInt32(try serialization.checkUInt32(treeData.totalEntries));
        try serializer.writeUInt32(try serialization.checkUInt32(treeData.totalPages));

        // Write rootPageId with length prefix
        try serializer.writeBuffer(treeData.rootPageId);

        // Write fieldName with length prefix
        try serializer.writeBuffer(treeData.fieldName);

        // Write direction with length prefix
        try serializer.writeBuffer(treeData.direction);

        // Write type as a single byte: 0 for no type, 1 for date, 2 for string, 3 for number
        var typeValue: u8 = 0;
        if (treeData.type == .date) {
            typeValue = 1;
        }
        else if (treeData.type == .string) {
            typeValue = 2;
        }
        else if (treeData.type == .number) {
            typeValue = 3;
        }
        try serializer.writeUInt8(typeValue);

        // Write lastUpdatedAt timestamp (8 bytes LE) - now set to 0n for compatibility
        try serializer.writeUInt64(0);

        // Write number of nodes (4 bytes LE)
        try serializer.writeUInt32(@intCast(treeData.treeNodes.count()));

        // Write each node
        for (sortedPageIds) |pageId| {
            // Write pageId with length prefix
            try serializer.writeBuffer(pageId);

            // Serialize node directly to the serializer (no length prefix wrapper needed)
            try serializeNode(allocator, treeData.treeNodes.get(pageId).?, serializer);
        }
    }

    // Save checkpoint for incremental builds
    fn saveCheckpoint(self: *SortIndex, io: std.Io, checkpoint: *IBuildCheckpoint) !void {
        checkpoint.lastUpdated = @floatFromInt(std.Io.Clock.real.now(io).toMilliseconds());
        const json = try std.json.Stringify.valueAlloc(self.allocator, checkpoint.*, .{
            .emit_null_optional_fields = true,
        });
        defer self.allocator.free(json);
        try self.storage.write(self.allocator, io, self.checkpointFilePath, "application/json", json);
    }

    // Load checkpoint for incremental builds
    fn loadCheckpoint(self: *SortIndex, io: std.Io, log: ILog) !?IBuildCheckpoint {
        const buffer = try self.storage.read(self.allocator, io, log, self.checkpointFilePath) orelse {
            return null;
        };
        // The parse copies everything it keeps out of the buffer, so the buffer is no longer needed.
        defer self.allocator.free(buffer);
        return std.json.parseFromSliceLeaky(IBuildCheckpoint, self.allocator, buffer, .{ .ignore_unknown_fields = true }) catch {
            // Corrupted checkpoint, return null to start fresh
            return null;
        };
    }

    // Delete checkpoint file (called when build completes successfully)
    fn deleteCheckpoint(self: *SortIndex, io: std.Io) void {
        self.storage.deleteFile(self.allocator, io, self.checkpointFilePath) catch {
            // Ignore errors if file doesn't exist
        };
    }

    //
    // The state shared by the helper functions of build.
    //
    const BuildState = struct {
        // Local cache for batched writes - only keeps pages being actively modified
        leafRecordsCache: std.StringArrayHashMapUnmanaged(*LeafRecords) = .empty,

        // The leaf pages changed since the last flush.
        dirtyLeafNodes: std.StringArrayHashMapUnmanaged(void) = .empty,

        // True when the tree structure changed since the last flush.
        treeStructureChanged: bool = false,

        // The number of records added so far.
        recordsAdded: u32 = 0,

    };

    // Helper function to flush dirty nodes to disk
    fn flushDirtyNodes(self: *SortIndex, state: *BuildState) !void {
        for (state.dirtyLeafNodes.keys()) |leafId| {
            if (state.leafRecordsCache.get(leafId)) |leafRecords| {
                try self.updateLeaf(leafId, leafRecords);
                // Remove from cache once written (page is full or being flushed)
                _ = state.leafRecordsCache.orderedRemove(leafId);
            }
        }
        state.dirtyLeafNodes.clearRetainingCapacity();

        if (state.treeStructureChanged) {
            self.markDirty();
            state.treeStructureChanged = false;
        }
    }

    // Helper function to add a record with batching
    fn addRecordBatched(self: *SortIndex, io: std.Io, log: ILog, state: *BuildState, record: IInternalRecord) !void {
        const recordId = record._id;
        const fieldValue = getFieldValue(record.fields, self.fieldName) orelse {
            return;
        };
        const value = fieldValue.value;

        const newEntry: ISortedIndexEntry = .{
            ._id = recordId,
            .value = value,
            .fields = record.fields,
            .valueIdentity = fieldValue.identity,
        };

        // Find the leaf node where this record belongs
        const leafId = try self.findLeafForValue(value) orelse {
            return;
        };

        const leafNode = self.getNode(leafId) orelse {
            return;
        };
        if (leafNode.children.items.len > 0) {
            return;
        }

        // Get leaf records from cache or load from disk
        var leafRecords: *LeafRecords = undefined;
        if (state.leafRecordsCache.get(leafId)) |cached| {
            leafRecords = cached;
        }
        else {
            if (try self.loadLeafRecords(io, log, leafId)) |loaded| {
                leafRecords = loaded;
            }
            else {
                leafRecords = try self.allocator.create(LeafRecords);
                leafRecords.* = .empty;
            }
            try state.leafRecordsCache.put(self.allocator, leafId, leafRecords);
        }

        // Binary search to find insertion point
        var left: i64 = 0;
        var right: i64 = @as(i64, @intCast(leafRecords.items.len)) - 1;
        var insertIndex: usize = leafRecords.items.len;

        while (left <= right) {
            const mid = @divFloor(left + right, 2);
            const compareResult = try self.compareValues(value, leafRecords.items[@intCast(mid)].value);
            if (compareResult < 0) {
                insertIndex = @intCast(mid);
                right = mid - 1;
            }
            else {
                left = mid + 1;
            }
        }

        try leafRecords.insert(self.allocator, insertIndex, newEntry);
        try state.dirtyLeafNodes.put(self.allocator, leafId, {});

        // If inserted at beginning, mark tree structure as changed
        if (insertIndex == 0 and leafRecords.items.len > 1) {
            state.treeStructureChanged = true;
        }

        self.totalEntries += 1;
        state.recordsAdded += 1;

        // If leaf exceeds split threshold, split it (keep in cache, don't save yet)
        if (@as(f64, @floatFromInt(leafRecords.items.len)) > PAGE_SIZE * LEAF_SPLIT_THRESHOLD) {
            // Split the node (splitLeafNodeInternal modifies leafRecords in place and returns the new node ID and entries)
            const splitResult = try self.splitLeafNodeInternal(io, leafId, leafNode, leafRecords);

            // Update cache with both split nodes
            // leafRecords now contains the first half (modified in place by splitLeafNode)
            try state.leafRecordsCache.put(self.allocator, leafId, leafRecords);
            try state.leafRecordsCache.put(self.allocator, splitResult.newNodeId, splitResult.newEntries);
            try state.dirtyLeafNodes.put(self.allocator, leafId, {});
            try state.dirtyLeafNodes.put(self.allocator, splitResult.newNodeId, {});

            state.treeStructureChanged = true;
        }

        // Flush at configured batch size
        if (state.recordsAdded % BUILD_BATCH_SIZE == 0) {
            try self.flushDirtyNodes(state);
        }
    }

    //
    // Returns true when the checkpoint lists a shard index as completed (`completedShards.includes(shardIndex)`).
    //
    fn isShardCompleted(checkpoint: *const IBuildCheckpoint, shardIndex: u32) bool {
        for (checkpoint.completedShards) |completedShard| {
            if (completedShard == @as(f64, @floatFromInt(shardIndex))) {
                return true;
            }
        }
        return false;
    }

    //
    // Builds the sort index by directly inserting records from the collection.
    //
    pub fn build(self: *SortIndex, io: std.Io, log: ILog, collection: *IBsonCollection) !void {
        // Load checkpoint if it exists (incremental build)
        var loadedCheckpoint = try self.loadCheckpoint(io, log);
        // The completed shards list is copied into the working list below; the parsed one is freed at the end.
        defer {
            if (loadedCheckpoint) |checkpointToFree| {
                self.allocator.free(checkpointToFree.completedShards);
            }
        }

        // If no checkpoint and index is already loaded, return early
        if (loadedCheckpoint == null and self.loaded) {
            return;
        }

        // Initialize or load index
        if (!self.loaded) {
            // Try to load existing index first (in case we're resuming from checkpoint)
            const loaded = try self.load(io, log);

            if (!loaded) {
                // No existing index - if checkpoint exists, it's stale (e.g., after rebuild)
                // Delete the stale checkpoint and start fresh
                if (loadedCheckpoint) |staleCheckpoint| {
                    self.deleteCheckpoint(io);
                    self.allocator.free(staleCheckpoint.completedShards);
                    loadedCheckpoint = null;
                }

                // Create new index
                // Clear any existing tree nodes to start fresh, freeing each one first: the map only holds pointers,
                // so clearing it would lose them.
                if (self.ownsRootPageId) {
                    if (self.rootPageId) |rootPageId| {
                        self.allocator.free(rootPageId);
                    }
                }
                self.rootPageId = null;
                self.ownsRootPageId = false;
                // The page ids stay alive until deinit: a caller may hold one that getPage returned.
                try self.retiredPageIds.ensureUnusedCapacity(self.allocator, self.treeNodes.count());
                for (self.treeNodes.keys(), self.treeNodes.values()) |pageId, node| {
                    self.retiredPageIds.appendAssumeCapacity(pageId);
                    self.freeTreeNode(node);
                }
                self.treeNodes.clearRetainingCapacity();

                // Create an empty root leaf node to start with (empty children array means it's a leaf)
                const emptyRoot = try self.allocator.create(IBTreeNode);
                emptyRoot.* = .{};

                const rootPageId = try self.uuidGenerator.generate(self.allocator, io); // Generate a new UUID for the root page ID.
                self.rootPageId = rootPageId;
                // The root is a key of treeNodes, which deinit frees with the map.
                self.ownsRootPageId = false;

                // Store in the tree nodes map
                try self.treeNodes.put(self.allocator, rootPageId, emptyRoot);

                // Create empty leaf records array
                const emptyRecords = try self.allocator.create(LeafRecords);
                emptyRecords.* = .empty;
                try self.updateLeaf(rootPageId, emptyRecords);

                self.totalEntries = 0;
                self.totalPages = 1; // Start with a single leaf page
            }
            // If loaded successfully, use existing index state
            // Note: this.loaded is set to true by load(), but we continue building if checkpoint exists
        }

        // Create initial checkpoint if it doesn't exist
        var checkpoint: IBuildCheckpoint = undefined;
        if (loadedCheckpoint) |existing| {
            checkpoint = existing;
        }
        else {
            checkpoint = .{
                .completedShards = &.{},
                .currentShard = null,
                .currentShardRecordIndex = 0,
                .totalRecordsProcessed = @floatFromInt(self.totalEntries),
                .lastUpdated = @floatFromInt(std.Io.Clock.real.now(io).toMilliseconds()),
            };
            try self.saveCheckpoint(io, &checkpoint);
        }
        var completedShards: std.ArrayList(f64) = .empty;
        defer completedShards.deinit(self.allocator);
        try completedShards.appendSlice(self.allocator, checkpoint.completedShards);

        // Temporarily set loaded to false to allow building to continue
        // We'll set it back to true at the end (or in finally block if aborted)
        self.loaded = false;

        var state: BuildState = .{};
        // The caches only hold pointers to records owned by leafCache or flushed into it, so only the maps' own
        // storage is freed here.
        defer state.leafRecordsCache.deinit(self.allocator);
        defer state.dirtyLeafNodes.deinit(self.allocator);

        // Iterate through shards and process records with checkpoint support
        var shardIndex: u32 = 0;
        var shards = collection.iterateShards();
        // The iterator frees its listed ids when it reaches the end; this frees them if the loop leaves early,
        // as an error from the body does. The keys are the map's own copies, including the ones added from the
        // shard cache.
        defer {
            if (shards.shardIdsToRead) |*shardIds| {
                var shardIdIterator = shardIds.keyIterator();
                while (shardIdIterator.next()) |shardIdKey| {
                    shards.collection.allocator.free(shardIdKey.*);
                }
                shardIds.deinit(shards.collection.allocator);
                shards.shardIdsToRead = null;
            }
        }
        while (try shards.next(io, log)) |shardRecords| {
            // Skip if shard is already completed
            if (isShardCompleted(&checkpoint, shardIndex)) {
                shardIndex += 1;
                continue;
            }

            // Determine starting record index for this shard
            var startIndex: f64 = 0;
            if (checkpoint.currentShard != null and checkpoint.currentShard.? == @as(f64, @floatFromInt(shardIndex))) {
                startIndex = checkpoint.currentShardRecordIndex;
            }

            // Process records in this shard starting from startIndex
            for (shardRecords, 0..) |shardRecord, recordIndex| {
                // Skip records before startIndex
                if (@as(f64, @floatFromInt(recordIndex)) < startIndex) {
                    continue;
                }

                // Process record
                try self.addRecordBatched(io, log, &state, shardRecord);

                // Save checkpoint every 1000 records (not every progress interval to avoid excessive I/O)
                if (state.recordsAdded % 1000 == 0) {
                    // Only flush if there are actually dirty nodes (avoid unnecessary I/O)
                    if (state.dirtyLeafNodes.count() > 0 or state.treeStructureChanged) {
                        try self.flushDirtyNodes(&state);
                    }

                    // Update checkpoint
                    checkpoint.currentShard = @floatFromInt(shardIndex);
                    checkpoint.currentShardRecordIndex = @floatFromInt(recordIndex + 1);
                    checkpoint.totalRecordsProcessed = @floatFromInt(state.recordsAdded);
                    checkpoint.completedShards = completedShards.items;
                    try self.saveCheckpoint(io, &checkpoint);

                    // Mark as loaded so getPage() works even after abort
                    if (isSet(self.rootPageId)) {
                        self.loaded = true;
                    }
                }

            }

            // Shard complete - mark it and update checkpoint
            try completedShards.append(self.allocator, @floatFromInt(shardIndex));
            checkpoint.completedShards = completedShards.items;
            checkpoint.currentShard = null;
            checkpoint.currentShardRecordIndex = 0;
            try self.saveCheckpoint(io, &checkpoint);

            shardIndex += 1;
        }

        // Final flush of any remaining dirty nodes (into batch state)
        try self.flushDirtyNodes(&state);

        // Save tree nodes and metadata (deferred)
        self.markDirty();

        // Flush all deferred writes to storage
        try self.commit(io, log);

        // Delete checkpoint on successful completion
        self.deleteCheckpoint(io);

        // Ensure index is marked as loaded
        self.loaded = true;

        self.loaded = true;
    }

    // Find the leftmost leaf node in the B-tree
    fn findLeftmostLeaf(self: *SortIndex) ?[]const u8 {
        const rootPageId = self.rootPageId orelse {
            return null;
        };

        var currentId = rootPageId;
        var currentNode = self.getNode(currentId) orelse {
            return null;
        };

        // Traverse down the leftmost path to a leaf
        while (currentNode.children.items.len > 0) {
            currentId = currentNode.children.items[0];
            currentNode = self.getNode(currentId) orelse {
                return null;
            };
        }

        return currentId;
    }

    //
    // Returns the result of a comparison for the sort direction (negated when descending).
    //
    // Compare values depending on the sort direction and type.
    // If type is 'date', string values will be converted to Date objects before comparison.
    // If type is 'string', values will be compared as strings.
    // If type is 'number', values will be compared as numbers.
    // If type is not set, it will be inferred from the values.
    //
    fn compareValues(self: *SortIndex, first: BsonValue, second: BsonValue) !i32 {
        var valueA: JsPrimitive = undefined;
        var valueB: JsPrimitive = undefined;
        var inferredType = self.type;

        // If type is not set, infer it from the values
        if (inferredType == null) {
            // Check if first value is a Date object
            if (js_value.isDate(first)) {
                inferredType = .date;
            }
            // Check if first value is a number
            else if (std.mem.eql(u8, js_value.typeOf(first), "number")) {
                inferredType = .number;
            }
            // Check if first value is a string
            else if (std.mem.eql(u8, js_value.typeOf(first), "string")) {
                inferredType = .string;
            }

            // Verify both values are compatible types
            if (inferredType == .date) {
                if (!js_value.isDate(second) and !std.mem.eql(u8, js_value.typeOf(second), "string")) {
                    const json1 = try js_value.jsonStringifyIndented(self.allocator, first);
                    defer self.allocator.free(json1);
                    const json2 = try js_value.jsonStringifyIndented(self.allocator, second);
                    defer self.allocator.free(json2);
                    return errors.throwError("Type mismatch in compareValues: first value is Date, second value is {s},\n{s}\n{s}", .{
                        js_value.typeOf(second),
                        json1,
                        json2,
                    });
                }
            }
            else if (inferredType == .number) {
                if (!std.mem.eql(u8, js_value.typeOf(second), "number")) {
                    const json1 = try js_value.jsonStringifyIndented(self.allocator, first);
                    defer self.allocator.free(json1);
                    const json2 = try js_value.jsonStringifyIndented(self.allocator, second);
                    defer self.allocator.free(json2);
                    return errors.throwError("Type mismatch in compareValues: first value is number, second value is {s},\n{s}\n{s}", .{
                        js_value.typeOf(second),
                        json1,
                        json2,
                    });
                }
            }
            else if (inferredType == .string) {
                if (!std.mem.eql(u8, js_value.typeOf(second), "string")) {
                    const json1 = try js_value.jsonStringifyIndented(self.allocator, first);
                    defer self.allocator.free(json1);
                    const json2 = try js_value.jsonStringifyIndented(self.allocator, second);
                    defer self.allocator.free(json2);
                    return errors.throwError("Type mismatch in compareValues: first value is string, second value is {s},\n{s}\n{s}", .{
                        js_value.typeOf(second),
                        json1,
                        json2,
                    });
                }
            }
        }

        // Convert values based on the specified or inferred type
        if (inferredType == .date) {
            // (Parsing a date string never throws, so no fallback is needed. A value that is not converted is kept and
            // converted with ToPrimitive, as the comparison operators below do.)
            valueA = try js_value.toPrimitive(self.allocator, first);
            if (first == .string) {
                valueA = .{ .number = js_value.parseDate(first.string) };
            }

            valueB = try js_value.toPrimitive(self.allocator, second);
            if (second == .string) {
                valueB = .{ .number = js_value.parseDate(second.string) };
            }
        }
        else if (inferredType == .string) {
            var compareResult: i32 = undefined;
            if (first == .string and second == .string) {
                // Both values are already strings, so compare them in place. Converting them with toString would
                // allocate and free two strings for every key at every tree level.
                compareResult = locale_compare.localeCompare(first.string, second.string);
            }
            else {
                // Convert to strings for string comparison
                const stringA = try js_value.toString(self.allocator, first);
                defer self.allocator.free(stringA);
                const stringB = try js_value.toString(self.allocator, second);
                defer self.allocator.free(stringB);

                // Use localeCompare for proper string comparison
                compareResult = locale_compare.localeCompare(stringA, stringB);
            }
            if (compareResult < 0) {
                return if (self.direction == .asc) -1 else 1;
            }
            if (compareResult > 0) {
                return if (self.direction == .asc) 1 else -1;
            }
            return 0;
        }
        else if (inferredType == .number) {
            // Convert to numbers for numeric comparison
            const numberA = try js_value.toNumber(self.allocator, first);
            const numberB = try js_value.toNumber(self.allocator, second);

            // Handle NaN cases - treat NaN as smaller than any number
            if (std.math.isNan(numberA) and std.math.isNan(numberB)) {
                return 0;
            }
            if (std.math.isNan(numberA)) {
                return if (self.direction == .asc) -1 else 1;
            }
            if (std.math.isNan(numberB)) {
                return if (self.direction == .asc) 1 else -1;
            }
            valueA = .{ .number = numberA };
            valueB = .{ .number = numberB };
        }
        else {
            valueA = try js_value.toPrimitive(self.allocator, first);
            valueB = try js_value.toPrimitive(self.allocator, second);
        }

        if (js_value.primitiveLessThan(valueA, valueB)) {
            return if (self.direction == .asc) -1 else 1;
        }
        if (js_value.primitiveLessThan(valueB, valueA)) {
            return if (self.direction == .asc) 1 else -1;
        }
        return 0;
    }

    // Save leaf records to separate file using serialization library while preserving exact binary format
    //
    // Serializer function for leaf records (without version, as save() handles that)
    //
    fn serializeLeafRecords(allocator: std.mem.Allocator, leafRecords: *LeafRecords, serializer: ISerializer) anyerror!void {
        // Write record count (4 bytes LE)
        try serializer.writeUInt32(@intCast(leafRecords.items.len));

        // Write each record
        for (leafRecords.items) |entry| {
            // Write record ID with length prefix
            try serializer.writeBuffer(entry._id);

            // Write value as BSON with length prefix. The document borrows the entry's value, so only its field list
            // is freed.
            var valueDocument = try BsonDocument.fromFields(allocator, &.{.{ .key = "value", .value = entry.value }});
            defer valueDocument.deinitFields(allocator);
            try serializer.writeBSON(valueDocument);

            // Write record as BSON with length prefix
            try serializer.writeBSON(entry.fields);
        }
    }

    //
    // Updates the leaf records in the cache and marks it dirty for the next commit.
    //
    fn updateLeaf(self: *SortIndex, pageId: []const u8, leafRecords: *LeafRecords) !void {
        try self.leafCache.put(self.allocator, pageId, .{ .records = leafRecords, .dirty = true });
        self.markDirty();
    }

    //
    // Copies a value into memory the allocator owns, so a loaded entry can free it with BsonValue.deinit.
    //
    fn copyLoadedValue(allocator: std.mem.Allocator, value: BsonValue) std.mem.Allocator.Error!BsonValue {
        return switch (value) {
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
            .array => |elements| {
                const copied = try allocator.alloc(BsonValue, elements.len);
                errdefer allocator.free(copied);
                for (elements, 0..) |element, elementIndex| {
                    copied[elementIndex] = try copyLoadedValue(allocator, element);
                }
                return .{ .array = copied };
            },
            .document => |document| blk: {
                var copied: BsonDocument = .empty;
                errdefer copied.deinit(allocator);
                for (document.fields.items) |field| {
                    try copied.putOwnedKey(allocator, try allocator.dupe(u8, field.key), try copyLoadedValue(allocator, field.value));
                }
                break :blk .{ .document = copied };
            },
            .binary => |binary| .{ .binary = .{ .subType = binary.subType, .data = try allocator.dupe(u8, binary.data) } },
            else => value,
        };
    }

    //
    // Deserializer function for leaf records
    //
    fn deserializeLeafRecords(allocator: std.mem.Allocator, self: *SortIndex, deserializer: IDeserializer) anyerror!*LeafRecords {
        _ = self;
        // Read record count (4 bytes LE)
        const recordCount = try deserializer.readUInt32();

        const leafRecords = try allocator.create(LeafRecords);
        leafRecords.* = .empty;

        // Read each record
        var recordIndex: u32 = 0;
        while (recordIndex < recordCount) : (recordIndex += 1) {
            // Read record ID with length prefix
            const recordId = try allocator.dupe(u8, try deserializer.readBuffer());

            // Read value BSON with length prefix. The value is copied out of the document, which is then freed, so the
            // entry owns the value and nothing else points into the document.
            const valueObj = try deserializer.readBSON();
            defer {
                var mutableValueObj = valueObj;
                mutableValueObj.deinit(allocator);
            }
            const value = try copyLoadedValue(allocator, valueObj.get("value") orelse BsonValue.undefined);

            // Read record BSON with length prefix
            const fields = try deserializer.readBSON();

            try leafRecords.append(allocator, .{
                ._id = recordId,
                .value = value,
                .fields = fields,
                .ownsData = true,
            });
        }

        return leafRecords;
    }

    //
    // The deserializers for every supported version of a leaf page file.
    //
    const leaf_deserializers = [_]serialization.DeserializerEntry(*LeafRecords, *SortIndex){
        .{ .version = 1, .deserializer = deserializeLeafRecords },
    };

    //
    // Loads leaf records: from cache if present, else from storage (and caches the result).
    //
    fn loadLeafRecords(self: *SortIndex, io: std.Io, log: ILog, pageId: []const u8) !?*LeafRecords {
        if (self.leafCache.get(pageId)) |cached| {
            return cached.records;
        }
        const filePath = try storage_zig.storage_factory.pathJoin(self.allocator, &.{ self.indexDirectory, pageId });
        defer self.allocator.free(filePath);
        const loadResult = try serialization.loadWithBuffer(
            *LeafRecords,
            self.allocator,
            io,
            log,
            self.storage,
            filePath,
            "IDXP",
            self,
            &leaf_deserializers,
        );
        // The deserializer copies every entry out of the file, so the file buffer is no longer needed.
        if (loadResult.buffer) |buffer| {
            self.allocator.free(buffer);
        }
        const leafRecords = loadResult.data;
        if (leafRecords) |loaded| {
            try self.leafCache.put(self.allocator, pageId, .{ .records = loaded, .dirty = false });
        }
        return leafRecords;
    }

    //
    // Marks the leaf for deletion by setting its records to empty and dirty to true.
    // The file will be deleted from storage on the next commit.
    //
    fn markLeafForDelete(self: *SortIndex, leafId: []const u8) !void {
        // Reuse the records already cached for the leaf (they are empty by the time this is called) so the records
        // object is freed once, by commit when it deletes the leaf, rather than being replaced and leaked.
        if (self.leafCache.getPtr(leafId)) |existing| {
            existing.records.clearRetainingCapacity();
            existing.dirty = true;
            self.markDirty();
            return;
        }
        const emptyRecords = try self.allocator.create(LeafRecords);
        emptyRecords.* = .empty;
        try self.leafCache.put(self.allocator, leafId, .{ .records = emptyRecords, .dirty = true });
        self.markDirty();
    }

    //
    // Returns true if there are uncommitted changes.
    //
    pub fn dirty(self: *const SortIndex) bool {
        return self._dirty;
    }

    //
    // Writes all dirty leaves and tree to storage, deletes marked leaves.
    // Dirty flags are cleared; the leaf cache remains populated for fast subsequent reads.
    //
    pub fn commit(self: *SortIndex, io: std.Io, log: ILog) !void {
        const rootPageId = self.rootPageId orelse {
            return errors.throwError("Root page ID is not set. Cannot save tree.", .{});
        };

        //
        // Save leaf nodes.
        //
        var deletedLeafIds: std.ArrayList([]const u8) = .empty;
        defer deletedLeafIds.deinit(self.allocator);
        var leafEntries = self.leafCache.iterator();
        while (leafEntries.next()) |leafEntry| {
            const leafId = leafEntry.key_ptr.*;
            const entry = leafEntry.value_ptr;
            if (entry.dirty) {
                if (entry.records.items.len == 0) {
                    // Leaf was marked for deletion.
                    const filePath = try storage_zig.storage_factory.pathJoin(self.allocator, &.{ self.indexDirectory, leafId });
                    defer self.allocator.free(filePath);
                    try self.storage.deleteFile(self.allocator, io, filePath);
                    try deletedLeafIds.append(self.allocator, leafId);
                }
                else {
                    // Leaf records were updated.
                    const filePath = try storage_zig.storage_factory.pathJoin(self.allocator, &.{ self.indexDirectory, leafId });
                    defer self.allocator.free(filePath);
                    try serialization.save(
                        self.allocator,
                        io,
                        log,
                        self.storage,
                        filePath,
                        entry.records,
                        1,
                        "IDXP",
                        serializeLeafRecords,
                    );
                    entry.dirty = false;
                }
            }
        }
        for (deletedLeafIds.items) |deletedLeafId| {
            if (self.leafCache.fetchOrderedRemove(deletedLeafId)) |removedEntry| {
                freeLeafRecords(self.allocator, removedEntry.value.records);
            }
        }

        //
        // Save the tree.
        //
        const treeData: ITreeData = .{
            .totalEntries = self.totalEntries,
            .totalPages = self.totalPages,
            .rootPageId = rootPageId,
            .fieldName = self.fieldName,
            .direction = @tagName(self.direction),
            .type = self.type,
            .treeNodes = self.treeNodes,
        };
        try serialization.save(
            self.allocator,
            io,
            log,
            self.storage,
            self.treeFilePath,
            treeData,
            2,
            "IDXT",
            serializeTree,
        );

        //
        // No longer dirty.
        //
        self._dirty = false;
    }

    // Get a node from cache or map
    fn getNode(self: *SortIndex, pageId: []const u8) ?*IBTreeNode {
        return self.treeNodes.get(pageId);
    }

    //
    // Get a page of records from the collection using the sort index.
    //
    pub fn getPage(self: *SortIndex, io: std.Io, log: ILog, pageIdOption: ?[]const u8) !ISortIndexResult {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return .{ .records = &.{}, .totalRecords = 0, .currentPageId = "", .totalPages = 0 };
        }

        // If pageId is not provided or invalid, find the leftmost leaf (first page)
        var pageId: []const u8 = undefined;
        if (!isSet(pageIdOption)) {
            pageId = self.findLeftmostLeaf() orelse {
                return .{
                    .records = &.{},
                    .totalRecords = self.totalEntries,
                    .currentPageId = "",
                    .totalPages = self.totalPages,
                    .nextPageId = null,
                    .previousPageId = null,
                };
            };
        }
        else {
            pageId = pageIdOption.?;
        }

        // Get the current page node
        const maybeNode = self.getNode(pageId);
        if (maybeNode == null or maybeNode.?.children.items.len > 0) { // Not a leaf if it has children
            return .{
                .records = &.{},
                .totalRecords = self.totalEntries,
                .currentPageId = pageId,
                .totalPages = self.totalPages,
                .nextPageId = null,
                .previousPageId = null,
            };
        }
        const node = maybeNode.?;

        // Get the records from the leaf records file
        const leafRecords = try self.loadLeafRecords(io, log, pageId) orelse {
            return .{
                .records = &.{},
                .totalRecords = self.totalEntries,
                .currentPageId = pageId,
                .totalPages = self.totalPages,
                .nextPageId = null,
                .previousPageId = null,
            };
        };

        // Get next page ID from the node's nextLeaf property
        const nextPageId = node.nextLeaf;

        // Get previous page ID directly from the node's previousLeaf property
        const previousPageId = node.previousLeaf;

        // Return the result with pagination info
        const records = try self.allocator.alloc(ISortIndexRecord, leafRecords.items.len);
        for (leafRecords.items, 0..) |entry, entryIndex| {
            records[entryIndex] = try self.toSortIndexRecord(entry);
        }
        return .{
            .records = records,
            .totalRecords = self.totalEntries,
            .currentPageId = pageId,
            .totalPages = self.totalPages,
            .nextPageId = nextPageId,
            .previousPageId = previousPageId,
        };
    }

    //
    // Delete the entire index
    //
    pub fn drop(self: *SortIndex, io: std.Io) !bool {
        const existed = try self.storage.dirExists(self.allocator, io, self.indexDirectory);
        if (existed) {
            try self.storage.deleteDir(self.allocator, io, self.indexDirectory);
        }

        self.totalEntries = 0;
        self.totalPages = 0;
        self.loaded = false;
        self._loadAttempted = false;
        // Free every node before clearing the map: the map only holds pointers, so clearing it would lose them.
        if (self.ownsRootPageId) {
            if (self.rootPageId) |rootPageId| {
                self.allocator.free(rootPageId);
            }
        }
        // The root page id pointed at a node that is now gone.
        self.rootPageId = null;
        self.ownsRootPageId = false;
        // The page ids stay alive until deinit: a caller may hold one that getPage returned.
        try self.retiredPageIds.ensureUnusedCapacity(self.allocator, self.treeNodes.count());
        for (self.treeNodes.keys(), self.treeNodes.values()) |pageId, node| {
            self.retiredPageIds.appendAssumeCapacity(pageId);
            self.freeTreeNode(node);
        }
        self.treeNodes.clearRetainingCapacity();
        return existed;
    }

    //
    // Updates a record in the index without rebuilding the entire index
    // If the indexed field value has changed, the record will be removed and added again
    //
    pub fn updateRecord(self: *SortIndex, io: std.Io, log: ILog, record: IInternalRecord, oldRecord: ?IInternalRecord) !void {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return;
        }

        const recordId = record._id;
        var oldField: ?IFieldValue = null;
        if (oldRecord) |existingRecord| {
            oldField = getFieldValue(existingRecord.fields, self.fieldName);
        }

        // First remove old record completely
        var recordRemoved = false;
        if (oldField != null) {
            const oldValue = oldField.?.value;
            // First try to quickly find the specific leaf
            if (try self.findLeafForValue(oldValue)) |leafId| {
                const leafNode = self.getNode(leafId);
                const leafRecords = try self.loadLeafRecords(io, log, leafId);

                if (leafNode != null and leafNode.?.children.items.len == 0 and leafRecords != null) {
                    // Find the entry with matching ID
                    const entryIndex = findEntryIndex(leafRecords.?, recordId);

                    if (entryIndex != null) {
                        // Remove the entry, freeing it when it was loaded from a leaf file.
                        var removedEntry = leafRecords.?.orderedRemove(entryIndex.?);
                        if (removedEntry.ownsData) {
                            self.allocator.free(removedEntry._id);
                            removedEntry.value.deinit(self.allocator);
                            removedEntry.fields.deinit(self.allocator);
                        }

                        // Check if the leaf node is now empty and needs to be removed
                        if (leafRecords.?.items.len == 0 and self.totalPages > 1) {
                            // Find the previous and next leaf nodes to update pointers
                            // instead of loading all pages, we need to:
                            // 1. Find previous leaf (by navigating the tree and checking nextLeaf)
                            var prevLeafId: ?[]const u8 = null;

                            // Start from the leftmost leaf and follow nextLeaf pointers
                            var currentId = self.findLeftmostLeaf() orelse {
                                return errors.throwError("Left most leaf not found", .{});
                            };
                            var currentNode = self.getNode(currentId);

                            // Walk the chain until we find the leaf that points to our target
                            while (currentNode != null and !std.mem.eql(u8, currentId, leafId)) {
                                if (samePageId(currentNode.?.nextLeaf, leafId)) {
                                    prevLeafId = currentId;
                                    break;
                                }

                                if (!isSet(currentNode.?.nextLeaf)) {
                                    break;
                                }
                                currentId = currentNode.?.nextLeaf.?;
                                currentNode = self.getNode(currentId);
                            }

                            // If we found a previous leaf, update its nextLeaf pointer
                            if (isSet(prevLeafId)) {
                                const prevLeafNode = self.getNode(prevLeafId.?);
                                if (prevLeafNode != null and prevLeafNode.?.children.items.len == 0) {
                                    // Update the next pointer to skip this empty node
                                    const copiedNextLeaf: ?[]const u8 = if (leafNode.?.nextLeaf) |nextLeaf| try self.allocator.dupe(u8, nextLeaf) else null;
                                    if (prevLeafNode.?.nextLeaf) |oldNextLeaf| {
                                        if (self.ownsPageId(oldNextLeaf)) {
                                            self.allocator.free(oldNextLeaf);
                                        }
                                    }
                                    prevLeafNode.?.nextLeaf = copiedNextLeaf;
                                    self.markDirty();
                                }
                            }

                            // Update the previousLeaf pointer of the next node
                            if (isSet(leafNode.?.nextLeaf)) {
                                const nextLeafNode = self.getNode(leafNode.?.nextLeaf.?);
                                if (nextLeafNode != null and nextLeafNode.?.children.items.len == 0) {
                                    var copiedPreviousLeaf = prevLeafId;
                                    if (isSet(prevLeafId)) {
                                        copiedPreviousLeaf = try self.allocator.dupe(u8, prevLeafId.?);
                                    }
                                    if (nextLeafNode.?.previousLeaf) |oldPreviousLeaf| {
                                        if (self.ownsPageId(oldPreviousLeaf)) {
                                            self.allocator.free(oldPreviousLeaf);
                                        }
                                    }
                                    nextLeafNode.?.previousLeaf = copiedPreviousLeaf;
                                    self.markDirty();
                                }
                            }

                            // Remove leaf records file
                            try self.markLeafForDelete(leafId);

                            // Remove the node from the treeNodes map, freeing the node. The page id stays alive
                            // until deinit: a caller may still hold one that getPage returned (those slices are
                            // borrowed).
                            if (self.treeNodes.fetchOrderedRemove(leafId)) |removed| {
                                const removedLeafNode = removed.value;
                                // Keep the page id alive: a caller may still hold one that getPage returned. The
                                // traversed id can be a parent's copy of it, so the map's own key is the one retired.
                                try self.retiredPageIds.append(self.allocator, removed.key);
                                self.freeTreeNode(removedLeafNode);
                            }

                            // Decrement total pages since we're effectively removing this page
                            self.totalPages -= 1;
                        }
                        else {
                            // Update leaf records
                            try self.updateLeaf(leafId, leafRecords.?);
                        }

                        // Decrement total entries
                        self.totalEntries -= 1;
                        recordRemoved = true;
                    }
                }
            }

            // If we didn't find the record in the expected leaf, we need to check all pages with the same value
            if (!recordRemoved) {
                // We need to find the pages that might contain records with this value
                // First, get all records with this value
                const matchingValues = try self.findByValue(io, log, oldValue, oldField.?.identity);
                // The results are the caller's: the slice and each record's field list are freed here. The keys and
                // values in them are borrowed from the leaf entries, so only the field lists are freed.
                defer {
                    for (matchingValues) |*matchingValue| {
                        matchingValue.deinitFields(self.allocator);
                    }
                    self.allocator.free(matchingValues);
                }
                if (matchingValues.len > 0) {
                    // Start with the leftmost leaf and traverse the chain
                    var currentId = self.findLeftmostLeaf() orelse {
                        return errors.throwError("Left most leaf not found.", .{});
                    };
                    var currentNode = self.getNode(currentId);

                    // Keep track of previous node for updating nextLeaf pointers
                    var prevNodeId: ?[]const u8 = null;

                    while (currentNode != null) {
                        if (currentNode.?.children.items.len == 0) {
                            const leafRecords = try self.loadLeafRecords(io, log, currentId);
                            if (leafRecords != null) {
                                // Find the entry with matching ID
                                const entryIndex = findEntryIndex(leafRecords.?, recordId);

                                if (entryIndex != null) {
                                    // Remove the entry, freeing it when it was loaded from a leaf file.
                                    var removedEntry = leafRecords.?.orderedRemove(entryIndex.?);
                                    if (removedEntry.ownsData) {
                                        self.allocator.free(removedEntry._id);
                                        removedEntry.value.deinit(self.allocator);
                                        removedEntry.fields.deinit(self.allocator);
                                    }

                                    // Check if the leaf node is now empty and needs to be removed
                                    if (leafRecords.?.items.len == 0 and self.totalPages > 1) {
                                        // If we have a previous node, update its nextLeaf pointer
                                        if (isSet(prevNodeId)) {
                                            const prevNode = self.getNode(prevNodeId.?);
                                            if (prevNode != null and prevNode.?.children.items.len == 0) {
                                                const copiedNextLeaf: ?[]const u8 = if (currentNode.?.nextLeaf) |nextLeaf| try self.allocator.dupe(u8, nextLeaf) else null;
                                                if (prevNode.?.nextLeaf) |oldNextLeaf| {
                                                    if (self.ownsPageId(oldNextLeaf)) {
                                                        self.allocator.free(oldNextLeaf);
                                                    }
                                                }
                                                prevNode.?.nextLeaf = copiedNextLeaf;
                                                self.markDirty();
                                            }
                                        }

                                        // Update the previousLeaf pointer of the next node
                                        if (isSet(currentNode.?.nextLeaf)) {
                                            const nextNode = self.getNode(currentNode.?.nextLeaf.?);
                                            if (nextNode != null and nextNode.?.children.items.len == 0) {
                                                var copiedPreviousLeaf = prevNodeId;
                                                if (isSet(prevNodeId)) {
                                                    copiedPreviousLeaf = try self.allocator.dupe(u8, prevNodeId.?);
                                                }
                                                if (nextNode.?.previousLeaf) |oldPreviousLeaf| {
                                                    if (self.ownsPageId(oldPreviousLeaf)) {
                                                        self.allocator.free(oldPreviousLeaf);
                                                    }
                                                }
                                                nextNode.?.previousLeaf = copiedPreviousLeaf;
                                                self.markDirty();
                                            }
                                        }

                                        // Remove leaf records file
                                        try self.markLeafForDelete(currentId);

                                        // Remove the node from the treeNodes map, freeing the node. The page id stays
                                        // alive until deinit: a caller may still hold one that getPage returned
                                        // (those slices are borrowed).
                                        if (self.treeNodes.fetchOrderedRemove(currentId)) |removed| {
                                            const removedLeafNode = removed.value;
                                            // Keep the page id alive: a caller may still hold one that getPage
                                            // returned. The traversed id can be a parent's copy of it, so the
                                            // map's own key is the one retired.
                                            try self.retiredPageIds.append(self.allocator, removed.key);
                                            self.freeTreeNode(removedLeafNode);
                                        }

                                        // Decrement total pages since we're effectively removing this page
                                        self.totalPages -= 1;
                                    }
                                    else {
                                        // Update leaf records
                                        try self.updateLeaf(currentId, leafRecords.?);
                                    }

                                    // Decrement total entries
                                    self.totalEntries -= 1;
                                    recordRemoved = true;
                                    break; // Found and removed the record
                                }
                            }
                        }

                        // Move to the next leaf
                        if (!isSet(currentNode.?.nextLeaf)) {
                            break;
                        }
                        prevNodeId = currentId;
                        currentId = currentNode.?.nextLeaf.?;
                        currentNode = self.getNode(currentId);
                    }
                }
            }
        }

        // Now add the record with the new value
        try self.addRecord(io, log, record);
    }

    //
    // Deletes a record from the index without rebuilding the entire index
    // @param recordId The ID of the record to delete
    // @param value The value of the indexed field, used to help locate the record
    //
    pub fn deleteRecord(self: *SortIndex, io: std.Io, log: ILog, recordId: []const u8, oldRecord: IInternalRecord) !void {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return;
        }

        const field = getFieldValue(oldRecord.fields, self.fieldName) orelse {
            // Just assume the record is not indexed.
            return;
        };
        const value = field.value;

        var recordDeleted = false;

        // First try to find the record in the expected leaf
        if (try self.findLeafForValue(value)) |leafId| {
            const leafNode = self.getNode(leafId);
            const leafRecords = try self.loadLeafRecords(io, log, leafId);

            if (leafNode != null and leafNode.?.children.items.len == 0 and leafRecords != null) {
                // Find the entry with matching ID
                const entryIndex = findEntryIndex(leafRecords.?, recordId);

                if (entryIndex != null) {
                    // Remove the entry, freeing it when it was loaded from a leaf file.
                    var removedEntry = leafRecords.?.orderedRemove(entryIndex.?);
                    if (removedEntry.ownsData) {
                        self.allocator.free(removedEntry._id);
                        removedEntry.value.deinit(self.allocator);
                        removedEntry.fields.deinit(self.allocator);
                    }

                    // If this was the first entry and there are more entries,
                    // update the key in parent nodes
                    if (entryIndex.? == 0 and leafRecords.?.items.len > 0) {
                        try self.updateKeyInParents(leafId, value, leafRecords.?.items[0].value);
                    }

                    // Check if the leaf node is now empty and needs to be removed
                    if (leafRecords.?.items.len == 0 and self.totalPages > 1) {
                        // Find the previous leaf (by navigating the tree and checking nextLeaf)
                        var prevLeafId: ?[]const u8 = "";

                        // Start from the leftmost leaf and follow nextLeaf pointers
                        var currentId = self.findLeftmostLeaf() orelse {
                            return errors.throwError("Left most leaf not found", .{});
                        };

                        var currentNode = self.getNode(currentId);

                        // Walk the chain until we find the leaf that points to our target
                        while (currentNode != null and !std.mem.eql(u8, currentId, leafId)) {
                            if (samePageId(currentNode.?.nextLeaf, leafId)) {
                                prevLeafId = currentId;
                                break;
                            }

                            if (!isSet(currentNode.?.nextLeaf)) {
                                break;
                            }
                            currentId = currentNode.?.nextLeaf.?;
                            currentNode = self.getNode(currentId);
                        }

                        // If we found a previous leaf, update its nextLeaf pointer
                        if (isSet(prevLeafId)) {
                            const prevLeafNode = self.getNode(prevLeafId.?);
                            if (prevLeafNode != null and prevLeafNode.?.children.items.len == 0) {
                                // Update the next pointer to skip this empty node
                                const copiedNextLeaf: ?[]const u8 = if (leafNode.?.nextLeaf) |nextLeaf| try self.allocator.dupe(u8, nextLeaf) else null;
                                if (prevLeafNode.?.nextLeaf) |oldNextLeaf| {
                                    if (self.ownsPageId(oldNextLeaf)) {
                                        self.allocator.free(oldNextLeaf);
                                    }
                                }
                                prevLeafNode.?.nextLeaf = copiedNextLeaf;
                                self.markDirty();
                            }
                        }

                        // Update the previousLeaf pointer of the next node
                        if (isSet(leafNode.?.nextLeaf)) {
                            const nextLeafNode = self.getNode(leafNode.?.nextLeaf.?);
                            if (nextLeafNode != null and nextLeafNode.?.children.items.len == 0) {
                                var copiedPreviousLeaf = prevLeafId;
                                if (isSet(prevLeafId)) {
                                    copiedPreviousLeaf = try self.allocator.dupe(u8, prevLeafId.?);
                                }
                                if (nextLeafNode.?.previousLeaf) |oldPreviousLeaf| {
                                    if (self.ownsPageId(oldPreviousLeaf)) {
                                        self.allocator.free(oldPreviousLeaf);
                                    }
                                }
                                nextLeafNode.?.previousLeaf = copiedPreviousLeaf;
                                self.markDirty();
                            }
                        }

                        // Remove leaf records file
                        try self.markLeafForDelete(leafId);

                        // Remove the node from the treeNodes map, freeing the node. The page id stays alive
                        // until deinit: a caller may still hold one that getPage returned (those slices are
                        // borrowed).
                        if (self.treeNodes.fetchOrderedRemove(leafId)) |removed| {
                            const removedLeafNode = removed.value;
                            // Keep the page id alive: a caller may still hold one that getPage returned. The
                            // traversed id can be a parent's copy of it, so the map's own key is the one retired.
                            try self.retiredPageIds.append(self.allocator, removed.key);
                            self.freeTreeNode(removedLeafNode);
                        }

                        // Decrement total pages since we're effectively removing this page
                        self.totalPages -= 1;
                    }
                    else {
                        // Update the leaf records
                        try self.updateLeaf(leafId, leafRecords.?);
                    }

                    // Decrement total entries
                    self.totalEntries -= 1;

                    recordDeleted = true;
                }
            }
        }

        // If we didn't find the record in the expected leaf, try other leaves with matching values
        if (!recordDeleted) {
            // First, get all records with this value
            const matchingValues = try self.findByValue(io, log, value, field.identity);
            // The results are the caller's: the slice and each record's field list are freed here. The keys and
            // values in them are borrowed from the leaf entries, so only the field lists are freed.
            defer {
                for (matchingValues) |*matchingValue| {
                    matchingValue.deinitFields(self.allocator);
                }
                self.allocator.free(matchingValues);
            }

            // If there are records with this value, we need to search through the leaves
            if (matchingValues.len > 0) {
                // Start with the leftmost leaf and traverse the chain
                var currentId = self.findLeftmostLeaf() orelse {
                    return errors.throwError("Left most leaf not found.", .{});
                };

                var currentNode = self.getNode(currentId);

                // Keep track of previous node for updating nextLeaf pointers
                var prevNodeId: ?[]const u8 = "";

                while (currentNode != null) {
                    if (currentNode.?.children.items.len == 0) {
                        const leafRecords = try self.loadLeafRecords(io, log, currentId);
                        if (leafRecords != null) {
                            // Find the entry with matching ID
                            const entryIndex = findEntryIndex(leafRecords.?, recordId);

                            if (entryIndex != null) {
                                // Remove the entry, freeing it when it was loaded from a leaf file.
                                var removedEntry = leafRecords.?.orderedRemove(entryIndex.?);
                                if (removedEntry.ownsData) {
                                    self.allocator.free(removedEntry._id);
                                    removedEntry.value.deinit(self.allocator);
                                    removedEntry.fields.deinit(self.allocator);
                                }

                                // If this was the first entry and there are more entries,
                                // update the key in parent nodes
                                if (entryIndex.? == 0 and leafRecords.?.items.len > 0) {
                                    try self.updateKeyInParents(currentId, value, leafRecords.?.items[0].value);
                                }

                                // Check if the leaf node is now empty and needs to be removed
                                if (leafRecords.?.items.len == 0 and self.totalPages > 1) {
                                    // If we have a previous node, update its nextLeaf pointer
                                    if (isSet(prevNodeId)) {
                                        const prevNode = self.getNode(prevNodeId.?);
                                        if (prevNode != null and prevNode.?.children.items.len == 0) {
                                            const copiedNextLeaf: ?[]const u8 = if (currentNode.?.nextLeaf) |nextLeaf| try self.allocator.dupe(u8, nextLeaf) else null;
                                            if (prevNode.?.nextLeaf) |oldNextLeaf| {
                                                if (self.ownsPageId(oldNextLeaf)) {
                                                    self.allocator.free(oldNextLeaf);
                                                }
                                            }
                                            prevNode.?.nextLeaf = copiedNextLeaf;
                                            self.markDirty();
                                        }
                                    }

                                    // Update the previousLeaf pointer of the next node
                                    if (isSet(currentNode.?.nextLeaf)) {
                                        const nextNode = self.getNode(currentNode.?.nextLeaf.?);
                                        if (nextNode != null and nextNode.?.children.items.len == 0) {
                                            var copiedPreviousLeaf = prevNodeId;
                                            if (isSet(prevNodeId)) {
                                                copiedPreviousLeaf = try self.allocator.dupe(u8, prevNodeId.?);
                                            }
                                            if (nextNode.?.previousLeaf) |oldPreviousLeaf| {
                                                if (self.ownsPageId(oldPreviousLeaf)) {
                                                    self.allocator.free(oldPreviousLeaf);
                                                }
                                            }
                                            nextNode.?.previousLeaf = copiedPreviousLeaf;
                                            self.markDirty();
                                        }
                                    }

                                    // Remove leaf records file
                                    try self.markLeafForDelete(currentId);

                                    // Remove the node from the treeNodes map, freeing the node. The page id stays
                                    // alive until deinit: a caller may still hold one that getPage returned
                                    // (those slices are borrowed).
                                    if (self.treeNodes.fetchOrderedRemove(currentId)) |removed| {
                                        const removedLeafNode = removed.value;
                                        // Keep the page id alive: a caller may still hold one that getPage
                                        // returned. The traversed id can be a parent's copy of it, so the
                                        // map's own key is the one retired.
                                        try self.retiredPageIds.append(self.allocator, removed.key);
                                        self.freeTreeNode(removedLeafNode);
                                    }

                                    // Decrement total pages since we're effectively removing this page
                                    self.totalPages -= 1;
                                }
                                else {
                                    // Update the leaf records
                                    try self.updateLeaf(currentId, leafRecords.?);
                                }

                                // Decrement total entries
                                self.totalEntries -= 1;

                                recordDeleted = true;
                                break; // Found and removed the record
                            }
                        }
                    }

                    // Move to the next leaf
                    if (!isSet(currentNode.?.nextLeaf)) {
                        break;
                    }
                    prevNodeId = currentId;
                    currentId = currentNode.?.nextLeaf.?;
                    currentNode = self.getNode(currentId);
                }
            }
        }

        // Update metadata if we found and removed a record
        if (recordDeleted) {
            self.markDirty();
        }
    }

    //
    // Finds the leaf node that would contain a value
    //
    fn findLeafForValue(self: *SortIndex, value: BsonValue) !?[]const u8 {
        const rootPageId = self.rootPageId orelse {
            return null;
        };

        const rootNode = self.getNode(rootPageId) orelse {
            return null;
        };

        var currentId = rootPageId;
        var currentNode = rootNode;

        // Traverse down to leaf
        while (currentNode.children.items.len > 0) {
            // Find the appropriate child based on the value
            var childIndex: usize = 0;

            for (currentNode.keys.items, 0..) |key, keyIndex| {
                if (try self.compareValues(value, key) >= 0) {
                    childIndex = keyIndex + 1;
                }
                else {
                    break;
                }
            }

            if (childIndex >= currentNode.children.items.len) {
                childIndex = currentNode.children.items.len - 1;
            }

            currentId = currentNode.children.items[childIndex];
            currentNode = self.getNode(currentId) orelse {
                return null;
            };
        }

        return currentId;
    }

    //
    // Updates a key value in parent nodes when the first entry in a leaf changes
    // This is essential for maintaining the B-tree structure when the minimum key in a leaf node changes
    // Using parent references for efficient traversal
    //
    fn updateKeyInParents(self: *SortIndex, nodeId: []const u8, oldKey: BsonValue, newKey: BsonValue) !void {
        if (nodeId.len == 0) {
            return;
        }

        const node = self.getNode(nodeId) orelse {
            return;
        };
        const parentId = node.parentId orelse {
            return;
        };
        if (parentId.len == 0) {
            return;
        }

        const parentNode = self.getNode(parentId) orelse {
            return;
        };

        // Find the index of the key that references this node
        // If this isn't the leftmost child (i > 0), it has a key in the parent
        if (indexOfChild(parentNode.children.items, nodeId)) |childIndex| {
            if (childIndex > 0 and try self.compareValues(parentNode.keys.items[childIndex - 1], oldKey) == 0) {
                // The node owns its keys, so the new key is copied and the owned key it replaces is freed.
                const copiedKey = try copyLoadedValue(self.allocator, newKey);
                parentNode.keys.items[childIndex - 1].deinit(self.allocator);
                parentNode.keys.items[childIndex - 1] = copiedKey;
                self.markDirty();
            }
        }

        // Recursively update parent nodes if needed
        try self.updateKeyInParents(parentId, oldKey, newKey);
    }

    //
    // Adds a new record to the index without rebuilding the entire index
    //
    pub fn addRecord(self: *SortIndex, io: std.Io, log: ILog, record: IInternalRecord) !void {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return;
        }

        const recordId = record._id;

        // If the field doesn't exist in the record, don't add it to the index
        const fieldValue = getFieldValue(record.fields, self.fieldName) orelse {
            return;
        };
        const value = fieldValue.value;

        // Create the new entry
        const newEntry: ISortedIndexEntry = .{
            ._id = recordId,
            .value = value,
            .fields = record.fields,
            .valueIdentity = fieldValue.identity,
        };

        // Find the leaf node where this record belongs
        const leafId = try self.findLeafForValue(value) orelse {
            return; // Should not happen with a properly initialized tree
        };

        const leafNode = self.getNode(leafId) orelse {
            return;
        };
        if (leafNode.children.items.len > 0) {
            return;
        }

        // Get the leaf records
        var leafRecords: *LeafRecords = undefined;
        if (try self.loadLeafRecords(io, log, leafId)) |loaded| {
            leafRecords = loaded;
        }
        else {
            leafRecords = try self.allocator.create(LeafRecords);
            leafRecords.* = .empty;
        }

        // Insert the entry in the correct position using binary search
        var left: i64 = 0;
        var right: i64 = @as(i64, @intCast(leafRecords.items.len)) - 1;
        var insertIndex: usize = leafRecords.items.len; // Default to end of array

        // Binary search to find insertion point
        while (left <= right) {
            const mid = @divFloor(left + right, 2);
            const compareResult = try self.compareValues(value, leafRecords.items[@intCast(mid)].value);
            if (compareResult < 0) {
                // New value should go before the middle element
                // (compareValues already accounts for direction)
                insertIndex = @intCast(mid);
                right = mid - 1;
            }
            else {
                // New value should go after the middle element
                left = mid + 1;
            }
        }

        // Insert the entry at the found position
        try leafRecords.insert(self.allocator, insertIndex, newEntry);

        // If this was inserted at the beginning, update keys in parent nodes
        if (insertIndex == 0 and leafRecords.items.len > 1) {
            try self.updateKeyInParents(leafId, leafRecords.items[1].value, value);
        }

        // If the leaf is now too large, split it
        if (@as(f64, @floatFromInt(leafRecords.items.len)) > PAGE_SIZE * LEAF_SPLIT_THRESHOLD) {
            try self.splitLeafNode(io, leafId, leafNode, leafRecords); // Save immediately in regular addRecord
        }
        else {
            // Just update the leaf records
            try self.updateLeaf(leafId, leafRecords);
        }

        // Increment total entries
        self.totalEntries += 1;

        // Update metadata
        self.markDirty();
    }

    //
    // The result of splitLeafNodeInternal.
    //
    const ISplitResult = struct {
        // The id of the new leaf node.
        newNodeId: []const u8,

        // The entries of the new leaf node (the second half of the split).
        newEntries: *LeafRecords,
    };

    //
    // Sorts entries by value with a stable insertion sort (the sort must be stable and compareValues can throw, so
    // std.mem.sort cannot be used).
    //
    fn sortEntries(self: *SortIndex, entries: []ISortedIndexEntry) !void {
        var index: usize = 1;
        while (index < entries.len) : (index += 1) {
            const current = entries[index];
            var position = index;
            while (position > 0 and try self.compareValues(entries[position - 1].value, current.value) > 0) {
                entries[position] = entries[position - 1];
                position -= 1;
            }
            entries[position] = current;
        }
    }

    //
    // Internal function that splits a leaf node without saving to disk
    // @returns An object with the new node ID and the new entries (second half of the split)
    //
    fn splitLeafNodeInternal(self: *SortIndex, io: std.Io, nodeId: []const u8, node: *IBTreeNode, leafRecords: *LeafRecords) !ISplitResult {
        if (node.children.items.len > 0) {
            return errors.throwError("Cannot split internal node as leaf node", .{});
        }

        // Ensure entries are properly sorted first
        try self.sortEntries(leafRecords.items);

        // Split point
        const splitIndex = leafRecords.items.len / 2;

        // Create new leaf node with the second half
        const newEntries = try self.allocator.create(LeafRecords);
        newEntries.* = .empty;
        try newEntries.appendSlice(self.allocator, leafRecords.items[splitIndex..]);
        leafRecords.shrinkRetainingCapacity(splitIndex);
        const newNodeId = try self.uuidGenerator.generate(self.allocator, io);

        const newNode = try self.allocator.create(IBTreeNode);
        errdefer self.allocator.destroy(newNode);
        // The node owns its leaf pointers: the split page id may also be held by the root id or a parent's children
        // list, so the new leaf keeps its own copy instead of sharing that allocation.
        const copiedPreviousLeaf = try self.allocator.dupe(u8, nodeId);
        errdefer self.allocator.free(copiedPreviousLeaf);
        newNode.* = .{
            // Node is a leaf (children array is empty)
            .nextLeaf = node.nextLeaf,
            .previousLeaf = copiedPreviousLeaf,
            .parentId = node.parentId, // Copy parent from original node
        };
        try self.treeNodes.put(self.allocator, newNodeId, newNode);

        // Update pointers in the original node
        node.nextLeaf = newNodeId;

        // Update the previousLeaf pointer of the node that comes after the new node
        if (isSet(newNode.nextLeaf)) {
            if (self.getNode(newNode.nextLeaf.?)) |nextNode| {
                if (nextNode.children.items.len == 0) {
                    if (nextNode.previousLeaf) |oldPreviousLeaf| {
                        if (self.ownsPageId(oldPreviousLeaf)) {
                            self.allocator.free(oldPreviousLeaf);
                        }
                    }
                    nextNode.previousLeaf = newNodeId;
                }
            }
        }

        // Create or update parent node to maintain the B-tree structure
        if (samePageId(nodeId, self.rootPageId) and node.children.items.len == 0) {
            // If we're splitting the root, we need to create a new root
            const newRootId = try self.uuidGenerator.generate(self.allocator, io);
            const newRoot = try self.allocator.create(IBTreeNode);
            newRoot.* = .{
                // Internal node (has children)
                .parentId = null,
            };
            {
                // The node owns its keys, so the separator is copied out of the leaf entry rather than borrowed from it.
                const separatorKey = try copyLoadedValue(self.allocator, newEntries.items[0].value);
                errdefer {
                    var mutableSeparatorKey = separatorKey;
                    mutableSeparatorKey.deinit(self.allocator);
                }
                try newRoot.keys.append(self.allocator, separatorKey);
            }
            try newRoot.children.append(self.allocator, nodeId);
            try newRoot.children.append(self.allocator, newNodeId);
            try self.treeNodes.put(self.allocator, newRootId, newRoot);

            // Update parent references for children
            node.parentId = newRootId;
            newNode.parentId = newRootId;

            // Update the root page ID
            self.rootPageId = newRootId;
            // The new root is a key of treeNodes, which deinit frees with the map.
            self.ownsRootPageId = false;
        }
        else if (isSet(node.parentId)) {
            // Non-root node splitting - we need to insert the new node into the parent
            const parentId = node.parentId.?;
            if (self.getNode(parentId)) |parentNode| {
                if (parentNode.children.items.len > 0) {
                    // Find the position of the original node in the parent's children array
                    if (indexOfChild(parentNode.children.items, nodeId)) |childIndex| {
                        // Insert the new node after the original node in the parent's children array
                        try parentNode.children.insert(self.allocator, childIndex + 1, newNodeId);

                        // Insert the separator key (first key in new leaf) in the parent's keys array
                        {
                            // The node owns its keys, so the separator is copied out of the leaf entry rather than
                            // borrowed from it.
                            const separatorKey = try copyLoadedValue(self.allocator, newEntries.items[0].value);
                            errdefer {
                                var mutableSeparatorKey = separatorKey;
                                mutableSeparatorKey.deinit(self.allocator);
                            }
                            try parentNode.keys.insert(self.allocator, childIndex, separatorKey);
                        }

                        // If the parent node is now too large, we need to split it too
                        if (@as(f64, @floatFromInt(parentNode.keys.items.len)) > (DEFAULT_KEY_SIZE * SPLIT_KEYS_THRESHOLD)) {
                            try self.splitInternalNode(io, parentId, parentNode);
                        }
                    }
                }
            }
        }

        // Increment total pages since we created a new leaf page
        self.totalPages += 1;

        return .{ .newNodeId = newNodeId, .newEntries = newEntries };
    }

    //
    // Splits a leaf node when it gets too large and saves to disk
    //
    fn splitLeafNode(self: *SortIndex, io: std.Io, nodeId: []const u8, node: *IBTreeNode, leafRecords: *LeafRecords) !void {
        const splitResult = try self.splitLeafNodeInternal(io, nodeId, node, leafRecords);

        // Save leaf records for both nodes
        try self.updateLeaf(nodeId, leafRecords);
        try self.updateLeaf(splitResult.newNodeId, splitResult.newEntries);

        // Save both nodes
        self.markDirty();
    }

    //
    // Converts a leaf entry to a query result (the record id followed by the fields).
    //
    fn toSortIndexRecord(self: *SortIndex, entry: ISortedIndexEntry) !ISortIndexRecord {
        var result: BsonDocument = .empty;
        try result.put(self.allocator, "_id", .{ .string = entry._id });
        for (entry.fields.fields.items) |field| {
            try result.put(self.allocator, field.key, field.value);
        }
        return result;
    }

    //
    // Appends the entries of a leaf whose value is strictly equal to value.
    // Returns the number of entries appended.
    //
    fn appendMatches(self: *SortIndex, matchingEntries: *std.ArrayList(ISortedIndexEntry), leafRecords: *const LeafRecords, value: BsonValue, valueIdentity: ?*const BsonValue) !usize {
        var matchCount: usize = 0;
        for (leafRecords.items) |entry| {
            if (strictEqualsValue(entry.value, entry.valueIdentity, value, valueIdentity)) {
                try matchingEntries.append(self.allocator, entry);
                matchCount += 1;
            }
        }
        return matchCount;
    }

    //
    // Finds the id of the first record with the exact value, reading only record ids and value documents from the leaf.
    //
    // The caller owns the returned id, allocated with the index's allocator, and frees it. This is for callers that
    // only need the matching id and would otherwise pay to decode every record's fields from disk.
    //
    pub fn findFirstRecordIdByValue(self: *SortIndex, io: std.Io, log: ILog, value: BsonValue) !?[]u8 {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return null;
        }
        var context: IFirstRecordIdLookup = .{ .target = value };
        const leaf_id = try self.findLeafForValue(value);
        if (leaf_id) |id| {
            if (try self.scanLeafFirstRecordId(io, log, id, &context)) |found_id| {
                return found_id;
            }
        }
        var current_id = self.findLeftmostLeaf();
        while (isSet(current_id)) {
            const node = self.getNode(current_id.?) orelse {
                break;
            };
            if (node.children.items.len > 0) {
                break;
            }
            if (try self.scanLeafFirstRecordId(io, log, current_id.?, &context)) |found_id| {
                return found_id;
            }
            if (!isSet(node.nextLeaf)) {
                break;
            }
            current_id = node.nextLeaf;
        }
        return null;
    }

    //
    // Scans one leaf file for the first record with the context's target value using the lightweight lookup
    // deserializer. Returns the found id on a match, otherwise null.
    //
    fn scanLeafFirstRecordId(self: *SortIndex, io: std.Io, log: ILog, page_id: []const u8, context: *IFirstRecordIdLookup) !?[]u8 {
        const buffer = try self.loadRawLeafBuffer(io, log, page_id) orelse return null;
        if (buffer.len < 8 + 32) {
            return null;
        }
        const payload = buffer[8 .. buffer.len - 32];
        const matched = try self.scanLeafPayloadFirstRecordId(payload, context);
        if (matched) {
            const found_id = context.found_id;
            context.found_id = null;
            return found_id;
        }
        return null;
    }

    //
    // Returns the raw file buffer of a leaf, reading and verifying the file once and caching the buffer.
    //
    fn loadRawLeafBuffer(self: *SortIndex, io: std.Io, log: ILog, page_id: []const u8) !?[]const u8 {
        if (self.rawLeafBuffers.get(page_id)) |buffer| {
            return buffer;
        }
        const file_path = try storage_zig.storage_factory.pathJoin(self.allocator, &.{ self.indexDirectory, page_id });
        defer self.allocator.free(file_path);
        var context: LeafBufferLoadContext = .{};
        const load_result = try serialization.loadWithBuffer(
            void,
            self.allocator,
            io,
            log,
            self.storage,
            file_path,
            "IDXP",
            &context,
            &leaf_buffer_deserializers,
        );
        const buffer = load_result.buffer orelse return null;
        errdefer self.allocator.free(buffer);
        const owned_page_id = try self.allocator.dupe(u8, page_id);
        errdefer self.allocator.free(owned_page_id);
        try self.rawLeafBuffers.put(self.allocator, owned_page_id, buffer);
        return buffer;
    }

    //
    // Scans the payload of a leaf buffer for the first record matching the target value, without allocating the
    // fields of records that do not match, and keeps the matching record's id in the context.
    //
    fn scanLeafPayloadFirstRecordId(self: *SortIndex, payload: []const u8, context: *IFirstRecordIdLookup) !bool {
        if (payload.len < 4) {
            return errors.throwError("Sort index leaf payload is too short.", .{});
        }
        const record_count = std.mem.readInt(u32, payload[0..4], .little);
        var position: usize = 4;
        var record_index: u32 = 0;
        while (record_index < record_count) : (record_index += 1) {
            if (position + 4 > payload.len) {
                return errors.throwError("Sort index leaf record id length is missing.", .{});
            }
            const id_length = std.mem.readInt(u32, payload[position..][0..4], .little);
            position += 4;
            if (position + id_length > payload.len) {
                return errors.throwError("Sort index leaf record id is truncated.", .{});
            }
            const record_id = payload[position .. position + id_length];
            position += id_length;
            if (position + 4 > payload.len) {
                return errors.throwError("Sort index leaf value length is missing.", .{});
            }
            const value_length = std.mem.readInt(u32, payload[position..][0..4], .little);
            position += 4;
            if (position + value_length > payload.len) {
                return errors.throwError("Sort index leaf value is truncated.", .{});
            }
            const value_bson = payload[position .. position + value_length];
            position += value_length;
            var is_match = false;
            if (context.target == .string) {
                if (bsonStringField(value_bson, "value")) |record_value| {
                    is_match = strictEqualsValue(.{ .string = record_value }, null, context.target, null);
                }
            } else {
                var value_document = try bson.deserialize(self.allocator, value_bson);
                const record_value = value_document.get("value") orelse BsonValue.undefined;
                is_match = strictEqualsValue(record_value, null, context.target, null);
                value_document.deinit(self.allocator);
            }
            if (is_match) {
                context.found_id = try self.allocator.dupe(u8, record_id);
                return true;
            }
            if (position + 4 > payload.len) {
                return errors.throwError("Sort index leaf fields length is missing.", .{});
            }
            const fields_length = std.mem.readInt(u32, payload[position..][0..4], .little);
            position += 4;
            if (position + fields_length > payload.len) {
                return errors.throwError("Sort index leaf fields are truncated.", .{});
            }
            position += fields_length;
        }
        return false;
    }

    // Find records by exact value using binary search on the sorted index
    // (Zig: valueIdentity is the identity of the value when it is a JS object (see strictEqualsValue), or null.)
    // The caller frees the returned slice with the index's allocator and each record's field list with deinitFields.
    // The keys and values in the records are borrowed from the leaf entries. The empty result is a static empty slice,
    // which freeing does nothing.
    pub fn findByValue(self: *SortIndex, io: std.Io, log: ILog, value: BsonValue, valueIdentity: ?*const BsonValue) ![]ISortIndexRecord {
        try self.tryLoad(io, log);
        if (!self.loaded) {
            return &.{};
        }

        var matchingEntries: std.ArrayList(ISortedIndexEntry) = .empty;
        // The entries are only used to build the returned records, which borrow from the leaf entries rather than
        // from this list, so the list's storage is freed here.
        defer matchingEntries.deinit(self.allocator);

        // First try to find the specific leaf that should contain this value
        const leafId = try self.findLeafForValue(value) orelse {
            // No leaf found that might contain this value
            return &.{};
        };

        // Process the initial leaf node
        const maybeLeafNode = self.getNode(leafId);
        const maybeLeafRecords = try self.loadLeafRecords(io, log, leafId);

        if (maybeLeafNode != null and maybeLeafNode.?.children.items.len == 0 and maybeLeafRecords != null) {
            const leafNode = maybeLeafNode.?;
            // Find all entries with the exact value
            const matches = try self.appendMatches(&matchingEntries, maybeLeafRecords.?, value, valueIdentity);

            if (matches > 0) {
                // Due to B-tree split operations, records with the same value could potentially
                // be in different leaf nodes. We need to check adjacent nodes.

                // Check forward in the linked list for additional matches
                var nextId = leafNode.nextLeaf;
                while (isSet(nextId)) {
                    const nextNode = self.getNode(nextId.?) orelse {
                        break;
                    };
                    if (nextNode.children.items.len > 0) {
                        break;
                    }

                    const nextRecords = try self.loadLeafRecords(io, log, nextId.?) orelse {
                        break;
                    };
                    if (nextRecords.items.len == 0) {
                        break;
                    }

                    // Find any matching records in this leaf
                    const nextMatches = try self.appendMatches(&matchingEntries, nextRecords, value, valueIdentity);

                    if (nextMatches == 0 and try self.compareValues(nextRecords.items[0].value, value) > 0) {
                        // If first value > search value, we're done looking forward
                        // compareValues already accounts for direction
                        break;
                    }

                    nextId = nextNode.nextLeaf;
                }

                // Check backward in the linked list for additional matches
                var prevId = leafNode.previousLeaf;
                while (isSet(prevId)) {
                    const prevNode = self.getNode(prevId.?) orelse {
                        break;
                    };
                    if (prevNode.children.items.len > 0) {
                        break;
                    }

                    const prevRecords = try self.loadLeafRecords(io, log, prevId.?) orelse {
                        break;
                    };
                    if (prevRecords.items.len == 0) {
                        break;
                    }

                    // Find any matching records in this leaf
                    const prevMatches = try self.appendMatches(&matchingEntries, prevRecords, value, valueIdentity);

                    if (prevMatches == 0 and try self.compareValues(prevRecords.items[prevRecords.items.len - 1].value, value) < 0) {
                        // If last value < search value, we're done looking backward
                        // compareValues already accounts for direction
                        break;
                    }

                    prevId = prevNode.previousLeaf;
                }
            }
        }

        // If we still haven't found any matching records, we need to search all leaves
        // This is necessary because the B-tree structure might have sent us to the wrong leaf
        // especially in test scenarios with small datasets
        if (matchingEntries.items.len == 0) {
            // Start with the leftmost leaf
            var currentId = self.findLeftmostLeaf();
            while (isSet(currentId)) {
                const currentNode = self.getNode(currentId.?) orelse {
                    break;
                };
                if (currentNode.children.items.len > 0) {
                    break;
                }

                self.flushCaches();
                const currentRecords = try self.loadLeafRecords(io, log, currentId.?) orelse {
                    if (!isSet(currentNode.nextLeaf)) {
                        break;
                    }
                    currentId = currentNode.nextLeaf;
                    continue;
                };

                // Check each record
                const currentMatches = try self.appendMatches(&matchingEntries, currentRecords, value, valueIdentity);
                if (currentMatches > 0) {
                    break;
                }

                if (!isSet(currentNode.nextLeaf)) {
                    break;
                }
                currentId = currentNode.nextLeaf;
            }
        }

        // Return the matching records
        const results = try self.allocator.alloc(ISortIndexRecord, matchingEntries.items.len);
        for (matchingEntries.items, 0..) |entry, entryIndex| {
            results[entryIndex] = try self.toSortIndexRecord(entry);
        }
        return results;
    }

    //
    // Splits an internal node when it gets too large
    //
    fn splitInternalNode(self: *SortIndex, io: std.Io, nodeId: []const u8, node: *IBTreeNode) !void {
        if (node.children.items.len == 0) {
            return; // Only process internal nodes
        }

        // Find the middle index
        const middleIndex = node.keys.items.len / 2;

        // The middle key will be promoted to the parent
        var middleKey = node.keys.items[middleIndex];

        // Create a new internal node for the right half
        const newNodeId = try self.uuidGenerator.generate(self.allocator, io);
        const newNode = try self.allocator.create(IBTreeNode);
        newNode.* = .{
            // Internal node (has children)
            .parentId = node.parentId,
        };
        // Take keys after the middle
        try newNode.keys.appendSlice(self.allocator, node.keys.items[middleIndex + 1 ..]);
        node.keys.shrinkRetainingCapacity(middleIndex + 1);
        // Take children after the middle
        if (middleIndex + 1 < node.children.items.len) {
            try newNode.children.appendSlice(self.allocator, node.children.items[middleIndex + 1 ..]);
            node.children.shrinkRetainingCapacity(middleIndex + 1);
        }
        try self.treeNodes.put(self.allocator, newNodeId, newNode);

        // Remove the middle key from the original node (it goes up to the parent)
        _ = node.keys.orderedRemove(middleIndex);
        // The key left the node, so from here it is freed unless one of the branches below takes it.
        var middleKeyTaken = false;
        errdefer if (!middleKeyTaken) {
            middleKey.deinit(self.allocator);
        };

        // Update parent references for all children of the new node
        for (newNode.children.items) |childId| {
            if (self.getNode(childId)) |childNode| {
                childNode.parentId = newNodeId;
            }
        }

        // If this is the root node, create a new root
        if (samePageId(nodeId, self.rootPageId)) {
            const newRootId = try self.uuidGenerator.generate(self.allocator, io);
            const newRoot = try self.allocator.create(IBTreeNode);
            newRoot.* = .{
                // Internal node (has children)
                .parentId = null,
            };
            try newRoot.keys.append(self.allocator, middleKey);
            middleKeyTaken = true;
            try newRoot.children.append(self.allocator, nodeId);
            try newRoot.children.append(self.allocator, newNodeId);
            try self.treeNodes.put(self.allocator, newRootId, newRoot);

            // Update parent references
            node.parentId = newRootId;
            newNode.parentId = newRootId;

            // Update the root page ID
            self.rootPageId = newRootId;
            // The new root is a key of treeNodes, which deinit frees with the map.
            self.ownsRootPageId = false;
        }
        else if (isSet(node.parentId)) {
            // Insert into parent node
            const parentId = node.parentId.?;
            if (self.getNode(parentId)) |parentNode| {
                if (parentNode.children.items.len > 0) {
                    // Find the position of the original node in the parent's children array
                    if (indexOfChild(parentNode.children.items, nodeId)) |childIndex| {
                        // Insert the new node after the original node
                        try parentNode.children.insert(self.allocator, childIndex + 1, newNodeId);

                        // Insert the middle key
                        try parentNode.keys.insert(self.allocator, childIndex, middleKey);
                        middleKeyTaken = true;

                        // Check if the parent needs to be split
                        if (@as(f64, @floatFromInt(parentNode.keys.items.len)) > (DEFAULT_KEY_SIZE * SPLIT_KEYS_THRESHOLD)) {
                            try self.splitInternalNode(io, parentId, parentNode);
                        }
                    }
                }
            }
        }
        if (!middleKeyTaken) {
            middleKey.deinit(self.allocator);
        }
    }

};
