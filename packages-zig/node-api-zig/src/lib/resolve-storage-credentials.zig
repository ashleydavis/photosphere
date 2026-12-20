const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const vault_zig = @import("vault-zig");
const databases_config = @import("databases-config.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const process_env = node_utils.process_env;
const node_crypto = encryption.node_crypto;
const IS3Credentials = storage_zig.cloud_storage.IS3Credentials;
const IEncryptionKeyPem = encryption.key_utils.IEncryptionKeyPem;
const exportPublicKeyToPem = encryption.key_utils.exportPublicKeyToPem;
const IVault = vault_zig.vault.IVault;
const ISecret = vault_zig.vault.ISecret;
const getVaultWithHost = vault_zig.get_vault.getVaultWithHost;
const INativeCaller = utils.native_caller.INativeCaller;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const IDatabaseEntry = databases_config.IDatabaseEntry;

//
// The fully-resolved credentials needed to open a storage instance.
// Returned by resolveStorageCredentials and passed directly to createStorage.
//
pub const IResolvedStorageCredentials = struct {
    //
    // S3 credentials when the database path starts with "s3:". Null for local paths.
    // When they were loaded from a vault secret, every string is a copy the caller owns and must free.
    // Credentials taken from AWS_* environment variables are borrowed and must not be freed.
    //
    s3Config: ?IS3Credentials = null,

    //
    // True when s3Config's strings were copied here and the caller frees them. False when they are borrowed from the
    // environment.
    //
    s3ConfigIsOwned: bool = false,

    //
    // PEM key pairs for encryption. Empty when no encryption key is configured.
    //
    encryptionKeyPems: []const IEncryptionKeyPem,

    //
    // Google geocoding API key when configured. Null when not configured.
    //
    googleApiKey: ?[]const u8 = null,

    //
    // True when googleApiKey was copied here and the caller frees it.
    //
    googleApiKeyIsOwned: bool = false,

    //
    // Frees the geocoding key this struct owns, once the storage built from these credentials no longer needs it.
    //
    pub fn deinit(self: IResolvedStorageCredentials, allocator: std.mem.Allocator) void {
        if (self.googleApiKeyIsOwned) {
            if (self.googleApiKey) |key| {
                allocator.free(key);
            }
        }
    }
};

//
// Resolves an encryption key PEM pair from a vault secret value.
// The vault stores the private key PEM directly; the public key is derived from it.
//
pub fn parseEncryptionKeyFromVaultValue(allocator: std.mem.Allocator, value: []const u8) !IEncryptionKeyPem {
    const privateKeyObj = try node_crypto.createPrivateKey(allocator, value);
    defer privateKeyObj.destroy(allocator);
    const publicKeyPem = try exportPublicKeyToPem(allocator, node_crypto.createPublicKeyFromPrivateKey(privateKeyObj));
    return .{ .privateKeyPem = value, .publicKeyPem = publicKeyPem };
}

//
// Whether an optional string is set (not null and not empty).
//
fn isTruthy(value: ?[]const u8) bool {
    return value != null and value.?.len > 0;
}

//
// Gets a string property of a parsed JSON object (null when it is absent or not a string).
//
fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse {
        return null;
    };
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

//
// Resolves all storage credentials needed to open a database at the given path.
//
// Priority order:
//   S3:            explicit s3Key param → databases.json entry (s3Key) → AWS_* env vars
//   Encryption:    explicit encryptionKey param → databases.json entry → PSI_ENCRYPTION_KEY env var
//   Geocoding:     databases.json entry (geocodingKey) → GOOGLE_API_KEY env var
//
// The vault is only accessed when a credential source actually requires it.
// S3 lookup is skipped entirely for non-s3: paths.
//
// Callers pass explicit `encryptionKey` and/or `s3Key` when the path is not in databases.json
// (for example the destination of a replicate task) or to override the registered values.
//
// The host is how the mobile vault reaches the mobile's keychain. It is null where there is no mobile shell, and the mobile vault then
// fails when it is chosen.
//
pub fn resolveStorageCredentials(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    databasePath: []const u8,
    encryptionKey: ?[]const u8,
    s3Key: ?[]const u8,
    host: ?INativeCaller,
) !IResolvedStorageCredentials {
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), host);

    var databasesConfig: databases_config.IDatabasesConfig = .{
        .databases = try databases_config.getDatabases(allocator, io),
    };
    defer databases_config.deinitDatabasesConfig(allocator, &databasesConfig);
    const databases = databasesConfig.databases;
    var entry: ?IDatabaseEntry = null;
    for (databases) |dbEntry| {
        if (std.mem.eql(u8, dbEntry.path, databasePath)) {
            entry = dbEntry;
            break;
        }
    }

    // --- S3 ---

    var s3Config: ?IS3Credentials = null;
    // True when s3Config was filled from a vault secret: its strings are copies the caller owns, so they
    // are freed here if a later step fails. Environment-variable credentials are borrowed and never freed.
    var s3ConfigIsOwned = false;
    errdefer {
        if (s3ConfigIsOwned) {
            if (s3Config) |credentials| {
                if (credentials.region) |value| {
                    allocator.free(value);
                }
                allocator.free(credentials.accessKeyId);
                allocator.free(credentials.secretAccessKey);
                if (credentials.endpoint) |value| {
                    allocator.free(value);
                }
            }
        }
    }

    if (std.mem.startsWith(u8, databasePath, "s3:")) {
        const s3KeyToUse = s3Key orelse if (entry) |dbEntry| dbEntry.s3Key else null;
        if (isTruthy(s3KeyToUse)) {
            const secret = try vault.get(allocator, io, s3KeyToUse.?);
            if (secret) |s3Secret| {
                // The parse allocates its own strings, so the secret's strings are freed when this block ends.
                defer {
                    allocator.free(s3Secret.name);
                    allocator.free(s3Secret.type);
                    allocator.free(s3Secret.value);
                }
                // The last value of a repeated key is kept.
                const parsed = std.json.parseFromSlice(std.json.Value, allocator, s3Secret.value, .{
                    .duplicate_field_behavior = .use_last,
                }) catch |err| {
                    return errors.throwError("JSON Parse error: {s}", .{@errorName(err)});
                };
                // The credentials keep copies of the strings, so the parse is freed on leaving this block.
                defer parsed.deinit();
                const parsedObject = switch (parsed.value) {
                    .object => |object| object,
                    else => std.json.ObjectMap.empty,
                };

                // accessKeyId and secretAccessKey read as "" when the secret does not hold them.
                // IS3Credentials types them as strings that are always present, so Zig has no way to carry an absent one; both
                // are credentials that cannot work either way.
                // Each copied string is assigned as soon as it is made, so the errdefer above can free whatever
                // was copied if a later copy fails.
                s3Config = .{
                    .region = null,
                    .accessKeyId = "",
                    .secretAccessKey = "",
                    .endpoint = null,
                };
                s3ConfigIsOwned = true;
                if (jsonString(parsedObject, "region")) |value| {
                    s3Config.?.region = try allocator.dupe(u8, value);
                }
                if (jsonString(parsedObject, "accessKeyId")) |value| {
                    s3Config.?.accessKeyId = try allocator.dupe(u8, value);
                }
                if (jsonString(parsedObject, "secretAccessKey")) |value| {
                    s3Config.?.secretAccessKey = try allocator.dupe(u8, value);
                }
                if (jsonString(parsedObject, "endpoint")) |value| {
                    s3Config.?.endpoint = try allocator.dupe(u8, value);
                }
                const message = try std.fmt.allocPrint(allocator, "S3 credentials: loaded from vault (key \"{s}\")", .{s3KeyToUse.?});
                defer allocator.free(message);
                log.verbose(message);
            }
            else {
                const message = try std.fmt.allocPrint(allocator, "S3 credentials: vault key \"{s}\" not found", .{s3KeyToUse.?});
                defer allocator.free(message);
                log.verbose(message);
            }
        }

        if (s3Config == null and isTruthy(process_env.getEnv("AWS_ACCESS_KEY_ID")) and isTruthy(process_env.getEnv("AWS_SECRET_ACCESS_KEY"))) {
            const region = process_env.getEnv("AWS_REGION");
            s3Config = .{
                .region = if (isTruthy(region)) region.? else "us-east-1",
                .accessKeyId = process_env.getEnv("AWS_ACCESS_KEY_ID").?,
                .secretAccessKey = process_env.getEnv("AWS_SECRET_ACCESS_KEY").?,
                .endpoint = process_env.getEnv("AWS_ENDPOINT_URL"),
            };
            log.verbose("S3 credentials: loaded from environment variables (AWS_ACCESS_KEY_ID)");
        }

        if (s3Config == null) {
            log.verbose("S3 credentials: not configured (no vault entry, no env vars)");
        }
    }

    // --- Encryption key ---

    var encryptionKeyPems: []const IEncryptionKeyPem = &.{};

    const psiEncryptionKey = process_env.getEnv("PSI_ENCRYPTION_KEY");
    const entryEncryptionKey = if (entry) |dbEntry| dbEntry.encryptionKey else null;
    const hasAnyEncryptionSource = isTruthy(encryptionKey) or isTruthy(entryEncryptionKey) or isTruthy(psiEncryptionKey);

    if (hasAnyEncryptionSource) {
        if (isTruthy(encryptionKey)) {
            var pems: std.ArrayList(IEncryptionKeyPem) = .empty;
            var keyNames = std.mem.splitScalar(u8, encryptionKey.?, ',');
            while (keyNames.next()) |keyName| {
                const trimmedKeyName = utils.js_string.trim(keyName);
                if (trimmedKeyName.len == 0) {
                    continue;
                }
                try pems.append(allocator, try resolveEncryptionKeyValue(allocator, io, log, vault, trimmedKeyName, "-k flag"));
            }
            // The returned list is freed by its owner with allocator.free, so it must be an allocation of exactly its length:
            // `items` can be shorter than the capacity the list grew to, and freeing it at the wrong length is an invalid free.
            encryptionKeyPems = try pems.toOwnedSlice(allocator);
        }
        else if (isTruthy(entryEncryptionKey)) {
            const secret = try vault.get(allocator, io, entryEncryptionKey.?) orelse {
                return errors.throwError("Encryption key \"{s}\" not found in vault", .{entryEncryptionKey.?});
            };
            // secret.value becomes the returned PEM, so the caller owns it; only the name and type are freed here.
            errdefer allocator.free(secret.value);
            defer {
                allocator.free(secret.name);
                allocator.free(secret.type);
            }
            const pems = try allocator.alloc(IEncryptionKeyPem, 1);
            pems[0] = try parseEncryptionKeyFromVaultValue(allocator, secret.value);
            encryptionKeyPems = pems;
            const message = try std.fmt.allocPrint(allocator, "Encryption key: loaded from vault (key \"{s}\", via databases.json entry)", .{entryEncryptionKey.?});
            defer allocator.free(message);
            log.verbose(message);
        }
        else if (isTruthy(psiEncryptionKey)) {
            const pem = try resolveEncryptionKeyValue(allocator, io, log, vault, psiEncryptionKey.?, "PSI_ENCRYPTION_KEY");
            const pems = try allocator.alloc(IEncryptionKeyPem, 1);
            pems[0] = pem;
            encryptionKeyPems = pems;
        }
    }
    else {
        log.verbose("Encryption key: not configured");
    }

    // --- Geocoding ---

    var googleApiKey: ?[]const u8 = null;

    const entryGeocodingKey = if (entry) |dbEntry| dbEntry.geocodingKey else null;
    const hasAnyGeocodingSource = isTruthy(entryGeocodingKey) or isTruthy(process_env.getEnv("GOOGLE_API_KEY"));

    if (hasAnyGeocodingSource) {
        if (isTruthy(entryGeocodingKey)) {
            const secret = try vault.get(allocator, io, entryGeocodingKey.?);
            if (secret) |geocodingSecret| {
                // geocodingSecret.value becomes the returned API key, so the caller owns it; only the name and type are freed here.
                errdefer allocator.free(geocodingSecret.value);
                defer {
                    allocator.free(geocodingSecret.name);
                    allocator.free(geocodingSecret.type);
                }
                googleApiKey = geocodingSecret.value;
                const message = try std.fmt.allocPrint(allocator, "Geocoding key: loaded from vault (key \"{s}\")", .{entryGeocodingKey.?});
                defer allocator.free(message);
                log.verbose(message);
            }
            else {
                const message = try std.fmt.allocPrint(allocator, "Geocoding key: vault key \"{s}\" not found", .{entryGeocodingKey.?});
                defer allocator.free(message);
                log.verbose(message);
            }
        }

        if (!isTruthy(googleApiKey) and isTruthy(process_env.getEnv("GOOGLE_API_KEY"))) {
            // The result owns this key, so the environment's copy cannot be handed on: the environment map outlives it
            // and frees its own strings.
            googleApiKey = try allocator.dupe(u8, process_env.getEnv("GOOGLE_API_KEY").?);
            log.verbose("Geocoding key: loaded from environment variable (GOOGLE_API_KEY)");
        }
    }
    else {
        log.verbose("Geocoding key: not configured");
    }

    return .{
        .s3Config = s3Config,
        .s3ConfigIsOwned = s3ConfigIsOwned,
        .encryptionKeyPems = encryptionKeyPems,
        .googleApiKey = googleApiKey,
        .googleApiKeyIsOwned = googleApiKey != null,
    };
}

