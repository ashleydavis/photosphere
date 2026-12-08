//
// Upload-asset worker handler - uploads a single asset's files to storage and
// returns all data needed by the orchestrator to write the asset to the database.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const TaskServices = ziggy.task_runner.TaskServices;
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const media_tools = @import("media-tools-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const task_queue_zig = @import("ziggy").task_queue;
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const file_scanner = @import("file-scanner.zig");
const media_file_database = @import("media-file-database.zig");
const video = @import("video.zig");
const image = @import("image.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const ILocation = utils.reverse_geocode.ILocation;
const IReverseGeocodeResult = utils.reverse_geocode.IReverseGeocodeResult;
const reverseGeocode = utils.reverse_geocode.reverseGeocode;
const swallowError = utils.swallow_error.swallowError;
const path = node_utils.path;
const ensureDir = node_utils.fs.ensureDir;
const remove = node_utils.fs.remove;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const mathRandom = node_utils.fs.mathRandom;
const getEnv = node_utils.process_env.getEnv;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const LARGE_FILE_TIMEOUT = api.constants.LARGE_FILE_TIMEOUT;
const IStorage = storage_zig.storage.IStorage;
const IFileInfo = storage_zig.storage.IFileInfo;
const bson = serialization_zig.bson;
const BsonDocument = bson.BsonDocument;
const BsonValue = bson.BsonValue;
const jsonParse = serialization_zig.json_parse.jsonParse;
const js_date = serialization_zig.js_date;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const computeFileHash = @import("hash.zig").computeFileHash;
const getNativeFileHasher = @import("hash.zig").getNativeFileHasher;
const IFileStat = file_scanner.IFileStat;
const IAssetDetails = media_file_database.IAssetDetails;
const extractDominantColorFromThumbnail = media_file_database.extractDominantColorFromThumbnail;
const getVideoDetails = video.getVideoDetails;
const getImageDetails = image.getImageDetails;
const InfoOperation = retry_operations.InfoOperation;
const DeleteFileOperation = retry_operations.DeleteFileOperation;

//
// Payload for the upload-asset task.
// (The `= null` defaults let std.json parse task data that leaves the optional keys out.)
//
pub const IUploadAssetData = struct {
    // Actual path to the file (e.g. temp file when importing from zip).
    filePath: []const u8,

    // File size and modification time.
    fileStat: IFileStat,

    // MIME type of the file.
    contentType: []const u8,

    // Identifies the target database and optional encryption key name.
    storageDescriptor: IDatabaseDescriptor,

    // Path used in UI (e.g. path inside a zip).
    logicalPath: []const u8,

    // ID to use for this asset.
    assetId: []const u8,

    // Labels to attach to the asset (e.g. folder hierarchy).
    labels: []const []const u8,

    // Google Maps API key for reverse geocoding (optional).
    googleApiKey: ?[]const u8 = null,

    // Unique identifier for the session.
    sessionId: []const u8,

    // When true, files are scanned and hashed but not written to the database.
    dryRun: ?bool = null,

    // Pre-computed SHA-256 hash of the file content, supplied by the orchestrator.
    // Hex encoded, because task data is JSON.
    expectedHash: []const u8,
};

//
// All data the orchestrator needs to write a single asset to the database.
// Dates are milliseconds since the epoch, and the asset record is carried as the base64 of its BSON
// serialization, because task outputs are JSON and JSON cannot tell the record's number and date types apart.
//
pub const IAssetDatabaseData = struct {
    // ID used for asset/thumb/display storage paths.
    assetId: []const u8,

    // Storage path of the original asset file.
    assetPath: []const u8,

    // Hex-encoded SHA-256 hash of the uploaded asset.
    assetHash: []const u8,

    // Byte length of the uploaded asset.
    assetLength: u64,

    // Last-modified date of the uploaded asset.
    assetLastModified: i64,

    // Storage path of the thumbnail (optional).
    thumbPath: ?[]const u8 = null,

    // Hex-encoded SHA-256 hash of the thumbnail (optional).
    thumbHash: ?[]const u8 = null,

    // Byte length of the thumbnail (optional).
    thumbLength: ?u64 = null,

    // Last-modified date of the thumbnail (optional).
    thumbLastModified: ?i64 = null,

    // Storage path of the display version (optional).
    displayPath: ?[]const u8 = null,

    // Hex-encoded SHA-256 hash of the display version (optional).
    displayHash: ?[]const u8 = null,

    // Byte length of the display version (optional).
    displayLength: ?u64 = null,

    // Last-modified date of the display version (optional).
    displayLastModified: ?i64 = null,

    // Full metadata record ready for metadataCollection.insertOne().
    assetRecord: []const u8,
};

//
// Result returned by the upload-asset task.
//
pub const IUploadAssetResult = struct {
    // All data needed by the orchestrator to write this asset to the database.
    assetData: IAssetDatabaseData,

    // Total byte size of all uploaded files (asset + thumb + display).
    totalSize: u64,

    // How long this task took in total, in milliseconds: the metadata, the thumbnail and display
    // versions, and the uploads. The import sums it alongside the hashing tasks so the two can be
    // compared, which is the whole question when hashing is made faster.
    taskMs: f64,

    // How long reading the item's own metadata took. For a video this includes extracting the frame
    // the thumbnail is made from, which is the expensive part of taking a video in.
    metadataMs: f64,

    // How long each of the three derivative images took to produce.
    microMs: f64,
    thumbnailMs: f64,
    displayMs: f64,

    // How long writing the original and its derivatives into storage took.
    uploadMs: f64,

    // How long reverse geocoding took, zero when the item carried no coordinates or no key is set.
    geocodeMs: f64,

    // How long working out the dominant colour took.
    dominantColorMs: f64,

    // Time this task spent on things none of the counters above name. Reported rather than left to
    // be inferred: the counters accounted for a fifth of the child task time, and a gap that large
    // is the most important number in the measurement.
    otherMs: f64,

    // Opening storage, which every one of these tasks does before it can write anything.
    openStorageMs: f64,

    // Asking the media tool for the image dimensions, which spawns it once per file.
    probeMs: f64,

    // Whether this item was a video rather than a photo.
    isVideo: bool,
};

//
// Encodes an asset record the way IAssetDatabaseData carries it: the base64 of its BSON serialization.
//
pub fn encodeAssetRecord(allocator: std.mem.Allocator, assetRecord: BsonDocument) ![]const u8 {
    const serialized = try bson.serialize(allocator, assetRecord);
    defer allocator.free(serialized);
    const encoder = std.base64.standard.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(serialized.len));
    return encoder.encode(encoded, serialized);
}

//
// Decodes an asset record carried by IAssetDatabaseData.
//
pub fn decodeAssetRecord(allocator: std.mem.Allocator, encoded: []const u8) !BsonDocument {
    const decoder = std.base64.standard.Decoder;
    const serialized = try allocator.alloc(u8, try decoder.calcSizeForSlice(encoded));
    defer allocator.free(serialized);
    try decoder.decode(serialized, encoded);
    return bson.deserialize(allocator, serialized);
}

//
// The current time in milliseconds.
//
fn dateNow(io: std.Io) f64 {
    return @floatFromInt(std.Io.Clock.real.now(io).toMilliseconds());
}

//
// An ISO timestamp for a date held as milliseconds.
//
fn toISOString(allocator: std.mem.Allocator, time: i64) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try js_date.writeIsoString(&output.writer, time);
    return try output.toOwnedSlice();
}

