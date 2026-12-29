//
// Reads a zip in place: lists the files in it one at a time, and copies a single file out of it.
//
// Only the zip's directory and the piece being copied are ever in memory, so a zip of any size can
// be imported one file at a time without unpacking the whole of it first.
//

const std = @import("std");
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const zip_entry = @import("third-party/jszip/zipEntry.zig");
const data_reader = @import("third-party/jszip/reader/DataReader.zig");
const jszip_utils = @import("third-party/jszip/utils.zig");
const signature = @import("third-party/jszip/signature.zig");
const errors = utils.errors;
const zlib = serialization_zig.zlib;
const ZipEntry = zip_entry.ZipEntry;
const DataReader = data_reader.DataReader;

//
// The size of the end of central directory record without its comment, from the zip specification.
//
const END_RECORD_SIZE = 22;

//
// The size of the zip64 locator that sits directly before the end record, from the zip specification.
//
const ZIP64_LOCATOR_SIZE = 20;

//
// The size of the zip64 end record without its optional extra data, from the zip specification.
//
const ZIP64_END_RECORD_SIZE = 56;

//
// The size of the header before each file's name and content, from the zip specification.
//
const LOCAL_HEADER_SIZE = 30;

//
// The longest comment a zip can end with, because its length is stored in two bytes. The end record
// is found by searching this far back from the end of the file.
//
const COMMENT_SIZE_MAX = std.math.maxInt(u16);

//
// How much is read, and how much is written, at a time when a file is copied out of a zip. Large
// enough that a video takes few system calls, small enough to cost nothing beside a photo.
//
const COPY_BUFFER_SIZE = 256 * 1024;

//
// How a file is stored in a zip.
//
pub const ZipCompression = enum {
    // The content is held as it is.
    stored,

    // The content is compressed with DEFLATE.
    deflated,

    // The content is compressed some other way, which is reported when the file is copied out, so the
    // other files of the zip can still be imported.
    unsupported,
};

//
// Where a file's content is in a zip and what it has to come out as.
//
pub const ZipMemberContent = struct {
    // Where the content starts in the zip, in bytes.
    offset: u64,

    // How many bytes the content takes up in the zip.
    compressedSize: u64,

    // How many bytes the file holds once it is copied out.
    size: u64,

    // The checksum of the file once it is copied out.
    crc32: u32,

    // How the content is stored.
    compression: ZipCompression,
};

//
// One file in a zip.
//
pub const ZipMember = struct {
    // The path of the file inside the zip. The caller of next owns it.
    name: []const u8,

    // The modified date the zip records for the file (milliseconds since the epoch).
    date: i64,

    // Where the content is, for copyZipMember.
    content: ZipMemberContent,
};

//
// Fills the buffer from the given position in the file, or fails when the file ends first.
//
fn readExactly(io: std.Io, file: std.Io.File, buffer: []u8, offset: u64) !void {
    const count = try file.readPositionalAll(io, buffer, offset);
    if (count != buffer.len) {
        return errors.throwError("The zip ends at byte {d}, before the {d} bytes expected at byte {d}.", .{ offset + count, buffer.len, offset });
    }
}

//
// Converts a number read from a zip to an unsigned one, or fails when a corrupt zip holds one too large.
//
fn unsigned(value: i64) !u64 {
    return std.math.cast(u64, value) orelse errors.throwError("The zip is corrupt: it holds the impossible size or position {d}.", .{value});
}

//
// Where the directory of a zip is.
//
const DirectoryLocation = struct {
    // Where the directory starts in the file.
    offset: u64,

    // The size of the directory in bytes.
    size: u64,

    // How many files and folders the directory says it lists.
    entryCount: u64,

    // How many bytes come before the zip in the file, which every position in the directory leaves out. Not
    // zero for a self-extracting zip.
    prependedSize: u64,

    // Whether the zip uses the zip64 format.
    isZip64: bool,
};

