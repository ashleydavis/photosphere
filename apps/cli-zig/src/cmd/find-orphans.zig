const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const find_orphans = @import("../lib/find-orphans.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const loadMerkleTree = node_api.tree.loadMerkleTree;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const findOrphans = find_orphans.findOrphans;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;

//
// Options of the find-orphans command.
// The base options are in `base`.
//
pub const IFindOrphansCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command that finds and lists files that are no longer in the merkle tree.
//
pub fn findOrphansCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IFindOrphansCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const nonInteractive = options.base.yes orelse false;

    var dbDir = options.base.db;
    if (dbDir == null) {
        const cwd = if (options.base.cwd != null and options.base.cwd.?.len > 0) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);
        dbDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
    }

    // Load the database
    const loaded = try loadDatabase(allocator, io, log, dbDir, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const assetStorage = loaded.assetStorage;

    log.info("");
    log.info("Finding orphaned files in database:");
    const cyanDatabaseDir = try pc.cyan(allocator, loaded.databaseDir);
    defer allocator.free(cyanDatabaseDir);
    const databaseLine = try std.fmt.allocPrint(allocator, "  Database: {s}", .{cyanDatabaseDir});
    defer allocator.free(databaseLine);
    log.info(databaseLine);
    log.info("");

    // Load merkle tree
    writeProgress(log, "Loading merkle tree...");
    const merkleTree = try loadMerkleTree(allocator, io, log, assetStorage) orelse {
        clearProgressMessage(log);
        const errorLine = try pc.red(allocator, "Error: Failed to load merkle tree");
        defer allocator.free(errorLine);
        log.info(errorLine);
        exit(io, allocator, log, 1);
    };

    // Find orphans
    writeProgress(log, "Scanning for orphaned files...");
    const orphans = try findOrphans(allocator, io, log, assetStorage, &merkleTree);
    defer {
        for (orphans) |orphan| {
            allocator.free(orphan);
        }
        allocator.free(orphans);
    }
    clearProgressMessage(log);

    log.info("");
    const blueHeading = try pc.blue(allocator, "\u{1F4CB} Orphaned Files");
    defer allocator.free(blueHeading);
    const boldHeading = try pc.bold(allocator, blueHeading);
    defer allocator.free(boldHeading);
    log.info(boldHeading);
    log.info("");

    if (orphans.len == 0) {
        const noOrphans = try pc.green(allocator, "\u{2713} No orphaned files found");
        defer allocator.free(noOrphans);
        log.info(noOrphans);
    }
    else {
        for (orphans) |file| {
            const redCross = try pc.red(allocator, "\u{2717}");
            defer allocator.free(redCross);
            const fileLine = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ redCross, file });
            defer allocator.free(fileLine);
            log.info(fileLine);
        }
        log.info("");
        const warningText = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  Found {d} orphaned file(s) that exist in storage but are not tracked in the merkle tree.", .{orphans.len});
        defer allocator.free(warningText);
        const yellowWarning = try pc.yellow(allocator, warningText);
        defer allocator.free(yellowWarning);
        log.info(yellowWarning);
        const hint = try pc.yellow(allocator, "     Use 'psi remove-orphans' to remove them.");
        defer allocator.free(hint);
        log.info(hint);
    }

    exit(io, allocator, log, 0);
}
