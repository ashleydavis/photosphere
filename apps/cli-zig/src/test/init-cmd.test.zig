const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const media_tools = @import("media-tools-zig");
const vault_zig = @import("vault-zig");
const ziggy = @import("ziggy");
const task_queue = ziggy.task_queue;
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const encryption_zig = @import("encryption-zig");
const helpers = @import("test-helpers.zig");
const init_cmd = cli.init_cmd;
const storage_helper = cli.storage_helper;
const IS3Credentials = storage_zig.cloud_storage.IS3Credentials;
const IEncryptionKeyPem = encryption_zig.key_utils.IEncryptionKeyPem;

//
// The private key fixture and its public key.
//
const private_key_path = "../../packages-zig/encryption-zig/src/test/fixtures/ts-private.pem";

//
// The public key of private_key_path.
//
const public_key_path = "../../packages-zig/encryption-zig/src/test/fixtures/ts-public.pem";

//
// A second private key fixture, for the tests that need two different keys.
//
const other_private_key_path = "../../packages-zig/encryption-zig/src/test/fixtures/ts2-private.pem";

//
// The public key of other_private_key_path.
//
const other_public_key_path = "../../packages-zig/encryption-zig/src/test/fixtures/ts2-public.pem";

//
// The end of the message of the prompt that asks how to add a missing encryption key.
//
const key_not_found_prompt = "was not found. How would you like to add it?";

//
// The test environment: a plaintext vault in a temporary directory.
//
const TestEnvironment = struct {
    // Owns the test's memory.

    // The environment variables of the test.
    environ_map: std.process.Environ.Map,

    // A directory for what the psi processes a test starts write: databases, their configuration and temporary files.
    psiRoot: []const u8,

    // The environment variables of those processes: the same vault as the test's, with a configuration and temporary
    // directory of their own.
    psiEnviron: *std.process.Environ.Map,

    // The ImageMagick and FFmpeg built into the program, which the code under test runs. The environment does not move
    // once made, so their runner stays valid.
    mediaTools: media_tools.MediaTools,

    // Where databasePath writes the path it returns, so the path lives as long as the environment.
    databasePathBuffer: [std.fs.max_path_bytes]u8 = undefined,

    //
    // Sets up the environment and empties the vault.
    //
    fn init(self: *TestEnvironment) !void {
        const allocator = std.testing.allocator;
        const vaultDir = try helpers.emptySharedVaultDir(allocator);
        self.psiRoot = try helpers.makeTempDir(allocator, "init-cmd-psi");
        self.psiEnviron = try helpers.cliEnvironment(allocator, self.psiRoot);
        try self.psiEnviron.put("PHOTOSPHERE_VAULT_DIR", vaultDir);
        self.environ_map = std.process.Environ.Map.init(allocator);
        self.mediaTools = try media_tools.MediaTools.init();

        // The PATH of the process running the tests is kept.
        var parent = try std.testing.environ.createMap(allocator);
        defer parent.deinit();
        if (parent.get("PATH")) |searchPath| {
            try self.environ_map.put("PATH", searchPath);
        }
        try self.environ_map.put("PHOTOSPHERE_VAULT_TYPE", "plaintext");
        try self.environ_map.put("PHOTOSPHERE_VAULT_DIR", vaultDir);
        node_utils.process_env.setEnvironMap(&self.environ_map);
    }

    //
    // Restores the environment.
    //
    fn deinit(self: *TestEnvironment) void {
        const allocator = std.testing.allocator;
        node_utils.process_env.setEnvironMap(null);
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.psiRoot) catch {};
        allocator.free(self.psiRoot);
        helpers.freeEnvironment(allocator, self.psiEnviron);
        self.environ_map.deinit();
        self.mediaTools.deinit();
    }

    //
    // The path of a database directory the test's psi processes can create or open.
    //
    fn databasePath(self: *TestEnvironment) ![]const u8 {
        return std.fmt.bufPrint(&self.databasePathBuffer, "{s}/db", .{self.psiRoot});
    }

    //
    // Stores a secret in the vault.
    //
    fn storeSecret(_: *TestEnvironment, name: []const u8, secretType: []const u8, value: []const u8) !void {
        const vault = try vault_zig.get_vault.getVault("plaintext");
        try vault.set(std.testing.allocator, std.testing.io, .{ .name = name, .type = secretType, .value = value });
    }

    //
    // Reads a secret from the vault.
    //
    fn readSecret(_: *TestEnvironment, name: []const u8) !?vault_zig.vault.ISecret {
        const vault = try vault_zig.get_vault.getVault("plaintext");
        return vault.get(std.testing.allocator, std.testing.io, name);
    }

    //
    // Runs psi with the arguments in the test's vault, typing the keys of its prompts.
    //
    fn runPsi(self: *TestEnvironment, prompts: []const helpers.IPromptKeys, args: []const []const u8) !helpers.CliResult {
        const allocator = std.testing.allocator;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, helpers.psi_path);
        try argv.appendSlice(allocator, args);
        return helpers.runWithPrompts(allocator, argv.items, prompts, self.psiEnviron);
    }

    //
    // Creates an encrypted database at databasePath with the key of private_key_path, then removes that key from the vault,
    // so that opening the database asks for the key.
    //
    fn createEncryptedDatabaseWithoutItsKey(self: *TestEnvironment) !void {
        const allocator = std.testing.allocator;
        const privateKeyPem = try readFile(allocator, private_key_path);
        defer allocator.free(privateKeyPem);
        try self.storeSecret("database-key", "encryption-key", privateKeyPem);
        const created = try self.runPsi(&.{}, &.{ "init", "--db", try self.databasePath(), "--key", "database-key", "--yes" });
        defer created.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), created.exitCode);
        const removed = try self.runPsi(&.{}, &.{ "secrets", "remove", "--yes", "--name", "database-key" });
        defer removed.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 0), removed.exitCode);
    }

    //
    // Expects the file psi wrote in the database directory to hold exactly the text.
    //
    fn expectDatabaseFile(self: *TestEnvironment, relativePath: []const u8, expected: []const u8) !void {
        const allocator = std.testing.allocator;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ try self.databasePath(), relativePath });
        defer allocator.free(path);
        const content = try readFile(allocator, path);
        defer allocator.free(content);
        try std.testing.expectEqualStrings(expected, content);
    }

    //
    // Reads the file psi wrote in the database directory.
    //
    fn readDatabaseFile(self: *TestEnvironment, relativePath: []const u8) ![]const u8 {
        const allocator = std.testing.allocator;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ try self.databasePath(), relativePath });
        defer allocator.free(path);
        return readFile(allocator, path);
    }
};

//
// Frees a secret readSecret returned, and the strings it owns.
//
fn freeSecret(secret: vault_zig.vault.ISecret) void {
    const allocator = std.testing.allocator;
    allocator.free(secret.name);
    allocator.free(secret.type);
    allocator.free(secret.value);
}

//
// Reads a fixture file.
//
fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .unlimited);
}

//
// Turns text into the keys that type it into a multiline prompt (new lines become Enter).
//
fn multilineKeys(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const keys = try std.mem.replaceOwned(u8, allocator, trimmed, "\n", "\r");
    defer allocator.free(keys);
    return std.mem.concat(allocator, u8, &.{ keys, "\x04" });
}

