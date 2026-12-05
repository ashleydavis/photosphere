const std = @import("std");
const api = @import("api-zig");
const utils = @import("utils-zig");
const vault_zig = @import("vault-zig");
const encryption = @import("encryption-zig");
const test_vault = @import("lan-share-test-vault.zig");

const resolveSecretSharePayload = api.lan_share_resolve.resolveSecretSharePayload;
const resolveDatabaseSharePayload = api.lan_share_resolve.resolveDatabaseSharePayload;
const IShareDatabaseConfig = api.lan_share.IShareDatabaseConfig;
const getVault = vault_zig.get_vault.getVault;
const errors = utils.errors;

//
// Generates an RSA private key PEM for the tests that share an encryption key. The public key is derived for
// real. 2048 bits keeps the tests fast.
//
fn generatePrivateKeyPem(allocator: std.mem.Allocator, io: std.Io) ![]const u8 {
    const keyPair = try encryption.node_crypto.generateKeyPairSync(allocator, io, 2048);
    allocator.free(keyPair.publicKey);
    return keyPair.privateKey;
}

//
// The SPKI PEM of the public half of a private key PEM (what resolveDatabaseSharePayload sends as publicKeyPem).
//
fn publicKeyPemOf(allocator: std.mem.Allocator, privateKeyPem: []const u8) ![]const u8 {
    const privateKey = try encryption.node_crypto.createPrivateKey(allocator, privateKeyPem);
    defer privateKey.destroy(allocator);
    return encryption.key_utils.exportPublicKeyToPem(allocator, encryption.node_crypto.createPublicKeyFromPrivateKey(privateKey));
}

test "resolves database payload with all secrets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    try test_vault.clearTestVault(allocator, io);
    const privateKeyPem = try generatePrivateKeyPem(allocator, io);
    defer allocator.free(privateKeyPem);
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "abc12345",
        .type = "s3-credentials",
        .value = "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\",\"endpoint\":\"https://s3.example.com\"}",
    });
    try vault.set(allocator, io, .{
        .name = "def67890",
        .type = "encryption-key",
        .value = privateKeyPem,
    });
    try vault.set(allocator, io, .{
        .name = "ghi11111",
        .type = "api-key",
        .value = "geo-key-123",
    });
    const entry: IShareDatabaseConfig = .{
        .name = "my-photos",
        .description = "Family photos",
        .path = "/data/photos",
        .origin = "https://example.com",
        .s3Key = "abc12345",
        .encryptionKey = "def67890",
        .geocodingKey = "ghi11111",
    };

    const payload = try resolveDatabaseSharePayload(allocator, io, entry, null);
    defer allocator.free(payload.encryptionKey.?.privateKeyPem);
    defer allocator.free(payload.encryptionKey.?.publicKeyPem.?);
    defer allocator.free(payload.geocodingKey.?.apiKey);
    defer allocator.free(payload.s3Credentials.?.region.?);
    defer allocator.free(payload.s3Credentials.?.accessKeyId.?);
    defer allocator.free(payload.s3Credentials.?.secretAccessKey.?);
    defer allocator.free(payload.s3Credentials.?.endpoint.?);

    try std.testing.expectEqualStrings("database", payload.type);
    try std.testing.expectEqualStrings("my-photos", payload.name);
    try std.testing.expectEqualStrings("Family photos", payload.description);
    try std.testing.expectEqualStrings("/data/photos", payload.path);
    try std.testing.expectEqualStrings("https://example.com", payload.origin.?);

    try std.testing.expectEqualStrings("abc12345", payload.s3Credentials.?.name);
    try std.testing.expectEqualStrings("us-east-1", payload.s3Credentials.?.region.?);
    try std.testing.expectEqualStrings("AKID", payload.s3Credentials.?.accessKeyId.?);
    try std.testing.expectEqualStrings("SECRET", payload.s3Credentials.?.secretAccessKey.?);
    try std.testing.expectEqualStrings("https://s3.example.com", payload.s3Credentials.?.endpoint.?);

    try std.testing.expectEqualStrings("def67890", payload.encryptionKey.?.name);
    try std.testing.expectEqualStrings(privateKeyPem, payload.encryptionKey.?.privateKeyPem);
    const expectedPublicKeyPem = try publicKeyPemOf(allocator, privateKeyPem);
    defer allocator.free(expectedPublicKeyPem);
    try std.testing.expectEqualStrings(expectedPublicKeyPem, payload.encryptionKey.?.publicKeyPem.?);

    try std.testing.expectEqualStrings("ghi11111", payload.geocodingKey.?.name);
    try std.testing.expectEqualStrings("geo-key-123", payload.geocodingKey.?.apiKey);
}

