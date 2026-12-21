const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const media_file_database = @import("media-file-database.zig");
const hash = @import("hash.zig");
const tree = @import("tree.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const ProgressCallback = media_file_database.ProgressCallback;
const getDatabaseSummary = media_file_database.getDatabaseSummary;
const computeHash = hash.computeHash;
const computeAssetHash = hash.computeAssetHash;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const SortNode = merkle_tree_zig.merkle_tree.SortNode;
const iterateNodes = merkle_tree_zig.merkle_tree.iterateNodes;
const IStorage = storage_zig.storage.IStorage;
const BsonDatabase = bdb.database.BsonDatabase;
const IBsonCollection = bdb.collection.IBsonCollection;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;
const js_date = serialization_zig.js_date;

//
// Options for repairing the media file database.
//
pub const IRepairOptions = struct {
    //
    // The source database path to repair from.
    //
    source: []const u8,

    //
    // The source key file.
    //
    sourceKey: ?[]const u8 = null,

    //
    // Enables full verification where all files are re-hashed.
    //
    full: ?bool = null,

    //
    // Reports what repair would change without writing files, records or the merkle tree.
    //
    dryRun: bool = false,
};

//
// Result of the repair process.
//
pub const IRepairResult = struct {
    //
    // The total number of files imported into the database.
    //
    totalImports: u64,

    //
    // The total number of files verified (including thumbnails, display, BSON, etc.).
    //
    totalFiles: u64,

    //
    // The total database size.
    //
    totalSize: u64,

    //
    // The number of files that were unmodified.
    //
    numUnmodified: u64,

    //
    // The list of files that were modified.
    //
    modified: []const []const u8,

    //
    // The list of new files that were added to the database.
    //
    new: []const []const u8,

    //
    // The list of files that were removed from the database.
    //
    removed: []const []const u8,

    //
    // The list of files that were successfully repaired.
    //
    repaired: []const []const u8,

    //
    // The list of files that could not be repaired.
    //
    unrepaired: []const []const u8,

    //
    // The number of files processed.
    //
    filesProcessed: u64,

    //
    // The number of nodes processed in the merkle tree.
    //
    nodesProcessed: u64,

    //
    // Asset paths whose database record was repaired (wrong or missing hash, or missing record).
    //
    recordsRepaired: []const []const u8,

    //
    // The number of tree leaves whose stored size or modified time differs from the storage listing.
    //
    treeLeavesUpdated: u64,
};

//
// Calls the progress callback with a formatted message, when there is one.
//
fn reportProgress(io: std.Io, log: ILog, progressCallback: ?ProgressCallback, comptime format: []const u8, args: anytype) void {
    const callback = progressCallback orelse {
        return;
    };
    var buffer: [1024]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
    callback.call(io, log, message);
}

//
// Repairs a single file, returning false when it could not be repaired.
//
fn repairFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, sourceAssetStorage: IStorage, fileName: []const u8, expectedHash: []const u8, dryRun: bool) !bool {
    return tryRepairFile(allocator, io, log, assetStorage, sourceAssetStorage, fileName, expectedHash, dryRun) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Error repairing file {s}: {s}", .{ fileName, errors.errorMessage(err) });
        defer allocator.free(message);
        log.err(message);
        return false;
    };
}