//
// Finds the directory of a zip from the record at the end of the file.
//
fn findDirectory(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, fileSize: u64) !DirectoryLocation {
    const tail = try allocator.alloc(u8, @intCast(@min(fileSize, END_RECORD_SIZE + COMMENT_SIZE_MAX)));
    defer allocator.free(tail);

    const tailOffset = fileSize - tail.len;
    try readExactly(io, file, tail, tailOffset);
    const recordIndex = std.mem.lastIndexOf(u8, tail, signature.CENTRAL_DIRECTORY_END) orelse {
        return errors.throwError("It is not a zip, or the end of it is missing.", .{});
    };
    if (tail.len - recordIndex < END_RECORD_SIZE) {
        return errors.throwError("The zip is corrupt: its end record is cut short.", .{});
    }

    const recordOffset = tailOffset + recordIndex;
    var record = DataReader.init(tail[recordIndex..]);
    // The signature, then the disk numbers and the entry count of this disk, which matter only to a zip split
    // over several disks.
    try record.skip(10);
    var entryCount = try record.readInt(2);
    var directorySize = try record.readInt(4);
    var directoryOffset = try record.readInt(4);
    var directoryEnd = recordOffset;

    const isZip64 = entryCount == jszip_utils.MAX_VALUE_16BITS or directorySize == jszip_utils.MAX_VALUE_32BITS or directoryOffset == jszip_utils.MAX_VALUE_32BITS;
    if (isZip64) {
        if (recordOffset < ZIP64_LOCATOR_SIZE + ZIP64_END_RECORD_SIZE) {
            return errors.throwError("The zip is corrupt: its zip64 records are missing.", .{});
        }

        // The zip64 record is directly before its locator. The position the locator holds leaves out anything
        // before the zip, so it is not used.
        var records: [ZIP64_END_RECORD_SIZE + ZIP64_LOCATOR_SIZE]u8 = undefined;
        directoryEnd = recordOffset - records.len;
        try readExactly(io, file, &records, directoryEnd);
        const hasRecord = std.mem.startsWith(u8, &records, signature.ZIP64_CENTRAL_DIRECTORY_END);
        const hasLocator = std.mem.startsWith(u8, records[ZIP64_END_RECORD_SIZE..], signature.ZIP64_CENTRAL_DIRECTORY_LOCATOR);
        if (!hasRecord or !hasLocator) {
            return errors.throwError("The zip is corrupt: its zip64 records are missing.", .{});
        }
        var zip64Record = DataReader.init(&records);
        try zip64Record.skip(32);
        entryCount = try zip64Record.readInt(8);
        directorySize = try zip64Record.readInt(8);
        directoryOffset = try zip64Record.readInt(8);
    }

    const size = try unsigned(directorySize);
    const offset = try unsigned(directoryOffset);
    if (size > directoryEnd or offset > directoryEnd - size) {
        return errors.throwError("The zip is corrupt: part of it is missing.", .{});
    }
    return .{
        .offset = directoryEnd - size,
        .size = size,
        .entryCount = try unsigned(entryCount),
        .prependedSize = directoryEnd - size - offset,
        .isZip64 = isZip64,
    };
}

