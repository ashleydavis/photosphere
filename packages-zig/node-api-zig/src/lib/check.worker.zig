//
// Check worker handler - handles file checking tasks
//

const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const media_tools = @import("media-tools-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const hash = @import("hash.zig");
const hash_cache = @import("hash-cache.zig");
const file_scanner = @import("file-scanner.zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const IFileStat = file_scanner.IFileStat;
const HashCache = hash_cache.HashCache;
const Date = utils.timestamp_provider.Date;
const validateAndHash = hash.validateAndHash;
const getHashFromCache = hash.getHashFromCache;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const openStorage = open_storage.openStorage;

//
// Payload for the check-file task.
//
pub const ICheckFileData = struct {
    // Actual file path (always a valid file, possibly temp file from zip)
    filePath: []const u8,

    // File size and modification time.
    fileStat: IFileStat,

    // MIME type of the file.
    contentType: []const u8,

    // Identifies the database the file is checked against.
    storageDescriptor: IDatabaseDescriptor,

    // Directory for the hash cache.
    hashCacheDir: []const u8,

    // Logical path for display (always set - equals filePath for non-zip files)
    logicalPath: []const u8,
};

//
// The hash of the checked file.
//
pub const ICheckHashedFile = struct {
    // hex string
    hash: []const u8,

    // ISO string
    lastModified: []const u8,

    // Length of the file in bytes.
    length: u64,
};

//
// Result returned by the check-file task.
//
pub const ICheckFileResult = struct {
    // The hash of the file, or undefined when it could not be hashed.
    // (The `= null` default lets std.json parse a result that leaves it out.)
    hashedFile: ?ICheckHashedFile = null,

    // How many database records have the same hash.
    matchingRecordsCount: u64,

    // true if hash was loaded from cache, false if computed
    hashFromCache: bool,
};

//
// Converts a result to the JSON value a task outputs.
//
fn resultToJson(allocator: std.mem.Allocator, result: ICheckFileResult) !std.json.Parsed(std.json.Value) {
    const text = try std.json.Stringify.valueAlloc(allocator, result, .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Handler for checking a single file
// Note: Hash cache is loaded read-only in workers. Saving is handled in the main thread.
// (Zig: the task data and output are JSON values holding ICheckFileData and ICheckFileResult.)
//
pub fn checkFileHandler(services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, taskData: std.json.Value) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = try std.json.parseFromValue(ICheckFileData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    const filePath = data.filePath;
    const fileStat = data.fileStat;
    const contentType = data.contentType;
    const storageDescriptor = data.storageDescriptor;
    const hashCacheDir = data.hashCacheDir;
    const uuidGenerator = services.task.worker.uuid_generator;
    const timestampProvider = services.task.worker.timestamp_provider;

    // ImageMagick and FFmpeg are built into the program and run in its process through the runner made on the task's thread.
    var tools = media_tools.ThreadTools.init();
    const toolRunner = tools.runner();

    // Load hash cache (read-only)
    var localHashCache = try HashCache.init(allocator, hashCacheDir, true); // readonly = true
    defer localHashCache.deinit(allocator);
    _ = try localHashCache.load(allocator, io, log);

    // Check cache first
    // No cache identity: checking runs over real files, which are identified by their own paths.
    var hashedFile = try getHashFromCache(allocator, filePath, fileStat, &localHashCache, null);
    const hashFromCache = hashedFile != null;

    if (hashedFile == null) {
        // Not in cache - compute hash
        // filePath is always a valid file (already extracted if from zip)
        hashedFile = try validateAndHash(allocator, io, log, toolRunner, filePath, fileStat, contentType, data.logicalPath);
        if (hashedFile == null) {
            const resultJson = try resultToJson(allocator, .{
                .hashedFile = null,
                .matchingRecordsCount = 0,
                .hashFromCache = false,
            });
            defer resultJson.deinit();
            return try std.json.Stringify.valueAlloc(allocator, resultJson.value, .{ .emit_null_optional_fields = false });
        }
    }

    // The hash the cache or the hashing produced belongs to this handler.
    defer allocator.free(hashedFile.?.hash);

    // Recreate storage and metadata collection in the worker
    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    const opened = try openStorage(allocator, io, log, base_dir, storageDescriptor.databasePath, storageDescriptor.encryptionKey, null, native_caller);
    // The database below uses the storage, so the storage is released after it.
    defer opened.deinit(allocator);
    var database = try createMediaFileDatabase(allocator, opened.storage, uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer database.deinit();
    const metadataCollection = database.metadataCollection;

    // Check if file is already in database
    const localHashStr = try std.fmt.allocPrint(allocator, "{x}", .{hashedFile.?.hash});
    defer allocator.free(localHashStr);
    const hashIndex = try metadataCollection.sortIndex("hash", .asc);
    const records = try hashIndex.findByValue(io, log, .{
        .string = localHashStr,
    }, null); //TODO: This is very slow, especially when the hash is not found.
    // The records borrow their keys and values from the index's leaf entries, but hold their own field lists.
    defer {
        for (records) |*record| {
            record.deinitFields(hashIndex.allocator);
        }
        hashIndex.allocator.free(records);
    }
    const matchingRecordsCount = records.len;

    const lastModified: Date = .{
        .epochMilliseconds = hashedFile.?.lastModified,
    };
    const lastModifiedText = try lastModified.toISOString(allocator);
    defer allocator.free(lastModifiedText);
    const resultJson = try resultToJson(allocator, .{
        .hashedFile = .{
            .hash = localHashStr,
            .lastModified = lastModifiedText,
            .length = hashedFile.?.length,
        },
        .matchingRecordsCount = matchingRecordsCount,
        .hashFromCache = hashFromCache,
    });
    defer resultJson.deinit();
    return try std.json.Stringify.valueAlloc(allocator, resultJson.value, .{ .emit_null_optional_fields = false });
}
