const std = @import("std");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const utils = @import("utils-zig");

const pathJoin = storage_zig.storage_factory.pathJoin;
const createStorage = storage_zig.storage_factory.createStorage;
const isSimpleName = storage_zig.storage_factory.isSimpleName;
const StoragePrefixWrapper = storage_zig.storage_prefix_wrapper.StoragePrefixWrapper;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;
const crypto = encryption.node_crypto;
const key_utils = encryption.key_utils;

//
// Reads a key fixture of encryption-zig (tests run with the package directory as cwd).
//
fn readKeyFixture(allocator: std.mem.Allocator, fileName: []const u8) ![]u8 {
    const fixturePath = try std.fs.path.join(allocator, &.{ "encryption-zig", "src", "test", "fixtures", fileName });
    defer allocator.free(fixturePath);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, fixturePath, allocator, .unlimited);
}

//
// Loads the fixture key pair and builds its key map ("default" and the key hash).
//
const FixtureKeys = struct {
    // The public key.
    publicKey: *const crypto.PublicKey,

    // The key map.
    keyMap: IPrivateKeyMap,

    //
    // Frees the public key and the key map.
    //
    fn destroy(self: *FixtureKeys, allocator: std.mem.Allocator) void {
        self.publicKey.destroy(allocator);
        encryption.encryption_types.deinitPrivateKeyMap(allocator, &self.keyMap);
    }
};

//
// Loads the fixture keys.
//
fn loadFixtureKeys(allocator: std.mem.Allocator) !FixtureKeys {
    const privateKeyPem = try readKeyFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try readKeyFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    const publicKey = try crypto.createPublicKey(allocator, publicKeyPem);
    const keyHashHex = try allocator.dupe(u8, &std.fmt.bytesToHex(try key_utils.hashPublicKey(allocator, publicKey), .lower));
    var keyMap: IPrivateKeyMap = .empty;
    try keyMap.put(allocator, try allocator.dupe(u8, "default"), privateKey);
    try keyMap.put(allocator, keyHashHex, privateKey);
    return .{ .publicKey = publicKey, .keyMap = keyMap };
}

//
// Returns Node's `path.resolve(text).replace(/\\/g, '/')` for the tests.
//
fn resolved(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const currentPath = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(currentPath);
    const resolvedPath = try std.fs.path.resolve(allocator, &.{ currentPath, text });
    std.mem.replaceScalar(u8, resolvedPath, '\\', '/');
    return resolvedPath;
}

//
// Returns true when the storage is a StoragePrefixWrapper.
//
fn isStoragePrefixWrapper(storage: storage_zig.storage.IStorage) bool {
    return storage.vtable == storage_zig.storage.implement(StoragePrefixWrapper);
}

