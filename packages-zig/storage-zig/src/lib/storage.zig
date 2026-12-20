const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const builtin = @import("builtin");
const utils = @import("utils-zig");
const errors = utils.errors;
const Date = utils.timestamp_provider.Date;

//
// Partial result of the list operation.
//
pub const IListResult = struct {
    //
    // The list of file or directories names found in storage.
    //
    names: []const []const u8,

    //
    // If there are more assets to read the contination token is set.
    //
    next: ?[]const u8,

    //
    // True when names and each name in it were allocated for the caller, which frees them with the
    // list. False when they are slices into memory the storage keeps.
    //
    ownsNames: bool = false,

    //
    // True when next was allocated for the caller, which frees it with the list.
    //
    ownsNext: bool = false,

    //
    // Frees the names and the continuation token when this result owns them.
    //
    pub fn deinit(self: IListResult, allocator: std.mem.Allocator) void {
        if (self.ownsNames) {
            for (self.names) |name| {
                allocator.free(name);
            }
            allocator.free(self.names);
        }
        if (self.ownsNext) {
            if (self.next) |next| {
                allocator.free(next);
            }
        }
    }
};

//
// A file in a listing, with the length and modified time info would report for it.
//
pub const IListedFile = struct {
    //
    // The path of the file, relative to the path that was listed.
    //
    path: []const u8,

    //
    // The length of the file in bytes.
    //
    length: u64,

    //
    // The last modified date of the file (milliseconds since the Unix epoch, like a JS Date).
    //
    lastModified: i64,
};

//
// One page of file info.
//
pub const IListInfoResult = struct {
    //
    // The files in this page.
    //
    files: []IListedFile,

    //
    // If there are more files to read the continuation token is set.
    //
    next: ?[]const u8,

    //
    // True when files and each path in it were allocated for the caller, which frees them with the list.
    //
    ownsFiles: bool = false,

    //
    // True when next was allocated for the caller, which frees it with the list.
    //
    ownsNext: bool = false,

    //
    // Frees the files and the continuation token when this result owns them.
    //
    pub fn deinit(self: IListInfoResult, allocator: std.mem.Allocator) void {
        if (self.ownsFiles) {
            for (self.files) |file| {
                allocator.free(file.path);
            }
            allocator.free(self.files);
        }
        if (self.ownsNext) {
            if (self.next) |next| {
                allocator.free(next);
            }
        }
    }
};

//
// Information about a file.
//
pub const IFileInfo = struct {
    //
    // The content type of the file.
    // This is returned from cloud storage, but not from file storage.
    //
    contentType: ?[]const u8,

    //
    // The length of the file in bytes.
    //
    length: u64,

    //
    // The last modified date of the file (milliseconds since the Unix epoch, like a JS Date).
    //
    lastModified: i64,

    //
    // Frees the content type the store allocated for this info.
    //
    pub fn deinit(self: *const IFileInfo, allocator: std.mem.Allocator) void {
        if (self.contentType) |contentType| {
            allocator.free(contentType);
        }
    }
};

//
// Information about a write lock.
//
pub const IWriteLockInfo = struct {
    //
    // The owner of the lock.
    //
    owner: []const u8,

    //
    // The time when the lock was acquired.
    //
    acquiredAt: Date,

    //
    // The unix timestamp when the lock was acquired.
    //
    timestamp: i64,

    //
    // Frees the owner string this info owns.
    //
    pub fn deinit(self: *const IWriteLockInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.owner);
    }
};

//
// The contents of a lock file, as JSON.
//
pub const LockFileContent = struct {
    // The owner of the lock.
    owner: []const u8,

    // The ISO date-time when the lock was acquired.
    acquiredAt: []const u8,

    // The unix timestamp when the lock was acquired.
    timestamp: i64,
};

