const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const encryption = @import("encryption-zig");

const IFileInfo = @import("storage.zig").IFileInfo;
const IListResult = @import("storage.zig").IListResult;
const IListInfoResult = @import("storage.zig").IListInfoResult;
const IStorage = @import("storage.zig").IStorage;
const IReadStream = @import("storage.zig").IReadStream;
const IWriteLockInfo = @import("storage.zig").IWriteLockInfo;
const IPrivateKeyMap = encryption.encryption_types.IPrivateKeyMap;
const PublicKey = encryption.node_crypto.PublicKey;
const computeEncryptedLength = encryption.encrypt_stream.computeEncryptedLength;
const createDecryptionStream = encryption.encrypt_stream.createDecryptionStream;
const createEncryptionStream = encryption.encrypt_stream.createEncryptionStream;
const DecryptionStream = encryption.encrypt_stream.DecryptionStream;
const decryptBuffer = encryption.encrypt_buffer.decryptBuffer;
const encryptBuffer = encryption.encrypt_buffer.encryptBuffer;

//
// A type of storage that wraps another storage and encrypts it.
//
pub const EncryptedStorage = struct {
    // Gets the location of the storage.
    location: []const u8,

    // The wrapped storage (not called `storage` because `storage()` returns the interface).
    wrappedStorage: IStorage,

    // The private keys used to decrypt files, by key hash and "default".
    decryptionKeyMap: IPrivateKeyMap,

    // The public key used to encrypt files that are written.
    encryptionPublicKey: *const PublicKey,

    //
    // Creates the encrypted storage.
    //
    pub fn init(location: []const u8, wrappedStorage: IStorage, decryptionKeyMap: IPrivateKeyMap, encryptionPublicKey: *const PublicKey) EncryptedStorage {
        return .{
            .location = location,
            .wrappedStorage = wrappedStorage,
            .decryptionKeyMap = decryptionKeyMap,
            .encryptionPublicKey = encryptionPublicKey,
        };
    }

    //
    // Frees the keys this storage owns. It owns the copies storage-factory makes; a storage made by
    // init with borrowed keys must not be deinit'd while its creator still owns those keys.
    //
    pub fn deinit(self: *EncryptedStorage, allocator: std.mem.Allocator) void {
        self.encryptionPublicKey.destroy(allocator);
        encryption.encryption_types.deinitPrivateKeyMap(allocator, &self.decryptionKeyMap);
    }

    //
    // Gets the IStorage interface of this storage.
    //
    pub fn storage(self: *EncryptedStorage) IStorage {
        return .{ .ptr = self, .vtable = @import("storage.zig").implement(EncryptedStorage), .location = self.location };
    }

    //
    // Returns true if the specified directory is empty.
    //
    pub fn isEmpty(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        return self.wrappedStorage.isEmpty(allocator, io, path);
    }

    //
    // List files in storage.
    //
    pub fn listFiles(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        return self.wrappedStorage.listFiles(allocator, io, path, max, next);
    }

    //
    // List directories in storage.
    //
    pub fn listDirs(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        return self.wrappedStorage.listDirs(allocator, io, path, max, next);
    }

    //
    // Lists every file at or below path with the length and modified time the wrapped store reports,
    // which is what info returns for an encrypted file.
    //
    pub fn listInfo(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        return self.wrappedStorage.listInfo(allocator, io, path, max, next);
    }

    //
    // Returns true if the specified file exists.
    //
    pub fn fileExists(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        return self.wrappedStorage.fileExists(allocator, io, filePath);
    }

    //
    // Returns true if the specified directory exists (contains at least one file or subdirectory).
    //
    pub fn dirExists(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        return self.wrappedStorage.dirExists(allocator, io, dirPath);
    }

    //
    // Always undefined, because this storage cannot say how long the file it reads out will be.
    //
    // What it holds is ciphertext and what it hands out is plaintext, and the one length cannot be
    // turned into the other: the format pads the last block out to sixteen bytes, and how much of
    // that block is padding is only known once it has been decrypted. The stored length is 573 to 588
    // bytes longer than the plaintext, and which of those it is depends on the file.
    //
    pub fn readableLength(self: *EncryptedStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        _ = fileInfo;
        return null;
    }

    //
    // Writes the stream, ignoring the hash. It is the hash of the plaintext, and what reaches the
    // store underneath is ciphertext, so handing it down would have the store reject every correctly
    // written file.
    //
    pub fn writeStreamHashed(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        _ = sha256;
        try self.writeStream(allocator, io, filePath, contentType, inputStream, contentLength);
        return false;
    }

    //
    // Always undefined here, so a caller checking a copy reads it back and hashes the plaintext.
    //
    // What the underlying store holds is ciphertext, and its hash is not the hash of the file this
    // storage reads and writes. Handing that back would compare two different things and call every
    // correctly written file corrupt.
    //
    pub fn storedHash(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        _ = self;
        _ = allocator;
        _ = io;
        _ = filePath;
        return null;
    }

    //
    // Gets info about a file, as the store underneath describes it.
    //
    // The length in it is the size of the stored file, which is the ciphertext, and not the length of
    // what `readStream` hands out. `readableLength` is the one to ask for that, and here it says it
    // cannot be known.
    //
    pub fn info(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        return self.wrappedStorage.info(allocator, io, filePath);
    }

    //
    // Reads a file from storage.
    // Returns undefined if the file doesn't exist.
    //
    pub fn read(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        const data = try self.wrappedStorage.read(allocator, io, log, filePath) orelse {
            return null;
        };

        // decryptBuffer returns either newly allocated memory or `data` itself, both owned by the caller.
        const decrypted = try decryptBuffer(log, allocator, data, &self.decryptionKeyMap);
        if (decrypted.ptr != data.ptr) {
            allocator.free(data);
        }
        return @constCast(decrypted);
    }

    //
    // Writes a file to storage.
    //
    pub fn write(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        const encrypted = try encryptBuffer(allocator, io, self.encryptionPublicKey, data);
        defer allocator.free(encrypted);
        try self.wrappedStorage.write(allocator, io, filePath, contentType, encrypted);
    }

    //
    // Streams a file from stroage.
    //
    pub fn readStream(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        const readStreamResult = try self.wrappedStorage.readStream(allocator, io, log, filePath);
        errdefer readStreamResult.destroy(allocator, io);
        const decryptionStream = try createDecryptionStream(allocator, &self.decryptionKeyMap, readStreamResult.reader());
        errdefer decryptionStream.destroy(allocator);
        const decryptedStream = try allocator.create(DecryptedReadStream);
        decryptedStream.* = .{ .decryptionStream = decryptionStream, .source = readStreamResult };
        return .{ .ptr = decryptedStream, .vtable = @import("storage.zig").implementReadStream(DecryptedReadStream) };
    }

    //
    // Writes an input stream to storage.
    //
    pub fn writeStream(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        const encryptionStream = try createEncryptionStream(allocator, io, self.encryptionPublicKey, inputStream);
        defer encryptionStream.destroy(allocator);
        var encryptedLength: ?u64 = null;
        if (contentLength) |length| {
            encryptedLength = computeEncryptedLength(length);
        }
        try self.wrappedStorage.writeStream(allocator, io, filePath, contentType, encryptionStream.reader(), encryptedLength);
    }

    //
    // Deletes a file from storage.
    //
    pub fn deleteFile(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        return self.wrappedStorage.deleteFile(allocator, io, filePath);
    }

    //
    // Deletes a directory from storage.
    //
    pub fn deleteDir(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        return self.wrappedStorage.deleteDir(allocator, io, dirPath);
    }

    //
    // Copies a file from one location to another.
    //
    pub fn copyTo(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        return self.wrappedStorage.copyTo(allocator, io, srcPath, destPath);
    }

    //
    // Checks if a write lock is acquired for the specified file.
    // Returns the lock information if it exists, undefined otherwise.
    //
    pub fn checkWriteLock(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {
        return self.wrappedStorage.checkWriteLock(allocator, io, filePath);
    }

    //
    // Attempts to acquire a write lock for the specified file.
    // Returns true if the lock was acquired, false if it already exists.
    //
    pub fn acquireWriteLock(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {
        return self.wrappedStorage.acquireWriteLock(allocator, io, log, filePath, owner);
    }

    //
    // Releases a write lock for the specified file.
    //
    pub fn releaseWriteLock(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {
        return self.wrappedStorage.releaseWriteLock(allocator, io, log, filePath);
    }

    //
    // Refreshes a write lock for the specified file, updating its timestamp.
    //
    pub fn refreshWriteLock(self: *EncryptedStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {
        return self.wrappedStorage.refreshWriteLock(allocator, io, log, filePath, owner);
    }
};

//
// The stream returned by EncryptedStorage.readStream: the decryption stream piped from the wrapped storage's stream.
//
const DecryptedReadStream = struct {
    // The stream that decrypts the source.
    decryptionStream: *DecryptionStream,

    // The stream of the encrypted file from the wrapped storage.
    source: IReadStream,

    //
    // Gets the reader that yields the decrypted bytes.
    //
    pub fn reader(self: *DecryptedReadStream) *std.Io.Reader {
        return self.decryptionStream.reader();
    }

    //
    // Destroys the source stream and the decryption stream.
    //
    pub fn destroy(self: *DecryptedReadStream, allocator: std.mem.Allocator, io: std.Io) void {
        self.decryptionStream.destroy(allocator);
        self.source.destroy(allocator, io);
        allocator.destroy(self);
    }
};
