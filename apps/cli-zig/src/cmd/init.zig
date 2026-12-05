const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const prompts = @import("../lib/clack/prompts.zig");
const exit = node_utils.termination.exit;
const createDatabase = init_cmd.createDatabase;
const ICreateCommandOptions = init_cmd.ICreateCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const intro = prompts.intro;

//
// Options of the init command.
//
pub const IInitCommandOptions = ICreateCommandOptions;

//
// Formats a message into the allocator.
//
fn text(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(allocator, fmt, args);
}

//
// Command that initializes a new Photosphere media file database.
//
pub fn initCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IInitCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    try intro(io, try pc.blue(allocator, "Creating a new media file database..."), .{});

    const databaseDir = (try createDatabase(allocator, io, log, options.base.db, options, uuidGenerator, timestampProvider, sessionId)).databaseDir;

    const isCurrentDir = std.mem.eql(u8, databaseDir, ".") or std.mem.eql(u8, databaseDir, "./");
    const displayPath = if (isCurrentDir) "the current directory" else databaseDir;

    log.info("");
    const message_42_1 = try text(allocator, "\u{2713}  Created new media file database in {s}", .{displayPath});
    defer allocator.free(message_42_1);
    const message_42_2 = try pc.green(allocator, message_42_1);
    defer allocator.free(message_42_2);
    log.info(message_42_2);
    const message_43_1 = try pc.yellow(allocator, "\u{26A0}\u{FE0F} Important: Never modify database files manually - always use the psi CLI tool, desktop app or mobile app!");
    defer allocator.free(message_43_1);
    log.info(message_43_1);

    const hasKey = options.base.key != null and options.base.key.?.len > 0;
    if ((options.generateKey orelse false) and hasKey) {
        log.info("");
        const message_48_1 = try text(allocator, "\u{2713}  Encryption key \"{s}\" stored.", .{options.base.key.?});
        defer allocator.free(message_48_1);
        const message_48_2 = try pc.green(allocator, message_48_1);
        defer allocator.free(message_48_2);
        log.info(message_48_2);
        const message_49_1 = try pc.yellow(allocator, "\u{26A0}\u{FE0F} Keep this key safe! You will need it to access your encrypted database.");
        defer allocator.free(message_49_1);
        log.info(message_49_1);
    }

    log.info("");
    log.info("");
    const message_54_1 = try pc.bold(allocator, "Add media files:");
    defer allocator.free(message_54_1);
    log.info(message_54_1);
    if (isCurrentDir) {
        const message_56_1 = try pc.cyan(allocator, "psi add <file or directory>");
        defer allocator.free(message_56_1);
        const message_56_2 = try text(allocator, "    {s}", .{message_56_1});
        defer allocator.free(message_56_2);
        log.info(message_56_2);
    }
    else {
        const message_59_1 = try text(allocator, "cd {s}", .{databaseDir});
        defer allocator.free(message_59_1);
        const message_59_2 = try pc.cyan(allocator, message_59_1);
        defer allocator.free(message_59_2);
        const message_59_3 = try text(allocator, "    {s}", .{message_59_2});
        defer allocator.free(message_59_3);
        log.info(message_59_3);
        const message_60_1 = try pc.cyan(allocator, "psi add <file or directory>");
        defer allocator.free(message_60_1);
        const message_60_2 = try text(allocator, "    {s}", .{message_60_1});
        defer allocator.free(message_60_2);
        log.info(message_60_2);
    }
    log.info("");
    if (!isCurrentDir) {
        log.info("Or specify the path:");
        const message_65_1 = try text(allocator, "psi add --db {s} <file or directory>", .{databaseDir});
        defer allocator.free(message_65_1);
        const message_65_2 = try pc.cyan(allocator, message_65_1);
        defer allocator.free(message_65_2);
        const message_65_3 = try text(allocator, "    {s}", .{message_65_2});
        defer allocator.free(message_65_3);
        log.info(message_65_3);
    }

    if (hasKey) {
        log.info("");
        log.info("When using your encrypted database, specify the key name:");
        const message_71_1 = try text(allocator, "psi add --key {s} <file or directory>", .{options.base.key.?});
        defer allocator.free(message_71_1);
        const message_71_2 = try pc.cyan(allocator, message_71_1);
        defer allocator.free(message_71_2);
        const message_71_3 = try text(allocator, "    {s}", .{message_71_2});
        defer allocator.free(message_71_3);
        log.info(message_71_3);
    }

    // Show follow-up commands
    log.info("");
    const message_76_1 = try pc.bold(allocator, "Examples:");
    defer allocator.free(message_76_1);
    log.info(message_76_1);
    const dbFlag = if (isCurrentDir) "" else try text(allocator, " --db {s}", .{databaseDir});
    const keyFlag = if (hasKey) try text(allocator, " --key {s}", .{options.base.key.?}) else "";
    const flags = try text(allocator, "{s}{s}", .{ dbFlag, keyFlag });
    const message_80_1 = try text(allocator, "psi add{s} photo.jpg", .{flags});
    defer allocator.free(message_80_1);
    const message_80_2 = try pc.cyan(allocator, message_80_1);
    defer allocator.free(message_80_2);
    const message_80_3 = try text(allocator, "    {s}   - Adds a single photo to the database", .{message_80_2});
    defer allocator.free(message_80_3);
    log.info(message_80_3);
    const message_81_1 = try text(allocator, "psi add{s} video.mp4", .{flags});
    defer allocator.free(message_81_1);
    const message_81_2 = try pc.cyan(allocator, message_81_1);
    defer allocator.free(message_81_2);
    const message_81_3 = try text(allocator, "    {s}   - Adds a single video to the database", .{message_81_2});
    defer allocator.free(message_81_3);
    log.info(message_81_3);
    const message_82_1 = try text(allocator, "psi add{s} directory/", .{flags});
    defer allocator.free(message_82_1);
    const message_82_2 = try pc.cyan(allocator, message_82_1);
    defer allocator.free(message_82_2);
    const message_82_3 = try text(allocator, "    {s}  - Adds all media files in a directory", .{message_82_2});
    defer allocator.free(message_82_3);
    log.info(message_82_3);
    log.info("");

    exit(io, allocator, log, 0);
}
