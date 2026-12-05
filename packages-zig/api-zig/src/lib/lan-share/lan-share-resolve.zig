const std = @import("std");
const utils = @import("utils-zig");
const vault_zig = @import("vault-zig");
const encryption = @import("encryption-zig");
const index = @import("index.zig");

//
// Names used from other files.
//
const getVaultWithHost = vault_zig.get_vault.getVaultWithHost;
const INativeCaller = @import("utils-zig").native_caller.INativeCaller;
const getDefaultVaultType = vault_zig.get_vault.getDefaultVaultType;
const createPrivateKey = encryption.node_crypto.createPrivateKey;
const createPublicKeyFromPrivateKey = encryption.node_crypto.createPublicKeyFromPrivateKey;
const exportPublicKeyToPem = encryption.key_utils.exportPublicKeyToPem;
const ISecretSharePayload = index.ISecretSharePayload;
const IShareDatabaseConfig = index.IShareDatabaseConfig;
const IDatabaseSharePayload = index.IDatabaseSharePayload;
const IShareS3Credentials = index.IShareS3Credentials;
const IShareEncryptionKey = index.IShareEncryptionKey;
const IShareGeocodingKey = index.IShareGeocodingKey;
const errors = utils.errors;

//
// Reads a field of the parsed S3 credentials (`parsed.region` and the like): null when the credentials
// have no such field or are not an object, and a TypeError when they are null. A field that is there but is not
// text is thrown as an error naming the secret and the field.
//
fn s3CredentialField(parsed: std.json.Value, secretName: []const u8, field: []const u8) !?[]const u8 {
    if (parsed == .null) {
        // Credentials that parse as the JSON value null have no fields to read, so this throws.
        return errors.throwError("TypeError: Cannot read properties of null (reading '{s}')", .{field});
    }
    if (parsed != .object) {
        return null;
    }
    const value = parsed.object.get(field) orelse {
        return null;
    };
    if (value != .string) {
        return errors.throwError("The S3 credentials \"{s}\" have a \"{s}\" field that is not text.", .{ secretName, field });
    }
    return value.string;
}

//
// Builds a database share payload by reading the vault to resolve all
// secret references on the given database config into full credential objects.
// The string fields of s3Credentials are copies the caller owns and must free.
//
pub fn resolveDatabaseSharePayload(allocator: std.mem.Allocator, io: std.Io, entry: IShareDatabaseConfig, host: ?INativeCaller) !IDatabaseSharePayload {
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), host);

    // Each string in the resolved credentials is a copy the caller owns, so free them if this function
    // fails after some have been duplicated.
    var s3Credentials: ?IShareS3Credentials = null;
    errdefer {
        if (s3Credentials) |credentials| {
            if (credentials.region) |value| {
                allocator.free(value);
            }
            if (credentials.accessKeyId) |value| {
                allocator.free(value);
            }
            if (credentials.secretAccessKey) |value| {
                allocator.free(value);
            }
            if (credentials.endpoint) |value| {
                allocator.free(value);
            }
        }
    }
    if (entry.s3Key != null and entry.s3Key.?.len > 0) {
        if (try vault.get(allocator, io, entry.s3Key.?)) |secret| {
            // The parse allocates its own strings, so the secret's strings are freed here.
            defer {
                allocator.free(secret.name);
                allocator.free(secret.type);
                allocator.free(secret.value);
            }
            // The last value of a repeated key is kept.
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, secret.value, .{
                .duplicate_field_behavior = .use_last,
            });
            // The payload keeps copies of the strings, so the parse is freed on leaving this block.
            defer parsed.deinit();
            // The payload owns the duplicated strings; each is assigned as soon as it is copied, so the
            // errdefer above can free whatever was copied if a later copy or step fails.
            s3Credentials = .{ .name = entry.s3Key.? };
            if (try s3CredentialField(parsed.value, entry.s3Key.?, "region")) |value| {
                s3Credentials.?.region = try allocator.dupe(u8, value);
            }
            if (try s3CredentialField(parsed.value, entry.s3Key.?, "accessKeyId")) |value| {
                s3Credentials.?.accessKeyId = try allocator.dupe(u8, value);
            }
            if (try s3CredentialField(parsed.value, entry.s3Key.?, "secretAccessKey")) |value| {
                s3Credentials.?.secretAccessKey = try allocator.dupe(u8, value);
            }
            if (try s3CredentialField(parsed.value, entry.s3Key.?, "endpoint")) |value| {
                s3Credentials.?.endpoint = try allocator.dupe(u8, value);
            }
        }
    }

    var encryptionKey: ?IShareEncryptionKey = null;
    if (entry.encryptionKey != null and entry.encryptionKey.?.len > 0) {
        if (try vault.get(allocator, io, entry.encryptionKey.?)) |secret| {
            // secret.value becomes the payload's privateKeyPem, so the payload owns it; only the name and type are freed here.
            errdefer allocator.free(secret.value);
            defer {
                allocator.free(secret.name);
                allocator.free(secret.type);
            }
            const privateKeyPem = secret.value;
            const privateKeyObj = try createPrivateKey(allocator, privateKeyPem);
            defer privateKeyObj.destroy(allocator);
            const publicKeyPem = try exportPublicKeyToPem(allocator, createPublicKeyFromPrivateKey(privateKeyObj));
            encryptionKey = .{
                .name = entry.encryptionKey.?,
                .privateKeyPem = privateKeyPem,
                .publicKeyPem = publicKeyPem,
            };
        }
    }

    var geocodingKey: ?IShareGeocodingKey = null;
    if (entry.geocodingKey != null and entry.geocodingKey.?.len > 0) {
        if (try vault.get(allocator, io, entry.geocodingKey.?)) |secret| {
            // secret.value becomes the payload's apiKey, so the payload owns it; only the name and type are freed here.
            defer {
                allocator.free(secret.name);
                allocator.free(secret.type);
            }
            geocodingKey = .{
                .name = entry.geocodingKey.?,
                .apiKey = secret.value,
            };
        }
    }

    return .{
        .type = "database",
        .name = entry.name,
        .description = entry.description,
        .path = entry.path,
        .origin = entry.origin,
        .s3Credentials = s3Credentials,
        .encryptionKey = encryptionKey,
        .geocodingKey = geocodingKey,
    };
}

//
// Builds a secret share payload by reading a vault entry by name
// and wrapping it in the share payload format.
//
pub fn resolveSecretSharePayload(allocator: std.mem.Allocator, io: std.Io, secretName: []const u8, host: ?INativeCaller) !ISecretSharePayload {
    const vault = try getVaultWithHost(allocator, getDefaultVaultType(), host);
    const secret = try vault.get(allocator, io, secretName) orelse {
        return errors.throwError("Secret \"{s}\" not found in vault.", .{secretName});
    };

    // secret.type and secret.value become the payload's fields, so the payload owns them; only the name is freed here.
    defer allocator.free(secret.name);
    return .{
        .type = "secret",
        .name = secretName,
        .secretType = secret.type,
        .value = secret.value,
    };
}
