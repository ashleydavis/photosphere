//
// Tests for zip-file-reader.zig: each writes a zip to a folder of its own and reads it back from the disk.
//

const std = @import("std");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const zip_fixture = @import("zip-fixture.zig");
const zip_file_reader = node_api.zip_file_reader;
const ZipFileReader = zip_file_reader.ZipFileReader;
const copyZipMember = zip_file_reader.copyZipMember;
const buildZip = zip_fixture.buildZip;
const path = node_utils.path;
const errors = utils.errors;

//
// The size of the record that ends the zips the fixture builds, which have no comment.
//
const END_RECORD_SIZE = 22;

//
// The state each test starts from.
//
const ReaderTest = struct {
    // The directory of the test.
    tempDir: []const u8,

    // The zip the test reads.
    zipPath: []const u8,

    // Where files are copied to.
    outputPath: []const u8,

    //
    // Makes the directory.
    //
    fn init(self: *ReaderTest) !void {
        const allocator = std.testing.allocator;
        self.tempDir = try temp_dirs.makeTempDir(allocator, std.testing.io, "zip-file-reader");
        self.zipPath = try path.join(allocator, &.{ self.tempDir, "photos.zip" });
        self.outputPath = try path.join(allocator, &.{ self.tempDir, "output.jpg" });
    }

    //
    // Removes the directory.
    //
    fn deinit(self: *ReaderTest) void {
        const allocator = std.testing.allocator;
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        allocator.free(self.tempDir);
        allocator.free(self.zipPath);
        allocator.free(self.outputPath);
    }

    //
    // Writes the zip, copies every file out of it and checks the names and the contents.
    //
    fn expectFiles(self: *ReaderTest, zipData: []const u8, expected: []const zip_fixture.IZipEntry) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        try test_files.writeFile(io, self.zipPath, zipData);
        var reader = try ZipFileReader.open(allocator, io, self.zipPath);
        defer {
            reader.closeFile(io);
            reader.deinit(allocator);
        }
        for (expected) |entry| {
            const member = (try reader.next(allocator, io)).?;
            defer allocator.free(member.name);
            try std.testing.expectEqualStrings(entry.name, member.name);
            // Closing between files must make no difference to the listing.
            reader.closeFile(io);
            try copyZipMember(allocator, io, self.zipPath, member.content, self.outputPath);
            const contents = try test_files.readFile(allocator, io, self.outputPath);
            defer allocator.free(contents);
            try std.testing.expectEqualSlices(u8, entry.data, contents);
        }
        try std.testing.expect(try reader.next(allocator, io) == null);
    }

    //
    // Writes the zip and checks that its first file is refused with the message, leaving no output behind.
    //
    fn expectCopyFails(self: *ReaderTest, zipData: []const u8, message: []const u8) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        try test_files.writeFile(io, self.zipPath, zipData);
        var reader = try ZipFileReader.open(allocator, io, self.zipPath);
        defer {
            reader.closeFile(io);
            reader.deinit(allocator);
        }
        const member = (try reader.next(allocator, io)).?;
        defer allocator.free(member.name);

        try std.testing.expectError(error.Thrown, copyZipMember(allocator, io, self.zipPath, member.content, self.outputPath));
        try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), message) != null);
        try std.testing.expect(!test_files.fileExists(io, self.outputPath));
    }

    //
    // Writes the data and checks that opening it as a zip fails with the message.
    //
    fn expectOpenFails(self: *ReaderTest, data: []const u8, message: []const u8) !void {
        const io = std.testing.io;
        try test_files.writeFile(io, self.zipPath, data);
        try std.testing.expectError(error.Thrown, ZipFileReader.open(std.testing.allocator, io, self.zipPath));
        try std.testing.expect(std.mem.indexOf(u8, errors.lastErrorMessage(), message) != null);
    }
};

