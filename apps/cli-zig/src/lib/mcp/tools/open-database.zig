const std = @import("std");
const serialization_zig = @import("serialization-zig");
const init_cmd = @import("../../init-cmd.zig");
const mcp_zig = @import("mcp-zig");
const protocol = mcp_zig.protocol;
const result = @import("../result.zig");
const types = @import("../types.zig");
const BsonDocument = serialization_zig.bson.BsonDocument;
const McpServer = protocol.McpServer;
const CallToolResult = protocol.ICallToolResult;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const loadDatabase = init_cmd.loadDatabase;
const textResult = result.textResult;
const IMcpToolContext = types.IMcpToolContext;

//
// Registers the `open_database` tool: resolves the requested name or path against the
// local registry (via loadDatabase) and stores the result as the active database for
// subsequent tools.
//
pub fn registerOpenDatabaseTool(server: *McpServer, allocator: std.mem.Allocator, toolContext: *IMcpToolContext) !void {
    try server.registerTool(
        allocator,
        "open_database",
        .{
            .description = "Open a database by name (from list_databases) or by path. Becomes the active database for subsequent tools.",
            .inputSchema = &.{
                .{
                    .name = "path",
                    .fieldType = .string,
                    .presence = .required,
                },
            },
        },
        toolContext,
        openDatabase,
    );
}

//
// The handler of `open_database`. The database is loaded
// with the context's allocator, because it stays open after the call.
//
fn openDatabase(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, arguments: BsonDocument) !CallToolResult {
    const toolContext: *IMcpToolContext = @ptrCast(@alignCast(context.?));
    const log = toolContext.log;
    const path = try toolContext.allocator.dupe(u8, arguments.get("path").?.string);
    var dbOptions: IBaseCommandOptions = toolContext.options;
    dbOptions.db = path;
    dbOptions.yes = true;
    const loaded = loadDatabase(
        toolContext.allocator,
        io,
        log,
        path,
        &dbOptions,
        toolContext.uuidGenerator,
        toolContext.timestampProvider,
        toolContext.sessionId,
        false,
    ) catch |err| {
        toolContext.allocator.free(path);
        return err;
    };
    // loadDatabase keeps the path it was given for its databaseDir, unless it resolves the path to
    // a registered database entry, whose own path it keeps instead. The caller owns the path it
    // passed in, so free it when the result did not take it.
    if (loaded.databaseDir.ptr != path.ptr) {
        toolContext.allocator.free(path);
    }
    if (toolContext.getDatabase()) |previousDatabase| {
        var previous = previousDatabase;
        previous.initResult.deinit(toolContext.allocator);
        toolContext.allocator.free(previous.databasePath);
    }
    toolContext.setDatabase(.{
        .databasePath = loaded.databaseDir,
        .encryptionKey = dbOptions.key,
        .assetStorage = loaded.assetStorage,
        .metadataCollection = loaded.metadataCollection,
        .bsonDatabase = loaded.bsonDatabase,
        .initResult = loaded,
    });
    const text = try std.fmt.allocPrint(allocator, "Opened database at {s}", .{loaded.databaseDir});
    defer allocator.free(text);
    return textResult(allocator, text);
}
