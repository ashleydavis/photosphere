const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const media_file_database = @import("media-file-database.zig");
const database_base_dir = @import("database-base-dir.zig");
const errors = utils.errors;
const IStorage = storage_zig.storage.IStorage;
const ILazyDatabaseStorage = media_file_database.ILazyDatabaseStorage;
const createLazyDatabaseStorageOwned = media_file_database.createLazyDatabaseStorageOwned;
const streamAsset = media_file_database.streamAsset;

//
// Returns a lazy storage instance for the given database path.
// (A cache of these would need a global variable, which this repository avoids, and a task handler is a plain function with
// no state of its own to keep a cache in. A new storage is made for every call.)
//
fn getAssetStorage(allocator: std.mem.Allocator, io: std.Io, log: ILog, baseDir: []const u8, databasePath: []const u8, host: ?utils.native_caller.INativeCaller) !ILazyDatabaseStorage {
    return createLazyDatabaseStorageOwned(allocator, io, log, baseDir, databasePath, null, null, host);
}

//
// Data payload for the save-asset task.
//
pub const ISaveAssetData = struct {
    //
    // The ID of the asset to save.
    //
    assetId: []const u8,

    //
    // The asset type to fetch (e.g. "asset", "display", "thumb").
    //
    assetType: []const u8,

    //
    // The destination file path chosen by the user.
    //
    destPath: []const u8,

    //
    // The database path the asset belongs to.
    //
    databasePath: []const u8,
};

//
// Background task handler that streams an asset from the database to a local file.
// (Zig: the task data is a JSON value holding ISaveAssetData, and the output is JSON null.
// The context is ignored. Reading the task data into the typed struct fails when a key is missing or is not a
// string; the failure is reported as a sentence, not a bare parser error name.)
//
pub fn saveAssetHandler(
    services: ziggy.task_runner.TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = std.json.parseFromValue(ISaveAssetData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errors.throwError("The save-asset task data is not valid: assetId, assetType, destPath and databasePath must be strings", .{});
    };
    defer parsed.deinit();
    const data = parsed.value;

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var lazyStorage = try getAssetStorage(allocator, io, log, base_dir, data.databasePath, native_caller);
    defer lazyStorage.deinit(allocator);
    const assetStream = try streamAsset(allocator, io, log, lazyStorage.storage, data.assetId, data.assetType);
    defer assetStream.destroy(allocator, io);
    const outputFile = try std.Io.Dir.cwd().createFile(io, data.destPath, .{});
    defer outputFile.close(io);
    var writeBuffer: [64 * 1024]u8 = undefined;
    var fileWriter = outputFile.writerStreaming(io, &writeBuffer);
    _ = try assetStream.reader().streamRemaining(&fileWriter.interface);
    try fileWriter.interface.flush();
    return try allocator.dupe(u8, "null");
}
