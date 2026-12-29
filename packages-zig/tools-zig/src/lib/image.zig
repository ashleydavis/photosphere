const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const version_match = @import("version-match.zig");
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const runTool = node_utils.in_process_tools.runTool;
const runToolLogged = node_utils.in_process_tools.runToolLogged;
const pathExists = node_utils.fs.pathExists;
const join = node_utils.path.join;
const errors = utils.errors;
const parseInt = utils.js_number.parseInt;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const IImageTransformation = utils.image.IImageTransformation;
const js_date = @import("serialization-zig").js_date;
const types = @import("types.zig");
const AssetInfo = types.AssetInfo;
const Dimensions = types.Dimensions;
const ResizeOptions = types.ResizeOptions;

//
// The sRGB ICC profile ImageMagick ships in its source (config/sRGB.icm, "sRGB IEC61966-2.1", released into the public domain by
// Graeme W. Gill), which resize converts a picture into before stripping its profiles. The build embeds it (build.zig).
//
const srgb_icc_profile = @embedFile("srgb-icc-profile");

//
// The result of Image.verifyImageMagick.
//
pub const ImageMagickStatus = struct {
    // True when ImageMagick can be run.
    available: bool,

    // The ImageMagick version, when available, allocated by the status.
    version: ?[]const u8 = null,

    // Why ImageMagick is not available, allocated by the status.
    @"error": ?[]const u8 = null,

    //
    // Frees the version or error the status owns.
    //
    pub fn deinit(self: *ImageMagickStatus, allocator: std.mem.Allocator) void {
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
// Gets the version from `magick -version` output
// (`stdout.match(/Version: ImageMagick ([\d.-]+)/)`), or 'unknown'.
//
fn imageMagickVersion(stdout: []const u8) []const u8 {
    return version_match.matchAfter(stdout, "Version: ImageMagick ", version_match.isVersionNumberCharacter) orelse "unknown";
}

//
// Wraps ImageMagick.
//
pub const Image = struct {
    // The file the image is read from.
    filePath: []const u8,

    // The information read from the file, once it has been read.
    _info: ?AssetInfo = null,

    //
    // Creates an image for a file.
    //
    pub fn init(filePath: []const u8) Image {
        return .{ .filePath = filePath };
    }

    //
    // Verify that ImageMagick is available. It runs `magick -version` through the runner on every call, so a failure
    // is never remembered for a later call.
    //
    pub fn verifyImageMagick(allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !ImageMagickStatus {
        const result = runTool(allocator, io, log, tools, "magick", &.{"-version"}) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return .{
                .available = false,
                .@"error" = try std.fmt.allocPrint(allocator, "The ImageMagick built into the program did not run: {s}", .{reason}),
            };
        };
        defer if (result.stdout.len > 0) allocator.free(result.stdout);
        return .{
            .available = true,
            .version = try allocator.dupe(u8, imageMagickVersion(result.stdout)),
        };
    }

    //
    // Reads the dimensions of the image, and its date from the EXIF when it has one.
    //
    fn getImageInfo(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !AssetInfo {
        if (self._info) |info| {
            return info;
        }

        const dimensions = try self.readDimensions(allocator, io, log, tools);

        // Get EXIF data for created date
        //
        // An EXIF date and time is "2023:12:25 14:30:00", which becomes "2023-12-25 14:30:00". js_date.parseDate reads
        // the space where the ISO 8601 form has a "T" (the Date Time String Format of ECMA-262 allows both) as local
        // time.
        //
        // An image with no EXIF is not an error: ImageMagick prints nothing for it and getExifData returns no tags, so
        // createdAt stays null. A failure to read the EXIF is an error, and its message names the command and the file.
        var createdAt: ?f64 = null;
        var exifData = try self.getExifData(allocator, io, log, tools);
        defer freeExifData(allocator, &exifData);
        if (exifData.get("DateTimeOriginal")) |dateTimeOriginal| {
            if (dateTimeOriginal.len > 0) {
                // Parse EXIF date format: "2023:12:25 14:30:00"
                const dashed = try exifDateToDashes(allocator, dateTimeOriginal);
                defer allocator.free(dashed);
                createdAt = js_date.parseDate(dashed);
            }
        }

        self._info = .{
            .filePath = self.filePath,

            .dimensions = dimensions,

            .createdAt = createdAt,

            // Images don't have these properties
            .duration = null,
            .fps = null,
            .bitrate = null,
            .hasAudio = false,
        };

        return self._info.?;
    }

    //
    // Reads the width and height of the image with one `identify`, and nothing else. An animated image prints a line
    // per frame, so only the first line is read: without the newline the frames run together and 43x17 reads as 43 by 1743.
    // `jpeg:size=1x1` decodes a JPEG at the smallest size, which saves most of the memory, and %G is the size before that.
    //
    fn readDimensions(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !Dimensions {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        // Get format, dimensions
        const result = try runToolLogged(allocator, io, log, tools, "magick", &.{ "identify", "-define", "jpeg:size=1x1", "-format", "%G\n", self.filePath }, null);
        defer if (result.stdout.len > 0) allocator.free(result.stdout);

        var lines = std.mem.splitScalar(u8, utils.js_string.trim(result.stdout), '\n');
        var parts = std.mem.splitScalar(u8, lines.first(), 'x');
        const width = parseInt(parts.next() orelse "undefined", null);
        const height = parseInt(parts.next() orelse "undefined", null);
        return .{
            .width = width,
            .height = height,
        };
    }

    //
    // Gets the width and height of the image. When getInfo has already read the image its answer is used; otherwise only the
    // size is asked for, because the EXIF identify getInfo also runs is a second pass over the file that a caller wanting the
    // size alone has no use for.
    //
    pub fn getDimensions(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !Dimensions {
        if (self._info) |info| {
            return info.dimensions;
        }
        return self.readDimensions(allocator, io, log, tools);
    }

    //
    // Gets the information about the image.
    //
    pub fn getInfo(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !AssetInfo {
        return self.getImageInfo(allocator, io, log, tools);
    }

    //
    // Get EXIF data from the image
    //
    pub fn getExifData(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) !std.StringArrayHashMapUnmanaged([]const u8) {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        const result = runToolLogged(allocator, io, log, tools, "magick", &.{ "identify", "-define", "jpeg:size=1x1", "-format", "%[EXIF:*]", self.filePath }, null) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return errors.throwError("Failed to get EXIF data: {s}", .{reason});
        };
        defer if (result.stdout.len > 0) allocator.free(result.stdout);

        return parseExifOutput(allocator, result.stdout);
    }

    //
    // Reads the EXIF tags out of the output of `identify -format "%[EXIF:*]"` (the loop over its lines in getExifData).
    //
    pub fn parseExifOutput(allocator: std.mem.Allocator, stdout: []const u8) !std.StringArrayHashMapUnmanaged([]const u8) {
        var exifData: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        errdefer freeExifData(allocator, &exifData);
        var lines = std.mem.splitScalar(u8, utils.js_string.trim(stdout), '\n');

        while (lines.next()) |line| {
            // The pattern is `exif:([^=]+)=(.*)`. The first "exif:" followed by at least one character that
            // is not "=" and then "=" matches, and the value runs to the first line terminator, which `.` does not match.
            var searchStart: usize = 0;
            while (std.mem.indexOfPos(u8, line, searchStart, "exif:")) |start| {
                const rest = line[start + 5 ..];
                const equals = std.mem.indexOfScalar(u8, rest, '=') orelse {
                    break;
                };
                if (equals == 0) {
                    searchStart = start + 1;
                    continue;
                }
                var value = rest[equals + 1 ..];
                for ([_][]const u8{ "\r", "\u{2028}", "\u{2029}" }) |terminator| {
                    if (std.mem.indexOf(u8, value, terminator)) |terminatorIndex| {
                        value = value[0..terminatorIndex];
                    }
                }
                const key = try allocator.dupe(u8, rest[0..equals]);
                errdefer allocator.free(key);
                const ownedValue = try allocator.dupe(u8, value);
                errdefer allocator.free(ownedValue);
                const entry = try exifData.getOrPut(allocator, key);
                if (entry.found_existing) {
                    allocator.free(key);
                    allocator.free(ownedValue);
                }
                else {
                    entry.key_ptr.* = key;
                    entry.value_ptr.* = ownedValue;
                }
                break;
            }
        }

        return exifData;
    }

    //
    // Frees the tags parseExifOutput made, each key and value with the map itself.
    //
    pub fn freeExifData(allocator: std.mem.Allocator, exifData: *std.StringArrayHashMapUnmanaged([]const u8)) void {
        var entryIterator = exifData.iterator();
        while (entryIterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        exifData.deinit(allocator);
    }

    //
    // The state the resize validation reads.
    //
    const IResizeValidation = struct {
        // The first output path ImageMagick may write.
        outputPath1: []const u8,

        // The second output path ImageMagick may write (for a multi-frame image).
        outputPath2: []const u8,

        // The path the output was found at.
        actualOutputPath: []const u8,

        // The message a failed check returns, kept here so the check allocates nothing.
        failureMessage: [8192]u8 = undefined,

        //
        // Validate output file exists
        //
        fn validate(context: *anyopaque, allocator: std.mem.Allocator, io: std.Io) anyerror!?[]const u8 {
            _ = allocator;
            const state: *IResizeValidation = @ptrCast(@alignCast(context));
            if (!pathExists(io, state.actualOutputPath)) {
                state.actualOutputPath = state.outputPath2;
                if (!pathExists(io, state.actualOutputPath)) {
                    return std.fmt.bufPrint(&state.failureMessage, "Resize failed, expect to create {s} or {s}", .{ state.outputPath1, state.outputPath2 }) catch "Resize failed, the output file was not created";
                }
            }
            return null;
        }
    };

    //
    // Resizes the image into a new file in tempDir and returns its path.
    //
    pub fn resize(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner, options: ResizeOptions, tempDir: []const u8, uuidGenerator: IUuidGenerator) ![]const u8 {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        const width = options.width;
        const height = options.height;
        const maintainAspectRatio = options.maintainAspectRatio orelse true;

        // Every text built for the command or for the output paths, freed once the command has run. The output path that is
        // returned is kept apart from these, because the caller owns it.
        var temporaries: std.ArrayList([]const u8) = .empty;
        defer {
            for (temporaries.items) |text| {
                allocator.free(text);
            }
            temporaries.deinit(allocator);
        }
        const uuid = try uuidGenerator.generate(allocator, io);
        try temporaries.append(allocator, uuid);
        const tempName = try std.mem.concat(allocator, u8, &.{ "temp_resize_", uuid });
        try temporaries.append(allocator, tempName);
        const baseOutputPath = try join(allocator, &.{ tempDir, tempName });
        try temporaries.append(allocator, baseOutputPath);
        const outputPath1 = try std.mem.concat(allocator, u8, &.{ baseOutputPath, ".", options.ext });
        errdefer allocator.free(outputPath1);
        const outputPath2 = try std.mem.concat(allocator, u8, &.{ baseOutputPath, "-0.", options.ext });
        errdefer allocator.free(outputPath2);

        if (pathExists(io, outputPath1)) {
            return errors.throwError("Output file already exists: {s}", .{outputPath1});
        }

        if (pathExists(io, outputPath2)) {
            return errors.throwError("Output file already exists: {s}", .{outputPath2});
        }

        // Build the resize geometry string
        var geometry: []const u8 = "";
        if (isTruthy(width) and isTruthy(height)) {
            const widthText = try numberText(allocator, width);
            try temporaries.append(allocator, widthText);
            const heightText = try numberText(allocator, height);
            try temporaries.append(allocator, heightText);
            geometry = if (maintainAspectRatio)
                try std.fmt.allocPrint(allocator, "{s}x{s}", .{ widthText, heightText })
            else
                try std.fmt.allocPrint(allocator, "{s}x{s}!", .{ widthText, heightText });
            try temporaries.append(allocator, geometry);
        }
        else if (isTruthy(width)) {
            const widthText = try numberText(allocator, width);
            try temporaries.append(allocator, widthText);
            geometry = try std.fmt.allocPrint(allocator, "{s}x", .{widthText});
            try temporaries.append(allocator, geometry);
        }
        else if (isTruthy(height)) {
            const heightText = try numberText(allocator, height);
            try temporaries.append(allocator, heightText);
            geometry = try std.fmt.allocPrint(allocator, "x{s}", .{heightText});
            try temporaries.append(allocator, geometry);
        }

        // Build the convert command.
        //
        // The XMP block is dropped from the copy. A resize otherwise carries the original's profiles
        // into it, and a photo from a modern mobile brings an XMP block of tens of kilobytes: the
        // forty pixel thumbnail stored inside every asset record was coming out at fifty kilobytes of
        // somebody else's metadata, which the database then wrote into both of its sort index pages
        // and rewrote whole on every commit. The original is stored untouched and keeps everything.
        //
        // Stripped rather than picked at, because on the ImageMagick bundled for Android the
        // surgical forms do not work. Stripping drops the colour profile too, and a viewer shows a
        // picture without one as sRGB, so before the strip the pixels are converted into sRGB with
        // `-profile` (lcms2 does the conversion, from the profile embedded in the picture). A Display
        // P3 photo from an iPhone was otherwise shown with its P3 numbers read as sRGB, its colours
        // dull and shifted. A picture with no profile, or already in sRGB, is left as it is: ImageMagick
        // only attaches the profile then, and the strip takes it off again.
        //
        // A flip or turn asked for is applied before the resize, in this same command, so a photo
        // whose EXIF says it is on its side is not first written out whole and turned and then read
        // back: that cost a full size decode, a full size encode and a generation of JPEG loss.
        // ImageMagick keeps about 52 KB of memory for every distinct profile path it is given, so every resize on this thread reuses the same per-thread file path in the shared temp directory.
        const shared_temp_dir = std.fs.path.dirname(tempDir) orelse tempDir;
        const profilePath = try std.fmt.allocPrint(allocator, "{s}/srgb-profile-{d}.icc", .{ shared_temp_dir, std.Thread.getCurrentId() });
        try temporaries.append(allocator, profilePath);
        var arguments: std.ArrayList([]const u8) = .empty;
        defer arguments.deinit(allocator);

        // When asked for, a JPEG is decoded straight to a reduced size (libjpeg's DCT scaling, in
        // eighths) rather than decoded whole and then shrunk, which is most of the time and memory of
        // resizing a large photo. Every other format ignores the hint.
        //
        // The hint is half as big again as the target, not the target itself, so the reduced image is
        // never smaller than the target on either side. The ImageMagick bundled here (over IJG libjpeg
        // 9) rounds the scale to the nearest eighth, not up: hinted at exactly 1333x1000, a 2560x1920
        // photo decodes at 4/8 to 1280x960, which the resize then has to blow back up. At 1.5 times the
        // target the nearest eighth is always at least the scale the target needs.
        //
        // libjpeg rounds each side of the reduced image up, which shifts its proportions a little, so a
        // caller that needs the same size as without the hint gives an exact size (maintainAspectRatio
        // false) rather than a box to fit into.
        //
        // The hint is for the decode, which happens before any turn, so for a quarter turn its sides are the target's
        // swapped back to the way the image is stored.
        if (options.reducedJpegDecode) {
            if (!isTruthy(width) or !isTruthy(height)) {
                const widthText = try numberText(allocator, width);
                defer allocator.free(widthText);
                const heightText = try numberText(allocator, height);
                defer allocator.free(heightText);
                return errors.throwError("A reduced JPEG decode needs both a width and a height, given {s}x{s}", .{ widthText, heightText });
            }
            const turned = if (options.transformation) |transformation| transformation.changeOrientation orelse false else false;
            const storedWidth = if (turned) height else width;
            const storedHeight = if (turned) width else height;
            const storedWidthText = try numberText(allocator, @ceil(storedWidth * 1.5));
            try temporaries.append(allocator, storedWidthText);
            const storedHeightText = try numberText(allocator, @ceil(storedHeight * 1.5));
            try temporaries.append(allocator, storedHeightText);
            const define = try std.fmt.allocPrint(allocator, "jpeg:size={s}x{s}", .{ storedWidthText, storedHeightText });
            try temporaries.append(allocator, define);
            try arguments.appendSlice(allocator, &.{ "-define", define });
        }

        try arguments.append(allocator, self.filePath);
        // The operators are read when the command runs, so they are freed at the end of this function, not at the end of the if.
        var transformationArguments: TransformOperations = .{};
        defer transformationArguments.deinit(allocator);
        if (options.transformation) |transformation| {
            transformationArguments = try transformOperations(allocator, transformation);
            try arguments.appendSlice(allocator, transformationArguments.items.items);
        }
        try arguments.appendSlice(allocator, &.{ "-resize", geometry, "-profile", profilePath, "-strip" });

        // Add quality if specified
        if (options.quality) |quality| {
            if (quality < 0 or quality > 100) {
                return errors.throwError("Quality must be between 0 and 100", .{});
            }
            const qualityText = try numberText(allocator, quality);
            try temporaries.append(allocator, qualityText);
            try arguments.appendSlice(allocator, &.{ "-quality", qualityText });
        }

        // Add format specification and output file
        if (options.format != null and options.format.?.len > 0) {
            // For explicit format conversion, specify the format before the output path
            const formatOutput = try std.mem.concat(allocator, u8, &.{ options.format.?, ":", outputPath1 });
            try temporaries.append(allocator, formatOutput);
            try arguments.append(allocator, formatOutput);
        }
        else {
            try arguments.append(allocator, outputPath1);
        }

        var validation: IResizeValidation = .{
            .outputPath1 = outputPath1,
            .outputPath2 = outputPath2,
            .actualOutputPath = outputPath1,
        };

        // The profile is written for this one command and removed after it, whether it worked or not.
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = profilePath,
            .data = srgb_icc_profile,
        }) catch |err| {
            return errors.throwError("Failed to write the sRGB colour profile to {s}: {s}", .{ profilePath, @errorName(err) });
        };
        const result = runToolLogged(allocator, io, log, tools, "magick", arguments.items, .{ .context = &validation, .function = IResizeValidation.validate });
        defer {
            if (result) |toolResult| {
                if (toolResult.stdout.len > 0) {
                    allocator.free(toolResult.stdout);
                }
            } else |_| {}
        }
        try std.Io.Dir.cwd().deleteFile(io, profilePath);
        _ = try result;

        // The caller owns the path returned. The other output path the command may have written is let go.
        if (validation.actualOutputPath.ptr == outputPath2.ptr) {
            allocator.free(outputPath1);
        }
        else {
            allocator.free(outputPath2);
        }
        return validation.actualOutputPath;
    }

    //
    // Extract the dominant color from the image using ImageMagick
    // Returns RGB values as [r, g, b] array
    //
    pub fn getDominantColor(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) ![3]f64 {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        return self.getDominantColorInner(allocator, io, log, tools) catch |err| {
            const reason = try utils.errors.errorToString(allocator, err);
            defer allocator.free(reason);
            return errors.throwError("Failed to extract dominant color: {s}", .{reason});
        };
    }

    //
    // The body of the try block of getDominantColor.
    //
    fn getDominantColorInner(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner) ![3]f64 {
        // Method 1: Simple resize to 1x1 pixel (fastest, good for average color)
        const result = try runToolLogged(allocator, io, log, tools, "magick", &.{ self.filePath, "-resize", "1x1!", "-format", "%[fx:int(mean.r*255)],%[fx:int(mean.g*255)],%[fx:int(mean.b*255)]", "info:" }, null);
        defer if (result.stdout.len > 0) allocator.free(result.stdout);

        const rgbString = utils.js_string.trim(result.stdout);
        var rgbValues: std.ArrayList(f64) = .empty;
        defer rgbValues.deinit(allocator);
        var values = std.mem.splitScalar(u8, rgbString, ',');
        while (values.next()) |value| {
            try rgbValues.append(allocator, parseInt(utils.js_string.trim(value), null));
        }

        var valid = rgbValues.items.len == 3;
        for (rgbValues.items) |value| {
            if (std.math.isNan(value) or value < 0 or value > 255) {
                valid = false;
            }
        }
        if (valid) {
            return .{ rgbValues.items[0], rgbValues.items[1], rgbValues.items[2] };
        }
        return errors.throwError("Invalid RGB values: {s}", .{rgbString});
    }

    //
    // Transform an image with rotation and flip operations. Returns a path the caller owns when there is something
    // to do, or self.filePath (borrowed) when there is not.
    //
    pub fn transform(self: *Image, allocator: std.mem.Allocator, io: std.Io, log: ILog, tools: InProcessRunner, options: IImageTransformation, tempDir: []const u8, uuidGenerator: IUuidGenerator) ![]const u8 {
        if (!pathExists(io, self.filePath)) {
            return errors.throwError("File not found: {s}", .{self.filePath});
        }

        var operations = try transformOperations(allocator, options);
        defer operations.deinit(allocator);

        if (operations.items.items.len > 0) {
            // Transform to a temporary file and return the path.
            const uuid = try uuidGenerator.generate(allocator, io);
            defer allocator.free(uuid);
            const fileName = try std.fmt.allocPrint(allocator, "temp_transform_output_{s}.jpg", .{uuid});
            defer allocator.free(fileName);
            const outputPath = try join(allocator, &.{ tempDir, fileName });
            errdefer allocator.free(outputPath);
            var arguments: std.ArrayList([]const u8) = .empty;
            defer arguments.deinit(allocator);
            try arguments.append(allocator, self.filePath);
            try arguments.appendSlice(allocator, operations.items.items);
            try arguments.append(allocator, outputPath);
            const result = try runToolLogged(allocator, io, log, tools, "magick", arguments.items, null);
            if (result.stdout.len > 0) {
                allocator.free(result.stdout);
            }

            // Check if the output file was created successfully.
            if (!pathExists(io, outputPath)) {
                return errors.throwError("Image transformation failed, output file not created: {s}", .{outputPath});
            }
            return outputPath;
        }
        else {
            // No transformations needed, just return the original file.
            return self.filePath;
        }
    }
};

//
// The ImageMagick operators of a flip and a turn, and the text of a turn that transformOperations allocated with them.
//
const TransformOperations = struct {
    // The operators, in the order they go on the command line.
    items: std.ArrayList([]const u8) = .empty,

    // The text of the turn, when there is one, which deinit frees.
    rotateText: ?[]const u8 = null,

    //
    // Frees the operators and the turn's text.
    //
    fn deinit(self: *TransformOperations, allocator: std.mem.Allocator) void {
        if (self.rotateText) |text| {
            allocator.free(text);
        }
        self.items.deinit(allocator);
    }
};

//
// The ImageMagick operators of a flip and a turn: `-flop` for a horizontal flip, then `-rotate <degrees>`
// for a turn that is not zero. None at all when there is nothing to do.
//
fn transformOperations(allocator: std.mem.Allocator, options: IImageTransformation) !TransformOperations {
    var operations: TransformOperations = .{};
    errdefer operations.deinit(allocator);

    if (options.flipX orelse false) {
        try operations.items.append(allocator, "-flop");
    }

    if (options.rotate) |rotate| {
        if (isTruthy(rotate)) {
            operations.rotateText = try numberText(allocator, rotate);
            try operations.items.appendSlice(allocator, &.{ "-rotate", operations.rotateText.? });
        }
    }

    return operations;
}

//
// JavaScript truthiness of a number.
//
fn isTruthy(value: f64) bool {
    return value != 0 and !std.math.isNan(value);
}

//
// Turns the date of an EXIF date and time into dashes ("2023:12:25 14:30:00" becomes "2023-12-25 14:30:00").
//
pub fn exifDateToDashes(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const result = try allocator.dupe(u8, text);
    if (text.len >= 10 and std.ascii.isDigit(text[0]) and std.ascii.isDigit(text[1]) and std.ascii.isDigit(text[2]) and std.ascii.isDigit(text[3]) and text[4] == ':' and std.ascii.isDigit(text[5]) and std.ascii.isDigit(text[6]) and text[7] == ':' and std.ascii.isDigit(text[8]) and std.ascii.isDigit(text[9])) {
        result[4] = '-';
        result[7] = '-';
    }
    return result;
}

//
// The text of a number as it goes into a command: the number as JavaScript writes it.
//
fn numberText(allocator: std.mem.Allocator, number: f64) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try utils.js_number.writeNumber(&output.writer, number);
    return output.toOwnedSlice();
}
