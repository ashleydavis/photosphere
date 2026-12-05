const test_files = @import("test-files.zig");
const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const RecordingStorage = @import("recording-storage.zig").RecordingStorage;

const EncryptedStorage = storage_zig.encrypted_storage.EncryptedStorage;
const FileStorage = storage_zig.file_storage.FileStorage;
const createStorage = storage_zig.storage_factory.createStorage;
const key_utils = encryption.key_utils;
const computeEncryptedLength = encryption.encrypt_stream.computeEncryptedLength;

//
// Loads the fixture key of encryption-zig as storage options.
//
fn loadFixtureOptions(allocator: std.mem.Allocator) !encryption.encryption_types.IStorageOptions {
    const cwd = std.Io.Dir.cwd();
    const io = std.testing.io;
    const privateKeyPem = try cwd.readFileAlloc(io, "encryption-zig/src/test/fixtures/ts-private.pem", allocator, .unlimited);
    defer allocator.free(privateKeyPem);
    const publicKeyPem = try cwd.readFileAlloc(io, "encryption-zig/src/test/fixtures/ts-public.pem", allocator, .unlimited);
    defer allocator.free(publicKeyPem);
    const loaded = try key_utils.loadEncryptionKeysFromPem(allocator, &.{.{ .privateKeyPem = privateKeyPem, .publicKeyPem = publicKeyPem }});
    return loaded.options;
}

//
// An EncryptedStorage made for a test, with the options whose key memory it uses.
//
const EncryptedStorageFixture = struct {
    // The storage under test.
    storage: *EncryptedStorage,

    // The options the storage was made from.
    options: encryption.encryption_types.IStorageOptions,

    //
    // Frees the storage and the keys its options own.
    //
    fn deinit(self: *EncryptedStorageFixture, allocator: std.mem.Allocator) void {
        self.options.deinit(allocator);
        allocator.destroy(self.storage);
    }
};

//
// Creates an EncryptedStorage over a storage with the fixture key.
//
fn makeEncryptedStorage(allocator: std.mem.Allocator, inner: storage_zig.storage.IStorage) !EncryptedStorageFixture {
    var options = try loadFixtureOptions(allocator);
    errdefer options.deinit(allocator);
    const encryptedStorage = try allocator.create(EncryptedStorage);
    encryptedStorage.* = EncryptedStorage.init(inner.location, inner, options.decryptionKeyMap.?, options.encryptionPublicKey.?);
    return .{ .storage = encryptedStorage, .options = options };
}

test "write encrypts, read decrypts and info returns the raw on-disk length" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-write");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var fileStorage = FileStorage.init("fs:");
    var encrypted = try makeEncryptedStorage(allocator, fileStorage.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;
    const storage = encryptedStorage.storage();
    try std.testing.expectEqualStrings("fs:", storage.location);

    const plain = try test_files.makeData(allocator, 1000);
    defer allocator.free(plain);
    const filePath = try std.fs.path.join(allocator, &.{ tempDir, "file.bin" });
    defer allocator.free(filePath);
    try storage.write(allocator, io, filePath, null, plain);

    const raw = (try fileStorage.read(allocator, io, log, filePath)).?;
    defer allocator.free(raw);
    try std.testing.expectEqualStrings(encryption.encryption_constants.ENCRYPTION_TAG, raw[0..4]);
    try std.testing.expectEqual(computeEncryptedLength(plain.len), raw.len);
    const decrypted = (try storage.read(allocator, io, log, filePath)).?;
    defer allocator.free(decrypted);
    try std.testing.expectEqualSlices(u8, plain, decrypted);
    try std.testing.expectEqual(@as(u64, raw.len), (try storage.info(allocator, io, filePath)).?.length);
    const missingPath = try std.fs.path.join(allocator, &.{ tempDir, "missing" });
    defer allocator.free(missingPath);
    try std.testing.expect((try storage.read(allocator, io, log, missingPath)) == null);
}

