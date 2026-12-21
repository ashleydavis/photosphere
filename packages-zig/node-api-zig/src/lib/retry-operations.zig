//
// The operations that several files pass to retry. utils-zig's retry takes an operation value with a
// `run(self, allocator, io, log)` method, so each operation is defined here.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const storage_zig = @import("storage-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const hash = @import("hash.zig");
const tree = @import("tree.zig");
const IStorage = storage_zig.storage.IStorage;
const IFileInfo = storage_zig.storage.IFileInfo;
const IListInfoResult = storage_zig.storage.IListInfoResult;
const IMerkleTree = merkle_tree_zig.merkle_tree.IMerkleTree;
const Sha256 = std.crypto.hash.sha2.Sha256;

//
// Gets the info of a file in a storage.
//
pub fn InfoOperation() type {
    return struct {
        // The storage holding the file.
        storage: IStorage,

        // The file to get information about.
        fileName: []const u8,

        //
        // Gets the file information.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !?IFileInfo {
            return self.storage.info(allocator, io, self.fileName);
        }
    };
}

//
// Lists one page of file info from a storage.
//
pub fn ListInfoOperation() type {
    return struct {
        // The storage to list.
        storage: IStorage,

        // The continuation token from the previous page, or null for the first page.
        next: ?[]const u8,

        //
        // Lists one page.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !IListInfoResult {
            return self.storage.listInfo(allocator, io, "", 1000, self.next);
        }
    };
}

//
// Hashes a file by streaming it from a storage.
//
pub fn ComputeStorageHashOperation() type {
    return struct {
        // The storage to read the file from.
        storage: IStorage,

        // The file to hash.
        fileName: []const u8,

        //
        // Streams the file from storage and hashes it.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) ![Sha256.digest_length]u8 {
            const readStream = try self.storage.readStream(allocator, io, log, self.fileName);
            defer readStream.destroy(allocator, io);
            return hash.computeHash(readStream.reader());
        }
    };
}

//
// Copies a file from one storage to another by streaming it.
//
pub fn CopyStreamOperation() type {
    return struct {
        // The storage to copy the file from.
        sourceStorage: IStorage,

        // The storage to copy the file to.
        destStorage: IStorage,

        // The file to copy (the same path in both storages).
        fileName: []const u8,

        // The content type passed to writeStream.
        contentType: ?[]const u8,

        //
        // Streams the file from the source storage to the destination storage.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
            const readStream = try self.sourceStorage.readStream(allocator, io, log, self.fileName);
            defer readStream.destroy(allocator, io);
            try self.destStorage.writeStream(allocator, io, self.fileName, self.contentType, readStream.reader(), null);
        }
    };
}

//
// Loads the merkle tree from a storage.
//
pub fn LoadMerkleTreeOperation() type {
    return struct {
        // The database storage.
        storage: IStorage,

        //
        // Loads the files tree.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !?IMerkleTree {
            return tree.loadMerkleTree(allocator, io, log, self.storage);
        }
    };
}

//
// Saves a merkle tree to a storage.
//
pub fn SaveMerkleTreeOperation() type {
    return struct {
        // The tree to save.
        merkleTree: *IMerkleTree,

        // The database storage.
        storage: IStorage,

        //
        // Saves the files tree.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, log: ILog) !void {
            return tree.saveMerkleTree(allocator, io, log, self.merkleTree, self.storage);
        }
    };
}

//
// Deletes a file from a storage.
//
pub fn DeleteFileOperation() type {
    return struct {
        // The storage to delete from.
        storage: IStorage,

        // The file to delete.
        filePath: []const u8,

        //
        // Deletes the file.
        //
        pub fn run(self: *@This(), allocator: std.mem.Allocator, io: std.Io, _: ILog) !void {
            try self.storage.deleteFile(allocator, io, self.filePath);
        }
    };
}
