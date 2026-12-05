const std = @import("std");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const media_tools = @import("media-tools-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const hash = node_api.hash;
const Sha256 = std.crypto.hash.sha2.Sha256;
const MediaTools = media_tools.MediaTools;

test "computeHash returns the sha256 of the stream" {
    var reader = std.Io.Reader.fixed("hello world");
    const digest = try hash.computeHash(&reader);
    var expected: [32]u8 = undefined;
    Sha256.hash("hello world", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &digest);
}

test "computeHash of an empty stream is the sha256 of nothing" {
    var reader = std.Io.Reader.fixed("");
    const digest = try hash.computeHash(&reader);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &std.fmt.bytesToHex(digest, .lower));
}

test "computeHash hashes streams larger than its buffer" {
    const data = try std.testing.allocator.alloc(u8, 300 * 1024 + 17);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31 +% 7);
    }
    var reader = std.Io.Reader.fixed(data);
    const digest = try hash.computeHash(&reader);
    var expected: [32]u8 = undefined;
    Sha256.hash(data, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &digest);
}

test "computeAssetHash returns the hash with the length and date of the file stat" {
    var reader = std.Io.Reader.fixed("abc");
    const hashed = try hash.computeAssetHash(std.testing.allocator, &reader, .{ .length = 3, .lastModified = 1234 });
    defer std.testing.allocator.free(hashed.hash);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &std.fmt.bytesToHex(hashed.hash[0..32].*, .lower));
    try std.testing.expectEqual(@as(u64, 3), hashed.length);
    try std.testing.expectEqual(@as(i64, 1234), hashed.lastModified);
}

//
// A directory that lives for the length of the test, holding the files that get hashed.
//
fn writeTestFile(allocator: std.mem.Allocator, io: std.Io, workingDir: []const u8, name: []const u8, contents: []const u8) ![]const u8 {
    const filePath = try std.fs.path.join(allocator, &.{ workingDir, name });
    try test_files.writeFile(io, filePath, contents);
    return filePath;
}

//
// The state of the native hasher stand-ins of the tests below.
//
const NativeHasherStandIn = struct {
    // What the hasher answers.
    answer: []const u8,

    // The path it was asked for.
    askedFor: ?[]const u8 = null,

    //
    // Records the path and answers.
    //
    fn hashFile(context: ?*anyopaque, allocator: std.mem.Allocator, filePath: []const u8) anyerror![]const u8 {
        const self: *NativeHasherStandIn = @ptrCast(@alignCast(context.?));
        self.askedFor = try allocator.dupe(u8, filePath);
        return allocator.dupe(u8, self.answer);
    }
};

test "there is no native file hasher when crypto is Node's own" {
    // Which is every platform except the mobile worker. There the bundler resolves `crypto` to
    // the mobile shim, which does export one; nothing else does, so the import path is what
    // answers the question and no platform check is written anywhere.
    try std.testing.expect(hash.getNativeFileHasher() == null);
}

test "streams the file through a JS hash when no native hasher is handed in" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "photosphere-hash-test");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);
    const contents = "the quick brown fox";
    const filePath = try writeTestFile(allocator, io, workingDir, "streamed.bin", contents);
    defer allocator.free(filePath);

    var expected: [32]u8 = undefined;
    Sha256.hash(contents, &expected, .{});
    const digest = try hash.computeFileHash(allocator, io, filePath, null);
    defer allocator.free(digest);
    try std.testing.expectEqualSlices(u8, &expected, digest);
}

