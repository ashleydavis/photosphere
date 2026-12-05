const std = @import("std");
const encryption = @import("encryption-zig");
const utils = @import("utils-zig");
const fixtures = @import("fixtures.zig");

const key_utils = encryption.key_utils;
const crypto = encryption.node_crypto;

//
// Loads a committed fixture PEM pair ("ts" or "ts2").
//
fn loadFixturePem(allocator: std.mem.Allocator, prefix: []const u8) !key_utils.IEncryptionKeyPem {
    const privateFileName = try std.mem.concat(allocator, u8, &.{ prefix, "-private.pem" });
    defer allocator.free(privateFileName);
    const privateKeyPem = try fixtures.readFixture(allocator, privateFileName);
    errdefer allocator.free(privateKeyPem);
    const publicFileName = try std.mem.concat(allocator, u8, &.{ prefix, "-public.pem" });
    defer allocator.free(publicFileName);
    return key_utils.IEncryptionKeyPem{
        .privateKeyPem = privateKeyPem,
        .publicKeyPem = try fixtures.readFixture(allocator, publicFileName),
    };
}

//
// Frees the two PEM strings of a fixture key.
//
fn freeFixturePem(allocator: std.mem.Allocator, keyPem: key_utils.IEncryptionKeyPem) void {
    allocator.free(keyPem.privateKeyPem);
    allocator.free(keyPem.publicKeyPem);
}

test "returns a 32-byte buffer" {
    const allocator = std.testing.allocator;
    const keyPair = try key_utils.generateKeyPair(allocator, std.testing.io);
    defer keyPair.deinit(allocator);
    const hash = try key_utils.hashPublicKey(allocator, keyPair.publicKey);
    try std.testing.expectEqual(@as(usize, 32), hash.len);

    //
    // The generated key pair is RSA-4096 and its public key matches the private key.
    //
    try std.testing.expectEqual(@as(usize, 512), keyPair.publicKey.modulusLength());
    try std.testing.expectEqualSlices(u8, keyPair.privateKey.public_key.spki, keyPair.publicKey.spki);
    const encrypted = try crypto.publicEncrypt(allocator, std.testing.io, keyPair.publicKey, "key");
    defer allocator.free(encrypted);
    const decrypted = try crypto.privateDecrypt(allocator, keyPair.privateKey, encrypted);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings("key", decrypted);
}

test "is deterministic for the same key" {
    const allocator = std.testing.allocator;
    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    const publicKey = try crypto.createPublicKey(allocator, keyPem.publicKeyPem);
    defer publicKey.destroy(allocator);
    const hash1 = try key_utils.hashPublicKey(allocator, publicKey);
    const hash2 = try key_utils.hashPublicKey(allocator, publicKey);
    try std.testing.expectEqualSlices(u8, &hash1, &hash2);
}

test "produces different hashes for different keys" {
    const allocator = std.testing.allocator;
    const keyPem1 = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem1);
    const keyPem2 = try loadFixturePem(allocator, "ts2");
    defer freeFixturePem(allocator, keyPem2);
    const publicKey1 = try crypto.createPublicKey(allocator, keyPem1.publicKeyPem);
    defer publicKey1.destroy(allocator);
    const publicKey2 = try crypto.createPublicKey(allocator, keyPem2.publicKeyPem);
    defer publicKey2.destroy(allocator);
    const hash1 = try key_utils.hashPublicKey(allocator, publicKey1);
    const hash2 = try key_utils.hashPublicKey(allocator, publicKey2);
    try std.testing.expect(!std.mem.eql(u8, &hash1, &hash2));
}