//
// The body of repairFile's try block.
//
fn tryRepairFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, sourceAssetStorage: IStorage, fileName: []const u8, expectedHash: []const u8, dryRun: bool) !bool {
    // Check if file exists in source
    if (!try sourceAssetStorage.fileExists(allocator, io, fileName)) {
        const message = try std.fmt.allocPrint(allocator, "Source file not found for repair: {s}", .{fileName});
        defer allocator.free(message);
        log.warn(message);
        return false;
    }

    // Get source file info
    const sourceFileInfo = try sourceAssetStorage.info(allocator, io, fileName) orelse {
        const message = try std.fmt.allocPrint(allocator, "Source file info not available: {s}", .{fileName});
        defer allocator.free(message);
        log.warn(message);
        return false;
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer sourceFileInfo.deinit(allocator);

    // Verify source file hash matches expected
    const hashStream = try sourceAssetStorage.readStream(allocator, io, log, fileName);
    const sourceHash = computeHash(hashStream.reader());
    hashStream.destroy(allocator, io);
    if (!std.mem.eql(u8, &(try sourceHash), expectedHash)) {
        const message = try std.fmt.allocPrint(allocator, "Source file hash mismatch for: {s}", .{fileName});
        defer allocator.free(message);
        log.warn(message);
        return false;
    }

    if (dryRun) {
        return true;
    }

    // Copy file from source to target
    const readStream = try sourceAssetStorage.readStream(allocator, io, log, fileName);
    defer readStream.destroy(allocator, io);

    //
    // A write lock isn't needed here unless we think multiple repairs might try to operate on the tree at the same time.
    // TODO: Maybe a "repair lock" will be in order at some point in the future.
    //
    try assetStorage.writeStream(allocator, io, fileName, sourceFileInfo.contentType, readStream.reader(), null);

    // Verify copied file
    const copiedFileInfo = try assetStorage.info(allocator, io, fileName) orelse {
        const message = try std.fmt.allocPrint(allocator, "Failed to get info for repaired file: {s}", .{fileName});
        defer allocator.free(message);
        log.warn(message);
        return false;
    };
    // The store allocated the content type for the caller, which this function frees after the hash.
    defer copiedFileInfo.deinit(allocator);

    const copiedStream = try assetStorage.readStream(allocator, io, log, fileName);
    defer copiedStream.destroy(allocator, io);
    const copiedHash = try computeAssetHash(allocator, copiedStream.reader(), .{
        .contentType = copiedFileInfo.contentType,
        .length = copiedFileInfo.length,
        .lastModified = copiedFileInfo.lastModified,
    });
    defer allocator.free(copiedHash.hash);
    if (!std.mem.eql(u8, copiedHash.hash, expectedHash)) {
        const message = try std.fmt.allocPrint(allocator, "Repaired file hash mismatch: {s}", .{fileName});
        defer allocator.free(message);
        log.warn(message);
        return false;
    }

    return true;
}

//
// Checks a node in the merkle tree and repairs its file if corrupted or missing.
//
fn checkFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    sourceAssetStorage: IStorage,
    options: IRepairOptions,
    progressCallback: ?ProgressCallback,
    summaryTotalFiles: u64,
    result: *IRepairResult,
    modified: *std.ArrayList([]const u8),
    removed: *std.ArrayList([]const u8),
    repaired: *std.ArrayList([]const u8),
    unrepaired: *std.ArrayList([]const u8),
    node: *SortNode,
) !void {
    result.filesProcessed += 1;

    reportProgress(io, log, progressCallback, "Checking file {d} of {d}", .{ result.filesProcessed, summaryTotalFiles });

    const fileName = node.name.?;
    const fileInfo = try assetStorage.info(allocator, io, fileName) orelse {
        // File is missing - try to repair.
        reportProgress(io, log, progressCallback, "Repairing missing file: {s}", .{fileName});

        const wasRepaired = try repairFile(allocator, io, log, assetStorage, sourceAssetStorage, fileName, node.contentHash.?, options.dryRun);
        if (wasRepaired) {
            try repaired.append(allocator, try allocator.dupe(u8, fileName));
        }
        else {
            try removed.append(allocator, try allocator.dupe(u8, fileName));
            try unrepaired.append(allocator, try allocator.dupe(u8, fileName));
        }
        return;
    };
    // The store allocated the content type for the caller, which this function frees after the hash.
    defer fileInfo.deinit(allocator);

    // Check if file is corrupted.
    if (node.size != fileInfo.length or node.lastModified.? != fileInfo.lastModified or (options.full orelse false)) {

        // Verify the actual hash.
        const stream = try assetStorage.readStream(allocator, io, log, fileName);
        const freshHash = computeAssetHash(allocator, stream.reader(), .{
            .contentType = fileInfo.contentType,
            .length = fileInfo.length,
            .lastModified = fileInfo.lastModified,
        });
        defer if (freshHash) |hashed| allocator.free(hashed.hash) else |_| {};
        stream.destroy(allocator, io);
        if (!std.mem.eql(u8, (try freshHash).hash, node.contentHash.?)) {
            // File is corrupted - try to repair.
            reportProgress(io, log, progressCallback, "Repairing corrupted file: {s}", .{fileName});

            const wasRepaired = try repairFile(allocator, io, log, assetStorage, sourceAssetStorage, fileName, node.contentHash.?, options.dryRun);
            if (wasRepaired) {
                try repaired.append(allocator, try allocator.dupe(u8, fileName));
            }
            else {
                try modified.append(allocator, try allocator.dupe(u8, fileName));
                try unrepaired.append(allocator, try allocator.dupe(u8, fileName));
            }
        }
        else {
            result.numUnmodified += 1;
        }
    }
    else {
        result.numUnmodified += 1;
    }
}

