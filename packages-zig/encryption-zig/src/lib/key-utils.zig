const std = @import("std");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const crypto = @import("node-crypto.zig");
const encryption_types = @import("encryption-types.zig");

//
// Names used from other files.
//
const IStorageOptions = encryption_types.IStorageOptions;
const IPrivateKeyMap = encryption_types.IPrivateKeyMap;

//
// Interface for key pair
//
pub const IKeyPair = struct {
    // The public key.
    publicKey: *const crypto.PublicKey,

    // The private key.
    privateKey: *const crypto.PrivateKey,

    //
    // Frees both keys.
    //
    pub fn deinit(self: *const IKeyPair, allocator: std.mem.Allocator) void {
        self.publicKey.destroy(allocator);
        self.privateKey.destroy(allocator);
    }
};

//
// An RSA key pair stored as PEM strings.
//
pub const IEncryptionKeyPem = struct {
    // PEM-encoded PKCS#8 private key.
    privateKeyPem: []const u8,

    // PEM-encoded SPKI public key.
    publicKeyPem: []const u8,
};

//
// The result of loadEncryptionKeysFromPem: the storage options and whether the storage is encrypted.
//
pub const ILoadedEncryptionKeys = struct {
    // Storage options with encryption keys (empty when not encrypted).
    options: IStorageOptions,

    // True when at least one key was loaded.
    isEncrypted: bool,

    //
    // Frees the keys the options own.
    //
    pub fn deinit(self: *ILoadedEncryptionKeys, allocator: std.mem.Allocator) void {
        self.options.deinit(allocator);
    }
};

//
// Generate a new RSA key pair
//
// @returns The generated key pair
//
pub fn generateKeyPair(allocator: std.mem.Allocator, io: std.Io) !IKeyPair {
    const generated = try crypto.generateKeyPairSync(allocator, io, 4096);
    defer generated.deinit(allocator);
    const publicKey = try crypto.createPublicKey(allocator, generated.publicKey);
    errdefer publicKey.destroy(allocator);

    return IKeyPair{
        .publicKey = publicKey,
        .privateKey = try crypto.createPrivateKey(allocator, generated.privateKey),
    };
}

//
// Save a key pair to files: the private key at keyFilePath and the public key beside it at keyFilePath plus ".pub".
//
// @param keyPair The key pair to save
// @param keyFilePath Path to save the private key
//
pub fn saveKeyPair(allocator: std.mem.Allocator, io: std.Io, keyPair: IKeyPair, keyFilePath: []const u8) !void {
    const privateKeyPem = try crypto.exportPrivateKey(allocator, keyPair.privateKey, .pem);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try crypto.exportPublicKey(allocator, keyPair.publicKey, .pem);
    defer allocator.free(publicKeyPem);

    try node_utils.fs.ensureFileDir(io, keyFilePath);

    try node_utils.node_fs.writeFile(io, keyFilePath, privateKeyPem);

    const publicKeyPath = try std.mem.concat(allocator, u8, &.{ keyFilePath, ".pub" });
    defer allocator.free(publicKeyPath);
    try node_utils.node_fs.writeFile(io, publicKeyPath, publicKeyPem);
}

//
// Load a private key from a file
//
// @param keyFilePath Path to the private key file
// @returns The loaded private key or null if the file doesn't exist
//
pub fn loadPrivateKey(allocator: std.mem.Allocator, io: std.Io, keyFilePath: []const u8) ?*const crypto.PrivateKey {
    if (!node_utils.fs.pathExists(io, keyFilePath)) {
        return null;
    }

    const privateKeyPem = node_utils.node_fs.readFile(allocator, io, keyFilePath) catch |err| {
        utils.console.errorFormat("Error loading private key from {s}: {s}: {s}", .{ keyFilePath, utils.errors.errorName(err), utils.errors.errorMessage(err) });
        return null;
    };
    defer allocator.free(privateKeyPem);
    return crypto.createPrivateKey(allocator, privateKeyPem) catch |err| {
        utils.console.errorFormat("Error loading private key from {s}: {s}: {s}", .{ keyFilePath, utils.errors.errorName(err), utils.errors.errorMessage(err) });
        return null;
    };
}

//
// Load a public key from a file
//
// @param keyFilePath Path to the public key file (typically ends with .pub)
// @returns The loaded public key or null if the file doesn't exist
//
pub fn loadPublicKey(allocator: std.mem.Allocator, io: std.Io, keyFilePath: []const u8) ?*const crypto.PublicKey {
    if (!node_utils.fs.pathExists(io, keyFilePath)) {
        return null;
    }

    const publicKeyPem = node_utils.node_fs.readFile(allocator, io, keyFilePath) catch |err| {
        utils.console.errorFormat("Error loading public key from {s}: {s}: {s}", .{ keyFilePath, utils.errors.errorName(err), utils.errors.errorMessage(err) });
        return null;
    };
    defer allocator.free(publicKeyPem);
    return crypto.createPublicKey(allocator, publicKeyPem) catch |err| {
        utils.console.errorFormat("Error loading public key from {s}: {s}: {s}", .{ keyFilePath, utils.errors.errorName(err), utils.errors.errorMessage(err) });
        return null;
    };
}