test "hashPublicKey equals the fixture hash for the same key" {
    const allocator = std.testing.allocator;
    const prefixes = [_][]const u8{ "ts", "ts2" };
    for (prefixes) |prefix| {
        const keyPem = try loadFixturePem(allocator, prefix);
        defer freeFixturePem(allocator, keyPem);
        const expectedHashFileName = try std.mem.concat(allocator, u8, &.{ prefix, "-public-hash.hex" });
        defer allocator.free(expectedHashFileName);
        const expectedHex = try fixtures.readFixture(allocator, expectedHashFileName);
        defer allocator.free(expectedHex);
        const publicKey = try crypto.createPublicKey(allocator, keyPem.publicKeyPem);
        defer publicKey.destroy(allocator);
        const fromPublic = try key_utils.hashPublicKey(allocator, publicKey);
        try std.testing.expectEqualStrings(expectedHex, &std.fmt.bytesToHex(fromPublic, .lower));
        const privateKey = try crypto.createPrivateKey(allocator, keyPem.privateKeyPem);
        defer privateKey.destroy(allocator);
        const fromPrivate = try key_utils.hashPublicKey(allocator, crypto.createPublicKeyFromPrivateKey(privateKey));
        try std.testing.expectEqualStrings(expectedHex, &std.fmt.bytesToHex(fromPrivate, .lower));
    }
}

test "exportPublicKeyToPem reproduces the fixture PEM" {
    const allocator = std.testing.allocator;
    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    const privateKey = try crypto.createPrivateKey(allocator, keyPem.privateKeyPem);
    defer privateKey.destroy(allocator);
    const exported = try key_utils.exportPublicKeyToPem(allocator, crypto.createPublicKeyFromPrivateKey(privateKey));
    defer allocator.free(exported);
    try std.testing.expectEqualStrings(keyPem.publicKeyPem, exported);
}

test "returns empty options when no key pems are provided" {
    const allocator = std.testing.allocator;
    var result = try key_utils.loadEncryptionKeysFromPem(allocator, &.{});
    defer result.deinit(allocator);
    try std.testing.expect(!result.isEncrypted);
    try std.testing.expect(result.options.decryptionKeyMap == null);
    try std.testing.expect(result.options.encryptionPublicKey == null);
}

test "builds decryptionKeyMap and encryptionPublicKey for a single key pem" {
    const allocator = std.testing.allocator;
    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    var result = try key_utils.loadEncryptionKeysFromPem(allocator, &.{keyPem});
    defer result.deinit(allocator);
    try std.testing.expect(result.isEncrypted);
    const map = result.options.decryptionKeyMap.?;
    const writeKey = result.options.encryptionPublicKey.?;
    const defaultKey = map.get("default").?;
    const hashHex = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, writeKey), .lower);
    const entryKey = map.get(&hashHex).?;
    try std.testing.expect(entryKey == defaultKey);
    try std.testing.expectEqual(@as(usize, 2), map.count());
}

test "registers multiple keys and uses the first as default/write key" {
    const allocator = std.testing.allocator;
    const keyPem1 = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem1);
    const keyPem2 = try loadFixturePem(allocator, "ts2");
    defer freeFixturePem(allocator, keyPem2);
    var result = try key_utils.loadEncryptionKeysFromPem(allocator, &.{ keyPem1, keyPem2 });
    defer result.deinit(allocator);
    try std.testing.expect(result.isEncrypted);
    const map = result.options.decryptionKeyMap.?;
    try std.testing.expectEqual(@as(usize, 3), map.count());
    const hash1 = try fixtures.readFixture(allocator, "ts-public-hash.hex");
    defer allocator.free(hash1);
    const hash2 = try fixtures.readFixture(allocator, "ts2-public-hash.hex");
    defer allocator.free(hash2);
    try std.testing.expect(map.get(hash1).? == map.get("default").?);
    try std.testing.expect(map.get(hash2).? != map.get("default").?);
    const writeHash = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, result.options.encryptionPublicKey.?), .lower);
    try std.testing.expectEqualStrings(hash1, &writeHash);
}

test "loadEncryptionKeysFromPem throws for an invalid PEM" {
    const allocator = std.testing.allocator;
    const keyPem = key_utils.IEncryptionKeyPem{ .privateKeyPem = "not a key", .publicKeyPem = "not a key" };
    try std.testing.expectError(error.Thrown, key_utils.loadEncryptionKeysFromPem(allocator, &.{keyPem}));
    try std.testing.expectEqualStrings("error:1E08010C:DECODER routines::unsupported", utils.errors.lastErrorMessage());
}