test "resolves database payload with no secrets" {
    const allocator = std.testing.allocator;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    const entry: IShareDatabaseConfig = .{
        .name = "simple-db",
        .description = "",
        .path = "/data/simple",
    };

    const payload = try resolveDatabaseSharePayload(allocator, std.testing.io, entry, null);

    try std.testing.expectEqualStrings("database", payload.type);
    try std.testing.expectEqualStrings("simple-db", payload.name);
    try std.testing.expect(payload.s3Credentials == null);
    try std.testing.expect(payload.encryptionKey == null);
    try std.testing.expect(payload.geocodingKey == null);
}

test "resolves database payload when secret ID exists but vault entry is missing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    try test_vault.clearTestVault(allocator, io);
    const entry: IShareDatabaseConfig = .{
        .name = "orphaned-db",
        .description = "",
        .path = "/data/orphaned",
        .s3Key = "missing123",
    };

    const payload = try resolveDatabaseSharePayload(allocator, io, entry, null);

    try std.testing.expect(payload.s3Credentials == null);
}

test "derives publicKeyPem from raw-PEM encryption-key value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    try test_vault.clearTestVault(allocator, io);
    const privateKeyPem = try generatePrivateKeyPem(allocator, io);
    defer allocator.free(privateKeyPem);
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "raw-pem-key",
        .type = "encryption-key",
        .value = privateKeyPem,
    });
    const entry: IShareDatabaseConfig = .{
        .name = "enc-only-db",
        .description = "",
        .path = "/data/enc",
        .encryptionKey = "raw-pem-key",
    };

    const payload = try resolveDatabaseSharePayload(allocator, io, entry, null);
    defer allocator.free(payload.encryptionKey.?.privateKeyPem);
    defer allocator.free(payload.encryptionKey.?.publicKeyPem.?);

    try std.testing.expectEqualStrings(privateKeyPem, payload.encryptionKey.?.privateKeyPem);
    try std.testing.expect(std.mem.startsWith(u8, payload.encryptionKey.?.publicKeyPem.?, "-----BEGIN PUBLIC KEY-----\n"));
    const expectedPublicKeyPem = try publicKeyPemOf(allocator, privateKeyPem);
    defer allocator.free(expectedPublicKeyPem);
    try std.testing.expectEqualStrings(expectedPublicKeyPem, payload.encryptionKey.?.publicKeyPem.?);
}

//
// Credentials stored without a region are shared without one (the field is left out of the payload).
//
test "S3 credentials without a region are shared without one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    try test_vault.clearTestVault(allocator, io);
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "no-region",
        .type = "s3-credentials",
        .value = "{\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\"}",
    });
    const entry: IShareDatabaseConfig = .{
        .name = "db",
        .description = "",
        .path = "s3:bucket",
        .s3Key = "no-region",
    };

    const payload = try resolveDatabaseSharePayload(allocator, io, entry, null);
    defer allocator.free(payload.s3Credentials.?.accessKeyId.?);
    defer allocator.free(payload.s3Credentials.?.secretAccessKey.?);
    try std.testing.expect(payload.s3Credentials.?.region == null);
    try std.testing.expectEqualStrings("AKID", payload.s3Credentials.?.accessKeyId.?);
    try std.testing.expectEqualStrings("SECRET", payload.s3Credentials.?.secretAccessKey.?);
    try std.testing.expect(payload.s3Credentials.?.endpoint == null);
}