//
// Frees the context initContext returned, and everything it allocated: its worker pool, its log handler, its
// session, and the providers it made. The termination callbacks have been run and cleared first, and
// testing_providers says whether NODE_ENV chose the deterministic test providers.
//
fn freeInitContext(allocator: std.mem.Allocator, context: init_cmd.ICommandContext, log: ILog, testing_providers: bool, owns_session_id: bool) void {
    const pool: *ziggy.worker_pool.WorkerPool = @ptrCast(@alignCast(context.workerPool.ptr));
    const logHandler = pool.options.on_log;
    const configPath = pool.options.worker_options.configPath;
    const statePath = pool.options.worker_options.statePath;
    var timers = ziggy.timers.TimerList.init();
    pool.destroy(std.testing.io, allocator, timers.interface(), log);
    if (logHandler) |handler| {
        cli.worker_log.freeLogHandler(allocator, handler);
    }
    allocator.free(configPath);
    allocator.free(statePath);
    allocator.free(context.sessionTempDir);
    if (owns_session_id) {
        allocator.free(context.sessionId);
    }
    if (testing_providers) {
        const generator: *node_utils.test_uuid_generator.TestUuidGenerator = @ptrCast(@alignCast(context.uuidGenerator.ptr));
        generator.deinit(allocator);
        allocator.destroy(generator);
        const provider: *node_utils.test_timestamp_provider.TestTimestampProvider = @ptrCast(@alignCast(context.timestampProvider.ptr));
        allocator.destroy(provider);
    }
    else {
        const generator: *utils.random_uuid_generator.RandomUuidGenerator = @ptrCast(@alignCast(context.uuidGenerator.ptr));
        allocator.destroy(generator);
        const provider: *utils.timestamp_provider.TimestampProvider = @ptrCast(@alignCast(context.timestampProvider.ptr));
        allocator.destroy(provider);
    }
}

test "reads the environment variables when they are set, without touching the vault" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.environ_map.put("AWS_ACCESS_KEY_ID", "AKIDENV");
    try environment.environ_map.put("AWS_SECRET_ACCESS_KEY", "secretenv");
    try environment.environ_map.put("AWS_REGION", "ap-southeast-2");
    try environment.environ_map.put("AWS_ENDPOINT_URL", "http://127.0.0.1:9000");

    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);

    try std.testing.expectEqualStrings("ap-southeast-2", result.region.?);
    try std.testing.expectEqualStrings("AKIDENV", result.accessKeyId);
    try std.testing.expectEqualStrings("secretenv", result.secretAccessKey);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", result.endpoint.?);
}

test "defaults the region when the environment names credentials but no region" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.environ_map.put("AWS_ACCESS_KEY_ID", "AKIDENV");
    try environment.environ_map.put("AWS_SECRET_ACCESS_KEY", "secretenv");

    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);

    try std.testing.expectEqualStrings("us-east-1", result.region.?);
    try std.testing.expect(result.endpoint == null);
}

test "the environment wins over the default:s3 secret, because that is the order the workers use" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();

    // The CLI's pre-flight and the worker that does the work have to resolve one path to one
    // account. When this preferred the vault, a database replicated into the bucket the
    // environment named was then reported as not existing by a command reading the same path.
    try environment.storeSecret("default:s3", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKIDVAULT\",\"secretAccessKey\":\"secretvault\",\"endpoint\":\"https://syd1.digitaloceanspaces.com\"}");
    try environment.environ_map.put("AWS_ACCESS_KEY_ID", "AKIDENV");
    try environment.environ_map.put("AWS_SECRET_ACCESS_KEY", "secretenv");
    try environment.environ_map.put("AWS_ENDPOINT_URL", "http://127.0.0.1:9000");

    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);

    try std.testing.expectEqualStrings("AKIDENV", result.accessKeyId);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", result.endpoint.?);
}

test "falls back to the vault when only half the environment credentials are set" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("default:s3", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKIDVAULT\",\"secretAccessKey\":\"secretvault\",\"endpoint\":\"https://syd1.digitaloceanspaces.com\"}");
    try environment.environ_map.put("AWS_ACCESS_KEY_ID", "AKIDENV");

    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);

    try std.testing.expectEqualStrings("us-east-1", result.region.?);
    try std.testing.expectEqualStrings("AKIDVAULT", result.accessKeyId);
    try std.testing.expectEqualStrings("secretvault", result.secretAccessKey);
    try std.testing.expectEqualStrings("https://syd1.digitaloceanspaces.com", result.endpoint.?);
}

test "returns credentials when the default:s3 secret exists" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("default:s3", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID123\",\"secretAccessKey\":\"secret123\",\"endpoint\":\"https://syd1.digitaloceanspaces.com\"}");
    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);
    try std.testing.expectEqualStrings("us-east-1", result.region.?);
    try std.testing.expectEqualStrings("AKID123", result.accessKeyId);
    try std.testing.expectEqualStrings("secret123", result.secretAccessKey);
    try std.testing.expectEqualStrings("https://syd1.digitaloceanspaces.com", result.endpoint.?);
}

test "returns undefined when the default:s3 secret does not exist" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try std.testing.expect(try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io) == null);
}

test "the default:s3 secret is read as JSON is parsed: the last of a repeated key, and null throws" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("default:s3", "s3-credentials", "{\"accessKeyId\":\"first\",\"accessKeyId\":\"AKID123\",\"secretAccessKey\":\"secret123\"}");
    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);
    try std.testing.expectEqualStrings("AKID123", result.accessKeyId);

    try environment.storeSecret("default:s3", "s3-credentials", "null");
    try std.testing.expectError(error.Thrown, init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io));
    try std.testing.expectEqualStrings("TypeError", utils.errors.lastErrorName());
    try std.testing.expectEqualStrings("null is not an object (evaluating 'parsed.region')", utils.errors.lastErrorMessage());
}

test "returns credentials without endpoint when endpoint is not stored" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("default:s3", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID123\",\"secretAccessKey\":\"secret123\"}");
    const result = (try init_cmd.getDefaultS3Config(std.testing.allocator, std.testing.io)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);
    try std.testing.expect(result.endpoint == null);
    try std.testing.expectEqualStrings("AKID123", result.accessKeyId);
}

test "configureS3IfNeeded returns nothing when the AWS environment variables are set" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.environ_map.put("AWS_ACCESS_KEY_ID", "id");
    try environment.environ_map.put("AWS_SECRET_ACCESS_KEY", "secret");
    try std.testing.expect(try init_cmd.configureS3IfNeeded(std.testing.allocator, std.testing.io, log, true) == null);
}

test "configureS3IfNeeded returns the stored credentials" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("default:s3", "s3-credentials", "{\"region\":\"eu\",\"accessKeyId\":\"A\",\"secretAccessKey\":\"S\"}");
    const result = (try init_cmd.configureS3IfNeeded(std.testing.allocator, std.testing.io, log, true)).?;
    defer init_cmd.deinitS3Credentials(std.testing.allocator, result);
    try std.testing.expectEqualStrings("eu", result.region.?);
}

