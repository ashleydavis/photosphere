//
// Tests for how a push moves a file between two encrypted databases.
//
// The stored bytes go across as they are. The ciphertext one database holds is exactly the
// ciphertext the other would write, so decrypting it on the way out and encrypting it again on the
// way in changes nothing but the time it takes, and on a mobile that time is the whole cost of
// pushing an original: AES-256-CBC is slow there, for bytes the network carries in a few seconds.
//

const std = @import("std");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const ILog = @import("utils-zig").log.ILog;
const merkle_tree_zig = @import("merkle-tree-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const node_api = @import("node-api-zig");
const fixture_dirs = @import("fixture-dirs.zig");
const MemoryStorage = @import("memory-storage.zig").MemoryStorage;
const sync_helpers = @import("sync-test-helpers.zig");
const virtual_time_io = @import("../../../utils-zig/src/test/virtual-time-io.zig");
const merkle_tree = merkle_tree_zig.merkle_tree;
const IStorage = storage_zig.storage.IStorage;
const EncryptedStorage = storage_zig.encrypted_storage.EncryptedStorage;
const pushFiles = node_api.sync.pushFiles;
const chooseHowToPushBytes = node_api.sync.chooseHowToPushBytes;

//
// The id of the test databases.
//
const dbId = "8d4e5f6a-9b0c-4d1e-af2b-3c4d5e6f7a8b";

//
// The file the tests push.
//
const fileName = "asset/one.jpg";

//
// A key pair and the key map that reads what it wrote, as one database's keys.
// The key pairs are the pre-generated fixture keys of encryption-zig.
//
const IDatabaseKeys = struct {
    // The storage options: the public key files are encrypted with and the private keys they are decrypted with.
    options: encryption.encryption_types.IStorageOptions,

    // The public key as it is written to `.db/encryption.pub`.
    publicKeyPem: []const u8,

    //
    // Frees the keys and the public key text.
    //
    pub fn deinit(self: *IDatabaseKeys, allocator: std.mem.Allocator) void {
        self.options.deinit(allocator);
        allocator.free(self.publicKeyPem);
    }
};

//
// Loads one of the fixture key pairs ("ts" or "ts2").
//
fn makeKeys(allocator: std.mem.Allocator, name: []const u8) !IDatabaseKeys {
    const cwd = std.Io.Dir.cwd();
    const io = std.testing.io;
    const privateKeyName = try std.mem.concat(allocator, u8, &.{ name, "-private.pem" });
    defer allocator.free(privateKeyName);
    const privateKeyPath = try std.fs.path.join(allocator, &.{ fixture_dirs.KEYS_DIR, privateKeyName });
    defer allocator.free(privateKeyPath);
    const privateKeyPem = try cwd.readFileAlloc(io, privateKeyPath, allocator, .unlimited);
    defer allocator.free(privateKeyPem);
    const publicKeyName = try std.mem.concat(allocator, u8, &.{ name, "-public.pem" });
    defer allocator.free(publicKeyName);
    const publicKeyPath = try std.fs.path.join(allocator, &.{ fixture_dirs.KEYS_DIR, publicKeyName });
    defer allocator.free(publicKeyPath);
    const publicKeyPem = try cwd.readFileAlloc(io, publicKeyPath, allocator, .unlimited);
    const loaded = encryption.key_utils.loadEncryptionKeysFromPem(allocator, &.{.{
        .privateKeyPem = privateKeyPem,
        .publicKeyPem = publicKeyPem,
    }}) catch |err| {
        allocator.free(publicKeyPem);
        return err;
    };
    return .{
        .options = loaded.options,
        .publicKeyPem = publicKeyPem,
    };
}

//
// An encrypted database over an in-memory store: the raw store, the storage that reads and writes
// through the encryption, and the key file that names its key.
//
const IEncryptedDatabase = struct {
    // What is stored: ciphertext.
    raw: *MemoryStorage,

    // What the database holds: plaintext, through the encryption. The keys it reads through belong to the
    // IDatabaseKeys that made it, so this frees the wrappers and leaves the keys to their owner.
    storage: *EncryptedStorage,

    //
    // Frees the store and the wrappers. The keys are their owner's.
    //
    pub fn deinit(self: *IEncryptedDatabase, allocator: std.mem.Allocator) void {
        allocator.destroy(self.storage);
        self.raw.deinit(allocator);
        allocator.destroy(self.raw);
    }
};

//
// The contents the tests give a file.
//
fn contentsOf(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "the contents of {s}", .{name});
}

