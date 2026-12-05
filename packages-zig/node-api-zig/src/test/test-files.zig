const std = @import("std");
const storage_zig = @import("storage-zig");
const IStorage = storage_zig.storage.IStorage;

//
// Reading, writing and checking files, and opening storage on a directory, for the tests.
//

//
// Opens storage on a directory (the storage `createStorage(directory)` returns for a local path). The result owns the
// storage objects and the strings it made, so the caller frees it with `deinit` when it is done with the storage.
//
pub fn directoryStorage(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) !storage_zig.storage_factory.ICreateStorageResult {
    return storage_zig.storage_factory.createStorage(allocator, io, "", directory, null, null);
}

//
// Writes a file (creating its directory).
//
pub fn writeFile(io: std.Io, filePath: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(filePath)) |dirPath| {
        try cwd.createDirPath(io, dirPath);
    }
    try cwd.writeFile(io, .{ .sub_path = filePath, .data = data });
}

//
// Reads a file.
//
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, filePath: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
}

//
// Returns true when a file exists.
//
pub fn fileExists(io: std.Io, filePath: []const u8) bool {
    std.Io.Dir.cwd().access(io, filePath, .{}) catch {
        return false;
    };
    return true;
}
