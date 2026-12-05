const std = @import("std");
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const tools = @import("tools-zig");
const media_tools = @import("media-tools-zig");
const MediaTools = media_tools.MediaTools;

test "verifyFfprobe and verifyFfmpeg find the ffprobe and ffmpeg built into the program" {
    const log = MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var mediaTools = try MediaTools.init();
    defer mediaTools.deinit();
    var ffprobeStatus = try tools.Video.verifyFfprobe(allocator, io, log, mediaTools.runner());
    defer ffprobeStatus.deinit(allocator);
    var ffmpegStatus = try tools.Video.verifyFfmpeg(allocator, io, log, mediaTools.runner());
    defer ffmpegStatus.deinit(allocator);
    try std.testing.expect(ffprobeStatus.available);
    try std.testing.expect(ffprobeStatus.version != null);
    try std.testing.expect(ffprobeStatus.@"error" == null);
    try std.testing.expect(ffmpegStatus.available);
    try std.testing.expect(ffmpegStatus.version != null);
    try std.testing.expect(ffmpegStatus.@"error" == null);
}
