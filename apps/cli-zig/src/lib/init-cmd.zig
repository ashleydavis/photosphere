const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const ziggy = @import("ziggy");
const process_env = node_utils.process_env;
const storage_zig = @import("storage-zig");
const lan_share_network = @import("lan-share-network-zig");
const encryption = @import("encryption-zig");
const vault_zig = @import("vault-zig");
const fuzzy_match = @import("fuzzy-match-zig");
const task_queue = @import("ziggy").task_queue;
const merkle_tree_zig = @import("merkle-tree-zig");
const bdb = @import("bdb-zig");
const node_api = @import("node-api-zig");
const media_tools = @import("media-tools-zig");
const pc = @import("picocolors.zig");
const directory_picker = @import("directory-picker.zig");
const prompts = @import("clack/prompts.zig");
const worker_log = @import("worker-log.zig");
const console_output = @import("console-output.zig");
const process_argv = @import("process-argv.zig");
const IS3Credentials = storage_zig.cloud_storage.IS3Credentials;
const IStorage = storage_zig.storage.IStorage;
const createStorage = storage_zig.storage_factory.createStorage;
const ICreateStorageResult = storage_zig.storage_factory.ICreateStorageResult;
const pathJoin = storage_zig.storage_factory.pathJoin;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const IDatabaseEntry = node_api.databases_config.IDatabaseEntry;
const IDatabasesConfig = node_api.databases_config.IDatabasesConfig;
const getDatabases = node_api.databases_config.getDatabases;
const deinitDatabasesConfig = node_api.databases_config.deinitDatabasesConfig;
const createMediaFileDatabase = node_api.media_file_database.createMediaFileDatabase;
const loadSortIndexes = node_api.media_file_database.loadSortIndexes;
const createMediaDatabase = node_api.media_file_database.createDatabase;
const CURRENT_DATABASE_VERSION = merkle_tree_zig.merkle_tree.CURRENT_DATABASE_VERSION;
const loadTreeVersion = merkle_tree_zig.merkle_tree.loadTreeVersion;
const BsonDatabase = bdb.database.BsonDatabase;
const IBsonCollection = bdb.collection.IBsonCollection;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const IEncryptionKeyPem = encryption.key_utils.IEncryptionKeyPem;
const generateKeyPair = encryption.key_utils.generateKeyPair;
const exportPublicKeyToPem = encryption.key_utils.exportPublicKeyToPem;
const createPrivateKey = encryption.node_crypto.createPrivateKey;
const createPublicKey = encryption.node_crypto.createPublicKeyFromPrivateKey;
const exportPrivateKey = encryption.node_crypto.exportPrivateKey;
const getVault = vault_zig.get_vault.getVault;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const fuzzyMatch = fuzzy_match.fuzzy_match.fuzzyMatch;
const IQueueBackend = task_queue.queue_backend.IQueueBackend;
const setQueueBackend = task_queue.queue_backend.setQueueBackend;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const ITimestampProvider = utils.timestamp_provider.ITimestampProvider;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const TimestampProvider = utils.timestamp_provider.TimestampProvider;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const TestTimestampProvider = node_utils.test_timestamp_provider.TestTimestampProvider;
const WorkerPool = ziggy.worker_pool.WorkerPool;
const Timers = ziggy.timers.Timers;
const exit = node_utils.termination.exit;
const registerTerminationCallback = node_utils.termination.registerTerminationCallback;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const confirm = prompts.confirm;
const text = prompts.text;
const password = prompts.password;
const isCancel = prompts.isCancel;
const outro = prompts.outro;
const select = prompts.select;
const multiline = prompts.multiline;

//
// The number of CPUs: on Linux, every CPU /proc/stat lists, whichever of them this process may run on.
// (std.Thread.getCpuCount counts only the CPUs the process may run on, so a process pinned to one CPU would get a
// single worker.)
//
pub fn cpuCount(allocator: std.mem.Allocator, io: std.Io) !usize {
    if (builtin.os.tag != .linux) {
        return std.Thread.getCpuCount();
    }
    // (/proc/stat reports a size of 0, so it is read to its end rather than for its size.)
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/stat", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const stat = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(stat);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, stat, '\n');
    while (lines.next()) |line| {
        if (line.len > 3 and std.mem.startsWith(u8, line, "cpu") and std.ascii.isDigit(line[3])) {
            count += 1;
        }
    }
    return count;
}

//
// Gets a string field of a parsed JSON object, or null when it is missing or not a string.
//
fn jsonString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

//
// Converts the JSON of a stored S3 credentials secret to IS3Credentials.
//
fn parseS3Credentials(allocator: std.mem.Allocator, json: []const u8) !IS3Credentials {
    // The last value of a repeated key is kept.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| {
        utils.errors.recordError("SyntaxError", "JSON Parse error: {s}", .{@errorName(err)});
        return error.Thrown;
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        // `parsed.region` of null throws.
        .null => {
            utils.errors.recordError("TypeError", "null is not an object (evaluating 'parsed.region')", .{});
            return error.Thrown;
        },
        else => return .{
            .region = null,
            .accessKeyId = try allocator.dupe(u8, ""),
            .secretAccessKey = try allocator.dupe(u8, ""),
            .endpoint = null,
        },
    };
    return .{
        .region = if (jsonString(object, "region")) |region| try allocator.dupe(u8, region) else null,
        .accessKeyId = try allocator.dupe(u8, jsonString(object, "accessKeyId") orelse ""),
        .secretAccessKey = try allocator.dupe(u8, jsonString(object, "secretAccessKey") orelse ""),
        .endpoint = if (jsonString(object, "endpoint")) |endpoint| try allocator.dupe(u8, endpoint) else null,
    };
}

//
// Frees the strings of an IS3Credentials that parseS3Credentials returned.
//
pub fn deinitS3Credentials(allocator: std.mem.Allocator, credentials: IS3Credentials) void {
    if (credentials.region) |region| {
        allocator.free(region);
    }
    allocator.free(credentials.accessKeyId);
    allocator.free(credentials.secretAccessKey);
    if (credentials.endpoint) |endpoint| {
        allocator.free(endpoint);
    }
}

//
// Frees the strings of an IDatabaseEntry the caller owns.
//
pub fn deinitDatabaseEntry(allocator: std.mem.Allocator, entry: IDatabaseEntry) void {
    allocator.free(entry.name);
    allocator.free(entry.description);
    allocator.free(entry.path);
    if (entry.origin) |origin| {
        allocator.free(origin);
    }
    if (entry.s3Key) |s3Key| {
        allocator.free(s3Key);
    }
    if (entry.encryptionKey) |key| {
        allocator.free(key);
    }
    if (entry.geocodingKey) |key| {
        allocator.free(key);
    }
}

//
// True when the text is a UUID: hexadecimal digits in groups of 8, 4, 4, 4 and 12 separated by hyphens.
//
fn isUuid(value: []const u8) bool {
    if (value.len != 36) {
        return false;
    }
    for (value, 0..) |character, index| {
        if (index == 8 or index == 13 or index == 18 or index == 23) {
            if (character != '-') {
                return false;
            }
        }
        else if (!std.ascii.isHex(character)) {
            return false;
        }
    }
    return true;
}

//
// The identity to create a database with, from whatever the user typed.
//
// Whitespace goes first, because an id is read off one screen and pasted into another and usually
// brings some with it. The format is then checked here rather than left to surface later: an id with
// a character wrong creates a database that looks perfectly fine and refuses to sync, and the refusal
// arrives minutes afterwards in a background log saying the two databases are unrelated, a long way
// from the command that caused it.
//
pub fn normaliseDatabaseId(databaseId: ?[]const u8) !?[]const u8 {
    const value = databaseId orelse return null;

    // The whitespace and line terminators are removed.
    const trimmed = utils.js_string.trim(value);
    if (trimmed.len == 0) {
        return utils.errors.throwError("--database-id was given with no value. Leave it off to create a database with a new identity of its own.", .{});
    }

    if (!isUuid(trimmed)) {
        return utils.errors.throwError("\"{s}\" is not a database id. It should be a UUID, as printed by \"psi database-id --db <database>\".", .{trimmed});
    }

    return trimmed;
}

//
// How many seconds a share command (`dbs send`, `dbs receive`, `secrets send`, `secrets receive`) waits
// for the other device, from the text given to `--timeout`. Nothing given means 60 seconds. Anything that
// is not a whole number of at least 1 throws, naming the option and the value, so a typo never turns into
// an instant timeout or a wait with no end.
//
pub fn parseShareTimeoutSeconds(timeoutText: ?[]const u8) !i64 {
    const value = timeoutText orelse return 60;

    // Only digits are a whole number here: parseInt would also take a sign, and "-1" and "+5" are not accepted.
    var allDigits = value.len > 0;
    for (value) |character| {
        if (character < '0' or character > '9') {
            allDigits = false;
        }
    }

    const seconds = if (allDigits) std.fmt.parseInt(i64, value, 10) catch 0 else 0;
    if (seconds < 1) {
        return utils.errors.throwError("--timeout must be a whole number of seconds, at least 1, but \"{s}\" was given.", .{value});
    }

    return seconds;
}

