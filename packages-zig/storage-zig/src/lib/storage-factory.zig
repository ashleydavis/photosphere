const std = @import("std");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const file_storage = @import("file-storage.zig");
const cloud_storage = @import("cloud-storage.zig");
const encrypted_storage = @import("encrypted-storage.zig");
const storage_prefix_wrapper = @import("storage-prefix-wrapper.zig");

const errors = utils.errors;
const IStorage = @import("storage.zig").IStorage;
const FileStorage = file_storage.FileStorage;
const CloudStorage = cloud_storage.CloudStorage;
const IS3Credentials = cloud_storage.IS3Credentials;
const EncryptedStorage = encrypted_storage.EncryptedStorage;
const StoragePrefixWrapper = storage_prefix_wrapper.StoragePrefixWrapper;
const IStorageOptions = encryption.encryption_types.IStorageOptions;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;
const PrivateKey = encryption.node_crypto.PrivateKey;
const PublicKey = encryption.node_crypto.PublicKey;

//
// Join paths.
// (The paths are passed as a slice, `pathJoin(allocator, &.{ a, b })`.)
//
pub fn pathJoin(allocator: std.mem.Allocator, paths: []const []const u8) ![]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    var first = true;
    for (paths) |path| {
        if (path.len == 0) {
            continue;
        }
        if (!first) {
            try joined.append(allocator, '/');
        }
        try joined.appendSlice(allocator, path);
        first = false;
    }

    // Remove trailing slashes.
    var length = joined.items.len;
    while (length > 0 and joined.items[length - 1] == '/') {
        length -= 1;
    }

    // Filter out double forward slashes.
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    for (joined.items[0..length]) |character| {
        if (character == '/' and result.items.len > 0 and result.items[result.items.len - 1] == '/') {
            continue;
        }
        try result.append(allocator, character);
    }

    return result.toOwnedSlice(allocator);
}

//
// Result of creating a storage instance.
//
pub const ICreateStorageResult = struct {
    //
    // The storage instance, wrapped with encryption if keys were provided.
    //
    storage: IStorage,

    //
    // The raw (unencrypted) storage instance, for writing files that must be readable without a key.
    //
    rawStorage: IStorage,

    //
    // The normalized path used as the storage root prefix.
    //
    normalizedPath: []const u8,

    //
    // The storage type identifier (e.g. "fs", "s3", "encrypted-fs").
    //
    @"type": []const u8,

    //
    // The S3 storage underneath the wrappers, or null for a file system path. It owns an S3 client
    // whose threads and file descriptors outlive the allocator's memory, so the owner of the
    // storage must call its deinit to release them.
    //
    cloudStorage: ?*CloudStorage,

    //
    // The storage objects this result owns. They are freed by deinit.
    //
    fileStorage: ?*FileStorage = null,
    encryptedStorage: ?*EncryptedStorage = null,
    rawStorageWrapper: ?*StoragePrefixWrapper = null,
    prefixedStorageWrapper: ?*StoragePrefixWrapper = null,

    //
    // True when the type string was allocated here rather than being a literal.
    //
    ownsType: bool = false,

    //
    // Frees the storage objects, the strings and the S3 client this result owns. The caller uses
    // neither the storage nor its raw storage afterwards.
    //
    pub fn deinit(self: *ICreateStorageResult, allocator: std.mem.Allocator) void {
        if (self.prefixedStorageWrapper) |wrapper| {
            allocator.free(wrapper.location);
            allocator.destroy(wrapper);
        }
        if (self.rawStorageWrapper) |wrapper| {
            allocator.free(wrapper.location);
            allocator.destroy(wrapper);
        }
        if (self.encryptedStorage) |encryptedStorage| {
            encryptedStorage.deinit(allocator);
            allocator.destroy(encryptedStorage);
        }
        if (self.fileStorage) |fileStorage| {
            allocator.destroy(fileStorage);
        }
        if (self.cloudStorage) |cloudStorage| {
            cloudStorage.deinit();
            allocator.destroy(cloudStorage);
        }
        if (self.ownsType) {
            allocator.free(self.@"type");
        }
        allocator.free(self.normalizedPath);
    }
};

