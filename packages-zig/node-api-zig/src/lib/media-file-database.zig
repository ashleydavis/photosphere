const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const tree = @import("tree.zig");
const open_storage = @import("open-storage.zig");
const retry_operations = @import("retry-operations.zig");
const resolve_storage_credentials = @import("resolve-storage-credentials.zig");
const lazy_origin_storage = @import("lazy-origin-storage.zig");
const encryption = @import("encryption-zig");
const LazyOriginStorage = lazy_origin_storage.LazyOriginStorage;
const merkle_tree = merkle_tree_zig.merkle_tree;
const bson = serialization_zig.bson;
const errors = utils.errors;
const retry = utils.retry.retry;
const retryOnce = utils.retry.retryOnce;
const DATABASE_REACHABLE_TIMEOUT = api.constants.DATABASE_REACHABLE_TIMEOUT;
const IStorage = storage_zig.storage.IStorage;
const IFileInfo = storage_zig.storage.IFileInfo;
const hash = @import("hash.zig");
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const IMerkleTree = merkle_tree.IMerkleTree;
const BsonDatabase = bdb.database.BsonDatabase;
const IBsonCollection = bdb.collection.IBsonCollection;
const BsonDocument = bson.BsonDocument;
const BsonValue = bson.BsonValue;
const IFileStat = @import("file-scanner.zig").IFileStat;
const tools = @import("tools-zig");
const Image = tools.Image;
const InProcessRunner = @import("node-utils-zig").in_process_tools.InProcessRunner;
const ILocation = utils.reverse_geocode.ILocation;

//
// Writes a file to a storage.
//
fn WriteOperation() type {
    return struct {
        // The storage to write to.
        storage: IStorage,

        // The file to write.
        fileName: []const u8,

        // The content type of the file.
        contentType: ?[]const u8,

        // The contents of the file.
        data: []const u8,

        //
        // Writes the file.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !void {
            return self.storage.write(allocator, io, self.fileName, self.contentType, self.data);
        }
    };
}

//
// Writes a file to a storage from a stream.
//
fn WriteStreamOperation() type {
    return struct {
        // The storage to write to.
        storage: IStorage,

        // The file to write.
        fileName: []const u8,

        // The content type of the file.
        contentType: ?[]const u8,

        // The stream to write from.
        inputStream: *std.Io.Reader,

        // The number of bytes the stream will hold, when known.
        contentLength: ?u64,

        //
        // Writes the stream to the file.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !void {
            return self.storage.writeStream(allocator, io, self.fileName, self.contentType, self.inputStream, self.contentLength);
        }
    };
}

//
// Computes the hash of an asset by streaming it from a storage.
//
fn ComputeAssetHashOperation() type {
    return struct {
        // The storage holding the file.
        storage: IStorage,

        // The file to hash.
        fileName: []const u8,

        // The information about the file.
        fileInfo: IFileInfo,

        //
        // Streams the file and hashes it.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !merkle_tree_zig.merkle_tree.IHashedData {
            const readStream = try self.storage.readStream(allocator, io, log, self.fileName);
            defer readStream.destroy(allocator, io);
            return hash.computeAssetHash(allocator, readStream.reader(), .{
                .contentType = self.fileInfo.contentType,
                .length = self.fileInfo.length,
                .lastModified = self.fileInfo.lastModified,
            });
        }
    };
}

//
// Extract dominant color from thumbnail buffer using ImageMagick
//
pub fn extractDominantColorFromThumbnail(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, inputPath: []const u8) !?[3]f64 {
    var image = Image.init(inputPath);
    return try image.getDominantColor(allocator, io, log, toolRunner);
}

//
// A function that validates a file.
// (Zig: a closure; `function` is called with `context`. The strings are only valid during the call.)
//
pub const FileValidator = struct {
    // The state of the validator, passed to function.
    context: ?*anyopaque,

    // The validator function.
    function: *const fn (context: ?*anyopaque, io: std.Io, filePath: []const u8, fileStat: IFileStat, contentType: []const u8, zipFilePath: ?[]const u8) anyerror!bool,

    //
    // Invokes the validator.
    //
    pub fn call(self: FileValidator, io: std.Io, filePath: []const u8, fileStat: IFileStat, contentType: []const u8, zipFilePath: ?[]const u8) anyerror!bool {
        return self.function(self.context, io, filePath, fileStat, contentType, zipFilePath);
    }
};

//
// Progress callback for the add operation.
// (Zig: a closure; `function` is called with `context`. The message is only valid during the call.)
//
pub const ProgressCallback = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function.
    function: *const fn (context: ?*anyopaque, io: std.Io, log: ILog, currentlyScanning: ?[]const u8) void,

    //
    // Invokes the callback.
    //
    pub fn call(self: ProgressCallback, io: std.Io, log: ILog, currentlyScanning: ?[]const u8) void {
        self.function(self.context, io, log, currentlyScanning);
    }
};

//
// Size of the micro thumbnail.
//
pub const MICRO_MIN_SIZE: f64 = 40;

//
// Quality of the micro thumbnail.
//
pub const MICRO_QUALITY: f64 = 75;

//
// Size of the thumbnail.
//
pub const THUMBNAIL_MIN_SIZE: f64 = 300;

//
// Quality of the thumbnail.
//
pub const THUMBNAIL_QUALITY: f64 = 90;

//
// Size of the display image.
//
pub const DISPLAY_MIN_SIZE: f64 = 1000;

//
// Quality of the display image.
//
pub const DISPLAY_QUALITY: f64 = 95;

//
// Whether the database holds every asset or only a partial set.
// "partial" means only the thumb directory's assets are present locally and the rest are fetched
// lazily from the database's origin.
//
pub const DatabaseMode = enum {
    // Every asset is present.
    full,

    // Only the thumb directory's assets are present.
    partial,
};

//
// A summary of the database.
//
pub const IDatabaseSummary = struct {
    // Whether this database is a full copy or a partial replica.
    mode: DatabaseMode,

    // Total number of files imported into the database.
    totalImports: u64,

    // Total number of files in the database (including thumbnails, display images, BSON files, etc.).
    totalFiles: u64,

    // Total size of all files in bytes.
    totalSize: u64,

    // Total number of nodes in the merkle tree.
    totalNodes: u64,

    // Full hash of the tree root.
    fullHash: []const u8,

    // Root hash of the files merkle tree.
    filesHash: ?[]const u8,

    // Root hash of the BSON database merkle tree.
    databaseHash: ?[]const u8,

    // Database version from merkle tree.
    databaseVersion: u32,
};

