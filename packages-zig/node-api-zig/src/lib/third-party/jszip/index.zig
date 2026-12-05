//
// Port of JSZip 3.10.1 (MIT license; (c) 2009-2016 Stuart Knightley, David Duponchel, Franz Buchinger, António
// Afonso), the zip reader file-scanner.ts uses: `new JSZip()`, `loadAsync(buffer)`, `files` and a file's
// `async("nodebuffer")`, with JSZip's default load options.
//

const std = @import("std");
const load = @import("load.zig");
const object = @import("object.zig");
pub const ZipObject = @import("zipObject.zig").ZipObject;
pub const Files = object.Files;

//
// A zip file (JSZip: the JSZip object).
//
pub const JSZip = struct {
    // Allocates everything the zip reads.
    allocator: std.mem.Allocator,

    // The files of the zip, keyed by name.
    files: Files = .{},

    //
    // Creates an empty zip (JSZip: `new JSZip()`).
    //
    pub fn init(allocator: std.mem.Allocator) JSZip {
        return .{
            .allocator = allocator,
        };
    }

    //
    // Loads a zip from its bytes (JSZip: `loadAsync(data)`, which resolves to this zip).
    //
    pub fn loadAsync(self: *JSZip, data: []const u8) !*JSZip {
        try load.load(self.allocator, &self.files, data);
        return self;
    }

    //
    // Frees the files this zip loaded.
    //
    pub fn deinit(self: *JSZip) void {
        for (self.files.names.items) |name| {
            self.allocator.free(name);
        }
        self.files.names.deinit(self.allocator);
        self.files.objects.deinit(self.allocator);
        self.files = .{};
    }
};
