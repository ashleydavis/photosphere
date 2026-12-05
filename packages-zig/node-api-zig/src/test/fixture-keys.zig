const std = @import("std");
const encryption = @import("encryption-zig");
const fixture_dirs = @import("fixture-dirs.zig");

//
// Loads the pre-generated 4096 bit RSA key pair "ts" of encryption-zig instead of generating a
// key, which takes hundreds of milliseconds each time.
//
pub fn loadFixtureKeyPair(allocator: std.mem.Allocator, io: std.Io) !encryption.key_utils.IKeyPair {
    const cwd = std.Io.Dir.cwd();
    const privateKeyPem = try cwd.readFileAlloc(io, fixture_dirs.KEYS_DIR ++ "/ts-private.pem", allocator, .unlimited);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try cwd.readFileAlloc(io, fixture_dirs.KEYS_DIR ++ "/ts-public.pem", allocator, .unlimited);
    defer allocator.free(publicKeyPem);
    var loaded = try encryption.key_utils.loadEncryptionKeysFromPem(allocator, &.{.{
        .privateKeyPem = privateKeyPem,
        .publicKeyPem = publicKeyPem,
    }});
    const publicKey = loaded.options.encryptionPublicKey.?;
    // The pair owns both keys, so the map's names and backing are freed here and the keys are left for IKeyPair.deinit.
    const keyMap = &loaded.options.decryptionKeyMap.?;
    const privateKey = keyMap.get("default").?;
    for (keyMap.keys()) |keyName| {
        allocator.free(keyName);
    }
    keyMap.deinit(allocator);
    return .{
        .publicKey = publicKey,
        .privateKey = privateKey,
    };
}
