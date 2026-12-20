const test_files = @import("test-files.zig");
const std = @import("std");
const builtin = @import("builtin");
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");

const FileStorage = storage_zig.file_storage.FileStorage;

//
// The fixture every test works on: a file storage and a unique temporary directory.
//
const Fixture = struct {
    // The storage under test.
    fileStorage: FileStorage,

    // The temporary directory.
    tempDir: []const u8,

    // Every allocation a test takes from the storage, freed by deinit.
    ownedAllocations: std.ArrayList([]const u8),

    // Every name list a test takes from the storage, freed by deinit.
    ownedNameLists: std.ArrayList([]const []const u8),

    //
    // Creates the fixture.
    //
    fn init(fixture: *Fixture, name: []const u8) !void {
        const allocator = std.testing.allocator;
        fixture.fileStorage = FileStorage.init("fs:");
        fixture.ownedAllocations = .empty;
        fixture.ownedNameLists = .empty;
        const tempDir = try test_files.makeTempDir(allocator, std.testing.io, name);
        fixture.tempDir = tempDir;
        try fixture.keep(tempDir);
    }

    //
    // Deletes the temporary directory and frees everything the test took from the storage.
    //
    fn deinit(fixture: *Fixture) void {
        const allocator = std.testing.allocator;
        test_files.removeTempDir(std.testing.io, fixture.tempDir);
        for (fixture.ownedAllocations.items) |allocation| {
            allocator.free(allocation);
        }
        fixture.ownedAllocations.deinit(allocator);
        for (fixture.ownedNameLists.items) |names| {
            allocator.free(names);
        }
        fixture.ownedNameLists.deinit(allocator);
    }

    //
    // Records an allocation so deinit frees it.
    //
    fn keep(fixture: *Fixture, allocation: []const u8) !void {
        try fixture.ownedAllocations.append(std.testing.allocator, allocation);
    }

    //
    // Records a list result's names and their outer slice, so deinit frees them.
    //
    fn keepNames(fixture: *Fixture, names: []const []const u8) !void {
        for (names) |name| {
            try fixture.keep(name);
        }
        try fixture.ownedNameLists.append(std.testing.allocator, names);
    }

    //
    // Gets a path inside the temporary directory.
    //
    fn path(fixture: *Fixture, relativePath: []const u8) ![]const u8 {
        const joinedPath = try std.fs.path.join(std.testing.allocator, &.{ fixture.tempDir, relativePath });
        try fixture.keep(joinedPath);
        return joinedPath;
    }
};

test "storage() exposes the location and forwards to the FileStorage methods" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-interface");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const storage = fixture.fileStorage.storage();
    try std.testing.expectEqualStrings("fs:", storage.location);
    try storage.write(allocator, std.testing.io, try fixture.path("a.txt"), null, "hello");
    const contents = (try storage.read(allocator, std.testing.io, log, try fixture.path("a.txt"))).?;
    try fixture.keep(contents);
    try std.testing.expectEqualStrings("hello", contents);
}

test "isEmpty returns true for a missing or empty directory and false otherwise" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-is-empty");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expect(try fixture.fileStorage.isEmpty(allocator, io, try fixture.path("missing")));
    try std.testing.expect(try fixture.fileStorage.isEmpty(allocator, io, fixture.tempDir));
    try test_files.writeFile(io, try fixture.path("sub/file.txt"), "x");
    try std.testing.expect(!try fixture.fileStorage.isEmpty(allocator, io, fixture.tempDir));
    try std.testing.expect(!try fixture.fileStorage.isEmpty(allocator, io, try fixture.path("sub")));
}

test "listFiles lists only files, sorted like localeCompare with numeric ordering, in one page" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-list-files");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Windows and macOS (APFS by default) file names are case-insensitive, so "File1" and "file1" cannot both exist there.
    const caseSensitive = builtin.os.tag != .windows and !builtin.os.tag.isDarwin();
    const fileNames: []const []const u8 = if (caseSensitive)
        &.{ "file10", "file2", "File1", "file1", "b.txt", "a.txt", "_x", "10", "9" }
    else
        &.{ "file10", "file2", "file1", "b.txt", "a.txt", "_x", "10", "9" };
    for (fileNames) |fileName| {
        try test_files.writeFile(io, try fixture.path(fileName), "x");
    }
    try std.Io.Dir.cwd().createDirPath(io, try fixture.path("dir"));

    const result = try fixture.fileStorage.listFiles(allocator, io, fixture.tempDir, 2, null);
    try fixture.keepNames(result.names);
    const expected: []const []const u8 = if (caseSensitive)
        &.{ "_x", "9", "10", "a.txt", "b.txt", "file1", "File1", "file2", "file10" }
    else
        &.{ "_x", "9", "10", "a.txt", "b.txt", "file1", "file2", "file10" };
    try std.testing.expectEqual(expected.len, result.names.len);
    for (expected, result.names) |expectedName, actualName| {
        try std.testing.expectEqualStrings(expectedName, actualName);
    }
    try std.testing.expect(result.next == null);
}