//
// Reads the S3 credentials to use for a path the database list says nothing about: the `AWS_*`
// environment variables first, and the vault's `default:s3` secret when they are not set.
//
// The order matters and is not a preference. Every worker resolves such a path with
// `resolveStorageCredentials`, which reads a vault secret only when the path's entry names one and
// otherwise takes the environment variables, never consulting `default:s3`. When this read the vault
// alone, the CLI's own pre-flight and the worker doing the work looked in two different accounts for
// one path: a whole database replicated into the bucket the environment named, and `psi summary`
// against that same path then reported no database there, having gone looking in the account the
// vault names.
//
pub fn getDefaultS3Config(allocator: std.mem.Allocator, io: std.Io) !?IS3Credentials {
    const accessKeyId = process_env.getEnv("AWS_ACCESS_KEY_ID") orelse "";
    const secretAccessKey = process_env.getEnv("AWS_SECRET_ACCESS_KEY") orelse "";
    if (accessKeyId.len > 0 and secretAccessKey.len > 0) {
        const region = process_env.getEnv("AWS_REGION") orelse "";
        return .{
            .region = try allocator.dupe(u8, if (region.len > 0) region else "us-east-1"),
            .accessKeyId = try allocator.dupe(u8, accessKeyId),
            .secretAccessKey = try allocator.dupe(u8, secretAccessKey),
            .endpoint = if (process_env.getEnv("AWS_ENDPOINT_URL")) |endpoint| try allocator.dupe(u8, endpoint) else null,
        };
    }

    const vault = try getVault(getDefaultVaultType());
    const secret = try vault.get(allocator, io, "default:s3") orelse return null;
    defer {
        allocator.free(secret.name);
        allocator.free(secret.type);
        allocator.free(secret.value);
    }
    return try parseS3Credentials(allocator, secret.value);
}

//
// Resolves the Google geocoding API key from the vault when a vault key name is provided,
// or falls back to the GOOGLE_API_KEY environment variable.
// Only touches the vault when geocodingKeyName is set: call this lazily at the point
// where geocoding is actually needed.
//
pub fn resolveGeocodingApiKey(allocator: std.mem.Allocator, io: std.Io, geocodingKeyName: ?[]const u8) !?[]const u8 {
    if (geocodingKeyName != null and geocodingKeyName.?.len > 0) {
        const vault = try getVault(getDefaultVaultType());
        const geocodingSecret = try vault.get(allocator, io, geocodingKeyName.?);
        if (geocodingSecret) |secret| {
            allocator.free(secret.name);
            allocator.free(secret.type);
            return secret.value;
        }
        return null;
    }
    const googleApiKey = process_env.getEnv("GOOGLE_API_KEY") orelse {
        return null;
    };
    return try allocator.dupe(u8, utils.js_string.trim(googleApiKey));
}

//
// Validates the S3 endpoint.
//
fn validateEndpoint(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    if (value) |endpoint| {
        if (endpoint.len > 0 and !std.mem.startsWith(u8, endpoint, "http://") and !std.mem.startsWith(u8, endpoint, "https://")) {
            return "Endpoint must start with http:// or https://";
        }
    }
    return null;
}

//
// Validates the S3 region.
//
fn validateRegion(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    const region = value orelse return "Region is required";
    if (utils.js_string.trim(region).len == 0) {
        return "Region is required";
    }
    return null;
}

//
// Validates the S3 access key id.
//
fn validateAccessKeyId(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    const accessKeyId = value orelse return "Access Key ID is required";
    if (utils.js_string.trim(accessKeyId).len == 0) {
        return "Access Key ID is required";
    }
    return null;
}

//
// Validates the S3 secret access key.
//
fn validateSecretAccessKey(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    const secretAccessKey = value orelse return "Secret Access Key is required";
    if (utils.js_string.trim(secretAccessKey).len == 0) {
        return "Secret Access Key is required";
    }
    return null;
}

//
// The JSON form of stored S3 credentials (JSON.stringify(credentials): the endpoint only when set).
//
const IStoredS3Credentials = struct {
    // The region.
    region: []const u8,

    // The access key id.
    accessKeyId: []const u8,

    // The secret access key.
    secretAccessKey: []const u8,

    // The endpoint, omitted when not set.
    endpoint: ?[]const u8 = null,
};

//
// Prompts the user to configure S3 credentials and stores them in the vault as a named secret.
// Returns the configured credentials, or undefined if AWS env vars are already set.
//
pub fn configureS3IfNeeded(allocator: std.mem.Allocator, io: std.Io, log: ILog, nonInteractive: bool) !?IS3Credentials {
    const accessKeyIdEnv = node_utils.process_env.getEnv("AWS_ACCESS_KEY_ID") orelse "";
    const secretAccessKeyEnv = node_utils.process_env.getEnv("AWS_SECRET_ACCESS_KEY") orelse "";
    if (accessKeyIdEnv.len > 0 and secretAccessKeyEnv.len > 0) {
        return null;
    }

    const existing = try getDefaultS3Config(allocator, io);
    if (existing) |credentials| {
        return credentials;
    }

    if (nonInteractive) {
        const message = try pc.red(allocator, "\u{2717} S3 credentials are required. Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY environment variables, or run interactively to configure credentials.");
        defer allocator.free(message);
        log.err(message);
        exit(io, allocator, log, 1);
    }

    const noCredentials = try pc.yellow(allocator, "\nNo S3 credentials found.");
    defer allocator.free(noCredentials);
    log.info(noCredentials);
    const shouldConfigure = try confirm(allocator, io, .{
        .message = "Would you like to configure S3 credentials now?",
        .initialValue = true,
    });

    if (isCancel(shouldConfigure) or !shouldConfigure.value) {
        const message = try pc.red(allocator, "S3 credentials are required.");
        defer allocator.free(message);
        log.err(message);
        exit(io, allocator, log, 1);
    }

    const keychainNotice = try pc.cyan(allocator, "Your credentials will be stored securely in your OS keychain as 'default:s3'.");
    defer allocator.free(keychainNotice);
    log.info(keychainNotice);

    const endpoint = try text(allocator, io, .{
        .message = "S3 Endpoint URL (leave empty for AWS S3):",
        .placeholder = "https://nyc3.digitaloceanspaces.com",
        .validate = .{ .context = null, .function = validateEndpoint },
    });

    if (isCancel(endpoint)) {
        exit(io, allocator, log, 0);
    }

    const region = try text(allocator, io, .{
        .message = "Region:",
        .initialValue = "us-east-1",
        .validate = .{ .context = null, .function = validateRegion },
    });

    if (isCancel(region)) {
        exit(io, allocator, log, 0);
    }

    const accessKeyId = try text(allocator, io, .{
        .message = "Access Key ID:",
        .validate = .{ .context = null, .function = validateAccessKeyId },
    });

    if (isCancel(accessKeyId)) {
        exit(io, allocator, log, 0);
    }

    const secretAccessKey = try password(allocator, io, .{
        .message = "Secret Access Key:",
        .validate = .{ .context = null, .function = validateSecretAccessKey },
    });

    if (isCancel(secretAccessKey)) {
        exit(io, allocator, log, 0);
    }

    var credentials: IS3Credentials = .{
        .region = utils.js_string.trim(region.value),
        .accessKeyId = utils.js_string.trim(accessKeyId.value),
        .secretAccessKey = utils.js_string.trim(secretAccessKey.value.?),
        .endpoint = null,
    };

    const endpointStr = utils.js_string.trim(endpoint.value);
    if (endpointStr.len > 0) {
        credentials.endpoint = endpointStr;
    }

    const vault = try getVault(getDefaultVaultType());
    const stored: IStoredS3Credentials = .{
        .region = credentials.region.?,
        .accessKeyId = credentials.accessKeyId,
        .secretAccessKey = credentials.secretAccessKey,
        .endpoint = credentials.endpoint,
    };
    const storedJson = try std.json.Stringify.valueAlloc(allocator, stored, .{ .emit_null_optional_fields = false });
    defer allocator.free(storedJson);
    try vault.set(allocator, io, .{
        .name = "default:s3",
        .type = "s3-credentials",
        .value = storedJson,
    });

    return credentials;
}

//
// Lists vault key names for all encryption keys stored in the vault.
// The names and the list holding them are allocated with allocator, so the caller owns them and frees them.
//
pub fn getAvailableKeys(allocator: std.mem.Allocator, io: std.Io) ![]const []const u8 {
    const vault = try getVault(getDefaultVaultType());
    const secrets = try vault.list(allocator, io);
    defer {
        for (secrets) |secret| {
            allocator.free(secret.name);
            allocator.free(secret.type);
            allocator.free(secret.value);
        }
        allocator.free(secrets);
    }
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| {
            allocator.free(name);
        }
        names.deinit(allocator);
    }
    for (secrets) |secret| {
        if (std.mem.eql(u8, secret.type, "encryption-key")) {
            try names.append(allocator, try allocator.dupe(u8, secret.name));
        }
    }
    return names.toOwnedSlice(allocator);
}

//
// Prompts the user to pick an encryption key from those stored in the vault.
//
pub fn selectEncryptionKey(allocator: std.mem.Allocator, io: std.Io, log: ILog, message: []const u8) ![]const u8 {
    const keyNames = try getAvailableKeys(allocator, io);
    defer {
        for (keyNames) |keyName| {
            allocator.free(keyName);
        }
        allocator.free(keyNames);
    }

    if (keyNames.len == 0) {
        const noKeys = try pc.red(allocator, "\u{2717} No encryption keys found.\n  Use \"psi secrets add\" to add a key or \"psi secrets import\" to import an existing key file.");
        defer allocator.free(noKeys);
        try outro(io, noKeys, .{});
        exit(io, allocator, log, 1);
    }

    var options: std.ArrayList(prompts.Option) = .empty;
    defer options.deinit(allocator);
    for (keyNames) |name| {
        try options.append(allocator, .{
            .value = name,
            .label = name,
        });
    }
    const selectedKey = try select(allocator, io, .{
        .message = message,
        .options = options.items,
    });

    if (isCancel(selectedKey)) {
        exit(io, allocator, log, 1);
    }
    defer allocator.free(selectedKey.value);

    return try allocator.dupe(u8, selectedKey.value);
}

