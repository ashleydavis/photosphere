const std = @import("std");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const ziggy = @import("ziggy");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const hash_cache = node_api.hash_cache;
const HashCache = hash_cache.HashCache;
const IHashCacheEntry = hash_cache.IHashCacheEntry;
const getHashCacheDir = hash_cache.getHashCacheDir;
const getDatabaseCacheDir = node_api.database_cache_dir.getDatabaseCacheDir;
const getCacheDir = node_utils.fs.getCacheDir;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const path = node_utils.path;
const errors = utils.errors;
const Sha256 = std.crypto.hash.sha2.Sha256;
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");

//
// Helper function to create a file hash.
//
fn createHash(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(content, &digest, .{});
    return allocator.dupe(u8, &digest);
}

//
// The time of a date (year, month index and day) in UTC, the time zone the tests run in.
//
fn localDate(year: i64, monthIndex: i64, day: i64) i64 {
    // Days from 1970-01-01 to the date, by the civil-from-days algorithm run backwards.
    const adjustedYear = if (monthIndex < 2) year - 1 else year;
    const era = @divFloor(adjustedYear, 400);
    const yearOfEra = adjustedYear - era * 400;
    const monthFromMarch = if (monthIndex < 2) monthIndex + 10 else monthIndex - 2;
    const dayOfYear = @divFloor(153 * monthFromMarch + 2, 5) + day - 1;
    const dayOfEra = yearOfEra * 365 + @divFloor(yearOfEra, 4) - @divFloor(yearOfEra, 100) + dayOfYear;
    const days = era * 146097 + dayOfEra - 719468;
    return days * 86_400_000;
}

//
// The state each HashCache test starts from.
//
const CacheTest = struct {
    // The cache directory of the test.
    cacheDir: []const u8,

    // The cache under test.
    hashCache: HashCache,

    //
    // Creates the cache in a directory of its own.
    //
    fn init(self: *CacheTest, name: []const u8) !void {
        self.cacheDir = try temp_dirs.makeTempDir(std.testing.allocator, std.testing.io, name);
        self.hashCache = try HashCache.init(std.testing.allocator, self.cacheDir, false);
    }

    //
    // Frees the cache and removes its directory.
    //
    fn deinit(self: *CacheTest) void {
        temp_dirs.removeTempDir(std.testing.io, self.cacheDir);
        std.testing.allocator.free(self.cacheDir);
        self.hashCache.deinit(std.testing.allocator);
    }
};

test "should initialize with empty cache" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const loaded = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    try std.testing.expectEqual(false, loaded);
    try std.testing.expectEqual(@as(u32, 0), context.hashCache.getEntryCount());
}

test "should add and retrieve hash" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const filePath = "test/file1.txt";
    const hash = try createHash(allocator, "file content");
    defer allocator.free(hash);
    const fileSize = 100;
    const lastModified = std.Io.Clock.real.now(std.testing.io).toMilliseconds();

    try context.hashCache.addHash(std.testing.allocator, filePath, .{
        .hash = hash,
        .length = fileSize,
        .lastModified = lastModified,
    });

    const retrieved = (try context.hashCache.getHash(allocator, filePath)).?;
    defer allocator.free(retrieved.hash);
    if (retrieved.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqualSlices(u8, hash, retrieved.hash);
    try std.testing.expectEqual(@as(u64, fileSize), retrieved.length);
    try std.testing.expectEqual(lastModified, retrieved.lastModified);
    try std.testing.expectEqual(@as(u32, 1), context.hashCache.getEntryCount());
}

test "should update existing hash" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const filePath = "test/file2.txt";
    const originalHash = try createHash(allocator, "original content");
    defer allocator.free(originalHash);
    try context.hashCache.addHash(std.testing.allocator, filePath, .{
        .hash = originalHash,
        .length = 100,
        .lastModified = localDate(2023, 1, 1),
    });

    // Update with new hash
    const hash2 = try createHash(allocator, "updated content");
    defer allocator.free(hash2);
    try context.hashCache.addHash(std.testing.allocator, filePath, .{
        .hash = hash2,
        .length = 200,
        .lastModified = localDate(2023, 2, 1),
    });

    const retrieved = (try context.hashCache.getHash(allocator, filePath)).?;
    defer allocator.free(retrieved.hash);
    if (retrieved.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqualSlices(u8, hash2, retrieved.hash);
    try std.testing.expectEqual(@as(u64, 200), retrieved.length);
    try std.testing.expectEqual(localDate(2023, 2, 1), retrieved.lastModified);
    try std.testing.expectEqual(@as(u32, 1), context.hashCache.getEntryCount()); // Count should still be 1
}

test "should save and load cache" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);

    // Add some hashes
    const hash1 = try createHash(allocator, "content 1");
    defer allocator.free(hash1);
    const hash2 = try createHash(allocator, "content 2");
    defer allocator.free(hash2);
    try context.hashCache.addHash(std.testing.allocator, "test/file1.txt", .{
        .hash = hash1,
        .length = 100,
        .lastModified = localDate(2023, 1, 1),
    });
    try context.hashCache.addHash(std.testing.allocator, "test/file2.txt", .{
        .hash = hash2,
        .length = 200,
        .lastModified = localDate(2023, 2, 1),
    });

    // Save the cache
    try context.hashCache.save(std.testing.allocator, io, log);

    // Create a new cache instance and load
    var newCache = try HashCache.init(std.testing.allocator, context.cacheDir, false);
    defer newCache.deinit(std.testing.allocator);
    const loaded = try newCache.load(std.testing.allocator, io, log);

    try std.testing.expectEqual(true, loaded);
    try std.testing.expectEqual(@as(u32, 2), newCache.getEntryCount());

    // Check that hashes are retrieved correctly
    const retrieved1 = (try newCache.getHash(allocator, "test/file1.txt")).?;
    defer allocator.free(retrieved1.hash);
    if (retrieved1.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqualSlices(u8, hash1, retrieved1.hash);
    try std.testing.expectEqual(@as(u64, 100), retrieved1.length);
    try std.testing.expectEqual(localDate(2023, 1, 1), retrieved1.lastModified);

    const retrieved2 = (try newCache.getHash(allocator, "test/file2.txt")).?;
    defer allocator.free(retrieved2.hash);
    if (retrieved2.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqualSlices(u8, hash2, retrieved2.hash);
    try std.testing.expectEqual(@as(u64, 200), retrieved2.length);
    try std.testing.expectEqual(localDate(2023, 2, 1), retrieved2.lastModified);
}

test "should handle non-existent hashes" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    try std.testing.expect(try context.hashCache.getHash(std.testing.allocator, "non-existent-file.txt") == null);
}