//
// Database metadata that gets embedded in the merkle tree
// (Zig: IMerkleTree.databaseMetadata is a BSON document, because that is how the metadata is stored in the tree
// file. The document has these keys:
//   filesImported: number     Number of files imported into the database
//   deletedAssetIds?: string[] List of asset IDs that have been deleted from the database
//   isPartial?: boolean       If true, this database is a partial copy (only thumb directory assets are present)
// The functions below read and create it.)
//

//
// TODO: a filesImported that is not a whole number reads as 0 or truncated.
//
// Gets the number of files imported from the database metadata, or 0 when there is none.
//
pub fn getFilesImported(databaseMetadata: ?BsonDocument) u64 {
    const metadata = databaseMetadata orelse {
        return 0;
    };
    const value = metadata.get("filesImported") orelse {
        return 0;
    };
    const number: f64 = switch (value) {
        .number => |number| number,
        .double => |number| number,
        .int32 => |number| @floatFromInt(number),
        .int64 => |number| @floatFromInt(number),
        else => 0,
    };
    if (!(number > 0) or !std.math.isFinite(number)) {
        return 0;
    }
    return @intFromFloat(number);
}

//
// Whether the database metadata says the database is partial (`isPartial` is true).
//
pub fn isPartialDatabase(databaseMetadata: ?BsonDocument) bool {
    const metadata = databaseMetadata orelse {
        return false;
    };
    const value = metadata.get("isPartial") orelse {
        return false;
    };
    return switch (value) {
        .boolean => |boolean| boolean,
        else => false,
    };
}

//
// Creates the metadata document `{ filesImported: 0 }`.
//
pub fn emptyDatabaseMetadata(allocator: std.mem.Allocator) !BsonDocument {
    var metadata: BsonDocument = .empty;
    try metadata.put(allocator, "filesImported", .{
        .number = 0,
    });
    return metadata;
}

//
// Copies a metadata document (same keys in the same order).
//
pub fn copyDatabaseMetadata(allocator: std.mem.Allocator, databaseMetadata: BsonDocument) !BsonDocument {
    // A deep copy: the two documents are freed separately, so they must not share the strings and arrays they hold.
    return databaseMetadata.dupe(allocator);
}

//
// The counts of an import.
//
pub const IAddSummary = struct {
    //
    // The number of files added to the database.
    //
    filesAdded: f64 = 0,

    //
    // The number of files already in the database.
    //
    filesAlreadyAdded: f64 = 0,

    //
    // The number of files ignored (because they are not media files).
    //
    filesIgnored: f64 = 0,

    //
    // The number of files that failed to be added to the database.
    //
    filesFailed: f64 = 0,

    //
    // The number of files that were processed (completed or failed).
    //
    filesProcessed: f64 = 0,

    //
    // The total size of the files added to the database.
    //
    totalSize: f64 = 0,

    //
    // The average size of the files added to the database.
    //
    averageSize: f64 = 0,
};

//
// How long each part of producing an asset's details took.
//
// Carried out with the details themselves so an import can say where its time went. The three
// derivative images are reported apart from each other because each is a separate decode of the full
// size original today, and whether that is worth changing is a question only the numbers answer.
//
pub const IAssetDetailTimings = struct {
    // Asking the media tool for the image dimensions, which spawns it once per file.
    probeMs: f64 = 0,

    // Reading the item's own metadata: the EXIF block on a photo, the probe on a video.
    metadataMs: f64 = 0,

    // Producing each of the three derivative images.
    microMs: f64 = 0,
    thumbnailMs: f64 = 0,
    displayMs: f64 = 0,
};

//
// Represents the resolution of the image or video.
//
pub const IResolution = struct {
    //
    // The width of the image or video.
    //
    width: f64,

    //
    // The height of the image or video.
    //
    height: f64,
};

//
// Collects the details of an asset.
//
pub const IAssetDetails = struct {
    //
    // The resolution of the image/video.
    //
    resolution: IResolution,

    //
    // Where the time went producing these details.
    //
    detailTimings: IAssetDetailTimings,

    //
    // The generated micro thumbnail of the image/video.
    // Allocated by getVideoDetails and getImageDetails; the caller frees it.
    //
    microPath: []const u8,

    //
    // The generated thumbnail of the image/video.
    // Allocated by getVideoDetails and getImageDetails; the caller frees it.
    //
    thumbnailPath: []const u8,

    //
    // The content type of the thumbnail.
    //
    thumbnailContentType: []const u8,

    //
    // The display image.
    // Allocated by getImageDetails when there is one; the caller frees it.
    //
    displayPath: ?[]const u8 = null,

    //
    // The content type of the display image.
    //
    displayContentType: ?[]const u8 = null,

    //
    // Metadata, if any. Owned by the metadata parse that produced it.
    //
    metadata: ?BsonValue = null,

    //
    // GPS coordinates of the asset.
    //
    coordinates: ?ILocation = null,

    //
    // Date of the asset.
    // Allocated by getVideoDetails and getImageDetails when there is one; the caller frees it.
    //
    photoDate: ?[]const u8 = null,

    //
    // Duration of the video, if known.
    //
    duration: ?f64 = null,
};

//
// Writes the database README.md file to a storage.
//
const WriteReadmeOperation = WriteOperation();

//
// Creates the README.md file in the database.
// Returns the updated merkle tree with the README.md file added.
//
pub fn createReadme(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    rawStorage: IStorage,
    merkleTree: IMerkleTree,
) !IMerkleTree {
    // Create README.md file with warning about manual modifications
    var writeOperation: WriteReadmeOperation = .{
        .storage = rawStorage,
        .fileName = "README.md",
        .contentType = "text/markdown",
        .data = DATABASE_README_CONTENT,
    };
    try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, 30_000, null);

    var infoOperation: retry_operations.InfoOperation() = .{
        .storage = rawStorage,
        .fileName = "README.md",
    };
    const readmeInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("README.md file not found after creation.", .{});
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer readmeInfo.deinit(allocator);

    var hashOperation: retry_operations.ComputeStorageHashOperation() = .{
        .storage = rawStorage,
        .fileName = "README.md",
    };
    const readmeHash = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, 30_000, null);

    return try merkle_tree.addItem(allocator, &merkleTree, .{
        .name = "README.md",
        .hash = try allocator.dupe(u8, &readmeHash),
        .length = readmeInfo.length,
        .lastModified = readmeInfo.lastModified,
        .ownsHash = true,
    });
}

