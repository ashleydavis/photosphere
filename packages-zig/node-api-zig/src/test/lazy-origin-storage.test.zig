const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const node_api = @import("node-api-zig");
const storage_zig = @import("storage-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");

const LazyOriginStorage = node_api.lazy_origin_storage.LazyOriginStorage;
const IStorage = storage_zig.storage.IStorage;
const IReadStream = storage_zig.storage.IReadStream;
const IFileInfo = storage_zig.storage.IFileInfo;
const IListResult = storage_zig.storage.IListResult;
const IListInfoResult = storage_zig.storage.IListInfoResult;
const IWriteLockInfo = storage_zig.storage.IWriteLockInfo;

const io = std.testing.io;

//
// A readable stream over bytes held in memory.
//
const MemoryReadStream = struct {
    // The reader over the bytes.
    reader: std.Io.Reader,

    //
    // Gets the reader.
    //
    fn readerFunction(ptr: *anyopaque) *std.Io.Reader {
        const self: *MemoryReadStream = @ptrCast(@alignCast(ptr));
        return &self.reader;
    }

    //
    // Nothing to release.
    //
    fn destroyFunction(ptr: *anyopaque, allocator: std.mem.Allocator, streamIo: std.Io) void {
        _ = streamIo;
        const self: *MemoryReadStream = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }

    // The IReadStream functions.
    const vtable: IReadStream.VTable = .{
        .reader = readerFunction,
        .destroy = destroyFunction,
    };
};

//
// A readable stream whose every read fails.
//
const FailingReadStream = struct {
    // The reader, which fails when it is read.
    reader: std.Io.Reader = .{
        .vtable = &.{ .stream = streamFunction },
        .buffer = &.{},
        .seek = 0,
        .end = 0,
    },

    //
    // Fails the read.
    //
    fn streamFunction(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        _ = reader;
        _ = writer;
        _ = limit;
        return error.ReadFailed;
    }

    //
    // Gets the reader.
    //
    fn readerFunction(ptr: *anyopaque) *std.Io.Reader {
        const self: *FailingReadStream = @ptrCast(@alignCast(ptr));
        return &self.reader;
    }

    //
    // Nothing to release.
    //
    fn destroyFunction(ptr: *anyopaque, allocator: std.mem.Allocator, streamIo: std.Io) void {
        _ = streamIo;
        const self: *FailingReadStream = @ptrCast(@alignCast(ptr));
        allocator.destroy(self);
    }

    // The IReadStream functions.
    const vtable: IReadStream.VTable = .{
        .reader = readerFunction,
        .destroy = destroyFunction,
    };
};