test "should remove hash" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const filePath = "test/file3.txt";
    const hash = try createHash(allocator, "content");
    defer allocator.free(hash);
    try context.hashCache.addHash(std.testing.allocator, filePath, .{
        .hash = hash,
        .length = 100,
        .lastModified = 1000,
    });
    try std.testing.expectEqual(@as(u32, 1), context.hashCache.getEntryCount());

    // Remove the hash
    try std.testing.expectEqual(true, try context.hashCache.removeHash(allocator, filePath));
    try std.testing.expectEqual(@as(u32, 0), context.hashCache.getEntryCount());

    // Try to get the removed hash
    try std.testing.expect(try context.hashCache.getHash(allocator, filePath) == null);
}

test "should return false when removing non-existent hash" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    try std.testing.expectEqual(false, try context.hashCache.removeHash(allocator, "non-existent-file.txt"));
}

test "should properly handle paths with different slashes" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const hash = try createHash(allocator, "content");
    defer allocator.free(hash);
    try context.hashCache.addHash(std.testing.allocator, "test\\file4.txt", .{
        .hash = hash,
        .length = 100,
        .lastModified = 1000,
    }); // Windows-style path

    // Should normalize paths internally
    const retrieved = (try context.hashCache.getHash(allocator, "test/file4.txt")).?; // Unix-style path
    defer allocator.free(retrieved.hash);
    if (retrieved.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqualSlices(u8, hash, retrieved.hash);
}

test "should maintain sorted order when adding hashes" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);

    // Add hashes in non-alphabetical order
    const files = [_][]const u8{
        "z/file.txt",
        "a/file.txt",
        "m/file.txt",
        "c/file.txt",
    };

    for (files) |file| {
        const content = try std.fmt.allocPrint(allocator, "content of {s}", .{file});
        defer allocator.free(content);
        const entryHash = try createHash(allocator, content);
        defer allocator.free(entryHash);
        try context.hashCache.addHash(std.testing.allocator, file, .{
            .hash = entryHash,
            .length = 100,
            .lastModified = 1000,
        });
    }

    // Save and reload to verify order
    try context.hashCache.save(std.testing.allocator, io, log);

    var newCache = try HashCache.init(std.testing.allocator, context.cacheDir, false);
    defer newCache.deinit(std.testing.allocator);
    _ = try newCache.load(std.testing.allocator, io, log);

    // Verify all hashes can be retrieved
    for (files) |file| {
        const retrieved = (try newCache.getHash(allocator, file)).?;
        defer allocator.free(retrieved.hash);
        if (retrieved.assetId) |assetId| allocator.free(assetId);
        const content = try std.fmt.allocPrint(allocator, "content of {s}", .{file});
        defer allocator.free(content);
        const expectedHash = try createHash(allocator, content);
        defer allocator.free(expectedHash);
        try std.testing.expectEqualSlices(u8, expectedHash, retrieved.hash);
    }
}

test "should handle buffer resizing for large entries" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    // Add a large number of entries to force buffer resizing
    const largeEntryCount = 1000;

    var index: u64 = 0;
    while (index < largeEntryCount) : (index += 1) {
        const key = try std.fmt.allocPrint(allocator, "file{d:0>4}.txt", .{index});
        defer allocator.free(key);
        const content = try std.fmt.allocPrint(allocator, "content {d}", .{index});
        defer allocator.free(content);
        const entryHash = try createHash(allocator, content);
        defer allocator.free(entryHash);
        try context.hashCache.addHash(std.testing.allocator, key, .{
            .hash = entryHash,
            .length = index,
            .lastModified = 1000,
        });
    }

    try std.testing.expectEqual(@as(u32, largeEntryCount), context.hashCache.getEntryCount());

    // Verify a random entry
    var randomBytes: [4]u8 = undefined;
    std.testing.io.random(&randomBytes);
    const randomIndex = std.mem.readInt(u32, &randomBytes, .little) % largeEntryCount;
    const key = try std.fmt.allocPrint(allocator, "file{d:0>4}.txt", .{randomIndex});
    defer allocator.free(key);
    const retrieved = (try context.hashCache.getHash(allocator, key)).?;
    defer allocator.free(retrieved.hash);
    if (retrieved.assetId) |assetId| allocator.free(assetId);

    const content = try std.fmt.allocPrint(allocator, "content {d}", .{randomIndex});
    defer allocator.free(content);
    const expectedHash = try createHash(allocator, content);
    defer allocator.free(expectedHash);
    try std.testing.expectEqualSlices(u8, expectedHash, retrieved.hash);
    try std.testing.expectEqual(@as(u64, randomIndex), retrieved.length);
}

test "should correctly calculate entry size" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);

    // Add entries with different path lengths
    const shortPath = "a.txt";
    const longPath = "very/long/path/with/multiple/directories/and/a/long/filename.extension";

    const shortHash = try createHash(allocator, "short");
    defer allocator.free(shortHash);
    try context.hashCache.addHash(std.testing.allocator, shortPath, .{
        .hash = shortHash,
        .length = 100,
        .lastModified = 1000,
    });
    const longHash = try createHash(allocator, "long");
    defer allocator.free(longHash);
    try context.hashCache.addHash(std.testing.allocator, longPath, .{
        .hash = longHash,
        .length = 200,
        .lastModified = 1000,
    });

    // Save and reload to verify
    try context.hashCache.save(std.testing.allocator, io, log);

    var newCache = try HashCache.init(std.testing.allocator, context.cacheDir, false);
    defer newCache.deinit(std.testing.allocator);
    _ = try newCache.load(std.testing.allocator, io, log);

    // Verify both entries
    const shortRetrieved = (try newCache.getHash(allocator, shortPath)).?;
    defer allocator.free(shortRetrieved.hash);
    if (shortRetrieved.assetId) |assetId| allocator.free(assetId);
    const shortExpected = try createHash(allocator, "short");
    defer allocator.free(shortExpected);
    try std.testing.expectEqualSlices(u8, shortExpected, shortRetrieved.hash);
    const longRetrieved = (try newCache.getHash(allocator, longPath)).?;
    defer allocator.free(longRetrieved.hash);
    if (longRetrieved.assetId) |assetId| allocator.free(assetId);
    const longExpected = try createHash(allocator, "long");
    defer allocator.free(longExpected);
    try std.testing.expectEqualSlices(u8, longExpected, longRetrieved.hash);
}

