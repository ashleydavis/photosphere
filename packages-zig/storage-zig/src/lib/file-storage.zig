const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const locale_compare = @import("locale-compare.zig");

const errors = utils.errors;
const Date = utils.timestamp_provider.Date;
const RandomUuidGenerator = utils.random_uuid_generator.RandomUuidGenerator;
const IFileInfo = @import("storage.zig").IFileInfo;
const IListInfoResult = @import("storage.zig").IListInfoResult;
const IListResult = @import("storage.zig").IListResult;
const IListedFile = @import("storage.zig").IListedFile;
const IStorage = @import("storage.zig").IStorage;
const IReadStream = @import("storage.zig").IReadStream;
const IWriteLockInfo = @import("storage.zig").IWriteLockInfo;
const LockFileContent = @import("storage.zig").LockFileContent;
const parseLockContent = @import("storage.zig").parseLockContent;
const ensureDir = node_utils.fs.ensureDir;
const pathExists = node_utils.fs.pathExists;
const remove = node_utils.fs.remove;

// Write lock timeout in milliseconds (10 seconds)
const WRITE_LOCK_TIMEOUT_MS = 10000;

//
// Names the temporary file a write is staged in before it is renamed over the destination.
//
// Unique per write, never derived from the destination alone. Two writes to one path used to share
// "<path>.tmp": each opened it, each wrote into it, and the first rename moved it out from under the
// second. On Linux the loser fails with ENOENT and on Windows with EPERM, because there the file is
// still open by the other writer, which is what broke adding to an encrypted database there.
//
fn temporaryWritePath(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) ![]const u8 {
    var uuidGenerator: RandomUuidGenerator = .{};
    const uuid = try uuidGenerator.generate(allocator, io);
    defer allocator.free(uuid);
    return std.mem.concat(allocator, u8, &.{ filePath, ".", uuid, ".tmp" });
}

//
// The size of the buffer used when reading or writing a file stream.
//
const stream_buffer_length = 64 * 1024;

