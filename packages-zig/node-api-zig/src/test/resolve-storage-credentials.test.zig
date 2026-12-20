const std = @import("std");
const utils = @import("utils-zig");
const vault_zig = @import("vault-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const resolveStorageCredentials = node_api.resolve_storage_credentials.resolveStorageCredentials;
const errors = utils.errors;

//
// The environment variables the tests clear before and after each test.
//
const credential_variables = [_][]const u8{ "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_REGION", "AWS_ENDPOINT_URL", "PSI_ENCRYPTION_KEY", "GOOGLE_API_KEY" };

//
// Prepares a test: installs the environment, clears the credential variables and points the config dir at a new
// directory holding the given databases.toml (empty text means no file, like `getDatabases` returning []).
//
fn setup(allocator: std.mem.Allocator, io: std.Io, databasesToml: []const u8) ![]const u8 {
    for (credential_variables) |name| {
        try test_environment.setEnv(name, null);
    }
    const configDir = try temp_dirs.makeTempDir(allocator, io, "credentials-config");
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    if (databasesToml.len > 0) {
        const databasesTomlPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
        defer allocator.free(databasesTomlPath);
        try test_files.writeFile(io, databasesTomlPath, databasesToml);
    }
    return configDir;
}

//
// Stores a secret in the test vault.
//
fn setSecret(allocator: std.mem.Allocator, io: std.Io, name: []const u8, secretType: []const u8, value: []const u8) !void {
    const vault = try vault_zig.get_vault.getVault("plaintext");
    try vault.set(allocator, io, .{ .name = name, .type = secretType, .value = value });
}

//
// Reads one of the pre-generated keys of encryption-zig.
//
fn readKey(allocator: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
    const keyPath = try std.fs.path.join(allocator, &.{ fixture_dirs.KEYS_DIR, name });
    defer allocator.free(keyPath);
    return test_files.readFile(allocator, io, keyPath);
}

//
// A vault that returns null for the first lookups of a secret and then returns the secret, so a test can
// check that a lookup the keychain did not answer is retried.
//
const NullThenSecretVault = struct {
    // How many lookups still return null.
    nullsRemaining: u32,

    // The lookups made so far.
    getCalls: u32,

    // The secret returned once nullsRemaining reaches zero.
    secret: vault_zig.vault.ISecret,

    //
    // Returns null while nullsRemaining is above zero, then a copy of the secret.
    //
    fn get(ptr: *anyopaque, allocator: std.mem.Allocator, _: std.Io, _: []const u8) anyerror!?vault_zig.vault.ISecret {
        const self: *NullThenSecretVault = @ptrCast(@alignCast(ptr));
        self.getCalls += 1;
        if (self.nullsRemaining > 0) {
            self.nullsRemaining -= 1;
            return null;
        }
        return .{
            .name = try allocator.dupe(u8, self.secret.name),
            .type = try allocator.dupe(u8, self.secret.type),
            .value = try allocator.dupe(u8, self.secret.value),
        };
    }

    //
    // Not used by these tests.
    //
    fn set(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: vault_zig.vault.ISecret) anyerror!void {
        return error.NotSupported;
    }

    //
    // Not used by these tests.
    //
    fn list(_: *anyopaque, _: std.mem.Allocator, _: std.Io) anyerror![]vault_zig.vault.ISecret {
        return error.NotSupported;
    }

    //
    // Not used by these tests.
    //
    fn delete(_: *anyopaque, _: std.mem.Allocator, _: std.Io, _: []const u8) anyerror!void {
        return error.NotSupported;
    }

    //
    // Reports that the vault is ready.
    //
    fn checkPrereqs(_: *anyopaque, _: std.mem.Allocator, _: std.Io) anyerror!vault_zig.vault.IPrereqCheckResult {
        return .{ .ok = true, .message = null };
    }

    const vtable: vault_zig.vault.IVault.VTable = .{
        .get = get,
        .set = set,
        .list = list,
        .delete = delete,
        .checkPrereqs = checkPrereqs,
    };

    //
    // Returns the vault interface backed by this value.
    //
    fn vault(self: *NullThenSecretVault) vault_zig.vault.IVault {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "returns empty credentials for a local path with no database entry" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);

    try std.testing.expect(result.s3Config == null);
    try std.testing.expectEqual(@as(usize, 0), result.encryptionKeyPems.len);
    try std.testing.expect(result.googleApiKey == null);
}

test "does not look up S3 credentials for a non-s3: path" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\ns3_key = \"my-s3-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "my-s3-secret", "s3-credentials", "not json");

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);

    try std.testing.expect(result.s3Config == null);
}

