//
// In-place encrypt: copy every file from read storage to write storage (same logical path),
// then save the merkle tree.
// Uses walkDirectory so that all files (including .db/bson/*) are transformed.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const storage_zig = @import("storage-zig");
const encryption = @import("encryption-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const api = @import("api-zig");
const tree = @import("tree.zig");
const retry_operations = @import("retry-operations.zig");
const errors = utils.errors;
const retry = utils.retry.retry;
const batchGenerator = utils.batch_generator.batchGenerator;
const IStorage = storage_zig.storage.IStorage;
const walk_directory = storage_zig.walk_directory;
const walkDirectory = walk_directory.walkDirectory;
const DirectoryWalker = walk_directory.DirectoryWalker;
const readEncryptionHeader = storage_zig.read_encryption_header.readEncryptionHeader;
const PublicKey = encryption.node_crypto.PublicKey;
const hashPublicKey = encryption.key_utils.hashPublicKey;
const merkle_tree = merkle_tree_zig.merkle_tree;
const IMerkleTree = merkle_tree.IMerkleTree;
const getItemInfo = merkle_tree.getItemInfo;
const updateItem = merkle_tree.updateItem;
const LARGE_FILE_TIMEOUT = api.constants.LARGE_FILE_TIMEOUT;

//
// Callback invoked periodically during encrypt to report progress.
//
pub const IEncryptProgress = struct {
    // The state of the callback, passed to function.
    context: ?*anyopaque,

    // The callback function.
    function: *const fn (context: ?*anyopaque, log: ILog, message: []const u8) void,

    //
    // Invokes the callback.
    //
    pub fn call(self: IEncryptProgress, log: ILog, message: []const u8) void {
        self.function(self.context, log, message);
    }
};

//
// Result returned by encrypt with counts of files processed.
//
pub const IEncryptResult = struct {
    // The number of files that were encrypted.
    encrypted: u64,

    // The number of files skipped because they were already encrypted with the key.
    skipped: u64,
};

//
// Encrypts a single file from readStorage and writes it to writeStorage.
// Skips files already encrypted with the given publicKeyHash.
// Updates the merkle tree entry for non-.db/ files with the new storage metadata.
//
//
// Returns true if the file was encrypted, false if it was skipped (already encrypted with the given key).
//
pub fn encryptFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    fileName: []const u8,
    readStorage: IStorage,
    writeStorage: IStorage,
    rawReadStorage: IStorage,
    publicKeyHash: []const u8,
    merkleTree: *IMerkleTree,
) !bool {
    var srcInfoOperation: retry_operations.InfoOperation("() => readStorage.info(fileName)") = .{
        .storage = readStorage,
        .fileName = fileName,
    };
    const srcFileInfo = try retry(allocator, io, log, &srcInfoOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Source file \"{s}\" does not exist.", .{fileName});
    };
    // The store allocated the content type for the caller, which this function frees on return.
    defer srcFileInfo.deinit(allocator);

    const header = try readEncryptionHeader(allocator, io, log, rawReadStorage, fileName);
    const shouldEncrypt = header == null or !std.mem.eql(u8, header.?, publicKeyHash);
    if (shouldEncrypt) {
        const encryptLog = try std.fmt.allocPrint(allocator, "Encrypting {s}", .{fileName});
        defer allocator.free(encryptLog);
        log.verbose(encryptLog);

        var copyOperation: retry_operations.CopyStreamOperation("async () => {\n      await writeStorage.writeStream(fileName, srcFileInfo.contentType, await readStorage.readStream(fileName));\n    }") = .{
            .sourceStorage = readStorage,
            .destStorage = writeStorage,
            .fileName = fileName,
            .contentType = srcFileInfo.contentType,
        };
        try retry(allocator, io, log, &copyOperation, 3, 1_000, 2, LARGE_FILE_TIMEOUT, null);

        if (!std.mem.startsWith(u8, fileName, ".db/")) {
            const existing = try getItemInfo(merkleTree, fileName);
            if (existing) |existingInfo| {
                var updatedInfoOperation: retry_operations.InfoOperation("() => writeStorage.info(fileName)") = .{
                    .storage = writeStorage,
                    .fileName = fileName,
                };
                const updatedInfo = try retry(allocator, io, log, &updatedInfoOperation, 3, 1_000, 2, 30_000, null) orelse {
                    return errors.throwError("Written file \"{s}\" has no info.", .{fileName});
                };
                // The store allocated the content type for the caller, which this function frees on return.
                defer updatedInfo.deinit(allocator);

                _ = try updateItem(allocator, merkleTree, .{
                    .name = fileName,
                    .hash = existingInfo.hash,
                    .length = updatedInfo.length,
                    .lastModified = updatedInfo.lastModified,
                });
            }
        }

        return true;
    }
    else {
        const skippedLog = try std.fmt.allocPrint(allocator, "Already encrypted {s}", .{fileName});
        defer allocator.free(skippedLog);
        log.verbose(skippedLog);
        return false;
    }
}