//
// Storage on the local file system. Paths passed to the methods are full file system paths
// (createStorage wraps this in a StoragePrefixWrapper that adds the database directory).
//
pub const FileStorage = struct {
    //
    // Gets the location of the storage.
    //
    location: []const u8,

    //
    // Creates file storage.
    //
    pub fn init(location: []const u8) FileStorage {
        return .{ .location = location };
    }

    //
    // Gets the IStorage interface of this storage.
    //
    pub fn storage(self: *FileStorage) IStorage {
        return .{ .ptr = self, .vtable = @import("storage.zig").implement(FileStorage), .location = self.location };
    }

    //
    // Returns true if the specified directory is empty.
    //
    pub fn isEmpty(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        _ = self;
        _ = allocator;
        if (!pathExists(io, path)) {
            return true;
        }
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        const firstEntry = try iterator.next(io);
        return firstEntry == null;
    }

    //
    // List files in storage. The names are allocated for the caller, which releases them with IListResult.deinit.
    //
    pub fn listFiles(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = self;
        _ = max;
        _ = next;
        if (!pathExists(io, path)) {
            return .{
                .names = &.{},
                .next = null,
            };
        }

        const names = try readDirNames(allocator, io, path, false);

        //
        // Alphanumeric sort to simulate the order of file listing from S3.
        // This allows the files to be listed in the same order as they would be listed in S3.
        // This is important for building the hash tree as the order of files affects the hash tree.
        //
        std.mem.sort([]const u8, names, {}, locale_compare.lessThan);

        return .{
            .names = names,
            .next = null,
            .ownsNames = true,
        };
    }

    //
    // List directories in storage. The names are allocated for the caller, which releases them with IListResult.deinit.
    //
    pub fn listDirs(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = self;
        _ = max;
        _ = next;
        if (!pathExists(io, path)) {
            return .{
                .names = &.{},
                .next = null,
            };
        }

        const names = try readDirNames(allocator, io, path, true);

        //
        // Alphanumeric sort to simulate the order of file listing from S3.
        // This allows the files to be listed in the same order as they would be listed in S3.
        // This is important for building the hash tree as the order of files affects the hash tree.
        //
        std.mem.sort([]const u8, names, {}, locale_compare.lessThan);

        return .{
            .names = names,
            .next = null,
            .ownsNames = true,
        };
    }

    //
    // Lists every file at or below path with its length and modified time.
    // The whole tree is returned as one page, because a local walk has no page to continue from.
    //
    pub fn listInfo(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        _ = self;
        _ = max;
        _ = next;
        if (!pathExists(io, path)) {
            return .{
                .files = &.{},
                .next = null,
            };
        }

        var files: std.ArrayList(IListedFile) = .empty;
        errdefer {
            for (files.items) |file| {
                allocator.free(file.path);
            }
            files.deinit(allocator);
        }

        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) {
                continue;
            }
            const stat = try dir.statFile(io, entry.path, .{});
            const ownedPath = try allocator.dupe(u8, entry.path);
            errdefer allocator.free(ownedPath);
            // Storage paths use '/', but the walker joins the path with '\' on Windows.
            std.mem.replaceScalar(u8, ownedPath, '\\', '/');
            try files.append(allocator, .{
                .path = ownedPath,
                .length = stat.size,
                .lastModified = stat.mtime.toMilliseconds(),
            });
        }

        return .{
            .files = try files.toOwnedSlice(allocator),
            .next = null,
            .ownsFiles = true,
        };
    }

    //
    // Returns true if the specified file exists.
    //
    pub fn fileExists(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        _ = self;
        _ = allocator;
        if (!pathExists(io, filePath)) {
            return false;
        }

        // Ensure it's a file, not a directory
        const stats = try std.Io.Dir.cwd().statFile(io, filePath, .{});
        return stats.kind == .file;
    }

    //
    // Returns true if the specified directory exists.
    //
    pub fn dirExists(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        _ = self;
        _ = allocator;
        if (!pathExists(io, dirPath)) {
            return false;
        }

        // Ensure it's a directory
        const stats = try std.Io.Dir.cwd().statFile(io, dirPath, .{});
        return stats.kind == .directory;
    }

    //
    // What a file hands out is what it holds, so the length in the info is the answer.
    //
    pub fn readableLength(self: *FileStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        return fileInfo.length;
    }

    //
    // Writes the stream, ignoring the hash: a filesystem has nothing to check it against and keeps
    // no record of it.
    //
    pub fn writeStreamHashed(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        _ = contentLength;
        _ = sha256;
        try self.writeStream(allocator, io, filePath, contentType, inputStream, null);
        return false;
    }

    //
    // Always undefined: a filesystem keeps no hash of what it holds, so the only way to answer would
    // be to read the whole file, which is what the caller does anyway when this says it cannot.
    //
    pub fn storedHash(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        _ = self;
        _ = allocator;
        _ = io;
        _ = filePath;
        return null;
    }

    //
    // Gets info about a file.
    //
    pub fn info(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        _ = self;
        _ = allocator;
        if (!pathExists(io, filePath)) {
            return null;
        }
        const stat = try std.Io.Dir.cwd().statFile(io, filePath, .{});
        if (stat.kind != .file) {
            // If it's not a file, return undefined.
            return null;
        }
        return .{
            .contentType = null, // This is not available in file storage.
            .length = stat.size,
            .lastModified = stat.mtime.toMilliseconds(),
        };
    }

    //
    // Reads a file from storage.
    // Returns undefined if the file doesn't exist.
    //
    pub fn read(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        _ = self;
        if (!pathExists(io, filePath)) {
            // Returns undefined if the file doesn't exist.
            return null;
        }

        return try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
    }

    //
    // Writes a file to storage.
    //
    pub fn write(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        _ = self;
        _ = contentType;

        try ensureDir(io, dirname(filePath));
        const tmpPath = try temporaryWritePath(allocator, io, filePath);
        defer allocator.free(tmpPath);
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(io, .{ .sub_path = tmpPath, .data = data });
        try cwd.rename(tmpPath, cwd, filePath, io);
    }

    //
    // Streams a file from stroage.
    // The file is opened here, so a missing file fails now with Node's ENOENT message instead of on the first read.
    //
    pub fn readStream(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        _ = log;
        _ = self;
        return createReadStream(allocator, io, filePath);
    }

    //
    // Writes an input stream to storage.
    //
    // A stream that carries the path of a file it is reading is copied file to file rather than
    // piped. Node's own ReadStream exposes `path`, and so does the mobile shim's, which is what
    // makes this worth doing: on a mobile every byte piped through the shims crosses the engine
    // bridge as a base64 string built inside the JS engine, so importing a five megabyte photo built
    // a seven megabyte string to read it and another to write it, to accomplish a copy the platform
    // can do without moving anything into the engine at all. A transformed stream (an encrypting one,
    // for instance) carries no path and still goes through the pipe.
    //
    // A std.Io.Reader carries no path, so every stream is piped.
    //
    pub fn writeStream(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, _contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        _ = self;
        _ = _contentType;
        _ = contentLength;
        const tmpPath = try temporaryWritePath(allocator, io, filePath);
        defer allocator.free(tmpPath);
        try ensureDir(io, dirname(filePath));
        try pipeline(allocator, io, inputStream, tmpPath);
        const cwd = std.Io.Dir.cwd();
        try cwd.rename(tmpPath, cwd, filePath, io);
    }

    //
    // Deletes a file from storage.
    //
    pub fn deleteFile(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        _ = self;
        _ = allocator;
        std.Io.Dir.cwd().deleteFile(io, filePath) catch {
            // Ignore errors if the file doesn't exist
        };
    }

    //
    // Deletes a directory and all its contents from storage.
    //
    pub fn deleteDir(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        _ = self;
        _ = allocator;
        std.Io.Dir.cwd().deleteTree(io, dirPath) catch {
            // Ignore errors if the directory doesn't exist
        };
    }

    //
    // Copies a file from one location to another.
    // Src file path is a full path, dest path is relative to the storage root.
    // (This copies a single file, directories are not supported.)
    //
    pub fn copyTo(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        _ = self;
        _ = allocator;
        try ensureDir(io, dirname(destPath));
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(srcPath, cwd, destPath, io, .{});
    }

    //
    // TODO: a lock file whose JSON has fields of other types (no owner, a string timestamp, an acquiredAt that is not
    // toISOString output) is unreadable here.
    //
    // Checks if a write lock is acquired for the specified file.
    // Returns the lock information if it exists, undefined otherwise.
    //
    pub fn checkWriteLock(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {
        _ = self;
        if (pathExists(io, filePath)) {
            const lockContent = std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited) catch {
                return null;
            };
            defer allocator.free(lockContent);
            return parseLockContent(allocator, lockContent) catch {
                return null;
            };
        }
        return null;
    }

    //
    // Returns true when a lock file is present and readable, freeing what it parsed to answer.
    //
    fn hasWriteLock(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        const lock = try self.checkWriteLock(allocator, io, filePath) orelse {
            return false;
        };
        allocator.free(lock.owner);
        return true;
    }

    //
    // Attempts to acquire a write lock for the specified file.
    // Returns true if the lock was acquired, false if it already exists.
    //
    pub fn acquireWriteLock(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {

        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        const processId = @import("storage.zig").processId();

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_ATTEMPT,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }

        // Check if lock already exists
        if (pathExists(io, filePath)) {
            // Check if existing lock has timed out (10 seconds = 10000ms)
            const existingLock = try self.checkWriteLock(allocator, io, filePath);
            if (existingLock) |lock| {
                defer allocator.free(lock.owner);
                const lockAge = timestamp - lock.timestamp;
                if (lockAge > WRITE_LOCK_TIMEOUT_MS) {
                    // Lock has timed out, remove it and proceed to acquire new lock
                    if (log.verboseEnabled()) {
                        logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_TIMEOUT_BREAK,{d},{s},{s},age:{d}ms,oldOwner:{s}", .{ timestamp, processId, owner, filePath, lockAge, lock.owner });
                    }
                    try logAcquireError(log, allocator, timestamp, processId, owner, filePath, remove(io, filePath));
                }
                else {
                    // Lock is still valid
                    if (log.verboseEnabled()) {
                        logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_EXISTS,{d},{s},{s},age:{d}ms,owner:{s}", .{ timestamp, processId, owner, filePath, lockAge, lock.owner });
                    }
                    return false;
                }
            }
            else if (lockFileBeingWritten(io, filePath, timestamp) catch |err| return failAcquire(log, allocator, timestamp, processId, owner, filePath, err)) {
                // The lock file is empty because its owner has created it and not yet written it.
                // Breaking it here as corrupt let two owners hold the lock at once.
                // The lock file is created and its JSON written in one call, so a contender that reads it empty in between
                // must refuse it and not break it as corrupt, or both would hold the lock. The unit test "should handle
                // race conditions properly" failed on macOS CI with the race.
                if (log.verboseEnabled()) {
                    logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_BEING_WRITTEN,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                }
                return false;
            }
            else if (try self.hasWriteLock(allocator, io, filePath)) {
                // The owner wrote the lock file after it was read empty above and before it was
                // stat'ed, so it is a freshly acquired lock, not a corrupt one. Breaking it here
                // let two owners hold the lock at once.
                if (log.verboseEnabled()) {
                    logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_EXISTS,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                }
                return false;
            }
            else {
                // Corrupted lock file, remove it
                if (log.verboseEnabled()) {
                    logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_CORRUPTED_BREAK,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                }
                try logAcquireError(log, allocator, timestamp, processId, owner, filePath, remove(io, filePath));
            }
        }

        // Ensure directory exists
        try logAcquireError(log, allocator, timestamp, processId, owner, filePath, ensureDir(io, dirname(filePath)));

        // Create lock file with owner and timestamp information
        const acquiredAt = try (Date{ .epochMilliseconds = std.Io.Clock.real.now(io).toMilliseconds() }).toISOString(allocator);
        defer allocator.free(acquiredAt);
        const lockInfo: LockFileContent = .{
            .owner = owner,
            .acquiredAt = acquiredAt,
            .timestamp = timestamp,
        };
        const lockText = try std.json.Stringify.valueAlloc(allocator, lockInfo, .{});
        defer allocator.free(lockText);

        // 'wx' flag fails if file exists
        const lockFile = std.Io.Dir.cwd().createFile(io, filePath, .{ .exclusive = true }) catch |err| {
            // If file already exists (EEXIST), return false
            if (err == error.PathAlreadyExists) {
                if (log.verboseEnabled()) {
                    logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_RACE,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
                }
                return false;
            }
            return failAcquire(log, allocator, timestamp, processId, owner, filePath, err);
        };
        defer lockFile.close(io);
        try logAcquireError(log, allocator, timestamp, processId, owner, filePath, lockFile.writeStreamingAll(io, lockText));

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_SUCCESS,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }
        return true;
    }

    //
    // Releases a write lock for the specified file.
    //
    pub fn releaseWriteLock(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {
        _ = self;

        std.Io.Dir.cwd().deleteFile(io, filePath) catch {
            // Ignore errors if the lock file doesn't exist
        };

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},RELEASE_SUCCESS,{d},unknown,{s}", .{ std.Io.Clock.real.now(io).toMilliseconds(), @import("storage.zig").processId(), filePath });
        }
    }

    //
    // Refreshes a write lock for the specified file, updating its timestamp.
    // Throws an error if the lock is no longer owned by the specified owner.
    // The body is a function, refreshWriteLockUnlogged, so that its failure can be logged and rethrown.
    //
    pub fn refreshWriteLock(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {
        const timestamp = std.Io.Clock.real.now(io).toMilliseconds();
        const processId = @import("storage.zig").processId();

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},REFRESH_ATTEMPT,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }

        self.refreshWriteLockUnlogged(allocator, io, filePath, owner, timestamp) catch |err| {
            if (log.verboseEnabled()) {
                logVerbose(log, allocator, "[LOCK] {d},REFRESH_FAILED,{d},{s},{s},error:{s}", .{ timestamp, processId, owner, filePath, errors.errorMessage(err) });
            }
            return err;
        };

        if (log.verboseEnabled()) {
            logVerbose(log, allocator, "[LOCK] {d},REFRESH_SUCCESS,{d},{s},{s}", .{ timestamp, processId, owner, filePath });
        }
    }

    //
    // The body of refreshWriteLock, see refreshWriteLock.
    //
    fn refreshWriteLockUnlogged(self: *FileStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, owner: []const u8, timestamp: i64) !void {
        // Check if lock exists and we own it
        const existingLock = try self.checkWriteLock(allocator, io, filePath) orelse {
            return errors.throwError("Cannot refresh write lock: lock does not exist for {s}", .{filePath});
        };
        defer allocator.free(existingLock.owner);

        if (!std.mem.eql(u8, existingLock.owner, owner)) {
            return errors.throwError("Cannot refresh write lock: lock is owned by {s}, not {s} for {s}", .{ existingLock.owner, owner, filePath });
        }

        // Update the lock with new timestamp
        const acquiredAt = try (Date{ .epochMilliseconds = std.Io.Clock.real.now(io).toMilliseconds() }).toISOString(allocator);
        defer allocator.free(acquiredAt);
        const lockInfo: LockFileContent = .{
            .owner = owner,
            .acquiredAt = acquiredAt,
            .timestamp = timestamp,
        };
        const lockText = try std.json.Stringify.valueAlloc(allocator, lockInfo, .{});
        defer allocator.free(lockText);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = filePath, .data = lockText });
    }
};

