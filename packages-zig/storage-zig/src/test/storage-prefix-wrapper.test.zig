const std = @import("std");
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const RecordingStorage = @import("recording-storage.zig").RecordingStorage;

const StoragePrefixWrapper = storage_zig.storage_prefix_wrapper.StoragePrefixWrapper;

test "throws when the prefix is empty" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    try std.testing.expectError(error.Thrown, StoragePrefixWrapper.init(allocator, recording.storage(), ""));
    try std.testing.expectEqualStrings("Prefix must not be empty.", utils.errors.lastErrorMessage());
}

test "location joins the wrapped location and the prefix" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var wrapper = try StoragePrefixWrapper.init(allocator, recording.storage(), "/db/path/");
    defer allocator.free(wrapper.location);
    try std.testing.expectEqualStrings("rec:/db/path", wrapper.location);
    try std.testing.expectEqualStrings("rec:/db/path", wrapper.storage().location);
}

test "every method joins the prefix and the path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var wrapper = try StoragePrefixWrapper.init(allocator, recording.storage(), "/db");
    defer allocator.free(wrapper.location);
    const storage = wrapper.storage();
    _ = try storage.isEmpty(allocator, io, "/");
    _ = try storage.isEmpty(allocator, io, "./");
    _ = try storage.listFiles(allocator, io, ".db/bson", 1000, null);
    _ = try storage.listDirs(allocator, io, "", 1000, null);
    _ = try storage.fileExists(allocator, io, "asset/1");
    _ = try storage.dirExists(allocator, io, "asset");
    try std.testing.expectEqual(@as(u64, 42), (try storage.info(allocator, io, "asset/1")).?.length);
    const contents = (try storage.read(allocator, io, log, "asset/1")).?;
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("data", contents);
    try storage.write(allocator, io, "asset/1", null, "x");
    try std.testing.expectError(error.NotImplemented, storage.readStream(allocator, io, log, "asset/2"));
    var input = std.Io.Reader.fixed("x");
    try storage.writeStream(allocator, io, "asset/2", null, &input, null);
    try storage.deleteFile(allocator, io, "asset//3");
    try storage.deleteDir(allocator, io, "asset/");
    try storage.copyTo(allocator, io, "a", "b");
    try std.testing.expect((try storage.checkWriteLock(allocator, io, ".db/write.lock")) == null);
    try std.testing.expect(try storage.acquireWriteLock(allocator, io, log, ".db/write.lock", "owner-1"));
    try storage.releaseWriteLock(allocator, io, log, ".db/write.lock");
    try storage.refreshWriteLock(allocator, io, log, ".db/write.lock", "owner-1");

    const expected = [_][]const u8{
        "isEmpty /db",
        "isEmpty /db/.",
        "listFiles /db/.db/bson",
        "listDirs /db",
        "fileExists /db/asset/1",
        "dirExists /db/asset",
        "info /db/asset/1",
        "read /db/asset/1",
        "write /db/asset/1",
        "readStream /db/asset/2",
        "writeStream /db/asset/2",
        "deleteFile /db/asset/3",
        "deleteDir /db/asset",
        "copyTo /db/a /db/b",
        "checkWriteLock /db/.db/write.lock",
        "acquireWriteLock /db/.db/write.lock owner-1",
        "releaseWriteLock /db/.db/write.lock",
        "refreshWriteLock /db/.db/write.lock owner-1",
    };
    try std.testing.expectEqual(expected.len, recording.calls.items.len);
    for (expected, recording.calls.items) |expectedCall, actualCall| {
        try std.testing.expectEqualStrings(expectedCall, actualCall);
    }
}

test "a prefix that ends with a colon is concatenated with the path" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var wrapper = try StoragePrefixWrapper.init(allocator, recording.storage(), "fs:");
    defer allocator.free(wrapper.location);
    _ = try wrapper.fileExists(allocator, std.testing.io, "/some//path");
    try std.testing.expectEqualStrings("fileExists fs:/some//path", recording.calls.items[0]);
}

//
// That readableLength asks the storage underneath is
// pinned here, with an encrypted storage underneath because it is the one store that answers differently
// from the length in the info.
//
test "readableLength asks the storage underneath" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    const fileInfo: storage_zig.storage.IFileInfo = .{
        .contentType = null,
        .length = 1234,
        .lastModified = 0,
    };

    var plainWrapper = try StoragePrefixWrapper.init(allocator, recording.storage(), "/db");
    defer allocator.free(plainWrapper.location);
    try std.testing.expectEqual(@as(?u64, 1234), plainWrapper.storage().readableLength(fileInfo));

    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const privateKeyPem = try cwd.readFileAlloc(io, "encryption-zig/src/test/fixtures/ts-private.pem", allocator, .unlimited);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try cwd.readFileAlloc(io, "encryption-zig/src/test/fixtures/ts-public.pem", allocator, .unlimited);
    defer allocator.free(publicKeyPem);
    var loaded = try encryption.key_utils.loadEncryptionKeysFromPem(allocator, &.{.{
        .privateKeyPem = privateKeyPem,
        .publicKeyPem = publicKeyPem,
    }});
    defer loaded.deinit(allocator);
    var encryptedStorage = storage_zig.encrypted_storage.EncryptedStorage.init(recording.storage().location, recording.storage(), loaded.options.decryptionKeyMap.?, loaded.options.encryptionPublicKey.?);
    var encryptedWrapper = try StoragePrefixWrapper.init(allocator, encryptedStorage.storage(), "/db");
    defer allocator.free(encryptedWrapper.location);
    try std.testing.expectEqual(@as(?u64, null), encryptedWrapper.storage().readableLength(fileInfo));
}

test "writeStreamHashed and storedHash join the prefix and the path" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var wrapper = try StoragePrefixWrapper.init(allocator, recording.storage(), "/db");
    defer allocator.free(wrapper.location);
    const storage = wrapper.storage();
    var input = std.Io.Reader.fixed("x");
    _ = try storage.writeStreamHashed(allocator, io, "asset/1", null, &input, 1, &([_]u8{7} ** 32));
    _ = try storage.storedHash(allocator, io, "asset/1");
    try std.testing.expectEqual(@as(usize, 2), recording.calls.items.len);
    try std.testing.expectEqualStrings("writeStreamHashed /db/asset/1", recording.calls.items[0]);
    try std.testing.expectEqualStrings("storedHash /db/asset/1", recording.calls.items[1]);
}
