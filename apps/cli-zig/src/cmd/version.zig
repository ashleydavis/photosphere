const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const node_utils = @import("node-utils-zig");
const merkle_tree = @import("merkle-tree-zig");
const pc = @import("../lib/picocolors.zig");
const config = @import("../lib/config.zig");
const getBuiltInToolVersions = @import("tools.zig").getBuiltInToolVersions;
const version = config.version;
const buildMetadata = config.buildMetadata;
const getCacheDir = node_utils.fs.getCacheDir;
const getConfigDir = node_utils.fs.getConfigDir;
const getProcessTmpDir = node_utils.fs.getProcessTmpDir;
const InProcessRunner = node_utils.in_process_tools.InProcessRunner;
const join = node_utils.path.join;
const CURRENT_DATABASE_VERSION = merkle_tree.merkle_tree.CURRENT_DATABASE_VERSION;

//
// Formats a message into the allocator.
//
fn text(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}

//
// Formats the version and build metadata for the version line, such as
// "v0.0.9 | nightly | dev". A version that starts with a digit gets a "v" prefix.
//
pub fn formatBuildVersion(allocator: std.mem.Allocator, versionText: []const u8, metadata: config.IBuildMetadata) ![]const u8 {
    const displayVersion = if (versionText.len > 0 and std.ascii.isDigit(versionText[0]))
        try std.fmt.allocPrint(allocator, "v{s}", .{versionText})
    else
        try allocator.dupe(u8, versionText);
    defer allocator.free(displayVersion);
    const buildType = if (metadata.isNightly) "nightly" else "release";
    const buildMode = if (metadata.isDev) "dev" else "release";
    return std.fmt.allocPrint(allocator, "{s} | {s} | {s}", .{ displayVersion, buildType, buildMode });
}

