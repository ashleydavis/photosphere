const std = @import("std");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const database_cache_dir = node_api.database_cache_dir;
const getDatabaseCacheDir = database_cache_dir.getDatabaseCacheDir;
const getImportRecordPath = database_cache_dir.getImportRecordPath;
const path = node_utils.path;

test "sits inside the database cache directory, beside everything else this machine works out about a database" {
    const allocator = std.testing.allocator;
    // The record is not in the database. It is one more thing the machine knows about it, so it
    // goes where the hash cache goes.
    const cacheDir = try getDatabaseCacheDir(allocator, "/photos/one");
    defer allocator.free(cacheDir);
    const recordPath = try getImportRecordPath(allocator, "/photos/one");
    defer allocator.free(recordPath);
    try std.testing.expectEqualStrings(cacheDir, path.dirname(recordPath));
}

test "names the record apart from anything else in that directory" {
    const allocator = std.testing.allocator;
    const recordPath = try getImportRecordPath(allocator, "/photos/one");
    defer allocator.free(recordPath);
    try std.testing.expectEqualStrings("imports.dat", path.basename(recordPath));
}

test "gives two databases two different records" {
    const allocator = std.testing.allocator;
    // Importing into one database must not show up as an import into another: each is this
    // machine's account of what it put into that database and nothing else.
    const first = try getImportRecordPath(allocator, "/photos/one");
    defer allocator.free(first);
    const second = try getImportRecordPath(allocator, "/photos/two");
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
}

test "gives the same database the same record every time" {
    const allocator = std.testing.allocator;
    // The record has to be found again on the next run, or a restart would lose the history.
    const first = try getImportRecordPath(allocator, "/photos/one");
    defer allocator.free(first);
    const second = try getImportRecordPath(allocator, "/photos/one");
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "makes a path out of a database path that could never be one" {
    const allocator = std.testing.allocator;
    // An S3 database path has colons and slashes in it, which cannot be pasted into a directory
    // name on any platform, and an S3 database is exactly the case this move was made for.
    const cacheDir = try getDatabaseCacheDir(allocator, "s3:my-bucket:/photos/db");
    defer allocator.free(cacheDir);
    const name = path.basename(cacheDir);
    try std.testing.expect(name.len > 0);
    for (name) |character| {
        try std.testing.expect(std.ascii.isDigit(character) or (character >= 'a' and character <= 'f'));
    }
}
