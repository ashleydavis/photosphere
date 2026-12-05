const std = @import("std");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const fixtures = @import("fixtures.zig");

//
// Golden interop tests against the committed fixtures, in both directions.
// The Zig output is checked against the header, lengths and PEM layout of those fixtures and decrypted back with the
// fixture keys.
//

const crypto = encryption.node_crypto;
const key_utils = encryption.key_utils;
const encrypt_buffer = encryption.encrypt_buffer;
const encrypt_stream = encryption.encrypt_stream;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;

//
// The plaintext sizes covered by the fixtures.
//
const sizes = [_]usize{ 0, 1, 15, 16, 17, 1048576 };

//
// The size whose plaintext and legacy ciphertext are not stored in the fixtures.
//
const large_size = 1048576;

//
// Builds a key map with "default" and the hash of the key.
//
fn buildKeyMap(allocator: std.mem.Allocator, privateKey: *const crypto.PrivateKey) !IPrivateKeyMap {
    const publicKey = crypto.createPublicKeyFromPrivateKey(privateKey);
    const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, publicKey), .lower));
    var keyMap: IPrivateKeyMap = .empty;
    try keyMap.put(allocator, try allocator.dupe(u8, "default"), privateKey);
    try keyMap.put(allocator, keyHashHex, privateKey);
    return keyMap;
}

//
// Reads a fixture whose name holds a number (for example "new-{size}.bin").
//
fn readSizedFixture(allocator: std.mem.Allocator, comptime format: []const u8, size: usize) ![]u8 {
    const fileName = try std.fmt.allocPrint(allocator, format, .{size});
    defer allocator.free(fileName);
    return fixtures.readFixture(allocator, fileName);
}

//
// Decrypts data through a decryption stream.
//
fn decryptThroughStream(allocator: std.mem.Allocator, keyMap: *const IPrivateKeyMap, encrypted: []const u8) ![]u8 {
    const input = try allocator.create(std.Io.Reader);
    defer allocator.destroy(input);
    input.* = std.Io.Reader.fixed(encrypted);
    const decryptionStream = try encrypt_stream.createDecryptionStream(allocator, keyMap, input);
    defer decryptionStream.destroy(allocator);
    return fixtures.readAll(allocator, decryptionStream.reader());
}

//
// Encrypts data through an encryption stream.
//
fn encryptThroughStream(allocator: std.mem.Allocator, publicKey: *const crypto.PublicKey, plain: []const u8) ![]u8 {
    const input = try allocator.create(std.Io.Reader);
    defer allocator.destroy(input);
    input.* = std.Io.Reader.fixed(plain);
    const encryptionStream = try encrypt_stream.createEncryptionStream(allocator, std.testing.io, publicKey, input);
    defer encryptionStream.destroy(allocator);
    return fixtures.readAll(allocator, encryptionStream.reader());
}