test "readStream decrypts and writeStream encrypts" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-stream");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var fileStorage = FileStorage.init("fs:");
    var encrypted = try makeEncryptedStorage(allocator, fileStorage.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    const plain = try test_files.makeData(allocator, 300 * 1024 + 5);
    defer allocator.free(plain);
    const filePath = try std.fs.path.join(allocator, &.{ tempDir, "stream.bin" });
    defer allocator.free(filePath);
    var input = std.Io.Reader.fixed(plain);
    try encryptedStorage.writeStream(allocator, io, filePath, null, &input, plain.len);
    const raw = (try fileStorage.read(allocator, io, log, filePath)).?;
    defer allocator.free(raw);
    try std.testing.expectEqual(computeEncryptedLength(plain.len), raw.len);

    const stream = try encryptedStorage.readStream(allocator, io, log, filePath);
    defer stream.destroy(allocator, io);
    const decrypted = try test_files.readAll(allocator, stream.reader());
    defer allocator.free(decrypted);
    try std.testing.expectEqualSlices(u8, plain, decrypted);
}

test "unencrypted files are read unchanged" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-plain");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var fileStorage = FileStorage.init("fs:");
    var encrypted = try makeEncryptedStorage(allocator, fileStorage.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;
    const plainPath = try std.fs.path.join(allocator, &.{ tempDir, "plain.txt" });
    defer allocator.free(plainPath);
    try fileStorage.write(allocator, io, plainPath, null, "not encrypted");
    const plainRead = (try encryptedStorage.read(allocator, io, log, plainPath)).?;
    defer allocator.free(plainRead);
    try std.testing.expectEqualStrings("not encrypted", plainRead);
}

test "the other methods forward to the wrapped storage unchanged" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var encrypted = try makeEncryptedStorage(allocator, recording.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;
    const storage = encryptedStorage.storage();
    _ = try storage.isEmpty(allocator, io, "p");
    _ = try storage.listFiles(allocator, io, "p", 1, null);
    _ = try storage.listDirs(allocator, io, "p", 1, null);
    _ = try storage.fileExists(allocator, io, "p");
    _ = try storage.dirExists(allocator, io, "p");
    _ = try storage.info(allocator, io, "p");
    try storage.deleteFile(allocator, io, "p");
    try storage.deleteDir(allocator, io, "p");
    try storage.copyTo(allocator, io, "p", "q");
    try std.testing.expect((try storage.checkWriteLock(allocator, io, "p")) == null);
    try std.testing.expect(try storage.acquireWriteLock(allocator, io, log, "p", "owner-1"));
    try storage.releaseWriteLock(allocator, io, log, "p");
    try storage.refreshWriteLock(allocator, io, log, "p", "owner-1");
    const expected = [_][]const u8{
        "isEmpty p",
        "listFiles p",
        "listDirs p",
        "fileExists p",
        "dirExists p",
        "info p",
        "deleteFile p",
        "deleteDir p",
        "copyTo p q",
        "checkWriteLock p",
        "acquireWriteLock p owner-1",
        "releaseWriteLock p",
        "refreshWriteLock p owner-1",
    };
    try std.testing.expectEqual(expected.len, recording.calls.items.len);
    for (expected, recording.calls.items) |expectedCall, actualCall| {
        try std.testing.expectEqualStrings(expectedCall, actualCall);
    }
}

//
// The directory of the encryption-zig golden fixtures, written with ts-public.pem.
//
const encryption_fixtures_dir = "encryption-zig/src/test/fixtures";

//
// The 44-byte header at the start of every fixture file encrypted with ts-public.pem: "PSEN", version 1
// (little endian), "A2CB" and the SHA-256 hash of the public key (encryption-zig fixture ts-public-hash.hex).
//
const ts_key_header = "PSEN" ++ "\x01\x00\x00\x00" ++ "A2CB" ++
    "\x95\x12\x45\x25\x51\x10\x55\x81\x60\x76\x53\x9f\x2c\x22\x82\x12" ++
    "\x57\x39\x8d\x71\x17\x8a\x1f\x70\x96\x3e\x22\xd6\x96\x64\xbe\x2c";

//
// A golden fixture file, and its plaintext size and encrypted length.
//
const GoldenEncryptedFile = struct {
    // The fixture file name in encryption-zig/src/test/fixtures.
    fileName: []const u8,

    // The size of the plaintext in bytes.
    plainSize: usize,

    // The length of the encrypted fixture file in bytes.
    encryptedLength: usize,
};

