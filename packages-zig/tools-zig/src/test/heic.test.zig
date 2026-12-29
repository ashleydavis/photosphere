const std = @import("std");
const inherited_environment = @import("inherited-environment.zig");
const builtin = @import("builtin");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const utils = @import("utils-zig");
const tools = @import("tools-zig");
const media_tools = @import("media-tools-zig");
const heic = tools.heic;
const FakeToolRunner = @import("fake-tool-runner.zig").FakeToolRunner;

const MediaTools = media_tools.MediaTools;

// The HEIC the tests read, relative to the directory the tests run in: a 2x2 grid of 512 pixel tiles trimmed to 1000x700, made by
// scripts/make-heic-test-image.ts.
const test_heic = "../test/heic/tiled.heic";

//
// The path of a file in a test's temporary directory.
//
fn tempFilePath(allocator: std.mem.Allocator, tmp_dir: std.testing.TmpDir, name: []const u8) ![]const u8 {
    const current_path = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(current_path);
    return try std.fs.path.join(allocator, &.{ current_path, ".zig-cache", "tmp", &tmp_dir.sub_path, name });
}

test "isHeicContentType is true for HEIC and HEIF still pictures and nothing else" {
    try std.testing.expect(heic.isHeicContentType("image/heic"));
    try std.testing.expect(heic.isHeicContentType("image/heif"));
    try std.testing.expect(heic.isHeicContentType("IMAGE/HEIC"));
    try std.testing.expect(!heic.isHeicContentType("image/heic-sequence"));
    try std.testing.expect(!heic.isHeicContentType("image/jpeg"));
    try std.testing.expect(!heic.isHeicContentType("video/quicktime"));
}

test "dimensionsFromProbe takes the size of a tile grid, and of the one picture when there is no grid" {
    const allocator = std.testing.allocator;

    // What ffprobe reports for a grid: its tiles as streams of their own size, and the grid as a stream group with the picture's size.
    const grid =
        \\{"streams":[{"codec_type":"video","width":512,"height":512}],
        \\ "stream_groups":[{"type":"Tile Grid","components":[{"nb_tiles":4,"coded_width":1024,"coded_height":1024,"width":1000,"height":700}]}]}
    ;
    try std.testing.expectEqual(tools.types.Dimensions{
        .width = 1000,
        .height = 700,
    }, try heic.dimensionsFromProbe(allocator, grid));

    const single =
        \\{"streams":[{"codec_type":"audio"},{"codec_type":"video","width":640,"height":480}],"stream_groups":[]}
    ;
    try std.testing.expectEqual(tools.types.Dimensions{
        .width = 640,
        .height = 480,
    }, try heic.dimensionsFromProbe(allocator, single));
}

test "dimensionsFromProbe fails loudly on a report it cannot take a size from" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(error.Thrown, heic.dimensionsFromProbe(allocator, "not json"));
    try std.testing.expectError(error.Thrown, heic.dimensionsFromProbe(allocator, "{\"streams\":[]}"));
    try std.testing.expectError(error.Thrown, heic.dimensionsFromProbe(allocator, "{\"streams\":[{\"codec_type\":\"video\",\"width\":0,\"height\":480}]}"));
    try std.testing.expectError(error.Thrown, heic.dimensionsFromProbe(allocator, "{\"stream_groups\":[{\"type\":\"Tile Grid\",\"components\":[]}]}"));
}

test "getHeicInfo reads the size of a tiled HEIC with the bundled ffprobe" {
    const log = MuteLog.init();
    var mediaTools = try MediaTools.init();
    const environment = try inherited_environment.inherit(std.testing.allocator);
    defer inherited_environment.restore(std.testing.allocator, environment);
    defer mediaTools.deinit();

    const info = try heic.getHeicInfo(std.testing.allocator, std.testing.io, log, mediaTools.runner(), test_heic);
    try std.testing.expectEqual(@as(f64, 1000), info.dimensions.width);
    try std.testing.expectEqual(@as(f64, 700), info.dimensions.height);
}