//
// Reads the lock information from the contents of a lock file. Content that is not the JSON the lock methods
// write, including an acquiredAt that is not a date, fails with a parse error.
//
pub fn parseLockContent(allocator: std.mem.Allocator, lockContent: []const u8) !IWriteLockInfo {
    const trimmed = utils.js_string.trim(lockContent);
    var parsed = std.json.parseFromSlice(LockFileContent, allocator, trimmed, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| {
        return errors.throwError("JSON Parse error: {s}", .{@errorName(err)});
    };
    defer parsed.deinit();
    const acquiredAt = parseISOString(parsed.value.acquiredAt) orelse {
        return errors.throwError("Invalid Date: {s}", .{parsed.value.acquiredAt});
    };
    return .{
        .owner = try allocator.dupe(u8, parsed.value.owner),
        .acquiredAt = acquiredAt,
        .timestamp = parsed.value.timestamp,
    };
}

//
// Parses the YYYY-MM-DDTHH:mm:ss.sssZ form `toISOString` writes, or returns
// null for any other text.
//
pub fn parseISOString(text: []const u8) ?Date {
    if (text.len != 24 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':' or text[19] != '.' or text[23] != 'Z') {
        return null;
    }
    const year = std.fmt.parseInt(i64, text[0..4], 10) catch {
        return null;
    };
    const month = std.fmt.parseInt(i64, text[5..7], 10) catch {
        return null;
    };
    const day = std.fmt.parseInt(i64, text[8..10], 10) catch {
        return null;
    };
    const hours = std.fmt.parseInt(i64, text[11..13], 10) catch {
        return null;
    };
    const minutes = std.fmt.parseInt(i64, text[14..16], 10) catch {
        return null;
    };
    const seconds = std.fmt.parseInt(i64, text[17..19], 10) catch {
        return null;
    };
    const milliseconds = std.fmt.parseInt(i64, text[20..23], 10) catch {
        return null;
    };
    if (month < 1 or month > 12 or day < 1 or day > 31 or hours > 24 or minutes > 59 or seconds > 59) {
        return null;
    }

    // Days since 1970-01-01 (Howard Hinnant's days_from_civil algorithm).
    const shiftedYear = if (month <= 2) year - 1 else year;
    const era = @divFloor(shiftedYear, 400);
    const yearOfEra = shiftedYear - era * 400;
    const shiftedMonth = if (month > 2) month - 3 else month + 9;
    const dayOfYear = @divFloor(153 * shiftedMonth + 2, 5) + day - 1;
    const dayOfEra = yearOfEra * 365 + @divFloor(yearOfEra, 4) - @divFloor(yearOfEra, 100) + dayOfYear;
    const days = era * 146097 + dayOfEra - 719468;
    return .{
        .epochMilliseconds = ((days * 24 + hours) * 60 + minutes) * 60 * 1000 + seconds * 1000 + milliseconds,
    };
}

//
// Gets the id of this process.
//
pub fn processId() i64 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => std.c.getpid(),
    };
}

//
// A readable stream returned by IStorage.readStream.
// Callers read from `reader()` and must call `destroy()` when finished.
//
pub const IReadStream = struct {
    // Pointer to the implementation.
    ptr: *anyopaque,

    // The implementation's functions.
    vtable: *const VTable,

    //
    // The functions an implementation of IReadStream provides.
    //
    pub const VTable = struct {
        // Gets the reader that yields the stream's bytes.
        reader: *const fn (ptr: *anyopaque) *std.Io.Reader,

        // Releases the stream's resources.
        destroy: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void,
    };

    //
    // Gets the reader that yields the stream's bytes.
    //
    pub fn reader(self: IReadStream) *std.Io.Reader {
        return self.vtable.reader(self.ptr);
    }

    //
    // Releases the stream's resources.
    //
    pub fn destroy(self: IReadStream, allocator: std.mem.Allocator, io: std.Io) void {
        self.vtable.destroy(self.ptr, allocator, io);
    }
};

