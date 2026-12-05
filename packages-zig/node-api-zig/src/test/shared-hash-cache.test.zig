const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const hash_cache = node_api.hash_cache;
const HashCache = hash_cache.HashCache;
const loadSharedHashCache = hash_cache.loadSharedHashCache;
const forgetSharedHashCaches = hash_cache.forgetSharedHashCaches;

//
// Covers the read-only hash cache that every file hashed in one engine shares, and the one thing it
// has to get right: it must not go on answering from a copy of a cache that has since been written.
//

//
// Writes one entry into the cache on disk, as a separate writer would.
//
fn writeAnEntry(allocator: std.mem.Allocator, log: ILog, cacheDir: []const u8, key: []const u8, length: u64) !void {
    const io = std.testing.io;
    var writable = try HashCache.init(allocator, cacheDir, false);
    defer writable.deinit(allocator);
    _ = try writable.load(allocator, io, log);
    var randomHash: [32]u8 = undefined;
    io.random(&randomHash);
    try writable.addHash(allocator, key, .{
        .hash = &randomHash,
        .length = length,
        .lastModified = 1700000000000,
    });
    try writable.save(allocator, io, log);
}

//
// The state each test starts from.
//
const SharedCacheTest = struct {
    // Holds the test's allocations.

    // The cache directory of the test.
    cacheDir: []const u8,

    //
    // Creates the directory and forgets the caches earlier tests loaded.
    //
    fn init(self: *SharedCacheTest) !void {
        self.cacheDir = try temp_dirs.makeTempDir(std.testing.allocator, std.testing.io, "shared-hash-cache-test");
        forgetSharedHashCaches(std.testing.allocator);
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *SharedCacheTest) void {
        forgetSharedHashCaches(std.testing.allocator);
        temp_dirs.removeTempDir(std.testing.io, self.cacheDir);
        std.testing.allocator.free(self.cacheDir);
    }
};

test "two readers of an unchanged cache get the same one" {
    const log = MuteLog.init();
    var context: SharedCacheTest = undefined;
    try context.init();
    defer context.deinit();
    const io = std.testing.io;
    try writeAnEntry(std.testing.allocator, log, context.cacheDir, "photo-1.jpg", 100);

    const first = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);
    const second = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);

    try std.testing.expect(second == first);
}

test "a cache that has been written since is read again" {
    const log = MuteLog.init();
    var context: SharedCacheTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try writeAnEntry(std.testing.allocator, log, context.cacheDir, "photo-1.jpg", 100);
    const first = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);
    const firstEntryCount = first.getEntryCount();

    try writeAnEntry(std.testing.allocator, log, context.cacheDir, "photo-2.jpg", 200);
    const second = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);

    // (The replaced cache is freed, and a new one can be allocated at the same address, so the cache is told
    // apart by what it holds rather than by its identity.)
    try std.testing.expectEqual(@as(u32, 1), firstEntryCount);
    try std.testing.expectEqual(@as(u32, 2), second.getEntryCount());
    const foundEntry = try second.getHash(allocator, "photo-2.jpg");
    try std.testing.expect(foundEntry != null);
    if (foundEntry) |value| {
        var entry = value;
        entry.deinit(allocator);
    }
}

test "a cache that is not there yet is read once it appears" {
    const log = MuteLog.init();
    var context: SharedCacheTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const before = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);
    try std.testing.expect(try before.getHash(allocator, "photo-1.jpg") == null);

    try writeAnEntry(std.testing.allocator, log, context.cacheDir, "photo-1.jpg", 100);

    const after = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);
    const foundEntry = try after.getHash(allocator, "photo-1.jpg");
    try std.testing.expect(foundEntry != null);
    if (foundEntry) |value| {
        var entry = value;
        entry.deinit(allocator);
    }
}

test "caches in different directories are kept apart" {
    const log = MuteLog.init();
    var context: SharedCacheTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const otherDir = try temp_dirs.makeTempDir(allocator, io, "shared-hash-cache-other-test");
    defer allocator.free(otherDir);
    defer temp_dirs.removeTempDir(io, otherDir);
    try writeAnEntry(std.testing.allocator, log, context.cacheDir, "photo-1.jpg", 100);

    const here = try loadSharedHashCache(std.testing.allocator, io, log, context.cacheDir);
    const there = try loadSharedHashCache(std.testing.allocator, io, log, otherDir);

    try std.testing.expect(there != here);
    try std.testing.expect(try there.getHash(allocator, "photo-1.jpg") == null);
}