test "listInfo walks every file below the path with its length and modified time" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-list-info");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try test_files.writeFile(io, try fixture.path("a.txt"), "hello");
    try test_files.writeFile(io, try fixture.path("sub/b.txt"), "x");
    try std.Io.Dir.cwd().createDirPath(io, try fixture.path("empty"));

    const page = try fixture.fileStorage.listInfo(allocator, io, fixture.tempDir, 10, null);
    defer page.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), page.files.len);
    try std.testing.expect(page.next == null);

    var sawA = false;
    var sawB = false;
    for (page.files) |file| {
        if (std.mem.eql(u8, file.path, "a.txt")) {
            sawA = true;
            try std.testing.expectEqual(@as(u64, 5), file.length);
            const info = (try fixture.fileStorage.info(allocator, io, try fixture.path("a.txt"))).?;
            defer info.deinit(allocator);
            try std.testing.expectEqual(info.lastModified, file.lastModified);
        }
        if (std.mem.eql(u8, file.path, "sub/b.txt")) {
            sawB = true;
            try std.testing.expectEqual(@as(u64, 1), file.length);
        }
    }
    try std.testing.expect(sawA);
    try std.testing.expect(sawB);
}

test "listInfo returns no files for a missing directory" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-list-info-missing");
    defer fixture.deinit();
    const page = try fixture.fileStorage.listInfo(std.testing.allocator, std.testing.io, try fixture.path("missing"), 10, null);
    defer page.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), page.files.len);
    try std.testing.expect(page.next == null);
}

test "listFiles returns no names for a missing directory" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-list-files-missing");
    defer fixture.deinit();
    const result = try fixture.fileStorage.listFiles(std.testing.allocator, std.testing.io, try fixture.path("missing"), 1000, null);
    try fixture.keepNames(result.names);
    try std.testing.expectEqual(@as(usize, 0), result.names.len);
    try std.testing.expect(result.next == null);
}

test "listDirs lists only directories, sorted" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-list-dirs");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dirNames = [_][]const u8{ "shard11", "shard2", "shard1" };
    for (dirNames) |dirName| {
        try std.Io.Dir.cwd().createDirPath(io, try fixture.path(dirName));
    }
    try test_files.writeFile(io, try fixture.path("file.txt"), "x");

    const result = try fixture.fileStorage.listDirs(allocator, io, fixture.tempDir, 1000, null);
    try fixture.keepNames(result.names);
    const expected = [_][]const u8{ "shard1", "shard2", "shard11" };
    try std.testing.expectEqual(expected.len, result.names.len);
    for (expected, result.names) |expectedName, actualName| {
        try std.testing.expectEqualStrings(expectedName, actualName);
    }
    const missing = try fixture.fileStorage.listDirs(allocator, io, try fixture.path("missing"), 1000, null);
    try fixture.keepNames(missing.names);
    try std.testing.expectEqual(@as(usize, 0), missing.names.len);
}

test "fileExists is true only for files and dirExists only for directories" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-exists");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("dir/file.txt"), "x");
    try std.testing.expect(try fixture.fileStorage.fileExists(allocator, io, try fixture.path("dir/file.txt")));
    try std.testing.expect(!try fixture.fileStorage.fileExists(allocator, io, try fixture.path("dir")));
    try std.testing.expect(!try fixture.fileStorage.fileExists(allocator, io, try fixture.path("missing")));
    try std.testing.expect(try fixture.fileStorage.dirExists(allocator, io, try fixture.path("dir")));
    try std.testing.expect(!try fixture.fileStorage.dirExists(allocator, io, try fixture.path("dir/file.txt")));
    try std.testing.expect(!try fixture.fileStorage.dirExists(allocator, io, try fixture.path("missing")));
}

test "info returns the length and last modified time of a file, and null for directories and missing files" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-info");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const before = std.Io.Clock.real.now(io).toMilliseconds();
    try test_files.writeFile(io, try fixture.path("file.bin"), "12345");
    const after = std.Io.Clock.real.now(io).toMilliseconds();
    const fileInfo = (try fixture.fileStorage.info(allocator, io, try fixture.path("file.bin"))).?;
    try std.testing.expectEqual(@as(u64, 5), fileInfo.length);
    try std.testing.expect(fileInfo.contentType == null);
    try std.testing.expect(fileInfo.lastModified >= before - 1000 and fileInfo.lastModified <= after + 1000);
    try std.testing.expect((try fixture.fileStorage.info(allocator, io, fixture.tempDir)) == null);
    try std.testing.expect((try fixture.fileStorage.info(allocator, io, try fixture.path("missing"))) == null);
}

