const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const api = @import("api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const format = @import("../lib/format.zig");
const exit = node_utils.termination.exit;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const repair = node_api.repair.repair;
const IRepairResult = node_api.repair.IRepairResult;

//
// Options of the repair command.
// The base options are in `base`.
//
pub const IRepairCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // The source database to repair from (optional; defaults to origin from config).
    //
    source: ?[]const u8 = null,

    //
    // The source key file.
    //
    sourceKey: ?[]const u8 = null,

    //
    // Force full verification (bypass cached hash optimization).
    //
    full: ?bool = null,

    //
    // Makes the repair changes.
    //
    commit: ?bool = null,

    //
    // Reports what repair would change without making changes.
    //
    dryRun: ?bool = null,
};

//
// Logs the usage of the repair command.
//
fn printRepairUsage(log: ILog) void {
    log.info("Usage: psi repair --db <path> --source <path> --dry-run");
    log.info("       psi repair --db <path> --source <path> --commit");
}

//
// Writes each repair progress message to the log.
//
fn onProgress(_: ?*anyopaque, io: std.Io, log: ILog, progress: ?[]const u8) void {
    _ = io;
    // The callback is given no allocator, so the arena holds the progress line and frees it at return.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const message = std.fmt.allocPrint(arena.allocator(), "\u{1F527} {s}", .{progress orelse "undefined"}) catch @panic("out of memory writing the progress line");
    writeProgress(log, message);
}

//
// Gets `config?.origin` (null when the config or its origin is missing, or the origin is not a string).
//
fn configOrigin(config: ?std.json.Parsed(std.json.Value)) ?[]const u8 {
    const parsed = config orelse return null;
    const value = parsed.value;
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const origin = object.get("origin") orelse return null;
    return switch (origin) {
        .string => |text| text,
        else => null,
    };
}

//
// Formats a count in a colour.
//
fn count(allocator: std.mem.Allocator, value: usize, comptime colour: fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8) ![]const u8 {
    const countText = try std.fmt.allocPrint(allocator, "{d}", .{value});
    defer allocator.free(countText);
    return colour(allocator, countText);
}

//
// Formats the count of a list, in `problemColour` when it is not empty and green when it is.
//
fn listCount(allocator: std.mem.Allocator, list: []const []const u8, comptime problemColour: fn (std.mem.Allocator, []const u8) std.mem.Allocator.Error![]const u8) ![]const u8 {
    if (list.len > 0) {
        return count(allocator, list.len, problemColour);
    }
    return pc.green(allocator, "0");
}

//
// Shows the first ten entries of a list under a title, and how many more there are.
//
fn showList(log: ILog, allocator: std.mem.Allocator, title: []const u8, list: []const []const u8, marker: []const u8, moreInGray: bool) !void {
    if (list.len == 0) {
        return;
    }
    log.info("");
    log.info(title);
    for (list[0..@min(list.len, 10)]) |file| {
        const message_100_1 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ marker, file });
        defer allocator.free(message_100_1);
        log.info(message_100_1);
    }
    if (list.len > 10) {
        const more = try std.fmt.allocPrint(allocator, "  ... and {d} more", .{list.len - 10});
        defer allocator.free(more);
        const message_104_1 = try pc.gray(allocator, more);
        defer allocator.free(message_104_1);
        log.info(if (moreInGray) message_104_1 else more);
    }
}