//
// The fixture files written with encryptBuffer (new-*) and createEncryptionStream (stream-*).
//
const golden_encrypted_files = [_]GoldenEncryptedFile{
    .{ .fileName = "new-0.bin", .plainSize = 0, .encryptedLength = 588 },
    .{ .fileName = "new-17.bin", .plainSize = 17, .encryptedLength = 604 },
    .{ .fileName = "new-1048576.bin", .plainSize = 1048576, .encryptedLength = 1049164 },
    .{ .fileName = "stream-0.bin", .plainSize = 0, .encryptedLength = 588 },
    .{ .fileName = "stream-16.bin", .plainSize = 16, .encryptedLength = 604 },
    .{ .fileName = "stream-17.bin", .plainSize = 17, .encryptedLength = 604 },
};

//
// Creates the plaintext of the encryption-zig fixtures: byte i is (i * 31 + 7) mod 256.
//
fn makeFixturePlaintext(allocator: std.mem.Allocator, size: usize) ![]u8 {
    const plain = try allocator.alloc(u8, size);
    for (plain, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31 +% 7);
    }
    return plain;
}

test "EncryptedStorage reads the files in the golden fixtures" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dbDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-ts-files");
    defer allocator.free(dbDir);
    defer test_files.removeTempDir(io, dbDir);
    var options = try loadFixtureOptions(allocator);
    defer options.deinit(allocator);
    var created = try createStorage(allocator, io, "", dbDir, null, options);
    defer created.deinit(allocator);
    try std.testing.expectEqualStrings("encrypted-fs", created.@"type");

    // The plaintext fixture matches the formula it was generated from.
    const plain17 = try std.Io.Dir.cwd().readFileAlloc(io, encryption_fixtures_dir ++ "/plain-17.bin", allocator, .unlimited);
    defer allocator.free(plain17);
    try std.testing.expectEqualSlices(u8, "\x07\x26\x45\x64\x83\xa2\xc1\xe0\xff\x1e\x3d\x5c\x7b\x9a\xb9\xd8\xf7", plain17);
    const plain17Made = try makeFixturePlaintext(allocator, 17);
    defer allocator.free(plain17Made);
    try std.testing.expectEqualSlices(u8, plain17, plain17Made);

    for (golden_encrypted_files) |goldenFile| {
        const fixturePath = try std.fs.path.join(allocator, &.{ encryption_fixtures_dir, goldenFile.fileName });
        defer allocator.free(fixturePath);
        const encrypted = try std.Io.Dir.cwd().readFileAlloc(io, fixturePath, allocator, .unlimited);
        defer allocator.free(encrypted);
        try std.testing.expectEqual(goldenFile.encryptedLength, encrypted.len);
        try created.rawStorage.write(allocator, io, goldenFile.fileName, null, encrypted);

        const plain = try makeFixturePlaintext(allocator, goldenFile.plainSize);
        defer allocator.free(plain);
        const read = (try created.storage.read(allocator, io, log, goldenFile.fileName)).?;
        defer allocator.free(read);
        try std.testing.expectEqualSlices(u8, plain, read);
        const stream = try created.storage.readStream(allocator, io, log, goldenFile.fileName);
        defer stream.destroy(allocator, io);
        const streamed = try test_files.readAll(allocator, stream.reader());
        defer allocator.free(streamed);
        try std.testing.expectEqualSlices(u8, plain, streamed);
        try std.testing.expectEqual(@as(u64, goldenFile.encryptedLength), (try created.storage.info(allocator, io, goldenFile.fileName)).?.length);
    }
}