//
// Checks an asset's database record and repairs it if missing or carrying the wrong hash.
//
fn repairAssetRecord(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    metadataCollection: *IBsonCollection,
    progressCallback: ?ProgressCallback,
    recordIdToHash: *std.StringHashMapUnmanaged([]const u8),
    ownedStrings: *std.ArrayList([]const u8),
    ownedValueArrays: *std.ArrayList([]BsonValue),
    recordsRepaired: *std.ArrayList([]const u8),
    node: *SortNode,
    nodeName: []const u8,
    dryRun: bool,
) !void {
    const assetId = nodeName["asset/".len..];
    const expectedHashHex = try std.fmt.allocPrint(allocator, "{x}", .{node.contentHash.?});
    const dbHash = recordIdToHash.get(assetId);
    if (dryRun) {
        defer allocator.free(expectedHashHex);
        if (dbHash == null) {
            reportProgress(io, log, progressCallback, "Repairing missing database record: {s}", .{nodeName});
            try recordsRepaired.append(allocator, try allocator.dupe(u8, nodeName));
        } else if (!std.mem.eql(u8, dbHash.?, expectedHashHex)) {
            reportProgress(io, log, progressCallback, "Repairing database record hash: {s}", .{nodeName});
            try recordsRepaired.append(allocator, try allocator.dupe(u8, nodeName));
        }
        return;
    }
    // A record the database holds keeps this slice until the commit at the end, so it is freed after that.
    try ownedStrings.append(allocator, expectedHashHex);
    if (dbHash == null) {
        //
        // Record missing: synthesize a minimal database record.
        //
        reportProgress(io, log, progressCallback, "Repairing missing database record: {s}", .{nodeName});
        var now: std.Io.Writer.Allocating = .init(allocator);
        defer now.deinit();
        try js_date.writeIsoString(&now.writer, std.Io.Clock.real.now(io).toMilliseconds());
        const color = try allocator.alloc(BsonValue, 3);
        try ownedValueArrays.append(allocator, color);
        @memset(color, .{ .number = 0 });
        var minimalRecord: BsonDocument = .empty;
        defer minimalRecord.deinitFields(allocator);
        try minimalRecord.put(allocator, "_id", .{ .string = assetId });
        try minimalRecord.put(allocator, "origFileName", .{ .string = assetId });
        try minimalRecord.put(allocator, "contentType", .{ .string = "application/octet-stream" });
        try minimalRecord.put(allocator, "width", .{ .number = 0 });
        try minimalRecord.put(allocator, "height", .{ .number = 0 });
        try minimalRecord.put(allocator, "hash", .{ .string = expectedHashHex });
        try minimalRecord.put(allocator, "fileDate", .{ .string = now.written() });
        try minimalRecord.put(allocator, "uploadDate", .{ .string = now.written() });
        try minimalRecord.put(allocator, "micro", .{ .string = "" });
        try minimalRecord.put(allocator, "color", .{ .array = color });
        var insertOperation: InsertOneOperation = .{ .metadataCollection = metadataCollection, .record = &minimalRecord };
        try retry(allocator, io, log, &insertOperation, 3, 1_000, 2, 30_000, null);
        try recordsRepaired.append(allocator, try allocator.dupe(u8, nodeName));
        try recordIdToHash.put(allocator, assetId, expectedHashHex);
    }
    else if (!std.mem.eql(u8, dbHash.?, expectedHashHex)) {
        //
        // Hash wrong: update the record with the hash from the merkle tree.
        //
        reportProgress(io, log, progressCallback, "Repairing database record hash: {s}", .{nodeName});
        var updates: BsonDocument = .empty;
        defer updates.deinitFields(allocator);
        try updates.put(allocator, "hash", .{ .string = expectedHashHex });
        var updateOperation: UpdateOneOperation = .{ .metadataCollection = metadataCollection, .id = assetId, .updates = updates };
        const updated = try retry(allocator, io, log, &updateOperation, 3, 1_000, 2, 30_000, null);
        if (updated) {
            try recordsRepaired.append(allocator, try allocator.dupe(u8, nodeName));
            try recordIdToHash.put(allocator, assetId, expectedHashHex);
        }
    }
}