//
// Writes a local file to a storage as a stream.
//
fn WriteFileStreamOperation(comptime sourceText: []const u8) type {
    return struct {
        // The text retryOnce puts in its timeout message.
        pub const source = sourceText;

        // The storage to write to.
        storage: IStorage,

        // The path written in storage.
        filePath: []const u8,

        // The content type of the file.
        contentType: ?[]const u8,

        // The local file streamed into storage.
        localPath: []const u8,

        // The length of the local file, when the caller gives it.
        contentLength: ?u64,

        //
        // Streams the local file into storage.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !void {
            const file = std.Io.Dir.cwd().openFile(io, self.localPath, .{}) catch |err| {
                if (err == error.FileNotFound) {
                    return errors.throwError("ENOENT: no such file or directory, open '{s}'", .{self.localPath});
                }
                return err;
            };
            defer file.close(io);
            var readBuffer: [64 * 1024]u8 = undefined;
            var fileReader = file.reader(io, &readBuffer);
            try self.storage.writeStream(allocator, io, self.filePath, self.contentType, &fileReader.interface, self.contentLength);
        }
    };
}

//
// Hashes a local file with the native hasher.
//
fn ComputeFileHashOperation(comptime sourceText: []const u8) type {
    return struct {
        // The text retryOnce puts in its timeout message.
        pub const source = sourceText;

        // The file to hash.
        localPath: []const u8,

        //
        // Hashes the file.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) ![]const u8 {
            return computeFileHash(allocator, io, self.localPath, getNativeFileHasher());
        }
    };
}

