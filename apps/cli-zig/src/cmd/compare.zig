const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const api = @import("api-zig");
const merkle_tree_zig = @import("merkle-tree-zig");
const bdb = @import("bdb-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const jsNumber = init_cmd.jsNumber;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const compareTrees = merkle_tree_zig.compare.compareTrees;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const loadMerkleTree = node_api.tree.loadMerkleTree;
const js_value = bdb.js_value;

//
// Options of the compare command.
// The base options (which hold the source database directory, db) are in `base`.
//
pub const ICompareCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Destination database directory.
    //
    dest: ?[]const u8 = null,

    //
    // Path to destination encryption key file.
    //
    destKey: ?[]const u8 = null,

    //
    // Show all differences without truncation.
    //
    full: ?bool = null,

    //
    // Maximum number of items to show in each category.
    // The text of the option, which the command line parser passes through without parsing it.
    //
    max: ?[]const u8 = null,
};

//
// Writes each comparison progress message, prefixed with "Comparing |", to the log.
//
fn onProgress(_: ?*anyopaque, log: ILog, progress: []const u8) void {
    // The callback is given no allocator, so the arena holds the progress line and frees it at return.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const message = std.fmt.allocPrint(arena.allocator(), "\u{1F50D} Comparing | {s}", .{progress}) catch @panic("out of memory writing the progress line");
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
// The end index of the files to show for a floating point maximum: NaN is 0, a negative end counts back from
// the length, and the end is clamped to the length.
//
fn sliceEnd(length: usize, maxItems: f64) usize {
    if (std.math.isNan(maxItems)) {
        return 0;
    }
    const lengthValue: f64 = @floatFromInt(length);
    const end = @trunc(maxItems);
    if (end < 0) {
        return @intFromFloat(@max(lengthValue + end, 0));
    }
    return @intFromFloat(@min(end, lengthValue));
}

//
// Lists the files of one category of differences.
//
fn showFiles(log: ILog, allocator: std.mem.Allocator, files: []const []const u8, marker: []const u8, showFull: bool, maxItems: f64) !void {
    const filesToShow = if (showFull) files else files[0..sliceEnd(files.len, maxItems)];
    for (filesToShow) |file| {
        const message_105_1 = try std.fmt.allocPrint(allocator, "  {s} {s}", .{ marker, file });
        defer allocator.free(message_105_1);
        log.info(message_105_1);
    }
    const length: f64 = @floatFromInt(files.len);
    if (!showFull and length > maxItems) {
        const message_109_1 = try js_value.toString(allocator, .{ .number = length - maxItems });
        defer allocator.free(message_109_1);
        const message_109_2 = try std.fmt.allocPrint(allocator, "  ... and {s} more", .{message_109_1});
        defer allocator.free(message_109_2);
        log.info(message_109_2);
    }
    log.info("");
}

//
// Command that compares two asset databases by analyzing their Merkle trees.
//
pub fn compareCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *ICompareCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const nonInteractive = options.base.yes orelse false;
    const cwd = if (options.base.cwd != null and options.base.cwd.?.len > 0) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);

    var srcDir = options.base.db;
    if (srcDir == null) {
        srcDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
    }

    const src = try loadDatabase(allocator, io, log, srcDir, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const srcAssetStorage = src.assetStorage;
    const srcRawAssetStorage = src.rawAssetStorage;
    const srcDirResolved = src.databaseDir;

    var config: ?std.json.Parsed(std.json.Value) = null;
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    var destDir = options.dest;
    if (destDir == null) {
        config = try loadDatabaseConfig(allocator, io, log, srcRawAssetStorage);
        destDir = configOrigin(config);
        if (destDir == null) {
            destDir = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
        }
    }

    // Load destination database
    var destOptions = options.base;
    destOptions.db = destDir;
    destOptions.key = options.destKey;
    const dest = try loadDatabase(allocator, io, log, destDir, &destOptions, uuidGenerator, timestampProvider, sessionId, false);
    const destAssetStorage = dest.assetStorage;
    const destDirResolved = dest.databaseDir;

    log.info("");
    log.info("Comparing two databases:");
    const message_154_1 = try pc.cyan(allocator, srcDirResolved);
    defer allocator.free(message_154_1);
    const message_154_2 = try std.fmt.allocPrint(allocator, "  Source:         {s}", .{message_154_1});
    defer allocator.free(message_154_2);
    log.info(message_154_2);
    const message_155_1 = try pc.cyan(allocator, destDirResolved);
    defer allocator.free(message_155_1);
    const message_155_2 = try std.fmt.allocPrint(allocator, "  Destination:    {s}", .{message_155_1});
    defer allocator.free(message_155_2);
    log.info(message_155_2);
    log.info("");

    // Load merkle trees from the databases
    const srcMerkleTree = try loadMerkleTree(allocator, io, log, srcAssetStorage) orelse {
        clearProgressMessage(log);
        const message_161_1 = try pc.red(allocator, "Error: Failed to load source database merkle tree");
        defer allocator.free(message_161_1);
        log.info(message_161_1);
        exit(io, allocator, log, 1);
    };

    const destMerkleTree = try loadMerkleTree(allocator, io, log, destAssetStorage) orelse {
        clearProgressMessage(log);
        const message_167_1 = try pc.red(allocator, "Error: Failed to load destination database merkle tree");
        defer allocator.free(message_167_1);
        log.info(message_167_1);
        exit(io, allocator, log, 1);
    };

    // Fast path: Compare root hashes first
    if (std.mem.eql(u8, srcMerkleTree.merkle.?.hash, destMerkleTree.merkle.?.hash)) {
        log.info("");
        const message_174_1 = try pc.blue(allocator, "\u{1F4CA} Comparison Results");
        defer allocator.free(message_174_1);
        const message_174_2 = try pc.bold(allocator, message_174_1);
        defer allocator.free(message_174_2);
        log.info(message_174_2);
        log.info("");

        const message_177_1 = try pc.green(allocator, "No differences detected");
        defer allocator.free(message_177_1);
        log.info(message_177_1);
        exit(io, allocator, log, 0);
    }

    writeProgress(log, "Comparing trees...");

    const compareResult = try compareTrees(allocator, log, &srcMerkleTree, &destMerkleTree, .{ .context = null, .function = onProgress });

    clearProgressMessage(log);

    log.info("");
    const message_188_1 = try pc.blue(allocator, "\u{1F4CA} Comparison Results");
    defer allocator.free(message_188_1);
    const message_188_2 = try pc.bold(allocator, message_188_1);
    defer allocator.free(message_188_2);
    log.info(message_188_2);
    log.info("");

    const totalDifferences =
        compareResult.onlyInA.len +
        compareResult.onlyInB.len +
        compareResult.modified.len;

    var summaryParts: std.ArrayList([]const u8) = .empty;
    defer {
        for (summaryParts.items) |part| {
            allocator.free(part);
        }
        summaryParts.deinit(allocator);
    }
    if (compareResult.onlyInA.len > 0) {
        try summaryParts.append(allocator, try std.fmt.allocPrint(allocator, "{d} files only in source", .{compareResult.onlyInA.len}));
    }
    if (compareResult.onlyInB.len > 0) {
        try summaryParts.append(allocator, try std.fmt.allocPrint(allocator, "{d} files only in destination", .{compareResult.onlyInB.len}));
    }
    if (compareResult.modified.len > 0) {
        try summaryParts.append(allocator, try std.fmt.allocPrint(allocator, "{d} modified files", .{compareResult.modified.len}));
    }

    const message_207_1 = try std.mem.join(allocator, ", ", summaryParts.items);
    defer allocator.free(message_207_1);
    const message_207_2 = try std.fmt.allocPrint(allocator, "Found differences: {s}", .{message_207_1});
    defer allocator.free(message_207_2);
    const message_207_3 = try pc.yellow(allocator, message_207_2);
    defer allocator.free(message_207_3);
    log.info(message_207_3);
    log.info("");

    const showFull = options.full orelse false;

    // `options.max || 10`: the text as a number, 10 when it is missing or empty.
    const maxItems: f64 = if (options.max != null and options.max.?.len > 0) jsNumber(options.max.?) else 10;

    // Files only in source
    if (compareResult.onlyInA.len > 0) {
        const message_217_1 = try pc.cyan(allocator, "Files only in source:");
        defer allocator.free(message_217_1);
        log.info(message_217_1);
        const marker = try pc.cyan(allocator, "+");
        defer allocator.free(marker);
        try showFiles(log, allocator, compareResult.onlyInA, marker, showFull, maxItems);
    }

    // Files only in destination
    if (compareResult.onlyInB.len > 0) {
        const message_223_1 = try pc.magenta(allocator, "Files only in destination:");
        defer allocator.free(message_223_1);
        log.info(message_223_1);
        const marker = try pc.magenta(allocator, "+");
        defer allocator.free(marker);
        try showFiles(log, allocator, compareResult.onlyInB, marker, showFull, maxItems);
    }

    // Modified files
    if (compareResult.modified.len > 0) {
        const message_229_1 = try pc.yellow(allocator, "Modified files:");
        defer allocator.free(message_229_1);
        log.info(message_229_1);
        const marker = try pc.yellow(allocator, "\u{25CF}");
        defer allocator.free(marker);
        try showFiles(log, allocator, compareResult.modified, marker, showFull, maxItems);
    }

    const message_233_1 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F} Databases have {d} differences", .{totalDifferences});
    defer allocator.free(message_233_1);
    const message_233_2 = try pc.yellow(allocator, message_233_1);
    defer allocator.free(message_233_2);
    log.info(message_233_2);
    exit(io, allocator, log, 0);
}