test "builds encrypting storage options from a key pair" {
    const allocator = std.testing.allocator;

    // (The fixture key pair stands in for a generated key pair, which is slow in Debug builds.)
    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    var result = try key_utils.loadEncryptionKeysFromPem(allocator, &.{keyPem});
    defer result.deinit(allocator);

    try std.testing.expect(result.isEncrypted);
    try std.testing.expect(result.options.encryptionPublicKey != null);
}

test "reports no encryption for an empty key list" {
    const allocator = std.testing.allocator;

    // An unencrypted database goes through here with nothing in the list, every time a storage is
    // built, so this path must stay quiet.
    var result = try key_utils.loadEncryptionKeysFromPem(allocator, &.{});
    defer result.deinit(allocator);
    try std.testing.expect(!result.isEncrypted);
    try std.testing.expect(result.options.decryptionKeyMap == null);
    try std.testing.expect(result.options.encryptionPublicKey == null);
}

//
// Gets the absolute path of a directory made by std.testing.tmpDir.
//
fn tempDirPath(allocator: std.mem.Allocator, tmpDir: std.testing.TmpDir) ![]const u8 {
    const currentPath = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(currentPath);
    return std.fs.path.join(allocator, &.{ currentPath, ".zig-cache", "tmp", &tmpDir.sub_path });
}

//
// Builds a key pair from a committed fixture, because generating one is slow in Debug builds.
//
fn fixtureKeyPair(allocator: std.mem.Allocator) !key_utils.IKeyPair {
    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    const privateKey = try crypto.createPrivateKey(allocator, keyPem.privateKeyPem);
    errdefer privateKey.destroy(allocator);
    return key_utils.IKeyPair{
        .privateKey = privateKey,
        .publicKey = try crypto.createPublicKey(allocator, keyPem.publicKeyPem),
    };
}

test "saveKeyPair writes the private key and the public key beside it, creating the directory" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyFilePath = try std.fs.path.join(allocator, &.{ tempPath, "nested", "key" });
    defer allocator.free(keyFilePath);
    const keyPair = try fixtureKeyPair(allocator);
    defer keyPair.deinit(allocator);
    try key_utils.saveKeyPair(allocator, std.testing.io, keyPair, keyFilePath);

    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    const privateOnDisk = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, keyFilePath, allocator, .unlimited);
    defer allocator.free(privateOnDisk);
    const publicKeyPath = try std.mem.concat(allocator, u8, &.{ keyFilePath, ".pub" });
    defer allocator.free(publicKeyPath);
    const publicOnDisk = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, publicKeyPath, allocator, .unlimited);
    defer allocator.free(publicOnDisk);
    const exportedPrivate = try crypto.exportPrivateKey(allocator, keyPair.privateKey, .pem);
    defer allocator.free(exportedPrivate);
    try std.testing.expectEqualStrings(exportedPrivate, privateOnDisk);
    try std.testing.expectEqualStrings(keyPem.publicKeyPem, publicOnDisk);
}

test "loadPrivateKey and loadPublicKey return null for a file that does not exist" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const missingPath = try std.fs.path.join(allocator, &.{ tempPath, "missing" });
    defer allocator.free(missingPath);
    try std.testing.expect(key_utils.loadPrivateKey(allocator, std.testing.io, missingPath) == null);
    try std.testing.expect(key_utils.loadPublicKey(allocator, std.testing.io, missingPath) == null);
}