//
// Whether a lock file that does not parse is one its owner has created (exclusively, so it
// starts out empty) and not yet written. That holds for an empty lock file younger than the
// lock timeout; an older empty one was left by an owner that died before writing it, and is
// corrupt. A lock file that has gone by the time it is looked at is not being written.
//
fn lockFileBeingWritten(io: std.Io, filePath: []const u8, timestamp: i64) !bool {
    const stat = std.Io.Dir.cwd().statFile(io, filePath, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return false;
        }
        return err;
    };
    return stat.size == 0 and timestamp - stat.mtime.toMilliseconds() <= WRITE_LOCK_TIMEOUT_MS;
}

//
// Writes one verbose log line, formatting it into memory that is freed straight afterwards.
//
fn logVerbose(log: ILog, allocator: std.mem.Allocator, comptime format: []const u8, args: anytype) void {
    const message = std.fmt.allocPrint(allocator, format, args) catch return;
    defer allocator.free(message);
    log.verbose(message);
}

//
// The catch block of FileStorage.acquireWriteLock for errors other than EEXIST: logs the error and rethrows it.
// Each fallible step of acquireWriteLock passes its result through this.
//
fn logAcquireError(log: ILog, allocator: std.mem.Allocator, timestamp: i64, processId: i64, owner: []const u8, filePath: []const u8, result: anytype) anyerror!void {
    _ = result catch |err| {
        return failAcquire(log, allocator, timestamp, processId, owner, filePath, err);
    };
}

