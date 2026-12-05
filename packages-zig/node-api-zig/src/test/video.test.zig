const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const media_tools = @import("media-tools-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const MemoryLog = @import("utils-zig").memory_log.MemoryLog;
const test_environment = @import("test-environment.zig");
const getVideoDetails = node_api.video.getVideoDetails;
const TestUuidGenerator = node_utils.test_uuid_generator.TestUuidGenerator;
const MediaTools = media_tools.MediaTools;

//
// Frees the paths, the date and the metadata of the details a video's scan produced.
//
fn deinitDetails(allocator: std.mem.Allocator, details: node_api.media_file_database.IAssetDetails) void {
    allocator.free(details.microPath);
    allocator.free(details.thumbnailPath);
    if (details.displayPath) |displayPath| {
        allocator.free(displayPath);
    }
    if (details.photoDate) |photoDate| {
        allocator.free(photoDate);
    }
    if (details.metadata) |metadata| {
        var document = metadata;
        document.deinit(allocator);
    }
}

//
// These cover what getVideoDetails produces for the checked in test video.
//

test "gets the resolution, duration and derived images of a video" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "video-details");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);

    const details = try getVideoDetails(allocator, io, log, runner, "../test/multiple-files/test.mp4", tempDir, "video/mp4", generator.uuidGenerator(), "test.mp4");
    defer deinitDetails(allocator, details);

    try std.testing.expect(details.resolution.width > 0);
    try std.testing.expect(details.resolution.height > 0);
    try std.testing.expect(details.duration.? > 0);
    try std.testing.expectEqualStrings("image/jpeg", details.thumbnailContentType);
    try std.testing.expect(details.displayPath == null);
    try std.testing.expect(test_files.fileExists(io, details.thumbnailPath));
    try std.testing.expect(test_files.fileExists(io, details.microPath));
}

test "reads the date of a video from the JSON file beside it when the video has none" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "video-json-date");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);
    const videoPath = try std.fs.path.join(allocator, &.{ tempDir, "video.mp4" });
    defer allocator.free(videoPath);
    const videoContents = try test_files.readFile(allocator, io, "../test/multiple-files/test.mp4");
    defer allocator.free(videoContents);
    try test_files.writeFile(io, videoPath, videoContents);
    const jsonPath = try std.mem.concat(allocator, u8, &.{ videoPath, ".json" });
    defer allocator.free(jsonPath);
    try test_files.writeFile(io, jsonPath, "{\"photoTakenTime\":{\"timestamp\":\"1700000000\"}}");

    const details = try getVideoDetails(allocator, io, log, runner, videoPath, tempDir, "video/mp4", generator.uuidGenerator(), "video.mp4");
    defer deinitDetails(allocator, details);

    // The test video carries no date of its own, so the JSON file's is used.
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", details.photoDate.?);
}

//
// Gets the details of a copy of the test video with the given JSON file beside it.
//
fn detailsWithJson(log: ILog, allocator: std.mem.Allocator, name: []const u8, json: []const u8) !node_api.media_file_database.IAssetDetails {
    const io = std.testing.io;
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const tempDir = try temp_dirs.makeTempDir(allocator, io, name);
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);
    const videoPath = try std.fs.path.join(allocator, &.{ tempDir, "video.mp4" });
    defer allocator.free(videoPath);
    const videoContents = try test_files.readFile(allocator, io, "../test/multiple-files/test.mp4");
    defer allocator.free(videoContents);
    try test_files.writeFile(io, videoPath, videoContents);
    const jsonPath = try std.mem.concat(allocator, u8, &.{ videoPath, ".json" });
    defer allocator.free(jsonPath);
    try test_files.writeFile(io, jsonPath, json);
    return getVideoDetails(allocator, io, log, runner, videoPath, tempDir, "video/mp4", generator.uuidGenerator(), "video.mp4");
}

test "a JSON timestamp is read as an integer, from an array or a hex string" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    // An array of one string reads as that string, "1700000000".
    const fromArray = try detailsWithJson(log, allocator, "video-json-array", "{\"photoTakenTime\":{\"timestamp\":[\"1700000000\"]}}");
    defer deinitDetails(allocator, fromArray);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.000Z", fromArray.photoDate.?);

    // The hex string "0x10" is 16.
    const fromHex = try detailsWithJson(log, allocator, "video-json-hex", "{\"photoTakenTime\":{\"timestamp\":\"0x10\"}}");
    defer deinitDetails(allocator, fromHex);
    try std.testing.expectEqualStrings("1970-01-01T00:00:16.000Z", fromHex.photoDate.?);
}

test "a JSON timestamp that is not a number leaves the video undated rather than failing it" {
    const log = utils.mute_log.MuteLog.init();
    const test_env = try test_environment.setupEnvironment(std.testing.io);
    defer test_env.deinit(log);
    const allocator = std.testing.allocator;

    // The code under test logs the failures below; a passing test must write nothing to stderr, so the log is muted.

    // parseInt({}) is NaN, and dayjs.unix(NaN).toISOString() throws, which is caught and logged.
    const details = try detailsWithJson(log, allocator, "video-json-object", "{\"photoTakenTime\":{\"timestamp\":{\"seconds\":1}}}");
    defer deinitDetails(allocator, details);
    try std.testing.expect(details.photoDate == null);

    // A number of seconds too large for a Date is an Invalid Date too.
    const tooLate = try detailsWithJson(log, allocator, "video-json-too-late", "{\"photoTakenTime\":{\"timestamp\":\"99999999999999999999999\"}}");
    defer deinitDetails(allocator, tooLate);
    try std.testing.expect(tooLate.photoDate == null);
}