test "Zig decrypts every fixture (new format, legacy format and stream output)" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    var keyMap = try buildKeyMap(allocator, privateKey);
    defer encryption.encryption_types.deinitPrivateKeyMap(allocator, &keyMap);
    var hashOnlyMap = try keyMap.clone(allocator);
    defer hashOnlyMap.deinit(allocator);
    _ = hashOnlyMap.swapRemove("default");

    for (sizes) |size| {
        const plain = try fixtures.makePlaintext(allocator, size);
        defer allocator.free(plain);
        const newFormat = try readSizedFixture(allocator, "new-{d}.bin", size);
        defer allocator.free(newFormat);
        const decryptedBuffer = try encrypt_buffer.decryptBuffer(log, allocator, newFormat, &keyMap);
        defer allocator.free(decryptedBuffer);
        try std.testing.expectEqualSlices(u8, plain, decryptedBuffer);
        const decryptedNewFormat = try encrypt_buffer.decryptNewFormat(allocator, newFormat, &hashOnlyMap);
        defer allocator.free(decryptedNewFormat);
        try std.testing.expectEqualSlices(u8, plain, decryptedNewFormat);
        const decryptedStream = try decryptThroughStream(allocator, &keyMap, newFormat);
        defer allocator.free(decryptedStream);
        try std.testing.expectEqualSlices(u8, plain, decryptedStream);

        var legacy: []const u8 = newFormat[44..];
        var legacyFixtureOwned: ?[]u8 = null;
        defer if (legacyFixtureOwned) |data| {
            allocator.free(data);
        };
        if (size != large_size) {
            const storedPlain = try readSizedFixture(allocator, "plain-{d}.bin", size);
            defer allocator.free(storedPlain);
            try std.testing.expectEqualSlices(u8, plain, storedPlain);
            const legacyFixture = try readSizedFixture(allocator, "legacy-{d}.bin", size);
            legacyFixtureOwned = legacyFixture;
            legacy = legacyFixture;

            const streamed = try readSizedFixture(allocator, "stream-{d}.bin", size);
            defer allocator.free(streamed);
            try std.testing.expectEqual(encrypt_stream.computeEncryptedLength(size), streamed.len);
            const streamedDecrypted = try encrypt_buffer.decryptBuffer(log, allocator, streamed, &keyMap);
            defer allocator.free(streamedDecrypted);
            try std.testing.expectEqualSlices(u8, plain, streamedDecrypted);
            const streamedThrough = try decryptThroughStream(allocator, &keyMap, streamed);
            defer allocator.free(streamedThrough);
            try std.testing.expectEqualSlices(u8, plain, streamedThrough);
        }
        const legacyDecrypted = try encrypt_buffer.decryptBuffer(log, allocator, legacy, &keyMap);
        defer allocator.free(legacyDecrypted);
        try std.testing.expectEqualSlices(u8, plain, legacyDecrypted);
        const legacyDirect = try encrypt_buffer.decryptLegacy(allocator, legacy, privateKey);
        defer allocator.free(legacyDirect);
        try std.testing.expectEqualSlices(u8, plain, legacyDirect);
        const legacyStream = try decryptThroughStream(allocator, &keyMap, legacy);
        defer allocator.free(legacyStream);
        try std.testing.expectEqualSlices(u8, plain, legacyStream);
    }
}

test "Zig encrypts and decrypts its own output for every size" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    const publicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    const publicKey = try crypto.createPublicKey(allocator, publicKeyPem);
    defer publicKey.destroy(allocator);
    var keyMap = try buildKeyMap(allocator, privateKey);
    defer encryption.encryption_types.deinitPrivateKeyMap(allocator, &keyMap);
    for (sizes) |size| {
        const plain = try fixtures.makePlaintext(allocator, size);
        defer allocator.free(plain);
        const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, publicKey, plain);
        defer allocator.free(encrypted);
        try std.testing.expectEqual(encrypt_stream.computeEncryptedLength(size), encrypted.len);
        const decrypted = try encrypt_buffer.decryptBuffer(log, allocator, encrypted, &keyMap);
        defer allocator.free(decrypted);
        try std.testing.expectEqualSlices(u8, plain, decrypted);
        const throughStream = try decryptThroughStream(allocator, &keyMap, encrypted);
        defer allocator.free(throughStream);
        try std.testing.expectEqualSlices(u8, plain, throughStream);

        const streamed = try encryptThroughStream(allocator, publicKey, plain);
        defer allocator.free(streamed);
        try std.testing.expectEqual(encrypt_stream.computeEncryptedLength(size), streamed.len);
        const streamedDecrypted = try encrypt_buffer.decryptBuffer(log, allocator, streamed, &keyMap);
        defer allocator.free(streamedDecrypted);
        try std.testing.expectEqualSlices(u8, plain, streamedDecrypted);
        const streamedThrough = try decryptThroughStream(allocator, &keyMap, streamed);
        defer allocator.free(streamedThrough);
        try std.testing.expectEqualSlices(u8, plain, streamedThrough);
    }
}

