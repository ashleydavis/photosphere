const std = @import("std");
const crypto = @import("node-crypto.zig");

//
// Map of key identifier to private key for decryption.
// Use "default" for old-format files (no header). Use hex-encoded SHA-256 of
// the public key for new-format files (header contains key hash).
// (Keys are looked up with get() and added with put().)
//
pub const IPrivateKeyMap = std.StringArrayHashMapUnmanaged(*const crypto.PrivateKey);

//
// Frees a key map's keys and the private keys it holds, once each, then the map itself.
//
pub fn deinitPrivateKeyMap(allocator: std.mem.Allocator, keyMap: *IPrivateKeyMap) void {
    for (keyMap.keys()) |key| {
        allocator.free(key);
    }
    for (keyMap.values(), 0..) |privateKey, index| {
        var alreadyFreed = false;
        for (keyMap.values()[0..index]) |earlier| {
            if (earlier == privateKey) {
                alreadyFreed = true;
            }
        }
        if (!alreadyFreed) {
            privateKey.destroy(allocator);
        }
    }
    keyMap.deinit(allocator);
}

//
// Options for creating storage with encryption.
//
pub const IStorageOptions = struct {
    //
    // Public key used when writing new encrypted data.
    // Must correspond to the "default" private key in decryptionKeyMap.
    //
    encryptionPublicKey: ?*const crypto.PublicKey = null,

    //
    // Map of key identifier to private key for decryption.
    // The "default" entry is used for old-format files (no header).
    //
    decryptionKeyMap: ?IPrivateKeyMap = null,

    //
    // Frees the keys and the map this options value owns. The public key must be a key of its own,
    // not the public half of one of the private keys.
    //
    pub fn deinit(self: *IStorageOptions, allocator: std.mem.Allocator) void {
        if (self.encryptionPublicKey) |publicKey| {
            publicKey.destroy(allocator);
        }
        if (self.decryptionKeyMap) |*keyMap| {
            deinitPrivateKeyMap(allocator, keyMap);
        }
    }
};
