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
    // The list of new files that were added to the database.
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
// The state of a verification that the task completion callback and the tree traversal callback update.
// The lists grow here and are copied to the IVerifyResult at the end.
//
const VerifyState = struct {
    // Allocates the lists and the file names copied from task results.
    allocator: std.mem.Allocator,

    // The counters of the result (the lists are kept below).
    result: IVerifyResult,

    // The files that were modified.
    modified: std.ArrayList([]const u8),

    // The files that were removed.
    removed: std.ArrayList([]const u8),

    // Asset paths without a matching database record.
    recordMismatches: std.ArrayList([]const u8),

    // The number of files in the tree.
    totalFiles: u64,

    // True when the database is a partial replica.
    isPartial: bool,

    // Reports progress.
    progressCallback: ?ProgressCallback,

    // The queue the verify-file tasks are added to.
    queue: *TaskQueue,

    // The normalized path filter.
    pathFilter: ?[]const u8,

    // Identifies the database for the tasks.
    storageDescriptor: IDatabaseDescriptor,

    // The verification options.
    options: ?IVerifyOptions,

    // Hash of each database record by record ID.
    recordIdToHash: *std.StringHashMapUnmanaged([]const u8),

    //
    // Registers a callback to integrate results as tasks complete.
    // Runs on the thread blocked in awaitAllTasks.
    //
    fn onTaskComplete(context: ?*anyopaque, io: std.Io, _: std.mem.Allocator, _: Timers, log: ILog, taskResult: ITaskResult) anyerror!void {
        const self: *VerifyState = @ptrCast(@alignCast(context.?));
        const allocator = self.allocator;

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
                }
                else {
                    // Count as unmodified since missing files are expected in partial databases
                    self.result.numUnmodified += 1;

                    const message = try std.fmt.allocPrint(allocator, "File {s} is missing, but not an issue because this is a partial database.", .{fileResult.fileName});
                    defer allocator.free(message);
                    log.verbose(message);
                }
            }
            else if (fileResult.status == .modified) {
                try self.modified.append(allocator, try allocator.dupe(u8, fileResult.fileName));

                const message = try std.fmt.allocPrint(allocator, "File {s} is modified.", .{fileResult.fileName});
                defer allocator.free(message);
                log.verbose(message);
            }
            else {
                self.result.numUnmodified += 1;

                //
                // Too noisy:
                //
                // log.verbose(`File ${fileResult.fileName} is not modified.`)
            }
        }
        else if (taskResult.status == TaskStatus.Failed) {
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
            }
            else {
                log.err(message);
            }
            self.result.numFailures += 1;
        }
    }

    //
    // Queues the verification of a node and checks asset records.
    //
    fn visitNode(self: *VerifyState, io: std.Io, log: ILog, node: *SortNode) !void {
        const allocator = self.allocator;
        self.result.nodesProcessed += 1;

        if (node.name) |nodeName| {
            // Apply path filter before queuing the task
            if (self.pathFilter != null and !std.mem.startsWith(u8, nodeName, self.pathFilter.?)) {
                return; // Skip this node
            }

            var taskData = try verify_worker.verifyFileDataToJson(allocator, .{
                .node = node.*,
                .storageDescriptor = self.storageDescriptor,
                .options = .{
                    .full = if (self.options) |options| options.full else null,
                },
            });
            defer node_utils.fs.deinitJsonValue(allocator, &taskData);
            const taskId = try self.queue.addTask(io, allocator, log, "verify-file", taskData, null, null);
            allocator.free(taskId);

            // Check asset nodes have a database record with the correct id and hash.
            if (std.mem.startsWith(u8, nodeName, "asset/") and node.contentHash != null) {
                const assetId = nodeName["asset/".len..];
                const expectedHashHex = try std.fmt.allocPrint(allocator, "{x}", .{node.contentHash.?});
                defer allocator.free(expectedHashHex);
                const dbHash = self.recordIdToHash.get(assetId);
                if (dbHash == null) {
                    // Record is absent. For partial databases this is expected: BSON shard
                    // data may not have been copied yet. For full databases it is an error.
                    if (!self.isPartial) {
                        try self.recordMismatches.append(allocator, try allocator.dupe(u8, nodeName));
                        const message = try std.fmt.allocPrint(allocator, "Record missing for {s}.", .{nodeName});
                        defer allocator.free(message);
                        log.verbose(message);
                    }
                    else {
                        const message = try std.fmt.allocPrint(allocator, "Record missing for {s}, but not an issue because this is a partial database.", .{nodeName});
                        defer allocator.free(message);
                        log.verbose(message);
                    }
                }
                else if (!std.mem.eql(u8, dbHash.?, expectedHashHex)) {
                    // Record exists but its hash is wrong: always an error, even for partial databases.
                    try self.recordMismatches.append(allocator, try allocator.dupe(u8, nodeName));
                    const message = try std.fmt.allocPrint(allocator, "Record mismatch for {s}. Expected hash {s}, found hash {s}.", .{ nodeName, expectedHashHex, dbHash.? });
                    defer allocator.free(message);
                    log.verbose(message);
                }
            }
        }
    }
};