test "loads S3 credentials from vault for an s3: path" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret", "s3-credentials", "{\"region\":\"us-west-2\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\",\"endpoint\":\"https://s3.example.com\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
        allocator.free(s3.endpoint.?);
    }

    try std.testing.expect(result.s3Config != null);
    try std.testing.expectEqualStrings("us-west-2", result.s3Config.?.region.?);
    try std.testing.expectEqualStrings("AKID", result.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("SECRET", result.s3Config.?.secretAccessKey);
    try std.testing.expectEqualStrings("https://s3.example.com", result.s3Config.?.endpoint.?);
}

test "an S3 secret with a repeated key is read with its last value" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret", "s3-credentials", "{\"region\":\"first\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\",\"region\":\"second\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
    }

    try std.testing.expectEqualStrings("second", result.s3Config.?.region.?);
}

test "falls back to AWS env vars for s3: path when vault entry is missing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    try test_environment.setEnv("AWS_REGION", "eu-central-1");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);

    try std.testing.expect(result.s3Config != null);
    try std.testing.expectEqualStrings("ENV_AKID", result.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("ENV_SECRET", result.s3Config.?.secretAccessKey);
    try std.testing.expectEqualStrings("eu-central-1", result.s3Config.?.region.?);
}

test "uses explicit s3Key argument to look up S3 credentials when the path is not registered" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "explicit-s3", "s3-credentials", "{\"region\":\"ap-southeast-2\",\"accessKeyId\":\"EXPLICIT_AKID\",\"secretAccessKey\":\"EXPLICIT_SECRET\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:other-bucket:/photos", null, "explicit-s3", null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
    }

    try std.testing.expect(result.s3Config != null);
    try std.testing.expectEqualStrings("EXPLICIT_AKID", result.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("ap-southeast-2", result.s3Config.?.region.?);
}

test "explicit s3Key argument takes priority over the databases.json entry s3Key" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"registered-s3\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "registered-s3", "s3-credentials", "{\"region\":\"us-east-2\",\"accessKeyId\":\"REGISTERED_AKID\",\"secretAccessKey\":\"REGISTERED_SECRET\"}");
    try setSecret(allocator, io, "explicit-s3-priority", "s3-credentials", "{\"region\":\"us-east-2\",\"accessKeyId\":\"EXPLICIT_AKID\",\"secretAccessKey\":\"EXPLICIT_SECRET\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, "explicit-s3-priority", null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
    }

    try std.testing.expectEqualStrings("EXPLICIT_AKID", result.s3Config.?.accessKeyId);
}

test "explicit s3Key argument is ignored for non-s3: paths" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, "explicit-s3", null);

    try std.testing.expect(result.s3Config == null);
}

test "vault entry takes priority over AWS env vars for S3 credentials" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret-vault\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret-vault", "s3-credentials", "{\"region\":\"us-west-2\",\"accessKeyId\":\"VAULT_AKID\",\"secretAccessKey\":\"VAULT_SECRET\"}");
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
    }

    try std.testing.expectEqualStrings("VAULT_AKID", result.s3Config.?.accessKeyId);
}