//
// Loads or generates a key pair
//
// @param keyFilePath Path to the private key file
// @param generate Whether to generate a new key pair if none exists
// @returns The key pair or null if no keys exist and generation is disabled
//
pub fn loadOrGenerateKeyPair(allocator: std.mem.Allocator, io: std.Io, keyFilePath: []const u8, generate: bool) !?IKeyPair {
    const privateKey = loadPrivateKey(allocator, io, keyFilePath);
    const publicKeyPath = try std.mem.concat(allocator, u8, &.{ keyFilePath, ".pub" });
    defer allocator.free(publicKeyPath);
    const publicKey = loadPublicKey(allocator, io, publicKeyPath);

    if (privateKey != null and publicKey != null) {
        return IKeyPair{
            .privateKey = privateKey.?,
            .publicKey = publicKey.?,
        };
    }

    // A half pair is not usable, and the half that loaded still owns memory.
    if (privateKey) |key| {
        key.destroy(allocator);
    }
    if (publicKey) |key| {
        key.destroy(allocator);
    }

    if (generate) {
        const keyPair = try generateKeyPair(allocator, io);
        errdefer keyPair.deinit(allocator);
        try saveKeyPair(allocator, io, keyPair, keyFilePath);
        return keyPair;
    }

    return null;
}

//
// Export a public key to SPKI PEM string (same format as .pub files and .db/encryption.pub).
//
pub fn exportPublicKeyToPem(allocator: std.mem.Allocator, publicKey: *const crypto.PublicKey) ![]u8 {
    return crypto.exportPublicKey(allocator, publicKey, .pem);
}

//
// Returns a 32-byte SHA-256 hash of the public key (SPKI format).
// Used in the encrypted file header to identify which key encrypted the file.
//
pub fn hashPublicKey(allocator: std.mem.Allocator, publicKey: *const crypto.PublicKey) ![32]u8 {
    const spki = try crypto.exportPublicKey(allocator, publicKey, .der);
    defer allocator.free(spki);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(spki, &digest, .{});
    return digest;
}

//
// Load encryption keys from PEM strings without touching the filesystem.
// Accepts an array of { privateKeyPem, publicKeyPem } objects.
// The first entry becomes the default encryption (write) key.
//
// @param keyPems Array of PEM key pair objects
// @returns Storage options with encryption keys, or empty object if array is empty
//
pub fn loadEncryptionKeysFromPem(allocator: std.mem.Allocator, keyPems: []const IEncryptionKeyPem) !ILoadedEncryptionKeys {
    if (keyPems.len == 0) {
        return ILoadedEncryptionKeys{
            .options = .{},
            .isEncrypted = false,
        };
    }

    var decryptionKeyMap: IPrivateKeyMap = .empty;
    var encryptionPublicKey: ?*const crypto.PublicKey = null;
    var pendingPrivateKey: ?*const crypto.PrivateKey = null;
    var pendingPublicKey: ?*const crypto.PublicKey = null;
    var pendingKeyName: ?[]u8 = null;
    var built = false;
    defer if (!built) {
        if (pendingKeyName) |name| {
            allocator.free(name);
        }
        if (pendingPrivateKey) |key| {
            key.destroy(allocator);
        }
        if (pendingPublicKey) |key| {
            key.destroy(allocator);
        }
        if (encryptionPublicKey) |key| {
            key.destroy(allocator);
        }
        encryption_types.deinitPrivateKeyMap(allocator, &decryptionKeyMap);
    };

    for (keyPems, 0..) |keyPem, index| {
        const privateKey = try crypto.createPrivateKey(allocator, keyPem.privateKeyPem);
        pendingPrivateKey = privateKey;
        const publicKey = try crypto.createPublicKey(allocator, keyPem.publicKeyPem);
        pendingPublicKey = publicKey;

        const keyHash = try hashPublicKey(allocator, publicKey);
        const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(keyHash, .lower));
        pendingKeyName = keyHashHex;
        try decryptionKeyMap.put(allocator, keyHashHex, privateKey);
        pendingKeyName = null;
        pendingPrivateKey = null;

        if (index == 0) {
            const defaultKeyName = try allocator.dupe(u8, "default");
            pendingKeyName = defaultKeyName;
            try decryptionKeyMap.put(allocator, defaultKeyName, privateKey);
            pendingKeyName = null;
            encryptionPublicKey = publicKey;
            pendingPublicKey = null;
        }
        else {
            publicKey.destroy(allocator);
            pendingPublicKey = null;
        }
    }

    if (encryptionPublicKey == null or decryptionKeyMap.get("default") == null) {
        return ILoadedEncryptionKeys{
            .options = .{},
            .isEncrypted = false,
        };
    }

    built = true;
    return ILoadedEncryptionKeys{
        .options = .{
            .decryptionKeyMap = decryptionKeyMap,
            .encryptionPublicKey = encryptionPublicKey,
        },
        .isEncrypted = true,
    };
}