test "configureS3IfNeeded prompts for the credentials and stores them" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    // `psi hash` on an S3 path calls configureS3IfNeeded before it touches the bucket. With no AWS environment variables and
    // no default:s3 secret it asks for the credentials: confirm, endpoint, region (keep the initial value), access key id,
    // secret access key. The file is then looked for in a bucket that does not exist, which fails after the credentials are
    // stored: what psi stored is what the test is about.
    const result = try environment.runPsi(&.{
        .{ .waitFor = "Would you like to configure S3 credentials now?", .keys = "y" },
        .{ .waitFor = "S3 Endpoint URL (leave empty for AWS S3):", .keys = "https://s3.example.com\r" },
        .{ .waitFor = "Region:", .keys = "\r" },
        .{ .waitFor = "Access Key ID:", .keys = "AKID\r" },
        .{ .waitFor = "Secret Access Key:", .keys = "shh\r" },
    }, &.{ "hash", "s3:photosphere-no-such-bucket/none.txt" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "Failed to get info for photosphere-no-such-bucket/none.txt") != null);
    const stored = (try environment.readSecret("default:s3")).?;
    defer freeSecret(stored);
    try std.testing.expectEqualStrings("s3-credentials", stored.type);
    try std.testing.expectEqualStrings("{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"shh\",\"endpoint\":\"https://s3.example.com\"}", stored.value);
}

test "getAvailableKeys lists only encryption keys" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("my-key", "encryption-key", "pem");
    try environment.storeSecret("my-s3", "s3-credentials", "{}");
    const keys = try init_cmd.getAvailableKeys(std.testing.allocator, std.testing.io);
    defer {
        for (keys) |key| {
            std.testing.allocator.free(key);
        }
        std.testing.allocator.free(keys);
    }
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expectEqualStrings("my-key", keys[0]);
}

test "selectEncryptionKey returns the selected key" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const alphaPem = try readFile(allocator, private_key_path);
    defer allocator.free(alphaPem);
    try environment.storeSecret("alpha", "encryption-key", alphaPem);
    const betaPem = try readFile(allocator, other_private_key_path);
    defer allocator.free(betaPem);
    try environment.storeSecret("beta", "encryption-key", betaPem);

    // `psi init` asks whether to encrypt, then whether to use an existing key, then which one: one arrow down picks the
    // second of the keys the vault lists.
    const result = try environment.runPsi(&.{
        .{ .waitFor = "Would you like to encrypt your database?", .keys = "y" },
        .{ .waitFor = "How would you like to handle the encryption key?", .keys = "\r" },
        .{ .waitFor = "Select an encryption key:", .keys = "\x1b[B\r" },
    }, &.{ "init", "--db", try environment.databasePath() });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);

    // The database is marked as encrypted with the public key of the key that was selected.
    const keys = try init_cmd.getAvailableKeys(allocator, std.testing.io);
    defer {
        for (keys) |key| {
            allocator.free(key);
        }
        allocator.free(keys);
    }
    const selectedPublicKeyPath = if (std.mem.eql(u8, keys[1], "alpha")) public_key_path else other_public_key_path;
    const selectedPublicKeyPem = try readFile(allocator, selectedPublicKeyPath);
    defer allocator.free(selectedPublicKeyPem);
    try environment.expectDatabaseFile(".db/encryption.pub", selectedPublicKeyPem);
}

test "promptForEncryption returns nothing when encryption is declined" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;

    // Declining the question `psi init` asks creates the database without a key.
    const result = try environment.runPsi(&.{.{ .waitFor = "Would you like to encrypt your database?", .keys = "n" }}, &.{ "init", "--db", try environment.databasePath() });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    const filesPath = try std.fmt.allocPrint(allocator, "{s}/.db/files.dat", .{try environment.databasePath()});
    defer allocator.free(filesPath);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, filesPath, .{});
    const encryptionPubPath = try std.fmt.allocPrint(allocator, "{s}/.db/encryption.pub", .{try environment.databasePath()});
    defer allocator.free(encryptionPubPath);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, encryptionPubPath, .{}));
}

test "promptForEncryption selects an existing key" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const privateKeyPem = try readFile(allocator, private_key_path);
    defer allocator.free(privateKeyPem);
    try environment.storeSecret("existing-key", "encryption-key", privateKeyPem);

    const result = try environment.runPsi(&.{
        .{ .waitFor = "Would you like to encrypt your database?", .keys = "y" },
        .{ .waitFor = "How would you like to handle the encryption key?", .keys = "\r" },
        .{ .waitFor = "Select an encryption key:", .keys = "\r" },
    }, &.{ "init", "--db", try environment.databasePath() });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);

    // The existing key is the one the database is encrypted with, and it was not replaced by a generated one.
    const publicKeyFixture = try readFile(allocator, public_key_path);
    defer allocator.free(publicKeyFixture);
    try environment.expectDatabaseFile(".db/encryption.pub", publicKeyFixture);
    const existingKey = (try environment.readSecret("existing-key")).?;
    defer freeSecret(existingKey);
    try std.testing.expectEqualStrings(privateKeyPem, existingKey.value);
}

test "returns undefined in non-interactive mode" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try std.testing.expect(try init_cmd.promptToAddKey(std.testing.allocator, std.testing.io, "my-key", true) == null);
    try std.testing.expect(try init_cmd.promptToGenerateOrAddKey(std.testing.allocator, std.testing.io, "my-key", true) == null);
}

test "returns undefined when user selects cancel" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();

    // A command given a key the vault does not hold offers to add it (the third choice is cancel), and carries on without
    // one, which it cannot do for a key it was told to use.
    const result = try environment.runPsi(&.{.{ .waitFor = key_not_found_prompt, .keys = "\x1b[B\x1b[B\r" }}, &.{ "summary", "--db", try environment.databasePath(), "--key", "my-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Encryption key \"my-key\" not found.") != null);
    try std.testing.expect(try environment.readSecret("my-key") == null);
}

test "stores PEM in vault and returns key pair when user pastes PEM" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const privateKeyPem = try readFile(allocator, private_key_path);
    defer allocator.free(privateKeyPem);
    try environment.createEncryptedDatabaseWithoutItsKey();

    // The key is pasted, and the database it opens is the one encrypted with that key's public half.
    const pastedKeys = try multilineKeys(allocator, privateKeyPem);
    defer allocator.free(pastedKeys);
    const result = try environment.runPsi(&.{
        .{ .waitFor = key_not_found_prompt, .keys = "\r" },
        .{ .waitFor = "Paste the private key PEM:", .keys = pastedKeys },
    }, &.{ "summary", "--db", try environment.databasePath(), "--key", "my-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Database Summary") != null);
    const pasted = std.mem.trimEnd(u8, privateKeyPem, "\n");
    const stored = (try environment.readSecret("my-key")).?;
    defer freeSecret(stored);
    try std.testing.expectEqualStrings("encryption-key", stored.type);
    try std.testing.expectEqualStrings(pasted, stored.value);
}