//
// Result of encryption prompting.
//
pub const IEncryptionPromptResult = struct {
    // Vault key name (e.g. "my-photos").
    keyName: ?[]const u8 = null,

    // True when a new key pair should be generated and stored in the vault.
    generateKey: ?bool = null,
};

//
// Validates the name of a new encryption key.
//
fn validateKeyName(context: ?*anyopaque, value: ?[]const u8) ?[]const u8 {
    _ = context;
    const keyName = value orelse return "Key name is required";
    if (utils.js_string.trim(keyName).len == 0) {
        return "Key name is required";
    }
    for (keyName) |character| {
        const allowed = std.ascii.isAlphanumeric(character) or character == '.' or character == '_' or character == '-';
        if (!allowed) {
            return "Key name can only contain letters, numbers, dots, hyphens, and underscores";
        }
    }
    return null;
}

//
// Generates a new RSA-4096 key pair and returns the private key as PKCS#8 PEM.
//
fn generatePrivateKeyPem(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    const keyPair = try generateKeyPair(allocator, io);
    defer keyPair.deinit(allocator);
    return exportPrivateKey(allocator, keyPair.privateKey, .pem);
}

//
// Prompts for encryption settings. Either selects an existing vault key or
// generates a new RSA-4096 key pair and stores it in the vault.
//
pub fn promptForEncryption(allocator: std.mem.Allocator, io: std.Io, log: ILog, message: []const u8) !IEncryptionPromptResult {
    const wantEncryption = try confirm(allocator, io, .{
        .message = message,
        .initialValue = false,
    });

    if (isCancel(wantEncryption)) {
        exit(io, allocator, log, 1);
    }

    if (!wantEncryption.value) {
        return .{};
    }

    const encryptionWarning = try pc.yellow(allocator, "\n\u{26A0}\u{FE0F} To encrypt your database you need a private key that you will have to keep safe and not lose\n   (otherwise you'll lose access to your encrypted database)");
    defer allocator.free(encryptionWarning);
    log.info(encryptionWarning);

    // Ask how they want to handle the key
    const keyChoice = try select(allocator, io, .{
        .message = "How would you like to handle the encryption key?",
        .options = &.{
            .{ .value = "existing", .label = "Use an existing key" },
            .{ .value = "generate", .label = "Generate a new key" },
        },
    });

    if (isCancel(keyChoice)) {
        exit(io, allocator, log, 1);
    }
    defer allocator.free(keyChoice.value);

    if (std.mem.eql(u8, keyChoice.value, "existing")) {
        const selectedKey = try selectEncryptionKey(allocator, io, log, "Select an encryption key:");
        return .{ .keyName = selectedKey, .generateKey = false };
    }
    else if (std.mem.eql(u8, keyChoice.value, "generate")) {
        const keyNameInput = try text(allocator, io, .{
            .message = "Enter a name for the new encryption key:",
            .placeholder = "my-photos",
            .initialValue = "my-photos",
            .validate = .{ .context = null, .function = validateKeyName },
        });

        if (isCancel(keyNameInput)) {
            exit(io, allocator, log, 1);
        }

        const keyName = utils.js_string.trim(keyNameInput.value);
        const privateKeyPem = try generatePrivateKeyPem(allocator, io);
        defer allocator.free(privateKeyPem);

        const vault = try getVault(getDefaultVaultType());
        try vault.set(allocator, io, .{
            .name = keyName,
            .type = "encryption-key",
            .value = privateKeyPem,
        });

        const storedNotice = try std.fmt.allocPrint(allocator, "\u{2713} Encryption key \"{s}\" stored.", .{keyName});
        defer allocator.free(storedNotice);
        const greenNotice = try pc.green(allocator, storedNotice);
        defer allocator.free(greenNotice);
        log.info(greenNotice);

        return .{ .keyName = keyName, .generateKey = true };
    }

    return .{};
}

//
// Resolves a comma-separated list of vault key names to PEM key pairs for use in storage descriptors.
// Returns an empty array if no key names are provided.
//
pub fn resolveKeyPems(allocator: std.mem.Allocator, io: std.Io, keyNames: ?[]const u8) ![]const IEncryptionKeyPem {
    const names_text = keyNames orelse return &.{};
    if (names_text.len == 0) {
        return &.{};
    }
    var pairs: std.ArrayList(IEncryptionKeyPem) = .empty;
    var name_iterator = std.mem.splitScalar(u8, names_text, ',');
    while (name_iterator.next()) |untrimmed| {
        const name = utils.js_string.trim(untrimmed);
        if (name.len == 0) {
            continue;
        }
        const pair = try loadKeyPairFromVault(allocator, io, name);
        if (pair) |keyPair| {
            try pairs.append(allocator, keyPair);
        }
    }
    return pairs.toOwnedSlice(allocator);
}

//
// Loads a PEM key pair from the vault for the given key name.
// Returns the pair or undefined if not found.
//
fn loadKeyPairFromVault(allocator: std.mem.Allocator, io: std.Io, keyName: []const u8) !?IEncryptionKeyPem {
    const vault = try getVault(getDefaultVaultType());
    const secret = try vault.get(allocator, io, keyName) orelse return null;
    if (!std.mem.eql(u8, secret.type, "encryption-key")) {
        allocator.free(secret.name);
        allocator.free(secret.type);
        allocator.free(secret.value);
        return null;
    }
    allocator.free(secret.name);
    allocator.free(secret.type);
    const privateKeyPem = secret.value;
    errdefer allocator.free(privateKeyPem);
    const privateKeyObj = try createPrivateKey(allocator, privateKeyPem);
    defer privateKeyObj.destroy(allocator);
    const publicKeyPem = try exportPublicKeyToPem(allocator, createPublicKey(privateKeyObj));
    return .{ .privateKeyPem = privateKeyPem, .publicKeyPem = publicKeyPem };
}

//
// Builds an IEncryptionKeyPem from a private key PEM string and stores it in the vault.
//
fn buildAndStoreKeyPem(allocator: std.mem.Allocator, io: std.Io, keyName: []const u8, privateKeyPem: []const u8) !IEncryptionKeyPem {
    const vault = try getVault(getDefaultVaultType());
    try vault.set(allocator, io, .{ .name = keyName, .type = "encryption-key", .value = privateKeyPem });
    const privateKeyObj = try createPrivateKey(allocator, privateKeyPem);
    defer privateKeyObj.destroy(allocator);
    const publicKeyPem = try exportPublicKeyToPem(allocator, createPublicKey(privateKeyObj));
    return .{ .privateKeyPem = privateKeyPem, .publicKeyPem = publicKeyPem };
}

//
// Reads a PEM file (`fs.readFile(path, 'utf-8')`).
//
fn readPemFile(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) ![]const u8 {
    return node_utils.node_fs.readFile(allocator, io, filePath);
}

//
// Interactively prompts the user to add a missing encryption key (paste PEM or import from file).
// Returns undefined when non-interactive or cancelled.
//
pub fn promptToAddKey(allocator: std.mem.Allocator, io: std.Io, keyName: []const u8, nonInteractive: bool) !?IEncryptionKeyPem {
    if (nonInteractive) {
        return null;
    }

    const addKeyMessage = try std.fmt.allocPrint(allocator, "Encryption key \"{s}\" was not found. How would you like to add it?", .{keyName});
    defer allocator.free(addKeyMessage);
    const choice = try select(allocator, io, .{
        .message = addKeyMessage,
        .options = &.{
            .{ .value = "paste", .label = "Paste PEM" },
            .{ .value = "import", .label = "Import from file" },
            .{ .value = "cancel", .label = "Cancel" },
        },
    });

    if (isCancel(choice) or std.mem.eql(u8, choice.value, "cancel")) {
        return null;
    }
    defer allocator.free(choice.value);

    if (std.mem.eql(u8, choice.value, "paste")) {
        const pem = try multiline(allocator, io, .{ .message = "Paste the private key PEM:" });
        if (isCancel(pem)) {
            return null;
        }
        return try buildAndStoreKeyPem(allocator, io, keyName, pem.value);
    }

    if (std.mem.eql(u8, choice.value, "import")) {
        const filePath = try text(allocator, io, .{ .message = "Enter the path to the PEM file:" });
        if (isCancel(filePath)) {
            return null;
        }
        defer allocator.free(filePath.value);
        const pem = try readPemFile(allocator, io, utils.js_string.trim(filePath.value));
        return try buildAndStoreKeyPem(allocator, io, keyName, pem);
    }

    return null;
}

//
// Interactively prompts the user to generate a new key, paste a PEM, or import from file.
// Returns undefined when non-interactive or cancelled.
//
pub fn promptToGenerateOrAddKey(allocator: std.mem.Allocator, io: std.Io, keyName: []const u8, nonInteractive: bool) !?IEncryptionKeyPem {
    if (nonInteractive) {
        return null;
    }

    const addKeyMessage = try std.fmt.allocPrint(allocator, "Encryption key \"{s}\" was not found. How would you like to add it?", .{keyName});
    defer allocator.free(addKeyMessage);
    const choice = try select(allocator, io, .{
        .message = addKeyMessage,
        .options = &.{
            .{ .value = "generate", .label = "Generate a new key" },
            .{ .value = "paste", .label = "Paste PEM" },
            .{ .value = "import", .label = "Import from file" },
            .{ .value = "cancel", .label = "Cancel" },
        },
    });

    if (isCancel(choice) or std.mem.eql(u8, choice.value, "cancel")) {
        return null;
    }
    defer allocator.free(choice.value);

    if (std.mem.eql(u8, choice.value, "generate")) {
        const privateKeyPem = try generatePrivateKeyPem(allocator, io);
        return try buildAndStoreKeyPem(allocator, io, keyName, privateKeyPem);
    }

    if (std.mem.eql(u8, choice.value, "paste")) {
        const pem = try multiline(allocator, io, .{ .message = "Paste the private key PEM:" });
        if (isCancel(pem)) {
            return null;
        }
        return try buildAndStoreKeyPem(allocator, io, keyName, pem.value);
    }

    if (std.mem.eql(u8, choice.value, "import")) {
        const filePath = try text(allocator, io, .{ .message = "Enter the path to the PEM file:" });
        if (isCancel(filePath)) {
            return null;
        }
        defer allocator.free(filePath.value);
        const pem = try readPemFile(allocator, io, utils.js_string.trim(filePath.value));
        return try buildAndStoreKeyPem(allocator, io, keyName, pem);
    }

    return null;
}

