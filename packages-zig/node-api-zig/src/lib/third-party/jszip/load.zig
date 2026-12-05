//
// Port of JSZip 3.10.1 lib/load.js: loads a zip from a Node Buffer, with the default options.
//
// JSZip (c) 2009-2016 Stuart Knightley, David Duponchel, Franz Buchinger, António Afonso, MIT license.
//

const std = @import("std");
const utils = @import("utils.zig");
const errors = @import("utils-zig").errors;
const ZipEntries = @import("zipEntries.zig").ZipEntries;
const object = @import("object.zig");
const Files = object.Files;

//
// Loads the zip into the files (JSZip: `zip.loadAsync(data)` resolving to the zip).
//
pub fn load(allocator: std.mem.Allocator, files: *Files, data: []const u8) !void {
    var zipEntries: ZipEntries = .{
        .allocator = allocator,
    };
    defer zipEntries.deinit();
    try zipEntries.load(data);

    for (zipEntries.files.items) |input| {
        const safeName = try utils.resolve(allocator, input.fileNameStr);

        try object.fileAdd(allocator, files, safeName, input.decompressed.?, .{
            .date = input.date,
            .dir = input.dir,
            .unixPermissions = input.unixPermissions,
            .dosPermissions = input.dosPermissions,
        });

        // The name is the archive's only if the files kept it. A folder stored without a trailing slash, or a name
        // already in the files, is filed under another name, and this one is freed here.
        var kept = false;
        for (files.names.items) |name| {
            if (name.ptr == safeName.ptr) {
                kept = true;
                break;
            }
        }
        if (!kept) {
            // A name already in the files is updated in place, which is a file the caller can set the original name
            // on. Only a name that is in no file at all (a folder whose trailing slash was added) leaves zip.file(name)
            // null, and setting a property on null is what JSZip throws on.
            const existsInFiles = files.get(safeName) != null;
            allocator.free(safeName);
            if (!input.dir and !existsInFiles) {
                return errors.throwError("TypeError: Cannot set properties of null (setting 'unsafeOriginalName')", .{});
            }
        }
    }
}