test "reads PEM from file and stores in vault when user imports from file" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const privateKeyPem = try readFile(allocator, private_key_path);
    defer allocator.free(privateKeyPem);
    try environment.createEncryptedDatabaseWithoutItsKey();

    const result = try environment.runPsi(&.{
        .{ .waitFor = key_not_found_prompt, .keys = "\x1b[B\r" },
        .{ .waitFor = "Enter the path to the PEM file:", .keys = private_key_path ++ "\r" },
    }, &.{ "summary", "--db", try environment.databasePath(), "--key", "my-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Database Summary") != null);
    const importedKey = (try environment.readSecret("my-key")).?;
    defer freeSecret(importedKey);
    try std.testing.expectEqualStrings(privateKeyPem, importedKey.value);
}

test "generates key pair, stores in vault, and returns it when user selects generate" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();

    // `psi init --key` with a key the vault does not hold offers to generate one (the first choice).
    const result = try environment.runPsi(&.{.{ .waitFor = key_not_found_prompt, .keys = "\r" }}, &.{ "init", "--db", try environment.databasePath(), "--key", "my-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    const storedPrivateKeySecret = (try environment.readSecret("my-key")).?;
    defer freeSecret(storedPrivateKeySecret);
    const storedPrivateKey = storedPrivateKeySecret.value;
    try std.testing.expect(std.mem.startsWith(u8, storedPrivateKey, "-----BEGIN PRIVATE KEY-----\n"));
    const publicKeyMarker = try environment.readDatabaseFile(".db/encryption.pub");
    defer std.testing.allocator.free(publicKeyMarker);
    try std.testing.expect(std.mem.startsWith(u8, publicKeyMarker, "-----BEGIN PUBLIC KEY-----\n"));
}

test "returns empty array when no key name is given" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const result = try init_cmd.resolveKeyPemsWithPrompt(std.testing.allocator, std.testing.io, null, false, false);
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "returns key pems from vault when key is found without prompting" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const privateKeyPem = try readFile(allocator, private_key_path);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try readFile(allocator, public_key_path);
    defer allocator.free(publicKeyPem);
    try environment.storeSecret("my-key", "encryption-key", privateKeyPem);
    const result = try init_cmd.resolveKeyPemsWithPrompt(allocator, std.testing.io, "my-key", false, false);
    defer {
        for (result) |pair| {
            allocator.free(pair.privateKeyPem);
            allocator.free(pair.publicKeyPem);
        }
        allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings(privateKeyPem, result[0].privateKeyPem);
    try std.testing.expectEqualStrings(publicKeyPem, result[0].publicKeyPem);
}

test "resolveKeyPems resolves comma-separated names and skips missing keys" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const privateKeyPem = try readFile(allocator, private_key_path);
    defer allocator.free(privateKeyPem);
    try environment.storeSecret("first", "encryption-key", privateKeyPem);
    try environment.storeSecret("not-a-key", "s3-credentials", "{}");
    const result = try init_cmd.resolveKeyPems(allocator, std.testing.io, " first , missing,not-a-key,, first");
    defer {
        for (result) |pair| {
            allocator.free(pair.privateKeyPem);
            allocator.free(pair.publicKeyPem);
        }
        allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqual(@as(usize, 0), (try init_cmd.resolveKeyPems(allocator, std.testing.io, null)).len);
    try std.testing.expectEqual(@as(usize, 0), (try init_cmd.resolveKeyPems(allocator, std.testing.io, "")).len);
}

test "calls promptToAddKey when key is missing and canGenerate is false" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();

    // A command on an existing database does not offer to generate a key (canGenerate is false), and with the third
    // choice, cancel, no key is resolved.
    const result = try environment.runPsi(&.{.{ .waitFor = key_not_found_prompt, .keys = "\x1b[B\x1b[B\r" }}, &.{ "summary", "--db", try environment.databasePath(), "--key", "missing-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exitCode);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "Encryption key \"missing-key\" not found.") != null);
    try std.testing.expect(try environment.readSecret("missing-key") == null);
}

test "calls promptToGenerateOrAddKey when key is missing and canGenerate is true" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();

    // `psi init` creates the database, so it offers to generate the key (canGenerate is true), and one key is resolved.
    const result = try environment.runPsi(&.{.{ .waitFor = key_not_found_prompt, .keys = "\r" }}, &.{ "init", "--db", try environment.databasePath(), "--key", "missing-key" });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exitCode);
    const generatedKey = (try environment.readSecret("missing-key")).?;
    defer freeSecret(generatedKey);
    try std.testing.expect(std.mem.startsWith(u8, generatedKey.value, "-----BEGIN PRIVATE KEY-----\n"));
}

// Phase 2: the findSimilarDatabaseNames tests (the function needs node-api-zig getDatabases).

test "returns names from fuzzyMatch when no type filter is provided" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("my-secret", "api-key", "val");
    try environment.storeSecret("other-secret", "encryption-key", "val");
    const result = try init_cmd.findSimilarSecretNames(std.testing.allocator, std.testing.io, "my-secrt", null);
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("my-secret", result[0]);
}

test "filters by type when type is provided" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("my-key", "encryption-key", "pem");
    try environment.storeSecret("my-ke2", "s3-credentials", "creds");
    const result = try init_cmd.findSimilarSecretNames(std.testing.allocator, std.testing.io, "my-ke", "encryption-key");
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("my-key", result[0]);
}

test "returns empty array when no secrets match" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const result = try init_cmd.findSimilarSecretNames(std.testing.allocator, std.testing.io, "anything", null);
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "only passes encryption-key entries as candidates" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("my-key", "encryption-key", "pem");
    try environment.storeSecret("my-kez", "s3-credentials", "creds");
    try environment.storeSecret("my-kex", "api-key", "key");
    const result = try init_cmd.findSimilarKeyNames(std.testing.allocator, std.testing.io, "my-ke");
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("my-key", result[0]);
}

test "returns names returned by fuzzyMatch" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try environment.storeSecret("my-photos", "encryption-key", "pem");
    const result = try init_cmd.findSimilarKeyNames(std.testing.allocator, std.testing.io, "my-phtos");
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("my-photos", result[0]);
}

test "jsNumber converts option text like Number()" {
    try std.testing.expectEqual(@as(f64, 4), init_cmd.jsNumber("4"));
    try std.testing.expectEqual(@as(f64, 1000), init_cmd.jsNumber(" 1000 "));
    try std.testing.expectEqual(@as(f64, 0), init_cmd.jsNumber(""));
    try std.testing.expect(std.math.isNan(init_cmd.jsNumber("abc")));

    // Number() trims the whitespace String.prototype.trim removes, Unicode spaces included.
    try std.testing.expectEqual(@as(f64, 1000), init_cmd.jsNumber("\u{00A0}1000\u{3000}"));

    // Number() reads 0b, 0o and 0x integers without a sign, Infinity but not Zig's inf, and no digit separators.
    try std.testing.expectEqual(@as(f64, 5), init_cmd.jsNumber("0b101"));
    try std.testing.expect(std.math.isNan(init_cmd.jsNumber("-0x10")));
    try std.testing.expect(std.math.isNan(init_cmd.jsNumber("inf")));
    try std.testing.expect(std.math.isNan(init_cmd.jsNumber("1_000")));
    try std.testing.expect(std.math.isNan(init_cmd.jsNumber("0x1p3")));
}