//
// Fills a storage with the given files and a merkle tree describing exactly them.
//
fn fillDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, storage: IStorage, fileNames: []const []const u8) !void {
    const files = try allocator.alloc(sync_helpers.IFileToStore, fileNames.len);
    defer {
        for (files) |file| {
            allocator.free(file.contents);
        }
        allocator.free(files);
    }
    for (fileNames, 0..) |name, index| {
        files[index] = .{
            .name = name,
            .contents = try contentsOf(allocator, name),
        };
    }
    try sync_helpers.fillDatabase(allocator, io, log, storage, dbId, files, &.{});
}

//
// Makes an encrypted database under the given keys, holding the given files.
//
fn makeEncryptedDatabase(allocator: std.mem.Allocator, io: std.Io, log: ILog, keys: IDatabaseKeys, fileNames: []const []const u8) !IEncryptedDatabase {
    const raw = try allocator.create(MemoryStorage);
    raw.* = MemoryStorage.init(allocator);
    const storage = try allocator.create(EncryptedStorage);
    storage.* = EncryptedStorage.init("encrypted", raw.asStorage(), keys.options.decryptionKeyMap.?, keys.options.encryptionPublicKey.?);
    try raw.asStorage().write(allocator, io, ".db/encryption.pub", null, keys.publicKeyPem);
    try fillDatabase(allocator, io, log, storage.storage(), fileNames);
    return .{
        .raw = raw,
        .storage = storage,
    };
}

test "moves the stored bytes as they are" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var source = try makeEncryptedDatabase(allocator, io, log, keys, &.{fileName});
    defer source.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, log, keys, &.{});
    defer target.deinit(allocator);

    const bytes = try chooseHowToPushBytes(allocator, io, log, source.storage.storage(), source.raw.asStorage(), target.storage.storage(), target.raw.asStorage());
    try std.testing.expectEqual(true, bytes.verbatim);

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage.storage(), target.storage.storage(), bsonDatabase.database, bytes);

    // Byte for byte the source's ciphertext, which it could only be if nothing was decrypted
    // and encrypted again on the way: a fresh encryption draws a fresh key and a fresh IV.
    const sourceBytes = (try source.raw.asStorage().read(allocator, io, log, fileName)).?;
    defer allocator.free(sourceBytes);
    const targetBytes = (try target.raw.asStorage().read(allocator, io, log, fileName)).?;
    defer allocator.free(targetBytes);
    try std.testing.expectEqualSlices(u8, sourceBytes, targetBytes);

    // And the target reads it back as what the database holds.
    const contents = try contentsOf(allocator, fileName);
    defer allocator.free(contents);
    const targetContents = (try target.storage.storage().read(allocator, io, log, fileName)).?;
    defer allocator.free(targetContents);
    try std.testing.expectEqualStrings(contents, targetContents);
}

test "hands the store the hash of the stored bytes, so the store can check them" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var source = try makeEncryptedDatabase(allocator, io, log, keys, &.{fileName});
    defer source.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, log, keys, &.{});
    defer target.deinit(allocator);

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage.storage(), target.storage.storage(), bsonDatabase.database, try chooseHowToPushBytes(allocator, io, log, source.storage.storage(), source.raw.asStorage(), target.storage.storage(), target.raw.asStorage()));

    const storedBytes = (try source.raw.asStorage().read(allocator, io, log, fileName)).?;
    defer allocator.free(storedBytes);
    const storedHash = try sync_helpers.hashOf(allocator, storedBytes);
    defer allocator.free(storedHash);
    try std.testing.expectEqualSlices(u8, storedHash, (try target.raw.asStorage().storedHash(allocator, io, fileName)).?);
}