//
// The database dependencies returned by createMediaFileDatabase.
//
pub const IMediaFileDatabase = struct {
    // The storage the database was created with.
    assetStorage: IStorage,

    // The BSON database stored under .db/bson.
    bsonDatabase: *BsonDatabase,

    // The metadata collection of the BSON database.
    metadataCollection: *IBsonCollection,

    //
    // Releases the caches the BSON database and its collections own. Call it when the database is finished with.
    //
    pub fn deinit(self: *IMediaFileDatabase) void {
        self.bsonDatabase.deinit();
    }
};

//
// Creates database dependencies. Uses v6 layout (BSON under .db/bson).
// Only psi upgrade reads the old "metadata/" layout when migrating v5 → v6.
// (Zig: the database is allocated with the allocator and keeps it.)
//
pub fn createMediaFileDatabase(
    allocator: std.mem.Allocator,
    assetStorage: IStorage,
    uuidGenerator: IUuidGenerator,
    timestampProvider: ITimestampProvider,
) !IMediaFileDatabase {
    const bsonDatabase = try BsonDatabase.init(allocator, assetStorage, ".db/bson", uuidGenerator, timestampProvider);

    const metadataCollection = try bsonDatabase.collection("metadata");

    return .{
        .assetStorage = assetStorage,
        .bsonDatabase = bsonDatabase,
        .metadataCollection = metadataCollection,
    };
}

//
// Creates a new media file database.
//
pub fn createDatabase(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    uuidGenerator: IUuidGenerator,
    metadataCollection: *IBsonCollection,
    databaseId: ?[]const u8,
) !void {

    if (!try assetStorage.isEmpty(allocator, io, "/")) {
        return errors.throwError("Cannot create new media file database in {s}. This storage location already contains files! Please create your database in a new empty directory.", .{assetStorage.location});
    }

    const treeId = if (databaseId != null and databaseId.?.len > 0) databaseId.? else try uuidGenerator.generate(allocator, io);
    var merkleTree = merkle_tree.createTree(treeId);
    // A generated id belongs to the tree, which frees it when it is destroyed.
    merkleTree.ownsId = databaseId == null or databaseId.?.len == 0;
    // Registered before anything that can fail, so a failure frees the id and metadata the tree owns.
    defer merkleTree.deinit(allocator);
    merkleTree.databaseMetadata = try emptyDatabaseMetadata(allocator);

    try ensureSortIndex(allocator, io, log, metadataCollection);

    merkleTree = try createReadme(allocator, io, log, rawStorage, merkleTree);

    var saveOperation: retry_operations.SaveMerkleTreeOperation() = .{
        .merkleTree = &merkleTree,
        .storage = assetStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);

    try api.database_config.saveDatabaseConfig(allocator, io, log, rawStorage, api.database_config.IDatabaseConfig{});

    log.verbose("Created new media file database.");
}

//
// Loads sort indexes for an existing media file database.
//
pub fn loadSortIndexes(
    allocator: std.mem.Allocator,
    log: ILog,
    assetStorage: IStorage,
    _metadataCollection: *IBsonCollection,
) !void {
    _ = _metadataCollection;
    const message = try std.fmt.allocPrint(allocator, "Loaded existing media file database from: {s}", .{assetStorage.location});
    defer allocator.free(message);
    log.verbose(message);
}

//
// Ensures the sort index for a field exists.
//
fn EnsureSortIndexOperation() type {
    return struct {
        // The collection that owns the sort index.
        metadataCollection: *IBsonCollection,

        // The field the index sorts by.
        fieldName: []const u8,

        // The sort direction.
        direction: bdb.sort_index.SortDirection,

        // The type of the sorted values.
        sortDataType: bdb.sort_index.SortDataType,

        //
        // Loads the sort index, building it when it does not exist.
        //
        pub fn run(self: *@This(), _: std.mem.Allocator, io: std.Io, log: ILog) !void {
            const sortIndex = try self.metadataCollection.sortIndex(self.fieldName, self.direction);
            try sortIndex.ensure(io, log, self.metadataCollection, self.sortDataType);
        }
    };
}

//
// Ensures the sort index exists.
//
pub fn ensureSortIndex(allocator: std.mem.Allocator, io: std.Io, log: ILog, metadataCollection: *IBsonCollection) !void {
    var hashOperation: EnsureSortIndexOperation() = .{
        .metadataCollection = metadataCollection,
        .fieldName = "hash",
        .direction = .asc,
        .sortDataType = .string,
    };
    try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, 30_000, null);
    var photoDateOperation: EnsureSortIndexOperation() = .{
        .metadataCollection = metadataCollection,
        .fieldName = "photoDate",
        .direction = .desc,
        .sortDataType = .date,
    };
    try retry(allocator, io, log, &photoDateOperation, 3, 1_000, 2, 30_000, null);
}

//
// Gets the root hash of the database's BSON tree.
//
const GetDatabaseRootHashOperation = struct {
    // The database storage.
    assetStorage: IStorage,

    //
    // Gets the root hash of the BSON database tree.
    //
    pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !?[]const u8 {
        return bdb.merkle_tree.getDatabaseRootHash(allocator, io, log, self.assetStorage, ".db/bson");
    }
};