//
// Resolves key PEMs by name. When the key is not found in the vault and a
// name was provided, the user is prompted to add the key (or generate one
// when canGenerate is true). Returns the resolved or newly-added key pems,
// or an empty array when the user cancels or non-interactive mode is active.
//
pub fn resolveKeyPemsWithPrompt(
    allocator: std.mem.Allocator,
    io: std.Io,
    keyName: ?[]const u8,
    nonInteractive: bool,
    canGenerate: bool,
) ![]const IEncryptionKeyPem {
    const keyPems = try resolveKeyPems(allocator, io, keyName);
    const name = keyName orelse return keyPems;
    if (keyPems.len > 0 or name.len == 0) {
        return keyPems;
    }
    const newPair = if (canGenerate)
        try promptToGenerateOrAddKey(allocator, io, name, nonInteractive)
    else
        try promptToAddKey(allocator, io, name, nonInteractive);
    const pair = newPair orelse return &.{};
    const result = try allocator.alloc(IEncryptionKeyPem, 1);
    result[0] = pair;
    return result;
}

//
// Secrets resolved from a database entry in databases.json.
//
pub const IResolvedDatabaseSecrets = struct {
    // S3 credentials resolved from the linked shared secret.
    s3Config: ?IS3Credentials = null,

    // Vault key name for the encryption key pair linked to this database entry.
    encryptionKeyName: ?[]const u8 = null,

    // Vault key name for the Google geocoding API key linked to this database entry.
    geocodingKeyName: ?[]const u8 = null,
};

//
// Resolves a --db value to a database entry from databases.json.
// Tries exact path match first, then case-insensitive name match.
// Returns null if no match is found (not an error - the value is treated as a raw path). The entry and
// its strings are copied into allocator, so the caller owns them and frees them with deinitDatabaseEntry.
// Errors if multiple entries match by name (ambiguous).
//
pub fn resolveDatabaseEntry(allocator: std.mem.Allocator, io: std.Io, log: ILog, dbValue: []const u8) !?IDatabaseEntry {
    const databases = try getDatabases(allocator, io);
    var databasesConfig: IDatabasesConfig = .{ .databases = databases };
    defer deinitDatabasesConfig(allocator, &databasesConfig);

    // Try exact path match first.
    var matched: ?IDatabaseEntry = null;
    for (databases) |dbEntry| {
        if (std.mem.eql(u8, dbEntry.path, dbValue)) {
            matched = dbEntry;
            break;
        }
    }

    // Try case-insensitive name match.
    if (matched == null) {
        var nameMatches: std.ArrayList(IDatabaseEntry) = .empty;
        defer nameMatches.deinit(allocator);
        for (databases) |dbEntry| {
            if (std.ascii.eqlIgnoreCase(dbEntry.name, dbValue)) {
                try nameMatches.append(allocator, dbEntry);
            }
        }

        if (nameMatches.items.len == 0) {
            return null;
        }

        if (nameMatches.items.len > 1) {
            const ambiguous = try std.fmt.allocPrint(allocator, "\u{2717} Ambiguous database name \"{s}\" \u{2014} matches {d} entries:", .{ dbValue, nameMatches.items.len });
            defer allocator.free(ambiguous);
            const redAmbiguous = try pc.red(allocator, ambiguous);
            defer allocator.free(redAmbiguous);
            log.err(redAmbiguous);
            for (nameMatches.items) |match| {
                const matchLine = try std.fmt.allocPrint(allocator, "  \u{2022} {s} \u{2192} {s}", .{ match.name, match.path });
                defer allocator.free(matchLine);
                log.err(matchLine);
            }
            exit(io, allocator, log, 1);
        }

        matched = nameMatches.items[0];
    }

    const found = matched.?;
    var owned: IDatabaseEntry = undefined;
    owned.name = try allocator.dupe(u8, found.name);
    errdefer allocator.free(owned.name);
    owned.description = try allocator.dupe(u8, found.description);
    errdefer allocator.free(owned.description);
    owned.path = try allocator.dupe(u8, found.path);
    errdefer allocator.free(owned.path);
    owned.origin = if (found.origin) |origin| try allocator.dupe(u8, origin) else null;
    errdefer {
        if (owned.origin) |origin| {
            allocator.free(origin);
        }
    }
    owned.s3Key = if (found.s3Key) |s3Key| try allocator.dupe(u8, s3Key) else null;
    errdefer {
        if (owned.s3Key) |s3Key| {
            allocator.free(s3Key);
        }
    }
    owned.encryptionKey = if (found.encryptionKey) |key| try allocator.dupe(u8, key) else null;
    errdefer {
        if (owned.encryptionKey) |key| {
            allocator.free(key);
        }
    }
    owned.geocodingKey = if (found.geocodingKey) |key| try allocator.dupe(u8, key) else null;
    errdefer {
        if (owned.geocodingKey) |key| {
            allocator.free(key);
        }
    }
    return owned;
}

//
// Returns registered database names whose edit distance from dbValue is within
// the fuzzy threshold. Used to suggest alternatives in "No database found" errors.
// The names and the list holding them are allocated with allocator, so the caller owns them and frees them.
//
pub fn findSimilarDatabaseNames(allocator: std.mem.Allocator, io: std.Io, dbValue: []const u8) ![]const []const u8 {
    const databases = try getDatabases(allocator, io);
    var databasesConfig: IDatabasesConfig = .{ .databases = databases };
    defer deinitDatabasesConfig(allocator, &databasesConfig);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    for (databases) |dbEntry| {
        try names.append(allocator, dbEntry.name);
    }
    // fuzzyMatch's result refers to the database names, which the config above frees, so the matches
    // are copied into their own strings before they are returned.
    const matches = try fuzzyMatch(allocator, dbValue, names.items);
    defer allocator.free(matches);
    var owned: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (owned.items) |ownedName| {
            allocator.free(ownedName);
        }
        owned.deinit(allocator);
    }
    for (matches) |match| {
        try owned.append(allocator, try allocator.dupe(u8, match));
    }
    return owned.toOwnedSlice(allocator);
}

//
// Returns vault secret names whose edit distance from secretName is within the
// fuzzy threshold. When type is provided only secrets of that type are considered.
// Used to suggest alternatives in "No secret found" errors.
// The names and the list holding them are allocated with allocator, so the caller owns them and frees them.
//
pub fn findSimilarSecretNames(allocator: std.mem.Allocator, io: std.Io, secretName: []const u8, @"type": ?[]const u8) ![]const []const u8 {
    const vault = try getVault(getDefaultVaultType());
    const secrets = try vault.list(allocator, io);
    defer {
        for (secrets) |secret| {
            allocator.free(secret.name);
            allocator.free(secret.type);
            allocator.free(secret.value);
        }
        allocator.free(secrets);
    }
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);
    for (secrets) |secret| {
        if (@"type") |secretType| {
            if (!std.mem.eql(u8, secret.type, secretType)) {
                continue;
            }
        }
        try names.append(allocator, secret.name);
    }
    const matches = try fuzzyMatch(allocator, secretName, names.items);
    defer allocator.free(matches);
    var owned: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (owned.items) |ownedName| {
            allocator.free(ownedName);
        }
        owned.deinit(allocator);
    }
    for (matches) |match| {
        try owned.append(allocator, try allocator.dupe(u8, match));
    }
    return owned.toOwnedSlice(allocator);
}

//
// Returns encryption-key secret names whose edit distance from keyName is within
// the fuzzy threshold. Thin wrapper around findSimilarSecretNames with type='encryption-key'.
//
pub fn findSimilarKeyNames(allocator: std.mem.Allocator, io: std.Io, keyName: []const u8) ![]const []const u8 {
    return findSimilarSecretNames(allocator, io, keyName, "encryption-key");
}