//
// Reverse geocodes the coordinates of an asset.
//
const ReverseGeocodeOperation = struct {
    // The text retryOnce puts in its timeout message.
    pub const source = "() => reverseGeocode(assetDetails.coordinates, googleApiKey)";

    // Where the asset was taken.
    coordinates: ILocation,

    // The Google API key.
    googleApiKey: []const u8,

    //
    // Looks the location up.
    //
    pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !?IReverseGeocodeResult {
        return reverseGeocode(allocator, io, self.coordinates, self.googleApiKey);
    }
};

//
// Reads the micro thumbnail of an asset.
//
const ReadMicroOperation = struct {
    // The text retryOnce puts in its timeout message.
    pub const source = "() => fs.readFile(assetDetails.microPath)";

    // The file to read.
    localPath: []const u8,

    //
    // Reads the file.
    //
    pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, self.localPath, allocator, .unlimited);
    }
};

//
// Removes the temporary directory of an asset.
//
const RemoveDirOperation = struct {
    // The directory to remove.
    dirPath: []const u8,

    //
    // Removes the directory.
    //
    pub fn run(self: *@This(), io: std.Io, _: ILog) !void {
        try remove(io, self.dirPath);
    }
};

//
// The labels of an asset: the task's own followed by every part of the directory the file is in.
// Every label and the list are allocated for the caller, which frees each label and then the list.
//
fn buildLabels(allocator: std.mem.Allocator, labels: []const []const u8, fileDir: []const u8) ![]const []const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |label| {
            allocator.free(label);
        }
        result.deinit(allocator);
    }
    for (labels) |label| {
        try result.append(allocator, try allocator.dupe(u8, label));
    }
    const normalized = try allocator.dupe(u8, fileDir);
    defer allocator.free(normalized);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    var parts = std.mem.splitScalar(u8, normalized, '/');
    while (parts.next()) |label| {
        if (label.len > 0) {
            try result.append(allocator, try allocator.dupe(u8, label));
        }
    }
    return try result.toOwnedSlice(allocator);
}

//
// Converts a string list to a BSON array.
//
fn stringArray(allocator: std.mem.Allocator, strings: []const []const u8) ![]BsonValue {
    const values = try allocator.alloc(BsonValue, strings.len);
    for (strings, 0..) |text, index| {
        values[index] = .{ .string = text };
    }
    return values;
}