//
// Inserts the minimal record into the metadata collection.
//
const InsertOneOperation = struct {
    // The collection to insert into.
    metadataCollection: *IBsonCollection,

    // The record to insert.
    record: *BsonDocument,

    //
    // Inserts the record.
    //
    pub fn run(self: *InsertOneOperation, _: std.mem.Allocator, io: std.Io, log: ILog) !void {
        return self.metadataCollection.insertOne(io, log, self.record, null);
    }
};

//
// Sets the expected hash on an asset's record in the metadata collection.
//
const UpdateOneOperation = struct {
    // The collection to update.
    metadataCollection: *IBsonCollection,

    // The id of the record to update.
    id: []const u8,

    // The fields to update.
    updates: BsonDocument,

    //
    // Updates the record.
    //
    pub fn run(self: *UpdateOneOperation, _: std.mem.Allocator, io: std.Io, log: ILog) !bool {
        return self.metadataCollection.updateOne(io, log, self.id, self.updates, .{});
    }
};

//
// Recalculates the size of every internal node from its children, walking children first.
//
fn recalculateSizes(node: ?*SortNode) void {
    const current = node orelse {
        return;
    };
    recalculateSizes(current.left);
    recalculateSizes(current.right);
    if (current.left == null and current.right == null) {
        return;
    }
    var total: u64 = 0;
    if (current.left) |left| {
        total += left.size;
    }
    if (current.right) |right| {
        total += right.size;
    }
    current.size = total;
}

//
// Streams the database's storage listing and counts leaves whose stored size or modified time
// differs. When dryRun is false, updates those leaves, recalculates internal sizes and marks the
// tree dirty so the caller saves it.
//
fn refreshTreeMetadata(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    merkleTree: *IMerkleTree,
    progressCallback: ?ProgressCallback,
    dryRun: bool,
) !u64 {
    var updated: u64 = 0;
    var nextToken: ?[]const u8 = null;
    defer if (nextToken) |token| allocator.free(token);
    while (true) {
        var listOperation: retry_operations.ListInfoOperation() = .{
            .storage = assetStorage,
            .next = nextToken,
        };
        const page = try retry(allocator, io, log, &listOperation, 3, 1_000, 2, 30_000, "Failed to list the database files");
        defer page.deinit(allocator);
        for (page.files) |file| {
            const leaf = tree.findLeafInTree(merkleTree.sort, file.path) orelse {
                continue;
            };
            if (leaf.size != file.length or leaf.lastModified == null or leaf.lastModified.? != file.lastModified) {
                updated += 1;
                if (!dryRun) {
                    leaf.size = file.length;
                    leaf.lastModified = file.lastModified;
                    merkleTree.dirty = true;
                }
            }
        }
        const nextCopy = if (page.next) |token| try allocator.dupe(u8, token) else null;
        if (nextToken) |token| {
            allocator.free(token);
        }
        nextToken = nextCopy;
        reportProgress(io, log, progressCallback, "Checking file metadata... {d} updated", .{updated});
        if (nextToken == null) {
            break;
        }
    }
    if (!dryRun and merkleTree.dirty) {
        recalculateSizes(merkleTree.sort);
    }
    return updated;
}

