const std = @import("std");

//
// Reads a committed fixture file (tests run with the package directory as cwd).
//
pub fn readFixture(allocator: std.mem.Allocator, fileName: []const u8) ![]u8 {
    const fixturePath = try std.fs.path.join(allocator, &.{ "encryption-zig", "src", "test", "fixtures", fileName });
    defer allocator.free(fixturePath);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, fixturePath, allocator, .unlimited);
}

//
// Creates the deterministic plaintext used by the fixtures: byte i is (i * 31 + 7) mod 256.
//
pub fn makePlaintext(allocator: std.mem.Allocator, size: usize) ![]u8 {
    const buffer = try allocator.alloc(u8, size);
    for (buffer, 0..) |*byte, index| {
        byte.* = @truncate(index *% 31 +% 7);
    }
    return buffer;
}

//
// Reads everything from a reader into memory.
//
pub fn readAll(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    return reader.allocRemaining(allocator, .unlimited);
}
