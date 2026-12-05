const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const format = @import("../lib/format.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const exit = node_utils.termination.exit;
const HashCache = node_api.hash_cache.HashCache;
const getHashCacheDir = node_api.hash_cache.getHashCacheDir;
const freeEntries = node_api.hash_cache.freeEntries;
const formatBytes = format.formatBytes;
const defaultFormatBytesOptions = format.defaultFormatBytesOptions;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const Date = utils.timestamp_provider.Date;
const errorMessage = utils.errors.errorMessage;
const formatErrorChain = utils.wrapped_error.formatErrorChain;

//
// Options of the hash-cache show command.
// The base options are in `base`.
//
pub const IHashCacheCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command to display the hash cache of one database.
//
// The database has to be named because there is one cache per database: an entry records the id
// the file has in that database, and one entry cannot hold the ids of several.
//
pub fn hashCacheCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IHashCacheCommandOptions) !void {
    showHashCache(allocator, io, log, context, options) catch |err| {
        const message_39_1 = try std.fmt.allocPrint(allocator, "Error reading hash cache: {s}", .{errorMessage(err)});
        defer allocator.free(message_39_1);
        const message_39_2 = try pc.red(allocator, message_39_1);
        defer allocator.free(message_39_2);
        log.err(message_39_2);
        if (options.base.verbose orelse false) {
            // Zig errors carry no stack trace, so the error chain stands in for `err.stack`.
            const message_42_1 = try formatErrorChain(allocator, err);
            defer allocator.free(message_42_1);
            const message_42_2 = try pc.red(allocator, message_42_1);
            defer allocator.free(message_42_2);
            log.err(message_42_2);
        }
        exit(io, allocator, log, 1);
    };
}

//
// Shows the hash cache of a database.
//
fn showHashCache(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IHashCacheCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const databaseDir = (try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false)).databaseDir;

    const message_57_1 = try pc.blue(allocator, "\n=== Local Hash Cache ===");
    defer allocator.free(message_57_1);
    log.info(message_57_1);
    const localHashCachePath = try getHashCacheDir(allocator, databaseDir);
    var localHashCache = try HashCache.init(allocator, localHashCachePath, false);
    defer localHashCache.deinit(allocator);

    const loaded = try localHashCache.load(allocator, io, log);
    if (!loaded) {
        const message_64_1 = try pc.yellow(allocator, "Local hash cache not found or empty.");
        defer allocator.free(message_64_1);
        log.info(message_64_1);
    }
    else {
        const entryCount = localHashCache.getEntryCount();
        const message_68_1 = try std.fmt.allocPrint(allocator, "Database: {s}", .{databaseDir});
        defer allocator.free(message_68_1);
        log.info(message_68_1);
        const message_69_1 = try std.fmt.allocPrint(allocator, "Location: {s}", .{localHashCachePath});
        defer allocator.free(message_69_1);
        log.info(message_69_1);
        const message_70_1 = try std.fmt.allocPrint(allocator, "Entries: {d}", .{entryCount});
        defer allocator.free(message_70_1);
        log.info(message_70_1);

        if (entryCount > 0) {
            log.info("\nCache entries:");
            try displayHashCacheEntries(log, allocator, &localHashCache);
        }
    }

    log.info(""); // Empty line at end
}

//
// Helper function to display hash cache entries
//
fn displayHashCacheEntries(log: ILog, allocator: std.mem.Allocator, hashCache: *HashCache) !void {
    const entries = try hashCache.getAllEntries(allocator);
    defer freeEntries(allocator, entries);

    if (entries.items.len == 0) {
        log.info("  No entries found.");
        return;
    }

    log.info("");

    // Display entries
    for (entries.items) |entry| {
        const message_97_1 = try std.fmt.allocPrint(allocator, "  {s}", .{entry.key});
        defer allocator.free(message_97_1);
        const message_97_2 = try pc.cyan(allocator, message_97_1);
        defer allocator.free(message_97_2);
        log.info(message_97_2);
        const message_98_1 = try std.fmt.allocPrint(allocator, "    Keyed by: {s}", .{if (entry.keyedBySourceId) "photo library source id" else "file path"});
        defer allocator.free(message_98_1);
        log.info(message_98_1);
        const message_99_1 = try formatBytes(allocator, @floatFromInt(entry.size), defaultFormatBytesOptions);
        defer allocator.free(message_99_1);
        const message_99_2 = try std.fmt.allocPrint(allocator, "    Size: {s}", .{message_99_1});
        defer allocator.free(message_99_2);
        log.info(message_99_2);
        const message_100_1 = try std.fmt.allocPrint(allocator, "    Modified: {s}", .{try formatModified(allocator, entry.lastModified)});
        defer allocator.free(message_100_1);
        log.info(message_100_1);
        const message_101_1 = try std.fmt.allocPrint(allocator, "    Hash: {s}", .{entry.hash});
        defer allocator.free(message_101_1);
        log.info(message_101_1);
        const message_102_1 = try std.fmt.allocPrint(allocator, "    Asset id: {s}", .{entry.assetId orelse "(not known to be in the database)"});
        defer allocator.free(message_102_1);
        log.info(message_102_1);
        log.info("");
    }

    const message_106_1 = try std.fmt.allocPrint(allocator, "  Total: {d} {s}", .{ entries.items.len, if (entries.items.len == 1) "entry" else "entries" });
    defer allocator.free(message_106_1);
    log.info(message_106_1);
}

//
// Formats a modified time as an ISO date and time with a space in place of the "T", cut to whole seconds.
//
pub fn formatModified(allocator: std.mem.Allocator, lastModified: i64) ![]const u8 {
    const isoString = try (Date{ .epochMilliseconds = lastModified }).toISOString(allocator);
    defer allocator.free(isoString);
    const replaced = try allocator.dupe(u8, isoString);
    if (std.mem.indexOfScalar(u8, replaced, 'T')) |index| {
        replaced[index] = ' ';
    }
    return try allocator.realloc(replaced, @min(replaced.len, 19));
}