//
// Load encryption keys for storage
//
// @param keyPaths Array of paths to key files (first is default/write key)
// @param generateKey Whether to generate a key if it doesn't exist
// @returns Storage options with encryption keys, or empty object if no key provided
//
pub fn loadEncryptionKeys(allocator: std.mem.Allocator, io: std.Io, keyPaths: []const []const u8, generateKey: bool) !ILoadedEncryptionKeys {
    if (keyPaths.len == 0) {
        return ILoadedEncryptionKeys{
            .options = .{},
            .isEncrypted = false,
        };
    }

    var decryptionKeyMap: IPrivateKeyMap = .empty;
    var encryptionPublicKey: ?*const crypto.PublicKey = null;
    var pendingPrivateKey: ?*const crypto.PrivateKey = null;
    var pendingPublicKey: ?*const crypto.PublicKey = null;
    var pendingKeyName: ?[]u8 = null;
    var built = false;
    defer if (!built) {
        if (pendingKeyName) |name| {
            allocator.free(name);
        }
        if (pendingPrivateKey) |key| {
            key.destroy(allocator);
        }
        if (pendingPublicKey) |key| {
            key.destroy(allocator);
        }
        if (encryptionPublicKey) |key| {
            key.destroy(allocator);
        }
        encryption_types.deinitPrivateKeyMap(allocator, &decryptionKeyMap);
    };

    for (keyPaths, 0..) |keyPath, index| {
        if (generateKey) {
            const keyPair = (try loadOrGenerateKeyPair(allocator, io, keyPath, true)) orelse {
                return utils.errors.throwError("Failed to generate key pair at {s}", .{keyPath});
            };
            pendingPrivateKey = keyPair.privateKey;
            pendingPublicKey = keyPair.publicKey;

            const keyHash = try hashPublicKey(allocator, keyPair.publicKey);
            const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(keyHash, .lower));
            pendingKeyName = keyHashHex;
            try decryptionKeyMap.put(allocator, keyHashHex, keyPair.privateKey);
            pendingKeyName = null;
            pendingPrivateKey = null;

            if (index == 0) {
                const defaultKeyName = try allocator.dupe(u8, "default");
                pendingKeyName = defaultKeyName;
                try decryptionKeyMap.put(allocator, defaultKeyName, keyPair.privateKey);
                pendingKeyName = null;
                encryptionPublicKey = keyPair.publicKey;
                pendingPublicKey = null;
            }
            else {
                keyPair.publicKey.destroy(allocator);
                pendingPublicKey = null;
            }
        }
        else {
            const privateKey = loadPrivateKey(allocator, io, keyPath) orelse {
                return utils.errors.throwFatalError("Private key not found: {s}\nUse --generate-key to create a new key or specify an existing key file either in the current directory or in the ~/.config/photosphere/keys directory.", .{keyPath});
            };
            pendingPrivateKey = privateKey;

            const publicKeyPath = try std.mem.concat(allocator, u8, &.{ keyPath, ".pub" });
            const loadedPublicKey = loadPublicKey(allocator, io, publicKeyPath);
            allocator.free(publicKeyPath);
            const publicKey = loadedPublicKey orelse blk: {
                const copied = try allocator.create(crypto.PublicKey);
                errdefer allocator.destroy(copied);
                copied.* = .{
                    .spki = try allocator.dupe(u8, privateKey.public_key.spki),
                    .is_rsa = privateKey.public_key.is_rsa,
                    .modulus_length = privateKey.public_key.modulus_length,
                };
                break :blk copied;
            };
            pendingPublicKey = publicKey;

            const keyHash = try hashPublicKey(allocator, publicKey);
            const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(keyHash, .lower));
            pendingKeyName = keyHashHex;
            try decryptionKeyMap.put(allocator, keyHashHex, privateKey);
            pendingKeyName = null;
            pendingPrivateKey = null;

            if (index == 0) {
                const defaultKeyName = try allocator.dupe(u8, "default");
                pendingKeyName = defaultKeyName;
                try decryptionKeyMap.put(allocator, defaultKeyName, privateKey);
                pendingKeyName = null;
                encryptionPublicKey = publicKey;
                pendingPublicKey = null;
            }
            else {
                publicKey.destroy(allocator);
                pendingPublicKey = null;
            }
        }
    }

    if (encryptionPublicKey == null or decryptionKeyMap.get("default") == null) {
        return ILoadedEncryptionKeys{
            .options = .{},
            .isEncrypted = false,
        };
    }

    built = true;
    return ILoadedEncryptionKeys{
        .options = .{
            .decryptionKeyMap = decryptionKeyMap,
            .encryptionPublicKey = encryptionPublicKey,
        },
        .isEncrypted = true,
    };
}