test "should validate hash length" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    try std.testing.expectError(error.Thrown, context.hashCache.addHash(std.testing.allocator, "test/file.txt", .{
        .hash = "too-short", // Not 32 bytes
        .length = 100,
        .lastModified = 1000,
    }));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "Invalid hash length") != null);
}

test "addHash refuses a length that does not fit 48 bits with a RangeError" {
    const log = utils.mute_log.MuteLog.init();
    // Writing a 48 bit integer throws a RangeError for a value of 2 ** 48 or more.
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const hash = try createHash(std.testing.allocator, "content");
    defer std.testing.allocator.free(hash);
    try std.testing.expectError(error.Thrown, context.hashCache.addHash(std.testing.allocator, "test/file.txt", .{
        .hash = hash,
        .length = 300000000000000,
        .lastModified = 1000,
    }));
    try std.testing.expectEqualStrings("RangeError", errors.lastErrorName());
    try std.testing.expectEqualStrings("The value of \"value\" is out of range. It must be >= 0 and < 2 ** 48. Received 300000000000000", errors.lastErrorMessage());
}

test "should handle binary search edge cases" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    // Add entries to test binary search
    var index: u64 = 0;
    while (index < 10) : (index += 2) { // Add even numbers only
        const key = try std.fmt.allocPrint(allocator, "file{d}.txt", .{index});
        defer allocator.free(key);
        const content = try std.fmt.allocPrint(allocator, "content {d}", .{index});
        defer allocator.free(content);
        const entryHash = try createHash(allocator, content);
        defer allocator.free(entryHash);
        try context.hashCache.addHash(std.testing.allocator, key, .{
            .hash = entryHash,
            .length = index,
            .lastModified = 1000,
        });
    }

    // Test getting a hash at the start of the range
    const first = (try context.hashCache.getHash(allocator, "file0.txt")).?;
    allocator.free(first.hash);
    if (first.assetId) |assetId| allocator.free(assetId);

    // Test getting a hash at the end of the range
    const last = (try context.hashCache.getHash(allocator, "file8.txt")).?;
    allocator.free(last.hash);
    if (last.assetId) |assetId| allocator.free(assetId);

    // Test getting a hash in the middle
    const middle = (try context.hashCache.getHash(allocator, "file4.txt")).?;
    allocator.free(middle.hash);
    if (middle.assetId) |assetId| allocator.free(assetId);

    // Test with missing hashes (odd numbers)
    try std.testing.expect(try context.hashCache.getHash(allocator, "file1.txt") == null);
    try std.testing.expect(try context.hashCache.getHash(allocator, "file3.txt") == null);
    try std.testing.expect(try context.hashCache.getHash(allocator, "file5.txt") == null);

    // Test with a path that would be before the first entry
    try std.testing.expect(try context.hashCache.getHash(allocator, "aaa.txt") == null);

    // Test with a path that would be after the last entry
    try std.testing.expect(try context.hashCache.getHash(allocator, "zzz.txt") == null);
}

//
// Builds a cache entry with predictable content for the encode/decode and merge tests.
//
fn makeEntry(allocator: std.mem.Allocator, filePath: []const u8) !IHashCacheEntry {
    const content = try std.fmt.allocPrint(allocator, "content of {s}", .{filePath});
    defer allocator.free(content);
    const hash = try createHash(allocator, content);
    defer allocator.free(hash);
    return .{
        .key = filePath,
        .hash = hash[0..32].*,
        .length = filePath.len,
        .lastModified = localDate(2024, 0, 1),
        .assetId = null,
        .keyedBySourceId = false,
    };
}

//
// Replaces the checksum at the end of an encoded cache file with the checksum of the rest.
//
fn rechecksum(allocator: std.mem.Allocator, encoded: []u8) ![]u8 {
    const dataWithoutChecksum = encoded[0 .. encoded.len - 32];
    var digest: [32]u8 = undefined;
    Sha256.hash(dataWithoutChecksum, &digest, .{});
    return std.mem.concat(allocator, u8, &.{ dataWithoutChecksum, &digest });
}

test "round-trips a set of entries" {
    const allocator = std.testing.allocator;
    const entries = [_]IHashCacheEntry{
        try makeEntry(allocator, "a/one.txt"),
        try makeEntry(allocator, "b/two.txt"),
        try makeEntry(allocator, "c/three.txt"),
    };

    const encoded = try HashCache.encodeEntries(allocator, &entries);
    defer allocator.free(encoded);
    const decoded = (try HashCache.decodeEntries(allocator, encoded)).?;
    defer freeDecodedEntries(allocator, decoded);

    try std.testing.expectEqual(@as(usize, 3), decoded.len);
    for (entries, 0..) |entry, entryIndex| {
        try std.testing.expectEqualStrings(entry.key, decoded[entryIndex].key);
        try std.testing.expectEqualSlices(u8, &entry.hash, &decoded[entryIndex].hash);
        try std.testing.expectEqual(entry.length, decoded[entryIndex].length);
        try std.testing.expectEqual(entry.lastModified, decoded[entryIndex].lastModified);
    }
}

test "round-trips an empty set of entries" {
    const allocator = std.testing.allocator;
    const encoded = try HashCache.encodeEntries(allocator, &.{});
    defer allocator.free(encoded);
    const decoded = (try HashCache.decodeEntries(allocator, encoded)).?;
    defer freeDecodedEntries(allocator, decoded);

    try std.testing.expectEqual(@as(usize, 0), decoded.len);
}

test "returns undefined for an absent file" {
    try std.testing.expect(try HashCache.decodeEntries(std.testing.allocator, null) == null);
}