test "the environment credentials take their endpoint from AWS_ENDPOINT_URL" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    try test_environment.setEnv("AWS_ENDPOINT_URL", "http://127.0.0.1:9000");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);

    try std.testing.expectEqualStrings("http://127.0.0.1:9000", result.s3Config.?.endpoint.?);
}

test "the environment credentials have no endpoint when AWS_ENDPOINT_URL is not set" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);

    try std.testing.expect(result.s3Config.?.endpoint == null);
}

test "a vault entry's endpoint wins over AWS_ENDPOINT_URL" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret-endpoint\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret-endpoint", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"VAULT_AKID\",\"secretAccessKey\":\"VAULT_SECRET\",\"endpoint\":\"https://syd1.digitaloceanspaces.com\"}");
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    try test_environment.setEnv("AWS_ENDPOINT_URL", "http://127.0.0.1:9000");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    defer {
        const s3 = result.s3Config.?;
        allocator.free(s3.region.?);
        allocator.free(s3.accessKeyId);
        allocator.free(s3.secretAccessKey);
        allocator.free(s3.endpoint.?);
    }

    try std.testing.expectEqualStrings("https://syd1.digitaloceanspaces.com", result.s3Config.?.endpoint.?);
}

test "loads encryption key from vault when database entry has encryptionKey (raw PEM format)" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\nencryption_key = \"enc-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const privateKeyPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    try setSecret(allocator, io, "enc-secret", "encryption-key", privateKeyPem);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(privateKeyPem, result.encryptionKeyPems[0].privateKeyPem);
    const publicKeyPem = try readKey(allocator, io, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    try std.testing.expectEqualStrings(publicKeyPem, result.encryptionKeyPems[0].publicKeyPem);
}

test "throws when database entry encryptionKey is set but vault entry is missing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\nencryption_key = \"missing-enc\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    try std.testing.expectError(error.Thrown, resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null));
    try std.testing.expectEqualStrings("Encryption key \"missing-enc\" not found in vault", errors.lastErrorMessage());
}

test "resolves encryptionKey param as a vault secret name when it is not a file path" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const privateKeyPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    try setSecret(allocator, io, "my-enc-secret", "encryption-key", privateKeyPem);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", "my-enc-secret", null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(privateKeyPem, result.encryptionKeyPems[0].privateKeyPem);
}

test "resolves encryptionKey param as a file path when the file exists" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const keyPath = fixture_dirs.KEYS_DIR ++ "/ts2-private.pem";

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", keyPath, null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
    const privateKeyPem = try readKey(allocator, io, "ts2-private.pem");
    defer allocator.free(privateKeyPem);
    try std.testing.expectEqualStrings(privateKeyPem, result.encryptionKeyPems[0].privateKeyPem);
    const publicKeyPem = try readKey(allocator, io, "ts2-public.pem");
    defer allocator.free(publicKeyPem);
    try std.testing.expectEqualStrings(publicKeyPem, result.encryptionKeyPems[0].publicKeyPem);
}

test "encryptionKey param takes priority over database entry encryptionKey" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\nencryption_key = \"entry-enc-missing\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const privateKeyPem = try readKey(allocator, io, "ts2-private.pem");
    defer allocator.free(privateKeyPem);
    try setSecret(allocator, io, "param-enc", "encryption-key", privateKeyPem);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", "param-enc", null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqualStrings(privateKeyPem, result.encryptionKeyPems[0].privateKeyPem);
}

test "loads encryption key from PSI_ENCRYPTION_KEY env var (vault secret name) when no other source set" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const privateKeyPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    try setSecret(allocator, io, "env-enc-secret", "encryption-key", privateKeyPem);
    try test_environment.setEnv("PSI_ENCRYPTION_KEY", "env-enc-secret");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(privateKeyPem, result.encryptionKeyPems[0].privateKeyPem);
}