//
// A JSON file beside a video, and the photo date getVideoDetails takes from it.
//
const IJsonDateCase = struct {
    // The contents of the JSON file.
    json: []const u8,

    // The photo date, or null when there is none.
    photoDate: ?[]const u8,

    // What is logged about it, or null when nothing is expected.
    logged: ?[]const u8,
};

test "reads what it can of the JSON file beside a video, as dayjs.unix(parseInt(timestamp)) does" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "video-json-cases");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);

    // A QuickTime file keeps a location tag as written, and has no date of its own. The first place the location
    // matches /([+-]\d+\.\d+)([+-]\d+\.\d+)/ is "+1.5-2.5".
    const videoPath = try std.fs.path.join(allocator, &.{ tempDir, "video.mov" });
    defer allocator.free(videoPath);
    const made = try std.process.run(allocator, io, .{ .argv = &.{ "ffmpeg", "-v", "quiet", "-f", "lavfi", "-i", "color=c=red:s=32x16:r=10:d=1", "-metadata", "location=+5 +5. -1.5x +1.5-2.5/", "-pix_fmt", "yuv420p", "-y", videoPath } });
    defer allocator.free(made.stdout);
    defer allocator.free(made.stderr);
    try std.testing.expect(made.term == .exited and made.term.exited == 0);
    const jsonPath = try std.mem.concat(allocator, u8, &.{ videoPath, ".json" });
    defer allocator.free(jsonPath);

    const cases = [_]IJsonDateCase{
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":1700000000.7}}", .photoDate = "2023-11-14T22:13:20.000Z", .logged = "Parsed date 2023-11-14T22:13:20.000Z from timestamp 1700000000 in JSON file " },
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":[\"1700000000\",5]}}", .photoDate = "2023-11-14T22:13:20.000Z", .logged = null },
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":true}}", .photoDate = null, .logged = "Failed to parse date true from JSON file " },
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":\"99999999999999\"}}", .photoDate = null, .logged = "Failed to parse date 99999999999999 from JSON file " },
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":{\"a\":1}}}", .photoDate = null, .logged = "Failed to parse date [object Object] from JSON file " },
        .{ .json = "{\"photoTakenTime\":\"yesterday\"}", .photoDate = null, .logged = null },
        .{ .json = "{\"photoTakenTime\":{\"timestamp\":\"\"}}", .photoDate = null, .logged = null },
        .{ .json = "[1]", .photoDate = null, .logged = null },
    };
    for (cases) |expected| {
        errdefer std.debug.print("case: {s}\n", .{expected.json});
        try test_files.writeFile(io, jsonPath, expected.json);
        const memory = try MemoryLog.init(std.testing.allocator, .{
            .verbose = true,
            .debug = false,
            .tools = false,
        });
        defer memory.deinit();
        const details = getVideoDetails(allocator, io, memory.log, runner, videoPath, tempDir, "video/quicktime", generator.uuidGenerator(), "video.mov");

        const result = try details;
        defer deinitDetails(allocator, result);
        if (expected.photoDate) |photoDate| {
            try std.testing.expectEqualStrings(photoDate, result.photoDate.?);
        }
        else {
            try std.testing.expect(result.photoDate == null);
        }
        if (expected.logged) |logged| {
            const everything = try std.mem.concat(allocator, u8, &.{ memory.stdout(), memory.stderr() });
            defer allocator.free(everything);
            const expectedLogText = try std.mem.concat(allocator, u8, &.{ logged, jsonPath });
            defer allocator.free(expectedLogText);
            try std.testing.expect(std.mem.indexOf(u8, everything, expectedLogText) != null);
        }
        try std.testing.expect(result.coordinates != null);
        try std.testing.expectEqual(@as(f64, 1.5), result.coordinates.?.lat);
        try std.testing.expectEqual(@as(f64, -2.5), result.coordinates.?.lng);
    }
}

test "a JSON file beside a video that holds null fails the video, as reading a property of null does" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    const tempDir = try temp_dirs.makeTempDir(allocator, io, "video-json-null");
    defer allocator.free(tempDir);
    defer temp_dirs.removeTempDir(io, tempDir);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);
    const videoPath = try std.fs.path.join(allocator, &.{ tempDir, "video.mp4" });
    defer allocator.free(videoPath);
    const videoContents = try test_files.readFile(allocator, io, "../test/multiple-files/test.mp4");
    defer allocator.free(videoContents);
    try test_files.writeFile(io, videoPath, videoContents);
    const jsonPath = try std.mem.concat(allocator, u8, &.{ videoPath, ".json" });
    defer allocator.free(jsonPath);
    try test_files.writeFile(io, jsonPath, "null");

    try std.testing.expectError(error.Thrown, getVideoDetails(allocator, io, log, runner, videoPath, tempDir, "video/mp4", generator.uuidGenerator(), "video.mp4"));
    try std.testing.expectEqualStrings("null is not an object (evaluating 'photoData.photoTakenTime')", utils.errors.lastErrorMessage());
}

test "getVideoDetails refuses a content type that is not a video" {
    const log = utils.mute_log.MuteLog.init();
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    const runner = mediaTools.runner();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var generator = try TestUuidGenerator.init(allocator);
    defer generator.deinit(allocator);

    try std.testing.expectError(error.Thrown, getVideoDetails(allocator, io, log, runner, "../test/multiple-files/test.mp4", "unused", "application/octet-stream", generator.uuidGenerator(), "test.mp4"));
    try std.testing.expectEqualStrings("Unsupported file type: application/octet-stream", utils.errors.lastErrorMessage());
}