test "returns undefined for a buffer that is too small" {
    const tooSmall = [_]u8{0} ** 39;
    try std.testing.expect(try HashCache.decodeEntries(std.testing.allocator, &tooSmall) == null);
}

test "returns undefined for an unsupported version" {
    const allocator = std.testing.allocator;
    const encoded = try HashCache.encodeEntries(allocator, &.{try makeEntry(allocator, "a/one.txt")});
    defer allocator.free(encoded);

    // Bump the version, then re-checksum so only the version makes it unusable.
    std.mem.writeInt(u32, encoded[0..4], 99, .little);
    const rechecked = try rechecksum(allocator, encoded);
    defer allocator.free(rechecked);

    try std.testing.expect(try HashCache.decodeEntries(allocator, rechecked) == null);
}

test "returns undefined when the checksum does not match" {
    const allocator = std.testing.allocator;
    const encoded = try HashCache.encodeEntries(allocator, &.{try makeEntry(allocator, "a/one.txt")});
    defer allocator.free(encoded);

    // Corrupt a byte in the middle of the entries without touching the checksum.
    encoded[20] = encoded[20] ^ 0xff;

    try std.testing.expect(try HashCache.decodeEntries(allocator, encoded) == null);
}

test "returns undefined when an entry runs past the end of the data" {
    const allocator = std.testing.allocator;
    const encoded = try HashCache.encodeEntries(allocator, &.{try makeEntry(allocator, "a/one.txt")});
    defer allocator.free(encoded);

    // Claim a second entry that is not there, then re-checksum so only the truncation is wrong.
    std.mem.writeInt(u32, encoded[4..8], 2, .little);
    const rechecked = try rechecksum(allocator, encoded);
    defer allocator.free(rechecked);

    try std.testing.expect(try HashCache.decodeEntries(allocator, rechecked) == null);
}

//
// Reads and decodes the cache file written to a directory.
//
fn readCacheFile(allocator: std.mem.Allocator, cacheDir: []const u8) !?[]IHashCacheEntry {
    const cachePath = try std.fs.path.join(allocator, &.{ cacheDir, "hash-cache-x.dat" });
    defer allocator.free(cachePath);
    const text = try test_files.readFile(allocator, std.testing.io, cachePath);
    defer allocator.free(text);
    return HashCache.decodeEntries(allocator, text);
}

//
// Frees the entries a decode returned, with the keys and asset ids copied into them.
//
fn freeDecodedEntries(allocator: std.mem.Allocator, entries: []IHashCacheEntry) void {
    for (entries) |entry| {
        allocator.free(entry.key);
        if (entry.assetId) |assetId| {
            allocator.free(assetId);
        }
    }
    allocator.free(entries);
}

//
// Writes a cache file containing the supplied entries, as if another instance had saved it.
//
fn writeCacheFile(allocator: std.mem.Allocator, cacheDir: []const u8, entries: []const IHashCacheEntry) !void {
    const cachePath = try std.fs.path.join(allocator, &.{ cacheDir, "hash-cache-x.dat" });
    defer allocator.free(cachePath);
    const encoded = try HashCache.encodeEntries(allocator, entries);
    defer allocator.free(encoded);
    try test_files.writeFile(std.testing.io, cachePath, encoded);
}

//
// The keys of decoded entries, in order.
//
fn entryKeys(allocator: std.mem.Allocator, entries: []const IHashCacheEntry) ![]const []const u8 {
    const keys = try allocator.alloc([]const u8, entries.len);
    for (entries, 0..) |entry, index| {
        keys[index] = entry.key;
    }
    return keys;
}

//
// Checks a list of strings.
//
fn expectStrings(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedString, actualString| {
        try std.testing.expectEqualStrings(expectedString, actualString);
    }
}

//
// Adds an entry built by makeEntry to a cache.
//
fn addEntry(allocator: std.mem.Allocator, cache: *HashCache, entry: IHashCacheEntry) !void {
    try cache.addHash(allocator, entry.key, .{
        .hash = &entry.hash,
        .length = entry.length,
        .lastModified = entry.lastModified,
    });
}

test "merges its own additions onto entries already on disk" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    try writeCacheFile(allocator, cacheDir, &.{ try makeEntry(allocator, "a/one.txt"), try makeEntry(allocator, "b/two.txt") });

    var hashCache = try HashCache.init(allocator, cacheDir, false);
    defer hashCache.deinit(allocator);
    _ = try hashCache.load(allocator, io, log);
    try addEntry(allocator, &hashCache, try makeEntry(allocator, "c/three.txt"));
    try hashCache.save(allocator, io, log);

    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{ "a/one.txt", "b/two.txt", "c/three.txt" }, keys);
}

test "keeps entries another instance added after this one loaded" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);

    // Both instances load the same (empty) cache, so neither knows about the other's entries.
    var firstCache = try HashCache.init(allocator, cacheDir, false);
    defer firstCache.deinit(allocator);
    var secondCache = try HashCache.init(allocator, cacheDir, false);
    defer secondCache.deinit(allocator);
    _ = try firstCache.load(allocator, io, log);
    _ = try secondCache.load(allocator, io, log);

    try addEntry(allocator, &firstCache, try makeEntry(allocator, "first/file.txt"));
    try firstCache.save(allocator, io, log);

    try addEntry(allocator, &secondCache, try makeEntry(allocator, "second/file.txt"));
    try secondCache.save(allocator, io, log);

    // Before merge-on-save the second save overwrote the first instance's entry.
    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{ "first/file.txt", "second/file.txt" }, keys);

    // The saving instance also picks up the entry it merged in.
    const merged = (try secondCache.getHash(allocator, "first/file.txt")).?;
    allocator.free(merged.hash);
    if (merged.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqual(@as(u32, 2), secondCache.getEntryCount());
}

