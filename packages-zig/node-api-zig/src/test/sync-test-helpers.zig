const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const IStorage = storage_zig.storage.IStorage;
const IReadStream = storage_zig.storage.IReadStream;
const IFileInfo = storage_zig.storage.IFileInfo;
const IListResult = storage_zig.storage.IListResult;
const IListInfoResult = storage_zig.storage.IListInfoResult;
const IWriteLockInfo = storage_zig.storage.IWriteLockInfo;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDatabase = bdb.database.BsonDatabase;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// Helpers shared by the sync test files, and the storages they make of MockStorage.
//

//
// The database's own hash of some contents (SHA-256).
//
pub fn hashOf(allocator: std.mem.Allocator, contents: []const u8) ![]const u8 {
    const digest = try allocator.create([Sha256.digest_length]u8);
    Sha256.hash(contents, digest, .{});
    return digest;
}

//
// A file to put in a database: its name and its contents.
//
pub const IFileToStore = struct {
    // Where the file lives.
    name: []const u8,

    // What it holds.
    contents: []const u8,
};

//
// Fills a storage with the given files and a merkle tree describing exactly them, under the length of each file's
// contents, recording the given asset ids as deleted (none when empty). The tree is saved to `.db/files.dat`.//
pub fn fillDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, databaseId: []const u8, files: []const IFileToStore, deletedAssetIds: []const []const u8) !void {
    var tree = merkle_tree.createTree(databaseId);
    defer tree.deinit(allocator);
    // The hashes the tree borrows from, which its deinit does not free.
    var hashes: std.ArrayList([]const u8) = .empty;
    defer {
        for (hashes.items) |hash| {
            allocator.free(hash);
        }
        hashes.deinit(allocator);
    }
    for (files) |file| {
        try storage.write(allocator, io, file.name, "image/jpeg", file.contents);
        const hash = try hashOf(allocator, file.contents);
        try hashes.append(allocator, hash);
        tree = try merkle_tree.addItem(allocator, &tree, .{
            .name = file.name,
            .hash = hash,
            .length = file.contents.len,
            .lastModified = 1767225600000, // 2026-01-01T00:00:00.000Z
        });
    }
    var databaseMetadata: BsonDocument = .empty;
    try databaseMetadata.put(allocator, "filesImported", .{ .number = @floatFromInt(files.len) });
    if (deletedAssetIds.len > 0) {
        const deleted = try allocator.alloc(BsonValue, deletedAssetIds.len);
        for (deletedAssetIds, 0..) |assetId, index| {
            deleted[index] = .{ .string = try allocator.dupe(u8, assetId) };
        }
        try databaseMetadata.put(allocator, "deletedAssetIds", .{ .array = deleted });
    }
    tree.databaseMetadata = databaseMetadata;
    tree.merkle = try merkle_tree.buildMerkleTree(allocator, tree.sort);
    tree.dirty = false;
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &tree, storage, "FTRE");
}

//
// Files named after themselves: each file holds its own name as UTF-8.
//
pub fn filesNamed(allocator: std.mem.Allocator, fileNames: []const []const u8) ![]const IFileToStore {
    const files = try allocator.alloc(IFileToStore, fileNames.len);
    for (fileNames, 0..) |fileName, index| {
        files[index] = .{
            .name = fileName,
            .contents = fileName,
        };
    }
    return files;
}

//
// A bson database for a push to flush, commit and remove deleted assets' records from: a real BsonDatabase over its own empty
// store, as pushFiles takes a BsonDatabase, and the generators it reads ids and time from.
//
pub const BsonDatabaseFixture = struct {
    // The database pushFiles takes.
    database: *BsonDatabase,

    // Deterministic uuids, which the database reads through the interface it kept.
    uuidGenerator: *node_utils.test_uuid_generator.TestUuidGenerator,

    // Deterministic time, which the database reads through the interface it kept.
    timestampProvider: *node_utils.test_timestamp_provider.TestTimestampProvider,

    //
    // Frees the database's caches and the generators it read from.
    //
    pub fn deinit(self: *BsonDatabaseFixture, allocator: std.mem.Allocator) void {
        self.database.deinit();
        self.uuidGenerator.deinit(allocator);
        allocator.destroy(self.uuidGenerator);
        allocator.destroy(self.timestampProvider);
    }
};

