const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const node_utils = @import("node-utils-zig");
const version_match = @import("version-match.zig");
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const runTool = node_utils.in_process_tools.runTool;
const utils = @import("utils-zig");
const serialization_zig = @import("serialization-zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const jsonParse = serialization_zig.json_parse.jsonParse;
const js_date = serialization_zig.js_date;
const pathExists = node_utils.fs.pathExists;
const errors = utils.errors;
const parseFloat = utils.js_number.parseFloat;
const parseInt = utils.js_number.parseInt;
const stringToNumber = utils.js_number.stringToNumber;
const types = @import("types.zig");
const AssetInfo = types.AssetInfo;
const Dimensions = types.Dimensions;

//
// The result of Video.verifyFfprobe and Video.verifyFfmpeg.
//
pub const VideoToolStatus = struct {
    // True when the tool can be run.
    available: bool,

    // The tool version, when available, allocated by the status.
    version: ?[]const u8 = null,

    // Why the tool is not available, allocated by the status.
    @"error": ?[]const u8 = null,

    //
    // Frees the version or error the status owns.
    //
    pub fn deinit(self: *VideoToolStatus, allocator: std.mem.Allocator) void {
        if (self.version) |version| {
            allocator.free(version);
        }
        if (self.@"error") |message| {
            allocator.free(message);
        }
        self.version = null;
        self.@"error" = null;
    }
};

//
// Wraps ffprobe and ffmpeg.
//
pub const Video = struct {
    // The file the video is read from.
    filePath: []const u8,

    // The information read from the file, once it has been read.
    _info: ?AssetInfo = null,

    //
    // Creates a video for a file.
    //
    pub fn init(filePath: []const u8) Video {
        return .{ .filePath = filePath };
    }

    //
    // Verify that ffprobe is available. It runs `ffprobe -version` through the runner on every call.
    //
    pub fn verifyFfprobe(allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !VideoToolStatus {
        const result = runTool(allocator, io, log, tools, "ffprobe", &.{"-version"}) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return .{
                .available = false,
                .@"error" = try std.fmt.allocPrint(allocator, "The ffprobe built into the program did not run: {s}", .{reason}),
            };
        };
        defer if (result.stdout.len > 0) allocator.free(result.stdout);

        const versionMatch = version_match.matchAfter(result.stdout, "ffprobe version ", version_match.isNonWhitespaceCharacter);
        return .{
            .available = true,
            .version = try allocator.dupe(u8, versionMatch orelse "unknown"),
        };
    }

    //
    // Verify that ffmpeg is available. It runs `ffmpeg -version` through the runner on every call.
    //
    pub fn verifyFfmpeg(allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !VideoToolStatus {
        const result = runTool(allocator, io, log, tools, "ffmpeg", &.{"-version"}) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return .{
                .available = false,
                .@"error" = try std.fmt.allocPrint(allocator, "The ffmpeg built into the program did not run: {s}", .{reason}),
            };
        };
        defer if (result.stdout.len > 0) allocator.free(result.stdout);

        const versionMatch = version_match.matchAfter(result.stdout, "ffmpeg version ", version_match.isNonWhitespaceCharacter);
        return .{
            .available = true,
            .version = try allocator.dupe(u8, versionMatch orelse "unknown"),
        };
    }

    //
    // Reads the information about the video with ffprobe.
    //
    fn getVideoInfo(self: *Video, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !AssetInfo {
        if (self._info) |cached| {
            // The cache keeps what getDimensions reads. The metadata it holds is given to the caller, so the caller owns it.
            const info = cached;
            self._info.?.metadata = null;
            return info;
        }

        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        self._info = self.getVideoInfoInner(allocator, io, log, tools) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return errors.throwError("Failed to get video info: {s}", .{reason});
        };
        const info = self._info.?;
        self._info.?.metadata = null;
        return info;
    }

    //
    // The body of the try block of getVideoInfo.
    //
    fn getVideoInfoInner(self: *Video, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !AssetInfo {

        // Run ffprobe to get video information in JSON format
        const result = try runTool(allocator, io, log, tools, "ffprobe", &.{ "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", self.filePath });
        defer if (result.stdout.len > 0) allocator.free(result.stdout);
        const parsed = try jsonParse(allocator, result.stdout);
        var probeValue = parsed;
        defer probeValue.deinit(allocator);
        const probeData = switch (probeValue) {
            .document => |document| document,
            else => return errors.throwError("ffprobe output for {s} is not a JSON object", .{self.filePath}),
        };
        const format = probeData.get("format") orelse BsonValue.undefined;
        const streams = switch (probeData.get("streams") orelse BsonValue.undefined) {
            .array => |items| items,
            .undefined => return errors.throwError("ffprobe output for {s} has no streams list", .{self.filePath}),
            .null => return errors.throwError("ffprobe output for {s} has a streams list that is null", .{self.filePath}),
            else => return errors.throwError("ffprobe output for {s} has a streams value that is not a list", .{self.filePath}),
        };
        const videoStream = try findStream(self.filePath, streams, "video");
        const audioStream = try findStream(self.filePath, streams, "audio");
        const stream = videoStream orelse {
            return errors.throwError("No video stream found in file", .{});
        };

        // Parse creation time if available
        var createdAt: ?f64 = null;
        const tags = switch (format) {
            .undefined => return errors.throwError("ffprobe output for {s} has no format section", .{self.filePath}),
            .null => return errors.throwError("ffprobe output for {s} has a format section that is null", .{self.filePath}),
            else => property(format, "tags"),
        };
        const creationTime = property(tags, "creation_time");
        if (isTruthy(creationTime)) {
            createdAt = try newDate(allocator, creationTime);
        }

        // Parse framerate
        var fps: ?f64 = null;
        const frameRate = property(.{ .document = stream }, "r_frame_rate");
        if (isTruthy(frameRate)) {
            if (frameRate != .string) {
                return errors.throwError("ffprobe output for {s} has a video stream whose r_frame_rate is not a string", .{self.filePath});
            }
            var parts = std.mem.splitScalar(u8, frameRate.string, '/');
            const num = stringToNumber(parts.next() orelse "");
            const den = if (parts.next()) |text| stringToNumber(text) else std.math.nan(f64);
            fps = num / den;
        }

        var metadata: BsonDocument = .{};
        errdefer metadata.deinit(allocator);
        try spreadInto(allocator, &metadata, tags);
        try metadata.put(allocator, "videoCodec", try duplicateValue(allocator, property(.{ .document = stream }, "codec_name")));
        try metadata.put(allocator, "audioCodec", try duplicateValue(allocator, if (audioStream) |audio| property(.{ .document = audio }, "codec_name") else .undefined));
        try metadata.put(allocator, "pixelFormat", try duplicateValue(allocator, property(.{ .document = stream }, "pix_fmt")));

        const durationText = try jsString(allocator, property(format, "duration"));
        defer allocator.free(durationText);
        const bitrateText = try jsString(allocator, property(format, "bit_rate"));
        defer allocator.free(bitrateText);

        return .{
            .filePath = self.filePath,

            .dimensions = .{
                .width = numberProperty(stream, "width"),
                .height = numberProperty(stream, "height"),
            },

            .duration = parseFloat(durationText),
            .fps = fps,
            .bitrate = parseInt(bitrateText, null),
            .hasAudio = audioStream != null,

            .createdAt = createdAt,

            .metadata = .{ .document = metadata },
        };
    }

    //
    // Gets the information about the video.
    //
    pub fn getInfo(self: *Video, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !AssetInfo {
        return self.getVideoInfo(allocator, io, log, tools);
    }

    //
    // Gets the width and height of the video.
    //
    pub fn getDimensions(self: *Video, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !Dimensions {
        // getVideoInfo hands over the metadata, which only the caller of getInfo wants.
        var info = try self.getVideoInfo(allocator, io, log, tools);
        defer info.deinit(allocator);
        return info.dimensions;
    }

    //
    // Extract a screenshot/thumbnail from the video at a specific time. Only the default options are used (no
    // scaling, quality 85), which is how getVideoDetails calls it.
    //
    pub fn extractScreenshot(self: *Video, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner, outputPath: []const u8, timeInSeconds: f64) ![]const u8 {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        const quality: f64 = 85;

        var timeWriter: std.Io.Writer.Allocating = .init(allocator);
        errdefer timeWriter.deinit();
        try utils.js_number.writeNumber(&timeWriter.writer, timeInSeconds);
        const timeText = try timeWriter.toOwnedSlice();
        defer allocator.free(timeText);

        // The quality ffmpeg takes.
        var qualityWriter: std.Io.Writer.Allocating = .init(allocator);
        errdefer qualityWriter.deinit();
        try utils.js_number.writeNumber(&qualityWriter.writer, jsRound((100 - quality) / 10));
        const qualityText = try qualityWriter.toOwnedSlice();
        defer allocator.free(qualityText);

        // -ss comes after -i, so ffmpeg decodes from the start of the video. Before -i it jumps into the middle, and an
        // MPEG video with no key frame near there then gives no frame.
        // One thread each for the filter, the decoder and the encoder, because every decoder thread keeps whole frames in memory.
        // -y forces the overwrite of the output.
        const result = runTool(allocator, io, log, tools, "ffmpeg", &.{ "-filter_threads", "1", "-threads", "1", "-i", self.filePath, "-ss", timeText, "-vframes", "1", "-threads", "1", "-q:v", qualityText, "-y", outputPath }) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return errors.throwError("Failed to extract screenshot: {s}", .{reason});
        };
        if (result.stdout.len > 0) {
            allocator.free(result.stdout);
        }
        return outputPath;
    }
};

//
// The first stream of the given codec type, which throws at a null stream it reaches. The path of the video is
// only for the error message.
//
fn findStream(filePath: []const u8, streams: []const BsonValue, codecType: []const u8) !?BsonDocument {
    for (streams) |stream| {
        switch (stream) {
            .document => |document| {
                const streamType = document.get("codec_type") orelse continue;
                if (streamType == .string and std.mem.eql(u8, streamType.string, codecType)) {
                    return document;
                }
            },
            .null => return errors.throwError("ffprobe output for {s} lists a stream that is null", .{filePath}),
            else => {},
        }
    }
    return null;
}

//
// A property of a JavaScript value (`value?.name`), undefined when there is none.
//
fn property(value: BsonValue, name: []const u8) BsonValue {
    return switch (value) {
        .document => |document| document.get(name) orelse .undefined,
        else => .undefined,
    };
}

//
// A number property of a stream, taken as it is, NaN when it is not a number.
//
fn numberProperty(document: BsonDocument, name: []const u8) f64 {
    return switch (document.get(name) orelse BsonValue.undefined) {
        .number, .double => |number| number,
        .int32 => |number| @floatFromInt(number),
        else => std.math.nan(f64),
    };
}

//
// `String(value)` for a parsed JSON value, the text `parseFloat` and `parseInt` read: an array is its elements
// joined with commas (null elements as nothing), and an object is "[object Object]".
//
fn jsString(allocator: std.mem.Allocator, value: BsonValue) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try writeJsString(&output.writer, value);
    return output.toOwnedSlice();
}

//
// Writes `String(value)` for a parsed JSON value.
//
fn writeJsString(writer: *std.Io.Writer, value: BsonValue) std.Io.Writer.Error!void {
    switch (value) {
        .string => |text| try writer.writeAll(text),
        .number, .double => |number| try utils.js_number.writeNumber(writer, number),
        .int32 => |number| try writer.print("{d}", .{number}),
        .boolean => |boolean| try writer.writeAll(if (boolean) "true" else "false"),
        .null => try writer.writeAll("null"),
        .undefined => try writer.writeAll("undefined"),
        .array => |elements| {
            for (elements, 0..) |element, elementIndex| {
                if (elementIndex > 0) {
                    try writer.writeAll(",");
                }
                if (element != .null and element != .undefined) {
                    try writeJsString(writer, element);
                }
            }
        },
        else => try writer.writeAll("[object Object]"),
    }
}

//
// The time value of `new Date(value)` for a parsed JSON value: a string is parsed, a number or boolean is the
// time itself (TimeClip: NaN beyond 8.64e15, fractions dropped), and an array or object is parsed from its String().
//
fn newDate(allocator: std.mem.Allocator, value: BsonValue) !f64 {
    const time: f64 = switch (value) {
        .string => |text| return js_date.parseDate(text),
        .number, .double => |number| number,
        .int32 => |number| @floatFromInt(number),
        .boolean => |boolean| if (boolean) 1 else 0,
        .null => 0,
        else => {
            const text = try jsString(allocator, value);
            defer allocator.free(text);
            return js_date.parseDate(text);
        },
    };
    if (std.math.isNan(time) or @abs(time) > @as(f64, @floatFromInt(js_date.MAX_TIME_VALUE))) {
        return std.math.nan(f64);
    }
    return @trunc(time) + 0;
}

//
// Copies the own enumerable properties of a parsed JSON value into the document, as `{ ...value }` does: the
// fields of an object, the characters of a string and the elements of an array, under their index. Other values have
// none.
//
fn spreadInto(allocator: std.mem.Allocator, document: *BsonDocument, value: BsonValue) !void {
    switch (value) {
        .document => |source| {
            for (source.fields.items) |field| {
                try putOwnedValue(allocator, document, try allocator.dupe(u8, field.key), true, field.value);
            }
        },
        .string => |text| {
            // A string spreads its UTF-16 code units; a character outside the BMP gives its two surrogates, which
            // are written as U+FFFD each, as a lone surrogate is when the string is encoded as UTF-8.
            var index: usize = 0;
            var characterIndex: usize = 0;
            while (index < text.len) {
                const width = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
                const end = @min(index + width, text.len);
                if (width == 4) {
                    try putOwnedValue(allocator, document, try std.fmt.allocPrint(allocator, "{d}", .{characterIndex}), true, .{ .string = "\u{FFFD}" });
                    characterIndex += 1;
                    try putOwnedValue(allocator, document, try std.fmt.allocPrint(allocator, "{d}", .{characterIndex}), true, .{ .string = "\u{FFFD}" });
                }
                else {
                    try putOwnedValue(allocator, document, try std.fmt.allocPrint(allocator, "{d}", .{characterIndex}), true, .{ .string = text[index..end] });
                }
                characterIndex += 1;
                index = end;
            }
        },
        .array => |elements| {
            for (elements, 0..) |element, elementIndex| {
                try putOwnedValue(allocator, document, try std.fmt.allocPrint(allocator, "{d}", .{elementIndex}), true, element);
            }
        },
        else => {},
    }
}

//
// Sets a field of a document to a deep copy of a value, so the document owns it: the key too when `key_owned`. The
// value is copied because the document it comes from is freed once the information is read.
//
fn putOwnedValue(allocator: std.mem.Allocator, document: *BsonDocument, key: []const u8, key_owned: bool, value: BsonValue) std.mem.Allocator.Error!void {
    var ownedValue = duplicateValue(allocator, value) catch |err| {
        if (key_owned) {
            allocator.free(key);
        }
        return err;
    };
    errdefer ownedValue.deinit(allocator);
    if (key_owned) {
        try document.putOwnedKey(allocator, key, ownedValue);
    }
    else {
        try document.put(allocator, key, ownedValue);
    }
}

//
// Copies a parsed value, so that the copy owns every string, document and array it holds.
//
fn duplicateValue(allocator: std.mem.Allocator, value: BsonValue) std.mem.Allocator.Error!BsonValue {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .document => |document| .{ .document = try duplicateDocument(allocator, document) },
        .array => |elements| {
            const copied = try allocator.alloc(BsonValue, elements.len);
            var initialized: usize = 0;
            errdefer {
                for (copied[0..initialized]) |*element| {
                    element.deinit(allocator);
                }
                allocator.free(copied);
            }
            for (elements, 0..) |element, index| {
                copied[index] = try duplicateValue(allocator, element);
                initialized += 1;
            }
            return .{ .array = copied };
        },
        else => value,
    };
}

//
// Copies a parsed document, so that the copy owns its keys and values.
//
fn duplicateDocument(allocator: std.mem.Allocator, document: BsonDocument) std.mem.Allocator.Error!BsonDocument {
    var copied: BsonDocument = .empty;
    errdefer copied.deinit(allocator);
    for (document.fields.items) |field| {
        try putOwnedValue(allocator, &copied, try allocator.dupe(u8, field.key), true, field.value);
    }
    return copied;
}

//
// JavaScript truthiness of a value.
//
fn isTruthy(value: BsonValue) bool {
    return switch (value) {
        .number, .double => |number| number != 0 and !std.math.isNan(number),
        .int32 => |number| number != 0,
        .string => |text| text.len > 0,
        .undefined, .null => false,
        .boolean => |boolean| boolean,
        else => true,
    };
}

//
// JavaScript's `Math.round`: rounds half up.
//
fn jsRound(value: f64) f64 {
    return @floor(value + 0.5);
}
