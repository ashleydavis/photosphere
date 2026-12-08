//
// Tests for memory-storage.zig. Every test uses the testing allocator, so anything the storage hands the caller and the
// test does not free fails the test. That includes the content type info allocates when a test asks for one, which is
// how tests of code that reads a cloud store's info can check that the caller frees it.
//

const std = @import("std");
const utils = @import("utils-zig");
const ILog = utils.log.ILog;
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;

test "info of a file without a content type leaves the content type null" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    try memory.putFile("asset/one", "abc");

    const fileInfo = (try memory.asStorage().info(allocator, io, "asset/one")).?;
    try std.testing.expect(fileInfo.contentType == null);
    try std.testing.expectEqual(@as(u64, 3), fileInfo.length);
}

test "info allocates the content type a test asks for, for the caller to free" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    try memory.putFile("asset/one", "abc");
    memory.infoContentType = "image/jpeg";

    const fileInfo = (try memory.asStorage().info(allocator, io, "asset/one")).?;
    defer allocator.free(fileInfo.contentType.?);
    try std.testing.expectEqualStrings("image/jpeg", fileInfo.contentType.?);
}

test "info of a file the storage does not hold returns null" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    memory.infoContentType = "text/plain";

    try std.testing.expect((try memory.asStorage().info(allocator, io, "missing")) == null);
}

test "files are written, read, listed and deleted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const log: ILog = utils.mute_log.MuteLog.init();
    var memory = MemoryStorage.init(allocator);
    defer memory.deinit(allocator);
    const storage = memory.asStorage();

    try storage.write(allocator, io, "dir/file.txt", "text/plain", "hello");
    try std.testing.expect(try storage.fileExists(allocator, io, "dir/file.txt"));
    try std.testing.expect(try storage.dirExists(allocator, io, "dir"));

    const contents = (try storage.read(allocator, io, log, "dir/file.txt")).?;
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("hello", contents);

    var listing = try storage.listFiles(allocator, io, "dir", 10, null);
    defer listing.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), listing.names.len);

    try storage.deleteFile(allocator, io, "dir/file.txt");
    try std.testing.expect(!try storage.fileExists(allocator, io, "dir/file.txt"));
}