//
// A minimal mock IStorage. Only the methods used by LazyOriginStorage tests have
// real implementations; the rest throw so accidental calls are obvious. It is used only on the test thread, and its files are
// allocated with the page allocator, which keeps no state of its own that two threads could share.
//
const MockStorage = struct {
    // The files, by path.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,

    // Set when read is called.
    readCalled: bool = false,

    // Set when readStream is called.
    readStreamCalled: bool = false,

    // Set when write is called.
    writeCalled: bool = false,

    // Set when writeStream is called.
    writeStreamCalled: bool = false,

    // Makes writeStream fail.
    writeStreamFails: bool = false,

    // Makes readStream fail.
    readStreamFails: bool = false,

    // Makes the stream readStream returns fail when it is read (TypeScript: a Readable that emits an error).
    streamReadFails: bool = false,

    //
    // Gets the IStorage interface.
    //
    fn storage(self: *MockStorage) IStorage {
        return .{ .ptr = self, .vtable = storage_zig.storage.implement(MockStorage), .location = "mock://local" };
    }

    //
    // Adds a file.
    //
    fn put(self: *MockStorage, allocator: std.mem.Allocator, filePath: []const u8, data: []const u8) !void {
        try self.files.put(allocator, try allocator.dupe(u8, filePath), try allocator.dupe(u8, data));
    }

    //
    // Gets a file.
    //
    fn get(self: *MockStorage, filePath: []const u8) ?[]const u8 {
        return self.files.get(filePath);
    }

    //
    // Frees the files.
    //
    fn deinit(self: *MockStorage, allocator: std.mem.Allocator) void {
        var iterator = self.files.iterator();
        while (iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.files.deinit(allocator);
    }

    pub fn isEmpty(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, path: []const u8) !bool {
        _ = .{ self, allocator, storageIo, path };
        return error.NotImplemented;
    }

    pub fn listFiles(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = .{ self, allocator, storageIo, path, max, next };
        return error.NotImplemented;
    }

    pub fn listDirs(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = .{ self, allocator, storageIo, path, max, next };
        return error.NotImplemented;
    }

    pub fn listInfo(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        _ = .{ self, allocator, storageIo, path, max, next };
        return error.NotImplemented;
    }

    pub fn fileExists(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8) !bool {
        _ = .{ allocator, storageIo };
        return self.get(filePath) != null;
    }

    pub fn dirExists(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, dirPath: []const u8) !bool {
        _ = .{ self, allocator, storageIo, dirPath };
        return error.NotImplemented;
    }

    pub fn info(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8) !?IFileInfo {
        _ = .{ self, allocator, storageIo, filePath };
        return error.NotImplemented;
    }

    pub fn readableLength(self: *MockStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        return fileInfo.length;
    }

    //
    // Not used by the tests.
    //
    pub fn writeStreamHashed(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        _ = self;
        _ = allocator;
        _ = storageIo;
        _ = filePath;
        _ = contentType;
        _ = inputStream;
        _ = contentLength;
        _ = sha256;
        return error.NotImplemented;
    }

    //
    // Not used by the tests.
    //
    pub fn storedHash(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8) !?[]const u8 {
        _ = self;
        _ = allocator;
        _ = storageIo;
        _ = filePath;
        return error.NotImplemented;
    }

    pub fn read(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        _ = storageIo;
        self.readCalled = true;
        const data = self.get(filePath) orelse return null;
        return try allocator.dupe(u8, data);
    }

    pub fn write(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        _ = .{ allocator, storageIo, contentType };
        self.writeCalled = true;
        try self.put(allocator, filePath, data);
    }

    pub fn readStream(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        _ = log;
        _ = storageIo;
        self.readStreamCalled = true;
        if (self.readStreamFails) {
            return error.ShouldNotBeCalled;
        }
        const data = self.get(filePath) orelse return error.FileNotFound;
        if (self.streamReadFails) {
            const failingStream = try allocator.create(FailingReadStream);
            failingStream.* = .{};
            return .{ .ptr = failingStream, .vtable = &FailingReadStream.vtable };
        }
        const stream = try allocator.create(MemoryReadStream);
        stream.* = .{ .reader = .fixed(data) };
        return .{ .ptr = stream, .vtable = &MemoryReadStream.vtable };
    }

    pub fn writeStream(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        _ = .{ storageIo, contentType, contentLength };
        self.writeStreamCalled = true;
        if (self.writeStreamFails) {
            return error.DiskFull;
        }
        const data = try inputStream.allocRemaining(allocator, .unlimited);
        defer allocator.free(data);
        try self.put(allocator, filePath, data);
    }

    pub fn deleteFile(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8) !void {
        _ = storageIo;
        if (self.files.fetchRemove(filePath)) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
    }

    pub fn deleteDir(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, dirPath: []const u8) !void {
        _ = .{ self, allocator, storageIo, dirPath };
        return error.NotImplemented;
    }

    pub fn copyTo(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        _ = .{ self, allocator, storageIo, srcPath, destPath };
        return error.NotImplemented;
    }

    pub fn checkWriteLock(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, filePath: []const u8) !?IWriteLockInfo {
        _ = .{ self, allocator, storageIo, filePath };
        return error.NotImplemented;
    }

    pub fn acquireWriteLock(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, _: ILog, filePath: []const u8, owner: []const u8) !bool {
        _ = .{ self, allocator, storageIo, filePath, owner };
        return error.NotImplemented;
    }

    pub fn releaseWriteLock(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, _: ILog, filePath: []const u8) !void {
        _ = .{ self, allocator, storageIo, filePath };
        return error.NotImplemented;
    }

    pub fn refreshWriteLock(self: *MockStorage, allocator: std.mem.Allocator, storageIo: std.Io, _: ILog, filePath: []const u8, owner: []const u8) !void {
        _ = .{ self, allocator, storageIo, filePath, owner };
        return error.NotImplemented;
    }
};

//
// Reads all bytes from a stream and destroys it.
//
fn readAll(allocator: std.mem.Allocator, stream: IReadStream) ![]u8 {
    defer stream.destroy(allocator, io);
    return stream.reader().allocRemaining(allocator, .unlimited);
}

test "read() returns local data without calling origin when local has the file" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try local.put(std.testing.allocator, "foo.txt", "local");
    try origin.put(std.testing.allocator, "foo.txt", "origin");

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const result = try lazy.storage().read(std.testing.allocator, io, log, "foo.txt");
    defer std.testing.allocator.free(result.?);

    try std.testing.expectEqualStrings("local", result.?);
    try std.testing.expect(!origin.readCalled);
}