test "read returns the file contents or null when missing" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-read");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("file.bin"), "contents");
    const contents = (try fixture.fileStorage.read(allocator, io, log, try fixture.path("file.bin"))).?;
    try fixture.keep(contents);
    try std.testing.expectEqualStrings("contents", contents);
    try std.testing.expect((try fixture.fileStorage.read(allocator, io, log, try fixture.path("missing"))) == null);
}

test "write creates the directory, replaces the file and leaves no .tmp file" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-write");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const filePath = try fixture.path("nested/deeper/file.bin");
    try fixture.fileStorage.write(allocator, io, filePath, "application/octet-stream", "first");
    try fixture.fileStorage.write(allocator, io, filePath, null, "second");
    const written = (try fixture.fileStorage.read(allocator, io, log, filePath)).?;
    try fixture.keep(written);
    try std.testing.expectEqualStrings("second", written);
    const listResult = try fixture.fileStorage.listFiles(allocator, io, try fixture.path("nested/deeper"), 1000, null);
    try fixture.keepNames(listResult.names);
    const names = listResult.names;
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("file.bin", names[0]);
}

test "readStream streams the file contents" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-read-stream");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const data = try test_files.makeData(allocator, 300 * 1024);
    defer allocator.free(data);
    try test_files.writeFile(io, try fixture.path("big.bin"), data);
    const stream = try fixture.fileStorage.readStream(allocator, io, log, try fixture.path("big.bin"));
    defer stream.destroy(allocator, io);
    const streamed = try test_files.readAll(allocator, stream.reader());
    defer allocator.free(streamed);
    try std.testing.expectEqualSlices(u8, data, streamed);
}

test "readStream fails with the ENOENT message for a missing file" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-read-stream-missing");
    defer fixture.deinit();
    const missingPath = try fixture.path("missing.bin");
    try std.testing.expectError(error.Thrown, fixture.fileStorage.readStream(std.testing.allocator, std.testing.io, log, missingPath));
    const expected = try std.fmt.allocPrint(std.testing.allocator, "ENOENT: no such file or directory, open '{s}'", .{missingPath});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, utils.errors.lastErrorMessage());
}

test "writeStream writes the stream to the file and leaves no .tmp file" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-write-stream");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const data = try test_files.makeData(allocator, 200 * 1024 + 3);
    defer allocator.free(data);
    var input = std.Io.Reader.fixed(data);
    const filePath = try fixture.path("out/file.bin");
    try fixture.fileStorage.writeStream(allocator, io, filePath, null, &input, null);
    const written = (try fixture.fileStorage.read(allocator, io, log, filePath)).?;
    try fixture.keep(written);
    try std.testing.expectEqualSlices(u8, data, written);
    try std.testing.expect(!try fixture.fileStorage.fileExists(allocator, io, try fixture.path("out/file.bin.tmp")));
}

test "writeStream replaces the file its input stream is reading, because the stream closes the file at its end" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-write-stream-over-source");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const data = try test_files.makeData(allocator, 200 * 1024 + 3);
    defer allocator.free(data);
    const filePath = try fixture.path("file.bin");
    try test_files.writeFile(io, filePath, data);

    // Node's fs.createReadStream closes the file once it has read the end, so a copy onto the file's own path
    // (as encrypt and decrypt do) replaces it with nothing still holding it open. Windows refuses to replace an
    // open file.
    const stream = try fixture.fileStorage.readStream(allocator, io, log, filePath);
    defer stream.destroy(allocator, io);
    try fixture.fileStorage.writeStream(allocator, io, filePath, null, stream.reader(), null);
    const written = (try fixture.fileStorage.read(allocator, io, log, filePath)).?;
    try fixture.keep(written);
    try std.testing.expectEqualSlices(u8, data, written);
    try std.testing.expect(!try fixture.fileStorage.fileExists(allocator, io, try fixture.path("file.bin.tmp")));
}

test "deleteFile deletes a file and ignores a missing file" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-delete-file");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("file.bin"), "x");
    try fixture.fileStorage.deleteFile(allocator, io, try fixture.path("file.bin"));
    try std.testing.expect(!try fixture.fileStorage.fileExists(allocator, io, try fixture.path("file.bin")));
    try fixture.fileStorage.deleteFile(allocator, io, try fixture.path("file.bin"));
}

