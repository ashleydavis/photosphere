//
// Sets the origin database path in .db/config.json.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const exit = node_utils.termination.exit;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const updateDatabaseConfig = api.database_config.updateDatabaseConfig;

//
// Options of the set-origin command.
// The base options are in `base`.
//
pub const ISetOriginCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},
};

//
// Command that sets the origin of the database.
// Only the origin is passed, because updateDatabaseConfig merges it into the existing config itself, so the
// existing keys are written in the same order either way.
//
pub fn setOriginCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *ISetOriginCommandOptions, originPath: []const u8) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    try updateDatabaseConfig(allocator, io, log, loaded.rawAssetStorage, .{ .origin = originPath });

    const message_40_1 = try std.fmt.allocPrint(allocator, "\u{2713} Origin set to: {s}", .{originPath});
    defer allocator.free(message_40_1);
    const message_40_2 = try pc.green(allocator, message_40_1);
    defer allocator.free(message_40_2);
    log.info(message_40_2);
    exit(io, allocator, log, 0);
}
