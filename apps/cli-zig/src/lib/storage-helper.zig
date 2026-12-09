const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const node_api = @import("node-api-zig");
const init_cmd = @import("init-cmd.zig");
const directory_picker = @import("directory-picker.zig");
const createStorage = storage_zig.storage_factory.createStorage;
const ICreateStorageResult = storage_zig.storage_factory.ICreateStorageResult;
const IS3Credentials = storage_zig.cloud_storage.IS3Credentials;
const IStorageOptions = encryption.encryption_types.IStorageOptions;
const getDefaultS3Config = init_cmd.getDefaultS3Config;

//
// Returns S3 credentials for paths that require them, or undefined for local paths.
// Vault access only occurs when the path prefix is "s3:".
//
pub fn fetchS3CredentialsForPath(allocator: std.mem.Allocator, io: std.Io, rootPath: []const u8) !?IS3Credentials {
    if (std.mem.startsWith(u8, rootPath, "s3:")) {
        return getDefaultS3Config(allocator, io);
    }

    return null;
}

//
// Creates storage for the given path, fetching S3 credentials from the vault only for an `s3:` path. A relative path is resolved
// against the working directory, which the empty base directory names.
//
pub fn createStorageForPath(allocator: std.mem.Allocator, io: std.Io, rootPath: []const u8, options: ?IStorageOptions) !ICreateStorageResult {
    const s3Config = try fetchS3CredentialsForPath(allocator, io, rootPath);
    return createStorage(allocator, io, "", rootPath, s3Config, options);
}

//
// The path the CLI opens for a database path given with --db, once a database record has not matched it. A path that is not a
// simple name (an absolute or `s3:` path, `.`, or a relative path with more than one segment) is used as it is, so a relative one
// means the working directory. A simple name that names a database in the working directory is used as it is. Otherwise, when the
// `dbs` directory of the desktop app's data directory (or of the one PHOTOSPHERE_DATA_DIR names) holds a database of that name, the
// database there is opened, so the CLI finds a database of the desktop app by the name the app knows it by. Failing both, the name
// is used as it is, in the working directory, which is where a new database is made. The data directory is worked out only when the
// working directory holds no database of the name.
//
pub fn resolveDatabasePath(allocator: std.mem.Allocator, io: std.Io, databasePath: []const u8) ![]const u8 {
    if (!node_api.database_base_dir.isSimpleName(databasePath)) {
        return databasePath;
    }
    const name = if (std.mem.startsWith(u8, databasePath, "fs:")) databasePath["fs:".len..] else databasePath;
    if (try directory_picker.isMediaDatabase(allocator, io, name)) {
        return databasePath;
    }
    const dataDir = try node_api.desktop_data_dir.commandLineDataDir(allocator);
    const databasesDir = try node_api.database_base_dir.databaseBaseDir(allocator, dataDir);
    defer allocator.free(databasesDir);
    if (databasesDir.len > 0) {
        const inDatabasesDir = try std.fs.path.join(allocator, &.{ databasesDir, name });
        if (try directory_picker.isMediaDatabase(allocator, io, inDatabasesDir)) {
            return inDatabasesDir;
        }
        allocator.free(inDatabasesDir);
    }
    return databasePath;
}

//
// A database location option (--db, --dest and any later one) resolved to what the command opens: the path, and the
// encryption key to use.
//
pub const IResolvedDatabase = struct {
    // The database path to open.
    path: []const u8,

    // The vault key name to use, when one is known: the explicit key when one was given, or the key linked to the
    // matched database entry otherwise.
    keyName: ?[]const u8 = null,

    //
    // Frees the strings.
    //
    pub fn deinit(self: IResolvedDatabase, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.keyName) |keyName| {
            allocator.free(keyName);
        }
    }
};

//
// Resolves a database location option: a value that matches a database entry by path or name opens that entry's path
// and uses its linked encryption key. An explicit key always wins over the linked one. A value that matches no entry
// is resolved as a path.
//
pub fn resolveDatabaseTarget(allocator: std.mem.Allocator, io: std.Io, log: ILog, value: []const u8, explicitKey: ?[]const u8) !IResolvedDatabase {
    const matchedEntry = try init_cmd.resolveDatabaseEntry(allocator, io, log, value);
    defer if (matchedEntry) |entry| {
        init_cmd.deinitDatabaseEntry(allocator, entry);
    };

    var path: []const u8 = undefined;
    if (matchedEntry) |entry| {
        path = try allocator.dupe(u8, entry.path);
    }
    else {
        const resolvedPath = try resolveDatabasePath(allocator, io, value);
        defer if (resolvedPath.ptr != value.ptr) allocator.free(resolvedPath);
        path = try allocator.dupe(u8, resolvedPath);
    }
    errdefer allocator.free(path);

    var keyName: ?[]const u8 = null;
    if (explicitKey != null and explicitKey.?.len > 0) {
        keyName = try allocator.dupe(u8, explicitKey.?);
    }
    else if (matchedEntry) |entry| {
        if (entry.encryptionKey) |encryptionKey| {
            if (encryptionKey.len > 0) {
                keyName = try allocator.dupe(u8, encryptionKey);
            }
        }
    }

    return .{ .path = path, .keyName = keyName };
}
