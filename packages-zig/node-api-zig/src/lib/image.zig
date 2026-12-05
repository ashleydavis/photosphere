const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const serialization_zig = @import("serialization-zig");
const tools = @import("tools-zig");
const media_file_database = @import("media-file-database.zig");
const exif_parser = @import("third-party/exif-parser/parser.zig");
const heic_exif = @import("heic-exif.zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const js_date = serialization_zig.js_date;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const IImageTransformation = utils.image.IImageTransformation;
const ILocation = utils.reverse_geocode.ILocation;
const convertExifCoordinates = utils.reverse_geocode.convertExifCoordinates;
const isLocationInRange = utils.reverse_geocode.isLocationInRange;
const getImageTransformation = utils.image.getImageTransformation;
const readFileHead = node_utils.fs.readFileHead;
const Image = tools.Image;
const IAssetDetails = media_file_database.IAssetDetails;
const IResolution = media_file_database.IResolution;
const DISPLAY_MIN_SIZE = media_file_database.DISPLAY_MIN_SIZE;
const DISPLAY_QUALITY = media_file_database.DISPLAY_QUALITY;
const MICRO_MIN_SIZE = media_file_database.MICRO_MIN_SIZE;
const MICRO_QUALITY = media_file_database.MICRO_QUALITY;
const THUMBNAIL_MIN_SIZE = media_file_database.THUMBNAIL_MIN_SIZE;
const THUMBNAIL_QUALITY = media_file_database.THUMBNAIL_QUALITY;
const errors = utils.errors;

//
// How much of a photo is read to find its EXIF.
//
// EXIF sits in the APP1 segment near the start of a JPEG, and a segment is at most 64 KB, so 256 KB
// covers the header plus any embedded thumbnail comfortably. A photo whose EXIF does not fit falls
// back to a whole-file read, so this number decides how often that happens, not whether the metadata
// is found.
//
const EXIF_HEAD_BYTES = 256 * 1024;

//
// The EXIF date tags, in the order they are preferred.
//
// DateTimeOriginal is when the shutter fired, which is what the date of a photo means to a person.
// DateTimeDigitized is when the image was digitised: the same instant on a digital camera, and the
// scan date for a scanned print. DateTime and ModifyDate are the file's last modification, which an
// edit or a re-encode moves, so they come last and can never displace a real capture date.
//
const EXIF_DATE_TAGS_IN_PRIORITY_ORDER = [_][]const u8{
    "DateTimeOriginal",
    "DateTimeDigitized",
    "DateTime",
    "ModifyDate",
};

//
// Reads the two-digit (or four-digit) number at a position of a date string.
//
fn digitsAt(text: []const u8, start: usize, count: usize) ?i64 {
    var value: i64 = 0;
    for (text[start .. start + count]) |character| {
        if (!std.ascii.isDigit(character)) {
            return null;
        }
        value = value * 10 + (character - '0');
    }
    return value;
}

//
// Turns one EXIF date string into an ISO timestamp, or undefined when it is not a date.
//
// Matches the EXIF date format, "YYYY:MM:DD HH:mm:ss". A "T" is accepted in place of the space, and
// anything trailing (a sub-second field, a timezone offset) is ignored.
//
// EXIF carries no timezone, so the value is read as UTC, which is what this has always done. A
// photo's stored date does not shift because the reader changed.
//
pub fn parseExifDate(allocator: std.mem.Allocator, rawValue: ?BsonValue) !?[]const u8 {
    const value = rawValue orelse return null;
    const untrimmed = switch (value) {
        .string => |text| text,
        else => return null,
    };

    const text = utils.js_string.trim(untrimmed);
    if (text.len < 19 or text[4] != ':' or text[7] != ':' or (text[10] != ' ' and text[10] != 'T') or text[13] != ':' or text[16] != ':') {
        return null;
    }
    const year = digitsAt(text, 0, 4) orelse return null;
    const month = digitsAt(text, 5, 2) orelse return null;
    const day = digitsAt(text, 8, 2) orelse return null;
    const hour = digitsAt(text, 11, 2) orelse return null;
    const minute = digitsAt(text, 14, 2) orelse return null;
    const second = digitsAt(text, 17, 2) orelse return null;

    // Cameras write an all-zero date when the clock has never been set. It matches the pattern and
    // is not a date, and left alone it files the photo in the year zero.
    if (year == 0 or month == 0 or day == 0) {
        return null;
    }

    // Date.UTC reads the years 0 to 99 as 1900 to 1999, so a year below 100 comes back as a different
    // year and the check that the date came back unchanged refuses it.
    if (year < 100) {
        return null;
    }

    if (month > 12 or day > 31 or hour > 23 or minute > 59 or second > 59) {
        return null;
    }

    // Date.UTC rolls a day past the end of its month into the next one, so a date that came back
    // different from what was asked for was never a real date.
    const daysInMonth = std.time.epoch.getDaysInMonth(@intCast(year), @enumFromInt(month));
    if (day > daysInMonth) {
        return null;
    }

    const time = js_date.daysFromCivil(year, month, day) * 86_400_000 + hour * 3_600_000 + minute * 60_000 + second * 1000;
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    try js_date.writeIsoString(&output.writer, time);
    return try output.toOwnedSlice();
}

//
// Picks the date a photo was taken out of its EXIF tags, or undefined when they carry none.
//
// Undefined means the photo's metadata says nothing about when it was taken, and the caller falls
// back to the date of the file itself. Nothing is invented here.
//
pub fn pickExifDate(allocator: std.mem.Allocator, tags: ?BsonDocument) !?[]const u8 {
    const document = tags orelse return null;

    for (EXIF_DATE_TAGS_IN_PRIORITY_ORDER) |tagName| {
        if (try parseExifDate(allocator, document.get(tagName))) |parsed| {
            return parsed;
        }
    }

    return null;
}

//
// The current time in milliseconds.
//
fn dateNow(io: std.Io) f64 {
    return @floatFromInt(std.Io.Clock.real.now(io).toMilliseconds());
}

//
// Gets the details of an image.
//
pub fn getImageDetails(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, filePath: []const u8, tempDir: []const u8, contentType: []const u8, uuidGenerator: IUuidGenerator, logicalPath: []const u8) !IAssetDetails {
    _ = logicalPath;
    // filePath is always a valid file (already extracted if from zip)
    var imagePath = filePath;

    const metadataStartedAt = dateNow(io);
    const imageMetadata = try getImageMetadata(allocator, io, log, imagePath, contentType);
    // The photo date is allocated by the EXIF parse and returned to the caller, which frees it.
    var photoDateOwned = true;
    defer if (photoDateOwned) {
        if (imageMetadata.photoDate) |photoDateText| {
            allocator.free(photoDateText);
        }
    };
    const metadataMs = dateNow(io) - metadataStartedAt;
    const tags: ?BsonDocument = if (imageMetadata.metadata) |metadata| metadata.document else null;
    var imageTransformation = try getImageTransformation(allocator, tags);

    // ImageMagick cannot read a HEIC, so the pictures are made from a JPEG FFmpeg decodes it into, and the size is that JPEG's. FFmpeg
    // has already turned the picture as the HEIC's own rotation and mirroring say, which is what the HEIF format makes binding (the
    // EXIF Orientation of a HEIC is only informative), so the EXIF's turn is not applied on top of it.
    // The decoded copy of a HEIC is a temporary file this function owns.
    var decodedPath: ?[]const u8 = null;
    defer if (decodedPath) |pathToFree| allocator.free(pathToFree);
    if (tools.heic.isHeicContentType(contentType)) {
        const decodedUuid = try uuidGenerator.generate(allocator, io);
        defer allocator.free(decodedUuid);
        const decodedFileName = try std.fmt.allocPrint(allocator, "temp_heic_{s}.jpg", .{decodedUuid});
        defer allocator.free(decodedFileName);
        decodedPath = try std.fs.path.join(allocator, &.{ tempDir, decodedFileName });
        try tools.heic.decodeHeic(allocator, io, log, toolRunner, imagePath, decodedPath.?);
        imagePath = decodedPath.?;
        imageTransformation = null;
    }

    // The EXIF read above went through the JPEG's markers to find the tags, and the frame header
    // that gives the width and height is one of them, so for a photo that carries EXIF the size is
    // already in hand. Asking the image tool as well is a second read of the same file.
    //
    // Anything the parser could not answer for, which is every format that is not JPEG, still asks
    // the tool. That is also what still rejects a file this cannot make an image of.
    const probeStartedAt = dateNow(io);
    var resolution: IResolution = undefined;
    if (imageMetadata.dimensions) |dimensions| {
        resolution = dimensions;
    }
    else {
        // Only the size is asked for. getFileInfo would also run the image tool's EXIF identify for a date that is not
        // used here, a second pass over every PNG, WebP and other non-JPEG imported. A HEIC is the JPEG decoded above by now.
        if (!std.mem.startsWith(u8, contentType, "image/")) {
            return errors.throwError("Unsupported file type: {s}", .{contentType});
        }
        var image = Image.init(imagePath);
        const dimensions = image.getDimensions(allocator, io, log, toolRunner) catch |err| {
            return errors.throwError("Failed to get image info for {s}: {s}\n{s}", .{ imagePath, try utils.errors.errorToString(allocator, err), @errorName(err) });
        };
        resolution = .{ .width = dimensions.width, .height = dimensions.height };
    }
    const probeMs = dateNow(io) - probeStartedAt;

    // The flip and turn the EXIF asks for are made by the command that makes the display picture, not
    // written out first as a whole turned copy, so the resolution is what the picture is once turned.
    if (imageTransformation) |transformation| {
        if (transformation.changeOrientation orelse false) {
            // A copy is swapped, as assigning a literal to resolution would overwrite its width before the height reads it.
            const unswapped = resolution;
            resolution = .{
                .width = unswapped.height,
                .height = unswapped.width,
            };
        }
    }

    // Produced largest first, each from the one before it rather than from the full size original. Only the display is
    // turned, as the thumbnail and the micro are made from it once it already is. resolution is the size of the image at
    // imagePath once turned (the frame header's or the image tool's, swapped for a quarter turn), and each picture after
    // the display is the size the one before it was written at.
    const displayStartedAt = dateNow(io);
    const display = try resizePhoto(allocator, io, log, toolRunner, imagePath, tempDir, resolution, resolution, DISPLAY_MIN_SIZE, uuidGenerator, DISPLAY_QUALITY, imageTransformation);
    const displayPath = display.path;
    var displayPathOwned = true;
    defer if (displayPathOwned) allocator.free(displayPath);
    const displayMs = dateNow(io) - displayStartedAt;

    const thumbnailStartedAt = dateNow(io);
    const thumbnail = try resizePhoto(allocator, io, log, toolRunner, displayPath, tempDir, resolution, display.size, THUMBNAIL_MIN_SIZE, uuidGenerator, THUMBNAIL_QUALITY, null);
    const thumbnailPath = thumbnail.path;
    var thumbnailPathOwned = true;
    defer if (thumbnailPathOwned) allocator.free(thumbnailPath);
    const thumbnailMs = dateNow(io) - thumbnailStartedAt;

    const microStartedAt = dateNow(io);
    const microPath = (try resizePhoto(allocator, io, log, toolRunner, thumbnailPath, tempDir, resolution, thumbnail.size, MICRO_MIN_SIZE, uuidGenerator, MICRO_QUALITY, null)).path;
    var microPathOwned = true;
    defer if (microPathOwned) allocator.free(microPath);
    const microMs = dateNow(io) - microStartedAt;

    // The three paths are returned to the caller, which frees them, so they are not freed here.
    displayPathOwned = false;
    thumbnailPathOwned = false;
    microPathOwned = false;
    photoDateOwned = false;
    return .{
        .resolution = resolution,
        .microPath = microPath,
        .thumbnailPath = thumbnailPath,
        .thumbnailContentType = "image/jpeg",
        .displayPath = displayPath,
        .displayContentType = "image/jpeg",
        .detailTimings = .{
            .metadataMs = metadataMs,
            .probeMs = probeMs,
            .microMs = microMs,
            .thumbnailMs = thumbnailMs,
            .displayMs = displayMs,
        },
        .metadata = imageMetadata.metadata,
        .coordinates = imageMetadata.coordinates,
        .photoDate = imageMetadata.photoDate,
    };
}

//
// What reading a photo's EXIF found.
//
pub const IImageMetadata = struct {
    // Every EXIF tag, as the parser read them.
    metadata: ?BsonValue = null,

    // Where the photo was taken, when the EXIF says so and the position is a real one.
    coordinates: ?ILocation = null,

    // When the photo was taken, from the first EXIF date field that carries one.
    photoDate: ?[]const u8 = null,

    // How big the image is, when the parser found the frame header that says so.
    dimensions: ?IResolution = null,
};

//
// The width and height an EXIF parse found, when it found a usable pair.
//
// The parser reports the size from the JPEG's frame header, which it reads on its way to the EXIF.
// A file whose header it did not reach, or reached and made no sense of, gives nothing here and the
// caller falls back to asking an image tool.
//
pub fn dimensionsFromExif(exif: ?exif_parser.ExifResult) ?IResolution {
    const result = exif orelse return null;
    const imageSize = result.imageSize orelse return null;

    const width: f64 = @floatFromInt(imageSize.width);
    const height: f64 = @floatFromInt(imageSize.height);
    if (width <= 0 or height <= 0) {
        return null;
    }

    return .{
        .width = width,
        .height = height,
    };
}

//
// Parses the EXIF of the bytes of a JPEG the way Photosphere calls exif-parser.
//
fn parseExif(allocator: std.mem.Allocator, fileData: []const u8) !exif_parser.ExifResult {
    var parser = exif_parser.Parser.create(fileData);
    _ = parser.enableSimpleValues(false);
    return parser.parse(allocator);
}

//
// Whether a tag value counts as set (arrays and objects always do).
//
fn isTruthy(value: ?BsonValue) bool {
    const actual = value orelse return false;
    return switch (actual) {
        .number, .double => |number| number != 0 and !std.math.isNan(number),
        .int32 => |number| number != 0,
        .string => |text| text.len > 0,
        .undefined, .null => false,
        .boolean => |boolean| boolean,
        else => true,
    };
}

//
// The body of the try block of getImageMetadata.
//
fn readImageMetadata(allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IImageMetadata {
    // Only the head of the file, not the whole photo.
    //
    // EXIF lives in the APP1 segment near the start of a JPEG. A photo whose EXIF does not fit in the
    // head falls back to the whole file below, so nothing is lost when this guess is wrong; it is only
    // slower for that photo.
    var fileData = try readFileHead(allocator, io, filePath, EXIF_HEAD_BYTES);
    defer allocator.free(fileData);
    var exif = try parseExif(allocator, fileData);

    if (exif.tags.fields.items.len == 0) {
        // The head held nothing: free it and its parse, then read the whole file.
        exif.tags.deinit(allocator);
        allocator.free(fileData);
        fileData = try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
        exif = try parseExif(allocator, fileData);
    }
    // The metadata document the result carries belongs to the caller from here, and is this call's to free when the
    // tags cannot be turned into metadata.
    return metadataFromExif(log, allocator, exif, filePath) catch |err| {
        exif.tags.deinit(allocator);
        return err;
    };
}

//
// The body of the try block of getImageMetadata for a HEIC, whose EXIF is an item of the file rather than a JPEG segment. A HEIC with
// no EXIF item has no metadata.
//
fn readHeicMetadata(allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8) !IImageMetadata {
    const fileData = try std.Io.Dir.cwd().readFileAlloc(io, filePath, allocator, .unlimited);
    defer allocator.free(fileData);
    const exifJpeg = try heic_exif.exifAsJpeg(allocator, fileData) orelse {
        return .{};
    };
    defer allocator.free(exifJpeg);
    var exif = try parseExif(allocator, exifJpeg);
    return metadataFromExif(log, allocator, exif, filePath) catch |err| {
        exif.tags.deinit(allocator);
        return err;
    };
}

//
// What a photo's parsed EXIF says: every tag, where it was taken when that is a real position, when it was taken, and its size when
// the parser found the JPEG frame header that gives it.
//
fn metadataFromExif(log: ILog, allocator: std.mem.Allocator, exif: exif_parser.ExifResult, filePath: []const u8) !IImageMetadata {
    var coordinates: ?ILocation = null;
    if (isTruthy(exif.tags.get("GPSLatitude")) and isTruthy(exif.tags.get("GPSLongitude"))) {
        coordinates = try convertExifCoordinates(exif.tags);
        if (!isLocationInRange(coordinates.?)) {
            const message = try std.fmt.allocPrint(allocator, "Ignoring out of range GPS coordinates: lat {d}, lng {d}, for asset {s}.", .{ coordinates.?.lat, coordinates.?.lng, filePath });
            defer allocator.free(message);
            log.err(message);
            coordinates = null;
        }
    }

    const photoDate = try pickExifDate(allocator, exif.tags);

    return .{
        .metadata = .{ .document = exif.tags },
        .coordinates = coordinates,
        .photoDate = photoDate,
        .dimensions = dimensionsFromExif(exif),
    };
}

//
// Gets the metadata from the image.
//
pub fn getImageMetadata(allocator: std.mem.Allocator, io: std.Io, log: ILog, filePath: []const u8, contentType: []const u8) !IImageMetadata {
    if (std.mem.eql(u8, contentType, "image/jpeg") or std.mem.eql(u8, contentType, "image/jpg")) {
        return readImageMetadata(allocator, io, log, filePath) catch |err| {
            const message = try std.fmt.allocPrint(allocator, "Failed to get exif data from {s}", .{filePath});
            defer allocator.free(message);
            log.exception(message, err);

            return .{};
        };
    }
    else if (tools.heic.isHeicContentType(contentType)) {
        return readHeicMetadata(allocator, io, log, filePath) catch |err| {
            const message = try std.fmt.allocPrint(allocator, "Failed to get exif data from {s}", .{filePath});
            defer allocator.free(message);
            log.exception(message, err);

            return .{};
        };
    }
    else {
        return .{};
    }
}

//
// Rounds half up.
//
fn jsRound(value: f64) f64 {
    return @floor(value + 0.5);
}

//
// The box an image of the resolution given is resized into: the short side minSize and the long side
// trunc(long / short * minSize).
//
fn resizeBox(resolution: IResolution, minSize: f64) IResolution {
    if (resolution.width > resolution.height) {
        return .{
            .width = @trunc((resolution.width / resolution.height) * minSize),
            .height = minSize,
        };
    }
    else {
        return .{
            .width = minSize,
            .height = @trunc((resolution.height / resolution.width) * minSize),
        };
    }
}

//
// The size ImageMagick's `-resize <box>` gives an image of the size given: scaled by the smaller of the two scales the
// sides need, each side rounded half up and at least 1, and left alone when it is already the box's size. It is the
// arithmetic of ParseMetaGeometry in the bundled ImageMagick's MagickCore/geometry.c, done in the same doubles.
//
pub fn fitInBox(size: IResolution, box: IResolution) IResolution {
    if (size.width == box.width and size.height == box.height) {
        return size;
    }
    var scale = box.width / size.width;
    if (scale > box.height / size.height) {
        scale = box.height / size.height;
    }
    return .{
        .width = @max(@floor(scale * size.width + 0.5), 1),
        .height = @max(@floor(scale * size.height + 0.5), 1),
    };
}

//
// Resize an image, flipping and turning it first when a transformation is given. The resolution is the
// image's once it has been turned.
//
pub fn resizeImage(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, inputPath: []const u8, tempDir: []const u8, resolution: IResolution, minSize: f64, uuidGenerator: IUuidGenerator, quality: f64, transformation: ?IImageTransformation) ![]const u8 {
    const box = resizeBox(resolution, minSize);
    var image = Image.init(inputPath);
    return image.resize(allocator, io, log, toolRunner, .{ .width = box.width, .height = box.height, .quality = jsRound(quality), .format = "jpeg", .ext = "jpg", .transformation = transformation }, tempDir, uuidGenerator);
}

//
// A picture resizePhoto wrote.
//
pub const IResizedPhoto = struct {
    // The file it was written to.
    path: []const u8,

    // Its width and height.
    size: IResolution,
};

//
// Resize a photo whose real size is known, decoding a JPEG at a reduced size on the way, to the size resizeImage would
// give it, flipping and turning it first when a transformation is given. inputSize is the photo's size once turned.
//
// The size is worked out here, as ImageMagick fits inputSize into the box, and written as an exact size (`WxH!`) rather
// than as the box. libjpeg rounds each side of the reduced image up, which shifts its proportions a little, and the box
// is built in the image's own proportions, so fitting the reduced image into it can come out a pixel short on one side:
// the 1111x1000 display of a 100x90 PNG, decoded at 556x500 and fitted into 333x300, is 333x299 rather than 333x300.
//
pub fn resizePhoto(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, inputPath: []const u8, tempDir: []const u8, resolution: IResolution, inputSize: IResolution, minSize: f64, uuidGenerator: IUuidGenerator, quality: f64, transformation: ?IImageTransformation) !IResizedPhoto {
    const size = fitInBox(inputSize, resizeBox(resolution, minSize));
    var image = Image.init(inputPath);
    const path = try image.resize(allocator, io, log, toolRunner, .{ .width = size.width, .height = size.height, .quality = jsRound(quality), .format = "jpeg", .ext = "jpg", .maintainAspectRatio = false, .reducedJpegDecode = true, .transformation = transformation }, tempDir, uuidGenerator);
    return .{
        .path = path,
        .size = size,
    };
}

//
// Transforms an image.
//
pub fn transformImage(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, inputPath: []const u8, tempDir: []const u8, options: IImageTransformation, uuidGenerator: IUuidGenerator) ![]const u8 {
    var image = Image.init(inputPath);
    return image.transform(allocator, io, log, toolRunner, options, tempDir, uuidGenerator);
}