test "joins multiple segments with forward slashes" {
    const joined = try pathJoin(std.testing.allocator, &.{ "a", "b", "c" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a/b/c", joined);
}

test "filters out empty string segments" {
    const joined = try pathJoin(std.testing.allocator, &.{ "a", "", "b" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a/b", joined);
}

test "removes trailing slash" {
    const joined = try pathJoin(std.testing.allocator, &.{ "a", "b/" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a/b", joined);
}

test "collapses consecutive slashes" {
    const joined = try pathJoin(std.testing.allocator, &.{"a//b"});
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("a/b", joined);
}

test "returns empty string when all segments are empty" {
    const joined = try pathJoin(std.testing.allocator, &.{ "", "" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("", joined);
}

test "returns empty string when called with no arguments" {
    const joined = try pathJoin(std.testing.allocator, &.{});
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("", joined);
}

test "handles a single segment with no slashes" {
    const joined = try pathJoin(std.testing.allocator, &.{"foo"});
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("foo", joined);
}

test "handles a protocol-style prefix followed by a path" {
    const joined = try pathJoin(std.testing.allocator, &.{ "fs:", "/some/path" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("fs:/some/path", joined);
}

test "pathJoin removes several trailing slashes and a lone slash" {
    const absolute = try pathJoin(std.testing.allocator, &.{ "/abs/db", "/" });
    defer std.testing.allocator.free(absolute);
    try std.testing.expectEqualStrings("/abs/db", absolute);
    const lone = try pathJoin(std.testing.allocator, &.{"/"});
    defer std.testing.allocator.free(lone);
    try std.testing.expectEqualStrings("", lone);
    const dotted = try pathJoin(std.testing.allocator, &.{ "/abs/db", "./" });
    defer std.testing.allocator.free(dotted);
    try std.testing.expectEqualStrings("/abs/db/.", dotted);
}

test "throws when rootPath is an empty string" {
    try std.testing.expectError(error.Thrown, createStorage(std.testing.allocator, std.testing.io, "", "", null, null));
    try std.testing.expectEqualStrings("Path is required", utils.errors.lastErrorMessage());
}

test "returns type \"fs\"" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "fs:/some/path", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fs", result.@"type");
}

test "normalizedPath resolves the path after stripping the prefix" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "/some/path");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "storage is a StoragePrefixWrapper" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "fs:/some/path", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(isStoragePrefixWrapper(result.storage));
}

test "rawStorage is a StoragePrefixWrapper" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "fs:/some/path", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(isStoragePrefixWrapper(result.rawStorage));
}

test "storage and rawStorage have the same location" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, null);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(result.rawStorage.location, result.storage.location);

    // "fs:/some/path" on POSIX; on Windows the resolved path has the cwd's drive ("fs:/C:/some/path").
    const expectedPath = try resolved(allocator, "/some/path");
    defer allocator.free(expectedPath);
    const expectedLocation = try pathJoin(allocator, &.{ "fs:", expectedPath });
    defer allocator.free(expectedLocation);
    try std.testing.expectEqualStrings(expectedLocation, result.storage.location);
}

test "returns type \"s3\"" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "s3:my-bucket/my-prefix", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("s3", result.@"type");
}

test "normalizedPath strips the s3: prefix without resolving" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "s3:my-bucket/my-prefix", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my-bucket/my-prefix", result.normalizedPath);
}

test "s3 storage is a StoragePrefixWrapper" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "s3:my-bucket/my-prefix", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(isStoragePrefixWrapper(result.storage));
}

test "s3 storage and rawStorage have the same location" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "s3:my-bucket/my-prefix", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(result.rawStorage.location, result.storage.location);
    try std.testing.expectEqualStrings("s3:/my-bucket/my-prefix", result.storage.location);
}

test "returns type \"fs\" for a bare absolute path" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "/absolute/path", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fs", result.@"type");
}

test "normalizedPath resolves the bare path" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "", "/absolute/path", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "/absolute/path");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "bare storage and rawStorage have the same location" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "", "/absolute/path", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(result.rawStorage.location, result.storage.location);
}

test "normalizedPath resolves a relative bare path against the current directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "", "some/../relative/./path/", null, null);
    defer result.deinit(allocator);
    const currentPath = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(currentPath);
    std.mem.replaceScalar(u8, currentPath, '\\', '/');

    // Node's `path.resolve(...).replace(/\\/g, '/')` has forward slashes throughout, so the expected path is joined with `/`.
    const expected = try pathJoin(allocator, &.{ currentPath, "relative", "path" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "normalizedPath puts a short name in the base directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "/data/app/files", "my-photos", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "/data/app/files/my-photos");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
    try std.testing.expectEqualStrings("fs", result.type);
}

test "normalizedPath puts a relative path with folders in the working directory, not the base directory" {
    const allocator = std.testing.allocator;
    var nested = try createStorage(allocator, std.testing.io, "/data/app/files", "foo/bar", null, null);
    defer nested.deinit(allocator);
    const expectedNested = try resolved(allocator, "foo/bar");
    defer allocator.free(expectedNested);
    try std.testing.expectEqualStrings(expectedNested, nested.normalizedPath);
    var dotted = try createStorage(allocator, std.testing.io, "/data/app/files", "./x", null, null);
    defer dotted.deinit(allocator);
    const expectedDotted = try resolved(allocator, "x");
    defer allocator.free(expectedDotted);
    try std.testing.expectEqualStrings(expectedDotted, dotted.normalizedPath);
    var parent = try createStorage(allocator, std.testing.io, "/data/app/files", "../x", null, null);
    defer parent.deinit(allocator);
    const expectedParent = try resolved(allocator, "../x");
    defer allocator.free(expectedParent);
    try std.testing.expectEqualStrings(expectedParent, parent.normalizedPath);
    var prefixed = try createStorage(allocator, std.testing.io, "/data/app/files", "fs:foo/bar", null, null);
    defer prefixed.deinit(allocator);
    const expectedPrefixed = try resolved(allocator, "foo/bar");
    defer allocator.free(expectedPrefixed);
    try std.testing.expectEqualStrings(expectedPrefixed, prefixed.normalizedPath);
}

test "normalizedPath puts . in the working directory, not the base directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "/data/app/files", ".", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, ".");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "isSimpleName is true of a single path segment, with or without fs:" {
    try std.testing.expect(isSimpleName("my-photos"));
    try std.testing.expect(isSimpleName("fs:my-photos"));
    try std.testing.expect(isSimpleName(".hidden"));
}