//
// Command that displays version information for psi and its dependencies.
// toolRunner runs the ImageMagick and FFmpeg built into the program, whose versions are shown.
//
pub fn versionCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, toolRunner: InProcessRunner, config_path: []const u8, state_path: []const u8) !void {

    log.info("");
    const message_31_1 = try pc.bold(allocator, "📋 Version Information\n");
    defer allocator.free(message_31_1);
    log.info(message_31_1);

    // Show psi version
    const buildVersion = try formatBuildVersion(allocator, version, buildMetadata);
    defer allocator.free(buildVersion);
    const message_34_1 = try pc.bold(allocator, "Photosphere");
    defer allocator.free(message_34_1);
    const message_34_2 = try pc.green(allocator, buildVersion);
    defer allocator.free(message_34_2);
    const message_34_3 = try text(allocator, "{s}:      {s}", .{ message_34_1, message_34_2 });
    defer allocator.free(message_34_3);
    log.info(message_34_3);

    // Show database version
    const message_37_1 = try pc.bold(allocator, "Database version");
    defer allocator.free(message_37_1);
    const message_37_2 = try text(allocator, "{d}", .{CURRENT_DATABASE_VERSION});
    defer allocator.free(message_37_2);
    const message_37_3 = try pc.green(allocator, message_37_2);
    defer allocator.free(message_37_3);
    const message_37_4 = try text(allocator, "{s}: {s}", .{ message_37_1, message_37_3 });
    defer allocator.free(message_37_4);
    log.info(message_37_4);

    // Show build information
    const message_41_1 = try pc.bold(allocator, "Commit");
    defer allocator.free(message_41_1);
    const message_41_2 = try pc.cyan(allocator, buildMetadata.commitHash);
    defer allocator.free(message_41_2);
    const message_41_3 = try text(allocator, "{s}:           {s}", .{ message_41_1, message_41_2 });
    defer allocator.free(message_41_3);
    log.info(message_41_3);
    const message_43_1 = try pc.bold(allocator, "Date");
    defer allocator.free(message_43_1);
    const message_43_2 = try pc.dim(allocator, buildMetadata.buildDate);
    defer allocator.free(message_43_2);
    const message_43_3 = try text(allocator, "{s}:             {s}", .{ message_43_1, message_43_2 });
    defer allocator.free(message_43_3);
    log.info(message_43_3);

    // The versions of the tools built into the program
    const toolVersions = try getBuiltInToolVersions(allocator, io, log, toolRunner);
    defer toolVersions.deinit(allocator);

    log.info("");
    const message_55_1 = try pc.bold(allocator, "Dependencies:");
    defer allocator.free(message_55_1);
    log.info(message_55_1);
    const message_56_1 = try pc.bold(allocator, "ImageMagick (magick)");
    defer allocator.free(message_56_1);
    const message_56_2 = try pc.green(allocator, toolVersions.magick);
    defer allocator.free(message_56_2);
    const message_56_3 = try text(allocator, "  {s}: {s}", .{ message_56_1, message_56_2 });
    defer allocator.free(message_56_3);
    log.info(message_56_3);
    const message_57_1 = try pc.bold(allocator, "ffmpeg");
    defer allocator.free(message_57_1);
    const message_57_2 = try pc.green(allocator, toolVersions.ffmpeg);
    defer allocator.free(message_57_2);
    const message_57_3 = try text(allocator, "  {s}: {s}", .{ message_57_1, message_57_2 });
    defer allocator.free(message_57_3);
    log.info(message_57_3);
    const message_58_1 = try pc.bold(allocator, "ffprobe");
    defer allocator.free(message_58_1);
    const message_58_2 = try pc.green(allocator, toolVersions.ffprobe);
    defer allocator.free(message_58_2);
    const message_58_3 = try text(allocator, "  {s}: {s}", .{ message_58_1, message_58_2 });
    defer allocator.free(message_58_3);
    log.info(message_58_3);

    log.info("");

    const message_62_1 = try pc.bold(allocator, "Directories:");
    defer allocator.free(message_62_1);
    log.info(message_62_1);
    const configDir = try getConfigDir(allocator);
    defer allocator.free(configDir);
    const message_64_1 = try pc.bold(allocator, "Config");
    defer allocator.free(message_64_1);
    const message_64_2 = try pc.cyan(allocator, configDir);
    defer allocator.free(message_64_2);
    const message_64_3 = try text(allocator, "  {s}: {s}", .{ message_64_1, message_64_2 });
    defer allocator.free(message_64_3);
    log.info(message_64_3);
    const message_65_1 = try pc.bold(allocator, "Config file");
    defer allocator.free(message_65_1);
    const message_65_2 = try pc.cyan(allocator, config_path);
    defer allocator.free(message_65_2);
    const message_65_3 = try text(allocator, "  {s}: {s}", .{ message_65_1, message_65_2 });
    defer allocator.free(message_65_3);
    log.info(message_65_3);
    const message_66_1 = try pc.bold(allocator, "State file");
    defer allocator.free(message_66_1);
    const message_66_2 = try pc.cyan(allocator, state_path);
    defer allocator.free(message_66_2);
    const message_66_3 = try text(allocator, "  {s}: {s}", .{ message_66_1, message_66_2 });
    defer allocator.free(message_66_3);
    log.info(message_66_3);
    const message_67_1 = try pc.bold(allocator, "Temp");
    defer allocator.free(message_67_1);
    const message_67_2 = try getProcessTmpDir(allocator, io);
    defer allocator.free(message_67_2);
    const message_67_3 = try join(allocator, &.{ message_67_2, "photosphere" });
    defer allocator.free(message_67_3);
    const message_67_4 = try pc.cyan(allocator, message_67_3);
    defer allocator.free(message_67_4);
    const message_67_5 = try text(allocator, "  {s}: {s}", .{ message_67_1, message_67_4 });
    defer allocator.free(message_67_5);
    log.info(message_67_5);
    const message_68_1 = try pc.bold(allocator, "Log files");
    defer allocator.free(message_68_1);
    const message_68_2 = try getProcessTmpDir(allocator, io);
    defer allocator.free(message_68_2);
    const message_68_3 = try join(allocator, &.{ message_68_2, "photosphere", "logs" });
    defer allocator.free(message_68_3);
    const message_68_4 = try pc.cyan(allocator, message_68_3);
    defer allocator.free(message_68_4);
    const message_68_5 = try text(allocator, "  {s}: {s}", .{ message_68_1, message_68_4 });
    defer allocator.free(message_68_5);
    log.info(message_68_5);
    // Where this machine keeps what it has worked out about each database, the hash caches among
    // them. A directory per database rather than one file, and this command has no database in hand
    // to name a single one, so it names the root they all sit under.
    const message_72_1 = try pc.bold(allocator, "Cache");
    defer allocator.free(message_72_1);
    const message_72_2 = try getCacheDir(allocator);
    defer allocator.free(message_72_2);
    const message_72_3 = try pc.cyan(allocator, message_72_2);
    defer allocator.free(message_72_3);
    const message_72_4 = try text(allocator, "  {s}: {s}", .{ message_72_1, message_72_3 });
    defer allocator.free(message_72_4);
    log.info(message_72_4);
}