//
// Abstract storage (file system, S3, encrypted, prefixed).
// Every method takes the caller's allocator (returned memory belongs to it) and io.
//
pub const IStorage = struct {
    // Pointer to the implementation.
    ptr: *anyopaque,

    // The implementation's functions.
    vtable: *const VTable,

    //
    // Gets the location of the storage.
    //
    location: []const u8,

    //
    // The functions an implementation of IStorage provides.
    //
    pub const VTable = struct {
        // Returns true if the specified directory is empty.
        isEmpty: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8) anyerror!bool,

        // List files in storage. The implementation sets ownsNames/ownsNext for whatever it allocates
        // for the caller, which releases it with IListResult.deinit.
        listFiles: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult,

        // List directories in storage. The implementation sets ownsNames/ownsNext for whatever it
        // allocates for the caller, which releases it with IListResult.deinit.
        listDirs: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult,

        // Lists every file at or below path with the length and modified time info would report for it.
        // A store that pages returns at most max files and a next token; a store that cannot page
        // returns every file as one page with next null.
        listInfo: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListInfoResult,

        // Returns true if the specified file exists.
        fileExists: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!bool,

        // Returns true if the specified directory exists (contains at least one file or subdirectory).
        dirExists: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!bool,

        // Gets info about a file.
        info: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IFileInfo,

        // Reads a file from storage. Returns null if the file doesn't exist.
        read: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!?[]u8,

        // Writes a file to storage.
        write: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) anyerror!void,

        // Streams a file from storage.
        readStream: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!IReadStream,

        // Writes an input stream to storage.
        writeStream: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) anyerror!void,

        // Deletes a file from storage.
        deleteFile: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!void,

        // Deletes a directory and all its contents from storage.
        deleteDir: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!void,

        // Copies a file from one location to another.
        copyTo: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) anyerror!void,

        // Checks if a write lock is acquired for the specified file.
        // Returns the lock information if it exists, undefined otherwise.
        checkWriteLock: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IWriteLockInfo,

        // Attempts to acquire a write lock for the specified file.
        // Returns true if the lock was acquired, false if it already exists.
        acquireWriteLock: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!bool,

        // Releases a write lock for the specified file.
        releaseWriteLock: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!void,

        // Refreshes a write lock for the specified file, updating its timestamp.
        // Fails if the lock is no longer owned by the specified owner.
        refreshWriteLock: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!void,

        // How many bytes reading the file described by fileInfo hands out, or null when this storage
        // cannot say.
        readableLength: *const fn (ptr: *anyopaque, fileInfo: IFileInfo) ?u64,

        // Writes a stream whose SHA-256 the caller already knows, so nothing has to compute it. Returns true when
        // the store checked the bytes against the hash as it wrote them.
        writeStreamHashed: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) anyerror!bool,

        // The SHA-256 of a stored file, when the store can say what it is without sending the file's bytes back.
        // Null when it cannot, and null for a file that is not there.
        storedHash: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?[]const u8,
    };

    //
    // Returns true if the specified directory is empty.
    //
    pub fn isEmpty(self: IStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) anyerror!bool {
        return self.vtable.isEmpty(self.ptr, allocator, io, path);
    }

    //
    // List files in storage. Release the result with IListResult.deinit.
    //
    pub fn listFiles(self: IStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
        return self.vtable.listFiles(self.ptr, allocator, io, path, max, next);
    }

    //
    // List directories in storage. Release the result with IListResult.deinit.
    //
    pub fn listDirs(self: IStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
        return self.vtable.listDirs(self.ptr, allocator, io, path, max, next);
    }

    //
    // Lists every file at or below path with the length and modified time info would report for it.
    // Release the result with IListInfoResult.deinit.
    //
    pub fn listInfo(self: IStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListInfoResult {
        return self.vtable.listInfo(self.ptr, allocator, io, path, max, next);
    }

    //
    // Returns true if the specified file exists.
    //
    pub fn fileExists(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!bool {
        return self.vtable.fileExists(self.ptr, allocator, io, filePath);
    }

    //
    // Returns true if the specified directory exists (contains at least one file or subdirectory).
    //
    pub fn dirExists(self: IStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!bool {
        return self.vtable.dirExists(self.ptr, allocator, io, dirPath);
    }

    //
    // How many bytes a read of the file described by fileInfo hands out, or undefined when this storage
    // cannot say.
    //
    // For most stores this is the length in the info, because what they hand out is what they hold.
    // Encrypted storage is the exception: it holds ciphertext and reads out plaintext, and the
    // plaintext's length cannot be worked back out of the ciphertext's, because the format pads the
    // last block and how much of that block is padding is only known once it has been decrypted.
    //
    // It exists because a copy has to say how long it is before it sends a byte. Taking the length
    // from an encrypted store's `info` and declaring it made every upload declare a Content-Length
    // it then fell short of: measured on a Pixel 6 pushing to MinIO on the same LAN, S3 waited
    // thirty seconds for a remainder that was never coming and refused every file with "A timeout
    // occurred while trying to lock a resource, please reduce your request rate", three attempts
    // each, and the sync copied nothing at all for as long as it was left running. A store that
    // cannot say says so, and whatever receives the copy counts the bytes itself.
    //
    // Nothing is read here. The answer comes from the info the caller already has.
    //
    pub fn readableLength(self: IStorage, fileInfo: IFileInfo) ?u64 {
        return self.vtable.readableLength(self.ptr, fileInfo);
    }

    //
    // Writes a stream whose SHA-256 the caller already knows, so nothing has to compute it.
    //
    // A store that can check the bytes against it does (S3 is handed the hash and refuses a write
    // whose body does not match it, which is a stronger guarantee than checking afterwards), and one
    // that cannot ignores it and writes the stream as usual.
    //
    // It exists because computing the hash is the expensive part of an upload, most of all on a mobile,
    // and the sync already knows every file's hash, because it is what the merkle tree is made of.
    //
    // Returns true when the store checked the bytes against the hash as it wrote them, so the caller
    // needs nothing further to know the copy is right. False when it could not, and the caller checks
    // the copy itself.
    //
    // The length is how many bytes the stream will produce, and it is undefined when the caller could
    // not find that out, which is what `readableLength` says of an encrypted source. A store given no
    // length reads the stream to find out rather than declaring one it does not know.
    //
    pub fn writeStreamHashed(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) anyerror!bool {
        return self.vtable.writeStreamHashed(self.ptr, allocator, io, filePath, contentType, inputStream, contentLength, sha256);
    }

    //
    // The SHA-256 of a stored file, when the store can say what it is without sending the file's
    // bytes back. Undefined when it cannot, and undefined for a file that is not there.
    //
    // This exists so a copy can be checked without being read back. S3 computes and keeps a SHA-256
    // of every object written through here, and answers with it in a HEAD request, so comparing a
    // copy against what was sent costs one small request instead of the whole file again. A store
    // with no such answer says so, and the caller reads the file back and hashes it as before.
    //
    // On a mobile that difference matters: the sync's verification read-back downloads every file a
    // second time and hashes it.
    //
    pub fn storedHash(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?[]const u8 {
        return self.vtable.storedHash(self.ptr, allocator, io, filePath);
    }

    //
    // Gets info about a file.
    //
    pub fn info(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IFileInfo {
        return self.vtable.info(self.ptr, allocator, io, filePath);
    }

    //
    // Reads a file from storage.
    // Returns null if the file doesn't exist.
    //
    pub fn read(self: IStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!?[]u8 {
        return self.vtable.read(self.ptr, allocator, io, log, filePath);
    }

    //
    // Writes a file to storage.
    //
    pub fn write(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) anyerror!void {
        return self.vtable.write(self.ptr, allocator, io, filePath, contentType, data);
    }

    //
    // Streams a file from storage.
    //
    pub fn readStream(self: IStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!IReadStream {
        return self.vtable.readStream(self.ptr, allocator, io, log, filePath);
    }

    //
    // Writes an input stream to storage.
    //
    pub fn writeStream(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) anyerror!void {
        return self.vtable.writeStream(self.ptr, allocator, io, filePath, contentType, inputStream, contentLength);
    }

    //
    // Deletes a file from storage.
    //
    pub fn deleteFile(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!void {
        return self.vtable.deleteFile(self.ptr, allocator, io, filePath);
    }

    //
    // Deletes a directory and all its contents from storage.
    //
    pub fn deleteDir(self: IStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!void {
        return self.vtable.deleteDir(self.ptr, allocator, io, dirPath);
    }

    //
    // Copies a file from one location to another.
    //
    pub fn copyTo(self: IStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) anyerror!void {
        return self.vtable.copyTo(self.ptr, allocator, io, srcPath, destPath);
    }

    //
    // Checks if a write lock is acquired for the specified file.
    // Returns the lock information if it exists, undefined otherwise.
    //
    pub fn checkWriteLock(self: IStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IWriteLockInfo {
        return self.vtable.checkWriteLock(self.ptr, allocator, io, filePath);
    }

    //
    // Attempts to acquire a write lock for the specified file.
    // Returns true if the lock was acquired, false if it already exists.
    //
    pub fn acquireWriteLock(self: IStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!bool {
        return self.vtable.acquireWriteLock(self.ptr, allocator, io, log, filePath, owner);
    }

    //
    // Releases a write lock for the specified file.
    //
    pub fn releaseWriteLock(self: IStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!void {
        return self.vtable.releaseWriteLock(self.ptr, allocator, io, log, filePath);
    }

    //
    // Refreshes a write lock for the specified file, updating its timestamp.
    // Fails if the lock is no longer owned by the specified owner.
    //
    pub fn refreshWriteLock(self: IStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!void {
        return self.vtable.refreshWriteLock(self.ptr, allocator, io, log, filePath, owner);
    }
};

//
// Builds the IStorage vtable for a storage implementation whose methods have the same names and parameters as
// IStorage (with `self: *Implementation` in place of the type erased pointer).
//
pub fn implement(comptime Implementation: type) *const IStorage.VTable {
    //
    // Forwards each IStorage function to the method of the implementation.
    //
    const Adapter = struct {
        //
        // Converts the type erased pointer back to the implementation.
        //
        fn cast(ptr: *anyopaque) *Implementation {
            return @ptrCast(@alignCast(ptr));
        }

        //
        // Forwards isEmpty.
        //
        fn isEmpty(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8) anyerror!bool {
            return cast(ptr).isEmpty(allocator, io, path);
        }

        //
        // Forwards listFiles.
        //
        fn listFiles(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
            return cast(ptr).listFiles(allocator, io, path, max, next);
        }

        //
        // Forwards listDirs.
        //
        fn listDirs(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListResult {
            return cast(ptr).listDirs(allocator, io, path, max, next);
        }

        //
        // Forwards listInfo.
        //
        fn listInfo(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) anyerror!IListInfoResult {
            return cast(ptr).listInfo(allocator, io, path, max, next);
        }

        //
        // Forwards fileExists.
        //
        fn fileExists(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!bool {
            return cast(ptr).fileExists(allocator, io, filePath);
        }

        //
        // Forwards dirExists.
        //
        fn dirExists(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!bool {
            return cast(ptr).dirExists(allocator, io, dirPath);
        }

        //
        // Forwards info.
        //
        fn info(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IFileInfo {
            return cast(ptr).info(allocator, io, filePath);
        }

        //
        // Forwards read.
        //
        fn read(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!?[]u8 {
            return cast(ptr).read(allocator, io, log, filePath);
        }

        //
        // Forwards write.
        //
        fn write(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) anyerror!void {
            return cast(ptr).write(allocator, io, filePath, contentType, data);
        }

        //
        // Forwards readStream.
        //
        fn readStream(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!IReadStream {
            return cast(ptr).readStream(allocator, io, log, filePath);
        }

        //
        // Forwards writeStream.
        //
        fn writeStream(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) anyerror!void {
            return cast(ptr).writeStream(allocator, io, filePath, contentType, inputStream, contentLength);
        }

        //
        // Forwards deleteFile.
        //
        fn deleteFile(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!void {
            return cast(ptr).deleteFile(allocator, io, filePath);
        }

        //
        // Forwards deleteDir.
        //
        fn deleteDir(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) anyerror!void {
            return cast(ptr).deleteDir(allocator, io, dirPath);
        }

        //
        // Forwards copyTo.
        //
        fn copyTo(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) anyerror!void {
            return cast(ptr).copyTo(allocator, io, srcPath, destPath);
        }

        //
        // Forwards checkWriteLock.
        //
        fn checkWriteLock(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?IWriteLockInfo {
            return cast(ptr).checkWriteLock(allocator, io, filePath);
        }

        //
        // Forwards acquireWriteLock.
        //
        fn acquireWriteLock(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!bool {
            return cast(ptr).acquireWriteLock(allocator, io, log, filePath, owner);
        }

        //
        // Forwards releaseWriteLock.
        //
        fn releaseWriteLock(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) anyerror!void {
            return cast(ptr).releaseWriteLock(allocator, io, log, filePath);
        }

        //
        // Forwards refreshWriteLock.
        //
        fn refreshWriteLock(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) anyerror!void {
            return cast(ptr).refreshWriteLock(allocator, io, log, filePath, owner);
        }

        //
        // Forwards readableLength.
        //
        fn readableLength(ptr: *anyopaque, fileInfo: IFileInfo) ?u64 {
            return cast(ptr).readableLength(fileInfo);
        }

        //
        // Forwards writeStreamHashed.
        //
        fn writeStreamHashed(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) anyerror!bool {
            return cast(ptr).writeStreamHashed(allocator, io, filePath, contentType, inputStream, contentLength, sha256);
        }

        //
        // Forwards storedHash.
        //
        fn storedHash(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) anyerror!?[]const u8 {
            return cast(ptr).storedHash(allocator, io, filePath);
        }

        //
        // The vtable that forwards to the implementation.
        //
        const vtable: IStorage.VTable = .{
            .isEmpty = isEmpty,
            .listFiles = listFiles,
            .listDirs = listDirs,
            .listInfo = listInfo,
            .fileExists = fileExists,
            .dirExists = dirExists,
            .info = info,
            .read = read,
            .write = write,
            .readStream = readStream,
            .writeStream = writeStream,
            .deleteFile = deleteFile,
            .deleteDir = deleteDir,
            .copyTo = copyTo,
            .checkWriteLock = checkWriteLock,
            .acquireWriteLock = acquireWriteLock,
            .releaseWriteLock = releaseWriteLock,
            .refreshWriteLock = refreshWriteLock,
            .readableLength = readableLength,
            .writeStreamHashed = writeStreamHashed,
            .storedHash = storedHash,
        };
    };
    return &Adapter.vtable;
}

//
// Builds the IReadStream vtable for a stream type with `reader(self) *std.Io.Reader` and
// `destroy(self, allocator, io) void` methods.
//
pub fn implementReadStream(comptime Implementation: type) *const IReadStream.VTable {
    //
    // Forwards each IReadStream function to the method of the implementation.
    //
    const Adapter = struct {
        //
        // Forwards reader.
        //
        fn reader(ptr: *anyopaque) *std.Io.Reader {
            const self: *Implementation = @ptrCast(@alignCast(ptr));
            return self.reader();
        }

        //
        // Forwards destroy.
        //
        fn destroy(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io) void {
            const self: *Implementation = @ptrCast(@alignCast(ptr));
            self.destroy(allocator, io);
        }

        //
        // The vtable that forwards to the implementation.
        //
        const vtable: IReadStream.VTable = .{
            .reader = reader,
            .destroy = destroy,
        };
    };
    return &Adapter.vtable;
}
