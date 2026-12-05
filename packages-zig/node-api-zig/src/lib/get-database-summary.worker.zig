const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const errors = utils.errors;
const getDatabaseSummary = media_file_database.getDatabaseSummary;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;

//
// Input data for the get-database-summary task.
// (Zig: the `= ""` default lets std.json parse data that leaves the key out, which the handler then refuses.)
//
pub const IGetDatabaseSummaryData = struct {
    //
    // Filesystem path (or S3 path) to the database directory.
    //
    databasePath: []const u8 = "",
};

//
// Task handler that computes a summary of the database at the given path.
// Returns the summary as the task result.
// (Zig: the task data and output are JSON values holding IGetDatabaseSummaryData and IDatabaseSummary. A summary field
// that holds no value is left out of the output. The context is used only for its host requester, which opens the
// storage of a database whose credentials the mobile's keychain holds.)
//
pub fn getDatabaseSummaryHandler(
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
    // (Zig: reading the task data into the typed struct fails when databasePath is not a string.
    // The failure is reported as a sentence, not a bare parser error name.)
    const parsed = std.json.parseFromValue(IGetDatabaseSummaryData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errors.throwError("The get-database-summary task data is not valid: databasePath must be a string", .{});
    };
    defer parsed.deinit();
    const data = parsed.value;
    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var opened = try openStorage(allocator, io, log, base_dir, data.databasePath, null, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer opened.deinit(allocator);
    const summary = try getDatabaseSummary(allocator, io, log, opened.storage);
    defer media_file_database.deinitDatabaseSummary(allocator, &summary);
    return try std.json.Stringify.valueAlloc(allocator, summary, .{
        .emit_null_optional_fields = false,
    });
}