//
// Reads an encryption key secret from the vault. Vault lookups on Linux can fail briefly while the keychain
// service is busy, so the read is passed to retry and a null result is turned into an error so it is tried again.
//
const ReadEncryptionKeySecretOperation = struct {
    // The vault to read from.
    vault: IVault,

    // The encryption key value given to resolveEncryptionKeyValue.
    value: []const u8,

    // Where the value came from, for the error message.
    source: []const u8,

    //
    // Reads the secret, or throws the error resolveEncryptionKeyValue reports when it cannot.
    //
    pub fn run(self: *ReadEncryptionKeySecretOperation, allocator: std.mem.Allocator, io: std.Io, _: ILog) !ISecret {
        return try self.vault.get(allocator, io, self.value) orelse {
            return errors.throwError("Encryption key \"{s}\" (via {s}) is neither a file path nor a vault secret name", .{ self.value, self.source });
        };
    }
};

//
// Resolves an encryption key from a value that is either a filesystem path to a PEM file
// or a vault secret name. Throws if the value is neither.
//
pub fn resolveEncryptionKeyValue(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    vault: IVault,
    value: []const u8,
    source: []const u8,
) !IEncryptionKeyPem {
    const isFile = node_utils.fs.pathExists(io, value);
    if (isFile) {
        const privateKeyPem = try std.Io.Dir.cwd().readFileAlloc(io, value, allocator, .unlimited);
        const privateKeyObj = try node_crypto.createPrivateKey(allocator, privateKeyPem);
        defer privateKeyObj.destroy(allocator);
        const publicKeyPem = try exportPublicKeyToPem(allocator, node_crypto.createPublicKeyFromPrivateKey(privateKeyObj));
        const message = try std.fmt.allocPrint(allocator, "Encryption key: loaded from file \"{s}\" (via {s})", .{ value, source });
        defer allocator.free(message);
        log.verbose(message);
        return .{ .privateKeyPem = privateKeyPem, .publicKeyPem = publicKeyPem };
    }

    var readOperation: ReadEncryptionKeySecretOperation = .{
        .vault = vault,
        .value = value,
        .source = source,
    };
    const keySecret = try retry(allocator, io, log, &readOperation, 3, 1_000, 2, 30_000, null);
    // keySecret.value becomes the returned PEM, so the caller owns it; only the name and type are freed here.
    errdefer allocator.free(keySecret.value);
    defer {
        allocator.free(keySecret.name);
        allocator.free(keySecret.type);
    }
    const pem = try parseEncryptionKeyFromVaultValue(allocator, keySecret.value);
    const message = try std.fmt.allocPrint(allocator, "Encryption key: loaded from vault (key \"{s}\", via {s})", .{ value, source });
    defer allocator.free(message);
    log.verbose(message);
    return pem;
}