//
// Whether a database path is a simple name: a single path segment such as `my-photos`, which is the only kind of path resolved
// against a base directory. After an optional `fs:` prefix is taken off, it is not empty, not `.` or `..`, holds no `/` or `\`, is
// not absolute and does not start with `s3:`.
//
pub fn isSimpleName(path: []const u8) bool {
    const name = if (std.mem.startsWith(u8, path, "fs:")) path["fs:".len..] else path;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return false;
    }
    if (std.mem.indexOfAny(u8, name, "/\\") != null) {
        return false;
    }
    if (std.mem.startsWith(u8, name, "s3:") or std.fs.path.isAbsolute(name)) {
        return false;
    }
    return true;
}

//
// Resolves a path to an absolute path like Node's `path.resolve`. An absolute path is kept. A simple name (see isSimpleName) is put
// in baseDir, and every other relative path (`.`, `./x`, `foo/bar`, `../x`) is put in the working directory, as is a simple name when
// baseDir is empty. Resolving against the cwd as well gives a rooted Windows path (`\dir`) the drive of the base directory, or of the
// cwd, like Node.
//
fn resolvePath(allocator: std.mem.Allocator, io: std.Io, baseDir: []const u8, path: []const u8) ![]const u8 {
    const currentPath = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(currentPath);
    if (baseDir.len == 0 or !isSimpleName(path)) {
        return std.fs.path.resolve(allocator, &.{ currentPath, path });
    }
    return std.fs.path.resolve(allocator, &.{ currentPath, baseDir, path });
}