//
// Builds a zip of one file whose stored bytes are the given ones, compressed with the given method, by changing the
// headers of a zip the fixture built.
//
fn buildCompressedZip(storedBytes: []const u8, original: []const u8, method: u16) ![]u8 {
    const zipData = try buildZip(std.testing.allocator, &.{.{
        .name = "a.jpg",
        .data = storedBytes,
    }});
    const crc = std.hash.Crc32.hash(original);
    // The method, checksum and uncompressed size sit at 8, 14 and 22 in the local header, and 2 further on in the
    // directory's.
    const directoryOffset = std.mem.lastIndexOf(u8, zipData, "PK\x01\x02").?;
    for ([_]usize{ 0, directoryOffset + 2 }) |headerOffset| {
        std.mem.writeInt(u16, zipData[headerOffset + 8 ..][0..2], method, .little);
        std.mem.writeInt(u32, zipData[headerOffset + 14 ..][0..4], crc, .little);
        std.mem.writeInt(u32, zipData[headerOffset + 22 ..][0..4], @intCast(original.len), .little);
    }
    return zipData;
}

//
// The longest text used by the deflate tests, as one DEFLATE block that stores its bytes: the marker of a last stored
// block, the length and its complement, then the bytes.
//
const DEFLATED_HELLO = "\x01\x05\x00\xfa\xffhello";

test "lists and copies out the files of a zip, passing over folders" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const entries = [_]zip_fixture.IZipEntry{
        .{
            .name = "a.jpg",
            .data = "first",
        },
        .{
            .name = "trip/b.jpg",
            .data = "second",
        },
        .{
            .name = "empty.jpg",
        },
    };
    const zipData = try buildZip(std.testing.allocator, &entries);
    defer std.testing.allocator.free(zipData);

    try context.expectFiles(zipData, &entries);
}

//
// A file several times the size of the buffer it is copied through must come out whole and in order.
//
test "copies out a file larger than the copy buffer" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const contents = try allocator.alloc(u8, 1_500_000);
    defer allocator.free(contents);
    for (contents, 0..) |*byte, index| {
        byte.* = @truncate(index *% 2654435761 >> 13);
    }
    const entries = [_]zip_fixture.IZipEntry{.{
        .name = "video.mp4",
        .data = contents,
    }};
    const zipData = try buildZip(allocator, &entries);
    defer allocator.free(zipData);

    try context.expectFiles(zipData, &entries);
}

test "decompresses a deflated file" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const zipData = try buildCompressedZip(DEFLATED_HELLO, "hello", 8);
    defer std.testing.allocator.free(zipData);

    try context.expectFiles(zipData, &.{.{
        .name = "a.jpg",
        .data = "hello",
    }});
}

//
// A self-extracting zip has a program in front of it, which none of the positions inside the zip count.
//
test "reads a zip with other data in front of it" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const entries = [_]zip_fixture.IZipEntry{.{
        .name = "a.jpg",
        .data = "first",
    }};
    const zipData = try buildZip(allocator, &entries);
    defer allocator.free(zipData);
    const prepended = try std.mem.concat(allocator, u8, &.{ "a program that unpacks the zip", zipData });
    defer allocator.free(prepended);

    try context.expectFiles(prepended, &entries);
}

//
// A zip64 zip holds the real numbers in a record of its own, with the end record's fields filled with ones.
//
test "reads a zip64 zip" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const entries = [_]zip_fixture.IZipEntry{
        .{
            .name = "a.jpg",
            .data = "first",
        },
        .{
            .name = "b.jpg",
            .data = "second",
        },
    };
    const zipData = try buildZip(allocator, &entries);
    defer allocator.free(zipData);
    const endRecord = zipData[zipData.len - END_RECORD_SIZE ..];

    var zip64Record: [56]u8 = @splat(0);
    @memcpy(zip64Record[0..4], "PK\x06\x06");
    std.mem.writeInt(u64, zip64Record[4..12], 44, .little);
    std.mem.writeInt(u64, zip64Record[24..32], entries.len, .little);
    std.mem.writeInt(u64, zip64Record[32..40], entries.len, .little);
    std.mem.writeInt(u64, zip64Record[40..48], std.mem.readInt(u32, endRecord[12..16], .little), .little);
    std.mem.writeInt(u64, zip64Record[48..56], std.mem.readInt(u32, endRecord[16..20], .little), .little);
    var locator: [20]u8 = @splat(0);
    @memcpy(locator[0..4], "PK\x06\x07");
    std.mem.writeInt(u64, locator[8..16], zipData.len - END_RECORD_SIZE, .little);
    @memset(endRecord[8..20], 0xff);
    const zip64Data = try std.mem.concat(allocator, u8, &.{ zipData[0 .. zipData.len - END_RECORD_SIZE], &zip64Record, &locator, endRecord });
    defer allocator.free(zip64Data);

    try context.expectFiles(zip64Data, &entries);
}

