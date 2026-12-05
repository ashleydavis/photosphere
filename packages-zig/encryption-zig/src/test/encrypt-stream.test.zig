const std = @import("std");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const fixtures = @import("fixtures.zig");

const crypto = encryption.node_crypto;
const key_utils = encryption.key_utils;
const encrypt_buffer = encryption.encrypt_buffer;
const encrypt_stream = encryption.encrypt_stream;
const constants = encryption.encryption_constants;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;

//
// The key pair and key map used by the tests (the fixture key; see encrypt-buffer.test.zig).
//
const TestKeys = struct {
    // The public key.
    publicKey: *const crypto.PublicKey,

    // The private key.
    privateKey: *const crypto.PrivateKey,

    // { default: privateKey, [hash]: privateKey }.
    keyMap: IPrivateKeyMap,

    //
    // Frees the keys and the map.
    //
    fn destroy(self: *TestKeys, allocator: std.mem.Allocator) void {
        self.publicKey.destroy(allocator);
        encryption.encryption_types.deinitPrivateKeyMap(allocator, &self.keyMap);
    }
};

//
// Loads the fixture key pair and builds the key map.
//
fn loadTestKeys(allocator: std.mem.Allocator) !TestKeys {
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    const publicKey = try crypto.createPublicKey(allocator, publicKeyPem);
    const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, publicKey), .lower));
    var keyMap: IPrivateKeyMap = .empty;
    try keyMap.put(allocator, try allocator.dupe(u8, "default"), privateKey);
    try keyMap.put(allocator, keyHashHex, privateKey);
    return TestKeys{ .publicKey = publicKey, .privateKey = privateKey, .keyMap = keyMap };
}

//
// Encrypts data through an encryption stream and reads all of the output.
//
fn encryptThroughStream(allocator: std.mem.Allocator, publicKey: *const crypto.PublicKey, plain: []const u8) ![]u8 {
    const input = try allocator.create(std.Io.Reader);
    defer allocator.destroy(input);
    input.* = std.Io.Reader.fixed(plain);
    const encryptionStream = try encrypt_stream.createEncryptionStream(allocator, std.testing.io, publicKey, input);
    defer encryptionStream.destroy(allocator);
    return fixtures.readAll(allocator, encryptionStream.reader());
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
// Feeds data to a decryption stream's transform in chunks of the given size, then flushes, and returns the output
// (exercises the header handling when chunks split the header).
//
fn decryptInChunks(allocator: std.mem.Allocator, keyMap: *const IPrivateKeyMap, encrypted: []const u8, chunkSize: usize) ![]u8 {
    const decryptionStream = try encrypt_stream.createDecryptionStream(allocator, keyMap, std.Io.Reader.ending);
    defer decryptionStream.destroy(allocator);
    const transform = &decryptionStream.transform;
    var offset: usize = 0;
    while (offset < encrypted.len) {
        const end = @min(offset + chunkSize, encrypted.len);
        try transform.transform_function(transform, encrypted[offset..end]);
        offset = end;
    }
    try transform.flush_function(transform);
    return allocator.dupe(u8, transform.pending.items);
}

test "returns correct length for empty input" {
    try std.testing.expectEqual(@as(u64, 588), encrypt_stream.computeEncryptedLength(0));
}

test "returns correct length for non-block-aligned input" {
    try std.testing.expectEqual(@as(u64, 588), encrypt_stream.computeEncryptedLength(1));
    try std.testing.expectEqual(@as(u64, 588), encrypt_stream.computeEncryptedLength(15));
    try std.testing.expectEqual(@as(u64, 604), encrypt_stream.computeEncryptedLength(17));
}

test "returns correct length for block-aligned input" {
    try std.testing.expectEqual(@as(u64, 604), encrypt_stream.computeEncryptedLength(16));
    try std.testing.expectEqual(@as(u64, 620), encrypt_stream.computeEncryptedLength(32));
}

test "matches actual encrypted stream output length" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const lengths = [_]usize{ 0, 1, 15, 16, 17, 32, 100 };
    for (lengths) |plainLength| {
        const plain = try allocator.alloc(u8, plainLength);
        defer allocator.free(plain);
        @memset(plain, 0x42);
        const encrypted = try encryptThroughStream(allocator, keys.publicKey, plain);
        defer allocator.free(encrypted);
        try std.testing.expectEqual(encrypt_stream.computeEncryptedLength(plainLength), encrypted.len);
    }
}