//
// Gets a summary of the entire media file database.
//
pub fn getDatabaseSummary(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage) !IDatabaseSummary {
    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{
        .storage = assetStorage,
    };
    var merkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load merkle tree.", .{});
    };
    defer merkleTree.deinit(allocator);

    const filesImported = getFilesImported(merkleTree.databaseMetadata);

    // Get root hashes from both merkle trees (compute inline to avoid loading merkle tree again)
    const filesRootHash: ?[]const u8 = if (merkleTree.merkle) |merkle| merkle.hash else null;
    var rootHashOperation: GetDatabaseRootHashOperation = .{
        .assetStorage = assetStorage,
    };
    const databaseRootHash = try retry(allocator, io, log, &rootHashOperation, 3, 1_000, 2, 30_000, null);
    // The operation returns an owned copy of the root hash; the summary holds its own text copies of it.
    defer if (databaseRootHash) |rootHash| allocator.free(rootHash);

    // Compute aggregate root hash
    var fullHash: []const u8 = undefined;
    if (filesRootHash != null and databaseRootHash != null) {
        const aggregateHash = merkle_tree.combineHashes(filesRootHash.?, databaseRootHash.?);
        fullHash = try std.fmt.allocPrint(allocator, "{x}", .{&aggregateHash});
    }
    else if (filesRootHash) |filesHash| {
        fullHash = try std.fmt.allocPrint(allocator, "{x}", .{filesHash});
    }
    else if (databaseRootHash) |databaseHash| {
        fullHash = try std.fmt.allocPrint(allocator, "{x}", .{databaseHash});
    }
    else {
        fullHash = "empty";
    }

    return .{
        .mode = if (isPartialDatabase(merkleTree.databaseMetadata)) .partial else .full,
        .totalImports = filesImported,
        .totalFiles = if (merkleTree.sort) |sort| sort.leafCount else 0,
        .totalSize = if (merkleTree.sort) |sort| sort.size else 0,
        .totalNodes = if (merkleTree.sort) |sort| sort.nodeCount else 0,
        .fullHash = fullHash,
        .filesHash = if (filesRootHash) |filesHash| try std.fmt.allocPrint(allocator, "{x}", .{filesHash}) else null,
        .databaseHash = if (databaseRootHash) |databaseHash| try std.fmt.allocPrint(allocator, "{x}", .{databaseHash}) else null,
        .databaseVersion = merkleTree.version,
    };
}

//
// Frees the hashes of a database summary. The "empty" full hash is a literal and is not freed.
//
pub fn deinitDatabaseSummary(allocator: std.mem.Allocator, summary: *const IDatabaseSummary) void {
    if (!std.mem.eql(u8, summary.fullHash, "empty")) {
        allocator.free(summary.fullHash);
    }
    if (summary.filesHash) |filesHash| {
        allocator.free(filesHash);
    }
    if (summary.databaseHash) |databaseHash| {
        allocator.free(databaseHash);
    }
}

//
// Streams an asset from the database.
// This is used by the REST API server to read assets.
// (Zig: the stream is destroyed by the caller, with IReadStream.destroy.)
//
pub fn streamAsset(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, assetId: []const u8, assetType: []const u8) !storage_zig.storage.IReadStream {
    const assetPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetType, assetId });
    // The stream opens the file and does not keep the path, so the path is freed once the stream exists.
    defer allocator.free(assetPath);
    return assetStorage.readStream(allocator, io, log, assetPath);
}

//
// Writes an asset from a buffer with a specific asset ID.
// This is used by the REST API server to add assets uploaded via HTTP.
// (Zig: acquireWriteLock and retry are given their parameters in full, as Zig has no default parameter
// values; the lock is released before the failure of the try and catch blocks is returned.)
//
pub fn writeAsset(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetId: []const u8,
    assetType: []const u8,
    contentType: ?[]const u8,
    buffer: []const u8,
) !void {
    const assetPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetType, assetId });
    defer allocator.free(assetPath);

    if (!try api.write_lock.acquireWriteLock(allocator, io, log, rawStorage, sessionId, 3)) {
        return errors.throwError("Failed to acquire write lock.", .{});
    }
    const result = writeAssetUnderLock(allocator, io, log, assetStorage, rawStorage, sessionId, assetType, assetPath, contentType, buffer);
    try api.write_lock.releaseWriteLock(allocator, io, log, rawStorage);
    return result;
}

//
// The try and catch blocks of writeAsset, run holding the write lock.
// (Zig needs them as a function to release the lock in the finally
// block whether they failed or not.)
//
fn writeAssetUnderLock(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetType: []const u8,
    assetPath: []const u8,
    contentType: ?[]const u8,
    buffer: []const u8,
) !void {
    writeAssetTry(allocator, io, log, assetStorage, rawStorage, sessionId, assetType, assetPath, contentType, buffer) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Failed to add asset \"{s}\" from buffer", .{assetPath});
        defer allocator.free(message);
        log.exception(message, err);
        var deleteOperation: retry_operations.DeleteFileOperation() = .{
            .storage = assetStorage,
            .filePath = assetPath,
        };
        try retry(allocator, io, log, &deleteOperation, 3, 1_000, 2, 30_000, null);
        return err;
    };
}

//
// The try block of writeAsset.
//
fn writeAssetTry(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetType: []const u8,
    assetPath: []const u8,
    contentType: ?[]const u8,
    buffer: []const u8,
) !void {
    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{
        .storage = assetStorage,
    };
    var merkleTree: IMerkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load media file database.", .{});
    };
    defer merkleTree.deinit(allocator);

    var writeOperation: WriteOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
        .contentType = contentType,
        .data = buffer,
    };
    try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, 30_000, null);

    var infoOperation: retry_operations.InfoOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
    };
    const assetInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to get info for file \"{s}\"", .{assetPath});
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer assetInfo.deinit(allocator);

    var hashOperation: ComputeAssetHashOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
        .fileInfo = assetInfo,
    };
    const hashedAsset = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, 30_000, null);
    // The tree borrows the hash while it is saved below; this function owns it and frees it on return.
    defer allocator.free(hashedAsset.hash);

    try api.write_lock.refreshWriteLock(allocator, io, log, rawStorage, sessionId);

    merkleTree = try merkle_tree.addItem(allocator, &merkleTree, .{
        .name = assetPath,
        .hash = hashedAsset.hash,
        .length = hashedAsset.length,
        .lastModified = hashedAsset.lastModified,
    });

    if (std.mem.eql(u8, assetType, "asset")) {
        var databaseMetadata = merkleTree.databaseMetadata orelse try emptyDatabaseMetadata(allocator);
        const filesImported = databaseMetadata.get("filesImported") orelse BsonValue.undefined;
        const filesImportedNumber = if (filesImported == .undefined) std.math.nan(f64) else try bdb.js_value.toNumber(allocator, filesImported);
        try databaseMetadata.put(allocator, "filesImported", .{
            .number = filesImportedNumber + 1,
        });
        merkleTree.databaseMetadata = databaseMetadata;
    }

    var saveOperation: retry_operations.SaveMerkleTreeOperation() = .{
        .merkleTree = &merkleTree,
        .storage = assetStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);
    try tree.stampDatabaseModified(allocator, io, log, assetStorage, rawStorage);
}

