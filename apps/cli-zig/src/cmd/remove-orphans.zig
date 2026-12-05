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
const prompts = @import("../lib/clack/prompts.zig");
const exit = node_utils.termination.exit;
const errorMessage = utils.errors.errorMessage;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const loadMerkleTree = node_api.tree.loadMerkleTree;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const findOrphans = find_orphans.findOrphans;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const confirm = prompts.confirm;
const isCancel = prompts.isCancel;

//
// Options of the remove-orphans command.
// The base options are in `base`.
//
pub const IRemoveOrphansCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command that finds and removes files that are no longer in the merkle tree.
//
pub fn removeOrphansCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IRemoveOrphansCommandOptions) !void {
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
    const blueHeading = try pc.blue(allocator, "\u{1F5D1}\u{FE0F}  Remove Orphaned Files");
    defer allocator.free(blueHeading);
    const boldHeading = try pc.bold(allocator, blueHeading);
    defer allocator.free(boldHeading);
    log.info(boldHeading);
    log.info("");

    if (orphans.len == 0) {
        const noOrphans = try pc.green(allocator, "\u{2713} No orphaned files found");
        defer allocator.free(noOrphans);
        log.info(noOrphans);
        exit(io, allocator, log, 0);
    }

    for (orphans) |file| {
        const redCross = try pc.red(allocator, "\u{2717}");
        defer allocator.free(redCross);
        const fileLine = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ redCross, file });
        defer allocator.free(fileLine);
        log.info(fileLine);
    }
    log.info("");

    // Confirm deletion
    if (!nonInteractive) {
        const confirmMessage = try std.fmt.allocPrint(allocator, "Delete {d} orphaned file(s)?", .{orphans.len});
        defer allocator.free(confirmMessage);
        const shouldDelete = try confirm(allocator, io, .{
            .message = confirmMessage,
            .initialValue = false,
        });

        if (isCancel(shouldDelete) or !shouldDelete.value) {
            const cancelled = try pc.yellow(allocator, "Cancelled. No files were deleted.");
            defer allocator.free(cancelled);
            log.info(cancelled);
            exit(io, allocator, log, 0);
        }
    }

    // Delete orphaned files
    writeProgress(log, "Deleting orphaned files...");
    var deletedCount: usize = 0;
    var errorCount: usize = 0;

    for (orphans) |file| {
        if (assetStorage.deleteFile(allocator, io, file)) {
            deletedCount += 1;
            if (options.base.verbose orelse false) {
                const deletedLine = try std.fmt.allocPrint(allocator, "Deleted: {s}", .{file});
                defer allocator.free(deletedLine);
                log.verbose(deletedLine);
            }
        }
        else |err| {
            errorCount += 1;
            const failedLine = try std.fmt.allocPrint(allocator, "Failed to delete {s}: {s}", .{ file, errorMessage(err) });
            defer allocator.free(failedLine);
            log.err(failedLine);
        }
    }

    clearProgressMessage(log);

    log.info("");
    if (errorCount == 0) {
        const successText = try std.fmt.allocPrint(allocator, "\u{2713} Successfully deleted {d} orphaned file(s)", .{deletedCount});
        defer allocator.free(successText);
        const greenSuccess = try pc.green(allocator, successText);
        defer allocator.free(greenSuccess);
        log.info(greenSuccess);
    }
    else {
        const summaryText = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  Deleted {d} file(s), {d} error(s)", .{ deletedCount, errorCount });
        defer allocator.free(summaryText);
        const yellowSummary = try pc.yellow(allocator, summaryText);
        defer allocator.free(yellowSummary);
        log.info(yellowSummary);
    }

    exit(io, allocator, log, 0);
}