test "loses no entries when many instances load together and save one after another" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    const writerCount = 10;
    var caches: [writerCount]HashCache = undefined;

    // Every instance loads before any of them saves, the situation that used to lose entries.
    for (&caches) |*cache| {
        cache.* = try HashCache.init(allocator, cacheDir, false);
        _ = try cache.load(allocator, io, log);
    }
    defer {
        for (&caches) |*cache| {
            cache.deinit(allocator);
        }
    }

    for (&caches, 0..) |*cache, writerIndex| {
        const key = try std.fmt.allocPrint(allocator, "writer{d}/file.txt", .{writerIndex});
        defer allocator.free(key);
        try addEntry(allocator, cache, try makeEntry(allocator, key));
        try cache.save(allocator, io, log);
    }

    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    try std.testing.expectEqual(@as(usize, writerCount), onDisk.len);
    var writerIndex: usize = 0;
    while (writerIndex < writerCount) : (writerIndex += 1) {
        const key = try std.fmt.allocPrint(allocator, "writer{d}/file.txt", .{writerIndex});
        defer allocator.free(key);
        var found = false;
        for (onDisk) |entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                found = true;
            }
        }
        try std.testing.expect(found);
    }
}

test "applies removals to the on-disk cache instead of resurrecting them" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    try writeCacheFile(allocator, cacheDir, &.{ try makeEntry(allocator, "a/one.txt"), try makeEntry(allocator, "b/two.txt") });

    var hashCache = try HashCache.init(allocator, cacheDir, false);
    defer hashCache.deinit(allocator);
    _ = try hashCache.load(allocator, io, log);
    try std.testing.expectEqual(true, try hashCache.removeHash(allocator, "a/one.txt"));
    try hashCache.save(allocator, io, log);

    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{"b/two.txt"}, keys);
}

//
// What one overlapping saver of the test below is started with, copied onto its thread, so it shares nothing with the test thread.
//
const ISaverStart = struct {
    // The cache directory, in the first cacheDirLength bytes.
    cacheDir: [512]u8,

    // How many bytes of cacheDir hold the directory.
    cacheDirLength: usize,

    // Which saver this is, which names the entry it adds.
    writerIndex: usize,
};

//
// One of the overlapping savers of the test below. It makes its own allocator and Io, and its own cache, which it loads, adds its
// entry to and saves.
//
fn saveOverlapping(start: ISaverStart) void {
    // The thread's own log, which writes to the console.
    const log = utils.mute_log.MuteLog.init();
    var thread_allocator: ziggy.utils.thread_allocator.ThreadAllocator = .init;
    defer thread_allocator.deinit();
    var threaded: std.Io.Threaded = .init_single_threaded;
    threaded.allocator = thread_allocator.allocator();
    defer threaded.deinit();
    const io = threaded.io();
    const allocator = std.testing.allocator;
    var cache = HashCache.init(allocator, start.cacheDir[0..start.cacheDirLength], false) catch |err| {
        std.debug.panic("init failed: {s}", .{@errorName(err)});
    };
    defer cache.deinit(allocator);
    _ = cache.load(allocator, io, log) catch |err| {
        std.debug.panic("load failed: {s}", .{@errorName(err)});
    };
    const key = std.fmt.allocPrint(allocator, "overlap{d}/file.txt", .{start.writerIndex}) catch |err| {
        std.debug.panic("naming the entry failed: {s}", .{@errorName(err)});
    };
    defer allocator.free(key);
    const entry = makeEntry(allocator, key) catch |err| {
        std.debug.panic("making the entry failed: {s}", .{@errorName(err)});
    };
    addEntry(allocator, &cache, entry) catch |err| {
        std.debug.panic("adding the entry failed: {s}", .{@errorName(err)});
    };
    cache.save(allocator, io, log) catch |err| {
        std.debug.panic("save failed: {s}", .{@errorName(err)});
    };
}

test "never publishes a corrupt file when saves overlap" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    // Overlapping saves used to share one temp file path and interleave their bytes into it,
    // so the published file failed its checksum and the whole cache was discarded on load.
    const writerCount = 8;
    var threads: [writerCount]std.Thread = undefined;
    for (&threads, 0..) |*thread, writerIndex| {
        var start: ISaverStart = .{
            .cacheDir = undefined,
            .cacheDirLength = cacheDir.len,
            .writerIndex = writerIndex,
        };
        @memcpy(start.cacheDir[0..cacheDir.len], cacheDir);
        thread.* = try std.Thread.spawn(.{}, saveOverlapping, .{start});
    }
    for (threads) |thread| {
        thread.join();
    }

    // The file is always a complete, checksum-valid cache, whichever save published last.
    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    try std.testing.expect(onDisk.len > 0);
}

test "clears the changeset after a save so later saves only apply later changes" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    var hashCache = try HashCache.init(allocator, cacheDir, false);
    defer hashCache.deinit(allocator);
    _ = try hashCache.load(allocator, io, log);
    try addEntry(allocator, &hashCache, try makeEntry(allocator, "first/file.txt"));
    try hashCache.save(allocator, io, log);

    // Another instance replaces the file wholesale, dropping the first entry.
    try writeCacheFile(allocator, cacheDir, &.{try makeEntry(allocator, "other/file.txt")});

    try addEntry(allocator, &hashCache, try makeEntry(allocator, "second/file.txt"));
    try hashCache.save(allocator, io, log);

    // Only the change made since the last save is applied, not the whole in-memory snapshot.
    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{ "other/file.txt", "second/file.txt" }, keys);
}

test "clears the changeset on load so pre-load changes are not re-applied" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-cache-concurrent-test");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    var hashCache = try HashCache.init(allocator, cacheDir, false);
    defer hashCache.deinit(allocator);
    _ = try hashCache.load(allocator, io, log);
    try addEntry(allocator, &hashCache, try makeEntry(allocator, "discarded/file.txt"));

    // Reloading throws away everything that was not saved.
    _ = try hashCache.load(allocator, io, log);

    try addEntry(allocator, &hashCache, try makeEntry(allocator, "kept/file.txt"));
    try hashCache.save(allocator, io, log);

    const onDisk = (try readCacheFile(allocator, cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{"kept/file.txt"}, keys);
}

test "gives two databases two different cache directories" {
    const allocator = std.testing.allocator;
    // An entry records the id its file has in the database, and the same photo imported into two
    // databases has two ids, so one cache cannot serve both.
    const oneDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(oneDir);
    const twoDir = try getHashCacheDir(allocator, "/photos/two");
    defer allocator.free(twoDir);
    try std.testing.expect(!std.mem.eql(u8, oneDir, twoDir));
}