test "records the target storage's metadata in the target's tree" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var source = try makeEncryptedDatabase(allocator, io, log, keys, &.{fileName});
    defer source.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, log, keys, &.{});
    defer target.deinit(allocator);

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage.storage(), target.storage.storage(), bsonDatabase.database, try chooseHowToPushBytes(allocator, io, log, source.storage.storage(), source.raw.asStorage(), target.storage.storage(), target.raw.asStorage()));

    var sourceTree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", source.storage.storage(), "FTRE")).?;
    defer sourceTree.deinit(allocator);
    var targetTree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", target.storage.storage(), "FTRE")).?;
    defer targetTree.deinit(allocator);
    const sourceInfo = (try merkle_tree.getItemInfo(&sourceTree, fileName)).?;
    const targetInfo = (try merkle_tree.getItemInfo(&targetTree, fileName)).?;
    const targetStorageInfo = (try target.storage.storage().info(allocator, io, fileName)).?;
    defer targetStorageInfo.deinit(allocator);
    try std.testing.expectEqualSlices(u8, sourceInfo.hash, targetInfo.hash);
    try std.testing.expectEqual(targetStorageInfo.length, targetInfo.length);
    try std.testing.expectEqual(targetStorageInfo.lastModified, targetInfo.lastModified);
}

test "records the target storage's metadata when the source tree records different values" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var source = try makeEncryptedDatabase(allocator, io, log, keys, &.{fileName});
    defer source.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, log, keys, &.{});
    defer target.deinit(allocator);

    var sourceTree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", source.storage.storage(), "FTRE")).?;
    defer sourceTree.deinit(allocator);
    const sourceHash = (try merkle_tree.getItemInfo(&sourceTree, fileName)).?.hash;
    sourceTree = try merkle_tree.upsertItem(allocator, &sourceTree, .{
        .name = fileName,
        .hash = sourceHash,
        .length = 1,
        .lastModified = 1,
    });
    sourceTree.dirty = false;
    try merkle_tree.saveTree(allocator, io, log, ".db/files.dat", &sourceTree, source.storage.storage(), "FTRE");

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage.storage(), target.storage.storage(), bsonDatabase.database, try chooseHowToPushBytes(allocator, io, log, source.storage.storage(), source.raw.asStorage(), target.storage.storage(), target.raw.asStorage()));

    const targetStorageInfo = (try target.storage.storage().info(allocator, io, fileName)).?;
    defer targetStorageInfo.deinit(allocator);
    try std.testing.expect(targetStorageInfo.length != 1);
    try std.testing.expect(targetStorageInfo.lastModified != 1);

    var targetTree = (try merkle_tree.loadTree(allocator, io, log, ".db/files.dat", target.storage.storage(), "FTRE")).?;
    defer targetTree.deinit(allocator);
    const targetInfo = (try merkle_tree.getItemInfo(&targetTree, fileName)).?;
    try std.testing.expectEqualSlices(u8, sourceHash, targetInfo.hash);
    try std.testing.expectEqual(targetStorageInfo.length, targetInfo.length);
    try std.testing.expectEqual(targetStorageInfo.lastModified, targetInfo.lastModified);
}

