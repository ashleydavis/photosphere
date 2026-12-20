const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const storage_zig = @import("storage-zig");
const utils = @import("utils-zig");
const storage = storage_zig.storage;
const IStorage = storage.IStorage;
const IReadStream = storage.IReadStream;
const IFileInfo = storage.IFileInfo;
const IListInfoResult = storage.IListInfoResult;
const IListResult = storage.IListResult;
const IListedFile = storage.IListedFile;
const IWriteLockInfo = storage.IWriteLockInfo;

//
// The modified time every stored file reports, so info and listInfo agree.
//
const MEMORY_STORAGE_LAST_MODIFIED: i64 = 1704067200000;

//
// In-memory IStorage for tests. Directories are remembered when a file is written below them and
// stay until deleteDir, so dirExists and listDirs behave the way they do on a real file system.
//
pub const MemoryStorage = struct {
    // Allocates stored file contents, paths and streams.
    allocator: std.mem.Allocator,

    // Stored files by path.
    files: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    // Known directories.
    directories: std.StringArrayHashMapUnmanaged(void) = .empty,

    // Held write locks by lock file path.
    locks: std.StringArrayHashMapUnmanaged(IWriteLockInfo) = .empty,

    // What storedHash answers for a path, empty unless a test puts something here. A store that keeps no hash of its
    // own (a filesystem) answers undefined, which is what an empty map does.
    storedHashes: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    //
    // Creates an empty storage.
    //
    pub fn init(allocator: std.mem.Allocator) MemoryStorage {
        return .{ .allocator = allocator };
    }

    //
    // Frees the stored files, directories, locks and hashes and the maps that hold them.
    //
    pub fn deinit(self: *MemoryStorage) void {
        for (self.files.keys(), self.files.values()) |filePath, data| {
            self.allocator.free(filePath);
            self.allocator.free(data);
        }
        self.files.deinit(self.allocator);

        for (self.directories.keys()) |directoryPath| {
            self.allocator.free(directoryPath);
        }
        self.directories.deinit(self.allocator);

        for (self.locks.keys(), self.locks.values()) |lockPath, lock| {
            self.allocator.free(lockPath);
            self.allocator.free(lock.owner);
        }
        self.locks.deinit(self.allocator);

        for (self.storedHashes.keys(), self.storedHashes.values()) |filePath, hash| {
            self.allocator.free(filePath);
            self.allocator.free(hash);
        }
        self.storedHashes.deinit(self.allocator);
    }

    //
    // Gets the IStorage interface of this storage.
    //
    pub fn asStorage(self: *MemoryStorage) IStorage {
        return .{ .ptr = self, .vtable = storage.implement(MemoryStorage), .location = "memory://mock" };
    }

    //
    // Stores a file and registers its parent directories (MockStorage.write).
    //
    pub fn putFile(self: *MemoryStorage, filePath: []const u8, data: []const u8) !void {
        const ownedData = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(ownedData);
        if (self.files.getEntry(filePath)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = ownedData;
            return;
        }
        const ownedPath = try self.allocator.dupe(u8, filePath);
        errdefer self.allocator.free(ownedPath);
        try self.files.put(self.allocator, ownedPath, ownedData);

        const lastSlash = std.mem.lastIndexOfScalar(u8, ownedPath, '/') orelse {
            return;
        };
        var currentDir = ownedPath[0..lastSlash];
        if (currentDir.len > 0) {
            try self.putDirectory(currentDir);
        }
        while (std.mem.indexOfScalar(u8, currentDir, '/') != null) {
            currentDir = currentDir[0..std.mem.lastIndexOfScalar(u8, currentDir, '/').?];
            if (currentDir.len > 0) {
                try self.putDirectory(currentDir);
            }
        }
    }

    //
    // Registers a directory once, owning the copy of its path.
    //
    fn putDirectory(self: *MemoryStorage, directoryPath: []const u8) !void {
        if (self.directories.contains(directoryPath)) {
            return;
        }
        try self.directories.put(self.allocator, try self.allocator.dupe(u8, directoryPath), {});
    }

    //
    // Gets the stored data of a file (test assertions).
    //
    pub fn getFile(self: *MemoryStorage, filePath: []const u8) ?[]const u8 {
        return self.files.get(filePath);
    }

    //
    // Copies every file below a directory on disk into the storage under a prefix.
    //
    pub fn loadDirectory(self: *MemoryStorage, io: std.Io, directoryPath: []const u8, prefix: []const u8) !void {
        var directory = try std.Io.Dir.cwd().openDir(io, directoryPath, .{ .iterate = true });
        defer directory.close(io);
        var walker = try directory.walk(self.allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) {
                continue;
            }
            const data = try directory.readFileAlloc(io, entry.path, self.allocator, .unlimited);
            const storagePath = try std.fs.path.join(self.allocator, &.{ prefix, entry.path });

            // Storage paths use '/', but the walker joins the path with '\' on Windows.
            std.mem.replaceScalar(u8, storagePath, '\\', '/');
            try self.putFile(storagePath, data);
        }
    }

    //
    // Writes every stored file to a directory on disk (so other programs can read what Zig wrote).
    //
    pub fn writeToDirectory(self: *MemoryStorage, io: std.Io, directoryPath: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        for (self.files.keys(), self.files.values()) |filePath, data| {
            const diskPath = try std.fs.path.join(self.allocator, &.{ directoryPath, filePath });
            if (std.fs.path.dirname(diskPath)) |parent| {
                try cwd.createDirPath(io, parent);
            }
            try cwd.writeFile(io, .{ .sub_path = diskPath, .data = data });
        }
    }

    //
    // Sort predicate for paths (byte order; the paths are ASCII).
    //
    fn pathLessThan(context: void, left: []const u8, right: []const u8) bool {
        _ = context;
        return std.mem.lessThan(u8, left, right);
    }

    //
    // Returns a path relative to a prefix without a leading slash.
    //
    fn relativeName(prefix: []const u8, fullPath: []const u8) []const u8 {
        const relativePath = fullPath[prefix.len..];
        if (relativePath.len > 0 and relativePath[0] == '/') {
            return relativePath[1..];
        }
        return relativePath;
    }

    //
    // Returns one page of names from a sorted list (the paging logic shared by listFiles and listDirs).
    //
    fn page(self: *MemoryStorage, allocator: std.mem.Allocator, prefix: []const u8, sorted: []const []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = self;
        var startIndex: usize = 0;
        if (next) |marker| {
            for (sorted, 0..) |candidate, candidateIndex| {
                if (std.mem.eql(u8, candidate, marker)) {
                    startIndex = candidateIndex + 1;
                    break;
                }
            }
        }
        const endIndex = @min(startIndex + max, sorted.len);
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |name| {
                allocator.free(name);
            }
            names.deinit(allocator);
        }
        for (sorted[startIndex..endIndex]) |candidate| {
            // The names are copies: the caller frees them with the list, and the sorted ones are storage owned.
            const name = try allocator.dupe(u8, relativeName(prefix, candidate));
            errdefer allocator.free(name);
            try names.append(allocator, name);
        }
        const ownedNames = try names.toOwnedSlice(allocator);
        errdefer {
            for (ownedNames) |name| {
                allocator.free(name);
            }
            allocator.free(ownedNames);
        }
        var nextToken: ?[]const u8 = null;
        errdefer if (nextToken) |token| {
            allocator.free(token);
        };
        if (endIndex < sorted.len) {
            nextToken = try allocator.dupe(u8, relativeName(prefix, sorted[endIndex]));
        }
        return .{
            .names = ownedNames,
            .next = nextToken,
            .ownsNames = true,
            .ownsNext = nextToken != null,
        };
    }

    //
    // Returns true when there is no file or subdirectory below the path.
    //
    pub fn isEmpty(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        _ = io;
        const pathPrefix = try std.mem.concat(allocator, u8, &.{ path, "/" });
        defer allocator.free(pathPrefix);
        for (self.directories.keys()) |directory| {
            if (!std.mem.eql(u8, directory, path) and std.mem.startsWith(u8, directory, pathPrefix)) {
                return false;
            }
        }
        for (self.files.keys()) |filePath| {
            if (std.mem.startsWith(u8, filePath, pathPrefix)) {
                return false;
            }
        }
        return true;
    }

    //
    // Lists the files whose path starts with the prefix.
    //
    pub fn listFiles(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = io;
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(allocator);
        for (self.files.keys()) |filePath| {
            if (std.mem.startsWith(u8, filePath, path)) {
                try keys.append(allocator, filePath);
            }
        }
        std.mem.sort([]const u8, keys.items, {}, pathLessThan);
        return self.page(allocator, path, keys.items, max, next);
    }

    //
    // Lists the files whose path starts with the prefix, with their length and modified time.
    //
    pub fn listInfo(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        _ = io;
        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(allocator);
        for (self.files.keys()) |filePath| {
            if (std.mem.startsWith(u8, filePath, path)) {
                try keys.append(allocator, filePath);
            }
        }
        std.mem.sort([]const u8, keys.items, {}, pathLessThan);

        var startIndex: usize = 0;
        if (next) |marker| {
            for (keys.items, 0..) |candidate, candidateIndex| {
                if (std.mem.eql(u8, candidate, marker)) {
                    startIndex = candidateIndex + 1;
                    break;
                }
            }
        }
        const endIndex = @min(startIndex + max, keys.items.len);
        var files: std.ArrayList(IListedFile) = .empty;
        errdefer {
            for (files.items) |file| {
                allocator.free(file.path);
            }
            files.deinit(allocator);
        }
        for (keys.items[startIndex..endIndex]) |candidate| {
            const data = self.files.get(candidate).?;
            const ownedPath = try allocator.dupe(u8, relativeName(path, candidate));
            errdefer allocator.free(ownedPath);
            try files.append(allocator, .{
                .path = ownedPath,
                .length = data.len,
                .lastModified = MEMORY_STORAGE_LAST_MODIFIED,
            });
        }
        const nextToken = if (endIndex < keys.items.len) try allocator.dupe(u8, keys.items[endIndex]) else null;
        errdefer if (nextToken) |token| allocator.free(token);
        return .{
            .files = try files.toOwnedSlice(allocator),
            .next = nextToken,
            .ownsFiles = true,
            .ownsNext = nextToken != null,
        };
    }

    //
    // Lists the directories directly below the prefix.
    //
    pub fn listDirs(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = io;
        var directories: std.ArrayList([]const u8) = .empty;
        defer directories.deinit(allocator);
        for (self.directories.keys()) |directory| {
            if (!std.mem.startsWith(u8, directory, path)) {
                continue;
            }
            const relativePath = directory[path.len..];
            if (relativePath.len == 0) {
                continue;
            }
            if (relativePath.len > 1 and std.mem.indexOfScalar(u8, relativePath[1..], '/') != null) {
                continue;
            }
            try directories.append(allocator, directory);
        }
        std.mem.sort([]const u8, directories.items, {}, pathLessThan);
        return self.page(allocator, path, directories.items, max, next);
    }

    //
    // Returns true when the file exists.
    //
    pub fn fileExists(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        _ = allocator;
        _ = io;
        return self.files.contains(filePath);
    }

    //
    // Returns true when the directory is known.
    //
    pub fn dirExists(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        _ = allocator;
        _ = io;
        return self.directories.contains(dirPath);
    }

    //
    // Hands out what it holds, so the length in the info.
    //
    pub fn readableLength(self: *MemoryStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        return fileInfo.length;
    }

    //
    // Writes the stream and remembers the hash it was given, so storedHash can answer with it the way a store that
    // keeps one does.
    //
    pub fn writeStreamHashed(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        try self.writeStream(allocator, io, filePath, contentType, inputStream, contentLength);
        if (self.storedHashes.getEntry(filePath)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = try self.allocator.dupe(u8, sha256);
            return true;
        }
        const ownedPath = try self.allocator.dupe(u8, filePath);
        errdefer self.allocator.free(ownedPath);
        const ownedHash = try self.allocator.dupe(u8, sha256);
        errdefer self.allocator.free(ownedHash);
        try self.storedHashes.put(self.allocator, ownedPath, ownedHash);
        return true;
    }

    //
    // The hash the store kept, when it kept one.
    //
    pub fn storedHash(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        _ = allocator;
        _ = io;
        return self.storedHashes.get(filePath);
    }

    //
    // Gets the length of a file (null when it does not exist).
    //
    pub fn info(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        _ = allocator;
        _ = io;
        const data = self.files.get(filePath) orelse {
            return null;
        };
        return .{ .contentType = null, .length = data.len, .lastModified = MEMORY_STORAGE_LAST_MODIFIED };
    }

    //
    // Reads a whole file (null when it does not exist).
    //
    pub fn read(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        _ = io;
        const data = self.files.get(filePath) orelse {
            return null;
        };
        return try allocator.dupe(u8, data);
    }

    //
    // Writes a whole file.
    //
    pub fn write(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        _ = allocator;
        _ = io;
        _ = contentType;
        try self.putFile(filePath, data);
    }

    //
    // Opens a stream that reads a file.
    //
    pub fn readStream(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        _ = log;
        _ = io;
        const data = self.files.get(filePath) orelse {
            return error.FileNotFound;
        };
        const stream = try allocator.create(MemoryStream);
        stream.* = .{ .interface = .fixed(data) };
        return .{ .ptr = stream, .vtable = storage.implementReadStream(MemoryStream) };
    }

    //
    // Writes a stream to a file.
    //
    pub fn writeStream(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        _ = contentLength;
        const data = try inputStream.allocRemaining(allocator, .unlimited);
        defer allocator.free(data);
        try self.write(allocator, io, filePath, contentType, data);
    }

    //
    // Deletes a file (no error when it does not exist).
    //
    pub fn deleteFile(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        _ = allocator;
        _ = io;
        if (self.files.fetchOrderedRemove(filePath)) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
    }

    //
    // Deletes a directory and everything below it.
    //
    pub fn deleteDir(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        _ = io;
        if (self.directories.fetchOrderedRemove(dirPath)) |entry| {
            self.allocator.free(entry.key);
        }
        const pathPrefix = try std.mem.concat(allocator, u8, &.{ dirPath, "/" });
        defer allocator.free(pathPrefix);
        var fileIndex: usize = 0;
        while (fileIndex < self.files.count()) {
            if (std.mem.startsWith(u8, self.files.keys()[fileIndex], pathPrefix)) {
                const fileKey = self.files.keys()[fileIndex];
                const data = self.files.values()[fileIndex];
                self.files.orderedRemoveAt(fileIndex);
                self.allocator.free(fileKey);
                self.allocator.free(data);
            }
            else {
                fileIndex += 1;
            }
        }
        var directoryIndex: usize = 0;
        while (directoryIndex < self.directories.count()) {
            if (std.mem.startsWith(u8, self.directories.keys()[directoryIndex], pathPrefix)) {
                const directoryKey = self.directories.keys()[directoryIndex];
                self.directories.orderedRemoveAt(directoryIndex);
                self.allocator.free(directoryKey);
            }
            else {
                directoryIndex += 1;
            }
        }
    }

    //
    // Copies a file.
    //
    pub fn copyTo(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        const data = self.files.get(srcPath) orelse {
            return error.FileNotFound;
        };
        try self.write(allocator, io, destPath, null, data);
    }

    //
    // Gets the write lock held for a lock file, if any.
    //
    pub fn checkWriteLock(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {
        _ = io;
        // The caller frees the info it gets, so it must own its owner rather than share the map's.
        const storedLock = self.locks.get(filePath) orelse {
            return null;
        };
        var result = storedLock;
        result.owner = try allocator.dupe(u8, storedLock.owner);
        return result;
    }

    //
    // Acquires the write lock for a lock file (false when it is already held).
    //
    pub fn acquireWriteLock(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {
        _ = log;
        _ = allocator;
        if (self.locks.contains(filePath)) {
            return false;
        }

        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        try self.locks.put(self.allocator, try self.allocator.dupe(u8, filePath), .{
            .owner = try self.allocator.dupe(u8, owner),
            .acquiredAt = .{ .epochMilliseconds = timestamp },
            .timestamp = timestamp,
        });
        return true;
    }

    //
    // Releases the write lock for a lock file.
    //
    pub fn releaseWriteLock(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {
        _ = log;
        _ = allocator;
        _ = io;
        if (self.locks.fetchOrderedRemove(filePath)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.owner);
        }
    }

    //
    // Refreshes the write lock for a lock file (fails when it is not held, or held by another owner).
    //
    pub fn refreshWriteLock(self: *MemoryStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {
        _ = log;
        _ = allocator;
        const existingLock = self.locks.get(filePath) orelse {
            return utils.errors.throwError("Cannot refresh write lock: lock does not exist for {s}", .{filePath});
        };
        if (!std.mem.eql(u8, existingLock.owner, owner)) {
            return utils.errors.throwError("Cannot refresh write lock: lock is owned by {s}, not {s} for {s}", .{ existingLock.owner, owner, filePath });
        }
        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        self.locks.getPtr(filePath).?.* = .{
            .owner = existingLock.owner,
            .acquiredAt = .{ .epochMilliseconds = timestamp },
            .timestamp = timestamp,
        };
    }
};

//
// A stream over a stored file.
//
pub const MemoryStream = struct {
    // Reads the file data.
    interface: std.Io.Reader,

    //
    // Gets the reader of the stream.
    //
    pub fn reader(self: *MemoryStream) *std.Io.Reader {
        return &self.interface;
    }

    //
    // Frees the stream.
    //
    pub fn destroy(self: *MemoryStream, allocator: std.mem.Allocator, io: std.Io) void {
        _ = io;
        allocator.destroy(self);
    }
};