//
// Creates the appropriate storage implementation based on the prefix in the path.
// A file system path that is a simple name (see isSimpleName) is resolved against baseDir: the app passes the `dbs` directory of its
// data directory, and the CLI passes an empty baseDir, which is its working directory. Any other relative path is resolved against
// the working directory. An absolute path and an S3 path are not changed.
// (The storage objects are allocated with the allocator and live as long as its memory.)
//
pub fn createStorage(allocator: std.mem.Allocator, io: std.Io, baseDir: []const u8, rootPath: []const u8, s3Config: ?IS3Credentials, options: ?IStorageOptions) !ICreateStorageResult {
    if (rootPath.len == 0) {
        return errors.throwError("Path is required", .{});
    }

    var storage: IStorage = undefined;
    var normalizedPath: []const u8 = undefined;
    var normalizedPathAllocated = false;
    var storageType: []const u8 = undefined;
    var ownsType = false;
    var cloudStorageCreated: ?*CloudStorage = null;
    var fileStorageCreated: ?*FileStorage = null;
    var encryptedStorageCreated: ?*EncryptedStorage = null;
    errdefer {
        if (encryptedStorageCreated) |encryptedStorage| {
            encryptedStorage.deinit(allocator);
            allocator.destroy(encryptedStorage);
        }
    }

    // Check for storage prefix
    if (std.mem.startsWith(u8, rootPath, "fs:")) {
        const fileStorage = try allocator.create(FileStorage);
        fileStorage.* = FileStorage.init("fs:");
        fileStorageCreated = fileStorage;
        storage = fileStorage.storage();
        normalizedPath = try resolvePath(allocator, io, baseDir, rootPath["fs:".len..]);
        normalizedPathAllocated = true;
        storageType = "fs";
    }
    else if (std.mem.startsWith(u8, rootPath, "s3:")) {
        // For S3, we keep the bucket:key format that CloudStorage expects
        const s3Path = rootPath["s3:".len..];
        const cloudStorage = try allocator.create(CloudStorage);
        cloudStorage.* = CloudStorage.init("s3:", s3Config);
        storage = cloudStorage.storage();
        cloudStorageCreated = cloudStorage;
        normalizedPath = s3Path;
        storageType = "s3";
    }
    else {
        // Assume local file system for backward compatibility
        const fileStorage = try allocator.create(FileStorage);
        fileStorage.* = FileStorage.init("fs:");
        fileStorageCreated = fileStorage;
        storage = fileStorage.storage();
        normalizedPath = try resolvePath(allocator, io, baseDir, rootPath);
        normalizedPathAllocated = true;
        storageType = "fs";
    }

    // Convert backslashes to forward slashes for consistency.
    const forwardSlashPath = try allocator.dupe(u8, normalizedPath);
    if (normalizedPathAllocated) {
        allocator.free(normalizedPath);
    }
    std.mem.replaceScalar(u8, forwardSlashPath, '\\', '/');
    normalizedPath = forwardSlashPath;

    const rawStorage = try allocator.create(StoragePrefixWrapper);
    rawStorage.* = try StoragePrefixWrapper.init(allocator, storage, normalizedPath);

    // Wrap with encryption if keys are provided
    if (options) |storageOptions| {
        if (storageOptions.decryptionKeyMap != null and storageOptions.encryptionPublicKey != null) {
            // The storage owns the keys it is given, so it keeps copies of the caller's keys and frees
            // them in EncryptedStorage.deinit. The caller still owns and frees the originals.
            const sourceKeyMap = storageOptions.decryptionKeyMap.?;
            const sourcePublicKey = storageOptions.encryptionPublicKey.?;

            var ownedKeyMap: IPrivateKeyMap = .empty;
            errdefer encryption.encryption_types.deinitPrivateKeyMap(allocator, &ownedKeyMap);
            for (sourceKeyMap.keys(), sourceKeyMap.values()) |keyName, sourcePrivateKey| {
                const privateKeyPkcs8 = try allocator.dupe(u8, sourcePrivateKey.pkcs8);
                errdefer allocator.free(privateKeyPkcs8);
                const privateKeySpki = try allocator.dupe(u8, sourcePrivateKey.public_key.spki);
                errdefer allocator.free(privateKeySpki);
                const privateKey = try allocator.create(PrivateKey);
                errdefer allocator.destroy(privateKey);
                privateKey.* = .{
                    .pkcs8 = privateKeyPkcs8,
                    .public_key = .{
                        .spki = privateKeySpki,
                        .is_rsa = sourcePrivateKey.public_key.is_rsa,
                        .modulus_length = sourcePrivateKey.public_key.modulus_length,
                    },
                };
                const ownedKeyName = try allocator.dupe(u8, keyName);
                errdefer allocator.free(ownedKeyName);
                try ownedKeyMap.put(allocator, ownedKeyName, privateKey);
            }

            const ownedPublicKeySpki = try allocator.dupe(u8, sourcePublicKey.spki);
            errdefer allocator.free(ownedPublicKeySpki);
            const ownedPublicKey = try allocator.create(PublicKey);
            errdefer allocator.destroy(ownedPublicKey);
            ownedPublicKey.* = .{
                .spki = ownedPublicKeySpki,
                .is_rsa = sourcePublicKey.is_rsa,
                .modulus_length = sourcePublicKey.modulus_length,
            };

            const encryptedType = try std.mem.concat(allocator, u8, &.{ "encrypted-", storageType });
            errdefer allocator.free(encryptedType);

            const encryptedStorage = try allocator.create(EncryptedStorage);
            errdefer allocator.destroy(encryptedStorage);
            encryptedStorage.* = EncryptedStorage.init(storage.location, storage, ownedKeyMap, ownedPublicKey);
            encryptedStorageCreated = encryptedStorage;
            storage = encryptedStorage.storage();
            storageType = encryptedType;
            ownsType = true;
        }
    }

    const prefixedStorage = try allocator.create(StoragePrefixWrapper);
    prefixedStorage.* = try StoragePrefixWrapper.init(allocator, storage, normalizedPath);

    return .{
        .storage = prefixedStorage.storage(),
        .rawStorage = rawStorage.storage(),
        .normalizedPath = normalizedPath,
        .@"type" = storageType,
        .cloudStorage = cloudStorageCreated,
        .fileStorage = fileStorageCreated,
        .encryptedStorage = encryptedStorageCreated,
        .rawStorageWrapper = rawStorage,
        .prefixedStorageWrapper = prefixedStorage,
        .ownsType = ownsType,
    };
}

//
// Releases what a storage created here holds outside the allocator's memory: its S3 client, when it has one. A caller calls
// it once, when it is finished with the storage, and uses neither the storage nor its raw storage afterwards.
//
pub fn closeStorage(created: ICreateStorageResult) void {
    if (created.cloudStorage) |cloudStorage| {
        cloudStorage.deinit();
    }
}