//
// Writes an asset from a readable byte stream (same lock / merkle behavior as writeAsset).
// Callers that know the byte length (e.g. from Content-Length) should pass it for storage backends that use a size hint.
// (Zig: acquireWriteLock and retry are given their parameters in full, as Zig has no default parameter
// values; the lock is released before the failure of the try and catch blocks is returned.)
//
pub fn writeAssetStream(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetId: []const u8,
    assetType: []const u8,
    contentType: ?[]const u8,
    inputStream: *std.Io.Reader,
    contentLength: ?u64,
) !void {
    const assetPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetType, assetId });
    defer allocator.free(assetPath);

    if (!try api.write_lock.acquireWriteLock(allocator, io, log, rawStorage, sessionId, 3)) {
        return errors.throwError("Failed to acquire write lock.", .{});
    }
    const result = writeAssetStreamUnderLock(allocator, io, log, assetStorage, rawStorage, sessionId, assetType, assetPath, contentType, inputStream, contentLength);
    try api.write_lock.releaseWriteLock(allocator, io, log, rawStorage);
    return result;
}

//
// The try and catch blocks of writeAssetStream, run holding the write lock. (See writeAssetUnderLock.)
//
fn writeAssetStreamUnderLock(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetType: []const u8,
    assetPath: []const u8,
    contentType: ?[]const u8,
    inputStream: *std.Io.Reader,
    contentLength: ?u64,
) !void {
    writeAssetStreamTry(allocator, io, log, assetStorage, rawStorage, sessionId, assetType, assetPath, contentType, inputStream, contentLength) catch |err| {
        const message = try std.fmt.allocPrint(allocator, "Failed to add asset \"{s}\" from stream", .{assetPath});
        defer allocator.free(message);
        log.exception(message, err);
        var deleteOperation: retry_operations.DeleteFileOperation() = .{
            .storage = assetStorage,
            .filePath = assetPath,
        };
        try retry(allocator, io, log, &deleteOperation, 3, 1_000, 2, 30_000, null);
        return err;
    };
}

//
// The try block of writeAssetStream.
//
fn writeAssetStreamTry(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    assetType: []const u8,
    assetPath: []const u8,
    contentType: ?[]const u8,
    inputStream: *std.Io.Reader,
    contentLength: ?u64,
) !void {
    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{
        .storage = assetStorage,
    };
    var merkleTree: IMerkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load media file database.", .{});
    };
    defer merkleTree.deinit(allocator);

    var writeOperation: WriteStreamOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
        .contentType = contentType,
        .inputStream = inputStream,
        .contentLength = contentLength,
    };
    try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, 30_000, null);

    var infoOperation: retry_operations.InfoOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
    };
    const assetInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null);
    if (assetInfo == null or assetInfo.?.length == 0) {
        return errors.throwError("Asset data is empty", .{});
    }
    // The store allocated the content type for the caller, which this function frees on return.
    defer assetInfo.?.deinit(allocator);

    var hashOperation: ComputeAssetHashOperation() = .{
        .storage = assetStorage,
        .fileName = assetPath,
        .fileInfo = assetInfo.?,
    };
    const hashedAsset = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, 30_000, null);
    // The tree borrows the hash while it is saved below; this function owns it and frees it on return.
    defer allocator.free(hashedAsset.hash);

    try api.write_lock.refreshWriteLock(allocator, io, log, rawStorage, sessionId);

    merkleTree = try merkle_tree.addItem(allocator, &merkleTree, .{
        .name = assetPath,
        .hash = hashedAsset.hash,
        .length = hashedAsset.length,
        .lastModified = hashedAsset.lastModified,
    });

    if (std.mem.eql(u8, assetType, "asset")) {
        var databaseMetadata = merkleTree.databaseMetadata orelse try emptyDatabaseMetadata(allocator);
        const filesImported = databaseMetadata.get("filesImported") orelse BsonValue.undefined;
        const filesImportedNumber = if (filesImported == .undefined) std.math.nan(f64) else try bdb.js_value.toNumber(allocator, filesImported);
        try databaseMetadata.put(allocator, "filesImported", .{
            .number = filesImportedNumber + 1,
        });
        merkleTree.databaseMetadata = databaseMetadata;
    }

    var saveOperation: retry_operations.SaveMerkleTreeOperation() = .{
        .merkleTree = &merkleTree,
        .storage = assetStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);
    try tree.stampDatabaseModified(allocator, io, log, assetStorage, rawStorage);
}

//
// Writes an asset stream to the destination storage and then verifies the written file is
// byte-for-byte identical to the source file before resolving. Hashes both source and dest
// and throws if they do not match, ensuring the source is never deleted until the copy is confirmed intact.
// (Zig: retry is given its parameters in full, as Zig has no default parameter values.)
//
pub fn writeAssetStreamVerified(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    sourceStorage: IStorage,
    destStorage: IStorage,
    destRawStorage: IStorage,
    sessionId: []const u8,
    sourceAssetId: []const u8,
    destAssetId: []const u8,
    assetType: []const u8,
    contentType: ?[]const u8,
    inputStream: *std.Io.Reader,
    contentLength: ?u64,
) !void {
    try writeAssetStream(allocator, io, log, destStorage, destRawStorage, sessionId, destAssetId, assetType, contentType, inputStream, contentLength);

    const sourceAssetPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetType, sourceAssetId });
    defer allocator.free(sourceAssetPath);
    const destAssetPath = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ assetType, destAssetId });
    defer allocator.free(destAssetPath);

    var sourceInfoOperation: retry_operations.InfoOperation() = .{
        .storage = sourceStorage,
        .fileName = sourceAssetPath,
    };
    const sourceInfo = try retry(allocator, io, log, &sourceInfoOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Verification failed: source file \"{s}\" is no longer accessible after write.", .{sourceAssetPath});
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer sourceInfo.deinit(allocator);

    var destInfoOperation: retry_operations.InfoOperation() = .{
        .storage = destStorage,
        .fileName = destAssetPath,
    };
    const destInfo = try retry(allocator, io, log, &destInfoOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Verification failed: destination file \"{s}\" not found after write.", .{destAssetPath});
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer destInfo.deinit(allocator);

    var sourceHashOperation: ComputeAssetHashOperation() = .{
        .storage = sourceStorage,
        .fileName = sourceAssetPath,
        .fileInfo = sourceInfo,
    };
    const sourceHash = try retry(allocator, io, log, &sourceHashOperation, 3, 1_000, 2, 30_000, null);
    defer allocator.free(sourceHash.hash);

    var destHashOperation: ComputeAssetHashOperation() = .{
        .storage = destStorage,
        .fileName = destAssetPath,
        .fileInfo = destInfo,
    };
    const destHash = try retry(allocator, io, log, &destHashOperation, 3, 1_000, 2, 30_000, null);
    defer allocator.free(destHash.hash);

    if (!std.mem.eql(u8, sourceHash.hash, destHash.hash)) {
        return errors.throwError("Verification failed: hash mismatch for \"{s}\" of asset \"{s}\" -- destination copy is corrupt.", .{ assetType, sourceAssetId });
    }
}