test "refuses a file that is not a zip, and a zip64 zip without its records" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    try context.expectOpenFails("This is not a zip file", "not a zip");
    try context.expectOpenFails("", "not a zip");

    const zipData = try buildZip(allocator, &.{.{
        .name = "a.jpg",
        .data = "a photo long enough to leave room for the records in front of the end of the zip",
    }});
    defer allocator.free(zipData);
    @memset(zipData[zipData.len - END_RECORD_SIZE ..][8..20], 0xff);
    try context.expectOpenFails(zipData, "zip64 records are missing");
}

test "refuses a zip whose start is missing" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const zipData = try buildZip(std.testing.allocator, &.{.{
        .name = "a.jpg",
        .data = "first",
    }});
    defer std.testing.allocator.free(zipData);

    try context.expectOpenFails(zipData[10..], "part of it is missing");
}

test "refuses a zip that lists more files than it holds" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const zipData = try buildZip(allocator, &.{.{
        .name = "a.jpg",
        .data = "first",
    }});
    defer allocator.free(zipData);
    std.mem.writeInt(u16, zipData[zipData.len - END_RECORD_SIZE ..][10..12], 2, .little);
    try test_files.writeFile(io, context.zipPath, zipData);
    var reader = try ZipFileReader.open(allocator, io, context.zipPath);
    defer {
        reader.closeFile(io);
        reader.deinit(allocator);
    }

    const member = (try reader.next(allocator, io)).?;
    allocator.free(member.name);
    try std.testing.expectError(error.Thrown, reader.next(allocator, io));
}

test "refuses a file that does not match its checksum" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const zipData = try buildZip(std.testing.allocator, &.{.{
        .name = "a.jpg",
        .data = "first",
    }});
    defer std.testing.allocator.free(zipData);
    zipData[std.mem.indexOf(u8, zipData, "first").?] = 'F';

    try context.expectCopyFails(zipData, "checksum");
}

test "refuses a deflated file that is damaged, cut short, or a different size from the one listed" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const allocator = std.testing.allocator;

    const damaged = try buildCompressedZip("\x01\x05\x00\x00\x00hello", "hello", 8);
    defer allocator.free(damaged);
    try context.expectCopyFails(damaged, "could not be decompressed");

    const cutShort = try buildCompressedZip(DEFLATED_HELLO[0..7], "hello", 8);
    defer allocator.free(cutShort);
    try context.expectCopyFails(cutShort, "could not be decompressed");

    const larger = try buildCompressedZip(DEFLATED_HELLO, "hell", 8);
    defer allocator.free(larger);
    try context.expectCopyFails(larger, "larger than");

    const smaller = try buildCompressedZip(DEFLATED_HELLO, "hello there", 8);
    defer allocator.free(smaller);
    try context.expectCopyFails(smaller, "holds 5 bytes, not the 11");
}

test "refuses a file compressed with a method that is not supported" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    // 12 is bzip2.
    const zipData = try buildCompressedZip("hello", "hello", 12);
    defer std.testing.allocator.free(zipData);

    try context.expectCopyFails(zipData, "not supported");
}

//
// Opens the zip, lists it and copies its file out, for the allocation failure test.
//
fn readWholeZip(allocator: std.mem.Allocator, zipPath: []const u8, outputPath: []const u8) !void {
    const io = std.testing.io;
    var reader = try ZipFileReader.open(allocator, io, zipPath);
    defer {
        reader.closeFile(io);
        reader.deinit(allocator);
    }
    while (try reader.next(allocator, io)) |member| {
        defer allocator.free(member.name);
        try copyZipMember(allocator, io, zipPath, member.content, outputPath);
    }
}

test "running out of memory at any point leaks nothing" {
    var context: ReaderTest = undefined;
    try context.init();
    defer context.deinit();
    const zipData = try buildCompressedZip(DEFLATED_HELLO, "hello", 8);
    defer std.testing.allocator.free(zipData);
    try test_files.writeFile(std.testing.io, context.zipPath, zipData);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, readWholeZip, .{ context.zipPath, context.outputPath });
}