//
// Goal: the --workers value, a JavaScript number, becomes the most workers the pool may start, as the TypeScript pool counted them.
// Method: convert the values a user or the CPU count can give, including the ones that allow no worker and one past the largest u32.
//
test "maxWorkers converts the --workers number to the most workers the pool may start" {
    try std.testing.expectEqual(@as(u32, 0), init_cmd.maxWorkers(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u32, 0), init_cmd.maxWorkers(std.math.inf(f64)));
    try std.testing.expectEqual(@as(u32, 0), init_cmd.maxWorkers(-std.math.inf(f64)));
    try std.testing.expectEqual(@as(u32, 0), init_cmd.maxWorkers(0));
    try std.testing.expectEqual(@as(u32, 0), init_cmd.maxWorkers(0.5));
    try std.testing.expectEqual(@as(u32, 1), init_cmd.maxWorkers(1));
    // The TypeScript pool started a worker while it had fewer than 2.5, so it ran 3.
    try std.testing.expectEqual(@as(u32, 3), init_cmd.maxWorkers(2.5));
    try std.testing.expectEqual(@as(u32, 8), init_cmd.maxWorkers(8));
    try std.testing.expectEqual(std.math.maxInt(u32), init_cmd.maxWorkers(1e12));
}

//
// Captures what the CLI writes to stdout and stderr, for a test of a line written with writeOutputLine.
//
const OutputCapture = struct {
    // What was written to stdout.
    stdout: std.Io.Writer.Allocating,
    // What was written to stderr.
    stderr: std.Io.Writer.Allocating,
};

//
// Goal: with verbose logging on, the completion callback initContext registers writes which task failed, with its error's name and
// message, and writes nothing for a task that succeeded or when verbose logging is off.
// Method: call the callback with a failed and a succeeded result on a verbose log and with a failed one on a log that is not verbose,
// capturing stdout.
//
test "writeFailedTaskLine writes a failed task's error when verbose logging is on" {
    const allocator = std.testing.allocator;
    var capture: OutputCapture = .{
        .stdout = std.Io.Writer.Allocating.init(allocator),
        .stderr = std.Io.Writer.Allocating.init(allocator),
    };
    defer capture.stdout.deinit();
    defer capture.stderr.deinit();
    utils.console.setCapture(&capture.stdout.writer, &capture.stderr.writer);
    defer utils.console.setCapture(null, null);
    const verbose = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = true,
        .debug = false,
        .tools = false,
    });
    defer verbose.deinit();
    const quiet = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer quiet.deinit();
    var timer_list = ziggy.timers.TimerList.init();
    const failed: task_queue.types.ITaskResult = .{
        .taskId = "t1",
        .status = .Failed,
        .@"error" = .{
            .name = "Error",
            .message = "boom 42",
        },
        .errorMessage = "boom 42",
        .type = "fail",
        .inputs = .null,
    };
    const succeeded: task_queue.types.ITaskResult = .{
        .taskId = "t2",
        .status = .Succeeded,
        .type = "echo",
        .inputs = .null,
    };
    try init_cmd.writeFailedTaskLine(null, std.testing.io, allocator, timer_list.interface(), verbose.log, failed);
    try init_cmd.writeFailedTaskLine(null, std.testing.io, allocator, timer_list.interface(), verbose.log, succeeded);
    try init_cmd.writeFailedTaskLine(null, std.testing.io, allocator, timer_list.interface(), quiet.log, failed);
    try std.testing.expectEqualStrings("Task t1 failed: Error: boom 42\n", capture.stdout.written());
}

test "initContext creates the session, the worker pool and the cleanup callback" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "init-context");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows (getProcessTmpDir uses it when PHOTOSPHERE_TMP_DIR is not set).
    try environment.environ_map.put("TMPDIR", tmpDir);
    try environment.environ_map.put("TEMP", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_CONFIG_DIR", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_STATE_DIR", tmpDir);
    try environment.environ_map.put("TEST_TMP_DIR", tmpDir);
    try environment.environ_map.put("NODE_ENV", "testing");
    // The verbose lines the command's log shows for --verbose, which run configures before initContext.
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = true,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    defer node_utils.termination.clearTerminationCallbacks();
    defer task_queue.queue_backend.setQueueBackend(null);
    cli.process_argv.setArgv(&.{ "psi", "verify" });

    const context = try init_cmd.initContext(allocator, io, memory.log, &environment.mediaTools, .{ .workers = "3", .timeout = "5000", .verbose = true });
    defer freeInitContext(allocator, context, memory.log, true, true);
    try std.testing.expectEqual(@as(usize, 36), context.sessionId.len);
    const expectedDir = try std.fs.path.join(allocator, &.{ tmpDir, "photosphere", context.sessionId });
    defer allocator.free(expectedDir);
    try std.testing.expectEqualStrings(expectedDir, context.sessionTempDir);
    try std.testing.expect(node_utils.fs.pathExists(io, context.sessionTempDir));
    const pool: *ziggy.worker_pool.WorkerPool = @ptrCast(@alignCast(context.workerPool.ptr));
    try std.testing.expectEqual(@as(u32, 3), pool.options.max_workers);
    try std.testing.expectEqual(@as(?u64, 5000), pool.options.task_timeout_ms);
    const backend = try task_queue.queue_backend.getQueueBackend();
    try std.testing.expectEqual(context.workerPool.ptr, backend.ptr);
    const timestamp = context.timestampProvider.now(io);
    try std.testing.expect(timestamp >= 0);

    try node_utils.termination.invokeTerminationCallbacks(io, allocator, memory.log, 0);
    try std.testing.expect(!node_utils.fs.pathExists(io, context.sessionTempDir));
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "Created temporary directory for command session: \"") != null);
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), "Cleaned up temporary directory \"") != null);
}

test "initContext uses the given session ID and keeps the temporary files on failure" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "init-context-failure");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    // os.tmpdir() reads TMPDIR on POSIX and TEMP on Windows (getProcessTmpDir uses it when PHOTOSPHERE_TMP_DIR is not set).
    try environment.environ_map.put("TMPDIR", tmpDir);
    try environment.environ_map.put("TEMP", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_CONFIG_DIR", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_STATE_DIR", tmpDir);
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    defer node_utils.termination.clearTerminationCallbacks();
    defer task_queue.queue_backend.setQueueBackend(null);

    const context = try init_cmd.initContext(allocator, io, memory.log, &environment.mediaTools, .{ .sessionId = "my-session" });
    defer freeInitContext(allocator, context, memory.log, false, false);
    try std.testing.expectEqualStrings("my-session", context.sessionId);
    const expectedDir = try std.fs.path.join(allocator, &.{ tmpDir, "photosphere", "my-session" });
    defer allocator.free(expectedDir);
    try std.testing.expectEqualStrings(expectedDir, context.sessionTempDir);
    const pool: *ziggy.worker_pool.WorkerPool = @ptrCast(@alignCast(context.workerPool.ptr));
    try std.testing.expectEqual(@as(?u64, 2400000), pool.options.task_timeout_ms);
    try std.testing.expectEqual(@as(u32, @intCast(try init_cmd.cpuCount(allocator, io))), pool.options.max_workers);

    try node_utils.termination.invokeTerminationCallbacks(io, allocator, memory.log, 1);
    try std.testing.expect(node_utils.fs.pathExists(io, context.sessionTempDir));
    const retained = try std.fmt.allocPrint(allocator, "Temporary files retained for inspection: {s}\n", .{expectedDir});
    defer allocator.free(retained);
    try std.testing.expect(std.mem.indexOf(u8, memory.stdout(), retained) != null);
}

