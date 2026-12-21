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
const format = @import("../lib/format.zig");
const exit = node_utils.termination.exit;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const verify = node_api.verify.verify;
const verifyDatabaseFiles = node_api.verify.verifyDatabaseFiles;
pub const IDatabaseFileVerifyResult = node_api.verify.IDatabaseFileVerifyResult;
pub const IVerifyResult = node_api.verify.IVerifyResult;
const ProgressCallback = node_api.media_file_database.ProgressCallback;

//
// Whether a verification found anything wrong with the database.
//
// One reading of the result, used both to choose what the command prints and to decide what it exits
// with, so the words on the screen and the exit code cannot disagree. They did: the command always
// exited 0, so anything reading the exit code was told the database was fine while the same run
// printed that 180 assets had no record.
//
// A file that is modified, new, removed or unreadable is a problem with the files themselves. A
// record mismatch is an asset whose file is there and whose database record is missing or does not
// describe it, which is what an interrupted sync leaves behind: the files are pushed first and the
// records that describe them follow.
//
pub fn verifyFoundProblems(result: IVerifyResult, databaseFiles: ?IDatabaseFileVerifyResult) bool {
    return (if (databaseFiles) |files| files.invalidFiles.len else 0) > 0 or
        result.modified.len > 0 or
        result.new.len > 0 or
        result.removed.len > 0 or
        result.numFailures > 0 or
        (if (result.recordMismatches) |recordMismatches| recordMismatches.len else 0) > 0;
}

//
// Options of the verify command.
// The base options are in `base`.
//
pub const IVerifyCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Force full verification (bypass cached hash optimization).
    //
    full: ?bool = null,

    //
    // Path to a specific file or directory to verify (instead of entire database).
    //
    path: ?[]const u8 = null,
};

//
// Whether an optional string is present and not empty.
//
fn isSet(value: ?[]const u8) bool {
    return value != null and value.?.len > 0;
}

//
// Writes each verification progress message to the log.
//
fn onProgress(_: ?*anyopaque, io: std.Io, log: ILog, progress: ?[]const u8) void {
    _ = io;
    // The callback is given no allocator, so the arena holds the progress line and frees it at return.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const message = std.fmt.allocPrint(arena.allocator(), "\u{1F50D} {s}", .{progress orelse "undefined"}) catch @panic("out of memory writing the progress line");
    writeProgress(log, message);
}

//
// Formats a count (`count.toString()`).
//
fn countText(allocator: std.mem.Allocator, count: u64) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{d}", .{count});
}