//
// Removes an asset: its files from the files tree and storage, and its record from the metadata collection.
// When recordDeleted is true the asset ID is added to the database metadata's deletedAssetIds.
//
pub fn removeAsset(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    sessionId: []const u8,
    bsonDatabase: *BsonDatabase,
    metadataCollection: *IBsonCollection,
    assetId: []const u8,
    recordDeleted: bool,
) !void {
    if (!try api.write_lock.acquireWriteLock(allocator, io, log, rawStorage, sessionId, 3)) {
        return errors.throwError("Failed to acquire write lock.", .{});
    }
    const result = removeAssetUnderLock(allocator, io, log, assetStorage, rawStorage, bsonDatabase, metadataCollection, assetId, recordDeleted);
    try api.write_lock.releaseWriteLock(allocator, io, log, rawStorage);
    return result;
}

//
// The body of removeAsset's try block, run holding the write lock.
// Zig needs it as a function to release the lock
// in the finally block whether it failed or not.
//
fn removeAssetUnderLock(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    assetStorage: IStorage,
    rawStorage: IStorage,
    bsonDatabase: *BsonDatabase,
    metadataCollection: *IBsonCollection,
    assetId: []const u8,
    recordDeleted: bool,
) !void {
    var loadOperation: retry_operations.LoadMerkleTreeOperation() = .{
        .storage = assetStorage,
    };
    var merkleTree: IMerkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load media file database.", .{});
    };
    defer merkleTree.deinit(allocator);

    //
    // Delete the files from the merkle tree.
    // We do this first because if there's a failure after this point
    // the files and database records become orphans and can easily be fixed.
    //
    const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
    defer allocator.free(assetPath);
    const displayPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "display", assetId });
    defer allocator.free(displayPath);
    const thumbPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "thumb", assetId });
    defer allocator.free(thumbPath);
    try merkle_tree.deleteItem(allocator, &merkleTree, assetPath);
    try merkle_tree.deleteItem(allocator, &merkleTree, displayPath);
    try merkle_tree.deleteItem(allocator, &merkleTree, thumbPath);

    const removed = try metadataCollection.deleteOne(io, log, assetId);
    if (removed) {
        var databaseMetadata = merkleTree.databaseMetadata orelse try emptyDatabaseMetadata(allocator);
        const filesImported = databaseMetadata.get("filesImported") orelse BsonValue.undefined;
        const filesImportedNumber = try bdb.js_value.toNumber(allocator, filesImported);
        if (filesImported != .undefined and filesImportedNumber > 0) {
            try databaseMetadata.put(allocator, "filesImported", .{
                .number = filesImportedNumber - 1,
            });
        }

        // Record deleted asset ID if requested
        if (recordDeleted) {
            var deletedAssetIds: std.ArrayList(BsonValue) = .empty;
            errdefer {
                for (deletedAssetIds.items) |*element| {
                    element.deinit(allocator);
                }
                deletedAssetIds.deinit(allocator);
            }
            if (databaseMetadata.get("deletedAssetIds")) |existing| {
                if (existing == .array) {
                    // The document frees what it holds, so every element is a copy it owns.
                    for (existing.array) |element| {
                        try deletedAssetIds.append(allocator, try bdb.js_value.cloneValue(allocator, element));
                    }
                }
            }
            var alreadyRecorded = false;
            for (deletedAssetIds.items) |deletedAssetId| {
                if (deletedAssetId == .string and std.mem.eql(u8, deletedAssetId.string, assetId)) {
                    alreadyRecorded = true;
                }
            }
            if (!alreadyRecorded) {
                try deletedAssetIds.append(allocator, .{
                    .string = try allocator.dupe(u8, assetId),
                });
            }
            // The array being replaced is freed here, and the list hands its buffer to the document, which frees it
            // with every element when the tree is deinited.
            if (databaseMetadata.getPtr("deletedAssetIds")) |oldValue| {
                oldValue.deinit(allocator);
            }
            try databaseMetadata.put(allocator, "deletedAssetIds", .{
                .array = try deletedAssetIds.toOwnedSlice(allocator),
            });
            deletedAssetIds.deinit(allocator);
        }
        merkleTree.databaseMetadata = databaseMetadata;
    }

    // Commit accumulated changes to bsondb.
    try bsonDatabase.commit(io, log);

    // Merkle tree has to be saved after all modifications to it are made.
    var saveOperation: retry_operations.SaveMerkleTreeOperation() = .{
        .merkleTree = &merkleTree,
        .storage = assetStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);

    //
    // Delete the files from storage.
    //
    try assetStorage.deleteFile(allocator, io, assetPath);
    try assetStorage.deleteFile(allocator, io, displayPath);
    try assetStorage.deleteFile(allocator, io, thumbPath);

    //
    // Record the modification in the state file.
    //
    try tree.stampDatabaseModified(allocator, io, log, assetStorage, rawStorage);
}

//
// Returns true if the database at the given path is a partial replica (lazy database).
// Checks the isPartial flag stored in the merkle tree's database metadata.
// (Zig: s3Config and storageOptions are passed as null when absent.)
//
pub fn isDatabasePartial(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, databasePath: []const u8, s3Config: ?storage_zig.cloud_storage.IS3Credentials, storageOptions: ?encryption.encryption_types.IStorageOptions) !bool {
    var created = try storage_zig.storage_factory.createStorage(allocator, io, baseDir, databasePath, s3Config, storageOptions);
    defer created.deinit(allocator);
    var merkleTree = try tree.loadMerkleTree(allocator, io, log, created.storage);
    defer if (merkleTree) |*loadedTree| {
        loadedTree.deinit(allocator);
    };
    return merkleTree != null and isPartialDatabase(merkleTree.?.databaseMetadata);
}