test "initContext joins the session temporary directory as path.join does" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tmpDir = try helpers.makeTempDir(allocator, "init-context-join");
    defer allocator.free(tmpDir);
    defer std.Io.Dir.cwd().deleteTree(io, tmpDir) catch {};
    try environment.environ_map.put("TMPDIR", tmpDir);
    try environment.environ_map.put("TEMP", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_CONFIG_DIR", tmpDir);
    try environment.environ_map.put("PHOTOSPHERE_STATE_DIR", tmpDir);
    const log = utils.mute_log.MuteLog.init();
    defer node_utils.termination.clearTerminationCallbacks();
    defer task_queue.queue_backend.setQueueBackend(null);
    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    // path.join normalizes the ".." of a session ID given with --session-id.
    const context = try init_cmd.initContext(allocator, io, log, &environment.mediaTools, .{ .sessionId = "other/../my-session" });
    defer freeInitContext(allocator, context, log, false, false);
    const joinedSessionDir = try std.fs.path.join(allocator, &.{ tmpDir, "photosphere", "my-session" });
    defer allocator.free(joinedSessionDir);
    try std.testing.expectEqualStrings(joinedSessionDir, context.sessionTempDir);
    try node_utils.termination.invokeTerminationCallbacks(io, allocator, log, 0);
}

//
// Registers databases in a fresh config dir.
//
fn registerDatabases(environment: *TestEnvironment, entries: []const @import("node-api-zig").databases_config.IDatabaseEntry) !void {
    const allocator = std.testing.allocator;
    const configDir = try helpers.makeTempDir(allocator, "init-cmd-config");
    defer allocator.free(configDir);
    try environment.environ_map.put("PHOTOSPHERE_CONFIG_DIR", configDir);
    try environment.environ_map.put("PHOTOSPHERE_STATE_DIR", configDir);
    // The databases.toml that updateDatabasesConfig writes for these entries.
    var databases = std.json.Array.init(allocator);
    defer {
        for (databases.items) |*entry| {
            entry.object.deinit(allocator);
        }
        databases.deinit();
    }
    for (entries) |entry| {
        var tomlEntry: std.json.ObjectMap = .empty;
        try tomlEntry.put(allocator, "name", .{ .string = entry.name });
        try tomlEntry.put(allocator, "description", .{ .string = entry.description });
        try tomlEntry.put(allocator, "path", .{ .string = entry.path });
        if (entry.origin) |origin| {
            try tomlEntry.put(allocator, "origin", .{ .string = origin });
        }
        if (entry.s3Key) |s3Key| {
            try tomlEntry.put(allocator, "s3_key", .{ .string = s3Key });
        }
        if (entry.encryptionKey) |encryptionKey| {
            try tomlEntry.put(allocator, "encryption_key", .{ .string = encryptionKey });
        }
        if (entry.geocodingKey) |geocodingKey| {
            try tomlEntry.put(allocator, "geocoding_key", .{ .string = geocodingKey });
        }
        try databases.append(.{ .object = tomlEntry });
    }
    var toml: std.json.ObjectMap = .empty;
    defer toml.deinit(allocator);
    try toml.put(allocator, "databases", .{ .array = databases });
    const configPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
    defer allocator.free(configPath);
    try @import("node-utils-zig").fs.writeToml(allocator, std.testing.io, configPath, .{ .object = toml });
}

test "resolveDatabaseEntry matches the path first, then the name ignoring case" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try registerDatabases(&environment, &.{
        .{ .name = "Photos", .description = "", .path = "/data/photos" },
        .{ .name = "backup", .description = "", .path = "Photos" },
    });
    const byPath = (try init_cmd.resolveDatabaseEntry(allocator, std.testing.io, log, "Photos")).?;
    defer init_cmd.deinitDatabaseEntry(allocator, byPath);
    try std.testing.expectEqualStrings("backup", byPath.name);
    const byName = (try init_cmd.resolveDatabaseEntry(allocator, std.testing.io, log, "photos")).?;
    defer init_cmd.deinitDatabaseEntry(allocator, byName);
    try std.testing.expectEqualStrings("/data/photos", byName.path);
    try std.testing.expect(try init_cmd.resolveDatabaseEntry(allocator, std.testing.io, log, "/other") == null);
}

test "resolveDatabaseTarget uses an entry's path and linked key, and an explicit key wins" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try registerDatabases(&environment, &.{
        .{
            .name = "RemotePhotos",
            .description = "",
            .path = "s3:photos-bucket",
            .encryptionKey = "remote-photos-key",
        },
    });

    // A name resolves to the entry's path and its linked encryption key.
    const byName = try storage_helper.resolveDatabaseTarget(
        allocator,
        std.testing.io,
        log,
        "remotephotos",
        null,
    );
    defer byName.deinit(allocator);
    try std.testing.expectEqualStrings("s3:photos-bucket", byName.path);
    try std.testing.expectEqualStrings("remote-photos-key", byName.keyName.?);

    // The entry's path resolves to the same entry and its linked encryption key.
    const byPath = try storage_helper.resolveDatabaseTarget(
        allocator,
        std.testing.io,
        log,
        "s3:photos-bucket",
        null,
    );
    defer byPath.deinit(allocator);
    try std.testing.expectEqualStrings("s3:photos-bucket", byPath.path);
    try std.testing.expectEqualStrings("remote-photos-key", byPath.keyName.?);

    // An explicit key wins over the key linked to the entry.
    const withExplicitKey = try storage_helper.resolveDatabaseTarget(
        allocator,
        std.testing.io,
        log,
        "remotephotos",
        "explicit-key",
    );
    defer withExplicitKey.deinit(allocator);
    try std.testing.expectEqualStrings("s3:photos-bucket", withExplicitKey.path);
    try std.testing.expectEqualStrings("explicit-key", withExplicitKey.keyName.?);
}

test "resolveDatabaseTarget leaves a value that matches no entry as the path it is" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try registerDatabases(&environment, &.{
        .{
            .name = "RemotePhotos",
            .description = "",
            .path = "s3:photos-bucket",
            .encryptionKey = "remote-photos-key",
        },
    });

    // A value that matches no entry is the path, and keeps no key of its own.
    const unknown = try storage_helper.resolveDatabaseTarget(
        allocator,
        std.testing.io,
        log,
        "/some/other/database",
        null,
    );
    defer unknown.deinit(allocator);
    try std.testing.expectEqualStrings("/some/other/database", unknown.path);
    try std.testing.expect(unknown.keyName == null);

    // The explicit key is kept when the value matches no entry.
    const unknownWithKey = try storage_helper.resolveDatabaseTarget(
        allocator,
        std.testing.io,
        log,
        "/some/other/database",
        "explicit-key",
    );
    defer unknownWithKey.deinit(allocator);
    try std.testing.expectEqualStrings("/some/other/database", unknownWithKey.path);
    try std.testing.expectEqualStrings("explicit-key", unknownWithKey.keyName.?);
}

