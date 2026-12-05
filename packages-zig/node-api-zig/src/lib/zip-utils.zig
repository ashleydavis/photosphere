//
// Utility functions for extracting files from zip files
// (Zig: there are no Node streams, so each function returns the whole contents of the file it extracts, allocated with
// the allocator, where the TypeScript returns `nodeStream()` of the entry. The zip is read with the port of JSZip under
// third-party/jszip, which is what the TypeScript reads it with.)
//

const std = @import("std");
const utils = @import("utils-zig");
const jszip = @import("third-party/jszip/index.zig");
const errors = utils.errors;
const JSZip = jszip.JSZip;

//
// Extracts a file from a zip file and returns its contents.
// zipFilePath: Path to the zip file on the filesystem
// filePath: Relative path of the file within the zip
// (Zig: the contents are allocated with the allocator, which the caller frees.)
//
pub fn extractFileFromZip(allocator: std.mem.Allocator, io: std.Io, zipFilePath: []const u8, filePath: []const u8) ![]u8 {
    const zipData = try std.Io.Dir.cwd().readFileAlloc(io, zipFilePath, allocator, .unlimited);
    defer allocator.free(zipData);
    var zip = JSZip.init(allocator);
    defer zip.deinit();
    const unpacked = try zip.loadAsync(zipData);

    const zipObject = unpacked.files.get(filePath);
    if (zipObject == null or zipObject.?.dir) {
        return errors.throwError("File \"{s}\" not found in zip \"{s}\"", .{ filePath, zipFilePath });
    }

    return zipObject.?.asyncNodeBuffer(allocator);
}

//
// Extracts a nested zip file from a parent zip and returns its contents.
// This handles the case where a zip file contains another zip file.
// (Zig: the contents are allocated with the allocator, which the caller frees.)
//
pub fn extractNestedZipFromParent(allocator: std.mem.Allocator, io: std.Io, parentZipFilePath: []const u8, nestedZipRelativePath: []const u8) ![]u8 {
    const parentData = try std.Io.Dir.cwd().readFileAlloc(io, parentZipFilePath, allocator, .unlimited);
    defer allocator.free(parentData);
    var parentZip = JSZip.init(allocator);
    defer parentZip.deinit();
    const unpacked = try parentZip.loadAsync(parentData);
    const nestedZipObject = unpacked.files.get(nestedZipRelativePath);
    if (nestedZipObject == null or nestedZipObject.?.dir) {
        return errors.throwError("Nested zip file \"{s}\" not found in parent zip \"{s}\"", .{ nestedZipRelativePath, parentZipFilePath });
    }
    return nestedZipObject.?.asyncNodeBuffer(allocator);
}

//
// Extracts a file from a zip (possibly nested) and returns its contents.
// zipFilePath: Path to the zip file on the filesystem
// filePath: Relative path of the file within the zip (may include nested zip paths like "nested.zip/file.jpg")
//
pub fn extractFileFromZipRecursive(allocator: std.mem.Allocator, io: std.Io, zipFilePath: []const u8, filePath: []const u8) ![]u8 {
    // Check if filePath indicates a nested zip (contains a .zip in the path)
    var pathParts: std.ArrayList([]const u8) = .empty;
    defer pathParts.deinit(allocator);
    var parts = std.mem.splitAny(u8, filePath, "/\\");
    while (parts.next()) |part| {
        try pathParts.append(allocator, part);
    }
    const lastPart = pathParts.items[pathParts.items.len - 1];
    var zipIndex: ?usize = null;
    for (pathParts.items, 0..) |part, partIndex| {
        if (std.mem.endsWith(u8, part, ".zip") and !std.mem.eql(u8, part, lastPart)) {
            zipIndex = partIndex;
            break;
        }
    }

    if (zipIndex) |foundIndex| {
        // File is in a nested zip
        const nestedZipPath = try std.mem.join(allocator, "/", pathParts.items[0 .. foundIndex + 1]);
        defer allocator.free(nestedZipPath);
        const fileInNestedZip = try std.mem.join(allocator, "/", pathParts.items[foundIndex + 1 ..]);
        defer allocator.free(fileInNestedZip);

        // Extract the nested zip first
        const nestedZipData = try extractNestedZipFromParent(allocator, io, zipFilePath, nestedZipPath);
        defer allocator.free(nestedZipData);

        // Load the nested zip and extract the file
        var nestedZip = JSZip.init(allocator);
        defer nestedZip.deinit();
        const nestedUnpacked = try nestedZip.loadAsync(nestedZipData);
        const fileObject = nestedUnpacked.files.get(fileInNestedZip);
        if (fileObject == null or fileObject.?.dir) {
            return errors.throwError("File \"{s}\" not found in nested zip \"{s}\" within \"{s}\"", .{ fileInNestedZip, nestedZipPath, zipFilePath });
        }
        return fileObject.?.asyncNodeBuffer(allocator);
    }
    else {
        // File is directly in the zip
        return extractFileFromZip(allocator, io, zipFilePath, filePath);
    }
}