//
// Resolves vault secrets linked to a database entry.
// S3 credentials are only fetched when the entry path uses the s3: scheme.
// Encryption and geocoding key names are returned without vault access - the
// caller fetches them lazily when the secret is actually needed.
//
pub fn resolveSecretsFromEntry(allocator: std.mem.Allocator, io: std.Io, entry: IDatabaseEntry) !IResolvedDatabaseSecrets {
    var result: IResolvedDatabaseSecrets = .{};

    if (entry.s3Key != null and entry.s3Key.?.len > 0 and std.mem.startsWith(u8, entry.path, "s3:")) {
        const vault = try getVault(getDefaultVaultType());
        const s3Secret = try vault.get(allocator, io, entry.s3Key.?);
        if (s3Secret) |secret| {
            defer {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            result.s3Config = try parseS3Credentials(allocator, secret.value);
        }
    }

    if (entry.encryptionKey != null and entry.encryptionKey.?.len > 0) {
        result.encryptionKeyName = entry.encryptionKey;
    }

    if (entry.geocodingKey != null and entry.geocodingKey.?.len > 0) {
        result.geocodingKeyName = entry.geocodingKey;
    }

    return result;
}

//
// Common options interface that all commands should extend
//
pub const IBaseCommandOptions = struct {
    //
    // Database directory path.
    //
    db: ?[]const u8 = null,

    //
    // Name of the encryption key stored in the vault (e.g. "my-photos").
    //
    key: ?[]const u8 = null,

    //
    // Enables verbose logging.
    //
    verbose: ?bool = null,

    //
    // Enables tool output logging.
    //
    tools: ?bool = null,

    //
    // Non-interactive mode - use defaults and command line arguments.
    //
    yes: ?bool = null,

    //
    // Set the current working directory for directory selection prompts.
    //
    cwd: ?[]const u8 = null,

    //
    // Session identifier for write lock tracking.
    //
    sessionId: ?[]const u8 = null,

    //
    // Number of worker threads to use for parallel processing.
    // Defaults to the number of CPU cores.
    // Supported by commands that use the task queue (e.g., verify, check).
    // (Held as text, because that is what the command line gives.)
    //
    workers: ?[]const u8 = null,

    //
    // Task timeout in milliseconds.
    // Supported by commands that use the task queue (e.g., verify).
    // With no value here, a task has no timeout.
    // (Held as text, because that is what the command line gives.)
    //
    timeout: ?[]const u8 = null,
};

//
// Options for creating a new database (the base options are in `base`).
//
pub const ICreateCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Generates the encryption key if it doesn't exist and saves it to the key file.
    // But only if the key file doesn't exist.
    //
    generateKey: ?bool = null,

    //
    // The identity to give the new database, instead of a fresh one.
    //
    // Two databases can only sync when they share this identity, so passing the identity of an
    // existing database creates an empty one that is already related to it. That is how a device
    // with a full library gets a remote to sync into without copying anything up front: the empty
    // remote is made here, named as the device's origin, and the ordinary sync fills it.
    //
    databaseId: ?[]const u8 = null,
};

//
// Common dependencies injected into CLI commands.
//
pub const ICommandContext = struct {
    // Generates unique identifiers.
    uuidGenerator: IUuidGenerator,

    // Provides the current time.
    timestampProvider: ITimestampProvider,

    // Identifies the command session.
    sessionId: []const u8,

    // The temporary directory of the command session.
    sessionTempDir: []const u8,

    // The worker pool that runs background tasks.
    workerPool: IQueueBackend,

    // Runs the ImageMagick and FFmpeg built into the program, in its process.
    toolRunner: InProcessRunner,
};

//
// Converts the text of a numeric option to a number (NaN when the text is not a number).
//
pub fn jsNumber(textValue: []const u8) f64 {
    return utils.js_number.stringToNumber(textValue);
}

//
// How many child tasks one task may have running at once.
//
// Ten, because a desktop machine has cores and a fast disk to spare, and whatever queued the work is
// usually what the user is waiting on. It is not the size of the worker pool: it is how much of that
// pool one task may fill, so a second import, a sync, or anything the user does still gets a worker.
//
const MAX_CONCURRENT_CHILD_TASKS = 10;

//
// Registers the media source builders the CLI serves on the task's thread. The CLI has no native app, so it serves folders only.
//
fn registerMediaSources(_: ziggy.task_runner.TaskServices) anyerror!void {
    try node_api.media_source_registry.registerFolderMediaSourceBuilder();
}

//
// The task types the workers run: every task handler of the application. Each task that runs ImageMagick or FFmpeg makes the tools
// built into the program on its own thread, and each registers the media sources it serves on its thread first.
//
const task_types = blk: {
    const entries = [_]ziggy.task_runner.TaskHandlerEntry{
    // Does nothing but take a while, so the job manager can be driven from the developer section of the sidebar without staging a
    // database first.
    .{ .name = "verify-file", .handler = node_api.verify_worker.verifyFileHandler },
    .{ .name = "load-assets", .handler = node_api.load_assets_worker.loadAssetsHandler },
    .{ .name = "prefetch-database", .handler = node_api.prefetch_database_worker.prefetchDatabaseHandler },
    .{ .name = "sync-database", .handler = node_api.sync_database_worker.syncDatabaseHandler },
    .{ .name = "replicate-database", .handler = node_api.replicate_database_worker.replicateDatabaseHandler },
    .{ .name = "save-asset", .handler = node_api.save_asset_worker.saveAssetHandler },
    .{ .name = "save-assets-batch", .handler = node_api.save_assets_batch_worker.saveAssetsBatchHandler },
    .{ .name = "create-database", .handler = node_api.create_database_worker.createDatabaseHandler },
    .{ .name = "create-default-database", .handler = node_api.create_default_database_worker.createDefaultDatabaseHandler },
    .{ .name = "import-assets", .handler = node_api.import_assets_worker.importAssetsHandler },
    .{ .name = "get-database-summary", .handler = node_api.get_database_summary_worker.getDatabaseSummaryHandler },
    .{ .name = "get-import-record", .handler = node_api.get_import_record_worker.getImportRecordHandler },
    .{ .name = "set-database-origin", .handler = node_api.set_database_origin_worker.setDatabaseOriginHandler },
    .{ .name = "move-assets", .handler = node_api.move_assets_worker.moveAssetsHandler },
    .{ .name = "receive-share", .handler = node_api.lan_share_worker.receiveShareHandler },
    .{ .name = "find-receiver", .handler = node_api.lan_share_worker.findReceiverHandler },
    .{ .name = "send-payload", .handler = node_api.lan_share_worker.sendPayloadHandler },
    .{ .name = "check-database-exists", .handler = node_api.check_database_exists_worker.checkDatabaseExistsHandler },
    .{ .name = "evict-originals", .handler = node_api.evict_originals_worker.evictOriginalsHandler },
    .{ .name = "cleanup-sources", .handler = node_api.cleanup_sources_worker.cleanupSourcesHandler },
    .{ .name = "consolidate-database", .handler = node_api.consolidate_database_worker.consolidateDatabaseHandler },
    .{ .name = "reset-app-storage", .handler = node_api.reset_app_storage_worker.resetAppStorageHandler },
    .{ .name = "check-file", .handler = node_api.check_worker.checkFileHandler },
    .{ .name = "upload-asset", .handler = node_api.upload_asset_worker.uploadAssetHandler },
    .{ .name = "hash-file", .handler = node_api.hash_file_worker.hashFileHandler },
    };
    var wrapped: [entries.len]ziggy.task_runner.TaskHandlerEntry = undefined;
    for (entries, 0..) |entry, index| {
        wrapped[index] = .{
            .name = entry.name,
            .handler = node_api.media_source_registry.withMediaSources(registerMediaSources, entry.handler),
            .kind = entry.kind,
        };
    }
    break :blk wrapped;
};

//
// Converts the --workers value, or the CPU count, to the most workers the pool may start. The value is a JavaScript number, and the
// TypeScript pool started a worker while the number of workers was below it, so a fraction is rounded up. NaN, the infinities and
// anything below 1 allow no worker, and a value past the largest u32 is that largest u32.
//
pub fn maxWorkers(value: f64) u32 {
    if (std.math.isNan(value) or std.math.isInf(value) or value < 1) {
        return 0;
    }
    const rounded = @ceil(value);
    if (rounded >= @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
        return std.math.maxInt(u32);
    }
    return @intFromFloat(rounded);
}

//
// The completion callback initContext registers: with verbose logging on, writes `Task <id> failed: <error name>: <error message>`
// for a task that failed, so a command that runs many tasks says which failed and why.
//
pub fn writeFailedTaskLine(context: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, timers: Timers, log: ILog, result: task_queue.types.ITaskResult) anyerror!void {
    _ = context;
    _ = io;
    _ = timers;
    if (result.status != .Failed) {
        return;
    }
    if (!log.verboseEnabled()) {
        return;
    }
    const line = try std.fmt.allocPrint(allocator, "Task {s} failed: {s}: {s}", .{
        result.taskId,
        if (result.@"error") |failure| failure.name else "Error",
        result.errorMessage orelse "",
    });
    defer allocator.free(line);
    console_output.writeOutputLine(line);
}

//
// The state of the termination callback registered by initContext.
//
const ICleanupContext = struct {
    // The worker pool to shut down.
    workerPool: *WorkerPool,

    // The session temporary directory to delete on success.
    sessionTempDir: []const u8,
};

//
// Termination callback: shuts down the worker pool, then deletes the session temporary directory on
// success or reports that it was retained on failure.
//
fn cleanupOnTermination(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, exitCode: u8) anyerror!void {
    const cleanup: *ICleanupContext = @ptrCast(@alignCast(context.?));
    defer allocator.destroy(cleanup);
    cleanup.workerPool.stopWorkers(io, allocator);
    if (exitCode == 0) {
        // Successful exit - clean up temp directory
        std.Io.Dir.cwd().deleteTree(io, cleanup.sessionTempDir) catch |err| {
            const message = try std.fmt.allocPrint(allocator, "Failed to clean up temporary directory {s}", .{cleanup.sessionTempDir});
            defer allocator.free(message);
            log.exception(message, err);
            return;
        };
        const message = try std.fmt.allocPrint(allocator, "Cleaned up temporary directory \"{s}\"", .{cleanup.sessionTempDir});
        defer allocator.free(message);
        log.verbose(message);
    }
    else {
        // Error exit - retain temp directory for inspection
        const message = try std.fmt.allocPrint(allocator, "Temporary files retained for inspection: {s}", .{cleanup.sessionTempDir});
        defer allocator.free(message);
        log.info(message);
    }
}