//
// The 44-byte new-format header at the start of every new-<size>.bin and stream-<size>.bin fixture
// encrypted with ts-public.pem: "PSEN", version 1 (little endian), "A2CB" and the SHA-256 hash of the public key
// (ts-public-hash.hex).
//
const ts_key_header = "PSEN" ++ "\x01\x00\x00\x00" ++ "A2CB" ++
    "\x95\x12\x45\x25\x51\x10\x55\x81\x60\x76\x53\x9f\x2c\x22\x82\x12" ++
    "\x57\x39\x8d\x71\x17\x8a\x1f\x70\x96\x3e\x22\xd6\x96\x64\xbe\x2c";

//
// The length of the fixture new-<size>.bin for each entry of `sizes` (the stream fixtures have the same
// lengths): the 44-byte header, the 512-byte wrapped key, the 16-byte IV and the PKCS#7 padded ciphertext.
//
const ts_encrypted_lengths = [_]usize{ 588, 588, 588, 604, 604, 1049164 };

test "Zig output with the fixture key has the header and length of the fixtures" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    const tsPublicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(tsPublicKeyPem);
    const tsPublicKey = try crypto.createPublicKey(allocator, tsPublicKeyPem);
    defer tsPublicKey.destroy(allocator);

    // The fixtures are decrypted with a key map that holds only the key hash, so Zig output must carry that hash.
    var hashOnlyMap = try buildKeyMap(allocator, privateKey);
    defer encryption.encryption_types.deinitPrivateKeyMap(allocator, &hashOnlyMap);
    const removedDefault = hashOnlyMap.fetchSwapRemove("default").?;
    allocator.free(removedDefault.key);

    for (sizes, ts_encrypted_lengths) |size, expectedLength| {
        const plain = try fixtures.makePlaintext(allocator, size);
        defer allocator.free(plain);
        const tsEncrypted = try readSizedFixture(allocator, "new-{d}.bin", size);
        defer allocator.free(tsEncrypted);
        try std.testing.expectEqual(expectedLength, tsEncrypted.len);
        try std.testing.expectEqualSlices(u8, ts_key_header, tsEncrypted[0..ts_key_header.len]);

        const zigEncrypted = try encrypt_buffer.encryptBuffer(allocator, io, tsPublicKey, plain);
        defer allocator.free(zigEncrypted);
        try std.testing.expectEqual(expectedLength, zigEncrypted.len);
        try std.testing.expectEqualSlices(u8, ts_key_header, zigEncrypted[0..ts_key_header.len]);
        const zigDecrypted = try encrypt_buffer.decryptNewFormat(allocator, zigEncrypted, &hashOnlyMap);
        defer allocator.free(zigDecrypted);
        try std.testing.expectEqualSlices(u8, plain, zigDecrypted);
        const zigLegacy = try encrypt_buffer.decryptLegacy(allocator, zigEncrypted[ts_key_header.len..], privateKey);
        defer allocator.free(zigLegacy);
        try std.testing.expectEqualSlices(u8, plain, zigLegacy);

        const zigStream = try encryptThroughStream(allocator, tsPublicKey, plain);
        defer allocator.free(zigStream);
        try std.testing.expectEqual(expectedLength, zigStream.len);
        try std.testing.expectEqualSlices(u8, ts_key_header, zigStream[0..ts_key_header.len]);
        const zigStreamDecrypted = try decryptThroughStream(allocator, &hashOnlyMap, zigStream);
        defer allocator.free(zigStreamDecrypted);
        try std.testing.expectEqualSlices(u8, plain, zigStreamDecrypted);
        if (size != large_size) {
            const tsStream = try readSizedFixture(allocator, "stream-{d}.bin", size);
            defer allocator.free(tsStream);
            try std.testing.expectEqual(expectedLength, tsStream.len);
            try std.testing.expectEqualSlices(u8, ts_key_header, tsStream[0..ts_key_header.len]);
        }
    }
}