test "findSimilarDatabaseNames suggests close database names" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try registerDatabases(&environment, &.{
        .{ .name = "my-db", .description = "", .path = "/path1" },
        .{ .name = "completely-different", .description = "", .path = "/path2" },
    });
    const similar = try init_cmd.findSimilarDatabaseNames(allocator, std.testing.io, "my-dbb");
    defer {
        for (similar) |name| {
            allocator.free(name);
        }
        allocator.free(similar);
    }
    try std.testing.expectEqual(@as(usize, 1), similar.len);
    try std.testing.expectEqualStrings("my-db", similar[0]);
}

test "returns empty array when no databases are registered" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try registerDatabases(&environment, &.{});
    const none = try init_cmd.findSimilarDatabaseNames(std.testing.allocator, std.testing.io, "my-database");
    defer {
        for (none) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(none);
    }
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "resolveSecretsFromEntry fetches S3 credentials only for s3 paths" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try environment.storeSecret("shared-s3", "s3-credentials", "{\"region\":\"eu\",\"accessKeyId\":\"A\",\"secretAccessKey\":\"S\"}");
    const s3 = try init_cmd.resolveSecretsFromEntry(allocator, std.testing.io, .{ .name = "x", .description = "", .path = "s3:bucket:/db", .s3Key = "shared-s3", .encryptionKey = "key", .geocodingKey = "geo" });
    defer init_cmd.deinitS3Credentials(allocator, s3.s3Config.?);
    try std.testing.expectEqualStrings("A", s3.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("key", s3.encryptionKeyName.?);
    try std.testing.expectEqualStrings("geo", s3.geocodingKeyName.?);
    const local = try init_cmd.resolveSecretsFromEntry(allocator, std.testing.io, .{ .name = "x", .description = "", .path = "/local", .s3Key = "shared-s3" });
    try std.testing.expect(local.s3Config == null);
    try std.testing.expect(local.encryptionKeyName == null);
}

test "resolveGeocodingApiKey reads the named vault secret, or else the trimmed GOOGLE_API_KEY" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;
    try environment.storeSecret("geo", "api-key", "vault-key");
    try environment.environ_map.put("GOOGLE_API_KEY", "  env-key\n");

    // A key name reads the vault and never the environment.
    const vaultKey = (try init_cmd.resolveGeocodingApiKey(allocator, std.testing.io, "geo")).?;
    defer allocator.free(vaultKey);
    try std.testing.expectEqualStrings("vault-key", vaultKey);
    try std.testing.expect((try init_cmd.resolveGeocodingApiKey(allocator, std.testing.io, "missing")) == null);

    // No key name (or an empty one, which is falsy) reads the environment.
    const envKey = (try init_cmd.resolveGeocodingApiKey(allocator, std.testing.io, null)).?;
    defer allocator.free(envKey);
    try std.testing.expectEqualStrings("env-key", envKey);
    const emptyNameKey = (try init_cmd.resolveGeocodingApiKey(allocator, std.testing.io, "")).?;
    defer allocator.free(emptyNameKey);
    try std.testing.expectEqualStrings("env-key", emptyNameKey);
    _ = environment.environ_map.swapRemove("GOOGLE_API_KEY");
    try std.testing.expect((try init_cmd.resolveGeocodingApiKey(allocator, std.testing.io, null)) == null);
}

test "loadDatabase loads a database by path or registered name" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;

    const root = try helpers.makeTempDir(allocator, "load-database");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);
    try helpers.copyDirectory(allocator, "../../test/dbs/v6", dbDir);
    try registerDatabases(&environment, &.{.{ .name = "MyPhotos", .description = "", .path = dbDir }});
    var stdout_capture = std.Io.Writer.Allocating.init(allocator);
    defer stdout_capture.deinit();
    utils.console.setCapture(&stdout_capture.writer, &stdout_capture.writer);
    defer utils.console.setCapture(null, null);

    var uuidGenerator = utils.random_uuid_generator.RandomUuidGenerator{};
    var timestampProvider = utils.timestamp_provider.TimestampProvider{};
    var options: init_cmd.IBaseCommandOptions = .{ .yes = true };
    var byPath = try init_cmd.loadDatabase(allocator, std.testing.io, log, dbDir, &options, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session", false);
    defer byPath.deinit(allocator);
    try std.testing.expectEqualStrings(dbDir, byPath.databaseDir);
    try std.testing.expectEqualStrings("session", byPath.sessionId);
    try std.testing.expect(try byPath.assetStorage.fileExists(allocator, std.testing.io, ".db/files.dat"));

    var byName = try init_cmd.loadDatabase(allocator, std.testing.io, log, "myphotos", &options, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session", false);
    defer byName.deinit(allocator);
    defer allocator.free(byName.databaseDir);
    try std.testing.expectEqualStrings(dbDir, byName.databaseDir);
}

//
// Expects normaliseDatabaseId to throw an error whose message contains the text.
//
fn expectNormaliseThrows(databaseId: []const u8, expectedText: []const u8) !void {
    if (init_cmd.normaliseDatabaseId(databaseId)) |_| {
        return error.TestExpectedError;
    }
    else |err| {
        try std.testing.expect(std.mem.indexOf(u8, utils.errors.errorMessage(err), expectedText) != null);
    }
}

test "no id given means the database gets an identity of its own" {
    try std.testing.expect((try init_cmd.normaliseDatabaseId(null)) == null);
}

test "a uuid is accepted" {
    try std.testing.expectEqualStrings("3f2504e0-4f89-11d3-9a0c-0305e82c3301", (try init_cmd.normaliseDatabaseId("3f2504e0-4f89-11d3-9a0c-0305e82c3301")).?);
}

test "an uppercase uuid is accepted" {
    try std.testing.expectEqualStrings("3F2504E0-4F89-11D3-9A0C-0305E82C3301", (try init_cmd.normaliseDatabaseId("3F2504E0-4F89-11D3-9A0C-0305E82C3301")).?);
}

test "surrounding whitespace is dropped, because an id gets pasted" {
    try std.testing.expectEqualStrings("3f2504e0-4f89-11d3-9a0c-0305e82c3301", (try init_cmd.normaliseDatabaseId("  3f2504e0-4f89-11d3-9a0c-0305e82c3301\n")).?);
}

test "an empty value is refused rather than quietly creating a fresh identity" {
    try expectNormaliseThrows("", "--database-id was given with no value");
    try expectNormaliseThrows("   ", "--database-id was given with no value");
}

test "something that is not a uuid is refused" {
    // A database created with a mistyped id looks fine and then refuses to sync, minutes later,
    // in a background log. Failing here puts the complaint next to the command that caused it.
    try expectNormaliseThrows("not-a-uuid", "is not a database id");
    try expectNormaliseThrows("3f2504e0-4f89-11d3-9a0c-0305e82c330", "is not a database id");
    try expectNormaliseThrows("3f2504e0-4f89-11d3-9a0c-0305e82c3301-extra", "is not a database id");
}

//
// Expects parseShareTimeoutSeconds to throw the error naming --timeout and the value given.
//
fn expectShareTimeoutRefused(text: []const u8) !void {
    if (init_cmd.parseShareTimeoutSeconds(text)) |_| {
        return error.TestExpectedError;
    }
    else |err| {
        const expected = try std.fmt.allocPrint(std.testing.allocator, "--timeout must be a whole number of seconds, at least 1, but \"{s}\" was given.", .{text});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, utils.errors.errorMessage(err));
    }
}