test "loads geocoding key from vault when database entry has geocodingKey" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\ngeocoding_key = \"geo-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "geo-secret", "api-key", "geo-api-key-123");

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.googleApiKey.?);

    try std.testing.expectEqualStrings("geo-api-key-123", result.googleApiKey.?);
}

test "falls back to GOOGLE_API_KEY env var when geocoding vault entry is missing" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("GOOGLE_API_KEY", "env-geo-key");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.googleApiKey.?);

    try std.testing.expectEqualStrings("env-geo-key", result.googleApiKey.?);
}

test "vault geocoding entry takes priority over GOOGLE_API_KEY env var" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\ngeocoding_key = \"geo-secret-priority\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "geo-secret-priority", "api-key", "vault-geo-key");
    try test_environment.setEnv("GOOGLE_API_KEY", "env-geo-key");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.googleApiKey.?);

    try std.testing.expectEqualStrings("vault-geo-key", result.googleApiKey.?);
}

test "retries a vault lookup that returns no secret and loads the key on a later attempt" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log = utils.mute_log.MuteLog.init();
    const privateKeyPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    var flakyVault: NullThenSecretVault = .{
        .nullsRemaining = 1,
        .getCalls = 0,
        .secret = .{ .name = "flaky-enc", .type = "encryption-key", .value = privateKeyPem },
    };

    const pem = try node_api.resolve_storage_credentials.resolveEncryptionKeyValue(allocator, io, log, flakyVault.vault(), "flaky-enc", "-k flag");
    defer allocator.free(pem.privateKeyPem);
    defer allocator.free(pem.publicKeyPem);

    try std.testing.expectEqual(@as(u32, 2), flakyVault.getCalls);
    try std.testing.expectEqualStrings(privateKeyPem, pem.privateKeyPem);
}

test "throws when encryptionKey value is neither a file nor a vault secret" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    try std.testing.expectError(error.Thrown, resolveStorageCredentials(allocator, io, log, "/local/db", "nonexistent", null, null));
    try std.testing.expectEqualStrings("Encryption key \"nonexistent\" (via -k flag) is neither a file path nor a vault secret name", errors.lastErrorMessage());
}

test "s3Config has undefined endpoint when not provided in vault value" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret-no-endpoint\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret-no-endpoint", "s3-credentials", "{\"region\":\"us-east-1\",\"accessKeyId\":\"AK\",\"secretAccessKey\":\"SK\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    defer {
        allocator.free(result.s3Config.?.region.?);
        allocator.free(result.s3Config.?.accessKeyId);
        allocator.free(result.s3Config.?.secretAccessKey);
    }

    try std.testing.expect(result.s3Config.?.endpoint == null);
}

//
// IS3Credentials types accessKeyId and secretAccessKey as required, so a secret that does not hold them resolves to the
// empty string. Both are credentials that cannot work either way, so the secret is still resolved rather than refused.
//
test "an S3 secret without an access key resolves to the empty string, as the required field types force" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"s3secret-no-key\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "s3secret-no-key", "s3-credentials", "{\"region\":\"us-east-1\"}");

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);
    // The secret has no access key id, so that and the secret access key are the empty string literals resolveStorageCredentials
    // fills in, not copies, and only the region was allocated for this result.
    defer allocator.free(result.s3Config.?.region.?);

    try std.testing.expectEqualStrings("", result.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("", result.s3Config.?.secretAccessKey);
    try std.testing.expectEqualStrings("us-east-1", result.s3Config.?.region.?);
}

test "resolves comma-separated encryptionKey param as multiple vault secrets" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const firstPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(firstPem);
    const secondPem = try readKey(allocator, io, "ts2-private.pem");
    defer allocator.free(secondPem);
    try setSecret(allocator, io, "key1", "encryption-key", firstPem);
    try setSecret(allocator, io, "key2", "encryption-key", secondPem);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", "key1,key2", null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);
    defer allocator.free(result.encryptionKeyPems[1].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[1].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 2), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(firstPem, result.encryptionKeyPems[0].privateKeyPem);
    try std.testing.expectEqualStrings(secondPem, result.encryptionKeyPems[1].privateKeyPem);
}