test "loadPrivateKey returns null for a file that is not a key" {
    const allocator = std.testing.allocator;
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();
    utils.console.setCapture(&stdout.writer, &stderr.writer);
    defer utils.console.setCapture(null, null);
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyFilePath = try std.fs.path.join(allocator, &.{ tempPath, "bad" });
    defer allocator.free(keyFilePath);
    try tmpDir.dir.writeFile(std.testing.io, .{
        .sub_path = "bad",
        .data = "not a key",
    });
    try std.testing.expect(key_utils.loadPrivateKey(allocator, std.testing.io, keyFilePath) == null);
    const expected = try std.mem.concat(allocator, u8, &.{ "Error loading private key from ", keyFilePath, ": Error: error:1E08010C:DECODER routines::unsupported\n" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, stderr.written());
    try std.testing.expectEqualStrings("", stdout.written());
}

test "loadPublicKey returns null for a file that is not a key" {
    const allocator = std.testing.allocator;
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();
    utils.console.setCapture(&stdout.writer, &stderr.writer);
    defer utils.console.setCapture(null, null);
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyFilePath = try std.fs.path.join(allocator, &.{ tempPath, "bad.pub" });
    defer allocator.free(keyFilePath);
    try tmpDir.dir.writeFile(std.testing.io, .{
        .sub_path = "bad.pub",
        .data = "not a key",
    });
    try std.testing.expect(key_utils.loadPublicKey(allocator, std.testing.io, keyFilePath) == null);
    const expectedPrefix = try std.mem.concat(allocator, u8, &.{ "Error loading public key from ", keyFilePath, ": Error: " });
    defer allocator.free(expectedPrefix);
    try std.testing.expect(std.mem.startsWith(u8, stderr.written(), expectedPrefix));
}

test "loadOrGenerateKeyPair loads a saved pair and does not generate when disabled" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyFilePath = try std.fs.path.join(allocator, &.{ tempPath, "key" });
    defer allocator.free(keyFilePath);
    try std.testing.expect((try key_utils.loadOrGenerateKeyPair(allocator, std.testing.io, keyFilePath, false)) == null);

    const keyPair = try fixtureKeyPair(allocator);
    defer keyPair.deinit(allocator);
    try key_utils.saveKeyPair(allocator, std.testing.io, keyPair, keyFilePath);
    const loaded = (try key_utils.loadOrGenerateKeyPair(allocator, std.testing.io, keyFilePath, false)).?;
    defer loaded.deinit(allocator);
    const savedHash = try key_utils.hashPublicKey(allocator, keyPair.publicKey);
    const loadedHash = try key_utils.hashPublicKey(allocator, loaded.publicKey);
    try std.testing.expectEqualSlices(u8, &savedHash, &loadedHash);
}

test "loadOrGenerateKeyPair generates and saves a pair when none exists and generation is enabled" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyFilePath = try std.fs.path.join(allocator, &.{ tempPath, "key" });
    defer allocator.free(keyFilePath);
    const generated = (try key_utils.loadOrGenerateKeyPair(allocator, std.testing.io, keyFilePath, true)).?;
    defer generated.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 512), generated.publicKey.modulusLength());

    const reloaded = (try key_utils.loadOrGenerateKeyPair(allocator, std.testing.io, keyFilePath, false)).?;
    defer reloaded.deinit(allocator);
    const generatedHash = try key_utils.hashPublicKey(allocator, generated.publicKey);
    const reloadedHash = try key_utils.hashPublicKey(allocator, reloaded.publicKey);
    try std.testing.expectEqualSlices(u8, &generatedHash, &reloadedHash);
}

test "loadEncryptionKeys returns empty options when no key paths are provided" {
    const allocator = std.testing.allocator;
    var result = try key_utils.loadEncryptionKeys(allocator, std.testing.io, &.{}, false);
    defer result.deinit(allocator);
    try std.testing.expect(!result.isEncrypted);
    try std.testing.expect(result.options.decryptionKeyMap == null);
    try std.testing.expect(result.options.encryptionPublicKey == null);
}

test "loadEncryptionKeys builds decryptionKeyMap and encryptionPublicKey for a single key path" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyPath = try std.fs.path.join(allocator, &.{ tempPath, "test-single-key-loadEncryptionKeys.key" });
    defer allocator.free(keyPath);
    var result = try key_utils.loadEncryptionKeys(allocator, std.testing.io, &.{keyPath}, true);
    defer result.deinit(allocator);

    try std.testing.expect(result.isEncrypted);
    const map = result.options.decryptionKeyMap.?;
    const writeKey = result.options.encryptionPublicKey.?;
    const defaultKey = map.get("default").?;
    const hashHex = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, writeKey), .lower);
    const entryKey = map.get(&hashHex).?;
    try std.testing.expect(entryKey == defaultKey);

    // The keys are usable: the AES key wrapped with the write key comes back with the default key.
    const encrypted = try crypto.publicEncrypt(allocator, std.testing.io, writeKey, "hello");
    defer allocator.free(encrypted);
    const decrypted = try crypto.privateDecrypt(allocator, defaultKey, encrypted);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings("hello", decrypted);
}