test "EncryptedStorage writes files with the header and length of the golden fixtures" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dbDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-zig-files");
    defer allocator.free(dbDir);
    defer test_files.removeTempDir(io, dbDir);
    var options = try loadFixtureOptions(allocator);
    defer options.deinit(allocator);
    var created = try createStorage(allocator, io, "", dbDir, null, options);
    defer created.deinit(allocator);

    for (golden_encrypted_files) |goldenFile| {
        const plain = try makeFixturePlaintext(allocator, goldenFile.plainSize);
        defer allocator.free(plain);
        const writeName = try std.mem.concat(allocator, u8, &.{ "zig-write-", goldenFile.fileName });
        defer allocator.free(writeName);
        try created.storage.write(allocator, io, writeName, null, plain);
        const streamName = try std.mem.concat(allocator, u8, &.{ "zig-stream-", goldenFile.fileName });
        defer allocator.free(streamName);
        var input = std.Io.Reader.fixed(plain);
        try created.storage.writeStream(allocator, io, streamName, null, &input, null);

        for ([_][]const u8{ writeName, streamName }) |fileName| {
            const raw = (try created.rawStorage.read(allocator, io, log, fileName)).?;
            defer allocator.free(raw);
            try std.testing.expectEqual(goldenFile.encryptedLength, raw.len);
            try std.testing.expectEqualSlices(u8, ts_key_header, raw[0..ts_key_header.len]);
            const read = (try created.storage.read(allocator, io, log, fileName)).?;
            defer allocator.free(read);
            try std.testing.expectEqualSlices(u8, plain, read);
            try std.testing.expectEqual(@as(u64, goldenFile.encryptedLength), (try created.storage.info(allocator, io, fileName)).?.length);
        }
    }
}

//
// What readableLength says of an encrypted store is pinned here.
//
test "readableLength is undefined, because the plaintext length cannot be worked out from the stored length" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var encrypted = try makeEncryptedStorage(allocator, recording.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    try std.testing.expectEqual(@as(?u64, null), encryptedStorage.storage().readableLength(.{
        .contentType = null,
        .length = 1234,
        .lastModified = 0,
    }));
}

//
// For writeStreamHashed, the hash is not handed down and the bytes still make the trip.
//
test "writeStreamHashed writes the stream without the hash, and the bytes make the trip" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-write-stream-hashed");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var fileStorage = FileStorage.init("fs:");
    var encrypted = try makeEncryptedStorage(allocator, fileStorage.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    const contents = "a thumbnail's worth of bytes";
    const filePath = try std.fs.path.join(allocator, &.{ tempDir, "thumb", "one.jpg" });
    defer allocator.free(filePath);
    var input = std.Io.Reader.fixed(contents);
    try std.testing.expectEqual(false, try encryptedStorage.writeStreamHashed(allocator, io, filePath, "image/jpeg", &input, null, &([_]u8{7} ** 32)));

    // The bytes still made the trip, and come back out as what went in.
    const read = (try encryptedStorage.read(allocator, io, log, filePath)).?;
    defer allocator.free(read);
    try std.testing.expectEqualStrings(contents, read);
}

//
// What storedHash says of an encrypted store is pinned here.
//
test "storedHash is undefined, because the stored bytes are ciphertext" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var encrypted = try makeEncryptedStorage(allocator, recording.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    try std.testing.expect((try encryptedStorage.storedHash(allocator, std.testing.io, "asset/one")) == null);

    // The store underneath is not asked.
    try std.testing.expectEqual(@as(usize, 0), recording.calls.items.len);
}

//
// A storage that records the length each stream write was told to expect, which is what becomes the Content-Length
// of the request that carries it. It stores the
// bytes in files.
//
const LengthRecordingStorage = struct {
    // The storage the bytes are really written to.
    inner: FileStorage,

    // Allocates the recorded lengths.
    allocator: std.mem.Allocator,

    // The length declared for each file written, by file path. Null for a write that declared none.
    declaredLengths: std.StringHashMap(?u64),

    //
    // Creates the storage.
    //
    fn init(allocator: std.mem.Allocator) LengthRecordingStorage {
        return .{
            .inner = FileStorage.init("fs:"),
            .allocator = allocator,
            .declaredLengths = std.StringHashMap(?u64).init(allocator),
        };
    }

    //
    // Frees the recorded paths and the map.
    //
    fn deinit(self: *LengthRecordingStorage) void {
        var keys = self.declaredLengths.keyIterator();
        while (keys.next()) |key| {
            self.allocator.free(key.*);
        }
        self.declaredLengths.deinit();
    }

    //
    // Records the declared length, then writes the stream.
    //
    fn writeStream(ptr: *anyopaque, allocator: std.mem.Allocator, io: std.Io, filePath: []const u8, contentType: ?[]const u8, inputStream: *std.Io.Reader, contentLength: ?u64) anyerror!void {
        const inner: *FileStorage = @ptrCast(@alignCast(ptr));
        const self: *LengthRecordingStorage = @fieldParentPtr("inner", inner);
        try self.declaredLengths.put(try self.allocator.dupe(u8, filePath), contentLength);
        return inner.writeStream(allocator, io, filePath, contentType, inputStream, contentLength);
    }
};