test "read() fetches from origin when local returns undefined, caches locally, and returns data" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try origin.put(std.testing.allocator, "bar.txt", "from-origin");

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const result = try lazy.storage().read(std.testing.allocator, io, log, "bar.txt");
    defer std.testing.allocator.free(result.?);

    try std.testing.expectEqualStrings("from-origin", result.?);

    // File should now be cached locally.
    try std.testing.expectEqualStrings("from-origin", local.get("bar.txt").?);
}

test "read() returns undefined when both local and origin have nothing" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const result = try lazy.storage().read(std.testing.allocator, io, log, "missing.txt");
    defer if (result) |bytes| std.testing.allocator.free(bytes);
    try std.testing.expect(result == null);
}

test "readStream() returns local stream directly when file exists locally" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try local.put(std.testing.allocator, "img.jpg", "localdata");
    try origin.put(std.testing.allocator, "img.jpg", "origindata");
    origin.readStreamFails = true;

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const data = try readAll(std.testing.allocator, try lazy.storage().readStream(std.testing.allocator, io, log, "img.jpg"));
    defer std.testing.allocator.free(data);

    try std.testing.expectEqualStrings("localdata", data);
    try std.testing.expect(!origin.readStreamCalled);
}

test "readStream() fetches from origin and tees when file is missing locally" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try origin.put(std.testing.allocator, "vid.mp4", "videodata");

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const data = try readAll(std.testing.allocator, try lazy.storage().readStream(std.testing.allocator, io, log, "vid.mp4"));
    defer std.testing.allocator.free(data);

    try std.testing.expectEqualStrings("videodata", data);

    // File should now be cached locally (destroying the stream waited for the cache write).
    try std.testing.expectEqualStrings("videodata", local.get("vid.mp4").?);
}

test "readStream() streams data correctly even if local cache write fails" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try origin.put(std.testing.allocator, "doc.pdf", "pdfdata");

    // Make the local writeStream always reject.
    local.writeStreamFails = true;

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const data = try readAll(std.testing.allocator, try lazy.storage().readStream(std.testing.allocator, io, log, "doc.pdf"));
    defer std.testing.allocator.free(data);

    try std.testing.expectEqualStrings("pdfdata", data);
}

test "readStream() tees a file larger than the stream buffers" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    const big = try allocator.alloc(u8, 200_000);
    defer allocator.free(big);
    for (big, 0..) |*byte, index| {
        byte.* = @intCast(index % 251);
    }
    try origin.put(std.testing.allocator, "big.bin", big);

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const data = try readAll(allocator, try lazy.storage().readStream(allocator, io, log, "big.bin"));
    defer allocator.free(data);

    try std.testing.expectEqualSlices(u8, big, data);
    try std.testing.expectEqualSlices(u8, big, local.get("big.bin").?);
}

// Nothing may be left stalled waiting for the cache stream to drain after the cache write fails.
test "readStream() streams a file larger than the stream buffers in full when the local cache write fails" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    const big = try allocator.alloc(u8, 200_000);
    defer allocator.free(big);
    for (big, 0..) |*byte, index| {
        byte.* = @intCast(index % 251);
    }
    try origin.put(std.testing.allocator, "big.bin", big);
    local.writeStreamFails = true;

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const data = try readAll(allocator, try lazy.storage().readStream(allocator, io, log, "big.bin"));
    defer allocator.free(data);

    try std.testing.expectEqualSlices(u8, big, data);
}

// TypeScript: the callerStream emits the origin's error, and the cacheStream is destroyed with it, so nothing partial
// is cached.
test "readStream() fails the caller's read and caches nothing when the origin stream fails" {
    const log = MuteLog.init();
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);
    try origin.put(std.testing.allocator, "broken.bin", "somedata");
    origin.streamReadFails = true;

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    const stream = try lazy.storage().readStream(std.testing.allocator, io, log, "broken.bin");
    try std.testing.expectError(error.ReadFailed, stream.reader().allocRemaining(std.testing.allocator, .unlimited));

    // Destroying the stream waits for the cache write, which ended with the failure.
    stream.destroy(std.testing.allocator, io);
    try std.testing.expect(local.get("broken.bin") == null);
}