test "an S3 secret with a repeated key is read with its last value, as JSON.parse reads it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    try test_vault.clearTestVault(allocator, io);
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "repeated",
        .type = "s3-credentials",
        .value = "{\"region\":\"first\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\",\"region\":\"second\"}",
    });
    const entry: IShareDatabaseConfig = .{
        .name = "db",
        .description = "",
        .path = "s3:bucket",
        .s3Key = "repeated",
    };

    const payload = try resolveDatabaseSharePayload(allocator, io, entry, null);
    defer allocator.free(payload.s3Credentials.?.region.?);
    defer allocator.free(payload.s3Credentials.?.accessKeyId.?);
    defer allocator.free(payload.s3Credentials.?.secretAccessKey.?);
    try std.testing.expectEqualStrings("second", payload.s3Credentials.?.region.?);
}

test "resolves secret share payload" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "abc12345",
        .type = "s3-credentials",
        .value = "{\"region\":\"us-east-1\",\"accessKeyId\":\"AKID\",\"secretAccessKey\":\"SECRET\"}",
    });

    const payload = try resolveSecretSharePayload(allocator, io, "abc12345", null);
    defer allocator.free(payload.secretType);
    defer allocator.free(payload.value);

    try std.testing.expectEqualStrings("secret", payload.type);
    try std.testing.expectEqualStrings("s3-credentials", payload.secretType);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload.value, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("us-east-1", parsed.value.object.get("region").?.string);
}

test "resolves secret share payload throws when secret not found" {
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();

    try std.testing.expectError(error.Thrown, resolveSecretSharePayload(std.testing.allocator, std.testing.io, "nonexistent", null));
    try std.testing.expectEqualStrings("Secret \"nonexistent\" not found in vault.", errors.lastErrorMessage());
}

//
// Resolves the share payload of a database whose S3 credentials secret holds the value.
//
fn resolveWithS3Value(allocator: std.mem.Allocator, io: std.Io, value: []const u8) !api.lan_share.IDatabaseSharePayload {
    try test_vault.clearTestVault(allocator, io);
    const vault = try getVault("plaintext");
    try vault.set(allocator, io, .{
        .name = "odd-credentials",
        .type = "s3-credentials",
        .value = value,
    });
    const entry: IShareDatabaseConfig = .{
        .name = "db",
        .description = "",
        .path = "s3:bucket",
        .s3Key = "odd-credentials",
    };
    return resolveDatabaseSharePayload(allocator, io, entry, null);
}

test "S3 credentials that are not an object share no fields, like reading properties of a primitive" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();

    const payload = try resolveWithS3Value(allocator, io, "42");
    try std.testing.expectEqualStrings("odd-credentials", payload.s3Credentials.?.name);
    try std.testing.expect(payload.s3Credentials.?.region == null);
    try std.testing.expect(payload.s3Credentials.?.accessKeyId == null);
}

test "S3 credentials of null throw like reading a property of null" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();

    try std.testing.expectError(error.Thrown, resolveWithS3Value(allocator, io, "null"));
    try std.testing.expectEqualStrings("TypeError: Cannot read properties of null (reading 'region')", errors.lastErrorMessage());
}

test "an S3 credentials field that is not text is refused" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_vault.useTestVault();
    defer test_vault.useRealEnvironment();

    try std.testing.expectError(error.Thrown, resolveWithS3Value(allocator, io, "{\"region\":5}"));
    try std.testing.expectEqualStrings("The S3 credentials \"odd-credentials\" have a \"region\" field that is not text.", errors.lastErrorMessage());
}