//
// Lists the files in a zip one at a time.
//
pub const ZipFileReader = struct {
    // The path of the zip, borrowed from the caller of open.
    zipPath: []const u8,

    // The zip, while it is open. It is closed between uses with closeFile and opened again by next, so a
    // listing that is put aside part way holds no open file.
    file: ?std.Io.File,

    // The size of the zip in bytes.
    fileSize: u64,

    // The bytes of the zip's directory.
    directory: []const u8,

    // Reads the directory, one entry for each call to next.
    directoryReader: DataReader,

    // Where the directory is and how many entries it lists.
    location: DirectoryLocation,

    // How many entries have been read.
    entriesRead: u64,

    //
    // Opens the zip and reads its directory. The caller frees it with closeFile and then deinit.
    //
    pub fn open(allocator: std.mem.Allocator, io: std.Io, zipPath: []const u8) !ZipFileReader {
        const file = try std.Io.Dir.cwd().openFile(io, zipPath, .{});
        errdefer file.close(io);

        const fileSize = (try file.stat(io)).size;
        const location = try findDirectory(allocator, io, file, fileSize);
        const directory = try allocator.alloc(u8, std.math.cast(usize, location.size) orelse return error.OutOfMemory);
        errdefer allocator.free(directory);

        try readExactly(io, file, directory, location.offset);
        return .{
            .zipPath = zipPath,
            .file = file,
            .fileSize = fileSize,
            .directory = directory,
            .directoryReader = DataReader.init(directory),
            .location = location,
            .entriesRead = 0,
        };
    }

    //
    // Closes the zip until next needs it again.
    //
    pub fn closeFile(self: *ZipFileReader, io: std.Io) void {
        if (self.file) |file| {
            file.close(io);
            self.file = null;
        }
    }

    //
    // Frees the directory. The zip must have been closed first.
    //
    pub fn deinit(self: *ZipFileReader, allocator: std.mem.Allocator) void {
        std.debug.assert(self.file == null);
        allocator.free(self.directory);
    }

    //
    // Returns the next file in the zip, or null when there are no more. Folders are passed over. The
    // caller frees the name.
    //
    pub fn next(self: *ZipFileReader, allocator: std.mem.Allocator, io: std.Io) !?ZipMember {
        while (self.entriesRead < self.location.entryCount) {
            const isEntry = self.directoryReader.length - self.directoryReader.index >= 4 and try self.directoryReader.readAndCheckSignature(signature.CENTRAL_FILE_HEADER);
            if (!isEntry) {
                return errors.throwError("The zip is corrupt: it lists {d} entries but holds {d}.", .{ self.location.entryCount, self.entriesRead });
            }
            self.entriesRead += 1;

            var entry: ZipEntry = .{
                .allocator = allocator,
                .zip64 = self.location.isZip64,
            };
            defer entry.deinit();

            try entry.readCentralPart(&self.directoryReader);
            if (try self.readMember(allocator, io, &entry)) |member| {
                return member;
            }
        }
        return null;
    }

    //
    // Completes an entry of the directory from the header in front of its content, which is where the name is
    // taken from: some Windows programs write backslashes in the directory's copy of the name. Returns null
    // for a folder.
    //
    fn readMember(self: *ZipFileReader, allocator: std.mem.Allocator, io: std.Io, entry: *ZipEntry) !?ZipMember {
        if (self.file == null) {
            self.file = try std.Io.Dir.cwd().openFile(io, self.zipPath, .{});
        }
        const file = self.file.?;

        const headerOffset = self.location.prependedSize + try unsigned(entry.localHeaderOffset);
        var header: [LOCAL_HEADER_SIZE]u8 = undefined;
        try readExactly(io, file, &header, headerOffset);
        if (!std.mem.startsWith(u8, &header, signature.LOCAL_FILE_HEADER)) {
            return errors.throwError("The zip is corrupt: there is no file at byte {d}, where its directory lists one.", .{headerOffset});
        }
        const nameSize = std.mem.readInt(u16, header[26..28], .little);
        const extraSize = std.mem.readInt(u16, header[28..30], .little);

        const rawName = try allocator.alloc(u8, nameSize);
        defer allocator.free(rawName);

        try readExactly(io, file, rawName, headerOffset + LOCAL_HEADER_SIZE);
        entry.fileName = rawName;
        try entry.handleUTF8();
        entry.processAttributes();
        if (entry.dir) {
            return null;
        }

        const content: ZipMemberContent = .{
            .offset = headerOffset + LOCAL_HEADER_SIZE + nameSize + extraSize,
            .compressedSize = try unsigned(entry.compressedSize),
            .size = try unsigned(entry.uncompressedSize),
            .crc32 = @intCast(try unsigned(entry.crc32)),
            .compression = compressionOf(entry.compressionMethod),
        };
        if (content.offset > self.fileSize or content.compressedSize > self.fileSize - content.offset) {
            return errors.throwError("The zip is corrupt: the content of \"{s}\" runs past the end of it.", .{entry.fileNameStr});
        }
        return .{
            .name = try jszip_utils.resolve(allocator, entry.fileNameStr),
            .date = entry.date,
            .content = content,
        };
    }
};

//
// Converts the two bytes a zip stores for the compression method.
//
fn compressionOf(method: []const u8) ZipCompression {
    if (std.mem.eql(u8, method, "\x00\x00")) {
        return .stored;
    }
    if (std.mem.eql(u8, method, "\x08\x00")) {
        return .deflated;
    }
    return .unsupported;
}

//
// Writes the pieces of a file copied out of a zip, keeping count of what has been written so the copy
// can be checked against what the zip says the file holds.
//
const MemberWriter = struct {
    // The file being written.
    file: std.Io.File,

    // The size the file has to come out as.
    sizeExpected: u64,

    // How many bytes have been written.
    size: u64 = 0,

    // The checksum of what has been written.
    crc32: c_ulong = 0,

    //
    // Writes the next piece. Stops as soon as there is more than there should be, so a corrupt zip cannot
    // fill the disk.
    //
    fn write(self: *MemberWriter, io: std.Io, piece: []const u8) !void {
        if (piece.len > self.sizeExpected - self.size) {
            return errors.throwError("The file in the zip is corrupt: it is larger than the {d} bytes the zip lists.", .{self.sizeExpected});
        }
        try self.file.writeStreamingAll(io, piece);
        self.crc32 = zlib.crc32(self.crc32, piece.ptr, @intCast(piece.len));
        self.size += piece.len;
    }
};