test "no --timeout value means the default of 60 seconds" {
    try std.testing.expectEqual(@as(i64, 60), try init_cmd.parseShareTimeoutSeconds(null));
}

test "a whole number of seconds is accepted for --timeout" {
    try std.testing.expectEqual(@as(i64, 5), try init_cmd.parseShareTimeoutSeconds("5"));
    try std.testing.expectEqual(@as(i64, 1), try init_cmd.parseShareTimeoutSeconds("1"));
}

test "a --timeout that is not a whole number of at least 1 is refused, naming the option and the value" {
    try expectShareTimeoutRefused("0");
    try expectShareTimeoutRefused("-1");
    try expectShareTimeoutRefused("1.5");
    try expectShareTimeoutRefused("abc");
    try expectShareTimeoutRefused("");
}

test "createDatabase creates an empty database with the given identity" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;

    const root = try helpers.makeTempDir(allocator, "create-database");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);

    var uuidGenerator = utils.random_uuid_generator.RandomUuidGenerator{};
    var timestampProvider = utils.timestamp_provider.TimestampProvider{};
    var options: init_cmd.ICreateCommandOptions = .{ .base = .{ .yes = true }, .databaseId = " 3f2504e0-4f89-11d3-9a0c-0305e82c3301 " };
    var created = try init_cmd.createDatabase(allocator, std.testing.io, log, dbDir, &options, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session");
    defer created.deinit(allocator);
    try std.testing.expectEqualStrings(dbDir, created.databaseDir);
    try std.testing.expectEqualStrings("session", created.sessionId);
    try std.testing.expect(try created.assetStorage.fileExists(allocator, std.testing.io, ".db/files.dat"));
    try std.testing.expect(try created.assetStorage.fileExists(allocator, std.testing.io, "README.md"));
    try std.testing.expect(!try created.assetStorage.fileExists(allocator, std.testing.io, ".db/encryption.pub"));

    var loadOptions: init_cmd.IBaseCommandOptions = .{ .yes = true };
    var loaded = try init_cmd.loadDatabase(allocator, std.testing.io, log, dbDir, &loadOptions, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session", false);
    defer loaded.deinit(allocator);
    var tree = (try merkle_tree_zig.merkle_tree.loadTree(allocator, std.testing.io, log, ".db/files.dat", loaded.assetStorage, "FTRE")).?;
    defer tree.deinit(allocator);
    try std.testing.expectEqualStrings("3f2504e0-4f89-11d3-9a0c-0305e82c3301", tree.id);
}

test "createDatabase writes the public key marker of an encrypted database" {
    const log = utils.mute_log.MuteLog.init();
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    const allocator = std.testing.allocator;

    const privateKeyPem = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, private_key_path, allocator, .unlimited);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, public_key_path, allocator, .unlimited);
    defer allocator.free(publicKeyPem);
    const vault = try vault_zig.get_vault.getVault(vault_zig.get_vault.getDefaultVaultType());
    try vault.set(allocator, std.testing.io, .{ .name = "create-key", .type = "encryption-key", .value = privateKeyPem });
    const root = try helpers.makeTempDir(allocator, "create-database-encrypted");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const dbDir = try std.fs.path.join(allocator, &.{ root, "db" });
    defer allocator.free(dbDir);

    var uuidGenerator = utils.random_uuid_generator.RandomUuidGenerator{};
    var timestampProvider = utils.timestamp_provider.TimestampProvider{};
    var options: init_cmd.ICreateCommandOptions = .{ .base = .{ .yes = true, .key = "create-key" } };
    var created = try init_cmd.createDatabase(allocator, std.testing.io, log, dbDir, &options, uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider(), "session");
    defer created.deinit(allocator);
    const markerPath = try std.fs.path.join(allocator, &.{ dbDir, ".db", "encryption.pub" });
    defer allocator.free(markerPath);
    const marker = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, markerPath, allocator, .unlimited);
    defer allocator.free(marker);
    try std.testing.expectEqualStrings(publicKeyPem, marker);
    try std.testing.expect(try created.assetStorage.fileExists(allocator, std.testing.io, ".db/files.dat"));
}

test "cpuCount counts every CPU, like os.cpus().length, even when the process may run on only one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Windows and macOS count every CPU already.
    if (builtin.os.tag != .linux) {
        try std.testing.expectEqual(try std.Thread.getCpuCount(), try init_cmd.cpuCount(allocator, io));
        return;
    }
    const linux = std.os.linux;

    const unpinned = try init_cmd.cpuCount(allocator, io);
    try std.testing.expect(unpinned >= 1);

    // Pin this thread to the first CPU it may run on, then put its CPUs back.
    var allowed: linux.cpu_set_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &allowed));
    defer linux.sched_setaffinity(0, &allowed) catch |err| {
        std.debug.panic("Restoring the CPU affinity failed: {s}", .{@errorName(err)});
    };
    var pinned: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    for (allowed, 0..) |word, wordIndex| {
        if (word != 0) {
            pinned[wordIndex] = word & (~word +% 1);
            break;
        }
    }
    try linux.sched_setaffinity(0, &pinned);
    try std.testing.expectEqual(@as(usize, 1), try std.Thread.getCpuCount());

    try std.testing.expectEqual(unpinned, try init_cmd.cpuCount(allocator, io));
}

test "findSimilarDatabaseNames returns empty array when fuzzyMatch returns nothing" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try registerDatabases(&environment, &.{
        .{ .name = "mydb", .description = "", .path = "/path" },
    });
    const none = try init_cmd.findSimilarDatabaseNames(std.testing.allocator, std.testing.io, "zzzzzzzzzzzzzz");
    defer {
        for (none) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(none);
    }
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "findSimilarDatabaseNames returns names returned by fuzzyMatch" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try registerDatabases(&environment, &.{
        .{ .name = "my-db", .description = "", .path = "/path1" },
        .{ .name = "my-database", .description = "", .path = "/path2" },
    });
    const result = try init_cmd.findSimilarDatabaseNames(std.testing.allocator, std.testing.io, "my-databse");
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("my-database", result[0]);
}

test "findSimilarDatabaseNames calls fuzzyMatch with the query string and database names array" {
    var environment: TestEnvironment = undefined;
    try environment.init();
    defer environment.deinit();
    try registerDatabases(&environment, &.{
        .{ .name = "mydb", .description = "", .path = "/path" },
    });
    // "mydbb" is one edit from the database's name and from nothing else, so it is returned only when the name was a candidate.
    const result = try init_cmd.findSimilarDatabaseNames(std.testing.allocator, std.testing.io, "mydbb");
    defer {
        for (result) |name| {
            std.testing.allocator.free(name);
        }
        std.testing.allocator.free(result);
    }
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqualStrings("mydb", result[0]);
}
