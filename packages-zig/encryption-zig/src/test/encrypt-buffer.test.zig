const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const fixtures = @import("fixtures.zig");
const mock_log = @import("mock-log.zig");

const crypto = encryption.node_crypto;
const key_utils = encryption.key_utils;
const encrypt_buffer = encryption.encrypt_buffer;
const constants = encryption.encryption_constants;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;

//
// The key pair and key map used by the tests (the tests use a fixture key because RSA-4096 generation is slow in
// Debug builds).
//
const TestKeys = struct {
    // The public key.
    publicKey: *const crypto.PublicKey,

    // The private key.
    privateKey: *const crypto.PrivateKey,

    // { default: privateKey, [hash]: privateKey }.
    keyMap: IPrivateKeyMap,

    // The hex hash of the public key.
    keyHashHex: []const u8,

    //
    // Frees the keys, the map and the hash string.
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
    return TestKeys{ .publicKey = publicKey, .privateKey = privateKey, .keyMap = keyMap, .keyHashHex = keyHashHex };
}

test "encrypts and decrypts with key map" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "hello world";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    try std.testing.expectEqualStrings(constants.ENCRYPTION_TAG, encrypted[0..4]);
    const decrypted = try encrypt_buffer.decryptBuffer(log, allocator, encrypted, &keys.keyMap);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
}

test "encryptBuffer writes the new-format header" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "0123456789abcdef");
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 44 + 512 + 16 + 32), encrypted.len);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, encrypted[4..8], .little));
    try std.testing.expectEqualStrings("A2CB", encrypted[8..12]);
    try std.testing.expectEqualStrings(keys.keyHashHex, &std.fmt.bytesToHex(encrypted[12..44].*, .lower));
}

test "decrypts legacy payload using default key" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "legacy payload";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const legacyPayload = encrypted[44..];
    const decrypted = try encrypt_buffer.decryptBuffer(log, allocator, legacyPayload, &keys.keyMap);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
}

test "decrypts new-format payload using hash key in map" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "new format";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    var hashOnlyMap: IPrivateKeyMap = .empty;
    defer hashOnlyMap.deinit(allocator);
    try hashOnlyMap.put(allocator, keys.keyHashHex, keys.privateKey);
    const decrypted = try encrypt_buffer.decryptBuffer(log, allocator, encrypted, &hashOnlyMap);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
}

test "is refused at the write rather than producing a file nothing can decrypt" {
    const allocator = std.testing.allocator;

    // 2048-bit RSA wraps the AES key into 256 bytes, and every reader slices it out of the file
    // at a fixed 512, which is an RSA-4096 block. So a file written with a smaller key can never
    // be decrypted by this codebase.
    const smallPublicKeyPem = try fixtures.readFixture(allocator, "ts-small-public.pem");
    defer allocator.free(smallPublicKeyPem);
    const smallPublicKey = try crypto.createPublicKey(allocator, smallPublicKeyPem);
    defer smallPublicKey.destroy(allocator);

    // The write is where this has to fail. Encrypting with such a key used to succeed and say
    // nothing, and making the read loud does not get the data back: by the time the read
    // fails the only copy of the plaintext is the unreadable file.
    try std.testing.expectError(error.Thrown, encrypt_buffer.encryptBuffer(allocator, std.testing.io, smallPublicKey, "secret"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "wraps into 256 bytes and the file format requires 512") != null);
}

test "throws when the data says it is encrypted and the key is not in the map" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);

    // It used to hand the ciphertext back, on the reading that a failed decryption means the
    // data was never encrypted. For data carrying the encryption tag that reading is wrong,
    // and it turns a missing key into a wrong answer somewhere else entirely: the caller
    // deserializes the ciphertext and reports whatever it happens to look like. A database
    // file read this way reports "Checksum mismatch", which names serialization and says
    // nothing about the key.
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    const emptyMap: IPrivateKeyMap = .empty;
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptBuffer(log, allocator, encrypted, &emptyMap));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "says it is encrypted") != null);

    // (Zig: the message and the cause are those of `new Error(message, { cause: err })`.)
    const expected = try std.fmt.allocPrint(allocator, "Could not decrypt data that says it is encrypted: No private key in map for key hash {s}", .{keys.keyHashHex});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, utils.errors.lastErrorMessage());
    const expectedCause = try std.fmt.allocPrint(allocator, "No private key in map for key hash {s}", .{keys.keyHashHex});
    defer allocator.free(expectedCause);
    try std.testing.expectEqualStrings(expectedCause, utils.errors.lastErrorCauseMessage());
}