test "write() writes to local only and never touches origin" {
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    try lazy.storage().write(std.testing.allocator, io, "out.txt", null, "hello");

    try std.testing.expectEqualStrings("hello", local.get("out.txt").?);
    try std.testing.expect(!origin.writeCalled);
}

test "writeStream() writes to local only and never touches origin" {
    var local: MockStorage = .{};
    defer local.deinit(std.testing.allocator);
    var origin: MockStorage = .{};
    defer origin.deinit(std.testing.allocator);

    var lazy = LazyOriginStorage.init(local.storage(), origin.storage());
    var input = std.Io.Reader.fixed("streamdata");
    try lazy.storage().writeStream(std.testing.allocator, io, "stream.bin", null, &input, null);

    try std.testing.expectEqualStrings("streamdata", local.get("stream.bin").?);
    try std.testing.expect(!origin.writeStreamCalled);
}

test "every other operation goes to the local storage and never to the origin" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const localDir = try temp_dirs.makeTempDir(allocator, io, "lazy-local");
    defer allocator.free(localDir);
    defer temp_dirs.removeTempDir(io, localDir);
    const originDir = try temp_dirs.makeTempDir(allocator, io, "lazy-origin");
    defer allocator.free(originDir);
    defer temp_dirs.removeTempDir(io, originDir);
    var localCreated = try test_files.directoryStorage(allocator, io, localDir);
    defer localCreated.deinit(allocator);
    var originCreated = try test_files.directoryStorage(allocator, io, originDir);
    defer originCreated.deinit(allocator);
    const local = localCreated.storage;
    const origin = originCreated.storage;
    var lazy = LazyOriginStorage.init(local, origin);
    const storage = lazy.storage();

    try std.testing.expect(try storage.isEmpty(allocator, io, "dir"));
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("content", &hash, .{});
    var input = std.Io.Reader.fixed("content");
    _ = try storage.writeStreamHashed(allocator, io, "dir/file.txt", "text/plain", &input, "content".len, &hash);
    try std.testing.expect(!try storage.isEmpty(allocator, io, "dir"));
    try std.testing.expect(try storage.fileExists(allocator, io, "dir/file.txt"));
    try std.testing.expect(try storage.dirExists(allocator, io, "dir"));
    var files = try storage.listFiles(allocator, io, "dir", 10, null);
    defer files.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), files.names.len);
    var directories = try storage.listDirs(allocator, io, "", 10, null);
    defer directories.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), directories.names.len);
    const fileInfo = (try storage.info(allocator, io, "dir/file.txt")).?;
    try std.testing.expectEqual(@as(u64, "content".len), fileInfo.length);
    try std.testing.expectEqual(local.readableLength(fileInfo), storage.readableLength(fileInfo));

    // A file storage keeps no hash, so the local storage has none to give.
    try std.testing.expect((try storage.storedHash(allocator, io, "dir/file.txt")) == null);

    try storage.copyTo(allocator, io, "dir/file.txt", "dir/copy.txt");
    const copied = (try local.read(allocator, io, log, "dir/copy.txt")).?;
    defer allocator.free(copied);
    try std.testing.expectEqualStrings("content", copied);
    try storage.deleteFile(allocator, io, "dir/copy.txt");
    try std.testing.expect(!try local.fileExists(allocator, io, "dir/copy.txt"));

    try std.testing.expect(try storage.acquireWriteLock(allocator, io, log, "write.lock", "owner"));
    var writeLock = (try storage.checkWriteLock(allocator, io, "write.lock")).?;
    defer writeLock.deinit(allocator);
    try std.testing.expectEqualStrings("owner", writeLock.owner);
    try storage.releaseWriteLock(allocator, io, log, "write.lock");
    try std.testing.expect((try local.checkWriteLock(allocator, io, "write.lock")) == null);

    try storage.deleteDir(allocator, io, "dir");
    try std.testing.expect(!try local.dirExists(allocator, io, "dir"));

    // The origin was never written to.
    try std.testing.expect(try origin.isEmpty(allocator, io, ""));
}