test "resolves comma-separated encryptionKey param with whitespace trimming" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const firstPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(firstPem);
    const secondPem = try readKey(allocator, io, "ts2-private.pem");
    defer allocator.free(secondPem);
    try setSecret(allocator, io, "key-a", "encryption-key", firstPem);
    try setSecret(allocator, io, "key-b", "encryption-key", secondPem);

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", " key-a , key-b ", null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);
    defer allocator.free(result.encryptionKeyPems[1].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[1].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 2), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(firstPem, result.encryptionKeyPems[0].privateKeyPem);
    try std.testing.expectEqualStrings(secondPem, result.encryptionKeyPems[1].privateKeyPem);
}

test "comma-separated encryptionKey names are trimmed of the whitespace String.prototype.trim removes" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const firstPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(firstPem);
    try setSecret(allocator, io, "key-a", "encryption-key", firstPem);

    // A no-break space and an ideographic space are whitespace to trim().
    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", "\u{00A0}key-a\u{3000},\u{3000}", null, null);
    defer allocator.free(result.encryptionKeyPems);
    defer allocator.free(result.encryptionKeyPems[0].privateKeyPem);
    defer allocator.free(result.encryptionKeyPems[0].publicKeyPem);

    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
    try std.testing.expectEqualStrings(firstPem, result.encryptionKeyPems[0].privateKeyPem);
}

test "geocoding vault entry stored as raw string" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\ngeocoding_key = \"geo-secret-raw\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "geo-secret-raw", "api-key", "geo-key-456");

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.googleApiKey.?);

    try std.testing.expectEqualStrings("geo-key-456", result.googleApiKey.?);
}

test "parseEncryptionKeyFromVaultValue derives the public key PEM like node:crypto" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const privateKeyPem = try readKey(allocator, io, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const pem = try node_api.resolve_storage_credentials.parseEncryptionKeyFromVaultValue(allocator, privateKeyPem);
    defer allocator.free(pem.publicKeyPem);
    const publicKeyPem = try readKey(allocator, io, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    try std.testing.expectEqualStrings(publicKeyPem, pem.publicKeyPem);
}

test "falls back to AWS env vars for an s3: path whose registered vault key holds no secret" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"no-such-s3-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("AWS_ACCESS_KEY_ID", "ENV_AKID");
    try test_environment.setEnv("AWS_SECRET_ACCESS_KEY", "ENV_SECRET");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null);

    try std.testing.expectEqualStrings("ENV_AKID", result.s3Config.?.accessKeyId);
    try std.testing.expectEqualStrings("ENV_SECRET", result.s3Config.?.secretAccessKey);
}

test "falls back to GOOGLE_API_KEY for a database whose registered geocoding vault key holds no secret" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"/local/db\"\ngeocoding_key = \"no-such-geocoding-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("GOOGLE_API_KEY", "env-geo-key");
    defer for (credential_variables) |name| {
        test_environment.setEnv(name, null) catch {};
    };

    const result = try resolveStorageCredentials(allocator, io, log, "/local/db", null, null, null);
    defer allocator.free(result.googleApiKey.?);

    try std.testing.expectEqualStrings("env-geo-key", result.googleApiKey.?);
}

test "throws a JSON parse error for an S3 secret that is not JSON" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:my-bucket:/photos\"\ns3_key = \"broken-s3-secret\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try setSecret(allocator, io, "broken-s3-secret", "s3-credentials", "not json");

    try std.testing.expectError(error.Thrown, resolveStorageCredentials(allocator, io, log, "s3:my-bucket:/photos", null, null, null));
    // Bun's JSON.parse names the token it stopped at; std.json names the error it stopped with.
    try std.testing.expect(std.mem.startsWith(u8, errors.lastErrorMessage(), "JSON Parse error: "));
}