test "gives the same database the same cache directory every time" {
    const allocator = std.testing.allocator;
    const firstDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(firstDir);
    const secondDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(secondDir);
    try std.testing.expectEqualStrings(firstDir, secondDir);
}

test "names the hash cache apart from anything else kept about the database" {
    const allocator = std.testing.allocator;
    // The database's cache directory is shared with whatever else this machine works out about
    // it, so the hash cache has a name of its own inside rather than being the directory itself.
    const cacheDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(cacheDir);
    try std.testing.expectEqualStrings("hash-cache", path.basename(cacheDir));
}

test "makes a directory name out of a database path that could never be one" {
    const allocator = std.testing.allocator;
    // An S3 database path has colons and slashes in it, which cannot be pasted into a directory
    // name on any platform.
    const databaseCacheDir = try getDatabaseCacheDir(allocator, "s3:my-bucket:/photos/db");
    defer allocator.free(databaseCacheDir);
    const name = path.basename(databaseCacheDir);
    try std.testing.expect(name.len > 0);
    for (name) |character| {
        try std.testing.expect(std.ascii.isDigit(character) or (character >= 'a' and character <= 'f'));
    }
}

test "sits under the platform cache directory, not the process temp directory" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    // Everything the cache knows can be recomputed, but recomputing it for a photo library means
    // copying and hashing every photo already imported. Under the process temp directory that
    // happened at every reboot on Linux, and after a few untouched days on macOS, with nothing
    // to say it had.
    const runRoot = try temp_dirs.makeTempDir(allocator, io, "hash-cache-home-check");
    defer allocator.free(runRoot);
    defer temp_dirs.removeTempDir(io, runRoot);
    const cacheDirEnv = try path.join(allocator, &.{ runRoot, "cache" });
    defer allocator.free(cacheDirEnv);
    try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDirEnv);
    defer test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", null) catch |err| {
        std.debug.panic("PHOTOSPHERE_CACHE_DIR could not be put back: {s}", .{@errorName(err)});
    };
    const tmpDirEnv = try path.join(allocator, &.{ runRoot, "scratch" });
    defer allocator.free(tmpDirEnv);
    try test_environment.setEnv("PHOTOSPHERE_TMP_DIR", tmpDirEnv);
    defer test_environment.restoreTmpDir() catch |err| {
        std.debug.panic("PHOTOSPHERE_TMP_DIR could not be put back: {s}", .{@errorName(err)});
    };

    const cacheDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(cacheDir);

    const expectedCacheDir = try getCacheDir(allocator);
    defer allocator.free(expectedCacheDir);
    try std.testing.expect(std.mem.startsWith(u8, cacheDir, expectedCacheDir));
    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    try std.testing.expect(!std.mem.startsWith(u8, cacheDir, processTmpDir));
}

test "sits inside the database cache directory, which is where anything else about a database goes" {
    const allocator = std.testing.allocator;
    const databaseCacheDir = try getDatabaseCacheDir(allocator, "/photos/one");
    defer allocator.free(databaseCacheDir);
    const cacheDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(cacheDir);
    try std.testing.expectEqualStrings(databaseCacheDir, path.dirname(cacheDir));
}

test "is still found once the process temp directory has been taken away" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    // This is the restart, as far as a test can stage one: the scratch directory is gone and the
    // cache is read back anyway. Every platform gets this, because every platform's temp
    // directory is swept by something the app never hears about.
    const runRoot = try temp_dirs.makeTempDir(allocator, io, "hash-cache-survives-temp");
    defer allocator.free(runRoot);
    defer temp_dirs.removeTempDir(io, runRoot);
    const cacheDirEnv = try path.join(allocator, &.{ runRoot, "cache" });
    defer allocator.free(cacheDirEnv);
    try test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", cacheDirEnv);
    defer test_environment.setEnv("PHOTOSPHERE_CACHE_DIR", null) catch |err| {
        std.debug.panic("PHOTOSPHERE_CACHE_DIR could not be put back: {s}", .{@errorName(err)});
    };
    const tmpDirEnv = try path.join(allocator, &.{ runRoot, "scratch" });
    defer allocator.free(tmpDirEnv);
    try test_environment.setEnv("PHOTOSPHERE_TMP_DIR", tmpDirEnv);
    defer test_environment.restoreTmpDir() catch |err| {
        std.debug.panic("PHOTOSPHERE_TMP_DIR could not be put back: {s}", .{@errorName(err)});
    };
    const processTmpDir = try getProcessTmpDir(allocator, io);
    defer allocator.free(processTmpDir);
    try std.Io.Dir.cwd().createDirPath(io, processTmpDir);

    const cacheDir = try getHashCacheDir(allocator, "/photos/one");
    defer allocator.free(cacheDir);
    var writer = try HashCache.init(allocator, cacheDir, false);
    defer writer.deinit(allocator);
    _ = try writer.load(allocator, io, log);
    const photoHash = try createHash(allocator, "photo");
    defer allocator.free(photoHash);
    try writer.addSourceHash(allocator, "device-item-1", .{
        .hash = photoHash,
        .length = 4096,
        .lastModified = 1700000000000,
    });
    try writer.save(allocator, io, log);

    // The process temp directory itself goes, exactly as a boot-time sweep of /tmp takes it.
    // Nothing put anything in it, so removing the directory alone is the whole of it.
    try std.Io.Dir.cwd().deleteDir(io, processTmpDir);

    var reader = try HashCache.init(allocator, cacheDir, false);
    defer reader.deinit(allocator);
    _ = try reader.load(allocator, io, log);

    const read = (try reader.getHash(allocator, "device-item-1")).?;
    defer allocator.free(read.hash);
    if (read.assetId) |assetId| allocator.free(assetId);
    try std.testing.expectEqual(@as(u64, 4096), read.length);
}

test "a new entry has no asset id until one is recorded" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });

    const fresh = (try context.hashCache.getHash(allocator, "photos/one.jpg")).?;
    defer allocator.free(fresh.hash);
    if (fresh.assetId) |assetId| allocator.free(assetId);
    try std.testing.expect(fresh.assetId == null);
}