//
// Builds an IStorage over a length recording storage.
//
fn lengthRecordingInterface(recording: *LengthRecordingStorage, vtable: *storage_zig.storage.IStorage.VTable) storage_zig.storage.IStorage {
    vtable.* = storage_zig.storage.implement(FileStorage).*;
    vtable.writeStream = LengthRecordingStorage.writeStream;
    return .{
        .ptr = &recording.inner,
        .vtable = vtable,
        .location = "fs:",
    };
}

//
// Fifteen bytes of padding and one, and every count between, all land on the same stored length, which is exactly why
// the stored length cannot be turned back into the plaintext's.
//
test "it will not say how long a read is, because the stored length cannot say" {
    const allocator = std.testing.allocator;
    var recording = RecordingStorage.init(allocator);
    defer recording.deinit();
    var encrypted = try makeEncryptedStorage(allocator, recording.storage());
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    var plainLength: u64 = 1;
    while (plainLength <= 64) : (plainLength += 1) {
        const fileInfo: storage_zig.storage.IFileInfo = .{
            .contentType = "image/jpeg",
            .length = computeEncryptedLength(plainLength),
            .lastModified = 1767225600000,
        };
        try std.testing.expectEqual(@as(?u64, null), encryptedStorage.storage().readableLength(fileInfo));
    }
}

test "a write given no length declares none to the store underneath" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-lengths");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var underlying = LengthRecordingStorage.init(allocator);
    defer underlying.deinit();
    var vtable: storage_zig.storage.IStorage.VTable = undefined;
    var encrypted = try makeEncryptedStorage(allocator, lengthRecordingInterface(&underlying, &vtable));
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    const contents = "a thumbnail's worth of bytes";
    const filePath = try std.fs.path.join(allocator, &.{ tempDir, "thumb", "one.jpg" });
    defer allocator.free(filePath);
    var input = std.Io.Reader.fixed(contents);
    _ = try encryptedStorage.writeStreamHashed(allocator, io, filePath, "image/jpeg", &input, null, &([_]u8{7} ** 32));

    try std.testing.expectEqual(@as(?u64, null), underlying.declaredLengths.get(filePath).?);

    // The bytes still made the trip, and come back out as what went in.
    const read = (try encryptedStorage.read(allocator, io, log, filePath)).?;
    defer allocator.free(read);
    try std.testing.expectEqualStrings(contents, read);
}

//
// A caller that does know the plaintext's length, an import writing bytes it is holding, still gets an exact one
// declared, which is what lets a write stream instead of being counted first.
//
test "a write given a length declares what the ciphertext will come to" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const tempDir = try test_files.makeTempDir(allocator, io, "encrypted-storage-lengths");
    defer allocator.free(tempDir);
    defer test_files.removeTempDir(io, tempDir);
    var underlying = LengthRecordingStorage.init(allocator);
    defer underlying.deinit();
    var vtable: storage_zig.storage.IStorage.VTable = undefined;
    var encrypted = try makeEncryptedStorage(allocator, lengthRecordingInterface(&underlying, &vtable));
    defer encrypted.deinit(allocator);
    const encryptedStorage = encrypted.storage;

    const contents = "a thumbnail's worth of bytes";
    const filePath = try std.fs.path.join(allocator, &.{ tempDir, "thumb", "two.jpg" });
    defer allocator.free(filePath);
    var input = std.Io.Reader.fixed(contents);
    try encryptedStorage.storage().writeStream(allocator, io, filePath, "image/jpeg", &input, contents.len);

    try std.testing.expectEqual(@as(?u64, computeEncryptedLength(contents.len)), underlying.declaredLengths.get(filePath).?);

    const stored = (try underlying.inner.read(allocator, io, log, filePath)).?;
    defer allocator.free(stored);
    try std.testing.expectEqual(computeEncryptedLength(contents.len), stored.len);
}