//
// The catch block of FileStorage.acquireWriteLock for errors other than EEXIST: logs the error and returns it to be
// rethrown.
//
fn failAcquire(log: ILog, allocator: std.mem.Allocator, timestamp: i64, processId: i64, owner: []const u8, filePath: []const u8, err: anyerror) anyerror {
    if (log.verboseEnabled()) {
        logVerbose(log, allocator, "[LOCK] {d},ACQUIRE_FAILED_ERROR,{d},{s},{s},error:{s}", .{ timestamp, processId, owner, filePath, errors.errorMessage(err) });
    }
    return err;
}

//
// Reads the names of the entries of a directory that are (or are not) directories.
// The names and the slice holding them are allocated for the caller, which frees them with
// IListResult.deinit. Nothing stays allocated when this fails.
//
fn readDirNames(allocator: std.mem.Allocator, io: std.Io, path: []const u8, directories: bool) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| {
            allocator.free(name);
        }
        names.deinit(allocator);
    }
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const isDirectory = entry.kind == .directory;
        if (isDirectory != directories) {
            continue;
        }
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try names.append(allocator, name);
    }
    return names.toOwnedSlice(allocator);
}

//
// Gets the directory part of a path like Node's `path.dirname` ("." for a bare file name).
//
fn dirname(filePath: []const u8) []const u8 {
    return std.fs.path.dirname(filePath) orelse ".";
}