test "records an asset id against an entry" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });

    try std.testing.expectEqual(true, try context.hashCache.setAssetId(std.testing.allocator, "photos/one.jpg", "2f1c4a2e-0000-4000-8000-00000000abcd"));

    var recorded = (try context.hashCache.getHash(allocator, "photos/one.jpg")).?;
    defer recorded.deinit(allocator);
    try std.testing.expectEqualStrings("2f1c4a2e-0000-4000-8000-00000000abcd", recorded.assetId.?);
}

test "an asset id survives a save and a load, which is the whole point of recording it" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);
    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });
    _ = try context.hashCache.setAssetId(std.testing.allocator, "photos/one.jpg", "2f1c4a2e-0000-4000-8000-00000000abcd");
    try context.hashCache.save(std.testing.allocator, io, log);

    var reloaded = try HashCache.init(std.testing.allocator, context.cacheDir, false);
    defer reloaded.deinit(std.testing.allocator);
    _ = try reloaded.load(std.testing.allocator, io, log);

    var reloadedEntry = (try reloaded.getHash(allocator, "photos/one.jpg")).?;
    defer reloadedEntry.deinit(allocator);
    try std.testing.expectEqualStrings("2f1c4a2e-0000-4000-8000-00000000abcd", reloadedEntry.assetId.?);
}

test "reports that nothing was recorded when there is no entry to record it against" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    try std.testing.expectEqual(false, try context.hashCache.setAssetId(std.testing.allocator, "photos/missing.jpg", "some-asset-id"));
}

test "re-hashing a file clears its asset id, because the id described the old content" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });
    _ = try context.hashCache.setAssetId(std.testing.allocator, "photos/one.jpg", "2f1c4a2e-0000-4000-8000-00000000abcd");

    const changedHash = try createHash(allocator, "one changed");
    defer allocator.free(changedHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = changedHash,
        .length = 20,
        .lastModified = 2000,
    });

    const rehashed = (try context.hashCache.getHash(allocator, "photos/one.jpg")).?;
    defer allocator.free(rehashed.hash);
    if (rehashed.assetId) |assetId| allocator.free(assetId);
    try std.testing.expect(rehashed.assetId == null);
}

test "refuses an asset id too long to fit the space the format reserves" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });

    try std.testing.expectError(error.Thrown, context.hashCache.setAssetId(std.testing.allocator, "photos/one.jpg", "x" ** 37));
    try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), "does not fit") != null);
}

test "files an item under its source id, and finds it there" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);

    // A MediaStore id, which is what a source id looks like on Android. There is no path here at
    // all: the photo has not been copied out of the library and never will be.
    const libraryPhotoHash = try createHash(allocator, "library photo");
    defer allocator.free(libraryPhotoHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "1000000042", .{
        .hash = libraryPhotoHash,
        .length = 4096,
        .lastModified = 1700000000000,
    });

    const found = (try context.hashCache.getHash(allocator, "1000000042")).?;
    defer allocator.free(found.hash);
    if (found.assetId) |assetId| allocator.free(assetId);
    const expectedHash = try createHash(allocator, "library photo");
    defer allocator.free(expectedHash);
    try std.testing.expectEqualSlices(u8, expectedHash, found.hash);
}

test "remembers which entries are keyed by a source id and which by a path" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);
    const libraryPhotoHash = try createHash(allocator, "library photo");
    defer allocator.free(libraryPhotoHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "1000000042", .{
        .hash = libraryPhotoHash,
        .length = 4096,
        .lastModified = 1700000000000,
    });
    const oneHash = try createHash(allocator, "one");
    defer allocator.free(oneHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/one.jpg", .{
        .hash = oneHash,
        .length = 10,
        .lastModified = 1000,
    });
    try context.hashCache.save(std.testing.allocator, io, log);

    const onDisk = (try readCacheFile(allocator, context.cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    for (onDisk) |entry| {
        if (std.mem.eql(u8, entry.key, "1000000042")) {
            try std.testing.expectEqual(true, entry.keyedBySourceId);
        }
        else if (std.mem.eql(u8, entry.key, "photos/one.jpg")) {
            try std.testing.expectEqual(false, entry.keyedBySourceId);
        }
        else {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), onDisk.len);
}

test "drops source-keyed entries the library no longer holds" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    const bHash = try createHash(allocator, "b");
    defer allocator.free(bHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "still-here", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });
    try context.hashCache.addSourceHash(std.testing.allocator, "deleted-from-device", .{
        .hash = bHash,
        .length = 2,
        .lastModified = 2000,
    });

    const removed = try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"still-here"});

    try std.testing.expectEqual(@as(usize, 1), removed);
    try std.testing.expect(try context.hashCache.getHash(allocator, "deleted-from-device") == null);
    const stillHere = (try context.hashCache.getHash(allocator, "still-here")).?;
    allocator.free(stillHere.hash);
    if (stillHere.assetId) |assetId| allocator.free(assetId);
}

test "never drops a path-keyed entry, however absent it is from the library" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    // This is the case that would throw away the desktop's whole cache the first time automatic
    // import walked a folder: a manual import's entries are not photo library items and cannot be
    // judged by whether the library still lists them.
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    try context.hashCache.addHash(std.testing.allocator, "photos/manual-import.jpg", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });

    const removed = try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"nothing-matching"});

    try std.testing.expectEqual(@as(usize, 0), removed);
    const kept = (try context.hashCache.getHash(allocator, "photos/manual-import.jpg")).?;
    allocator.free(kept.hash);
    if (kept.assetId) |assetId| allocator.free(assetId);
}

test "keeps an entry the walk saw at an absolute path" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    // A watched folder's source ids are absolute paths, and an entry is stored with its leading
    // slash taken off. Compared raw, the stored "photos/one.jpg" never matched the live
    // "/photos/one.jpg", so on Linux and macOS every entry automatic import wrote was swept at
    // the end of the very run that wrote it and the whole folder was hashed again on the next.
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "/photos/one.jpg", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });

    const removed = try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"/photos/one.jpg"});

    try std.testing.expectEqual(@as(usize, 0), removed);
    const kept = (try context.hashCache.getHash(allocator, "/photos/one.jpg")).?;
    allocator.free(kept.hash);
    if (kept.assetId) |assetId| allocator.free(assetId);
}