test "uses the native hasher when one is handed in, and hands it the file's path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "photosphere-hash-test");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);
    const filePath = try writeTestFile(allocator, io, workingDir, "native.bin", "the quick brown fox");
    defer allocator.free(filePath);

    // Deliberately answers something the streaming path could never produce, so the test can
    // tell which path ran rather than assuming it from the digest coming out right.
    const sentinel = [_]u8{0xab} ** 32;
    var standIn: NativeHasherStandIn = .{
        .answer = &sentinel,
    };

    const digest = try hash.computeFileHash(allocator, io, filePath, .{
        .context = &standIn,
        .function = NativeHasherStandIn.hashFile,
    });
    defer allocator.free(digest);

    defer allocator.free(standIn.askedFor.?);
    try std.testing.expectEqualSlices(u8, &sentinel, digest);
    try std.testing.expectEqualStrings(filePath, standIn.askedFor.?);
}

test "the native path and the streaming path agree on the same bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "photosphere-hash-test");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);
    // The one property that is not negotiable. These digests are the identity of every asset and
    // the key of the hash cache, so a native hash differing from the streamed one by a byte
    // would make every database already written look wrong, and silently: photos would
    // re-import and the cache would never hit.
    const contents = try allocator.alloc(u8, 3 * 1024 * 1024);
    defer allocator.free(contents);
    for (contents, 0..) |*byte, index| {
        byte.* = @intCast(index % 251);
    }
    const filePath = try writeTestFile(allocator, io, workingDir, "agreement.bin", contents);
    defer allocator.free(filePath);

    const streamed = try hash.computeFileHash(allocator, io, filePath, null);
    defer allocator.free(streamed);

    // Stands in for the platform hash: the same algorithm over the same bytes.
    var platformDigest: [32]u8 = undefined;
    Sha256.hash(contents, &platformDigest, .{});
    var standIn: NativeHasherStandIn = .{
        .answer = &platformDigest,
    };
    const nativelyHashed = try hash.computeFileHash(allocator, io, filePath, .{
        .context = &standIn,
        .function = NativeHasherStandIn.hashFile,
    });
    defer allocator.free(nativelyHashed);
    defer allocator.free(standIn.askedFor.?);

    try std.testing.expectEqualSlices(u8, streamed, nativelyHashed);
}

test "hashes an empty file the same way down both paths" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "photosphere-hash-test");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);
    const filePath = try writeTestFile(allocator, io, workingDir, "empty.bin", "");
    defer allocator.free(filePath);

    const streamed = try hash.computeFileHash(allocator, io, filePath, null);
    defer allocator.free(streamed);
    var emptyDigest: [32]u8 = undefined;
    Sha256.hash("", &emptyDigest, .{});
    try std.testing.expectEqualSlices(u8, &emptyDigest, streamed);

    var standIn: NativeHasherStandIn = .{
        .answer = &emptyDigest,
    };
    const nativelyHashed = try hash.computeFileHash(allocator, io, filePath, .{
        .context = &standIn,
        .function = NativeHasherStandIn.hashFile,
    });
    defer allocator.free(nativelyHashed);
    defer allocator.free(standIn.askedFor.?);
    try std.testing.expectEqualSlices(u8, streamed, nativelyHashed);
}

test "computeFileHash reports a missing file the way Node does" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.Thrown, hash.computeFileHash(allocator, io, "no-such-dir/no-such-file.bin", null));
    try std.testing.expectEqualStrings("ENOENT: no such file or directory, open 'no-such-dir/no-such-file.bin'", utils.errors.lastErrorMessage());
}

test "getHashFromCache answers from an entry whose length and date match the file, with the file's own stat" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-from-cache");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    var cache = try node_api.hash_cache.HashCache.init(allocator, cacheDir, false);
    defer cache.deinit(allocator);
    _ = try cache.load(allocator, io, log);
    const digest = [_]u8{0x11} ** 32;
    try cache.addHash(allocator, "/photos/a.jpg", .{
        .hash = &digest,
        .length = 10,
        .lastModified = 5000,
    });

    const hit = (try hash.getHashFromCache(allocator, "/photos/a.jpg", .{ .length = 10, .lastModified = 5000 }, &cache, null)).?;
    defer allocator.free(hit.hash);
    try std.testing.expectEqualSlices(u8, &digest, hit.hash);
    try std.testing.expectEqual(@as(u64, 10), hit.length);
    try std.testing.expectEqual(@as(i64, 5000), hit.lastModified);

    // A file that has changed size or date since it was hashed is not answered from the cache.
    try std.testing.expect(try hash.getHashFromCache(allocator, "/photos/a.jpg", .{ .length = 11, .lastModified = 5000 }, &cache, null) == null);
    try std.testing.expect(try hash.getHashFromCache(allocator, "/photos/a.jpg", .{ .length = 10, .lastModified = 5001 }, &cache, null) == null);
    try std.testing.expect(try hash.getHashFromCache(allocator, "/photos/other.jpg", .{ .length = 10, .lastModified = 5000 }, &cache, null) == null);
}