//
// Wraps a command function to inject common dependencies.
// The caller (index.zig) calls initContext with the parsed options and then calls the command with the returned context.
// Everything is allocated with the allocator, which must live until the process exits.
// mediaTools is the ImageMagick and FFmpeg built into the program, which must also live until the process exits.
//
//
// Frees the shared hash caches a worker thread loaded, before its thread allocator ends.
//
fn forgetWorkerThreadHashCaches(allocator: std.mem.Allocator) void {
    node_api.hash_cache.forgetSharedHashCaches(allocator);
}

pub fn initContext(allocator: std.mem.Allocator, io: std.Io, log: ILog, mediaTools: *media_tools.MediaTools, options: IBaseCommandOptions) !ICommandContext {
    // The S3 library and Winsock start once, here on the main thread, before any worker does, so no lock guards their start.
    storage_zig.s3_client.startLibrary();
    lan_share_network.socket.startSockets();

    // Test providers are automatically configured when NODE_ENV === "testing"
    const isTesting = std.mem.eql(u8, node_utils.process_env.getEnv("NODE_ENV") orelse "", "testing");
    var uuidGenerator: IUuidGenerator = undefined;
    if (isTesting) {
        const generator = try allocator.create(TestUuidGenerator);
        generator.* = try TestUuidGenerator.init(allocator);
        uuidGenerator = generator.uuidGenerator();
    }
    else {
        const generator = try allocator.create(RandomUuidGenerator);
        generator.* = .{};
        uuidGenerator = generator.uuidGenerator();
    }
    var timestampProvider: ITimestampProvider = undefined;
    if (isTesting) {
        const provider = try allocator.create(TestTimestampProvider);
        provider.* = .{};
        timestampProvider = provider.timestampProvider();
    }
    else {
        const provider = try allocator.create(TimestampProvider);
        provider.* = .{};
        timestampProvider = provider.timestampProvider();
    }
    const sessionId = if (options.sessionId != null and options.sessionId.?.len > 0) options.sessionId.? else try uuidGenerator.generate(allocator, io);

    // Create a session temporary directory for this command execution
    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    const sessionTempDir = try node_utils.path.join(allocator, &.{ processTmpDir, "photosphere", sessionId });
    try std.Io.Dir.cwd().createDirPath(io, sessionTempDir);
    const createdMessage = try std.fmt.allocPrint(allocator, "Created temporary directory for command session: \"{s}\"", .{sessionTempDir});
    defer allocator.free(createdMessage);
    log.verbose(createdMessage);

    // Worker pool defaults to number of CPUs if not specified
    //
    // TODO: the import-assets task waits for its child tasks in the same pool, so with one worker (--workers 1, or a
    // machine with one CPU) the only worker waits on tasks nothing is left to run and the import never ends.
    const workers: f64 = if (options.workers) |workersText| jsNumber(workersText) else @floatFromInt(try cpuCount(allocator, io));
    // A task with no timeout runs to completion. A long import outlives any fixed limit set here.
    var taskTimeoutMs: ?u64 = null;
    if (options.timeout) |timeoutText| {
        taskTimeoutMs = utils.sleep.setTimeoutDelay(jsNumber(timeoutText));
    }
    const config_file_path = try ziggy.config_path.desktopAppConfigPath(allocator);
    const state_file_path = try ziggy.state_path.desktopAppStatePath(allocator);
    const workerPool = try WorkerPool.create(allocator, .{
        .max_workers = maxWorkers(workers),
        .tasks = &task_types,
        .worker_options = .{
            .workerId = 0,
            .verbose = options.verbose orelse false,
            .tools = options.tools orelse false,
            .sessionId = sessionId,
            .maxConcurrentChildTasks = MAX_CONCURRENT_CHILD_TASKS,
            .configPath = config_file_path,
            .statePath = state_file_path,
        },
        .on_worker_end = forgetWorkerThreadHashCaches,
        .on_log = try worker_log.logHandler(allocator, log, options.tools orelse false),
        .task_timeout_ms = taskTimeoutMs,
    });
    setQueueBackend(workerPool.queueBackend());
    _ = try workerPool.queueBackend().onTaskComplete(allocator, .{
        .context = null,
        .function = writeFailedTaskLine,
    });

    const context: ICommandContext = .{
        .uuidGenerator = uuidGenerator,
        .timestampProvider = timestampProvider,
        .sessionId = sessionId,
        .sessionTempDir = sessionTempDir,
        .workerPool = workerPool.queueBackend(),
        .toolRunner = mediaTools.runner(),
    };

    // Register cleanup handler for termination
    // The termination callbacks are always invoked with the page allocator (see node-utils termination), so the
    // context they free is allocated with it too.
    const cleanup = try allocator.create(ICleanupContext);
    errdefer allocator.destroy(cleanup);
    cleanup.* = .{ .workerPool = workerPool, .sessionTempDir = sessionTempDir };
    try registerTerminationCallback(io, .{ .context = cleanup, .function = cleanupOnTermination });

    return context;
}

//
// Result of the initialization
//
pub const IInitResult = struct {
    //
    // The resolved database directory
    //
    databaseDir: []const u8,

    //
    // Individual database dependencies
    //
    assetStorage: IStorage,

    //
    // Raw (unencrypted) storage - reads bytes exactly as stored on disk, with no decryption applied.
    // Use this when you need to inspect the raw on-disk bytes (e.g. to read encryption headers).
    //
    rawAssetStorage: IStorage,

    // The BSON database of the media file database.
    bsonDatabase: *BsonDatabase,

    // The session identifier.
    sessionId: []const u8,

    // The metadata collection of the BSON database.
    metadataCollection: *IBsonCollection,

    //
    // Vault key name for the Google geocoding API key linked to this database entry.
    // Call resolveGeocodingApiKey() with this value to obtain the actual API key.
    //
    geocodingKeyName: ?[]const u8 = null,

    //
    // S3 credentials resolved from the database entry's linked shared secret.
    //
    s3Config: ?IS3Credentials = null,

    //
    // The storage objects behind assetStorage and rawAssetStorage. They are owned here so the caller
    // can free them when it closes the database.
    //
    createdStorage: ICreateStorageResult,

    //
    // Frees the database, the storage objects and the S3 credentials this result owns. The caller uses
    // neither the database nor its storages afterwards.
    //
    pub fn deinit(self: *IInitResult, allocator: std.mem.Allocator) void {
        self.bsonDatabase.deinit();
        self.createdStorage.deinit(allocator);
        if (self.geocodingKeyName) |geocodingKeyName| {
            allocator.free(geocodingKeyName);
        }
        if (self.s3Config) |s3Config| {
            deinitS3Credentials(allocator, s3Config);
        }
    }
};

//
// Formats the lines of a "Did you mean" list: a bullet and the cyan name on each line.
//
fn didYouMeanList(allocator: std.mem.Allocator, similarNames: []const []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    for (similarNames) |similarName| {
        const cyanName = try pc.cyan(allocator, similarName);
        defer allocator.free(cyanName);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "  \u{2022} {s}", .{cyanName}));
    }
    const joined = try std.mem.join(allocator, "\n", lines.items);
    for (lines.items) |line| {
        allocator.free(line);
    }
    return joined;
}