//
// Makes a bson database fixture over the given storage.
//
pub fn makeBsonDatabase(allocator: std.mem.Allocator, storage: IStorage) !BsonDatabaseFixture {
    const uuidGenerator = try allocator.create(node_utils.test_uuid_generator.TestUuidGenerator);
    errdefer allocator.destroy(uuidGenerator);
    uuidGenerator.* = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    errdefer uuidGenerator.deinit(allocator);
    const timestampProvider = try allocator.create(node_utils.test_timestamp_provider.TestTimestampProvider);
    errdefer allocator.destroy(timestampProvider);
    timestampProvider.* = .{};
    return .{
        .database = try BsonDatabase.init(allocator, storage, ".db/bson", uuidGenerator.uuidGenerator(), timestampProvider.timestampProvider()),
        .uuidGenerator = uuidGenerator,
        .timestampProvider = timestampProvider,
    };
}

//
// What a test wrote to stdout and stderr (the test runner talks to the build over stdout, so the log is captured).
//
pub const Capture = struct {
    // What was written to stdout.
    stdout: std.Io.Writer.Allocating,

    // What was written to stderr.
    stderr: std.Io.Writer.Allocating,

    //
    // Starts capturing the console.
    //
    pub fn start(self: *Capture, allocator: std.mem.Allocator) void {
        self.stdout = .init(allocator);
        self.stderr = .init(allocator);
        utils.console.setCapture(&self.stdout.writer, &self.stderr.writer);
    }

    //
    // Stops capturing the console, discarding stdout again as the test environment does.
    //
    pub fn stop(self: *Capture) void {
        _ = self;
        utils.console.setCapture(&discarded_stdout.writer, null);
    }

    //
    // Stops capturing the console and frees what it captured.
    //
    pub fn deinit(self: *Capture) void {
        self.stop();
        self.stdout.deinit();
        self.stderr.deinit();
    }

    //
    // The lines written to stdout that start with the prefix.
    //
    pub fn linesStartingWith(self: *Capture, allocator: std.mem.Allocator, prefix: []const u8) ![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        var iterator = std.mem.splitScalar(u8, self.stdout.written(), '\n');
        while (iterator.next()) |line| {
            if (std.mem.startsWith(u8, line, prefix)) {
                try lines.append(allocator, line);
            }
        }
        return lines.toOwnedSlice(allocator);
    }
};

//
// Receives stdout once a capture stops.
//
var discarded_stdout: std.Io.Writer.Discarding = .init(&.{});

