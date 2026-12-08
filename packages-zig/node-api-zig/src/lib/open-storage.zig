const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const resolve_storage_credentials = @import("resolve-storage-credentials.zig");
const IStorage = storage_zig.storage.IStorage;
const CloudStorage = storage_zig.cloud_storage.CloudStorage;
const INativeCaller = utils.native_caller.INativeCaller;
const IS3Credentials = storage_zig.cloud_storage.IS3Credentials;
const IEncryptionKeyPem = encryption.key_utils.IEncryptionKeyPem;
const IStorageOptions = encryption.encryption_types.IStorageOptions;
const createStorage = storage_zig.storage_factory.createStorage;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const resolveStorageCredentials = resolve_storage_credentials.resolveStorageCredentials;

//
// Result of opening a database storage instance via openStorage.
// Bundles the constructed storage with the credentials that were used so callers can reuse them
// (e.g. to write an encryption.pub file when the destination is encrypted).
//
pub const IOpenStorageResult = struct {
    //
    // The configured storage instance (transparently decrypts when an encryption key is in use).
    //
    storage: IStorage,

    //
    // The raw underlying storage instance (no encryption layer). Used for reading or writing
    // metadata that must bypass encryption, such as .db/encryption.pub.
    //
    rawStorage: IStorage,

    //
    // The PEM key pairs resolved for this path. Empty when the path is unencrypted.
    //
    encryptionKeyPems: []const IEncryptionKeyPem,

    //
    // The S3 credentials used to construct the storage. Null for non-s3: paths.
    //
    s3Config: ?IS3Credentials,

    // True when s3Config's strings were resolved here and deinit frees them.
    //
    s3ConfigIsOwned: bool,

    //
    // The storage options used to construct the storage. Exposed so callers that need to build
    // a derived storage (e.g. createLazyDatabaseStorage) can reuse them without re-deriving.
    //
    storageOptions: IStorageOptions,

    //
    // The Google geocoding API key, when configured for this path.
    //
    googleApiKey: ?[]const u8,

    //
    // True when googleApiKey was copied for this result and deinit frees it.
    //
    googleApiKeyIsOwned: bool,

    //
    // The S3 storage underneath the wrappers, or null for a file system path. It owns an S3 client
    // whose threads and file descriptors outlive the allocator's memory, so deinit must be called
    // to release them.
    //
    cloudStorage: ?*CloudStorage,

    //
    // The storage factory result the opened storage came from. It owns the storage objects, the
    // copied encryption keys and the S3 client, and the caller frees it with deinit(allocator)
    // once it is finished with the storage.
    //
    created: storage_zig.storage_factory.ICreateStorageResult,

    //
    // Frees the storage objects, the copied and original encryption keys, the key PEM text and the
    // S3 client this result owns. The caller uses neither the storage nor its raw storage
    // afterwards. It replaces closeStorage, which releases only the S3 client.
    //
    pub fn deinit(self: IOpenStorageResult, allocator: std.mem.Allocator) void {
        var created = self.created;
        created.deinit(allocator);
        if (self.s3ConfigIsOwned) {
            if (self.s3Config) |s3Config| {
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
        var storageOptions = self.storageOptions;
        storageOptions.deinit(allocator);
        for (self.encryptionKeyPems) |keyPem| {
            allocator.free(keyPem.privateKeyPem);
            allocator.free(keyPem.publicKeyPem);
        }
        // The list itself was allocated by resolveStorageCredentials (an empty one is a static empty slice, which freeing does
        // nothing to). Without this, every openStorage leaks the list that holds its key PEMs.
        allocator.free(self.encryptionKeyPems);
        if (self.googleApiKeyIsOwned) {
            if (self.googleApiKey) |key| {
                allocator.free(key);
            }
        }
    }
};

//
// Resolves credentials for the given database path and constructs the storage instance.
// Wraps the standard resolveStorageCredentials + loadEncryptionKeysFromPem + createStorage
// pattern used by every worker handler so the call sites do not duplicate it.
//
// encryptionKey and s3Key are forwarded to resolveStorageCredentials: callers supply them when
// the path is not in databases.json (e.g. the destination of a replicate task) or to override
// the registered values.
// A caller with nothing to supply passes null.
// host reaches the mobile's keychain when the mobile vault holds the credentials, and is null where there is no mobile shell.
// baseDir is the directory a relative databasePath is resolved against (see createStorage): the dbs directory of the app's data directory, or empty for
// the working directory.
//
pub fn openStorage(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    baseDir: []const u8,
    databasePath: []const u8,
    encryptionKey: ?[]const u8,
    s3Key: ?[]const u8,
    host: ?INativeCaller,
) !IOpenStorageResult {
    const credentials = try resolveStorageCredentials(allocator, io, log, databasePath, encryptionKey, s3Key, host);
    const loadedKeys = try loadEncryptionKeysFromPem(allocator, credentials.encryptionKeyPems);
    const storageOptions = loadedKeys.options;
    const created = try createStorage(allocator, io, baseDir, databasePath, credentials.s3Config, storageOptions);
    return .{
        .storage = created.storage,
        .rawStorage = created.rawStorage,
        .encryptionKeyPems = credentials.encryptionKeyPems,
        .s3Config = credentials.s3Config,
        .s3ConfigIsOwned = credentials.s3ConfigIsOwned,
        .storageOptions = storageOptions,
        .googleApiKey = credentials.googleApiKey,
        .googleApiKeyIsOwned = credentials.googleApiKeyIsOwned,
        .cloudStorage = created.cloudStorage,
        .created = created,
    };
}

//
// Releases only the S3 client of an opened storage. Callers that own the result use its deinit
// instead, which releases everything the result owns.
//
pub fn closeStorage(opened: IOpenStorageResult) void {
    if (opened.cloudStorage) |cloudStorage| {
        cloudStorage.deinit();
    }
}
