const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const vault_zig = @import("vault-zig");
const node_utils = @import("node-utils-zig");
const storage_zig = @import("storage-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const openStorage = node_api.open_storage.openStorage;

//
// Installs the environment and points the config dir at a new directory with the given databases.toml.
//
fn setup(allocator: std.mem.Allocator, io: std.Io, databasesToml: []const u8) ![]const u8 {
    const configDir = try temp_dirs.makeTempDir(allocator, io, "open-storage-config");
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    if (databasesToml.len > 0) {
        const configPath = try std.fs.path.join(allocator, &.{ configDir, "databases.toml" });
        defer allocator.free(configPath);
        try test_files.writeFile(io, configPath, databasesToml);
    }
    return configDir;
}

test "forwards databasePath, encryptionKey, and s3Key to resolveStorageCredentials" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const vault = try vault_zig.get_vault.getVault("plaintext");
    try vault.set(allocator, io, .{ .name = "open-storage-s3", .type = "s3-credentials", .value = "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\"}" });

    const result = try openStorage(allocator, io, log, "", "s3:bucket:/prefix", fixture_dirs.KEYS_DIR ++ "/ts-private.pem", "open-storage-s3", null);
    // The result owns the S3 strings it resolved from the vault, and its deinit frees them.
    defer result.deinit(allocator);

    try std.testing.expectEqualStrings("AKID", result.s3Config.?.accessKeyId);
    try std.testing.expectEqual(@as(usize, 1), result.encryptionKeyPems.len);
}

test "passes the resolved encryption PEMs to loadEncryptionKeysFromPem" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const dir = try temp_dirs.makeTempDir(allocator, io, "open-storage-encrypted");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);

    const result = try openStorage(allocator, io, log, "", dir, fixture_dirs.KEYS_DIR ++ "/ts-private.pem", null, null);
    defer result.deinit(allocator);

    try std.testing.expect(result.storageOptions.encryptionPublicKey != null);
    try std.testing.expect(result.storageOptions.decryptionKeyMap.?.get("default") != null);

    // The storage encrypts what it writes and the raw storage does not.
    try result.storage.write(allocator, io, "file.txt", null, "secret data");
    const rawData = (try result.rawStorage.read(allocator, io, log, "file.txt")).?;
    defer allocator.free(rawData);
    try std.testing.expect(!std.mem.eql(u8, rawData, "secret data"));
    const decryptedData = (try result.storage.read(allocator, io, log, "file.txt")).?;
    defer allocator.free(decryptedData);
    try std.testing.expectEqualStrings("secret data", decryptedData);
}

test "passes the resolved s3Config and storage options into createStorage" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "[[databases]]\nname = \"db\"\ndescription = \"\"\npath = \"s3:bucket/prefix\"\ns3_key = \"open-storage-registered\"\n");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const vault = try vault_zig.get_vault.getVault("plaintext");
    try vault.set(allocator, io, .{ .name = "open-storage-registered", .type = "s3-credentials", .value = "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\"}" });

    const result = try openStorage(allocator, io, log, "", "s3:bucket/prefix", null, null, null);
    // The result owns the S3 strings it resolved from the vault, and its deinit frees them.
    defer result.deinit(allocator);

    try std.testing.expectEqualStrings("us-east-1", result.s3Config.?.region.?);
    try std.testing.expectEqualStrings("s3:/bucket/prefix", result.storage.location);
}

test "returns storage, rawStorage, encryptionKeyPems, s3Config, storageOptions, and googleApiKey" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dir = try temp_dirs.makeTempDir(allocator, io, "open-storage-all");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const databasesToml = try node_utils.toml.stringifyStruct(allocator, .{
        .databases = .{
            .{
                .name = "db",
                .description = "",
                .path = dir,
                .geocoding_key = "open-storage-geo",
            },
        },
    });
    defer allocator.free(databasesToml);
    const configDir = try setup(allocator, io, databasesToml);
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const vault = try vault_zig.get_vault.getVault("plaintext");
    try vault.set(allocator, io, .{ .name = "open-storage-geo", .type = "api-key", .value = "google-api-key" });

    const result = try openStorage(allocator, io, log, "", dir, null, null, null);
    // The resolved API key is the caller's to free; openStorage's result keeps it but does not own it.
    defer if (result.googleApiKey) |googleApiKey| {
        allocator.free(googleApiKey);
    };
    defer result.deinit(allocator);

    try std.testing.expectEqualStrings("google-api-key", result.googleApiKey.?);
    try std.testing.expect(result.s3Config == null);
    try std.testing.expectEqual(@as(usize, 0), result.encryptionKeyPems.len);
    try std.testing.expect(result.storageOptions.encryptionPublicKey == null);

    // The location is `pathJoin("fs:", path)` with forward slashes, so on Windows it reads "fs:/C:/...".
    const forwardSlashDir = try allocator.dupe(u8, dir);
    defer allocator.free(forwardSlashDir);
    std.mem.replaceScalar(u8, forwardSlashDir, '\\', '/');
    const expectedLocation = try storage_zig.storage_factory.pathJoin(allocator, &.{ "fs:", forwardSlashDir });
    defer allocator.free(expectedLocation);
    try std.testing.expectEqualStrings(expectedLocation, result.storage.location);
    try std.testing.expectEqualStrings(expectedLocation, result.rawStorage.location);
}

test "works without encryptionKey or s3Key arguments" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);

    const result = try openStorage(allocator, io, log, "", "/some/path", null, null, null);
    defer result.deinit(allocator);

    try std.testing.expect(result.s3Config == null);
    try std.testing.expectEqual(@as(usize, 0), result.encryptionKeyPems.len);
}

test "opens a short name in the base directory it is given" {
    const log = MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const configDir = try setup(allocator, io, "");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    const baseDir = try temp_dirs.makeTempDir(allocator, io, "open-storage-base");
    defer allocator.free(baseDir);
    defer temp_dirs.removeTempDir(io, baseDir);

    const result = try openStorage(allocator, io, log, baseDir, "my-photos", null, null, null);
    defer result.deinit(allocator);

    // The location is `pathJoin("fs:", path)` with forward slashes, so on Windows it reads "fs:/C:/...".
    const forwardSlashDir = try std.fs.path.join(allocator, &.{ baseDir, "my-photos" });
    defer allocator.free(forwardSlashDir);
    std.mem.replaceScalar(u8, forwardSlashDir, '\\', '/');
    const expectedLocation = try storage_zig.storage_factory.pathJoin(allocator, &.{ "fs:", forwardSlashDir });
    defer allocator.free(expectedLocation);
    try std.testing.expectEqualStrings(expectedLocation, result.storage.location);
    try std.testing.expectEqualStrings(expectedLocation, result.rawStorage.location);
}