//
// Storage returned with the create result that owns the objects underneath it, for a caller that keeps the
// storage beyond the call and frees it later.
//
pub const ILazyDatabaseStorage = struct {
    // The storage to read and write with.
    storage: IStorage,

    // The create result underneath the storage, or null when a lazy origin wrapper owns it.
    created: ?storage_zig.storage_factory.ICreateStorageResult,

    // The lazy origin wrapper, when the storage is one. deinit frees it and the create results it owns.
    lazyOrigin: ?*LazyOriginStorage = null,

    //
    // Frees the storage objects and the create result.
    //
    pub fn deinit(self: *ILazyDatabaseStorage, allocator: std.mem.Allocator) void {
        if (self.created) |*created| {
            created.deinit(allocator);
        }
        if (self.lazyOrigin) |lazyOrigin| {
            lazyOrigin.deinit(allocator);
            allocator.destroy(lazyOrigin);
        }
    }
};

//
// Creates storage for the given database path. If the database is a partial replica with a
// known origin, wraps the local storage in a LazyOriginStorage so that missing files are
// fetched from the origin and cached locally on first access.
// (Zig: resolveStorageCredentials is given null for its optional encryptionKey and s3Key, and the LazyOriginStorage is allocated
// with the allocator and keeps it.)
//
pub fn createLazyDatabaseStorage(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, databasePath: []const u8, s3Config: ?storage_zig.cloud_storage.IS3Credentials, storageOptions: ?encryption.encryption_types.IStorageOptions, host: ?utils.native_caller.INativeCaller) !IStorage {
    return (try createLazyDatabaseStorageOwned(allocator, io, log, baseDir, databasePath, s3Config, storageOptions, host)).storage;
}

//
// Like createLazyDatabaseStorage, but returns the storage with what owns it so a caller that keeps the storage can free it.
//
pub fn createLazyDatabaseStorageOwned(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, databasePath: []const u8, s3Config: ?storage_zig.cloud_storage.IS3Credentials, storageOptions: ?encryption.encryption_types.IStorageOptions, host: ?utils.native_caller.INativeCaller) !ILazyDatabaseStorage {
    const created = try storage_zig.storage_factory.createStorage(allocator, io, baseDir, databasePath, s3Config, storageOptions);

    const config = try api.database_config.loadDatabaseConfig(allocator, io, log, created.rawStorage);
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    const origin = configOrigin(config) orelse {
        return .{ .storage = created.storage, .created = created };
    };

    var merkleTree = try tree.loadMerkleTree(allocator, io, log, created.storage);
    defer if (merkleTree) |*loadedTree| {
        loadedTree.deinit(allocator);
    };
    if (merkleTree == null or !isPartialDatabase(merkleTree.?.databaseMetadata)) {
        return .{ .storage = created.storage, .created = created };
    }

    const credentials = try resolve_storage_credentials.resolveStorageCredentials(allocator, io, log, origin, null, null, host);
    // Frees the geocoding key copied for this path, once the storage built from the credentials is done with them.
    defer credentials.deinit(allocator);
    const loadedKeys = try encryption.key_utils.loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    const originCreated = try storage_zig.storage_factory.createStorage(allocator, io, baseDir, origin, credentials.s3Config, loadedKeys.options);
    const lazyStorage = try allocator.create(LazyOriginStorage);
    lazyStorage.* = .{
        .local = created.storage,
        .origin = originCreated.storage,
        .created = created,
        .originCreated = originCreated,
        .s3Config = credentials.s3Config,
        .s3ConfigIsOwned = credentials.s3ConfigIsOwned,
        .storageOptions = loadedKeys.options,
        .encryptionKeyPems = credentials.encryptionKeyPems,
    };
    return .{ .storage = lazyStorage.storage(), .created = null, .lazyOrigin = lazyStorage };
}

//
// Wraps an already-open local storage so that files a partial database does not hold are fetched
// from its origin. A full database, or one with no origin, is handed back unchanged.
//
// This exists alongside createLazyDatabaseStorage because a caller that has already opened the
// database (and resolved its encryption keys and S3 credentials) should not open it a second time
// just to add the wrapper.
//
// Reach for this only on a read path that wants the whole database, such as exporting an original
// that has been dropped locally. It must not be used for sync, replicate, repair or verify: those
// compare the local database against its origin, and a local read that falls back to the origin
// makes the two look identical when they are not.
//
//
// The storage openLazyOriginStorage gives back, with what owns it so a caller that keeps the storage can free it.
//
pub const IOpenLazyOriginStorageResult = struct {
    // The storage to read and write with.
    storage: IStorage,

    // The wrapper the result allocated, or null when the local storage was handed back unchanged.
    lazyStorage: ?*LazyOriginStorage,

    //
    // Frees the origin storage and the wrapper. The local storage stays with its owner.
    //
    pub fn deinit(self: *IOpenLazyOriginStorageResult, allocator: std.mem.Allocator) void {
        if (self.lazyStorage) |lazyStorage| {
            lazyStorage.deinit(allocator);
            allocator.destroy(lazyStorage);
            self.lazyStorage = null;
        }
    }
};

pub fn openLazyOriginStorage(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, localStorage: IStorage, localRawStorage: IStorage, host: ?utils.native_caller.INativeCaller) !IStorage {
    return (try openLazyOriginStorageOwned(allocator, io, log, baseDir, localStorage, localRawStorage, host)).storage;
}