test "goes through the databases, decrypting and encrypting on the way" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var sourceKeys = try makeKeys(allocator, "ts");
    defer sourceKeys.deinit(allocator);
    var targetKeys = try makeKeys(allocator, "ts2");
    defer targetKeys.deinit(allocator);
    var source = try makeEncryptedDatabase(allocator, io, log, sourceKeys, &.{fileName});
    defer source.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, log, targetKeys, &.{});
    defer target.deinit(allocator);

    const bytes = try chooseHowToPushBytes(allocator, io, log, source.storage.storage(), source.raw.asStorage(), target.storage.storage(), target.raw.asStorage());
    try std.testing.expectEqual(false, bytes.verbatim);

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, log, source.storage.storage(), target.storage.storage(), bsonDatabase.database, bytes);

    const sourceBytes = (try source.raw.asStorage().read(allocator, io, log, fileName)).?;
    defer allocator.free(sourceBytes);
    const targetBytes = (try target.raw.asStorage().read(allocator, io, log, fileName)).?;
    defer allocator.free(targetBytes);
    try std.testing.expect(!std.mem.eql(u8, sourceBytes, targetBytes));
    const contents = try contentsOf(allocator, fileName);
    defer allocator.free(contents);
    const targetContents = (try target.storage.storage().read(allocator, io, log, fileName)).?;
    defer allocator.free(targetContents);
    try std.testing.expectEqualStrings(contents, targetContents);
}

test "is never verbatim when either side is not encrypted" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var encrypted = try makeEncryptedDatabase(allocator, io, log, keys, &.{fileName});
    defer encrypted.deinit(allocator);
    var plain = MemoryStorage.init(allocator);
    defer plain.deinit(allocator);
    try fillDatabase(allocator, io, log, plain.asStorage(), &.{});

    try std.testing.expectEqual(false, (try chooseHowToPushBytes(allocator, io, log, encrypted.storage.storage(), encrypted.raw.asStorage(), plain.asStorage(), plain.asStorage())).verbatim);
    try std.testing.expectEqual(false, (try chooseHowToPushBytes(allocator, io, log, plain.asStorage(), plain.asStorage(), encrypted.storage.storage(), encrypted.raw.asStorage())).verbatim);
}

//
// Goal: verify that pushing a file from an unencrypted database to an encrypted database commits
// the file into the target database's merkle tree and stores readable bytes without copy errors.
// Method: create an unencrypted source holding one asset and an empty encrypted target with the
// same database id, run pushFiles using chooseHowToPushBytes, and assert no errors were logged,
// the file is recorded in the target merkle tree and it decrypts back to the original bytes.
//
test "pushes a file from an unencrypted database to an encrypted database" {
    const memory = try MemoryLog.init(std.testing.allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const allocator = std.testing.allocator;
    var virtualTime: virtual_time_io.VirtualTimeIo = undefined;
    virtualTime.initWith(std.testing.allocator, virtual_time_io.VirtualTimeIo.Options.retry);
    defer virtualTime.deinit();
    const io = virtualTime.io();
    var capture: sync_helpers.Capture = undefined;
    capture.start(allocator);
    defer capture.deinit();

    var source = MemoryStorage.init(allocator);
    defer source.deinit(allocator);
    try fillDatabase(allocator, io, memory.log, source.asStorage(), &.{fileName});
    var keys = try makeKeys(allocator, "ts");
    defer keys.deinit(allocator);
    var target = try makeEncryptedDatabase(allocator, io, memory.log, keys, &.{});
    defer target.deinit(allocator);

    const bytes = try chooseHowToPushBytes(allocator, io, memory.log, source.asStorage(), source.asStorage(), target.storage.storage(), target.raw.asStorage());
    try std.testing.expectEqual(false, bytes.verbatim);

    var bsonDatabase = try sync_helpers.makeBsonDatabase(allocator, target.storage.storage());
    defer bsonDatabase.deinit(allocator);
    try pushFiles(allocator, io, memory.log, source.asStorage(), target.storage.storage(), bsonDatabase.database, bytes);

    try std.testing.expectEqualStrings("", memory.stderr());
    var targetTree = (try merkle_tree.loadTree(allocator, io, memory.log, ".db/files.dat", target.storage.storage(), "FTRE")).?;
    defer targetTree.deinit(allocator);
    const targetInfo = try merkle_tree.getItemInfo(&targetTree, fileName);
    try std.testing.expect(targetInfo != null);
    const contents = try contentsOf(allocator, fileName);
    defer allocator.free(contents);
    const targetContents = (try target.storage.storage().read(allocator, io, memory.log, fileName)).?;
    defer allocator.free(targetContents);
    try std.testing.expectEqualStrings(contents, targetContents);
}