//
// Copies everything from a reader into a new file.
//
fn pipeline(allocator: std.mem.Allocator, io: std.Io, inputStream: *std.Io.Reader, outputPath: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, outputPath, .{});
    defer file.close(io);
    const buffer = try allocator.alloc(u8, stream_buffer_length);
    defer allocator.free(buffer);
    var fileWriter = file.writer(io, buffer);
    _ = try inputStream.streamRemaining(&fileWriter.interface);
    try fileWriter.interface.flush();
}

//
// A readable stream over a file.
// Like Node's file streams (autoClose), it closes the file as soon as it reads the end, so the file can be replaced
// (a copy onto its own path renames over it) before the stream is destroyed. Windows refuses to replace an open file.
//
pub const FileReadStream = struct {
    // The open file (closed once the end is read).
    file: std.Io.File,

    // The io the file is closed with when the end is read.
    io: std.Io,

    // True once the file is closed.
    closed: bool,

    // The unbuffered reader over the file.
    fileReader: std.Io.File.Reader,

    // The reader handed out, buffered with `buffer`, which reads from fileReader.
    interface: std.Io.Reader,

    // The read buffer.
    buffer: []u8,

    //
    // Gets the reader that yields the file's bytes.
    //
    pub fn reader(self: *FileReadStream) *std.Io.Reader {
        return &self.interface;
    }

    //
    // Streams bytes from the file, closing it when the end is reached.
    //
    fn stream(ioReader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FileReadStream = @alignCast(@fieldParentPtr("interface", ioReader));
        if (self.closed) {
            return error.EndOfStream;
        }
        return self.fileReader.interface.stream(writer, limit) catch |err| {
            if (err == error.EndOfStream) {
                self.close();
            }
            return err;
        };
    }

    //
    // Closes the file, once.
    //
    fn close(self: *FileReadStream) void {
        if (!self.closed) {
            self.file.close(self.io);
            self.closed = true;
        }
    }

    //
    // Closes the file if the end was not read, and frees the stream.
    //
    pub fn destroy(self: *FileReadStream, allocator: std.mem.Allocator, io: std.Io) void {
        self.io = io;
        self.close();
        allocator.free(self.buffer);
        allocator.destroy(self);
    }

    //
    // Gets the IReadStream interface of this stream.
    //
    pub fn readStream(self: *FileReadStream) IReadStream {
        return .{ .ptr = self, .vtable = @import("storage.zig").implementReadStream(FileReadStream) };
    }
};

//
// Opens a file for streaming, failing with Node's message when it is missing.
//
fn createReadStream(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !IReadStream {
    const file = std.Io.Dir.cwd().openFile(io, filePath, .{}) catch |err| {
        if (err == error.FileNotFound) {
            return errors.throwError("ENOENT: no such file or directory, open '{s}'", .{filePath});
        }
        return err;
    };
    errdefer file.close(io);
    const self = try allocator.create(FileReadStream);
    errdefer allocator.destroy(self);
    const buffer = try allocator.alloc(u8, stream_buffer_length);
    self.* = .{
        .file = file,
        .io = io,
        .closed = false,
        .fileReader = file.reader(io, &.{}),
        .interface = .{
            .vtable = &.{
                .stream = FileReadStream.stream,
            },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        },
        .buffer = buffer,
    };
    return self.readStream();
}