//
// Like openLazyOriginStorage, but returns the storage with what owns it so a caller that keeps the storage can free it.
//
pub fn openLazyOriginStorageOwned(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, localStorage: IStorage, localRawStorage: IStorage, host: ?utils.native_caller.INativeCaller) !IOpenLazyOriginStorageResult {
    const config = try api.database_config.loadDatabaseConfig(allocator, io, log, localRawStorage);
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    const origin = configOrigin(config) orelse {
        return .{ .storage = localStorage, .lazyStorage = null };
    };

    var merkleTree = try tree.loadMerkleTree(allocator, io, log, localStorage);
    defer if (merkleTree) |*loadedTree| {
        loadedTree.deinit(allocator);
    };
    if (merkleTree == null or !isPartialDatabase(merkleTree.?.databaseMetadata)) {
        return .{ .storage = localStorage, .lazyStorage = null };
    }

    const credentials = try resolve_storage_credentials.resolveStorageCredentials(allocator, io, log, origin, null, null, host);
    // Frees the geocoding key copied for this path, once the storage built from the credentials is done with them.
    defer credentials.deinit(allocator);
    const loadedKeys = try encryption.key_utils.loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    var originCreated = try storage_zig.storage_factory.createStorage(allocator, io, baseDir, origin, credentials.s3Config, loadedKeys.options);
    errdefer originCreated.deinit(allocator);
    const lazyStorage = try allocator.create(LazyOriginStorage);
    lazyStorage.* = .{
        .local = localStorage,
        .origin = originCreated.storage,
        .originCreated = originCreated,
        .s3Config = credentials.s3Config,
        .s3ConfigIsOwned = credentials.s3ConfigIsOwned,
        .storageOptions = loadedKeys.options,
        .encryptionKeyPems = credentials.encryptionKeyPems,
    };
    return .{ .storage = lazyStorage.storage(), .lazyStorage = lazyStorage };
}

//
// Gets `config?.origin` when it is a non-empty string, the only truthy origin a path can be made from.
//
fn configOrigin(config: ?std.json.Parsed(std.json.Value)) ?[]const u8 {
    const parsed = config orelse return null;
    const value = parsed.value;
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const origin = object.get("origin") orelse return null;
    return switch (origin) {
        .string => |text| if (text.len > 0) text else null,
        else => null,
    };
}

//
// The operation checkDatabaseExists passes to retryOnce: it opens the storage of the database path and checks that the
// merkle tree exists.
//
const OpenAndCheckMerkleTreeOperation = struct {
    // The text that stands for this operation in the timeout error checkDatabaseExists reports.
    pub const source =
        \\async () => {
        \\        const { storage } = await openStorage(databasePath);
        \\        return await merkleTreeExists(storage);
        \\    }
    ;

    // The directory a relative databasePath is resolved against.
    baseDir: []const u8,

    // The path of the database to look for.
    databasePath: []const u8,

    // Reaches the mobile's keychain for the credentials, or null where there is no mobile shell.
    host: ?utils.native_caller.INativeCaller,

    //
    // Opens the storage for the path and asks whether it holds a merkle tree.
    //
    pub fn run(self: *OpenAndCheckMerkleTreeOperation, allocator: std.mem.Allocator, io: std.Io, log: ILog) !bool {
        const opened = try open_storage.openStorage(allocator, io, log, self.baseDir, self.databasePath, null, null, self.host);
        defer opened.deinit(allocator);
        return tree.merkleTreeExists(allocator, io, opened.storage);
    }
};

//
// Returns true when a database exists at the given path. Works for any storage path (local
// filesystem, S3, network).
//
// This answers existence, not connectivity: it is reached through the check-database-exists task and
// its answer decides whether the app opens a database or tells the user there is none there. Whether
// an automatic sync may run is a separate question, decided by computeSyncAllowed from the platform's
// reported network status.
//
pub fn checkDatabaseExists(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, databasePath: []const u8, host: ?utils.native_caller.INativeCaller) !bool {
    // Open storage the same way the load path does: openStorage resolves S3/encryption credentials
    // from the database's own config, so the existence check and the actual load agree on what is
    // reachable rather than probing with no credentials.
    //
    // Storage errors are deliberately NOT caught. A bucket that cannot be reached, a credential that
    // does not work and a DNS failure are all different from "there is no database here", and this
    // used to report every one of them as the latter: the app told the user their database was not
    // found when it simply could not get to it. Reaching the storage and finding no merkle tree is
    // the only thing that returns false.
    //
    // Bounded, because nothing else bounds it. One attempt, because this is a question a user is
    // waiting on the answer to rather than work worth retrying: the app tells them the database
    // cannot be reached, and pressing it again is the retry. Without the bound the wait fell through
    // to the S3 client's ten minute request ceiling, which is set for a mobile pushing a large video
    // and leaves someone opening a database looking at a screen that never resolves. It only bites
    // where a connection is accepted and then answers nothing, which is what a mobile reaching a
    // stopped server through an `adb reverse` forward gets, and is why this was invisible on an
    // emulator, where the same server refuses the connection at once.
    //
    // TypeScript races the check against a timer. A task runs only on its own thread, so here the S3 requests the check makes are
    // given the limit instead, and one that reaches it is cancelled.
    var operation: OpenAndCheckMerkleTreeOperation = .{
        .baseDir = baseDir,
        .databasePath = databasePath,
        .host = host,
    };
    storage_zig.s3_client.setRequestTimeout(DATABASE_REACHABLE_TIMEOUT);
    defer storage_zig.s3_client.setRequestTimeout(null);
    return retryOnce(allocator, io, log, &operation, DATABASE_REACHABLE_TIMEOUT) catch |err| {
        if (storage_zig.s3_client.takeRequestTimedOut()) {
            return errors.throwError("Operation timed out after {d}ms: {s}", .{ DATABASE_REACHABLE_TIMEOUT, OpenAndCheckMerkleTreeOperation.source });
        }
        return err;
    };
}

//
// README content for database directories
//
pub const DATABASE_README_CONTENT =
    \\# Photosphere Database Directory
    \\
    \\⚠️  **WARNING: Do not modify any files in this directory manually!**
    \\
    \\This directory contains a Photosphere media file database. The files and folders here are managed automatically by the Photosphere CLI tool (`psi`).
    \\
    \\## Important rules
    \\
    \\- **Never edit, delete, or move files in this directory manually**
    \\- **Always use the `psi` command-line tool to make changes to your database**
    \\- **Manual modifications can corrupt your database and cause data loss**
    \\
    \\## Common operations
    \\
    \\To work with your media database, use these commands:
    \\
    \\- Add photos/videos: `psi add <source-directory>`
    \\- View database summary: `psi summary`
    \\- Check database integrity: `psi verify`
    \\- Backup/replicate: `psi replicate --dest <destination>`
    \\- Compare databases: `psi compare --dest <other-database>`
    \\
    \\For more help: `psi --help`
    \\
    \\---
    \\*This file was automatically generated by Photosphere CLI*
    \\
;