test "Zig-generated keys export as PEM with the layout of the fixture PEM files" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    //
    // A key pair generated by Zig, exported like the CLI does.
    //
    const keyPair = try key_utils.generateKeyPair(allocator, io);
    defer keyPair.publicKey.destroy(allocator);
    const privateKeyPem = try crypto.exportPrivateKey(allocator, keyPair.privateKey, .pem);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try key_utils.exportPublicKeyToPem(allocator, keyPair.publicKey);
    defer allocator.free(publicKeyPem);
    try std.testing.expectEqual(@as(usize, 512), keyPair.publicKey.modulusLength());

    // The PEM files re-import and re-export unchanged, and the public key derived from the private key matches.
    const reloadedPrivateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    defer reloadedPrivateKey.destroy(allocator);
    const reloadedPrivatePem = try crypto.exportPrivateKey(allocator, reloadedPrivateKey, .pem);
    defer allocator.free(reloadedPrivatePem);
    try std.testing.expectEqualStrings(privateKeyPem, reloadedPrivatePem);
    const reloadedPublicKey = try crypto.createPublicKey(allocator, publicKeyPem);
    defer reloadedPublicKey.destroy(allocator);
    const reloadedPublicPem = try key_utils.exportPublicKeyToPem(allocator, reloadedPublicKey);
    defer allocator.free(reloadedPublicPem);
    try std.testing.expectEqualStrings(publicKeyPem, reloadedPublicPem);
    const derivedPublicPem = try key_utils.exportPublicKeyToPem(allocator, crypto.createPublicKeyFromPrivateKey(reloadedPrivateKey));
    defer allocator.free(derivedPublicPem);
    try std.testing.expectEqualStrings(publicKeyPem, derivedPublicPem);

    // An RSA-4096 SPKI public key with exponent 65537 always has the same length and the same DER prefix, so the
    // Zig PEM has the length (800 bytes) and the first two lines of ts-public.pem up to where the modulus starts.
    const tsPublicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(tsPublicKeyPem);
    const spkiPrefix = "-----BEGIN PUBLIC KEY-----\nMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA";
    try std.testing.expectEqual(@as(usize, 800), tsPublicKeyPem.len);
    try std.testing.expectEqualStrings(spkiPrefix, tsPublicKeyPem[0..spkiPrefix.len]);
    try std.testing.expectEqual(@as(usize, 800), publicKeyPem.len);
    try std.testing.expectEqualStrings(spkiPrefix, publicKeyPem[0..spkiPrefix.len]);
    try std.testing.expect(std.mem.endsWith(u8, publicKeyPem, "AwEAAQ==\n-----END PUBLIC KEY-----\n"));
    try std.testing.expect(std.mem.endsWith(u8, tsPublicKeyPem, "AwEAAQ==\n-----END PUBLIC KEY-----\n"));

    // Zig output with the Zig key decrypts with the Zig private key, in the new format, the legacy format and as a stream.
    var keyMap = try buildKeyMap(allocator, keyPair.privateKey);
    defer encryption.encryption_types.deinitPrivateKeyMap(allocator, &keyMap);
    for (sizes, ts_encrypted_lengths) |size, expectedLength| {
        const plain = try fixtures.makePlaintext(allocator, size);
        defer allocator.free(plain);
        const zigEncrypted = try encrypt_buffer.encryptBuffer(allocator, io, keyPair.publicKey, plain);
        defer allocator.free(zigEncrypted);
        try std.testing.expectEqual(expectedLength, zigEncrypted.len);
        const decrypted = try encrypt_buffer.decryptBuffer(log, allocator, zigEncrypted, &keyMap);
        defer allocator.free(decrypted);
        try std.testing.expectEqualSlices(u8, plain, decrypted);
        const legacy = try encrypt_buffer.decryptLegacy(allocator, zigEncrypted[ts_key_header.len..], keyPair.privateKey);
        defer allocator.free(legacy);
        try std.testing.expectEqualSlices(u8, plain, legacy);
        const zigStream = try encryptThroughStream(allocator, keyPair.publicKey, plain);
        defer allocator.free(zigStream);
        const streamDecrypted = try decryptThroughStream(allocator, &keyMap, zigStream);
        defer allocator.free(streamDecrypted);
        try std.testing.expectEqualSlices(u8, plain, streamDecrypted);
    }
}