//
// Command that repairs the integrity of the Photosphere media file database by restoring files from a source database.
//
pub fn repairCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IRepairCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const commit = options.commit orelse false;
    const dryRun = options.dryRun orelse false;
    if (commit and dryRun) {
        log.err("Both --dry-run and --commit cannot be used at once.");
        printRepairUsage(log);
        exit(io, allocator, log, 1);
    }
    if (!commit and !dryRun) {
        log.err("Specify --dry-run to see what would change or --commit to make the repair.");
        printRepairUsage(log);
        exit(io, allocator, log, 1);
    }

    const target = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const targetDir = target.databaseDir;

    var config: ?std.json.Parsed(std.json.Value) = null;
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    var sourcePath = options.source;
    if (sourcePath == null) {
        config = try loadDatabaseConfig(allocator, io, log, target.rawAssetStorage);
        sourcePath = configOrigin(config);
        if (sourcePath == null) {
            const message_124_1 = try pc.red(allocator, "Source database path is required for repair command. Specify --source or set an origin (psi set-origin <path>).");
            defer allocator.free(message_124_1);
            log.err(message_124_1);
            exit(io, allocator, log, 1);
        }
    }
    // The source database is loaded from options.source, not sourcePath, so when the source is the origin from the config, the database in
    // the current directory (or the one picked from the prompt) is loaded as the source instead.
    var sourceOptions: IBaseCommandOptions = .{
        .db = options.source,
        .key = options.sourceKey,
        .verbose = options.base.verbose,
        .yes = options.base.yes,
    };
    const source = try loadDatabase(allocator, io, log, options.source, &sourceOptions, uuidGenerator, timestampProvider, sessionId, false);
    const sourceDir = source.databaseDir;

    log.info("");
    if (dryRun) {
        log.info("Checking what repair would change for database:");
    } else {
        log.info("Repairing database:");
    }
    const message_141_1 = try pc.cyan(allocator, sourceDir);
    defer allocator.free(message_141_1);
    const message_141_2 = try std.fmt.allocPrint(allocator, "  Source:    {s}", .{message_141_1});
    defer allocator.free(message_141_2);
    log.info(message_141_2);
    const message_142_1 = try pc.cyan(allocator, targetDir);
    defer allocator.free(message_142_1);
    const message_142_2 = try std.fmt.allocPrint(allocator, "  Target:    {s}", .{message_142_1});
    defer allocator.free(message_142_2);
    log.info(message_142_2);
    log.info("");

    if (dryRun) {
        writeProgress(log, "Checking database...");
    } else {
        writeProgress(log, "\u{1F527} Repairing database...");
    }

    const result = try repair(allocator, io, log, target.assetStorage, target.rawAssetStorage, source.assetStorage, target.bsonDatabase, target.metadataCollection, .{
        .source = sourcePath.?,
        .sourceKey = options.sourceKey,
        .full = options.full,
        .dryRun = dryRun,
    }, .{ .context = null, .function = onProgress });

    clearProgressMessage(log); // Flush the progress message.

    log.info("");
    if (dryRun) {
        const message = try std.fmt.allocPrint(allocator, "Repair dry run - processed {d} files.", .{result.totalFiles});
        defer allocator.free(message);
        log.info(message);
    } else {
        const message_156_1 = try std.fmt.allocPrint(allocator, "\u{1F527} Repair completed - processed {d} files.", .{result.totalFiles});
        defer allocator.free(message_156_1);
        const message_156_2 = try pc.blue(allocator, message_156_1);
        defer allocator.free(message_156_2);
        const message_156_3 = try pc.bold(allocator, message_156_2);
        defer allocator.free(message_156_3);
        log.info(message_156_3);
    }
    log.info("");

    const message_159_1 = try count(allocator, result.totalImports, pc.cyan);
    defer allocator.free(message_159_1);
    const message_159_2 = try std.fmt.allocPrint(allocator, "Files imported:   {s}", .{message_159_1});
    defer allocator.free(message_159_2);
    log.info(message_159_2);
    const message_160_1 = try count(allocator, result.totalFiles, pc.cyan);
    defer allocator.free(message_160_1);
    const message_160_2 = try std.fmt.allocPrint(allocator, "Total files:      {s}", .{message_160_1});
    defer allocator.free(message_160_2);
    log.info(message_160_2);
    const message_161_1 = try format.formatBytes(allocator, @floatFromInt(result.totalSize), format.defaultFormatBytesOptions);
    defer allocator.free(message_161_1);
    const message_161_2 = try pc.cyan(allocator, message_161_1);
    defer allocator.free(message_161_2);
    const message_161_3 = try std.fmt.allocPrint(allocator, "Total size:       {s}", .{message_161_2});
    defer allocator.free(message_161_3);
    log.info(message_161_3);
    const message_162_1 = try count(allocator, result.nodesProcessed, pc.cyan);
    defer allocator.free(message_162_1);
    const message_162_2 = try std.fmt.allocPrint(allocator, "Nodes processed:  {s}", .{message_162_1});
    defer allocator.free(message_162_2);
    log.info(message_162_2);
    const message_163_1 = try count(allocator, result.numUnmodified, pc.green);
    defer allocator.free(message_163_1);
    const message_163_2 = try std.fmt.allocPrint(allocator, "Unmodified:       {s}", .{message_163_1});
    defer allocator.free(message_163_2);
    log.info(message_163_2);
    const message_164_1 = try listCount(allocator, result.modified, pc.red);
    defer allocator.free(message_164_1);
    const message_164_2 = try std.fmt.allocPrint(allocator, "Modified:         {s}", .{message_164_1});
    defer allocator.free(message_164_2);
    log.info(message_164_2);
    const message_165_1 = try listCount(allocator, result.new, pc.yellow);
    defer allocator.free(message_165_1);
    const message_165_2 = try std.fmt.allocPrint(allocator, "New:              {s}", .{message_165_1});
    defer allocator.free(message_165_2);
    log.info(message_165_2);
    const message_166_1 = try listCount(allocator, result.removed, pc.red);
    defer allocator.free(message_166_1);
    const message_166_2 = try std.fmt.allocPrint(allocator, "Removed:          {s}", .{message_166_1});
    defer allocator.free(message_166_2);
    log.info(message_166_2);
    const message_167_1 = try listCount(allocator, result.repaired, pc.green);
    defer allocator.free(message_167_1);
    const message_167_2 = try std.fmt.allocPrint(allocator, "Repaired:         {s}", .{message_167_1});
    defer allocator.free(message_167_2);
    log.info(message_167_2);
    const message_168_1 = try listCount(allocator, result.unrepaired, pc.red);
    defer allocator.free(message_168_1);
    const message_168_2 = try std.fmt.allocPrint(allocator, "Unrepaired:       {s}", .{message_168_1});
    defer allocator.free(message_168_2);
    log.info(message_168_2);
    const message_169_1 = try listCount(allocator, result.recordsRepaired, pc.green);
    defer allocator.free(message_169_1);
    const message_169_2 = try std.fmt.allocPrint(allocator, "Records repaired: {s}", .{message_169_1});
    defer allocator.free(message_169_2);
    log.info(message_169_2);
    if (dryRun) {
        const message = try std.fmt.allocPrint(allocator, "Tree metadata:    would update {d} leaves.", .{result.treeLeavesUpdated});
        defer allocator.free(message);
        log.info(message);
    } else {
        const message = try std.fmt.allocPrint(allocator, "Tree metadata:    {d} leaves updated.", .{result.treeLeavesUpdated});
        defer allocator.free(message);
        log.info(message);
    }

    // Show details for repaired files
    if (dryRun) {
        try showList(log, allocator, try pc.green(allocator, "Files that would be repaired:"), result.repaired, try pc.green(allocator, "\u{2713}"), false);
    } else {
        try showList(log, allocator, try pc.green(allocator, "Repaired files:"), result.repaired, try pc.green(allocator, "\u{2713}"), false);
    }

    // Show details for unrepaired files
    try showList(log, allocator, try pc.red(allocator, "Unrepaired files:"), result.unrepaired, try pc.red(allocator, "\u{2717}"), false);

    // Show details for problematic files
    try showList(log, allocator, try pc.red(allocator, "Modified files:"), result.modified, try pc.red(allocator, "\u{25CF}"), false);
    try showList(log, allocator, try pc.yellow(allocator, "New files:"), result.new, try pc.yellow(allocator, "+"), false);
    try showList(log, allocator, try pc.red(allocator, "Removed files:"), result.removed, try pc.red(allocator, "-"), false);
    if (dryRun) {
        try showList(log, allocator, try pc.green(allocator, "Records that would be repaired:"), result.recordsRepaired, try pc.green(allocator, "\u{2713}"), true);
    } else {
        try showList(log, allocator, try pc.green(allocator, "Database records repaired:"), result.recordsRepaired, try pc.green(allocator, "\u{2713}"), true);
    }

    log.info("");
    const noIssues = result.repaired.len == 0 and result.unrepaired.len == 0 and result.modified.len == 0 and result.new.len == 0 and result.removed.len == 0 and result.recordsRepaired.len == 0 and result.treeLeavesUpdated == 0;
    if (dryRun) {
        if (noIssues) {
            log.info("Dry run completed - no changes needed");
        } else {
            log.info("Dry run completed - no changes were made");
        }
    }
    else if (noIssues) {
        const message_185_1 = try pc.green(allocator, "\u{2705} Database repair completed - no issues found");
        defer allocator.free(message_185_1);
        log.info(message_185_1);
    }
    else if (result.unrepaired.len > 0) {
        const message_188_1 = try std.fmt.allocPrint(allocator, "\u{274C} Database repair completed with {d} unrepaired files", .{result.unrepaired.len});
        defer allocator.free(message_188_1);
        const message_188_2 = try pc.red(allocator, message_188_1);
        defer allocator.free(message_188_2);
        log.info(message_188_2);
    }
    else {
        const message_191_1 = try pc.green(allocator, "\u{2705} Database repair completed successfully");
        defer allocator.free(message_191_1);
        log.info(message_191_1);
    }

    if (!dryRun) {
        // Show follow-up commands
        log.info("");
        const message_196_1 = try pc.bold(allocator, "Next steps:");
        defer allocator.free(message_196_1);
        log.info(message_196_1);
        log.info("    # Verify the repaired database integrity");
        const message_198_1 = try std.fmt.allocPrint(allocator, "    psi verify --db {s}", .{targetDir});
        defer allocator.free(message_198_1);
        log.info(message_198_1);
        log.info("");
        log.info("    # View database summary and tree hash");
        const message_201_1 = try std.fmt.allocPrint(allocator, "    psi summary --db {s}", .{targetDir});
        defer allocator.free(message_201_1);
        log.info(message_201_1);
    }

    exit(io, allocator, log, 0);
}