test "throws when the data says it is encrypted and the wrong key is in the map" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);

    // (The second fixture key pair stands in for a generated key pair.)
    const otherPrivateKeyPem = try fixtures.readFixture(allocator, "ts2-private.pem");
    defer allocator.free(otherPrivateKeyPem);
    const otherPrivateKey = try crypto.createPrivateKey(allocator, otherPrivateKeyPem);
    const otherKeyHashHex = try fixtures.readFixture(allocator, "ts2-public-hash.hex");
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    var wrongMap: IPrivateKeyMap = .empty;
    defer encryption.encryption_types.deinitPrivateKeyMap(allocator, &wrongMap);
    try wrongMap.put(allocator, try allocator.dupe(u8, "default"), otherPrivateKey);
    try wrongMap.put(allocator, otherKeyHashHex, otherPrivateKey);
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptBuffer(log, allocator, encrypted, &wrongMap));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "says it is encrypted") != null);
}

test "still hands back a plaintext buffer unchanged, which is how an unencrypted file reads" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);

    // The case the fallback exists for, and the reason it cannot simply be removed: a
    // database can hold files that were never encrypted, read through the same storage.
    const plain = "this was never encrypted, and is long enough to look like a file";
    const result = try encrypt_buffer.decryptBuffer(log, allocator, plain, &keys.keyMap);
    try std.testing.expectEqualSlices(u8, plain, result);
    try std.testing.expectEqual(@as(u32, 2), mockLog.verboseCalls);
}

test "returns data unchanged when legacy data and no default key" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "x");
    defer allocator.free(encrypted);
    const legacyPayload = encrypted[44..];
    var noDefaultMap: IPrivateKeyMap = .empty;
    defer noDefaultMap.deinit(allocator);
    try noDefaultMap.put(allocator, keys.keyHashHex, keys.privateKey);
    const result = try encrypt_buffer.decryptBuffer(log, allocator, legacyPayload, &noDefaultMap);
    try std.testing.expectEqualSlices(u8, legacyPayload, result);
    try std.testing.expectEqual(@as(u32, 1), mockLog.verboseCalls);
}

test "returns data unchanged when shorter than 4 bytes" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const short = [_]u8{ 0, 0 };
    const result = try encrypt_buffer.decryptBuffer(log, allocator, &short, &keys.keyMap);
    try std.testing.expectEqualSlices(u8, &short, result);
}

test "returns plain data unchanged when the default key cannot decrypt it" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = try fixtures.makePlaintext(allocator, 1000);
    defer allocator.free(plain);
    const result = try encrypt_buffer.decryptBuffer(log, allocator, plain, &keys.keyMap);
    try std.testing.expectEqualSlices(u8, plain, result);
    try std.testing.expectEqual(@as(u32, 2), mockLog.verboseCalls);
}

test "throws when data too short for header" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    var short = [_]u8{0} ** (constants.NEW_FORMAT_HEADER_LENGTH - 1);
    @memcpy(short[0..4], constants.ENCRYPTION_TAG);
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptNewFormat(allocator, &short, &keys.keyMap));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "too short for header") != null);
}

test "throws when data does not start with encryption tag" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    var buffer = [_]u8{0} ** constants.NEW_FORMAT_HEADER_LENGTH;
    @memcpy(buffer[0..4], "XXXX");
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptNewFormat(allocator, &buffer, &keys.keyMap));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "does not start with encryption tag") != null);
}

test "throws when key not in map" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    const emptyMap: IPrivateKeyMap = .empty;
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptNewFormat(allocator, encrypted, &emptyMap));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "No private key in map") != null);
}