//
// Shared database loading function for CLI commands.
// (Callers pass allowOlderVersions.)
//
pub fn loadDatabase(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    dbDirOption: ?[]const u8,
    options: *IBaseCommandOptions,
    uuidGenerator: IUuidGenerator,
    timestampProvider: ITimestampProvider,
    sessionId: []const u8,
    allowOlderVersions: bool,
) !IInitResult { //todo: Move into api.

    const nonInteractive = options.yes orelse false;

    var dbDir: []const u8 = undefined;
    if (dbDirOption) |value| {
        dbDir = value;
    }
    else {
        const cwd = if (options.cwd != null and options.cwd.?.len > 0) options.cwd.? else try std.process.currentPathAlloc(io, allocator);
        dbDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
    }

    // Try to resolve the --db value to a database entry in databases.json.
    // This allows --db to accept a database name in addition to a path.
    var resolvedSecrets: ?IResolvedDatabaseSecrets = null;
    const matchedEntry = try resolveDatabaseEntry(allocator, io, log, dbDir);
    // The matched entry is owned. Its path is kept when it becomes the returned databaseDir, and its
    // geocoding key name is kept when it is returned in the result; every other string is freed here.
    var keepMatchedPath = false;
    var keepMatchedGeocodingKey = false;
    defer if (matchedEntry) |entry| {
        allocator.free(entry.name);
        allocator.free(entry.description);
        if (!keepMatchedPath) {
            allocator.free(entry.path);
        }
        if (entry.origin) |origin| {
            allocator.free(origin);
        }
        if (entry.s3Key) |s3Key| {
            allocator.free(s3Key);
        }
        if (entry.encryptionKey) |key| {
            allocator.free(key);
        }
        if (!keepMatchedGeocodingKey) {
            if (entry.geocodingKey) |geocodingKey| {
                allocator.free(geocodingKey);
            }
        }
    };
    if (matchedEntry) |entry| {
        // If matched by name (dbDir doesn't equal the entry's path), use the entry's path.
        if (!std.mem.eql(u8, entry.path, dbDir)) {
            dbDir = entry.path;
            keepMatchedPath = true;
        }
        resolvedSecrets = try resolveSecretsFromEntry(allocator, io, entry);
        keepMatchedGeocodingKey = resolvedSecrets != null and resolvedSecrets.?.geocodingKeyName != null;
    }

    const metaPath = try pathJoin(allocator, &.{ dbDir, ".db" });
    defer allocator.free(metaPath);

    if (std.mem.startsWith(u8, dbDir, "s3:") or std.mem.startsWith(u8, metaPath, "s3:")) {
        const hasS3Config = if (resolvedSecrets) |secrets| secrets.s3Config != null else false;
        if (!hasS3Config) {
            _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
        }
    }

    var keyName = options.key;
    var keyPems: []const IEncryptionKeyPem = &.{};
    var keyPemsOwned = false;
    defer if (keyPemsOwned) {
        for (keyPems) |keyPem| {
            allocator.free(keyPem.privateKeyPem);
            allocator.free(keyPem.publicKeyPem);
        }
        allocator.free(keyPems);
    };

    if (keyName != null and keyName.?.len > 0) {
        // Explicit --key overrides any resolved keys.
        keyPems = try resolveKeyPemsWithPrompt(allocator, io, keyName, nonInteractive, false);
        keyPemsOwned = keyPems.len > 0;
        if (keyPems.len == 0) {
            const notFound = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found.\n  Use \"psi secrets list\" to see available keys.", .{keyName.?});
            defer allocator.free(notFound);
            const redNotFoundKey = try pc.red(allocator, notFound);
            defer allocator.free(redNotFoundKey);
            try outro(io, redNotFoundKey, .{});
            exit(io, allocator, log, 1);
        }
    }

    var loadedKeys = try loadEncryptionKeysFromPem(allocator, keyPems);
    defer loadedKeys.deinit(allocator);
    var storageOptions = loadedKeys.options;

    const resolvedS3Config: ?IS3Credentials = if (resolvedSecrets) |secrets| secrets.s3Config else null;
    const s3Config = resolvedS3Config orelse (if (std.mem.startsWith(u8, dbDir, "s3:")) try getDefaultS3Config(allocator, io) else null);
    // The empty base directory resolves a relative dbDir against the working directory, as every path on the command line is.
    var created = try createStorage(allocator, io, "", dbDir, s3Config, storageOptions);
    errdefer created.deinit(allocator);
    var assetStorage = created.storage;
    var rawAssetStorage = created.rawStorage;

    //
    // Check that the files tree exists (.db/files.dat or legacy .db/tree.dat).
    //
    const hasFilesDat = try assetStorage.fileExists(allocator, io, ".db/files.dat");
    const hasTreeDat = try assetStorage.fileExists(allocator, io, ".db/tree.dat");
    if (!hasFilesDat and !hasTreeDat) {
        const cyanDbDir = try pc.cyan(allocator, dbDir);
        defer allocator.free(cyanDbDir);
        const notFoundText = try std.fmt.allocPrint(allocator, "\u{2717} No database found at: {s}\n  The database directory must contain a \".db\" folder with files.dat or tree.dat.", .{cyanDbDir});
        defer allocator.free(notFoundText);
        const redNotFound = try pc.red(allocator, notFoundText);
        defer allocator.free(redNotFound);
        const initCommand = try std.fmt.allocPrint(allocator, "psi init --db {s}", .{dbDir});
        defer allocator.free(initCommand);
        const cyanInitCommand = try pc.cyan(allocator, initCommand);
        defer allocator.free(cyanInitCommand);
        const initHint = try std.fmt.allocPrint(allocator, "\n\nTo create a new database at this directory, use:\n  {s}", .{cyanInitCommand});
        defer allocator.free(initHint);
        var notFoundMessage = try std.mem.concat(allocator, u8, &.{ redNotFound, initHint });
        defer allocator.free(notFoundMessage);

        if (matchedEntry == null) {
            const similarNames = try findSimilarDatabaseNames(allocator, io, dbDir);
            defer {
                for (similarNames) |similarName| {
                    allocator.free(similarName);
                }
                allocator.free(similarNames);
            }
            if (similarNames.len > 0) {
                const didYouMean = try didYouMeanList(allocator, similarNames);
                defer allocator.free(didYouMean);
                const replaced = try std.fmt.allocPrint(allocator, "{s}\n\nDid you mean:\n{s}", .{ notFoundMessage, didYouMean });
                allocator.free(notFoundMessage);
                notFoundMessage = replaced;
            }
        }

        try outro(io, notFoundMessage, .{});
        exit(io, allocator, log, 1);
    }

    if (!allowOlderVersions) {
        //
        // When trying to load the database and we don't allow older versions,
        // quickly load the version from the database and reject if the database is old.
        //
        const treePath = if (hasFilesDat) ".db/files.dat" else ".db/tree.dat";
        const databaseVersion = loadTreeVersion(allocator, io, log, treePath, assetStorage);
        if (databaseVersion != null and databaseVersion.? != 0 and databaseVersion.? < CURRENT_DATABASE_VERSION) {
            const outdated = try std.fmt.allocPrint(allocator, "\u{2717} Database version {d} is outdated. Current version is {d}. Please run 'psi upgrade' to upgrade your database.", .{ databaseVersion.?, CURRENT_DATABASE_VERSION });
            defer allocator.free(outdated);
            const redOutdated = try pc.red(allocator, outdated);
            defer allocator.free(redOutdated);
            try outro(io, redOutdated, .{});
            exit(io, allocator, log, 1);
        }
    }

    //
    // See if the database is encrypted and requires a key.
    //
    if (try assetStorage.fileExists(allocator, io, ".db/encryption.pub")) {
        if (keyPems.len == 0) {
            const encryptionKeyName: ?[]const u8 = if (resolvedSecrets) |secrets| secrets.encryptionKeyName else null;
            if (encryptionKeyName) |resolvedKeyName| {
                // Lazy fetch: the database is confirmed encrypted, so retrieve the key from vault now.
                keyPems = try resolveKeyPems(allocator, io, resolvedKeyName);
                keyPemsOwned = keyPems.len > 0;
                if (keyPems.len == 0) {
                    const notFound = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found.\n  Use \"psi secrets list\" to see available keys.", .{resolvedKeyName});
                    defer allocator.free(notFound);
                    const redNotFoundKey = try pc.red(allocator, notFound);
                    defer allocator.free(redNotFoundKey);
                    try outro(io, redNotFoundKey, .{});
                    const similarKeyNames = try findSimilarKeyNames(allocator, io, resolvedKeyName);
                    defer {
                        for (similarKeyNames) |similarKeyName| {
                            allocator.free(similarKeyName);
                        }
                        allocator.free(similarKeyNames);
                    }
                    if (similarKeyNames.len > 0) {
                        const suggestions = try didYouMeanList(allocator, similarKeyNames);
                        defer allocator.free(suggestions);
                        const suggestionLine = try std.fmt.allocPrint(allocator, "Did you mean:\n{s}", .{suggestions});
                        defer allocator.free(suggestionLine);
                        log.info(suggestionLine);
                    }
                    exit(io, allocator, log, 1);
                }

                const newLoadedKeys = try loadEncryptionKeysFromPem(allocator, keyPems);
                loadedKeys.deinit(allocator);
                loadedKeys = newLoadedKeys;
                storageOptions = loadedKeys.options;

                const newCreated = try createStorage(allocator, io, "", dbDir, s3Config, storageOptions);
                created.deinit(allocator);
                created = newCreated;
                assetStorage = created.storage;
                rawAssetStorage = created.rawStorage;
            }
            else if (nonInteractive) {
                const keyExample = try pc.cyan(allocator, "psi <command> --key my-photos");
                defer allocator.free(keyExample);
                const encrypted = try std.fmt.allocPrint(allocator, "\u{2717} This database is encrypted and requires a private key to access.\n  Please provide the key name using the --key option.\n\nExample:\n    {s}", .{keyExample});
                defer allocator.free(encrypted);
                const redEncrypted = try pc.red(allocator, encrypted);
                defer allocator.free(redEncrypted);
                try outro(io, redEncrypted, .{});
                exit(io, allocator, log, 1);
            }
            else {
                const needsKey = try pc.yellow(allocator, "This database is encrypted and requires a private key to access.");
                defer allocator.free(needsKey);
                log.info(needsKey);

                const selectedKeyName = try selectEncryptionKey(allocator, io, log, "Select the encryption key for this database:");
                keyName = selectedKeyName;
                options.key = keyName;

                keyPems = try resolveKeyPems(allocator, io, keyName);
                keyPemsOwned = keyPems.len > 0;
                if (keyPems.len == 0) {
                    const notFound = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found.", .{keyName.?});
                    defer allocator.free(notFound);
                    const redNotFoundKey = try pc.red(allocator, notFound);
                    defer allocator.free(redNotFoundKey);
                    try outro(io, redNotFoundKey, .{});
                    const similarKeyNames = try findSimilarKeyNames(allocator, io, keyName.?);
                    defer {
                        for (similarKeyNames) |similarKeyName| {
                            allocator.free(similarKeyName);
                        }
                        allocator.free(similarKeyNames);
                    }
                    if (similarKeyNames.len > 0) {
                        const suggestions = try didYouMeanList(allocator, similarKeyNames);
                        defer allocator.free(suggestions);
                        const suggestionLine = try std.fmt.allocPrint(allocator, "Did you mean:\n{s}", .{suggestions});
                        defer allocator.free(suggestionLine);
                        log.info(suggestionLine);
                    }
                    exit(io, allocator, log, 1);
                }

                const newLoadedKeys = try loadEncryptionKeysFromPem(allocator, keyPems);
                loadedKeys.deinit(allocator);
                loadedKeys = newLoadedKeys;
                storageOptions = loadedKeys.options;

                const newCreated = try createStorage(allocator, io, "", dbDir, s3Config, storageOptions);
                created.deinit(allocator);
                created = newCreated;
                assetStorage = created.storage;
                rawAssetStorage = created.rawStorage;
            }
        }
    }

    // Note that the storage handed back here is deliberately NOT the lazy, origin-backed storage a
    // partial database reads through. Sync, replicate, repair and verify all compare this database
    // against its origin, and a local read that quietly falls back to the origin would make the two
    // look identical when they are not: sync found nothing to do and silently stopped bringing
    // changes down. A command that wants to read an evicted original asks for that storage itself,
    // as `psi export` does through openLazyOriginStorage.

    // Create database instance (v6 layout: BSON under .db/bson)
    const database = try createMediaFileDatabase(allocator, assetStorage, uuidGenerator, timestampProvider);

    try loadSortIndexes(allocator, log, database.assetStorage, database.metadataCollection);

    return .{
        .databaseDir = dbDir,
        .assetStorage = assetStorage,
        .rawAssetStorage = rawAssetStorage,
        .bsonDatabase = database.bsonDatabase,
        .sessionId = sessionId,
        .metadataCollection = database.metadataCollection,
        .geocodingKeyName = if (resolvedSecrets) |secrets| secrets.geocodingKeyName else null,
        .s3Config = s3Config,
        .createdStorage = created,
    };
}

