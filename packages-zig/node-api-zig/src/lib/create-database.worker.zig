const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const media_file_database = @import("media-file-database.zig");
const resolve_storage_credentials = @import("resolve-storage-credentials.zig");
const errors = utils.errors;
const createStorage = storage_zig.storage_factory.createStorage;
const database_base_dir = @import("database-base-dir.zig");
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const createDatabase = media_file_database.createDatabase;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const resolveStorageCredentials = resolve_storage_credentials.resolveStorageCredentials;

//
// Input data for the create-database task.
// (Zig: the `= ""` default lets std.json parse data that leaves the key out, which the handler then refuses.)
//
pub const ICreateDatabaseData = struct {
    //
    // Filesystem path of the directory in which to create the new database.
    //
    databasePath: []const u8 = "",
};

//
// Task handler that initializes a new empty media file database at the given path.
// (Zig: the task data is a JSON value holding ICreateDatabaseData, and the task returns no value, so the handler returns
// JSON null.)
//
pub fn createDatabaseHandler(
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
    // The failure is reported as a sentence, not a bare parser
    // error name.)
    const parsed = std.json.parseFromValue(ICreateDatabaseData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errors.throwError("The create-database task data is not valid: databasePath must be a string", .{});
    };
    defer parsed.deinit();
    const data = parsed.value;
    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const credentials = try resolveStorageCredentials(allocator, io, log, data.databasePath, null, null, native_caller);
    // Frees the resolved key PEMs, their list, and the S3 credential strings when they were copied rather than borrowed.
    defer {
        for (credentials.encryptionKeyPems) |keyPem| {
            allocator.free(keyPem.privateKeyPem);
            allocator.free(keyPem.publicKeyPem);
        }
        allocator.free(credentials.encryptionKeyPems);
        if (credentials.s3ConfigIsOwned) {
            if (credentials.s3Config) |s3Config| {
                if (s3Config.region) |region| {
                    allocator.free(region);
                }
                allocator.free(s3Config.accessKeyId);
                allocator.free(s3Config.secretAccessKey);
                if (s3Config.endpoint) |endpoint| {
                    allocator.free(endpoint);
                }
            }
        }
        if (credentials.googleApiKeyIsOwned) {
            if (credentials.googleApiKey) |key| {
                allocator.free(key);
            }
        }
    }
    var loadedKeys = try loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    // The storage keeps a copy of the keys, so the originals are freed last, after every use of the storage.
    defer loadedKeys.deinit(allocator);
    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var created = try createStorage(allocator, io, base_dir, data.databasePath, credentials.s3Config, loadedKeys.options);
    // Frees the storage objects and key copies this result owns, and the S3 client.
    defer created.deinit(allocator);
    var database = try createMediaFileDatabase(allocator, created.storage, services.task.worker.uuid_generator, services.task.worker.timestamp_provider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer database.deinit();
    try createDatabase(allocator, io, log, created.storage, created.rawStorage, services.task.worker.uuid_generator, database.metadataCollection, null);
    return null;
}