test "encrypts and decrypts stream with key map" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "hello stream world";
    const encrypted = try encryptThroughStream(allocator, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const out = try decryptThroughStream(allocator, &keys.keyMap, encrypted);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "stream output starts with new-format header" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encryptThroughStream(allocator, keys.publicKey, "x");
    defer allocator.free(encrypted);
    try std.testing.expect(encrypted.len >= 4);
    try std.testing.expectEqualStrings(constants.ENCRYPTION_TAG, encrypted[0..4]);
}

test "decrypts legacy payload using default key" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "legacy stream payload";
    const fullEncrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(fullEncrypted);
    const legacyPayload = fullEncrypted[44..];
    const out = try decryptThroughStream(allocator, &keys.keyMap, legacyPayload);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "decrypts new-format stream using hash key in map" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "new format stream";
    const encrypted = try encryptThroughStream(allocator, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const out = try decryptThroughStream(allocator, &keys.keyMap, encrypted);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "decrypts buffer-encrypted new format with stream" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "buffer then stream";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const out = try decryptThroughStream(allocator, &keys.keyMap, encrypted);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "passes plain data through when key map has no default key" {
    const allocator = std.testing.allocator;
    const plain = "plain file content";
    const emptyMap: IPrivateKeyMap = .empty;
    const out = try decryptThroughStream(allocator, &emptyMap, plain);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);
}

test "fails the stream rather than writing a file nothing can decrypt" {
    const allocator = std.testing.allocator;

    // The stream path needs its own cover: it is the one every file copy in the app goes through,
    // and it wraps the AES key in its own place rather than calling encryptBuffer.
    const smallPublicKeyPem = try fixtures.readFixture(allocator, "ts-small-public.pem");
    defer allocator.free(smallPublicKeyPem);
    const smallPublicKey = try crypto.createPublicKey(allocator, smallPublicKeyPem);
    defer smallPublicKey.destroy(allocator);
    try std.testing.expectError(error.ReadFailed, encryptThroughStream(allocator, smallPublicKey, "secret"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "wraps into 256 bytes and the file format requires 512") != null);
}

test "fails an empty stream too, because flushing one still writes a file" {
    const allocator = std.testing.allocator;
    const smallPublicKeyPem = try fixtures.readFixture(allocator, "ts-small-public.pem");
    defer allocator.free(smallPublicKeyPem);
    const smallPublicKey = try crypto.createPublicKey(allocator, smallPublicKeyPem);
    defer smallPublicKey.destroy(allocator);
    try std.testing.expectError(error.ReadFailed, encryptThroughStream(allocator, smallPublicKey, ""));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "wraps into 256 bytes") != null);
}

test "fails when the new-format header is there and no key in the map matches it" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);

    // It used to pass the ciphertext through. On this path that is the worst version of the
    // silent wrong answer: every file copy in the app reads through this stream, so a
    // prefetch or a sync run without the key would write ciphertext out as though it were
    // the file, fill a replica with unreadable files, and report success.
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    const emptyMap: IPrivateKeyMap = .empty;
    try std.testing.expectError(error.ReadFailed, decryptThroughStream(allocator, &emptyMap, encrypted));
    const expected = try std.fmt.allocPrint(allocator, "Could not decrypt data that says it is encrypted: no private key for key hash {s}", .{std.fmt.bytesToHex(encrypted[12..44].*, .lower)});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, utils.errors.lastErrorMessage());
}

test "fails when the new-format header is there and the map holds the wrong key" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);

    // (The second fixture key pair stands in for a generated key pair.)
    const otherPrivateKeyPem = try fixtures.readFixture(allocator, "ts2-private.pem");
    defer allocator.free(otherPrivateKeyPem);
    const otherPrivateKey = try crypto.createPrivateKey(allocator, otherPrivateKeyPem);
    defer otherPrivateKey.destroy(allocator);
    const otherKeyHashHex = try fixtures.readFixture(allocator, "ts2-public-hash.hex");
    defer allocator.free(otherKeyHashHex);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    var wrongMap: IPrivateKeyMap = .empty;
    defer wrongMap.deinit(allocator);
    try wrongMap.put(allocator, otherKeyHashHex, otherPrivateKey);
    try std.testing.expectError(error.ReadFailed, decryptThroughStream(allocator, &wrongMap, encrypted));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "says it is encrypted") != null);
}

test "passes plain data through when default key present but data is not encrypted (legacy decrypt throws)" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "plain file content that is not encrypted";
    const out = try decryptThroughStream(allocator, &keys.keyMap, plain);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(plain, out);

    //
    // Also for plain data longer than the legacy header.
    //
    const longPlain = try fixtures.makePlaintext(allocator, 5000);
    defer allocator.free(longPlain);
    const longOut = try decryptThroughStream(allocator, &keys.keyMap, longPlain);
    defer allocator.free(longOut);
    try std.testing.expectEqualSlices(u8, longPlain, longOut);
}