test "keeps an entry the walk saw at a Windows path" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    // The same failure on the other separator: stored as "C:/photos/one.jpg", walked as
    // "C:\photos\one.jpg".
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "C:\\photos\\one.jpg", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });

    const removed = try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"C:\\photos\\one.jpg"});

    try std.testing.expectEqual(@as(usize, 0), removed);
    const kept = (try context.hashCache.getHash(allocator, "C:\\photos\\one.jpg")).?;
    allocator.free(kept.hash);
    if (kept.assetId) |assetId| allocator.free(assetId);
}

test "still drops an absolute path the walk did not see" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    _ = try context.hashCache.load(std.testing.allocator, std.testing.io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "/photos/gone.jpg", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });

    try std.testing.expectEqual(@as(usize, 1), try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"/photos/one.jpg"}));
    try std.testing.expect(try context.hashCache.getHash(allocator, "/photos/gone.jpg") == null);
}

test "a sweep survives a save, so the dropped entries are gone for the next run too" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-asset-id-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);
    const aHash = try createHash(allocator, "a");
    defer allocator.free(aHash);
    const bHash = try createHash(allocator, "b");
    defer allocator.free(bHash);
    try context.hashCache.addSourceHash(std.testing.allocator, "still-here", .{
        .hash = aHash,
        .length = 1,
        .lastModified = 1000,
    });
    try context.hashCache.addSourceHash(std.testing.allocator, "deleted-from-device", .{
        .hash = bHash,
        .length = 2,
        .lastModified = 2000,
    });
    try context.hashCache.save(std.testing.allocator, io, log);

    _ = try context.hashCache.removeSourceEntriesNotIn(std.testing.allocator, &.{"still-here"});
    try context.hashCache.save(std.testing.allocator, io, log);

    const onDisk = (try readCacheFile(allocator, context.cacheDir)).?;
    defer freeDecodedEntries(allocator, onDisk);
    const keys = try entryKeys(allocator, onDisk);
    defer allocator.free(keys);
    try expectStrings(&.{"still-here"}, keys);
}

test "is discarded rather than read, whatever its version number says" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-version-test");
    defer context.deinit();
    // The load logs that the cache is unusable; a passing test must write nothing to stderr, so the log is muted.
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The cache is throwaway: everything in it can be recomputed, so a file written by any other
    // version of the format is thrown away and rebuilt rather than migrated. This is written as a
    // higher version deliberately: the rule is "not equal", not "older than".
    const fileBytes = try HashCache.encodeEntries(allocator, &.{try makeEntry(allocator, "a/one.txt")});
    defer allocator.free(fileBytes);
    std.mem.writeInt(u32, fileBytes[0..4], 999, .little);
    // The checksum covers the version, so it has to be recomputed or the file is rejected for
    // being corrupt instead, which would prove nothing about the version check.
    const rechecked = try rechecksum(allocator, fileBytes);
    defer allocator.free(rechecked);
    const cachePath = try std.fs.path.join(allocator, &.{ context.cacheDir, "hash-cache-x.dat" });
    defer allocator.free(cachePath);
    try test_files.writeFile(io, cachePath, rechecked);

    const loaded = try context.hashCache.load(std.testing.allocator, io, log);

    try std.testing.expectEqual(false, loaded);
    try std.testing.expectEqual(@as(u32, 0), context.hashCache.getEntryCount());
}

test "HashCache.save returns quietly when the update lock is held by somebody else" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-save-test");
    defer context.deinit();
    const allocator = std.testing.allocator;
    var virtual_time: virtual_time_io.VirtualTimeIo = undefined;
    virtual_time.init(std.testing.allocator);
    defer virtual_time.deinit();
    const io = virtual_time.io();
    _ = try context.hashCache.load(std.testing.allocator, io, log);
    try context.hashCache.addHash(std.testing.allocator, "a/one.txt", .{
        .hash = &([_]u8{7} ** 32),
        .length = 11,
        .lastModified = localDate(2024, 0, 1),
    });

    // Hold the lock the way another writer would, and leave it held. It stays well inside the
    // staleness threshold for the duration of this test, so it is never broken.
    const cachePath = try std.fs.path.join(allocator, &.{ context.cacheDir, "hash-cache-x.dat" });
    defer allocator.free(cachePath);
    const lockPath = try std.mem.concat(allocator, u8, &.{ cachePath, ".lock" });
    defer allocator.free(lockPath);
    try test_files.writeFile(io, lockPath, "");

    try context.hashCache.save(std.testing.allocator, io, log);

    // Nothing was published, because the save never got in.
    try std.testing.expect(!test_files.fileExists(io, cachePath));

    // The changeset was kept, so the entry lands as soon as the lock is free.
    try std.Io.Dir.cwd().deleteFile(io, lockPath);
    try context.hashCache.save(std.testing.allocator, io, log);
    try std.testing.expect(test_files.fileExists(io, cachePath));
}


test "HashCache.save rethrows when the update fails for a reason that is not contention" {
    const log = utils.mute_log.MuteLog.init();
    var context: CacheTest = undefined;
    try context.init("hash-cache-save-test");
    defer context.deinit();
    const io = std.testing.io;
    _ = try context.hashCache.load(std.testing.allocator, io, log);
    try context.hashCache.addHash(std.testing.allocator, "a/one.txt", .{
        .hash = &([_]u8{7} ** 32),
        .length = 11,
        .lastModified = localDate(2024, 0, 1),
    });

    // The cache directory is replaced by a file, so the update lock beside the cache file cannot be
    // created at all. That is a fault, not another writer in the way, and it has to reach the caller.
    try std.Io.Dir.cwd().deleteDir(io, context.cacheDir);
    try test_files.writeFile(io, context.cacheDir, "not a directory");
    defer {
        std.Io.Dir.cwd().deleteFile(io, context.cacheDir) catch |err| {
            std.debug.panic("The file standing in for the cache directory could not be removed: {s}", .{@errorName(err)});
        };
        std.Io.Dir.cwd().createDirPath(io, context.cacheDir) catch |err| {
            std.debug.panic("The cache directory could not be put back: {s}", .{@errorName(err)});
        };
    }

    try std.testing.expect(std.meta.isError(context.hashCache.save(std.testing.allocator, io, log)));
}
