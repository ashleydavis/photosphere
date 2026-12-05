//
// Check-database-exists worker handler.
//
// Runs on both platforms via the shared task queue: desktop registers it through task-handlers.zig and
// the mobile app through its own entry, so "the database exists" means the same thing everywhere. The
// handler reuses checkDatabaseExists, which builds storage for the path (FileStorage over the native
// host.fs* functions on device, real fs on desktop/worker threads) and asks whether the database's
// merkle tree file exists, so a directory that exists but holds no database reads as absent identically
// on desktop and mobile.
//

const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const media_file_database = @import("media-file-database.zig");
const database_base_dir = @import("database-base-dir.zig");
const errors = utils.errors;
const checkDatabaseExists = media_file_database.checkDatabaseExists;

//
// Input for the check-database-exists task.
// (Zig: the `= ""` default lets std.json parse data that leaves the key out, which the check below then refuses.)
//
pub const ICheckDatabaseExistsData = struct {
    // The database path to probe (sandbox-relative on device, e.g. "my-db", or an fs:/s3: path).
    databasePath: []const u8 = "",
};

//
// Result of the check-database-exists task.
//
pub const ICheckDatabaseExistsResult = struct {
    // True when a real database is accessible at the path (its merkle tree file exists).
    exists: bool,
};

//
// Handler for the check-database-exists task. Returns whether an accessible database lives at the
// given path, reusing checkDatabaseExists so "exists" means the same thing on desktop and mobile.
// (The task data and output are JSON values holding ICheckDatabaseExistsData and ICheckDatabaseExistsResult.
// The context is ignored.)
//
pub fn checkDatabaseExistsHandler(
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
    // (Reading the task data into the typed struct fails when databasePath is not a string. The failure is reported
    // as a sentence, not a bare parser error name.)
    const parsed = std.json.parseFromValue(ICheckDatabaseExistsData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errors.throwError("The check-database-exists task data is not valid: databasePath must be a string", .{});
    };
    defer parsed.deinit();
    const data = parsed.value;
    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    const exists = try checkDatabaseExists(allocator, io, log, base_dir, data.databasePath, native_caller);
    const result: ICheckDatabaseExistsResult = .{
        .exists = exists,
    };
    return try std.json.Stringify.valueAlloc(allocator, result, .{ .emit_null_optional_fields = false });
}