test "decodeHeic joins and trims the tiles of a HEIC into a JPEG of the picture's size" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var mediaTools = try MediaTools.init();
    const environment = try inherited_environment.inherit(std.testing.allocator);
    defer inherited_environment.restore(std.testing.allocator, environment);
    defer mediaTools.deinit();
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const outputPath = try tempFilePath(allocator, tmp_dir, "decoded.jpg");
    defer allocator.free(outputPath);
    try heic.decodeHeic(allocator, std.testing.io, log, mediaTools.runner(), test_heic, outputPath);

    // The bundled ImageMagick reads the JPEG FFmpeg wrote, at the size of the whole picture, not of a tile.
    const info = (try tools.getFileInfo(allocator, std.testing.io, log, mediaTools.runner(), outputPath, "image/jpeg")).?;
    try std.testing.expectEqual(@as(f64, 1000), info.dimensions.width);
    try std.testing.expectEqual(@as(f64, 700), info.dimensions.height);

    // A second decode to the same path is refused rather than overwriting it.
    try std.testing.expectError(error.Thrown, heic.decodeHeic(allocator, std.testing.io, log, mediaTools.runner(), test_heic, outputPath));
}

test "getFileInfo reads a HEIC with ffprobe rather than ImageMagick" {
    const log = MuteLog.init();
    var mediaTools = try MediaTools.init();
    const environment = try inherited_environment.inherit(std.testing.allocator);
    defer inherited_environment.restore(std.testing.allocator, environment);
    defer mediaTools.deinit();

    const info = (try tools.getFileInfo(std.testing.allocator, std.testing.io, log, mediaTools.runner(), test_heic, "image/heic")).?;
    try std.testing.expectEqual(@as(f64, 1000), info.dimensions.width);
    try std.testing.expectEqual(@as(f64, 700), info.dimensions.height);
}

test "getHeicInfo and decodeHeic work on a HEIC whose name holds $, a backtick and a double quote" {
    // The goal is to show that a path holding a space, `$`, a backtick and `"` reaches ffprobe and ffmpeg unchanged, as the source
    // and as the output. The method is to copy the tiled HEIC under such a name, read its size, and decode it to a JPEG with such a
    // name.
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    var mediaTools = try MediaTools.init();
    const environment = try inherited_environment.inherit(std.testing.allocator);
    defer inherited_environment.restore(std.testing.allocator, environment);
    defer mediaTools.deinit();
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    errdefer std.debug.print("The last error: {s}\n", .{utils.errors.lastErrorMessage()});

    // `"` is a reserved character in Windows file names, so it is left out there.
    const specialName = if (builtin.os.tag == .windows) "Trip $5 `a`" else "Trip $5 `a` \"b\"";
    const heicPath = try tempFilePath(allocator, tmp_dir, specialName ++ ".heic");
    defer allocator.free(heicPath);
    try std.Io.Dir.cwd().copyFile(test_heic, std.Io.Dir.cwd(), heicPath, std.testing.io, .{});

    const info = try heic.getHeicInfo(allocator, std.testing.io, log, mediaTools.runner(), heicPath);
    try std.testing.expectEqual(@as(f64, 1000), info.dimensions.width);
    try std.testing.expectEqual(@as(f64, 700), info.dimensions.height);

    const outputPath = try tempFilePath(allocator, tmp_dir, specialName ++ ".jpg");
    defer allocator.free(outputPath);
    try heic.decodeHeic(allocator, std.testing.io, log, mediaTools.runner(), heicPath, outputPath);
    const decoded = (try tools.getFileInfo(allocator, std.testing.io, log, mediaTools.runner(), outputPath, "image/jpeg")).?;
    try std.testing.expectEqual(@as(f64, 1000), decoded.dimensions.width);
    try std.testing.expectEqual(@as(f64, 700), decoded.dimensions.height);
}

//
// Goal: a HEIC is decoded with one thread for each part of FFmpeg, so its memory does not grow with the number of cores.
// Method: records the arguments given to a mock ffmpeg, which writes no picture, so the decode then fails.
//
test "decodeHeic runs each part of ffmpeg with one thread" {
    const allocator = std.testing.allocator;
    var fakeTools = FakeToolRunner.init(allocator, &.{
        .{
            .name = "ffmpeg",
            .output = "",
        },
    });
    defer fakeTools.deinit();
    try std.testing.expectError(error.Thrown, heic.decodeHeic(allocator, std.testing.io, MuteLog.init(), fakeTools.runner(), test_heic, "out.jpg"));
    try std.testing.expectEqualStrings("-v error -filter_complex_threads 1 -threads 1 -i ../test/heic/tiled.heic -frames:v 1 -threads 1 -q:v 2 out.jpg", try fakeTools.argumentsOf("ffmpeg"));
}
