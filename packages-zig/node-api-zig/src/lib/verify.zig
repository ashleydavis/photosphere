const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const task_queue_zig = @import("ziggy").task_queue;
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const media_file_database = @import("media-file-database.zig");
const retry_operations = @import("retry-operations.zig");
const verify_worker = @import("verify.worker.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const ProgressCallback = media_file_database.ProgressCallback;
const SortNode = merkle_tree_zig.merkle_tree.SortNode;
const IStorage = storage_zig.storage.IStorage;
const IListInfoResult = storage_zig.storage.IListInfoResult;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const TaskStatus = task_queue_zig.types.TaskStatus;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const Timers = @import("ziggy").timers.Timers;
const ITaskResult = task_queue_zig.types.ITaskResult;
const IVerifyFileResult = verify_worker.IVerifyFileResult;
const verifySerializedFile = serialization_zig.serialization.verify;
const IBsonCollection = bdb.collection.IBsonCollection;

//
// Options for verifying the media file database.
//
pub const IVerifyOptions = struct {
    //
    // Enables full verification where all files are re-hashed.
    //
    full: ?bool = null,

    //
    // Path filter to only verify files matching this path (file or directory).
    //
    pathFilter: ?[]const u8 = null,
};

//
// Result of the verification process.
//
pub const IVerifyResult = struct {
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
    // The number of files that failed to verify.
    //
    numFailures: u64,

    //
    // The list of files that were modified.
    //
    modified: []const []const u8,

    //
    // The orphaned files: present in storage but not described by the merkle tree.
    //
    new: []const []const u8,

    //
    // The list of files that were removed from the database.
    //
    removed: []const []const u8,

    //
    // The number of files that were processed from the file system.
    //
    filesProcessed: u64,

    //
    // The number of nodes processed in the merkle tree.
    //
    nodesProcessed: u64,

    //
    // Asset paths that have no database record or a record with the wrong id/hash.
    //
    recordMismatches: ?[]const []const u8 = null,

    //
    // Frees the file lists the result owns.
    //
    pub fn deinit(self: *IVerifyResult, allocator: std.mem.Allocator) void {
        for (self.modified) |file| {
            allocator.free(file);
        }
        allocator.free(self.modified);
        for (self.new) |file| {
            allocator.free(file);
        }
        allocator.free(self.new);
        for (self.removed) |file| {
            allocator.free(file);
        }
        allocator.free(self.removed);
        if (self.recordMismatches) |recordMismatches| {
            for (recordMismatches) |path| {
                allocator.free(path);
            }
            allocator.free(recordMismatches);
        }
    }
};

//
// Formats a progress message and calls the progress callback with it, when there is one.
//
fn reportProgress(allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ProgressCallback, comptime format: []const u8, args: anytype) !void {
    const callback = progressCallback orelse {
        return;
    };
    const message = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(message);
    callback.call(io, log, message);
}

//
// What the task completion callback needs to integrate results as verify-file tasks complete.
// Runs on the thread blocked in awaitAllTasks.
//
const VerifyTaskResults = struct {
    // The running result.
    result: *IVerifyResult,

    // The files that were modified.
    modified: *std.ArrayList([]const u8),

    // The files that were removed.
    removed: *std.ArrayList([]const u8),

    // True when the database is a partial replica.
    isPartial: bool,

    // Reports progress.
    progressCallback: ?ProgressCallback,

    // The number of files in the tree.
    totalFiles: u64,

    //
    // Integrates one completed verify-file task.
    //
    fn onTaskComplete(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, _: Timers, log: ILog, taskResult: ITaskResult) anyerror!void {
        const self: *VerifyTaskResults = @ptrCast(@alignCast(context.?));

        self.result.filesProcessed += 1;

        if (taskResult.status == TaskStatus.Succeeded) {
            const file_result_parsed = try std.json.parseFromValue(IVerifyFileResult, allocator, taskResult.outputs orelse .null, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
            defer file_result_parsed.deinit();
            const fileResult = file_result_parsed.value;

            try reportProgress(allocator, io, log, self.progressCallback, "Verified file {d} of {d}", .{ self.result.filesProcessed, self.totalFiles });

            if (fileResult.status == .removed) {
                // For partial databases, ignore missing files (they're expected to be missing)
                if (!self.isPartial) {
                    try self.removed.append(allocator, try allocator.dupe(u8, fileResult.fileName));

                    const message = try std.fmt.allocPrint(allocator, "File {s} is missing.", .{fileResult.fileName});
                    defer allocator.free(message);
                    log.verbose(message);
                } else {
                    // Count as unmodified since missing files are expected in partial databases
                    self.result.numUnmodified += 1;

                    const message = try std.fmt.allocPrint(allocator, "File {s} is missing, but not an issue because this is a partial database.", .{fileResult.fileName});
                    defer allocator.free(message);
                    log.verbose(message);
                }
            } else if (fileResult.status == .modified) {
                try self.modified.append(allocator, try allocator.dupe(u8, fileResult.fileName));

                const message = try std.fmt.allocPrint(allocator, "File {s} is modified.", .{fileResult.fileName});
                defer allocator.free(message);
                log.verbose(message);
            } else {
                self.result.numUnmodified += 1;

                //
                // Too noisy:
                //
                // log.verbose(`File ${fileResult.fileName} is not modified.`)
            }
        } else if (taskResult.status == TaskStatus.Failed) {
            const inputs = try verify_worker.verifyFileDataFromJson(allocator, taskResult.inputs);
            defer if (inputs.node.contentHash) |contentHash| {
                allocator.free(contentHash);
            };
            const fileName = inputs.node.name orelse "unknown";
            const errorMessage = taskResult.errorMessage orelse "";
            const message = try std.fmt.allocPrint(allocator, "Failed to verify file \"{s}\": {s}", .{ fileName, errorMessage });
            defer allocator.free(message);
            if (taskResult.@"error") |taskError| {
                errors.recordError(taskError.name, "{s}", .{taskError.message});
                log.exception(message, error.Thrown);
            } else {
                log.err(message);
            }
            self.result.numFailures += 1;
        }
    }
};

//
// Checks an asset node's database record has the correct id and hash.
//
fn checkRecord(allocator: std.mem.Allocator, log: ILog, node: *SortNode, isPartial: bool, recordIdToHash: *std.StringHashMapUnmanaged([]const u8), recordMismatches: *std.ArrayList([]const u8)) !void {
    const nodeName = node.name orelse {
        return;
    };
    if (std.mem.startsWith(u8, nodeName, "asset/") and node.contentHash != null) {
        const assetId = nodeName["asset/".len..];
        // A SHA-256 content hash is 32 bytes, so its hex form is 64 characters.
        var expectedHashHexBuffer: [64]u8 = undefined;
        const expectedHashHex = try std.fmt.bufPrint(&expectedHashHexBuffer, "{x}", .{node.contentHash.?});
        const dbHash = recordIdToHash.get(assetId);
        if (dbHash == null) {
            // Record is absent. For partial databases this is expected: BSON shard
            // data may not have been copied yet. For full databases it is an error.
            if (!isPartial) {
                try recordMismatches.append(allocator, try allocator.dupe(u8, nodeName));
                const message = try std.fmt.allocPrint(allocator, "Record missing for {s}.", .{nodeName});
                defer allocator.free(message);
                log.verbose(message);
            } else {
                const message = try std.fmt.allocPrint(allocator, "Record missing for {s}, but not an issue because this is a partial database.", .{nodeName});
                defer allocator.free(message);
                log.verbose(message);
            }
        } else if (!std.mem.eql(u8, dbHash.?, expectedHashHex)) {
            // Record exists but its hash is wrong: always an error, even for partial databases.
            try recordMismatches.append(allocator, try allocator.dupe(u8, nodeName));
            const message = try std.fmt.allocPrint(allocator, "Record mismatch for {s}. Expected hash {s}, found hash {s}.", .{ nodeName, expectedHashHex, dbHash.? });
            defer allocator.free(message);
            log.verbose(message);
        }
    }
}

//
// Accounts for a leaf that the listing did not report.
//
fn recordMissingLeaf(allocator: std.mem.Allocator, node: *SortNode, isPartial: bool, removed: *std.ArrayList([]const u8), result: *IVerifyResult) !void {
    const nodeName = node.name orelse {
        return;
    };
    if (isPartial) {
        // Missing files are expected in a partial database.
        result.numUnmodified += 1;
    } else {
        try removed.append(allocator, try allocator.dupe(u8, nodeName));
    }
    result.filesProcessed += 1;
}

//
// Walks the tree after the listing: counts every node, checks each matching leaf's record,
// reports matching leaves the listing did not mention as missing, and clears each leaf's listed mark.
//
fn finishTreeWalk(
    allocator: std.mem.Allocator,
    log: ILog,
    node: ?*SortNode,
    pathFilter: ?[]const u8,
    isPartial: bool,
    recordIdToHash: *std.StringHashMapUnmanaged([]const u8),
    recordMismatches: *std.ArrayList([]const u8),
    removed: *std.ArrayList([]const u8),
    result: *IVerifyResult,
) !void {
    const current = node orelse {
        return;
    };
    result.nodesProcessed += 1;
    if (current.name) |nodeName| {
        const listed = current.listed;
        current.listed = false;
        if (pathFilter == null or std.mem.startsWith(u8, nodeName, pathFilter.?)) {
            try checkRecord(allocator, log, current, isPartial, recordIdToHash, recordMismatches);
            if (!listed) {
                try recordMissingLeaf(allocator, current, isPartial, removed, result);
            }
        }
    }
    try finishTreeWalk(allocator, log, current.left, pathFilter, isPartial, recordIdToHash, recordMismatches, removed, result);
    try finishTreeWalk(allocator, log, current.right, pathFilter, isPartial, recordIdToHash, recordMismatches, removed, result);
}

//
// Queues one verify-file task for a leaf that needs its content checked.
//
fn queueVerifyFile(allocator: std.mem.Allocator, io: std.Io, log: ILog, queue: *TaskQueue, storageDescriptor: IDatabaseDescriptor, node: *SortNode) !void {
    var taskData = try verify_worker.verifyFileDataToJson(allocator, .{
        .node = node.*,
        .storageDescriptor = storageDescriptor,
    });
    defer node_utils.fs.deinitJsonValue(allocator, &taskData);
    const taskId = try queue.addTask(io, allocator, log, "verify-file", taskData, null, null);
    allocator.free(taskId);
}

//
// Finds a leaf by name, descending the tree's compareNames order. Distinct names that collate equal
// can sit on either side, so that rare case falls back to the full scan.
//
fn findLeafInTree(node: ?*SortNode, targetName: []const u8) ?*SortNode {
    var current = node orelse {
        return null;
    };
    while (current.nodeCount != 1) {
        const right = current.right orelse {
            return null;
        };
        if (merkle_tree_zig.merkle_tree.compareNames(targetName, right.minName) < 0) {
            current = current.left orelse {
                return null;
            };
        } else {
            current = right;
        }
    }
    if (current.name) |name| {
        if (std.mem.eql(u8, name, targetName)) {
            return current;
        }
        if (merkle_tree_zig.merkle_tree.compareNames(name, targetName) == 0) {
            return merkle_tree_zig.merkle_tree.findItemInTree(node, targetName);
        }
    }
    return null;
}

//
// True for the database's own storage files that are not media files: the .db metadata, the
// metadata directory, and macOS .DS_Store files. These are what find-orphans ignores too.
//
fn isIgnoredStoragePath(filePath: []const u8) bool {
    const relative = if (std.mem.startsWith(u8, filePath, "/")) filePath[1..] else filePath;
    if (std.mem.startsWith(u8, relative, ".db")) {
        return true;
    }
    if (std.mem.startsWith(u8, relative, "metadata")) {
        return true;
    }
    return std.mem.indexOf(u8, filePath, ".DS_Store") != null;
}

//
// The retried call that lists one page of the database files.
//
const ListInfoOperation = struct {
    // The storage to list.
    storage: IStorage,

    // The continuation token from the previous page, or null for the first page.
    next: ?[]const u8,

    //
    // Lists one page.
    //
    pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !IListInfoResult {
        return self.storage.listInfo(allocator, io, "", 1000, self.next);
    }
};

//
// Verifies the media file database.
// Checks for missing files and modified files against a listing of the storage.
// With full verification, reads and hashes every listed file too.
// Also checks each asset in the merkle tree has a database record with the correct id and hash.
// A caller with nothing to supply for an optional parameter passes null.What's the difference between it and this function? @packages-zig/node-api-zig/src/lib/verify.zig#408
//
pub fn verify(allocator: std.mem.Allocator, io: std.Io, log: ILog, timers: Timers, storageDescriptor: IDatabaseDescriptor, databaseStorage: IStorage, uuidGenerator: IUuidGenerator, metadataCollection: *IBsonCollection, options: ?IVerifyOptions, progressCallback: ?ProgressCallback) !IVerifyResult {
    var pathFilter: ?[]const u8 = null;
    if (options != null and options.?.pathFilter != null and options.?.pathFilter.?.len > 0) {
        const normalized = try allocator.dupe(u8, options.?.pathFilter.?);
        std.mem.replaceScalar(u8, normalized, '\\', '/'); // Normalize path separators
        pathFilter = normalized;
    }
    defer if (pathFilter) |text| allocator.free(text);

    // Load the merkle tree once and reuse it throughout the verification process
    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{ .storage = databaseStorage };
    const merkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load merkle tree", .{});
    };
    var ownedMerkleTree = merkleTree;
    defer ownedMerkleTree.deinit(allocator);

    const totalFiles: u64 = if (merkleTree.sort) |sort| sort.leafCount else 0;
    var recordIdToHash: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer recordIdToHash.deinit(allocator);
    var result: IVerifyResult = .{
        .totalImports = media_file_database.getFilesImported(merkleTree.databaseMetadata),
        .totalFiles = totalFiles,
        .totalSize = if (merkleTree.sort) |sort| sort.size else 0,
        .numUnmodified = 0,
        .numFailures = 0,
        .modified = &.{},
        .new = &.{},
        .removed = &.{},
        .filesProcessed = 0,
        .nodesProcessed = 0,
        .recordMismatches = &.{},
    };
    var modified: std.ArrayList([]const u8) = .empty;
    var new: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var recordMismatches: std.ArrayList([]const u8) = .empty;
    const isPartial = media_file_database.isPartialDatabase(merkleTree.databaseMetadata);
    var taskResults: VerifyTaskResults = .{
        .result = &result,
        .modified = &modified,
        .removed = &removed,
        .isPartial = isPartial,
        .progressCallback = progressCallback,
        .totalFiles = totalFiles,
    };

    //
    // Check the merkle tree to find files that have been removed.
    //
    if (progressCallback) |callback| {
        if (options != null and options.?.pathFilter != null and options.?.pathFilter.?.len > 0) {
            try reportProgress(allocator, io, log, callback, "Verifying files matching: {s}", .{options.?.pathFilter.?});
        } else {
            callback.call(io, log, "Verifying files...");
        }
    }

    //
    // Get the task queue from the provider (lazily created).
    // Handlers are registered when the worker starts.
    // maxWorkers is set in the provider constructor (defaults to number of CPUs).
    //
    const queue = try TaskQueue.init(allocator, uuidGenerator, storageDescriptor.databasePath);
    defer queue.deinit(io, allocator, log);

    //
    // Load details of database records so we can check them against the merkle tree.
    //
    var recordsLoaded: u64 = 0;
    var records = metadataCollection.iterateRecords();
    while (try records.next(io, log)) |record| { //todo: each shard could be loaded in a separate task.
        if (record.fields.get("hash")) |recordHash| {
            if (recordHash == .string) {
                try recordIdToHash.put(allocator, record._id, recordHash.string);
            }
        }
        recordsLoaded += 1;
        try reportProgress(allocator, io, log, progressCallback, "Loaded database records... {d} loaded", .{recordsLoaded});
    }

    //
    // Registers a callback to integrate results as tasks complete.
    //
    _ = try queue.onTaskComplete(allocator, .{ .context = &taskResults, .function = VerifyTaskResults.onTaskComplete });

    //
    // Stream the storage listing and decide every file it describes. A listed path is looked up in the
    // merkle tree. A leaf that is found is marked and handled; a path with no leaf is an orphan. Under
    // --full every listed leaf is queued for a content check; otherwise the metadata decides whether
    // one is needed.
    //
    const full = if (options) |verifyOptions| verifyOptions.full orelse false else false;
    var nextToken: ?[]const u8 = null;
    defer if (nextToken) |token| allocator.free(token);
    while (true) {
        var listOperation: ListInfoOperation = .{
            .storage = databaseStorage,
            .next = nextToken,
        };
        const page = try retry(allocator, io, log, &listOperation, 3, 1_000, 2, 30_000, "Failed to list the database files");
        defer page.deinit(allocator);

        for (page.files) |file| {
            if (isIgnoredStoragePath(file.path)) {
                continue;
            }
            if (pathFilter != null and !std.mem.startsWith(u8, file.path, pathFilter.?)) {
                continue;
            }
            const node = findLeafInTree(merkleTree.sort, file.path) orelse {
                // The storage holds a file the tree does not describe.
                try new.append(allocator, try allocator.dupe(u8, file.path));
                continue;
            };
            node.listed = true;

            if (full) {
                try queueVerifyFile(allocator, io, log, queue, storageDescriptor, node);
            } else if (node.size == file.length and node.lastModified != null and node.lastModified.? == file.lastModified) {
                result.numUnmodified += 1;
                result.filesProcessed += 1;
            } else {
                // The metadata differs, so only the content can say whether the file changed.
                try queueVerifyFile(allocator, io, log, queue, storageDescriptor, node);
            }
        }

        const nextCopy = if (page.next) |token| try allocator.dupe(u8, token) else null;
        if (nextToken) |token| {
            allocator.free(token);
        }
        nextToken = nextCopy;
        if (nextToken == null) {
            break;
        }
    }

    //
    // Walk the tree once: check asset records and report every matching leaf the listing did not mention.
    //
    try finishTreeWalk(allocator, log, merkleTree.sort, pathFilter, isPartial, &recordIdToHash, &recordMismatches, &removed, &result);

    //
    // Wait for all tasks to complete.
    //
    try queue.awaitAllTasks(io, allocator, timers, log);

    result.modified = try modified.toOwnedSlice(allocator);
    result.new = try new.toOwnedSlice(allocator);
    result.removed = try removed.toOwnedSlice(allocator);
    result.recordMismatches = try recordMismatches.toOwnedSlice(allocator);
    return result;
}

//
// A file that failed verification.
//
pub const IDatabaseFileVerifyError = struct {
    // The file that failed verification.
    file: []const u8,

    // Why the file failed verification.
    @"error": []const u8,
};

//
// Result from verifying database files.
//
pub const IDatabaseFileVerifyResult = struct {
    // The number of database files.
    totalFiles: u64,

    // The total size of the database files that were read.
    totalSize: u64,

    // The number of files that verified successfully.
    validFiles: u64,

    // The files that failed verification.
    invalidFiles: []const []const u8,

    // The errors of the files that failed verification.
    errors: []const IDatabaseFileVerifyError,

    //
    // Frees the file lists the result owns.
    //
    pub fn deinit(self: *IDatabaseFileVerifyResult, allocator: std.mem.Allocator) void {
        for (self.invalidFiles) |file| {
            allocator.free(file);
        }
        allocator.free(self.invalidFiles);
        for (self.errors) |fileError| {
            allocator.free(fileError.@"error");
        }
        allocator.free(self.errors);
    }
};

//
// Adds a failed database file and its error to the result lists.
//
fn addDatabaseFileError(allocator: std.mem.Allocator, invalidFiles: *std.ArrayList([]const u8), fileErrors: *std.ArrayList(IDatabaseFileVerifyError), file: []const u8, fileError: []const u8) !void {
    try invalidFiles.append(allocator, file);
    try fileErrors.append(allocator, .{ .file = file, .@"error" = try allocator.dupe(u8, fileError) });
}

//
// Counts one verified database file and reports it.
//
fn reportDatabaseFileProgress(allocator: std.mem.Allocator, io: std.Io, log: ILog, progressCallback: ?ProgressCallback, filesVerified: *u64, expectedTotal: u64) !void {
    filesVerified.* += 1;
    try reportProgress(allocator, io, log, progressCallback, "Verified database file {d} of {d}", .{ filesVerified.*, expectedTotal });
}

//
// Verifies all database files (merkle trees, metadata collection, sort indexes).
// Checks size and checksum for each file.
//
// @param assetStorage - Storage rooted at the asset storage root (database files live under .db/)
//
// TODO: This function is a bit confusing. It makes it seem like there are two entry points to this code file `verify` and this one. Simplify it to subsume both functions and make only one.
//
pub fn verifyDatabaseFiles(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, progressCallback: ?ProgressCallback) !IDatabaseFileVerifyResult {
    var result: IDatabaseFileVerifyResult = .{
        .totalFiles = 0,
        .totalSize = 0,
        .validFiles = 0,
        .invalidFiles = &.{},
        .errors = &.{},
    };
    var invalidFiles: std.ArrayList([]const u8) = .empty;
    var fileErrors: std.ArrayList(IDatabaseFileVerifyError) = .empty;
    var filesVerified: u64 = 0;

    //
    // Phase 1: Count all files to verify
    //
    if (progressCallback) |callback| {
        callback.call(io, log, "Verifying database files...");
    }

    var expectedTotal: u64 = 0;

    // Count files.dat (database merkle tree)
    if (try assetStorage.fileExists(allocator, io, ".db/files.dat")) {
        expectedTotal += 1;
    }

    // Count collection files (scan metadata/ subdirectory; v6: .db/bson/collections/)
    const metadataDirs = try assetStorage.listDirs(allocator, io, ".db/bson/collections", 1000, null);
    defer metadataDirs.deinit(allocator);
    const collections = metadataDirs.names;
    for (collections) |collectionName| {
        const collectionDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ ".db", "bson", "collections", collectionName });
        defer allocator.free(collectionDir);

        // Count collection.dat
        const collectionDatPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ collectionDir, "collection.dat" });
        defer allocator.free(collectionDatPath);
        if (try assetStorage.fileExists(allocator, io, collectionDatPath)) {
            expectedTotal += 1;
        }

        // Count all other files in the collection (v6: shards/ subdir)
        const shardsDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ collectionDir, "shards" });
        defer allocator.free(shardsDir);
        const collectionFiles = try assetStorage.listFiles(allocator, io, shardsDir, 10000, null);
        defer collectionFiles.deinit(allocator);
        expectedTotal += collectionFiles.names.len;
    }

    // Count sort index files
    if (try assetStorage.dirExists(allocator, io, ".db/bson/indexes")) {
        const sortIndexCollections = try assetStorage.listDirs(allocator, io, ".db/bson/indexes", 1000, null);
        defer sortIndexCollections.deinit(allocator);
        for (sortIndexCollections.names) |collectionName| {
            const sortIndexCollectionDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ ".db", "bson", "indexes", collectionName });
            defer allocator.free(sortIndexCollectionDir);
            const indexDirs = try assetStorage.listDirs(allocator, io, sortIndexCollectionDir, 1000, null);
            defer indexDirs.deinit(allocator);

            for (indexDirs.names) |indexDirName| {
                const indexDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ sortIndexCollectionDir, indexDirName });
                defer allocator.free(indexDir);
                const indexFiles = try assetStorage.listFiles(allocator, io, indexDir, 10000, null);
                defer indexFiles.deinit(allocator);
                // Exclude build.checkpoint files
                for (indexFiles.names) |fileName| {
                    if (!std.mem.eql(u8, fileName, "build.checkpoint")) {
                        expectedTotal += 1;
                    }
                }
            }
        }
    }

    //
    // Phase 2: Verify all files
    //

    // 1. Verify files.dat (database merkle tree)
    if (try assetStorage.fileExists(allocator, io, ".db/files.dat")) {
        log.verbose("Verifying .db/files.dat");
        result.totalFiles += 1;
        const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, ".db/files.dat");
        result.totalSize += verifyResult.size;
        if (verifyResult.valid) {
            result.validFiles += 1;
        } else {
            try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, try allocator.dupe(u8, ".db/files.dat"), verifyResult.@"error" orelse "Unknown error");
            if (verifyResult.@"error") |errorText| {
                allocator.free(errorText);
            }
        }
        try reportDatabaseFileProgress(allocator, io, log, progressCallback, &filesVerified, expectedTotal);
    }

    // 2. For each collection, verify all files
    for (collections) |collectionName| {
        const collectionDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ ".db", "bson", "collections", collectionName });
        defer allocator.free(collectionDir);

        // 3a. Verify collection.dat (collection merkle tree - no checksum)
        const collectionDatPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ collectionDir, "collection.dat" });
        var collectionDatPathOwned = true;
        // An error keeps the path in the result, so only a clean check frees it.
        defer if (collectionDatPathOwned) {
            allocator.free(collectionDatPath);
        };
        if (try assetStorage.fileExists(allocator, io, collectionDatPath)) {
            const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{collectionDatPath});
            log.verbose(message);
            allocator.free(message);
            result.totalFiles += 1;
            const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, collectionDatPath);
            result.totalSize += verifyResult.size;
            if (verifyResult.valid) {
                result.validFiles += 1;
            } else {
                collectionDatPathOwned = false;
                try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, collectionDatPath, verifyResult.@"error" orelse "Unknown error");
                if (verifyResult.@"error") |errorText| {
                    allocator.free(errorText);
                }
            }
            try reportDatabaseFileProgress(allocator, io, log, progressCallback, &filesVerified, expectedTotal);
        }
        // 3b. Get all files in the collection directory (v6: shards/ subdir)
        const shardsDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ collectionDir, "shards" });
        defer allocator.free(shardsDir);
        const collectionFiles = try assetStorage.listFiles(allocator, io, shardsDir, 10000, null);
        defer collectionFiles.deinit(allocator);
        for (collectionFiles.names) |fileName| {
            const filePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ collectionDir, "shards", fileName });
            var filePathOwned = true;
            // An error keeps the path in the result, so only a clean check frees it.
            defer if (filePathOwned) {
                allocator.free(filePath);
            };
            result.totalFiles += 1;
            if (std.mem.endsWith(u8, fileName, ".dat")) {
                // Shard merkle tree file (no checksum)
                const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                log.verbose(message);
                allocator.free(message);
                const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, filePath);
                result.totalSize += verifyResult.size;
                if (verifyResult.valid) {
                    result.validFiles += 1;
                } else {
                    filePathOwned = false;
                    try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, filePath, verifyResult.@"error" orelse "Unknown error");
                    if (verifyResult.@"error") |errorText| {
                        allocator.free(errorText);
                    }
                }
                try reportDatabaseFileProgress(allocator, io, log, progressCallback, &filesVerified, expectedTotal);
            } else {
                // Shard data file (with checksum)
                const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                log.verbose(message);
                allocator.free(message);
                // A labeled block whose error is caught.
                verifyShard: {
                    const verifyResult = verifySerializedFile(allocator, io, log, assetStorage, filePath) catch |err| {
                        filePathOwned = false;
                        try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, filePath, errors.errorMessage(err));
                        break :verifyShard;
                    };
                    result.totalSize += verifyResult.size;
                    if (verifyResult.valid) {
                        result.validFiles += 1;
                    } else {
                        filePathOwned = false;
                        try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, filePath, verifyResult.@"error" orelse "Unknown error");
                        if (verifyResult.@"error") |errorText| {
                            allocator.free(errorText);
                        }
                    }
                }
                try reportDatabaseFileProgress(allocator, io, log, progressCallback, &filesVerified, expectedTotal);
            }
        }
    }

    // 4. Verify sort_indexes
    if (try assetStorage.dirExists(allocator, io, ".db/bson/indexes")) {
        const sortIndexCollections = try assetStorage.listDirs(allocator, io, ".db/bson/indexes", 1000, null);
        defer sortIndexCollections.deinit(allocator);

        for (sortIndexCollections.names) |collectionName| {
            const sortIndexCollectionDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ ".db", "bson", "indexes", collectionName });
            defer allocator.free(sortIndexCollectionDir);
            const indexDirs = try assetStorage.listDirs(allocator, io, sortIndexCollectionDir, 1000, null);
            defer indexDirs.deinit(allocator);

            for (indexDirs.names) |indexDirName| {
                const indexDir = try storage_zig.storage_factory.pathJoin(allocator, &.{ sortIndexCollectionDir, indexDirName });
                defer allocator.free(indexDir);

                // Get all files in the index directory
                const indexFiles = try assetStorage.listFiles(allocator, io, indexDir, 10000, null);
                defer indexFiles.deinit(allocator);

                for (indexFiles.names) |fileName| {
                    // Skip build.checkpoint files
                    if (std.mem.eql(u8, fileName, "build.checkpoint")) {
                        continue;
                    }

                    const filePath = try storage_zig.storage_factory.pathJoin(allocator, &.{ indexDir, fileName });
                    var filePathOwned = true;
                    // An error keeps the path in the result, so only a clean check frees it.
                    defer if (filePathOwned) {
                        allocator.free(filePath);
                    };
                    result.totalFiles += 1;

                    // files.dat and page files (all have checksum)
                    const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                    log.verbose(message);
                    allocator.free(message);
                    // A labeled block whose error is caught.
                    verifyIndexFile: {
                        const verifyResult = verifySerializedFile(allocator, io, log, assetStorage, filePath) catch |err| {
                            filePathOwned = false;
                            try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, filePath, errors.errorMessage(err));
                            break :verifyIndexFile;
                        };
                        result.totalSize += verifyResult.size;
                        if (verifyResult.valid) {
                            result.validFiles += 1;
                        } else {
                            filePathOwned = false;
                            try addDatabaseFileError(allocator, &invalidFiles, &fileErrors, filePath, verifyResult.@"error" orelse "Unknown error");
                            if (verifyResult.@"error") |errorText| {
                                allocator.free(errorText);
                            }
                        }
                    }
                    try reportDatabaseFileProgress(allocator, io, log, progressCallback, &filesVerified, expectedTotal);
                }
            }
        }
    }

    // Ensure totalFiles reflects the expected total
    result.totalFiles = expectedTotal;

    result.invalidFiles = try invalidFiles.toOwnedSlice(allocator);
    result.errors = try fileErrors.toOwnedSlice(allocator);
    return result;
}