//
// A storage that throws if any of it is used.
//
pub const ThrowingStorage = struct {
    // Names the storage in the error.
    label: []const u8,

    //
    // Gets the IStorage interface.
    //
    pub fn storage(self: *ThrowingStorage) IStorage {
        return .{ .ptr = self, .vtable = storage_zig.storage.implement(ThrowingStorage), .location = "throwing:" };
    }

    //
    // Throws for any access.
    //
    fn unexpected(self: *ThrowingStorage) anyerror {
        return utils.errors.throwError("unexpected access to {s}", .{self.label});
    }

    //
    // Throws.
    //
    pub fn isEmpty(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        _ = allocator;
        _ = io;
        _ = path;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn listFiles(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = allocator;
        _ = io;
        _ = path;
        _ = max;
        _ = next;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn listDirs(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        _ = allocator;
        _ = io;
        _ = path;
        _ = max;
        _ = next;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn listInfo(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        _ = allocator;
        _ = io;
        _ = path;
        _ = max;
        _ = next;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn fileExists(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn dirExists(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        _ = allocator;
        _ = io;
        _ = dirPath;
        return self.unexpected();
    }

    //
    // Says nothing (it cannot throw), which no sync step asks of the storages under test here.
    //
    pub fn readableLength(self: *ThrowingStorage, fileInfo: IFileInfo) ?u64 {
        _ = self;
        _ = fileInfo;
        return null;
    }

    //
    // Throws.
    //
    pub fn writeStreamHashed(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        _ = allocator;
        _ = io;
        _ = filePath;
        _ = contentType;
        _ = inputStream;
        _ = contentLength;
        _ = sha256;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn storedHash(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn info(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn read(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        _ = log;
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn write(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        _ = allocator;
        _ = io;
        _ = filePath;
        _ = contentType;
        _ = data;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn readStream(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        _ = log;
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn writeStream(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        _ = allocator;
        _ = io;
        _ = filePath;
        _ = contentType;
        _ = inputStream;
        _ = contentLength;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn deleteFile(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn deleteDir(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        _ = allocator;
        _ = io;
        _ = dirPath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn copyTo(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        _ = allocator;
        _ = io;
        _ = srcPath;
        _ = destPath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn checkWriteLock(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn acquireWriteLock(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {
        _ = log;
        _ = allocator;
        _ = io;
        _ = filePath;
        _ = owner;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn releaseWriteLock(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {
        _ = log;
        _ = allocator;
        _ = io;
        _ = filePath;
        return self.unexpected();
    }

    //
    // Throws.
    //
    pub fn refreshWriteLock(self: *ThrowingStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {
        _ = log;
        _ = allocator;
        _ = io;
        _ = filePath;
        _ = owner;
        return self.unexpected();
    }
};

//
// One call to writeStream, as the storage was given it.
//
pub const WriteStreamCall = struct {
    // The file written.
    filePath: []const u8,

    // The content type passed.
    contentType: ?[]const u8,

    // The content length passed.
    contentLength: ?u64,
};

//
// A storage that passes every call through to another and watches what the sync does with it. Each field turns on
// what the storage does for one kind of sync test:
//   - infoLengthOverhead and readableLengthUnknown: a storage that cannot say how long it reads (encrypted lengths).
//   - declaredLengths: a storage that records the lengths it was told (encrypted lengths).
//   - treeWrites: a storage that counts the writes of the tree (tree saves).
//   - hashes, readStreamPaths, verifiesWhatItWrites, askedAbout and hashesWrittenWith: a storage that reports the hashes
//     it saw (verification).
//
pub const SpyStorage = struct {
    // Allocates what is recorded.
    allocator: std.mem.Allocator,

    // The storage every call is passed through to.
    inner: IStorage,

    // Added to the length info reports (the encryption's overhead of an encrypted store).
    infoLengthOverhead: u64 = 0,

    // When set, info answers that a file is not there once it has answered this many questions.
    infoHiddenAfter: ?u32 = null,

    // The number of questions info has been asked.
    infoCalls: u32 = 0,

    // True when readableLength says it cannot say, as encrypted storage does.
    readableLengthUnknown: bool = false,

    // The length declared for each file written with writeStreamHashed, by file name. Null for a write that
    // declared none.
    declaredLengths: std.StringArrayHashMapUnmanaged(?u64) = .empty,

    // The number of writes of the merkle tree.
    treeWrites: u32 = 0,

    // When set, a write of the merkle tree after this many fails, as a push cut off part way through
    // does.
    treeWritesAllowed: ?u32 = null,

    // What storedHash answers, by path, when set; a path that is not there answers undefined. When null storedHash
    // is passed through.
    hashes: ?*const std.StringHashMapUnmanaged([]const u8) = null,

    // The paths that were streamed back out, in order.
    readStreamPaths: std.ArrayList([]const u8) = .empty,

    // What writeStreamHashed reports, when set; when null it reports what the storage underneath does.
    verifiesWhatItWrites: ?bool = null,

    // The paths info() and storedHash() were asked about.
    askedAbout: std.ArrayList([]const u8) = .empty,

    // The calls to writeStream, in order.
    writeStreamCalls: std.ArrayList(WriteStreamCall) = .empty,

    // The hashes handed to writeStreamHashed, by path.
    hashesWrittenWith: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    //
    // Gets the IStorage interface.
    //
    pub fn storage(self: *SpyStorage) IStorage {
        return .{ .ptr = self, .vtable = storage_zig.storage.implement(SpyStorage), .location = self.inner.location };
    }

    //
    // Frees every path, hash and call it recorded.
    //
    pub fn deinit(self: *SpyStorage, allocator: std.mem.Allocator) void {
        for (self.declaredLengths.keys()) |key| {
            allocator.free(key);
        }
        self.declaredLengths.deinit(allocator);
        for (self.hashesWrittenWith.keys(), self.hashesWrittenWith.values()) |key, hash| {
            allocator.free(key);
            allocator.free(hash);
        }
        self.hashesWrittenWith.deinit(allocator);
        for (self.readStreamPaths.items) |path| {
            allocator.free(path);
        }
        self.readStreamPaths.deinit(allocator);
        for (self.askedAbout.items) |path| {
            allocator.free(path);
        }
        self.askedAbout.deinit(allocator);
        for (self.writeStreamCalls.items) |call| {
            allocator.free(call.filePath);
            if (call.contentType) |contentType| {
                allocator.free(contentType);
            }
        }
        self.writeStreamCalls.deinit(allocator);
    }

    //
    // Passes isEmpty through.
    //
    pub fn isEmpty(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
        return self.inner.isEmpty(allocator, io, path);
    }

    //
    // Passes listFiles through.
    //
    pub fn listFiles(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        return self.inner.listFiles(allocator, io, path, max, next);
    }

    //
    // Passes listDirs through.
    //
    pub fn listDirs(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListResult {
        return self.inner.listDirs(allocator, io, path, max, next);
    }

    //
    // Passes listInfo through.
    //
    pub fn listInfo(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, path: []const u8, max: u32, next: ?[]const u8) !IListInfoResult {
        return self.inner.listInfo(allocator, io, path, max, next);
    }

    //
    // Passes fileExists through.
    //
    pub fn fileExists(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !bool {
        return self.inner.fileExists(allocator, io, filePath);
    }

    //
    // Passes dirExists through.
    //
    pub fn dirExists(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !bool {
        return self.inner.dirExists(allocator, io, dirPath);
    }

    //
    // Unknowable when readableLengthUnknown is set, otherwise passed through.
    //
    pub fn readableLength(self: *SpyStorage, fileInfo: IFileInfo) ?u64 {
        if (self.readableLengthUnknown) {
            return null;
        }
        return self.inner.readableLength(fileInfo);
    }

    //
    // Records the declared length and the hash, then passes the write through.
    //
    pub fn writeStreamHashed(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64, sha256: []const u8) !bool {
        if (self.declaredLengths.getPtr(filePath)) |existing| {
            existing.* = contentLength;
        }
        else {
            try self.declaredLengths.put(self.allocator, try self.allocator.dupe(u8, filePath), contentLength);
        }
        if (self.hashesWrittenWith.getPtr(filePath)) |existing| {
            self.allocator.free(existing.*);
            existing.* = try self.allocator.dupe(u8, sha256);
        }
        else {
            try self.hashesWrittenWith.put(self.allocator, try self.allocator.dupe(u8, filePath), try self.allocator.dupe(u8, sha256));
        }
        const verified = try self.inner.writeStreamHashed(allocator, io, filePath, contentType, inputStream, contentLength, sha256);
        return self.verifiesWhatItWrites orelse verified;
    }

    //
    // Records the question, then answers from hashes when set or passes it through.
    //
    pub fn storedHash(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?[]const u8 {
        try self.askedAbout.append(self.allocator, try self.allocator.dupe(u8, filePath));
        if (self.hashes) |hashes| {
            return hashes.get(filePath);
        }
        return self.inner.storedHash(allocator, io, filePath);
    }

    //
    // Records the question, then passes it through with the overhead added to the length.
    //
    pub fn info(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IFileInfo {
        try self.askedAbout.append(self.allocator, try self.allocator.dupe(u8, filePath));
        self.infoCalls += 1;
        if (self.infoHiddenAfter) |hiddenAfter| {
            if (self.infoCalls > hiddenAfter) {
                return null;
            }
        }
        var fileInfo = try self.inner.info(allocator, io, filePath) orelse {
            return null;
        };
        fileInfo.length += self.infoLengthOverhead;
        return fileInfo;
    }

    //
    // Passes read through.
    //
    pub fn read(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !?[]u8 {
        return self.inner.read(allocator, io, log, filePath);
    }

    //
    // Counts writes of the merkle tree, failing one past treeWritesAllowed, then passes the write through.
    //
    pub fn write(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, data: []const u8) !void {
        if (std.mem.eql(u8, filePath, ".db/files.dat")) {
            if (self.treeWritesAllowed) |allowed| {
                if (self.treeWrites >= allowed) {
                    return error.PushInterrupted;
                }
            }
            self.treeWrites += 1;
        }
        return self.inner.write(allocator, io, filePath, contentType, data);
    }

    //
    // Records the path, then passes readStream through.
    //
    pub fn readStream(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IReadStream {
        try self.readStreamPaths.append(self.allocator, try self.allocator.dupe(u8, filePath));
        return self.inner.readStream(allocator, io, log, filePath);
    }

    //
    // Records the call, then passes writeStream through.
    //
    pub fn writeStream(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) !void {
        try self.writeStreamCalls.append(self.allocator, .{
            .filePath = try self.allocator.dupe(u8, filePath),
            .contentType = if (contentType) |text| try self.allocator.dupe(u8, text) else null,
            .contentLength = contentLength,
        });
        return self.inner.writeStream(allocator, io, filePath, contentType, inputStream, contentLength);
    }

    //
    // Passes deleteFile through.
    //
    pub fn deleteFile(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !void {
        return self.inner.deleteFile(allocator, io, filePath);
    }

    //
    // Passes deleteDir through.
    //
    pub fn deleteDir(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, dirPath: []const u8) !void {
        return self.inner.deleteDir(allocator, io, dirPath);
    }

    //
    // Passes copyTo through.
    //
    pub fn copyTo(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, srcPath: []const u8, destPath: []const u8) !void {
        return self.inner.copyTo(allocator, io, srcPath, destPath);
    }

    //
    // Passes checkWriteLock through.
    //
    pub fn checkWriteLock(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) !?IWriteLockInfo {
        return self.inner.checkWriteLock(allocator, io, filePath);
    }

    //
    // Passes acquireWriteLock through.
    //
    pub fn acquireWriteLock(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !bool {
        return self.inner.acquireWriteLock(allocator, io, log, filePath, owner);
    }

    //
    // Passes releaseWriteLock through.
    //
    pub fn releaseWriteLock(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !void {
        return self.inner.releaseWriteLock(allocator, io, log, filePath);
    }

    //
    // Passes refreshWriteLock through.
    //
    pub fn refreshWriteLock(self: *SpyStorage, allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, owner: []const u8) !void {
        return self.inner.refreshWriteLock(allocator, io, log, filePath, owner);
    }

    //
    // True when the path was streamed back out.
    //
    pub fn wasReadBack(self: *const SpyStorage, filePath: []const u8) bool {
        for (self.readStreamPaths.items) |path| {
            if (std.mem.eql(u8, path, filePath)) {
                return true;
            }
        }
        return false;
    }

    //
    // True when info() or storedHash() was asked about the path.
    //
    pub fn wasAskedAbout(self: *const SpyStorage, filePath: []const u8) bool {
        for (self.askedAbout.items) |path| {
            if (std.mem.eql(u8, path, filePath)) {
                return true;
            }
        }
        return false;
    }
};

//
// A clock the test drives rather than the wall clock.
//
pub const SettableTimestampProvider = struct {
    // The time every call reports, in milliseconds.
    current: i64,

    //
    // Moves the clock forward.
    //
    pub fn advance(self: *SettableTimestampProvider, milliseconds: i64) void {
        self.current += milliseconds;
    }

    //
    // Gets the ITimestampProvider interface for this clock.
    //
    pub fn timestampProvider(self: *SettableTimestampProvider) utils.timestamp_provider.ITimestampProvider {
        return .{ .ptr = self, .vtable = &vtable };
    }

    //
    // The ITimestampProvider functions of this clock.
    //
    const vtable: utils.timestamp_provider.ITimestampProvider.VTable = .{
        .now = now,
        .dateNow = dateNow,
    };

    //
    // The current time in milliseconds.
    //
    fn now(ptr: *anyopaque, io: std.Io) i64 {
        _ = io;
        const self: *SettableTimestampProvider = @ptrCast(@alignCast(ptr));
        return self.current;
    }

    //
    // The current time as a Date.
    //
    fn dateNow(ptr: *anyopaque, io: std.Io) utils.timestamp_provider.Date {
        _ = io;
        const self: *SettableTimestampProvider = @ptrCast(@alignCast(ptr));
        return .{ .epochMilliseconds = self.current };
    }
};

//
// A test uuid generator and the block that owns it, so a caller that only needs the interface can free the generator.
//
pub const UuidGeneratorOwner = struct {
    // The generator the interface points at.
    generator: *node_utils.test_uuid_generator.TestUuidGenerator,

    // The interface to hand to the code under test.
    interface: utils.uuid_generator.IUuidGenerator,

    //
    // Frees the generator and the paths it holds.
    //
    pub fn deinit(self: *UuidGeneratorOwner, allocator: std.mem.Allocator) void {
        self.generator.deinit(allocator);
        allocator.destroy(self.generator);
    }
};

//
// A uuid generator for a test.
//
pub fn testUuidGenerator(allocator: std.mem.Allocator) !UuidGeneratorOwner {
    const uuidGenerator = try allocator.create(node_utils.test_uuid_generator.TestUuidGenerator);
    errdefer allocator.destroy(uuidGenerator);
    uuidGenerator.* = try node_utils.test_uuid_generator.TestUuidGenerator.init(allocator);
    return .{ .generator = uuidGenerator, .interface = uuidGenerator.uuidGenerator() };
}