test "deleteDir deletes a directory tree and ignores a missing directory" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-delete-dir");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("dir/a/b.txt"), "x");
    try fixture.fileStorage.deleteDir(allocator, io, try fixture.path("dir"));
    try std.testing.expect(!try fixture.fileStorage.dirExists(allocator, io, try fixture.path("dir")));
    try fixture.fileStorage.deleteDir(allocator, io, try fixture.path("dir"));
}

test "copyTo copies a file and creates the destination directory" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-copy-to");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("source.bin"), "copied");
    try fixture.fileStorage.copyTo(allocator, io, try fixture.path("source.bin"), try fixture.path("dest/copy.bin"));
    const copied = (try fixture.fileStorage.read(allocator, io, log, try fixture.path("dest/copy.bin"))).?;
    try fixture.keep(copied);
    try std.testing.expectEqualStrings("copied", copied);
}

//
// What readableLength says of a file on disk is pinned here.
//
test "readableLength is the length in the info, because a file hands out what it holds" {
    var fileStorage = FileStorage.init("fs:");
    try std.testing.expectEqual(@as(?u64, 1234), fileStorage.storage().readableLength(.{
        .contentType = null,
        .length = 1234,
        .lastModified = 0,
    }));
}

//
// What writeStreamHashed and storedHash do for a file on disk is pinned here.
//
test "writeStreamHashed writes the stream and says the filesystem did not check the hash" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-write-stream-hashed");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var input = std.Io.Reader.fixed("hashed");
    const hash = [_]u8{7} ** 32;
    try std.testing.expectEqual(false, try fixture.fileStorage.writeStreamHashed(allocator, io, try fixture.path("dir/hashed.bin"), null, &input, 6, &hash));
    const hashed = (try fixture.fileStorage.read(allocator, io, log, try fixture.path("dir/hashed.bin"))).?;
    try fixture.keep(hashed);
    try std.testing.expectEqualStrings("hashed", hashed);
}

test "storedHash is undefined, because a filesystem keeps no hash" {
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-stored-hash");
    defer fixture.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try test_files.writeFile(io, try fixture.path("a.bin"), "x");
    try std.testing.expect((try fixture.fileStorage.storedHash(allocator, io, try fixture.path("a.bin"))) == null);
}

test "readStream passes on an error other than a missing file" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-read-stream-not-dir");
    defer fixture.deinit();

    // A path under a file, which is not a directory.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try fixture.path("a-file"), .data = "not a directory" });
    const underFilePath = try fixture.path("a-file/under.bin");
    if (builtin.os.tag == .windows) {
        // Windows reports a path under a file as ERROR_PATH_NOT_FOUND, which libuv (and so Node) maps to ENOENT and
        // Zig to FileNotFound, so there it fails like a missing file, with Node's ENOENT message.
        try std.testing.expectError(error.Thrown, fixture.fileStorage.readStream(std.testing.allocator, std.testing.io, log, underFilePath));
        const expected = try std.fmt.allocPrint(std.testing.allocator, "ENOENT: no such file or directory, open '{s}'", .{underFilePath});
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, utils.errors.lastErrorMessage());
    }
    else {
        try std.testing.expectError(error.NotDir, fixture.fileStorage.readStream(std.testing.allocator, std.testing.io, log, underFilePath));
    }
}

//
// The handle a file gets when it is opened now. On a POSIX system that is the lowest number not in use,
// so it changes when a handle has been left open since the last time it was asked.
//
fn nextHandle(io: std.Io, filePath: []const u8) !std.Io.File.Handle {
    const file = try std.Io.Dir.cwd().openFile(io, filePath, .{});
    defer file.close(io);
    return file.handle;
}

test "readStream closes the file and frees what it made when it runs out of memory setting the stream up" {
    const log = utils.mute_log.MuteLog.init();
    var fixture: Fixture = undefined;
    try fixture.init("file-storage-read-stream-no-memory");
    defer fixture.deinit();
    const io = std.testing.io;
    const filePath = try fixture.path("a.bin");
    try test_files.writeFile(io, filePath, "data");
    const handleBefore = try nextHandle(io, filePath);

    // The first allocation makes the stream and the second its buffer, so each is refused in turn. The
    // testing allocator reports anything a refusal leaves allocated as a leak, and a file left open
    // shows as the next file opened getting a higher handle than it did before.
    var refuseStream = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 0,
    });
    try std.testing.expectError(error.OutOfMemory, fixture.fileStorage.readStream(refuseStream.allocator(), io, log, filePath));
    var refuseBuffer = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = 1,
    });
    try std.testing.expectError(error.OutOfMemory, fixture.fileStorage.readStream(refuseBuffer.allocator(), io, log, filePath));
    if (builtin.os.tag != .windows) {
        try std.testing.expectEqual(handleBefore, try nextHandle(io, filePath));
    }
}