test "isSimpleName is false of every path that is not a single segment" {
    try std.testing.expect(!isSimpleName(""));
    try std.testing.expect(!isSimpleName("fs:"));
    try std.testing.expect(!isSimpleName("."));
    try std.testing.expect(!isSimpleName(".."));
    try std.testing.expect(!isSimpleName("fs:.."));
    try std.testing.expect(!isSimpleName("./x"));
    try std.testing.expect(!isSimpleName("../x"));
    try std.testing.expect(!isSimpleName("foo/bar"));
    try std.testing.expect(!isSimpleName("foo\\bar"));
    try std.testing.expect(!isSimpleName("fs:foo/bar"));
    try std.testing.expect(!isSimpleName("/data/my-photos"));
    try std.testing.expect(!isSimpleName("fs:/data/my-photos"));
    try std.testing.expect(!isSimpleName("C:\\photos"));
    try std.testing.expect(!isSimpleName("s3:my-bucket"));
    try std.testing.expect(!isSimpleName("fs:s3:my-bucket"));
}

test "normalizedPath puts a short name after fs: in the base directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "/data/app/files", "fs:my-photos", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "/data/app/files/my-photos");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "normalizedPath keeps an absolute path whatever the base directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "/data/app/files", "/elsewhere/my-photos", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "/elsewhere/my-photos");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "normalizedPath keeps an S3 path whatever the base directory" {
    var result = try createStorage(std.testing.allocator, std.testing.io, "/data/app/files", "s3:my-bucket/my-photos", null, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my-bucket/my-photos", result.normalizedPath);
    try std.testing.expectEqualStrings("s3", result.type);
}

test "normalizedPath puts a short name in a relative base directory, under the current directory" {
    const allocator = std.testing.allocator;
    var result = try createStorage(allocator, std.testing.io, "scenario/files", "my-photos", null, null);
    defer result.deinit(allocator);
    const expected = try resolved(allocator, "scenario/files/my-photos");
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, result.normalizedPath);
}

test "returns type \"encrypted-fs\" when both keys are provided" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, .{
        .encryptionPublicKey = keys.publicKey,
        .decryptionKeyMap = keys.keyMap,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("encrypted-fs", result.@"type");
}

test "returns type \"encrypted-s3\" for s3 path with encryption" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "s3:my-bucket/path", null, .{
        .encryptionPublicKey = keys.publicKey,
        .decryptionKeyMap = keys.keyMap,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("encrypted-s3", result.@"type");
}

test "storage and rawStorage have the same location when encrypted" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, .{
        .encryptionPublicKey = keys.publicKey,
        .decryptionKeyMap = keys.keyMap,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(result.rawStorage.location, result.storage.location);
}

test "rawStorage is a StoragePrefixWrapper when encrypted" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, .{
        .encryptionPublicKey = keys.publicKey,
        .decryptionKeyMap = keys.keyMap,
    });
    defer result.deinit(allocator);
    try std.testing.expect(isStoragePrefixWrapper(result.rawStorage));
}

test "does not encrypt when only decryptionKeyMap is provided" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, .{
        .decryptionKeyMap = keys.keyMap,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("fs", result.@"type");
}

test "does not encrypt when only encryptionPublicKey is provided" {
    const allocator = std.testing.allocator;
    var keys = try loadFixtureKeys(allocator);
    defer keys.destroy(allocator);
    var result = try createStorage(allocator, std.testing.io, "", "fs:/some/path", null, .{
        .encryptionPublicKey = keys.publicKey,
    });
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings("fs", result.@"type");
}
