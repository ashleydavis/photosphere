const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const TimerList = @import("ziggy").timers.TimerList;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const exit = node_utils.termination.exit;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const checkPaths = node_api.check.checkPaths;
const CheckPathsProgressCallback = node_api.check.CheckPathsProgressCallback;
const IAddSummary = node_api.media_file_database.IAddSummary;

//
// Options of the check command.
// The base options are in `base`.
//
pub const ICheckCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Writes the progress line to the log.
//
fn onProgress(_: ?*anyopaque, allocator: std.mem.Allocator, log: ILog, currentlyScanning: ?[]const u8, summary: *const IAddSummary) void {
    // The arena holds every piece of the progress line and frees them when the callback returns.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const message = buildProgressMessage(arena.allocator(), currentlyScanning, summary) catch |err| {
        log.exception("Failed to write the progress message", err);
        return;
    };
    writeProgress(log, message);
}

//
// Builds the progress line.
//
pub fn buildProgressMessage(allocator: std.mem.Allocator, currentlyScanning: ?[]const u8, summary: *const IAddSummary) ![]const u8 {
    var progressMessage: std.ArrayList(u8) = .empty;
    try progressMessage.print(allocator, "Already in DB: {s}", .{try pc.green(allocator, try std.fmt.allocPrint(allocator, "{d}", .{summary.filesAlreadyAdded}))});
    if (summary.filesAdded > 0) {
        try progressMessage.print(allocator, " | Would add: {s}", .{try pc.yellow(allocator, try std.fmt.allocPrint(allocator, "{d}", .{summary.filesAdded}))});
    }
    if (summary.filesIgnored > 0) {
        try progressMessage.print(allocator, " | Ignored: {d}", .{summary.filesIgnored});
    }
    if (currentlyScanning) |scanning| {
        if (scanning.len > 0) {
            try progressMessage.print(allocator, " | Scanning {s}", .{try pc.cyan(allocator, scanning)});
        }
    }

    try progressMessage.appendSlice(allocator, " | Abort with Ctrl-C");
    return progressMessage.items;
}

//
// Command that checks which files and directories have been added to the Photosphere media file database.
//
pub fn checkCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, paths: []const []const u8, options: *ICheckCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const sessionTempDir = context.sessionTempDir;
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const databaseDir = loaded.databaseDir;

    const storageDescriptor: IDatabaseDescriptor = .{
        .databasePath = databaseDir,
        .encryptionKey = options.base.key,
    };

    writeProgress(log, "Searching for files...");

    const progressCallback: CheckPathsProgressCallback = .{
        .context = null,
        .function = onProgress,
    };
    var timer_list = TimerList.init();
    const addSummary = try checkPaths(
        allocator,
        io,
        log,
        timer_list.interface(),
        storageDescriptor,
        paths,
        progressCallback,
        uuidGenerator,
        sessionTempDir,
    );

    clearProgressMessage(log); // Flush the progress message.

    const totalChecked = addSummary.filesAdded + addSummary.filesAlreadyAdded + addSummary.filesIgnored;
    const message_105_1 = try std.fmt.allocPrint(allocator, "Checked {d} files.\n", .{totalChecked});
    defer allocator.free(message_105_1);
    const message_105_2 = try pc.green(allocator, message_105_1);
    defer allocator.free(message_105_2);
    log.info(message_105_2);

    const message_107_1 = try pc.bold(allocator, "Summary:");
    defer allocator.free(message_107_1);
    log.info(message_107_1);
    const message_108_1 = try std.fmt.allocPrint(allocator, "Files considered: {d}", .{addSummary.filesProcessed});
    defer allocator.free(message_108_1);
    log.info(message_108_1);
    const message_109_1 = try std.fmt.allocPrint(allocator, "Files to add:     {d}", .{addSummary.filesAdded});
    defer allocator.free(message_109_1);
    log.info(message_109_1);
    const message_110_1 = try std.fmt.allocPrint(allocator, "Files ignored:    {d}", .{addSummary.filesIgnored});
    defer allocator.free(message_110_1);
    log.info(message_110_1);
    const message_111_1 = try std.fmt.allocPrint(allocator, "Files failed:     {d}", .{addSummary.filesFailed});
    defer allocator.free(message_111_1);
    log.info(message_111_1);
    const message_112_1 = try std.fmt.allocPrint(allocator, "Already added:    {d}", .{addSummary.filesAlreadyAdded});
    defer allocator.free(message_112_1);
    log.info(message_112_1);

    // If there were failures, tell the user to check the log file
    if (addSummary.filesFailed > 0) {
        if (log.logFilePath()) |logFilePath| {
            log.info("");
            const message_118_1 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  {d} file{s} failed. Check the log file for details:", .{ addSummary.filesFailed, if (addSummary.filesFailed == 1) "" else "s" });
            defer allocator.free(message_118_1);
            const message_118_2 = try pc.yellow(allocator, message_118_1);
            defer allocator.free(message_118_2);
            log.info(message_118_2);
            const message_119_1 = try pc.cyan(allocator, logFilePath);
            defer allocator.free(message_119_1);
            const message_119_2 = try std.fmt.allocPrint(allocator, "    {s}", .{message_119_1});
            defer allocator.free(message_119_2);
            log.info(message_119_2);
        }
    }

    // Show follow-up commands
    log.info("");
    const message_125_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_125_1);
    log.info(message_125_1);
    if (addSummary.filesAdded > 0) {
        log.info("    # Add the new files found to your database");
        const message_128_1 = try std.fmt.allocPrint(allocator, "    psi add <paths> --db {s}", .{databaseDir});
        defer allocator.free(message_128_1);
        log.info(message_128_1);
        log.info("");
    }
    log.info("    # Verify the integrity of all files in the database");
    const message_132_1 = try std.fmt.allocPrint(allocator, "    psi verify --db {s}", .{databaseDir});
    defer allocator.free(message_132_1);
    log.info(message_132_1);
    log.info("");
    log.info("    # View database summary and statistics");
    const message_135_1 = try std.fmt.allocPrint(allocator, "    psi summary --db {s}", .{databaseDir});
    defer allocator.free(message_135_1);
    log.info(message_135_1);

    exit(io, allocator, log, 0);
}