//
// Yields file names from readStorage that should be encrypted, skipping metadata and config files
// that are either handled separately or not encrypted at all.
// An iterator: call `next` for each file name.
//
pub const EncryptableFilesIterator = struct {
    // The walk of the whole storage.
    walker: DirectoryWalker,

    //
    // Returns the next file to encrypt, or null when the walk is done.
    //
    pub fn next(self: *EncryptableFilesIterator, log: ILog) !?[]const u8 {
        while (try self.walker.next(log)) |file| {
            const fileName = file.fileName;
            if (!std.mem.eql(u8, fileName, ".db/files.dat") and !std.mem.eql(u8, fileName, ".db/encryption.pub") and !std.mem.eql(u8, fileName, ".db/config.json") and !std.mem.eql(u8, fileName, "README.md")) {
                return fileName;
            }
            // A skipped file's path was made for this caller and would otherwise be leaked.
            self.walker.allocator.free(fileName);
        }
        return null;
    }
};

//
// Yields file names from readStorage that should be encrypted, skipping metadata and config files
// that are either handled separately or not encrypted at all.
//
pub fn encryptableFiles(allocator: std.mem.Allocator, io: std.Io, readStorage: IStorage) !EncryptableFilesIterator {
    return .{
        .walker = try walkDirectory(allocator, io, readStorage, "", &.{}),
    };
}

//
// Encrypts the database in place: reads each file from readStorage, writes it encrypted
// to writeStorage (same path). Can be run on an already encrypted database to re-encrypt
// with a new key. Use readStorage = plain, writeStorage = encrypted for plain→encrypted;
// or both encrypted for re-encrypt with a new key. The caller must only store the new
// public key in .db/encryption.pub after the entire database has been re-encrypted.
// Files already encrypted with this key are skipped.
// rawReadStorage is the raw storage (no decryption layer) used to peek encryption headers; pass the same path as readStorage.
//
pub fn encrypt(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    readStorage: IStorage,
    writeStorage: IStorage,
    progressCallback: IEncryptProgress,
    encryptionPublicKey: *const PublicKey,
    rawReadStorage: IStorage,
) !IEncryptResult {
    var loadOperation: retry_operations.LoadMerkleTreeOperation("() => loadMerkleTree(readStorage)") = .{
        .storage = readStorage,
    };
    var merkleTree = try retry(allocator, io, log, &loadOperation, 3, 1_000, 2, 30_000, null) orelse {
        return errors.throwError("Failed to load merkle tree from database.", .{});
    };
    defer merkleTree.deinit(allocator);

    const publicKeyHash = try hashPublicKey(allocator, encryptionPublicKey);

    var encrypted: u64 = 0;
    var skipped: u64 = 0;
    const BATCH_SIZE = 10;

    var files = try encryptableFiles(allocator, io, readStorage);
    defer files.walker.deinit();
    var batches = batchGenerator([]const u8, allocator, &files, BATCH_SIZE);
    while (try batches.next(log)) |batch| {
        defer {
            for (batch) |fileName| {
                allocator.free(fileName);
            }
            allocator.free(batch);
        }
        // The files of a batch are encrypted one after another, on the task's own thread.
        for (batch) |fileName| {
            // One file's work lives here and is freed before the next file, so a batch never accumulates it.
            // TODO: This arena is hiding an S3 leak: storage.info and readEncryptionHeader never free their request call,
            // and this is what frees it per file. It cannot be removed until that ownership is fixed.
            // See docs/s3-call-ownership-problem.md.
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            if (try encryptFile(arena.allocator(), io, log, fileName, readStorage, writeStorage, rawReadStorage, &publicKeyHash, &merkleTree)) {
                encrypted += 1;
            }
            else {
                skipped += 1;
            }
        }
        const progressMessage = try std.fmt.allocPrint(allocator, "Encrypted {d} files, skipped {d} already encrypted", .{ encrypted, skipped });
        defer allocator.free(progressMessage);
        progressCallback.call(log, progressMessage);
    }

    var saveOperation: retry_operations.SaveMerkleTreeOperation("() => saveMerkleTree(merkleTree, writeStorage)") = .{
        .merkleTree = &merkleTree,
        .storage = writeStorage,
    };
    try retry(allocator, io, log, &saveOperation, 3, 1_000, 2, 30_000, null);
    const finalProgressMessage = try std.fmt.allocPrint(allocator, "Encrypted {d} files, skipped {d} already encrypted, saved merkle tree", .{ encrypted, skipped });
    defer allocator.free(finalProgressMessage);
    progressCallback.call(log, finalProgressMessage);
    return .{
        .encrypted = encrypted,
        .skipped = skipped,
    };
}