//
// Handler for uploading a single asset. Extracts metadata, uploads files to storage,
// and returns all data needed by the orchestrator for the database write.
// Does NOT write to the database or acquire the write lock.
// The task data and output are JSON values holding IUploadAssetData and IUploadAssetResult; undefined is
// JSON null.
//
pub fn uploadAssetHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    if (services.isCancelled(io, allocator)) {
        return try allocator.dupe(u8, "null");
    }

    const parsed = try std.json.parseFromValue(IUploadAssetData, allocator, taskData, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const data = parsed.value;

    var pendingMessage: std.json.ObjectMap = .empty;
    defer pendingMessage.deinit(allocator);
    try pendingMessage.put(allocator, "type", .{ .string = "import-pending" });
    try pendingMessage.put(allocator, "assetId", .{ .string = data.assetId });
    try pendingMessage.put(allocator, "logicalPath", .{ .string = data.logicalPath });
    try services.sendEvent(io, allocator, std.json.Value{ .object = pendingMessage });

    // When this task started, so the import can report what the work other than hashing cost.
    const taskStartedAt = dateNow(io);

    // Where this task's time goes, gathered as it goes so the import can rank its stages.
    var uploadMs: f64 = 0;
    var geocodeMs: f64 = 0;
    var dominantColorMs: f64 = 0;

    const filePath = data.filePath;
    // fileStat is read by uploadAndDescribe, which is handed the data.
    const contentType = data.contentType;
    const storageDescriptor = data.storageDescriptor;
    const googleApiKey = data.googleApiKey;
    const dryRun = data.dryRun orelse false;

    // ImageMagick and FFmpeg are built into the program and run in its process through the runner made on the task's thread.
    var tools = media_tools.ThreadTools.init();
    const toolRunner = tools.runner();
    const uuidGenerator = services.task.worker.uuid_generator;

    const assetId = data.assetId;
    const importMessage = try std.fmt.allocPrint(allocator, "Importing file {s} to asset database with asset id {s}", .{ data.logicalPath, assetId });
    defer allocator.free(importMessage);
    log.verbose(importMessage);

    const expectedHashBuffer = try allocator.alloc(u8, data.expectedHash.len / 2);
    defer allocator.free(expectedHashBuffer);
    _ = try std.fmt.hexToBytes(expectedHashBuffer, data.expectedHash);

    const openStorageStartedAt = dateNow(io);
    const baseDir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(baseDir);
    var opened = try openStorage(allocator, io, log, baseDir, storageDescriptor.databasePath, storageDescriptor.encryptionKey, null, native_caller);
    // Each upload task opens its own storage; the result owns the storage objects, the encryption keys and the S3
    // client, and deinit releases all of them.
    defer opened.deinit(allocator);
    const storage = opened.storage;
    const openStorageMs = dateNow(io) - openStorageStartedAt;

    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    const assetTempDirUuid = try uuidGenerator.generate(allocator, io);
    defer allocator.free(assetTempDirUuid);
    const assetTempDir = try path.join(allocator, &.{ processTmpDir, "photosphere", "assets", assetTempDirUuid });
    defer allocator.free(assetTempDir);
    try ensureDir(io, assetTempDir);

    const fileDisplayPath = data.logicalPath;

    defer {
        var removeOperation: RemoveDirOperation = .{
            .dirPath = assetTempDir,
        };
        _ = swallowError(io, log, &removeOperation);
    }

    var assetDetails: ?IAssetDetails = null;

    // filePath is always a valid file (already extracted if from zip)
    //TODO: We should be able to get this information from the validation phase instead of getting it again here.
    if (std.mem.startsWith(u8, contentType, "video")) {
        assetDetails = try getVideoDetails(allocator, io, log, toolRunner, filePath, assetTempDir, contentType, uuidGenerator, data.logicalPath);
    }
    else if (std.mem.startsWith(u8, contentType, "image")) {
        assetDetails = try getImageDetails(allocator, io, log, toolRunner, filePath, assetTempDir, contentType, uuidGenerator, data.logicalPath);
    }
    // The derivative paths, the photo date and the EXIF document are allocated by getVideoDetails and
    // getImageDetails; the caller frees them.
    defer if (assetDetails) |details| {
        allocator.free(details.microPath);
        allocator.free(details.thumbnailPath);
        if (details.displayPath) |detailsDisplayPath| {
            allocator.free(detailsDisplayPath);
        }
        if (details.photoDate) |photoDateText| {
            allocator.free(photoDateText);
        }
        if (details.metadata) |metadataValue| {
            var ownedMetadata = metadataValue;
            ownedMetadata.deinit(allocator);
        }
    };

    const assetPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "asset", assetId });
    defer allocator.free(assetPath);
    const thumbPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "thumb", assetId });
    defer allocator.free(thumbPath);
    const displayPath = try storage_zig.storage_factory.pathJoin(allocator, &.{ "display", assetId });
    defer allocator.free(displayPath);

    if (getEnv("SIMULATE_FAILURE")) |simulateFailure| {
        if (std.mem.eql(u8, simulateFailure, "add-file") and mathRandom(io) < 0.1) {
            return errors.throwError("Simulated failure during add-file operation for {s}", .{fileDisplayPath});
        }
    }

    const uploaded = uploadAndDescribe(allocator, io, log, data, services, toolRunner, assetDetails, storage, expectedHashBuffer, assetPath, thumbPath, displayPath, dryRun, googleApiKey, &uploadMs, &geocodeMs, &dominantColorMs) catch |err| {
        const exceptionMessage = try std.fmt.allocPrint(allocator, "Error importing file {s} ({s})", .{ filePath, assetId });
        defer allocator.free(exceptionMessage);
        log.exception(exceptionMessage, err);
        var failedMessage: std.json.ObjectMap = .empty;
        defer failedMessage.deinit(allocator);
        try failedMessage.put(allocator, "type", .{ .string = "import-failed" });
        try failedMessage.put(allocator, "assetId", .{ .string = data.assetId });
        try failedMessage.put(allocator, "logicalPath", .{ .string = data.logicalPath });
        try services.sendEvent(io, allocator, std.json.Value{ .object = failedMessage });

        // Clean up uploaded files on error, then let exception propagate to task queue
        var deleteAssetOperation: DeleteFileOperation("() => storage.deleteFile(assetPath)") = .{
            .storage = storage,
            .filePath = assetPath,
        };
        try retry(allocator, io, log, &deleteAssetOperation, 3, 1_000, 2, 30_000, null);
        var deleteThumbOperation: DeleteFileOperation("() => storage.deleteFile(thumbPath)") = .{
            .storage = storage,
            .filePath = thumbPath,
        };
        try retry(allocator, io, log, &deleteThumbOperation, 3, 1_000, 2, 30_000, null);
        var deleteDisplayOperation: DeleteFileOperation("() => storage.deleteFile(displayPath)") = .{
            .storage = storage,
            .filePath = displayPath,
        };
        try retry(allocator, io, log, &deleteDisplayOperation, 3, 1_000, 2, 30_000, null);
        return err;
    };

    const assetData = uploaded orelse {
        return try allocator.dupe(u8, "null");
    };
    defer allocator.free(assetData.assetRecord);
    defer allocator.free(assetData.assetHash);
    defer if (assetData.thumbHash) |hash| allocator.free(hash);
    defer if (assetData.displayHash) |hash| allocator.free(hash);

    const verboseMessage = if (dryRun)
        try std.fmt.allocPrint(allocator, "[DRY RUN] Would add file \"{s}\" to the database with ID \"{s}\".", .{ data.logicalPath, assetId })
    else
        try std.fmt.allocPrint(allocator, "Uploaded file \"{s}\" with ID \"{s}\".", .{ data.logicalPath, assetId });
    defer allocator.free(verboseMessage);
    log.verbose(verboseMessage);

    const timings = if (assetDetails) |details| details.detailTimings else media_file_database.IAssetDetailTimings{};
    const totalSize = assetData.assetLength + (assetData.thumbLength orelse 0) + (assetData.displayLength orelse 0);
    const result: IUploadAssetResult = .{
        .assetData = assetData,
        .totalSize = totalSize,
        .taskMs = dateNow(io) - taskStartedAt,
        .metadataMs = timings.metadataMs,
        .microMs = timings.microMs,
        .thumbnailMs = timings.thumbnailMs,
        .displayMs = timings.displayMs,
        .uploadMs = uploadMs,
        .geocodeMs = geocodeMs,
        .dominantColorMs = dominantColorMs,
        .openStorageMs = openStorageMs,
        .probeMs = timings.probeMs,
        .otherMs = @max(0, (dateNow(io) - taskStartedAt) - (timings.probeMs + timings.metadataMs + timings.microMs + timings.thumbnailMs + timings.displayMs + uploadMs + geocodeMs + dominantColorMs + openStorageMs)),
        .isVideo = std.mem.startsWith(u8, contentType, "video"),
    };
    return try std.json.Stringify.valueAlloc(allocator, result, .{ .emit_null_optional_fields = false });
}