//
// Repairs the media file database by restoring corrupted or missing files from a source database.
// Also checks that each asset in the merkle tree has a database record with the correct id and hash,
// and repairs wrong or missing hashes and synthesizes missing records.
// A caller with no progress callback passes null.
//
pub fn repair(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sourceAssetStorage: IStorage,
    bsonDatabase: *BsonDatabase,
    metadataCollection: *IBsonCollection,
    options: IRepairOptions,
    progressCallback: ?ProgressCallback,
) !IRepairResult {
    const summary = try getDatabaseSummary(allocator, io, log, assetStorage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);
    var result: IRepairResult = .{
        .totalImports = summary.totalImports,
        .totalFiles = summary.totalFiles,
        .totalSize = summary.totalSize,
        .numUnmodified = 0,
        .modified = &.{},
        .new = &.{},
        .removed = &.{},
        .repaired = &.{},
        .unrepaired = &.{},
        .filesProcessed = 0,
        .nodesProcessed = 0,
        .recordsRepaired = &.{},
        .treeLeavesUpdated = 0,
    };
    var modified: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var repaired: std.ArrayList([]const u8) = .empty;
    var unrepaired: std.ArrayList([]const u8) = .empty;
    var recordsRepaired: std.ArrayList([]const u8) = .empty;
    var recordIdToHash: std.StringHashMapUnmanaged([]const u8) = .empty;
    var ownedStrings: std.ArrayList([]const u8) = .empty;
    var ownedValueArrays: std.ArrayList([]BsonValue) = .empty;

    reportProgress(io, log, progressCallback, "Checking for missing or corrupt files in merkle tree...", .{});

    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{ .storage = assetStorage };
    var merkleTree: IMerkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load merkle tree", .{});
    };
    defer merkleTree.deinit(allocator);
    defer recordIdToHash.deinit(allocator);

    //
    // Build id->hash map from the database for asset record check and repair.
    //
    var records = metadataCollection.iterateRecords();
    while (try records.next(io, log)) |record| {
        if (record.fields.get("hash")) |recordHash| {
            if (recordHash == .string) {
                // The value is borrowed from the shard's record, which outlives this traversal.
                try recordIdToHash.put(allocator, record._id, recordHash.string);
            }
        }
    }

    var nodeIterator = iterateNodes(SortNode, allocator, merkleTree.sort);
    defer nodeIterator.deinit();
    while (try nodeIterator.next()) |node| {
        result.nodesProcessed += 1;
        if (node.name) |nodeName| {
            try checkFile(allocator, io, log, assetStorage, sourceAssetStorage, options, progressCallback, summary.totalFiles, &result, &modified, &removed, &repaired, &unrepaired, node);
            if (std.mem.startsWith(u8, nodeName, "asset/") and node.contentHash != null) {
                try repairAssetRecord(allocator, io, log, metadataCollection, progressCallback, &recordIdToHash, &ownedStrings, &ownedValueArrays, &recordsRepaired, node, nodeName, options.dryRun);
            }
        }
    }

    if (!options.dryRun) {
        try bsonDatabase.commit(io, log);
    }
    // The records the database held keep the slices written into them until it is committed.
    for (ownedStrings.items) |text| {
        allocator.free(text);
    }
    ownedStrings.deinit(allocator);
    for (ownedValueArrays.items) |values| {
        allocator.free(values);
    }
    ownedValueArrays.deinit(allocator);

    result.treeLeavesUpdated = try refreshTreeMetadata(allocator, io, log, assetStorage, &merkleTree, progressCallback, options.dryRun);
    if (!options.dryRun and merkleTree.dirty) {
        try tree.saveMerkleTree(allocator, io, log, &merkleTree, assetStorage);
    }

    if (!options.dryRun and (recordsRepaired.items.len > 0 or repaired.items.len > 0)) {
        var now: std.Io.Writer.Allocating = .init(allocator);
        defer now.deinit();
        try js_date.writeIsoString(&now.writer, std.Io.Clock.real.now(io).toMilliseconds());
        // The session id is "repair".
        try tree.stampDatabaseStateLocked(allocator, io, log, assetStorage, rawStorage, "repair", .{ .lastModifiedAt = now.written() });
    }

    // The lists are handed over as exactly sized slices, so the caller frees each one once.
    result.modified = try modified.toOwnedSlice(allocator);
    errdefer allocator.free(result.modified);
    result.removed = try removed.toOwnedSlice(allocator);
    errdefer allocator.free(result.removed);
    result.repaired = try repaired.toOwnedSlice(allocator);
    errdefer allocator.free(result.repaired);
    result.unrepaired = try unrepaired.toOwnedSlice(allocator);
    errdefer allocator.free(result.unrepaired);
    result.recordsRepaired = try recordsRepaired.toOwnedSlice(allocator);
    return result;
}