//
// Copies one file out of the zip to the output path, a piece at a time. Fails, leaving no output file,
// when what comes out is not what the zip says the file holds.
//
pub fn copyZipMember(allocator: std.mem.Allocator, io: std.Io, zipPath: []const u8, content: ZipMemberContent, outputPath: []const u8) !void {
    if (content.compression == .unsupported) {
        return errors.throwError("The file in the zip is compressed with a method that is not supported.", .{});
    }
    const input = try std.Io.Dir.cwd().openFile(io, zipPath, .{});
    defer input.close(io);

    writeZipMember(allocator, io, input, content, outputPath) catch |err| {
        // The unfinished copy goes, so a disk that has filled up gets its space back.
        std.Io.Dir.cwd().deleteFile(io, outputPath) catch |deleteError| {
            if (deleteError != error.FileNotFound) {
                return deleteError;
            }
        };
        return err;
    };
}

//
// Creates the output file and fills it for copyZipMember, which deletes it when this fails.
//
fn writeZipMember(allocator: std.mem.Allocator, io: std.Io, input: std.Io.File, content: ZipMemberContent, outputPath: []const u8) !void {
    const output = try std.Io.Dir.cwd().createFile(io, outputPath, .{});
    defer output.close(io);

    const buffers = try allocator.alloc(u8, COPY_BUFFER_SIZE * 2);
    defer allocator.free(buffers);

    var writer: MemberWriter = .{
        .file = output,
        .sizeExpected = content.size,
    };
    if (content.compression == .deflated) {
        try inflateMember(io, input, content, buffers[0..COPY_BUFFER_SIZE], buffers[COPY_BUFFER_SIZE..], &writer);
    }
    else {
        var copied: u64 = 0;
        while (copied < content.compressedSize) {
            const piece = buffers[0..@intCast(@min(buffers.len, content.compressedSize - copied))];
            try readExactly(io, input, piece, content.offset + copied);
            try writer.write(io, piece);
            copied += piece.len;
        }
    }

    if (writer.size != content.size) {
        return errors.throwError("The file in the zip is corrupt: it holds {d} bytes, not the {d} the zip lists.", .{ writer.size, content.size });
    }
    if (writer.crc32 != content.crc32) {
        return errors.throwError("The file in the zip is corrupt: its checksum does not match.", .{});
    }
}

//
// Decompresses a DEFLATE compressed file from the zip into the writer.
//
fn inflateMember(io: std.Io, input: std.Io.File, content: ZipMemberContent, inputBuffer: []u8, outputBuffer: []u8, writer: *MemberWriter) !void {
    var stream = std.mem.zeroes(zlib.z_stream);
    // -15 is the largest window, negative because a zip holds the data without a zlib header.
    if (zlib.inflateInit2_(&stream, -15, zlib.ZLIB_VERSION, @sizeOf(zlib.z_stream)) != zlib.Z_OK) {
        return error.OutOfMemory;
    }
    defer _ = zlib.inflateEnd(&stream);

    var bytesRead: u64 = 0;
    var status: c_int = zlib.Z_OK;
    while (status != zlib.Z_STREAM_END) {
        if (stream.avail_in == 0) {
            const piece = inputBuffer[0..@intCast(@min(inputBuffer.len, content.compressedSize - bytesRead))];
            try readExactly(io, input, piece, content.offset + bytesRead);
            bytesRead += piece.len;
            stream.next_in = piece.ptr;
            stream.avail_in = @intCast(piece.len);
        }
        stream.next_out = outputBuffer.ptr;
        stream.avail_out = @intCast(outputBuffer.len);
        status = zlib.inflate(&stream, zlib.Z_NO_FLUSH);
        // Data that ends early makes no progress, which zlib reports as Z_BUF_ERROR, so the loop always ends.
        if (status != zlib.Z_OK and status != zlib.Z_STREAM_END) {
            return errors.throwError("The file in the zip is corrupt: it could not be decompressed.", .{});
        }
        try writer.write(io, outputBuffer[0 .. outputBuffer.len - stream.avail_out]);
    }
}