//
// The body of uploadAssetHandler's inner try block: uploads the asset and its derivatives and builds the
// record, or returns null when the task is cancelled part way.
// It is a function so uploadAssetHandler can catch its errors.
//
pub fn uploadAndDescribe(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: utils.log.ILog,
    data: IUploadAssetData,
    services: TaskServices,
    toolRunner: node_utils.in_process_tools.InProcessRunner,
    assetDetails: ?IAssetDetails,
    storage: IStorage,
    expectedHashBuffer: []const u8,
    assetPath: []const u8,
    thumbPath: []const u8,
    displayPath: []const u8,
    dryRun: bool,
    googleApiKey: ?[]const u8,
    uploadMs: *f64,
    geocodeMs: *f64,
    dominantColorMs: *f64,
) !?IAssetDatabaseData {
    const filePath = data.filePath;
    const fileStat = data.fileStat;
    const contentType = data.contentType;
    const assetId = data.assetId;

    var hashedAssetLength: u64 = undefined;
    var hashedAssetLastModified: i64 = undefined;

    // Upload files (no database writes here - that's done in main thread)
    // filePath is always a valid file (already extracted if from zip)
    if (dryRun) {
        // Mock hashed asset.
        hashedAssetLength = fileStat.length;
        hashedAssetLastModified = fileStat.lastModified;
    }
    else {
        const assetUploadStartedAt = dateNow(io);
        var writeOperation: WriteFileStreamOperation("() => storage.writeStream(assetPath, contentType, createReadStream(filePath), fileStat.length)") = .{
            .storage = storage,
            .filePath = assetPath,
            .contentType = contentType,
            .localPath = filePath,
            .contentLength = fileStat.length,
        };
        try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
        uploadMs.* += dateNow(io) - assetUploadStartedAt;

        var infoOperation: InfoOperation("() => storage.info(assetPath)") = .{
            .storage = storage,
            .fileName = assetPath,
        };
        const assetInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
            return errors.throwError("Failed to get info for file {s} ({s})", .{ assetPath, assetId });
        };
        // The store allocated the content type for the caller, so this function frees it once the
        // length has been read.
        defer assetInfo.deinit(allocator);

        // The stored copy is not read back to learn its hash. The hash is the one the
        // import already has for this file, taken natively from the file on disk before
        // anything was written, and the thumbnail and display below are hashed the same way
        // from the files they were made into.
        //
        // Reading the copy back was the unaccounted half of every import into an encrypted
        // database. A stream out of an encrypted store has no file behind it, so the native
        // hasher could not be used and the bytes were decrypted and hashed in software
        // instead, so the read-back took as long as the write it was checking.
        //
        // What a store can say about the copy without reading it, it is asked. One that hands
        // out what it holds is checked by length, and one that cannot say how long its copy
        // reads (an encrypted store) is not checked here at all, which is the same trust the
        // sync places in a store that cannot verify a write. `psi verify` is the deep check.
        const storedLength = storage.readableLength(assetInfo);
        if (storedLength != null and storedLength.? != fileStat.length) {
            return errors.throwError("Wrote {d} bytes to {s} ({s}) and the store holds {d}.", .{ fileStat.length, assetPath, assetId, storedLength.? });
        }

        hashedAssetLength = assetInfo.length;
        hashedAssetLastModified = assetInfo.lastModified;
    }

    if (services.isCancelled(io, allocator)) {
        return null;
    }

    var thumbHash: ?[]const u8 = null;
    var thumbHashOwned = false;
    var thumbLength: ?u64 = null;
    var thumbLastModified: ?i64 = null;

    if (assetDetails) |details| {
        if (dryRun) {
            // Mock hashed thumbnail.
            thumbHash = expectedHashBuffer;
            thumbLength = fileStat.length;
            thumbLastModified = fileStat.lastModified;
        }
        else {
            const thumbUploadStartedAt = dateNow(io);
            var writeOperation: WriteFileStreamOperation("() => storage.writeStream(thumbPath, assetDetails.thumbnailContentType, createReadStream(assetDetails.thumbnailPath))") = .{
                .storage = storage,
                .filePath = thumbPath,
                .contentType = details.thumbnailContentType,
                .localPath = details.thumbnailPath,
                .contentLength = null,
            };
            try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
            uploadMs.* += dateNow(io) - thumbUploadStartedAt;

            var infoOperation: InfoOperation("() => storage.info(thumbPath)") = .{
                .storage = storage,
                .fileName = thumbPath,
            };
            const thumbInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
                return errors.throwError("Failed to get info for thumbnail {s} ({s})", .{ thumbPath, assetId });
            };
            // The store allocated the content type for the caller, so this function frees it once
            // the length has been read.
            defer thumbInfo.deinit(allocator);
            // Hashed from the file it was made into, natively where there is a native
            // hasher, rather than read back out of the store: see the asset above.
            var hashOperation: ComputeFileHashOperation("() => computeFileHash(assetDetails.thumbnailPath, getNativeFileHasher())") = .{
                .localPath = details.thumbnailPath,
            };
            thumbHash = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
            thumbHashOwned = true;
            thumbLength = thumbInfo.length;
            thumbLastModified = thumbInfo.lastModified;
        }
    }
    defer if (thumbHashOwned) allocator.free(thumbHash.?);

    if (services.isCancelled(io, allocator)) {
        return null;
    }

    var displayHash: ?[]const u8 = null;
    var displayHashOwned = false;
    var displayLength: ?u64 = null;
    var displayLastModified: ?i64 = null;

    if (assetDetails != null and assetDetails.?.displayPath != null) {
        const details = assetDetails.?;
        if (dryRun) {
            // Mock hashed display.
            displayHash = expectedHashBuffer;
            displayLength = fileStat.length;
            displayLastModified = fileStat.lastModified;
        }
        else {
            const displayUploadStartedAt = dateNow(io);
            var writeOperation: WriteFileStreamOperation("() => storage.writeStream(displayPath, assetDetails.displayContentType, createReadStream(assetDetails.displayPath))") = .{
                .storage = storage,
                .filePath = displayPath,
                .contentType = details.displayContentType,
                .localPath = details.displayPath.?,
                .contentLength = null,
            };
            try retry(allocator, io, log, &writeOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
            uploadMs.* += dateNow(io) - displayUploadStartedAt;

            var infoOperation: InfoOperation("() => storage.info(displayPath)") = .{
                .storage = storage,
                .fileName = displayPath,
            };
            const displayInfo = try retry(allocator, io, log, &infoOperation, 3, 1_000, 2, 30_000, null) orelse {
                return errors.throwError("Failed to get info for display {s} ({s})", .{ displayPath, assetId });
            };
            // The store allocated the content type for the caller, so this function frees it once
            // the length has been read.
            defer displayInfo.deinit(allocator);
            // Hashed from the file it was made into, for the same reason as the thumbnail.
            var hashOperation: ComputeFileHashOperation("() => computeFileHash(assetDetails.displayPath, getNativeFileHasher())") = .{
                .localPath = details.displayPath.?,
            };
            displayHash = try retry(allocator, io, log, &hashOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);
            displayHashOwned = true;
            displayLength = displayInfo.length;
            displayLastModified = displayInfo.lastModified;
        }
    }
    defer if (displayHashOwned) allocator.free(displayHash.?);

    // Prepare metadata for database insert (done in main thread)
    var properties: BsonDocument = .empty;
    defer properties.deinitFields(allocator);
    if (assetDetails != null and assetDetails.?.metadata != null) {
        try properties.put(allocator, "metadata", assetDetails.?.metadata.?);
    }
    // The byte size of the original file, so anything that reads only the asset record can report
    // it without asking storage. The record is what `psi list` and the apps read, and they have no
    // other way to know the size.
    try properties.put(allocator, "fileSize", .{
        .number = @floatFromInt(fileStat.length),
    });

    if (services.isCancelled(io, allocator)) {
        return null;
    }

    var coordinates: ?ILocation = null;
    var location: ?[]const u8 = null;
    var locationOwned = false;
    var geocodedFullResult: ?std.json.Value = null;
    var geocodedFullResultParsed: ?BsonValue = null;
    var reverseGeocodingDocument: ?BsonDocument = null;
    defer if (locationOwned) allocator.free(location.?);
    defer if (geocodedFullResult) |*value| node_utils.fs.deinitJsonValue(allocator, value);
    defer if (geocodedFullResultParsed) |*value| value.deinit(allocator);
    defer if (reverseGeocodingDocument) |*document| document.deinitFields(allocator);
    if (assetDetails != null and assetDetails.?.coordinates != null) {
        coordinates = assetDetails.?.coordinates;
        if (googleApiKey != null and googleApiKey.?.len > 0) {
            const geocodeStartedAt = dateNow(io);
            var geocodeOperation: ReverseGeocodeOperation = .{
                .coordinates = assetDetails.?.coordinates.?,
                .googleApiKey = googleApiKey.?,
            };
            const reverseGeocodingResult = try retry(allocator, io, log, &geocodeOperation, 3, 1500, 2, 30_000, null);
            geocodeMs.* += dateNow(io) - geocodeStartedAt;
            if (reverseGeocodingResult) |geocoded| {
                location = geocoded.location;
                locationOwned = true;
                geocodedFullResult = geocoded.fullResult;
                const fullResultJson = try std.json.Stringify.valueAlloc(allocator, geocoded.fullResult, .{});
                defer allocator.free(fullResultJson);
                geocodedFullResultParsed = try jsonParse(allocator, fullResultJson);
                reverseGeocodingDocument = try BsonDocument.fromFields(allocator, &.{
                    .{
                        .key = "type",
                        .value = .{ .string = geocoded.type },
                    },
                    .{
                        .key = "fullResult",
                        .value = geocodedFullResultParsed.?,
                    },
                });
                try properties.put(allocator, "reverseGeocoding", .{
                    .document = reverseGeocodingDocument.?,
                });
            }
        }
    }

    //
    // The asset's name, path and folder labels come from the logical path, not filePath: for a file
    // extracted from a zip, filePath is a temporary file named with a UUID, and the logical path is
    // the zip's path followed by the entry's own name. For any other file the two are the same.
    //
    const fileDir = path.dirname(data.logicalPath);
    const labels = try buildLabels(allocator, data.labels, fileDir);
    defer {
        for (labels) |label| {
            allocator.free(label);
        }
        allocator.free(labels);
    }

    if (services.isCancelled(io, allocator)) {
        return null;
    }

    const description = "";
    var micro: ?[]const u8 = null;
    var microEncoded: ?[]u8 = null;
    defer if (microEncoded) |buffer| allocator.free(buffer);
    if (assetDetails) |details| {
        var readOperation: ReadMicroOperation = .{
            .localPath = details.microPath,
        };
        const microBytes = try retry(allocator, io, log, &readOperation, 3, 1_000, 2, 30_000, null);
        defer allocator.free(microBytes);
        const encoder = std.base64.standard.Encoder;
        const encoded = try allocator.alloc(u8, encoder.calcSize(microBytes.len));
        microEncoded = encoded;
        micro = encoder.encode(encoded, microBytes);
    }

    const dominantColorStartedAt = dateNow(io);
    const color: ?[3]f64 = if (assetDetails) |details|
        try extractDominantColorFromThumbnail(allocator, io, log, toolRunner, details.thumbnailPath)
    else
        null;
    dominantColorMs.* = dateNow(io) - dominantColorStartedAt;

    const colorValues = try allocator.alloc(BsonValue, 3);
    defer allocator.free(colorValues);
    const resolvedColor = color orelse [3]f64{ 0, 0, 0 };
    for (resolvedColor, 0..) |component, index| {
        colorValues[index] = .{ .number = component };
    }

    const fileDate = try toISOString(allocator, fileStat.lastModified);
    defer allocator.free(fileDate);
    const photoDate: []const u8 = if (assetDetails != null and assetDetails.?.photoDate != null and assetDetails.?.photoDate.?.len > 0)
        assetDetails.?.photoDate.?
    else
        fileDate;

    var coordinatesDocument: ?BsonDocument = null;
    defer if (coordinatesDocument) |*document| document.deinitFields(allocator);
    var coordinatesValue: BsonValue = .undefined;
    if (coordinates) |coordinate| {
        coordinatesDocument = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "lat",
                .value = .{ .number = coordinate.lat },
            },
            .{
                .key = "lng",
                .value = .{ .number = coordinate.lng },
            },
        });
        coordinatesValue = .{ .document = coordinatesDocument.? };
    }

    const durationValue: BsonValue = if (assetDetails != null and assetDetails.?.duration != null) .{ .number = assetDetails.?.duration.? } else .undefined;

    const hashHex = try std.fmt.allocPrint(allocator, "{x}", .{expectedHashBuffer});
    defer allocator.free(hashHex);
    const uploadDate = try toISOString(allocator, services.task.worker.timestamp_provider.dateNow(io).epochMilliseconds);
    defer allocator.free(uploadDate);
    const labelValues = try stringArray(allocator, labels);
    defer allocator.free(labelValues);

    var assetRecord = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = assetId },
        },
        .{
            .key = "width",
            .value = .{ .number = if (assetDetails) |details| details.resolution.width else 0 },
        },
        .{
            .key = "height",
            .value = .{ .number = if (assetDetails) |details| details.resolution.height else 0 },
        },
        .{
            .key = "origFileName",
            .value = .{ .string = path.basename(data.logicalPath) },
        },
        .{
            .key = "origPath",
            .value = .{ .string = fileDir },
        },
        .{
            .key = "contentType",
            .value = .{ .string = contentType },
        },
        .{
            .key = "hash",
            .value = .{ .string = hashHex },
        },
        .{
            .key = "coordinates",
            .value = coordinatesValue,
        },
        .{
            .key = "location",
            .value = if (location) |text| .{ .string = text } else .undefined,
        },
        .{
            .key = "duration",
            .value = durationValue,
        },
        .{
            .key = "fileDate",
            .value = .{ .string = fileDate },
        },
        .{
            .key = "photoDate",
            .value = .{ .string = photoDate },
        },
        .{
            .key = "uploadDate",
            .value = .{ .string = uploadDate },
        },
        .{
            .key = "properties",
            .value = .{ .document = properties },
        },
        .{
            .key = "labels",
            .value = .{ .array = labelValues },
        },
        .{
            .key = "description",
            .value = .{ .string = description },
        },
        .{
            .key = "micro",
            .value = .{ .string = micro orelse "" },
        },
        .{
            .key = "color",
            .value = .{ .array = colorValues },
        },
    });
    defer assetRecord.deinitFields(allocator);

    return .{
        .assetId = assetId,
        .assetPath = assetPath,
        .assetHash = try std.fmt.allocPrint(allocator, "{x}", .{expectedHashBuffer}),
        .assetLength = hashedAssetLength,
        .assetLastModified = hashedAssetLastModified,
        .thumbPath = if (assetDetails != null) thumbPath else null,
        .thumbHash = if (thumbHash) |hash| try std.fmt.allocPrint(allocator, "{x}", .{hash}) else null,
        .thumbLength = thumbLength,
        .thumbLastModified = thumbLastModified,
        .displayPath = if (assetDetails != null and assetDetails.?.displayPath != null) displayPath else null,
        .displayHash = if (displayHash) |hash| try std.fmt.allocPrint(allocator, "{x}", .{hash}) else null,
        .displayLength = displayLength,
        .displayLastModified = displayLastModified,
        .assetRecord = try encodeAssetRecord(allocator, assetRecord),
    };
}
