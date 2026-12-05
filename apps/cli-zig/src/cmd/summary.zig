const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const format = @import("../lib/format.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const getDatabaseSummary = node_api.media_file_database.getDatabaseSummary;

//
// Options of the summary command.
// The base options are in `base`.
//
pub const ISummaryCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command that displays a summary of the Photosphere media file database.
//
pub fn summaryCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *ISummaryCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const assetStorage = loaded.assetStorage;
    const databaseDir = loaded.databaseDir;

    const summary = try getDatabaseSummary(allocator, io, log, assetStorage);

    log.info("");
    const message_38_1 = try pc.blue(allocator, "\u{1F4CA} Database Summary");
    defer allocator.free(message_38_1);
    const message_38_2 = try pc.bold(allocator, message_38_1);
    defer allocator.free(message_38_2);
    log.info(message_38_2);
    log.info("");
    const message_40_1 = try pc.green(allocator, @tagName(summary.mode));
    defer allocator.free(message_40_1);
    const message_40_2 = try std.fmt.allocPrint(allocator, "Mode:             {s}", .{message_40_1});
    defer allocator.free(message_40_2);
    log.info(message_40_2);
    const message_41_1 = try std.fmt.allocPrint(allocator, "{d}", .{summary.totalImports});
    defer allocator.free(message_41_1);
    const message_41_2 = try pc.green(allocator, message_41_1);
    defer allocator.free(message_41_2);
    const message_41_3 = try std.fmt.allocPrint(allocator, "Files imported:   {s}", .{message_41_2});
    defer allocator.free(message_41_3);
    log.info(message_41_3);
    const message_42_1 = try std.fmt.allocPrint(allocator, "{d}", .{summary.totalFiles});
    defer allocator.free(message_42_1);
    const message_42_2 = try pc.green(allocator, message_42_1);
    defer allocator.free(message_42_2);
    const message_42_3 = try std.fmt.allocPrint(allocator, "Total files:      {s}", .{message_42_2});
    defer allocator.free(message_42_3);
    log.info(message_42_3);
    const message_43_1 = try format.formatBytes(allocator, @floatFromInt(summary.totalSize), format.defaultFormatBytesOptions);
    defer allocator.free(message_43_1);
    const message_43_2 = try pc.green(allocator, message_43_1);
    defer allocator.free(message_43_2);
    const message_43_3 = try std.fmt.allocPrint(allocator, "Total size:       {s}", .{message_43_2});
    defer allocator.free(message_43_3);
    log.info(message_43_3);
    const message_44_1 = try std.fmt.allocPrint(allocator, "{d}", .{summary.databaseVersion});
    defer allocator.free(message_44_1);
    const message_44_2 = try pc.green(allocator, message_44_1);
    defer allocator.free(message_44_2);
    const message_44_3 = try std.fmt.allocPrint(allocator, "Database version: {s}", .{message_44_2});
    defer allocator.free(message_44_3);
    log.info(message_44_3);
    if (summary.filesHash) |filesHash| {
        const message_46_1 = try std.fmt.allocPrint(allocator, "Files hash:       {s}", .{filesHash});
        defer allocator.free(message_46_1);
        log.info(message_46_1);
    }
    if (summary.databaseHash) |databaseHash| {
        const message_49_1 = try std.fmt.allocPrint(allocator, "Database hash:    {s}", .{databaseHash});
        defer allocator.free(message_49_1);
        log.info(message_49_1);
    }
    const message_51_1 = try std.fmt.allocPrint(allocator, "Full root hash:   {s}", .{summary.fullHash});
    defer allocator.free(message_51_1);
    log.info(message_51_1);

    // Show follow-up commands
    log.info("");
    const message_55_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_55_1);
    log.info(message_55_1);
    log.info("    # Verify the integrity of all files in the database");
    log.info("    psi verify");
    log.info("");
    log.info("    # Add more files to your database");
    log.info("    psi add <paths>");
    log.info("");
    log.info("    # Create a backup copy of your database");
    const message_63_1 = try std.fmt.allocPrint(allocator, "    psi replicate --db {s} --dest <path>", .{databaseDir});
    defer allocator.free(message_63_1);
    log.info(message_63_1);
    log.info("");
    log.info("    # Synchronize changes between two databases that have been independently changed");
    const message_66_1 = try std.fmt.allocPrint(allocator, "    psi sync --db {s} --dest <path>", .{databaseDir});
    defer allocator.free(message_66_1);
    log.info(message_66_1);

    exit(io, allocator, log, 0);
}