//
// Creates a new database for the init command.
//
pub fn createDatabase(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    dbDirOption: ?[]const u8,
    options: *ICreateCommandOptions,
    uuidGenerator: IUuidGenerator,
    timestampProvider: ITimestampProvider,
    sessionId: []const u8,
) !IInitResult { //todo: Move into api.

    const nonInteractive = options.base.yes orelse false;

    // Log the command being executed
    const command = try std.mem.join(allocator, " ", process_argv.userArgs());
    defer allocator.free(command);
    const executingMessage = try std.fmt.allocPrint(allocator, "Executing command: {s}", .{command});
    defer allocator.free(executingMessage);
    log.verbose(executingMessage);

    var dbDir: []const u8 = undefined;
    if (dbDirOption) |value| {
        dbDir = value;
    }
    else {
        // Get the directory for the database (validates it's empty/non-existent for init)
        const cwd = if (options.base.cwd != null and options.base.cwd.?.len > 0) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);
        dbDir = try getDirectoryForCommand(allocator, io, log, .init, nonInteractive, cwd);
    }

    // Ask about encryption if not already specified
    const hasKey = options.base.key != null and options.base.key.?.len > 0;
    if (!hasKey and !nonInteractive) {
        if (options.generateKey orelse false) {
            // User requested key generation via --generate-key without a key name.
            // Run the generate branch of the interactive prompt.
            const encryptionResult = try promptForEncryption(allocator, io, log, "Would you like to encrypt your database? (You can say no now and create an encrypted copy later using the replicate command)");
            if (encryptionResult.keyName != null and encryptionResult.keyName.?.len > 0) {
                options.base.key = encryptionResult.keyName;
                options.generateKey = encryptionResult.generateKey orelse false;
            }
        }
        else {
            const encryptionResult = try promptForEncryption(allocator, io, log, "Would you like to encrypt your database? (You can say no now and create an encrypted copy later using the replicate command)");
            if (encryptionResult.keyName != null and encryptionResult.keyName.?.len > 0) {
                options.base.key = encryptionResult.keyName;
                options.generateKey = encryptionResult.generateKey orelse false;
            }
        }
    }

    const metaPath = try pathJoin(allocator, &.{ dbDir, ".db" });
    defer allocator.free(metaPath);

    // S3 credentials registered against this database in the database list, when it is already
    // registered there. Resolved once here and reused when the storage is created below.
    var resolvedSecrets: ?IResolvedDatabaseSecrets = null;

    // True when the database lives in a bucket rather than on the filesystem.
    const isCloudStorage = std.mem.startsWith(u8, dbDir, "s3:");
    if (isCloudStorage) {
        // A registered database carries its own S3 credential, so look that up before falling back
        // to configureS3IfNeeded, which only knows about the AWS_* environment variables and the
        // shared 'default:s3' keychain entry.
        const matchedEntry = try resolveDatabaseEntry(allocator, io, log, dbDir);
        defer if (matchedEntry) |entry| deinitDatabaseEntry(allocator, entry);
        if (matchedEntry) |entry| {
            resolvedSecrets = try resolveSecretsFromEntry(allocator, io, entry);
        }
        const hasS3Config = if (resolvedSecrets) |secrets| secrets.s3Config != null else false;
        if (!hasS3Config) {
            _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
        }
    }

    // Load encryption key pair from vault
    var keyPems: []const IEncryptionKeyPem = &.{};
    var keyPemsOwned = false;
    defer if (keyPemsOwned) {
        for (keyPems) |keyPem| {
            allocator.free(keyPem.privateKeyPem);
            allocator.free(keyPem.publicKeyPem);
        }
        allocator.free(keyPems);
    };
    var publicKeyPemForMarker: ?[]const u8 = null;

    if (options.base.key != null and options.base.key.?.len > 0) {
        const keyName = options.base.key.?;
        var pair = try loadKeyPairFromVault(allocator, io, keyName);
        if (pair == null) {
            if (options.generateKey orelse false) {
                const keyPair = try generateKeyPair(allocator, io);
                defer keyPair.deinit(allocator);
                const privateKeyPem = try exportPrivateKey(allocator, keyPair.privateKey, .pem);
                const vault = try getVault(getDefaultVaultType());
                try vault.set(allocator, io, .{
                    .name = keyName,
                    .type = "encryption-key",
                    .value = privateKeyPem,
                });
                const publicKeyPem = try exportPublicKeyToPem(allocator, keyPair.publicKey);
                pair = .{ .privateKeyPem = privateKeyPem, .publicKeyPem = publicKeyPem };
            }
            else {
                const newPair = try promptToGenerateOrAddKey(allocator, io, keyName, nonInteractive);
                if (newPair == null) {
                    const notFound = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found in vault.", .{keyName});
                    defer allocator.free(notFound);
                    const redNotFoundKey = try pc.red(allocator, notFound);
                    defer allocator.free(redNotFoundKey);
                    try outro(io, redNotFoundKey, .{});
                    exit(io, allocator, log, 1);
                }
                else {
                    pair = newPair;
                }
            }
        }
        if (pair) |keyPair| {
            keyPems = try allocator.dupe(IEncryptionKeyPem, &.{keyPair});
            keyPemsOwned = true;
            publicKeyPemForMarker = keyPair.publicKeyPem;
        }
    }

    var loaded = try loadEncryptionKeysFromPem(allocator, keyPems);
    defer loaded.deinit(allocator);
    const storageOptions = loaded.options;
    const isEncrypted = loaded.isEncrypted;

    // The database's own registered credential wins over the shared 'default:s3' keychain entry. When
    // neither exists this stays undefined and CloudStorage falls back to the AWS SDK's own
    // environment-variable provider, which is the plain "point the CLI at a bucket" path.
    var s3Config: ?IS3Credentials = null;
    if (resolvedSecrets != null and resolvedSecrets.?.s3Config != null) {
        s3Config = resolvedSecrets.?.s3Config;
    }
    else if (isCloudStorage) {
        s3Config = try getDefaultS3Config(allocator, io);
    }

    const created = try createStorage(allocator, io, "", dbDir, s3Config, storageOptions);
    const assetStorage = created.storage;
    const rawAssetStorage = created.rawStorage;

    // Check the requested directory is empty or non-existent using the storage interface.
    if (!try assetStorage.isEmpty(allocator, io, "/")) {
        const cyanDbDir = try pc.cyan(allocator, dbDir);
        defer allocator.free(cyanDbDir);
        const notEmpty = try std.fmt.allocPrint(allocator, "\u{2717} The directory {s} is not empty or already contains a database.\n  Please choose an empty directory or a non-existent one.", .{cyanDbDir});
        defer allocator.free(notEmpty);
        const redNotEmpty = try pc.red(allocator, notEmpty);
        defer allocator.free(redNotEmpty);
        try outro(io, redNotEmpty, .{});
        exit(io, allocator, log, 1);
    }

    if (!try assetStorage.isEmpty(allocator, io, ".db")) {
        const cyanMetaPath = try pc.cyan(allocator, metaPath);
        defer allocator.free(cyanMetaPath);
        const notEmpty = try std.fmt.allocPrint(allocator, "\u{2717} The metadata directory {s} is not empty or already contains a database.\n  Please choose an empty directory or a non-existent one.", .{cyanMetaPath});
        defer allocator.free(notEmpty);
        const redNotEmpty = try pc.red(allocator, notEmpty);
        defer allocator.free(redNotEmpty);
        try outro(io, redNotEmpty, .{});
        exit(io, allocator, log, 1);
    }

    // Create database instance (v6 layout: BSON under .db/bson)
    const database = try createMediaFileDatabase(allocator, assetStorage, uuidGenerator, timestampProvider);

    // Create the database (instead of loading)
    try createMediaDatabase(allocator, io, log, assetStorage, rawAssetStorage, uuidGenerator, database.metadataCollection, try normaliseDatabaseId(options.databaseId));

    // If database is encrypted, write the public key PEM to .db/encryption.pub as a marker
    if (isEncrypted and publicKeyPemForMarker != null) {
        try rawAssetStorage.write(allocator, io, ".db/encryption.pub", null, publicKeyPemForMarker.?);
    }

    return .{
        .databaseDir = dbDir,
        .assetStorage = assetStorage,
        .rawAssetStorage = rawAssetStorage,
        .bsonDatabase = database.bsonDatabase,
        .sessionId = sessionId,
        .metadataCollection = database.metadataCollection,
        .s3Config = s3Config,
        .createdStorage = created,
    };
}