//
// Adds the node and every node below it to the list, each node before its left side and its left side before its right, the order
// traverseTreeAsync visits them in. (Zig: verify visits the nodes after gathering them rather than in traverseTreeAsync's callback,
// because visiting one queues a task, which takes the thread's Io, and the callback is given none.)
//
fn gatherNodes(allocator: std.mem.Allocator, node: ?*SortNode, nodes: *std.ArrayList(*SortNode)) !void {
    const current = node orelse {
        return;
    };
    try nodes.append(allocator, current);
    try gatherNodes(allocator, current.left, nodes);
    try gatherNodes(allocator, current.right, nodes);
}

//
// Verifies the media file database.
// Checks for missing files, modified files, and new files.
// If any files are corrupted, this will pick them up as modified.
// Also checks each asset in the merkle tree has a database record with the correct id and hash.
// A caller with nothing to supply for an optional parameter passes null.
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
    var loadOperation: retry_operations.LoadMerkleTreeOperation("() => loadMerkleTree(databaseStorage)") = .{ .storage = databaseStorage };
    const merkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load merkle tree", .{});
    };
    var ownedMerkleTree = merkleTree;
    defer ownedMerkleTree.deinit(allocator);

    const totalFiles: u64 = if (merkleTree.sort) |sort| sort.leafCount else 0;
    var recordIdToHash: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer recordIdToHash.deinit(allocator);
    var state: VerifyState = .{
        .allocator = allocator,
        .result = .{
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
        },
        .modified = .empty,
        .removed = .empty,
        .recordMismatches = .empty,
        .totalFiles = totalFiles,
        .isPartial = false,
        .progressCallback = progressCallback,
        .queue = undefined,
        .pathFilter = pathFilter,
        .storageDescriptor = storageDescriptor,
        .options = options,
        .recordIdToHash = &recordIdToHash,
    };

    //
    // Check the merkle tree to find files that have been removed.
    //
    if (progressCallback) |callback| {
        if (options != null and options.?.pathFilter != null and options.?.pathFilter.?.len > 0) {
            try reportProgress(allocator, io, log, callback, "Verifying files matching: {s}", .{options.?.pathFilter.?});
        }
        else {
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
    state.queue = queue;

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
    _ = try queue.onTaskComplete(allocator, .{ .context = &state, .function = VerifyState.onTaskComplete });

    //
    // Check if database is partial - missing files should be ignored for partial databases
    //
    state.isPartial = media_file_database.isPartialDatabase(merkleTree.databaseMetadata);

    //
    // Queue up all verification tasks and check asset records against the database in a single traversal.
    // Pass the storage descriptor instead of the storage object (which can't be serialized).
    // Filter nodes by pathFilter before queuing tasks.
    //
    var nodes: std.ArrayList(*SortNode) = .empty;
    defer nodes.deinit(allocator);
    try gatherNodes(allocator, merkleTree.sort, &nodes);
    for (nodes.items) |node| {
        try state.visitNode(io, log, node);
    }

    //
    // Wait for all tasks to complete.
    //
    try queue.awaitAllTasks(io, allocator, timers, log);

    state.result.modified = try state.modified.toOwnedSlice(allocator);
    state.result.removed = try state.removed.toOwnedSlice(allocator);
    state.result.recordMismatches = try state.recordMismatches.toOwnedSlice(allocator);
    return state.result;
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
// The state of verifyDatabaseFiles that its helper functions update.
//
const DatabaseFileVerifyState = struct {
    // Allocates the lists.
    allocator: std.mem.Allocator,

    // The counters of the result.
    result: IDatabaseFileVerifyResult,

    // The files that failed verification.
    invalidFiles: std.ArrayList([]const u8),

    // The errors of the files that failed verification.
    errors: std.ArrayList(IDatabaseFileVerifyError),

    // The number of files verified so far.
    filesVerified: u64,

    // The number of files to verify.
    expectedTotal: u64,

    // Reports progress.
    progressCallback: ?ProgressCallback,

    //
    // Helper to add an error
    //
    fn addError(self: *DatabaseFileVerifyState, file: []const u8, fileError: []const u8) !void {
        try self.invalidFiles.append(self.allocator, file);
        try self.errors.append(self.allocator, .{ .file = file, .@"error" = try self.allocator.dupe(u8, fileError) });
    }

    //
    // Helper to report progress
    //
    fn reportProgress(self: *DatabaseFileVerifyState, io: std.Io, log: ILog) !void {
        self.filesVerified += 1;
        try verify_reportProgress(self.allocator, io, log, self.progressCallback, "Verified database file {d} of {d}", .{ self.filesVerified, self.expectedTotal });
    }
};

//
// The module level reportProgress, named so that DatabaseFileVerifyState.reportProgress can call it.
//
const verify_reportProgress = reportProgress;

//
// Verifies all database files (merkle trees, metadata collection, sort indexes).
// Checks size and checksum for each file.
//
// @param assetStorage - Storage rooted at the asset storage root (database files live under .db/)
//
pub fn verifyDatabaseFiles(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, progressCallback: ?ProgressCallback) !IDatabaseFileVerifyResult {
    var state: DatabaseFileVerifyState = .{
        .allocator = allocator,
        .result = .{
            .totalFiles = 0,
            .totalSize = 0,
            .validFiles = 0,
            .invalidFiles = &.{},
            .errors = &.{},
        },
        .invalidFiles = .empty,
        .errors = .empty,
        .filesVerified = 0,
        .expectedTotal = 0,
        .progressCallback = progressCallback,
    };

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

    // Helper to report progress
    state.expectedTotal = expectedTotal;

    //
    // Phase 2: Verify all files
    //

    // 1. Verify files.dat (database merkle tree)
    if (try assetStorage.fileExists(allocator, io, ".db/files.dat")) {
        log.verbose("Verifying .db/files.dat");
        state.result.totalFiles += 1;
        const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, ".db/files.dat");
        state.result.totalSize += verifyResult.size;
        if (verifyResult.valid) {
            state.result.validFiles += 1;
        }
        else {
            try state.addError(try allocator.dupe(u8, ".db/files.dat"), verifyResult.@"error" orelse "Unknown error");
            if (verifyResult.@"error") |errorText| {
                allocator.free(errorText);
            }
        }
        try state.reportProgress(io, log);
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
            state.result.totalFiles += 1;
            const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, collectionDatPath);
            state.result.totalSize += verifyResult.size;
            if (verifyResult.valid) {
                state.result.validFiles += 1;
            }
            else {
                collectionDatPathOwned = false;
                try state.addError(collectionDatPath, verifyResult.@"error" orelse "Unknown error");
                if (verifyResult.@"error") |errorText| {
                    allocator.free(errorText);
                }
            }
            try state.reportProgress(io, log);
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
            state.result.totalFiles += 1;
            if (std.mem.endsWith(u8, fileName, ".dat")) {
                // Shard merkle tree file (no checksum)
                const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                    log.verbose(message);
                    allocator.free(message);
                const verifyResult = try verifySerializedFile(allocator, io, log, assetStorage, filePath);
                state.result.totalSize += verifyResult.size;
                if (verifyResult.valid) {
                    state.result.validFiles += 1;
                }
                else {
                    filePathOwned = false;
                    try state.addError(filePath, verifyResult.@"error" orelse "Unknown error");
                    if (verifyResult.@"error") |errorText| {
                        allocator.free(errorText);
                    }
                }
                try state.reportProgress(io, log);
            }
            else {
                // Shard data file (with checksum)
                const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                    log.verbose(message);
                    allocator.free(message);
                // A labeled block whose error is caught.
                verifyShard: {
                    const verifyResult = verifySerializedFile(allocator, io, log, assetStorage, filePath) catch |err| {
                        filePathOwned = false;
                        try state.addError(filePath, errors.errorMessage(err));
                        break :verifyShard;
                    };
                    state.result.totalSize += verifyResult.size;
                    if (verifyResult.valid) {
                        state.result.validFiles += 1;
                    }
                    else {
                        filePathOwned = false;
                        try state.addError(filePath, verifyResult.@"error" orelse "Unknown error");
                        if (verifyResult.@"error") |errorText| {
                            allocator.free(errorText);
                        }
                    }
                }
                try state.reportProgress(io, log);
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
                    state.result.totalFiles += 1;

                    // files.dat and page files (all have checksum)
                    const message = try std.fmt.allocPrint(allocator, "Verifying {s}", .{filePath});
                    log.verbose(message);
                    allocator.free(message);
                    // A labeled block whose error is caught.
                    verifyIndexFile: {
                        const verifyResult = verifySerializedFile(allocator, io, log, assetStorage, filePath) catch |err| {
                            filePathOwned = false;
                            try state.addError(filePath, errors.errorMessage(err));
                            break :verifyIndexFile;
                        };
                        state.result.totalSize += verifyResult.size;
                        if (verifyResult.valid) {
                            state.result.validFiles += 1;
                        }
                        else {
                            filePathOwned = false;
                            try state.addError(filePath, verifyResult.@"error" orelse "Unknown error");
                            if (verifyResult.@"error") |errorText| {
                                allocator.free(errorText);
                            }
                        }
                    }
                    try state.reportProgress(io, log);
                }
            }
        }
    }

    // Ensure totalFiles reflects the expected total
    state.result.totalFiles = expectedTotal;

    state.result.invalidFiles = try state.invalidFiles.toOwnedSlice(allocator);
    state.result.errors = try state.errors.toOwnedSlice(allocator);
    return state.result;
}
