const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const exit = node_utils.termination.exit;
const pathExists = node_utils.fs.pathExists;
const getHashCacheDir = node_api.hash_cache.getHashCacheDir;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;

//
// Options of the hash-cache clear command.
// The base options are in `base`.
//
pub const IClearCacheCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command to clear the hash cache of one database.
//
// The database has to be named because there is one cache per database. Clearing loses nothing:
// every entry can be recomputed from the files themselves, and the next import simply rehashes.
//
pub fn clearCacheCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *IClearCacheCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const databaseDir = (try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false)).databaseDir;

    const localHashCachePath = try getHashCacheDir(allocator, databaseDir);

    if (pathExists(io, localHashCachePath)) {
        try std.Io.Dir.cwd().deleteTree(io, localHashCachePath);
        const message_40_1 = try std.fmt.allocPrint(allocator, "\u{2713} Cleared hash cache at: {s}", .{localHashCachePath});
        defer allocator.free(message_40_1);
        const message_40_2 = try pc.green(allocator, message_40_1);
        defer allocator.free(message_40_2);
        log.info(message_40_2);
    }
    else {
        const message_43_1 = try pc.yellow(allocator, "Local hash cache not found or already empty.");
        defer allocator.free(message_43_1);
        log.info(message_43_1);
    }

    exit(io, allocator, log, 0);
}