//
// Command that verifies the integrity of the Photosphere media file database.
//
pub fn verifyCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IVerifyCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const assetStorage = loaded.assetStorage;
    const databaseDir = loaded.databaseDir;
    const metadataCollection = loaded.metadataCollection;

    const storageDescriptor: IDatabaseDescriptor = .{
        .databasePath = databaseDir,
        .encryptionKey = options.base.key,
    };

    const progressCallback: ProgressCallback = .{ .context = null, .function = onProgress };

    //
    // First, verify database files (metadata and sort index files) when verifying the full database.
    //
    var dbFileResult: ?IDatabaseFileVerifyResult = null;
    if (!isSet(options.path)) {
        writeProgress(log, "\u{1F5C4}\u{FE0F}  Verifying database files...");
        dbFileResult = try verifyDatabaseFiles(allocator, io, log, assetStorage, progressCallback);
    }

    //
    // Then, verify asset files.
    //
    writeProgress(log, "Verifying assets...");

    var timer_list = TimerList.init();
    const result = try verify(allocator, io, log, timer_list.interface(), storageDescriptor, assetStorage, context.uuidGenerator, metadataCollection, .{
        .full = options.full,
        .pathFilter = options.path,
    }, progressCallback);

    clearProgressMessage(log); // Flush the progress message.

    if (isSet(options.path)) {
        const verifiedMessage = try std.fmt.allocPrint(allocator, "Verified files matching: {s}", .{options.path.?});
        defer allocator.free(verifiedMessage);
        log.info(verifiedMessage);
    }
    else {
        log.info("Asset files verified.");
    }
    log.info("");

    const recordMismatchCount: u64 = if (result.recordMismatches) |recordMismatches| recordMismatches.len else 0;

    const message_141_1 = try countText(allocator, result.totalImports);
    defer allocator.free(message_141_1);
    const message_141_2 = try pc.cyan(allocator, message_141_1);
    defer allocator.free(message_141_2);
    const message_141_3 = try std.fmt.allocPrint(allocator, "Files imported:    {s}", .{message_141_2});
    defer allocator.free(message_141_3);
    log.info(message_141_3);
    const message_142_1 = try countText(allocator, result.totalFiles);
    defer allocator.free(message_142_1);
    const message_142_2 = try pc.cyan(allocator, message_142_1);
    defer allocator.free(message_142_2);
    const message_142_3 = try std.fmt.allocPrint(allocator, "Total files:       {s}", .{message_142_2});
    defer allocator.free(message_142_3);
    log.info(message_142_3);
    const message_143_1 = try format.formatBytes(allocator, @floatFromInt(result.totalSize), format.defaultFormatBytesOptions);
    defer allocator.free(message_143_1);
    const message_143_2 = try pc.cyan(allocator, message_143_1);
    defer allocator.free(message_143_2);
    const message_143_3 = try std.fmt.allocPrint(allocator, "Total size:        {s}", .{message_143_2});
    defer allocator.free(message_143_3);
    log.info(message_143_3);
    const message_144_1 = try countText(allocator, result.filesProcessed);
    defer allocator.free(message_144_1);
    const message_144_2 = try pc.cyan(allocator, message_144_1);
    defer allocator.free(message_144_2);
    const message_144_3 = try std.fmt.allocPrint(allocator, "Files processed:   {s}", .{message_144_2});
    defer allocator.free(message_144_3);
    log.info(message_144_3);
    const message_145_1 = try countText(allocator, result.nodesProcessed);
    defer allocator.free(message_145_1);
    const message_145_2 = try pc.cyan(allocator, message_145_1);
    defer allocator.free(message_145_2);
    const message_145_3 = try std.fmt.allocPrint(allocator, "Nodes processed:   {s}", .{message_145_2});
    defer allocator.free(message_145_3);
    log.info(message_145_3);
    const message_146_1 = try countText(allocator, result.numUnmodified);
    defer allocator.free(message_146_1);
    const message_146_2 = try pc.green(allocator, message_146_1);
    defer allocator.free(message_146_2);
    const message_146_3 = try std.fmt.allocPrint(allocator, "Unmodified:        {s}", .{message_146_2});
    defer allocator.free(message_146_3);
    log.info(message_146_3);
    const message_147_1 = try countText(allocator, result.modified.len);
    defer allocator.free(message_147_1);
    const message_147_2 = try pc.red(allocator, message_147_1);
    defer allocator.free(message_147_2);
    const message_147_3 = try pc.green(allocator, "0");
    defer allocator.free(message_147_3);
    const message_147_4 = try std.fmt.allocPrint(allocator, "Modified:          {s}", .{if (result.modified.len > 0) message_147_2 else message_147_3});
    defer allocator.free(message_147_4);
    log.info(message_147_4);
    const message_148_1 = try countText(allocator, result.new.len);
    defer allocator.free(message_148_1);
    const message_148_2 = try pc.yellow(allocator, message_148_1);
    defer allocator.free(message_148_2);
    const message_148_3 = try pc.green(allocator, "0");
    defer allocator.free(message_148_3);
    const message_148_4 = try std.fmt.allocPrint(allocator, "Orphans:           {s}", .{if (result.new.len > 0) message_148_2 else message_148_3});
    defer allocator.free(message_148_4);
    log.info(message_148_4);
    const message_149_1 = try countText(allocator, result.removed.len);
    defer allocator.free(message_149_1);
    const message_149_2 = try pc.red(allocator, message_149_1);
    defer allocator.free(message_149_2);
    const message_149_3 = try pc.green(allocator, "0");
    defer allocator.free(message_149_3);
    const message_149_4 = try std.fmt.allocPrint(allocator, "Removed:           {s}", .{if (result.removed.len > 0) message_149_2 else message_149_3});
    defer allocator.free(message_149_4);
    log.info(message_149_4);
    const message_150_1 = try countText(allocator, result.numFailures);
    defer allocator.free(message_150_1);
    const message_150_2 = try pc.red(allocator, message_150_1);
    defer allocator.free(message_150_2);
    const message_150_3 = try pc.green(allocator, "0");
    defer allocator.free(message_150_3);
    const message_150_4 = try std.fmt.allocPrint(allocator, "Failures:          {s}", .{if (result.numFailures > 0) message_150_2 else message_150_3});
    defer allocator.free(message_150_4);
    log.info(message_150_4);
    const message_151_1 = try countText(allocator, recordMismatchCount);
    defer allocator.free(message_151_1);
    const message_151_2 = try pc.red(allocator, message_151_1);
    defer allocator.free(message_151_2);
    const message_151_3 = try pc.green(allocator, "0");
    defer allocator.free(message_151_3);
    const message_151_4 = try std.fmt.allocPrint(allocator, "Record mismatches: {s}", .{if (recordMismatchCount > 0) message_151_2 else message_151_3});
    defer allocator.free(message_151_4);
    log.info(message_151_4);

    // Show details for problematic files
    if (result.modified.len > 0) {
        log.info("");
        const message_156_1 = try pc.red(allocator, "Modified files:");
        defer allocator.free(message_156_1);
        log.info(message_156_1);
        for (result.modified) |file| {
            const message_158_1 = try pc.red(allocator, "\u{25CF}");
            defer allocator.free(message_158_1);
            const message_158_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_158_1, file });
            defer allocator.free(message_158_2);
            log.info(message_158_2);
        }
    }

    if (result.new.len > 0) {
        log.info("");
        const message_164_1 = try pc.yellow(allocator, "Orphaned files:");
        defer allocator.free(message_164_1);
        log.info(message_164_1);
        for (result.new) |file| {
            const message_166_1 = try pc.yellow(allocator, "+");
            defer allocator.free(message_166_1);
            const message_166_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_166_1, file });
            defer allocator.free(message_166_2);
            log.info(message_166_2);
        }
    }

    if (result.removed.len > 0) {
        log.info("");
        const message_172_1 = try pc.red(allocator, "Removed files:");
        defer allocator.free(message_172_1);
        log.info(message_172_1);
        for (result.removed) |file| {
            const message_174_1 = try pc.red(allocator, "-");
            defer allocator.free(message_174_1);
            const message_174_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_174_1, file });
            defer allocator.free(message_174_2);
            log.info(message_174_2);
        }
    }

    if (recordMismatchCount > 0) {
        log.info("");
        const message_180_1 = try pc.red(allocator, "Asset record mismatches (missing or wrong id/hash):");
        defer allocator.free(message_180_1);
        log.info(message_180_1);
        for (result.recordMismatches.?) |path| {
            const message_182_1 = try pc.red(allocator, "\u{25CF}");
            defer allocator.free(message_182_1);
            const message_182_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_182_1, path });
            defer allocator.free(message_182_2);
            log.info(message_182_2);
        }
    }

    log.info("");

    //
    // Database file summary (only when we ran database file verification, i.e. full verify without path)
    //
    if (dbFileResult) |fileResult| {
        const message_192_1 = try pc.bold(allocator, "Database files:");
        defer allocator.free(message_192_1);
        log.info(message_192_1);
        const message_193_1 = try countText(allocator, fileResult.totalFiles);
        defer allocator.free(message_193_1);
        const message_193_2 = try pc.cyan(allocator, message_193_1);
        defer allocator.free(message_193_2);
        const message_193_3 = try std.fmt.allocPrint(allocator, "  Total files:    {s}", .{message_193_2});
        defer allocator.free(message_193_3);
        log.info(message_193_3);
        const message_194_1 = try format.formatBytes(allocator, @floatFromInt(fileResult.totalSize), format.defaultFormatBytesOptions);
        defer allocator.free(message_194_1);
        const message_194_2 = try pc.cyan(allocator, message_194_1);
        defer allocator.free(message_194_2);
        const message_194_3 = try std.fmt.allocPrint(allocator, "  Total size:     {s}", .{message_194_2});
        defer allocator.free(message_194_3);
        log.info(message_194_3);
        const message_195_1 = try countText(allocator, fileResult.validFiles);
        defer allocator.free(message_195_1);
        const message_195_2 = try pc.green(allocator, message_195_1);
        defer allocator.free(message_195_2);
        const message_195_3 = try countText(allocator, fileResult.validFiles);
        defer allocator.free(message_195_3);
        const message_195_4 = try pc.yellow(allocator, message_195_3);
        defer allocator.free(message_195_4);
        const message_195_5 = try std.fmt.allocPrint(allocator, "  Valid files:    {s}", .{if (fileResult.validFiles == fileResult.totalFiles) message_195_2 else message_195_4});
        defer allocator.free(message_195_5);
        log.info(message_195_5);
        const message_196_1 = try countText(allocator, fileResult.invalidFiles.len);
        defer allocator.free(message_196_1);
        const message_196_2 = try pc.red(allocator, message_196_1);
        defer allocator.free(message_196_2);
        const message_196_3 = try pc.green(allocator, "0");
        defer allocator.free(message_196_3);
        const message_196_4 = try std.fmt.allocPrint(allocator, "  Invalid files:  {s}", .{if (fileResult.invalidFiles.len > 0) message_196_2 else message_196_3});
        defer allocator.free(message_196_4);
        log.info(message_196_4);

        // Show details for invalid database files
        if (fileResult.errors.len > 0) {
            log.info("");
            const message_201_1 = try pc.red(allocator, "Invalid database files:");
            defer allocator.free(message_201_1);
            log.info(message_201_1);
            for (fileResult.errors) |fileError| {
                const message_203_1 = try pc.red(allocator, "\u{25CF}");
                defer allocator.free(message_203_1);
                const message_203_2 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ message_203_1, fileError.file });
                defer allocator.free(message_203_2);
                log.info(message_203_2);
                const message_204_1 = try std.fmt.allocPrint(allocator, "    {s}", .{fileError.@"error"});
                defer allocator.free(message_204_1);
                log.info(message_204_1);
            }
        }
        log.info("");
    }

    //
    // Summary
    //
    const dbFilesOk = dbFileResult == null or dbFileResult.?.invalidFiles.len == 0;
    const assetFilesOk = result.modified.len == 0 and result.new.len == 0 and result.removed.len == 0 and result.numFailures == 0 and recordMismatchCount == 0;

    if (dbFilesOk and assetFilesOk) {
        const message_217_1 = try pc.green(allocator, "\u{2705} Database verification passed - all files are intact");
        defer allocator.free(message_217_1);
        log.info(message_217_1);
    }
    else {
        if (dbFileResult != null and !dbFilesOk) {
            const message_221_1 = try std.fmt.allocPrint(allocator, "\u{274C} Database file verification failed - {d} file(s) have issues", .{dbFileResult.?.invalidFiles.len});
            defer allocator.free(message_221_1);
            const message_221_2 = try pc.red(allocator, message_221_1);
            defer allocator.free(message_221_2);
            log.info(message_221_2);
        }
        if (!assetFilesOk) {
            const message_224_1 = try pc.yellow(allocator, "\u{26A0}\u{FE0F} Asset file verification found issues - see details above");
            defer allocator.free(message_224_1);
            log.info(message_224_1);
        }
        if (recordMismatchCount > 0) {
            const message_227_1 = try std.fmt.allocPrint(allocator, "\u{274C} Asset record verification failed - {d} asset(s) have missing or wrong database record", .{recordMismatchCount});
            defer allocator.free(message_227_1);
            const message_227_2 = try pc.red(allocator, message_227_1);
            defer allocator.free(message_227_2);
            log.info(message_227_2);
        }
    }

    // Show follow-up commands
    log.info("");
    const message_233_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_233_1);
    log.info(message_233_1);
    const hasProblems = verifyFoundProblems(result, dbFileResult);
    if (hasProblems) {
        if (result.new.len > 0) {
            log.info("    # Find the orphaned files that exist in storage but are not tracked in the database");
            const findOrphansMessage = try std.fmt.allocPrint(allocator, "    psi find-orphans --db {s}", .{databaseDir});
            defer allocator.free(findOrphansMessage);
            log.info(findOrphansMessage);
            log.info("");
            log.info("    # Remove the orphaned files");
            const removeOrphansMessage = try std.fmt.allocPrint(allocator, "    psi remove-orphans --db {s}", .{databaseDir});
            defer allocator.free(removeOrphansMessage);
            log.info(removeOrphansMessage);
            log.info("");
        }
        log.info("    # Fix database issues by restoring from source");
        log.info("    psi repair --source <backup-db-path> --commit");
        log.info("");
    }
    else {
        log.info("    # Create a backup copy of your database");
        const message_242_1 = try std.fmt.allocPrint(allocator, "    psi replicate --db {s} --dest <other-db-path>", .{databaseDir});
        defer allocator.free(message_242_1);
        log.info(message_242_1);
        log.info("");
        log.info("    # Synchronize changes between two databases that have been independently changed");
        const message_245_1 = try std.fmt.allocPrint(allocator, "    psi sync --db {s} --dest <other-db-path>", .{databaseDir});
        defer allocator.free(message_245_1);
        log.info(message_245_1);
        log.info("");
        log.info("    # Compare this database with another location");
        const message_248_1 = try std.fmt.allocPrint(allocator, "    psi compare --db {s} --dest <other-db-path>", .{databaseDir});
        defer allocator.free(message_248_1);
        log.info(message_248_1);
        log.info("");
        log.info("    # View database summary and tree hash");
        log.info("    psi summary");
    }

    // A verification that failed exits non-zero, like any other command that did not do what it was
    // asked.
    //
    // It used to exit 0 whatever it found, so the only place the result appeared was the words on the
    // screen. Anything reading the exit code, a script, a hook, a CI job, was told the database was
    // fine while the command was printing that 180 assets had no record: measured against a real
    // 2,292 asset library synced from a mobile, where exactly that happened and the run reported a
    // pass.
    exit(io, allocator, log, if (hasProblems) 1 else 0);
}