test "loadEncryptionKeys registers multiple keys and uses the first as default/write key" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const directory = try tempDirPath(allocator, tmpDir);
    defer allocator.free(directory);
    const keyPath1 = try std.fs.path.join(allocator, &.{ directory, "test-multi-key-loadEncryptionKeys-1.key" });
    defer allocator.free(keyPath1);
    const keyPath2 = try std.fs.path.join(allocator, &.{ directory, "test-multi-key-loadEncryptionKeys-2.key" });
    defer allocator.free(keyPath2);

    var result = try key_utils.loadEncryptionKeys(allocator, std.testing.io, &.{ keyPath1, keyPath2 }, true);
    defer result.deinit(allocator);

    try std.testing.expect(result.isEncrypted);
    const map = result.options.decryptionKeyMap.?;
    const writeKey = result.options.encryptionPublicKey.?;
    try std.testing.expectEqual(@as(usize, 3), map.count());

    // The first key is the default and matches the encryptionPublicKey hash entry.
    const defaultPrivate = map.get("default").?;
    const writeHashHex = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, writeKey), .lower);
    try std.testing.expect(map.get(&writeHashHex).? == defaultPrivate);
    const firstPair = (try key_utils.loadOrGenerateKeyPair(allocator, std.testing.io, keyPath1, false)).?;
    defer firstPair.deinit(allocator);
    const firstHashHex = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, firstPair.publicKey), .lower);
    try std.testing.expectEqualStrings(&firstHashHex, &writeHashHex);
}

test "loadEncryptionKeys derives a public key from a private key when .pub is missing (generateKey=false)" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const keyPem = try loadFixturePem(allocator, "ts");
    defer freeFixturePem(allocator, keyPem);
    try tmpDir.dir.writeFile(std.testing.io, .{
        .sub_path = "test-private-only-loadEncryptionKeys.key",
        .data = keyPem.privateKeyPem,
    });
    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyPath = try std.fs.path.join(allocator, &.{ tempPath, "test-private-only-loadEncryptionKeys.key" });
    defer allocator.free(keyPath);

    var result = try key_utils.loadEncryptionKeys(allocator, std.testing.io, &.{keyPath}, false);
    defer result.deinit(allocator);

    try std.testing.expect(result.isEncrypted);
    const map = result.options.decryptionKeyMap.?;
    const writeKey = result.options.encryptionPublicKey.?;
    const defaultKey = map.get("default").?;
    const writeHashHex = std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, writeKey), .lower);
    const entryKey = map.get(&writeHashHex).?;
    try std.testing.expect(entryKey == defaultKey);
    const expectedHash = try fixtures.readFixture(allocator, "ts-public-hash.hex");
    defer allocator.free(expectedHash);
    try std.testing.expectEqualStrings(expectedHash, &writeHashHex);
}

test "loadEncryptionKeys throws a fatal error naming the key when the private key is missing (generateKey=false)" {
    const allocator = std.testing.allocator;
    var tmpDir = std.testing.tmpDir(.{});
    defer tmpDir.cleanup();

    const tempPath = try tempDirPath(allocator, tmpDir);
    defer allocator.free(tempPath);
    const keyPath = try std.fs.path.join(allocator, &.{ tempPath, "missing.key" });
    defer allocator.free(keyPath);
    try std.testing.expectError(error.FatalError, key_utils.loadEncryptionKeys(allocator, std.testing.io, &.{keyPath}, false));
    const expected = try std.mem.concat(allocator, u8, &.{ "Private key not found: ", keyPath, "\nUse --generate-key to create a new key or specify an existing key file either in the current directory or in the ~/.config/photosphere/keys directory." });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, utils.errors.lastErrorMessage());
}