test "throws for an unsupported version or type" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "secret");
    defer allocator.free(encrypted);
    encrypted[4] = 2;
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptNewFormat(allocator, encrypted, &keys.keyMap));
    try std.testing.expectEqualStrings("Unsupported encryption format version=2 type=A2CB", utils.errors.lastErrorMessage());
}

test "decrypts valid new-format buffer when key in map" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "new format payload";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const decrypted = try encrypt_buffer.decryptNewFormat(allocator, encrypted, &keys.keyMap);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
}

test "throws when data too short for legacy header" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const short = [_]u8{0} ** (constants.LEGACY_HEADER_LENGTH - 1);
    try std.testing.expectError(error.Thrown, encrypt_buffer.decryptLegacy(allocator, &short, keys.privateKey));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "too short") != null);
}

test "decrypts valid legacy payload" {
    const allocator = std.testing.allocator;
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const plain = "legacy content";
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, plain);
    defer allocator.free(encrypted);
    const legacyPayload = encrypted[44..];
    const decrypted = try encrypt_buffer.decryptLegacy(allocator, legacyPayload, keys.privateKey);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings(plain, decrypted);
}

test "normalizeEncryptionType removes NUL characters and whitespace" {
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("A2", encrypt_buffer.normalizeEncryptionType(&buffer, &.{ 'A', 0, '2', ' ' }));
    try std.testing.expectEqualStrings("A2CB", encrypt_buffer.normalizeEncryptionType(&buffer, "A2CB"));
}

test "includesString finds a string in an array like Array.includes" {
    try std.testing.expect(encrypt_buffer.includesString(&.{ "A2CB", "XYZW" }, "A2CB"));
    try std.testing.expect(!encrypt_buffer.includesString(&.{"A2CB"}, "A2C"));
}

//
// Decrypts the data with every allocation in turn failing, expecting each failure to come back as OutOfMemory
// until the decryption succeeds with the expected plaintext.
//
fn expectOutOfMemoryAtEveryAllocation(log: ILog, data: []const u8, keyMap: *const IPrivateKeyMap, expected: []const u8) !void {
    var failIndex: usize = 0;
    while (true) : (failIndex += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failIndex });
        if (encrypt_buffer.decryptBuffer(log, failing.allocator(), data, keyMap)) |decrypted| {
            defer failing.allocator().free(decrypted);
            try std.testing.expectEqualStrings(expected, decrypted);
            try std.testing.expect(failIndex > 0);
            return;
        }
        else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "decryptBuffer passes an allocation failure on for new-format and legacy data" {
    var mockLog: mock_log.MockLog = .{};
    const log = mockLog.ilog();
    const allocator = std.testing.allocator;

    // Mock log, so the fallback messages of decryptBuffer reach no stderr.
    var keys = try loadTestKeys(allocator);
    defer keys.destroy(allocator);
    const encrypted = try encrypt_buffer.encryptBuffer(allocator, std.testing.io, keys.publicKey, "allocation failures");
    defer allocator.free(encrypted);
    try expectOutOfMemoryAtEveryAllocation(log, encrypted, &keys.keyMap, "allocation failures");

    // The legacy format is the new format without its 44 byte header.
    try expectOutOfMemoryAtEveryAllocation(log, encrypted[44..], &keys.keyMap, "allocation failures");
}

test "normalizeEncryptionType decodes the field as Buffer.toString(\"ascii\") does, dropping the high bit of each byte" {
    var buffer: [4]u8 = undefined;

    // Expected values: the bytes decoded as ASCII (dropping the high bit), with every NUL removed and the result trimmed.
    try std.testing.expectEqualStrings("A2CB", encrypt_buffer.normalizeEncryptionType(&buffer, &.{ 0xC1, 0xB2, 0xC3, 0xC2 }));
    try std.testing.expectEqualStrings("A", encrypt_buffer.normalizeEncryptionType(&buffer, &.{ 0xA0, 0x41, 0x80, 0x00 }));
    try std.testing.expectEqualStrings("AB\x05", encrypt_buffer.normalizeEncryptionType(&buffer, &.{ 0xA0, 0x41, 0x42, 0x85 }));
}
