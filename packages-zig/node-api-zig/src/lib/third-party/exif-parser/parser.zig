//
// Port of exif-parser 0.1.12 (index.js and lib/parser.js): parses the EXIF tags and the image size of a JPEG.
//

const std = @import("std");
const serialization_zig = @import("serialization-zig");
const bufferstream = @import("bufferstream.zig");
const jpeg = @import("jpeg.zig");
const exif = @import("exif.zig");
const exif_tags = @import("exif-tags.zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BufferStream = bufferstream.BufferStream;
const IImageSize = jpeg.IImageSize;
const ITagValue = exif.ITagValue;

//
// What parse found (TypeScript: ExifResult, only the fields Photosphere reads).
//
pub const ExifResult = struct {
    // The tags, by name, in the order they were first read (TypeScript: a plain object).
    tags: BsonDocument,

    // The size of the image from its SOF section, when it has one.
    imageSize: ?IImageSize,
};

//
// The parser's flags.
//
pub const IParserFlags = struct {
    // Read tags of format 7 (binary).
    readBinaryTags: bool = false,

    // Store tags by name.
    resolveTagNames: bool = true,

    // Turn rationals, GPS degrees and dates into simple values.
    simplifyValues: bool = true,

    // Read the image size from the SOF section.
    imageSize: bool = true,

    // Leave the thumbnail pointer tags out of the tags.
    hidePointers: bool = true,

    // Store the tags at all.
    returnTags: bool = true,
};

//
// The error parse gives for a flag it does not support.
//
pub const ParserError = error{FlagNotPorted};

//
// The state passed to the section and tag iterators of parse.
//
const IParseState = struct {
    // Allocates the tags.
    allocator: std.mem.Allocator,

    // The parser's flags.
    flags: IParserFlags,

    // The tags read so far.
    tags: BsonDocument,

    // The image size, when a SOF section was read.
    imageSize: ?IImageSize = null,
};

//
// Parses the EXIF of a JPEG.
//
pub const Parser = struct {
    // The stream over the JPEG.
    stream: BufferStream,

    // The flags.
    flags: IParserFlags,

    //
    // Creates a parser over the bytes of a JPEG (TypeScript: `exifParser.create(buffer)`).
    //
    pub fn create(buffer: []const u8) Parser {
        return .{
            .stream = BufferStream.init(buffer, 0, @intCast(buffer.len), true),
            .flags = .{},
        };
    }

    //
    // Turns simple values on or off.
    //
    pub fn enableSimpleValues(self: *Parser, enable: bool) *Parser {
        self.flags.simplifyValues = enable;
        return self;
    }

    //
    // The tag iterator of the APP1 section.
    //
    //
    // Frees a tag value the callback does not store: its array or string was allocated by the tag reader.
    //
    fn releaseTagValue(state: *IParseState, value: ITagValue) void {
        switch (value) {
            .value => |jsValue| {
                var ownedValue = jsValue;
                ownedValue.deinit(state.allocator);
            },
            .buffer => {},
        }
    }

    fn onTag(state: *IParseState, ifdSection: u8, tagType: u16, value: ITagValue, format: u16) anyerror!void {
        //ignore binary fields if disabled
        if (!state.flags.readBinaryTags and format == 7) {
            releaseTagValue(state, value);
            return;
        }

        if (tagType == 0x0201 or tagType == 0x0202 or tagType == 0x0103) {
            if (state.flags.hidePointers) {
                releaseTagValue(state, value);
                return;
            }
        }
        //if flag is set to not store tags, return here after storing pointers
        if (!state.flags.returnTags) {
            releaseTagValue(state, value);
            return;
        }

        const sectionTagNames = if (ifdSection == exif.GPSIFD) exif_tags.gps else exif_tags.exif;
        var name = exif_tags.lookup(sectionTagNames, tagType);
        if (name == null) {
            name = exif_tags.lookup(exif_tags.exif, tagType);
        }
        // A tag with no name is stored under the key "undefined", like `tags[undefined]`.
        const key = name orelse "undefined";
        if (state.tags.get(key) == null) {
            const tagValue: BsonValue = switch (value) {
                .value => |jsValue| jsValue,
                .buffer => |bytes| .{ .binary = .{ .subType = 0, .data = bytes } },
            };
            errdefer releaseTagValue(state, value);
            try state.tags.put(state.allocator, key, tagValue);
        }
        else {
            releaseTagValue(state, value);
        }
    }

    //
    // The section iterator of the JPEG.
    //
    fn onSection(state: *IParseState, sectionType: u8, sectionStream: *BufferStream) anyerror!void {
        if (sectionType == 0xE1) {
            _ = try exif.parseTags(state.allocator, sectionStream, state, onTag);
        }
        else if (state.flags.imageSize) {
            const sectionName = jpeg.getSectionName(sectionType);
            if (sectionName.name != null and std.mem.eql(u8, sectionName.name.?, "SOF")) {
                state.imageSize = try jpeg.getSizeFromSOFSection(sectionStream);
            }
        }
    }

    //
    // Parses the JPEG.
    //
    pub fn parse(self: *Parser, allocator: std.mem.Allocator) !ExifResult {
        if (self.flags.simplifyValues or !self.flags.resolveTagNames) {
            return error.FlagNotPorted;
        }
        const start = self.stream.mark();
        var stream = start.openWithOffset(0);
        var state: IParseState = .{
            .allocator = allocator,
            .flags = self.flags,
            .tags = .{},
        };
        errdefer state.tags.deinit(allocator);

        try jpeg.parseSections(&stream, &state, onSection);

        return .{
            .tags = state.tags,
            .imageSize = state.imageSize,
        };
    }
};
