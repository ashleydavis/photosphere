const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const removeAsset = node_api.media_file_database.removeAsset;

//
// Options of the remove command.
// The base options are in `base`.
//
pub const IRemoveCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command that removes a particular asset by ID from the database.
//
pub fn removeCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, assetId: []const u8, options: *IRemoveCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;
    const dbPath = if (options.base.db) |db| (if (db.len > 0) db else try std.process.currentPathAlloc(io, allocator)) else try std.process.currentPathAlloc(io, allocator);

    // Load the database using shared function
    const loaded = try loadDatabase(allocator, io, log, dbPath, &options.base, uuidGenerator, timestampProvider, sessionId, false);

    // Remove the asset using the comprehensive removal method
    try removeAsset(allocator, io, log, loaded.assetStorage, loaded.rawAssetStorage, sessionId, loaded.bsonDatabase, loaded.metadataCollection, assetId, true);

    const message_38_1 = try std.fmt.allocPrint(allocator, "\u{2713} Successfully removed asset {s} from database", .{assetId});
    defer allocator.free(message_38_1);
    const message_38_2 = try pc.green(allocator, message_38_1);
    defer allocator.free(message_38_2);
    log.info(message_38_2);

    exit(io, allocator, log, 0);
}