test "decrypts correctly for every chunk size that splits the header" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = try fixtures.makePlaintext(allocator, 100);
    defer allocator.free(plain);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const legacyPayload = encrypted[44..];
    const emptyMap: IPrivateKeyMap = .empty;
    const chunkSizes = [_]usize{ 1, 3, 4, 5, 43, 44, 45, 527, 528, 529, 571, 572, 573, 1000 };
    for (chunkSizes) |chunkSize| {
        const decryptedNew = try decryptInChunks(allocator, &keys.keyMap, encrypted, chunkSize);
        defer allocator.free(decryptedNew);
        try std.testing.expectEqualSlices(u8, plain, decryptedNew);
        const decryptedLegacy = try decryptInChunks(allocator, &keys.keyMap, legacyPayload, chunkSize);
        defer allocator.free(decryptedLegacy);
        try std.testing.expectEqualSlices(u8, plain, decryptedLegacy);
        try std.testing.expectError(error.Thrown, decryptInChunks(allocator, &emptyMap, encrypted, chunkSize));
        const decryptedPlain = try decryptInChunks(allocator, &emptyMap, plain, chunkSize);
        defer allocator.free(decryptedPlain);
        try std.testing.expectEqualSlices(u8, plain, decryptedPlain);
    }
}

test "short plain data is flushed unchanged" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const short = try decryptThroughStream(allocator, &keys.keyMap, "ab");
    defer allocator.free(short);
    try std.testing.expectEqualStrings("ab", short);
    const empty = try decryptThroughStream(allocator, &keys.keyMap, "");
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

test "reading the decrypted stream in small pieces returns all data" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = try fixtures.makePlaintext(allocator, 200_000);
    defer allocator.free(plain);
    const encrypted = try encryptThroughStream(allocator, keys.publicKey, plain);
    defer allocator.free(encrypted);
    var input = std.Io.Reader.fixed(encrypted);
    const decryptionStream = try encrypt_stream.createDecryptionStream(allocator, &keys.keyMap, &input);
    defer decryptionStream.destroy(allocator);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(allocator);
    var piece: [777]u8 = undefined;
    while (true) {
        const count = try decryptionStream.reader().readSliceShort(&piece);
        try output.appendSlice(allocator, piece[0..count]);
        if (count < piece.len) {
            break;
        }
    }
    try std.testing.expectEqualSlices(u8, plain, output.items);
}

test "a wrong key makes the decryption stream fail with the Node error" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const otherKeyPem = try fixtures.readFixture(allocator, "ts2-private.pem");
    defer allocator.free(otherKeyPem);
    const otherKey = try crypto.createPrivateKey(allocator, otherKeyPem);
    defer otherKey.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);

    //
    // A key registered under the header's hash that cannot decrypt it.
    //
    const keyHashHex = std.fmt.bytesToHex(encrypted[12..44].*, .lower);
    var wrongMap: IPrivateKeyMap = .empty;
    defer wrongMap.deinit(allocator);
    try wrongMap.put(allocator, &keyHashHex, otherKey);
    var input = std.Io.Reader.fixed(encrypted);
    const decryptionStream = try encrypt_stream.createDecryptionStream(allocator, &wrongMap, &input);
    defer decryptionStream.destroy(allocator);
    try std.testing.expectError(error.ReadFailed, fixtures.readAll(allocator, decryptionStream.reader()));
    try std.testing.expectEqual(error.Thrown, decryptionStream.transform.err.?);

    //
    // Depending on the random key, OpenSSL reports an OAEP error or a value larger than the modulus.
    //
    const message = utils.errors.lastErrorMessage();
    const isOaepError = std.mem.eql(u8, message, "error:02000079:rsa routines::oaep decoding error");
    const isModulusError = std.mem.eql(u8, message, "error:02000084:rsa routines::data too large for modulus");
    try std.testing.expect(isOaepError or isModulusError);
}

test "a decryption stream that failed keeps failing when read again" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);

    // No key for the header's hash and no default key: the stream fails.
    var emptyMap: IPrivateKeyMap = .empty;
    var input = std.Io.Reader.fixed(encrypted);
    const decryptionStream = try encrypt_stream.createDecryptionStream(allocator, &emptyMap, &input);
    defer decryptionStream.destroy(allocator);
    try std.testing.expectError(error.ReadFailed, fixtures.readAll(allocator, decryptionStream.reader()));
    try std.testing.expectError(error.ReadFailed, fixtures.readAll(allocator, decryptionStream.reader()));
    try std.testing.expectEqual(error.Thrown, decryptionStream.transform.err.?);
}