test "getHashFromCache looks an item up under its identity and compares against the identity" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const cacheDir = try temp_dirs.makeTempDir(allocator, io, "hash-from-cache-identity");
    defer allocator.free(cacheDir);
    defer temp_dirs.removeTempDir(io, cacheDir);
    var cache = try node_api.hash_cache.HashCache.init(allocator, cacheDir, false);
    defer cache.deinit(allocator);
    _ = try cache.load(allocator, io, log);
    const digest = [_]u8{0x22} ** 32;
    try cache.addSourceHash(allocator, "library-item-1", .{
        .hash = &digest,
        .length = 99,
        .lastModified = 7000,
    });

    // The temporary copy has its own path and a modified time minted by the copy: neither matters.
    const hit = (try hash.getHashFromCache(allocator, "/tmp/copy.jpg", .{ .length = 99, .lastModified = 123456 }, &cache, .{
        .key = "library-item-1",
        .length = 99,
        .lastModified = 7000,
    })).?;
    defer allocator.free(hit.hash);
    try std.testing.expectEqualSlices(u8, &digest, hit.hash);
    try std.testing.expectEqual(@as(i64, 123456), hit.lastModified);

    try std.testing.expect(try hash.getHashFromCache(allocator, "/tmp/copy.jpg", .{ .length = 99, .lastModified = 7000 }, &cache, .{
        .key = "library-item-1",
        .length = 98,
        .lastModified = 7000,
    }) == null);
}

test "validateAndHash hashes a valid image" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const contents = try test_files.readFile(allocator, io, "../test/test.png");
    defer allocator.free(contents);

    const hashed = (try hash.validateAndHash(allocator, io, log, runner, "../test/test.png", .{ .length = contents.len, .lastModified = 42 }, "image/png", "test.png")).?;
    defer allocator.free(hashed.hash);

    var expected: [32]u8 = undefined;
    Sha256.hash(contents, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, hashed.hash);
    try std.testing.expectEqual(@as(u64, contents.len), hashed.length);
    try std.testing.expectEqual(@as(i64, 42), hashed.lastModified);
}

test "validateAndHash returns undefined for a file that fails its validation" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "validate-and-hash");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);
    // The validation logs the failure; a passing test must write nothing to stderr, so the log is muted.
    const filePath = try writeTestFile(allocator, io, workingDir, "broken.png", "this is not a png");
    defer allocator.free(filePath);

    try std.testing.expect(try hash.validateAndHash(allocator, io, log, runner, filePath, .{ .length = 17, .lastModified = 42 }, "image/png", "broken.png") == null);
}

test "computeFileHash passes on a failure to open the file that is not a missing file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const workingDir = try temp_dirs.makeTempDir(allocator, io, "compute-file-hash-is-dir");
    defer allocator.free(workingDir);
    defer temp_dirs.removeTempDir(io, workingDir);

    // A directory exists but cannot be hashed as a file, and the error says why rather than claiming the file is
    // missing. Node reports EISDIR for it on every platform. A path running through a regular file is not used here
    // because Windows reports that as a missing path, which Node turns into ENOENT there.
    try std.testing.expectError(error.IsDir, hash.computeFileHash(allocator, io, workingDir, null));
}
